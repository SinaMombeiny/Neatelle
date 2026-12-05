#include "SNoteCore.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <crt_externs.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <iterator>
#include <fstream>
#include <memory>
#include <mutex>
#include <optional>
#include <spawn.h>
#include <stdexcept>
#include <string>
#include <type_traits>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>
#include <limits.h>

extern char **environ;

namespace SNoteCore {
namespace {

constexpr char kRepository[] = "SinaMombeiny/SNote";
constexpr char kBundleIdentifier[] = "com.sinamombeiny.snote";
constexpr char kPublicKeyBase64[] = "6V1bMwRYCZynKPPksgPvF7xuejCxC9bSTqiZR4RVzYY=";

std::mutex updaterMutex;
bool updaterRunning = false;
std::atomic<UpdateMessageCallback> messageCallback{nullptr};

struct CFReleaser {
    void operator()(const void *value) const {
        if (value != nullptr) ::CFRelease(static_cast<CFTypeRef>(value));
    }
};

template <typename T>
using CFPtr = std::unique_ptr<std::remove_pointer_t<T>, CFReleaser>;

std::string stringFromCF(CFStringRef value) {
    if (value == nullptr) return {};
    const CFIndex length = CFStringGetMaximumSizeForEncoding(
        CFStringGetLength(value), kCFStringEncodingUTF8) + 1;
    std::vector<char> buffer(static_cast<size_t>(length));
    if (!CFStringGetCString(value, buffer.data(), length, kCFStringEncodingUTF8)) return {};
    return buffer.data();
}

std::string cfStringValue(CFDictionaryRef dictionary, CFStringRef key) {
    if (dictionary == nullptr || key == nullptr) return {};
    auto value = static_cast<CFStringRef>(CFDictionaryGetValue(dictionary, key));
    if (value == nullptr || CFGetTypeID(value) != CFStringGetTypeID()) return {};
    return stringFromCF(value);
}

std::optional<std::string> readText(const std::filesystem::path &path) {
    std::ifstream input(path, std::ios::binary);
    if (!input) return std::nullopt;
    return std::string(std::istreambuf_iterator<char>(input), {});
}

bool writeText(const std::filesystem::path &path, const std::string &text) {
    std::ofstream output(path, std::ios::binary | std::ios::trunc);
    output.write(text.data(), static_cast<std::streamsize>(text.size()));
    return static_cast<bool>(output);
}

bool runCommand(const std::vector<std::string> &arguments) {
    if (arguments.empty()) return false;
    std::vector<char *> argv;
    argv.reserve(arguments.size() + 1);
    for (const auto &argument : arguments) {
        argv.push_back(const_cast<char *>(argument.c_str()));
    }
    argv.push_back(nullptr);

    pid_t child = 0;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    const int spawnStatus = posix_spawn(&child, argv[0], &actions, nullptr, argv.data(), environ);
    posix_spawn_file_actions_destroy(&actions);
    if (spawnStatus != 0) return false;

    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) return false;
    }
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

std::string base64Encode(const unsigned char *data, size_t length) {
    static constexpr char alphabet[] =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string result;
    result.reserve(((length + 2) / 3) * 4);
    for (size_t i = 0; i < length; i += 3) {
        const unsigned int a = data[i];
        const unsigned int b = i + 1 < length ? data[i + 1] : 0;
        const unsigned int c = i + 2 < length ? data[i + 2] : 0;
        const unsigned int block = (a << 16) | (b << 8) | c;
        result += alphabet[(block >> 18) & 0x3f];
        result += alphabet[(block >> 12) & 0x3f];
        result += i + 1 < length ? alphabet[(block >> 6) & 0x3f] : '=';
        result += i + 2 < length ? alphabet[block & 0x3f] : '=';
    }
    return result;
}

std::optional<std::vector<unsigned char>> base64Decode(const std::string &text) {
    std::array<int, 256> table{};
    table.fill(-1);
    const std::string alphabet =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    for (size_t i = 0; i < alphabet.size(); ++i) {
        table[static_cast<unsigned char>(alphabet[i])] = static_cast<int>(i);
    }

    std::vector<unsigned char> result;
    unsigned int buffer = 0;
    int bits = 0;
    for (unsigned char character : text) {
        if (character == '=' || character == '\n' || character == '\r' ||
            character == ' ' || character == '\t') continue;
        const int value = table[character];
        if (value < 0) return std::nullopt;
        buffer = (buffer << 6) | static_cast<unsigned int>(value);
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            result.push_back(static_cast<unsigned char>((buffer >> bits) & 0xff));
        }
    }
    if (result.empty()) return std::nullopt;
    return result;
}

bool isNewer(const std::string &candidate, const std::string &current) {
    auto parts = [](std::string value) {
        if (!value.empty() && value.front() == 'v') value.erase(value.begin());
        std::vector<int> result;
        size_t start = 0;
        while (start <= value.size()) {
            const size_t end = value.find('.', start);
            const std::string part = value.substr(start, end == std::string::npos
                ? std::string::npos : end - start);
            try { result.push_back(std::stoi(part)); }
            catch (...) { result.push_back(0); }
            if (end == std::string::npos) break;
            start = end + 1;
        }
        return result;
    };

    const auto left = parts(candidate);
    const auto right = parts(current);
    for (size_t i = 0; i < std::max(left.size(), right.size()); ++i) {
        const int a = i < left.size() ? left[i] : 0;
        const int b = i < right.size() ? right[i] : 0;
        if (a != b) return a > b;
    }
    return false;
}

std::optional<std::string> jsonStringField(
    const std::string &json, const std::string &key) {
    const std::string needle = "\"" + key + "\"";
    const size_t keyPosition = json.find(needle);
    if (keyPosition == std::string::npos) return std::nullopt;
    const size_t colon = json.find(':', keyPosition + needle.size());
    if (colon == std::string::npos) return std::nullopt;
    const size_t quote = json.find('"', colon + 1);
    if (quote == std::string::npos) return std::nullopt;

    std::string value;
    bool escaped = false;
    for (size_t i = quote + 1; i < json.size(); ++i) {
        const char character = json[i];
        if (escaped) {
            switch (character) {
            case '"': value += '"'; break;
            case '\\': value += '\\'; break;
            case '/': value += '/'; break;
            case 'b': value += '\b'; break;
            case 'f': value += '\f'; break;
            case 'n': value += '\n'; break;
            case 'r': value += '\r'; break;
            case 't': value += '\t'; break;
            default: value += character; break;
            }
            escaped = false;
        } else if (character == '\\') {
            escaped = true;
        } else if (character == '"') {
            return value;
        } else {
            value += character;
        }
    }
    return std::nullopt;
}

std::vector<std::string> jsonObjectsInArray(
    const std::string &json, const std::string &key) {
    const size_t keyPosition = json.find("\"" + key + "\"");
    if (keyPosition == std::string::npos) return {};
    const size_t arrayStart = json.find('[', keyPosition);
    if (arrayStart == std::string::npos) return {};

    std::vector<std::string> objects;
    bool inString = false;
    bool escaped = false;
    int objectDepth = 0;
    size_t objectStart = std::string::npos;
    for (size_t i = arrayStart + 1; i < json.size(); ++i) {
        const char character = json[i];
        if (inString) {
            if (escaped) escaped = false;
            else if (character == '\\') escaped = true;
            else if (character == '"') inString = false;
            continue;
        }
        if (character == '"') {
            inString = true;
        } else if (character == '{') {
            if (objectDepth++ == 0) objectStart = i;
        } else if (character == '}' && objectDepth > 0) {
            if (--objectDepth == 0 && objectStart != std::string::npos) {
                objects.push_back(json.substr(objectStart, i - objectStart + 1));
                objectStart = std::string::npos;
            }
        } else if (character == ']' && objectDepth == 0) {
            break;
        }
    }
    return objects;
}

std::optional<std::pair<std::string, std::string>> latestRelease(
    const std::filesystem::path &staging) {
    const auto jsonPath = staging / "release.json";
    const std::string apiURL =
        std::string("https://api.github.com/repos/") + kRepository + "/releases/latest";
    if (!runCommand({"/usr/bin/curl", "--fail", "--location", "--silent", "--show-error",
                     "--connect-timeout", "20", "--max-time", "60", "--header",
                     "Accept: application/vnd.github+json", "--header",
                     "User-Agent: SNote macOS updater", "--output", jsonPath.string(), apiURL})) {
        return std::nullopt;
    }

    const auto json = readText(jsonPath);
    if (!json) return std::nullopt;
    const auto tag = jsonStringField(*json, "tag_name");
    if (!tag || tag->empty()) return std::nullopt;

    std::string archiveURL;
    std::string signatureURL;
    for (const auto &asset : jsonObjectsInArray(*json, "assets")) {
        const auto name = jsonStringField(asset, "name");
        const auto url = jsonStringField(asset, "browser_download_url");
        if (!name || !url) continue;
        if (*name == "SNote-macOS.zip") archiveURL = *url;
        if (*name == "SNote-macOS.zip.sig") signatureURL = *url;
    }
    if (archiveURL.empty() || signatureURL.empty()) return std::nullopt;
    return std::pair{*tag, archiveURL + "\n" + signatureURL};
}

std::string currentVersion() {
    return cfStringValue(CFBundleGetInfoDictionary(CFBundleGetMainBundle()),
                         CFSTR("CFBundleShortVersionString"));
}

std::filesystem::path currentAppPath() {
    CFURLRef url = CFBundleCopyBundleURL(CFBundleGetMainBundle());
    if (url == nullptr) return {};
    UInt8 path[PATH_MAX]{};
    const bool ok = CFURLGetFileSystemRepresentation(url, true, path, sizeof(path));
    CFRelease(url);
    return ok ? std::filesystem::path(reinterpret_cast<char *>(path)) : std::filesystem::path{};
}

std::string bundleString(const std::filesystem::path &app, CFStringRef key) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault, reinterpret_cast<const UInt8 *>(app.c_str()),
        static_cast<CFIndex>(app.native().size()), true);
    if (url == nullptr) return {};
    CFBundleRef bundle = CFBundleCreate(kCFAllocatorDefault, url);
    CFRelease(url);
    if (bundle == nullptr) return {};
    const std::string value = cfStringValue(CFBundleGetInfoDictionary(bundle), key);
    CFRelease(bundle);
    return value;
}

void showMessage(const std::string &title, const std::string &message) {
    if (const auto callback = messageCallback.load()) {
        callback(title.c_str(), message.c_str());
        return;
    }
    CFStringRef heading = CFStringCreateWithCString(
        kCFAllocatorDefault, title.c_str(), kCFStringEncodingUTF8);
    CFStringRef body = CFStringCreateWithCString(
        kCFAllocatorDefault, message.c_str(), kCFStringEncodingUTF8);
    if (heading && body) {
        CFUserNotificationDisplayAlert(
            0, kCFUserNotificationNoteAlertLevel, nullptr, nullptr, nullptr,
            heading, body, CFSTR("OK"), nullptr, nullptr, nullptr);
    }
    if (heading) CFRelease(heading);
    if (body) CFRelease(body);
}

std::string normalizedVersion(std::string value) {
    if (!value.empty() && value.front() == 'v') value.erase(value.begin());
    return value;
}

bool verifyArchive(const std::filesystem::path &archive,
                   const std::filesystem::path &signature,
                   const std::filesystem::path &staging) {
    auto signatureText = readText(signature);
    if (!signatureText) return false;
    auto signatureBytes = base64Decode(*signatureText);
    auto publicKey = base64Decode(kPublicKeyBase64);
    if (!signatureBytes || !publicKey || publicKey->size() != 32) return false;

    std::array<unsigned char, 44> der{};
    const unsigned char prefix[] = {
        0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00
    };
    std::copy(std::begin(prefix), std::end(prefix), der.begin());
    std::copy(publicKey->begin(), publicKey->end(), der.begin() + sizeof(prefix));
    const std::string pem = "-----BEGIN PUBLIC KEY-----\n" +
        base64Encode(der.data(), der.size()) +
        "\n-----END PUBLIC KEY-----\n";
    const auto publicKeyPath = staging / "snote-update-public.pem";
    const auto signatureBinaryPath = staging / "snote-update-signature.bin";
    if (!writeText(publicKeyPath, pem)) return false;
    std::ofstream binary(signatureBinaryPath, std::ios::binary | std::ios::trunc);
    binary.write(reinterpret_cast<const char *>(signatureBytes->data()),
                 static_cast<std::streamsize>(signatureBytes->size()));
    binary.close();
    if (!binary) return false;

    return runCommand({"/usr/bin/openssl", "pkeyutl", "-verify", "-pubin",
                       "-inkey", publicKeyPath.string(), "-rawin", "-in", archive.string(),
                       "-sigfile", signatureBinaryPath.string()});
}

std::filesystem::path makeStagingDirectory(const std::string &prefix) {
    std::string pattern =
        (std::filesystem::temp_directory_path() / (prefix + "-XXXXXX")).string();
    std::vector<char> mutablePattern(pattern.begin(), pattern.end());
    mutablePattern.push_back('\0');
    char *created = mkdtemp(mutablePattern.data());
    return created ? std::filesystem::path(created) : std::filesystem::path{};
}

std::string executablePath() {
    CFURLRef url = CFBundleCopyExecutableURL(CFBundleGetMainBundle());
    if (!url) return {};
    UInt8 path[PATH_MAX]{};
    const bool ok = CFURLGetFileSystemRepresentation(url, true, path, sizeof(path));
    CFRelease(url);
    return ok ? reinterpret_cast<char *>(path) : std::string{};
}

void launchInstaller(const std::filesystem::path &archive,
                     const std::filesystem::path &signature,
                     const std::filesystem::path &destination) {
    const std::string executable = executablePath();
    if (executable.empty()) throw std::runtime_error("Could not locate SNote's executable.");
    const std::string pid = std::to_string(getpid());
    std::vector<std::string> arguments{
        executable, "--snote-install-update", archive.string(), signature.string(),
        destination.string(), pid
    };
    std::vector<char *> argv;
    for (auto &argument : arguments) argv.push_back(argument.data());
    argv.push_back(nullptr);
    pid_t child = 0;
    const int status = posix_spawn(&child, executable.c_str(), nullptr, nullptr, argv.data(), environ);
    if (status != 0) throw std::runtime_error("Could not start the installer helper.");
}

void verifyAndInstall(const std::filesystem::path &archive,
                      const std::filesystem::path &signature,
                      const std::filesystem::path &destination,
                      pid_t oldPID) {
    const auto staging = makeStagingDirectory("SNote-verified");
    if (staging.empty()) throw std::runtime_error("Could not create a temporary update folder.");
    const auto replacement = destination.parent_path() /
        (".SNote-update-" + std::to_string(getpid()) + ".app");
    const auto backup = destination.parent_path() /
        (".SNote-previous-" + std::to_string(getpid()) + ".app");

    if (!verifyArchive(archive, signature, staging)) {
        throw std::runtime_error("The update signature is invalid; SNote was not replaced.");
    }
    if (!runCommand({"/usr/bin/ditto", "-x", "-k", archive.string(), staging.string()})) {
        throw std::runtime_error("Could not unpack the SNote update.");
    }

    const auto extracted = staging / "SNote.app";
    const std::string newVersion = bundleString(extracted, CFSTR("CFBundleShortVersionString"));
    const std::string oldVersion = bundleString(destination, CFSTR("CFBundleShortVersionString"));
    if (bundleString(extracted, CFSTR("CFBundleIdentifier")) != kBundleIdentifier ||
        bundleString(destination, CFSTR("CFBundleIdentifier")) != kBundleIdentifier ||
        newVersion.empty() || !isNewer(newVersion, oldVersion)) {
        throw std::runtime_error("The downloaded file is not a newer SNote application.");
    }

    while (kill(oldPID, 0) == 0 || errno == EPERM) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    (void)runCommand({"/usr/bin/xattr", "-dr", "com.apple.quarantine", extracted.string()});
    if (!runCommand({"/usr/bin/ditto", extracted.string(), replacement.string()})) {
        throw std::runtime_error("Could not prepare the verified SNote application.");
    }
    std::filesystem::rename(destination, backup);
    try {
        std::filesystem::rename(replacement, destination);
    } catch (...) {
        std::filesystem::rename(backup, destination);
        throw;
    }
    std::filesystem::remove_all(backup);
    std::filesystem::remove_all(staging);
    std::filesystem::remove_all(archive.parent_path());
    if (!runCommand({"/usr/bin/open", destination.string()})) {
        throw std::runtime_error("SNote was updated, but macOS could not reopen it.");
    }
}

void checkForUpdatesWorker() {
    const auto staging = makeStagingDirectory("SNote-update");
    try {
        if (staging.empty()) throw std::runtime_error("Could not create a temporary update folder.");
        const auto release = latestRelease(staging);
        if (!release) throw std::runtime_error("Could not read the latest signed SNote release from GitHub.");

        const std::string installed = currentVersion();
        const std::string tag = release->first;
        if (installed.empty()) throw std::runtime_error("Could not read SNote's installed version.");
        if (!isNewer(tag, installed)) {
            showMessage("Update SNote", "SNote is already up to date.");
            std::filesystem::remove_all(staging);
            std::lock_guard lock(updaterMutex);
            updaterRunning = false;
            return;
        }

        const size_t split = release->second.find('\n');
        if (split == std::string::npos) throw std::runtime_error("The release is missing signed update files.");
        const std::string archiveURL = release->second.substr(0, split);
        const std::string signatureURL = release->second.substr(split + 1);
        const auto archive = staging / "SNote-macOS.zip";
        const auto signature = staging / "SNote-macOS.zip.sig";
        for (const auto &[url, path] : std::array{
                 std::pair<std::string, std::filesystem::path>{archiveURL, archive},
                 std::pair<std::string, std::filesystem::path>{signatureURL, signature}}) {
            if (!runCommand({"/usr/bin/curl", "--fail", "--location", "--silent", "--show-error",
                             "--connect-timeout", "20", "--max-time", "300",
                             "--output", path.string(), url})) {
                throw std::runtime_error("Could not download the signed SNote update.");
            }
        }

        if (!verifyArchive(archive, signature, staging)) {
            throw std::runtime_error("The update signature did not match. SNote did not install it.");
        }
        if (!runCommand({"/usr/bin/ditto", "-x", "-k", archive.string(), staging.string()})) {
            throw std::runtime_error("Could not unpack the SNote update.");
        }
        const auto extracted = staging / "SNote.app";
        const std::string newVersion = bundleString(extracted, CFSTR("CFBundleShortVersionString"));
        if (bundleString(extracted, CFSTR("CFBundleIdentifier")) != kBundleIdentifier ||
            newVersion.empty() || !isNewer(newVersion, installed) ||
            normalizedVersion(tag) != normalizedVersion(newVersion)) {
            throw std::runtime_error("The downloaded release is not the expected newer SNote app.");
        }

        const auto destination = currentAppPath();
        if (destination.empty() || access(destination.parent_path().c_str(), W_OK) != 0) {
            throw std::runtime_error(
                "SNote cannot replace itself here. Move it to ~/Applications and reopen it first.");
        }
        std::filesystem::remove_all(staging / "SNote.app");
        // The installer extracts and validates again after SNote has quit.
        launchInstaller(archive, signature, destination);
        if (kill(getpid(), SIGTERM) != 0) {
            throw std::runtime_error("Could not quit SNote to finish installing the update.");
        }
        return;
    } catch (const std::exception &error) {
        showMessage("Update SNote", error.what());
        if (!staging.empty()) std::filesystem::remove_all(staging);
    }
    std::lock_guard lock(updaterMutex);
    updaterRunning = false;
}

} // namespace

void setUpdateMessageCallback(UpdateMessageCallback callback) {
    messageCallback.store(callback);
}

void checkForUpdates() {
    {
        std::lock_guard lock(updaterMutex);
        if (updaterRunning) return;
        updaterRunning = true;
    }
    std::thread(checkForUpdatesWorker).detach();
}

bool runInstallerIfNeeded() {
    int *argumentCount = _NSGetArgc();
    char ***argumentVector = _NSGetArgv();
    if (argumentCount == nullptr || argumentVector == nullptr || *argumentCount != 6) return false;
    char **arguments = *argumentVector;
    if (arguments == nullptr || std::strcmp(arguments[1], "--snote-install-update") != 0) return false;

    const long oldPID = std::strtol(arguments[5], nullptr, 10);
    if (oldPID <= 0) std::exit(EXIT_FAILURE);
    try {
        verifyAndInstall(arguments[2], arguments[3], arguments[4], static_cast<pid_t>(oldPID));
        std::exit(EXIT_SUCCESS);
    } catch (const std::exception &error) {
        showMessage("Update SNote", error.what());
        std::exit(EXIT_FAILURE);
    }
    return false;
}

} // namespace SNoteCore

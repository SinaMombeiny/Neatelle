#include "NeatelleCore.hpp"

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <crt_externs.h>
#elif defined(__linux__)
#include <sys/types.h>
#endif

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

int neatelle_ed25519_verify(const unsigned char *signature, size_t signatureLength,
                         const unsigned char *message, size_t messageLength,
                         const unsigned char *publicKey, size_t publicKeyLength);

namespace NeatelleCore {
namespace {

constexpr char kRepository[] = "SinaMombeiny/Neatelle";
constexpr char kBundleIdentifier[] = "com.sinamombeiny.neatelle";
constexpr char kPublicKeyBase64[] = "6V1bMwRYCZynKPPksgPvF7xuejCxC9bSTqiZR4RVzYY=";

std::mutex updaterMutex;
bool updaterRunning = false;
std::atomic<UpdateMessageCallback> messageCallback{nullptr};

#if defined(__APPLE__)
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
#endif

#if defined(__APPLE__)
constexpr char kUpdateArchiveName[] = "Neatelle-macOS.zip";
constexpr char kInstallSuffix[] = ".app";
#elif defined(__linux__)
constexpr char kUpdateArchiveName[] = "Neatelle-linux-x86_64.tar.gz";
constexpr char kInstallSuffix[] = ".dir";
#else
#error "Neatelle updater platform is not supported"
#endif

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
                     "User-Agent: Neatelle updater", "--output", jsonPath.string(), apiURL})) {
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
        if (*name == kUpdateArchiveName) archiveURL = *url;
        if (*name == std::string(kUpdateArchiveName) + ".sig") signatureURL = *url;
    }
    if (archiveURL.empty() || signatureURL.empty()) return std::nullopt;
    return std::pair{*tag, archiveURL + "\n" + signatureURL};
}

std::string executablePath();

std::filesystem::path currentAppPath() {
#if defined(__APPLE__)
    CFURLRef url = CFBundleCopyBundleURL(CFBundleGetMainBundle());
    if (url == nullptr) return {};
    UInt8 path[PATH_MAX]{};
    const bool ok = CFURLGetFileSystemRepresentation(url, true, path, sizeof(path));
    CFRelease(url);
    return ok ? std::filesystem::path(reinterpret_cast<char *>(path)) : std::filesystem::path{};
#elif defined(__linux__)
    const std::string executable = executablePath();
    return executable.empty() ? std::filesystem::path{} :
                               std::filesystem::path(executable).parent_path();
#endif
}

std::string bundleString(const std::filesystem::path &app, const char *key) {
#if defined(__APPLE__)
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault, reinterpret_cast<const UInt8 *>(app.c_str()),
        static_cast<CFIndex>(app.native().size()), true);
    if (url == nullptr) return {};
    CFBundleRef bundle = CFBundleCreate(kCFAllocatorDefault, url);
    CFRelease(url);
    if (bundle == nullptr) return {};
    CFPtr<CFStringRef> keyString(CFStringCreateWithCString(
        kCFAllocatorDefault, key, kCFStringEncodingUTF8));
    const std::string value = cfStringValue(CFBundleGetInfoDictionary(bundle), keyString.get());
    CFRelease(bundle);
    return value;
#elif defined(__linux__)
    if (std::strcmp(key, "CFBundleIdentifier") == 0) return kBundleIdentifier;
    if (std::strcmp(key, "CFBundleShortVersionString") == 0) {
        auto version = readText(app / "VERSION");
        return version.value_or("");
    }
    return {};
#endif
}

std::string currentVersion() {
    return bundleString(currentAppPath(), "CFBundleShortVersionString");
}

void showMessage(const std::string &title, const std::string &message) {
    if (const auto callback = messageCallback.load()) {
        callback(title.c_str(), message.c_str());
        return;
    }
    std::fprintf(stderr, "%s: %s\n", title.c_str(), message.c_str());
}

std::string normalizedVersion(std::string value) {
    if (!value.empty() && value.front() == 'v') value.erase(value.begin());
    return value;
}

bool verifyArchive(const std::filesystem::path &archive,
                   const std::filesystem::path &signature,
                   const std::filesystem::path &) {
    const auto signatureText = readText(signature);
    const auto archiveData = readText(archive);
    const auto signatureBytes = signatureText ? base64Decode(*signatureText) : std::nullopt;
    const auto publicKey = base64Decode(kPublicKeyBase64);
    if (!archiveData || !signatureBytes || !publicKey ||
        signatureBytes->size() != 64 || publicKey->size() != 32) {
        return false;
    }

    return neatelle_ed25519_verify(
        signatureBytes->data(), signatureBytes->size(),
        reinterpret_cast<const unsigned char *>(archiveData->data()), archiveData->size(),
        publicKey->data(), publicKey->size()) == 0;
}

std::filesystem::path makeStagingDirectory(const std::string &prefix) {
    std::string pattern =
        (std::filesystem::temp_directory_path() / (prefix + "-XXXXXX")).string();
    std::vector<char> mutablePattern(pattern.begin(), pattern.end());
    mutablePattern.push_back('\0');
    char *created = mkdtemp(mutablePattern.data());
    return created ? std::filesystem::path(created) : std::filesystem::path{};
}

bool extractArchive(const std::filesystem::path &archive,
                    const std::filesystem::path &destination) {
#if defined(__APPLE__)
    return runCommand({"/usr/bin/ditto", "-x", "-k", archive.string(), destination.string()});
#elif defined(__linux__)
    return runCommand({"/usr/bin/tar", "-xzf", archive.string(), "-C", destination.string()});
#endif
}

std::filesystem::path extractedInstallPath(const std::filesystem::path &staging) {
#if defined(__APPLE__)
    return staging / "Neatelle.app";
#elif defined(__linux__)
    return staging / "Neatelle";
#endif
}

bool prepareReplacement(const std::filesystem::path &source,
                        const std::filesystem::path &replacement) {
#if defined(__APPLE__)
    return runCommand({"/usr/bin/ditto", source.string(), replacement.string()});
#elif defined(__linux__)
    std::error_code error;
    std::filesystem::copy(source, replacement,
        std::filesystem::copy_options::recursive |
        std::filesystem::copy_options::copy_symlinks, error);
    return !error;
#endif
}

void clearQuarantine(const std::filesystem::path &path) {
#if defined(__APPLE__)
    (void)runCommand({"/usr/bin/xattr", "-dr", "com.apple.quarantine", path.string()});
#else
    (void)path;
#endif
}

bool launchInstalledApp(const std::filesystem::path &path) {
#if defined(__APPLE__)
    return runCommand({"/usr/bin/open", path.string()});
#elif defined(__linux__)
    const std::string executable = (path / "Neatelle").string();
    pid_t child = 0;
    char *const arguments[] = {const_cast<char *>(executable.c_str()), nullptr};
    return posix_spawn(&child, executable.c_str(), nullptr, nullptr, arguments, environ) == 0;
#endif
}

std::string executablePath() {
#if defined(__APPLE__)
    CFURLRef url = CFBundleCopyExecutableURL(CFBundleGetMainBundle());
    if (!url) return {};
    UInt8 path[PATH_MAX]{};
    const bool ok = CFURLGetFileSystemRepresentation(url, true, path, sizeof(path));
    CFRelease(url);
    return ok ? reinterpret_cast<char *>(path) : std::string{};
#elif defined(__linux__)
    char path[PATH_MAX]{};
    const ssize_t length = readlink("/proc/self/exe", path, sizeof(path) - 1);
    if (length <= 0) return {};
    path[length] = '\\0';
    return path;
#endif
}

void launchInstaller(const std::filesystem::path &archive,
                     const std::filesystem::path &signature,
                     const std::filesystem::path &destination) {
    const std::string executable = executablePath();
    if (executable.empty()) throw std::runtime_error("Could not locate Neatelle's executable.");
    const std::string pid = std::to_string(getpid());
    std::vector<std::string> arguments{
        executable, "--neatelle-install-update", archive.string(), signature.string(),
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
    const auto staging = makeStagingDirectory("Neatelle-verified");
    if (staging.empty()) throw std::runtime_error("Could not create a temporary update folder.");
    const auto replacement = destination.parent_path() /
        (".Neatelle-update-" + std::to_string(getpid()) + ".app");
    const auto backup = destination.parent_path() /
        (".Neatelle-previous-" + std::to_string(getpid()) + ".app");

    if (!verifyArchive(archive, signature, staging)) {
        throw std::runtime_error("The update signature is invalid; Neatelle was not replaced.");
    }
    if (!extractArchive(archive, staging)) {
        throw std::runtime_error("Could not unpack the Neatelle update.");
    }

    const auto extracted = extractedInstallPath(staging);
    const std::string newVersion = bundleString(extracted, "CFBundleShortVersionString");
    const std::string oldVersion = bundleString(destination, "CFBundleShortVersionString");
    if (bundleString(extracted, "CFBundleIdentifier") != kBundleIdentifier ||
        bundleString(destination, "CFBundleIdentifier") != kBundleIdentifier ||
        newVersion.empty() || !isNewer(newVersion, oldVersion)) {
        throw std::runtime_error("The downloaded file is not a newer Neatelle application.");
    }

    while (kill(oldPID, 0) == 0 || errno == EPERM) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    clearQuarantine(extracted);
    if (!prepareReplacement(extracted, replacement)) {
        throw std::runtime_error("Could not prepare the verified Neatelle application.");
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
    if (!launchInstalledApp(destination)) {
        throw std::runtime_error("Neatelle was updated, but macOS could not reopen it.");
    }
}

void checkForUpdatesWorker() {
    const auto staging = makeStagingDirectory("Neatelle-update");
    try {
        if (staging.empty()) throw std::runtime_error("Could not create a temporary update folder.");
        const auto release = latestRelease(staging);
        if (!release) throw std::runtime_error("Could not read the latest signed Neatelle release from GitHub.");

        const std::string installed = currentVersion();
        const std::string tag = release->first;
        if (installed.empty()) throw std::runtime_error("Could not read Neatelle's installed version.");
        if (!isNewer(tag, installed)) {
            showMessage("Update Neatelle", "Neatelle is already up to date.");
            std::filesystem::remove_all(staging);
            std::lock_guard lock(updaterMutex);
            updaterRunning = false;
            return;
        }

        const size_t split = release->second.find('\n');
        if (split == std::string::npos) throw std::runtime_error("The release is missing signed update files.");
        const std::string archiveURL = release->second.substr(0, split);
        const std::string signatureURL = release->second.substr(split + 1);
        const auto archive = staging / kUpdateArchiveName;
        const auto signature = staging / (std::string(kUpdateArchiveName) + ".sig");
        for (const auto &[url, path] : std::array{
                 std::pair<std::string, std::filesystem::path>{archiveURL, archive},
                 std::pair<std::string, std::filesystem::path>{signatureURL, signature}}) {
            if (!runCommand({"/usr/bin/curl", "--fail", "--location", "--silent", "--show-error",
                             "--connect-timeout", "20", "--max-time", "300",
                             "--output", path.string(), url})) {
                throw std::runtime_error("Could not download the signed Neatelle update.");
            }
        }

        if (!verifyArchive(archive, signature, staging)) {
            throw std::runtime_error("The update signature did not match. Neatelle did not install it.");
        }
        if (!extractArchive(archive, staging)) {
            throw std::runtime_error("Could not unpack the Neatelle update.");
        }
        const auto extracted = extractedInstallPath(staging);
        const std::string newVersion = bundleString(extracted, "CFBundleShortVersionString");
        if (bundleString(extracted, "CFBundleIdentifier") != kBundleIdentifier ||
            newVersion.empty() || !isNewer(newVersion, installed) ||
            normalizedVersion(tag) != normalizedVersion(newVersion)) {
            throw std::runtime_error("The downloaded release is not the expected newer Neatelle app.");
        }

        const auto destination = currentAppPath();
        if (destination.empty() || access(destination.parent_path().c_str(), W_OK) != 0) {
            throw std::runtime_error(
                "Neatelle cannot replace itself here. Move it to ~/Applications and reopen it first.");
        }
        std::filesystem::remove_all(extracted);
        // The installer extracts and validates again after Neatelle has quit.
        launchInstaller(archive, signature, destination);
        if (kill(getpid(), SIGTERM) != 0) {
            throw std::runtime_error("Could not quit Neatelle to finish installing the update.");
        }
        return;
    } catch (const std::exception &error) {
        showMessage("Update Neatelle", error.what());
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

bool runInstallerIfNeeded(int argc, char **arguments) {
#if defined(__APPLE__) && (argc == 0 || arguments == nullptr)
    int *processArgc = _NSGetArgc();
    char ***processArgv = _NSGetArgv();
    if (processArgc == nullptr || processArgv == nullptr) return false;
    argc = *processArgc;
    arguments = *processArgv;
#endif
    if (argc != 6 || arguments == nullptr ||
        std::strcmp(arguments[1], "--neatelle-install-update") != 0) return false;

    const long oldPID = std::strtol(arguments[5], nullptr, 10);
    if (oldPID <= 0) std::exit(EXIT_FAILURE);
    try {
        verifyAndInstall(arguments[2], arguments[3], arguments[4], static_cast<pid_t>(oldPID));
        std::exit(EXIT_SUCCESS);
    } catch (const std::exception &error) {
        showMessage("Update Neatelle", error.what());
        std::exit(EXIT_FAILURE);
    }
    return false;
}

bool runInstallerIfNeeded() {
    return runInstallerIfNeeded(0, nullptr);
}

} // namespace NeatelleCore
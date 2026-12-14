#include "NeatelleCore.hpp"

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <crt_externs.h>
#endif

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <limits.h>
#include <memory>
#include <mutex>
#include <optional>
#include <spawn.h>
#include <stdexcept>
#include <string>
#include <thread>
#include <type_traits>
#include <vector>

#include <fcntl.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

namespace NeatelleCore {
namespace {

constexpr char kRepository[] = "SinaMombeiny/Neatelle";
constexpr char kBundleIdentifier[] = "com.sinamombeiny.neatelle";
constexpr char kUpdatePackageName[] = "Neatelle-macOS.pkg";

std::mutex updaterMutex;
bool updaterRunning = false;
std::atomic<UpdateMessageCallback> messageCallback{nullptr};
std::atomic<UpdatePromptCallback> promptCallback{nullptr};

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

std::optional<std::string> readText(const std::filesystem::path &path) {
    std::ifstream input(path, std::ios::binary);
    if (!input) return std::nullopt;
    return std::string(std::istreambuf_iterator<char>(input), {});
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

std::string normalizedVersion(std::string value) {
    if (!value.empty() && value.front() == 'v') value.erase(value.begin());
    return value;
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

struct ReleaseInfo {
    std::string tag;
    std::string packageURL;
};

std::optional<ReleaseInfo> latestRelease(const std::filesystem::path &staging) {
    const auto jsonPath = staging / "release.json";
    const std::string apiURL =
        std::string("https://api.github.com/repos/") + kRepository + "/releases/latest";
    if (!runCommand({"/usr/bin/curl", "--fail", "--location", "--silent", "--show-error",
                     "--proto", "=https", "--tlsv1.2",
                     "--connect-timeout", "20", "--max-time", "60", "--header",
                     "Accept: application/vnd.github+json", "--header",
                     "User-Agent: Neatelle updater", "--output", jsonPath.string(), apiURL})) {
        return std::nullopt;
    }

    const auto json = readText(jsonPath);
    if (!json) return std::nullopt;
    const auto tag = jsonStringField(*json, "tag_name");
    if (!tag || tag->empty()) return std::nullopt;

    std::string packageURL;
    const std::string expectedPrefix = std::string("https://github.com/") + kRepository + "/";
    const std::string preferredName = "Neatelle-" + normalizedVersion(*tag) + "-MacOS.pkg";
    for (const auto &asset : jsonObjectsInArray(*json, "assets")) {
        const auto name = jsonStringField(asset, "name");
        const auto url = jsonStringField(asset, "browser_download_url");
        if (!name || !url || url->rfind(expectedPrefix, 0) != 0) continue;
        if (*name == preferredName) {
            packageURL = *url;
            break;
        }
        if (packageURL.empty() && (*name == kUpdatePackageName ||
            (name->rfind("Neatelle-", 0) == 0 && name->size() > 4 &&
             name->compare(name->size() - 4, 4, ".pkg") == 0))) {
            packageURL = *url;
        }
    }
    return ReleaseInfo{*tag, packageURL};
}

std::filesystem::path currentAppPath() {
#if defined(__APPLE__)
    CFURLRef url = CFBundleCopyBundleURL(CFBundleGetMainBundle());
    if (url == nullptr) return {};
    UInt8 path[PATH_MAX]{};
    const bool ok = CFURLGetFileSystemRepresentation(url, true, path, sizeof(path));
    CFRelease(url);
    return ok ? std::filesystem::path(reinterpret_cast<char *>(path)) : std::filesystem::path{};
#else
    return {};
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
#else
    (void)app;
    (void)key;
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

bool askUpdatePermission(const std::string &title, const std::string &message) {
    if (const auto callback = promptCallback.load()) {
        return callback(title.c_str(), message.c_str());
    }
    return false;
}

std::filesystem::path makeStagingDirectory(const std::string &prefix) {
    std::string pattern =
        (std::filesystem::temp_directory_path() / (prefix + "-XXXXXX")).string();
    std::vector<char> mutablePattern(pattern.begin(), pattern.end());
    mutablePattern.push_back('\0');
    char *created = mkdtemp(mutablePattern.data());
    return created ? std::filesystem::path(created) : std::filesystem::path{};
}

bool extractPackage(const std::filesystem::path &packagePath,
                    const std::filesystem::path &destination) {
#if defined(__APPLE__)
    return runCommand({"/usr/sbin/pkgutil", "--expand-full",
                       packagePath.string(), destination.string()});
#else
    (void)packagePath;
    (void)destination;
    return false;
#endif
}

std::filesystem::path extractedAppPath(const std::filesystem::path &expanded) {
    return expanded / "Payload" / "Neatelle.app";
}

bool prepareReplacement(const std::filesystem::path &source,
                        const std::filesystem::path &replacement) {
#if defined(__APPLE__)
    return runCommand({"/usr/bin/ditto", source.string(), replacement.string()});
#else
    (void)source;
    (void)replacement;
    return false;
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
#else
    (void)path;
    return false;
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
#else
    return {};
#endif
}

void launchInstaller(const std::filesystem::path &packagePath,
                     const std::filesystem::path &destination) {
    const std::string executable = executablePath();
    if (executable.empty()) throw std::runtime_error("Could not locate Neatelle's executable.");
    const std::string pid = std::to_string(getpid());
    std::vector<std::string> arguments{
        executable, "--neatelle-install-update", packagePath.string(), destination.string(), pid
    };
    std::vector<char *> argv;
    for (auto &argument : arguments) argv.push_back(argument.data());
    argv.push_back(nullptr);
    pid_t child = 0;
    const int status = posix_spawn(&child, executable.c_str(), nullptr, nullptr, argv.data(), environ);
    if (status != 0) throw std::runtime_error("Could not start the update installer.");
}

void installUpdatePackage(const std::filesystem::path &packagePath,
                          const std::filesystem::path &destination,
                          pid_t oldPID) {
    const auto staging = makeStagingDirectory("Neatelle-install");
    if (staging.empty()) throw std::runtime_error("Could not create a temporary update folder.");
    const auto expanded = staging / "expanded";
    const auto replacement = destination.parent_path() /
        (".Neatelle-update-" + std::to_string(getpid()) + ".app");
    const auto backup = destination.parent_path() /
        (".Neatelle-previous-" + std::to_string(getpid()) + ".app");

    if (!extractPackage(packagePath, expanded)) {
        throw std::runtime_error("Could not unpack the Neatelle update.");
    }

    const auto extracted = extractedAppPath(expanded);
    const std::string newVersion = bundleString(extracted, "CFBundleShortVersionString");
    const std::string oldVersion = bundleString(destination, "CFBundleShortVersionString");
    if (bundleString(extracted, "CFBundleIdentifier") != kBundleIdentifier ||
        bundleString(destination, "CFBundleIdentifier") != kBundleIdentifier ||
        newVersion.empty() || !isNewer(newVersion, oldVersion)) {
        throw std::runtime_error("The downloaded package is not a newer Neatelle application.");
    }

    while (kill(oldPID, 0) == 0 || errno == EPERM) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    clearQuarantine(extracted);
    if (!prepareReplacement(extracted, replacement)) {
        throw std::runtime_error("Could not prepare the updated Neatelle application.");
    }

    std::filesystem::rename(destination, backup);
    try {
        std::filesystem::rename(replacement, destination);
    } catch (...) {
        std::filesystem::rename(backup, destination);
        throw;
    }

    std::error_code error;
    std::filesystem::remove_all(backup, error);
    std::filesystem::remove_all(staging, error);
    std::filesystem::remove_all(packagePath.parent_path(), error);

    if (!launchInstalledApp(destination)) {
        throw std::runtime_error("Neatelle was updated, but macOS could not reopen it.");
    }
}

void checkForUpdatesWorker(bool silent) {
    const auto staging = makeStagingDirectory("Neatelle-update");
    try {
        if (staging.empty()) throw std::runtime_error("Could not create a temporary update folder.");
        const auto release = latestRelease(staging);
        if (!release) throw std::runtime_error("Could not check the latest Neatelle release on GitHub.");

        const std::string installed = currentVersion();
        if (installed.empty()) throw std::runtime_error("Could not read Neatelle's installed version.");
        if (!isNewer(release->tag, installed)) {
            if (!silent) showMessage("Update Neatelle", "Neatelle is already up to date.");
            std::error_code error;
            std::filesystem::remove_all(staging, error);
            std::lock_guard lock(updaterMutex);
            updaterRunning = false;
            return;
        }

        if (release->packageURL.empty()) {
            throw std::runtime_error("The latest Neatelle release does not include a macOS installer package.");
        }

        if (silent && !askUpdatePermission(
                "Update Available",
                "Neatelle " + release->tag + " is available. Would you like to update now?")) {
            std::error_code error;
            std::filesystem::remove_all(staging, error);
            std::lock_guard lock(updaterMutex);
            updaterRunning = false;
            return;
        }

        const auto packagePath = staging / kUpdatePackageName;
        if (!runCommand({"/usr/bin/curl", "--fail", "--location", "--silent", "--show-error",
                         "--proto", "=https", "--tlsv1.2",
                         "--connect-timeout", "20", "--max-time", "300",
                         "--output", packagePath.string(), release->packageURL})) {
            throw std::runtime_error("Could not download the Neatelle update.");
        }

        const auto expanded = staging / "expanded";
        if (!extractPackage(packagePath, expanded)) {
            throw std::runtime_error("Could not unpack the Neatelle update.");
        }

        const auto extracted = extractedAppPath(expanded);
        const std::string newVersion = bundleString(extracted, "CFBundleShortVersionString");
        if (bundleString(extracted, "CFBundleIdentifier") != kBundleIdentifier ||
            newVersion.empty() || !isNewer(newVersion, installed) ||
            normalizedVersion(release->tag) != normalizedVersion(newVersion)) {
            throw std::runtime_error("The downloaded package is not the expected newer Neatelle app.");
        }

        const auto destination = currentAppPath();
        if (destination.empty() || access(destination.parent_path().c_str(), W_OK) != 0) {
            clearQuarantine(packagePath);
            (void)runCommand({"/usr/bin/open", packagePath.string()});
            showMessage(
                "Update Neatelle",
                "Neatelle " + release->tag + " was downloaded. Complete the installer to finish updating.");
            std::lock_guard lock(updaterMutex);
            updaterRunning = false;
            return;
        }

        std::filesystem::remove_all(expanded);
        launchInstaller(packagePath, destination);
        if (kill(getpid(), SIGTERM) != 0) {
            throw std::runtime_error("Could not quit Neatelle to finish installing the update.");
        }
        return;
    } catch (const std::exception &error) {
        if (!silent) showMessage("Update Neatelle", error.what());
        if (!staging.empty()) {
            std::error_code errorCode;
            std::filesystem::remove_all(staging, errorCode);
        }
    }
    std::lock_guard lock(updaterMutex);
    updaterRunning = false;
}

} // namespace

void setUpdateMessageCallback(UpdateMessageCallback callback) {
    messageCallback.store(callback);
}

void setUpdatePromptCallback(UpdatePromptCallback callback) {
    promptCallback.store(callback);
}

void checkForUpdates() {
    {
        std::lock_guard lock(updaterMutex);
        if (updaterRunning) return;
        updaterRunning = true;
    }
    std::thread(checkForUpdatesWorker, false).detach();
}

void checkForUpdatesOnLaunch() {
    {
        std::lock_guard lock(updaterMutex);
        if (updaterRunning) return;
        updaterRunning = true;
    }
    std::thread(checkForUpdatesWorker, true).detach();
}

bool runInstallerIfNeeded(int argc, char **arguments) {
#if defined(__APPLE__) && (argc == 0 || arguments == nullptr)
    int *processArgc = _NSGetArgc();
    char ***processArgv = _NSGetArgv();
    if (processArgc == nullptr || processArgv == nullptr) return false;
    argc = *processArgc;
    arguments = *processArgv;
#endif
    if (argc != 5 || arguments == nullptr ||
        std::strcmp(arguments[1], "--neatelle-install-update") != 0) return false;

    const long oldPID = std::strtol(arguments[4], nullptr, 10);
    if (oldPID <= 0) std::exit(EXIT_FAILURE);
    try {
        installUpdatePackage(arguments[2], arguments[3], static_cast<pid_t>(oldPID));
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

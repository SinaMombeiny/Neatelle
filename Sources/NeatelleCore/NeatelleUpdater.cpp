#include "NeatelleCore.hpp"

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#endif

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstdio>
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
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

namespace NeatelleCore {
namespace {

constexpr char kRepository[] = "SinaMombeiny/Neatelle";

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

struct ReleaseInfo {
    std::string tag;
    std::string pageURL;
};

std::optional<ReleaseInfo> latestRelease(const std::filesystem::path &staging) {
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

    std::string pageURL = jsonStringField(*json, "html_url").value_or("");
    const std::string expectedPrefix = std::string("https://github.com/") + kRepository + "/";
    if (pageURL.rfind(expectedPrefix, 0) != 0) {
        pageURL = expectedPrefix + "releases/latest";
    }
    return ReleaseInfo{*tag, pageURL};
}

std::string currentVersion() {
#if defined(__APPLE__)
    CFURLRef url = CFBundleCopyBundleURL(CFBundleGetMainBundle());
    if (url == nullptr) return {};
    UInt8 path[PATH_MAX]{};
    const bool ok = CFURLGetFileSystemRepresentation(url, true, path, sizeof(path));
    CFRelease(url);
    if (!ok) return {};

    CFURLRef bundleURL = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault, path,
        static_cast<CFIndex>(std::strlen(reinterpret_cast<char *>(path))), true);
    if (bundleURL == nullptr) return {};
    CFBundleRef bundle = CFBundleCreate(kCFAllocatorDefault, bundleURL);
    CFRelease(bundleURL);
    if (bundle == nullptr) return {};

    CFPtr<CFStringRef> keyString(CFStringCreateWithCString(
        kCFAllocatorDefault, "CFBundleShortVersionString", kCFStringEncodingUTF8));
    const std::string value = cfStringValue(CFBundleGetInfoDictionary(bundle), keyString.get());
    CFRelease(bundle);
    return value;
#else
    return {};
#endif
}

void showMessage(const std::string &title, const std::string &message) {
    if (const auto callback = messageCallback.load()) {
        callback(title.c_str(), message.c_str());
        return;
    }
    std::fprintf(stderr, "%s: %s\n", title.c_str(), message.c_str());
}

std::filesystem::path makeStagingDirectory(const std::string &prefix) {
    std::string pattern =
        (std::filesystem::temp_directory_path() / (prefix + "-XXXXXX")).string();
    std::vector<char> mutablePattern(pattern.begin(), pattern.end());
    mutablePattern.push_back('\0');
    char *created = mkdtemp(mutablePattern.data());
    return created ? std::filesystem::path(created) : std::filesystem::path{};
}

void openReleasePage(const std::string &url) {
#if defined(__APPLE__)
    (void)runCommand({"/usr/bin/open", url});
#else
    (void)url;
#endif
}

void checkForUpdatesWorker() {
    const auto staging = makeStagingDirectory("Neatelle-update");
    try {
        if (staging.empty()) throw std::runtime_error("Could not create a temporary update folder.");
        const auto release = latestRelease(staging);
        if (!release) throw std::runtime_error("Could not check the latest Neatelle release on GitHub.");

        const std::string installed = currentVersion();
        if (installed.empty()) throw std::runtime_error("Could not read Neatelle's installed version.");

        if (!isNewer(release->tag, installed)) {
            showMessage("Update Neatelle", "Neatelle is already up to date.");
        } else {
            openReleasePage(release->pageURL);
            showMessage(
                "Update Neatelle",
                "Neatelle " + release->tag + " is available. Opened the release page on GitHub.");
        }
    } catch (const std::exception &error) {
        showMessage("Update Neatelle", error.what());
    }

    if (!staging.empty()) {
        std::error_code error;
        std::filesystem::remove_all(staging, error);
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

} // namespace NeatelleCore

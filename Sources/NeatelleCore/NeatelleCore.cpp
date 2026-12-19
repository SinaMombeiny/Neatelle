#include "NeatelleCore.hpp"

#if defined(__APPLE__)
#include <fcntl.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <ranges>
#include <set>
#include <sstream>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

struct Document {
    std::string title;
    std::string body;
    double fontSize = 0;
};

struct WritingPreferences {
    std::string fontFamily = "STIX Two Text";
    double fontSize = 24;
    double lineSpacing = 6;
    double paragraphSpacing = 3;
    double editorMaxWidth = 760;
    std::string textAlignment = "left";
    std::string appearance = "system";
    bool edgeRevealNotes = true;
    bool codeWordWrap = true;
};

Document document;
std::string currentNoteIdentifier;
long long currentNoteModifiedAt = 0;
std::set<std::string> pinnedNoteIdentifiers;
std::unordered_map<std::string, NeatelleCore::NoteSummaryItem> summaryCache;
WritingPreferences preferences;
std::mutex documentMutex;
std::condition_variable saveCondition;
std::thread autosaveThread;
bool initialized = false;
bool documentDirty = false;
bool preferencesDirty = false;
bool saveScheduled = false;
bool stopAutosave = false;
std::chrono::steady_clock::time_point saveDeadline{};
std::atomic<NeatelleCore::LogCallback> logCallback{nullptr};

constexpr int kLogInfo = 1;
constexpr int kLogWarn = 2;
constexpr int kLogError = 3;

void coreLog(int level, const char *category, const std::string &message) {
    if (auto callback = logCallback.load(std::memory_order_acquire)) {
        callback(level, category, message.c_str());
    }
}

long long currentEpochSeconds() {
    return std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
}

constexpr auto autosaveDelay = std::chrono::milliseconds(800);
constexpr long long kTrashRetentionSeconds = 30LL * 24 * 60 * 60;

bool isValidIdentifier(std::string_view id) {
    if (id.empty()) return false;
    return std::ranges::all_of(id, [](unsigned char c) {
        return std::isalnum(c) || c == '-' || c == '_';
    });
}

std::string jsonEscape(std::string_view value) {
    std::string escaped;
    escaped.reserve(value.size());
    for (unsigned char character : value) {
        switch (character) {
        case '"': escaped += "\\\""; break;
        case '\\': escaped += "\\\\"; break;
        case '\b': escaped += "\\b"; break;
        case '\f': escaped += "\\f"; break;
        case '\n': escaped += "\\n"; break;
        case '\r': escaped += "\\r"; break;
        case '\t': escaped += "\\t"; break;
        default:
            if (character < 0x20) {
                constexpr char hex[] = "0123456789abcdef";
                escaped += "\\u00";
                escaped += hex[character >> 4];
                escaped += hex[character & 0x0f];
            } else {
                escaped += static_cast<char>(character);
            }
        }
    }
    return escaped;
}

std::string jsonUnescape(std::string_view value) {
    std::string result;
    result.reserve(value.size());
    for (size_t index = 0; index < value.size(); ++index) {
        if (value[index] != '\\' || index + 1 >= value.size()) {
            result += value[index];
            continue;
        }
        ++index;
        switch (value[index]) {
        case '"': result += '"'; break;
        case '\\': result += '\\'; break;
        case '/': result += '/'; break;
        case 'b': result += '\b'; break;
        case 'f': result += '\f'; break;
        case 'n': result += '\n'; break;
        case 'r': result += '\r'; break;
        case 't': result += '\t'; break;
        case 'u':
            if (index + 4 < value.size()) {
                unsigned int codepoint = 0;
                const auto *begin = value.data() + index + 1;
                const auto [ptr, ec] = std::from_chars(begin, begin + 4, codepoint, 16);
                if (ec == std::errc{} && ptr == begin + 4) {
                    if (codepoint < 0x80) {
                        result += static_cast<char>(codepoint);
                    } else if (codepoint < 0x800) {
                        result += static_cast<char>(0xc0 | (codepoint >> 6));
                        result += static_cast<char>(0x80 | (codepoint & 0x3f));
                    } else {
                        result += static_cast<char>(0xe0 | (codepoint >> 12));
                        result += static_cast<char>(0x80 | ((codepoint >> 6) & 0x3f));
                        result += static_cast<char>(0x80 | (codepoint & 0x3f));
                    }
                }
                index += 4;
            }
            break;
        default: result += value[index]; break;
        }
    }
    return result;
}

std::string jsonStringValue(std::string_view json, std::string_view key) {
    const std::string needle = "\"" + std::string(key) + "\"";
    size_t keyPosition = json.find(needle);
    if (keyPosition == std::string_view::npos) return {};
    size_t colon = json.find(':', keyPosition + needle.size());
    if (colon == std::string_view::npos) return {};
    size_t openingQuote = json.find('"', colon + 1);
    if (openingQuote == std::string_view::npos) return {};
    size_t closingQuote = openingQuote + 1;
    bool escaped = false;
    for (; closingQuote < json.size(); ++closingQuote) {
        if (json[closingQuote] == '\\' && !escaped) {
            escaped = true;
            continue;
        }
        if (json[closingQuote] == '"' && !escaped) break;
        escaped = false;
    }
    if (closingQuote >= json.size()) return {};
    return jsonUnescape(json.substr(openingQuote + 1, closingQuote - openingQuote - 1));
}

double jsonNumberValue(std::string_view json, std::string_view key, double fallback) {
    const std::string needle = "\"" + std::string(key) + "\"";
    const size_t keyPosition = json.find(needle);
    if (keyPosition == std::string_view::npos) return fallback;
    const size_t colon = json.find(':', keyPosition + needle.size());
    if (colon == std::string_view::npos) return fallback;
    size_t start = colon + 1;
    while (start < json.size() && (json[start] == ' ' || json[start] == '\n' || json[start] == '\r' || json[start] == '\t')) {
        ++start;
    }
    size_t end = start;
    while (end < json.size() && (end - start) < 63) {
        const char ch = json[end];
        if ((ch >= '0' && ch <= '9') || ch == '-' || ch == '+' || ch == '.' || ch == 'e' || ch == 'E') {
            ++end;
        } else {
            break;
        }
    }
    if (end == start) return fallback;
    char buf[64];
    std::memcpy(buf, json.data() + start, end - start);
    buf[end - start] = '\0';
    char *parsedEnd = nullptr;
    const double value = std::strtod(buf, &parsedEnd);
    if (parsedEnd == buf || !std::isfinite(value)) return fallback;
    return value;
}

Document parseDocument(std::string_view json) {
    Document parsed;
    size_t firstObject = json.find('{');
    if (firstObject == std::string_view::npos) return parsed;
    const auto obj = json.substr(firstObject);
    parsed.title = jsonStringValue(obj, "title");
    parsed.body = jsonStringValue(obj, "body");
    const double fs = jsonNumberValue(obj, "fontSize", 0.0);
    parsed.fontSize = fs > 0.0 ? std::clamp(fs, 9.0, 48.0) : 0.0;
    return parsed;
}

std::filesystem::path storageDirectory() {
#if defined(_WIN32)
    if (const char *appData = std::getenv("APPDATA"); appData != nullptr && *appData != '\0') {
        return std::filesystem::path(appData) / "Neatelle";
    }
    if (const char *home = std::getenv("USERPROFILE"); home != nullptr && *home != '\0') {
        return std::filesystem::path(home) / "AppData" / "Roaming" / "Neatelle";
    }
#elif defined(__APPLE__)
    if (const char *home = std::getenv("HOME"); home != nullptr && *home != '\0') {
        const auto iCloudDir = std::filesystem::path(home) / "Library" / "Mobile Documents" / "com~apple~CloudDocs";
        std::error_code error;
        if (std::filesystem::exists(iCloudDir, error)) {
            const auto target = iCloudDir / "Neatelle";
            std::filesystem::create_directories(target, error);
            if (!error) return target;
        }
        return std::filesystem::path(home) / "Library" / "Application Support" / "Neatelle";
    }
#else
    if (const char *xdg = std::getenv("XDG_DATA_HOME"); xdg != nullptr && *xdg == '/') {
        return std::filesystem::path(xdg) / "Neatelle";
    }
    if (const char *home = std::getenv("HOME"); home != nullptr && *home != '\0') {
        return std::filesystem::path(home) / ".local" / "share" / "Neatelle";
    }
#endif
    return std::filesystem::temp_directory_path() / "Neatelle";
}

std::filesystem::path storageFile() { return storageDirectory() / "Document.json"; }
std::filesystem::path notesDirectory() { return storageDirectory() / "Notes"; }
std::filesystem::path noteFile(const std::string &identifier) { return notesDirectory() / (identifier + ".json"); }
std::filesystem::path trashDirectory() { return storageDirectory() / "RecentlyDeleted"; }
std::filesystem::path trashedNoteFile(const std::string &identifier) { return trashDirectory() / (identifier + ".json"); }
std::filesystem::path activeNoteFile() { return storageDirectory() / "ActiveNote.txt"; }
std::filesystem::path pinnedNotesFile() { return storageDirectory() / "PinnedNotes.txt"; }
std::filesystem::path preferencesFile() { return storageDirectory() / "Preferences.json"; }

std::string readFile(const std::filesystem::path &path) {
    std::ifstream stream(path, std::ios::binary);
    if (!stream) return {};
    return std::string(std::istreambuf_iterator<char>(stream), std::istreambuf_iterator<char>());
}

std::string makeNoteIdentifier() {
    static std::atomic<unsigned long long> counter{0};
    const auto tick = std::chrono::high_resolution_clock::now().time_since_epoch().count();
    return "n" + std::to_string(tick) + "-" + std::to_string(counter.fetch_add(1));
}

long long modifiedAt(std::string_view json) {
    return static_cast<long long>(jsonNumberValue(json, "modifiedAt", 0));
}

long long deletedAt(std::string_view json) {
    return static_cast<long long>(jsonNumberValue(json, "deletedAt", 0));
}

std::string stripMarkdownForTitle(std::string line) {
    size_t pos = 0;
    while (pos < line.size() && line[pos] == '#') ++pos;
    if (pos > 0 && pos < line.size() && (line[pos] == ' ' || line[pos] == '\t')) {
        line.erase(0, pos + 1);
    }

    size_t searchPos = 0;
    while (true) {
        size_t openBracket = line.find('[', searchPos);
        if (openBracket == std::string::npos) break;
        size_t closeBracket = line.find(']', openBracket + 1);
        if (closeBracket == std::string::npos) break;
        if (closeBracket + 1 < line.size() && line[closeBracket + 1] == '(') {
            size_t closeParen = line.find(')', closeBracket + 2);
            if (closeParen != std::string::npos) {
                std::string label = line.substr(openBracket + 1, closeBracket - openBracket - 1);
                line.replace(openBracket, closeParen - openBracket + 1, label);
                searchPos = openBracket + label.size();
                continue;
            }
        }
        searchPos = closeBracket + 1;
    }

    for (std::string_view needle : {"**", "__", "~~", "`"}) {
        size_t found = 0;
        while ((found = line.find(needle, found)) != std::string::npos) {
            line.erase(found, needle.size());
        }
    }

    const size_t first = line.find_first_not_of(" \t");
    if (first == std::string::npos) return {};
    line.erase(0, first);
    const size_t last = line.find_last_not_of(" \t");
    line.resize(last + 1);
    return line;
}

std::string noteDisplayTitle(const Document &note) {
    if (!note.title.empty() && note.title != "Untitled") {
        std::string cleaned = stripMarkdownForTitle(note.title);
        if (!cleaned.empty()) {
            if (cleaned.size() > 120) cleaned.resize(120);
            return cleaned;
        }
    }
    const size_t newline = note.body.find_first_of("\r\n");
    std::string firstLine = note.body.substr(0, newline);
    const size_t first = firstLine.find_first_not_of(" \t");
    if (first != std::string::npos) {
        firstLine.erase(0, first);
        const size_t last = firstLine.find_last_not_of(" \t");
        firstLine.resize(last + 1);
        std::string cleaned = stripMarkdownForTitle(firstLine);
        if (!cleaned.empty()) {
            if (cleaned.size() > 120) cleaned.resize(120);
            return cleaned;
        }
    }
    return "New Note";
}

std::string notePreview(std::string_view body) {
    size_t length = std::min<size_t>(body.size(), 180);
    while (length > 0 && length < body.size() &&
           (static_cast<unsigned char>(body[length]) & 0xC0) == 0x80) {
        --length;
    }
    return std::string(body.substr(0, length));
}

void updateSummaryCacheLocked(const std::string &identifier, const Document &doc, long long modified) {
    summaryCache[identifier] = NeatelleCore::NoteSummaryItem{
        identifier,
        noteDisplayTitle(doc),
        notePreview(doc.body),
        modified,
        identifier == currentNoteIdentifier,
        pinnedNoteIdentifiers.contains(identifier)
    };
}

void rebuildSummaryCacheLocked() {
    summaryCache.clear();
    std::error_code error;
    if (std::filesystem::exists(notesDirectory(), error)) {
        for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), error)) {
            if (error || !entry.is_regular_file() || entry.path().extension() != ".json") continue;
            const std::string identifier = entry.path().stem().string();
            const std::string contents = readFile(entry.path());
            const Document note = parseDocument(contents);
            updateSummaryCacheLocked(identifier, note, modifiedAt(contents));
        }
    }
    if (!currentNoteIdentifier.empty()) {
        updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    }
}

bool writeAtomically(const std::filesystem::path &destination, std::string_view contents) {
    std::error_code error;
    std::filesystem::create_directories(destination.parent_path(), error);
    if (error) {
        coreLog(kLogError, "CoreStorage", "create_directories failed: " + error.message());
        return false;
    }

    auto temporary = destination;
    temporary += ".tmp";
#if defined(__APPLE__)
    const int fd = ::open(temporary.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) {
        coreLog(kLogError, "CoreStorage", "Failed opening temp file: " + temporary.string());
        return false;
    }
    size_t written = 0;
    while (written < contents.size()) {
        const ssize_t count = ::write(fd, contents.data() + written, contents.size() - written);
        if (count < 0) {
            if (errno == EINTR) continue;
            const int err = errno;
            ::close(fd);
            std::filesystem::remove(temporary, error);
            coreLog(kLogError, "CoreStorage", "write failed for " + destination.filename().string() + ": " + std::strerror(err));
            return false;
        }
        written += static_cast<size_t>(count);
    }
    if (::fcntl(fd, F_FULLFSYNC) != 0) {
        ::fsync(fd);
    }
    ::close(fd);
#else
    std::ofstream stream(temporary, std::ios::binary | std::ios::trunc);
    if (!stream) {
        coreLog(kLogError, "CoreStorage", "Failed opening temp file: " + temporary.string());
        return false;
    }
    stream.write(contents.data(), static_cast<std::streamsize>(contents.size()));
    stream.flush();
    if (!stream) {
        coreLog(kLogError, "CoreStorage", "Failed writing temp file: " + temporary.string());
        return false;
    }
    stream.close();
#endif
    if (std::rename(temporary.c_str(), destination.c_str()) != 0) {
        const int err = errno;
        std::filesystem::remove(temporary, error);
        coreLog(kLogError, "CoreStorage", "rename failed for " + destination.filename().string() + ": " + std::strerror(err));
        return false;
    }
    return true;
}

void loadPinnedNotesLocked() {
    pinnedNoteIdentifiers.clear();
    std::istringstream lines(readFile(pinnedNotesFile()));
    std::string identifier;
    while (std::getline(lines, identifier)) {
        if (isValidIdentifier(identifier)) {
            pinnedNoteIdentifiers.insert(identifier);
        }
    }
}

bool savePinnedNotesLocked() {
    std::string contents;
    for (const auto &identifier : pinnedNoteIdentifiers) contents += identifier + '\n';
    return writeAtomically(pinnedNotesFile(), contents);
}

void loadPreferencesLocked() {
    const std::string stored = readFile(preferencesFile());
    if (stored.empty()) return;

    const std::string family = jsonStringValue(stored, "fontFamily");
    const std::string alignment = jsonStringValue(stored, "textAlignment");
    const std::string colorScheme = jsonStringValue(stored, "appearance");
    if (!family.empty() && family.size() <= 200) preferences.fontFamily = family;
    if (alignment == "left" || alignment == "center" || alignment == "right" || alignment == "justified") {
        preferences.textAlignment = alignment;
    }
    if (colorScheme == "light" || colorScheme == "dark" || colorScheme == "system") {
        preferences.appearance = colorScheme;
    }
    preferences.edgeRevealNotes = jsonNumberValue(stored, "edgeRevealNotes", preferences.edgeRevealNotes ? 1.0 : 0.0) != 0.0;
    preferences.codeWordWrap = jsonNumberValue(stored, "codeWordWrap", preferences.codeWordWrap ? 1.0 : 0.0) != 0.0;
    preferences.fontSize = std::clamp(jsonNumberValue(stored, "fontSize", preferences.fontSize), 9.0, 48.0);
    preferences.lineSpacing = std::clamp(jsonNumberValue(stored, "lineSpacing", preferences.lineSpacing), 0.0, 16.0);
    preferences.paragraphSpacing = std::clamp(jsonNumberValue(stored, "paragraphSpacing", preferences.paragraphSpacing), 0.0, 40.0);
    preferences.editorMaxWidth = std::clamp(jsonNumberValue(stored, "editorMaxWidth", preferences.editorMaxWidth), 440.0, 1600.0);
}

void purgeExpiredTrashLocked() {
    std::error_code error;
    if (!std::filesystem::exists(trashDirectory(), error)) return;
    const long long now = currentEpochSeconds();
    std::vector<std::filesystem::path> expired;
    for (const auto &entry : std::filesystem::directory_iterator(trashDirectory(), error)) {
        if (error) break;
        if (!entry.is_regular_file() || entry.path().extension() != ".json") continue;
        const std::string contents = readFile(entry.path());
        const long long deleted = deletedAt(contents);
        if (deleted > 0 && (now - deleted) >= kTrashRetentionSeconds) {
            expired.push_back(entry.path());
        }
    }
    for (const auto &path : expired) {
        std::filesystem::remove(path, error);
    }
}

std::string serializeDocumentJSON(const Document &doc, long long modifiedSeconds) {
    std::string json = "{\"title\":\"" + jsonEscape(doc.title) +
        "\",\"body\":\"" + jsonEscape(doc.body) +
        "\",\"modifiedAt\":" + std::to_string(modifiedSeconds);
    if (doc.fontSize > 0.0) {
        json += ",\"fontSize\":" + std::to_string(doc.fontSize);
    }
    json += '}';
    return json;
}

bool saveDocumentLocked() {
    if (!documentDirty) return true;
    const long long seconds = currentNoteModifiedAt > 0 ? currentNoteModifiedAt : currentEpochSeconds();
    currentNoteModifiedAt = seconds;
    const std::string json = serializeDocumentJSON(document, seconds);
    if (currentNoteIdentifier.empty()) return false;
    std::error_code error;
    std::filesystem::create_directories(notesDirectory(), error);
    if (error || !writeAtomically(noteFile(currentNoteIdentifier), json)) return false;
    if (!writeAtomically(storageFile(), json)) return false;
    if (!writeAtomically(activeNoteFile(), currentNoteIdentifier)) return false;
    documentDirty = false;
    return true;
}

bool savePreferencesLocked() {
    if (!preferencesDirty) return true;
    const std::string json = "{\"fontFamily\":\"" + jsonEscape(preferences.fontFamily) +
        "\",\"fontSize\":" + std::to_string(preferences.fontSize) +
        ",\"lineSpacing\":" + std::to_string(preferences.lineSpacing) +
        ",\"paragraphSpacing\":" + std::to_string(preferences.paragraphSpacing) +
        ",\"editorMaxWidth\":" + std::to_string(preferences.editorMaxWidth) +
        ",\"textAlignment\":\"" + jsonEscape(preferences.textAlignment) +
        "\",\"appearance\":\"" + jsonEscape(preferences.appearance) +
        "\",\"edgeRevealNotes\":" + (preferences.edgeRevealNotes ? "1" : "0") +
        ",\"codeWordWrap\":" + (preferences.codeWordWrap ? "1" : "0") + "}";
    if (!writeAtomically(preferencesFile(), json)) return false;
    preferencesDirty = false;
    return true;
}

bool saveDirtyLocked() {
    const bool documentSaved = saveDocumentLocked();
    const bool preferencesSaved = savePreferencesLocked();
    return documentSaved && preferencesSaved;
}

void autosaveWorker() {
    std::unique_lock lock(documentMutex);
    while (true) {
        saveCondition.wait(lock, [] { return stopAutosave || saveScheduled; });
        if (stopAutosave) {
            saveDirtyLocked();
            return;
        }

        const auto deadline = saveDeadline;
        const bool interrupted = saveCondition.wait_until(lock, deadline, [deadline] {
            return stopAutosave || saveDeadline != deadline;
        });
        if (stopAutosave) {
            saveDirtyLocked();
            return;
        }
        if (interrupted) continue;

        saveScheduled = false;
        if (!saveDirtyLocked()) {
            coreLog(kLogWarn, "CoreAutosave", "Autosave failed; retrying");
            saveScheduled = true;
            saveDeadline = std::chrono::steady_clock::now() + autosaveDelay;
        }
    }
}

struct AutosaveWorkerCleanup {
    ~AutosaveWorkerCleanup() {
        {
            std::lock_guard lock(documentMutex);
            stopAutosave = true;
        }
        saveCondition.notify_one();
        if (autosaveThread.joinable()) autosaveThread.join();
    }
} autosaveWorkerCleanup;

void scheduleSaveLocked() {
    saveScheduled = true;
    saveDeadline = std::chrono::steady_clock::now() + autosaveDelay;
    saveCondition.notify_one();
}

} // namespace

namespace NeatelleCore {

void setLogCallback(LogCallback callback) {
    logCallback.store(callback, std::memory_order_release);
}

void initialize() {
    std::lock_guard<std::mutex> lock(documentMutex);
    if (initialized) return;

    document = Document{};
    preferences = WritingPreferences{};
    summaryCache.clear();
    documentDirty = false;
    preferencesDirty = false;
    saveScheduled = false;

#if defined(__APPLE__)
    if (const char *home = std::getenv("HOME"); home != nullptr && *home != '\0') {
        const auto localDir = std::filesystem::path(home) / "Library" / "Application Support" / "Neatelle";
        const auto activeDir = storageDirectory();
        if (activeDir != localDir && std::filesystem::exists(localDir / "Notes")) {
            std::error_code copyErr;
            bool hasICloudNotes = false;
            if (std::filesystem::exists(notesDirectory(), copyErr)) {
                for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), copyErr)) {
                    if (!copyErr && entry.is_regular_file() && entry.path().extension() == ".json") {
                        hasICloudNotes = true;
                        break;
                    }
                }
            }
            if (!hasICloudNotes) {
                std::filesystem::copy(localDir, activeDir,
                    std::filesystem::copy_options::recursive | std::filesystem::copy_options::skip_existing, copyErr);
            }
        }
    }
#endif

    loadPinnedNotesLocked();
    initialized = true;
    stopAutosave = false;
    autosaveThread = std::thread(autosaveWorker);

    std::error_code directoryError;
    std::filesystem::create_directories(notesDirectory(), directoryError);
    std::vector<std::filesystem::path> notePaths;
    if (!directoryError) {
        for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), directoryError)) {
            if (directoryError) break;
            if (entry.is_regular_file() && entry.path().extension() == ".json") {
                notePaths.push_back(entry.path());
            }
        }
    }

    currentNoteIdentifier = readFile(activeNoteFile());
    if (!currentNoteIdentifier.empty() && !std::filesystem::exists(noteFile(currentNoteIdentifier))) {
        currentNoteIdentifier.clear();
    }
    if (!currentNoteIdentifier.empty()) {
        const std::string contents = readFile(noteFile(currentNoteIdentifier));
        document = parseDocument(contents);
        currentNoteModifiedAt = modifiedAt(contents);
    } else if (!notePaths.empty()) {
        const auto selected = std::ranges::max_element(notePaths, [](const auto &left, const auto &right) {
            return modifiedAt(readFile(left)) < modifiedAt(readFile(right));
        });
        currentNoteIdentifier = selected->stem().string();
        const std::string contents = readFile(*selected);
        document = parseDocument(contents);
        currentNoteModifiedAt = modifiedAt(contents);
        writeAtomically(activeNoteFile(), currentNoteIdentifier);
    } else {
        std::string stored = readFile(storageFile());
        if (!stored.empty()) {
            document = parseDocument(stored);
            currentNoteModifiedAt = modifiedAt(stored);
        }
        if (currentNoteModifiedAt <= 0) currentNoteModifiedAt = currentEpochSeconds();
        currentNoteIdentifier = makeNoteIdentifier();
        documentDirty = true;
        scheduleSaveLocked();
        saveDocumentLocked();
    }

    purgeExpiredTrashLocked();
    loadPreferencesLocked();
    rebuildSummaryCacheLocked();
    coreLog(kLogInfo, "Core", "Initialized (notes=" + std::to_string(summaryCache.size()) + ", active=" + currentNoteIdentifier + ")");
}

std::string titleString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return document.title;
}

std::string bodyString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return document.body;
}

std::vector<NoteSummaryItem> notesList() {
    std::lock_guard<std::mutex> lock(documentMutex);
    std::vector<NoteSummaryItem> summaries;
    summaries.reserve(summaryCache.size());
    for (auto &[id, item] : summaryCache) {
        item.active = (id == currentNoteIdentifier);
        item.pinned = pinnedNoteIdentifiers.contains(id);
        summaries.push_back(item);
    }
    std::ranges::sort(summaries, [](const NoteSummaryItem &left, const NoteSummaryItem &right) {
        if (left.pinned != right.pinned) return left.pinned;
        if (left.modifiedAt != right.modifiedAt) return left.modifiedAt > right.modifiedAt;
        return left.title < right.title;
    });
    return summaries;
}

std::string activeNoteIdString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return currentNoteIdentifier;
}

std::string createNoteString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    if (!saveDirtyLocked()) {
        coreLog(kLogError, "Core", "createNote aborted: failed to save active note");
        return {};
    }
    currentNoteIdentifier = makeNoteIdentifier();
    document = Document{};
    currentNoteModifiedAt = currentEpochSeconds();
    documentDirty = true;
    writeAtomically(activeNoteFile(), currentNoteIdentifier);
    scheduleSaveLocked();
    saveDocumentLocked();
    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    coreLog(kLogInfo, "Core", "Created note " + currentNoteIdentifier);
    return currentNoteIdentifier;
}

bool selectNote(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (identifier == currentNoteIdentifier) return true;
    if (!saveDirtyLocked()) {
        coreLog(kLogError, "Core", "selectNote(" + identifier + ") aborted: failed to save dirty state");
        return false;
    }
    const std::string contents = readFile(noteFile(identifier));
    if (contents.empty()) {
        coreLog(kLogWarn, "Core", "selectNote(" + identifier + ") failed: note file missing or empty");
        return false;
    }
    document = parseDocument(contents);
    currentNoteIdentifier = identifier;
    currentNoteModifiedAt = modifiedAt(contents);
    documentDirty = false;
    writeAtomically(activeNoteFile(), currentNoteIdentifier);
    writeAtomically(storageFile(), contents);
    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    return true;
}

bool setNotePinned(const std::string &identifier, bool pinned) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (identifier != currentNoteIdentifier && !std::filesystem::exists(noteFile(identifier))) return false;
    const bool wasPinned = pinnedNoteIdentifiers.contains(identifier);
    if (wasPinned == pinned) return true;
    if (pinned) pinnedNoteIdentifiers.insert(identifier);
    else pinnedNoteIdentifiers.erase(identifier);
    if (!savePinnedNotesLocked()) {
        if (wasPinned) pinnedNoteIdentifiers.insert(identifier);
        else pinnedNoteIdentifiers.erase(identifier);
        return false;
    }
    if (auto it = summaryCache.find(identifier); it != summaryCache.end()) {
        it->second.pinned = pinned;
    }
    return true;
}

bool renameNote(const std::string &identifier, const std::string &newTitle) {
    if (!isValidIdentifier(identifier)) return false;
    std::string trimmed = newTitle;
    const size_t first = trimmed.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return false;
    trimmed.erase(0, first);
    const size_t last = trimmed.find_last_not_of(" \t\r\n");
    trimmed.resize(last + 1);
    if (trimmed.size() > 120) trimmed.resize(120);

    std::lock_guard<std::mutex> lock(documentMutex);
    if (identifier == currentNoteIdentifier) {
        document.title = trimmed;
        currentNoteModifiedAt = currentEpochSeconds();
        documentDirty = true;
        updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
        return saveDocumentLocked();
    }

    const std::string contents = readFile(noteFile(identifier));
    if (contents.empty()) return false;
    Document target = parseDocument(contents);
    target.title = trimmed;
    const long long seconds = currentEpochSeconds();
    const std::string updatedJson = serializeDocumentJSON(target, seconds);
    if (!writeAtomically(noteFile(identifier), updatedJson)) return false;
    updateSummaryCacheLocked(identifier, target, seconds);
    return true;
}

bool deleteNote(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (!saveDirtyLocked()) return false;
    const auto deletedPath = noteFile(identifier);
    if (!std::filesystem::exists(deletedPath)) return false;

    const std::string contents = readFile(deletedPath);
    const Document note = parseDocument(contents);
    const long long modified = modifiedAt(contents);
    const long long deleted = currentEpochSeconds();
    std::string trashedJson = "{\"title\":\"" + jsonEscape(note.title) +
        "\",\"body\":\"" + jsonEscape(note.body) +
        "\",\"modifiedAt\":" + std::to_string(modified) +
        ",\"deletedAt\":" + std::to_string(deleted);
    if (note.fontSize > 0.0) {
        trashedJson += ",\"fontSize\":" + std::to_string(note.fontSize);
    }
    trashedJson += '}';

    std::error_code error;
    std::filesystem::create_directories(trashDirectory(), error);
    if (error || !writeAtomically(trashedNoteFile(identifier), trashedJson)) {
        return false;
    }

    const bool wasPinned = pinnedNoteIdentifiers.erase(identifier) > 0;
    if (wasPinned) savePinnedNotesLocked();

    if (!std::filesystem::remove(deletedPath, error) || error) {
        std::filesystem::remove(trashedNoteFile(identifier), error);
        if (wasPinned) { pinnedNoteIdentifiers.insert(identifier); savePinnedNotesLocked(); }
        return false;
    }
    summaryCache.erase(identifier);

    if (identifier == currentNoteIdentifier) {
        std::vector<std::filesystem::path> remaining;
        error.clear();
        if (std::filesystem::exists(notesDirectory(), error)) {
            for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), error)) {
                if (error) break;
                if (entry.is_regular_file() && entry.path().extension() == ".json") remaining.push_back(entry.path());
            }
        }
        if (!remaining.empty()) {
            const auto next = std::ranges::max_element(remaining, [](const auto &left, const auto &right) {
                return modifiedAt(readFile(left)) < modifiedAt(readFile(right));
            });
            currentNoteIdentifier = next->stem().string();
            const std::string nextContents = readFile(*next);
            document = parseDocument(nextContents);
            currentNoteModifiedAt = modifiedAt(nextContents);
            documentDirty = false;
            writeAtomically(activeNoteFile(), currentNoteIdentifier);
            writeAtomically(storageFile(), nextContents);
        } else {
            currentNoteIdentifier = makeNoteIdentifier();
            document = Document{};
            currentNoteModifiedAt = currentEpochSeconds();
            documentDirty = true;
            writeAtomically(activeNoteFile(), currentNoteIdentifier);
            scheduleSaveLocked();
            saveDocumentLocked();
        }
        updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    }
    return true;
}

std::vector<DeletedNoteSummaryItem> deletedNotesList() {
    std::lock_guard<std::mutex> lock(documentMutex);
    purgeExpiredTrashLocked();

    std::vector<DeletedNoteSummaryItem> items;
    std::error_code error;
    if (std::filesystem::exists(trashDirectory(), error)) {
        for (const auto &entry : std::filesystem::directory_iterator(trashDirectory(), error)) {
            if (error || !entry.is_regular_file() || entry.path().extension() != ".json") continue;
            const std::string identifier = entry.path().stem().string();
            const std::string contents = readFile(entry.path());
            if (contents.empty()) continue;
            const Document note = parseDocument(contents);
            items.push_back({identifier, noteDisplayTitle(note), notePreview(note.body),
                             modifiedAt(contents), deletedAt(contents)});
        }
    }
    std::ranges::sort(items, [](const DeletedNoteSummaryItem &left, const DeletedNoteSummaryItem &right) {
        return left.deletedAt > right.deletedAt;
    });
    return items;
}

std::string deletedNoteBodyString(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return {};
    std::lock_guard<std::mutex> lock(documentMutex);
    const auto trashedPath = trashedNoteFile(identifier);
    std::error_code error;
    if (!std::filesystem::exists(trashedPath, error)) return {};
    const std::string contents = readFile(trashedPath);
    if (contents.empty()) return {};
    return parseDocument(contents).body;
}

bool restoreNote(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (!saveDirtyLocked()) return false;
    const auto trashedPath = trashedNoteFile(identifier);
    if (!std::filesystem::exists(trashedPath)) return false;
    const std::string contents = readFile(trashedPath);
    if (contents.empty()) return false;
    const Document note = parseDocument(contents);
    const long long modified = modifiedAt(contents) > 0 ? modifiedAt(contents) : currentEpochSeconds();
    const std::string restoredJson = serializeDocumentJSON(note, modified);
    std::error_code error;
    std::filesystem::create_directories(notesDirectory(), error);
    if (error || !writeAtomically(noteFile(identifier), restoredJson)) return false;
    std::filesystem::remove(trashedPath, error);
    document = note;
    currentNoteIdentifier = identifier;
    currentNoteModifiedAt = modified;
    documentDirty = false;
    writeAtomically(activeNoteFile(), currentNoteIdentifier);
    writeAtomically(storageFile(), restoredJson);
    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    return true;
}

bool permanentlyDeleteNote(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    std::error_code error;
    const auto trashedPath = trashedNoteFile(identifier);
    if (!std::filesystem::exists(trashedPath)) return false;
    return std::filesystem::remove(trashedPath, error) && !error;
}

std::int32_t trashDaysRemaining(std::int64_t deletedAt, std::int64_t now) {
    if (deletedAt <= 0) return 30;
    const std::int64_t elapsed = std::max<std::int64_t>(0, now - deletedAt);
    constexpr std::int64_t retentionSeconds = 30 * 24 * 60 * 60;
    const std::int64_t remaining = std::max<std::int64_t>(0, retentionSeconds - elapsed);
    const auto days = static_cast<std::int32_t>((remaining + 86'399) / 86'400); // ceil
    return std::clamp<std::int32_t>(days, 1, 30);
}

void setTitle(const std::string &value) {
    std::lock_guard<std::mutex> lock(documentMutex);
    if (document.title == value) return;
    document.title = value;
    currentNoteModifiedAt = currentEpochSeconds();
    documentDirty = true;
    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    scheduleSaveLocked();
}

void setBody(const std::string &value) {
    std::lock_guard<std::mutex> lock(documentMutex);
    if (document.body == value) return;
    document.body = value;
    currentNoteModifiedAt = currentEpochSeconds();
    documentDirty = true;
    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    scheduleSaveLocked();
}

double noteFontSize() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return document.fontSize > 0.0 ? document.fontSize : 0.0;
}

void setNoteFontSize(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    const double updated = value <= 0.0 ? 0.0 : std::clamp(value, 9.0, 48.0);
    if (document.fontSize == updated) return;
    document.fontSize = updated;
    documentDirty = true;
    scheduleSaveLocked();
}

void save() {
    std::lock_guard<std::mutex> lock(documentMutex);
    saveScheduled = false;
    saveDirtyLocked();
}

void shutdown() {
    {
        std::lock_guard<std::mutex> lock(documentMutex);
        if (!autosaveThread.joinable()) {
            saveDirtyLocked();
            initialized = false;
            coreLog(kLogInfo, "Core", "Shutdown complete");
            return;
        }
        stopAutosave = true;
    }
    saveCondition.notify_one();
    autosaveThread.join();
    std::lock_guard<std::mutex> lock(documentMutex);
    initialized = false;
    coreLog(kLogInfo, "Core", "Shutdown complete");
}

std::string fontFamilyString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.fontFamily;
}

double fontSize() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.fontSize;
}

double lineSpacing() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.lineSpacing;
}

double paragraphSpacing() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.paragraphSpacing;
}

double editorMaxWidth() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.editorMaxWidth;
}

std::string textAlignmentString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.textAlignment;
}

std::string appearanceString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.appearance;
}

void setFontFamily(const std::string &value) {
    if (value.empty() || value.size() > 200) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.fontFamily == value) return;
    preferences.fontFamily = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

void setFontSize(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    value = std::clamp(value, 9.0, 48.0);
    if (preferences.fontSize == value) return;
    preferences.fontSize = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

void setLineSpacing(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    value = std::clamp(value, 0.0, 16.0);
    if (preferences.lineSpacing == value) return;
    preferences.lineSpacing = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

void setParagraphSpacing(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    value = std::clamp(value, 0.0, 40.0);
    if (preferences.paragraphSpacing == value) return;
    preferences.paragraphSpacing = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

void setEditorMaxWidth(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    value = std::clamp(value, 440.0, 1600.0);
    if (preferences.editorMaxWidth == value) return;
    preferences.editorMaxWidth = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

void setTextAlignment(const std::string &value) {
    if (value != "left" && value != "center" && value != "right" && value != "justified") return;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.textAlignment == value) return;
    preferences.textAlignment = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

void setAppearance(const std::string &value) {
    if (value != "light" && value != "dark" && value != "system") return;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.appearance == value) return;
    preferences.appearance = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

bool edgeRevealNotesEnabled() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.edgeRevealNotes;
}

void setEdgeRevealNotes(bool value) {
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.edgeRevealNotes == value) return;
    preferences.edgeRevealNotes = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

bool codeWordWrapEnabled() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return preferences.codeWordWrap;
}

void setCodeWordWrap(bool value) {
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.codeWordWrap == value) return;
    preferences.codeWordWrap = value;
    preferencesDirty = true;
    scheduleSaveLocked();
}

void resetWritingPreferences() {
    std::lock_guard<std::mutex> lock(documentMutex);
    const WritingPreferences defaults;
    if (preferences.fontFamily == defaults.fontFamily &&
        preferences.fontSize == defaults.fontSize &&
        preferences.lineSpacing == defaults.lineSpacing &&
        preferences.paragraphSpacing == defaults.paragraphSpacing &&
        preferences.editorMaxWidth == defaults.editorMaxWidth &&
        preferences.textAlignment == defaults.textAlignment &&
        preferences.appearance == defaults.appearance &&
        preferences.codeWordWrap == defaults.codeWordWrap) return;
    preferences = defaults;
    preferencesDirty = true;
    scheduleSaveLocked();
}

DiagnosticsSnapshot diagnostics() {
    DiagnosticsSnapshot result;
    result.hotThreadSummary = "Normal";

    {
        std::lock_guard<std::mutex> lock(documentMutex);
        result.pinnedCount = pinnedNoteIdentifiers.size();
        result.activeNoteBytes = document.body.size();
        result.autosavePending = documentDirty || preferencesDirty || saveScheduled;

        std::error_code error;
        if (std::filesystem::exists(notesDirectory(), error)) {
            for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), error)) {
                if (error) break;
                if (!entry.is_regular_file() || entry.path().extension() != ".json") continue;
                ++result.notesCount;
                result.totalNotesBytes += static_cast<size_t>(entry.file_size(error));
                error.clear();
            }
        }
        if (std::filesystem::exists(trashDirectory(), error)) {
            for (const auto &entry : std::filesystem::directory_iterator(trashDirectory(), error)) {
                if (error) break;
                if (!entry.is_regular_file() || entry.path().extension() != ".json") continue;
                ++result.deletedNotesCount;
                result.trashBytes += static_cast<size_t>(entry.file_size(error));
                error.clear();
            }
        }
    }

#if defined(__APPLE__)
    constexpr double kMB = 1024.0 * 1024.0;
    malloc_statistics_t mallocStats{};
    malloc_zone_statistics(nullptr, &mallocStats);
    result.appHeapMB = static_cast<double>(mallocStats.size_in_use) / kMB;

    const task_t task = mach_task_self();
    task_vm_info_data_t vmInfo{};
    mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
    if (task_info(task, TASK_VM_INFO, reinterpret_cast<task_info_t>(&vmInfo), &vmCount) == KERN_SUCCESS) {
        result.footprintMB = static_cast<double>(vmInfo.phys_footprint) / kMB;
        result.residentMB = static_cast<double>(vmInfo.resident_size) / kMB;
        result.internalMB = static_cast<double>(vmInfo.internal) / kMB;
        result.externalMB = static_cast<double>(vmInfo.external) / kMB;
        result.compressedMB = static_cast<double>(vmInfo.compressed) / kMB;
        result.reusableMB = static_cast<double>(vmInfo.reusable) / kMB;
    }

    thread_act_array_t threadList = nullptr;
    mach_msg_type_number_t count = 0;
    if (task_threads(task, &threadList, &count) == KERN_SUCCESS && threadList != nullptr) {
        result.threadCount = static_cast<int>(count);
        double hottestCPU = 0.0;
        int hottestIndex = -1;
        for (mach_msg_type_number_t i = 0; i < count; ++i) {
            thread_basic_info_data_t info{};
            mach_msg_type_number_t infoCount = THREAD_BASIC_INFO_COUNT;
            if (thread_info(threadList[i], THREAD_BASIC_INFO, reinterpret_cast<thread_info_t>(&info), &infoCount) == KERN_SUCCESS) {
                if ((info.flags & TH_FLAGS_IDLE) == 0) {
                    const double cpu = (static_cast<double>(info.cpu_usage) / static_cast<double>(TH_USAGE_SCALE)) * 100.0;
                    result.totalCPU += cpu;
                    if (cpu > hottestCPU) {
                        hottestCPU = cpu;
                        hottestIndex = static_cast<int>(i);
                    }
                }
            }
            // task_threads hands back a send right per thread; dropping only the
            // array leaked one port per thread on every 1.5 s metrics poll.
            mach_port_deallocate(task, threadList[i]);
        }
        vm_deallocate(task, reinterpret_cast<vm_address_t>(threadList), static_cast<vm_size_t>(count) * sizeof(thread_t));
        if (hottestCPU >= 25.0 && hottestIndex >= 0) {
            char buf[64];
            std::snprintf(buf, sizeof(buf), "%s (%.1f%%)",
                          hottestIndex == 0 ? "Main thread" : ("Thread #" + std::to_string(hottestIndex)).c_str(),
                          hottestCPU);
            result.hotThreadSummary = buf;
        }
    }
#endif

    return result;
}

} // namespace NeatelleCore

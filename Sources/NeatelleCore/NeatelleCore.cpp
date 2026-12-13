#include "NeatelleCore.hpp"
#include "Crypto.hpp"

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <fcntl.h>
#include <unistd.h>
#endif

#include <chrono>
#include <condition_variable>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <optional>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

struct Document {
    std::string title;
    std::string body;
};

struct WritingPreferences {
    std::string fontFamily = "Menlo";
    double fontSize = 15;
    double lineSpacing = 4;
    double paragraphSpacing = 8;
    double editorMaxWidth = 760;
    std::string textAlignment = "left";
    std::string appearance = "dark";
};

Document document;
std::string currentNoteIdentifier;
long long currentNoteModifiedAt = 0;
std::set<std::string> pinnedNoteIdentifiers;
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
std::optional<NeatelleCrypto::Key> masterKey;
std::atomic<NeatelleCore::LogCallback> logCallback{nullptr};

constexpr int kLogDebug = 0;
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

std::string jsonEscape(const std::string &value) {
    std::string escaped;
    escaped.reserve(value.size());
    for (unsigned char character : value) {
        switch (character) {
        case '"':
            escaped += "\\\"";
            break;
        case '\\':
            escaped += "\\\\";
            break;
        case '\b':
            escaped += "\\b";
            break;
        case '\f':
            escaped += "\\f";
            break;
        case '\n':
            escaped += "\\n";
            break;
        case '\r':
            escaped += "\\r";
            break;
        case '\t':
            escaped += "\\t";
            break;
        default:
            if (character < 0x20) {
                char buffer[7];
                std::snprintf(buffer, sizeof(buffer), "\\u%04x", character);
                escaped += buffer;
            } else {
                escaped += static_cast<char>(character);
            }
        }
    }
    return escaped;
}

std::string jsonUnescape(const std::string &value) {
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
                char encoded[5] = {
                    value[index + 1], value[index + 2],
                    value[index + 3], value[index + 4], '\0'
                };
                unsigned int codepoint = 0;
                if (std::sscanf(encoded, "%x", &codepoint) == 1) {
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

std::string jsonStringValue(const std::string &json, const std::string &key) {
    const std::string needle = "\"" + key + "\"";
    size_t keyPosition = json.find(needle);
    if (keyPosition == std::string::npos) {
        return {};
    }
    size_t colon = json.find(':', keyPosition + needle.size());
    if (colon == std::string::npos) {
        return {};
    }
    size_t openingQuote = json.find('"', colon + 1);
    if (openingQuote == std::string::npos) {
        return {};
    }
    size_t closingQuote = openingQuote + 1;
    bool escaped = false;
    for (; closingQuote < json.size(); ++closingQuote) {
        if (json[closingQuote] == '\\' && !escaped) {
            escaped = true;
            continue;
        }
        if (json[closingQuote] == '"' && !escaped) {
            break;
        }
        escaped = false;
    }
    if (closingQuote >= json.size()) {
        return {};
    }
    return jsonUnescape(json.substr(openingQuote + 1, closingQuote - openingQuote - 1));
}

Document parseDocument(const std::string &json) {
    Document parsed;
    size_t firstObject = json.find('{');
    if (firstObject == std::string::npos) {
        return parsed;
    }
    std::string title = jsonStringValue(json.substr(firstObject), "title");
    std::string body = jsonStringValue(json.substr(firstObject), "body");
    parsed.title = title;
    parsed.body = body;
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

std::filesystem::path storageFile() {
    return storageDirectory() / "Document.json";
}

std::filesystem::path notesDirectory() {
    return storageDirectory() / "Notes";
}

std::filesystem::path noteFile(const std::string &identifier) {
    return notesDirectory() / (identifier + ".json");
}

std::filesystem::path trashDirectory() {
    return storageDirectory() / "RecentlyDeleted";
}

std::filesystem::path trashedNoteFile(const std::string &identifier) {
    return trashDirectory() / (identifier + ".json");
}

std::filesystem::path activeNoteFile() {
    return storageDirectory() / "ActiveNote.txt";
}

std::filesystem::path pinnedNotesFile() {
    return storageDirectory() / "PinnedNotes.txt";
}

std::filesystem::path legacyStorageFile() {
    return storageDirectory().parent_path() / "SNote" / "Document.json";
}

std::filesystem::path preferencesFile() {
    return storageDirectory() / "Preferences.json";
}

std::string readFile(const std::filesystem::path &path) {
    std::ifstream stream(path, std::ios::binary);
    if (!stream) {
        return {};
    }
    return std::string(std::istreambuf_iterator<char>(stream), std::istreambuf_iterator<char>());
}

std::string readDecrypted(const std::filesystem::path &path) {
    const std::string raw = readFile(path);
    if (raw.empty()) {
        return {};
    }
    if (NeatelleCrypto::isEncryptedEnvelope(raw)) {
        if (!masterKey) {
            coreLog(kLogError, "Crypto", "Missing master key while reading " + path.filename().string());
            return {};
        }
        auto decrypted = NeatelleCrypto::decrypt(raw, *masterKey);
        if (!decrypted) {
            coreLog(kLogError, "Crypto", "Decryption failed for " + path.filename().string());
            return {};
        }
        return *decrypted;
    }
    return raw;
}

bool loadLegacyPreference() {
#if defined(__APPLE__)
    CFPropertyListRef value = CFPreferencesCopyAppValue(
        CFSTR("SNote.notes"), kCFPreferencesCurrentApplication);
    if (value == nullptr) return false;
    bool loaded = false;
    if (CFGetTypeID(value) == CFDataGetTypeID()) {
        auto data = static_cast<CFDataRef>(value);
        const UInt8 *bytes = CFDataGetBytePtr(data);
        const CFIndex length = CFDataGetLength(data);
        if (bytes != nullptr && length > 0) {
            document = parseDocument(std::string(
                reinterpret_cast<const char *>(bytes), static_cast<size_t>(length)));
            loaded = true;
        }
    }
    CFRelease(value);
    return loaded;
#else
    return false;
#endif
}

double jsonNumberValue(const std::string &json, const std::string &key, double fallback) {
    const std::string needle = "\"" + key + "\"";
    const size_t keyPosition = json.find(needle);
    if (keyPosition == std::string::npos) return fallback;
    const size_t colon = json.find(':', keyPosition + needle.size());
    if (colon == std::string::npos) return fallback;
    const char *start = json.c_str() + colon + 1;
    while (*start == ' ' || *start == '\n' || *start == '\r' || *start == '\t') ++start;
    char *end = nullptr;
    const double value = std::strtod(start, &end);
    return end == start || !std::isfinite(value) ? fallback : value;
}

std::string makeNoteIdentifier() {
    static std::atomic<unsigned long long> counter{0};
    const auto tick = std::chrono::high_resolution_clock::now().time_since_epoch().count();
    return "n" + std::to_string(tick) + "-" + std::to_string(counter.fetch_add(1));
}

long long modifiedAt(const std::string &json) {
    return static_cast<long long>(jsonNumberValue(json, "modifiedAt", 0));
}

long long deletedAt(const std::string &json) {
    return static_cast<long long>(jsonNumberValue(json, "deletedAt", 0));
}

std::string stripMarkdownForTitle(std::string line) {
    // Strip leading heading markers (#, ##, ###, etc.)
    size_t pos = 0;
    while (pos < line.size() && line[pos] == '#') ++pos;
    if (pos > 0 && pos < line.size() && (line[pos] == ' ' || line[pos] == '\t')) {
        line.erase(0, pos + 1);
    }

    // Convert [label](url) -> label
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

    // Strip inline formatting markers: **, __, ~~, `
    const char *tokens[] = {"**", "__", "~~", "`"};
    for (const char *token : tokens) {
        const std::string needle(token);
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
    if (!note.title.empty() && note.title != "Untitled") {
        std::string cleaned = stripMarkdownForTitle(note.title);
        if (!cleaned.empty()) return cleaned;
    }
    return "New Note";
}

std::string notePreview(const std::string &body) {
    size_t length = std::min<size_t>(body.size(), 180);
    while (length > 0 && length < body.size() &&
           (static_cast<unsigned char>(body[length]) & 0xC0) == 0x80) {
        --length;
    }
    return body.substr(0, length);
}

struct NoteSummary {
    std::string identifier;
    std::string title;
    std::string preview;
    long long modified = 0;
    bool active = false;
    bool pinned = false;
};

bool writeAtomically(const std::filesystem::path &destination, const std::string &contents);

std::vector<NoteSummary> noteSummariesLocked() {
    std::vector<NoteSummary> summaries;
    std::error_code error;
    if (std::filesystem::exists(notesDirectory(), error)) {
        for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), error)) {
            if (error || !entry.is_regular_file() || entry.path().extension() != ".json") continue;
            const std::string identifier = entry.path().stem().string();
            const bool isCurrentDirty = (identifier == currentNoteIdentifier && documentDirty);
            const std::string contents = isCurrentDirty ? std::string{} : readDecrypted(entry.path());
            const Document note = isCurrentDirty ? document : parseDocument(contents);
            const long long modified = isCurrentDirty ? currentNoteModifiedAt : modifiedAt(contents);
            summaries.push_back({identifier, noteDisplayTitle(note), notePreview(note.body),
                                 modified, identifier == currentNoteIdentifier,
                                 pinnedNoteIdentifiers.contains(identifier)});
        }
    }
    if (!currentNoteIdentifier.empty() &&
        std::none_of(summaries.begin(), summaries.end(), [](const NoteSummary &summary) {
            return summary.active;
        })) {
        summaries.push_back({currentNoteIdentifier, noteDisplayTitle(document),
                             notePreview(document.body), currentNoteModifiedAt, true,
                             pinnedNoteIdentifiers.contains(currentNoteIdentifier)});
    }
    std::sort(summaries.begin(), summaries.end(), [](const NoteSummary &left, const NoteSummary &right) {
        if (left.pinned != right.pinned) return left.pinned;
        if (left.modified != right.modified) return left.modified > right.modified;
        return left.title < right.title;
    });
    return summaries;
}

bool writeEncryptedAtomically(const std::filesystem::path &destination, const std::string &plaintext);

void loadPinnedNotesLocked() {
    pinnedNoteIdentifiers.clear();
    std::istringstream lines(readDecrypted(pinnedNotesFile()));
    std::string identifier;
    while (std::getline(lines, identifier)) {
        if (!identifier.empty() && identifier.find_first_not_of(
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") == std::string::npos) {
            pinnedNoteIdentifiers.insert(identifier);
        }
    }
}

bool savePinnedNotesLocked() {
    std::string contents;
    for (const auto &identifier : pinnedNoteIdentifiers) contents += identifier + '\n';
    return writeEncryptedAtomically(pinnedNotesFile(), contents);
}

void loadPreferencesLocked() {
    const std::string stored = readFile(preferencesFile());
    if (stored.empty()) return;

    const std::string family = jsonStringValue(stored, "fontFamily");
    const std::string alignment = jsonStringValue(stored, "textAlignment");
    const std::string colorScheme = jsonStringValue(stored, "appearance");
    if (!family.empty() && family.size() <= 200) preferences.fontFamily = family;
    if (alignment == "left" || alignment == "center" || alignment == "right" ||
        alignment == "justified") {
        preferences.textAlignment = alignment;
    }
    if (colorScheme == "light" || colorScheme == "dark" || colorScheme == "system") {
        preferences.appearance = colorScheme;
    }
    preferences.fontSize = std::clamp(jsonNumberValue(stored, "fontSize", preferences.fontSize), 9.0, 48.0);
    preferences.lineSpacing = std::clamp(jsonNumberValue(stored, "lineSpacing", preferences.lineSpacing), 0.0, 16.0);
    preferences.paragraphSpacing = std::clamp(jsonNumberValue(stored, "paragraphSpacing", preferences.paragraphSpacing), 0.0, 40.0);
    preferences.editorMaxWidth = std::clamp(jsonNumberValue(stored, "editorMaxWidth", preferences.editorMaxWidth), 440.0, 1600.0);
}

bool writeAtomically(const std::filesystem::path &destination, const std::string &contents) {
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
    stream << contents;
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

void purgeExpiredTrashLocked() {
    std::error_code error;
    if (!std::filesystem::exists(trashDirectory(), error)) return;
    const long long now = currentEpochSeconds();
    std::vector<std::filesystem::path> expired;
    for (const auto &entry : std::filesystem::directory_iterator(trashDirectory(), error)) {
        if (error) break;
        if (!entry.is_regular_file() || entry.path().extension() != ".json") continue;
        const std::string contents = readDecrypted(entry.path());
        const long long deleted = deletedAt(contents);
        if (deleted > 0 && (now - deleted) >= kTrashRetentionSeconds) {
            expired.push_back(entry.path());
        }
    }
    for (const auto &path : expired) {
        std::filesystem::remove(path, error);
    }
}

bool writeEncryptedAtomically(const std::filesystem::path &destination, const std::string &plaintext) {
    if (!masterKey) {
        coreLog(kLogError, "Crypto", "Missing master key; refusing to write unencrypted " + destination.filename().string());
        return false;
    }
    auto envelope = NeatelleCrypto::encrypt(plaintext, *masterKey);
    if (!envelope) {
        coreLog(kLogError, "Crypto", "Encryption failed for " + destination.filename().string());
        return false;
    }
    return writeAtomically(destination, *envelope);
}

void migratePlaintextFileLocked(const std::filesystem::path &path) {
    if (!masterKey) return;
    const std::string raw = readFile(path);
    if (raw.empty() || NeatelleCrypto::isEncryptedEnvelope(raw)) return;
    writeEncryptedAtomically(path, raw);
}

bool saveDocumentLocked() {
    if (!documentDirty) return true;
    const long long seconds = currentNoteModifiedAt > 0 ? currentNoteModifiedAt : currentEpochSeconds();
    currentNoteModifiedAt = seconds;
    const std::string json = "{\"title\":\"" + jsonEscape(document.title) +
        "\",\"body\":\"" + jsonEscape(document.body) +
        "\",\"modifiedAt\":" + std::to_string(seconds) + '}';
    if (currentNoteIdentifier.empty()) return false;
    std::error_code error;
    std::filesystem::create_directories(notesDirectory(), error);
    if (error || !writeEncryptedAtomically(noteFile(currentNoteIdentifier), json)) return false;
    if (!writeEncryptedAtomically(storageFile(), json)) return false;
    if (!writeEncryptedAtomically(activeNoteFile(), currentNoteIdentifier)) return false;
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
        "\",\"appearance\":\"" + jsonEscape(preferences.appearance) + "\"}";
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
            coreLog(kLogWarn, "CoreAutosave", "Autosave failed; retrying in 1.5s");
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

}

namespace NeatelleCore {

void setLogCallback(LogCallback callback) {
    logCallback.store(callback, std::memory_order_release);
}

void initialize() {
    std::lock_guard<std::mutex> lock(documentMutex);
    if (initialized) {
        return;
    }
    document = Document{};
    preferences = WritingPreferences{};
    documentDirty = false;
    preferencesDirty = false;
    saveScheduled = false;
    masterKey = NeatelleCrypto::loadOrCreateMasterKey();
    if (!masterKey) {
        coreLog(kLogError, "Crypto", "Failed to load or create Keychain encryption key");
    }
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

    currentNoteIdentifier = readDecrypted(activeNoteFile());
    if (!currentNoteIdentifier.empty() && !std::filesystem::exists(noteFile(currentNoteIdentifier))) {
        currentNoteIdentifier.clear();
    }
    if (!currentNoteIdentifier.empty()) {
        const std::string contents = readDecrypted(noteFile(currentNoteIdentifier));
        document = parseDocument(contents);
        currentNoteModifiedAt = modifiedAt(contents);
    } else if (!notePaths.empty()) {
        const auto selected = std::max_element(notePaths.begin(), notePaths.end(), [](const auto &left, const auto &right) {
            return modifiedAt(readDecrypted(left)) < modifiedAt(readDecrypted(right));
        });
        currentNoteIdentifier = selected->stem().string();
        const std::string contents = readDecrypted(*selected);
        document = parseDocument(contents);
        currentNoteModifiedAt = modifiedAt(contents);
        writeEncryptedAtomically(activeNoteFile(), currentNoteIdentifier);
    } else {
        std::string stored = readDecrypted(storageFile());
        if (stored.empty()) stored = readDecrypted(legacyStorageFile());
        if (!stored.empty()) {
            document = parseDocument(stored);
            currentNoteModifiedAt = modifiedAt(stored);
        } else if (!loadLegacyPreference()) {
            document = Document{};
        }
        if (currentNoteModifiedAt <= 0) currentNoteModifiedAt = currentEpochSeconds();
        currentNoteIdentifier = makeNoteIdentifier();
        documentDirty = true;
        scheduleSaveLocked();
        saveDocumentLocked();
    }
    migratePlaintextFileLocked(pinnedNotesFile());
    migratePlaintextFileLocked(activeNoteFile());
    migratePlaintextFileLocked(storageFile());
    for (const auto &notePath : notePaths) {
        migratePlaintextFileLocked(notePath);
    }
    purgeExpiredTrashLocked();
    loadPreferencesLocked();
    coreLog(kLogInfo, "Core", "Initialized (notes=" + std::to_string(notePaths.size()) + ", active=" + currentNoteIdentifier + ", encrypted=" + std::string(masterKey ? "true" : "false") + ")");
}

const char *title() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    snapshot = document.title;
    return snapshot.c_str();
}

const char *body() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    snapshot = document.body;
    return snapshot.c_str();
}

const char *notesJSON() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    const auto summaries = noteSummariesLocked();
    snapshot = "[";
    bool first = true;
    for (const auto &summary : summaries) {
        if (!first) snapshot += ',';
        first = false;
        snapshot += "{\"id\":\"" + jsonEscape(summary.identifier) +
            "\",\"title\":\"" + jsonEscape(summary.title) +
            "\",\"preview\":\"" + jsonEscape(summary.preview) +
            "\",\"modifiedAt\":" + std::to_string(summary.modified) +
            ",\"active\":" + std::string(summary.active ? "true" : "false") +
            ",\"pinned\":" + std::string(summary.pinned ? "true" : "false") + "}";
    }
    snapshot += ']';
    return snapshot.c_str();
}

const char *activeNoteId() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    snapshot = currentNoteIdentifier;
    return snapshot.c_str();
}

const char *createNote() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (!saveDirtyLocked()) {
        coreLog(kLogError, "Core", "createNote aborted: failed to save active note");
        snapshot.clear();
        return snapshot.c_str();
    }
    currentNoteIdentifier = makeNoteIdentifier();
    document = Document{};
    currentNoteModifiedAt = currentEpochSeconds();
    documentDirty = true;
    writeEncryptedAtomically(activeNoteFile(), currentNoteIdentifier);
    scheduleSaveLocked();
    saveDocumentLocked();
    snapshot = currentNoteIdentifier;
    coreLog(kLogInfo, "Core", "Created note " + currentNoteIdentifier);
    return snapshot.c_str();
}

bool selectNote(const char *identifier) {
    if (identifier == nullptr || *identifier == '\0') return false;
    const std::string selected(identifier);
    if (selected.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != std::string::npos) {
        return false;
    }
    std::lock_guard<std::mutex> lock(documentMutex);
    if (selected == currentNoteIdentifier) return true;
    if (!saveDirtyLocked()) {
        coreLog(kLogError, "Core", "selectNote(" + selected + ") aborted: failed to save dirty state");
        return false;
    }
    const std::string contents = readDecrypted(noteFile(selected));
    if (contents.empty()) {
        coreLog(kLogWarn, "Core", "selectNote(" + selected + ") failed: note file missing or empty");
        return false;
    }
    document = parseDocument(contents);
    currentNoteIdentifier = selected;
    currentNoteModifiedAt = modifiedAt(contents);
    documentDirty = false;
    writeEncryptedAtomically(activeNoteFile(), currentNoteIdentifier);
    writeEncryptedAtomically(storageFile(), contents);
    return true;
}

bool setNotePinned(const char *identifier, bool pinned) {
    if (identifier == nullptr || *identifier == '\0') return false;
    const std::string selected(identifier);
    if (selected.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != std::string::npos) {
        return false;
    }
    std::lock_guard<std::mutex> lock(documentMutex);
    if (selected != currentNoteIdentifier && !std::filesystem::exists(noteFile(selected))) return false;
    const bool wasPinned = pinnedNoteIdentifiers.contains(selected);
    if (wasPinned == pinned) return true;
    if (pinned) pinnedNoteIdentifiers.insert(selected);
    else pinnedNoteIdentifiers.erase(selected);
    if (!savePinnedNotesLocked()) {
        if (wasPinned) pinnedNoteIdentifiers.insert(selected);
        else pinnedNoteIdentifiers.erase(selected);
        return false;
    }
    return true;
}

bool renameNote(const char *identifier, const char *newTitle) {
    if (identifier == nullptr || *identifier == '\0' || newTitle == nullptr) return false;
    const std::string selected(identifier);
    if (selected.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != std::string::npos) {
        return false;
    }
    std::string trimmed(newTitle);
    const size_t first = trimmed.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return false;
    trimmed.erase(0, first);
    const size_t last = trimmed.find_last_not_of(" \t\r\n");
    trimmed.resize(last + 1);
    if (trimmed.size() > 120) trimmed.resize(120);

    std::lock_guard<std::mutex> lock(documentMutex);
    auto replaceFirstLine = [&](Document &doc) {
        doc.title = trimmed;
        const size_t firstNonSpace = doc.body.find_first_not_of(" \t\r\n");
        if (firstNonSpace == std::string::npos) {
            doc.body = trimmed;
        } else {
            const size_t lineStart = doc.body.find_last_of("\r\n", firstNonSpace);
            const size_t start = (lineStart == std::string::npos) ? 0 : (lineStart + 1);
            const size_t lineEnd = doc.body.find_first_of("\r\n", firstNonSpace);
            if (lineEnd == std::string::npos) {
                doc.body.replace(start, doc.body.size() - start, trimmed);
            } else {
                doc.body.replace(start, lineEnd - start, trimmed);
            }
        }
    };

    if (selected == currentNoteIdentifier) {
        replaceFirstLine(document);
        currentNoteModifiedAt = currentEpochSeconds();
        documentDirty = true;
        return saveDocumentLocked();
    }

    const std::string contents = readDecrypted(noteFile(selected));
    if (contents.empty()) return false;
    Document target = parseDocument(contents);
    replaceFirstLine(target);
    const long long seconds = currentEpochSeconds();
    const std::string updatedJson = "{\"title\":\"" + jsonEscape(target.title) +
        "\",\"body\":\"" + jsonEscape(target.body) +
        "\",\"modifiedAt\":" + std::to_string(seconds) + '}';
    return writeEncryptedAtomically(noteFile(selected), updatedJson);
}

bool deleteNote(const char *identifier) {
    if (identifier == nullptr || *identifier == '\0') return false;
    const std::string selected(identifier);
    if (selected.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != std::string::npos) {
        return false;
    }
    std::lock_guard<std::mutex> lock(documentMutex);
    if (!saveDirtyLocked()) return false;
    const auto deletedPath = noteFile(selected);
    if (!std::filesystem::exists(deletedPath)) return false;

    const std::string contents = readDecrypted(deletedPath);
    const Document note = parseDocument(contents);
    const long long modified = modifiedAt(contents);
    const long long deleted = currentEpochSeconds();
    const std::string trashedJson = "{\"title\":\"" + jsonEscape(note.title) +
        "\",\"body\":\"" + jsonEscape(note.body) +
        "\",\"modifiedAt\":" + std::to_string(modified) +
        ",\"deletedAt\":" + std::to_string(deleted) + '}';

    std::error_code error;
    std::filesystem::create_directories(trashDirectory(), error);
    if (error || !writeEncryptedAtomically(trashedNoteFile(selected), trashedJson)) {
        return false;
    }

    const bool wasPinned = pinnedNoteIdentifiers.erase(selected) > 0;
    if (wasPinned) savePinnedNotesLocked();

    if (!std::filesystem::remove(deletedPath, error) || error) {
        std::filesystem::remove(trashedNoteFile(selected), error);
        if (wasPinned) { pinnedNoteIdentifiers.insert(selected); savePinnedNotesLocked(); }
        return false;
    }

    if (selected == currentNoteIdentifier) {
        std::vector<std::filesystem::path> remaining;
        error.clear();
        if (std::filesystem::exists(notesDirectory(), error)) {
            for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), error)) {
                if (error) break;
                if (entry.is_regular_file() && entry.path().extension() == ".json") remaining.push_back(entry.path());
            }
        }
        if (!remaining.empty()) {
            const auto next = std::max_element(remaining.begin(), remaining.end(), [](const auto &left, const auto &right) {
                return modifiedAt(readDecrypted(left)) < modifiedAt(readDecrypted(right));
            });
            currentNoteIdentifier = next->stem().string();
            const std::string nextContents = readDecrypted(*next);
            document = parseDocument(nextContents);
            currentNoteModifiedAt = modifiedAt(nextContents);
            documentDirty = false;
            writeEncryptedAtomically(activeNoteFile(), currentNoteIdentifier);
            writeEncryptedAtomically(storageFile(), nextContents);
        } else {
            currentNoteIdentifier = makeNoteIdentifier();
            document = Document{};
            currentNoteModifiedAt = currentEpochSeconds();
            documentDirty = true;
            writeEncryptedAtomically(activeNoteFile(), currentNoteIdentifier);
            scheduleSaveLocked();
            saveDocumentLocked();
        }
    }
    return true;
}

const char *deletedNotesJSON() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    purgeExpiredTrashLocked();

    struct TrashedSummary {
        std::string identifier;
        std::string title;
        std::string preview;
        long long modified;
        long long deleted;
    };
    std::vector<TrashedSummary> items;
    std::error_code error;
    if (std::filesystem::exists(trashDirectory(), error)) {
        for (const auto &entry : std::filesystem::directory_iterator(trashDirectory(), error)) {
            if (error || !entry.is_regular_file() || entry.path().extension() != ".json") continue;
            const std::string identifier = entry.path().stem().string();
            const std::string contents = readDecrypted(entry.path());
            if (contents.empty()) continue;
            const Document note = parseDocument(contents);
            items.push_back({identifier, noteDisplayTitle(note), notePreview(note.body),
                             modifiedAt(contents), deletedAt(contents)});
        }
    }
    std::sort(items.begin(), items.end(), [](const TrashedSummary &left, const TrashedSummary &right) {
        return left.deleted > right.deleted;
    });

    snapshot = "[";
    bool first = true;
    for (const auto &item : items) {
        if (!first) snapshot += ',';
        first = false;
        snapshot += "{\"id\":\"" + jsonEscape(item.identifier) +
            "\",\"title\":\"" + jsonEscape(item.title) +
            "\",\"preview\":\"" + jsonEscape(item.preview) +
            "\",\"modifiedAt\":" + std::to_string(item.modified) +
            ",\"deletedAt\":" + std::to_string(item.deleted) + '}';
    }
    snapshot += ']';
    return snapshot.c_str();
}

bool restoreNote(const char *identifier) {
    if (identifier == nullptr || *identifier == '\0') return false;
    const std::string selected(identifier);
    if (selected.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != std::string::npos) {
        return false;
    }
    std::lock_guard<std::mutex> lock(documentMutex);
    if (!saveDirtyLocked()) return false;
    const auto trashedPath = trashedNoteFile(selected);
    if (!std::filesystem::exists(trashedPath)) return false;
    const std::string contents = readDecrypted(trashedPath);
    if (contents.empty()) return false;
    const Document note = parseDocument(contents);
    const long long modified = modifiedAt(contents) > 0 ? modifiedAt(contents) : currentEpochSeconds();
    const std::string restoredJson = "{\"title\":\"" + jsonEscape(note.title) +
        "\",\"body\":\"" + jsonEscape(note.body) +
        "\",\"modifiedAt\":" + std::to_string(modified) + '}';
    std::error_code error;
    std::filesystem::create_directories(notesDirectory(), error);
    if (error || !writeEncryptedAtomically(noteFile(selected), restoredJson)) return false;
    std::filesystem::remove(trashedPath, error);
    document = note;
    currentNoteIdentifier = selected;
    currentNoteModifiedAt = modified;
    documentDirty = false;
    writeEncryptedAtomically(activeNoteFile(), currentNoteIdentifier);
    writeEncryptedAtomically(storageFile(), restoredJson);
    return true;
}

bool permanentlyDeleteNote(const char *identifier) {
    if (identifier == nullptr || *identifier == '\0') return false;
    const std::string selected(identifier);
    if (selected.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != std::string::npos) {
        return false;
    }
    std::lock_guard<std::mutex> lock(documentMutex);
    std::error_code error;
    const auto trashedPath = trashedNoteFile(selected);
    if (!std::filesystem::exists(trashedPath)) return false;
    return std::filesystem::remove(trashedPath, error) && !error;
}

void setTitle(const char *value) {
    std::lock_guard<std::mutex> lock(documentMutex);
    const std::string updated = value == nullptr ? "" : value;
    if (document.title == updated) return;
    document.title = updated;
    currentNoteModifiedAt = currentEpochSeconds();
    documentDirty = true;
    scheduleSaveLocked();
}

void setBody(const char *value) {
    std::lock_guard<std::mutex> lock(documentMutex);
    const std::string updated = value == nullptr ? "" : value;
    if (document.body == updated) return;
    document.body = updated;
    currentNoteModifiedAt = currentEpochSeconds();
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

const char *fontFamily() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    snapshot = preferences.fontFamily;
    return snapshot.c_str();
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

const char *textAlignment() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    snapshot = preferences.textAlignment;
    return snapshot.c_str();
}

const char *appearance() {
    thread_local std::string snapshot;
    std::lock_guard<std::mutex> lock(documentMutex);
    snapshot = preferences.appearance;
    return snapshot.c_str();
}

void setFontFamily(const char *value) {
    if (value == nullptr || *value == '\0') return;
    std::lock_guard<std::mutex> lock(documentMutex);
    const std::string updated(value);
    if (updated.size() > 200 || preferences.fontFamily == updated) return;
    preferences.fontFamily = updated;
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

void setTextAlignment(const char *value) {
    if (value == nullptr) return;
    const std::string updated(value);
    if (updated != "left" && updated != "center" && updated != "right" && updated != "justified") return;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.textAlignment == updated) return;
    preferences.textAlignment = updated;
    preferencesDirty = true;
    scheduleSaveLocked();
}

void setAppearance(const char *value) {
    if (value == nullptr) return;
    const std::string updated(value);
    if (updated != "light" && updated != "dark" && updated != "system") return;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.appearance == updated) return;
    preferences.appearance = updated;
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
        preferences.appearance == defaults.appearance) return;
    preferences = defaults;
    preferencesDirty = true;
    scheduleSaveLocked();
}

}

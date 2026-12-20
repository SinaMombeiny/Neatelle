#include "NeatelleCore.hpp"
#include "JsonSupport.hpp"

#if defined(__APPLE__)
#include <fcntl.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <atomic>
#include <cerrno>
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
#include <unordered_set>
#include <vector>

namespace {

namespace Json = NeatelleCore::Json;

struct Document {
    std::string title;
    std::string body;
    double fontSize = 0;
};

struct WritingPreferences {
    std::string fontFamily = "STIX Two Text";
    double fontSize = 24;
    double lineSpacing = 6;
    double paragraphSpacing = 1;
    double editorMaxWidth = 820;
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
std::unordered_map<std::string, std::size_t> noteFileSizes;
std::size_t cachedTrashCount = 0;
std::size_t cachedTrashBytes = 0;
std::size_t cachedTotalNotesBytes = 0;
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
/// Bumped by every document/preferences mutation. A save that finishes
/// writing an older snapshot leaves the dirty flag set when the generation
/// moved on, so later edits are never lost.
std::uint64_t documentGeneration = 0;
std::uint64_t preferencesGeneration = 0;
/// Serializes the disk-write phase between the autosave thread and explicit
/// saves. Always taken after documentMutex is released (or while holding it,
/// never the other way around).
std::mutex saveIOMutex;
/// Leaf state for write ordering: an older plan must never overwrite a newer
/// one, and a deleted note must never be rewritten by a stale plan.
std::mutex saveStateMutex;
std::uint64_t newestPlanGeneration = 0;
std::uint64_t newestPreferencesPlanGeneration = 0;
std::unordered_set<std::string> retiredNoteIdentifiers;
std::atomic<NeatelleCore::LogCallback> logCallback{nullptr};

/// Test-only hook: when armed, writeAtomically blocks before touching the
/// disk so tests can prove reads proceed while a save is in flight.
std::atomic<bool> writeGateArmed{false};
std::atomic<bool> writeGateReached{false};
std::atomic<bool> writeGateReleased{false};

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

Document parseDocument(std::string_view json) {
    Document parsed;
    size_t firstObject = json.find('{');
    if (firstObject == std::string_view::npos) return parsed;
    const auto obj = json.substr(firstObject);
    parsed.title = Json::stringValue(obj, "title");
    parsed.body = Json::stringValue(obj, "body");
    const double fs = Json::numberValue(obj, "fontSize", 0.0);
    parsed.fontSize = fs > 0.0 ? std::clamp(fs, 9.0, 48.0) : 0.0;
    return parsed;
}

std::filesystem::path resolveStorageDirectory() {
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

std::filesystem::path &storageDirectoryCache() {
    static std::filesystem::path cached;
    return cached;
}

const std::filesystem::path &storageDirectory() {
    auto &cached = storageDirectoryCache();
    if (cached.empty()) cached = resolveStorageDirectory();
    return cached;
}

/// Drops the resolved path so a later initialize() re-resolves from the
/// current environment (tests and embedders may change HOME between runs).
void invalidateStorageDirectory() {
    storageDirectoryCache().clear();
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
    std::ifstream stream(path, std::ios::binary | std::ios::ate);
    if (!stream) return {};
    const std::streampos endPos = stream.tellg();
    if (endPos <= 0) return {};
    std::string contents;
    contents.resize(static_cast<std::size_t>(endPos));
    stream.seekg(0, std::ios::beg);
    if (!stream.read(contents.data(), endPos)) {
        contents.resize(static_cast<std::size_t>(std::max<std::streamsize>(0, stream.gcount())));
    }
    return contents;
}

std::string makeNoteIdentifier() {
    static std::atomic<unsigned long long> counter{0};
    const auto tick = std::chrono::high_resolution_clock::now().time_since_epoch().count();
    return "n" + std::to_string(tick) + "-" + std::to_string(counter.fetch_add(1));
}

long long modifiedAt(std::string_view json) {
    return static_cast<long long>(Json::numberValue(json, "modifiedAt", 0));
}

long long deletedAt(std::string_view json) {
    return static_cast<long long>(Json::numberValue(json, "deletedAt", 0));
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

void setCachedNoteSizeLocked(const std::string &identifier, std::size_t size) {
    auto it = noteFileSizes.find(identifier);
    if (it != noteFileSizes.end()) {
        cachedTotalNotesBytes -= it->second;
        it->second = size;
    } else {
        noteFileSizes.emplace(identifier, size);
    }
    cachedTotalNotesBytes += size;
}

void removeCachedNoteSizeLocked(const std::string &identifier) {
    auto it = noteFileSizes.find(identifier);
    if (it != noteFileSizes.end()) {
        cachedTotalNotesBytes -= it->second;
        noteFileSizes.erase(it);
    }
}

void rebuildSummaryCacheLocked() {
    summaryCache.clear();
    noteFileSizes.clear();
    cachedTotalNotesBytes = 0;
    std::error_code error;
    if (std::filesystem::exists(notesDirectory(), error)) {
        for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), error)) {
            if (error || !entry.is_regular_file() || entry.path().extension() != ".json") continue;
            const std::string identifier = entry.path().stem().string();
            const std::string contents = readFile(entry.path());
            setCachedNoteSizeLocked(identifier, contents.size());
            const Document note = parseDocument(contents);
            updateSummaryCacheLocked(identifier, note, modifiedAt(contents));
        }
    }
    if (!currentNoteIdentifier.empty()) {
        updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    }
}

bool writeAtomically(const std::filesystem::path &destination, std::string_view contents) {
    if (writeGateArmed.load(std::memory_order_acquire)) {
        writeGateReached.store(true, std::memory_order_release);
        while (!writeGateReleased.load(std::memory_order_acquire)) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }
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
    // The rename below is atomic, so a plain fsync is enough for crash
    // consistency; F_FULLFSYNC costs tens of milliseconds per write and ran
    // on every autosave while the document lock was held.
    if (::fsync(fd) != 0) {
        const int err = errno;
        ::close(fd);
        std::filesystem::remove(temporary, error);
        coreLog(kLogError, "CoreStorage", "fsync failed for " + destination.filename().string() + ": " + std::strerror(err));
        return false;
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

    const std::string family = Json::stringValue(stored, "fontFamily");
    const std::string alignment = Json::stringValue(stored, "textAlignment");
    const std::string colorScheme = Json::stringValue(stored, "appearance");
    if (!family.empty() && family.size() <= 200) preferences.fontFamily = family;
    if (alignment == "left" || alignment == "center" || alignment == "right" || alignment == "justified") {
        preferences.textAlignment = alignment;
    }
    if (colorScheme == "light" || colorScheme == "dark" || colorScheme == "system") {
        preferences.appearance = colorScheme;
    }
    preferences.edgeRevealNotes = Json::numberValue(stored, "edgeRevealNotes", preferences.edgeRevealNotes ? 1.0 : 0.0) != 0.0;
    preferences.codeWordWrap = Json::numberValue(stored, "codeWordWrap", preferences.codeWordWrap ? 1.0 : 0.0) != 0.0;
    preferences.fontSize = std::clamp(Json::numberValue(stored, "fontSize", preferences.fontSize), 9.0, 48.0);
    preferences.lineSpacing = std::clamp(Json::numberValue(stored, "lineSpacing", preferences.lineSpacing), 0.0, 16.0);
    preferences.paragraphSpacing = std::clamp(Json::numberValue(stored, "paragraphSpacing", preferences.paragraphSpacing), 0.0, 40.0);
    preferences.editorMaxWidth = std::clamp(Json::numberValue(stored, "editorMaxWidth", preferences.editorMaxWidth), 440.0, 1600.0);
}

/// When the trash was last scanned; repeated sidebar refreshes re-read every
/// trashed note, so expiry runs at initialize and at most hourly after.
std::chrono::steady_clock::time_point lastTrashPurge{};

void purgeExpiredTrashLocked() {
    lastTrashPurge = std::chrono::steady_clock::now();
    cachedTrashCount = 0;
    cachedTrashBytes = 0;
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
        } else {
            ++cachedTrashCount;
            cachedTrashBytes += contents.size();
        }
    }
    for (const auto &path : expired) {
        std::filesystem::remove(path, error);
    }
}

void purgeExpiredTrashIfDueLocked() {
    const auto now = std::chrono::steady_clock::now();
    if (lastTrashPurge.time_since_epoch().count() != 0 && now - lastTrashPurge < std::chrono::hours(1)) return;
    purgeExpiredTrashLocked();
}

std::string serializeDocumentJSON(const Document &doc, long long modifiedSeconds) {
    std::string json;
    json.reserve(doc.title.size() + doc.body.size() + 96);
    json += "{\"title\":\"";
    json += Json::escape(doc.title);
    json += "\",\"body\":\"";
    json += Json::escape(doc.body);
    json += "\",\"modifiedAt\":";
    json += std::to_string(modifiedSeconds);
    if (doc.fontSize > 0.0) {
        json += ",\"fontSize\":";
        json += std::to_string(doc.fontSize);
    }
    json += '}';
    return json;
}

/// Everything a save has to write, snapshotted under the document lock so
/// the disk I/O can run without blocking readers or the main thread.
struct SavePlan {
    bool documentDirty{false};
    bool preferencesDirty{false};
    std::uint64_t documentGeneration{};
    std::uint64_t preferencesGeneration{};
    std::string noteIdentifier;
    std::string documentJSON;
    std::string preferencesJSON;
    bool writeMirrorDocument{false};
    bool writeActiveNote{false};

    bool empty() const { return !documentDirty && !preferencesDirty; }
};

/// Writes the plan's files. Runs on the autosave thread without the
/// document lock held; callers re-lock afterwards to update the caches.
bool performSaveWrites(const SavePlan &plan) {
    bool ok = true;
    bool writeNote = plan.documentDirty;
    bool writeMirror = plan.writeMirrorDocument;
    bool writeActive = plan.writeActiveNote;
    bool writePreferences = plan.preferencesDirty;
    {
        std::lock_guard stateLock(saveStateMutex);
        // Skipping is safe: a newer plan carries the current state, and
        // settleSaveLocked reschedules when it sees the generation moved on.
        if (plan.documentGeneration < newestPlanGeneration) {
            writeNote = false;
            writeMirror = false;
            writeActive = false;
        }
        if (plan.preferencesGeneration < newestPreferencesPlanGeneration) {
            writePreferences = false;
        }
        // A deleted note must never be rewritten by a stale plan.
        if (retiredNoteIdentifiers.contains(plan.noteIdentifier)) {
            writeNote = false;
            writeMirror = false;
        }
    }
    if (writeNote) {
        std::error_code error;
        std::filesystem::create_directories(notesDirectory(), error);
        if (error || !writeAtomically(noteFile(plan.noteIdentifier), plan.documentJSON)) {
            ok = false;
        }
    }
    if (ok && writeMirror && !writeAtomically(storageFile(), plan.documentJSON)) {
        ok = false;
    }
    if (ok && writeActive && !writeAtomically(activeNoteFile(), plan.noteIdentifier)) {
        ok = false;
    }
    if (ok && writePreferences && !writeAtomically(preferencesFile(), plan.preferencesJSON)) {
        ok = false;
    }
    return ok;
}

/// Marks the plan's work as saved unless newer edits arrived while the I/O
/// was running.
void settleSaveLocked(const SavePlan &plan, bool ok) {
    bool needsRetry = false;
    if (ok) {
        if (plan.documentDirty) {
            if (documentGeneration == plan.documentGeneration) {
                setCachedNoteSizeLocked(plan.noteIdentifier, plan.documentJSON.size());
                documentDirty = false;
            } else {
                // Newer edits arrived mid-save; make sure they get written.
                needsRetry = true;
            }
        }
        if (plan.preferencesDirty) {
            if (preferencesGeneration == plan.preferencesGeneration) {
                preferencesDirty = false;
            } else {
                needsRetry = true;
            }
        }
    } else {
        coreLog(kLogWarn, "CoreAutosave", "Autosave failed; retrying");
        needsRetry = plan.documentDirty || plan.preferencesDirty;
    }
    if (needsRetry) {
        saveScheduled = true;
        saveDeadline = std::chrono::steady_clock::now() + autosaveDelay;
        // Wake the worker: it may be waiting for the old deadline, or idle.
        saveCondition.notify_one();
    }
}

SavePlan prepareSaveLocked() {
    SavePlan plan;
    plan.documentGeneration = documentGeneration;
    plan.preferencesGeneration = preferencesGeneration;
    plan.documentDirty = documentDirty && !currentNoteIdentifier.empty();
    plan.preferencesDirty = preferencesDirty;

    if (plan.documentDirty) {
        const long long seconds = currentNoteModifiedAt > 0 ? currentNoteModifiedAt : currentEpochSeconds();
        currentNoteModifiedAt = seconds;
        plan.noteIdentifier = currentNoteIdentifier;
        plan.documentJSON = serializeDocumentJSON(document, seconds);
        // Compare each mirror against its own file: a partially failed save
        // may have updated one and not the other.
        plan.writeMirrorDocument = readFile(storageFile()) != plan.documentJSON;
        plan.writeActiveNote = readFile(activeNoteFile()) != plan.noteIdentifier;
    }
    if (plan.preferencesDirty) {
        plan.preferencesJSON = "{\"fontFamily\":\"" + Json::escape(preferences.fontFamily) +
            "\",\"fontSize\":" + std::to_string(preferences.fontSize) +
            ",\"lineSpacing\":" + std::to_string(preferences.lineSpacing) +
            ",\"paragraphSpacing\":" + std::to_string(preferences.paragraphSpacing) +
            ",\"editorMaxWidth\":" + std::to_string(preferences.editorMaxWidth) +
            ",\"textAlignment\":\"" + Json::escape(preferences.textAlignment) +
            "\",\"appearance\":\"" + Json::escape(preferences.appearance) +
            "\",\"edgeRevealNotes\":" + (preferences.edgeRevealNotes ? "1" : "0") +
            ",\"codeWordWrap\":" + (preferences.codeWordWrap ? "1" : "0") + "}";
    }
    {
        std::lock_guard stateLock(saveStateMutex);
        newestPlanGeneration = std::max(newestPlanGeneration, plan.documentGeneration);
        newestPreferencesPlanGeneration = std::max(newestPreferencesPlanGeneration, plan.preferencesGeneration);
    }
    return plan;
}

bool saveDirtyLocked() {
    const SavePlan plan = prepareSaveLocked();
    if (plan.empty()) return true;
    bool ok = false;
    {
        std::lock_guard ioLock(saveIOMutex);
        ok = performSaveWrites(plan);
    }
    settleSaveLocked(plan, ok);
    return ok;
}

void autosaveWorker() {
    std::unique_lock lock(documentMutex);
    while (true) {
        saveCondition.wait(lock, [] { return stopAutosave || saveScheduled; });
        if (stopAutosave) {
            // Final flush on shutdown; blocking here is fine.
            saveScheduled = false;
            saveDirtyLocked();
            return;
        }

        const auto deadline = saveDeadline;
        const bool interrupted = saveCondition.wait_until(lock, deadline, [deadline] {
            return stopAutosave || saveDeadline != deadline;
        });
        if (stopAutosave) {
            saveScheduled = false;
            saveDirtyLocked();
            return;
        }
        if (interrupted) continue;

        saveScheduled = false;
        // Snapshot under the lock, write without it, then settle.
        const SavePlan plan = prepareSaveLocked();
        if (plan.empty()) continue;
        lock.unlock();
        bool ok = false;
        {
            std::lock_guard ioLock(saveIOMutex);
            ok = performSaveWrites(plan);
        }
        lock.lock();
        settleSaveLocked(plan, ok);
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
    ++documentGeneration;
    {
        std::lock_guard stateLock(saveStateMutex);
        newestPlanGeneration = 0;
        newestPreferencesPlanGeneration = 0;
        retiredNoteIdentifiers.clear();
    }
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
        // Read each note once: a max_element comparator re-read the files on
        // every comparison.
        std::filesystem::path selected;
        long long selectedModified = -1;
        std::string selectedContents;
        for (const auto &path : notePaths) {
            std::string contents = readFile(path);
            const long long modified = modifiedAt(contents);
            if (modified > selectedModified) {
                selectedModified = modified;
                selected = path;
                selectedContents = std::move(contents);
            }
        }
        currentNoteIdentifier = selected.stem().string();
        document = parseDocument(selectedContents);
        currentNoteModifiedAt = modifiedAt(selectedContents);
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
        ++documentGeneration;
        scheduleSaveLocked();
        saveDirtyLocked();
    }

    purgeExpiredTrashLocked();
    loadPreferencesLocked();
    rebuildSummaryCacheLocked();
    coreLog(kLogInfo, "Core", "Initialized (notes=" + std::to_string(summaryCache.size()) + ", active=" + currentNoteIdentifier + ")");
}

std::string bodyString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return document.body;
}

std::string noteBodyString(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return {};
    std::lock_guard<std::mutex> lock(documentMutex);
    if (identifier == currentNoteIdentifier) return document.body;
    const std::string contents = readFile(noteFile(identifier));
    if (contents.empty()) return {};
    return parseDocument(contents).body;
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

NoteSummaryItem activeNoteSummary() {
    std::lock_guard<std::mutex> lock(documentMutex);
    const auto found = summaryCache.find(currentNoteIdentifier);
    if (found == summaryCache.end()) return {};
    NoteSummaryItem item = found->second;
    item.active = true;
    item.pinned = pinnedNoteIdentifiers.contains(currentNoteIdentifier);
    return item;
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
    ++documentGeneration;
    writeAtomically(activeNoteFile(), currentNoteIdentifier);
    scheduleSaveLocked();
    saveDirtyLocked();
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
    ++documentGeneration;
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
        ++documentGeneration;
        updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
        return saveDirtyLocked();
    }

    const std::string contents = readFile(noteFile(identifier));
    if (contents.empty()) return false;
    Document target = parseDocument(contents);
    target.title = trimmed;
    const long long seconds = currentEpochSeconds();
    const std::string updatedJson = serializeDocumentJSON(target, seconds);
    if (!writeAtomically(noteFile(identifier), updatedJson)) return false;
    setCachedNoteSizeLocked(identifier, updatedJson.size());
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
    std::string trashedJson = "{\"title\":\"" + Json::escape(note.title) +
        "\",\"body\":\"" + Json::escape(note.body) +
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

    // Retire the identifier and remove its file inside the write mutex, so a
    // stale save plan can neither interleave with the removal nor rewrite it.
    bool removed = false;
    {
        std::lock_guard ioLock(saveIOMutex);
        {
            std::lock_guard stateLock(saveStateMutex);
            retiredNoteIdentifiers.insert(identifier);
        }
        removed = std::filesystem::remove(deletedPath, error) && !error;
    }
    if (!removed) {
        {
            std::lock_guard stateLock(saveStateMutex);
            retiredNoteIdentifiers.erase(identifier);
        }
        std::filesystem::remove(trashedNoteFile(identifier), error);
        if (wasPinned) { pinnedNoteIdentifiers.insert(identifier); savePinnedNotesLocked(); }
        return false;
    }
    summaryCache.erase(identifier);
    removeCachedNoteSizeLocked(identifier);
    ++cachedTrashCount;
    cachedTrashBytes += trashedJson.size();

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
            std::filesystem::path next;
            long long nextModified = -1;
            std::string nextContents;
            for (const auto &path : remaining) {
                std::string contents = readFile(path);
                const long long modified = modifiedAt(contents);
                if (modified > nextModified) {
                    nextModified = modified;
                    next = path;
                    nextContents = std::move(contents);
                }
            }
            currentNoteIdentifier = next.stem().string();
            document = parseDocument(nextContents);
            currentNoteModifiedAt = modifiedAt(nextContents);
            documentDirty = false;
            ++documentGeneration;
            writeAtomically(activeNoteFile(), currentNoteIdentifier);
            writeAtomically(storageFile(), nextContents);
        } else {
            currentNoteIdentifier = makeNoteIdentifier();
            document = Document{};
            currentNoteModifiedAt = currentEpochSeconds();
            documentDirty = true;
            ++documentGeneration;
            writeAtomically(activeNoteFile(), currentNoteIdentifier);
            scheduleSaveLocked();
            saveDirtyLocked();
        }
        updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    }
    return true;
}

std::vector<DeletedNoteSummaryItem> deletedNotesList() {
    std::lock_guard<std::mutex> lock(documentMutex);
    purgeExpiredTrashIfDueLocked();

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
    setCachedNoteSizeLocked(identifier, restoredJson.size());
    if (cachedTrashCount > 0) --cachedTrashCount;
    cachedTrashBytes = cachedTrashBytes >= contents.size() ? cachedTrashBytes - contents.size() : 0;
    document = note;
    currentNoteIdentifier = identifier;
    currentNoteModifiedAt = modified;
    documentDirty = false;
    ++documentGeneration;
    {
        std::lock_guard stateLock(saveStateMutex);
        retiredNoteIdentifiers.erase(identifier);
    }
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
    const auto size = std::filesystem::file_size(trashedPath, error);
    if (error) return false;
    if (!std::filesystem::remove(trashedPath, error) || error) return false;
    if (cachedTrashCount > 0) --cachedTrashCount;
    cachedTrashBytes = cachedTrashBytes >= static_cast<std::size_t>(size) ? cachedTrashBytes - static_cast<std::size_t>(size) : 0;
    return true;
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
    ++documentGeneration;
    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    scheduleSaveLocked();
}

void setBody(const std::string &value) {
    std::lock_guard<std::mutex> lock(documentMutex);
    if (document.body == value) return;
    document.body = value;
    currentNoteModifiedAt = currentEpochSeconds();
    documentDirty = true;
    ++documentGeneration;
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
    ++documentGeneration;
    scheduleSaveLocked();
}

void save() {
    SavePlan plan;
    {
        std::lock_guard<std::mutex> lock(documentMutex);
        saveScheduled = false;
        plan = prepareSaveLocked();
    }
    if (plan.empty()) return;
    bool ok = false;
    {
        std::lock_guard ioLock(saveIOMutex);
        ok = performSaveWrites(plan);
    }
    std::lock_guard<std::mutex> lock(documentMutex);
    settleSaveLocked(plan, ok);
}

void shutdown() {
    {
        std::lock_guard<std::mutex> lock(documentMutex);
        if (!autosaveThread.joinable()) {
            saveDirtyLocked();
            initialized = false;
            invalidateStorageDirectory();
            coreLog(kLogInfo, "Core", "Shutdown complete");
            return;
        }
        stopAutosave = true;
    }
    saveCondition.notify_one();
    autosaveThread.join();
    std::lock_guard<std::mutex> lock(documentMutex);
    initialized = false;
    invalidateStorageDirectory();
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
    ++preferencesGeneration;
    scheduleSaveLocked();
}

void setFontSize(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    value = std::clamp(value, 9.0, 48.0);
    if (preferences.fontSize == value) return;
    preferences.fontSize = value;
    preferencesDirty = true;
    ++preferencesGeneration;
    scheduleSaveLocked();
}

void setLineSpacing(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    value = std::clamp(value, 0.0, 16.0);
    if (preferences.lineSpacing == value) return;
    preferences.lineSpacing = value;
    preferencesDirty = true;
    ++preferencesGeneration;
    scheduleSaveLocked();
}

void setParagraphSpacing(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    value = std::clamp(value, 0.0, 40.0);
    if (preferences.paragraphSpacing == value) return;
    preferences.paragraphSpacing = value;
    preferencesDirty = true;
    ++preferencesGeneration;
    scheduleSaveLocked();
}

void setEditorMaxWidth(double value) {
    if (!std::isfinite(value)) return;
    std::lock_guard<std::mutex> lock(documentMutex);
    value = std::clamp(value, 440.0, 1600.0);
    if (preferences.editorMaxWidth == value) return;
    preferences.editorMaxWidth = value;
    preferencesDirty = true;
    ++preferencesGeneration;
    scheduleSaveLocked();
}

void setTextAlignment(const std::string &value) {
    if (value != "left" && value != "center" && value != "right" && value != "justified") return;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.textAlignment == value) return;
    preferences.textAlignment = value;
    preferencesDirty = true;
    ++preferencesGeneration;
    scheduleSaveLocked();
}

void setAppearance(const std::string &value) {
    if (value != "light" && value != "dark" && value != "system") return;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (preferences.appearance == value) return;
    preferences.appearance = value;
    preferencesDirty = true;
    ++preferencesGeneration;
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
    ++preferencesGeneration;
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
    ++preferencesGeneration;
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
    ++preferencesGeneration;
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
        result.notesCount = noteFileSizes.size();
        result.totalNotesBytes = cachedTotalNotesBytes;
        result.deletedNotesCount = cachedTrashCount;
        result.trashBytes = cachedTrashBytes;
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
            const std::string threadName = hottestIndex == 0
                ? "Main thread"
                : "Thread #" + std::to_string(hottestIndex);
            char buf[64];
            std::snprintf(buf, sizeof(buf), "%s (%.1f%%)", threadName.c_str(), hottestCPU);
            result.hotThreadSummary = buf;
        }
    }
#endif

    return result;
}

NotesSwipeDecision updateNotesSwipe(const NotesSwipeState &previous,
                                    bool hasPreciseDeltas,
                                    bool isMomentum,
                                    std::int32_t phase,
                                    double scrollingDeltaX,
                                    double scrollingDeltaY,
                                    bool directionInvertedFromDevice) {
    NotesSwipeDecision decision;
    decision.state = previous;

    if (!hasPreciseDeltas || isMomentum) {
        return decision;
    }
    if (phase == 1) {
        decision.state = NotesSwipeState{};
        return decision;
    }
    if (phase == 2) {
        decision.consumeEvent = (previous.direction == SwipeDirection::horizontal);
        decision.state = NotesSwipeState{};
        return decision;
    }
    if (previous.direction == SwipeDirection::vertical) {
        return decision;
    }

    // Match physical finger direction regardless of macOS natural scrolling.
    const double fingerDeltaX = directionInvertedFromDevice ? scrollingDeltaX : -scrollingDeltaX;
    decision.state.deltaX += fingerDeltaX;
    decision.state.deltaY += std::abs(scrollingDeltaY);

    const double absX = std::abs(decision.state.deltaX);
    if (decision.state.direction == SwipeDirection::none) {
        if (absX > 6.0 && absX > decision.state.deltaY * 1.3) {
            decision.state.direction = SwipeDirection::horizontal;
        } else if (decision.state.deltaY > 6.0 && decision.state.deltaY >= absX) {
            decision.state.direction = SwipeDirection::vertical;
            return decision;
        }
    }
    if (decision.state.direction != SwipeDirection::horizontal) {
        return decision;
    }
    decision.consumeEvent = true;
    if (!decision.state.handled && absX >= 24.0) {
        decision.state.handled = true;
        decision.shouldTogglePanel = true;
        decision.openPanel = (decision.state.deltaX > 0.0);
    }
    return decision;
}

NotesPanelKeyAction notesPanelKeyAction(std::uint16_t keyCode, bool command,
                                        bool shift, bool option, bool control,
                                        bool isRenaming) {
    if (isRenaming || command || shift || option || control) {
        return NotesPanelKeyAction::none;
    }
    switch (keyCode) {
    case 126: return NotesPanelKeyAction::selectPrevious; // Up Arrow
    case 125: return NotesPanelKeyAction::selectNext;     // Down Arrow
    case 51:                                              // Backspace / Delete
    case 117: return NotesPanelKeyAction::deleteSelected; // Forward Delete
    default: return NotesPanelKeyAction::none;
    }
}

std::string adjacentNoteId(const StringVector &orderedIds,
                           const std::string &currentId,
                           std::int32_t delta) {
    if (orderedIds.empty() || delta == 0) {
        return {};
    }
    std::ptrdiff_t currentIndex = -1;
    for (std::size_t i = 0; i < orderedIds.size(); ++i) {
        if (orderedIds[i] == currentId) {
            currentIndex = static_cast<std::ptrdiff_t>(i);
            break;
        }
    }
    if (currentIndex < 0) {
        return delta > 0 ? orderedIds.front() : orderedIds.back();
    }
    const std::ptrdiff_t maxIndex = static_cast<std::ptrdiff_t>(orderedIds.size() - 1);
    const std::ptrdiff_t nextIndex = std::clamp(currentIndex + static_cast<std::ptrdiff_t>(delta),
                                                static_cast<std::ptrdiff_t>(0), maxIndex);
    if (nextIndex == currentIndex) {
        return {};
    }
    return orderedIds[static_cast<std::size_t>(nextIndex)];
}

/// Test-only hooks (not declared in the public header): arm a gate that
/// blocks the next disk write so tests can observe concurrent reads.
namespace Testing {

void setWriteGate(bool enabled) {
    writeGateReleased.store(!enabled, std::memory_order_release);
    writeGateReached.store(false, std::memory_order_release);
    writeGateArmed.store(enabled, std::memory_order_release);
}

void releaseWriteGate() {
    writeGateArmed.store(false, std::memory_order_release);
    writeGateReleased.store(true, std::memory_order_release);
}

} // namespace Testing

} // namespace NeatelleCore

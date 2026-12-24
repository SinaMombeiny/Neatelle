#include "NeatelleCore.hpp"
#include "JsonSupport.hpp"

#if defined(__APPLE__)
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/vm_region.h>
#include <mach/vm_statistics.h>
#include <malloc/malloc.h>
#include <mach-o/dyld.h>
#include <unistd.h>
#include <crt_externs.h>
#include <limits.h>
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
#include <deque>
#include <filesystem>
#include <fstream>
#include <memory>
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

void releaseDocumentBuffer(Document &doc) {
    doc.title.clear();
    doc.title.shrink_to_fit();
    doc.body.clear();
    doc.body.shrink_to_fit();
    doc.fontSize = 0;
}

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

struct CachedDeletedNote {
    NeatelleCore::DeletedNoteSummaryItem summary;
    std::size_t bytes{};
};

Document document;
std::string currentNoteIdentifier;
long long currentNoteModifiedAt = 0;
std::set<std::string> pinnedNoteIdentifiers;
std::unordered_map<std::string, NeatelleCore::NoteSummaryItem> summaryCache;
std::unordered_map<std::string, CachedDeletedNote> deletedSummaryCache;
std::unordered_set<std::string> noteLibraryTombstones;
std::unordered_set<std::string> trashLibraryTombstones;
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
bool mirrorDirty = false;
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
/// Per-note write ordering for snapshots queued when switching notes. A stale
/// snapshot must never overwrite a newer note save.
std::unordered_map<std::string, std::uint64_t> newestNoteWriteSequences;

/// A dirty note snapshotted before a switch. It is written by the autosave
/// worker so note selection never waits on disk/iCloud latency. The JSON is
/// shared with the in-flight visibility map so moving a snapshot to the writer
/// neither copies the whole note nor hides it from a quick switch back.
using PendingNoteJSON = std::shared_ptr<const std::string>;
struct PendingNoteWrite {
    std::string identifier;
    PendingNoteJSON json;
    std::uint64_t sequence{};
};
std::deque<PendingNoteWrite> pendingNoteWrites;
/// Snapshots currently being written by the autosave worker. Guarded by
/// noteSnapshotMutex (leaf; never acquired before documentMutex) so readers can
/// still resolve the newest content while disk I/O runs without documentMutex.
struct InFlightNoteSnapshot {
    std::uint64_t sequence{};
    PendingNoteJSON json;
};
std::mutex noteSnapshotMutex;
std::unordered_map<std::string, InFlightNoteSnapshot> inFlightNoteSnapshots;
std::uint64_t noteWriteSequenceCounter = 0;
/// Bumped whenever a switch snapshot is queued so the worker can distinguish a
/// fresh switch from its own retry of a failed snapshot.
std::uint64_t noteQueueEpoch = 0;
std::atomic<NeatelleCore::LogCallback> logCallback{nullptr};

/// Test-only hook: when armed, writeAtomically blocks before touching the
/// disk so tests can prove reads proceed while a save is in flight.
std::atomic<bool> writeGateArmed{false};
std::atomic<bool> writeGateReached{false};
std::atomic<bool> writeGateReleased{false};

constexpr int kLibraryLoadIdle = 0;
constexpr int kLibraryLoadLoading = 1;
constexpr int kLibraryLoadLoaded = 2;
std::atomic<int> libraryLoadState{kLibraryLoadIdle};
std::atomic<bool> libraryLoadStop{false};
std::thread libraryLoadThread;
std::mutex libraryLoadWaitMutex;
std::condition_variable libraryLoadCv;

/// Test-only gate between the background scan and its locked merge.
std::atomic<bool> libraryLoadGateArmed{false};
std::atomic<bool> libraryLoadGateReached{false};
std::atomic<bool> libraryLoadGateReleased{false};

struct LibraryLoadThreadCleanup {
    ~LibraryLoadThreadCleanup() {
        libraryLoadStop.store(true, std::memory_order_release);
        libraryLoadCv.notify_all();
        if (libraryLoadThread.joinable()) libraryLoadThread.join();
    }
} libraryLoadThreadCleanup;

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
        const auto target = std::filesystem::path(home) / "Documents" / "Neatelle Drafts";
        std::error_code error;
        std::filesystem::create_directories(target, error);
        return target;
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
std::filesystem::path notesDirectory() { return storageDirectory() / "Drafts"; }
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
    // Parse inline/heading Markdown first so headings, links, bold, italic,
    // underline, strikethrough, inline code, and nested styles render cleanly.
    if (NeatelleCore::markdownNeedsLiveParse(line)) {
        line = NeatelleCore::parseMarkdownDoc(line).text;
    }

    for (std::string_view needle : {"<u>", "</u>", "**", "__", "~~", "`"}) {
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

void truncateUtf8(std::string &value, size_t maxBytes) {
    if (value.size() <= maxBytes) return;
    size_t length = maxBytes;
    while (length > 0 && (static_cast<unsigned char>(value[length]) & 0xC0) == 0x80) {
        --length;
    }
    value.resize(length);
}

std::string noteDisplayTitle(const Document &note) {
    if (!note.title.empty() && note.title != "Untitled") {
        std::string cleaned = stripMarkdownForTitle(note.title);
        if (!cleaned.empty()) {
            truncateUtf8(cleaned, 120);
            return cleaned;
        }
    }
    size_t pos = 0;
    const size_t len = note.body.size();
    while (pos < len) {
        const size_t lineEnd = note.body.find_first_of("\r\n", pos);
        const size_t end = (lineEnd == std::string::npos) ? len : lineEnd;
        std::string line = note.body.substr(pos, end - pos);
        const size_t first = line.find_first_not_of(" \t");
        if (first != std::string::npos) {
            line.erase(0, first);
            const size_t last = line.find_last_not_of(" \t");
            line.resize(last + 1);
            std::string cleaned = stripMarkdownForTitle(line);
            if (!cleaned.empty()) {
                truncateUtf8(cleaned, 120);
                return cleaned;
            }
        }
        if (lineEnd == std::string::npos) break;
        pos = lineEnd + 1;
        if (pos < len && note.body[lineEnd] == '\r' && note.body[pos] == '\n') {
            ++pos;
        }
    }
    return "New Draft";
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

void addDeletedSummaryLocked(const std::string &identifier,
                             NeatelleCore::DeletedNoteSummaryItem summary,
                             std::size_t bytes) {
    if (auto existing = deletedSummaryCache.find(identifier); existing != deletedSummaryCache.end()) {
        cachedTrashBytes = cachedTrashBytes >= existing->second.bytes
            ? cachedTrashBytes - existing->second.bytes
            : 0;
    } else {
        ++cachedTrashCount;
    }
    summary.id = identifier;
    deletedSummaryCache[identifier] = CachedDeletedNote{std::move(summary), bytes};
    cachedTrashBytes += bytes;
}

void removeDeletedSummaryLocked(const std::string &identifier) {
    auto existing = deletedSummaryCache.find(identifier);
    if (existing == deletedSummaryCache.end()) return;
    if (cachedTrashCount > 0) --cachedTrashCount;
    cachedTrashBytes = cachedTrashBytes >= existing->second.bytes
        ? cachedTrashBytes - existing->second.bytes
        : 0;
    deletedSummaryCache.erase(existing);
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

std::string serializeTrashedDocumentJSON(const Document &doc, long long modifiedSeconds,
                                         long long deletedSeconds) {
    std::string json;
    json.reserve(doc.title.size() + doc.body.size() + 128);
    json += "{\"title\":\"";
    json += Json::escape(doc.title);
    json += "\",\"body\":\"";
    json += Json::escape(doc.body);
    json += "\",\"modifiedAt\":";
    json += std::to_string(modifiedSeconds);
    json += ",\"deletedAt\":";
    json += std::to_string(deletedSeconds);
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
    bool noteDirty{false};
    bool mirrorDirty{false};
    bool preferencesDirty{false};
    std::uint64_t documentGeneration{};
    std::uint64_t preferencesGeneration{};
    std::uint64_t noteSequence{};
    std::string noteIdentifier;
    std::string documentJSON;
    std::string preferencesJSON;
    bool writeMirrorDocument{false};
    bool writeActiveNote{false};

    bool empty() const { return !noteDirty && !mirrorDirty && !preferencesDirty; }
};

/// Writes the plan's files. Runs on the autosave thread without the
/// document lock held; callers re-lock afterwards to update the caches.
bool performSaveWrites(const SavePlan &plan) {
    bool ok = true;
    bool writeNote = plan.noteDirty;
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
        if (plan.noteDirty) {
            const auto latest = newestNoteWriteSequences.find(plan.noteIdentifier);
            if (latest != newestNoteWriteSequences.end() && plan.noteSequence < latest->second) {
                writeNote = false;
            }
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
    const bool touchedDocument = plan.noteDirty || plan.mirrorDirty;
    if (ok) {
        if (touchedDocument) {
            if (documentGeneration == plan.documentGeneration) {
                if (plan.noteDirty) {
                    setCachedNoteSizeLocked(plan.noteIdentifier, plan.documentJSON.size());
                    documentDirty = false;
                }
                if (plan.mirrorDirty) {
                    mirrorDirty = false;
                }
            } else {
                // Newer edits or a switch arrived mid-save; make sure that
                // state gets written.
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
        needsRetry = touchedDocument || plan.preferencesDirty;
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
    plan.noteDirty = documentDirty && !currentNoteIdentifier.empty();
    plan.mirrorDirty = mirrorDirty;
    plan.preferencesDirty = preferencesDirty;

    if (plan.noteDirty || plan.mirrorDirty) {
        const long long seconds = currentNoteModifiedAt > 0 ? currentNoteModifiedAt : currentEpochSeconds();
        if (plan.noteDirty) currentNoteModifiedAt = seconds;
        plan.noteIdentifier = currentNoteIdentifier;
        plan.documentJSON = serializeDocumentJSON(document, seconds);
        if (plan.noteDirty) {
            plan.noteSequence = ++noteWriteSequenceCounter;
            std::lock_guard stateLock(saveStateMutex);
            newestNoteWriteSequences[plan.noteIdentifier] = plan.noteSequence;
        }
        // Mirror writes are derived from dirty flags instead of comparing
        // against the previous files while holding documentMutex: on
        // iCloud-backed storage those reads could stall every reader,
        // including the main thread.
        plan.writeMirrorDocument = plan.mirrorDirty || plan.noteDirty;
        plan.writeActiveNote = plan.mirrorDirty;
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
    if (plan.noteDirty || plan.mirrorDirty || plan.preferencesDirty) {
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

/// Finds the newest snapshotted content for a note that has not reached disk
/// yet, including snapshots the writer has already picked up. Callers hold
/// documentMutex.
PendingNoteJSON latestPendingNoteJSONLocked(const std::string &identifier) {
    PendingNoteJSON newest;
    std::uint64_t newestSequence = 0;
    for (auto it = pendingNoteWrites.rbegin(); it != pendingNoteWrites.rend(); ++it) {
        if (it->identifier != identifier) continue;
        newest = it->json;
        newestSequence = it->sequence;
        break;
    }
    {
        std::lock_guard snapshotLock(noteSnapshotMutex);
        const auto found = inFlightNoteSnapshots.find(identifier);
        if (found != inFlightNoteSnapshots.end() && found->second.sequence > newestSequence) {
            newest = found->second.json;
        }
    }
    return newest;
}

void prunePendingNoteJSONLocked(const std::string &identifier) {
    std::erase_if(pendingNoteWrites, [&](const PendingNoteWrite &write) {
        return write.identifier == identifier;
    });
    std::lock_guard snapshotLock(noteSnapshotMutex);
    inFlightNoteSnapshots.erase(identifier);
}

std::string readLatestNoteContentsLocked(const std::string &identifier) {
    if (const auto pending = latestPendingNoteJSONLocked(identifier)) {
        return *pending;
    }
    return readFile(noteFile(identifier));
}

/// Snapshots the dirty active note before the UI switches away from it. The
/// disk write is handed to the autosave worker so selection stays responsive
/// even when storage lives in iCloud Drive.
void enqueueCurrentDocumentForSwitchLocked() {
    if (!documentDirty || currentNoteIdentifier.empty()) return;
    const long long seconds = currentNoteModifiedAt > 0 ? currentNoteModifiedAt : currentEpochSeconds();
    currentNoteModifiedAt = seconds;
    PendingNoteWrite write{
        currentNoteIdentifier,
        std::make_shared<const std::string>(serializeDocumentJSON(document, seconds)),
        ++noteWriteSequenceCounter,
    };
    {
        std::lock_guard stateLock(saveStateMutex);
        newestNoteWriteSequences[write.identifier] = write.sequence;
    }
    // A newer full snapshot supersedes any earlier queued snapshot for this
    // note. Coalescing avoids holding duplicate full-document copies while a
    // user rapidly cycles between dirty notes.
    std::erase_if(pendingNoteWrites, [&](const PendingNoteWrite &pending) {
        return pending.identifier == write.identifier;
    });
    pendingNoteWrites.push_back(std::move(write));
    ++noteQueueEpoch;
    documentDirty = false;
    saveCondition.notify_one();
}

enum class PendingWriteResult { written, skipped, failed };

PendingWriteResult performPendingNoteWrite(const PendingNoteWrite &write) {
    {
        std::lock_guard stateLock(saveStateMutex);
        if (retiredNoteIdentifiers.contains(write.identifier)) return PendingWriteResult::skipped;
        const auto latest = newestNoteWriteSequences.find(write.identifier);
        if (latest != newestNoteWriteSequences.end() && write.sequence < latest->second) {
            return PendingWriteResult::skipped;
        }
    }
    std::error_code error;
    std::filesystem::create_directories(notesDirectory(), error);
    if (error || !writeAtomically(noteFile(write.identifier), *write.json)) {
        return PendingWriteResult::failed;
    }
    return PendingWriteResult::written;
}

/// Writes queued switch snapshots without holding documentMutex. `lock` must
/// own documentMutex on entry and is re-locked before returning.
bool processPendingNoteWritesLocked(std::unique_lock<std::mutex> &lock) {
    if (pendingNoteWrites.empty()) return true;
    std::deque<PendingNoteWrite> batch;
    batch.swap(pendingNoteWrites);
    // Keep the snapshots visible to allocation-free readers while the worker
    // performs disk I/O with documentMutex released. The map shares the same
    // immutable JSON buffers as the queue, so there is no extra payload copy.
    {
        std::lock_guard snapshotLock(noteSnapshotMutex);
        for (const auto &write : batch) {
            auto &entry = inFlightNoteSnapshots[write.identifier];
            if (!entry.json || write.sequence >= entry.sequence) {
                entry.sequence = write.sequence;
                entry.json = write.json;
            }
        }
    }
    struct WrittenPendingNote {
        std::string identifier;
        std::size_t size;
        std::uint64_t sequence;
    };
    std::vector<WrittenPendingNote> written;
    std::deque<PendingNoteWrite> failed;
    lock.unlock();
    {
        std::lock_guard ioLock(saveIOMutex);
        for (const auto &write : batch) {
            switch (performPendingNoteWrite(write)) {
            case PendingWriteResult::written:
                written.push_back({write.identifier, write.json->size(), write.sequence});
                break;
            case PendingWriteResult::failed:
                failed.push_back(write);
                break;
            case PendingWriteResult::skipped:
                break;
            }
        }
    }
    lock.lock();
    {
        std::lock_guard snapshotLock(noteSnapshotMutex);
        for (const auto &write : batch) {
            const auto found = inFlightNoteSnapshots.find(write.identifier);
            if (found != inFlightNoteSnapshots.end() && found->second.sequence == write.sequence) {
                inFlightNoteSnapshots.erase(found);
            }
        }
    }
    for (const auto &item : written) {
        bool superseded = false;
        {
            std::lock_guard stateLock(saveStateMutex);
            const auto latest = newestNoteWriteSequences.find(item.identifier);
            superseded = latest != newestNoteWriteSequences.end()
                && item.sequence < latest->second;
        }
        if (!superseded && summaryCache.contains(item.identifier)) {
            setCachedNoteSizeLocked(item.identifier, item.size);
        }
    }
    if (!failed.empty()) {
        coreLog(kLogWarn, "CoreAutosave", "Note save failed; retrying");
        if (!stopAutosave) {
            for (auto it = failed.rbegin(); it != failed.rend(); ++it) {
                bool superseded = false;
                {
                    std::lock_guard stateLock(saveStateMutex);
                    const auto latest = newestNoteWriteSequences.find(it->identifier);
                    superseded = retiredNoteIdentifiers.contains(it->identifier)
                        || (latest != newestNoteWriteSequences.end() && it->sequence < latest->second);
                }
                if (!superseded) pendingNoteWrites.push_front(*it);
            }
        }
    }
    return failed.empty();
}

void autosaveWorker() {
    std::unique_lock lock(documentMutex);
    while (true) {
        if (!pendingNoteWrites.empty()) {
            const bool saved = processPendingNoteWritesLocked(lock);
            if (!saved && !stopAutosave) {
                // Keep failed snapshots queued, but wait before retrying so a
                // persistently unwritable file cannot spin the worker.
                saveScheduled = true;
                saveDeadline = std::chrono::steady_clock::now() + autosaveDelay;
                const auto deadline = saveDeadline;
                const auto epoch = noteQueueEpoch;
                saveCondition.wait_until(lock, deadline, [epoch] {
                    return stopAutosave || noteQueueEpoch != epoch;
                });
            }
            continue;
        }
        if (stopAutosave) {
            // Final flush on shutdown; blocking here is fine.
            saveScheduled = false;
            saveDirtyLocked();
            return;
        }
        if (!saveScheduled) {
            saveCondition.wait(lock, [] {
                return stopAutosave || saveScheduled || !pendingNoteWrites.empty();
            });
            continue;
        }

        const auto deadline = saveDeadline;
        const bool interrupted = saveCondition.wait_until(lock, deadline, [deadline] {
            return stopAutosave || saveDeadline != deadline || !pendingNoteWrites.empty();
        });
        if (stopAutosave || !pendingNoteWrites.empty()) continue;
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

void scheduleImmediateSaveLocked() {
    saveScheduled = true;
    saveDeadline = std::chrono::steady_clock::now();
    saveCondition.notify_one();
}

struct ScannedNoteSummary {
    NeatelleCore::NoteSummaryItem item;
    std::size_t bytes{};
};

struct ScannedDeletedSummary {
    NeatelleCore::DeletedNoteSummaryItem item;
    std::size_t bytes{};
};

/// Builds the sidebar and Recently Deleted caches off the main thread. The
/// scan reads the disk without documentMutex; the merge then keeps any cache
/// entry or tombstone produced by user actions while the scan was running.
void libraryLoadWorker() {
    std::string initialActive;
    {
        std::lock_guard<std::mutex> lock(documentMutex);
        initialActive = currentNoteIdentifier;
    }

    std::vector<ScannedNoteSummary> scannedNotes;
    std::vector<ScannedDeletedSummary> scannedDeleted;
    std::error_code error;
    if (std::filesystem::exists(notesDirectory(), error)) {
        for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), error)) {
            if (libraryLoadStop.load(std::memory_order_acquire)) return;
            if (error) break;
            if (!entry.is_regular_file() || entry.path().extension() != ".json") continue;
            const std::string identifier = entry.path().stem().string();
            if (!isValidIdentifier(identifier) || identifier == initialActive) continue;
            const std::string contents = readFile(entry.path());
            const Document note = parseDocument(contents);
            NeatelleCore::NoteSummaryItem item;
            item.id = identifier;
            item.title = noteDisplayTitle(note);
            item.preview = notePreview(note.body);
            item.modifiedAt = modifiedAt(contents);
            scannedNotes.push_back({std::move(item), contents.size()});
        }
    }

    if (!libraryLoadStop.load(std::memory_order_acquire) &&
        std::filesystem::exists(trashDirectory(), error)) {
        const long long now = currentEpochSeconds();
        for (const auto &entry : std::filesystem::directory_iterator(trashDirectory(), error)) {
            if (libraryLoadStop.load(std::memory_order_acquire)) return;
            if (error) break;
            if (!entry.is_regular_file() || entry.path().extension() != ".json") continue;
            const std::string contents = readFile(entry.path());
            const long long deleted = deletedAt(contents);
            if (deleted > 0 && (now - deleted) >= kTrashRetentionSeconds) {
                std::error_code removeError;
                std::filesystem::remove(entry.path(), removeError);
                continue;
            }
            if (contents.empty()) continue;
            const std::string identifier = entry.path().stem().string();
            if (!isValidIdentifier(identifier)) continue;
            const Document note = parseDocument(contents);
            NeatelleCore::DeletedNoteSummaryItem item;
            item.id = identifier;
            item.title = noteDisplayTitle(note);
            item.preview = notePreview(note.body);
            item.modifiedAt = modifiedAt(contents);
            item.deletedAt = deleted;
            scannedDeleted.push_back({std::move(item), contents.size()});
        }
    }

    if (libraryLoadStop.load(std::memory_order_acquire)) return;
    if (libraryLoadGateArmed.load(std::memory_order_acquire)) {
        libraryLoadGateReached.store(true, std::memory_order_release);
        while (!libraryLoadGateReleased.load(std::memory_order_acquire)) {
            if (libraryLoadStop.load(std::memory_order_acquire)) return;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }

    {
        std::lock_guard<std::mutex> lock(documentMutex);
        if (libraryLoadStop.load(std::memory_order_acquire)) return;
        for (auto &scanned : scannedNotes) {
            const std::string identifier = scanned.item.id;
            if (noteLibraryTombstones.contains(identifier)) continue;
            if (!summaryCache.contains(identifier)) {
                NeatelleCore::NoteSummaryItem item = std::move(scanned.item);
                item.active = identifier == currentNoteIdentifier;
                item.pinned = pinnedNoteIdentifiers.contains(identifier);
                summaryCache.emplace(identifier, std::move(item));
            }
            if (!noteFileSizes.contains(identifier)) {
                setCachedNoteSizeLocked(identifier, scanned.bytes);
            }
        }
        if (!currentNoteIdentifier.empty()) {
            updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
        }
        for (auto &scanned : scannedDeleted) {
            const std::string identifier = scanned.item.id;
            if (trashLibraryTombstones.contains(identifier) ||
                deletedSummaryCache.contains(identifier)) {
                continue;
            }
            addDeletedSummaryLocked(identifier, std::move(scanned.item), scanned.bytes);
        }
    }

    if (libraryLoadStop.load(std::memory_order_acquire)) return;
    libraryLoadState.store(kLibraryLoadLoaded, std::memory_order_release);
    libraryLoadCv.notify_all();
    coreLog(kLogInfo, "Core", "Library loaded");
}

} // namespace

namespace NeatelleCore {

void setLogCallback(LogCallback callback) {
    logCallback.store(callback, std::memory_order_release);
}

void initialize() {
    {
        std::lock_guard<std::mutex> lock(documentMutex);
        if (initialized) return;
    }
    libraryLoadStop.store(true, std::memory_order_release);
    libraryLoadCv.notify_all();
    if (libraryLoadThread.joinable()) libraryLoadThread.join();
    libraryLoadStop.store(false, std::memory_order_release);
    libraryLoadState.store(kLibraryLoadIdle, std::memory_order_release);

    std::lock_guard<std::mutex> lock(documentMutex);
    if (initialized) return;

    document = Document{};
    preferences = WritingPreferences{};
    summaryCache.clear();
    deletedSummaryCache.clear();
    noteLibraryTombstones.clear();
    trashLibraryTombstones.clear();
    noteFileSizes.clear();
    cachedTrashCount = 0;
    cachedTrashBytes = 0;
    cachedTotalNotesBytes = 0;
    pendingNoteWrites.clear();
    {
        std::lock_guard snapshotLock(noteSnapshotMutex);
        inFlightNoteSnapshots.clear();
    }
    noteWriteSequenceCounter = 0;
    noteQueueEpoch = 0;
    documentDirty = false;
    mirrorDirty = false;
    ++documentGeneration;
    {
        std::lock_guard stateLock(saveStateMutex);
        newestPlanGeneration = 0;
        newestPreferencesPlanGeneration = 0;
        retiredNoteIdentifiers.clear();
        newestNoteWriteSequences.clear();
    }
    preferencesDirty = false;
    saveScheduled = false;


    loadPinnedNotesLocked();
    loadPreferencesLocked();
    initialized = true;
    stopAutosave = false;
    autosaveThread = std::thread(autosaveWorker);

    std::error_code directoryError;
    std::filesystem::create_directories(notesDirectory(), directoryError);

    currentNoteIdentifier = readFile(activeNoteFile());
    if (!currentNoteIdentifier.empty() && !std::filesystem::exists(noteFile(currentNoteIdentifier))) {
        currentNoteIdentifier.clear();
    }
    if (!currentNoteIdentifier.empty()) {
        const std::string contents = readFile(noteFile(currentNoteIdentifier));
        document = parseDocument(contents);
        currentNoteModifiedAt = modifiedAt(contents);
        setCachedNoteSizeLocked(currentNoteIdentifier, contents.size());
    } else {
        std::vector<std::filesystem::path> notePaths;
        if (!directoryError) {
            for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), directoryError)) {
                if (directoryError) break;
                if (entry.is_regular_file() && entry.path().extension() == ".json") {
                    notePaths.push_back(entry.path());
                }
            }
        }
        if (!notePaths.empty()) {
            // First-run migration when ActiveNote.txt is missing: read each
            // note once to keep the newest-modified selection semantics.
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
            setCachedNoteSizeLocked(currentNoteIdentifier, selectedContents.size());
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
            mirrorDirty = true;
            ++documentGeneration;
            scheduleSaveLocked();
            saveDirtyLocked();
        }
    }

    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    coreLog(kLogInfo, "Core", "Initialized (active=" + currentNoteIdentifier + ", library=deferred)");
}

void startLibraryLoad() {
    int expected = kLibraryLoadIdle;
    if (!libraryLoadState.compare_exchange_strong(expected, kLibraryLoadLoading,
                                                  std::memory_order_acq_rel)) {
        return;
    }
    libraryLoadStop.store(false, std::memory_order_release);
    if (libraryLoadThread.joinable()) libraryLoadThread.join();
    libraryLoadThread = std::thread(libraryLoadWorker);
}

bool isLibraryLoaded() {
    return libraryLoadState.load(std::memory_order_acquire) == kLibraryLoadLoaded;
}

void waitForLibraryLoad() {
    startLibraryLoad();
    std::unique_lock lock(libraryLoadWaitMutex);
    libraryLoadCv.wait(lock, [] {
        return libraryLoadState.load(std::memory_order_acquire) == kLibraryLoadLoaded ||
               libraryLoadStop.load(std::memory_order_acquire);
    });
}

std::string bodyString() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return document.body;
}

std::string noteBodyString(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return {};
    std::lock_guard<std::mutex> lock(documentMutex);
    if (identifier == currentNoteIdentifier) return document.body;
    const std::string contents = readLatestNoteContentsLocked(identifier);
    if (contents.empty()) return {};
    return parseDocument(contents).body;
}

std::size_t activeNoteByteCount() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return document.body.size();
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
    enqueueCurrentDocumentForSwitchLocked();
    currentNoteIdentifier = makeNoteIdentifier();
    noteLibraryTombstones.erase(currentNoteIdentifier);
    trashLibraryTombstones.erase(currentNoteIdentifier);
    releaseDocumentBuffer(document);
    currentNoteModifiedAt = currentEpochSeconds();
    documentDirty = true;
    mirrorDirty = true;
    ++documentGeneration;
    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    scheduleImmediateSaveLocked();
    coreLog(kLogInfo, "Core", "Created note " + currentNoteIdentifier);
    return currentNoteIdentifier;
}

bool selectNote(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (identifier == currentNoteIdentifier) return true;
    // Resolve a queued snapshot first: selecting back to a note immediately
    // after switching away should see the latest edits, not the stale file.
    const std::string contents = readLatestNoteContentsLocked(identifier);
    if (contents.empty()) {
        coreLog(kLogWarn, "Core", "selectNote(" + identifier + ") failed: note file missing or empty");
        return false;
    }
    enqueueCurrentDocumentForSwitchLocked();
    releaseDocumentBuffer(document);
    document = parseDocument(contents);
    currentNoteIdentifier = identifier;
    currentNoteModifiedAt = modifiedAt(contents);
    documentDirty = false;
    ++documentGeneration;
    // ActiveNote.txt/Document.json are mirrors; let the save worker update
    // them without making a note click wait for fsync or iCloud.
    mirrorDirty = true;
    scheduleImmediateSaveLocked();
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
        if (document.title == trimmed) return true;
        document.title = trimmed;
        currentNoteModifiedAt = currentEpochSeconds();
        documentDirty = true;
        ++documentGeneration;
        updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
        scheduleImmediateSaveLocked();
        return true;
    }

    const std::string contents = readLatestNoteContentsLocked(identifier);
    if (contents.empty()) return false;
    Document target = parseDocument(contents);
    target.title = trimmed;
    const long long seconds = currentEpochSeconds();
    const std::string updatedJson = serializeDocumentJSON(target, seconds);
    {
        std::lock_guard ioLock(saveIOMutex);
        if (!writeAtomically(noteFile(identifier), updatedJson)) return false;
        // Invalidate any switch snapshot that was waiting to rewrite this note.
        {
            std::lock_guard stateLock(saveStateMutex);
            newestNoteWriteSequences[identifier] = ++noteWriteSequenceCounter;
        }
        prunePendingNoteJSONLocked(identifier);
    }
    setCachedNoteSizeLocked(identifier, updatedJson.size());
    updateSummaryCacheLocked(identifier, target, seconds);
    return true;
}

bool isNoteBodyEmpty(const std::string &body) {
    size_t i = 0;
    const size_t n = body.size();
    while (i < n) {
        const unsigned char c = static_cast<unsigned char>(body[i]);
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\v' || c == '\f') {
            ++i;
            continue;
        }
        // UTF-8 non-breaking space (U+00A0): C2 A0
        if (c == 0xC2 && i + 1 < n && static_cast<unsigned char>(body[i + 1]) == 0xA0) {
            i += 2;
            continue;
        }
        // UTF-8 zero-width space (U+200B): E2 80 8B
        if (c == 0xE2 && i + 2 < n && static_cast<unsigned char>(body[i + 1]) == 0x80 &&
            static_cast<unsigned char>(body[i + 2]) == 0x8B) {
            i += 3;
            continue;
        }
        // Any other character (visible text, fenced code block markers, U+FFFC attachment) counts as non-empty.
        return false;
    }
    return true;
}

bool isActiveNoteEmpty() {
    std::lock_guard<std::mutex> lock(documentMutex);
    return isNoteBodyEmpty(document.body);
}

bool isNoteEmpty(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return true;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (identifier == currentNoteIdentifier) return isNoteBodyEmpty(document.body);
    const std::string contents = readLatestNoteContentsLocked(identifier);
    if (contents.empty()) return true;
    return isNoteBodyEmpty(parseDocument(contents).body);
}

bool discardEmptyDraft(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    if (identifier == currentNoteIdentifier) return false;
    if (summaryCache.size() <= 1) return false;

    const std::string contents = readLatestNoteContentsLocked(identifier);
    if (!contents.empty()) {
        const Document note = parseDocument(contents);
        if (!isNoteBodyEmpty(note.body)) return false;
    }

    const bool wasPinned = pinnedNoteIdentifiers.erase(identifier) > 0;
    if (wasPinned) savePinnedNotesLocked();

    const auto path = noteFile(identifier);
    std::error_code error;
    {
        std::lock_guard ioLock(saveIOMutex);
        {
            std::lock_guard stateLock(saveStateMutex);
            retiredNoteIdentifiers.insert(identifier);
        }
        error.clear();
        const bool removed = !std::filesystem::exists(path, error)
            || (std::filesystem::remove(path, error) && !error);
        if (!removed) {
            std::lock_guard stateLock(saveStateMutex);
            retiredNoteIdentifiers.erase(identifier);
            return false;
        }
        prunePendingNoteJSONLocked(identifier);
    }

    summaryCache.erase(identifier);
    removeCachedNoteSizeLocked(identifier);
    noteLibraryTombstones.insert(identifier);
    return true;
}

bool deleteNote(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    const bool isCurrent = identifier == currentNoteIdentifier;
    const auto deletedPath = noteFile(identifier);
    std::error_code error;
    const bool hasPendingSnapshot = latestPendingNoteJSONLocked(identifier) != nullptr;
    const bool fileExists = std::filesystem::exists(deletedPath, error);
    if (!isCurrent && !fileExists && !hasPendingSnapshot) return false;

    const long long deleted = currentEpochSeconds();
    std::string trashedJson;
    std::string trashedTitle;
    std::string trashedPreview;
    long long trashedModified = deleted;
    if (isCurrent) {
        // The active document in memory is the newest version; it may be
        // dirty and not on disk yet, so trash it directly instead of doing a
        // synchronous save first.
        trashedModified = currentNoteModifiedAt > 0 ? currentNoteModifiedAt : deleted;
        trashedTitle = noteDisplayTitle(document);
        trashedPreview = notePreview(document.body);
        trashedJson = serializeTrashedDocumentJSON(document, trashedModified, deleted);
    } else {
        // A switch snapshot may hold newer edits than the on-disk file; trash
        // that content rather than losing the latest version.
        const std::string contents = readLatestNoteContentsLocked(identifier);
        if (contents.empty()) return false;
        const Document note = parseDocument(contents);
        trashedModified = modifiedAt(contents);
        trashedTitle = noteDisplayTitle(note);
        trashedPreview = notePreview(note.body);
        trashedJson = serializeTrashedDocumentJSON(note, trashedModified, deleted);
    }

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
        error.clear();
        removed = !std::filesystem::exists(deletedPath, error)
            || (std::filesystem::remove(deletedPath, error) && !error);
        if (removed) prunePendingNoteJSONLocked(identifier);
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
    std::string preferredNextId;
    if (isCurrent && summaryCache.size() > 1) {
        std::vector<NoteSummaryItem> sorted;
        sorted.reserve(summaryCache.size());
        for (const auto &[id, item] : summaryCache) {
            NoteSummaryItem copy = item;
            copy.pinned = pinnedNoteIdentifiers.contains(id);
            sorted.push_back(std::move(copy));
        }
        std::ranges::sort(sorted, [](const NoteSummaryItem &left, const NoteSummaryItem &right) {
            if (left.pinned != right.pinned) return left.pinned;
            if (left.modifiedAt != right.modifiedAt) return left.modifiedAt > right.modifiedAt;
            return left.title < right.title;
        });
        StringVector orderedIds;
        orderedIds.reserve(sorted.size());
        for (const auto &item : sorted) {
            orderedIds.push_back(item.id);
        }
        preferredNextId = nextNoteIdAfterDeletion(orderedIds, {identifier});
    }

    summaryCache.erase(identifier);
    removeCachedNoteSizeLocked(identifier);
    DeletedNoteSummaryItem trashSummary;
    trashSummary.id = identifier;
    trashSummary.title = std::move(trashedTitle);
    trashSummary.preview = std::move(trashedPreview);
    trashSummary.modifiedAt = trashedModified;
    trashSummary.deletedAt = deleted;
    addDeletedSummaryLocked(identifier, std::move(trashSummary), trashedJson.size());
    noteLibraryTombstones.insert(identifier);
    trashLibraryTombstones.erase(identifier);

    if (isCurrent) {
        std::unordered_set<std::string> candidateIds;
        error.clear();
        if (std::filesystem::exists(notesDirectory(), error)) {
            for (const auto &entry : std::filesystem::directory_iterator(notesDirectory(), error)) {
                if (error) break;
                if (entry.is_regular_file() && entry.path().extension() == ".json") {
                    candidateIds.insert(entry.path().stem().string());
                }
            }
        }
        for (const auto &write : pendingNoteWrites) {
            if (write.identifier != identifier) candidateIds.insert(write.identifier);
        }
        {
            std::lock_guard snapshotLock(noteSnapshotMutex);
            for (const auto &[candidate, snapshot] : inFlightNoteSnapshots) {
                (void)snapshot;
                if (candidate != identifier) candidateIds.insert(candidate);
            }
        }
        std::string nextIdentifier;
        long long nextModified = -1;
        std::string nextContents;
        if (!preferredNextId.empty() && preferredNextId != identifier &&
            candidateIds.contains(preferredNextId)) {
            std::string candidateContents = readLatestNoteContentsLocked(preferredNextId);
            if (!candidateContents.empty()) {
                nextIdentifier = preferredNextId;
                nextContents = std::move(candidateContents);
            }
        }
        if (nextIdentifier.empty()) {
            for (const auto &candidate : candidateIds) {
                if (candidate == identifier || !isValidIdentifier(candidate)) continue;
                std::string candidateContents = readLatestNoteContentsLocked(candidate);
                if (candidateContents.empty()) continue;
                const long long candidateModified = modifiedAt(candidateContents);
                if (candidateModified > nextModified) {
                    nextModified = candidateModified;
                    nextIdentifier = candidate;
                    nextContents = std::move(candidateContents);
                }
            }
        }
        if (!nextIdentifier.empty()) {
            currentNoteIdentifier = nextIdentifier;
            releaseDocumentBuffer(document);
            document = parseDocument(nextContents);
            currentNoteModifiedAt = modifiedAt(nextContents);
            documentDirty = false;
            ++documentGeneration;
            mirrorDirty = true;
            scheduleImmediateSaveLocked();
        } else {
            currentNoteIdentifier = makeNoteIdentifier();
            releaseDocumentBuffer(document);
            document = Document{};
            currentNoteModifiedAt = currentEpochSeconds();
            documentDirty = true;
            ++documentGeneration;
            mirrorDirty = true;
            scheduleImmediateSaveLocked();
        }
        updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    }
    return true;
}

std::vector<DeletedNoteSummaryItem> deletedNotesList() {
    std::lock_guard<std::mutex> lock(documentMutex);
    std::vector<DeletedNoteSummaryItem> items;
    items.reserve(deletedSummaryCache.size());
    for (const auto &[identifier, cached] : deletedSummaryCache) {
        (void)identifier;
        items.push_back(cached.summary);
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
    const auto trashedPath = trashedNoteFile(identifier);
    std::error_code error;
    if (!std::filesystem::exists(trashedPath, error)) return false;
    const std::string contents = readFile(trashedPath);
    if (contents.empty()) return false;
    const Document note = parseDocument(contents);
    const long long modified = modifiedAt(contents) > 0 ? modifiedAt(contents) : currentEpochSeconds();
    const std::string restoredJson = serializeDocumentJSON(note, modified);
    {
        std::lock_guard ioLock(saveIOMutex);
        std::filesystem::create_directories(notesDirectory(), error);
        if (error || !writeAtomically(noteFile(identifier), restoredJson)) return false;
        {
            std::lock_guard stateLock(saveStateMutex);
            retiredNoteIdentifiers.erase(identifier);
            // Invalidate any stale switch snapshot for this identifier.
            newestNoteWriteSequences[identifier] = ++noteWriteSequenceCounter;
        }
        prunePendingNoteJSONLocked(identifier);
    }
    std::filesystem::remove(trashedPath, error);
    setCachedNoteSizeLocked(identifier, restoredJson.size());
    removeDeletedSummaryLocked(identifier);
    trashLibraryTombstones.insert(identifier);
    noteLibraryTombstones.erase(identifier);
    // Switching to the restored note snapshots the old active note off the
    // main thread, just like selecting any other note.
    enqueueCurrentDocumentForSwitchLocked();
    releaseDocumentBuffer(document);
    document = note;
    currentNoteIdentifier = identifier;
    currentNoteModifiedAt = modified;
    documentDirty = false;
    mirrorDirty = true;
    ++documentGeneration;
    scheduleImmediateSaveLocked();
    updateSummaryCacheLocked(currentNoteIdentifier, document, currentNoteModifiedAt);
    return true;
}

bool permanentlyDeleteNote(const std::string &identifier) {
    if (!isValidIdentifier(identifier)) return false;
    std::lock_guard<std::mutex> lock(documentMutex);
    std::error_code error;
    const auto trashedPath = trashedNoteFile(identifier);
    if (!std::filesystem::exists(trashedPath, error) || error) return false;
    if (!std::filesystem::remove(trashedPath, error) || error) return false;
    removeDeletedSummaryLocked(identifier);
    trashLibraryTombstones.insert(identifier);
    return true;
}

std::int32_t setNotesPinned(const std::vector<std::string> &identifiers, bool pinned) {
    std::unordered_set<std::string> seen;
    std::int32_t count = 0;
    for (const auto &identifier : identifiers) {
        if (identifier.empty() || !seen.insert(identifier).second) continue;
        if (setNotePinned(identifier, pinned)) {
            ++count;
        }
    }
    return count;
}

std::int32_t deleteNotes(const std::vector<std::string> &identifiers) {
    const std::string active = activeNoteIdString();
    std::unordered_set<std::string> seen;
    std::vector<std::string> uniqueIds;
    std::vector<std::string> deferred;
    for (const auto &identifier : identifiers) {
        if (identifier.empty() || !seen.insert(identifier).second) continue;
        uniqueIds.push_back(identifier);
        if (identifier == active) {
            deferred.push_back(identifier);
        }
    }
    if (uniqueIds.empty()) return 0;

    std::string preferredNextId;
    const auto summaries = notesList();
    StringVector orderedIds;
    orderedIds.reserve(summaries.size());
    for (const auto &item : summaries) {
        orderedIds.push_back(item.id);
    }
    preferredNextId = nextNoteIdAfterDeletion(orderedIds, uniqueIds);

    std::int32_t count = 0;
    for (const auto &identifier : uniqueIds) {
        if (identifier == active) continue;
        if (deleteNote(identifier)) {
            ++count;
        }
    }
    bool deletedActive = false;
    for (const auto &identifier : deferred) {
        if (deleteNote(identifier)) {
            ++count;
            deletedActive = true;
        }
    }
    if (deletedActive && !preferredNextId.empty()) {
        selectNote(preferredNextId);
    }
    return count;
}

std::int32_t restoreNotes(const std::vector<std::string> &identifiers) {
    std::unordered_set<std::string> seen;
    std::int32_t count = 0;
    for (const auto &identifier : identifiers) {
        if (identifier.empty() || !seen.insert(identifier).second) continue;
        if (restoreNote(identifier)) {
            ++count;
        }
    }
    return count;
}

std::int32_t permanentlyDeleteNotes(const std::vector<std::string> &identifiers) {
    std::unordered_set<std::string> seen;
    std::int32_t count = 0;
    for (const auto &identifier : identifiers) {
        if (identifier.empty() || !seen.insert(identifier).second) continue;
        if (permanentlyDeleteNote(identifier)) {
            ++count;
        }
    }
    return count;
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
    libraryLoadStop.store(true, std::memory_order_release);
    libraryLoadCv.notify_all();
    bool hadAutosaveWorker = false;
    {
        std::lock_guard<std::mutex> lock(documentMutex);
        hadAutosaveWorker = autosaveThread.joinable();
        stopAutosave = true;
    }
    saveCondition.notify_one();
    if (autosaveThread.joinable()) autosaveThread.join();
    if (libraryLoadThread.joinable()) libraryLoadThread.join();
    libraryLoadStop.store(false, std::memory_order_release);
    libraryLoadState.store(kLibraryLoadIdle, std::memory_order_release);

    std::lock_guard<std::mutex> lock(documentMutex);
    if (!hadAutosaveWorker) saveDirtyLocked();
    releaseDocumentBuffer(document);
    currentNoteIdentifier.clear();
    currentNoteIdentifier.shrink_to_fit();
    summaryCache.clear();
    deletedSummaryCache.clear();
    noteLibraryTombstones.clear();
    trashLibraryTombstones.clear();
    noteFileSizes.clear();
    cachedTrashCount = 0;
    cachedTrashBytes = 0;
    cachedTotalNotesBytes = 0;
    pendingNoteWrites.clear();
    {
        std::lock_guard snapshotLock(noteSnapshotMutex);
        inFlightNoteSnapshots.clear();
    }
    initialized = false;
    invalidateStorageDirectory();
    coreLog(kLogInfo, "Core", "Shutdown complete");
}

void ensureFreedMemoryIsReturned() {
#if defined(__APPLE__)
    const char *tuned = std::getenv("NEATELLE_MALLOC_TUNED");
    if (tuned != nullptr && std::strcmp(tuned, "1") == 0) return;
    const char *largeCache = std::getenv("MallocLargeCache");
    const char *aggressive = std::getenv("MallocAggressiveMadvise");
    if (largeCache != nullptr && std::strcmp(largeCache, "0") == 0
        && aggressive != nullptr && std::strcmp(aggressive, "1") == 0) {
        return;
    }
    setenv("MallocLargeCache", "0", 1);
    setenv("MallocAggressiveMadvise", "1", 1);
    setenv("NEATELLE_MALLOC_TUNED", "1", 1);
    char path[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return;
    char resolved[PATH_MAX];
    const char *executable = realpath(path, resolved) != nullptr ? resolved : path;
    execv(executable, *_NSGetArgv());
#endif
}

void releaseIdleMemory() {
#if defined(__APPLE__)
    vm_address_t *zones = nullptr;
    unsigned int zoneCount = 0;
    if (malloc_get_all_zones(mach_task_self(), nullptr, &zones, &zoneCount) == KERN_SUCCESS && zones != nullptr) {
        for (unsigned int i = 0; i < zoneCount; ++i) {
            auto *zone = reinterpret_cast<malloc_zone_t *>(zones[i]);
            if (zone != nullptr) {
                malloc_zone_pressure_relief(zone, 0);
            }
        }
    }
    malloc_zone_pressure_relief(nullptr, 0);
#endif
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

#if defined(__APPLE__)
bool isMallocTag(unsigned int tag) {
    switch (tag) {
    case VM_MEMORY_MALLOC:
    case VM_MEMORY_MALLOC_SMALL:
    case VM_MEMORY_MALLOC_LARGE:
    case VM_MEMORY_MALLOC_HUGE:
    case VM_MEMORY_SBRK:
    case VM_MEMORY_REALLOC:
    case VM_MEMORY_MALLOC_TINY:
    case VM_MEMORY_MALLOC_LARGE_REUSABLE:
    case VM_MEMORY_MALLOC_LARGE_REUSED:
    case VM_MEMORY_MALLOC_NANO:
    case VM_MEMORY_MALLOC_MEDIUM:
    case VM_MEMORY_MALLOC_PROB_GUARD:
    case VM_MEMORY_DYLD_MALLOC:
    case VM_MEMORY_TCMALLOC:
        return true;
    default:
        return false;
    }
}

bool isWindowsGraphicsTag(unsigned int tag) {
    switch (tag) {
    case VM_MEMORY_IOKIT:
    case VM_MEMORY_COREGRAPHICS:
    case VM_MEMORY_LAYERKIT:
    case VM_MEMORY_CGIMAGE:
    case VM_MEMORY_COREGRAPHICS_DATA:
    case VM_MEMORY_COREGRAPHICS_SHARED:
    case VM_MEMORY_COREGRAPHICS_FRAMEBUFFERS:
    case VM_MEMORY_COREGRAPHICS_BACKINGSTORES:
    case VM_MEMORY_COREGRAPHICS_XALLOC:
    case VM_MEMORY_IMAGEIO:
    case VM_MEMORY_COREUI:
    case VM_MEMORY_COREUIFILE:
    case VM_MEMORY_IOSURFACE:
    case VM_MEMORY_IOACCELERATOR:
        return true;
    default:
        return false;
    }
}

bool isFrameworkTag(unsigned int tag) {
    switch (tag) {
    case VM_MEMORY_APPKIT:
    case VM_MEMORY_FOUNDATION:
    case VM_MEMORY_CORESERVICES:
    case VM_MEMORY_COREDATA:
    case VM_MEMORY_COREDATA_OBJECTIDS:
    case VM_MEMORY_SWIFT_RUNTIME:
    case VM_MEMORY_SWIFT_METADATA:
    case VM_MEMORY_DYLD:
    case VM_MEMORY_DYLIB:
    case VM_MEMORY_OBJC_DISPATCHERS:
        return true;
    default:
        return false;
    }
}

struct MemoryCategoryCache {
    std::mutex mutex;
    bool valid = false;
    double windowsGraphicsMB = 0;
    double appMemoryMB = 0;
    double frameworksMB = 0;
    double stacksMB = 0;
    double otherMemoryMB = 0;
};

MemoryCategoryCache &memoryCategoryCache() {
    static MemoryCategoryCache cache;
    return cache;
}

void clampMemoryCategories(DiagnosticsSnapshot &result) {
    const double accounted = result.windowsGraphicsMB + result.appMemoryMB + result.frameworksMB
        + result.stacksMB + result.otherMemoryMB;
    if (result.footprintMB > accounted) {
        result.otherMemoryMB += result.footprintMB - accounted;
    } else if (accounted > result.footprintMB && result.footprintMB > 0.0) {
        // Shared window surfaces can be counted as dirty even after they leave
        // the process footprint. Keep the breakdown inside Memory.
        double overflow = accounted - result.footprintMB;
        auto drop = [&](double &bucket) {
            const double amount = std::min(bucket, overflow);
            bucket -= amount;
            overflow -= amount;
        };
        drop(result.windowsGraphicsMB);
        drop(result.otherMemoryMB);
        drop(result.appMemoryMB);
        drop(result.frameworksMB);
        drop(result.stacksMB);
    }
}

void storeMemoryCategories(const DiagnosticsSnapshot &result) {
    auto &cache = memoryCategoryCache();
    std::lock_guard<std::mutex> lock(cache.mutex);
    cache.valid = true;
    cache.windowsGraphicsMB = result.windowsGraphicsMB;
    cache.appMemoryMB = result.appMemoryMB;
    cache.frameworksMB = result.frameworksMB;
    cache.stacksMB = result.stacksMB;
    cache.otherMemoryMB = result.otherMemoryMB;
}

bool applyCachedMemoryCategories(DiagnosticsSnapshot &result) {
    auto &cache = memoryCategoryCache();
    std::lock_guard<std::mutex> lock(cache.mutex);
    if (!cache.valid) return false;
    result.windowsGraphicsMB = cache.windowsGraphicsMB;
    result.appMemoryMB = cache.appMemoryMB;
    result.frameworksMB = cache.frameworksMB;
    result.stacksMB = cache.stacksMB;
    result.otherMemoryMB = cache.otherMemoryMB;
    clampMemoryCategories(result);
    return true;
}

void collectDirtyMemoryCategories(DiagnosticsSnapshot &result) {
    constexpr double kMB = 1024.0 * 1024.0;
    const auto pageSize = static_cast<std::uint64_t>(vm_kernel_page_size);
    mach_vm_address_t address = 0;
    natural_t depth = 0;
    std::uint64_t windowsBytes = 0;
    std::uint64_t appBytes = 0;
    std::uint64_t frameworkBytes = 0;
    std::uint64_t stackBytes = 0;
    std::uint64_t otherBytes = 0;

    for (int step = 0; step < 100000; ++step) {
        mach_vm_size_t size = 0;
        vm_region_submap_info_data_64_t info{};
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        const kern_return_t status = mach_vm_region_recurse(
            mach_task_self(),
            &address,
            &size,
            &depth,
            reinterpret_cast<vm_region_recurse_info_t>(&info),
            &count
        );
        if (status != KERN_SUCCESS) {
            break;
        }
        if (info.is_submap) {
            ++depth;
            continue;
        }

        // phys_footprint keeps swapped-out dirty pages. pages_dirtied is only
        // the resident subset, so a swapping Mac would otherwise dump most of
        // Memory into Other.
        const std::uint64_t dirtyBytes =
            (static_cast<std::uint64_t>(info.pages_dirtied)
             + static_cast<std::uint64_t>(info.pages_swapped_out)) * pageSize;
        if (dirtyBytes > 0) {
            if (isWindowsGraphicsTag(info.user_tag)) {
                windowsBytes += dirtyBytes;
            } else if (isMallocTag(info.user_tag)) {
                appBytes += dirtyBytes;
            } else if (isFrameworkTag(info.user_tag)) {
                frameworkBytes += dirtyBytes;
            } else if (info.user_tag == VM_MEMORY_STACK) {
                stackBytes += dirtyBytes;
            } else {
                otherBytes += dirtyBytes;
            }
        }
        address += size;
    }

    result.windowsGraphicsMB = static_cast<double>(windowsBytes) / kMB;
    result.appMemoryMB = static_cast<double>(appBytes) / kMB;
    result.frameworksMB = static_cast<double>(frameworkBytes) / kMB;
    result.stacksMB = static_cast<double>(stackBytes) / kMB;
    result.otherMemoryMB = static_cast<double>(otherBytes) / kMB;
    clampMemoryCategories(result);
    storeMemoryCategories(result);
}
#endif

DiagnosticsSnapshot collectDiagnostics(bool walkRegions) {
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
    if (walkRegions || !applyCachedMemoryCategories(result)) {
        collectDirtyMemoryCategories(result);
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

DiagnosticsSnapshot diagnostics() {
    return collectDiagnostics(true);
}

DiagnosticsSnapshot diagnosticsSummary() {
    return collectDiagnostics(false);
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
    if (isRenaming || option || control) {
        return NotesPanelKeyAction::none;
    }
    if (command) {
        if (!shift && keyCode == 0) {
            return NotesPanelKeyAction::selectAll; // Cmd + A
        }
        return NotesPanelKeyAction::none;
    }
    if (shift) {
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

std::string nextNoteIdAfterDeletion(const StringVector &orderedIds,
                                    const StringVector &deletedIds) {
    if (orderedIds.empty() || deletedIds.empty()) {
        return {};
    }
    std::unordered_set<std::string> deletedSet(deletedIds.begin(), deletedIds.end());
    std::ptrdiff_t firstDeletedIndex = -1;
    for (std::size_t i = 0; i < orderedIds.size(); ++i) {
        if (deletedSet.contains(orderedIds[i])) {
            firstDeletedIndex = static_cast<std::ptrdiff_t>(i);
            break;
        }
    }
    if (firstDeletedIndex < 0) {
        return {};
    }
    // Prefer the first surviving note directly below the first deleted item.
    for (std::size_t i = static_cast<std::size_t>(firstDeletedIndex) + 1; i < orderedIds.size(); ++i) {
        if (!deletedSet.contains(orderedIds[i])) {
            return orderedIds[i];
        }
    }
    // Otherwise fall back to the nearest surviving note directly above it.
    for (std::ptrdiff_t i = firstDeletedIndex - 1; i >= 0; --i) {
        const auto idx = static_cast<std::size_t>(i);
        if (!deletedSet.contains(orderedIds[idx])) {
            return orderedIds[idx];
        }
    }
    return {};
}

namespace {

std::ptrdiff_t indexOfId(const StringVector &orderedIds, const std::string &target) {
    if (target.empty()) return -1;
    for (std::size_t i = 0; i < orderedIds.size(); ++i) {
        if (orderedIds[i] == target) {
            return static_cast<std::ptrdiff_t>(i);
        }
    }
    return -1;
}

StringVector orderedSelectionSubset(const StringVector &orderedIds,
                                    const std::unordered_set<std::string> &selectedSet) {
    StringVector result;
    result.reserve(selectedSet.size());
    for (const auto &id : orderedIds) {
        if (selectedSet.contains(id)) {
            result.push_back(id);
        }
    }
    return result;
}

NoteSelectionUpdate makeSelectionUpdate(const NoteSelectionState &previous,
                                        NoteSelectionState next) {
    NoteSelectionUpdate update;
    update.selectionChanged = (previous.selectedIds != next.selectedIds);
    update.primaryChanged = (previous.primaryId != next.primaryId);
    update.state = std::move(next);
    return update;
}

} // namespace

NoteSelectionUpdate applyNoteSelectionClick(const NoteSelectionState &previous,
                                            const StringVector &orderedIds,
                                            const std::string &clickedId,
                                            bool shift,
                                            bool command) {
    const std::ptrdiff_t clickedIndex = indexOfId(orderedIds, clickedId);
    if (clickedIndex < 0) {
        return makeSelectionUpdate(previous, previous);
    }

    std::unordered_set<std::string> selectedSet(previous.selectedIds.begin(), previous.selectedIds.end());
    NoteSelectionState next = previous;

    if (shift && command) {
        std::string anchor = previous.anchorId;
        std::ptrdiff_t anchorIndex = indexOfId(orderedIds, anchor);
        if (anchorIndex < 0) {
            anchor = previous.primaryId;
            anchorIndex = indexOfId(orderedIds, anchor);
        }
        if (anchorIndex < 0) {
            anchor = clickedId;
            anchorIndex = clickedIndex;
        }
        const auto lo = static_cast<std::size_t>(std::min(anchorIndex, clickedIndex));
        const auto hi = static_cast<std::size_t>(std::max(anchorIndex, clickedIndex));
        for (std::size_t i = lo; i <= hi; ++i) {
            selectedSet.insert(orderedIds[i]);
        }
        next.selectedIds = orderedSelectionSubset(orderedIds, selectedSet);
        next.anchorId = anchor;
        next.primaryId = clickedId;
        return makeSelectionUpdate(previous, std::move(next));
    }

    if (shift) {
        std::string anchor = previous.anchorId;
        std::ptrdiff_t anchorIndex = indexOfId(orderedIds, anchor);
        if (anchorIndex < 0) {
            anchor = previous.primaryId;
            anchorIndex = indexOfId(orderedIds, anchor);
        }
        if (anchorIndex < 0) {
            anchor = clickedId;
            anchorIndex = clickedIndex;
        }
        const auto lo = static_cast<std::size_t>(std::min(anchorIndex, clickedIndex));
        const auto hi = static_cast<std::size_t>(std::max(anchorIndex, clickedIndex));
        selectedSet.clear();
        for (std::size_t i = lo; i <= hi; ++i) {
            selectedSet.insert(orderedIds[i]);
        }
        next.selectedIds = orderedSelectionSubset(orderedIds, selectedSet);
        next.anchorId = anchor;
        next.primaryId = clickedId;
        return makeSelectionUpdate(previous, std::move(next));
    }

    if (command) {
        if (selectedSet.contains(clickedId)) {
            selectedSet.erase(clickedId);
            next.selectedIds = orderedSelectionSubset(orderedIds, selectedSet);
            if (next.selectedIds.empty()) {
                next.primaryId.clear();
                next.anchorId.clear();
            } else {
                if (next.primaryId == clickedId) {
                    next.primaryId = next.selectedIds.back();
                }
                if (next.anchorId == clickedId) {
                    next.anchorId = next.primaryId;
                }
            }
        } else {
            selectedSet.insert(clickedId);
            next.selectedIds = orderedSelectionSubset(orderedIds, selectedSet);
            next.primaryId = clickedId;
            next.anchorId = clickedId;
        }
        return makeSelectionUpdate(previous, std::move(next));
    }

    next.selectedIds = {clickedId};
    next.primaryId = clickedId;
    next.anchorId = clickedId;
    return makeSelectionUpdate(previous, std::move(next));
}

NoteSelectionUpdate applyNoteSelectAll(const NoteSelectionState &previous,
                                       const StringVector &orderedIds) {
    NoteSelectionState next;
    if (orderedIds.empty()) {
        return makeSelectionUpdate(previous, std::move(next));
    }
    next.selectedIds = orderedIds;
    if (indexOfId(orderedIds, previous.primaryId) >= 0) {
        next.primaryId = previous.primaryId;
    } else {
        next.primaryId = orderedIds.front();
    }
    if (indexOfId(orderedIds, previous.anchorId) >= 0) {
        next.anchorId = previous.anchorId;
    } else {
        next.anchorId = next.primaryId;
    }
    return makeSelectionUpdate(previous, std::move(next));
}

NoteSelectionUpdate applyNoteRightClick(const NoteSelectionState &previous,
                                        const StringVector &orderedIds,
                                        const std::string &clickedId) {
    if (indexOfId(orderedIds, clickedId) < 0) {
        return makeSelectionUpdate(previous, previous);
    }
    const bool alreadySelected = std::ranges::find(previous.selectedIds, clickedId) != previous.selectedIds.end();
    if (alreadySelected) {
        return makeSelectionUpdate(previous, previous);
    }
    NoteSelectionState next;
    next.selectedIds = {clickedId};
    next.primaryId = clickedId;
    next.anchorId = clickedId;
    return makeSelectionUpdate(previous, std::move(next));
}

NoteSelectionUpdate reconcileNoteSelection(const NoteSelectionState &previous,
                                           const StringVector &orderedIds,
                                           const std::string &fallbackPrimaryId) {
    if (orderedIds.empty()) {
        return makeSelectionUpdate(previous, NoteSelectionState{});
    }
    std::unordered_set<std::string> selectedSet(previous.selectedIds.begin(), previous.selectedIds.end());
    StringVector filtered = orderedSelectionSubset(orderedIds, selectedSet);

    NoteSelectionState next;
    if (filtered.empty() && indexOfId(orderedIds, fallbackPrimaryId) >= 0) {
        filtered.push_back(fallbackPrimaryId);
    }
    next.selectedIds = std::move(filtered);

    if (next.selectedIds.empty()) {
        next.primaryId.clear();
        next.anchorId.clear();
    } else {
        const auto inSelected = [&](const std::string &id) {
            return !id.empty() && std::ranges::find(next.selectedIds, id) != next.selectedIds.end();
        };
        if (inSelected(previous.primaryId)) {
            next.primaryId = previous.primaryId;
        } else if (inSelected(fallbackPrimaryId)) {
            next.primaryId = fallbackPrimaryId;
        } else {
            next.primaryId = next.selectedIds.front();
        }
        if (indexOfId(orderedIds, previous.anchorId) >= 0) {
            next.anchorId = previous.anchorId;
        } else {
            next.anchorId = next.primaryId;
        }
    }
    return makeSelectionUpdate(previous, std::move(next));
}

NoteRowSelectionCorners noteRowSelectionCorners(const StringVector &orderedIds,
                                                const StringVector &selectedIds,
                                                const std::string &noteId) {
    NoteRowSelectionCorners corners;
    const std::ptrdiff_t index = indexOfId(orderedIds, noteId);
    if (index < 0 || selectedIds.empty()) {
        return corners;
    }
    const auto isSelected = [&](const std::string &id) {
        return std::ranges::find(selectedIds, id) != selectedIds.end();
    };
    if (!isSelected(noteId)) {
        return corners;
    }
    corners.isSelected = true;
    if (index > 0) {
        corners.connectTop = isSelected(orderedIds[static_cast<std::size_t>(index - 1)]);
    }
    if (static_cast<std::size_t>(index + 1) < orderedIds.size()) {
        corners.connectBottom = isSelected(orderedIds[static_cast<std::size_t>(index + 1)]);
    }
    return corners;
}

bool allSelectedNotesPinned(const StringVector &selectedIds,
                            const StringVector &pinnedIds) {
    if (selectedIds.empty()) return false;
    std::unordered_set<std::string> pinnedSet(pinnedIds.begin(), pinnedIds.end());
    return std::ranges::all_of(selectedIds, [&](const std::string &id) {
        return pinnedSet.contains(id);
    });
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

bool writeGateWasReached() {
    return writeGateReached.load(std::memory_order_acquire);
}

void setLibraryLoadGate(bool enabled) {
    libraryLoadGateReleased.store(!enabled, std::memory_order_release);
    libraryLoadGateReached.store(false, std::memory_order_release);
    libraryLoadGateArmed.store(enabled, std::memory_order_release);
}

void releaseLibraryLoadGate() {
    libraryLoadGateArmed.store(false, std::memory_order_release);
    libraryLoadGateReleased.store(true, std::memory_order_release);
}

bool libraryLoadGateWasReached() {
    return libraryLoadGateReached.load(std::memory_order_acquire);
}

} // namespace Testing

} // namespace NeatelleCore

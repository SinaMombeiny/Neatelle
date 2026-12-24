// Concurrency tests for the core save path. Linked into the SwiftPM test
// target, so the core runs exactly as the app builds it.
#include "NeatelleCore.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>

namespace NeatelleCore {
namespace Testing {
void setWriteGate(bool enabled);
void releaseWriteGate();
bool writeGateWasReached();
void setLibraryLoadGate(bool enabled);
void releaseLibraryLoadGate();
bool libraryLoadGateWasReached();
} // namespace Testing
} // namespace NeatelleCore

namespace {

int failures = 0;

void check(bool condition, const char *expression, int line) {
    if (condition) return;
    ++failures;
    std::fprintf(stderr, "FAIL CoreBehaviorTests.cpp:%d: %s\n", line, expression);
}

#define CHECK(expression) check(static_cast<bool>(expression), #expression, __LINE__)

const std::string &originalHome() {
    static const std::string value = [] {
        const auto home = std::getenv("HOME");
        return home != nullptr ? std::string(home) : std::string();
    }();
    return value;
}

std::string isolatedHome(const char *name) {
    static std::atomic<unsigned long long> counter{0};
    const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
    const auto home = std::filesystem::temp_directory_path() /
        (std::string(name) + "-" + std::to_string(stamp) + "-" + std::to_string(counter.fetch_add(1)));
    std::error_code error;
    std::filesystem::create_directories(home / "Documents" / "Neatelle Drafts" / "Drafts", error);
    setenv("HOME", home.string().c_str(), 1);
    return home.string();
}

void restoreHome(const std::string &home) {
    std::error_code error;
    std::filesystem::remove_all(home, error);
    if (!originalHome().empty()) setenv("HOME", originalHome().c_str(), 1);
}

/// A read must return while a save is writing files, not wait for the disk.
void testReadIsNotBlockedBySlowSave() {
    const std::string home = isolatedHome("NeatelleSaveConcurrency");
    NeatelleCore::initialize();
    NeatelleCore::setBody(std::string(64 * 1024, 'x'));

    NeatelleCore::Testing::setWriteGate(true);
    std::atomic<bool> saveFinished{false};
    std::thread saver([&] {
        NeatelleCore::save();
        saveFinished = true;
    });
    // A regression would block the read below forever; fail instead of hang.
    std::thread watchdog([] {
        std::this_thread::sleep_for(std::chrono::seconds(5));
        NeatelleCore::Testing::releaseWriteGate();
    });

    // The gate is only reached once the saver is inside the write.
    std::this_thread::sleep_for(std::chrono::milliseconds(100));
    CHECK(!saveFinished.load());

    const auto start = std::chrono::steady_clock::now();
    const std::string body = NeatelleCore::bodyString();
    const double elapsedMs = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - start).count();
    CHECK(body.size() == 64 * 1024);
    CHECK(elapsedMs < 1000.0);

    NeatelleCore::Testing::releaseWriteGate();
    saver.join();
    watchdog.join();
    CHECK(saveFinished.load());

    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Edits made while a save is in flight must still be persisted afterwards.
void testEditsDuringSaveAreNotLost() {
    const std::string home = isolatedHome("NeatelleSaveRace");
    NeatelleCore::initialize();
    NeatelleCore::setBody("first");

    NeatelleCore::Testing::setWriteGate(true);
    std::thread saver([] { NeatelleCore::save(); });
    std::this_thread::sleep_for(std::chrono::milliseconds(100));

    NeatelleCore::setBody("second");
    NeatelleCore::Testing::releaseWriteGate();
    saver.join();

    // The save wrote "first"; the dirty flag must survive for "second".
    NeatelleCore::save();
    const auto notePath = std::filesystem::path(home) / "Documents" /
        "Neatelle Drafts" / "Drafts" / (NeatelleCore::activeNoteIdString() + ".json");
    std::ifstream input(notePath, std::ios::binary);
    const std::string contents((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
    CHECK(contents.find("second") != std::string::npos);

    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Expired trash is removed at initialize; fresh trash survives.
void testTrashExpiry() {
    const std::string home = isolatedHome("NeatelleTrashExpiry");
    const auto trash = std::filesystem::path(home) / "Documents" / "Neatelle Drafts" / "RecentlyDeleted";
    std::error_code error;
    std::filesystem::create_directories(trash, error);
    const long long now = std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    const auto write = [&](const std::string &name, long long deletedAt) {
        std::ofstream out(trash / (name + ".json"), std::ios::binary);
        out << "{\"title\":\"" << name << "\",\"body\":\"x\",\"modifiedAt\":" << now
            << ",\"deletedAt\":" << deletedAt << "}";
    };
    write("old", now - 31LL * 24 * 60 * 60);
    write("fresh", now - 1LL * 24 * 60 * 60);

    NeatelleCore::initialize();
    NeatelleCore::startLibraryLoad();
    NeatelleCore::waitForLibraryLoad();
    CHECK(!std::filesystem::exists(trash / "old.json"));
    CHECK(std::filesystem::exists(trash / "fresh.json"));
    const auto items = NeatelleCore::deletedNotesList();
    CHECK(items.size() == 1);
    if (!items.empty()) CHECK(items[0].id == "fresh");
    NeatelleCore::shutdown();
    restoreHome(home);
}

/// The range-scoped indentation query must return exactly what filtering a
/// full scan would.
void testRangeIndentationMatchesFullScan() {
    const std::string sample =
        "    alpha\n  beta\n\tgamma\n   delta\nepsilon\n\ttab\tmixed\n\n  tail\n";
    const auto full = NeatelleCore::lineIndentationColumns(sample, 4);
    for (const std::int64_t start : {0, 3, 10, 16, 30, 55}) {
        for (const std::int64_t length : {1, 6, 20, 100}) {
            NeatelleCore::LineIndentationVector expected;
            const std::int64_t end = start + length;
            for (const auto &line : full) {
                if (line.columns <= 0) continue;
                const auto interStart = std::max(line.start, start);
                const auto interEnd = std::min(line.start + line.length, end);
                if (interEnd > interStart) {
                    expected.push_back({interStart, interEnd - interStart, line.columns});
                }
            }
            const auto ranged = NeatelleCore::lineIndentationColumnsInRange(sample, start, length, 4);
            CHECK(ranged.size() == expected.size());
            for (std::size_t index = 0; index < std::min(ranged.size(), expected.size()); ++index) {
                CHECK(ranged[index].start == expected[index].start);
                CHECK(ranged[index].length == expected[index].length);
                CHECK(ranged[index].columns == expected[index].columns);
            }
        }
    }
}

/// Serializing a document with several code blocks round-trips the source.
void testSerializeWithMultipleCodeBlocks() {
    const std::string markdown =
        "alpha **bold**\n```python\nprint(1)\n```\nbeta\n```swift\nlet x = 1\n```\ngamma [link](https://example.com)";
    const auto parsed = NeatelleCore::parseMarkdownDoc(markdown);
    NeatelleCore::SpanVector plainSpans;
    NeatelleCore::CodeBlockSpanVector blocks;
    for (const auto &span : parsed.spans) {
        if (span.kind == "code") {
            // ASCII sample, so UTF-16 offsets equal byte offsets.
            blocks.push_back({span.start, span.length,
                              parsed.text.substr(static_cast<std::size_t>(span.start),
                                                 static_cast<std::size_t>(span.length)),
                              span.value});
        } else {
            plainSpans.push_back(span);
        }
    }
    CHECK(blocks.size() == 2);
    const auto serialized = NeatelleCore::serializeMarkdownDocWithCodeBlocks(parsed.text, plainSpans, blocks);
    CHECK(serialized == markdown);
}

/// Field lookups must match top-level JSON fields, not text inside the body:
/// a note containing `"fontSize"` or `"deletedAt"` in its body must not
/// corrupt its own parsing or expire it from the trash.
void testJsonKeysInsideBodyAreIgnored() {
    const std::string home = isolatedHome("NeatelleJsonKeys");
    const auto root = std::filesystem::path(home) / "Documents" / "Neatelle Drafts";
    std::error_code error;
    std::filesystem::create_directories(root / "Drafts", error);
    std::filesystem::create_directories(root / "RecentlyDeleted", error);
    const long long now = std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    // Body text that, escaped, still contains the literal quoted keys.
    const std::string body = "talking about \\\"fontSize\\\": 99 and \\\"deletedAt\\\": 1 here";
    std::ofstream(root / "Drafts" / "nkey-0.json", std::ios::binary)
        << "{\"title\":\"Key note\",\"body\":\"" << body << "\",\"modifiedAt\":" << now << "}";
    std::ofstream(root / "RecentlyDeleted" / "nold-0.json", std::ios::binary)
        << "{\"title\":\"Trashed\",\"body\":\"" << body << "\",\"modifiedAt\":" << now
        << ",\"deletedAt\":" << now << "}";
    std::ofstream(root / "ActiveNote.txt") << "nkey-0";

    NeatelleCore::initialize();
    NeatelleCore::startLibraryLoad();
    NeatelleCore::waitForLibraryLoad();
    CHECK(NeatelleCore::noteFontSize() == 0.0);
    CHECK(std::string(NeatelleCore::bodyString()).find("fontSize") != std::string::npos);
    const auto trash = NeatelleCore::deletedNotesList();
    CHECK(trash.size() == 1);
    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Selecting another note queues the outgoing snapshot for the autosave worker
/// off the main path, yet selecting back immediately still sees those edits.
void testSwitchSnapshotIsAsyncAndKeepsNewestEdits() {
    const std::string home = isolatedHome("NeatelleSwitchAsync");
    NeatelleCore::initialize();
    NeatelleCore::setBody("first draft");
    NeatelleCore::save();
    const std::string first = NeatelleCore::activeNoteIdString();
    const std::string second = NeatelleCore::createNoteString();
    NeatelleCore::setBody("second draft");
    NeatelleCore::save();
    CHECK(NeatelleCore::selectNote(first));
    CHECK(NeatelleCore::bodyString() == "first draft");

    NeatelleCore::setBody("first latest");
    const auto bytes = NeatelleCore::activeNoteByteCount();
    CHECK(bytes == std::string("first latest").size());

    NeatelleCore::Testing::setWriteGate(true);
    std::thread watchdog([] {
        std::this_thread::sleep_for(std::chrono::milliseconds(5000));
        NeatelleCore::Testing::releaseWriteGate();
    });
    const auto start = std::chrono::steady_clock::now();
    CHECK(NeatelleCore::selectNote(second));
    const double elapsedMs = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - start).count();
    CHECK(elapsedMs < 1000.0);
    CHECK(NeatelleCore::bodyString() == "second draft");

    // Wait until the worker has actually swapped the snapshot into its
    // in-flight batch, so this exercises the hard case rather than racing the
    // queue handoff.
    for (int attempt = 0; attempt < 200 && !NeatelleCore::Testing::writeGateWasReached(); ++attempt) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    CHECK(NeatelleCore::Testing::writeGateWasReached());

    // The newest edit is still serviced from the in-flight snapshot even while
    // the worker is blocked in disk I/O.
    CHECK(NeatelleCore::selectNote(first));
    CHECK(NeatelleCore::bodyString() == "first latest");
    NeatelleCore::setBody("first newer");
    CHECK(NeatelleCore::selectNote(second));
    CHECK(NeatelleCore::selectNote(first));
    CHECK(NeatelleCore::bodyString() == "first newer");
    CHECK(NeatelleCore::selectNote(second));

    NeatelleCore::Testing::releaseWriteGate();
    watchdog.join();
    NeatelleCore::shutdown();

    const auto notes = std::filesystem::path(home) / "Documents" / "Neatelle Drafts" / "Drafts";
    const auto readNote = [&](const std::string &identifier) {
        std::ifstream input(notes / (identifier + ".json"), std::ios::binary);
        return std::string((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
    };
    CHECK(readNote(first).find("first newer") != std::string::npos);
    CHECK(readNote(second).find("second draft") != std::string::npos);
    restoreHome(home);
}

/// First launch must load only the active note and settings; the sidebar and
/// trash library are populated asynchronously.
void testInitializeDefersLibraryLoad() {
    const std::string home = isolatedHome("NeatelleDeferredLibrary");
    const auto root = std::filesystem::path(home) / "Documents" / "Neatelle Drafts";
    const auto notes = root / "Drafts";
    const auto trash = root / "RecentlyDeleted";
    std::error_code error;
    std::filesystem::create_directories(notes, error);
    std::filesystem::create_directories(trash, error);
    const long long now = std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    std::ofstream(notes / "nactive-0.json", std::ios::binary)
        << "{\"title\":\"A\",\"body\":\"active body\",\"modifiedAt\":" << now << "}";
    std::ofstream(notes / "nother-1.json", std::ios::binary)
        << "{\"title\":\"B\",\"body\":\"other body\",\"modifiedAt\":" << now - 1 << "}";
    std::ofstream(trash / "ntrash-0.json", std::ios::binary)
        << "{\"title\":\"T\",\"body\":\"trashed body\",\"modifiedAt\":" << now
        << ",\"deletedAt\":" << now << "}";
    std::ofstream(root / "ActiveNote.txt") << "nactive-0";

    NeatelleCore::initialize();
    CHECK(!NeatelleCore::isLibraryLoaded());
    CHECK(NeatelleCore::bodyString() == "active body");
    auto summaries = NeatelleCore::notesList();
    CHECK(summaries.size() == 1);
    if (!summaries.empty()) CHECK(summaries[0].id == "nactive-0");
    CHECK(NeatelleCore::deletedNotesList().empty());

    NeatelleCore::startLibraryLoad();
    NeatelleCore::waitForLibraryLoad();
    CHECK(NeatelleCore::isLibraryLoaded());
    summaries = NeatelleCore::notesList();
    CHECK(summaries.size() == 2);
    bool foundActive = false;
    bool foundOther = false;
    for (const auto &summary : summaries) {
        foundActive = foundActive || summary.id == "nactive-0";
        foundOther = foundOther || summary.id == "nother-1";
    }
    CHECK(foundActive);
    CHECK(foundOther);
    const auto deleted = NeatelleCore::deletedNotesList();
    CHECK(deleted.size() == 1);
    if (!deleted.empty()) CHECK(deleted[0].id == "ntrash-0");

    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Mutations made while the background scan is paused must win over stale
/// scan results and tombstones must keep deleted items from reappearing.
void testLibraryLoadPreservesConcurrentMutations() {
    const std::string home = isolatedHome("NeatelleLibraryRace");
    const auto root = std::filesystem::path(home) / "Documents" / "Neatelle Drafts";
    const auto notesDir = root / "Drafts";
    const auto trashDir = root / "RecentlyDeleted";
    std::error_code error;
    std::filesystem::create_directories(notesDir, error);
    std::filesystem::create_directories(trashDir, error);
    const long long now = std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    const auto write = [&](const std::filesystem::path &path, const std::string &title,
                           const std::string &body, long long modified, long long deleted) {
        std::ofstream out(path, std::ios::binary);
        out << "{\"title\":\"" << title << "\",\"body\":\"" << body
            << "\",\"modifiedAt\":" << modified;
        if (deleted > 0) out << ",\"deletedAt\":" << deleted;
        out << "}";
    };
    write(notesDir / "nactive-0.json", "A", "active body", now, 0);
    write(notesDir / "nother-1.json", "B", "other body", now - 1, 0);
    write(notesDir / "nthird-2.json", "C", "third body", now - 2, 0);
    write(trashDir / "ntrash-3.json", "T", "trash body", now, now);
    write(trashDir / "ntrash-4.json", "T2", "restore body", now, now);
    std::ofstream(root / "ActiveNote.txt") << "nactive-0";

    NeatelleCore::initialize();
    NeatelleCore::Testing::setLibraryLoadGate(true);
    NeatelleCore::startLibraryLoad();
    bool gateReached = false;
    for (int attempt = 0; attempt < 400 && !gateReached; ++attempt) {
        gateReached = NeatelleCore::Testing::libraryLoadGateWasReached();
        if (!gateReached) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    CHECK(gateReached);
    if (gateReached) {
        NeatelleCore::setBody("active edited");
        CHECK(NeatelleCore::renameNote("nthird-2", "Renamed C"));
        CHECK(NeatelleCore::deleteNote("nother-1"));
        CHECK(NeatelleCore::permanentlyDeleteNote("ntrash-3"));
        CHECK(NeatelleCore::restoreNote("ntrash-4"));
    }
    NeatelleCore::Testing::releaseLibraryLoadGate();
    NeatelleCore::waitForLibraryLoad();
    CHECK(NeatelleCore::isLibraryLoaded());
    CHECK(!std::filesystem::exists(notesDir / "nother-1.json"));
    CHECK(!std::filesystem::exists(trashDir / "ntrash-3.json"));
    CHECK(std::filesystem::exists(notesDir / "ntrash-4.json"));
    CHECK(!std::filesystem::exists(trashDir / "ntrash-4.json"));

    const auto notes = NeatelleCore::notesList();
    CHECK(notes.size() == 3);
    const NeatelleCore::NoteSummaryItem *active = nullptr;
    const NeatelleCore::NoteSummaryItem *renamed = nullptr;
    const NeatelleCore::NoteSummaryItem *restored = nullptr;
    for (const auto &summary : notes) {
        CHECK(summary.id != "nother-1");
        if (summary.id == "nactive-0") active = &summary;
        if (summary.id == "nthird-2") renamed = &summary;
        if (summary.id == "ntrash-4") restored = &summary;
    }
    CHECK(active != nullptr);
    CHECK(renamed != nullptr);
    CHECK(restored != nullptr);
    if (active != nullptr) CHECK(active->preview == "active edited");
    if (renamed != nullptr) CHECK(renamed->title == "Renamed C");
    if (restored != nullptr) CHECK(restored->active);

    const auto deleted = NeatelleCore::deletedNotesList();
    CHECK(deleted.size() == 1);
    if (!deleted.empty()) CHECK(deleted[0].id == "nother-1");
    CHECK(NeatelleCore::diagnostics().deletedNotesCount == 1);

    NeatelleCore::Testing::releaseLibraryLoadGate();
    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Shutting down during a background scan must stop/join the worker, and a
/// later initialize must be able to start a fresh scan cleanly.
void testShutdownDuringLibraryLoadResetsCleanly() {
    const std::string home = isolatedHome("NeatelleLibraryShutdown");
    const auto root = std::filesystem::path(home) / "Documents" / "Neatelle Drafts";
    const auto notes = root / "Drafts";
    const auto trash = root / "RecentlyDeleted";
    std::error_code error;
    std::filesystem::create_directories(notes, error);
    std::filesystem::create_directories(trash, error);
    const long long now = std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    std::ofstream(notes / "nactive-0.json", std::ios::binary)
        << "{\"title\":\"A\",\"body\":\"active body\",\"modifiedAt\":" << now << "}";
    std::ofstream(notes / "nother-1.json", std::ios::binary)
        << "{\"title\":\"B\",\"body\":\"other body\",\"modifiedAt\":" << now - 1 << "}";
    std::ofstream(trash / "ntrash-0.json", std::ios::binary)
        << "{\"title\":\"T\",\"body\":\"trashed body\",\"modifiedAt\":" << now
        << ",\"deletedAt\":" << now << "}";
    std::ofstream(root / "ActiveNote.txt") << "nactive-0";

    NeatelleCore::initialize();
    NeatelleCore::Testing::setLibraryLoadGate(true);
    NeatelleCore::startLibraryLoad();
    bool gateReached = false;
    for (int attempt = 0; attempt < 400 && !gateReached; ++attempt) {
        gateReached = NeatelleCore::Testing::libraryLoadGateWasReached();
        if (!gateReached) std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    CHECK(gateReached);
    NeatelleCore::shutdown();
    NeatelleCore::Testing::releaseLibraryLoadGate();
    CHECK(!NeatelleCore::isLibraryLoaded());

    NeatelleCore::initialize();
    CHECK(!NeatelleCore::isLibraryLoaded());
    NeatelleCore::startLibraryLoad();
    NeatelleCore::waitForLibraryLoad();
    CHECK(NeatelleCore::isLibraryLoaded());
    CHECK(NeatelleCore::notesList().size() == 2);
    CHECK(NeatelleCore::deletedNotesList().size() == 1);
    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Inline formatting spans that cross newlines (e.g. pressing Enter at the
/// start, middle, or end of formatted text) must never wrap line terminators
/// in Markdown/HTML delimiters or leak raw markers back into parsed plain text.
void testFormattingAcrossNewlinesNeverLeaksMarkers() {
    const std::string text = "Lorem ipsum dolor sit amet\n\nconsectetuer adipiscing elit.";
    const std::int64_t len = static_cast<std::int64_t>(text.size());
    const std::vector<std::vector<std::string>> styleSets = {
        {"bold"},
        {"italic"},
        {"underline"},
        {"strike"},
        {"inlineCode"},
        {"bold", "italic"},
        {"bold", "underline"},
        {"bold", "strike"},
        {"italic", "underline"},
        {"bold", "italic", "underline", "strike"},
    };
    const std::vector<std::pair<std::int64_t, std::int64_t>> ranges = {
        {0, 27},       // first line + trailing '\n'
        {0, 28},       // first line + '\n\n'
        {0, len},      // entire document across blank line
        {6, 21},       // middle of line 1 across '\n'
        {26, 2},       // pure '\n\n'
        {26, 15},      // leading '\n\n' + start of line 2
    };

    for (const auto &styles : styleSets) {
        for (const auto &[start, length] : ranges) {
            NeatelleCore::SpanVector spans;
            for (const auto &kind : styles) {
                spans.push_back({start, length, kind, ""});
            }
            const std::string serialized = NeatelleCore::serializeMarkdownDoc(text, spans);
            CHECK(serialized.find("<u>\n") == std::string::npos);
            CHECK(serialized.find("\n</u>") == std::string::npos);
            CHECK(serialized.find("<u></u>") == std::string::npos);
            CHECK(serialized.find("****") == std::string::npos);
            CHECK(serialized.find("~~~~") == std::string::npos);
            CHECK(serialized.find("``") == std::string::npos);
            const auto parsed = NeatelleCore::parseMarkdownDoc(serialized);
            CHECK(parsed.text == text);
            CHECK(parsed.text.find("<u>") == std::string::npos);
            CHECK(parsed.text.find("</u>") == std::string::npos);
            CHECK(parsed.text.find("**") == std::string::npos);
            CHECK(parsed.text.find("~~") == std::string::npos);
        }
    }

    // Link spanning a newline should also stay clean on round-trip.
    NeatelleCore::SpanVector linkSpans = {{0, 28, "link", "https://example.com"}};
    const std::string linkSerialized = NeatelleCore::serializeMarkdownDoc(text, linkSpans);
    const auto linkParsed = NeatelleCore::parseMarkdownDoc(linkSerialized);
    CHECK(linkParsed.text == text);
    CHECK(linkParsed.text.find("](") == std::string::npos);

    // CRLF must also stay outside inline delimiters.
    const std::string crlfText = "First\r\nSecond";
    NeatelleCore::SpanVector crlfSpans = {{0, static_cast<std::int64_t>(crlfText.size()), "underline", ""}};
    const std::string crlfSerialized = NeatelleCore::serializeMarkdownDoc(crlfText, crlfSpans);
    CHECK(crlfSerialized == "<u>First</u>\r\n<u>Second</u>");
    CHECK(NeatelleCore::parseMarkdownDoc(crlfSerialized).text == crlfText);
}

/// Sidebar display titles must strip HTML underline tags, inline Markdown
/// delimiters, headings, links, and orphaned tags left by older notes.
void testSidebarTitleStripsInlineMarkupAndOrphanTags() {
    const std::string home = isolatedHome("NeatelleTitleStrip");
    NeatelleCore::initialize();

    const std::vector<std::pair<std::string, std::string>> cases = {
        {"<u>Lorem ipsum dolor sit amet</u>", "Lorem ipsum dolor sit amet"},
        {"<u>Lorem ipsum dolor sit amet", "Lorem ipsum dolor sit amet"},
        {"</u>Lorem ipsum dolor sit amet", "Lorem ipsum dolor sit amet"},
        {"**Bold** and *Italic*", "Bold and Italic"},
        {"~~Strike~~ and `code`", "Strike and code"},
        {"# **Heading** [Link](https://example.com)", "Heading Link"},
        {"***Bold Italic***", "Bold Italic"},
    };
    for (const auto &[body, expected] : cases) {
        NeatelleCore::setBody(body);
        const auto summary = NeatelleCore::activeNoteSummary();
        CHECK(summary.title == expected);
    }

    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Inline Monostyled spans around Enter/newlines must never wrap newlines or
/// emit empty backticks, and must stay separate from fenced code blocks.
void testMonostyledAroundNewlinesRoundTripsCleanly() {
    const std::string text = "\n\n\nNot verified here\n\nNext line";
    NeatelleCore::SpanVector spans = {
        {0, static_cast<std::int64_t>(text.size()), "inlineCode", ""}
    };
    const std::string serialized = NeatelleCore::serializeMarkdownDoc(text, spans);
    CHECK(serialized.find("``") == std::string::npos);
    CHECK(serialized.find("`Not verified here`") != std::string::npos);
    CHECK(serialized.find("`Next line`") != std::string::npos);

    const auto parsed = NeatelleCore::parseMarkdownDoc(serialized);
    CHECK(parsed.text == text);
    for (const auto &span : parsed.spans) {
        if (span.kind != "inlineCode") continue;
        const std::string slice = parsed.text.substr(
            static_cast<std::size_t>(span.start),
            static_cast<std::size_t>(span.length)
        );
        CHECK(!slice.empty());
        CHECK(slice.find('\n') == std::string::npos);
        CHECK(slice.find('\r') == std::string::npos);
    }

    // Fenced code blocks remain distinct from inline Monostyled spans.
    const std::string withCodeBlock = "`inline`\n```swift\nlet x = 1\n```\n`after`";
    const auto parsedMixed = NeatelleCore::parseMarkdownDoc(withCodeBlock);
    int inlineCount = 0;
    int blockCount = 0;
    for (const auto &span : parsedMixed.spans) {
        if (span.kind == "inlineCode") ++inlineCount;
        if (span.kind == "code") ++blockCount;
    }
    CHECK(inlineCount == 2);
    CHECK(blockCount == 1);
}

/// Automatic titles must skip leading blank/whitespace-only lines and strip
/// inline formatting styles before falling back to "New Draft".
void testSidebarTitleSkipsLeadingBlankLines() {
    const std::string home = isolatedHome("NeatelleTitleBlankLines");
    NeatelleCore::initialize();

    const std::vector<std::pair<std::string, std::string>> cases = {
        {"", "New Draft"},
        {"   \t  \n\n  ", "New Draft"},
        {"\nFull macOS app packaging", "Full macOS app packaging"},
        {"\n\n\n   Full macOS app packaging  ", "Full macOS app packaging"},
        {"\r\n\r\n\tTitle after CRLF", "Title after CRLF"},
        {"\n\n**Bold** and *Italic*", "Bold and Italic"},
        {"\n\n<u>Underlined</u>", "Underlined"},
        {"\n\n~~Strikethrough~~", "Strikethrough"},
        {"\n\n`Monostyled title`", "Monostyled title"},
        {"\n<u></u>\n   \nActual visible title", "Actual visible title"},
    };
    for (const auto &[body, expected] : cases) {
        NeatelleCore::setBody(body);
        const auto summary = NeatelleCore::activeNoteSummary();
        CHECK(summary.title == expected);
    }

    // Persists across save and re-selecting another note.
    NeatelleCore::setBody("\n\nPersisted Heading");
    const std::string firstId = NeatelleCore::activeNoteIdString();
    NeatelleCore::save();
    const std::string secondId = NeatelleCore::createNoteString();
    NeatelleCore::setBody("Other note");
    NeatelleCore::save();
    CHECK(NeatelleCore::selectNote(firstId));
    CHECK(NeatelleCore::activeNoteSummary().title == "Persisted Heading");
    (void)secondId;

    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Empty-note detection treats whitespace-only bodies as empty, preserves
/// code blocks/attachments as non-empty, and discardEmptyDraft never deletes
/// the active note or any note with content.
void testEmptyDraftDetectionAndDiscardSafety() {
    CHECK(NeatelleCore::isNoteBodyEmpty(""));
    CHECK(NeatelleCore::isNoteBodyEmpty("   "));
    CHECK(NeatelleCore::isNoteBodyEmpty("\n\n\t\r\n  "));
    CHECK(NeatelleCore::isNoteBodyEmpty("\xC2\xA0\xE2\x80\x8B "));
    CHECK(!NeatelleCore::isNoteBodyEmpty("hello"));
    CHECK(!NeatelleCore::isNoteBodyEmpty("\n\n  a  "));
    CHECK(!NeatelleCore::isNoteBodyEmpty("```python\n\n```"));
    CHECK(!NeatelleCore::isNoteBodyEmpty("\xEF\xBF\xBC")); // U+FFFC attachment

    const std::string home = isolatedHome("NeatelleEmptyDrafts");
    NeatelleCore::initialize();
    NeatelleCore::setBody("Existing saved note");
    NeatelleCore::save();
    const std::string existingId = NeatelleCore::activeNoteIdString();

    const std::string draftId = NeatelleCore::createNoteString();
    NeatelleCore::setBody("   \n\n");
    NeatelleCore::save();
    // Cannot discard the currently active note.
    CHECK(!NeatelleCore::discardEmptyDraft(draftId));
    // Cannot discard a non-empty existing note.
    CHECK(!NeatelleCore::discardEmptyDraft(existingId));

    // After switching back to the existing note, the empty draft can be
    // discarded cleanly without adding it to Recently Deleted.
    CHECK(NeatelleCore::selectNote(existingId));
    CHECK(NeatelleCore::discardEmptyDraft(draftId));
    CHECK(NeatelleCore::notesList().size() == 1);
    CHECK(NeatelleCore::notesList()[0].id == existingId);
    CHECK(NeatelleCore::deletedNotesList().empty());
    // Existing saved note remains untouched.
    CHECK(NeatelleCore::bodyString() == "Existing saved note");

    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Multi-selection gestures (Click, Shift+Click, Cmd+Click, Cmd+Shift+Click,
/// Cmd+A) and sidebar key actions must behave consistently for both Drafts and
/// Recently Deleted, including with non-Latin keyboard layouts.
void testMultiSelectionAndPanelKeyActions() {
    const NeatelleCore::StringVector ordered = {"n1", "n2", "n3", "n4", "n5"};
    NeatelleCore::NoteSelectionState state;

    // Click selects one note and sets the anchor.
    auto u = NeatelleCore::applyNoteSelectionClick(state, ordered, "n2", false, false);
    state = u.state;
    CHECK(state.selectedIds == (NeatelleCore::StringVector{"n2"}));
    CHECK(state.primaryId == "n2");
    CHECK(state.anchorId == "n2");

    // Shift+Click selects contiguous range from anchor.
    u = NeatelleCore::applyNoteSelectionClick(state, ordered, "n4", true, false);
    state = u.state;
    CHECK(state.selectedIds == (NeatelleCore::StringVector{"n2", "n3", "n4"}));
    CHECK(state.primaryId == "n4");
    CHECK(state.anchorId == "n2");

    // Cmd+Click toggles an individual note while preserving others.
    u = NeatelleCore::applyNoteSelectionClick(state, ordered, "n3", false, true);
    state = u.state;
    CHECK(state.selectedIds == (NeatelleCore::StringVector{"n2", "n4"}));

    // Cmd+Click on an unselected note adds it.
    u = NeatelleCore::applyNoteSelectionClick(state, ordered, "n1", false, true);
    state = u.state;
    CHECK(state.selectedIds == (NeatelleCore::StringVector{"n1", "n2", "n4"}));
    CHECK(state.anchorId == "n1");

    // Cmd+Shift+Click extends selection from anchor while preserving existing selection.
    u = NeatelleCore::applyNoteSelectionClick(state, ordered, "n2", true, true);
    state = u.state;
    CHECK(state.selectedIds == (NeatelleCore::StringVector{"n1", "n2", "n4"}));

    // Cmd+Shift+Click to n5 unions [n1..n5] with existing selection.
    u = NeatelleCore::applyNoteSelectionClick(state, ordered, "n5", true, true);
    state = u.state;
    CHECK(state.selectedIds == ordered);

    // Clicking a single note without modifiers clears multi-selection.
    u = NeatelleCore::applyNoteSelectionClick(state, ordered, "n3", false, false);
    state = u.state;
    CHECK(state.selectedIds == (NeatelleCore::StringVector{"n3"}));

    // Cmd+A selects all notes.
    u = NeatelleCore::applyNoteSelectAll(state, ordered);
    state = u.state;
    CHECK(state.selectedIds == ordered);

    // Hardware keyCode-based sidebar actions (layout-independent for Persian/Arabic).
    using Action = NeatelleCore::NotesPanelKeyAction;
    CHECK(NeatelleCore::notesPanelKeyAction(0, true, false, false, false, false) == Action::selectAll);
    CHECK(NeatelleCore::notesPanelKeyAction(0, true, false, false, false, true) == Action::none); // renaming
    CHECK(NeatelleCore::notesPanelKeyAction(0, true, false, true, false, false) == Action::none); // option held
    CHECK(NeatelleCore::notesPanelKeyAction(0, true, false, false, true, false) == Action::none); // control held
    CHECK(NeatelleCore::notesPanelKeyAction(126, false, false, false, false, false) == Action::selectPrevious);
    CHECK(NeatelleCore::notesPanelKeyAction(125, false, false, false, false, false) == Action::selectNext);
    CHECK(NeatelleCore::notesPanelKeyAction(51, false, false, false, false, false) == Action::deleteSelected);
    CHECK(NeatelleCore::notesPanelKeyAction(117, false, false, false, false, false) == Action::deleteSelected);
    CHECK(NeatelleCore::notesPanelKeyAction(51, false, false, false, false, true) == Action::none); // renaming
}

/// ANSI virtual keyCode fallback keeps all formatting and undo/redo shortcuts
/// working under non-Latin layouts such as Persian and Arabic.
void testShortcutKeyCodeFallbackAndMappings() {
    using SA = NeatelleCore::ShortcutAction;
    // Key codes map to lowercase ASCII shortcut keys.
    CHECK(NeatelleCore::shortcutKeyForKeyCode(11) == "b");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(34) == "i");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(32) == "u");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(7) == "x");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(14) == "e");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(40) == "k");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(18) == "1");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(19) == "2");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(20) == "3");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(29) == "0");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(37) == "l");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(31) == "o");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(35) == "p");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(6) == "z");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(16) == "y");
    CHECK(NeatelleCore::shortcutKeyForKeyCode(0) == "a");

    // Formatting actions resolve via mapped keyCode keys.
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(11), true, false, false, false) == SA::toggleBold);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(34), true, false, false, false) == SA::toggleItalic);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(32), true, false, false, false) == SA::toggleUnderline);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(7), true, true, false, false) == SA::toggleStrike);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(14), true, false, false, false) == SA::toggleInlineCode);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(40), true, false, false, false) == SA::requestLink);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(18), true, false, false, false) == SA::heading1);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(19), true, false, false, false) == SA::heading2);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(20), true, false, false, false) == SA::heading3);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(29), true, false, false, false) == SA::heading0);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(37), true, true, false, false) == SA::toggleBulletList);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(31), true, true, false, false) == SA::toggleNumberedList);
    CHECK(NeatelleCore::formattingShortcutAction(NeatelleCore::shortcutKeyForKeyCode(35), true, false, false, false) == SA::toggleNotes);

    // Undo/Redo work with Command on mapped keyCode, and reject Ctrl-only on macOS caller path.
    CHECK(NeatelleCore::undoRedoShortcutAction(NeatelleCore::shortcutKeyForKeyCode(6), true, false, false, false) == SA::undo);
    CHECK(NeatelleCore::undoRedoShortcutAction(NeatelleCore::shortcutKeyForKeyCode(6), true, true, false, false) == SA::redo);
    CHECK(NeatelleCore::undoRedoShortcutAction(NeatelleCore::shortcutKeyForKeyCode(16), true, false, false, false) == SA::redo);
    CHECK(NeatelleCore::undoRedoShortcutAction(NeatelleCore::shortcutKeyForKeyCode(16), false, false, false, false) == SA::none);

    // Non-ASCII Persian/Arabic characters directly fail the ASCII check (caller falls back to keyCode).
    CHECK(NeatelleCore::formattingShortcutAction("\xD8\xB0", true, false, false, false) == SA::none);
    CHECK(NeatelleCore::undoRedoShortcutAction("\xD8\xB8", true, false, false, false) == SA::none);
}

/// Even when an iCloud Neatelle folder already exists with notes, Neatelle
/// must create/use ~/Documents/Neatelle/, leave iCloud files untouched, and
/// persist new notes across restart.
void testUsesDocumentsEvenWhenICloudExists() {
    static std::atomic<unsigned long long> counter{0};
    const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
    const auto home = std::filesystem::temp_directory_path() /
        ("NeatelleDocumentsStorage-" + std::to_string(stamp) + "-" + std::to_string(counter.fetch_add(1)));
    const auto iCloudNotes = home / "Library" / "Mobile Documents" / "com~apple~CloudDocs" / "Neatelle" / "Notes";
    const auto iCloudNotePath = iCloudNotes / "nicloud-0.json";
    const std::string iCloudPayload = "{\"title\":\"Old iCloud\",\"body\":\"untouched iCloud note\",\"modifiedAt\":100}";
    std::error_code error;
    std::filesystem::create_directories(iCloudNotes, error);
    {
        std::ofstream out(iCloudNotePath, std::ios::binary);
        out << iCloudPayload;
    }
    setenv("HOME", home.string().c_str(), 1);

    // Do NOT pre-create ~/Documents/Neatelle; initialize() must create it.
    const auto docsRoot = home / "Documents" / "Neatelle Drafts";
    CHECK(!std::filesystem::exists(docsRoot));

    NeatelleCore::initialize();
    CHECK(std::filesystem::exists(docsRoot / "Drafts"));
    const std::string localId = NeatelleCore::activeNoteIdString();
    NeatelleCore::setBody("Saved in Documents");
    NeatelleCore::save();
    NeatelleCore::shutdown();

    // Restart and confirm the note loads from ~/Documents/Neatelle/.
    NeatelleCore::initialize();
    NeatelleCore::startLibraryLoad();
    NeatelleCore::waitForLibraryLoad();
    CHECK(NeatelleCore::activeNoteIdString() == localId);
    CHECK(NeatelleCore::bodyString() == "Saved in Documents");
    CHECK(NeatelleCore::notesList().size() == 1);
    NeatelleCore::shutdown();

    // Confirm existing iCloud file is untouched and no new files were added.
    std::ifstream in(iCloudNotePath, std::ios::binary);
    const std::string afterICloud((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    CHECK(afterICloud == iCloudPayload);
    int iCloudFileCount = 0;
    for (const auto &entry : std::filesystem::directory_iterator(iCloudNotes, error)) {
        (void)entry;
        ++iCloudFileCount;
    }
    CHECK(iCloudFileCount == 1);

    restoreHome(home.string());
}

} // namespace

int runCoreBehaviorTests() {
    testReadIsNotBlockedBySlowSave();
    testEditsDuringSaveAreNotLost();
    testSwitchSnapshotIsAsyncAndKeepsNewestEdits();
    testInitializeDefersLibraryLoad();
    testLibraryLoadPreservesConcurrentMutations();
    testShutdownDuringLibraryLoadResetsCleanly();
    testTrashExpiry();
    testRangeIndentationMatchesFullScan();
    testSerializeWithMultipleCodeBlocks();
    testJsonKeysInsideBodyAreIgnored();
    testFormattingAcrossNewlinesNeverLeaksMarkers();
    testSidebarTitleStripsInlineMarkupAndOrphanTags();
    testMonostyledAroundNewlinesRoundTripsCleanly();
    testSidebarTitleSkipsLeadingBlankLines();
    testEmptyDraftDetectionAndDiscardSafety();
    testMultiSelectionAndPanelKeyActions();
    testShortcutKeyCodeFallbackAndMappings();
    testUsesDocumentsEvenWhenICloudExists();
    return failures;
}

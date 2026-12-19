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
    std::filesystem::create_directories(home / "Library" / "Application Support" / "Neatelle" / "Notes", error);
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
    const auto notePath = std::filesystem::path(home) / "Library" / "Application Support" /
        "Neatelle" / "Notes" / (NeatelleCore::activeNoteIdString() + ".json");
    std::ifstream input(notePath, std::ios::binary);
    const std::string contents((std::istreambuf_iterator<char>(input)), std::istreambuf_iterator<char>());
    CHECK(contents.find("second") != std::string::npos);

    NeatelleCore::shutdown();
    restoreHome(home);
}

/// Expired trash is removed at initialize; fresh trash survives.
void testTrashExpiry() {
    const std::string home = isolatedHome("NeatelleTrashExpiry");
    const auto trash = std::filesystem::path(home) / "Library" / "Application Support" / "Neatelle" / "RecentlyDeleted";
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
    const auto root = std::filesystem::path(home) / "Library" / "Application Support" / "Neatelle";
    std::error_code error;
    std::filesystem::create_directories(root / "Notes", error);
    std::filesystem::create_directories(root / "RecentlyDeleted", error);
    const long long now = std::chrono::duration_cast<std::chrono::seconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
    // Body text that, escaped, still contains the literal quoted keys.
    const std::string body = "talking about \\\"fontSize\\\": 99 and \\\"deletedAt\\\": 1 here";
    std::ofstream(root / "Notes" / "nkey-0.json", std::ios::binary)
        << "{\"title\":\"Key note\",\"body\":\"" << body << "\",\"modifiedAt\":" << now << "}";
    std::ofstream(root / "RecentlyDeleted" / "nold-0.json", std::ios::binary)
        << "{\"title\":\"Trashed\",\"body\":\"" << body << "\",\"modifiedAt\":" << now
        << ",\"deletedAt\":" << now << "}";
    std::ofstream(root / "ActiveNote.txt") << "nkey-0";

    NeatelleCore::initialize();
    CHECK(NeatelleCore::noteFontSize() == 0.0);
    CHECK(std::string(NeatelleCore::bodyString()).find("fontSize") != std::string::npos);
    const auto trash = NeatelleCore::deletedNotesList();
    CHECK(trash.size() == 1);
    NeatelleCore::shutdown();
    restoreHome(home);
}

} // namespace

int runCoreBehaviorTests() {
    testReadIsNotBlockedBySlowSave();
    testEditsDuringSaveAreNotLost();
    testTrashExpiry();
    testRangeIndentationMatchesFullScan();
    testSerializeWithMultipleCodeBlocks();
    testJsonKeysInsideBodyAreIgnored();
    return failures;
}

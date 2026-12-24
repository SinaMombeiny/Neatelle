// Portable core tests. Run with: swift run NeatelleCoreCppTests
#include "NeatelleCore.hpp"

#include <cstdio>
#include <string>

int runCoreBehaviorTests();

namespace {

int failures = 0;

void check(bool condition, const char *expression, int line) {
    if (condition) return;
    ++failures;
    std::fprintf(stderr, "FAIL main.cpp:%d: %s\n", line, expression);
}

#define CHECK(expression) check(static_cast<bool>(expression), #expression, __LINE__)

constexpr const char *kWrap = "\xe2\x80\x8b"; // U+200B

NeatelleCore::DiagnosticsSnapshot sampleSnapshot() {
    NeatelleCore::DiagnosticsSnapshot snapshot;
    snapshot.footprintMB = 100.0;
    snapshot.residentMB = 90.0;
    snapshot.appHeapMB = 40.0;
    snapshot.internalMB = 70.0;
    snapshot.externalMB = 12.0;
    snapshot.totalCPU = 5.0;
    snapshot.threadCount = 9;
    snapshot.hotThreadSummary = "main";
    snapshot.notesCount = 3;
    snapshot.totalNotesBytes = 2048;
    snapshot.deletedNotesCount = 1;
    snapshot.trashBytes = 512;
    snapshot.activeNoteBytes = 1024;
    snapshot.pinnedCount = 2;
    return snapshot;
}

void testLiveMarkdownDetection() {
    CHECK(!NeatelleCore::markdownNeedsLiveParse("Just a quiet paragraph."));
    CHECK(NeatelleCore::markdownNeedsLiveParse("Make this **bold**."));
    CHECK(NeatelleCore::markdownNeedsLiveParse("# Title"));
    CHECK(NeatelleCore::markdownNeedsLiveParse("See [site](example.com)"));
    CHECK(!NeatelleCore::markdownNeedsLiveParse("already rendered bold"));

    const std::string markdown = "Hello **world**\n\n```python\nprint(1)\n```";
    const auto parsed = NeatelleCore::parseMarkdownDoc(markdown);
    // Display length matches the editor string: code blocks become one
    // placeholder, and a trailing code block keeps a following newline.
    CHECK(NeatelleCore::parsedMarkdownDisplayLength(markdown) == 15);
    CHECK(parsed.text.find("print(1)") != std::string::npos);
}

void testMarkdownRoundTrip() {
    const std::string markdown =
        "سلام **جهان** [سایت](example.com)\n\n```python\nprint(12)\n```\nپایان";
    const auto document = NeatelleCore::parseMarkdownDoc(markdown);

    CHECK(document.text == "سلام جهان سایت\n\nprint(12)\n\nپایان");
    CHECK(document.spans.size() == 3);
    if (document.spans.size() == 3) {
        CHECK(document.spans[0].kind == "bold");
        CHECK(document.spans[0].start == 5);
        CHECK(document.spans[0].length == 4);
        CHECK(document.spans[1].kind == "link");
        CHECK(document.spans[1].value == "example.com");
        CHECK(document.spans[2].kind == "code");
        CHECK(document.spans[2].value == "python");
    }

    const auto serialized = NeatelleCore::serializeMarkdownDoc(document.text, document.spans);
    CHECK(serialized == markdown);
}

void testFormattingOperations() {
    const NeatelleCore::SpanVector empty;
    const auto bold = NeatelleCore::toggleSpanList(empty, 2, 4, "bold");
    CHECK(bold.size() == 1);
    if (!bold.empty()) CHECK(bold[0].kind == "bold");
    CHECK(NeatelleCore::toggleSpanList(bold, 2, 4, "bold").empty());

    CHECK(NeatelleCore::normalizedURL("example.com") == "https://example.com");

    const auto word = NeatelleCore::wordRange("سلام world", 3);
    CHECK(word.start == 0);
    CHECK(word.length == 4);

    bool hasBuiltin = false;
    bool hasNumber = false;
    for (const auto &token : NeatelleCore::syntaxSpans("print(12)", "python")) {
        if (token.kind == "builtin" && token.start == 0) hasBuiltin = true;
        if (token.kind == "number") hasNumber = true;
    }
    CHECK(hasBuiltin);
    CHECK(hasNumber);
}

void testWrapOpportunities() {
    const std::string wrapped = NeatelleCore::withWrapOpportunities("a,b", "");
    CHECK(wrapped == std::string("a,") + kWrap + "b");
    CHECK(NeatelleCore::strippingWrapOpportunities(wrapped) == "a,b");
    CHECK(NeatelleCore::withWrapOpportunities("a,", std::string(kWrap) + "b") == "a,");

    const std::string text = std::string("ab") + kWrap + "cd";
    CHECK(NeatelleCore::isWrapOpportunityAt(text, 2));
    CHECK(!NeatelleCore::isWrapOpportunityAt(text, 1));
    CHECK(!NeatelleCore::isWrapOpportunityAt(text, -1));
    CHECK(!NeatelleCore::isWrapOpportunityAt(text, 100));

    auto range = NeatelleCore::backspaceWrapRange(text, 2);
    CHECK(range.start == 2);
    CHECK(range.length == 0);
    range = NeatelleCore::backspaceWrapRange(text, 3);
    CHECK(range.start == 1);
    CHECK(range.length == 2);
    range = NeatelleCore::deleteForwardWrapRange(text, 2);
    CHECK(range.start == 2);
    CHECK(range.length == 2);
    CHECK(NeatelleCore::deleteForwardWrapRange(text, 1).length == 0);

    // Several wrap opportunities in a row are removed together.
    const std::string many = std::string("a") + kWrap + kWrap + "b";
    range = NeatelleCore::backspaceWrapRange(many, 3);
    CHECK(range.start == 0);
    CHECK(range.length == 3);

    // UTF-16 offsets stay correct after an astral character.
    const std::string emoji = std::string("\xF0\x9F\x98\x80") + kWrap;
    range = NeatelleCore::backspaceWrapRange(emoji, 3);
    CHECK(range.start == 0);
    CHECK(range.length == 3);
}

void testLineLimits() {
    CHECK(NeatelleCore::lineCount("") == 1);
    CHECK(NeatelleCore::lineCount("a\nb") == 2);
    CHECK(NeatelleCore::lineNumberAt("a\nb\nc", 2) == 2);
    CHECK(NeatelleCore::lineNumberAt("a\nb\nc", 4) == 3);
    CHECK(!NeatelleCore::exceedsLineLimit("a\nb", 3, 0, "\nc", 3));
    CHECK(NeatelleCore::exceedsLineLimit("a\nb", 3, 0, "\nc", 2));
    // An oversized block can still be edited down, never made longer.
    CHECK(!NeatelleCore::exceedsLineLimit("1\n2\n3\n4\n5", 8, 0, "x", 2));
    CHECK(NeatelleCore::exceedsLineLimit("1\n2\n3\n4\n5", 8, 0, "\nx", 2));
}

void testTokenDelimiters() {
    CHECK(!NeatelleCore::containsTokenDelimiter("plain text"));
    CHECK(NeatelleCore::containsTokenDelimiter("a\"b"));
    CHECK(NeatelleCore::containsTokenDelimiter("a'b"));
    CHECK(NeatelleCore::containsTokenDelimiter("a`b"));
    CHECK(NeatelleCore::containsTokenDelimiter("a\\b"));
    CHECK(NeatelleCore::containsTokenDelimiter("/* comment"));
    CHECK(NeatelleCore::containsTokenDelimiter("comment */"));
    CHECK(NeatelleCore::containsTokenDelimiter("<!-- x"));
    CHECK(NeatelleCore::containsTokenDelimiter("x -->"));
    CHECK(!NeatelleCore::editAffectsTokenState("plain", "plain"));
    CHECK(NeatelleCore::editAffectsTokenState("\"", "x"));
    CHECK(NeatelleCore::editAffectsTokenState("x", "`"));
}

void testHighlightDecision() {
    const auto decision = NeatelleCore::syntaxHighlightDecision(10, 500, 0, false);
    CHECK(!decision.shouldDefer);
    CHECK(!decision.fullRecolor);
    CHECK(decision.debounceMilliseconds == 220);
    CHECK(NeatelleCore::syntaxHighlightDecision(201, 0, 0, false).shouldDefer);
    CHECK(NeatelleCore::syntaxHighlightDecision(0, 12'001, 0, false).shouldDefer);
    CHECK(NeatelleCore::syntaxHighlightDecision(0, 0, 3, false).fullRecolor);
    CHECK(NeatelleCore::syntaxHighlightDecision(0, 0, 0, true).fullRecolor);
}

void testTrashDaysRemaining() {
    constexpr std::int64_t day = 24 * 60 * 60;
    CHECK(NeatelleCore::trashDaysRemaining(0, 1'000) == 30);
    CHECK(NeatelleCore::trashDaysRemaining(1'000, 1'000) == 30);
    CHECK(NeatelleCore::trashDaysRemaining(1'000, 1'000 + 10 * day) == 20);
    CHECK(NeatelleCore::trashDaysRemaining(1'000, 1'000 + 29 * day + day / 2) == 1);
    CHECK(NeatelleCore::trashDaysRemaining(1'000, 1'000 + 31 * day) == 1);
    // A future timestamp clamps to the full retention.
    CHECK(NeatelleCore::trashDaysRemaining(2'000, 1'000) == 30);
}

void testMetricsLogEvents() {
    const auto snapshot = sampleSnapshot();
    auto result = NeatelleCore::metricsLogEvents(snapshot, -1.0, -1e300, 10.0);
    CHECK(result.events.size() == 1);
    CHECK(result.events[0].level == 1);
    CHECK(result.events[0].category == "Memory");
    CHECK(result.events[0].message.find("Memory 100.0 MB") != std::string::npos);
    CHECK(result.lastFootprintMB == 100.0);

    // A small change stays quiet and keeps the reference footprint.
    result = NeatelleCore::metricsLogEvents(snapshot, 99.0, -1e300, 10.0);
    CHECK(result.events.empty());
    CHECK(result.lastFootprintMB == 99.0);

    // A change of 2 MB or more logs an info line with the delta.
    result = NeatelleCore::metricsLogEvents(snapshot, 96.5, -1e300, 10.0);
    CHECK(result.events.size() == 1);
    CHECK(result.events[0].level == 1);
    CHECK(result.events[0].message.find("(+3.5 MB)") != std::string::npos);
    CHECK(result.lastFootprintMB == 100.0);

    // High CPU warns at most once per 3 s cooldown.
    auto hot = snapshot;
    hot.totalCPU = 75.0;
    result = NeatelleCore::metricsLogEvents(hot, 100.0, -1e300, 10.0);
    bool warned = false;
    for (const auto &event : result.events) {
        if (event.level == 2 && event.category == "CPU") warned = true;
    }
    CHECK(warned);
    CHECK(result.lastHighCPUTime == 10.0);
    result = NeatelleCore::metricsLogEvents(hot, 100.0, 10.0, 12.0);
    for (const auto &event : result.events) CHECK(event.category != "CPU");
    result = NeatelleCore::metricsLogEvents(hot, 100.0, 10.0, 14.0);
    warned = false;
    for (const auto &event : result.events) {
        if (event.category == "CPU") warned = true;
    }
    CHECK(warned);
}

void testDiagnosticsMemoryBreakdown() {
    const auto snapshot = NeatelleCore::diagnostics();
    CHECK(snapshot.footprintMB > 0.0);
    CHECK(snapshot.windowsGraphicsMB >= 0.0);
    CHECK(snapshot.appMemoryMB >= 0.0);
    CHECK(snapshot.frameworksMB >= 0.0);
    CHECK(snapshot.stacksMB >= 0.0);
    CHECK(snapshot.otherMemoryMB >= 0.0);
    const double accounted = snapshot.windowsGraphicsMB + snapshot.appMemoryMB + snapshot.frameworksMB
        + snapshot.stacksMB + snapshot.otherMemoryMB;
    CHECK(accounted + 0.2 >= snapshot.footprintMB);
    CHECK(accounted <= snapshot.footprintMB + 0.2);

    const auto summary = NeatelleCore::diagnosticsSummary();
    CHECK(summary.footprintMB > 0.0);
    const double summaryAccounted = summary.windowsGraphicsMB + summary.appMemoryMB + summary.frameworksMB
        + summary.stacksMB + summary.otherMemoryMB;
    CHECK(summaryAccounted + 0.2 >= summary.footprintMB);
    CHECK(summaryAccounted <= summary.footprintMB + 0.2);
}

void testInspectorFormatting() {
    auto snapshot = sampleSnapshot();
    snapshot.windowsGraphicsMB = 28.0;
    snapshot.appMemoryMB = 64.0;
    snapshot.appHeapMB = 18.0;
    snapshot.frameworksMB = 0.0;
    snapshot.stacksMB = 0.4;
    snapshot.otherMemoryMB = 10.6;
    snapshot.reusableMB = 1.2;
    snapshot.externalMB = 34.0;
    snapshot.totalNotesBytes = 111;
    snapshot.totalCPU = 9.4;
    snapshot.threadCount = 7;
    snapshot.hotThreadSummary = "Normal";

    CHECK(NeatelleCore::formatMegabytes(106.1) == "106.1 MB");
    CHECK(NeatelleCore::formatPercent(9.4) == "9.4 %");
    CHECK(NeatelleCore::padText("CPU", 6) == "CPU   ");
    CHECK(NeatelleCore::padText("9.4 %", 8, true) == "   9.4 %");
    CHECK(NeatelleCore::memoryBar(50.0, 100.0, 4) == "██░░");

    const auto readout = NeatelleCore::formatMemoryReadout(snapshot);
    CHECK(readout.memoryValue == "100.0 MB");
    CHECK(readout.cpuValue == "9.4 %");
    CHECK(readout.cpuNote == "7 threads");
    CHECK(readout.cpuTone == 0);
    CHECK(readout.rows.size() == 6);
    CHECK(readout.rows[1].line.find("64.0 MB") != std::string::npos);
    CHECK(readout.heapNote.find("live heap") != std::string::npos);
    CHECK(readout.heapNote.find("18.0 MB") != std::string::npos);
    CHECK(readout.heapNote.find("46.0 MB unused in malloc") != std::string::npos);
    snapshot.compressedMB = 8.0;
    const auto compressedReadout = NeatelleCore::formatMemoryReadout(snapshot);
    CHECK(compressedReadout.rows.size() == 6);
    CHECK(compressedReadout.excludedLine.find("Compressed") != std::string::npos);
    CHECK(compressedReadout.excludedLine.find("8.0 MB") != std::string::npos);
    CHECK(readout.excludedLine.find("1.2 MB / 34.0 MB") != std::string::npos);

    NeatelleCore::LogEntryVector entries;
    entries.push_back({"12:00:00.000", 1, "Memory", "Memory 100.0 MB"});
    entries.push_back({"12:00:01.000", 0, "Core", "debug detail"});
    entries.push_back({"12:00:02.000", 2, "CPU", "High CPU usage"});
    const auto visible = NeatelleCore::filterLogEntries(entries, false, 0, "All Categories", "");
    CHECK(visible.size() == 2);
    const auto memoryOnly = NeatelleCore::filterLogEntries(entries, false, 0, "Memory", "100");
    CHECK(memoryOnly.size() == 1);

    const auto line = NeatelleCore::formatInspectorLogLine(entries[0]);
    CHECK(line.level == 1);
    CHECK(line.text.find("12:00:00.000") == 0);
    CHECK(line.text.find("INFO") != std::string::npos);
    CHECK(line.text.find("Memory 100.0 MB") != std::string::npos);

    const auto categories = NeatelleCore::logCategories(entries);
    CHECK(categories.size() == 4);
    CHECK(categories[0] == "All Categories");
    CHECK(NeatelleCore::nextLogCategory(categories, "All Categories") == categories[1]);
    CHECK(NeatelleCore::nextLogCategory(categories, categories.back()) == "All Categories");
}

void testDiagnosticReportText() {
    NeatelleCore::LogEntryVector entries;
    entries.push_back({"12:00:00.000", 1, "Lifecycle", "launched"});
    const auto report = NeatelleCore::diagnosticReportText(
        entries, "Neatelle 1.0 (1) | arm64 | macOS 14.0 | PID 42", "/tmp/neatelle.log",
        sampleSnapshot(), 4096);
    CHECK(report.starts_with("=== Neatelle Diagnostic Report ==="));
    CHECK(report.find("Neatelle 1.0 (1)") != std::string::npos);
    CHECK(report.find("CPU: 5.0% | Threads: 9 (main)") != std::string::npos);
    CHECK(report.find("Memory: 100.0 MB") != std::string::npos);
    CHECK(report.find("Live heap 40.0 MB") != std::string::npos);
    CHECK(report.find("Notes 3 (2048 B) | Trash 1 (512 B)") != std::string::npos);
    CHECK(report.find("Log 4096 B") != std::string::npos);
    CHECK(report.find("Log File: /tmp/neatelle.log") != std::string::npos);
    CHECK(report.find("[12:00:00.000] [INFO] [Lifecycle] launched") != std::string::npos);
}

void testSyntaxPalette() {
    auto sameColor = [](const NeatelleCore::RgbColor &a, const NeatelleCore::RgbColor &b) {
        return a.r == b.r && a.g == b.g && a.b == b.b;
    };
    const auto cppDark = NeatelleCore::syntaxPalette("cpp", true);
    CHECK(!sameColor(cppDark.keyword, cppDark.control));
    CHECK(!sameColor(cppDark.keyword, cppDark.function));
    CHECK(!sameColor(cppDark.type, cppDark.variable));
    CHECK(!sameColor(cppDark.string, cppDark.number));
    CHECK(!sameColor(cppDark.comment, cppDark.punctuation));

    const auto csDark = NeatelleCore::syntaxPalette("csharp", true);
    const auto csAlias = NeatelleCore::syntaxPalette("cs", true);
    const auto csHash = NeatelleCore::syntaxPalette("C#", true);
    CHECK(sameColor(csDark.keyword, csAlias.keyword));
    CHECK(sameColor(csDark.keyword, csHash.keyword));
    CHECK(!sameColor(csDark.keyword, cppDark.keyword));
    CHECK(!sameColor(csDark.control, csDark.type));
    CHECK(!sameColor(csDark.function, csDark.variable));

    const auto tsDark = NeatelleCore::syntaxPalette("typescript", true);
    CHECK(!sameColor(tsDark.keyword, tsDark.control));
    CHECK(!sameColor(tsDark.function, tsDark.type));

    const auto tsLight = NeatelleCore::syntaxPalette("javascript", false);
    CHECK(tsLight.string.r < 0.7 && tsLight.keyword.b > 0.5);

    const auto pyDark = NeatelleCore::syntaxPalette("python", true);
    CHECK(pyDark.comment.r == 0.50 && pyDark.comment.g == 0.50 && pyDark.comment.b == 0.50);

    const auto swiftDark = NeatelleCore::syntaxPalette("swift", true);
    CHECK(!sameColor(swiftDark.keyword, cppDark.keyword));
}

void testSyntaxHighlightingCategories() {
    auto findKind = [](const std::vector<NeatelleCore::Span> &spans, const std::string &code,
                       const std::string &token) -> std::string {
        const auto pos = code.find(token);
        if (pos == std::string::npos) return {};
        const auto target = static_cast<std::int64_t>(pos);
        for (const auto &s : spans) {
            if (target >= s.start && target < s.start + s.length) return s.kind;
        }
        return {};
    };

    CHECK(NeatelleCore::codeLanguageCanonicalId("cs") == "csharp");
    CHECK(NeatelleCore::codeLanguageCanonicalId("C#") == "csharp");
    CHECK(NeatelleCore::codeLanguageCanonicalId("c++") == "cpp");

    const std::string cpp =
        "void parseInlineLine(std::string_view input, ParseOutput &result) {\n"
        "    std::size_t cursor = 0;\n"
        "    while (cursor < input.size()) {\n"
        "        const auto bold = input.find(\"**\", cursor);\n"
        "        std::size_t next = input.size();\n"
        "        if (cursor != std::string_view::npos && cursor < next) break;\n"
        "    }\n"
        "}";
    const auto cppSpans = NeatelleCore::syntaxSpans(cpp, "cpp");
    CHECK(findKind(cppSpans, cpp, "void") == "keyword");
    CHECK(findKind(cppSpans, cpp, "const") == "keyword");
    CHECK(findKind(cppSpans, cpp, "auto") == "keyword");
    CHECK(findKind(cppSpans, cpp, "while") == "control");
    CHECK(findKind(cppSpans, cpp, "if") == "control");
    CHECK(findKind(cppSpans, cpp, "break") == "control");
    CHECK(findKind(cppSpans, cpp, "parseInlineLine") == "function");
    CHECK(findKind(cppSpans, cpp, "size(") == "function");
    CHECK(findKind(cppSpans, cpp, "find(") == "function");
    CHECK(findKind(cppSpans, cpp, "std::string_view") == "type");
    CHECK(findKind(cppSpans, cpp, "string_view") == "type");
    CHECK(findKind(cppSpans, cpp, "ParseOutput") == "type");
    CHECK(findKind(cppSpans, cpp, "size_t") == "type");
    CHECK(findKind(cppSpans, cpp, "input") == "variable");
    CHECK(findKind(cppSpans, cpp, "result") == "variable");
    CHECK(findKind(cppSpans, cpp, "cursor") == "variable");
    CHECK(findKind(cppSpans, cpp, "bold") == "variable");
    CHECK(findKind(cppSpans, cpp, "next") == "variable");
    CHECK(findKind(cppSpans, cpp, "npos") == "variable");
    CHECK(findKind(cppSpans, cpp, "\"**\"") == "string");
    CHECK(findKind(cppSpans, cpp, "0") == "number");
    CHECK(findKind(cppSpans, cpp, "{") == "punctuation");

    const std::string csharp =
        "using System;\n"
        "public class Greeter {\n"
        "    public string Say(string name) {\n"
        "        var count = 42;\n"
        "        foreach (var item in items) {\n"
        "            return $\"Hello {name}\";\n"
        "        }\n"
        "        return @\"fallback\";\n"
        "    }\n"
        "}";
    const auto csSpans = NeatelleCore::syntaxSpans(csharp, "csharp");
    const auto csAliasSpans = NeatelleCore::syntaxSpans(csharp, "cs");
    CHECK(csSpans.size() == csAliasSpans.size());
    CHECK(findKind(csSpans, csharp, "using") == "keyword");
    CHECK(findKind(csSpans, csharp, "public") == "keyword");
    CHECK(findKind(csSpans, csharp, "class") == "keyword");
    CHECK(findKind(csSpans, csharp, "var") == "keyword");
    CHECK(findKind(csSpans, csharp, "foreach") == "control");
    CHECK(findKind(csSpans, csharp, "return") == "control");
    CHECK(findKind(csSpans, csharp, "Greeter") == "type");
    CHECK(findKind(csSpans, csharp, "string") == "type");
    CHECK(findKind(csSpans, csharp, "Say") == "function");
    CHECK(findKind(csSpans, csharp, "count") == "variable");
    CHECK(findKind(csSpans, csharp, "42") == "number");
    CHECK(findKind(csSpans, csharp, "$\"Hello {name}\"") == "string");
    CHECK(findKind(csSpans, csharp, "@\"fallback\"") == "string");

    const auto clipped = NeatelleCore::syntaxSpansInRange(cpp, "cpp", 0, 20);
    CHECK(!clipped.empty());
    for (const auto &s : clipped) {
        CHECK(s.start >= 0 && s.start + s.length <= 20);
    }

    const std::string py =
        "def total_words(title: str, items: list[Draft]) -> int:\n"
        "    print(f\"Total: {total}\")\n"
        "    return 0";
    const auto pySpans = NeatelleCore::syntaxSpans(py, "python");
    CHECK(findKind(pySpans, py, "f\"Total: {total}\"") == "string");
    CHECK(findKind(pySpans, py, "str") == "type");
    CHECK(findKind(pySpans, py, "list") == "type");
    CHECK(findKind(pySpans, py, "int") == "type");
    CHECK(findKind(pySpans, py, "print") == "builtin");

    const std::string rust = "fn word_counts(text: &str) -> usize { 0 }";
    const auto rustSpans = NeatelleCore::syntaxSpans(rust, "rust");
    CHECK(findKind(rustSpans, rust, "str") == "type");
    CHECK(findKind(rustSpans, rust, "usize") == "type");

    const std::string swift = "func size(of title: String) -> Int { return 0 }";
    const auto swiftSpans = NeatelleCore::syntaxSpans(swift, "swift");
    CHECK(findKind(swiftSpans, swift, "String") == "type");
    CHECK(findKind(swiftSpans, swift, "Int") == "type");
    const auto swiftDark = NeatelleCore::syntaxPalette("swift", true);
    CHECK(swiftDark.keyword.r != swiftDark.control.r ||
          swiftDark.keyword.g != swiftDark.control.g ||
          swiftDark.keyword.b != swiftDark.control.b);

    const std::string sql = "SELECT id, LENGTH(body) AS chars FROM drafts;";
    const auto sqlSpans = NeatelleCore::syntaxSpans(sql, "sql");
    CHECK(findKind(sqlSpans, sql, "LENGTH") == "function");
}

void testShortcutActions() {
    using A = NeatelleCore::ShortcutAction;
    CHECK(NeatelleCore::formattingShortcutAction("b", true, false, false, false) == A::toggleBold);
    CHECK(NeatelleCore::formattingShortcutAction("B", true, false, false, false) == A::toggleBold);
    CHECK(NeatelleCore::formattingShortcutAction("x", true, true, false, false) == A::toggleStrike);
    CHECK(NeatelleCore::formattingShortcutAction("x", true, false, false, false) == A::none);
    CHECK(NeatelleCore::formattingShortcutAction("p", true, false, false, false) == A::toggleNotes);
    CHECK(NeatelleCore::formattingShortcutAction("b", false, false, false, false) == A::none);
    CHECK(NeatelleCore::formattingShortcutAction("b", true, false, true, false) == A::none);
    CHECK(NeatelleCore::formattingShortcutAction("b", true, false, false, true) == A::none);
    CHECK(NeatelleCore::formattingShortcutAction("l", true, true, false, false) == A::toggleBulletList);
    CHECK(NeatelleCore::formattingShortcutAction("o", true, true, false, false) == A::toggleNumberedList);

    CHECK(NeatelleCore::undoRedoShortcutAction("z", true, false, false, false) == A::undo);
    CHECK(NeatelleCore::undoRedoShortcutAction("z", true, true, false, false) == A::redo);
    CHECK(NeatelleCore::undoRedoShortcutAction("Z", false, true, false, true) == A::redo);
    CHECK(NeatelleCore::undoRedoShortcutAction("y", true, false, false, false) == A::redo);
    CHECK(NeatelleCore::undoRedoShortcutAction("y", true, true, false, false) == A::none);
    CHECK(NeatelleCore::undoRedoShortcutAction("z", true, false, true, false) == A::none);
    CHECK(NeatelleCore::undoRedoShortcutAction("z", false, false, false, false) == A::none);
}

void testPortableHelpersAndUndo() {
    const auto darkChrome = NeatelleCore::codeBlockChromeColors(true);
    CHECK(darkChrome.background.r == 0.055 && darkChrome.text.r == 0.86);
    const auto lightChrome = NeatelleCore::codeBlockChromeColors(false);
    CHECK(lightChrome.background.r == 0.945 && lightChrome.warningText.r == 0.74);

    const auto defaults = NeatelleCore::defaultWritingPreferences();
    CHECK(defaults.fontFamily == "STIX Two Text");
    CHECK(defaults.fontSize == 24.0);
    CHECK(defaults.editorMaxWidth == 820.0);
    CHECK(defaults.paragraphSpacing == 1.0);
    CHECK(defaults.codeWordWrap == true);

    CHECK(NeatelleCore::formatBytes(512) == "512 B");
    CHECK(NeatelleCore::formatBytes(2048) == "2.0 KB");
    CHECK(NeatelleCore::formatBytes(1024 * 1024) == "1.00 MB");

    const auto merged = NeatelleCore::mergeRangeSpan({{0, 5}, {20, 4}}, {4, 6});
    CHECK(merged.size() == 2);
    CHECK(merged[0].start == 0 && merged[0].length == 10);

    const auto bands = NeatelleCore::subtractVerticalBands({{20, 40}, {60, 80}}, 0, 100);
    CHECK(bands.size() == 3);
    CHECK(bands[0].minY == 0 && bands[0].maxY == 20);
    CHECK(bands[1].minY == 40 && bands[1].maxY == 60);
    CHECK(bands[2].minY == 80 && bands[2].maxY == 100);

    const auto pasted = NeatelleCore::normalizePastedSpans({
        {0, 5, true, false, true, false, "example.com"},
        {6, 4, false, true, true, true, ""},
    });
    CHECK(pasted.size() == 5);
    CHECK(pasted[0].kind == "link" && pasted[0].value == "https://example.com");
    CHECK(pasted[1].kind == "bold");
    CHECK(pasted[2].kind == "italic");
    CHECK(pasted[3].kind == "underline");
    CHECK(pasted[4].kind == "strike");

    const std::string indented = "    alpha\n  beta\n\tgamma";
    const auto subIndent = NeatelleCore::lineIndentationColumnsInRange(indented, 10, 6, 4);
    CHECK(subIndent.size() == 1);
    CHECK(subIndent[0].columns == 2);

    const double estHeight = NeatelleCore::estimateCodeBlockHeight("a\nb\nc", 400.0, 18.0, 8.0, 8.0);
    CHECK(estHeight > 36.0 + 38.0);

    // Compact diff-based single-note undo/redo stack.
    NeatelleCore::clearTextUndoHistory("note-a");
    CHECK(!NeatelleCore::canUndoText("note-a"));
    NeatelleCore::recordTextUndo("note-a", "hello world", "hello C++ world", 6, 0, 10, 0, "Typing");
    CHECK(NeatelleCore::canUndoText("note-a"));
    CHECK(NeatelleCore::textUndoActionName("note-a") == "Typing");
    const auto undone = NeatelleCore::undoText("note-a", "hello C++ world");
    CHECK(undone.applied);
    CHECK(undone.text == "hello world");
    CHECK(undone.selectionStart == 6);
    CHECK(NeatelleCore::canRedoText("note-a"));
    const auto redone = NeatelleCore::redoText("note-a", "hello world");
    CHECK(redone.applied);
    CHECK(redone.text == "hello C++ world");
    CHECK(redone.selectionStart == 10);
    // Switching notes clears previous note's history.
    NeatelleCore::clearTextUndoHistory("note-b");
    CHECK(!NeatelleCore::canUndoText("note-a"));
    CHECK(!NeatelleCore::canUndoText("note-b"));

    const auto darkEditor = NeatelleCore::editorThemeColors(true);
    CHECK(darkEditor.background.r == 0.0 && darkEditor.ink.r == 0.82);
    const auto lightEditor = NeatelleCore::editorThemeColors(false);
    CHECK(lightEditor.background.r == 1.0 && lightEditor.link.b == 0.88);

    const auto filteredAll = NeatelleCore::filterCodeLanguages("   ");
    CHECK(!filteredAll.empty());
    const auto filteredPy = NeatelleCore::filterCodeLanguages("  PYT ");
    CHECK(!filteredPy.empty() && filteredPy[0].id == "python");

    const auto warning = NeatelleCore::codeBlockLineLimitWarningText();
    CHECK(warning.find("lines in a code block") != std::string::npos);

    CHECK(!NeatelleCore::logEntryMatchesFilter(0, "Core", "debug msg", false, 0, "All Categories", ""));
    CHECK(NeatelleCore::logEntryMatchesFilter(0, "Core", "debug msg", true, 1, "All Categories", "DEBUG"));
    CHECK(!NeatelleCore::logEntryMatchesFilter(2, "Core", "warn msg", true, 3, "All Categories", ""));
    CHECK(NeatelleCore::logEntryMatchesFilter(3, "Notes", "disk error", false, 3, "Notes", "DISK"));
}

} // namespace

int main() {
    testLiveMarkdownDetection();
    testMarkdownRoundTrip();
    testFormattingOperations();
    testWrapOpportunities();
    testLineLimits();
    testTokenDelimiters();
    testHighlightDecision();
    testTrashDaysRemaining();
    testMetricsLogEvents();
    testDiagnosticsMemoryBreakdown();
    testInspectorFormatting();
    testDiagnosticReportText();
    testSyntaxPalette();
    testSyntaxHighlightingCategories();
    testShortcutActions();
    testPortableHelpersAndUndo();
    failures += runCoreBehaviorTests();

    if (failures == 0) {
        std::printf("All NeatelleCore C++ tests passed.\n");
        return 0;
    }
    std::fprintf(stderr, "%d NeatelleCore C++ test check(s) failed.\n", failures);
    return 1;
}

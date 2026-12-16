import CxxStdlib
import Foundation
import NeatelleCore
import XCTest

final class MarkdownTests: XCTestCase {
    func testMarkdownParsingUsesUTF16RangesAndRoundTripsPersianText() throws {
        let markdown = "سلام **جهان** [سایت](example.com)\n\n` ` `python\nprint(12)\n` ` `\nپایان"
            .replacingOccurrences(of: "` ` `", with: String(repeating: "`", count: 3))
        let document = NeatelleCore.parseMarkdownDoc(std.string(markdown))

        XCTAssertEqual(String(document.text), "سلام جهان سایت\n\nprint(12)\n\nپایان")
        XCTAssertEqual(document.spans.map { String($0.kind) }, ["bold", "link", "code"])
        XCTAssertEqual(document.spans[0].start, 5)
        XCTAssertEqual(document.spans[0].length, 4)
        XCTAssertEqual(String(document.spans[1].value), "example.com")
        XCTAssertEqual(String(document.spans[2].value), "python")

        let serialized = String(NeatelleCore.serializeMarkdownDoc(document.text, document.spans))
        XCTAssertEqual(serialized, markdown)
    }

    func testCoreOwnsFormattingOperationsAndCodeTokens() throws {
        let emptySpans = NeatelleCore.SpanVector()
        let boldSpans = NeatelleCore.toggleSpanList(emptySpans, 2, 4, std.string("bold"))
        XCTAssertEqual(boldSpans.size(), 1)
        XCTAssertEqual(String(boldSpans[0].kind), "bold")
        let unsetSpans = NeatelleCore.toggleSpanList(boldSpans, 2, 4, std.string("bold"))
        XCTAssertTrue(unsetSpans.empty())

        XCTAssertEqual(String(NeatelleCore.normalizedURL(std.string("example.com"))), "https://example.com")

        let wordRange = NeatelleCore.wordRange(std.string("سلام world"), 3)
        XCTAssertEqual(wordRange.start, 0)
        XCTAssertEqual(wordRange.length, 4)

        let tokens = NeatelleCore.syntaxSpans(std.string("print(12)"), std.string("python"))
        XCTAssertTrue(tokens.contains { String($0.kind) == "builtin" && $0.start == 0 })
        XCTAssertTrue(tokens.contains { String($0.kind) == "number" && String($0.value).isEmpty })
    }
}

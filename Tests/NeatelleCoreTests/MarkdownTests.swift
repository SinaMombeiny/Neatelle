import Foundation
import NeatelleCore
import XCTest

private struct MarkdownSpanFixture: Decodable {
    let start: Int
    let length: Int
    let kind: String
    let value: String
}

private struct MarkdownDocumentFixture: Decodable {
    let text: String
    let spans: [MarkdownSpanFixture]
}

final class MarkdownTests: XCTestCase {
    func testMarkdownParsingUsesUTF16RangesAndRoundTripsPersianText() throws {
        let markdown = "سلام **جهان** [سایت](example.com)\n\n` ` `python\nprint(12)\n` ` `\nپایان".replacingOccurrences(of: "` ` `", with: String(repeating: "`", count: 3))
        let pointer = try XCTUnwrap(NeatelleCore.markdownParseJSON(markdown))
        let json = String(cString: pointer)
        let document = try JSONDecoder().decode(MarkdownDocumentFixture.self, from: Data(json.utf8))

        XCTAssertEqual(document.text, "سلام جهان سایت\n\nprint(12)\n\nپایان")
        XCTAssertEqual(document.spans.map(\.kind), ["bold", "link", "code"])
        XCTAssertEqual(document.spans[0].start, 5)
        XCTAssertEqual(document.spans[0].length, 4)
        XCTAssertEqual(document.spans[1].value, "example.com")
        XCTAssertEqual(document.spans[2].value, "python")

        let spansData = try JSONSerialization.data(withJSONObject: document.spans.map {
            ["start": $0.start, "length": $0.length, "kind": $0.kind, "value": $0.value]
        })
        let spansJSON = String(decoding: spansData, as: UTF8.self)
        let serializedPointer = try XCTUnwrap(NeatelleCore.markdownSerialize(document.text, spansJSON))
        XCTAssertEqual(String(cString: serializedPointer), markdown)
    }

    func testCoreOwnsFormattingOperationsAndCodeTokens() throws {
        let togglePointer = try XCTUnwrap(NeatelleCore.markdownToggleBold("[]", 2, 4))
        let boldSpans = String(cString: togglePointer)
        XCTAssertTrue(boldSpans.contains("\"kind\":\"bold\""))
        let unsetPointer = try XCTUnwrap(NeatelleCore.markdownToggleBold(boldSpans, 2, 4))
        XCTAssertEqual(String(cString: unsetPointer), "[]")

        let linkedPointer = try XCTUnwrap(NeatelleCore.markdownInsertLink("hello", "[]", 0, 5, "hello", "example.com"))
        let linked = try JSONDecoder().decode(MarkdownDocumentFixture.self,
                                               from: Data(String(cString: linkedPointer).utf8))
        XCTAssertEqual(linked.spans.first?.value, "https://example.com")
        XCTAssertEqual(linked.spans.first?.kind, "link")
        XCTAssertEqual(String(cString: NeatelleCore.markdownLinkAt(
            "[{\"start\":0,\"length\":5,\"kind\":\"link\",\"value\":\"https://example.com\"}]", 2, 0
        )!), "https://example.com")

        let wordRangePointer = try XCTUnwrap(NeatelleCore.markdownWordRangeJSON("سلام world", 3))
        let wordRange = try JSONDecoder().decode(CoreMarkdownRangeFixture.self,
                                                 from: Data(String(cString: wordRangePointer).utf8))
        XCTAssertEqual(wordRange.start, 0)
        XCTAssertEqual(wordRange.length, 4)

        let tokensPointer = try XCTUnwrap(NeatelleCore.markdownSyntaxSpansJSON("print(12)", "python"))
        let tokens = try JSONDecoder().decode([MarkdownSpanFixture].self,
                                               from: Data(String(cString: tokensPointer).utf8))
        XCTAssertTrue(tokens.contains { $0.kind == "builtin" && $0.start == 0 })
        XCTAssertTrue(tokens.contains { $0.kind == "number" && $0.value.isEmpty })
    }
}

private struct CoreMarkdownRangeFixture: Decodable {
    let start: Int
    let length: Int
}

import Foundation
import XCTest

@testable import Liny

final class DiffGutterTests: XCTestCase {
    func testIndependentLineTapsKeepDocumentOrderAndSkipUnpickedRows() throws {
        let quote = DiffQuote(patch: "@@ -9,2 +12,2 @@\n-旧🌿\n+新🌿\n 保留\n@@ -101 +106 @@\n-末行\n+替代\n")
        let first = quote.range(for: 1)
        let last = quote.range(for: 6)
        var marked = IndexSet()
        marked.insert(try XCTUnwrap(quote.gutterRow(at: last.location + quote.columns - 1)))
        marked.insert(try XCTUnwrap(quote.gutterRow(at: first.location)))
        XCTAssertNil(quote.gutterRow(at: first.location + quote.columns))
        XCTAssertNil(quote.gutterRow(at: quote.range(for: 4).location))
        XCTAssertNil(quote.gutterRow(at: NSMaxRange(last)))
        XCTAssertNil(quote.gutterRow(at: NSNotFound))
        let prompt = try XCTUnwrap(
            quote.draft(
                rows: marked, projectID: "pid", sessionID: "sid", turnID: "jid", path: "目录/示例.txt"))
        XCTAssertTrue(prompt.contains("[旧行 9] -旧🌿\n> [新行 106] +替代"))
        XCTAssertFalse(prompt.contains("新🌿"))
        XCTAssertFalse(prompt.contains("保留"))
        XCTAssertFalse(prompt.contains("末行"))
    }

    func testInvalidSelectionWillNotSilentlyQuoteAnotherLine() {
        let quote = DiffQuote(patch: "@@ -1 +2 @@\n-A\n+B\n")
        XCTAssertNil(quote.draft(rows: [0, 1], projectID: "p", sessionID: "s", turnID: "j", path: "a"))
        XCTAssertNil(quote.draft(rows: [1, 3], projectID: "p", sessionID: "s", turnID: "j", path: "a"))
        XCTAssertTrue(quote.rows(in: NSRange(location: 1, length: Int.max)).isEmpty)
    }
}

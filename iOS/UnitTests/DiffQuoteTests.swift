import Foundation
import XCTest

@testable import Liny

final class DiffQuoteTests: XCTestCase {
    // UITextView supplies UTF-16 offsets in the rendered document, including the gutter.
    private func document(_ quote: DiffQuote) -> NSString {
        quote.lines.map { quote.prefix(for: $0) + $0.text + "\n" }.joined() as NSString
    }

    private func selection(_ text: String, in quote: DiffQuote) throws -> NSRange {
        let range = document(quote).range(of: text)
        return try XCTUnwrap(range.location == NSNotFound ? nil : range, "未找到选区 \(text)")
    }

    private func draft(_ quote: DiffQuote, _ range: NSRange, path: String = "screens/Scene.swift") -> String? {
        quote.draft(
            in: range, projectID: "project-7", sessionID: "session-8", turnID: "turn-9",
            path: path, projectName: "示例", agent: "评审甲")
    }

    func testRenameKeepsBothPathsWithoutTurningMetadataIntoSourceLines() throws {
        let header = """
            diff --git a/legacy/Scene.swift b/screens/Scene.swift
            similarity index 84%
            rename from legacy/Scene.swift
            rename to screens/Scene.swift
            """
        let metadata = DiffQuote(patch: header)
        XCTAssertNil(draft(metadata, NSRange(location: 0, length: document(metadata).length)))

        let quote = DiffQuote(patch: header + "\n--- a/legacy/Scene.swift\n+++ b/screens/Scene.swift\n"
            + "@@ -4 +4 @@\n-        useOld()\n+        useNew()\n")
        let range = try selection("useNew", in: quote)
        XCTAssertEqual(quote.selectedLines(in: range).map(\.text), ["+        useNew()"])
        let prompt = try XCTUnwrap(draft(quote, range))
        XCTAssertTrue(prompt.contains("legacy/Scene.swift"))
        XCTAssertTrue(prompt.contains("screens/Scene.swift"))
        XCTAssertTrue(prompt.contains("新行 4"))
        XCTAssertTrue(prompt.contains("+        useNew()"))
    }

    func testMoveReportedAsSeparateDeletionAndAdditionKeepsEachSide() throws {
        // mergekit.preview uses --no-renames. Neither half can infer the other path.
        let deleted = DiffQuote(patch: "--- a/legacy/Scene.swift\n+++ /dev/null\n"
            + "@@ -1,2 +0,0 @@\n-标题\n-useOld()\n\\ No newline at end of file\n")
        let inserted = DiffQuote(patch: "--- /dev/null\n+++ b/screens/Scene.swift\n"
            + "@@ -0,0 +1,2 @@\n+标题\n+useNew()\n")
        let old = try selection("useOld", in: deleted)
        let new = try selection("useNew", in: inserted)
        XCTAssertEqual(deleted.selectedLines(in: old).compactMap(\.location), [.init(old: 2, new: nil)])
        XCTAssertEqual(inserted.selectedLines(in: new).compactMap(\.location), [.init(old: nil, new: 2)])
        let removal = try XCTUnwrap(draft(deleted, old, path: "legacy/Scene.swift"))
        let addition = try XCTUnwrap(draft(inserted, new))
        XCTAssertTrue(removal.contains("legacy/Scene.swift"))
        XCTAssertTrue(removal.contains("旧行 2"))
        XCTAssertTrue(removal.contains("-useOld()"))
        XCTAssertFalse(removal.contains("screens/Scene.swift"))
        XCTAssertTrue(addition.contains("screens/Scene.swift"))
        XCTAssertTrue(addition.contains("新行 2"))
        XCTAssertTrue(addition.contains("+useNew()"))
        XCTAssertFalse(addition.contains("legacy/Scene.swift"))
        XCTAssertNil(draft(deleted, try selection("No newline", in: deleted)))
    }

    func testIdenticalPatchAndBasenameRemainScopedToSourceTurn() throws {
        let quote = DiffQuote(patch: "@@ -4 +4 @@\n-old()\n+new()\n")
        let range = try selection("new()", in: quote)
        let a = try XCTUnwrap(draft(quote, range, path: "目录 A/#1 + %/Scene.swift"))
        let b = try XCTUnwrap(draft(quote, range, path: "目录 B/#1 + %/Scene.swift"))
        XCTAssertTrue(a.contains("目录 A/#1 + %/Scene.swift"))
        XCTAssertFalse(a.contains("目录 B/"))
        XCTAssertTrue(b.contains("目录 B/#1 + %/Scene.swift"))
        XCTAssertFalse(b.contains("目录 A/"))
        let c = try XCTUnwrap(quote.draft(
            in: range, projectID: "project-2", sessionID: "session-3", turnID: "turn-4",
            path: "目录 A/#1 + %/Scene.swift", projectName: "示例", agent: "评审乙"))
        for token in ["project-7", "session-8", "turn-9", "评审甲"] {
            XCTAssertTrue(a.contains(token), token)
            XCTAssertFalse(c.contains(token), token)
        }
        for token in ["project-2", "session-3", "turn-4", "评审乙"] {
            XCTAssertTrue(c.contains(token), token)
            XCTAssertFalse(a.contains(token), token)
        }
    }

    func testPartialSelectionAcrossHunksPreservesOnlyTouchedRowsInDocumentOrder() throws {
        let patch = [
            "@@ -8,2 +11,2 @@ first", " 👩🏽‍💻👩🏽‍💻👩🏽‍💻", "-前一行", "+\t保留甲🌿",
            "@@ -101,2 +104,2 @@ second", "-\t去掉乙", "+后一行", " 不选此处",
        ].joined(separator: "\r\n")
        let quote = DiffQuote(patch: patch)
        let start = try selection("甲", in: quote).location
        let end = NSMaxRange(try selection("去", in: quote))
        let range = NSRange(location: start, length: end - start)
        let rows = quote.selectedLines(in: range)
        XCTAssertEqual(rows.map(\.text), ["+\t保留甲🌿", "-\t去掉乙"])
        XCTAssertEqual(rows.compactMap(\.location), [.init(old: nil, new: 12), .init(old: 101, new: nil)])
        let prompt = try XCTUnwrap(draft(quote, range))
        XCTAssertTrue(prompt.contains("新行 12"))
        XCTAssertTrue(prompt.contains("旧行 101"))
        let first = try XCTUnwrap(prompt.range(of: "+\t保留甲🌿"))
        let second = try XCTUnwrap(prompt.range(of: "-\t去掉乙"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
        XCTAssertFalse(prompt.contains("前一行"))
        XCTAssertFalse(prompt.contains("后一行"))
    }

    func testSelectionEndsAtNextRowAndHeaderLikeCodeIsNotDiscarded() throws {
        let quote = DiffQuote(patch: "@@ -99999,2 +100005,2 @@\n--- source\n+++ source\n same\n")
        let removal = try selection("--- source\n", in: quote)
        let rows = quote.selectedLines(in: removal)
        XCTAssertEqual(rows.map(\.text), ["--- source"])
        XCTAssertEqual(rows.compactMap(\.location), [.init(old: 99999, new: nil)])
        let context = try selection("same", in: quote)
        XCTAssertEqual(quote.selectedLines(in: context).compactMap(\.location), [.init(old: 100000, new: 100006)])
        XCTAssertNil(draft(quote, try selection("@@ -99999", in: quote)))
        XCTAssertNil(draft(quote, NSRange(location: removal.location, length: 0)))
        XCTAssertNil(draft(quote, NSRange(location: NSNotFound, length: 0)))
        XCTAssertNil(draft(quote, NSRange(location: document(quote).length + 1, length: 2)))
    }

    func testRepeatedCodeUsesTheSelectedOccurrenceAfterUnicodeLineSeparator() throws {
        // U+2028 is part of the source line in Git even if UIKit renders another visual line.
        let quote = DiffQuote(patch: "@@ -1,0 +2,2 @@\n+done()\n+\u{301}字\u{2028}🌿\n@@ -41,0 +44 @@\n+done()\n")
        let first = try selection("done()", in: quote)
        let last = document(quote).range(of: "done()", options: .backwards)
        XCTAssertGreaterThan(last.location, first.location)
        XCTAssertEqual(quote.selectedLines(in: first).compactMap(\.location), [.init(old: nil, new: 2)])
        XCTAssertEqual(quote.selectedLines(in: last).compactMap(\.location), [.init(old: nil, new: 44)])
        let prompt = try XCTUnwrap(draft(quote, last))
        XCTAssertTrue(prompt.contains("新行 44"))
        XCTAssertFalse(prompt.contains("新行 2"))
    }

    func testOldEvidenceSurvivesEqualLengthPatchReplacementAndReplyEncoding() throws {
        let patch = "@@ -41,2 +41,2 @@\n-old()\n+red()\n keepA()\n"
        let original = DiffQuote(patch: patch)
        let range = try selection("red()", in: original)
        let saved = try XCTUnwrap(draft(original, range))
        XCTAssertEqual(original.revision, "f98d94de0227319efc534b5234d6b80bfa3b9e300be788d0a7995746939f0416")
        let changed = DiffQuote(patch: patch.replacingOccurrences(of: "red()", with: "tan()"))
        let outside = DiffQuote(patch: patch.replacingOccurrences(of: "keepA()", with: "keepB()"))
        let crlf = DiffQuote(patch: patch.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(Set([original.revision, changed.revision, outside.revision, crlf.revision]).count, 4)
        XCTAssertEqual(document(original).length, document(changed).length)
        let latest = try XCTUnwrap(draft(changed, range))
        XCTAssertTrue(latest.contains("+tan()"))
        XCTAssertTrue(latest.contains(changed.revision))

        let session = Session(
            id: "session-8", pid: "project-7", title: "示例", updated: 1, provider: "mock", model: "model-A",
            effort: "", mode: "edit", auto: false, botID: "bot-A", status: "已完成", running: false,
            unread: false, groupID: "team")
        let catalog = Catalog(
            projects: [], sessions: [session], providers: [], bots: [], selected: "other", revision: 2)
        let plan = ReplyPlan(session: session, selection: session.target, auto: false, catalog: catalog)
        let message = plan.submission(prompt: saved + "\n这段先保留，改下面的逻辑。")
        let retry = try JSONDecoder().decode(Submission.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(retry.sid, session.id)
        XCTAssertEqual(retry.pid, session.pid)
        XCTAssertEqual(retry.targets, [session.target])
        XCTAssertTrue(retry.prompt.contains("这段先保留，改下面的逻辑。"))
        XCTAssertTrue(retry.prompt.contains(original.revision))
        XCTAssertTrue(retry.prompt.contains("+red()"))
        XCTAssertFalse(retry.prompt.contains(changed.revision))
        XCTAssertFalse(retry.prompt.contains("+tan()"))
    }
}

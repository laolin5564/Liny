import Foundation
import XCTest

@testable import Liny

final class ThreadFindTests: XCTestCase {
    private func turn(
        _ id: String, _ answer: String, prompt: String = "", steps: [ConversationStep]? = nil,
        running: Bool = false
    ) -> Turn {
        Turn(
            id: id, prompt: prompt, answer: answer, provider: "sample", botName: "", model: "mock",
            status: running ? "进行中" : "已完成", running: running, canCancel: running, canApply: false,
            canUndo: false, error: "", activity: "", files: [], phase: running ? "run" : "done",
            localOp: nil, groupID: nil, assignment: nil, steps: steps)
    }

    func testUniqueOldAnswerKeepsTheWholeMarkdownSource() throws {
        let original = "结论\n\n```swift\nlet ticket = \"Unique-053\"\n```\n\n保留这一段。"
        let turns = [turn("first", original)] + (1...128).map { turn("row-\($0)", "下一轮") }
        var index = ThreadFindIndex(query: "unique-053", turns: turns)
        XCTAssertEqual(index.hits.count, 1)
        let hit = try XCTUnwrap(index.current)
        XCTAssertEqual(hit.turnID, "first")
        XCTAssertEqual(hit.source, .answer)
        XCTAssertEqual(hit.text, original)
        XCTAssertEqual(hit.range, (original as NSString).range(of: "Unique-053"))
        index.move(-1)
        index.move(1)
        XCTAssertEqual(index.current?.turnID, "first")
    }

    func testNavigationCountsOccurrencesWithinTheSameFieldAndWrapsInBothDirections() {
        let turns = [turn("one", "查找查找", prompt: "查找"), turn("two", "再查找")]
        var index = ThreadFindIndex(query: "查找", turns: turns)
        XCTAssertEqual(index.hits.map(\.turnID), ["one", "one", "one", "two"])
        XCTAssertEqual(index.hits.map(\.source), [.prompt, .answer, .answer, .answer])
        XCTAssertEqual(index.hits.map(\.range.location), [0, 0, 2, 1])
        XCTAssertEqual(index.current?.source, .prompt)
        index.move(-1)
        XCTAssertEqual(index.current?.turnID, "two")
        index.move(1)
        XCTAssertEqual(index.current?.source, .prompt)
        index.move(1)
        XCTAssertEqual(index.current?.source, .answer)
        XCTAssertEqual(index.current?.range.location, 0)
        index.move(1)
        XCTAssertEqual(index.current?.range.location, 2)
    }

    func testEmojiAfterFlagAndCombiningCharacterHaveExactUTF16Ranges() throws {
        let emoji = "👩🏽‍💻"
        let original = "🇨🇳e\u{301}" + emoji + emoji
        let hits = ThreadFindIndex(query: emoji, turns: [turn("emoji", original)]).hits
        XCTAssertEqual(hits.map(\.range), [NSRange(location: 6, length: 7), NSRange(location: 13, length: 7)])
        for hit in hits {
            let range = try XCTUnwrap(Range(hit.range, in: original))
            XCTAssertEqual(String(original[range]), emoji)
        }
    }

    func testCanonicalEquivalentsSelectOriginalBytesInEitherDirection() throws {
        let decomposed = "Cafe\u{301}"
        let original = "😀Café|" + decomposed
        for query in ["Café", decomposed] {
            let hits = ThreadFindIndex(query: query, turns: [turn("accents", original)]).hits
            XCTAssertEqual(hits.map(\.range), [NSRange(location: 2, length: 4), NSRange(location: 7, length: 5)])
            for (hit, expected) in zip(hits, ["Café", decomposed]) {
                let range = try XCTUnwrap(Range(hit.range, in: hit.text))
                // String equality alone treats the two encodings as identical.
                XCTAssertEqual(Array(hit.text[range].utf8), Array(expected.utf8))
            }
        }
    }

    func testStepsReplaceLegacyAnswerAndDistinguishSameNamedMembers() {
        let steps = [
            ConversationStep(id: "out", kind: "text", body: "校验"),
            ConversationStep(
                id: "a", kind: "subagent", body: "分工", name: "助手", state: "ok", detail: "校验 A"),
            ConversationStep(
                id: "b", kind: "subagent", body: "分工", name: "助手", state: "ok", detail: "校验 B"),
            ConversationStep(id: "hidden", kind: "tool", body: "校验工具内部日志"),
        ]
        let turns = [turn("host", "校验旧字段", steps: steps)]
        let hits = ThreadFindIndex(query: "校验", turns: turns).hits
        XCTAssertEqual(hits.map(\.stepID), ["out", "a", "b"])
        XCTAssertEqual(hits.map(\.source), [.answer, .member, .member])
        XCTAssertEqual(hits.map(\.text), ["校验", "校验 A", "校验 B"])
    }

    func testReorderedMembersKeepTheSameReplyEvenWhenAssignmentAndAnswerMatch() throws {
        let first = ConversationStep(
            id: "a", kind: "subagent", body: "定位", name: "助手", state: "ok", detail: "定位")
        let second = ConversationStep(
            id: "b", kind: "subagent", body: "定位", name: "助手", state: "ok", detail: "定位")
        var before = ThreadFindIndex(query: "定位", turns: [turn("host", "", steps: [first, second])])
        before.move(-1)
        let selected = try XCTUnwrap(before.current)
        XCTAssertEqual(selected.stepID, "b")
        XCTAssertEqual(selected.source, .member)
        let after = ThreadFindIndex(
            query: "定位", turns: [turn("host", "", steps: [second, first])], preserving: selected)
        XCTAssertEqual(after.hits.count, 4)
        XCTAssertEqual(after.current?.stepID, "b")
        XCTAssertEqual(after.current?.source, .member)
    }

    func testStreamingAppendAndInsertedHistoryKeepSecondMatchAndRefreshItsSource() throws {
        let start = turn("live", "查找查找", running: true)
        var before = ThreadFindIndex(query: "查找", turns: [start])
        before.move(1)
        let selected = try XCTUnwrap(before.current)
        XCTAssertEqual(selected.range.location, 2)
        let text = "查找查找，继续查找"
        let fresh = [turn("old", "查找"), turn("live", text, running: true), turn("new", "查找")]
        var after = ThreadFindIndex(query: "查找", turns: fresh, preserving: selected)
        XCTAssertEqual(after.hits.count, 5)
        XCTAssertEqual(after.current?.turnID, "live")
        XCTAssertEqual(after.current?.range, selected.range)
        XCTAssertEqual(after.current?.text, text)
        after.move(1)
        XCTAssertEqual(after.current?.range.location, 7)
        after.move(1)
        XCTAssertEqual(after.current?.turnID, "new")
    }

    func testSameLengthRewriteAndEmptyQueriesDoNotRetainStaleHits() throws {
        let old = turn("same", "甲乙", running: true)
        let hit = try XCTUnwrap(ThreadFindIndex(query: "甲", turns: [old]).current)
        let edited = turn("same", "丙乙", running: true)
        for query in ["甲", "", " \n\t"] {
            var index = ThreadFindIndex(query: query, turns: [edited], preserving: hit)
            index.move(1)
            index.move(-1)
            XCTAssertTrue(index.hits.isEmpty)
            XCTAssertNil(index.current)
        }
    }
}

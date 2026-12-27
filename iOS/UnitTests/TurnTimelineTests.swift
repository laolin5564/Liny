import XCTest
@testable import Liny

final class TurnTimelineTests: XCTestCase {
    private let prefix = String(repeating: "f", count: 32)

    private func tag(_ index: Int) -> String {
        String(format: "%032d", index)
    }

    private func session(pid: String = "p") -> Session {
        Session(
            id: "s", pid: pid, title: "校对", updated: 1, provider: "sample", model: "mock", effort: "",
            mode: "ask", auto: false, botID: "", status: "", running: false, unread: false, groupID: nil)
    }

    private func turn(
        _ id: String, _ answer: String = "", phase: String = "done", status: String = "已完成",
        files: Bool = false, localOp: String? = nil
    ) -> Turn {
        Turn(
            id: id, prompt: "检查", answer: answer, provider: "sample", botName: "", model: "mock",
            status: status, running: phase != "done", canCancel: false, canApply: false, canUndo: false,
            error: "", activity: "", files: files ? [FileChange(path: "Test.swift", plus: 1, minus: 0)] : [],
            phase: phase, localOp: localOp, groupID: nil, assignment: nil)
    }

    private func patch(_ prior: Conversation, _ tail: Turn, version: Int) throws -> Conversation {
        let known = try XCTUnwrap(KnownTurns(prior, tag: tag(version - 1), prefixTag: prefix))
        let reply = SessionUpdate(
            session: prior.session, turns: nil, team: nil, journal: nil, turnsTag: tag(version),
            prefixTag: prefix, turnCount: prior.timeline.count, lastTurn: tail)
        return try reply.resolved(id: prior.session.id, known: known, reusing: prior.timeline)
    }

    func testFiveThousandRoundsKeepPrefixRowsAndSearchResultsAcrossTailRewrites() throws {
        let rows = (1...5_000).map { turn("page-\($0)", "原句 \($0)") }
        let original = Conversation(session: session(), turns: rows)
        var detail = original
        var results = ThreadFindIndex(query: "原句", timeline: original.timeline, previous: nil)
        XCTAssertEqual(results.hits.count, 5_000)
        results.move(124)
        let selected = try XCTUnwrap(results.current)
        for version in 2...25 {
            let found = version.isMultiple(of: 2)
            let tail = turn("page-5000", (found ? "原句" : "改写") + " \(version)", phase: "run")
            detail = try patch(detail, tail, version: version)
            XCTAssertEqual(detail.timeline.snapshotID, original.timeline.snapshotID)
            XCTAssertEqual(detail.timeline.count, 5_000)
            XCTAssertEqual(detail.timeline.active, 4_999)
            XCTAssertEqual(detail.timeline.turn(id: tail.id)?.answer, tail.answer)
            XCTAssertEqual(detail.timeline[124].answer, "原句 125")
            XCTAssertEqual(detail.timeline.rows[124].id, "page-125")
            var next = ThreadFindIndex(query: "原句", timeline: detail.timeline, previous: results)
            next.retainSelection(from: results)
            XCTAssertTrue(next.current?.round === selected.round)
            XCTAssertEqual(next.hits.count, found ? 5_000 : 4_999)
            XCTAssertEqual(next.hits.last?.text, found ? tail.answer : "原句 4999")
            results = next
        }
        XCTAssertEqual(original.timeline.last?.answer, "原句 5000")
        XCTAssertEqual(detail.timeline.last?.answer, "改写 25")
        let changedQuery = ThreadFindIndex(query: "改写", timeline: detail.timeline, previous: results)
        XCTAssertEqual(changedQuery.hits.map(\.turnID), ["page-5000"])
        let fresh = ThreadFindIndex(query: "原句", turns: detail.turns)
        XCTAssertTrue(fresh.hits.elementsEqual(results.hits))
        XCTAssertEqual(fresh.hits.map(\.text), results.hits.map(\.text))
    }

    func testNoPatchChainAndWireRoundTripContainsOnlyCurrentTurns() throws {
        let first = Conversation(session: session(), turns: [turn("one", "保留"), turn("two", "初稿")])
        weak var retired: TurnTimeline?
        let updated: Conversation
        do {
            let second = try patch(first, turn("two", "中间"), version: 2)
            retired = second.timeline
            updated = try patch(second, turn("two", "完成"), version: 3)
        }
        XCTAssertNil(retired)
        XCTAssertEqual(first.timeline.last?.answer, "初稿")
        XCTAssertEqual(updated.turns.map(\.answer), ["保留", "完成"])
        let data = try JSONEncoder().encode(updated)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["timeline"])
        XCTAssertEqual((object["turns"] as? [[String: Any]])?.last?["answer"] as? String, "完成")
        let reloaded = try JSONDecoder().decode(Conversation.self, from: data)
        XCTAssertEqual(reloaded, updated)
        XCTAssertNotEqual(updated.timeline.snapshotID, reloaded.timeline.snapshotID)
    }

    func testFullRepliesRebuildForReorderMissingMiddleAndExactUnicodeBytes() throws {
        let initial = [turn("one", "Café"), turn("two", "次页"), turn("last", "尾页")]
        let original = Conversation(session: session(), turns: initial)
        let known = try XCTUnwrap(KnownTurns(original, tag: tag(1), prefixTag: prefix))
        let oldSearch = ThreadFindIndex(query: "Café", timeline: original.timeline, previous: nil)
        func full(_ rows: [Turn]) throws -> Conversation {
            let update = SessionUpdate(
                session: session(), turns: rows, team: nil, journal: nil,
                turnsTag: tag(2), prefixTag: prefix, turnCount: rows.count)
            return try update.resolved(id: "s", known: known, reusing: original.timeline)
        }
        XCTAssertTrue(try full(initial).timeline === original.timeline)
        let changed = try full([turn("one", "Cafe\u{301}"), initial[1], initial[2]])
        XCTAssertNotEqual(changed.timeline.snapshotID, original.timeline.snapshotID)
        let fresh = ThreadFindIndex(query: "Café", timeline: changed.timeline, previous: oldSearch)
        XCTAssertNotEqual(fresh.current?.round.parts, oldSearch.current?.round.parts)
        XCTAssertEqual(fresh.current?.range.length, 5)
        let reordered = try full([initial[1], initial[0], initial[2]])
        let reorderedHits = ThreadFindIndex(query: "Café", timeline: reordered.timeline, previous: oldSearch)
        XCTAssertEqual(reorderedHits.current?.round.ordinal, 2)
        XCTAssertEqual(try full([initial[0], initial[2]]).timeline.position(of: "last"), 1)
        XCTAssertTrue(try full([]).timeline.isEmpty)
        let wrongProject = SessionUpdate(
            session: session(pid: "other"), turns: nil, team: nil, journal: nil, turnsTag: tag(2),
            prefixTag: prefix, turnCount: 3, lastTurn: initial[2])
        XCTAssertThrowsError(try wrongProject.resolved(id: "s", known: known))
    }

    func testQueuedFallbackGoalFileAndQuestionMetadataFollowOnlyTheirOwnRound() throws {
        let queued = turn("q", phase: "queued")
        var review = turn("review", status: "待合并", files: true)
        review.goal = Goal(id: "g", objective: "检查", command: "", state: "checking", detail: "", round: 1)
        review.steps = [ConversationStep(id: "guest", kind: "subagent", body: "", memberID: "a")]
        var last = turn("last", phase: "run", files: true)
        last.goal = Goal(id: "g", objective: "检查", command: "", state: "passed", detail: "", round: 2)
        last.questions = [PhoneQuestion(
            id: "format", jid: "last", sid: "s", pid: "p", title: "格式", detail: "", member: "成员",
            project: "校对", groupID: nil, kind: "clarification", choices: nil, acceptsText: true)]
        let first = Conversation(session: session(), turns: [queued, review, last])
        XCTAssertEqual(first.timeline.active, 2)
        XCTAssertEqual(first.timeline.crew, 1)
        XCTAssertEqual(first.timeline.goal, 2)
        XCTAssertFalse(first.timeline.busy)
        XCTAssertEqual(first.timeline.questions.map(\.id), ["format"])
        XCTAssertEqual(TurnReviewIndex(first).history.map(\.id), ["last"])
        let updated = try patch(first, turn("last", status: "待合并", files: true), version: 2)
        XCTAssertEqual(updated.timeline.active, 0)
        XCTAssertEqual(updated.timeline.goal, 1)
        XCTAssertTrue(updated.timeline.busy)
        XCTAssertTrue(updated.timeline.questions.isEmpty)
        let files = TurnReviewIndex(updated)
        XCTAssertEqual(files.primary?.id, "review")
        XCTAssertEqual(files.waiting.map(\.id), ["last", "review"])
        XCTAssertTrue(files.history.isEmpty)
        var metadata = session()
        metadata.attentionReason = ""
        let hint = try XCTUnwrap(KnownTurns(updated, tag: tag(2), prefixTag: prefix))
        let unchanged = SessionUpdate(
            session: metadata, turns: nil, team: nil, journal: nil, turnsTag: tag(2), turnsUnchanged: true)
        let current = try unchanged.resolved(id: "s", known: hint)
        XCTAssertTrue(current.timeline === updated.timeline)
        XCTAssertNil(TurnReviewIndex(current).primary)
    }

    func testTailOnlySelectionChangesAndEmptyPrefixRemainSearchable() throws {
        let original = Conversation(session: session(), turns: [turn("a", "无"), turn("b", "版本版本")])
        var current = ThreadFindIndex(query: "版本", timeline: original.timeline, previous: nil)
        current.move(1)
        let changed = try patch(original, turn("b", "版本"), version: 2)
        var next = ThreadFindIndex(query: "版本", timeline: changed.timeline, previous: current)
        next.retainSelection(from: current)
        XCTAssertEqual(next.selected, 0)
        XCTAssertEqual(next.current?.text, "版本")
        let gone = try patch(changed, turn("b", "无"), version: 3)
        var empty = ThreadFindIndex(query: "版本", timeline: gone.timeline, previous: next)
        empty.retainSelection(from: next)
        XCTAssertNil(empty.current)
        let back = try patch(gone, turn("b", "新版本"), version: 4)
        XCTAssertEqual(ThreadFindIndex(query: "版本", timeline: back.timeline, previous: empty).current?.text, "新版本")
    }

    func testCanonicalPathStatusRewriteAndTailOperationDoNotReuseAStaleRow() throws {
        var first = turn("tail", files: true)
        first.written = ["café.swift"]
        let detail = Conversation(session: session(), turns: [turn("one"), first])
        var changed = first
        changed.written = ["cafe\u{301}.swift"]
        let next = try patch(detail, changed, version: 2)
        XCTAssertFalse(detail.timeline === next.timeline)
        let live = try XCTUnwrap(next.timeline.last)
        XCTAssertEqual(FileWritebackIndex(live)["cafe\u{301}.swift"], "已写入")
        XCTAssertNil(FileWritebackIndex(live)["café.swift"])
        let applying = try patch(next, turn("tail", files: true, localOp: "apply"), version: 3)
        XCTAssertTrue(applying.timeline.busy)
        let cleared = try patch(applying, first, version: 4)
        XCTAssertFalse(cleared.timeline.busy)
        let duplicate = try patch(cleared, first, version: 5)
        XCTAssertTrue(duplicate.timeline === cleared.timeline)
    }
}

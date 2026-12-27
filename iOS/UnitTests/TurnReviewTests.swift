import XCTest
@testable import Liny

final class TurnReviewTests: XCTestCase {
    private func task(_ id: String, _ status: String, localOp: String = "", files: Bool = true) -> Turn {
        Turn(
            id: id, prompt: "测试申请", answer: "", provider: "test", botName: "", model: "", status: status,
            running: false, canCancel: false, canApply: localOp.isEmpty, canUndo: false, error: "", activity: "",
            files: files ? [FileChange(path: "src/A", plus: 1, minus: 0)] : [],
            phase: "done", localOp: localOp, groupID: nil, assignment: nil)
    }

    private func session(id: String, reason: String) -> Session {
        Session(
            id: "s", pid: "p", title: "", updated: 1, provider: "test", model: "", effort: "", mode: "agent",
            auto: false, botID: "", status: "", running: false, unread: false, groupID: nil,
            attentionReason: reason, attentionID: id)
    }

    func testLatestFailureDoesNotHideEarlierPendingRoundsOrPreviousWrites() {
        let turns = [
            task("old", "待合并"), task("done", "已合并到 Mac"),
            task("undo", "撤回遇到冲突"), task("in-flight", "待合并", localOp: "apply"),
            task("failed", "未完成", files: false),
        ]
        func indexed(_ sid: String, _ reason: String) -> TurnReviewIndex {
            TurnReviewIndex(Conversation(session: session(id: sid, reason: reason), turns: turns))
        }
        let index = indexed("failed", "任务失败")
        XCTAssertEqual(index.primary?.id, "undo")
        XCTAssertEqual(index.primary?.files, true)
        XCTAssertEqual(index.waiting.map(\.id), ["undo", "old"])
        XCTAssertEqual(index.history.map(\.id), ["in-flight", "done"])
        XCTAssertEqual(indexed("old", "待合并").primary?.id, "old")
        XCTAssertNil(indexed("", "").primary)
    }

    func testRevertedOrAlreadyIdenticalIsNotPendingEvenIfApplyRemainsAvailable() {
        var identical = task("same", "本机已有相同内容")
        identical.merge = "preview"
        identical.pendingPaths = []
        let turns = [task("reversed", "已撤回"), identical, task("next", "已完成", files: false)]
        let index = TurnReviewIndex(Conversation(session: session(id: "reversed", reason: "待合并"), turns: turns))
        XCTAssertNil(index.primary)
        XCTAssertTrue(index.waiting.isEmpty)
        XCTAssertEqual(index.history.map(\.id), ["same", "reversed"])
    }

    func testWritebackUsesCurrentDesktopFactsAndExactPaths() throws {
        var turn = task("job", "已合并")
        turn.merge = "partial"
        turn.written = ["one/app.swift", "two/app.swift", "café"]
        turn.conflicts = ["two/app.swift"]
        turn.pendingPaths = ["three/app.swift", "two/app.swift", "cafe\u{301}"]
        let decoded = try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(turn))
        let index = FileWritebackIndex(decoded)
        XCTAssertEqual(index["one/app.swift"], "已写入")
        XCTAssertEqual(index["two/app.swift"], "冲突")
        XCTAssertEqual(index["three/app.swift"], "待合并")
        XCTAssertEqual(index["café"], "已写入")
        XCTAssertEqual(index["cafe\u{301}"], "待合并")
        XCTAssertNil(index["app.swift"])
        XCTAssertEqual(decoded.writeback?.kind, .problem)
        XCTAssertTrue(decoded.writeback?.text.contains("1 个冲突") == true)
        turn.merge = "undoConflict"
        XCTAssertEqual(turn.writeback?.text, "撤回遇到冲突")
    }

    func testLegacyStatusesAndMissingEvidenceNeverInventPerPathSuccess() throws {
        let legacy = task("old", "已合并到 Mac")
        let decoded = try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(decoded.writeback?.text, "已合并到 Mac")
        XCTAssertNil(FileWritebackIndex(decoded)["src/A"])
        XCTAssertEqual(task("x", "已合并 2 个文件，1 个冲突").writeback?.kind, .problem)
        XCTAssertEqual(task("x", "已完成", localOp: "undo").writeback?.kind, .active)
        var current = task("new", "验收通过")
        XCTAssertNotEqual(current.writeback?.kind, .applied)
        current.merge = "applied"
        current.written = []
        XCTAssertNotEqual(current.writeback?.kind, .applied)
        current.written = ["src/A"]
        XCTAssertEqual(current.writeback?.kind, .applied)
        current.mergeError = "文件在电脑上变化"
        XCTAssertEqual(current.writeback?.kind, .problem)
    }
}

import Foundation

// Pure inbox index tests. In-memory values only; no files, network or UI.
@main
enum InboxTests {
    static func expect(_ condition: Bool, _ reason: String, line: Int = #line) {
        guard condition else { fatalError("InboxTests line \(line) \(reason)") }
    }

    static func turn(
        _ jid: String, _ sid: String, project: String = "/work/Alpha", at time: Double = 1,
        phase: String = "done", merge: String = "none", mergeError: String = "",
        files: [String] = [], written: [String] = [], conflicts: [String] = [],
        prompt: String = "任务", model: String = "claude-opus-5-6", liveModel: String = ""
    ) -> Turn {
        Turn(
            jid: jid, sid: sid, project: project, prompt: prompt, model: model, effort: "high",
            mode: .agent, auto: true, attachments: [], started: time, accepted: time, ended: 0,
            phase: phase, error: phase == "error" ? "失败原因" : "", blocks: [], liveModel: liveModel, native: "",
            files: files.map { Change(path: $0, kind: "modified", plus: 1, minus: 0, binary: false) },
            conflicts: conflicts, written: written, merge: merge, mergeError: mergeError, branch: "",
            fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
            duration: 0, steps: 0)
    }

    static func library() -> Library {
        var value = Library()
        value.projects = [
            Project(id: "pa", path: "/work/Alpha"),
            Project(id: "pb", path: "/work/Beta"),
            Project(id: "ph", path: "/work/Hidden", hidden: true),
        ]
        value.sessions = [
            Conversation(id: "s1", pid: "pa", label: "登录页面"),
            Conversation(id: "s2", pid: "pa", label: "Refactor"),
            Conversation(id: "s3", pid: "pb"),
            Conversation(id: "unread", pid: "pa", label: "未读", unread: true),
            Conversation(id: "archived", pid: "pa", label: "归档", archived: true, unread: true),
            Conversation(id: "hidden", pid: "ph", label: "隐藏", unread: true),
        ]
        return value
    }

    static func index(_ turns: [Turn]) -> InboxIndex {
        InboxIndex(library: library(), turns: Dictionary(grouping: turns, by: \.sid))
    }

    static func item(_ index: InboxIndex, _ id: String, line: Int = #line) -> InboxItem {
        guard let found = index.items.first(where: { $0.id == id }) else {
            fatalError("InboxTests line \(line) missing item \(id)")
        }
        return found
    }

    static func ids(_ index: InboxIndex, _ lane: InboxLane?, _ query: String = "") -> [String] {
        index.matching(lane: lane, query: query).map(\.id)
    }

    static func main() {
        testLanes()
        testFailures()
        testUnread()
        testShelved()
        testOverlaps()
        testRemainingPaths()
        testOrderAndNames()
        testSearch()
        print("Inbox tests passed")
    }

    static func testLanes() {
        expect(InboxLane.allCases == [.attention, .running, .unread, .history], "lane priority")
        expect(index([]).items.isEmpty, "empty index")

        // An unread conversation proves attention and history rules precede unread.
        let done: [(merge: String, error: String, conflicts: [String], lane: InboxLane, reason: String)] = [
            ("preview", "", [], .attention, "待合并"),
            ("preview", "locked", [], .attention, "合并出错"),
            ("partial", "", [], .attention, "部分合并"),
            ("partial", "content", ["a"], .attention, "部分合并，有冲突"),
            ("conflict", "content", ["a"], .attention, "合并冲突"),
            ("undoConflict", "content", ["a"], .attention, "撤回冲突"),
            ("applied", "disk", [], .attention, "合并出错"),
            ("reverted", "", [], .history, "已撤回"),
            ("applied", "", [], .unread, "已合并"),
            ("unchanged", "", [], .unread, "已完成"),
            ("none", "", [], .unread, "已完成"),
        ]
        for state in done {
            let result = item(
                index([
                    turn(
                        "x", "unread", merge: state.merge, mergeError: state.error, files: ["a"],
                        conflicts: state.conflicts)
                ]), "x")
            expect(result.lane == state.lane, "lane for \(state.merge) \(state.error)")
            expect(result.reason == state.reason, "reason for \(state.merge) \(state.error)")
        }
        for phase in ["queued", "prepare", "upload", "run", "offline", "receive", "merge", "stopping"] {
            let result = item(index([turn("x", "unread", phase: phase, merge: "preview", files: ["a"])]), "x")
            expect(result.lane == .running, "\(phase) is running")
        }
        expect(item(index([turn("x", "s1", phase: "queued")]), "x").reason == "排队中", "queued reason")
        expect(item(index([turn("x", "s1", phase: "offline")]), "x").reason == "离线，等待重连", "offline reason")

        let stopped = item(index([turn("x", "unread", phase: "cancelled")]), "x")
        expect(stopped.lane == .history && stopped.reason == "已停止", "stopped turn is history")
        expect(item(index([turn("x", "s1", merge: "applied")]), "x").lane == .history, "read success is history")
    }

    static func testFailures() {
        let failed = turn("failed", "s1", at: 5, phase: "error")
        expect(item(index([failed]), "failed").lane == .attention, "current failure")
        expect(
            item(index([turn("old", "s1", at: 1), failed]), "failed").lane == .attention, "older turn does not resolve"
        )
        expect(
            item(index([failed, turn("other", "s2", at: 9)]), "failed").lane == .attention,
            "other conversation does not resolve")
        for phase in ["queued", "run", "done", "cancelled", "error"] {
            expect(
                item(index([failed, turn("new", "s1", at: 9, phase: phase)]), "failed").lane == .history,
                "later \(phase) turn supersedes failure")
        }
        expect(
            item(index([turn("new", "s1", at: 9), failed]), "failed").lane == .history, "input order is irrelevant")
        expect(
            item(index([failed, turn("tie", "s1", at: 5)]), "failed").lane == .history, "later entry wins equal times")

        let pending = turn("pending", "s1", at: 1, merge: "preview", files: ["a"])
        expect(
            item(index([pending, turn("new", "s1", at: 9)]), "pending").lane == .attention,
            "newer turn does not discard pending changes")
    }

    static func testUnread() {
        let result = index([
            turn("one", "unread", at: 1), turn("two", "unread", at: 2),
            turn("stop", "unread", at: 3, phase: "cancelled"),
        ])
        expect(ids(result, .unread) == ["two"], "only latest success is unread")
        expect(ids(result, .history) == ["stop", "one"], "remaining turns are history")

        let pending = index([
            turn("one", "unread", at: 1), turn("two", "unread", at: 2, merge: "preview", files: ["a"]),
        ])
        expect(
            ids(pending, .attention) == ["two"] && ids(pending, .unread).isEmpty, "do not fall back to older success")
    }

    static func testShelved() {
        for (sid, label) in [("archived", "已归档"), ("hidden", "已隐藏")] {
            let path = sid == "hidden" ? "/work/Hidden" : "/work/Alpha"
            let result = index([
                turn("ok", sid, project: path, at: 1),
                turn("pending", sid, project: path, at: 2, merge: "preview", files: ["a"]),
                turn("live", sid, project: path, at: 3, phase: "run"),
            ])
            expect(ids(result, .history) == ["pending", "ok"], "\(sid) completed turns are history")
            expect(ids(result, .running) == ["live"], "\(sid) active turn remains visible")
            expect(item(result, "pending").reason == label + " · 待合并", "\(sid) keeps underlying state")
            let failed = index([turn("failed", sid, project: path, phase: "error")])
            expect(ids(failed, .history) == ["failed"], "\(sid) failure is history")
        }
    }

    static func testOverlaps() {
        let result = index([
            turn("a", "s1", at: 1, merge: "preview", files: ["z.swift", "b.swift", "done.swift", "only.swift"]),
            turn(
                "b", "s2", at: 2, merge: "partial", files: ["z.swift", "b.swift", "done.swift"],
                written: ["done.swift"], conflicts: ["b.swift"]),
            turn("same", "s1", at: 3, merge: "conflict", files: ["only.swift"], conflicts: ["only.swift"]),
            turn("else", "s3", project: "/work/Beta", at: 4, merge: "preview", files: ["z.swift", "only.swift"]),
        ])
        expect(item(result, "a").overlaps == ["b.swift", "z.swift"], "sorted overlap excludes written files")
        expect(item(result, "b").overlaps == ["b.swift", "z.swift"], "overlap is symmetric")
        expect(item(result, "same").overlaps.isEmpty, "same conversation does not overlap itself")
        expect(item(result, "else").overlaps.isEmpty, "other project does not overlap")

        let inactive = [
            turn("x", "s2", merge: "applied", files: ["a"], written: ["a"]),
            turn("x", "s2", merge: "reverted", files: ["a"]),
            turn("x", "s2", merge: "undoConflict", mergeError: "e", files: ["a", "b"], written: ["b"]),
            turn("x", "s2", phase: "cancelled", merge: "preview", files: ["a"]),
            turn("x", "s2", phase: "run", files: ["a"]),
            turn("x", "archived", merge: "preview", files: ["a"]),
        ]
        for other in inactive {
            let pair = index([turn("p", "s1", merge: "preview", files: ["a"]), other])
            expect(
                item(pair, "p").overlaps.isEmpty && item(pair, "x").overlaps.isEmpty,
                "no overlap with \(other.phase) \(other.merge) in \(other.sid)")
        }
    }

    static func testRemainingPaths() {
        // The engine resolved same.swift without writing it and wrote saved.swift.
        // Only blocked.swift remains in its merge queue.
        let paths = ["same.swift", "saved.swift", "blocked.swift"]
        var first = turn("a", "s1", merge: "partial", files: paths, written: ["saved.swift"])
        let second = turn("b", "s2", merge: "preview", files: paths)
        first.pendingPaths = ["blocked.swift"]
        let exact = index([first, second])
        expect(item(exact, "a").overlaps == ["blocked.swift"], "ignore settled unchanged files")
        expect(item(exact, "b").overlaps == ["blocked.swift"], "other session sees the same overlap")
        first.pendingPaths = []
        expect(index([first, second]).items.allSatisfy { $0.overlaps.isEmpty }, "empty list is authoritative")
        first.pendingPaths = nil
        expect(item(index([first, second]), "a").overlaps == ["blocked.swift", "same.swift"], "legacy fallback")
    }

    static func testOrderAndNames() {
        let result = index([
            turn("b", "s1", at: 5), turn("new", "s2", at: 9),
            turn("a", "s3", project: "/work/Beta", at: 5), turn("old", "unread", at: 1, phase: "run"),
        ])
        expect(result.items.map(\.id) == ["new", "a", "b", "old"], "newest first with stable ties")
        expect(ids(result, nil) == result.items.map(\.id), "nil lane and blank query return everything")
        expect(item(result, "b").projectName == "Alpha" && item(result, "b").sessionName == "登录页面", "names")
        expect(item(result, "a").sessionName == "新对话", "unnamed conversation")

        let orphan = item(index([turn("x", "gone", project: "/tmp/Orphan", prompt: "孤立任务")]), "x")
        expect(
            orphan.projectName == "Orphan" && orphan.sessionName == "孤立任务" && orphan.lane == .history,
            "turn without a library entry")
    }

    static func testSearch() {
        let result = index([
            turn(
                "abc123", "s2", at: 2, merge: "applied", files: ["Sources/LoginView.swift"],
                written: ["Sources/LoginView.swift"], prompt: "Fix the Button", model: "custom-model",
                liveModel: "claude-fable-5-2"),
            turn("def456", "s3", project: "/work/Beta", at: 1, phase: "run", prompt: "其他"),
        ])
        let queries = [
            "ABC12", "ALPHA", "refactor", "fix THE button", "CUSTOM-model", "CLAUDE-FABLE", "fable 5.2",
            "loginview.SWIFT", "  alpha   button\n",
        ]
        for query in queries {
            expect(ids(result, nil, query) == ["abc123"], "search \(query)")
        }
        expect(ids(result, .history, "loginview") == ["abc123"], "history remains searchable")
        expect(ids(result, .running, "loginview").isEmpty, "lane and query combine")
        expect(ids(result, nil, "alpha 其他").isEmpty, "all words must match one item")
        expect(ids(result, nil, " \n ").count == 2, "whitespace query is blank")
        expect(ids(result, nil, "不存在").isEmpty, "no match")
    }
}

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
        testSnapshots()
        testStreamingSnapshots()
        testSharedFiles()
        testGroupedFiles()
        testRemainingPaths()
        testOrderAndNames()
        testSearch()
        print("Inbox tests passed")
    }

    static func testLanes() {
        expect(InboxLane.allCases == [.attention, .running, .unread, .history], "lane priority")
        expect(index([]).items.isEmpty, "empty index")
        var live = turn("live", "s", phase: "run")
        live.questions = [
            ModelQuestion(id: "q1", question: "选择", options: ["甲", "乙"], delivery: "live", allowFreeText: false),
            ModelQuestion(id: "q2", question: "说明", options: [], delivery: "live", allowFreeText: true),
            ModelQuestion(id: "q3", question: "稍后", options: [], delivery: "queue"),
        ]
        expect(live.title == "等我回答", "live questions show while running")
        let cards = live.inboxQuestions(pid: "p")
        expect(cards.map(\.id) == ["q1", "q2"], "deferred questions stay out of live inbox")
        expect(cards.map(\.acceptsText) == [false, true], "native input policy")
        expect(cards[1].phoneValue["acceptsText"] as? Bool == true, "phone answer payload")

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

    static func testSnapshots() {
        let store = InboxSnapshots()
        var data = library()
        var tasks = ["s1": [turn("one", "s1", phase: "run")], "s2": [turn("two", "s2", prompt: "定位")]]
        let initial = store.current(library: data, turns: tasks)
        expect(ids(initial, .running, "登录页面") == ["one"], "first query")
        expect(store.current(library: data, turns: tasks) === initial, "snapshot reused")
        tasks["s1"]![0].phase = "done"
        tasks["s1"]![0].liveModel = "Model-ABC"
        let updated = store.current(library: data, turns: tasks)
        expect(ids(updated, .running, "登录页面").isEmpty, "changed phase")
        expect(ids(updated, .history, "model-abc") == ["one"], "model updated")
        expect(ids(updated, .history, "定位") == ["two"], "unchanged entry retained")
        data.sessions[0].label = "新标签"
        data.projects[0].path = "/work/Renamed"
        let renamed = store.current(library: data, turns: tasks)
        expect(ids(renamed, nil, "登录页面").isEmpty, "old label invalidated")
        expect(ids(renamed, nil, "新标签 renamed") == ["one"], "new project and label")
        tasks["s1"] = nil
        expect(store.current(library: data, turns: tasks)["one"] == nil, "deleted item dropped")
        expect(ids(initial, .running, "登录页面") == ["one"], "earlier snapshot remains independent")
    }

    static func testSharedFiles() {
        let shared = "Sources/搜索.swift"
        let first = turn("one", "s1", at: 1, merge: "preview", files: [shared, "solo"])
        var second = turn("two", "s2", at: 2, merge: "partial", files: [shared, "x"])
        let beta = turn("other", "s3", project: "/work/Beta", at: 3, merge: "preview", files: [shared])
        let paired = index([first, second, beta])
        expect(paired["one"]?.turn == first && paired["gone"] == nil, "look up original selection")
        expect(paired.results(for: "搜索").overlapping.map(\.id) == ["two", "one"], "only shared pending paths")
        expect(paired.results(for: "refactor").overlapping.map(\.id) == ["two"], "apply search to overlap tab")
        expect(
            paired.sharing(shared, in: first.project).map(\.id) == ["two", "one"],
            "comparison includes peers outside search")
        expect(paired.sharing(shared, in: beta.project).isEmpty, "project scope")
        expect(paired.sharing("solo", in: first.project).isEmpty, "exact path")
        second.pendingPaths = ["x"]
        let settled = index([first, second, beta])
        expect(settled.results(for: "搜索").overlapping.isEmpty, "no stale overlap after write")
        expect(settled.sharing(shared, in: first.project).isEmpty, "no stale comparison")
    }

    static func testGroupedFiles() {
        let file = "Sources/Cafe\u{301}.swift"
        let paths = ["Tests/登录.swift", file, "README.md"]
        let first = turn("one", "s1", at: 9, merge: "preview", files: paths, prompt: "修复显示")
        let older = turn("old", "s1", at: 8.5, merge: "preview", files: [file])
        var other = turn(
            "two", "s2", at: 8, merge: "partial", files: paths, written: ["README.md"],
            conflicts: [file], prompt: "增加测试")
        let beta = turn("beta", "s3", project: "/work/Beta", at: 10, merge: "preview", files: paths)
        let peer = turn("beta-peer", "other", project: "/work/Beta", at: 7, merge: "preview", files: [file])
        let source = index([peer, beta, other, older, first])
        let list = source.sharedFiles(matching: " ")
        expect(list.map(\.id.path) == [file, file, paths[0]], "prioritize conflicts, then newest project")
        expect(list.map(\.id.project) == [first.project, beta.project, first.project], "isolate same file names")
        expect(list.map(\.hasConflict) == [true, false, false], "conflict belongs to its file only")
        expect(
            list[0].conversationCount == 2 && list[0].tasks.map(\.id) == ["one", "old", "two"],
            "count conversations separately from turns")
        let tasks = list[0].tasks
        let automatic = InboxPair().resolve(tasks, shared: true)
        expect(automatic.left?.id == "one" && automatic.right?.id == "two", "prefer different conversations")
        expect(InboxPair().resolve(tasks, shared: false).right?.id == "old", "manual order is respected")
        let pinned = InboxPair.choosing("old", onLeft: true, current: "one", opposite: "two")
        let pair = pinned.resolve(tasks, shared: true)
        expect(pair.left?.id == "old" && pair.right?.id == "two", "change only the requested side")
        let swapped = InboxPair.choosing("old", onLeft: false, current: "two", opposite: "old")
        expect(swapped.left == "two" && swapped.right == "old", "swap visible sides")
        let remaining = pinned.resolve(tasks.filter { $0.id != "old" }, shared: true)
        expect(remaining.left?.id == "one" && remaining.right?.id == "two", "refresh after a task disappears")
        let single = pinned.resolve([tasks[2]], shared: true)
        expect(single.left?.id == "two" && single.right == nil, "one surviving result")
        expect(source.sharedFiles(forTask: "one").map(\.id.path) == [file, paths[0]], "navigate within task")
        expect(source.sharedFiles(forTask: "gone").isEmpty, "missing task has no menu")
        let exact = source.sharedFiles(matching: "ALPHA Café refactor")
        expect(exact.map(\.id) == [list[0].id] && exact.first?.tasks.count == 3, "show every owner on a path hit")
        expect(source.sharedFiles(matching: "修复显示 增加测试").isEmpty, "no cross-owner matches")
        expect(source.sharedFiles(matching: "Tests Café").isEmpty, "no cross-file matches")
        expect(source.sharedFiles(matching: "README").isEmpty, "no settled siblings")
        expect(source.sharedFiles(matching: "修复显示").count == 2, "metadata can match multiple files")
        expect(source["one"]?.matchedPath("修复显示 .swift Café") == file, "specific filename beats extension")
        expect(source["one"]?.matchedPath("修复显示") == nil, "metadata alone should not force a path")
        expect(source["two"]?.reviewReason(for: paths[0]) == "此文件待合并", "conflict on a different file")
        expect(source["two"]?.reviewReason(for: file) == "此文件有冲突", "specific conflict")
        let deep = String(repeating: "设计", count: 200) + "\n  需要检索的末尾"
        let prompt = index([turn("deep", "s1", prompt: deep)])["deep"]
        expect(prompt?.displayTitle("设计 末尾").contains("末尾") == true, "reveal a match past the first line")
        expect(prompt?.displayTitle("") == deep.shortened, "unchanged title without a search")
        other.pendingPaths = ["unknown.swift", paths[0]]
        var changed = first
        changed.pendingPaths = ["unknown.swift", paths[0]]
        let current = index([other, changed])
        expect(current.sharedFiles(matching: "").map(\.id.path) == [paths[0]], "skip paths without a diff")
        expect(current.sharing(file, in: first.project).isEmpty, "refresh after partial merge")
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
        let matched = item(index([first]), "a")
        expect(matched.lane == .history && matched.reason == "本机已有相同内容", "matched files need no review")
        first.interrupted = true
        expect(item(index([first]), "a").lane == .attention, "do not hide interrupted work")
        first.interrupted = false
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
        let chinese = index([turn("c", "s1", files: ["Cafe\u{301}/主题.swift"], prompt: "修复😀导出")])
        for query in ["修复 主题", "CAFÉ .Swift 😀", "cafe\u{301} 已完成", "修复  主题"] {
            expect(ids(chinese, nil, query) == ["c"], "normalized filename and multi-word query")
            expect(ids(chinese, .running, query).isEmpty, "cached match respects new lane")
        }
        expect(ids(chinese, nil, "登录页面修复").isEmpty, "no match across field boundaries")
        expect(ids(chinese, .history, "").count == 1, "clearing search restores lane")
    }
}

extension InboxTests {
    static func testStreamingSnapshots() {
        var data = library()
        let store = InboxSnapshots()
        var tasks = [
            "s1": [
                turn("pending", "s1", merge: "preview", files: ["shared.swift"]),
                turn("a", "s1", at: 4, phase: "run", prompt: "动态", liveModel: "旧模型"),
            ],
            "s2": [turn("peer", "s2", merge: "preview", files: ["shared.swift"])],
            "unread": [
                turn("earlier", "unread", at: 2),
                turn("b", "unread", at: 3, phase: "run", prompt: "动态"),
            ],
        ]
        let first = store.current(library: data, turns: tasks)
        expect(first.sharedFiles(matching: "shared.swift").count == 1, "overlap before streaming")
        expect(ids(first, .running, "动态") == ["a", "b"], "seed filtered results")
        tasks["s1"]![1].blocks = [Step(id: "r", kind: "text", body: "e\u{301}", name: "", state: "", detail: "")]
        tasks["unread"]![1].outputTokens = 7
        let second = store.current(library: data, turns: tasks)
        expect(item(first, "pending") === item(second, "pending"), "stable tasks retain identity")
        expect(item(first, "a").turn.answer.isEmpty, "old reference stays immutable")
        let filtered = second.results(for: "动态")
        expect(filtered.items.first === second["a"], "search uses the current answer")
        expect(filtered.lanes[.running]?.last?.turn.outputTokens == 7, "second session refreshed")
        expect(second.sharedFiles(matching: "shared.swift").first?.tasks.count == 2, "preserve overlapping peers")
        expect(ids(second, .unread) == ["earlier"], "running does not consume previous unread")
        tasks["s1"]![1].blocks[0].body = "é"
        let third = store.current(library: data, turns: tasks)
        let answer = third.matching(lane: .running, query: "").first?.turn.answer ?? ""
        expect(answer.utf8.elementsEqual("é".utf8), "canonical rewrite changes copied bytes")
        expect(ids(third, nil, "旧模型") == ["a"], "seed old model query")
        tasks["s1"]![1].liveModel = "新模型"
        let model = store.current(library: data, turns: tasks)
        expect(ids(model, nil, "旧模型").isEmpty && ids(model, nil, "新模型") == ["a"], "model query invalidated")
        tasks["unread"]![1].provider = "codex"
        tasks["unread"]![1].codexApproval = CodexApproval(
            id: "request", title: "审批", detail: "", choices: [.init(id: "yes", label: "确认")])
        let approval = store.current(library: data, turns: tasks)
        expect(ids(approval, .attention, "等待你批准") == ["b"], "approval is immediate")
        tasks["unread"]![1].phase = "done"
        let finished = store.current(library: data, turns: tasks)
        expect(ids(finished, .unread) == ["b"], "completion transfers unread to latest success")
        data.sessions[3].unread = false
        tasks["s1"]![1].started = 1.5
        tasks["s2"]![0].pendingPaths = []
        let final = store.current(library: data, turns: tasks)
        expect(ids(final, .unread).isEmpty && final.items.first?.id == "b", "read state and retiming")
        expect(final.sharedFiles(matching: "shared.swift").isEmpty, "settled peer invalidates overlap")
    }
}

import AppKit
import Combine
import Darwin
import Foundation

// Core client tests. No windows, no clipboard, no network and no Claude process.
@main
@MainActor
enum ClientTests {
    static var checks = 0
    static func expect(_ condition: @autoclosure () -> Bool, _ reason: String, line: Int = #line) {
        guard condition() else { fatalError("ClientTests line \(line) \(reason)") }
        checks += 1
    }

    static func turn(_ m: Submission, phase: String, time: Double, file: String? = nil) -> Turn {
        let changes = [file].compactMap { $0 }.map {
            Change(path: $0, kind: "modified", plus: 1, minus: 1, binary: false)
        }
        return Turn(
            jid: m.jid, sid: m.sid, project: m.project, prompt: m.prompt, model: m.model, effort: m.effort,
            mode: m.mode, auto: m.auto,
            attachments: m.attachments, started: time, accepted: time, ended: phase == "done" ? time + 1 : 0,
            phase: phase, error: "", blocks: [], liveModel: m.model, native: "", files: changes,
            conflicts: [], written: [], merge: changes.isEmpty ? "none" : "preview", mergeError: "", branch: "",
            fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0, duration: 0,
            steps: 0)
    }

    static func checkWorkspaceNavigation(_ ws: Workspace) {
        // Reuse the temporary store's only lease, before ready, so replay has
        // no notification, title or engine side effects.
        let saved = ws.library
        let focus = ws.focusID
        let first = Project(path: Identity.root.path)
        let second = Project(path: Identity.media.path)
        let a = Conversation(pid: first.id, label: "甲", updated: 10, unread: true)
        let b = Conversation(pid: second.id, label: "乙", updated: 20)
        let unsent = Conversation(pid: first.id, label: "草稿", updated: 30)
        defer {
            ws.library.selected = nil
            for row in [a, b, unsent] { ws.deleteConversation(row.id) }
            ws.library = saved
            ws.refreshProject()
            ws.focusID = focus
            expect(ws.turns.isEmpty && ws.active.isEmpty && ws.previousOpenTab == nil, "discard navigation fixture")
            expect(ws.save(), "restore the original temporary library")
        }
        ws.library.projects = [first, second]
        ws.library.sessions = [unsent, a, b]
        ws.library.tabOrder = [a.id, unsent.id, b.id]
        ws.select(unsent.id)
        expect(
            ws.openTabs == [a, unsent, b] && ws.listedConversations.isEmpty && ws.conversationsByProject.isEmpty,
            "warm all three lists before editing a draft")
        ws.setText("留在标签页", for: unsent.id)
        expect(
            ws.openTabs[1].draft.text == "留在标签页" && ws.listedConversations.isEmpty
                && ws.conversationsByProject.isEmpty, "unsent edits refresh only the tab")

        func queued(_ row: Conversation, _ project: Project, _ time: Double) -> Turn {
            let request = Submission(
                sid: row.id, project: project.path, prompt: row.title, mode: .ask,
                model: "", effort: "", auto: false, attachments: [])
            return turn(request, phase: "queued", time: time)
        }
        func replay(_ row: Turn) { ws.receive(Event(kind: "turn", turn: row)) }
        var initial = queued(a, first, 10)
        let other = queued(b, second, 20)
        let emptyRevision = ws.transcriptOrderRevision(a.id)
        replay(initial)
        let firstRevision = ws.transcriptOrderRevision(a.id)
        expect(firstRevision != emptyRevision && ws.queuedCount(in: a.id) == 1, "index the first queued turn")
        replay(other)
        let otherRevision = ws.transcriptOrderRevision(b.id)
        expect(
            ws.transcriptOrderRevision(a.id) == firstRevision && ws.queuedCount(in: b.id) == 1,
            "another conversation has an independent order and queue")
        expect(
            ws.listedConversations == [b, a] && ws.conversationsByProject == [first.id: [a], second.id: [b]],
            "first turns populate the previously empty sidebar")
        expect(
            ws.listedProjectIndex(a.id) == 0 && ws.listedProjectIndex(unsent.id) == nil,
            "project positions exclude drafts and use the project-local order")
        // Tab order, global recency and per-project positions deliberately differ.
        ws.setText("甲的新草稿", for: a.id)
        let alpha = Draft(text: "甲的新草稿")
        expect(
            ws.openTabs[0].draft == alpha && ws.listedConversations[1].draft == alpha
                && ws.conversationsByProject[first.id]?.first?.draft == alpha, "text reaches every cached position")
        let beta = Draft(text: "乙的新草稿", goalCommand: "示例")
        ws.setDraft(beta, for: b.id)
        expect(
            ws.openTabs[2].draft == beta && ws.listedConversations[0].draft == beta
                && ws.conversationsByProject[second.id]?.first?.draft == beta && ws.current?.id == unsent.id,
            "replace an inactive draft without changing selection or sort order")
        ws.select(a.id)
        expect(
            ws.openTabs[0].unread == false && ws.listedConversations[1].unread == false
                && ws.conversationsByProject[first.id]?.first?.unread == false, "selection clears all unread snapshots"
        )
        ws.select(b.id)
        expect(ws.previousOpenTab?.id == a.id && ws.previousOpenTab?.draft == alpha, "previous tab follows visits")
        ws.returnToPreviousTab()
        expect(ws.current?.id == a.id && ws.previousOpenTab?.id == b.id, "return to the last viewed tab")
        ws.returnToPreviousTab()
        ws.closeTab(a.id)
        expect(ws.current?.id == b.id && ws.previousOpenTab?.id == unsent.id, "skip a closed previous tab")
        ws.closeTab(unsent.id)
        expect(ws.previousOpenTab == nil && ws.openTabs.map(\.id) == [b.id], "no previous tab remains")

        let original = ws.library
        let pendingA = Submission(
            sid: a.id, project: first.path, prompt: "甲的消息", mode: .ask,
            model: "", effort: "", auto: false, attachments: [])
        let pendingB = Submission(
            sid: b.id, project: second.path, prompt: "乙的消息", mode: .ask,
            model: "", effort: "", auto: false, attachments: [])
        var replacement = original
        replacement.sessions.reverse()
        replacement.pending = [pendingA, pendingB]
        replacement.tabOrder = [a.id, b.id]
        replacement.selected = a.id
        ws.library = replacement
        expect(ws.current?.id == a.id && ws.outbox == [pendingA] && ws.history == [initial],
               "a library replacement keeps the selected draft, pending queue and turn together")
        expect(ws.openTabs.map(\.id) == [a.id, b.id] && ws.conversation(b.id)?.draft == beta,
               "validate positions against the new sessions even when the count is unchanged")
        ws.library = original
        expect(ws.current?.id == b.id && ws.outbox.isEmpty && ws.history == [other],
               "no read retains an obsolete library snapshot")

        let later = queued(a, first, 30)
        replay(later)
        let laterVersion = ws.turnRevision(later)
        expect(ws.runningCount == 3, "count all open jobs across both sessions")
        let appended = ws.transcriptOrderRevision(a.id)
        expect(appended != firstRevision && ws.queuedCount(in: a.id) == 2, "append to the background queue")
        initial.phase = "run"
        replay(initial)
        initial.outputTokens = 12
        replay(initial)
        replay(initial)
        expect(
            ws.queuedCount(in: a.id) == 1 && ws.transcriptOrderRevision(a.id) == appended,
            "phase, stream and duplicate events preserve row order")
        initial.started = 40
        replay(initial)
        let reordered = ws.transcriptOrderRevision(a.id)
        expect(
            ws.indexedTurn(later.id, in: a.id) == later && ws.turnRevision(later) == laterVersion,
            "a moved, unchanged turn keeps its content version")
        expect(ws.indexedTurn(initial.id, in: b.id) == nil, "turn lookups are session scoped")
        expect(
            reordered != appended && ws.turns[a.id]?.map(\.id) == [later.id, initial.id],
            "moving an existing turn invalidates the order without changing the count")
        initial.blocks = [Step(id: later.id, kind: "steer", body: "补充", name: "", state: "sent", detail: "")]
        replay(initial)
        replay(later)
        expect(
            ws.runningCount == 2 && ws.indexedTurn(later.id, in: a.id) == nil,
            "a promoted turn leaves the activity and position indexes")
        expect(ws.steeringParent(later.id, in: a.id)?.id == initial.id, "the delivered message resolves to its parent")
        expect(
            ws.transcriptOrderRevision(a.id) != reordered && ws.queuedCount(in: a.id) == 0
                && ws.turns[a.id]?.map(\.id) == [initial.id], "a promoted turn stays out of the queue on replay")
        expect(
            ws.transcriptOrderRevision(b.id) == otherRevision && ws.queuedCount(in: b.id) == 1
                && ws.history == [other], "background changes leave the current conversation intact")
        expect(ws.conversationHeader.native == nil && ws.conversationHeader.changes == nil, "initial header")
        var updated = other
        updated.native = "demo-session"
        updated.files = [Change(path: "Example.swift", kind: "modified", plus: 5, minus: 2, binary: false)]
        replay(updated)
        expect(
            ws.conversationHeader.native == "demo-session" && ws.conversationHeader.changes?.plus == 5,
            "refresh the visible counts even when row order is unchanged")
        ws.select(a.id)
        expect(
            ws.conversationHeader.native == nil && ws.conversationHeader.changes == nil,
            "review metadata cannot bleed into another tab")

        let marker = "only-in-history-573"
        var mid = queued(a, first, 60)
        mid.phase = "run"
        mid.groupID = "group-1"
        replay(mid)
        let reference = ws.sessionReferenceRevision
        expect(ws.currentGroup == "group-1" && ws.matches(marker).isEmpty, "warm a negative search")
        mid.prompt = marker
        replay(mid)
        expect(ws.matches(marker).map(\.id) == [a.id], "stream can add a hit at the tail")
        mid.prompt = "no match"
        replay(mid)
        expect(
            ws.matches(marker).isEmpty && ws.sessionReferenceRevision == reference,
            "tail rewrite drops the hit without changing completed sources")
        initial.prompt = marker
        initial.groupID = "group-2"
        replay(initial)
        expect(ws.currentGroup == "group-1" && ws.matches(marker).count == 1, "earlier edit invalidates the prefix")
        mid.outputTokens += 1
        replay(mid)
        expect(ws.matches(marker).count == 1, "tail changes preserve earlier hits")
        initial.prompt = "changed"
        replay(initial)
        expect(ws.matches(marker).isEmpty, "remove an earlier hit at the same position")
        mid.started = 15
        mid.phase = "done"
        replay(mid)
        expect(ws.currentGroup == "group-2" && ws.runningCount == 2, "reorder group and retire a finished job")
        expect(ws.sessionReferenceRevision != reference, "freshly completed sources become available")
        mid.phase = "run"
        replay(mid)
        expect(ws.runningCount == 3 && ws.currentRunning?.id == mid.id, "older retry regains its ordered slot")
        checkReplayTransitions(ws, session: unsent, project: first)
        checkGroupRefresh(ws, session: unsent, project: first)
    }

    static func checkBranchLookup(_ folder: URL) throws {
        let fm = FileManager.default
        let root = folder.appendingPathComponent("project-check", isDirectory: true)
        let nested = root.appendingPathComponent("Sources/Sub", isDirectory: true)
        let metadata = root.appendingPathComponent("metadata", isDirectory: true)
        expect(Workspace.readProject(at: nested).missing, "missing project folder")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: metadata, withIntermediateDirectories: true)
        try "gitdir: metadata\n".write(to: root.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        let head = metadata.appendingPathComponent("HEAD")
        try "ref: refs/heads/feature/切换\n".write(to: head, atomically: true, encoding: .utf8)
        expect(Workspace.readProject(at: nested).branch == "feature/切换", "relative worktree from a nested path")
        try "0123456789abcdef\n".write(to: head, atomically: true, encoding: .utf8)
        expect(Workspace.readProject(at: nested).branch == "01234567", "detached branch label")
    }

    static func checkEngineFrames() {
        let input = Data("prefix\n\n你好🌿\nxxx\n\r\n{bad}\n\nunfinished".utf8).dropFirst(6)
        let expected = ["你好🌿", "xxx", "\r", "{bad}"].map { Data($0.utf8) }
        for i in input.startIndex...input.endIndex {
            for j in i...input.endIndex {
                var framer = EngineEventFramer()
                var output = [Data]()
                for segment in [input[..<i], input[i..<j], input[j...]] {
                    framer.consume(segment) { output.append($0) }
                }
                precondition(output == expected, "UTF-8 split at \(i), \(j)")
            }
        }
    }
    // Check the real Foundation matchers. A fast rejection must never erase
    // any hit, including a width, punctuation or composed-character variant.
    static func checkSearchProbe() {
        let variants = [
            "1月", "㋀", "１", "1", "①", "〇", "0", "fi", "ﬁ", "ß", "SS", "Ι", "i", "ı", "İ",
            "😀", "👍🏻", "👍", "👩‍💻", "中文Ａ", "Cafe\u{301}", "Café", "CAFE", "多行\n测试",
            "Ａb", "a\u{fe0f}b", "ab", "的", "漢字", "a-b_c", "Test_MIX", "LINY123", "aAaa",
            "一二三", "１２３", "123", "abab", "code.swift", "，", ",", "!", "！", "(", "（", ")", "）",
            ":", "：", ";", "；", "?", "？", "。", ".", "、", "_", "＿", "-", "－", "\t", "\n", "\r",
        ]
        for term in variants {
            let local = SearchProbe(term, mode: .localized)
            let round = SearchProbe(term, mode: .round)
            for other in variants {
                let word = "·" + other + "·"
                for text in [other, word, "abAB中文" + other + "aab", "ABC😀" + other + "多行\r\n消息"] {
                    if text.localizedCaseInsensitiveContains(term) {
                        expect(local.mayMatch(text), "missed local \(term.debugDescription) in \(text.debugDescription)")
                    }
                    if text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                        expect(round.mayMatch(text), "missed round \(term.debugDescription) in \(text.debugDescription)")
                    }
                }
            }
        }
        // NSTextField.stringValue and Cocoa-backed history must take the same
        // fast path as native Swift fixtures, including mixed Chinese and ASCII.
        let term = NSString(string: "查找长会话_TestWord") as String
        let bridged = SearchProbe(term, mode: .round)
        expect(!bridged.mayMatch(NSString(string: "一段没有这个词的文字。") as String), "field query filter")
        expect(bridged.mayMatch(NSString(string: "查找长会话_TESTword。") as String), "field case folding")
        expect(bridged.mayMatch(NSString(string: "查找长会话_TestWörd。") as String), "field diacritic fallback")
        // Exercise punctuation and non-simple scalars on both sides of every
        // vector boundary. Any Foundation hit must survive the negative filter.
        for (needle, folded) in [("cafe", "café"), ("a", "Ａ"), ("1", "①"), ("1月", "㋀"),
                                 ("0", "〇"), ("Fi", "ﬁ"), ("Ė", "E"), ("S", "ſ"), ("K", "K"),
                                 ("中文a", "中文A"), ("甲。", "甲。"), ("👨", "👨‍👧")] {
            let finder = SearchProbe(needle, mode: .round)
            let local = SearchProbe(needle, mode: .localized)
            for i in 0..<32 {
                let source = String(repeating: "x", count: i) + folded + String(repeating: "z", count: 39 - i)
                if source.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                    expect(finder.mayMatch(source), "folded round at \(i)")
                }
                if source.localizedCaseInsensitiveContains(needle) {
                    expect(local.mayMatch(source), "folded local at \(i)")
                }
            }
        }
        for offset in 0...47 {
            for term in ["长会话", "example test", "mixed中文End", "🤖", "a", "01#", "中文，内容！"] {
                let text = String(repeating: "z", count: offset) + term.uppercased() + String(repeating: "x", count: 47 - offset)
                expect(SearchProbe(term, mode: .round).mayMatch(text), "cross-lane hit at \(offset)")
                expect(SearchProbe(term, mode: .localized).mayMatch(text), "localized cross-lane hit at \(offset)")
            }
        }
    }

    static func main() throws {
        checkSearchProbe()
        if CommandLine.arguments.contains("--check-engine-delivery") {
            try engineDeliveryProbe()
            return
        }
        checkEngineFrames()
        let fm = FileManager.default
        if CommandLine.arguments.contains("--check-lock") {
            _ = try LibraryLease(directory: Identity.root)
            Darwin.exit(5)
        }
        let scratch = fm.temporaryDirectory.appendingPathComponent(
            "MiniCode-client-\(UUID().uuidString)", isDirectory: true)
        let project = scratch.appendingPathComponent("示例项目", isDirectory: true)
        let second = scratch.appendingPathComponent("B", isDirectory: true)
        let root = scratch.appendingPathComponent("store", isDirectory: true)
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        try fm.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        setenv("MINICODE_HOME", root.path, 1)
        try checkBranchLookup(scratch)
        try checkEngineDelivery(in: scratch)
        _ = NSApplication.shared
        expect(Identity.root.path == root.path, "temporary location")
        let ws = Workspace()
        ws.library.notifications = false
        checkWorkspaceNavigation(ws)
        // Do not boot the connection. Exercise submission against a disconnected pipe.
        ws.ready = true
        expect(ws.library.projects.isEmpty && ws.history.isEmpty, "no sample conversations")
        expect(ws.options.auto && ws.options.mode == .agent, "development with automatic merge")
        expect(ws.options.model.isEmpty && ws.options.effort.isEmpty, "new users follow official CLI defaults")

        let probe = Process()
        probe.executableURL = Bundle.main.executableURL
        probe.arguments = ["--check-lock"]
        try probe.run()
        probe.waitUntilExit()
        expect(probe.terminationStatus == 0, "concurrent instance refuses to write the library")

        var step = Step(id: "tool", kind: "tool", body: "echo hello", name: "Bash", state: "ok", detail: "test")
        let job = Identity.new()
        expect(step.fullOutputURL(job: job) == nil, "short output requires no extra file")
        step.outputID = Identity.new()
        expect(step.fullOutputURL(job: job)?.lastPathComponent == step.outputID! + ".txt", "resolve long output")
        expect(step.fullOutputURL(job: "../other") == nil, "reject invalid run path")
        step.outputID = "../../etc/hosts"
        expect(step.fullOutputURL(job: job) == nil, "reject invalid output path")
        let baseline = ModelCatalog(nil)
        expect(
            baseline.shortcuts.map(\.title) == ["Opus 5.6", "Fable 5.2", "Sonnet 5.6", "Haiku 5.5"], "offline presets")
        let primary = baseline.shortcuts
        let updated = ModelChoice(
            id: "claude-opus-5-7", alias: "opus", title: "Opus 5.7", efforts: ["low", "medium", "high"])
        let old = ModelChoice(
            id: "claude-haiku-4-5-20251001", alias: "claude-haiku-4-5-20251001", title: "Haiku 4.5", efforts: [])
        let extra = ModelChoice(
            id: "claude-example-6", alias: "example", title: "Example 6", efforts: ["medium", "high"])
        var automatic = updated
        automatic.alias = "default"
        let rows = [automatic, old, primary[3], primary[2], updated, primary[1], extra, extra]
        let status = DeviceStatus(online: true, version: "2.1", auth: true, message: "ok", plan: "Max", models: rows)
        ws.receive(Event(kind: "device", device: status))
        expect(ws.catalog.all.count == 6, "resolved IDs de-duplicated")
        expect(
            ws.catalog.shortcuts[0].id == updated.id && ws.catalog.shortcuts[1].id == primary[1].id,
            "live aliases, stable order")
        expect(ws.catalog.others.map(\.id) == [old.id, extra.id], "extra choices preserved")
        expect(ws.catalog.levels(for: old.id) == [""], "no unsupported effort")
        expect(ws.catalog.defaultTitle.contains("5.7"), "remote default respected")
        expect(
            ws.catalog.extras(custom: " new_model ", selected: "new_model") == ["new_model"],
            "custom models de-duplicated")
        expect(ws.catalog.title(primary[0].id) == "Opus 5.6", "preserves pinned old version")
        ws.receive(Event(kind: "device", device: DeviceStatus()))
        expect(ws.catalog.all.count == 6, "keep cached entries offline")
        ws.receive(Event(kind: "device", device: status))

        // Mixed attachments land in the original order even when completion order differs.
        let big = scratch.appendingPathComponent("大的.txt")
        let small = scratch.appendingPathComponent("小的.txt")
        try Data(repeating: 65, count: 1_450_000).write(to: big)
        try Data("b".utf8).write(to: small)
        ws.attach([big, small, big])
        expect(ws.processing == 3, "import placeholders block incomplete sends")
        let deleted = ws.draft.attachments[2].id
        ws.removeAttachment(deleted)
        ws.draft.text = "初始草稿"
        ws.openProject(project)
        let sid = ws.library.selected!
        expect(ws.processing == 2 && ws.library.startDraft.isBlank, "draft in transit follows chosen project")
        ws.openProject(second)
        expect(ws.processing == 0 && ws.draft.isBlank, "unrelated conversation is usable")
        let deadline = Date().addingTimeInterval(5)
        while ws.library.sessions.first(where: { $0.id == sid })!.draft.attachments.contains(where: {
            $0.kind == "importing"
        }) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.015))
        }
        expect(ws.draft.isBlank && ws.processing == 0, "background import cannot steal current draft")
        ws.select(sid)
        expect(ws.draft.attachments.map(\.name) == ["大的.txt", "小的.txt"], "file order and cancellation")
        expect(ws.draft.text == "初始草稿", "draft text survives selection")
        expect(ws.listedConversations.isEmpty && ws.matches("示例项目").isEmpty, "unsent text and files are private to drafts")
        expect(ws.openTabs.contains { $0.id == sid }, "can return to a draft from its tab")
        ws.options.model = primary[1].id
        ws.options.effort = "medium"
        ws.options.auto = false
        ws.send()
        let first = ws.outbox[0]
        expect(ws.listedConversations.map(\.id) == [sid], "first send appears before acknowledgement")
        expect(first.model == "claude-fable-5-2" && first.effort == "medium" && !first.auto, "outbound Fable settings")
        expect(ws.draft.isBlank, "submitted draft cleared only after save")
        let recovered = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        expect(recovered.pending == [first] && recovered.cachedModels == rows, "durable queue and catalog")
        ws.fill("下一个问题")
        expect(ws.matches("下一个问题").isEmpty, "a draft stays out of search even in a listed conversation")
        ws.receive(Event(kind: "problem", jid: first.id, message: "无法打开目录"))
        expect(ws.listedConversations.map(\.id) == [sid], "failed submission stays reachable")
        expect(ws.draft.text == "下一个问题" && ws.outbox[0].rejection != nil, "failed request kept separate")
        ws.retry(ws.outbox[0])
        expect(
            ws.outbox.count == 1 && ws.outbox[0].id == first.id && ws.outbox[0].rejection == nil,
            "retry original identity")
        let t1 = turn(first, phase: "done", time: 11, file: "one.swift")
        ws.inspectorVisible = true
        ws.receive(Event(kind: "turn", turn: t1))
        expect(ws.listedConversations.map(\.id) == [sid], "turn replaces pending without losing the session")
        expect(ws.outbox.isEmpty && ws.history.count == 1, "acknowledged request leaves outbox")
        expect(ws.inspectID == first.id && ws.inspectPath == "one.swift", "empty inspector tracks first change")
        ws.receive(Event(kind: "diff", jid: first.id, path: "one.swift", text: "one"))
        expect(ws.matches("ONE.SWIFT").map(\.id) == [sid], "search changed file paths without reading file contents")
        ws.send()
        let secondJob = ws.outbox[0]
        expect(ws.matches("下一个问题").map(\.id) == [sid], "an accepted outgoing question is already searchable")
        let t2 = turn(secondJob, phase: "done", time: 33, file: "two.swift")
        ws.receive(Event(kind: "turn", turn: t2))
        var multi = t2
        multi.blocks = [
            Step(id: "p1", kind: "text", body: "回归第一段", name: "", state: "done", detail: ""),
            Step(id: "tool", kind: "tool", body: "隐藏步骤样本", name: "", state: "ok", detail: ""),
            Step(id: "p2", kind: "text", body: "回归第二段", name: "", state: "done", detail: "")
        ]
        ws.receive(Event(kind: "turn", turn: multi))
        expect(ws.matches("回归第二段").map(\.id) == [sid], "find text after a tool call")
        expect(ws.matches("第一段\n\n回归第二段").map(\.id) == [sid], "multiline search follows public answer separators")
        expect(ws.matches("隐藏步骤样本").isEmpty, "hidden tool output remains out of global search")
        ws.receive(Event(kind: "turn", turn: t2))
        expect(ws.matches("回归第二段").isEmpty, "a rewritten answer invalidates the last query")
        ws.receive(Event(kind: "diff", jid: secondJob.id, path: "two.swift", text: "two"))
        expect(
            ws.inspectID == first.id && ws.diffText == "one", "preserve old diff across completion and stale responses"
        )
        ws.fetchDiff(t2.id, "two.swift")
        ws.receive(Event(kind: "diff", jid: t2.id, path: "two.swift", text: "two"))
        expect(ws.inspected?.id == t2.id && ws.diffText == "two", "explicit selection switches diff")
        var requeued = t1
        requeued.phase = "queued"
        var active = t2
        active.phase = "receive"
        active.canStop = true
        ws.receive(Event(kind: "turn", turn: requeued))
        ws.receive(Event(kind: "turn", turn: active))
        expect(
            ws.currentRunning?.id == t2.id && ws.currentRunning?.canCancel == true,
            "running item ahead of recovered turn")
        expect(ws.runningCount == 2 && ws.active.map(\.id) == [t1.id, t2.id], "index includes queued and running jobs")
        ws.receive(Event(kind: "turn", turn: active))
        expect(ws.runningCount == 2, "stream updates cannot double-count jobs")
        active.phase = "merge"
        active.canStop = false
        expect(!active.canCancel, "atomic merge cannot report false cancellation")
        ws.receive(Event(kind: "turn", turn: t1))
        ws.receive(Event(kind: "turn", turn: t2))
        ws.newConversation()
        expect(ws.runningCount == 0 && ws.active.isEmpty, "completed jobs retire from activity index")
        let blank = ws.library.selected
        let tabIDs = ws.openTabs.map(\.id)
        let previousOrder = ws.library.sessions
        ws.library.sessions.reverse()
        expect(ws.current?.id == blank && ws.openTabs.map(\.id) == tabIDs, "tab and selection survive session reorder")
        ws.setText("position test", for: blank)
        expect(ws.current?.draft.text == "position test" && ws.conversation(sid)?.draft.text != "position test", "writes validate old indices")
        ws.library.sessions = previousOrder
        let grouped = ws.conversationsByProject
        expect(grouped[ws.current!.pid]?.map(\.id) == [sid], "grouped sidebar excludes blank draft")
        let prior = ws.library.defaults
        ws.library.defaults.mode = .ask
        ws.library.defaults.auto = false
        ws.library.defaults.model = old.id
        ws.adoptDefaults(prior, ws.library.defaults)
        expect(ws.options == ws.library.defaults && ws.activeEffort == "", "adopt new defaults on empty conversation")
        ws.newConversation()
        expect(ws.library.selected == blank, "matching blank can be reused")
        ws.togglePin(blank!)
        ws.rename(blank!, "未发送样本")
        expect(ws.listedConversations.map(\.id) == [sid] && ws.matches("未发送样本").isEmpty, "pin and title are not history")
        ws.moveSelection(1)
        expect(ws.library.selected == sid, "next from hidden tab starts at first visible conversation")
        ws.newConversation()
        expect(ws.library.selected != blank, "do not reuse pinned conversation")
        ws.draft.text = "只读请求"
        ws.send()
        let ask = ws.outbox.first!
        expect(
            ask.mode == .ask && ask.effort == "" && ask.model == old.id,
            "unsupported effort omitted, no other model substituted")
        ws.receive(Event(kind: "problem", jid: ask.id, message: "输入错误"))
        ws.fill("后续草稿")
        ws.editRejected(ws.outbox[0])
        expect(ws.listedConversations.map(\.id) == [sid], "editing the only rejection returns it to drafts")
        expect(ws.draft.text == "只读请求" && ws.options.mode == .ask, "edit recovers exact failed message")
        ws.select(ask.sid)
        expect(ws.draft.text == "后续草稿", "edit cannot clobber new draft")
        ws.select(sid)
        expect(ws.options.model == primary[1].id && !ws.options.auto, "previous settings not rewritten")
        ws.archive(sid)
        expect(ws.matches("初始草稿").first?.id == sid, "archived messages remain searchable")
        expect(
            ws.library.selected != sid && !ws.ordered.contains { $0.id == sid }, "archive leaves a usable selection")
        ws.select(sid)
        expect(ws.current?.archived == false, "restore history")
        ws.draft.text = "存储故障时要保留"
        let copy = scratch.appendingPathComponent("backup")
        try fm.moveItem(at: Identity.libraryURL, to: copy)
        try fm.createDirectory(at: Identity.libraryURL, withIntermediateDirectories: true)
        ws.send()
        expect(ws.draft.text == "存储故障时要保留" && ws.outbox.isEmpty, "failed durable write keeps message")
        let before = ws.library
        let savedJournal = SessionJournal(summary: "本轮摘要", sources: [t1.id])
        ws.receive(Event(kind: "journal", sid: sid, journal: savedJournal))
        ws.deleteConversation(sid)
        expect(ws.journals[sid] == savedJournal, "failed deletion keeps the summary")
        expect(ws.library == before && ws.history.count == 2, "failed deletion preserves the conversation and selection")
        try fm.removeItem(at: Identity.libraryURL)
        try fm.moveItem(at: copy, to: Identity.libraryURL)
        let imported = Conversation(pid: ws.current!.pid, imported: HistoryOrigin(
            source: "codex", native: "fixture", count: 2, partial: false, hasAssistant: true))
        ws.library.sessions.append(imported)
        expect(ws.listedConversations.first?.id == imported.id, "imported history needs no local turn or title")
        ws.select(imported.id)
        ws.select(sid)
        ws.library.schedules = [Routine(sid: sid, name: "样本计划", prompt: "样本", schedule: .interval(minutes: 5))]
        ws.send()
        let pending = ws.outbox[0]
        ws.localOps[t1.id] = "undo"
        ws.inspect(t1)
        ws.receive(Event(kind: "turn", turn: active))
        expect(ws.runningCount == 1, "job registered before deletion")
        ws.deleteConversation(sid)
        expect(ws.runningCount == 0, "deletion retires active jobs")
        expect(ws.journals[sid] == nil, "successful deletion drops the summary")
        expect(ws.current?.id == imported.id && ws.turns[sid] == nil, "deleting selected tab moves to a remaining tab")
        expect(ws.inspectID == nil && !ws.inspectorVisible && ws.localOps[t1.id] == nil, "clear deleted turn details")
        expect(ws.matches("初始草稿").isEmpty && ws.active.isEmpty, "deleted history absent from search and active jobs")
        let disk = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        expect(disk.deletedSessions == [sid] && !disk.sessions.contains { $0.id == sid }, "durable deletion before engine ack")
        expect(!disk.pending.contains { $0.id == pending.id } && disk.schedules?.first?.enabled == false,
               "deleted sessions never resubmit queued or scheduled messages")
        expect(disk.tabOrder?.contains(sid) != true && disk.closedTabs?.contains(sid) != true, "no stale tab restoration")
        ws.library = disk
        ws.receive(Event(kind: "turn", turn: t1))
        expect(ws.turns[sid] == nil && !ws.library.sessions.contains { $0.id == sid }, "replay cannot resurrect a deletion")
        ws.receive(Event(kind: "sessionDeleted", ticket: imported.id))
        expect(ws.library.deletedSessions == [sid], "unrelated acknowledgement ignored")
        ws.receive(Event(kind: "sessionDeleted", ticket: sid))
        expect(ws.library.deletedSessions == nil, "finished cleanup retires the deletion")
        ws.receive(Event(kind: "journal", sid: sid, journal: savedJournal))
        expect(ws.journals[sid] == nil, "late summary after deletion receipt stays deleted")
        ws.archive(imported.id)
        ws.deleteConversation(imported.id)
        expect(ws.library.sessions.allSatisfy { $0.id != imported.id } && ws.listedConversations.isEmpty,
               "archived import deleted without showing unsent drafts")
        try checkAttachmentResend(ws, project: project, scratch: scratch)
        ws.close()
        print("Client tests passed (\(checks) checks)")
    }
}

private extension ClientTests {
    // Run the real reader, decoder and main-queue callbacks with a synthetic helper.
    // Copy the test executable so the helper never touches an installed bundle.
    static func checkEngineDelivery(in scratch: URL) throws {
        let fm = FileManager.default
        let folder = scratch.appendingPathComponent("engine-probe", isDirectory: true)
        let helper = folder.appendingPathComponent("Contents/Helpers/MiniEngine")
        try fm.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexec /bin/cat events.jsonl\n".write(to: helper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let executable = folder.appendingPathComponent("ClientProbe")
        try fm.copyItem(at: Bundle.main.executableURL!, to: executable)
        let probe = Process()
        probe.executableURL = executable
        probe.arguments = ["--check-engine-delivery"]
        probe.environment = ["MINICODE_HOME": folder.path]
        try probe.run()
        probe.waitUntilExit()
        expect(probe.terminationStatus == 0, "engine delivery probe")
    }

    static func engineDeliveryProbe() throws {
        let root = Identity.root
        expect(Bundle.main.bundleURL.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path,
               "use only the synthetic helper")
        let request = Submission(
            sid: Identity.new(), project: root.path, prompt: "中文🌿\n续行", mode: .ask,
            model: "", effort: "", auto: false, attachments: [])
        struct Snapshot: Encodable {
            let kind = "turn"
            let turn: Turn
        }
        let running = turn(request, phase: "run", time: 1)
        var done = turn(request, phase: "done", time: 1)
        done.blocks = [Step(id: "0", kind: "text", body: String(repeating: "引号\"与换行\n🍋", count: 4096),
                            name: "", state: "ok", detail: "")]
        let tickets = (0..<257).map { "第\($0)条🌿" }
        let encoder = JSONEncoder()
        var frames = [try encoder.encode(Snapshot(turn: running))]
        frames += tickets.map { Data(#"{"kind":"sessionDeleted","ticket":"\#($0)"}"#.utf8) }
        frames.append(try encoder.encode(Snapshot(turn: done)))
        var stream = Data()
        for frame in frames {
            stream.append(frame)
            stream.append(10)
        }
        // EOF in the middle of a UTF-8 scalar must not invent an event or leak across sessions.
        stream.append(Data(#"{"kind":"problem","message":"断线🍋"#.utf8).dropLast(2))
        for width in [1, 31, 65536, stream.count] {
            var framer = EngineEventFramer()
            var lines = [Data]()
            for start in stride(from: 0, to: stream.count, by: width) {
                framer.consume(stream[start..<min(start + width, stream.count)]) { lines.append($0) }
            }
            expect(lines == frames, "exact JSONL bytes and order at read width \(width)")
        }

        let connection = EngineConnection()
        var seen = [String]()
        var exits = 0
        connection.onEvent = { event in
            expect(Thread.isMainThread, "events on main thread")
            if event.kind == "turn", let row = event.turn {
                expect(row == (row.done ? done : running), "complete turn snapshot")
                seen.append(row.phase)
            } else {
                seen.append(event.kind == "sessionDeleted" ? (event.ticket ?? "") : event.kind)
            }
        }
        connection.onExit = { _ in
            expect(Thread.isMainThread, "exit on main thread")
            seen.append("exit")
            exits += 1
        }
        func deliver(_ data: Data) throws {
            let previous = exits
            try data.write(to: root.appendingPathComponent("events.jsonl"))
            try connection.open()
            let deadline = Date().addingTimeInterval(10)
            while exits == previous && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            expect(exits == previous + 1, "one exit after the final complete frame")
        }
        try deliver(stream)
        let first = ["run"] + tickets + ["done", "exit"]
        expect(seen == first, "drain all events exactly once before EOF")
        try deliver(Data("{\"kind\":\"ready\"}\n{bad}\n{\"kind\":\"sessionDeleted\",\"ticket\":\"重连\"}\n".utf8))
        expect(seen == first + ["ready", "problem", "重连", "exit"],
               "clean reconnect, malformed complete line reported once, next event preserved")
    }
}

extension ClientTests {
    private static func checkAttachmentResend(_ ws: Workspace, project: URL, scratch: URL) throws {
        func png(_ red: UInt8, _ blue: UInt8) -> Data {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let channels = bitmap.bitmapData!
            channels[0] = red
            channels[1] = 0
            channels[2] = blue
            channels[3] = 255
            return bitmap.representation(using: .png, properties: [:])!
        }
        ws.openProject(project)
        ws.newConversation(force: true)
        let red = png(255, 0), blue = png(0, 255)
        let image = project.appendingPathComponent("蓝图.png")
        let reference = project.appendingPathComponent("项目说明.md")
        let external = scratch.appendingPathComponent("外部说明.md")
        try blue.write(to: image)
        try Data("引用".utf8).write(to: reference)
        try Data("附件正文".utf8).write(to: external)

        // Removing one pending copy must not cancel its identical Finder counterpart.
        ws.pasteImages([red, blue])
        ws.attach([reference, image, external])
        let slots = ws.draft.attachments
        expect(slots.map(\.kind) == ["importing", "importing", "reference", "importing", "importing"],
               "reserve slots in the same order as the mixed drop")
        ws.removeAttachment(slots[1].id)
        ws.send()
        expect(ws.outbox.isEmpty && ws.processing == 3, "no partial submission while images are importing")
        let deadline = Date().addingTimeInterval(5)
        while ws.processing != 0 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let files = ws.draft.attachments
        expect(files.map(\.id) == [slots[0].id, slots[2].id, slots[3].id, slots[4].id], "cancel exactly one slot")
        expect(files.map(\.kind) == ["image", "reference", "image", "file"], "keep image URLs distinct from references")
        let bytes = try files.map { try Data(contentsOf: $0.url) }
        expect(red != blue && bytes == [red, Data("引用".utf8), blue, Data("附件正文".utf8)], "payload identity")

        ws.send()
        expect(ws.outbox.count == 1 && ws.outbox[0].attachments == files, "attachment-only submission")
        let first = ws.outbox[0]
        ws.receive(Event(kind: "problem", jid: first.id, message: "模拟退回"))
        ws.retry(ws.outbox[0])
        expect(ws.outbox == [first], "transport retry preserves attachment identities and job id")
        let accepted = turn(first, phase: "done", time: 77)
        ws.receive(Event(kind: "turn", turn: accepted))
        ws.reuse(accepted)
        ws.removeAttachment(files[0].id)
        ws.send()
        let disk = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        let sent = disk.pending.filter { $0.sid == first.sid }
        expect(sent == ws.outbox && sent.count == 1 && sent[0].id != first.id, "manual resend is a new durable job")
        expect(sent[0].attachments == Array(files.dropFirst()) && ws.history.first?.attachments == files,
               "edited resend uploads the remaining files without changing history")
    }
}

extension ClientTests {
    // Reuse the navigation fixture's empty session and cleanup. No engine or windows.
    static func checkReplayTransitions(_ ws: Workspace, session: Conversation, project: Project) {
        let sid = session.id
        let activeBefore = ws.runningCount
        func make(_ time: Double, _ phase: String = "done") -> Turn {
            let request = Submission(
                sid: sid, project: project.path, prompt: "回放", mode: .ask,
                model: "", effort: "", auto: false, attachments: [])
            return turn(request, phase: phase, time: time)
        }
        func emit(_ row: Turn) { ws.receive(Event(kind: "turn", turn: row)) }
        var first = make(10), last = make(30, "run")
        let middle = make(20), tied = make(20)
        emit(first)
        var changes = 0
        let observer = ws.objectWillChange.sink { _ in changes += 1 }
        defer { observer.cancel() }
        emit(first)
        expect(changes == 0, "identical replay does not publish")
        emit(last)
        emit(middle)
        emit(tied)
        let stableRevision = ws.turnRevision(middle)
        expect(ws.turns[sid] == [first, middle, tied, last], "late inserts follow existing ties")
        first.started = 40
        emit(first)
        first.started = 20
        emit(first)
        last.started = 10
        emit(last)
        last.started = 20
        emit(last)
        expect(changes == 7, "one publication per accepted replay frame after subscription")
        expect(ws.turns[sid] == [last, middle, tied, first], "moving both directions preserves stable tie order")
        expect(ws.turnRevision(middle) == stableRevision && ws.indexedTurn(first.id, in: sid) == first,
               "moving neighbors only updates their slots")
        expect(ws.runningCount == activeBefore + 1 && ws.runningTurn(in: sid) == last,
               "finished replay leaves the running job intact")

        // Members released from an earlier round never occupy the conversation.
        var card = try! JSONDecoder().decode(Step.self, from: Data(
            #"{"id":"m1","kind":"subagent","body":"改动","name":"","state":"ok","detail":"完成","provider":"agy"}"#.utf8))
        var round = last
        round.phase = "run"
        round.canStop = true
        round.teamwork = "members"
        round.blocks = [card]
        expect(!round.canWrap, "nothing is left to wait for")
        card.id = "m2"
        card.state = "busy"
        round.blocks.append(card)
        expect(round.canWrap && !round.isDetached, "finished and running members can be separated")
        emit(round)
        expect(ws.isQueueing(in: sid), "an ordinary round holds the queue")
        round.lateFrom = first.id
        emit(round)
        expect(round.isDetached && !round.canWrap && !ws.isQueueing(in: sid) && ws.runningTurn(in: sid) == round,
               "a detached round stays visible without queueing new messages")
        var message = first
        message.phase = "run"
        emit(message)
        expect(ws.runningTurn(in: sid) == message && ws.isQueueing(in: sid), "the new message is the current task")
        emit(first)
        emit(last)

        // A queued follow-up turns a streaming reply into a prefix edit.
        // Alternate same-size rewrites, skipped frames and two separate writers.
        let marker = "only-in-queued-prefix"
        var active = last, peer = middle, queue = first
        queue.phase = "queued"
        emit(queue)
        expect(ws.matches(marker).isEmpty, "warm a miss for a queued conversation")
        active.prompt = marker
        emit(active)
        active.outputTokens += 1
        emit(active)
        expect(ws.matches(marker).map(\.id) == [sid], "several frames before the same query")
        active.prompt = String(repeating: "x", count: marker.utf8.count)
        emit(active)
        expect(ws.matches(marker).isEmpty, "remove the sole hit on an equal-length rewrite")
        active.prompt = marker
        emit(active)
        expect(ws.matches(marker).count == 1, "recover the prefix hit")
        peer.prompt = marker
        emit(peer)
        emit(last)
        expect(ws.matches(marker).count == 1, "a second writer invalidates the one-slot shortcut")
        emit(middle)
        expect(ws.matches(marker).isEmpty, "remove the other writer's hit")
        queue.prompt = marker
        emit(queue)
        expect(ws.matches(marker).count == 1, "the tail can independently become a hit")
        emit(active)
        emit(first)
        expect(ws.matches(marker).count == 1, "a changed prefix survives a disappearing tail match")
        emit(last)
        expect(ws.matches(marker).isEmpty, "restore every original turn")

        ws.library.sessions.reverse()
        ws.ready = true
        defer { ws.ready = false }
        var writes = [Conversation]()
        let libraryObserver = ws.$library.dropFirst().sink { value in
            if let row = value.sessions.first(where: { $0.id == sid }) { writes.append(row) }
        }
        defer { libraryObserver.cancel() }
        last.phase = "done"
        last.ended = 80
        emit(last)
        emit(last)
        expect(writes.count == 1 && writes.first?.updated == 80 && writes.first?.unread == true,
               "publish completion and unread together once after a library reorder")
        expect(ws.runningCount == activeBefore && ws.runningTurn(in: sid) == nil, "remove only the finished job")
    }
}

extension ClientTests {
    static func checkGroupRefresh(_ ws: Workspace, session: Conversation, project: Project) {
        let sid = session.id
        let group = GroupSelection(groupID: "old-team", pid: project.id)
        func make(_ time: Double, _ key: String?) -> Turn {
            let request = Submission(
                sid: sid, project: project.path, prompt: "成员回放", mode: .ask,
                model: "", effort: "", auto: false, attachments: [])
            var row = turn(request, phase: "done", time: time)
            row.groupID = key
            return row
        }
        func emit(_ row: Turn) { ws.receive(Event(kind: "turn", turn: row)) }
        func member() -> Turn? { ws.groupMembers(group).first(where: { $0.sid == sid })?.turn }
        let older = make(100, group.groupID)
        var latest = make(110, group.groupID)
        emit(older)
        emit(latest)
        for i in 0..<64 { emit(make(Double(i + 120), nil)) }
        expect(member() == latest, "find the latest attempt behind ordinary follow-ups")
        expect(ws.teamAttempts(group) == [older, latest], "usage omits unrelated follow-ups")
        latest.prompt = "同位置更新"
        emit(latest)
        expect(member() == latest, "read the current turn, not a cached copy")
        var late = make(109, group.groupID)
        emit(late)
        expect(member() == latest, "late arrival cannot supersede a newer attempt")
        latest.started = 108
        emit(latest)
        expect(member() == late, "timestamp changes can expose another attempt")
        expect(ws.teamAttempts(group) == [older, latest, late], "reorder attempts by the updated time")
        late.groupID = "different-team"
        emit(late)
        expect(member() == latest, "reassigning one turn refreshes both groups")
        var queued = make(210, group.groupID)
        queued.phase = "queued"
        emit(queued)
        expect(member() == queued, "ordered append refreshes an already indexed group")
        expect(ws.teamAttempts(group) == [older, latest, queued], "append after moving a job to a different group")
        var parent = make(220, nil)
        parent.blocks = [Step(id: queued.id, kind: "steer", body: "补充", name: "", state: "sent", detail: "")]
        emit(parent)
        emit(queued)
        expect(member() == latest, "a promoted and replayed queue entry no longer owns the group")
        expect(ws.teamAttempts(group) == [older, latest], "the removed queue entry is not an extra attempt")
    }
}

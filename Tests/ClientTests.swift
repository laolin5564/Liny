import AppKit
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

    static func main() throws {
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
        _ = NSApplication.shared
        expect(Identity.root.path == root.path, "temporary location")
        let ws = Workspace()
        ws.library.notifications = false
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
        ws.send()
        let secondJob = ws.outbox[0]
        let t2 = turn(secondJob, phase: "done", time: 33, file: "two.swift")
        ws.receive(Event(kind: "turn", turn: t2))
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
        active.phase = "merge"
        active.canStop = false
        expect(!active.canCancel, "atomic merge cannot report false cancellation")
        ws.receive(Event(kind: "turn", turn: t1))
        ws.receive(Event(kind: "turn", turn: t2))
        ws.newConversation()
        let blank = ws.library.selected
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
        ws.deleteConversation(sid)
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
        ws.deleteConversation(sid)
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
        ws.archive(imported.id)
        ws.deleteConversation(imported.id)
        expect(ws.library.sessions.allSatisfy { $0.id != imported.id } && ws.listedConversations.isEmpty,
               "archived import deleted without showing unsent drafts")
        ws.close()
        print("Client tests passed (\(checks) checks)")
    }
}

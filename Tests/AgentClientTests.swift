import AppKit
import CryptoKit
import Darwin
import Foundation

// A disconnected Workspace, a disposable library and JSON events exercise the
// actual client code. No boot(), engine process, relay or notification request.
@main
@MainActor
enum AgentClientTests {
    typealias Row = [String: Any]
    static let fm = FileManager.default
    static var checks = 0

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ text: String, _ line: Int = #line) { description = "AgentClientTests line \(line) \(text)" }
    }

    static func check(_ value: Bool, _ message: String, _ line: Int = #line) throws {
        guard value else { throw Failure(message, line) }
        checks += 1
    }

    static func need<T>(_ value: T?, _ line: Int = #line) throws -> T {
        guard let value else { throw Failure("missing fixture value", line) }
        return value
    }

    static func rejects(_ label: String, _ block: () throws -> Void) throws {
        do { try block() } catch {
            checks += 1
            return
        }
        throw Failure("unexpected success for " + label)
    }

    static func json(_ obj: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func disk() throws -> Library {
        try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
    }

    static func deliver(_ ws: Workspace, _ payload: Row) throws {
        ws.receive(try JSONDecoder().decode(Event.self, from: json(payload)))
    }

    static func acknowledge(
        _ ws: Workspace, _ submission: Submission, phase: String = "done", changes: Bool = false,
        applied: Bool = false, approval: Row? = nil
    ) throws {
        var value = try need(JSONSerialization.jsonObject(with: JSONEncoder().encode(submission)) as? Row)
        let files: [Row] =
            changes
            ? [
                ["path": "资料 A.swift", "kind": "modified", "plus": 2, "minus": 1, "binary": false]
            ] : []
        let blocks: [Row] = [
            [
                "id": "tool", "kind": "tool", "name": "Read", "body": "资料 A.swift",
                "state": phase == "run" ? "busy" : "ok", "detail": "local-only-output",
            ],
            ["id": "msg", "kind": "text", "name": "", "body": "检查完成 📘", "state": "ok", "detail": ""],
        ]
        let fields: Row = [
            "started": 33, "accepted": 34, "ended": phase == "done" ? 43 : 0, "phase": phase, "error": "",
            "blocks": blocks, "liveModel": submission.model, "native": "local-only-native",
            "files": files, "conflicts": [], "written": applied ? ["资料 A.swift"] : [],
            "merge": applied ? "applied" : (changes ? "preview" : "none"), "mergeError": "", "branch": "",
            "fileCount": 1, "byteCount": 8, "inputTokens": 4, "outputTokens": 3, "cachedTokens": 2,
            "writeTokens": 0, "duration": 1000, "steps": 1, "canStop": phase == "run",
        ]
        value.merge(fields) { _, new in new }
        value["codexApproval"] = approval
        try deliver(ws, ["kind": "turn", "turn": value])
    }

    // Construct actual 1.0 JSON without using the new encoder or any optional
    // agent fields. This catches breaking changes to the persisted schema.
    static func legacy(project: URL) throws -> String {
        let sid = Identity.new()
        let pid = Identity.new()
        let options: Row = ["mode": "edit", "model": "sonnet", "effort": "medium", "auto": false]
        let pending: Row = [
            "op": "send", "jid": Identity.new(), "sid": sid, "project": project.path,
            "prompt": "老任务", "mode": "ask", "model": "claude-opus-5-6", "effort": "high",
            "auto": true, "attachments": [],
        ]
        let text: Row = [
            "id": Identity.new(), "kind": "file", "name": "说明.txt",
            "path": project.appendingPathComponent("说明.txt").path,
        ]
        let importing: Row = ["id": Identity.new(), "kind": "importing", "name": "未完成", "path": ""]
        let session: Row = [
            "id": sid, "pid": pid, "label": "历史会话", "updated": 32, "pinned": false,
            "archived": false, "unread": false, "options": options,
            "draft": ["text": "旧版草稿", "attachments": [importing, text]],
        ]
        let record: Row = [
            "projects": [["id": pid, "path": project.path, "folded": false, "hidden": false]],
            "sessions": [session], "selected": sid, "pending": [pending],
            "defaults": ["mode": "agent", "model": "opus", "effort": "high", "auto": true],
            "startDraft": ["text": "首页草稿", "attachments": [importing]], "appearance": "system",
            "notifications": false, "customModel": "", "compact": false, "showTools": true, "showUsage": false,
        ]
        try json(record).write(to: Identity.libraryURL)
        return sid
    }

    static func migration(_ ws: Workspace, _ sid: String) throws {
        try check(ws.library.selected == sid && ws.current?.title == "历史会话", "legacy selection")
        try check(ws.options.agent == "claude" && ws.options.model == "claude-sonnet-5-6", "legacy conversation")
        try check(
            ws.library.defaults.agent == "claude" && ws.library.defaults.model == "claude-opus-5-6",
            "legacy defaults")
        try check(ws.draft.text == "旧版草稿" && ws.draft.attachments.map(\.name) == ["说明.txt"], "draft recovered")
        try check(ws.library.startDraft == Draft(text: "首页草稿"), "stale placeholders removed")
        try check(AgentInfo.ids == ["claude", "codex", "agy", "grok", "deepseek"], "known agent order")
        try check(
            ws.bots == BotProfile.starting && ws.agents.map(\.id) == ["claude", "codex", "agy"],
            "legacy roster starts without Grok and unconfigured DeepSeek")
        let pending = try need(ws.outbox.first)
        try check(pending.agent == "claude" && pending.instruction == nil && pending.codexFast == nil,
                  "legacy outbox has no speed override")
        try check(
            ws.draft.members == nil && pending.members == nil && pending.agentPresets == nil && pending.modelCatalog == nil,
            "legacy drafts and pending tasks have no guest metadata")
        try acknowledge(ws, pending)
        try check(ws.outbox.isEmpty && ws.history.first?.location == "远程 Mac", "legacy ack routed to mini")
        var empty = pending
        empty.provider = ""
        try check(empty.agent == "claude", "empty submission provider")
        try acknowledge(ws, empty)
        try check(ws.history.count == 1 && ws.history.first?.location == "远程 Mac", "empty turn provider")
        try check(ws.save() && (try disk()) == ws.library, "round-trip migrated library")
    }

    static func roster(_ ws: Workspace) throws {
        func provider(_ key: String, online: Bool = true) throws {
            var models: [Row] =
                online
                ? [
                    ["id": key + "-a", "title": key + " A", "alias": "", "efforts": ["low", "high"]],
                    ["id": key + "-b", "title": key + " B", "alias": "", "efforts": ["ultra", "none"]],
                ] : []
            if online && key == "codex" {
                models[0]["supportsFast"] = false
                models[1]["supportsFast"] = true
            }
            let info: Row = [
                "id": key, "title": AgentInfo.name(key), "available": online, "models": models,
                "version": "1.2.3", "message": online ? "已连接" : "离线", "defaultModel": online ? key + "-a" : "",
            ]
            try deliver(ws, ["kind": "provider", "providerInfo": info])
        }
        try deliver(
            ws,
            [
                "kind": "device",
                "device": [
                    "online": true, "auth": true, "version": "test",
                    "message": "就绪", "plan": "Max",
                ],
            ])
        ws.refreshAgents()
        try check(ws.agentChecks == ["codex", "agy"], "only enabled local agents checked")
        try provider("codex")
        let beforeDevice = ws.device
        ws.device = DeviceStatus()
        ws.localAgents["codex"]?.authState = "official"
        try check(ws.firstSubscription == "codex", "a slower lower-priority check cannot delay a ready account")
        ws.localAgents["codex"]?.authState = "key"
        try check(ws.firstSubscription == nil, "a key is not a client subscription")
        ws.localAgents["codex"]?.authState = nil
        ws.device = beforeDevice
        try provider("agy")
        try provider("deepseek")
        try check(ws.localAgents["deepseek"] == nil && ws.agentChecks.isEmpty, "ignore inactive provider report")
        try check(ws.agents.map(\.host) == ["待设置", "本机", "本机"], "enabled agent hosts")
        let current = ws.options
        ws.chooseAgent("grok")
        try check(ws.options == current && !ws.info("grok").available, "disabled Grok cannot be selected")
        ws.setEnabled("grok", true)
        try check(ws.agentChecks == ["grok"], "only probe newly enabled Grok")
        try provider("grok", online: false)
        try check(ws.agentChecks.isEmpty && !ws.info("grok").available, "missing login not shown as online")
        ws.refreshAgents(["grok"])
        ws.setEnabled("grok", false)
        try provider("grok")
        try check(ws.agentChecks.isEmpty && ws.localAgents["grok"] == nil, "late login cannot restore disabled Grok")
        let original = ws.draft
        ws.chooseAgent("codex")
        try check(ws.options.mode == .edit && !ws.options.auto && ws.options.model.isEmpty, "switch keeps mode")
        try check(
            ws.modelName(ws.options) == "codex A" && ws.levels(ws.options) == ["", "low", "high"], "dynamic default")
        ws.options.effort = "high"
        try provider("codex", online: false)
        try check(!ws.info("codex").available && ws.info("codex").models.count == 2, "catalog remains offline")
        try check(ws.modelName(ws.options) == "codex A" && ws.activeEffort == "high", "cached default and effort")
        try provider("codex")
        ws.options.model = "codex-b"
        ws.options.effort = "ultra"
        ws.chooseAgent("agy")
        ws.options.model = "agy-a"
        ws.options.effort = "ultra"
        try check(ws.activeEffort.isEmpty, "unsupported strength omitted")
        ws.options.mode = .ask
        ws.options.auto = true
        ws.options.effort = "low"
        ws.chooseAgent("codex")
        try check(ws.options.model == "codex-b" && ws.activeEffort == "ultra", "restore provider model and effort")
        try check(ws.options.auto && ws.options.mode == .ask, "switch preserves currently chosen flags")
        ws.chooseAgent("agy")
        try check(ws.options.model == "agy-a" && ws.activeEffort == "low", "restore second provider settings")
        ws.chooseClaudeModel("claude-opus-5-6")
        try check(ws.options.agent == "claude" && ws.options.botID == nil, "Claude model shortcut")
        try check(ws.draft == original, "provider switching leaves text and attachments unchanged")
        try check(ws.save(), "save preferences")
        let stored = try disk()
        try check(stored.agentPreferences?["codex"]?.model == "codex-b", "durable provider preferences")
        try check(stored.agents?.map(\.id) == ["agy", "codex"], "durable model catalogs")
        try check(Set(stored.disabledAgents ?? []) == ["deepseek", "grok"], "explicit choices persisted")
    }

    static func switches(_ ws: Workspace) throws {
        try check(!ws.booted && ws.ready, "offline fixture with no engine or Keychain access")
        let old = try need(ws.current)
        let history = ws.history
        let defaults = ws.library.defaults
        ws.scanHistory()
        ws.setEnabled("claude", false)
        try check(ws.library.defaults.agent == "codex" && ws.current == old, "fallback applies only to new chats")
        try check((try disk()).agentPreferences?["claude"] == defaults, "remember disabled default preferences")
        ws.send()
        try check(ws.current == old && ws.history == history && ws.outbox.isEmpty, "keep old thread and draft intact")
        try deliver(ws, ["kind": "discovery", "source": "claude", "message": "late metadata"])
        try deliver(
            ws,
            [
                "kind": "device",
                "device": ["online": true, "auth": true, "version": "late", "message": "已登录", "plan": "Max"],
            ])
        try check(!ws.device.ready && !ws.checking, "late device response ignored")
        try check(
            !ws.discovery.loading.contains("claude") && ws.discovery.issues["claude"] == nil,
            "late history response ignored")
        ws.newConversation(old.pid, force: true)
        let current = ws.options
        ws.chooseClaudeModel("claude-fable-5-2")
        try check(current.agent == "codex" && ws.options == current, "shortcut cannot assign a disabled Claude model")

        ws.setEnabled("deepseek", true)
        try check(ws.agentChecks.contains("deepseek") && !ws.booted, "new DeepSeek connection check")
        let model: Row = ["id": "deepseek-flash", "title": "Flash", "alias": "", "efforts": ["none", "high"]]
        let info: Row = [
            "id": "deepseek", "title": "DeepSeek", "available": true, "version": "", "message": "已连接",
            "defaultModel": "deepseek-flash", "models": [model],
        ]
        try deliver(ws, ["kind": "provider", "providerInfo": info])
        ws.chooseAgent("deepseek")
        ws.options.effort = "none"
        try check(
            ws.options.agent == "deepseek" && ws.info("deepseek").host == "官方 API"
                && ws.modelName(ws.options) == "Flash" && ws.activeEffort == "none", "DeepSeek model selection")
        ws.draft.text = "离线队列测试"
        ws.send()
        let request = try need(ws.outbox.first)
        try check(request.agent == "deepseek" && request.effort == "none", "DeepSeek outbox options")
        ws.setEnabled("deepseek", false)
        try deliver(ws, ["kind": "ready"])
        let rejected = try need(ws.outbox.first)
        try check(rejected.jid == request.jid && rejected.rejection != nil, "reconnect skips disabled queued work")
        ws.retry(rejected)
        try check(ws.outbox == [rejected], "disabled retry leaves the original job untouched")
        ws.setEnabled("deepseek", true)
        try check(!ws.info("deepseek").available && ws.modelName(ws.options) == "Flash", "cached model, fresh probe")
        ws.retry(rejected)
        try check((try disk()).pending == [request], "explicit retry restores the exact job after enabling")
        ws.setEnabled("deepseek", false)
        try acknowledge(ws, request)
        try check(ws.outbox.isEmpty && ws.history.last?.jid == request.jid, "already accepted results still arrive")

        ws.setEnabled("codex", false)
        ws.prepareTeam()
        try check(ws.teamDraft?.members.map { $0.options.agent } == ["agy"], "no disabled companion suggested")
        ws.teamDraft = nil
        ws.setEnabled("agy", false)
        ws.library = try disk()
        ws.connect()
        ws.scanHistory()
        try check(
            ws.agents.isEmpty && ws.enabledBots.isEmpty && ws.quotas.providers.isEmpty
                && ws.agentChecks.isEmpty && ws.discovery.loading.isEmpty && !ws.checking,
            "all off survives reload and suppresses connection and history checks")
        var failed = try need(ws.history.last)
        failed.provider = "agy"
        failed.phase = "error"
        failed.native = ""
        failed.blocks = []
        ws.retryGemini(failed)
        ws.startBot(BotProfile.starting[0])
        ws.prepareTeam()
        try check(ws.teamDraft == nil && ws.settingsPage == .agents, "all off routes team setup to agent settings")
        ws.settingsPage = nil
        try check(ws.library.selected == request.sid && ws.library.pending.isEmpty, "no Bot or Gemini retry bypass")

        ws.setEnabled("claude", true)
        try check(ws.library.defaults.agent == "claude" && ws.checking, "first re-enabled agent becomes default")
        for id in ["codex", "agy"] { ws.setEnabled(id, true) }
        try check(ws.library.sessions.first { $0.id == old.id } == old, "original session preserved until reopened")
        ws.select(old.id)
        try check(
            ws.library.selected == old.id && ws.draft == old.draft && ws.history == history,
            "original selection, draft, attachments and history")
        try check(ws.enabledIDs == ["claude", "codex", "agy"] && !ws.booted, "restored initial roster")
    }

    static func profiles(_ ws: Workspace) throws -> BotProfile {
        let prior = try need(ws.current)
        let count = ws.bots.count
        var profile = BotProfile(
            name: "  审阅员  ", instruction: "只列复现步骤。", memory: "  记住内部术语  ",
            options: Options(
                mode: .ask, model: "codex-b", effort: "ultra", auto: false,
                provider: "codex", botID: Identity.new()))
        ws.saveBot(BotProfile(name: " \n "))
        try check(ws.bots.count == count, "blank profile not saved")
        ws.saveBot(profile)
        profile = try need(ws.bots.first { $0.id == profile.id })
        try check(profile.name == "审阅员" && profile.options.botID == nil, "profile normalized")
        try check(profile.role == "你是 审阅员。\n只列复现步骤。\n长期备注\n记住内部术语", "role and memory combined")
        ws.startBot(profile)
        let first = try need(ws.current)
        try check(first.id != prior.id && first.pid == prior.pid && ws.options.botID == profile.id, "bot thread")
        ws.draft.text = "检查提交"
        ws.send()
        let original = try need(ws.outbox.first)
        try check(
            original.instruction == profile.role && original.agent == "codex" && original.botName == profile.name,
            "snapshot sent with profile")
        ws.select(prior.id)
        try check(ws.draft == prior.draft, "bot leaves old draft untouched")
        ws.startBot(profile)
        try check(ws.library.selected == first.id, "reopen existing bot conversation")
        ws.startBot(profile, new: true)
        try check(ws.library.selected != first.id && ws.options.botID == profile.id, "force new bot thread")
        profile.name = "回归检查"
        profile.instruction = "重新核验。"
        profile.memory = "新长期备注"
        profile.options = Options(mode: .edit, model: "agy-a", effort: "low", provider: "agy")
        ws.saveBot(profile)
        let affected = ws.library.sessions.filter { $0.options.botID == profile.id }
        try check(
            affected.count == 2 && affected.allSatisfy { $0.options == ws.botOptions(profile) },
            "profile edits update matching sessions")
        try check(
            ws.library.pending.first == original && (try disk()).pending.first == original,
            "profile edits do not change queued instructions")
        ws.library.defaults.botID = profile.id
        ws.removeBot(profile.id)
        try check(
            ws.bot(ws.options) == nil && ws.library.defaults.botID == nil
                && ws.library.sessions.allSatisfy { $0.options.botID != profile.id }, "deleted bot unlinked")
        try check(
            ws.library.pending.first == original && (try disk()).bots?.contains(profile) == false,
            "deleted profile snapshot")
        try acknowledge(ws, original)
        try check(ws.turns[first.id]?.first?.person == original.botName, "history keeps removed bot name")
        ws.saveBot(profile)
        try check((try disk()).bots?.last == profile, "bot preferences serialized")
        ws.select(prior.id)
        return profile
    }

    static func team(_ ws: Workspace, _ bot: BotProfile) throws {
        let original = try need(ws.current)
        ws.prepareTeam()
        var sheet = try need(ws.teamDraft)
        try check(sheet.members.count == 2 && sheet.members[1].options.mode == .ask, "suggest second reviewer")
        try check(sheet.members[0].options.agent != sheet.members[1].options.agent, "different available agents")
        sheet.prompt = "  请分工检查项目  "
        sheet.members = [
            Recipient(options: ws.options, assignment: "负责主程序"),
            Recipient(
                options: Options(mode: .ask, model: "codex-b", effort: "ultra", provider: "codex"),
                assignment: "检查测试"),
            Recipient(options: ws.botOptions(bot), assignment: "核对交互"),
        ]
        ws.teamDraft = sheet
        var changed = bot
        changed.options.provider = "grok"
        ws.saveBot(changed)
        let stale = ws.library
        try rejects("changed provider on team sheet") { try ws.runTeam(sheet) }
        try check(ws.library == stale, "provider changes cannot silently reroute a saved assignment")
        ws.removeBot(bot.id)
        let missing = ws.library
        try rejects("removed bot on team sheet") { try ws.runTeam(sheet) }
        try check(ws.library == missing, "no partial group when bot removed")
        ws.saveBot(bot)
        let other = try need(ws.ordered.first { $0.id != original.id })
        ws.select(other.id)
        try rejects("switched away from original conversation") { try ws.runTeam(sheet) }
        ws.select(original.id)

        // Block the actual atomic rename. No real engine or permission change.
        try check(ws.save(), "save before fault injection")
        let before = ws.library
        let backup = Identity.root.appendingPathComponent("restorable.json")
        try fm.moveItem(at: Identity.libraryURL, to: backup)
        try fm.createDirectory(at: Identity.libraryURL, withIntermediateDirectories: false)
        ws.setEnabled("claude", false)
        try check(ws.library == before && ws.isEnabled("claude"), "failed save rolls back switch and defaults")
        try rejects("durable team enqueue failed") { try ws.runTeam(sheet) }
        try check(ws.library == before && ws.teamDraft?.id == sheet.id, "failed team save rolls back full library")
        try rejects("durable mobile receipt failed") {
            _ = try ws.dispatch(
                content: sheet.original, pid: "scratch", sid: nil, recipients: sheet.members,
                requestID: "device/" + Identity.new(), consumeDraft: true)
        }
        try check(ws.library == before, "scratch, draft, recipients and mobile receipt all rolled back")
        try fm.removeItem(at: Identity.libraryURL)
        try fm.moveItem(at: backup, to: Identity.libraryURL)
        try check(try disk() == before, "prior library intact after failed sends")
        try ws.runTeam(sheet)
        let batch = ws.library.pending
        try check(batch.count == 3 && ws.teamDraft == nil, "all team members queued once")
        try check(batch.map(\.agent) == ["claude", "codex", "agy"], "ordered team")
        try check(
            Set(batch.map(\.jid)).count == 3 && Set(batch.map(\.sid)).count == 3, "independent tasks and sessions")
        let group = try need(batch.first?.groupID)
        try check(group.count == 32 && batch.allSatisfy { $0.groupID == group }, "shared group")
        try check(
            batch.allSatisfy { $0.prompt == sheet.prompt && $0.attachments == original.draft.attachments },
            "same brief and attachments")
        try check(
            batch[0].instruction == "你本次负责的部分\n负责主程序" && batch[1].instruction == "你本次负责的部分\n检查测试"
                && batch[2].instruction == bot.role + "\n\n你本次负责的部分\n核对交互", "independent assignments")
        try check(
            ws.library.selected == batch[0].sid
                && ws.library.sessions.first { $0.id == original.id }?.draft.isBlank == true,
            "open first result, consume only matching source draft")
        try check((try disk()).pending == batch, "one durable batch before delivery")
        try deliver(ws, ["kind": "problem", "jid": batch[1].id, "message": "测试时暂不可用"])
        try acknowledge(ws, batch[2])
        try acknowledge(ws, batch[0])
        let failed = try need(ws.library.pending.first)
        try check(
            ws.library.pending.count == 1 && failed.id == batch[1].id && failed.rejection != nil,
            "rejection does not discard other recipients")
        ws.retry(failed)
        try check((try disk()).pending == [batch[1]], "retry keeps original task, role and group")
        try acknowledge(ws, batch[1])
        try check(ws.library.pending.isEmpty && ws.turns[batch[2].sid]?.first?.groupID == group, "independent acks")

        ws.select(original.id)
        ws.draft.text = "分工时的原稿"
        ws.prepareTeam()
        let old = try need(ws.teamDraft)
        ws.draft.text = "随后改写的内容"
        try ws.runTeam(old)
        try check(
            ws.library.sessions.first { $0.id == original.id }?.draft.text == "随后改写的内容",
            "late edit survives team confirmation")
        for m in ws.library.pending { try acknowledge(ws, m) }
        ws.select(original.id)
    }

    static func byteDistinctDiffs(_ ws: Workspace, sid: String, jid: String) async throws {
        let nfc = "caf\u{e9}.swift", nfd = "cafe\u{301}.swift"
        let a = PendingPhoneDiff.key(jid, nfc), b = PendingPhoneDiff.key(jid, nfd)
        try check(nfc == nfd && a != b, "diffs use literal Git path bytes")
        let saved = try need(ws.indexedTurn(jid, in: sid))
        var sample = saved
        sample.files = [nfc, nfd].map { Change(path: $0, kind: "modified", plus: 1, minus: 1, binary: false) }
        let inspector = (ws.inspectID, ws.inspectPath, ws.diffText)
        defer {
            ws.pendingDiff.removeValue(forKey: a)?.finish(nil)
            ws.pendingDiff.removeValue(forKey: b)?.finish(nil)
            (ws.inspectID, ws.inspectPath, ws.diffText) = inspector
            ws.receive(Event(kind: "turn", turn: saved))
        }
        let other = SessionReference(sid: sid, kind: "change", title: "样例", jid: jid, path: nfd)
        var single = sample
        single.files.removeLast()
        ws.receive(Event(kind: "turn", turn: single))
        try check(!ws.hasReferenceSource(other), "canonical spelling cannot substitute for a missing file")
        ws.receive(Event(kind: "turn", turn: sample))
        ws.inspectID = jid
        ws.inspectPath = nfc
        ws.diffText = nil
        let phone = Task { @MainActor in
            let reply = try await ws.mobile(
                method: "GET", path: "/diff?id=" + jid + "&path=caf%C3%A9.swift", body: [:], device: "test")
            return reply["text"] as? String
        }
        let same = SessionReference(sid: sid, kind: "change", title: "样例", jid: jid, path: nfc)
        let shared = Task { @MainActor in await ws.referencePreview(same) }
        let separate = Task { @MainActor in await ws.referencePreview(other) }
        for _ in 0..<200 {
            if ws.pendingDiff[a]?.readers.count == 2 && ws.pendingDiff[b]?.readers.count == 1 { break }
            await Task.yield()
        }
        try check(ws.pendingDiff[a]?.readers.count == 2 && ws.pendingDiff[b]?.readers.count == 1,
                  "only byte-identical paths share a diff read")
        ws.receive(Event(kind: "diff", jid: jid, path: nfd, text: "B"))
        try check(ws.pendingDiff[a] != nil && ws.pendingDiff[b] == nil && ws.diffText == nil,
                  "out-of-order NFD response cannot finish the NFC read or update its inspector")
        ws.receive(Event(kind: "diff", jid: jid, path: nfc, text: "A"))
        let received = try await phone.value
        let first = await shared.value, second = await separate.value
        try check(received == "A" && first == "A" && second == "B" && ws.diffText == "A" && ws.pendingDiff.isEmpty,
                  "phone, inspector and both references received the exact patch")
    }

    static func mobile(_ ws: Workspace, _ bot: BotProfile, second: URL) async throws {
        let device = "test-phone"
        let selected = try need(ws.current)
        let original = selected.draft
        let otherPID = ws.register(second.path)
        let a: Row = ["provider": "codex", "mode": "edit", "model": "codex-b", "effort": "ultra", "codexFast": true]
        let b: Row = ["botID": bot.id, "provider": "grok", "mode": "agent", "model": "wrong"]
        func get(_ path: String) async throws -> Row {
            try await ws.mobile(method: "GET", path: path, body: [:], device: device)
        }
        func post(_ row: Row, path: String = "/send", phone: String = "test-phone") async throws -> Row {
            try await ws.mobile(method: "POST", path: path, body: row, device: phone)
        }
        func denied(_ label: String, path: String = "/send", body: Row? = nil) async throws {
            let prior = ws.library
            do {
                _ = try await ws.mobile(
                    method: body == nil ? "GET" : "POST", path: path, body: body ?? [:], device: device)
            } catch is DispatchFailure {
                try check(ws.library == prior, "rejected operation mutated state: " + label)
                return
            }
            throw Failure("unexpected mobile success: " + label)
        }
        func request(_ pid: String, _ targets: [Row], sid: String = "") -> Row {
            ["requestID": Identity.new(), "prompt": "来自手机", "pid": pid, "sid": sid, "auto": false, "targets": targets]
        }
        let state = try await get("/state")
        let encoded = String(decoding: try json(state), as: UTF8.self)
        try check(
            !(encoded.contains(selected.draft.text) || encoded.contains(bot.memory)
                || encoded.contains(bot.instruction)),
            "state excludes desktop drafts and private instructions")
        try check(!encoded.contains(second.path) && (state["projects"] as? [Row])?.count == 2, "project names only")
        try check(
            (state["providers"] as? [Row])?.compactMap { $0["id"] as? String } == ["claude", "codex", "agy"],
            "phone offers only enabled agents")
        let codex = try need((state["providers"] as? [Row])?.first { $0["id"] as? String == "codex" })
        try check(codex["supportsCodexFast"] as? Bool == true &&
                  (codex["models"] as? [Row])?.compactMap { $0["supportsFast"] as? Bool } == [false, true],
                  "phone receives Codex host and model capabilities")
        var malformed = a
        malformed["codexFast"] = 1
        try await denied("speed must be a boolean", body: request(selected.pid, [malformed]))
        try await denied("disabled member rejects the whole team", body: request(selected.pid, [a, ["provider": "grok"]]))
        try await denied("raw path", body: request(second.path, [a]))
        try await denied("unknown project", body: request(Identity.new(), [a]))
        try await denied("wrong project for session", body: request(otherPID, [a], sid: selected.id))
        try await denied("multiple targets in one session", body: request(selected.pid, [a, b], sid: selected.id))
        try await denied("unknown agent", body: request(selected.pid, [a, ["provider": "wrong"]]))
        var staleBot = b
        staleBot["auto"] = bot.options.auto
        try await denied("stale phone bot snapshot", body: request(selected.pid, [staleBot]))
        try await denied("missing bot", body: request(selected.pid, [["botID": Identity.new()]]))
        try await denied(
            "unknown model", body: request(selected.pid, [["provider": "agy", "model": "claude-hidden"]]))
        try await denied("invalid route", path: "//other/state")
        try await denied("forbidden action", path: "/open", body: ["path": second.path])
        var invalid = request(selected.pid, [a])
        invalid["requestID"] = "wrong"
        try await denied("malformed request number", body: invalid)

        let multi = request(otherPID, [a, b])
        let receipt = try await post(multi)
        let sids = try need(receipt["sids"] as? [String])
        let jids = try need(receipt["jids"] as? [String])
        let batch = ws.library.pending
        try check(sids == batch.map(\.sid) && jids == batch.map(\.jid) && batch.count == 2, "mobile team receipt")
        try check(
            batch[0].agent == "codex" && batch[0].effort == "ultra" && batch[0].mode == .edit &&
                batch[0].codexFast == true, "mobile agent options")
        try check(
            batch[1].agent == bot.options.agent && batch[1].instruction == bot.role && batch[1].botID == bot.id,
            "mobile cannot override saved bot identity")
        try check(
            batch[0].groupID != nil && batch[0].groupID == batch[1].groupID && batch.allSatisfy { !$0.auto },
            "mobile batch grouping and merge choice")
        let key = device + "/" + (try need(multi["requestID"] as? String))
        let saved = try disk()
        try check(
            saved.mobileReceipts?[key] == PhoneReceipt(sids: sids, jids: jids) && saved.pending == batch,
            "receipt durability")
        ws.library = saved
        let duplicate = try await post(multi)
        try check(try json(duplicate) == json(receipt) && ws.library.pending == batch, "durable retry is idempotent")
        let pending = try await get("/session?id=" + sids[1])
        let queued = try need((pending["turns"] as? [Row])?.first)
        try check(pending["turnCount"] as? Int == 1, "mobile history includes pending turns in the full count")
        try check(
            queued["running"] as? Bool == true && queued["botName"] as? String == bot.name, "mobile pending thread")
        try check(ws.current == selected && ws.draft == original, "new mobile thread leaves desktop untouched")

        try check(
            (pending["session"] as? Row)?["activeID"] as? String == jids[1] && queued["phase"] as? String == "pending",
            "pending status includes the task id")
        let follow = request(selected.pid, [a], sid: selected.id)
        _ = try await post(follow)
        let prior = try need(ws.library.pending.last)
        try check(prior.sid == selected.id && prior.agent == "codex", "mobile follow-up uses requested session")
        try check(
            ws.options == selected.options && ws.draft == original, "mobile follow-up leaves desktop draft and options"
        )
        let otherDevice = try await post(follow, phone: "test-phone-2")
        try check(
            (otherDevice["jids"] as? [String])?.first != prior.jid && ws.library.pending.count == 4,
            "request id namespace per device")
        for item in ws.library.pending where item.sid == selected.id { try acknowledge(ws, item) }

        try acknowledge(ws, batch[0], phase: "run")
        let running = try await get("/session?id=" + sids[0])
        try check((running["session"] as? Row)?["codexFast"] as? Bool == true, "phone speed round trip")
        let tag = try need(running["turnsTag"] as? String)
        let unchanged = try await get("/session?id=" + sids[0] + "&knownTurns=" + tag)
        try check(unchanged["turnsUnchanged"] as? Bool == true && unchanged["turns"] == nil &&
            unchanged["session"] != nil, "matching mobile tag omits only the unchanged history")
        let expanded = try await get("/session?id=" + sids[0] + "&details=1&knownTurns=" + tag)
        try check(expanded["turns"] != nil && expanded["turnsTag"] as? String != tag, "details have their own scope")
        let live = try need((running["turns"] as? [Row])?.first)
        try check(
            live["activity"] as? String == "读取" && live["canCancel"] as? Bool == true, "live tool and cancellation")
        try check(
            !String(decoding: try json(running), as: UTF8.self).contains("local-only"),
            "no native ID or raw tool output")
        _ = try await post(["id": jids[0], "action": "cancel"], path: "/action")
        try acknowledge(ws, batch[0], changes: true)
        try acknowledge(ws, batch[1])
        try await denied("cannot cancel completed task", path: "/action", body: ["id": jids[0], "action": "cancel"])
        try await denied("diff outside recorded changes", path: "/diff?id=" + jids[0] + "&path=unrelated")
        let keyForDiff = PendingPhoneDiff.key(jids[0], "资料 A.swift")
        let responder = Task { @MainActor in
            while ws.pendingDiff[keyForDiff] == nil && !Task.isCancelled { await Task.yield() }
            guard !Task.isCancelled else { return }
            try deliver(ws, ["kind": "diff", "jid": jids[1], "path": "资料 A.swift", "text": "wrong task"])
            try check(ws.pendingDiff[keyForDiff] != nil, "an unrelated diff cannot resolve a phone request")
            try deliver(ws, ["kind": "diff", "jid": jids[0], "path": "资料 A.swift", "text": "-before\n+after"])
        }
        defer { responder.cancel() }
        let preview = try await get("/diff?id=" + jids[0] + "&path=%E8%B5%84%E6%96%99%20A.swift")
        try await responder.value
        try check(
            preview["text"] as? String == "-before\n+after" && ws.pendingDiff.isEmpty && ws.diffText == nil,
            "phone receives only the requested change, leaving Mac inspector alone")
        try check(
            preview["pid"] as? String == otherPID && preview["sid"] as? String == sids[0]
                && preview["jid"] as? String == jids[0] && preview["path"] as? String == "资料 A.swift"
                && preview["revision"] as? String == "6166f88fd2b6c9d517c892218809dba4e3e09ac90b792b78f21919d92b567103",
            "patch version identifies exactly the text returned for the original project and turn")
        let recheck = Task { @MainActor in
            while ws.pendingDiff.isEmpty && !Task.isCancelled { await Task.yield() }
            guard !Task.isCancelled else { return }
            try deliver(ws, ["kind": "diff", "jid": jids[0], "path": "资料 A.swift", "text": "-before\n+after"])
        }
        defer { recheck.cancel() }
        let version = try await get("/diff?id=" + jids[0] + "&path=%E8%B5%84%E6%96%99%20A.swift&meta=1")
        try await recheck.value
        try check(
            version["text"] == nil && version["sid"] as? String == sids[0]
                && version["jid"] as? String == jids[0] && version["pid"] as? String == otherPID
                && version["path"] as? String == "资料 A.swift"
                && version["revision"] as? String == preview["revision"] as? String,
            "recheck is bound to the same patch without redownloading the text")
        try await byteDistinctDiffs(ws, sid: sids[0], jid: jids[0])
        let action: Row = ["id": jids[0], "action": "apply"]
        _ = try await post(action, path: "/action")
        try check(ws.localOps[jids[0]] == "apply", "mobile apply issued")
        let applying = try await get("/session?id=" + sids[0])
        try check(
            (applying["turns"] as? [Row])?.first?["localOp"] as? String == "apply", "device reports apply in progress")
        try await denied("duplicate apply while pending", path: "/action", body: action)
        try deliver(ws, ["kind": "local", "jid": jids[0], "action": ""])
        try acknowledge(ws, batch[0], changes: true, applied: true)
        _ = try await post(["id": jids[0], "action": "undo"], path: "/action")
        try check(ws.localOps[jids[0]] == "undo", "undo after applied changes")
        try deliver(ws, ["kind": "local", "jid": jids[0], "action": ""])

        ws.archive(sids[0])
        try await denied("read archived", path: "/session?id=" + sids[0])
        try await denied("resume archived", body: request(otherPID, [a], sid: sids[0]))
        try await denied("alter archived", path: "/action", body: ["id": jids[0], "action": "undo"])
        try await denied("diff archived", path: "/diff?id=" + jids[0] + "&path=资料%20A.swift")
        let retry = try await post(multi)
        try check(try json(retry) == json(receipt) && ws.library.pending.isEmpty, "old request never resubmitted")
        ws.hideProject(otherPID)
        try await denied("hidden project", body: request(otherPID, [a]))
        try await denied("hidden project sessions", path: "/session?id=" + sids[1])
        let hidden = try await get("/state")
        try check((hidden["projects"] as? [Row])?.count == 1, "hidden project not offered")
        let free = try await post(request("scratch", [a]))
        let freeID = try need((free["sids"] as? [String])?.first)
        let chat = try await get("/session?id=" + freeID)
        try check(
            (chat["session"] as? Row)?["pid"] as? String == "scratch"
                && ws.library.pending.last?.project == Identity.chat.path, "special scratch project")
        let firstFree = try need(ws.library.pending.last)
        try acknowledge(ws, firstFree)
        var latest = firstFree
        latest.jid = Identity.new()
        try acknowledge(ws, latest, phase: "run")
        let lastPath = "/session?id=" + freeID + "&details=1"
        let snapshot = try await get(lastPath)
        let fullTag = try need(snapshot["turnsTag"] as? String)
        let prefix = try need(snapshot["prefixTag"] as? String)
        let hinted = lastPath + "&knownTurns=" + fullTag + "&knownPrefix=" + prefix
        try acknowledge(ws, latest)
        let tail = try await get(hinted)
        try check(tail["turnCount"] as? Int == 2 && tail["turns"] == nil &&
            (tail["lastTurn"] as? Row)?["id"] as? String == latest.jid &&
            tail["turnsTag"] as? String != fullTag, "only the changed last turn crosses the link")
        try acknowledge(ws, firstFree, changes: true)
        let revised = try await get(hinted)
        try check((revised["turns"] as? [Row])?.count == 2 && revised["prefixTag"] as? String != prefix,
                  "changing a previous turn invalidates its prefix")
        try check(
            ws.library.selected == selected.id && ws.draft == original && ws.options == selected.options,
            "mobile calls never take control of Mac composer")
        let currentBot: Row = [
            "provider": bot.options.agent, "mode": bot.options.mode.rawValue, "model": bot.options.model,
            "effort": bot.options.effort, "botID": bot.id, "auto": bot.options.auto,
        ]
        var task = request(selected.pid, [a, currentBot])
        task["auto"] = !bot.options.auto
        _ = try await post(task)
        try check(
            ws.library.pending.last?.auto == bot.options.auto
                && ws.library.pending.dropLast().last?.auto != bot.options.auto, "Bot keeps its own merge preference")
    }

    static func codexAccounts(_ ws: Workspace) throws {
        let project = try need(ws.currentProject)
        try ws.addProfile("测试甲")
        let a = try need(ws.library.codexProfiles?.first)
        let folder = Identity.root.appendingPathComponent("独立账号")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try ws.addProfile("测试乙", existing: folder)
        let b = try need(ws.library.codexProfiles?.last)
        try rejects("duplicate home") { try ws.addProfile("同一目录", existing: folder) }
        try check(a.id != b.id && a.directory.resolvingSymlinksInPath() != b.directory.resolvingSymlinksInPath(), "different homes")
        let prior = ws.phoneProvidersTag(ws.agents)
        ws.makeDefault(a.id)
        try check(ws.phoneProvidersTag(ws.agents) != prior, "mobile account catalog invalidation")
        ws.newConversation(project.id, force: true)
        ws.chooseAgent("codex")
        let sid = try need(ws.library.selected)
        try check(ws.options.accountID == a.id, "new conversation takes default")
        var job = ws.submission(sid: sid, project: project, content: Draft(text: "模拟排队"), options: ws.options)
        var choice = ws.options
        choice.codexAccount = b.id
        try ws.configureCollaboration(&job, host: ws.options, collaborators: [Recipient(options: choice)])
        try check(job.codexAccount == a.id && job.members?.first?.codexAccount == b.id, "independent collaborator")
        ws.makeDefault(b.id)
        let stored = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(ws.library))
        try check(stored.sessions.first { $0.id == sid }?.options.accountID == a.id && stored.defaultCodexAccount == b.id,
                  "default does not change earlier sessions")
        try acknowledge(ws, job)
        try check(ws.indexedTurn(job.jid, in: sid)?.codexAccount == a.id, "delivered identity")
        ws.toggleProfile(a.id)
        try rejects("disabled account") { try ws.validateAccount(ws.options) }
        try ws.validateAccount(choice)
        try check(ws.accountTitle(a.id) == "测试甲" && job.codexAccount == a.id, "retain historical attribution")
    }

    static func codexPermissions(_ ws: Workspace) throws {
        let project = try need(ws.currentProject)
        ws.newConversation(project.id, force: true)
        ws.chooseAgent("codex")
        let sid = try need(ws.library.selected)
        let draft = Draft(text: "核对外部文件")
        func snapshot() throws -> Row {
            let request = ws.submission(sid: sid, project: project, content: draft, options: ws.options)
            return try need(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? Row)
        }
        try check(ws.codexAccess == .full, "legacy library defaults to full access")
        ws.options.model = "codex-b"
        ws.options.effort = "ultra"
        try check(try snapshot()["codexFast"] as? Bool == false, "new turn overrides a Fast CLI default")
        ws.options.codexFast = true
        let normal = try snapshot()
        try check(normal["codexFast"] as? Bool == true && normal["effort"] as? String == "ultra",
                  "Fast and Ultra are independent")
        ws.options.model = "codex-a"
        try check(!ws.offersCodexFast(ws.options) && (try snapshot())["codexFast"] as? Bool == false,
                  "unsupported model cannot inherit fast")
        ws.options.model = "codex-b"
        for mode in Mode.allCases {
            ws.options.mode = mode
            try check(try snapshot()["codexAccess"] as? String == "full", "permissions independent of mode")
        }
        ws.codexAccess = .ask
        ws.draft = draft
        ws.send()
        let submitted = try need(ws.outbox.first)
        ws.codexAccess = .auto
        ws.options.codexFast = false
        try check(submitted.codexFast == true && (try snapshot())["codexFast"] as? Bool == false,
                  "queued speed independent of current selection")
        ws.options.codexFast = true
        try check(submitted.codexAccess == .ask && ws.outbox.first == submitted, "queued permission snapshot")
        ws.chooseAgent("agy")
        try check(try snapshot()["codexAccess"] == nil, "other providers omit Codex permission")
        try check(try snapshot()["codexFast"] == nil, "other providers omit speed")
        ws.chooseAgent("codex")
        try check(try snapshot()["codexAccess"] as? String == "auto", "restore permission with provider")
        try check(try snapshot()["codexFast"] as? Bool == true, "restore fast when returning to Codex")
        ws.newConversation(project.id, force: true)
        ws.chooseAgent("codex")
        try check(ws.codexAccess == .auto, "new conversation remembers choice")
        try check(ws.options.codexFast != true, "a new chat does not inherit Fast from provider preferences")
        ws.codexAccess = .full
        ws.select(sid)
        try check(ws.save(), "persist permission choices")
        let stored = try disk()
        try check(
            stored.defaults.codexAccess == .full
                && stored.sessions.first(where: { $0.id == sid })?.options.codexAccess == .auto
                && stored.sessions.first(where: { $0.id == sid })?.options.codexFast == true
                && ws.codexAccess == .auto, "per-conversation settings independent of new default")
        var request: Row = [
            "id": "first", "title": "批准命令", "detail": "测试命令",
            "choices": [["id": "accept", "label": "允许"], ["id": "decline", "label": "拒绝"]],
        ]
        try acknowledge(ws, submitted, phase: "run", approval: request)
        let turn = try need(ws.currentRunning)
        try check(turn.pendingApproval?.detail == "测试命令" && turn.codexAccess == .ask, "active approval decoded")
        try check(
            turn.approvalReply(requestID: "first", choice: "accept")
                == ["op": "codexApproval", "jid": submitted.jid, "requestId": "first", "choice": "accept"],
            "approval reply routed to pending request")
        try check(turn.approvalReply(requestID: "first", choice: "other") == nil, "unknown choice ignored")
        var host = turn
        host.botName = "小屿"
        host.blocks = ["一", "二"].map { key in
            Step(id: key, kind: "subagent", body: "检查", name: "同一模型", state: "busy", detail: "", provider: "codex")
        }
        host.approvalMemberJID = "二"
        let item = try need(host.inboxQuestions(pid: project.id).first)
        try check(item.phoneValue["member"] as? String == "Codex 2 · 主持人 小屿",
                  "phone identifies the actual worker even with a Codex host and two identical model names")
        try check(item.jid == host.jid && item.id == "first" && item.choices == host.pendingApproval?.choices,
                  "delegated approval retains parent job, card and original choices")
        host.approvalMemberJID = nil
        try check(host.inboxQuestions(pid: project.id).first?.member == "小屿",
                  "legacy cards never guess the first active worker")
        request["id"] = "second"
        try acknowledge(ws, submitted, phase: "run", approval: request)
        let next = try need(ws.currentRunning)
        try check(
            next.approvalReply(requestID: "first", choice: "accept") == nil
                && next.approvalReply(requestID: "second", choice: "decline")?["choice"] == "decline",
            "next approval replaces stale request")
        try acknowledge(ws, submitted, phase: "run")
        try check(ws.currentRunning?.pendingApproval == nil, "approval cleared while task continues")
        try acknowledge(ws, submitted, approval: request)
        try check(ws.history.last?.pendingApproval == nil, "finished turn cannot be approved")
    }

    static func conversationModelSwitch(_ ws: Workspace) throws {
        let previous = try need(ws.current)
        let project = try need(ws.currentProject)
        ws.setEnabled("deepseek", true)
        ws.newConversation(project.id, force: true)
        let sid = try need(ws.library.selected)
        let count = ws.library.sessions.count
        let defaults = ws.library.defaults
        // The menu's explicit choice must override the last used Codex model.
        ws.chooseModel("codex-a", for: "codex")
        ws.options.codexAccess = .ask
        ws.chooseModel("deepseek-flash", for: "deepseek")
        ws.options.mode = .edit
        ws.options.auto = false
        ws.options.effort = "none"
        let deepseek = ws.options
        ws.draft.text = "列出两个方案"
        ws.send()
        let first = try need(ws.outbox.first)
        try check(first.sid == sid && first.agent == "deepseek" && first.codexAccess == nil, "DeepSeek first turn")
        try acknowledge(ws, first)
        let history = ws.history
        let file = Attachment(kind: "file", name: "说明.txt", path: project.url.appendingPathComponent("说明.txt").path)
        let draft = Draft(text: "结合附件对比这两个方案", attachments: [file])
        ws.draft = draft
        ws.chooseModel("codex-b", for: "codex")
        try check(
            ws.current?.id == sid && ws.library.sessions.count == count && ws.history == history
                && ws.draft == draft && ws.outbox.isEmpty,
            "switch model in place without sending or replacing the draft")
        try check(
            ws.options.agent == "codex" && ws.options.model == "codex-b" && ws.codexAccess == .ask
                && ws.options.mode == .edit && !ws.options.auto && ws.library.defaults == defaults,
            "explicit ChatGPT model inherits the conversation's permissions and work mode")
        ws.options.effort = "ultra"
        let codex = ws.options
        ws.chooseModel("grok-a", for: "grok")
        try check(ws.options == codex, "disabled model cannot change the current provider or model")
        try check(ws.save(), "save selected ChatGPT model")
        ws.library = try disk()
        ws.select(previous.id)
        ws.select(sid)
        try check(ws.options == codex && ws.draft == draft && ws.history == history, "reopen mixed-provider conversation")
        ws.send()
        let second = try need(ws.outbox.first)
        try check(
            second.sid == sid && second.agent == "codex" && second.model == "codex-b" && second.effort == "ultra"
                && second.codexAccess == .ask && second.prompt == draft.text && second.attachments == [file],
            "next turn uses exact ChatGPT selection and original attachments")
        ws.chooseModel("deepseek-flash", for: "deepseek")
        try check(ws.options == deepseek && ws.outbox == [second], "switch back without rerouting submitted work")
        try acknowledge(ws, second)
        try check(
            ws.options == deepseek && ws.history.map(\.agent) == ["deepseek", "codex"]
                && ws.history.first == history.first && ws.history.last?.jid == second.jid,
            "late ChatGPT result preserves both turns and the next selection")
        let stored = try disk()
        try check(
            stored.selected == sid && stored.sessions.first { $0.id == sid }?.options == deepseek
                && stored.agentPreferences?["codex"] == codex, "save returned provider and ChatGPT preferences")
        ws.draft.text = "按刚才的对比继续"
        ws.send()
        let third = try need(ws.outbox.first)
        try check(
            third.sid == sid && third.agent == "deepseek" && third.model == "deepseek-flash"
                && third.effort == "none" && third.codexAccess == nil && third.attachments.isEmpty,
            "return to DeepSeek without reusing ChatGPT permissions or the last turn's attachments")
        try acknowledge(ws, third)

        let bot = try need(ws.enabledBots.first { $0.options.agent == "codex" })
        ws.options = ws.botOptions(bot)
        ws.chooseModel("codex-a", for: "codex")
        try check(ws.options.botID == bot.id && ws.options.model == "codex-a", "same-provider model keeps Bot")
        ws.chooseModel("", for: "deepseek")
        try check(
            ws.options.agent == "deepseek" && ws.options.model.isEmpty && ws.options.botID == nil,
            "other provider's default model clears the previous Bot")
    }

    static func guestAgents(_ ws: Workspace) throws {
        let project = try need(ws.currentProject)
        ws.newConversation(project.id, force: true)
        let sid = try need(ws.library.selected)
        ws.chooseModel("deepseek-flash", for: "deepseek")
        ws.options.codexAccess = .ask
        let host = ws.options
        ws.invite("grok")
        try check(ws.draftMembers.isEmpty, "disabled provider is not selectable")
        ws.invite("codex")
        ws.invite("codex")
        ws.draftMembers[0].options.model = "codex-a"
        ws.draftMembers[0].options.effort = "high"
        ws.draftMembers[0].assignment = " 看设计 "
        ws.draftMembers[1].options.model = "codex-b"
        ws.draftMembers[1].options.effort = "ultra"
        ws.draftMembers[1].options.codexFast = true
        ws.draftMembers[1].assignment = "核对测试"
        try check(ws.options == host && ws.draftMembers[0].id != ws.draftMembers[1].id, "independent guest slots")
        ws.send()
        try check(ws.outbox.isEmpty && !ws.draft.isBlank, "guest selection stays a draft until given a task")
        ws.newConversation(project.id)
        try check(ws.library.selected != sid && ws.draftMembers.isEmpty, "new conversation has no guests")
        ws.select(sid)
        ws.draft.text = "请一起评估"
        let draft = ws.draft
        try check(ws.save() && (try disk()).sessions.first { $0.id == sid }?.draft == draft, "save guest selections")
        ws.draftMembers[1].options.model = "unknown"
        ws.send()
        try check(ws.outbox.isEmpty && ws.draftMembers.count == 2, "invalid model keeps original draft")
        ws.draft = draft
        ws.setEnabled("codex", false)
        ws.send()
        try check(ws.outbox.isEmpty && ws.draft == draft, "disabling a guest never silently changes assignments")
        ws.setEnabled("codex", true)
        ws.send()
        let sent = try need(ws.outbox.first)
        try check(
            sent.members == [
                AgentMember(provider: "codex", model: "codex-a", effort: "high", assignment: "看设计", codexAccess: .ask,
                            codexFast: false, memberID: draft.members?[0].id),
                AgentMember(provider: "codex", model: "codex-b", effort: "ultra", assignment: "核对测试", codexAccess: .ask,
                            codexFast: true, memberID: draft.members?[1].id),
            ] && sent.sid == sid && sent.agent == host.agent && sent.model == host.model && sent.steerTo == nil,
            "one parent submission, two requested models and individual assignments")
        try check(ws.options == host && ws.draft.isBlank && ws.draft.members == nil, "sending clears only this draft")
        let encoded = try need(JSONSerialization.jsonObject(with: JSONEncoder().encode(sent)) as? Row)
        let guests = try need(encoded["members"] as? [Row])
        try check(
            Set(guests[0].keys) == ["provider", "model", "effort", "assignment", "codexAccess", "codexFast", "memberID"]
                && guests[0]["memberID"] as? String == draft.members?[0].id
                && guests[1]["memberID"] as? String == draft.members?[1].id
                && guests[0]["codexAccess"] as? String == "ask", "wire format carries stable guest IDs and excludes local options")
        try check(
            (try disk()).pending.contains(sent) && sent.consultModel != nil && sent.consultEffort != nil,
            "guest snapshot is durable and retains the legacy consultation fields")
        try deliver(ws, ["kind": "problem", "jid": sent.id, "message": "离线测试"])
        ws.editRejected(try need(ws.outbox.first))
        try check(ws.draftMembers.map(\.id) == (draft.members ?? []).map(\.id)
                    && ws.draftMembers.map(\.assignment) == ["看设计", "核对测试"]
                    && ws.draftMembers.last?.options.codexFast == true
                    && ws.draft.text == draft.text && ws.outbox.isEmpty,
                  "editing an unsent draft restores the selected guests and does not dispatch")
        ws.draftMembers = []
        ws.inviteOthers()
        ws.inviteOthers()
        try check(
            ws.draftMembers.map { $0.options.agent } == ws.enabledIDs.filter { $0 != host.agent },
            "all other enabled providers invited once")
        ws.prepareTeam()
        let team = try need(ws.teamDraft)
        try ws.runTeam(team)
        let batch = ws.library.pending.filter { $0.groupID != nil }
        try check(
            !batch.isEmpty && batch.allSatisfy { $0.members == nil && $0.agentPresets == nil && $0.modelCatalog == nil },
            "manual team remains independent")
        ws.select(sid)
        ws.chooseModel("codex-b", for: "codex")
        ws.draft.text = "问问 DeepSeek"
        ws.send()
        let natural = try need(ws.outbox.first)
        try check(
            natural.members == nil && natural.agent == "codex" && natural.agentPresets?.map(\.provider) == ws.enabledIDs
                && natural.agentPresets?.first { $0.provider == "codex" }?.model == "codex-b"
                && natural.agentPresets?.first { $0.provider == "codex" }?.codexAccess == .ask
                && natural.modelCatalog?["codex"] == ["codex-a", "codex-b"] && natural.modelCatalog?["grok"] == nil,
            "manual host switch and enabled routing choices for natural-language collaboration")
    }

    static func checkDraftRoutingCache() throws {
        let cache = DraftRoutingCache()
        let prefix = String(repeating: "普通说明。\n", count: 2048)
        let prompt = prefix + "大家一起上"
        let first = cache.resolve(prompt)
        try check(first.hasText && first.collaborationCue, "Read the collaboration cue in a long draft")
        try check(first === cache.resolve(prompt), "Unrelated streaming updates reuse the text analysis")
        let edited = cache.resolve(prefix + "查看第一行")
        try check(edited !== first && !edited.collaborationCue, "A same-length edit must invalidate the cue")
        let accented = cache.resolve("\u{E9}")
        try check(accented !== cache.resolve("e\u{301}"), "A byte-level edit invalidates the routing revision")
        let trimmed = cache.resolve("  一份草稿\n")
        try check(trimmed.matches("一份草稿") && !trimmed.matches("另一草稿"), "A different hint replaces the match")
        try check(!cache.resolve("\t　\n").hasText, "Whitespace alone does not display a routing hint")
    }

    static func routePreview(_ ws: Workspace) throws {
        try checkDraftRoutingCache()
        for text in [
            "自动协作 Claude Gemini 做分工", "带上 Claude 一起", "大家一起上", "多模型协作完成这个任务",
            "全面优化，由 Claude 作为主力，你们分工", "联合 GPT 和 DeepSeek 完成",
            "优化样例，要求你开128个子agent全面执行", "启动 12 个子智能体",
        ] { try check(Draft(text: text).requestsCollaboration, "Return starts a new turn: " + text) }
        for text in ["优化多模型协作的界面", "配合测试修改代码", "团队协作功能有问题", "解释一下「大家一起上」",
                     "不要开128个子agent", "开128个子agent的入口", "开128个子agent？"] {
            try check(!Draft(text: text).requestsCollaboration, "an ordinary request: " + text)
        }
        let old = try JSONDecoder().decode(Draft.self, from: Data(#"{"text":"旧草稿","attachments":[]}"#.utf8))
        try check(old.solo == nil && old.text == "旧草稿", "drafts saved by 1.10 still open")

        let project = try need(ws.currentProject)
        ws.newConversation(project.id, force: true)
        let sid = try need(ws.library.selected)
        ws.chooseModel("codex-b", for: "codex")
        ws.draft = Draft(text: "大家一起上")
        try check(ws.invitesCollaboration, "Natural-language cue")
        ws.draft.solo = true
        try check(!ws.invitesCollaboration, "Solo suppresses the cached wording")
        ws.draftMembers = [DraftMember(options: ws.options)]
        try check(ws.invitesCollaboration, "Explicit members take precedence over solo")
        ws.draftMembers = []
        try check(!ws.invitesCollaboration, "Removing members restores solo without a text edit")
        ws.draft.solo = nil
        try check(ws.invitesCollaboration, "Removing solo restores the original cue")
        ws.draft = Draft(text: " 把这件事做完 ")
        try check(!ws.invitesCollaboration && ws.visibleRoute == nil, "nothing shown before the engine answers")
        let first = ws.routeSignature
        ws.requestRoute()
        let asked = try need(ws.routeAsked)
        try check(asked.sid == sid && asked.text == "把这件事做完", "preview asks about the trimmed draft")
        func answer(_ ticket: String, _ members: [Row], planning: Bool = true, lead: Any = NSNull()) throws {
            try deliver(
                ws,
                [
                    "kind": "routing", "ticket": ticket,
                    "routing": ["members": members, "planning": planning, "choose": 0, "lead": lead],
                ])
        }
        let guest: Row = [
            "provider": "deepseek", "model": "deepseek-flash", "effort": "", "assignment": "", "enabled": true,
        ]
        let off: Row = ["provider": "grok", "model": "", "effort": "", "assignment": "核对", "enabled": false]
        try answer(Identity.new(), [guest])
        try check(ws.routeHint == nil && ws.routeAsked != nil, "an answer to an older draft is ignored")
        try answer(asked.ticket, [guest, off])
        let hint = try need(ws.visibleRoute)
        try check(
            hint.preview.planning && hint.preview.members.map(\.provider) == ["deepseek", "grok"]
                && hint.preview.members[1].enabled == false && ws.routeAsked == nil && ws.invitesCollaboration,
            "the engine's roster is shown and Return starts a fresh turn")
        ws.draft.text = "把这件事做完，再补测试"
        try check(
            ws.visibleRoute != nil && !ws.invitesCollaboration && ws.routeSignature != first,
            "the previous roster stays visible while typing, without deciding the Return key")
        ws.draft.text = " 把这件事做完 "
        ws.draft.solo = true
        try check(
            !ws.invitesCollaboration && !ws.draft.requestsCollaboration && ws.visibleRoute != nil,
            "the user can keep this message for the host alone and still restore the invitation")
        ws.send()
        let alone = try need(ws.outbox.first)
        let wire = try need(JSONSerialization.jsonObject(with: JSONEncoder().encode(alone)) as? Row)
        try check(
            alone.solo == true && alone.members == nil && wire["solo"] as? Bool == true && ws.draft.solo == nil
                && ws.routeHint == nil && ws.draft.isBlank,
            "solo travels with this one submission only")

        ws.draft.text = "带上大家"
        ws.requestRoute()
        var lead: Row = guest
        lead["assignment"] = ""
        lead.removeValue(forKey: "enabled")
        var core = guest
        core["assignment"] = "担任本轮主力"
        try answer(try need(ws.routeAsked).ticket, [core, off], planning: false, lead: lead)
        try check(ws.visibleRoute?.preview.lead?.provider == "deepseek", "a named lead is offered as the host")
        ws.adoptRoute()
        try check(
            ws.draftMembers.map { $0.options.agent } == ["deepseek"]
                && ws.draftMembers[0].options.model == "deepseek-flash" && ws.draftMembers[0].assignment == "担任本轮主力"
                && ws.visibleRoute == nil && ws.options.agent == "codex",
            "adjusting keeps enabled guests as editable members and drops the switched-off one")
        ws.draftMembers = []
        ws.hostRoute(try need(ws.routeHint?.preview.lead))
        try check(
            ws.options.agent == "deepseek" && ws.options.model == "deepseek-flash" && ws.draft.text == "带上大家",
            "the named lead becomes the host of this conversation and the draft stays")
        ws.draft.text = ""
        ws.requestRoute()
        try check(ws.routeHint == nil && ws.routeAsked == nil, "an empty draft has no preview")
        ws.draft.text = "开8个子agent并行，最后请 DeepSeek 复核"
        ws.requestRoute()
        let firstID = Identity.new(), lastID = Identity.new()
        var worker = guest, reviewer = guest
        worker["memberID"] = firstID
        reviewer["memberID"] = lastID
        reviewer["assignment"] = "只读：复核"
        reviewer["dependencies"] = [firstID]
        try answer(try need(ws.routeAsked).ticket, [worker, reviewer])
        ws.adoptRoute()
        try check(ws.draftMembers.map(\.id) == [firstID, lastID] &&
                  ws.draftMembers.last?.dependencies == [firstID], "Adjusting a preview keeps review dependencies")
        ws.draft = Draft()
        let pool = try JSONDecoder().decode(TeamProposal.self, from: Data(
            #"{"id":"p","members":[],"state":"open","task":"","host":"","docs":["docs/PRD.md"]}"#.utf8))
        try check(pool.isPool && pool.prompt.contains("开始开发"), "written documents start a pool")
        // Two attached documents are enough to preview a task pool.
        let before = ws.routeSignature
        ws.draft.attachments = ["PRD.md", "TODO.md"].map {
            Attachment(id: Identity.new(), kind: "file", name: $0, path: "/tmp/" + $0)
        }
        try check(ws.routeSignature != before, "attachments refresh the preview")
        ws.requestRoute()
        try deliver(ws, [
            "kind": "routing", "ticket": try need(ws.routeAsked).ticket,
            "routing": ["members": [guest, guest], "planning": true, "choose": 0, "swarm": true],
        ])
        try check(ws.visibleRoute?.preview.swarm == true && ws.invitesCollaboration, "the pool is shown before sending")
        ws.draft = Draft()
        try check(ws.visibleRoute == nil, "removing the documents removes the preview")
    }

    static func teamProposal(_ ws: Workspace) async throws {
        let project = try need(ws.currentProject)
        ws.newConversation(project.id, force: true)
        let host = ws.options.agent
        let guests = ws.enabledIDs.filter { $0 != host }
        let stopped = try need(AgentInfo.ids.first { !ws.isEnabled($0) && $0 != host })
        try check(guests.count >= 2, "two enabled guests in this fixture")
        ws.draft.text = "看看这件事怎么拆"
        ws.send()
        let asked = try need(ws.outbox.last)
        try check(asked.autoTeam == nil && asked.proposalSource == nil, "an ordinary message carries neither flag")
        try acknowledge(ws, asked)
        let plain = try need(ws.history.first { $0.jid == asked.jid })
        try check(plain.teamProposal == nil && plain.proposalFrom == nil, "turns without a suggestion still open")

        let ids = [Identity.new(), Identity.new(), Identity.new()]
        func card(_ state: String) throws {
            var row = try need(JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? Row)
            row["teamProposal"] = [
                "id": "p1", "task": "把样例拆开做", "host": "合并后跑检查", "state": state,
                "members": [
                    [
                        "memberID": ids[0], "provider": guests[0], "assignment": "整理接口",
                        "writeScopes": ["甲"], "dependencies": [],
                    ],
                    [
                        "memberID": ids[1], "provider": stopped, "assignment": "补文档",
                        "writeScopes": [], "dependencies": [],
                    ],
                    [
                        "memberID": ids[2], "provider": guests[1], "assignment": "只读：检查界面",
                        "writeScopes": [], "dependencies": [ids[0], ids[1]],
                    ],
                ],
            ] as Row
            try deliver(ws, ["kind": "turn", "turn": row])
        }
        try card("open")
        var turn = try need(ws.history.first { $0.jid == asked.jid })
        let proposal = try need(turn.teamProposal)
        try check(
            proposal.isOpen && proposal.members.map(\.provider) == [guests[0], stopped, guests[1]]
                && proposal.members[2].readOnly && !proposal.members[0].readOnly,
            "the suggestion arrives with its members")
        try check(
            proposal.prompt == "按上一轮提出的分工开始协作，成员完成后由你汇总。\n\n共同目标\n把样例拆开做\n\n你自己承担的部分\n合并后跑检查",
            "the composer gets the wording the engine would use")
        do {
            try await ws.startProposal(turn)
            throw Failure("a switched-off member must stop the one-click start")
        } catch let failure as DispatchFailure {
            try check(failure.localizedDescription.contains("已停用"), "the reason names the switched-off member")
        }

        ws.adjustProposal(turn)
        try check(
            ws.draftMembers.map(\.id) == [ids[0], ids[2]]
                && ws.draftMembers.map { $0.options.agent } == [guests[0], guests[1]]
                && ws.draftMembers[0].writeScopes == ["甲"] && ws.draftMembers[1].dependencies == [ids[0]]
                && ws.draftMembers[1].assignment == "只读：检查界面",
            "adjusting keeps the enabled members, their scopes and the order between them")
        try check(
            ws.draft.text == proposal.prompt && ws.draft.proposalJID == turn.jid && ws.options.agent == host,
            "the shared task is filled in and the host stays")
        ws.draft.text = "按我改过的分工来"
        ws.send()
        let adjusted = try need(ws.outbox.last)
        let wire = try need(JSONSerialization.jsonObject(with: JSONEncoder().encode(adjusted)) as? Row)
        try check(
            adjusted.proposalSource == turn.jid && wire["proposalSource"] as? String == turn.jid
                && adjusted.members?.map(\.memberID) == [ids[0], ids[2]] && adjusted.autoTeam == nil
                && ws.draft.proposalJID == nil && ws.draft.isBlank,
            "the adjusted round tells the engine which suggestion it settles")

        ws.adjustProposal(turn)
        ws.draft.text = "我先自己写的话"
        ws.adjustProposal(turn)
        try check(ws.draft.text == "我先自己写的话", "text the user already typed is kept")
        ws.draftMembers = []
        try check(ws.draft.proposalJID == nil, "without members the draft no longer belongs to the suggestion")
        ws.send()
        try check(ws.outbox.last?.proposalSource == nil, "an unrelated message does not close the card")

        ws.library.autoTeam = true
        ws.draft.text = "再看一件事"
        ws.send()
        try check(ws.outbox.last?.autoTeam == true, "the opted-in sender allows one automatic round")
        ws.draft.text = "只给主持人"
        ws.draft.solo = true
        ws.send()
        try check(ws.outbox.last?.autoTeam == nil, "a message kept for the host alone never starts a team")
        ws.invite(guests[0])
        ws.draft.text = "已经点名成员"
        ws.send()
        try check(ws.outbox.last?.autoTeam == nil, "a round with chosen members needs no automatic start")
        ws.library.autoTeam = nil

        ws.adjustProposal(turn)
        let adjustedDraft = ws.draft
        let previousCount = ws.outbox.count
        try card("started")
        ws.send()
        try check(ws.outbox.count == previousCount && ws.draft == adjustedDraft && !adjustedDraft.isBlank,
                  "a phone start leaves the stale adjusted draft intact without queuing a duplicate")
        ws.draft = Draft()
        turn = try need(ws.history.first { $0.jid == asked.jid })
        ws.adjustProposal(turn)
        try check(ws.draft.isBlank && turn.teamProposal?.isOpen == false, "a started suggestion cannot be adjusted again")
        let saved = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(ws.library))
        try check(saved.autoTeam == nil, "the switch is off unless the user turns it on")
        ws.draft = Draft()
    }

    static func phoneBox() throws {
        // Web Crypto fixtures from the envelope layout in Mobile/bridge.js.
        // Key bytes are 0...31 and the two nonce ranges are 17...28 and 57...68.
        let bytes = Data((0..<32).map { UInt8($0) })
        let secret = PhoneBox.encode(bytes)
        let channel = "630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd"
        let id = "00112233445566778899aabbccddeeff"
        let inbound =
            "ERITFBUWFxgZGhscsr-BzElJKVMH2IRjKd4bjSp0y7uvGp6smyezQJjLaKg8-uOInMoGyM7rauQ9zReNkU6pMBTPy9lYwsj1u7_yjNYhbAaQLsaY6eBH0M_6FJca7g4v"
        let outbound = "OTo7PD0-P0BBQkNEstZ1Fc_6zPgJ-bxZi-tZxWaRqaM7XxjEvnGsnIyfG6i5SO4BbVbna0NEbkJFM-_W4g"
        try check(
            PhoneBox.channel(secret) == channel && PhoneBox.decode(secret) == bytes, "browser channel and base64url")
        let input = try PhoneBox.open(inbound, secret: secret, id: id)
        try check(
            input["path"] as? String == "/state" && (input["body"] as? Row)?["note"] as? String == "离线测试 📘",
            "Web Crypto request parsed")
        let output = try PhoneBox.open(outbound, secret: secret, id: id, direction: "out")
        try check(
            output["status"] as? Int == 200 && (output["body"] as? Row)?["ok"] as? Bool == true,
            "Web Crypto reply parsed")
        let response: Row = ["status": 200, "body": ["title": "回复 📗"]]
        let sealed = try PhoneBox.seal(response, secret: secret, id: id)
        let fresh = try PhoneBox.seal(response, secret: secret, id: id)
        try check(sealed != fresh && !sealed.contains("="), "fresh nonce and unpadded wire")
        let combined = try need(PhoneBox.decode(sealed))
        let clear = try AES.GCM.open(
            AES.GCM.SealedBox(combined: combined), using: SymmetricKey(data: bytes),
            authenticating: Data("minicode1|out|\(channel)|\(id)".utf8))
        try check(try json(JSONSerialization.jsonObject(with: clear)) == json(response), "Mac reply envelope")
        try rejects("wrong direction") { _ = try PhoneBox.open(sealed, secret: secret, id: id) }
        try rejects("wrong key") { _ = try PhoneBox.open(inbound, secret: PhoneBox.random(), id: id) }
        try rejects("wrong id") { _ = try PhoneBox.open(inbound, secret: secret, id: Identity.new()) }
        var damaged = combined
        damaged[damaged.index(before: damaged.endIndex)] ^= 1
        try rejects("damaged packet") {
            _ = try PhoneBox.open(PhoneBox.encode(damaged), secret: secret, id: id, direction: "out")
        }
        try rejects("invalid wire") { _ = try PhoneBox.open("!?", secret: secret, id: id) }
        try rejects("short key") { _ = try PhoneBox.seal(response, secret: "AA", id: id) }
        try check(PhoneBox.channel("AA").isEmpty && PhoneBox.random().count == 43, "pair key lengths")
    }

    static func main() async throws {
        if let argument = CommandLine.arguments.dropFirst().first, let phase = RecoveryPhase(rawValue: argument) {
            try recoveryChild(phase)
            return
        }
        let scratch = fm.temporaryDirectory.appendingPathComponent(
            "MiniCode-agents-\(UUID().uuidString)", isDirectory: true)
        let root = scratch.appendingPathComponent("store", isDirectory: true)
        let project = scratch.appendingPathComponent("第一项目", isDirectory: true)
        let second = scratch.appendingPathComponent("其他项目", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        for folder in [root, project, second] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("fixture".utf8).write(to: project.appendingPathComponent("说明.txt"))
        setenv("MINICODE_HOME", root.path, 1)
        _ = NSApplication.shared
        try check(Identity.root.path == root.path, "temporary library only")
        try checkRecovery(project: project)

        try upgradeAndReopen(project: project)
        let oldID = try legacy(project: project)
        let ws = Workspace()
        ws.ready = true
        ws.library.notifications = false
        defer { ws.close() }
        try migration(ws, oldID)
        try roster(ws)
        try switches(ws)
        let bot = try profiles(ws)
        try team(ws, bot)
        try await mobile(ws, bot, second: second)
        try codexPermissions(ws)
        try conversationModelSwitch(ws)
        try guestAgents(ws)
        try routePreview(ws)
        try await teamProposal(ws)
        try phoneBox()
        try codexAccounts(ws)
        print("Agent client tests passed (\(checks) checks)")
    }
}

extension AgentClientTests {
    enum RecoveryPhase: String {
        case interrupt = "--interrupt-after-send"
        case reopen = "--reopen-after-send"
    }

    // Both children use the disposable store before the regular suite takes its lease.
    // A nonzero sentinel distinguishes the deliberate exit from an early lock refusal.
    static func checkRecovery(project: URL) throws {
        let sid = try legacy(project: project)
        let original = try need(disk().pending.first)
        for stage in [RecoveryPhase.interrupt, .reopen] {
            let child = Process()
            child.executableURL = try need(Bundle.main.executableURL)
            child.arguments = [stage.rawValue]
            child.environment = ["MINICODE_HOME": Identity.root.path]
            try child.run()
            child.waitUntilExit()
            let expected: Int32 = stage == .interrupt ? 73 : 0
            try check(child.terminationReason == .exit && child.terminationStatus == expected,
                      "recovery stage \(stage.rawValue) exited with \(child.terminationStatus)")
        }
        let final = try disk()
        try check(final.pending == [original] && final.tabOrder?.first == sid && final.tabOrder?.count == 3,
                  "only the unacknowledged legacy request survives a clean second exit")
        try check(final.selected == final.tabOrder?.last && final.closedTabs?.isEmpty != false,
                  "reopened draft tab remains selected on disk")
    }

    static func recoveryChild(_ phase: RecoveryPhase) throws {
        try check(Identity.root.deletingLastPathComponent().lastPathComponent.hasPrefix("MiniCode-agents-")
                    && Identity.root.lastPathComponent == "store", "recovery requires a temporary library")
        _ = NSApplication.shared
        let saved = try disk()
        let old = try need(saved.pending.first)
        let ws = Workspace()
        let original = try need(ws.conversation(old.sid))
        try check(original.draft.text == "旧版草稿" && original.draft.attachments.map(\.name) == ["说明.txt"]
                    && ws.library.startDraft == Draft(text: "首页草稿"), "recover drafts without stale imports")
        let unsent = Draft(text: "未发出\n草稿 🌿", attachments: original.draft.attachments)
        if phase == .interrupt {
            ws.ready = true
            ws.trackTab(old.sid)
            ws.newConversation(original.pid, force: true)
            ws.draft = unsent
            ws.closeTab(try need(ws.library.selected))
            ws.newConversation(original.pid, force: true)
            ws.draft = Draft(text: "等待回执", attachments: unsent.attachments)
            ws.send()
            try check(ws.draft.isBlank && ws.outbox.count == 1 && (try disk()) == ws.library,
                      "send commits drafts, tab state and outbox together before returning")
            Darwin._exit(73)  // Skip close(), deferred saves and normal process cleanup.
        }

        let new = try need(saved.pending.last)
        let closed = try need(ws.lastClosedTab)
        try check(ws.library == saved && saved.pending.count == 2 && old.jid != new.jid
                    && new.prompt == "等待回执" && new.attachments == unsent.attachments,
                  "fresh process reads both original job IDs and complete payloads")
        try check(ws.openTabs.map(\.id) == [old.sid, new.sid] && ws.current?.id == new.sid
                    && ws.draft.isBlank && ws.outbox == [new], "restore active tab and scoped outbox")
        for _ in 0..<2 { try acknowledge(ws, new, phase: "queued") }
        try check(!ws.ready && ws.outbox.isEmpty && ws.library.pending == [old],
                  "remove the acknowledged request before ready can resubmit it")
        try deliver(ws, ["kind": "ready"])
        try check(ws.history.map(\.jid) == [new.jid] && ws.queuedCount(in: new.sid) == 1
                    && ws.library.pending == [old], "duplicate startup replay leaves a single queued turn")
        ws.reopenTab()
        try check(ws.current?.id == closed && ws.draft == unsent && ws.openTabs.map(\.id) == [old.sid, new.sid, closed],
                  "restore closed tab with original draft and attachment")
        ws.close()
    }
}

// Observe the concrete send overload in this test target only. The generic
// call still goes through the normal disconnected bridge for every fixture.
extension EngineConnection {
    @MainActor static var upgradePosts: [Submission]?

    @MainActor func post(_ request: Submission) {
        Self.upgradePosts?.append(request)
        func forward<T: Encodable>(_ value: T) { post(value) }
        forward(request)
    }
}

extension AgentClientTests {
    static func upgradeAndReopen(project: URL) throws {
        // Use the legacy 1.0 keys plus later tab and annotation fields, omitting title and routing metadata.
        // No current Library encoder participates in constructing the fixture.
        let sid = try legacy(project: project)
        var record = try need(JSONSerialization.jsonObject(with: Data(contentsOf: Identity.libraryURL)) as? Row)
        let first = try need((record["sessions"] as? [Row])?.first)
        let pid = try need(first["pid"] as? String)
        let running = try need((record["pending"] as? [Row])?.first)
        let jid = try need(running["jid"] as? String)
        let imported = Identity.new()
        let closed = Identity.new()
        let previous = Identity.new()
        let rejected = Identity.new()
        let native = UUID().uuidString.lowercased()
        var source = first
        source["id"] = imported
        source["label"] = "资料归档"
        source["pinned"] = true
        source["draft"] = ["text": "导入后还没发\n📎", "attachments": []] as Row
        source["imported"] =
            [
                "source": "claude", "native": native, "count": 2, "partial": false, "hasAssistant": true,
            ] as Row
        var inactive = first
        inactive["id"] = closed
        inactive["label"] = "已关标签"
        inactive["unread"] = true
        var failed = running
        failed["jid"] = rejected
        failed["sid"] = closed
        failed["rejection"] = "旧任务未发出"
        record["sessions"] = [first, source, inactive]
        record["tabOrder"] = [imported, sid]
        record["closedTabs"] = [closed]
        record["pending"] = [running, failed]
        let note: Row = [
            "id": ["file": "说明.txt", "location": ["new": 7]] as Row,
            "excerpt": "› +旧行内容", "message": "保留注释",
        ]
        record["savedReviews"] = ["batches": [previous: [note]]]
        let page: Row = [
            "id": UUID().uuidString, "page": "index.html", "selector": "#title", "text": "标题",
            "style": "font-size: 12px", "includeStyle": false, "message": "增大字号",
        ]
        record["webNotes"] = [pid: [page]]
        try json(record).write(to: Identity.libraryURL)
        let folder = Identity.root.appendingPathComponent("Imported")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let snapshot = folder.appendingPathComponent(imported + ".json")
        let transcript: Row = [
            "source": "claude", "native": native,
            "messages": [["role": "user", "text": "旧问题"], ["role": "assistant", "text": "旧答案 📖"]],
        ]
        let original = try json(transcript)
        try original.write(to: snapshot)
        defer { try? fm.removeItem(at: snapshot) }

        // A previous reply and an already accepted job are replayed before ready.
        var prior = running
        let fields: Row = [
            "jid": previous, "mode": "edit", "prompt": "检查旧说明", "started": 11, "accepted": 12, "ended": 13,
            "phase": "done", "error": "", "liveModel": "", "native": "local-only-native",
            "blocks": [["id": "m/0", "kind": "text", "body": "往期正文", "name": "", "state": "ok", "detail": ""]],
            "files": [["path": "说明.txt", "kind": "modified", "plus": 1, "minus": 1, "binary": false] as Row],
            "conflicts": [], "written": [], "merge": "preview", "mergeError": "", "branch": "",
            "fileCount": 1, "byteCount": 8, "inputTokens": 1, "outputTokens": 2, "cachedTokens": 0,
            "writeTokens": 0, "duration": 10, "steps": 1,
        ]
        prior.merge(fields) { _, new in new }
        EngineConnection.upgradePosts = []
        defer { EngineConnection.upgradePosts = nil }
        func launch(_ reopening: Bool) throws {
            let ws = Workspace()
            defer { ws.close() }
            let pending = try need(ws.library.pending.first { $0.jid == rejected })
            try check(pending.sid == closed && pending.rejection == "旧任务未发出", "rejected task retained")
            try check(ws.outbox.map(\.id) == (reopening ? [] : [jid]), "durable outbox across upgrade")
            let active = try JSONDecoder().decode(Submission.self, from: json(running))
            try deliver(ws, ["kind": "turn", "turn": prior])
            try acknowledge(ws, active, phase: "run")
            try acknowledge(ws, active, phase: "run")
            try check(!ws.ready && ws.library.pending == [pending], "ack reconciled before ready")
            try deliver(ws, ["kind": "ready"])
            try deliver(ws, ["kind": "ready"])
            try check(ws.current?.id == sid && ws.currentProject?.id == pid, "selected project and conversation")
            try check(ws.library.sessions.map(\.id) == [sid, imported, closed], "upgrade session identity and order")
            try check(ws.openTabs.map(\.id) == [imported, sid] && ws.library.closedTabs == [closed], "restored tabs")
            try check(ws.openTabs.first?.pinned == true && ws.conversation(closed)?.unread == true, "tab metadata")
            try check(ws.current?.label == "历史会话" && ws.options.model == "claude-sonnet-5-6", "legacy title and model")
            try check(ws.draft.text == "旧版草稿" && ws.draft.attachments.map(\.name) == ["说明.txt"], "draft attachment")
            try check(
                ws.openTabs.first?.draft.text == "导入后还没发\n📎" && ws.library.startDraft == Draft(text: "首页草稿"),
                "independent imported and home drafts")
            let origin = try need(ws.conversation(imported)?.imported)
            let messages = try ImportedTranscript.read(root: Identity.root, sid: imported, origin: origin)
            try check(
                messages.map(\.role) == [.user, .assistant] && messages.map(\.text) == ["旧问题", "旧答案 📖"],
                "original imported turns")
            try check(
                ws.history.map(\.id) == [previous, jid] && ws.history.first?.blocks.first?.body == "往期正文",
                "old history replayed exactly once")
            try check(
                ws.active.map(\.id) == [jid] && ws.currentRunning?.started == 33 && ws.currentRunning?.accepted == 34,
                "original active job and acceptance")
            let review = try need(ws.library.reviewNotes[previous].first)
            try check(
                review.id.file == ws.history.first?.files.first?.path && review.id.location.new == 7
                    && review.excerpt == "› +旧行内容" && review.message == "保留注释" && ws.library.reviewNotes[jid].isEmpty,
                "review remains on its original reply")
            let web = try need(ws.library.webNotes?[pid]?.first)
            try check(
                web.page == "index.html" && web.selector == "#title" && web.message == "增大字号" && !web.includeStyle,
                "web annotation keeps project binding and preferences")
            if reopening {
                try acknowledge(ws, active)
                try check(
                    ws.active.isEmpty && ws.history.map(\.id) == [previous, jid], "recovered job finished in place")
            }
            try check(ws.save() && (try disk()) == ws.library && ws.library.pending == [pending], "durable upgrade")
            try check(try Data(contentsOf: snapshot) == original, "imported history remains byte-identical")
            try check(EngineConnection.upgradePosts == [], "no submission during upgrade, replay or reconnect")
            if reopening {
                // Positive control: a genuinely unacknowledged item must reach the observer.
                var unseen = active
                unseen.jid = Identity.new()
                ws.library.pending.append(unseen)
                try deliver(ws, ["kind": "ready"])
                try check(EngineConnection.upgradePosts == [unseen], "only unseen work is sent")
                ws.library.pending.removeAll { $0.jid == unseen.jid }
            }
        }
        try launch(false)
        try launch(true)
        try check(EngineConnection.upgradePosts?.count == 1, "closing did not resubmit any work")
    }
}

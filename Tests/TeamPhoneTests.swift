import AppKit
import Foundation

/// Exercise the Mac end of the phone protocol without starting the engine or a relay.
@main @MainActor
private enum TeamPhoneTests {
    typealias Row = [String: Any]

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-team-phone-\(UUID())")
        let project = root.appendingPathComponent("Sample")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("State").path, 1)
        _ = NSApplication.shared
        let ws = Workspace()
        defer { ws.close() }
        ws.ready = true
        ws.library.notifications = false
        ws.openProject(project)
        let pid = ws.current!.pid
        let device = Identity.new()
        ws.library.disabledAgents = []
        for provider in ["codex", "deepseek"] {
            let models = ["alpha", "beta"].map { ModelChoice(id: $0, alias: "", title: $0, efforts: ["high"]) }
            ws.localAgents[provider] = AgentInfo(
                id: provider, title: provider, available: true, version: "", message: "", models: models, defaultModel: "alpha")
        }
        let standard = Options(mode: .agent, model: "alpha", effort: "", auto: true, provider: "codex")
        ws.library.agentPreferences = ["codex": standard]
        var bot = BotProfile(name: "评审", instruction: "PRIVATE_ROLE", memory: "PRIVATE_NOTE", options: standard)
        ws.saveBot(bot)
        let other = BotProfile(name: "新评审", options: standard)
        ws.saveBot(other)
        var lead = ws.teamLead(for: ws.botOptions(bot))
        lead.options.model = "beta"
        lead.options.effort = "high"
        let first = Recipient(options: Options(mode: .ask, model: "", effort: "", provider: "deepseek"))
        let second = Recipient(options: standard)
        ws.library.cachedModels = [ModelChoice(id: "model-a", alias: "default", title: "示例", efforts: [])]
        let third = Recipient(options: Options(mode: .ask, model: "", effort: ""))
        precondition(ws.saveTeamPreset(name: "评议", members: [first, second, third, lead], flow: .synthesis))
        let presetID = ws.teamPresets.last!.id

        func get(_ path: String) async throws -> Row {
            let result = try await ws.mobile(method: "GET", path: path, body: [:], device: device)
            let json = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
            precondition(!json.contains("PRIVATE_") && !json.contains(project.path))
            return result
        }
        func reference() async throws -> [String: String] {
            let state = try await get("/state")
            let row = (state["teamPresets"] as! [Row]).first { $0["id"] as? String == presetID }!
            return ["id": presetID, "revision": row["revision"] as! String]
        }
        func request(_ ref: [String: String]) -> Row {
            ["pid": pid, "sid": "", "prompt": "评议", "requestID": Identity.new(), "teamPreset": ref,
                "targets": [Row](), "auto": false]
        }
        func post(_ body: Row) async throws -> Row {
            try await ws.mobile(method: "POST", path: "/send", body: body, device: device)
        }
        func rejects(_ body: Row) async throws {
            let before = ws.library
            do {
                _ = try await post(body)
                preconditionFailure("Accepted a stale selection")
            } catch is DispatchFailure { precondition(ws.library == before) }
        }
        func changesRevision(line: Int = #line, _ mutate: () -> Void) async throws {
            let before = try await reference()
            mutate()
            let after = try await reference()
            precondition(before != after, "Revision did not change for mutation on line \(line)")
            try await rejects(request(before))
        }
        try await changesRevision { bot.name = "新评审"; ws.saveBot(bot) }
        try await changesRevision { bot.instruction += "_2"; ws.saveBot(bot) }
        try await changesRevision { bot.memory += "_2"; ws.saveBot(bot) }
        try await changesRevision { ws.localAgents["deepseek"]!.defaultModel = "beta" }
        try await changesRevision { ws.library.cachedModels![0].id = "model-b" }
        try await changesRevision { ws.library.defaults.codexAccess = .ask }
        try await changesRevision { ws.library.agentPreferences!["codex"]!.effort = "high" }
        try await changesRevision { ws.library.agentPreferences!["codex"]!.model = "" }
        try await changesRevision { ws.localAgents["codex"]!.defaultModel = "beta" }
        try await changesRevision { ws.localAgents["codex"]!.models[1].efforts = [] }

        let body = try await request(reference())
        let receipt = try await post(body)
        let sids = receipt["sids"] as! [String]
        let jobs = ws.library.pending
        let summary = jobs.last!
        precondition(sids == jobs.map(\.sid) && Set(sids).count == 4)
        precondition(jobs.map(\.model) == ["beta", "alpha", "", "beta"])
        precondition(jobs[0].consultModel == "" && jobs[0].consultEffort == "")
        precondition(summary.instruction?.contains("PRIVATE_NOTE_2") == true && summary.effort == "")
        precondition(summary.teamInputs == jobs.dropLast().map(\.jid) && summary.codexAccess == .ask)
        ws.localAgents["deepseek"]!.defaultModel = "alpha"
        let replay = try await post(body)
        precondition(replay["sids"] as? [String] == sids && ws.library.pending == jobs)

        let detail = try await get("/session?id=" + summary.sid)
        let session = detail["session"] as! Row
        func follow(_ target: Row, sid: String? = nil) -> Row {
            ["pid": pid, "sid": sid ?? summary.sid, "requestID": Identity.new(), "prompt": "继续", "targets": [target], "auto": true]
        }
        let profile: Row = ["provider": "codex", "botID": bot.id, "mode": "agent", "model": "alpha", "effort": "", "auto": true]
        try await rejects(follow(profile))
        func checkFollow(_ target: Row) async throws {
            _ = try await post(follow(target))
            let next = ws.library.pending.last!
            precondition(next.sid == summary.sid && next.botID == bot.id && next.model == "beta")
            precondition(next.mode == .ask && !next.auto && next.assignment == nil && next.teamFlow == nil)
        }
        try await checkFollow(["botID": bot.id])
        let completed = Turn(
            jid: summary.id, sid: summary.sid, project: summary.project, prompt: summary.prompt, model: summary.model,
            effort: summary.effort, mode: summary.mode, auto: summary.auto, attachments: [], started: 1, accepted: 1,
            ended: 2, phase: "done", error: "", blocks: [], liveModel: "", native: "", files: [], conflicts: [],
            written: [], merge: "none", mergeError: "", branch: "", fileCount: 0, byteCount: 0, inputTokens: 0,
            outputTokens: 0, cachedTokens: 0, writeTokens: 0, duration: 0, steps: 0, provider: summary.provider,
            botID: bot.id, groupID: summary.groupID, teamFlow: summary.teamFlow, teamInputs: summary.teamInputs)
        ws.receive(Event(kind: "turn", turn: completed))
        precondition(!ws.library.pending.contains(summary))
        let history = try await get("/session?id=" + summary.sid)
        let restored = history["session"] as! Row
        precondition(restored["groupID"] as? String == summary.groupID)
        try await checkFollow(restored)
        var replacement = profile
        replacement["botID"] = other.id
        _ = try await post(follow(replacement))
        let changed = ws.library.pending.last!
        precondition(changed.botID == other.id && changed.mode == .agent && changed.auto && changed.model == "alpha")

        // Ordinary Bot conversations still validate the active profile, even if the Mac's local options differ.
        let single = try await post(follow(profile, sid: ""))
        let solo = (single["sids"] as! [String])[0]
        let index = ws.library.sessions.firstIndex { $0.id == solo }!
        ws.library.sessions[index].options = lead.options
        try await rejects(follow(session, sid: solo))
        _ = try await post(follow(profile, sid: solo))
        precondition(ws.library.pending.last?.model == standard.model && ws.library.pending.last?.auto == standard.auto)
        try hostedTurns(ws, pid: pid, example: completed, bot: bot)
        print("Team phone tests passed: templates, Bot settings, collaboration, steering and retries")
    }

    static func hostedTurns(_ ws: Workspace, pid: String, example: Turn, bot: BotProfile) throws {
        ws.options.codexAccess = .full
        ws.draft = Draft(text: "电脑里的另一条消息", members: [DraftMember(options: Options(), assignment: "仅限电脑")])
        let desktop = ws.current!
        let host = Recipient(options: Options(mode: .ask, model: "beta", effort: "high", provider: "deepseek"))
        let guests = ["alpha", "beta"].map {
            Recipient(options: Options(model: $0, effort: "high", provider: "codex"), assignment: " 核对 \($0) ")
        }
        let receipt = try ws.dispatch(
            content: Draft(text: "问问 GPT"), pid: pid, sid: nil, recipients: [host], phone: true)
        let job = ws.library.pending.last!
        precondition(receipt.sids == [job.sid] && receipt.jids == [job.jid] && job.members == nil)
        precondition(job.agentPresets?.map(\.provider) == ws.enabledIDs)
        precondition(job.agentPresets?.first { $0.provider == "codex" }?.codexAccess == .ask)
        precondition(job.agentPresets?.first { $0.provider == "deepseek" }?.model == "beta")
        precondition(job.modelCatalog?["codex"] == ["alpha", "beta"])

        let index = ws.library.sessions.firstIndex { $0.id == job.sid }!
        ws.library.sessions[index].options.codexAccess = .auto
        let chosen = try ws.dispatch(
            content: Draft(text: "一起检查"), pid: pid, sid: job.sid, recipients: [host],
            phone: true, collaborators: guests)
        let next = ws.library.pending.last!
        precondition(chosen.sids == [job.sid] && next.mode == .ask && next.groupID == nil)
        precondition(next.members == [
            AgentMember(provider: "codex", model: "alpha", effort: "high", assignment: "核对 alpha", codexAccess: .auto),
            AgentMember(provider: "codex", model: "beta", effort: "", assignment: "核对 beta", codexAccess: .auto),
        ])
        let relay = try ws.dispatch(
            content: Draft(text: "按顺序检查"), pid: pid, sid: nil, recipients: guests, flow: .relay, phone: true)
        let steps = ws.library.pending.suffix(2)
        precondition(relay.sids == steps.map(\.sid) && steps.last?.teamInputs == [steps.first!.jid])
        precondition(steps.allSatisfy { $0.members == nil && $0.agentPresets == nil && $0.modelCatalog == nil })

        func rejected(_ send: () throws -> PhoneReceipt) {
            let before = ws.library
            do {
                _ = try send()
                preconditionFailure("Unexpected phone dispatch")
            } catch {
                precondition(error is DispatchFailure && ws.library == before)
            }
        }
        var stale = guests[0]
        stale.options.model = "missing"
        rejected {
            try ws.dispatch(
                content: Draft(text: "协作"), pid: "scratch", sid: nil, recipients: [host],
                requestID: Identity.new(), phone: true, collaborators: [stale])
        }
        rejected {
            try ws.dispatch(
                content: Draft(text: "多人"), pid: pid, sid: nil, recipients: guests,
                phone: true, collaborators: [host])
        }

        var active = example
        active.jid = job.jid
        active.sid = job.sid
        active.provider = job.provider
        active.model = job.model
        active.botID = nil
        active.groupID = nil
        active.teamFlow = nil
        active.teamInputs = nil
        active.phase = "run"
        active.canSteer = true
        ws.receive(Event(kind: "turn", turn: active))
        precondition(ws.phoneActiveTurn(job.sid)?.jid == job.jid && ws.currentRunning == nil)

        func steer(
            _ text: String = "补充一条", target: Recipient? = nil, extra: [Recipient] = [],
            sid: String? = nil, id: String? = nil
        ) throws -> PhoneReceipt {
            try ws.dispatch(
                content: Draft(text: text), pid: pid, sid: sid ?? job.sid, recipients: [target ?? host],
                requestID: id ?? Identity.new(), phone: true, collaborators: extra, steerTo: job.jid)
        }
        rejected { try steer("问问 GPT") }
        rejected { try steer(extra: guests) }
        rejected { try steer(sid: desktop.id) }
        var different = host
        different.options.model = ""
        rejected { try steer(target: different) }  // The default resolves to alpha, not beta.
        let twin = BotProfile(name: "助手", options: host.options)
        ws.bots.append(twin)
        rejected { try steer(target: Recipient(options: ws.botOptions(twin))) }
        active.canSteer = false
        ws.receive(Event(kind: "turn", turn: active))
        rejected { try steer() }
        active.canSteer = true
        ws.receive(Event(kind: "turn", turn: active))
        ws.library.sessions[index].options = ws.botOptions(bot)  // A different model is selected for the next turn.
        let requestID = Identity.new()
        let sent = try steer(id: requestID)
        let message = ws.library.pending.last!
        precondition(message.steerTo == job.jid && message.jid != job.jid && message.sid == job.sid)
        precondition(ws.library.sessions[index].options == ws.botOptions(bot))
        let saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(saved.pending.last == message && saved.mobileReceipts?[requestID] == sent)
        active.phase = "done"
        active.blocks = [Step(id: message.id, kind: "steer", body: message.prompt, name: "", state: "sent", detail: "")]
        ws.receive(Event(kind: "turn", turn: active))
        precondition(ws.phoneActiveTurn(job.sid) == nil && !ws.library.pending.contains(message))
        rejected { try steer() }
        let before = ws.library
        let replay = try steer(id: requestID)
        precondition(replay == sent && ws.library == before && ws.current == desktop)
    }
}

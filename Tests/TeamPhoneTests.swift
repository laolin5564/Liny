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
        let initialStatus = try await get("/state")
        let providerTag = initialStatus["providersTag"] as! String
        precondition(providerTag.count == 32 && !(initialStatus["providers"] as! [Row]).isEmpty)
        let sameStatus = try await get("/state?knownProviders=" + providerTag)
        precondition(sameStatus["providersUnchanged"] as? Bool == true && (sameStatus["providers"] as! [Row]).isEmpty)
        precondition(sameStatus["teamPresets"] != nil)
        let originalTitle = ws.localAgents["codex"]!.title
        ws.localAgents["codex"]?.title = "更新后的客户端"
        let changedStatus = try await get("/state?knownProviders=" + providerTag)
        precondition(changedStatus["providersTag"] as? String != providerTag)
        precondition((changedStatus["providers"] as! [Row]).contains { $0["title"] as? String == "更新后的客户端" })
        ws.localAgents["codex"]?.title = originalTitle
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
        precondition(initialStatus["receiptLookup"] as? Bool == true)
        let lookup = "/receipt?id=" + (body["requestID"] as! String)
        let checked = try await get(lookup)
        precondition(checked["found"] as? Bool == true && checked["sids"] as? [String] == sids)
        precondition(checked["jids"] as? [String] == jobs.map(\.jid))
        let unknown = try await get("/receipt?id=" + Identity.new())
        let otherDevice = try await ws.mobile(method: "GET", path: lookup, body: [:], device: Identity.new())
        precondition(otherDevice["found"] as? Bool == false && otherDevice["sids"] == nil)
        precondition(unknown["found"] as? Bool == false && unknown["sids"] == nil && ws.library.pending == jobs)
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
        let listed = try await get("/state?knownProviders=" + providerTag)
        let listedMember = (listed["sessions"] as! [Row]).first { $0["id"] as? String == summary.sid }!
        precondition(listedMember["lastTurnID"] as? String == completed.id)
        precondition(listedMember["lastPhase"] as? String == "done")
        precondition(listedMember["activeID"] as? String == ws.library.pending.last?.id)
        let history = try await get("/session?id=" + summary.sid)
        let restored = history["session"] as! Row
        precondition(restored["groupID"] as? String == summary.groupID)
        precondition(restored["lastTurnID"] as? String == completed.id)
        precondition(restored["lastPhase"] as? String == "done")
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
        try await phoneImages(ws, pid: pid, device: device, bot: profile)
        try await phoneMergeResults(ws, example: completed, device: device)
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
            AgentMember(provider: "codex", model: "alpha", effort: "high", assignment: "核对 alpha", codexAccess: .auto, codexFast: false),
            AgentMember(provider: "codex", model: "beta", effort: "", assignment: "核对 beta", codexAccess: .auto, codexFast: false),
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


private extension TeamPhoneTests {
    static func phoneImages(_ ws: Workspace, pid: String, device: String, bot: Row) async throws {
        let state = try await ws.mobile(method: "GET", path: "/state", body: [:], device: device)
        precondition(state["imageSend"] as? Bool == true && state["imageMaxBytes"] as? Int == 4_194_304)
        let cached = try await ws.mobile(
            method: "GET", path: "/state?knownProviders=" + (state["providersTag"] as! String), body: [:], device: device)
        precondition(cached["providersUnchanged"] as? Bool == true && cached["imageSend"] as? Bool == true)
        // Two synthetic one-pixel PNGs, in standard and URL-safe base64.
        let red = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        let green = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNg-M8AAAICAQB7CYF4AAAAAElFTkSuQmCC"
        let target: Row = ["provider": "codex", "mode": "ask", "model": "alpha"]
        let images = [["data": red, "name": "../红.png"], ["data": green, "name": "绿.png"]]
        let upload: Row = [
            "requestID": Identity.new(), "pid": pid, "sid": "", "prompt": "请分工看图", "auto": false,
            "targets": [target], "images": images,
        ]
        func files() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: Identity.media.path))
        }
        func rejected(_ changes: Row, route: String = "/send-images", current: Bool = true) async throws {
            let initial = ws.library
            let media = try files()
            let request = upload.merging(changes) { _, new in new }
            do {
                _ = try await ws.mobile(method: "POST", path: route, body: request, device: device) { current }
                preconditionFailure("Accepted invalid image submission")
            } catch is DispatchFailure {
                let after = try files()
                precondition(ws.library == initial && media == after)
            }
        }
        for path in ["/send", "/compose", "/work"] { try await rejected([:], route: path) }
        try await rejected(["images": [Row]()])
        try await rejected(["images": [images[0], ["data": "iVBORw0KGgo="]]])
        try await rejected(["images": [images[0], ["data": String(repeating: "A", count: 5_592_408)]]])
        try await rejected(["targets": [["provider": "grok", "mode": "ask"]]])
        try await rejected(["targets": [target, bot]])
        try await rejected(["steerTo": Identity.new()])
        try await rejected(["sessionRefs": [Row]()])
        try await rejected(["sid": Identity.new()])
        try await rejected([:], current: false)

        let initial = ws.library.pending.count
        let before = try files()
        let desktop = ws.current
        let first = Task { @MainActor in
            try await ws.mobile(method: "POST", path: "/send-images", body: upload, device: device)
        }
        let second = try await ws.mobile(method: "POST", path: "/send-images", body: upload, device: device)
        let original = try await first.value
        let job = ws.library.pending.last!
        let after = try files()
        precondition(original["jids"] as? [String] == [job.id] && second["jids"] as? [String] == [job.id])
        precondition(ws.library.pending.count == initial + 1 && ws.current == desktop)
        precondition(job.prompt == "请分工看图" && job.solo == true && job.members == nil)
        precondition(job.attachments.map(\.name) == ["红.png", "绿.png"] && job.attachments.allSatisfy(\.isImage))
        precondition(after.subtracting(before) == Set(job.attachments.map { $0.url.lastPathComponent }))
        let bytes = try job.attachments.map { try Data(contentsOf: $0.url) }
        precondition(bytes == [PhoneBox.decode(red)!, PhoneBox.decode(green)!])
        let saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        let key = device + "/" + (upload["requestID"] as! String)
        precondition(saved.pending.last == job && saved.mobileReceipts?[key]?.imageSignature != nil)
        try await rejected(["images": [images[1], images[0]]])
        var text = upload
        text["images"] = nil
        do {
            _ = try await ws.mobile(method: "POST", path: "/send", body: text, device: device)
            preconditionFailure("Image receipt incorrectly reused for a text send")
        } catch is DispatchFailure {}
        let detail = try await ws.mobile(method: "GET", path: "/session?id=" + job.sid, body: [:], device: device)
        let row = (detail["turns"] as! [Row]).last!
        precondition(row["imageCount"] as? Int == 2 && row["attachments"] == nil && row["images"] == nil)
        var follow = upload
        follow["requestID"] = Identity.new()
        follow["sid"] = job.sid
        follow["prompt"] = ""
        follow["targets"] = [bot]
        _ = try await ws.mobile(method: "POST", path: "/send-images", body: follow, device: device)
        let queued = ws.library.pending.last!
        precondition(queued.sid == job.sid && queued.botID == bot["botID"] as? String)
        precondition(queued.attachments.count == 2 && queued.prompt.isEmpty && queued.id != job.id)
    }
}

private extension TeamPhoneTests {
    static func phoneMergeResults(_ ws: Workspace, example: Turn, device: String) async throws {
        var candidate = example
        candidate.sid = Identity.new()
        candidate.jid = Identity.new()
        candidate.groupID = nil
        candidate.teamFlow = nil
        candidate.teamInputs = nil
        candidate.files = ["a/说明", "b/说明", "c/说明"].map {
            Change(path: $0, kind: "modified", plus: 1, minus: 1, binary: false)
        }
        candidate.merge = "partial"
        candidate.written = ["a/说明"]
        candidate.conflicts = ["b/说明"]
        candidate.pendingPaths = ["b/说明"]
        candidate.mergeError = "两处修改重叠"
        ws.receive(Event(kind: "turn", turn: candidate))
        var later = example
        later.sid = candidate.sid
        later.jid = Identity.new()
        later.started = 3
        later.ended = 4
        later.groupID = nil
        later.teamFlow = nil
        later.teamInputs = nil
        ws.receive(Event(kind: "turn", turn: later))
        let sid = candidate.sid
        func load(_ hints: String = "", endpoint: String = "/session") async throws -> Row {
            try await ws.mobile(
                method: "GET", path: endpoint + "?id=" + sid + "&details=1" + hints, body: [:], device: device)
        }
        let first = try await load()
        let partial = (first["turns"] as! [Row])[0]
        let target = partial["reviewTarget"] as! Row
        precondition(target["provider"] as? String == candidate.agent && target["model"] as? String == candidate.model)
        precondition(target["botID"] as? String == (candidate.botID ?? ""))
        precondition(target["mode"] as? String == candidate.mode.rawValue && target["effort"] as? String == candidate.effort)
        precondition(partial["id"] as? String == candidate.id && partial["merge"] as? String == "partial")
        precondition(partial["written"] as? [String] == ["a/说明"] && partial["conflicts"] as? [String] == ["b/说明"])
        precondition(partial["pendingPaths"] as? [String] == ["b/说明"])
        precondition(partial["mergeError"] as? String == candidate.mergeError)
        precondition(partial["canApply"] as? Bool == true && partial["canUndo"] as? Bool == true)
        let hints = "&knownTurns=" + (first["turnsTag"] as! String) + "&knownPrefix=" + (first["prefixTag"] as! String)
        let preview = try await load(endpoint: "/sources")
        precondition((preview["turns"] as! [Row])[0]["written"] == nil)
        precondition((preview["turns"] as! [Row])[0]["reviewTarget"] == nil)
        ws.localOps[candidate.id] = "undo"
        let busy = try await load(hints)
        let active = (busy["turns"] as! [Row])[0]
        precondition(active["localOp"] as? String == "undo" && active["written"] == nil)
        precondition(active["canApply"] as? Bool == false && active["canUndo"] as? Bool == false)
        ws.localOps[candidate.id] = nil
        // A change in only the earlier paths also invalidates the cached prefix.
        candidate.conflicts = ["c/说明"]
        candidate.pendingPaths = ["c/说明"]
        ws.receive(Event(kind: "turn", turn: candidate))
        let next = try await load(hints)
        let changed = (next["turns"] as! [Row])[0]
        precondition(changed["conflicts"] as? [String] == ["c/说明"])
        precondition(changed["pendingPaths"] as? [String] == ["c/说明"])
        candidate.merge = "undoConflict"
        candidate.conflicts = ["a/说明"]
        candidate.pendingPaths = nil
        ws.receive(Event(kind: "turn", turn: candidate))
        let blocked = try await load()
        let retry = (blocked["turns"] as! [Row])[0]
        precondition(retry["merge"] as? String == "undoConflict" && retry["pendingPaths"] == nil)
        precondition(retry["canApply"] as? Bool == false && retry["canUndo"] as? Bool == true)
        candidate.merge = "applied"
        candidate.written = []
        candidate.conflicts = []
        candidate.mergeError = ""
        ws.receive(Event(kind: "turn", turn: candidate))
        let inconsistent = try await load()
        let uncertain = (inconsistent["turns"] as! [Row])[0]
        precondition(uncertain["merge"] == nil && uncertain["written"] == nil)
        precondition(uncertain["status"] as? String == "文件结果待核对")
    }
}

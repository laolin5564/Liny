import AppKit
import Foundation
import NativePeer

@main @MainActor
enum DesktopPeer {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("QA").path, 1)
        _ = NSApplication.shared
        let ws = Workspace()
        // No engine boot or external relay. All work stays in this temporary outbox.
        ws.ready = true
        // The live trial uses the engine. This protocol-only fixture acknowledges
        // just the expected legacy approval after it entered the reply queue.
        let receipt = Task { @MainActor in
            while !Task.isCancelled {
                if let ticket = ws.pendingAnswers.keys.first {
                    ws.receive(Event(kind: "answerReceipt", ticket: ticket))
                    return
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        defer { receipt.cancel() }
        ws.library.notifications = false
        // Two folders may share a display name. The phone must route by project ID,
        // even when the Mac is editing a different project with that same name.
        func register(_ path: String) throws -> String {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return ws.register(url.resolvingSymlinksInPath().path)
        }
        let desktop = try register("Desktop/Sample")
        let mobile = try register("Phone/Sample")
        let empty = try register("Empty")
        let sample = root.appendingPathComponent("Phone/Sample/.liny")
        let template = sample.appendingPathComponent("prompts/phone-review.md")
        let skill = sample.appendingPathComponent("skills/phone-triage/SKILL.md")
        for file in [template, skill] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try "---\ndescription: 检查界面\nargument-hint: 文件名\n---\n检查 $1 和 $2"
            .write(to: template, atomically: true, encoding: .utf8)
        try "先核对复现步骤。".write(to: skill, atomically: true, encoding: .utf8)
        ws.newConversation(desktop)
        ws.draft.text = "桌面草稿"
        let scratch = try ws.scratch()
        ws.library.sessions += [
            Conversation(pid: mobile, label: "检查排版", unread: true),
            Conversation(pid: mobile, label: "补充测试", unread: true),
            Conversation(pid: desktop, label: "检查排版", unread: true),
            Conversation(pid: scratch.id, label: "随手记录", unread: true),
        ]
        // A completed follow-up does not resolve a change from an earlier turn.
        let sid = ws.library.sessions.first { $0.pid == mobile && $0.label == "检查排版" }!.id
        let review = Turn(
            jid: Identity.new(), sid: sid, project: ws.project(mobile)!.path, prompt: "调整间距",
            model: "", effort: "", mode: .edit, auto: false, attachments: [],
            started: 10, accepted: 11, ended: 12, phase: "done", error: "", blocks: [], liveModel: "", native: "",
            files: [Change(path: "Example.swift", kind: "modified", plus: 1, minus: 1, binary: false)],
            conflicts: [], written: [], merge: "preview", mergeError: "", branch: "", fileCount: 1, byteCount: 1,
            inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0, duration: 0, steps: 0)
        var answer = review
        answer.jid = Identity.new()
        answer.started = 20
        answer.ended = 22
        answer.files = []
        answer.merge = "none"
        answer.prompt = "解释原因"
        ws.receive(Event(kind: "turn", turn: review))
        ws.receive(Event(kind: "turn", turn: answer))
        ws.receive(Event(kind: "journal", sid: sid,
                         journal: SessionJournal(summary: "示例进展", sources: [review.id, answer.id])))
        let config = RelayConfiguration(
            address: "https://relay.example.test:9843", secret: PhoneBox.random(), enabled: true, devices: [])
        try JSONEncoder().encode(config).write(to: Identity.root.appendingPathComponent("PhoneLink.json"))
        ws.phone.start(workspace: ws)
        ws.phone.issueCode()
        ws.phone.stop()  // Cancel both main-actor polling tasks before the first suspension.
        var observedDevice = false
        try await verifyNativePeer(
            link: ws.phone.link, desktop: desktop, mobile: mobile, empty: empty,
            simulate: { active, queued, hosted, failed in
                try await simulateTurns(
                    ws, template: answer, active: active, queued: queued, hosted: hosted, failed: failed)
            },
            settleReview: { jid, inputs, outcome in
                settleReview(ws, template: answer, jid: jid, inputs: inputs, outcome: outcome)
            }
        ) { bytes in
            let call = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
            guard let reply = await ws.phone.process(call) else { throw DispatchFailure("Mac 未识别原生请求") }
            if let channel = call["channel"] as? String, ws.phone.devices.contains(where: { $0.id == channel }) {
                precondition(ws.phone.lastSeen[channel] != nil)
                observedDevice = true
            }
            return try JSONSerialization.data(withJSONObject: reply)
        }
        let pending = ws.library.pending
        precondition(pending.count == 9 && ws.draft.text == "桌面草稿")
        let goal = pending.first { $0.goalCommand != nil }!
        precondition(goal.goalCommand == "test -f Example.swift" && goal.sessionRefs?.first?.path == "Example.swift")
        precondition(goal.sessionRefs?.first?.jid == review.id && goal.sessionRefs?.first?.excerpt == nil)
        let crew = goal.members!
        precondition(crew.count == 2 && crew[0].memberID != crew[1].memberID)
        precondition(crew[1].dependencies == [crew[0].memberID!] && crew[0].writeScopes == ["src"])
        let team = pending.filter { $0.teamFlow == .review }
        precondition(team.count == 4)
        precondition(team[1].teamInputs == [team[0].id] && team[2].teamInputs == team[1].teamInputs)
        precondition(team[3].teamInputs == team.prefix(3).map(\.id))
        let steering = pending.filter { $0.steerTo != nil }
        precondition(steering.count == 1 && steering[0].prompt == "只改间距")
        precondition(ws.phoneActiveTurn(steering[0].sid)?.id == steering[0].steerTo)
        precondition(pending.filter { $0.teamFlow == .relay }.count == 2)
        precondition(pending.allSatisfy { $0.project == ws.project(mobile)?.path })
        precondition(ws.current?.pid == desktop)
        precondition(observedDevice && ws.phone.devices.isEmpty && ws.phone.lastSeen.isEmpty && ws.phone.link.isEmpty)
        try await verifySessionStates(ws, review: review)
        var pendingQuestion = answer
        pendingQuestion.jid = Identity.new()
        pendingQuestion.sid = ws.library.sessions.first { $0.pid == scratch.id }!.id
        pendingQuestion.project = scratch.path
        pendingQuestion.questions = [ModelQuestion(id: Identity.new(), question: "哪种纸？", options: [])]
        ws.receive(Event(kind: "turn", turn: pendingQuestion))
        let state = try await ws.mobile(method: "GET", path: "/state", body: [:], device: "test")
        let detail = try await ws.mobile(
            method: "GET", path: "/session?id=" + pendingQuestion.sid, body: [:], device: "test")
        for body in [state, (detail["turns"] as! [[String: Any]]).last!] {
            let questions = body["questions"] as! [[String: Any]]
            let item = questions.first { $0["jid"] as? String == pendingQuestion.jid }
            precondition(item?["pid"] as? String == "scratch" && item?["project"] as? String == "自由对话")
        }
        // The same phone wire carries running native questions and completed queue items.
        var live = pendingQuestion
        live.jid = Identity.new()
        live.phase = "run"
        let choice = ModelQuestion(id: Identity.new(), question: "选一种", options: ["甲", "乙"],
                                   delivery: "live", allowFreeText: false)
        let free = ModelQuestion(id: Identity.new(), question: "还有要求吗？", options: [], delivery: "live")
        live.questions = [choice, free, pendingQuestion.questions!.first!]
        ws.receive(Event(kind: "turn", turn: live))
        let liveState = try await ws.mobile(method: "GET", path: "/state", body: [:], device: "test")
        let liveDetail = try await ws.mobile(method: "GET", path: "/session?id=" + live.sid, body: [:], device: "test")
        for body in [liveState, (liveDetail["turns"] as! [[String: Any]]).last!] {
            let cards = (body["questions"] as! [[String: Any]]).filter { $0["jid"] as? String == live.jid }
            precondition(cards.compactMap { $0["id"] as? String } == [choice.id, free.id])
            precondition(cards.compactMap { $0["acceptsText"] as? Bool } == [false, true])
        }
        live.phase = "done"
        live.questions = []
        ws.receive(Event(kind: "turn", turn: live))
        try await verifyDirect(ws, pid: mobile)
        try await verifyRevokedDiff(ws, review: review)
        print(
            "Mac and iPhone interop passed: pairing, project IDs, prompts, skills, unread flags, parallel Bot dispatch, "
                + "presets, custom relay, retry, hosted members, steering, queue promotion, approvals, "
                + "deduplication, private fields, legacy replies, revocation, goal, sources, member dependencies and merge states"
        )
    }

    private static func verifyDirect(_ ws: Workspace, pid: String) async throws {
        let phone = ws.phone
        let digest = PhoneBox.hostDigest(String(repeating: "A", count: 43))
        precondition(digest == "0f007385b6f9d4b7eeb2748605afe1a984a0a3bfa3f014d09e2a784ce9e5cd1a")
        let oldAddress = phone.address
        let oldKey = phone.config?.secret
        precondition(!phone.configure(address: "https://user@relay.example.test", enabled: false))
        precondition(!phone.configure(address: "https://relay.example.test", secret: "broken", enabled: false))
        precondition(phone.address == oldAddress && phone.config?.secret == oldKey)
        ws.library.modelSources = [
            ModelSource(id: "test-lab", title: "实验服务", baseURL: "https://private-model.example.test/v1",
                        models: ["research/chat:v3", "lab:8b"], tools: false, credential: "private-key-reference")
        ]
        ws.library.claudeTarget = "private-ssh-alias"
        ws.installSources()
        let state = try await ws.mobile(method: "GET", path: "/state", body: [:], device: "test")
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: state), as: UTF8.self)
        for sensitive in ["private-model", "private-key-reference", "private-ssh-alias", oldAddress, oldKey!] {
            precondition(!raw.contains(sensitive))
        }
        let before = ws.library.pending.count
        defer { phone.stop() }
        for _ in 0..<3 {
            precondition(phone.configure(address: "liny://127.0.0.1:\(Int.random(in: 49152...65535))"))
            for _ in 0..<100 where !phone.online && phone.connecting {
                try await Task.sleep(for: .milliseconds(20))
            }
            if phone.online { break }
        }
        precondition(phone.online && phone.direct && phone.savedRelay == oldAddress, phone.issue)
        try await verifyDirectPeer(link: phone.link, project: pid)
        precondition(phone.devices.isEmpty && phone.pairCode.isEmpty)
        precondition(ws.library.pending.count == before + 1)
        precondition(ws.library.pending.last?.agent == "test-lab" && ws.library.pending.last?.model == "research/chat:v3")
        let oldDirect = phone.address
        precondition(phone.configure(address: oldAddress, enabled: false))
        precondition(phone.savedDirect == oldDirect && phone.config?.secret == oldKey)
        let reloaded = PhoneLink()
        reloaded.start(workspace: ws)
        precondition(!reloaded.enabled && !reloaded.direct && reloaded.savedDirect == oldDirect)
        print("Direct iPhone loopback passed: pairing, address migration, custom model, no endpoint or secrets, retry and revoke")
    }

    private static func verifyRevokedDiff(_ ws: Workspace, review: Turn) async throws {
        // Hold the diff in the disconnected test bridge while the Mac revokes this phone.
        var turn = review
        turn.jid = Identity.new()
        ws.receive(Event(kind: "turn", turn: turn))
        let device = PairedPhone(name: "Fixture", key: PhoneBox.random(), added: 1)
        let config = RelayConfiguration(
            address: ws.phone.savedDirect, secret: PhoneBox.random(), enabled: true, devices: [device])
        try JSONEncoder().encode(config).write(to: Identity.root.appendingPathComponent("PhoneLink.json"))
        let phone = PhoneLink()
        phone.start(workspace: ws)
        phone.stop()
        precondition(phone.direct && phone.enabled)
        let id = Identity.new()
        let call: [String: Any] = [
            "method": "GET", "path": "/diff?id=" + turn.id + "&path=Example.swift", "body": [String: Any](),
        ]
        let packet = try PhoneBox.seal(call, secret: device.key, id: id, direction: "in")
        let response = Task { @MainActor in
            await phone.process(["id": id, "channel": device.id, "packet": packet]) != nil
        }
        let key = PendingPhoneDiff.key(turn.id, "Example.swift")
        for _ in 0..<100 where ws.pendingDiff[key] == nil { await Task.yield() }
        guard let pending = ws.pendingDiff.removeValue(forKey: key) else { preconditionFailure("Diff did not start") }
        phone.revoke(device.id)
        pending.finish("Private diff")
        let replied = await response.value
        precondition(!replied)
        print("Revoked phone received no in-flight diff")
    }

    // Feed synthetic engine events for jobs actually created by the native client.
    // The bridge is disconnected, so an action receipt exercises routing only.
    private static func simulateTurns(
        _ ws: Workspace, template: Turn, active: String, queued: String, hosted: String, failed: String
    ) async throws {
        let jobs = ws.library.pending
        precondition(jobs.count == 10)
        let relay = jobs.filter { $0.teamFlow == .relay }
        precondition(relay.map(\.assignment) == ["分析", "复核"] && relay.last?.teamInputs == [failed])
        precondition(relay.allSatisfy { $0.members == nil && $0.agentPresets == nil })
        let parent = jobs.first { $0.id == hosted }!
        precondition(parent.agent == "agy" && parent.groupID == nil && parent.mode == .ask)
        precondition(parent.members?.map(\.provider) == ["claude", "codex"])
        precondition(parent.members?.map(\.assignment) == ["查资料", "验算"])
        precondition(parent.agentPresets?.map(\.provider) == ws.enabledIDs)
        func turn(_ id: String, _ phase: String, at time: Double) -> Turn {
            let job = jobs.first { $0.id == id }!
            var value = template
            value.jid = id
            value.sid = job.sid
            value.prompt = job.prompt
            value.provider = job.provider
            value.model = job.model
            value.mode = job.mode
            value.botID = job.botID
            value.groupID = job.groupID
            value.teamFlow = job.teamFlow
            value.teamInputs = job.teamInputs
            value.assignment = job.assignment
            value.phase = phase
            value.started = time
            value.accepted = phase == "queued" ? 0 : time + 1
            value.ended = value.done ? time + 2 : 0
            value.native = "PRIVATE_NATIVE"
            return value
        }
        var running = turn(active, "run", at: 30)
        running.canSteer = true
        var waiting = turn(queued, "queued", at: 40)
        waiting.canPromote = true
        var host = turn(hosted, "run", at: 50)
        host.blocks = [
            Step(id: "a", kind: "text", body: "开始检查", name: "", state: "ok", detail: "PRIVATE_DETAIL"),
            Step(id: "b", kind: "thinking", body: "PRIVATE_REASON", name: "", state: "ok", detail: ""),
            Step(id: "c", kind: "tool", body: "PRIVATE_TOOL", name: "Read", state: "ok", detail: "PRIVATE_OUTPUT"),
            Step(
                id: Identity.new(), kind: "steer", body: "保留原色", name: "", state: "sent", detail: "",
                attachments: [Attachment(kind: "file", name: "demo", path: "PRIVATE_PATH")]),
            Step(id: Identity.new(), kind: "consult", body: "有何建议", name: "示例", state: "ok", detail: "咨询原答"),
            Step(
                id: Identity.new(), kind: "subagent", body: "查资料", name: "甲", state: "ok", detail: "成员原答",
                provider: "claude"),
            Step(
                id: Identity.new(), kind: "subagent", body: "验算", name: "乙", state: "busy", detail: "",
                provider: "codex"),
            Step(id: "d", kind: "text", body: "收到资料", name: "", state: "ok", detail: ""),
        ]
        host.codexApproval = CodexApproval(
            id: Identity.new(), title: "本轮验算", detail: "示例操作",
            choices: [.init(id: "allow", label: "允许"), .init(id: "decline", label: "拒绝")])
        for value in [running, waiting, host, turn(failed, "error", at: 60)] {
            ws.receive(Event(kind: "turn", turn: value))
        }
        for suffix in ["", "&details=1"] {
            let result = try await ws.mobile(
                method: "GET", path: "/session?id=" + host.sid + suffix, body: [:], device: "test")
            let json = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
            precondition(!json.contains("PRIVATE_") && !json.contains("桌面草稿"))
            let row = (result["turns"] as! [[String: Any]])[0]
            if suffix.isEmpty {
                precondition(row["answer"] as? String == host.answer && row["steps"] == nil && row["approval"] == nil)
                precondition(!json.contains("成员原答") && !json.contains("保留原色"))
            } else {
                precondition(row["answer"] as? String == "" && row["approval"] != nil && json.contains("成员原答"))
            }
        }
    }

    private static func verifySessionStates(_ ws: Workspace, review: Turn) async throws {
        // These events exercise the shipped catalog path without invoking a tool or writing any project files.
        var task = review
        task.sid = Identity.new()
        task.jid = Identity.new()
        task.provider = "codex"
        task.phase = "run"
        task.ended = 0
        task.files = []
        task.merge = "none"
        task.codexApproval = CodexApproval(
            id: Identity.new(), title: "检查示例", detail: "示例操作", choices: [.init(id: "allow", label: "允许")])
        ws.receive(Event(kind: "turn", turn: task))

        func check(_ status: String, running: Bool, attention: String = "") async throws {
            let state = try await ws.mobile(method: "GET", path: "/state", body: [:], device: "test")
            let sessions = state["sessions"] as! [[String: Any]]
            let row = sessions.first { $0["id"] as? String == task.sid }!
            precondition(row["status"] as? String == status, "Expected \(status), got \(row["status"] ?? "-")")
            precondition(row["running"] as? Bool == running, status)
            precondition(row["activeID"] as? String == (running ? task.id : ""), status)
            precondition(row["attentionReason"] as? String == attention, status)
            precondition(row["attentionID"] as? String == (attention.isEmpty ? "" : task.id), status)
        }
        try await check("等待你批准", running: true, attention: "等待你批准")

        task.codexApproval = nil
        task.phase = "done"
        task.ended = review.ended
        task.files = review.files
        task.merge = "preview"
        ws.receive(Event(kind: "turn", turn: task))
        try await check("待合并", running: false, attention: "待合并")
        ws.receive(Event(kind: "local", action: "apply", jid: task.id))
        try await check("正在合并", running: true)
        task.merge = "applied"
        task.written = task.files.map(\.path)
        ws.receive(Event(kind: "turn", turn: task))
        ws.receive(Event(kind: "local", action: "", jid: task.id))
        try await check(task.mergeTitle, running: false)
        ws.receive(Event(kind: "local", action: "undo", jid: task.id))
        try await check("正在撤回", running: true)
        ws.receive(Event(kind: "local", action: "", jid: task.id))

        task.written = []
        task.pendingPaths = []
        for merge in ["preview", "partial"] {
            task.merge = merge
            ws.receive(Event(kind: "turn", turn: task))
            try await check("本机已有相同内容", running: false)
        }
    }
}

extension DesktopPeer {
    // Only simulate model outcomes. The Mac must enqueue the real requested
    // attempt with exactly the inputs chosen by the shipping retry planner.
    private static func settleReview(
        _ ws: Workspace, template: Turn, jid: String, inputs: [String], outcome: ReviewOutcome
    ) {
        var turn: Turn
        if let job = ws.library.pending.first(where: { $0.id == jid }) {
            precondition(job.teamFlow == .review && job.project == template.project)
            turn = template
            turn.sid = job.sid
            turn.jid = job.id
            turn.prompt = job.prompt
            turn.provider = job.provider
            turn.model = job.model
            turn.mode = job.mode
            turn.assignment = job.assignment
            turn.teamFlow = job.teamFlow
            turn.groupID = job.groupID
            turn.teamInputs = job.teamInputs
            turn.started = 100 + Double(ws.turns[job.sid]?.count ?? 0) * 4
            turn.accepted = turn.started + 1
        } else {
            // A recovered download updates the existing turn, with no new submission.
            guard let previous = ws.turns.values.compactMap({ $0.last }).first(where: { $0.id == jid }),
                previous.recoverable == true, previous.teamFlow == .review
            else { preconditionFailure("Missing review attempt") }
            turn = previous
        }
        precondition(turn.teamInputs == inputs)
        turn.ended = turn.started + 2
        switch outcome {
        case .error(let reason):
            turn.phase = "error"
            turn.error = reason
        case .lostDownload:
            turn.phase = "error"
            turn.error = "结果收取中断"
            turn.recoverable = true
        case .reply(let text, let missing):
            turn.phase = "done"
            turn.error = ""
            turn.recoverable = false
            turn.teamMissing = missing
            turn.blocks = [Step(id: Identity.new(), kind: "text", body: text, name: "", state: "ok", detail: "")]
        }
        ws.receive(Event(kind: "turn", turn: turn))
    }
}

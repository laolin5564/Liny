import AppKit
import Foundation

/// No engine, real project, Keychain, or network. Validate the durable Swift outbox and phone contract.
@main @MainActor
private enum TeamFlowTests {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-team-\(UUID())")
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
        ws.draft = Draft(text: "核对样例")
        let old = ws.suggestedTeams.first { $0.id == "build" }!
        let encoded = try JSONEncoder().encode(old)
        precondition(!String(decoding: encoded, as: UTF8.self).contains("flow"))
        let earlier = try JSONDecoder().decode(TeamPreset.self, from: encoded)
        precondition(earlier.strategy == .parallel)
        let file = Attachment(kind: "file", name: "参考.txt", path: project.appendingPathComponent("参考.txt").path)
        for (name, strategy) in [("build", TeamFlow.parallel), ("panel", .synthesis), ("relay", .relay), ("verify", .review)] {
            ws.newConversation(pid, force: true)
            ws.draft = Draft(text: "核对样例", attachments: [file])
            ws.prepareTeam()
            var team = ws.teamDraft!
            let preset = ws.suggestedTeams.first { $0.id == name }!
            team.use(preset, members: preset.members)
            precondition(team.flow == strategy && team.recipients == preset.members)
            precondition((team.lead != nil) == strategy.hasLead)
            precondition(team.recipients.count >= strategy.minimumCount)
            let expected = team.recipients
            try ws.runTeam(team)
            let jobs = Array(ws.library.pending.suffix(expected.count))
            let group = jobs[0].groupID!
            precondition(jobs.allSatisfy { $0.groupID == group && $0.attachments == [file] })
            precondition(Set(jobs.map(\.id)).count == expected.count && Set(jobs.map(\.sid)).count == expected.count)
            precondition(jobs.map(\.agent) == expected.map { $0.options.agent })
            precondition(ws.library.selected == (strategy == .parallel ? jobs.first!.sid : jobs.last!.sid))
            let restored = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
            precondition(restored.pending.suffix(jobs.count).elementsEqual(jobs))
            let ids = jobs.map(\.id)
            switch strategy {
            case .competition:
                preconditionFailure("竞赛单独在 CompetitionTests 验收")
            case .parallel:
                precondition(jobs.allSatisfy { $0.teamFlow == nil && $0.teamInputs == nil })
            case .synthesis:
                precondition(jobs.map(\.teamInputs) == [[], [], [ids[0], ids[1]]])
                try exerciseRetry(ws, jobs: jobs)
            case .relay:
                precondition(jobs.map(\.teamInputs) == [[], [ids[0]]])
            case .review:
                precondition(jobs.map(\.teamInputs) == [[], [ids[0]], [ids[0]], [ids[0], ids[1], ids[2]]])
                let waiting = turn(jobs[3], at: 10, phase: "waiting")
                precondition(waiting.isTeamSummary && waiting.title.contains("3") && waiting.canCancel)
                precondition(waiting.teamStage == "汇总" && waiting.promotion(to: nil) == nil)
                let reviewer = turn(jobs[1], at: 10, phase: "waiting")
                precondition(!reviewer.isTeamSummary && reviewer.teamStage == "复核" && reviewer.title.contains("执行"))
            }
        }
        try exerciseChain(ws, pid: pid, flow: .relay)
        try exerciseChain(ws, pid: pid, flow: .review)
        try exerciseRecovery(ws, pid: pid)
        try await phoneAndPresets(ws, pid: pid)
        try await exercisePhoneTeam(ws, pid: pid)
        print("Team flow tests passed: four strategies, order, retry lineage, desktop/mobile receipts and legacy data")
    }

    static func exercisePhoneTeam(_ ws: Workspace, pid: String) async throws {
        let members = ws.suggestedTeams.first { $0.id == "panel" }!.members
        try ws.dispatch(content: Draft(text: "团队样例"), pid: pid, sid: nil, recipients: members, flow: .synthesis)
        let jobs = Array(ws.library.pending.suffix(3))
        let lead = ws.library.sessions.first { $0.id == jobs[2].sid }!
        let device = Identity.new()
        let path = "/session?id=" + lead.id
        func rows() -> [[String: Any]] {
            let data = ws.phoneTeam(for: lead)!
            precondition(data["id"] as? String == jobs[0].groupID && data["flow"] as? String == "synthesis")
            precondition(JSONSerialization.isValidJSONObject(data))
            return data["members"] as! [[String: Any]]
        }
        let pending = rows()
        let legacy = try await ws.mobile(method: "GET", path: path, body: [:], device: device)
        precondition(legacy["team"] == nil)
        precondition(pending.compactMap { $0["id"] as? String } == jobs.map(\.id))
        precondition(pending.compactMap { $0["stage"] as? String } == ["并行", "并行", "汇总"])
        precondition(pending.allSatisfy { $0["running"] as? Bool == true && $0["delivered"] as? Bool == false })

        var failed = turn(jobs[0], at: 1, phase: "error")
        failed.inputTokens = 9
        var success = turn(jobs[1], at: 2)
        success.teamSnapshot = "0123456789abcdef"
        success.blocks[0].body = String(repeating: "答", count: 400) + "过长的内容"
        success.blocks.append(Step(id: "private", kind: "tool", body: "命令正文", name: "Read", state: "ok", detail: "命令输出"))
        var summary = turn(jobs[2], at: 3)
        summary.teamMissing = [failed.id]
        for item in [failed, success, summary] { ws.receive(Event(kind: "turn", turn: item)) }
        var followup = success
        followup.jid = Identity.new()
        followup.started = 4
        followup.groupID = nil
        followup.blocks[0].body = "无关追问"
        ws.receive(Event(kind: "turn", turn: followup))
        let unread = ws.library.sessions.filter { $0.unread && $0.id != lead.id }.map(\.id)
        let detail = try await ws.mobile(method: "GET", path: path + "&details=1", body: [:], device: device)
        precondition((detail["team"] as? [String: Any])?["id"] as? String == jobs[0].groupID)
        let initial = rows()
        precondition(ws.library.sessions.filter(\.unread).map(\.id) == unread)
        precondition(initial[0]["retry"] as? String == "重试此步" && initial[2]["retry"] == nil)
        precondition(initial[1]["snapshot"] as? String == "01234567" && initial[1]["attempts"] as? Int == 1)
        precondition(initial[1]["preview"] as? String == String(repeating: "答", count: 300) + "…")
        let text = String(decoding: try JSONSerialization.data(withJSONObject: initial), as: UTF8.self)
        precondition(!["命令正文", "命令输出", "过长的内容", "无关追问", success.project].contains { text.contains($0) })

        func rejects(_ item: Turn) throws {
            let before = ws.library.pending
            do {
                try ws.phoneRetryTeam(item)
                preconditionFailure("An ineligible retry was accepted")
            } catch is DispatchFailure {}
            precondition(ws.library.pending == before)
        }
        let ack = try await ws.mobile(
            method: "POST", path: "/action", body: ["id": failed.id, "action": "retryTeam"], device: device)
        precondition(ack["ok"] as? Bool == true)
        try rejects(failed)
        var fresh = turn(ws.library.pending.last!, at: 5)
        fresh.inputTokens = 7
        ws.receive(Event(kind: "turn", turn: fresh))
        try rejects(failed)
        let updated = rows()
        precondition(updated[0]["attempts"] as? Int == 2 && updated[0]["id"] as? String == fresh.id)
        precondition((updated[0]["usage"] as? String)?.contains("输入 16") == true)
        precondition(updated[2]["retry"] as? String == "重新汇总")

        let index = ws.library.sessions.firstIndex { $0.id == success.sid }!
        let original = ws.library.sessions[index]
        ws.library.sessions[index].archived = true
        precondition(rows().count == 2 && rows().last?["retry"] == nil)
        precondition(ws.phoneTeam(for: original) == nil)
        try rejects(summary)
        ws.library.sessions[index].archived = false
        ws.library.sessions[index].pid = Identity.new()
        precondition(rows().count == 2 && rows().last?["retry"] == nil)
        try rejects(summary)
        ws.library.sessions[index] = original
        try ws.phoneRetryTeam(summary)
        precondition(ws.library.pending.last?.teamInputs == [fresh.id, success.id])
        try rejects(summary)
    }

    static func exerciseRetry(_ ws: Workspace, jobs: [Submission]) throws {
        let group = jobs[0].groupID!
        let failed = turn(jobs[0], at: 1, phase: "error")
        let success = turn(jobs[1], at: 2)
        var original = turn(jobs[2], at: 3)
        original.teamMissing = [failed.id]
        let upstream = Attachment(kind: "file", name: "旧版", path: "/sample/old")
        let correction = Attachment(kind: "file", name: "本轮", path: "/sample/current")
        original.attachments.append(upstream)
        original.teamInherited = [upstream.id]
        original.blocks.append(Step(id: "sent", kind: "steer", body: "保留本轮要求", name: "", state: "sent",
                                    detail: "", attachments: [correction]))
        original.blocks.append(Step(id: "lost", kind: "steer", body: "未生效要求", name: "", state: "error", detail: ""))
        ws.receive(Event(kind: "turn", turn: success))
        ws.receive(Event(kind: "turn", turn: failed))
        ws.receive(Event(kind: "turn", turn: original))
        precondition(ws.groupMembers(group).map(\.id) == jobs.map(\.id))
        precondition(original.teamNotice?.contains("1") == true)
        precondition(ws.teamRetryLabel(failed) != nil && ws.teamRetryLabel(original) == nil)
        let count = ws.library.pending.count
        ws.draft.text = "汇总人的草稿"
        ws.retryTeam(failed)
        ws.retryTeam(failed)
        precondition(ws.library.pending.count == count + 1)
        let attempt = ws.library.pending.last!
        precondition(attempt.sid == failed.sid && attempt.id != failed.id && attempt.groupID == group)
        precondition(attempt.teamFlow == .synthesis && attempt.teamInputs == [])
        precondition(ws.teamRetryLabel(original) == nil)
        let replacement = turn(attempt, at: 4)
        ws.receive(Event(kind: "turn", turn: replacement))
        ws.receive(Event(kind: "turn", turn: failed))
        precondition(ws.groupMembers(group).map(\.id) == [attempt.id, success.id, original.id])
        precondition(ws.teamRetryLabel(failed) == nil && ws.teamRetryLabel(original) == "重新汇总")
        ws.retryTeam(original)
        let updated = ws.library.pending.last!
        precondition(updated.sid == original.sid && updated.id != original.id)
        precondition(updated.attachments == jobs[2].attachments + [correction])
        precondition(updated.prompt.contains("保留本轮要求") && !updated.prompt.contains("未生效要求"))
        precondition(updated.teamInputs == [attempt.id, success.id] && updated.teamFlow == .synthesis)
        precondition(ws.draft.text == "汇总人的草稿" && ws.library.selected == original.sid)
        precondition(ws.history.first?.teamInputs == [failed.id, success.id])
        var followup = success
        followup.jid = Identity.new()
        followup.groupID = nil
        followup.started = 6
        ws.receive(Event(kind: "turn", turn: followup))
        let attempts = ws.teamAttempts(group)
        precondition(attempts.map(\.id) == [failed.id, replacement.id, success.id, original.id])
        precondition(ws.teamAttempts("").isEmpty && ws.teamAttempts(Identity.new()).isEmpty)
        var timed = original
        timed.started = 1
        timed.accepted = 29
        timed.ended = 33
        precondition(timed.teamTiming(at: 500) == "启动前 28 秒   启动后 4 秒")
        timed.ended = 0
        timed.accepted = 0
        precondition(timed.teamTiming(at: 66) == "提交后 1 分 5 秒")
        let stored = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(stored.pending.last == updated)
    }

    static func exerciseChain(_ ws: Workspace, pid: String, flow: TeamFlow) throws {
        let members = ws.suggestedTeams.first { $0.id == "review" }!.members
        _ = try ws.dispatch(content: Draft(text: "核对依赖"), pid: pid, sid: nil, recipients: members, flow: flow)
        let jobs = Array(ws.library.pending.suffix(3))
        let rows = jobs.enumerated().map { turn($1, at: Double($0 + 1), phase: "error") }
        for t in rows { ws.receive(Event(kind: "turn", turn: t)) }
        precondition(ws.teamRetryLabel(rows[0]) != nil)
        precondition(ws.teamRetryLabel(rows[1]) == nil && ws.teamRetryLabel(rows[2]) == nil)
        ws.retryTeam(rows[0])
        let first = turn(ws.library.pending.last!, at: 4)
        ws.receive(Event(kind: "turn", turn: first))
        precondition(ws.teamRetryHint(rows[2])?.contains("先重跑") == true)
        let count = ws.library.pending.count
        ws.retryTeam(rows[2])
        precondition(ws.library.pending.count == count)
        ws.retryTeam(rows[1])
        let second = turn(ws.library.pending.last!, at: 5)
        precondition(second.teamInputs == [first.id])
        ws.receive(Event(kind: "turn", turn: second))
        ws.retryTeam(rows[2])
        let final = turn(ws.library.pending.last!, at: 6)
        precondition(final.teamInputs == [first.id, second.id])
        ws.receive(Event(kind: "turn", turn: final))
        precondition(ws.teamRetryLabel(final) == nil)
    }

    static func exerciseRecovery(_ ws: Workspace, pid: String) throws {
        let members = ws.suggestedTeams.first { $0.id == "panel" }!.members
        _ = try ws.dispatch(content: Draft(text: "恢复原任务"), pid: pid, sid: nil, recipients: members, flow: .synthesis)
        let jobs = Array(ws.library.pending.suffix(3))
        var source = turn(jobs[0], at: 1, phase: "error")
        source.recoverable = true
        ws.receive(Event(kind: "turn", turn: source))
        ws.receive(Event(kind: "turn", turn: turn(jobs[1], at: 2)))
        var lead = turn(jobs[2], at: 3)
        lead.teamMissing = [source.id]
        ws.receive(Event(kind: "turn", turn: lead))
        precondition(ws.teamRetryLabel(lead) == nil && ws.teamRetryLabel(source) == nil)
        ws.receive(Event(kind: "turn", turn: turn(jobs[0], at: 1)))
        precondition(ws.teamRetryLabel(lead) == "重新汇总")
        ws.retryTeam(lead)
        let fresh = turn(ws.library.pending.last!, at: 4)
        precondition(fresh.id != lead.id && fresh.teamInputs == lead.teamInputs)
        ws.receive(Event(kind: "turn", turn: fresh))
        precondition(ws.teamRetryLabel(fresh) == nil)
    }

    static func phoneAndPresets(_ ws: Workspace, pid: String) async throws {
        let a = Recipient(options: Options(mode: .ask, model: "model-a", effort: "", provider: "codex"), assignment: "甲")
        var b = a
        b.options.model = "model-b"
        b.assignment = "乙"
        ws.prepareTeam()
        var draft = ws.teamDraft!
        let template = TeamPreset(name: "两种模型", members: [a, b], flow: .relay)
        draft.use(template, members: template.members)
        precondition(Set(draft.members.map(\.id)).count == 2)
        draft.move(draft.members[1].id, by: -1)
        precondition(draft.members.map { $0.options.model } == ["model-b", "model-a"])
        precondition(ws.saveTeamPreset(name: template.name, members: draft.members, flow: .relay))
        let saved = ws.teamPresets.last!
        precondition(ws.restoreMembers(saved) == draft.members)
        let selected = ws.library.selected
        ws.draft.text = "不覆盖的草稿"
        let device = Identity.new()
        let state = try await ws.mobile(method: "GET", path: "/state", body: [:], device: device)
        let teams = state["teamPresets"] as! [[String: Any]]
        let row = teams.first { $0["id"] as? String == saved.id }!
        precondition((row["summary"] as? String)?.contains("接力") == true)
        let preview = row["members"] as! [String]
        precondition(preview.first!.contains("model-b") && preview.last!.contains("甲"))
        let ref = ["id": saved.id, "revision": row["revision"] as! String]
        var payload: [String: Any] = [
            "pid": pid, "sid": "", "prompt": "模板派发", "requestID": Identity.new(),
            "targets": [[String: Any]](), "teamPreset": ref, "auto": false,
        ]
        let count = ws.library.pending.count
        let receipt = try await ws.mobile(method: "POST", path: "/send", body: payload, device: device)
        let jobs = ws.library.pending.suffix(2)
        precondition((receipt["jids"] as! [String]) == jobs.map(\.jid))
        precondition(jobs.map(\.model) == ["model-b", "model-a"] && jobs.last!.teamInputs == [jobs.first!.jid])
        precondition(ws.saveTeamPreset(name: template.name, members: [a]))
        let replay = try await ws.mobile(method: "POST", path: "/send", body: payload, device: device)
        precondition((replay["sids"] as! [String]) == jobs.map(\.sid))
        payload["requestID"] = Identity.new()
        do {
            _ = try await ws.mobile(method: "POST", path: "/send", body: payload, device: device)
            preconditionFailure("Changed team dispatched from stale preview")
        } catch is DispatchFailure {}
        precondition(ws.library.pending.count == count + 2 && ws.library.selected == selected && ws.draft.text == "不覆盖的草稿")
    }

    static func turn(_ job: Submission, at time: Double, phase: String = "done") -> Turn {
        Turn(
            jid: job.id, sid: job.sid, project: job.project, prompt: job.prompt, model: job.model,
            effort: job.effort, mode: job.mode, auto: job.auto, attachments: job.attachments,
            started: time, accepted: time, ended: time + 1, phase: phase, error: phase == "error" ? "发送失败" : "",
            blocks: phase == "done" ? [Step(id: "answer", kind: "text", body: "交付", name: "", state: "ok", detail: "")] : [],
            liveModel: "", native: "", files: [], conflicts: [], written: [], merge: "none",
            mergeError: "", branch: "", fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0,
            cachedTokens: 0, writeTokens: 0, duration: 0, steps: 0, provider: job.provider, groupID: job.groupID,
            assignment: job.assignment, teamFlow: job.teamFlow, teamInputs: job.teamInputs)
    }
}

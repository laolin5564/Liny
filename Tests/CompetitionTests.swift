import AppKit
import Foundation

/// The real outbox and desktop state, with no engine process or service credentials.
@main @MainActor
private enum CompetitionTests {
    static let script = "printf '%s\\n' '验收'\n./check.sh --case 'one two'\n"

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-Contest-\(UUID())")
        let project = root.appendingPathComponent("示例项目")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        precondition(setenv("MINICODE_HOME", root.appendingPathComponent("State").path, 1) == 0)
        _ = NSApplication.shared
        let ws = Workspace()
        defer { ws.close() }
        ws.ready = true
        ws.library.notifications = false
        ws.openProject(project)
        let pid = ws.current!.pid
        let jobs = try submit(ws, pid: pid)
        try verifyCommands(jobs)
        compare(jobs)
        try retry(ws, jobs: jobs)
        try await phone(ws, pid: pid)
        print(
            "Competition tests passed: independent submissions, preserved templates, verification, comparison and retry"
        )
    }

    static func submit(_ ws: Workspace, pid: String) throws -> [Submission] {
        let flow = TeamFlow.competition
        precondition(!flow.hasLead && flow.minimumCount == 2 && flow.title == "方案竞赛")
        let first = Recipient(options: Options(mode: .ask, model: "example-a", effort: "", provider: "codex"))
        let second = Recipient(options: Options(mode: .agent, model: "example-b", effort: "", provider: "codex"))
        let pair = [first, second]
        let draft = Draft(text: "实现同一需求", attachments: [Attachment(kind: "file", name: "说明", path: "/sample")])
        ws.draft = draft
        let before = ws.library
        for (members, command) in [([first], script), (pair, ""), (pair, " \n"), (pair, "echo \0")] {
            do {
                try ws.dispatch(
                    content: draft, pid: pid, sid: nil, recipients: members, consumeDraft: true, flow: flow,
                    verificationCommand: command)
                preconditionFailure("Invalid competition entered the outbox")
            } catch is DispatchFailure {}
            precondition(ws.library == before)
        }
        precondition(!ws.saveTeamPreset(name: "竞赛", members: pair, flow: flow))
        precondition(ws.saveTeamPreset(name: "竞赛", members: pair, flow: flow, verificationCommand: script))
        let saved = ws.teamPresets.last!
        precondition(saved.members.map(\.options.mode) == [.edit, .agent])
        precondition(saved.members.allSatisfy { !$0.options.auto })
        precondition(saved.verificationCommand == script)
        ws.prepareTeam()
        var team = ws.teamDraft!
        team.use(saved, members: ws.restoreMembers(saved))
        precondition(team.verificationCommand == script && team.lead == nil)
        precondition(Set(team.members.map(\.id)).count == 2)
        let legacy = ws.suggestedTeams.first { $0.id == "build" }!
        team.use(legacy, members: legacy.members)
        precondition(team.verificationCommand.isEmpty && team.flow == .parallel)
        team.use(saved, members: pair)
        precondition(team.recipients.map(\.options.mode) == [.edit, .agent])
        precondition(team.members[0].options.mode == .ask && team.members[0].options.auto)
        try ws.runTeam(team)
        let jobs = ws.library.pending
        precondition(jobs.count == 2 && jobs[0].sid != jobs[1].sid && jobs[0].id != jobs[1].id)
        precondition(ws.library.selected == jobs[0].sid && ws.teamDraft == nil)
        precondition(ws.conversationsByProject[pid]?.map(\.title) == [draft.text])
        precondition(ws.openTabs.filter { $0.id == jobs[0].sid || $0.id == jobs[1].sid }.count == 1)
        let group = jobs[0].groupID!
        precondition(jobs.map(\.model) == ["example-a", "example-b"])
        precondition(
            jobs.allSatisfy {
                $0.groupID == group && $0.teamFlow == flow && $0.teamInputs == [] && $0.verificationCommand == script
                    && !$0.auto && $0.mode != .ask && $0.attachments == draft.attachments && $0.prompt == draft.text
            })
        let selection = GroupSelection(groupID: group, pid: pid)
        precondition(ws.groupMembers(selection).map(\.stage) == ["候选 1", "候选 2"])
        let durable = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(durable.pending == jobs && durable.teams == [saved])
        return jobs
    }

    static func candidate(_ job: Submission, changed: Bool = true) -> Turn {
        let change = Change(path: "one.txt", kind: "modified", plus: 3, minus: 1, binary: false)
        let check = CandidateCheck(
            id: Identity.new(), state: "passed", command: script, source: job.id, host: "test-host",
            output: "测试通过", started: 20, ended: 21.5, exitCode: 0)
        return Turn(
            jid: job.id, sid: job.sid, project: job.project, prompt: job.prompt, model: job.model, effort: job.effort,
            mode: job.mode, auto: job.auto, attachments: job.attachments, started: 1, accepted: 2, ended: 22,
            phase: "done",
            error: "", blocks: [], liveModel: "", native: "", files: changed ? [change] : [], conflicts: [],
            written: [],
            merge: changed ? "preview" : "none", mergeError: "", branch: "", fileCount: 1, byteCount: 0,
            inputTokens: 0,
            outputTokens: 0, cachedTokens: 0, writeTokens: 0, duration: 0, steps: 0, provider: job.provider,
            groupID: job.groupID, teamFlow: job.teamFlow, teamInputs: job.teamInputs, teamSnapshot: "same-baseline",
            verificationCommand: job.verificationCommand, verifications: [check])
    }

    static func verifyCommands(_ jobs: [Submission]) throws {
        var turn = candidate(jobs[0])
        let decoded = try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(turn))
        precondition(decoded == turn)
        var check = turn.verifications!.last!
        precondition(check.passedCheck && check.elapsed(at: 40) == "1.5 秒")
        let url = Identity.root.appending(path: "Runs/\(turn.id)/checks/\(check.id)/output.log")
        precondition(check.logURL(job: turn.id) == url && check.logURL(job: "../bad") == nil)
        precondition(turn.verifyRequest(command: " ") == nil)
        precondition(turn.verifyRequest(command: script) == ["op": "verify", "jid": turn.id, "command": script])
        precondition(turn.stopCheckRequest == nil)
        check.state = "running"
        check.exitCode = nil
        check.ended = 0
        check.id = Identity.new()
        turn.verifications?.append(check)
        let stop = ["op": "cancelCheck", "jid": turn.id, "checkID": check.id]
        precondition(turn.stopCheckRequest == stop && !turn.canVerify && turn.canApply)
        turn.phase = "verify"
        precondition(turn.stopCheckRequest == stop && turn.verifyRequest(command: script) == nil)
        precondition(!turn.done && turn.title.contains("验收"))
        for state in ["failed", "error", "cancelled", "interrupted"] {
            check.state = state
            turn.phase = "done"
            turn.verifications = [check]
            precondition(turn.canVerify && turn.canApply && !check.passedCheck && turn.stopCheckRequest == nil)
        }
        turn.written = ["one.txt"]
        turn.merge = "applied"
        precondition(turn.canUndo && !turn.canApply && turn.candidateStatus == "已采纳")
        turn.merge = "unchanged"
        turn.written = []
        precondition(turn.candidateStatus != "已采纳")
        turn = candidate(jobs[0], changed: false)
        precondition(turn.canVerify && !turn.canApply && turn.candidateStatus == "未提交改动")
        turn.teamFlow = nil
        precondition(!turn.canVerify)
        turn.files = candidate(jobs[0]).files
        precondition(turn.canVerify)
    }

    static func compare(_ jobs: [Submission]) {
        func comparison(_ lhs: Turn, _ rhs: Turn) -> CompetitionComparison {
            CompetitionComparison(
                [lhs, rhs].map { turn in
                    GroupMember(
                        id: turn.id, sid: turn.sid, name: turn.person, agent: turn.agent, status: turn.title,
                        waiting: !turn.done, issue: turn.error, turn: turn, flow: .competition)
                })
        }
        let a = candidate(jobs[0])
        var b = candidate(jobs[1])
        let unchanged = candidate(jobs[1], changed: false)
        precondition(comparison(a, b).recommendedID == nil)
        precondition(comparison(a, unchanged).recommendedID == a.id)
        precondition(comparison(candidate(jobs[0], changed: false), unchanged).passed == 0)
        b.files[0].plus = 1
        precondition(comparison(a, b).recommendedID == b.id)
        b.files.append(Change(path: "two.txt", kind: "added", plus: 1, minus: 0, binary: false))
        precondition(comparison(a, b).recommendedID == a.id)
        b = candidate(jobs[1])
        b.accepted = 5
        precondition(comparison(a, b).recommendedID == b.id)
        b.accepted = 0
        precondition(comparison(a, b).recommendedID == nil)
        b = candidate(jobs[1])
        b.files[0].plus = 1
        b.files[0].binary = true
        precondition(comparison(a, b).recommendedID == nil)
        b.files[0].binary = false
        for mutate: (inout Turn) -> Void in [
            { $0.teamSnapshot = "different" }, { $0.teamSnapshot = nil }, { $0.groupID = Identity.new() },
            { $0.verifications?[0].host = "another" }, { $0.verifications?[0].command = "other command" },
            { $0.verifications?[0].state = "running" }, { $0.verifications?[0].source = "" },
            { $0.phase = "run" }, { $0.verifications = nil },
            { $0.questions = [ModelQuestion(id: "sample", question: "用什么纸？", options: [])] },
        ] {
            var modified = b
            mutate(&modified)
            precondition(comparison(a, modified).recommendedID == nil)
        }
        var latest = b.verifications!.last!
        latest.exitCode = 1
        latest.id = Identity.new()
        precondition(!latest.passedCheck)
        latest.state = "failed"
        b.verifications?.append(latest)
        precondition(comparison(a, b).recommendedID == a.id && comparison(a, b).passed == 1)
        latest.state = "passed"
        latest.exitCode = 0
        latest.source = "changed-since-test"
        b.verifications?.append(latest)
        precondition(comparison(a, b).recommendedID == nil)
    }

    static func retry(_ ws: Workspace, jobs: [Submission]) throws {
        let group = jobs[0].groupID!
        let good = candidate(jobs[0])
        var failed = candidate(jobs[1])
        let profile = CodexProfile(title: "测试成员")
        ws.library.codexProfiles = [profile]
        failed.codexAccount = profile.id
        failed.verifications?[0].state = "failed"
        failed.verifications?[0].command = "separate retest"
        failed.verifications?[0].exitCode = 1
        for turn in [failed, good] { ws.receive(Event(kind: "turn", turn: turn)) }
        precondition(ws.teamRetryLabel(good) == nil && ws.teamRetryLabel(failed) != nil)
        ws.retryTeam(failed)
        ws.retryTeam(failed)
        precondition(ws.library.pending.count == 1)
        let retry = ws.library.pending[0]
        precondition(retry.id != failed.id && retry.sid == failed.sid && retry.groupID == group)
        precondition(retry.verificationCommand == script && retry.teamFlow == .competition && retry.teamInputs == [])
        precondition(!retry.auto && retry.attachments == failed.attachments && retry.codexAccount == profile.id)
        ws.receive(Event(kind: "turn", turn: candidate(retry)))
        ws.receive(Event(kind: "turn", turn: failed))
        let selection = ws.groupSelection(group, in: good.sid)!
        precondition(ws.groupMembers(selection).map(\.id) == [good.id, retry.id])
        precondition(ws.teamRetryLabel(failed) == nil && ws.teamAttempts(selection).count == 3)
        var delivered = ws.groupMembers(selection)[1].turn!
        delivered.codexAccount = profile.id
        delivered.verifications?[0].state = "failed"
        delivered.verifications?[0].output = "示例失败位置"
        delivered.verifications?[0].exitCode = 1
        ws.receive(Event(kind: "turn", turn: delivered))
        let checkID = delivered.verifications![0].id
        let jid = try ws.reviseDelivery(delivered, feedback: "修复 B", checkID: checkID, receipt: "try-one")
        let again = try ws.reviseDelivery(delivered, feedback: "修复 B", checkID: checkID, receipt: "try-one")
        precondition(jid == again && ws.library.pending.count == 1)
        let revision = ws.library.pending[0]
        precondition(revision.id == jid && !revision.auto && revision.revisionOf == retry.id)
        precondition(revision.codexAccount == profile.id)
        precondition(revision.revisionCheck == checkID && revision.prompt.contains("示例失败位置"))
        precondition(revision.sid == failed.sid && revision.groupID == group && revision.prompt.contains("修复 B"))
        do {
            _ = try ws.reviseDelivery(delivered, feedback: "重复提交")
            preconditionFailure("Stale revision was accepted")
        } catch is DispatchFailure {}
        ws.receive(Event(kind: "turn", turn: candidate(revision)))
        ws.receive(Event(kind: "turn", turn: failed))
        precondition(ws.groupMembers(selection).map(\.id) == [good.id, jid])

    }

    static func phone(_ ws: Workspace, pid: String) async throws {
        let device = Identity.new()
        let state = try await ws.mobile(method: "GET", path: "/state", body: [:], device: device)
        let teams = state["teamPresets"] as! [[String: Any]]
        let saved = ws.teamPresets.last!
        precondition(!teams.contains { $0["id"] as? String == "competition" })
        let row = teams.first { $0["id"] as? String == saved.id }!
        let payload: [String: Any] = [
            "pid": pid, "sid": "", "prompt": "手机发起竞赛", "requestID": Identity.new(),
            "targets": [[String: Any]](), "auto": false,
            "teamPreset": ["id": saved.id, "revision": row["revision"] as! String],
        ]
        let selection = ws.library.selected
        for _ in 0..<2 {
            _ = try await ws.mobile(method: "POST", path: "/send", body: payload, device: device)
        }
        precondition(ws.library.selected == selection && ws.library.pending.count == 2)
        precondition(
            ws.library.pending.allSatisfy {
                !$0.auto && $0.verificationCommand == script && $0.teamFlow == .competition
            })
        let jobs = ws.library.pending
        for (index, job) in jobs.enumerated() {
            var turn = candidate(job)
            // The Python engine returns a physical path, e.g. /private/var/...
            let path = realpath(job.project, nil)!
            turn.project = String(cString: path)
            free(path)
            if index == 1 {
                turn.verifications?[0].state = "failed"
                turn.verifications?[0].exitCode = 1
            }
            ws.receive(Event(kind: "turn", turn: turn))
        }
        let rows = ReviewLine.parse("@@ -1 +1 @@\n-旧行\n+示例行")
        var note = ReviewNote(file: "one.txt", rows: rows, index: 2)!
        note.message = "仅修正这一行"
        ws.library.reviewNotes.set(note, for: jobs[1].id)
        let details = try await ws.mobile(
            method: "GET", path: "/session?id=" + jobs[0].sid + "&details=1", body: [:], device: device)
        let comparison = details["team"] as! [String: Any]
        precondition(comparison["recommendedID"] as? String == jobs[0].id)
        precondition(comparison["passed"] as? Int == 1)
        let candidates = comparison["members"] as! [[String: Any]]
        precondition(candidates.count == 2)
        let b = candidates[1]
        precondition(b["canRevise"] as? Bool == true && b["revisionNotes"] as? [String] == [note.revisionLabel])
        var retest: [String: Any] = ["action": "retestDelivery", "id": jobs[1].id, "checkID": Identity.new()]
        do {
            _ = try await ws.mobile(method: "POST", path: "/action", body: retest, device: device)
            preconditionFailure("Accepted a stale test record")
        } catch is DispatchFailure {}
        retest["checkID"] = b["revisionCheckID"]
        _ = try await ws.mobile(method: "POST", path: "/action", body: retest, device: device)
        precondition(ws.library.pending.isEmpty)
        let change: [String: Any] = [
            "action": "reviseDelivery", "id": jobs[1].id, "requestID": Identity.new(), "text": "",
            "notes": [note.revisionLabel], "checkID": b["revisionCheckID"] as! String,
        ]
        for _ in 0..<2 {
            _ = try await ws.mobile(method: "POST", path: "/action", body: change, device: device)
        }
        precondition(ws.library.pending.count == 1)
        let revision = ws.library.pending[0]
        precondition(revision.sid == jobs[1].sid && revision.revisionOf == jobs[1].id)
        precondition(revision.prompt.contains(note.message) && revision.prompt.contains("示例行"))
        precondition(ws.library.reviewNotes[jobs[1].id] == [note])
        precondition(
            ws.saveTeamPreset(name: saved.name, members: saved.members, flow: .parallel, verificationCommand: script))
        precondition(ws.teamPresets.last?.verificationCommand == nil)
    }
}

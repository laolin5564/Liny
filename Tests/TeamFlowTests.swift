import AppKit
import Foundation

/// No engine, real project, Keychain, or network. Validate the durable Swift outbox and phone contract.
@main @MainActor
private enum TeamFlowTests {
    static func writePlanAndExecution() {
        func writer(_ id: String, _ path: String, _ repository: String = "A",
                    _ assignment: String = "", _ dependencies: [String] = []) -> PlannedWriter {
            PlannedWriter(id: id, repository: repository, name: id, assignment: assignment,
                          scopes: path.isEmpty ? [] : [path], dependencies: dependencies)
        }
        let a = writer("a", "Src/"), b = writer("b", "./src//test.swift")
        let rows = [a, b, writer("c", "src", "B"), writer("d", "src", "A", "【只读】检查"),
                    writer("e", "srcs"), writer("f", "")]
        precondition(PlannedWriter.intersections(rows) == [.init(first: "a", second: "b", path: "./src//test.swift")])
        precondition(PlannedWriter.summary(rows, readOnly: false).contains("未声明范围 · f"))
        precondition(PlannedWriter.intersections(rows, flow: .competition).isEmpty)
        precondition(PlannedWriter.intersections(rows, readOnly: true).isEmpty)
        let ordered = [writer("z", "src", "A", "", ["y"]), writer("y", "", "A", "只读", ["a"]), a]
        precondition(PlannedWriter.intersections(ordered).isEmpty)
        func member(_ id: String, _ sid: String, _ waiting: Bool) -> GroupMember {
            GroupMember(id: id, sid: sid, name: sid, agent: "codex", status: "", waiting: waiting, issue: "")
        }
        let stages = ExecutionNode.plan([member("new", "A", true), member("b", "B", false)]) {
            $0 == "A" ? ["old", "new"] : ["b"]
        }
        precondition(stages.map(\.attempt) == [2, 1] && stages.map(\.stage) == [1, 1])
    }

    static func main() async throws {
        writePlanAndExecution()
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
            let first = strategy == .parallel || strategy == .review
            precondition(ws.library.selected == (first ? jobs.first!.sid : jobs.last!.sid))
            let members = Set(jobs.map(\.sid))
            precondition(ws.openTabs.filter { members.contains($0.id) }.count == 1)
            let rows = ws.conversationsByProject[pid]!.filter { members.contains($0.id) }
            precondition(rows.count == 1 && rows[0].title == "核对样例")
            precondition(rows[0].id == ws.selectedProjectRowID)
            precondition(ws.conversationTeam(rows[0].id)?.members == jobs.map(\.sid))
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
        do {
            let members = ws.suggestedTeams.first { $0.id == "review" }!.members
            _ = try ws.dispatch(content: Draft(text: "中断预览"), pid: pid, sid: nil, recipients: members, flow: .review)
            let jobs = Array(ws.library.pending.suffix(3))
            var author = turn(jobs[0], at: 1)
            author.interrupted = true
            author.merge = "preview"
            author.files = [Change(path: "one.txt", kind: "modified", plus: 1, minus: 0, binary: false)]
            let reviewer = turn(jobs[1], at: 2, phase: "error")
            let lead = turn(jobs[2], at: 3, phase: "error")
            for row in [author, reviewer, lead] { ws.receive(Event(kind: "turn", turn: row)) }
            precondition(ws.teamRetryLabel(author) == "重试此步")
            precondition(ws.teamRetryLabel(reviewer) == nil && ws.teamRetryLabel(lead) == nil)
        }
        try exerciseFiveMemberReview(ws, pid: pid, file: file)
        try exerciseRecovery(ws, pid: pid)
        try await phoneAndPresets(ws, pid: pid)
        try await exercisePhoneTeam(ws, pid: pid)
        try await exercisePhoneDependencies(ws, pid: pid)
        try exerciseTeamDraft(ws, pid: pid, file: file)
        try exerciseProjectRows(ws, pid: pid)
        try exerciseReviewerReopen(ws, pid: pid)
        exerciseQueuedSidebarRequests(ws, pid: pid)
        exerciseGroupScope(ws, pid: pid)
        print("Team flow tests passed: four strategies, order, retry lineage, desktop/mobile receipts and legacy data")
    }

    static func exerciseProjectRows(_ ws: Workspace, pid: String) throws {
        let project = ws.project(pid)!
        let topic = "检查导出"
        let plain = Conversation(pid: pid, label: "复核 · " + topic, updated: 100, titleSource: .manual)
        let other = Project(path: Identity.root.appendingPathComponent("Other").path)
        let separate = Conversation(pid: other.id, label: topic)
        ws.library = Library(projects: [project, other], sessions: [plain, separate], selected: plain.id,
                             notifications: false, tabOrder: [plain.id])
        ws.library.pending = [ws.submission(sid: plain.id, project: project, content: Draft(text: topic), options: plain.options)]
        ws.prepareTeam()
        var draft = ws.teamDraft!
        let preset = ws.suggestedTeams.first { $0.id == "verify" }!
        draft.use(preset, members: preset.members)
        draft.prompt = topic
        draft.members.append(Recipient(options: ws.preset("codex"), slotID: Identity.new()))
        try ws.runTeam(draft)
        let jobs = Array(ws.library.pending.dropFirst())
        let ids = jobs.map(\.sid)
        let primary = ids[4]
        let group = jobs[0].groupID!
        var foreign = ws.submission(sid: separate.id, project: other, content: Draft(text: topic), options: plain.options)
        foreign.groupID = group
        ws.library.pending.append(foreign)
        func rows() -> [Conversation] { ws.conversationsByProject[pid]! }
        func focus() -> ConversationTeam.Focus { ws.conversationTeam(primary)!.focus(in: ws) }
        func receive(_ turn: Turn) { ws.receive(Event(kind: "turn", turn: turn)) }

        precondition(ws.listedConversations.count == 7 && rows().map(\.title) == [topic, plain.title])
        precondition(ws.conversationsByProject[other.id] == [separate])
        precondition(ws.conversationTeam(separate.id) == nil && ws.conversationTeam(plain.id) == nil)
        let groupRow = ws.groupSelection(group, in: primary)!
        precondition(ws.groupMembers(groupRow).map(\.sid) == ids)
        precondition(ids.allSatisfy { ws.listedProjectIndex($0) == 0 })
        precondition(ws.openTabs.map(\.id) == [plain.id, ids[0]] && focus().status == "提交中")
        ws.library.pending[2].rejection = "未能提交"
        precondition(focus().status == "未发出" && focus().sid == ids[1])
        ws.library.pending[2].rejection = nil
        for i in jobs.indices.reversed() {
            receive(turn(jobs[i], at: Double(i), phase: i == 0 ? "run" : "waiting"))
            precondition(rows().count == 2 && rows()[0].id == primary)
        }
        precondition(focus().sid == ids[0] && focus().status == "执行中")
        ws.library.tabOrder = [ids[0], plain.id] + ids.dropFirst()
        ws.library.selected = ids[2]
        ws.consolidateTeamTabs()
        precondition(ws.openTabs.map(\.id) == [ids[2], plain.id])
        ws.draft.text = "只给复核成员的说明"
        ws.select(ids[1])
        precondition(ws.openTabs.map(\.id) == [ids[1], plain.id] && ws.draft.isBlank)
        precondition(ws.conversation(ids[2])?.draft.text == "只给复核成员的说明")
        ws.moveSelection(1)
        precondition(ws.current?.id == plain.id)
        ws.moveSelection(-1)
        precondition(ws.current?.id == ids[0])

        receive(turn(jobs[0], at: 0))
        var question = turn(jobs[1], at: 1)
        question.questions = [ModelQuestion(id: "q", question: "选哪种格式？", options: ["甲", "乙"])]
        receive(question)
        var review = turn(jobs[3], at: 3, phase: "run")
        review.codexApproval = CodexApproval(id: "a", title: "运行检查", detail: "", choices: [])
        receive(review)
        precondition(focus().activity == .approval && focus().sid == ids[3])
        ws.selectProjectRow(primary)
        precondition(ws.library.selected == ids[3] && ws.revealTurnID == review.id)
        review.codexApproval = nil
        receive(review)
        precondition(focus().activity == .reply && focus().sid == ids[1])
        receive(turn(jobs[1], at: 1))
        precondition(focus().status == "复核中" && focus().sid == ids[3])
        for i in 2...3 { receive(turn(jobs[i], at: Double(i))) }
        receive(turn(jobs[4], at: 4, phase: "run"))
        precondition(focus().status == "汇总中")
        receive(turn(jobs[4], at: 4))
        precondition(focus().activity == nil && focus().sid == primary)
        precondition(rows().map(\.id) == [plain.id, primary] && rows()[1].updated == 5)
        ws.togglePin(ids[2])
        precondition(rows()[0].pinned && rows()[0].id == primary && rows()[0].updated == 5)
        ws.toggleProjectPin(primary)
        precondition(!rows()[1].pinned)
        ws.select(plain.id)
        ws.selectProjectRow(primary)
        precondition(ws.current?.id == primary && rows()[1].unread)
        ws.markRead(ids[0])
        precondition(rows()[1].unread && rows()[1].id == primary)
        ws.markTeamRead(ws.conversationTeam(primary)!)
        precondition(!rows()[1].unread && rows()[1].title == topic)
        ws.rename(primary, "汇总 · 保留手工标题")
        precondition(rows()[1].title == "汇总 · 保留手工标题")
        var followup = turn(jobs[2], at: 120, phase: "run")
        followup.jid = Identity.new()
        followup.groupID = nil
        followup.teamFlow = nil
        followup.teamInputs = nil
        receive(followup)
        precondition(rows().count == 2 && focus().sid == ids[2] && focus().status == "进行中")
        followup.phase = "done"
        receive(followup)
        precondition(rows()[0].id == primary && rows()[0].updated == 121 && rows()[0].unread)
        ws.archiveProjectRow(primary)
        precondition(rows() == [plain] && ws.library.selected == plain.id)
        precondition(ws.conversation(ids[2])?.unread == true && ws.openTabs.map(\.id) == [plain.id])
        precondition(ids.allSatisfy { ws.conversation($0)?.archived == true })
        ws.select(ids[0])
        precondition(ws.conversationTeam(ids[0]) == nil && rows().count == 2)
        ws.select(primary)
        precondition(rows().count == 2 && ws.conversationTeam(ids[0])?.primary == primary)
    }

    static func exerciseTeamDraft(_ ws: Workspace, pid: String, file: Attachment) throws {
        let guest = DraftMember(options: ws.preset("codex"), assignment: "检查测试")
        let plain = Draft(text: "检查样例", attachments: [file], members: [guest])
        let ref = SessionReference(sid: Identity.new(), kind: "session", title: "参考会话")
        var goal = plain, cited = plain, scoped = plain, proposal = plain
        goal.goalCommand = "echo ok"
        cited.sessionRefs = [ref]
        scoped.members?[0].writeScopes = ["Sources"]
        proposal.proposalJID = Identity.new()
        for source in [goal, cited, scoped, proposal, plain] {
            ws.newConversation(pid, force: true)
            let sid = ws.current!.id
            ws.draft = source
            ws.prepareTeam()
            var team = ws.teamDraft!
            team.prompt = "面板中改写的任务"
            try ws.runTeam(team)
            let restored = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
            let jobs = restored.pending.suffix(2)
            precondition(jobs.last?.assignment == guest.assignment && jobs.allSatisfy {
                $0.prompt == team.prompt && $0.attachments == [file] && $0.goalCommand == nil && $0.sessionRefs == nil
            })
            let expected = source == plain ? Draft() : source
            precondition(restored.sessions.first { $0.id == sid }?.draft == expected)
        }

        ws.newConversation(pid, force: true)
        let sid = ws.current!.id
        ws.draft = plain
        ws.prepareTeam()
        var team = ws.teamDraft!
        team.members.removeLast()
        try ws.runTeam(team)
        precondition(ws.conversation(sid)?.draft == plain)
        ws.select(sid)
        let withFile = Draft(text: plain.text, attachments: [file])
        ws.draft = withFile
        try ws.dispatch(
            content: Draft(text: plain.text), pid: pid, sid: nil, recipients: team.recipients,
            consumeDraft: true, editedFrom: withFile)
        precondition(ws.draft == withFile)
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
        // Missing inputs alone do not establish a successful summary.
        var empty = summary
        empty.blocks = []
        precondition(ws.phoneTurnStatus(empty) == "已结束 · 未交付 · 当时有 1 位成员未交付结果")
        empty.questions = [ModelQuestion(id: "clarify", question: "缺少输入，是否继续？", options: [])]
        precondition(ws.phoneTurnStatus(empty) == "等我回答")
        empty.questions = nil
        empty.teamMissing = []
        precondition(ws.phoneTurnStatus(empty) == "已结束 · 未交付")
        precondition(ws.phoneTurnStatus(summary) == "已汇总 · 当时有 1 位成员未交付结果")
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
        // The original summary still names the failed attempt, even while
        // the sender's current attempt and its delivery state have changed.
        precondition(updated[2]["inputSIDs"] as? [String] == [failed.sid, success.sid])
        precondition(updated[2]["missingSIDs"] as? [String] == [failed.sid])

        let index = ws.library.sessions.firstIndex { $0.id == success.sid }!
        let original = ws.library.sessions[index]
        ws.library.sessions[index].archived = true
        precondition(rows().count == 2 && rows().last?["retry"] == nil)
        precondition(ws.phoneTeam(for: original) == nil)
        precondition(rows().last?["inputSIDs"] as? [String] == [failed.sid])
        try rejects(summary)
        ws.library.sessions[index].archived = false
        ws.library.sessions[index].pid = Identity.new()
        precondition(rows().count == 2 && rows().last?["retry"] == nil)
        try rejects(summary)
        precondition(rows().last?["inputSIDs"] as? [String] == [failed.sid])
        ws.library.sessions[index] = original
        try ws.phoneRetryTeam(summary)
        precondition(ws.library.pending.last?.teamInputs == [fresh.id, success.id])
        precondition(rows().last?["missingSIDs"] as? [String] == [])
        try rejects(summary)
    }

    static func exerciseRetry(_ ws: Workspace, jobs: [Submission]) throws {
        let group = jobs[0].groupID!
        let selection = ws.groupSelection(group, in: jobs[0].sid)!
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
        precondition(ws.groupMembers(selection).map(\.id) == jobs.map(\.id))
        func graph() -> [ExecutionNode] {
            ExecutionNode.plan(ws.groupMembers(selection)) { ws.groupJobIDs(group, in: $0) }
        }
        let nodes = graph()
        precondition(nodes.map(\.stage) == [1, 1, 2])
        precondition(nodes[0].affectedBy.isEmpty && nodes[1].affectedBy.isEmpty)
        precondition(nodes[2].affectedBy == [nodes[0].title])
        precondition(nodes[2].inputs == [nodes[0].title, nodes[1].title])
        let report = ExecutionNode.report(nodes)
        precondition(report.contains("阶段 2") && report.contains("受影响") && !report.contains("保留本轮要求"))
        precondition(original.teamNotice?.contains("1") == true)
        precondition(ws.teamRetryLabel(failed) != nil && ws.teamRetryLabel(original) == nil)
        let count = ws.library.pending.count
        ws.draft.text = "汇总人的草稿"
        ws.retryTeam(failed)
        ws.retryTeam(failed)
        precondition(ws.library.pending.count == count + 1)
        let attempt = ws.library.pending.last!
        let members = Set(jobs.map(\.sid))
        let rows = ws.conversationsByProject[ws.current!.pid]!
        precondition(rows.filter { members.contains($0.id) }.map(\.id) == [original.sid])
        precondition(attempt.sid == failed.sid && attempt.id != failed.id && attempt.groupID == group)
        precondition(attempt.teamFlow == .synthesis && attempt.teamInputs == [])
        precondition(ws.teamRetryLabel(original) == nil)
        let replacement = turn(attempt, at: 4)
        ws.receive(Event(kind: "turn", turn: replacement))
        ws.receive(Event(kind: "turn", turn: failed))
        precondition(ws.groupMembers(selection).map(\.id) == [attempt.id, success.id, original.id])
        precondition(ws.teamRetryLabel(failed) == nil && ws.teamRetryLabel(original) == "重新汇总")
        let after = graph()
        precondition(after[0].attempt == 2 && after[2].previousInputs == [after[0].title])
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
        let attempts = ws.teamAttempts(selection)
        precondition(attempts.map(\.id) == [failed.id, replacement.id, success.id, original.id])
        precondition(ws.teamAttempts(GroupSelection(groupID: "", pid: selection.pid)).isEmpty)
        precondition(ws.teamAttempts(GroupSelection(groupID: Identity.new(), pid: selection.pid)).isEmpty)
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

private extension TeamFlowTests {
    static func exerciseReviewerReopen(_ ws: Workspace, pid: String) throws {
        let project = ws.project(pid)!
        let blank = Conversation(pid: pid)
        ws.library = Library(projects: [project], sessions: [blank], selected: blank.id,
                             notifications: false, tabOrder: [blank.id])
        // All three reviewers share the same title, provider and model. Only the IDs distinguish them.
        let members = (0..<5).map { _ in Recipient(options: ws.preset("codex"), slotID: Identity.new()) }
        try ws.runTeam(TeamDraft(members: Array(members.dropLast()), prompt: "核对清单", sid: blank.id,
                                 original: Draft(), flow: .review, lead: members.last))
        let jobs = ws.library.pending
        let ids = jobs.map(\.sid)
        precondition(jobs.count == 5 && Set(ids).count == 5)
        let group = jobs[0].groupID!
        let selection = GroupSelection(groupID: group, pid: pid)
        let primary = ids[4]
        let failed = turn(jobs[2], at: 3, phase: "error")
        let inbox = InboxSnapshots()
        func checkMember(_ sid: String) {
            precondition(ws.current?.id == sid && ws.currentGroup == group && ws.selectedProjectRowID == primary)
            precondition(ws.openTabs.map(\.id) == [blank.id, sid])
            precondition(ws.conversationsByProject[pid]?.map(\.id) == [primary])
            precondition(ws.conversationTeam(sid)?.members == ids && ids.allSatisfy { ws.listedProjectIndex($0) == 0 })
        }
        func checkTarget(_ jid: String, boardLane: BoardLane, inboxLane: InboxLane) {
            let board = BoardIndex(library: ws.library, turns: ws.turns, project: pid)
            let cards = board.cards.filter { $0.id == failed.sid }
            precondition(cards.count == 1 && cards[0].lane == boardLane && cards[0].revealID == jid)
            let item = inbox.current(library: ws.library, turns: ws.turns)[jid]
            precondition(item?.turn.sid == failed.sid && item?.lane == inboxLane)
        }
        checkMember(ids[0])
        var summary = turn(jobs[4], at: 5)
        summary.teamMissing = [failed.id]
        for row in [turn(jobs[0], at: 1), turn(jobs[3], at: 4), failed, turn(jobs[1], at: 2), summary] {
            ws.receive(Event(kind: "turn", turn: row))
        }
        checkTarget(failed.id, boardLane: .attention, inboxLane: .attention)
        ws.select(blank.id)
        ws.selectProjectRow(primary)
        checkMember(failed.sid)
        precondition(ws.history.map(\.id) == [failed.id])
        ws.draft.text = "第二位复核人的草稿"
        ws.retryTeam(failed)
        precondition(ws.outbox.count == 1)
        let retry = ws.outbox[0]
        precondition(retry.sid == failed.sid && retry.id != failed.id && retry.groupID == group)
        checkMember(failed.sid)

        ws.closeTab(failed.sid)
        precondition(ws.save())
        ws.library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(ws.openTabs.map(\.id) == [blank.id] && ws.lastClosedTab == failed.sid)
        ws.reopenTab()
        checkMember(failed.sid)
        precondition(ws.outbox == [retry] && ws.draft.text == "第二位复核人的草稿")
        ws.select(blank.id)
        ws.receive(Event(kind: "turn", turn: turn(retry, at: 6, phase: "run")))
        checkTarget(retry.id, boardLane: .running, inboxLane: .running)
        ws.selectProjectRow(primary)
        checkMember(failed.sid)
        precondition(ws.currentRunning?.id == retry.id && ws.outbox.isEmpty)
        ws.receive(Event(kind: "turn", turn: turn(retry, at: 6)))
        var late = failed
        late.error = "迟到的失败回执"
        ws.receive(Event(kind: "turn", turn: late))
        precondition(ws.history.first?.error == late.error)
        precondition(inbox.current(library: ws.library, turns: ws.turns)[failed.id]?.lane == .history)
        precondition(ws.groupMembers(selection)[2].id == retry.id)

        // A completed group opens at the summary. Reopen the closed reviewer into that very same tab.
        ws.closeTab(failed.sid)
        ws.selectProjectRow(primary)
        checkMember(primary)
        precondition(ws.draft.isBlank)
        ws.reopenTab()
        checkMember(failed.sid)
        precondition(ws.history.map(\.id) == [failed.id, retry.id] && ws.draft.text == "第二位复核人的草稿")
        precondition(ws.lastClosedTab == nil && ws.library.pending.isEmpty)
    }

    static func exerciseFiveMemberReview(_ ws: Workspace, pid: String, file: Attachment) throws {
        let roles = ["执行", "复核甲", "复核乙", "复核丙", "汇总"]
        let members = roles.map { role in
            var options = ws.preset("codex")
            options.mode = role == "执行" ? .edit : .ask
            return Recipient(options: options, assignment: role, slotID: Identity.new())
        }
        let request = Draft(text: "复核同一份候选", attachments: [file])
        try ws.dispatch(content: request, pid: pid, sid: nil, recipients: members, flow: .review)
        let jobs = Array(ws.library.pending.suffix(5))
        let group = jobs[0].groupID!
        let selection = GroupSelection(groupID: group, pid: pid)
        let ids = jobs.map(\.id)
        let dependencies: [[String]] = [[], [ids[0]], [ids[0]], [ids[0]], Array(ids.prefix(4))]
        precondition(jobs.compactMap(\.teamInputs) == dependencies)
        func receive(_ item: Turn) { ws.receive(Event(kind: "turn", turn: item)) }
        var failed = jobs.enumerated().map { turn($1, at: Double($0 + 1), phase: "error") }
        failed[0].error = "执行者额度耗尽"
        for item in failed { receive(item) }
        precondition(failed.filter { ws.teamRetryLabel($0) != nil }.map(\.id) == [ids[0]])

        // Check the actual outbox so a duplicate click or retry of a stale step
        // cannot silently submit another member's job.
        func retry(_ prior: Turn, _ inputs: [String]) -> Submission {
            let count = ws.library.pending.count
            ws.retryTeam(prior)
            ws.retryTeam(prior)
            precondition(ws.library.pending.count == count + 1)
            let job = ws.library.pending.last!
            precondition(job.sid == prior.sid && job.id != prior.id && job.groupID == group)
            precondition(job.teamFlow == .review && job.teamInputs == inputs)
            precondition(job.assignment == prior.assignment && job.prompt == request.text && job.attachments == [file])
            return job
        }

        let author = turn(retry(failed[0], []), at: 6)
        receive(author)
        var inputs = [author.id]
        for i in 1...3 {
            precondition(ws.teamRetryLabel(failed[4]) == nil)
            let job = retry(failed[i], [author.id])
            receive(turn(job, at: Double(i + 6), phase: i == 2 ? "error" : "done"))
            inputs.append(job.id)
        }
        var partial = turn(retry(failed[4], inputs), at: 10)
        partial.teamMissing = [inputs[2]]
        partial.blocks[0].body = "缺少复核乙"
        receive(partial)
        let rows = ws.groupMembers(selection).compactMap(\.turn)
        precondition(rows.filter { ws.teamRetryLabel($0) != nil }.map(\.id) == [inputs[2]])
        let repaired = turn(retry(rows[2], [author.id]), at: 11)
        receive(repaired)
        precondition(ws.teamRetryLabel(partial) == "重新汇总")
        var refreshed = inputs
        refreshed[2] = repaired.id
        let final = turn(retry(partial, refreshed), at: 12)
        receive(final)
        precondition(ws.teamRetryLabel(final) == nil)
        precondition(ws.groupMembers(selection).map(\.id) == refreshed + [final.id])
        let attempts = ws.teamAttempts(selection)
        precondition(attempts.count == 12 && attempts.contains(partial))
        precondition(attempts.filter { $0.sid == author.sid }.map(\.id) == [ids[0], author.id])
    }

    static func exerciseGroupScope(_ ws: Workspace, pid: String) {
        let source = ws.project(pid)!
        let other = Project(path: Identity.root.appendingPathComponent("OtherTeam").path)
        // Even two catalog entries for the same folder must keep separate teams.
        let twin = Project(path: source.path)
        let b = Conversation(pid: other.id)
        let c = Conversation(pid: twin.id)
        let author = Conversation(pid: pid, label: "执行", titleSource: .manual)
        let reviewer = Conversation(pid: pid, label: "复核", titleSource: .manual)
        ws.library = Library(
            projects: [twin, other, source], sessions: [b, c, author, reviewer],
            selected: b.id, notifications: false, tabOrder: [b.id])
        let group = Identity.new()
        let target = ws.preset("codex")
        func job(_ row: Conversation, _ project: Project, _ text: String) -> Submission {
            let attachment = Attachment(kind: "file", name: text, path: project.path + "/" + text)
            let draft = Draft(text: text, attachments: [attachment])
            var request = ws.submission(sid: row.id, project: project, content: draft, options: target, group: group)
            request.teamFlow = .relay
            request.teamInputs = []
            return request
        }
        var foreign = job(b, other, "乙组资料")
        foreign.rejection = "乙组未发出"
        let sameFolder = job(c, twin, "同路径另一组")
        var first = job(author, source, "甲执行资料")
        first.rejection = "甲组未发出"
        var second = job(reviewer, source, "甲复核资料")
        second.teamInputs = [first.id]
        ws.library.pending = [foreign, sameFolder, first, second]

        // Right-click A's sidebar row while B is selected. A menu action should
        // neither select B's team nor change B's pending or unread state.
        let selection = ws.groupSelection(group, in: reviewer.id)!
        let otherSelection = ws.groupSelection(group, in: b.id)!
        precondition(selection.pid == pid && selection.id != otherSelection.id)
        precondition(ws.groupSelection(group, in: Identity.new()) == nil)
        ws.focusedGroupSheet = selection
        precondition(ws.current?.id == b.id)
        precondition(ws.groupMembers(selection).map(\.id) == [first.id, second.id])
        precondition(ws.groupMembers(otherSelection).map(\.id) == [foreign.id])
        ws.retryTeamSubmission(foreign, in: selection)
        precondition(ws.library.pending[0].rejection == foreign.rejection)
        ws.retryTeamSubmission(first, in: selection)
        precondition(ws.library.pending[2].rejection == nil && ws.library.pending.count == 4)

        func receive(_ row: Turn) { ws.receive(Event(kind: "turn", turn: row)) }
        var outsider = turn(foreign, at: 1)
        outsider.questions = [ModelQuestion(id: "q", question: "乙组问题", options: [])]
        let unrelated = turn(sameFolder, at: 2)
        var wrongPath = turn(first, at: 3)
        wrongPath.jid = Identity.new()
        wrongPath.project = other.path
        wrongPath.blocks[0].body = "旧目录结果"
        let delivered = turn(first, at: 4)
        var failed = turn(second, at: 5, phase: "error")
        failed.teamInputs = [unrelated.id]
        for row in [outsider, unrelated, wrongPath, delivered, failed] { receive(row) }
        precondition(ws.groupMembers(selection).map(\.id) == [delivered.id, failed.id])
        precondition(ws.teamAttempts(selection).map(\.id) == [delivered.id, failed.id])
        precondition(ws.teamAttempts(otherSelection).map(\.id) == [outsider.id])
        let missing = GroupSelection(groupID: group, pid: Identity.new())
        precondition(ws.groupMembers(missing).isEmpty && ws.teamAttempts(missing).isEmpty)
        precondition(ws.teamRetryLabel(failed) == nil)
        ws.retryTeam(failed, in: selection)
        precondition(ws.library.pending.isEmpty)

        failed.teamInputs = [delivered.id]
        receive(failed)
        precondition(ws.teamRetryLabel(failed) == "重试此步")
        ws.retryTeam(failed, in: otherSelection)
        precondition(ws.library.pending.isEmpty)
        ws.retryTeam(failed, in: selection)
        ws.retryTeam(failed, in: selection)
        precondition(ws.library.pending.count == 1)
        let retry = ws.library.pending[0]
        precondition(retry.sid == reviewer.id && retry.teamInputs == [delivered.id])
        let repaired = turn(retry, at: 6)
        receive(repaired)
        precondition(ws.teamAttempts(selection).map(\.id) == [delivered.id, failed.id, repaired.id])
        precondition(ws.current?.id == b.id && ws.focusedGroupSheet == selection)
        let unread = ws.conversation(b.id)?.unread

        // Revalidate a stale menu at click time. A foreign-only selection cannot
        // open a draft. Mixed rows retain only the selected team's live attempts.
        ws.forwardResults([outsider, unrelated, failed], to: target, in: selection)
        precondition(ws.current?.id == b.id && ws.focusedGroupSheet == selection)
        ws.forwardResults([outsider, unrelated, wrongPath, failed, repaired, delivered], to: target, in: selection)
        precondition(ws.current?.pid == pid && ws.library.pending.isEmpty && ws.focusedGroupSheet == nil)
        precondition(ws.conversation(b.id)?.unread == unread)
        precondition(ws.draft.text.contains("甲复核资料") && ws.draft.text.contains("甲执行资料"))
        for text in ["乙组资料", "同路径另一组", "旧目录结果", failed.error] {
            precondition(!ws.draft.text.contains(text))
        }
        precondition(ws.draft.attachments == repaired.attachments + delivered.attachments)
    }
}

private extension TeamFlowTests {
    static func exerciseQueuedSidebarRequests(_ ws: Workspace, pid: String) {
        let project = ws.project(pid)!
        let solo = Conversation(pid: pid)
        let author = Conversation(pid: pid)
        let reviewer = Conversation(pid: pid)
        let group = Identity.new()
        let saved = ws.library
        let ready = ws.ready
        ws.ready = false
        ws.library = Library(projects: [project], sessions: [solo, author, reviewer], notifications: false)
        defer {
            ws.library.selected = nil
            for row in [solo, author, reviewer] { ws.deleteConversation(row.id) }
            ws.library = saved
            ws.ready = ready
            ws.refreshProject()
            ws.badge()
        }
        func frame(_ row: Conversation, at time: Double, _ phase: String = "done") -> Turn {
            let job = Submission(
                sid: row.id, project: project.path, prompt: "排队测试", mode: .ask, model: "", effort: "",
                auto: false, attachments: [], provider: "codex", groupID: row.id == solo.id ? nil : group)
            return turn(job, at: time, phase: phase)
        }
        func receive(_ value: Turn) { ws.receive(Event(kind: "turn", turn: value)) }
        func expect(_ target: Turn, line: UInt = #line) {
            let team = ws.conversationTeam(target.sid)
            if let team {
                let focus = team.focus(in: ws)
                let activity: SidebarActivity = target.needsReply ? .reply : .approval
                precondition(focus.sid == target.sid && focus.activity == activity, line: line)
            }
            let board = BoardIndex(library: ws.library, turns: ws.turns, project: pid)
            let card = board.cards.first { $0.id == target.sid }
            precondition(card?.lane == .attention && card?.revealID == target.id, line: line)
            ws.selectProjectRow(team?.primary ?? target.sid)
            precondition(ws.library.selected == target.sid && ws.revealTurnID == target.id, line: line)
        }

        let question = ModelQuestion(id: "q", question: "哪一种？", options: ["甲", "乙"])
        let approval = CodexApproval(id: "a", title: "运行检查", detail: "", choices: [])
        var first = frame(solo, at: 10)
        first.questions = [question]
        let queued = frame(solo, at: 30, "queued")
        receive(first)
        receive(queued)
        expect(first)

        // Replay another question with an equal timestamp, then move it earlier.
        var second = frame(solo, at: 10)
        second.questions = [question]
        receive(second)
        receive(second)
        expect(second)
        second.started = 9
        receive(second)
        expect(first)
        var run = frame(solo, at: 8, "run")
        run.codexApproval = approval
        receive(run)
        expect(run)
        run.codexApproval = nil
        receive(run)
        expect(first)
        first.questions?[0].answer = "甲"
        receive(first)
        expect(second)
        second.questions?[0].dismissed = true
        receive(second)
        ws.selectProjectRow(solo.id)
        precondition(ws.revealTurnID == nil && ws.history.last?.id == queued.id)

        // A running peer must not take the row away from a question or approval.
        var active = frame(author, at: 1, "run")
        receive(active)
        var waiting = frame(reviewer, at: 10)
        waiting.questions = [question]
        receive(waiting)
        var followUp = frame(reviewer, at: 20, "queued")
        followUp.groupID = nil
        receive(followUp)
        precondition(ws.conversationTeam(reviewer.id)?.primary == author.id)
        ws.select(author.id)
        expect(waiting)
        active.codexApproval = approval
        receive(active)
        receive(frame(author, at: 20, "queued"))
        expect(active)
        active.codexApproval = nil
        receive(active)
        expect(waiting)
        waiting.questions = nil
        receive(waiting)
        precondition(ws.conversationTeam(reviewer.id)?.focus(in: ws).activity == .active)
        ws.selectProjectRow(author.id)
        precondition(ws.current?.id == reviewer.id && ws.revealTurnID == nil)
    }
}

private extension TeamFlowTests {
    static func exercisePhoneDependencies(_ ws: Workspace, pid: String) async throws {
        // Same model and display name for every reviewer. Keep pending and
        // previous attempts distinct from the member's persistent session.
        let members = (0..<5).map { _ in Recipient(options: ws.preset("codex"), slotID: Identity.new()) }
        try ws.dispatch(content: Draft(text: "手机核对依赖"), pid: pid, sid: nil, recipients: members, flow: .review)
        let jobs = Array(ws.library.pending.suffix(5))
        let peers = jobs.dropLast().map(\.sid)
        let path = "/session?id=" + jobs[4].sid + "&details=1"
        let device = Identity.new()
        func read() async throws -> [[String: Any]] {
            let response = try await ws.mobile(method: "GET", path: path, body: [:], device: device)
            let group = response["team"] as! [String: Any]
            precondition(JSONSerialization.isValidJSONObject(group))
            return group["members"] as! [[String: Any]]
        }
        func receive(_ item: Turn) { ws.receive(Event(kind: "turn", turn: item)) }
        func rejectsRetry(_ item: Turn) async throws {
            let before = ws.library.pending
            do {
                _ = try await ws.mobile(method: "POST", path: "/action",
                    body: ["id": item.id, "action": "retryTeam"], device: device)
                preconditionFailure("Unexpected second submission")
            } catch is DispatchFailure {}
            precondition(ws.library.pending == before)
        }
        let rejected = ws.library.pending.firstIndex { $0.id == jobs[1].id }!
        ws.library.pending[rejected].rejection = "未发出"
        let pending = try await read()
        precondition(pending[0]["phase"] as? String == "pending")
        precondition(pending[1]["phase"] as? String == "rejected" && pending[1]["running"] as? Bool == false)
        precondition(pending[4]["inputSIDs"] as? [String] == peers)
        precondition(pending[4]["missingSIDs"] as? [String] == [])
        ws.library.pending[rejected].rejection = nil
        let first = ws.library.sessions.firstIndex { $0.id == jobs[0].sid }!
        ws.library.sessions[first].archived = true
        let visible = try await read()
        precondition(visible.count == 4 && visible[0]["stage"] as? String == "复核")
        precondition(visible[3]["inputSIDs"] as? [String] == Array(peers.dropFirst()))
        ws.library.sessions[first].archived = false

        var approval = turn(jobs[0], at: 1, phase: "run")
        approval.codexApproval = CodexApproval(id: "q", title: "确认执行", detail: "",
                                             choices: [.init(id: "ok", label: "继续")])
        receive(approval)
        for i in 1...4 { receive(turn(jobs[i], at: Double(i + 1), phase: "waiting")) }
        let waiting = try await read()
        precondition(waiting[0]["needsReply"] as? Bool == true && waiting[0]["phase"] as? String == "run")
        for reviewer in waiting[1...3] {
            precondition(reviewer["phase"] as? String == "waiting")
            precondition(reviewer["inputSIDs"] as? [String] == [jobs[0].sid])
            precondition(reviewer["missingSIDs"] as? [String] == [])
        }

        receive(turn(jobs[0], at: 1))
        var question = turn(jobs[1], at: 2)
        question.questionOnly = true
        question.questions = [ModelQuestion(id: "q", question: "要保留吗？", options: [])]
        receive(question)
        var collect = turn(jobs[2], at: 3, phase: "error")
        collect.recoverable = true
        receive(collect)
        receive(turn(jobs[3], at: 4, phase: "error"))
        let stuck = try await read()
        precondition(stuck[1]["needsReply"] as? Bool == true && stuck[1]["retry"] == nil)
        precondition(stuck[1]["phase"] as? String == "done" && stuck[1]["delivered"] as? Bool == false)
        precondition(stuck[2]["recoverable"] as? Bool == true && stuck[2]["retry"] == nil)
        precondition(stuck[3]["phase"] as? String == "error" && stuck[3]["retry"] as? String == "重试此步")
        precondition(stuck[4]["missingSIDs"] as? [String] == [])
        try await rejectsRetry(question)
        try await rejectsRetry(collect)
        question.questions?[0].answer = "保留"
        question.responseJID = Identity.new()
        receive(question)
        let answered = try await read()
        precondition(answered[1]["needsReply"] as? Bool == false && answered[1]["retry"] == nil)
        try await rejectsRetry(question)
        var reply = turn(jobs[1], at: 6)
        reply.jid = question.responseJID!
        reply.questionSource = question.id
        receive(reply)
        var lead = turn(jobs[4], at: 5)
        lead.teamInputs = [jobs[0].id, reply.id, jobs[2].id, jobs[3].id]
        lead.teamMissing = [jobs[2].id, jobs[3].id]
        receive(lead)
        let partial = try await read()
        precondition(partial[1]["needsReply"] as? Bool == false && partial[1]["id"] as? String == reply.id)
        precondition(partial[4]["inputSIDs"] as? [String] == peers)
        precondition(partial[4]["missingSIDs"] as? [String] == [jobs[2].sid, jobs[3].sid])
        receive(turn(jobs[2], at: 3))
        let recovered = try await read()
        precondition(recovered[2]["id"] as? String == collect.id && recovered[2]["attempts"] as? Int == 1)
        precondition(recovered[4]["retry"] as? String == "重新汇总")
        precondition(recovered[4]["missingSIDs"] as? [String] == [jobs[2].sid, jobs[3].sid])
    }
}

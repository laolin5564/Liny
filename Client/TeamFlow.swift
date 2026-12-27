import Foundation

enum TeamFlow: String, CaseIterable, Codable {
    case parallel, synthesis, relay, review, competition

    var title: String {
        switch self {
        case .parallel: return "直接并行"
        case .synthesis: return "并行后汇总"
        case .relay: return "顺序接力"
        case .review: return "先做后评"
        case .competition: return "方案竞赛"
        }
    }
    var hasLead: Bool { self == .synthesis || self == .review }
    var minimumCount: Int { self == .parallel ? 1 : self == .review ? 3 : 2 }
    var minimumMessage: String {
        switch self {
        case .parallel, .synthesis: return "请添加成员。"
        case .relay: return "接力需要至少两位成员。"
        case .review: return "请分别添加执行和复核成员。"
        case .competition: return "请添加至少两位候选，也可选择同一智能体的不同模型。"
        }
    }
    var explanation: String {
        switch self {
        case .parallel: return "成员同时开始，各自交付。可并排对照，或把结果交给另一位。"
        case .synthesis: return "成员独立回答。全部结束后，汇总人对照证据，指出分歧和缺失。"
        case .relay: return "按列表顺序执行。每一步都会收到前面的结果、补充要求和待合并差异。"
        case .review: return "首位先执行，其余成员拿到结果后并行复核，最后由汇总人给出结论。"
        case .competition: return "各自从同一项目版本开始，交付后在本机分别验收。由你决定采纳哪份改动。"
        }
    }
    func stage(at index: Int, count: Int) -> String? {
        switch self {
        case .parallel: return nil
        case .competition: return "候选 \(index + 1)"
        case .synthesis: return index == count - 1 ? "汇总" : nil
        case .relay: return "第 \(index + 1) 步"
        case .review: return index == count - 1 ? "汇总" : index == 0 ? "执行" : "复核"
        }
    }
    func inputs(earlier: [Submission], final: Bool) -> [String] {
        switch self {
        case .parallel, .competition: return []
        case .synthesis: return final ? earlier.map(\.jid) : []
        case .relay: return earlier.map(\.jid)
        case .review: return final ? earlier.map(\.jid) : earlier.prefix(1).map(\.jid)
        }
    }
}

/// The sidebar and tab strip share one entry per task. The underlying sessions
/// remain independent, including their drafts, retries and ordinary follow-ups.
struct ConversationTeam: Equatable {
    let id: String
    let flow: TeamFlow
    let members: [String]
    let primary: String
    let title: String

    var summary: String { "\(flow.title) · \(members.count) 位成员" }

    struct Focus {
        let sid: String
        let activity: SidebarActivity?
        let status: String?
    }

    /// Read live state only for visible rows. Waiting dependents shouldn't
    /// mask the active step, and an unanswered question needs a direct route.
    @MainActor func focus(in ws: Workspace) -> Focus {
        enum Priority: Int {
            case idle, waiting, submitting, failed, offline, running, conflict, rejected, reply, approval
        }
        var best = Focus(sid: primary, activity: nil, status: nil)
        var priority = Priority.idle
        for sid in members {
            func consider(_ rank: Priority, _ activity: SidebarActivity, _ status: String? = nil) {
                guard rank.rawValue > priority.rawValue else { return }
                best = Focus(sid: sid, activity: activity, status: status ?? activity.rawValue)
                priority = rank
            }
            let running = ws.runningTurn(in: sid)
            let latest = ws.turns[sid]?.last
            if let request = ws.sidebarRequest(in: sid) {
                consider(request.activity == .approval ? .approval : .reply, request.activity)
            }
            if let pending = ws.library.pending.last(where: { $0.sid == sid }) {
                if pending.rejection != nil { consider(.rejected, .failed, "未发出") }
                else { consider(.submitting, .active, "提交中") }
            } else if running == nil {
                if latest?.conflicts.isEmpty == false { consider(.conflict, .conflict) }
                if latest?.failure == true { consider(.failed, .failed) }
            }
            guard let running else { continue }
            switch running.phase {
            case "waiting", "queued": consider(.waiting, .active, "等待中")
            case "offline": consider(.offline, .active, "待重连")
            default:
                let status: String?
                switch running.teamFlow {
                case .relay: status = running.teamStage
                case .competition: status = "竞赛中"
                case .review, .synthesis: status = running.teamStage.map { $0 + "中" }
                default: status = nil
                }
                consider(.running, .active, status)
            }
        }
        return best
    }

    @MainActor static func index(in ws: Workspace) -> [String: Self] {
        struct Key: Hashable {
            let project, group: String
        }
        var pending = [String: Submission]()
        for job in ws.library.pending where job.groupID?.isEmpty == false { pending[job.sid] = job }
        guard !pending.isEmpty || !ws.latestGroupIDs.isEmpty else { return [:] }

        // Library order is dispatch order. Sorting by completion time would
        // change the representative and scroll target on every delivery.
        var groups = [Key: [Conversation]]()
        for row in ws.library.sessions where !row.archived {
            guard let group = pending[row.id]?.groupID ?? ws.latestGroupIDs[row.id] else { continue }
            groups[Key(project: row.pid, group: group), default: []].append(row)
        }
        var index = [String: Self]()
        for (key, rows) in groups where rows.count > 1 {
            let jobs = rows.map { row -> (flow: TeamFlow, inputs: Int) in
                if let job = pending[row.id] { return (job.teamFlow ?? .parallel, job.teamInputs?.count ?? 0) }
                let turn = ws.latestGroupTurn(key.group, in: row.id)
                return (turn?.teamFlow ?? .parallel, turn?.teamInputs?.count ?? 0)
            }
            let flow = jobs[0].flow
            let slot: Int
            if flow.hasLead {
                slot = jobs.firstIndex { $0.inputs >= (flow == .review ? 2 : 1) } ?? 0
            } else if flow == .relay {
                slot = jobs.indices.max { jobs[$0].inputs < jobs[$1].inputs } ?? 0
            } else {
                slot = 0
            }
            let primary = rows[slot]
            var title = primary.title
            if primary.titleSource != .manual, flow != .parallel {
                // A member may have been archived, so the original step number
                // cannot be inferred from the visible position.
                let pattern: String
                switch flow {
                case .review: pattern = "^(执行|复核|汇总) · "
                case .relay: pattern = "^第 [0-9]+ 步 · "
                case .competition: pattern = "^候选 [0-9]+ · "
                case .synthesis: pattern = "^汇总 · "
                case .parallel: pattern = ""
                }
                title = title.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            }
            let team = Self(id: key.group, flow: flow, members: rows.map(\.id), primary: primary.id, title: title)
            for sid in team.members { index[sid] = team }
        }
        return index
    }
}

struct SidebarRequest: Equatable {
    let jid: String
    let activity: SidebarActivity

    init?(_ turn: Turn) {
        if turn.pendingApproval != nil {
            activity = .approval
        } else if turn.needsReply {
            activity = .reply
        } else {
            return nil
        }
        jid = turn.id
    }
}

enum SidebarActivity: String {
    case approval = "待批准"
    case reply = "待回复"
    case active = "进行中"
    case conflict = "有冲突"
    case failed = "未完成"

    init?(latest: Turn?, running: Bool) {
        if let request = latest.flatMap(SidebarRequest.init) {
            self = request.activity
        } else if running {
            self = .active
        } else if latest?.conflicts.isEmpty == false {
            self = .conflict
        } else if latest?.failure == true {
            self = .failed
        } else {
            return nil
        }
    }
}

struct GroupMember: Identifiable {
    var id: String
    var sid: String
    var name: String
    var agent: String
    var status: String
    var waiting: Bool
    var issue: String
    var turn: Turn?
    var stage: String?
    var assignment: String?
    var flow: TeamFlow?
    var verificationCommand: String?
    var pending: Submission?

    var label: String {
        guard let stage, stage != "并行" else { return name }
        return stage + " · " + name
    }
    func tabLabel(in members: [GroupMember]) -> String {
        let copies = members.filter { $0.label == label }
        guard copies.count > 1 else { return label }
        let models = Set(copies.compactMap { $0.turn?.shortModel })
        if models.count == copies.count, let turn { return label + " · " + turn.shortModel }
        return label + " " + String((copies.firstIndex { $0.sid == sid } ?? 0) + 1)
    }
    var warning: Bool {
        !issue.isEmpty || turn?.phase == "cancelled" || turn?.teamNotice != nil
            || turn?.pendingApproval != nil || turn?.canApply == true
    }
}

@MainActor extension Workspace {
    func selectSidebarConversation(_ sid: String) {
        select(sid)
        if library.selected == sid, let target = sidebarRequest(in: sid) { revealTurnID = target.jid }
    }

    func selectProjectRow(_ id: String) {
        guard let team = conversationTeam(id) else { selectSidebarConversation(id); return }
        let focus = team.focus(in: self)
        if focus.activity == .approval || focus.activity == .reply {
            selectSidebarConversation(focus.sid)
        } else if let selected = library.selected, team.members.contains(selected) {
            select(selected)
        } else {
            select(focus.sid)
        }
    }

    var currentGroup: String? {
        guard let id = library.selected else { return nil }
        return library.pending.last { $0.sid == id && !($0.groupID ?? "").isEmpty }?.groupID ?? latestGroupIDs[id]
    }

    // A context menu can open a group in another project without selecting it.
    func groupSelection(_ group: String, in sid: String) -> GroupSelection? {
        guard !group.isEmpty, let row = conversation(sid) else { return nil }
        return GroupSelection(groupID: group, pid: row.pid)
    }

    func groupMembers(_ selection: GroupSelection) -> [GroupMember] {
        guard let scope = project(selection.pid) else { return [] }
        return groupMembers(selection.groupID, visibleIn: scope)
    }

    private func groupMembers(_ group: String, visibleIn scope: Project) -> [GroupMember] {
        guard !group.isEmpty else { return [] }
        let pending = Dictionary(grouping: library.pending.filter { $0.groupID == group }, by: \.sid)
        // Groups use one session per participant. A manual retry keeps that
        // session, and the newest submitted attempt wins over late old events.
        var members = library.sessions.compactMap { s -> GroupMember? in
            if s.archived || s.pid != scope.id { return nil }
            if let p = pending[s.id]?.last {
                guard scope.matchesFolder(p.project) else { return nil }
                return GroupMember(
                    id: p.id, sid: s.id, name: p.botName ?? AgentInfo.short(p.agent), agent: p.agent,
                    status: p.rejection == nil ? "正在提交" : "未发出", waiting: p.rejection == nil,
                    issue: p.rejection ?? "", assignment: p.assignment, flow: p.teamFlow,
                    verificationCommand: p.verificationCommand, pending: p)
            }
            guard let t = latestGroupTurn(group, in: s.id) else { return nil }
            guard scope.matchesFolder(t.project) else { return nil }
            return GroupMember(
                id: t.id, sid: s.id, name: t.person, agent: t.agent,
                status: t.done && !t.needsReply && !t.files.isEmpty ? t.mergeTitle : t.title, waiting: !t.done,
                issue: t.error.isEmpty ? t.mergeError : t.error, turn: t, stage: t.teamStage,
                assignment: t.assignment, flow: t.teamFlow, verificationCommand: t.verificationCommand)
        }
        for index in members.indices where members[index].flow == .competition || members[index].pending != nil {
            members[index].stage = members[index].flow?.stage(at: index, count: members.count)
        }
        return members
    }

    /// Include earlier attempts, excluding ordinary follow-ups in the same sessions.
    func teamAttempts(_ selection: GroupSelection) -> [Turn] {
        guard let scope = project(selection.pid) else { return [] }
        return groupMembers(selection.groupID, visibleIn: scope).flatMap { member in
            groupJobIDs(selection.groupID, in: member.sid).compactMap { jid -> Turn? in
                guard let item = indexedTurn(jid, in: member.sid), scope.matchesFolder(item.project) else { return nil }
                return item
            }
        }
    }

    /// Map each original attempt to the newest result of the *same* member.
    /// A stale reviewer cannot be paired with a producer it has never seen.
    private func teamRetryPlan(_ turn: Turn, visible: [GroupMember]? = nil)
        -> (ids: [String], action: String?, hint: String?)?
    {
        guard turn.done, turn.recoverable != true, let group = turn.groupID, !group.isEmpty else { return nil }
        let members: [GroupMember]
        if let visible {
            members = visible
        } else {
            guard let selection = groupSelection(group, in: turn.sid) else { return nil }
            members = groupMembers(selection)
        }
        guard members.first(where: { $0.sid == turn.sid })?.id == turn.id else { return nil }
        if turn.teamFlow == .competition {
            guard turn.runningCheck == nil,
                turn.phase != "done" || turn.files.isEmpty
                    || turn.verifications?.last?.passedCheck != true
            else { return nil }
            return ([], "重跑候选", nil)
        }
        let inputs = turn.teamInputs ?? []
        let sourceIDs = Set(inputs)
        var sources = [String: Turn]()
        for member in members where !inputs.isEmpty {
            guard let original = groupJobIDs(group, in: member.sid).first(where: {
                sourceIDs.contains($0) && indexedTurn($0, in: member.sid)?.project == turn.project
            }) else { continue }
            guard let latest = member.turn, latest.project == turn.project, latest.done else { return nil }
            sources[original] = latest
        }
        let rows = inputs.compactMap { sources[$0] }
        guard inputs.count == rows.count else { return nil }
        let ids = rows.map(\.id)
        for (index, row) in rows.enumerated() {
            let expected =
                turn.teamFlow == .relay
                ? Array(ids.prefix(index))
                : turn.teamFlow == .review && index > 0 ? Array(ids.prefix(1)) : []
            if (row.teamInputs ?? []) != expected {
                let name = turn.teamFlow == .review ? row.person + " 的复核" : "第 \(index + 1) 步"
                return (ids, nil, "前序结果已更新，请先重跑" + name + "。")
            }
        }
        if !rows.isEmpty {
            if let last = rows.last, !turn.isTeamSummary && !last.teamHasResult {
                return (ids, nil, "请先补齐" + (last.teamStage ?? last.person) + "的结果。")
            }
            if turn.isTeamSummary && !rows.contains(where: \.teamHasResult) {
                return (ids, nil, "还没有能用于汇总的结果。")
            }
        }
        if !turn.teamHasResult { return (ids, "重试此步", nil) }
        // Recovery of a failed download completes the original ID in place.
        let recovered = rows.contains { turn.teamMissing?.contains($0.id) == true && $0.teamHasResult }
        if ids != inputs || recovered {
            return (ids, turn.isTeamSummary ? "重新汇总" : "按新结果重跑", nil)
        }
        return nil
    }

    func teamRetryLabel(_ turn: Turn) -> String? { teamRetryPlan(turn)?.action }
    func teamRetryHint(_ turn: Turn) -> String? { teamRetryPlan(turn)?.hint }

    func retryTeam(_ turn: Turn, in selection: GroupSelection? = nil) {
        guard let current = indexedTurn(turn.id, in: turn.sid), current.groupID == turn.groupID else { return }
        if let selection, current.groupID != selection.groupID || conversation(turn.sid)?.pid != selection.pid {
            return
        }
        do { try enqueueTeamRetry(current) } catch { tell(error.localizedDescription) }
    }

    func retryTeamSubmission(_ request: Submission, in selection: GroupSelection) {
        guard let current = groupMembers(selection).first(where: { $0.sid == request.sid })?.pending,
            current.id == request.id, current.rejection != nil
        else { return }
        retry(current)
    }

    func phoneRetryTeam(_ turn: Turn) throws {
        guard let session = library.sessions.first(where: { $0.id == turn.sid && !$0.archived }),
            let project = project(session.pid), let group = turn.groupID, !group.isEmpty
        else { throw DispatchFailure("找不到这个团队任务。") }
        // Recheck the latest attempt and its dependencies inside the same main-actor
        // transaction that saves the new job. A lost reply cannot cause a second rerun.
        let visible = groupMembers(group, visibleIn: project)
        guard let current = visible.first(where: { $0.sid == turn.sid && $0.id == turn.id })?.turn,
            localOps[turn.id] == nil, !current.phoneAwaitingContinuation
        else { throw DispatchFailure("这一步的状态已更新，请刷新后查看。") }
        try enqueueTeamRetry(current, visible: visible)
    }

    private func enqueueTeamRetry(_ turn: Turn, visible: [GroupMember]? = nil) throws {
        guard let group = turn.groupID, let plan = teamRetryPlan(turn, visible: visible),
            let session = library.sessions.first(where: { $0.id == turn.sid }),
            let project = project(session.pid), project.matchesFolder(turn.project)
        else { throw DispatchFailure("任务或前序结果已更新，请刷新后查看。") }
        guard plan.action != nil else { throw DispatchFailure(plan.hint ?? "这一步无需重跑。") }
        guard isEnabled(turn.agent) else { throw DispatchFailure(disabledMessage(turn.agent)) }
        let botID = turn.botID.flatMap { $0.isEmpty ? nil : $0 }
        let options = Options(
            mode: turn.mode, model: turn.model, effort: turn.effort, auto: turn.auto, provider: turn.agent,
            botID: botID, codexAccess: turn.codexAccess, codexFast: turn.codexFast)
        if botID != nil, bot(options)?.options.agent != turn.agent {
            throw DispatchFailure("Bot 配置已更改，请重新选择成员。")
        }
        var retry = turn.retryContent
        if turn.questionSource != nil {
            retry.text = answeredThread(turn).map { $0.retryContent.text }.joined(separator: "\n\n")
        }
        var request = submission(
            sid: turn.sid, project: project, content: retry,
            options: options, group: group, assignment: turn.assignment ?? "")
        if turn.teamFlow == .competition {
            request.verificationCommand = turn.verificationCommand
            request.auto = false
        }
        request.teamFlow = turn.teamFlow
        request.teamInputs = turn.teamFlow == nil ? nil : plan.ids
        library.pending.append(request)
        guard save() else {
            library.pending.removeAll { $0.id == request.id }
            throw DispatchFailure("Mac 无法保存任务，这一步还没有重跑。")
        }
        if ready { bridge.post(request) } else { connect() }
    }
}

extension Turn {
    func teamTiming(at now: TimeInterval) -> String {
        let end = ended > 0 ? ended : now
        guard accepted >= started && accepted > 0 && accepted <= end else {
            return "提交后 " + Turn.timeLabel(end - started)
        }
        return "启动前 " + Turn.timeLabel(accepted - started) + "   启动后 " + Turn.timeLabel(end - accepted)
    }
}

extension Turn {
    var teamHasResult: Bool {
        guard phase == "done", interrupted != true, !needsReply else { return false }
        if questionOnly == true && files.isEmpty && written.isEmpty && conflicts.isEmpty { return false }
        return !files.isEmpty || !written.isEmpty || !conflicts.isEmpty
            || blocks.contains {
                ($0.kind == "text" && !$0.body.trimmed.isEmpty)
                    || (["consult", "subagent"].contains($0.kind) && $0.state == "ok" && !$0.detail.trimmed.isEmpty)
            }
    }

    fileprivate var retryContent: Draft {
        // Inherited attachments come from the newly selected upstream attempts.
        // Preserve only this participant's original request and delivered changes.
        let inherited = Set(teamInherited ?? [])
        var files = attachments.filter { !inherited.contains($0.id) }
        var ids = Set(files.map(\.id))
        var text = prompt
        for block in blocks where block.kind == "steer" && block.state == "sent" {
            if !block.body.trimmed.isEmpty { text += "\n\n用户补充要求\n" + block.body }
            files += (block.attachments ?? []).filter { ids.insert($0.id).inserted }
        }
        return Draft(text: text, attachments: files)
    }
}

extension Recipient {
    /// Derive competition options without changing the user's regular team defaults.
    var candidate: Recipient {
        var copy = self
        if copy.options.mode == .ask { copy.options.mode = .edit }
        copy.options.auto = false
        return copy
    }
}

extension TeamFlow {
    static func validCheckCommand(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.trimmed.isEmpty && !value.utf8.contains(0)
    }
}

extension CandidateCheck {
    var passedCheck: Bool { state == "passed" && exitCode == 0 }
    var checkTitle: String {
        switch state {
        case "running": return "验收中"
        case "passed": return passedCheck ? "验收通过" : "退出码异常"
        case "failed": return "验收未通过"
        case "error": return "验收出错"
        case "cancelled": return "验收已停止"
        case "interrupted": return "验收中断"
        default: return "验收状态未知"
        }
    }

    func elapsed(at now: TimeInterval) -> String {
        let interval = max(0, (ended > 0 ? ended : now) - started)
        return interval < 60 ? String(format: "%.1f 秒", interval) : Turn.timeLabel(interval)
    }

    func logURL(job: String) -> URL? {
        func token(_ value: String) -> Bool {
            value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard token(job), token(id) else { return nil }
        return Identity.root.appending(path: "Runs/\(job)/checks/\(id)/output.log")
    }
}

extension Turn {
    var runningCheck: CandidateCheck? { verifications?.last(where: { $0.state == "running" }) }

    var canVerify: Bool {
        phase == "done" && runningCheck == nil && (goal != nil || teamFlow == .competition || !files.isEmpty)
    }

    func verifyRequest(command: String) -> [String: String]? {
        guard canVerify, TeamFlow.validCheckCommand(command) else { return nil }
        return ["op": "verify", "jid": id, "command": command]
    }

    var stopCheckRequest: [String: String]? {
        guard let check = runningCheck else { return nil }
        return ["op": "cancelCheck", "jid": id, "checkID": check.id]
    }

    /// Measure execution and receipt of the original patch, never a later recheck.
    var candidateSeconds: Int? {
        guard let end = verifications?.first?.started, accepted > 0, end >= accepted else { return nil }
        return Int(end - accepted)
    }

    var candidateStatus: String {
        if phase != "done" { return title }
        if files.isEmpty { return "未提交改动" }
        if merge == "applied" && !written.isEmpty { return "已采纳" }
        if merge == "unchanged" { return "项目已有相同内容" }
        return mergeTitle
    }
}

/// A comparison is a reading suggestion, never an automatic merge decision.
/// Source is the candidate digest. Different candidates should have different
/// digests. Only the group's starting snapshot must match across candidates.
struct CompetitionComparison {
    var recommendedID: String?
    var explanation = ""
    var passed = 0

    init(_ members: [GroupMember]) {
        let turns = members.compactMap(\.turn)
        let delivered = turns.filter { $0.phase == "done" }
        var choices = delivered.filter {
            !$0.needsReply && !$0.files.isEmpty && $0.verifications?.last?.passedCheck == true
        }
        passed = choices.count
        if turns.contains(where: \.needsReply) {
            explanation = "有候选在等你回答，答复后再比较各自的验收结果。"
            return
        }
        guard !members.contains(where: \.waiting), !turns.contains(where: { $0.runningCheck != nil }) else {
            explanation = "仍有候选在运行，全部结束后再比较。"
            return
        }
        guard let first = delivered.first, let group = first.groupID, !group.isEmpty,
            let snapshot = first.teamSnapshot, !snapshot.isEmpty,
            delivered.allSatisfy({
                $0.teamFlow == .competition && $0.groupID == group && $0.project == first.project
                    && $0.teamSnapshot == snapshot
            })
        else {
            explanation = delivered.isEmpty ? "还没有交付的方案。" : "起始版本不同或未知，请分别查看改动。"
            return
        }
        guard let reference = first.verifications?.last, !reference.host.isEmpty,
            TeamFlow.validCheckCommand(reference.command),
            delivered.allSatisfy({ turn in
                guard let last = turn.verifications?.last else { return false }
                return last.command == reference.command && last.host == reference.host
            })
        else {
            explanation = "最新验收的命令或主机不一致，或缺少记录。可用同一条命令重新验收。"
            return
        }
        guard !choices.isEmpty else {
            explanation = "没有同时通过验收并提交改动的候选，仍可手动查看和采纳。"
            return
        }
        guard
            choices.allSatisfy({ turn in
                guard let source = turn.verifications?.last?.source, !source.isEmpty else { return false }
                return turn.verifications?.allSatisfy { $0.source.isEmpty || $0.source == source } == true
            })
        else {
            explanation = "验收的候选版本有变化或缺少记录，请先核对差异。"
            return
        }
        var reason = "唯一通过验收且提交改动的方案。"
        if choices.count > 1, let fewest = choices.map({ $0.files.count }).min() {
            choices = choices.filter { $0.files.count == fewest }
            reason = "通过验收的方案中，改动文件最少。"
        }
        if choices.count > 1, !choices.contains(where: { $0.files.contains(where: \.binary) }),
            let smallest = choices.map({ $0.totalPlus + $0.totalMinus }).min()
        {
            choices = choices.filter { $0.totalPlus + $0.totalMinus == smallest }
            reason = "同样通过且文件数相同，增删行数最少。"
        }
        let seconds = choices.compactMap(\.candidateSeconds)
        if choices.count > 1, seconds.count == choices.count, let fastest = seconds.min() {
            choices = choices.filter { $0.candidateSeconds == fastest }
            reason = "同样通过，按文件数和可比的增删行数筛选后，从启动到交付用时最短。"
        }
        if choices.count == 1 {
            recommendedID = choices[0].id
            explanation = reason
        } else {
            explanation = "有 \(choices.count) 份通过的方案表现相当，请对照差异决定。"
        }
    }
}

@MainActor extension Workspace {
    func sendCheckRequests(_ requests: [[String: String]]) {
        guard !requests.isEmpty else { return }
        guard ready else {
            connect()
            tell("正在恢复本地服务，请稍后重试。")
            return
        }
        for request in requests { bridge.post(request) }
    }
}

// A public, bounded summary for the selected thread. Reading a teammate's
// status must not open their conversation or clear their unread marker.
@MainActor extension Workspace {
    func phoneTeam(for session: Conversation) -> [String: Any]? {
        let group = phoneGroup(session.id, requests: library.pending)
        guard !group.isEmpty, let project = project(session.pid) else { return nil }
        let members = groupMembers(group, visibleIn: project)
        guard members.contains(where: { $0.sid == session.id }) else { return nil }
        let flow = members.compactMap { $0.turn?.teamFlow ?? $0.pending?.teamFlow }.first ?? .parallel
        let now = Date.now.timeIntervalSince1970
        // A handoff references an exact attempt, including a prior attempt of a
        // member who has since retried. Index only visible inputs during the usage scan.
        let inputs = members.map { $0.turn?.teamInputs ?? $0.pending?.teamInputs ?? [] }
        let referenced = Set(inputs.joined())
        var inputOwners = [String: String]()
        var rows = members.map { member -> [String: Any] in
            let turn = member.turn
            let status = turn.map { item in
                if item.pendingApproval != nil { return "待批准" }
                if item.needsReply { return "等我回答" }
                if item.phoneAwaitingContinuation { return "已答复，等待接续" }
                return phoneTurnStatus(item)
            } ?? member.status
            let pendingStage = member.flow == .competition ? nil : member.pending?.phoneStage
            var row: [String: Any] = [
                "id": member.id, "sid": member.sid, "name": member.name,
                "stage": pendingStage ?? member.stage ?? "并行",
                "status": status,
                "phase": turn?.phase ?? (member.waiting ? "pending" : "rejected"),
                "needsReply": turn?.needsReply == true || turn?.pendingApproval != nil,
                "running": member.waiting, "delivered": turn?.teamHasResult == true,
                "model": turn?.shortModel ?? member.pending?.model ?? "",
            ]
            if let role = member.assignment { row["assignment"] = role.teamExcerpt }
            if !member.issue.isEmpty { row["issue"] = member.issue.teamExcerpt }
            if let turn {
                row["timing"] = TeamUsageSummary.timing(turn, at: now)
                row["verification"] = turn.verifications?.last?.phoneValue
                row["snapshot"] = turn.teamSnapshot.map { String($0.prefix(8)) }
                row["preview"] = turn.phoneResult
                if let notice = turn.teamNotice, !status.contains(notice) {
                    row["notice"] = "当时" + notice
                }
                if turn.recoverable == true, turn.phase == "error", localOps[turn.id] == nil {
                    row["recoverable"] = true
                } else if localOps[turn.id] == nil, !turn.phoneAwaitingContinuation,
                    let plan = teamRetryPlan(turn, visible: members)
                {
                    row["retry"] = plan.action
                    row["hint"] = plan.hint
                }
            }
            // A member retains one provider across retries. Exclude unrelated
            // follow-ups in that session and never add totals across providers.
            if referenced.contains(member.id) { inputOwners[member.id] = member.sid }
            var usage = UsageTotals()
            for jid in groupJobIDs(group, in: member.sid) {
                guard let item = indexedTurn(jid, in: member.sid), project.matchesFolder(item.project),
                    item.agent == member.agent else { continue }
                if referenced.contains(item.id) { inputOwners[item.id] = member.sid }
                usage.add(item)
            }
            if usage.tasks > 0 {
                row["usage"] = usage.phoneUsage
                row["attempts"] = usage.tasks
            }
            return row
        }
        for (index, member) in members.enumerated() {
            // Missing is a fact recorded when the brief was built. A running
            // dependency is not missing, and a later delivery cannot change that brief.
            let missing = Set(member.turn?.teamMissing ?? [])
            var inputSIDs = [String]()
            var missingSIDs = [String]()
            for jid in inputs[index] {
                guard let sid = inputOwners[jid], sid != member.sid else { continue }
                inputSIDs.append(sid)
                if missing.contains(jid) { missingSIDs.append(sid) }
            }
            rows[index]["inputSIDs"] = inputSIDs
            rows[index]["missingSIDs"] = missingSIDs
        }
        var result: [String: Any] = ["id": group, "flow": flow.rawValue, "members": rows]
        if flow == .competition {
            let comparison = CompetitionComparison(members)
            result["recommendedID"] = comparison.recommendedID
            result["passed"] = comparison.passed
            result["explanation"] = comparison.explanation
        }
        return result
    }
}

private extension Submission {
    var phoneStage: String? {
        let count = teamInputs?.count ?? 0
        switch teamFlow {
        case .relay: return "第 \(count + 1) 步"
        case .review: return count == 0 ? "执行" : count == 1 ? "复核" : "汇总"
        case .synthesis: return count > 0 ? "汇总" : "并行"
        case .competition: return "候选"
        default: return nil
        }
    }
}

private extension Turn {
    // A clarification ends the model turn but continues through /answer.
    // A reserved response may arrive one event after the answered question.
    var phoneAwaitingContinuation: Bool { needsReply || responseJID?.isEmpty == false }

    var phoneResult: String? {
        // The last visible reply usually contains the conclusion. Don't join the
        // entire transcript on each poll or send tool calls, notes or instructions.
        let answer = blocks.last { $0.kind == "text" && !$0.body.isEmpty }?.body
        let detail = blocks.last { ["subagent", "consult"].contains($0.kind) && $0.state == "ok" }?.detail
        var parts = [String]()
        if !files.isEmpty { parts.append("\(files.count) 个文件  +\(totalPlus)  −\(totalMinus)") }
        if let value = answer ?? detail, !value.isEmpty { parts.append(value.teamExcerpt) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }
}

private extension String {
    var teamExcerpt: String {
        let head = prefix(300)
        return head.endIndex == endIndex ? self : String(head) + "…"
    }
}

private extension UsageTotals {
    var phoneUsage: String {
        let pending = tasks - reported - unreported
        if reported == 0, pending == 0 { return "未上报用量" }
        if reported == 0, unreported == 0 { return "等待用量数据" }
        var lines = [String]()
        if reported > 0 {
            func field(_ metric: UsageMetric) -> String {
                metric.rawValue + " " + metric.display(self, compact: false)
            }
            lines.append(field(.input) + " · " + field(.output))
            lines.append(field(.read) + " · " + field(.write))
        }
        if unreported > 0 { lines.append("\(unreported) 次未上报用量") }
        if pending > 0 { lines.append("\(pending) 次等待用量数据") }
        return lines.joined(separator: "\n")
    }
}

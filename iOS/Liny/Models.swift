import Foundation

struct Project: Codable, Identifiable, Equatable {
    let id, name: String
}

struct ModelOption: Codable, Identifiable, Equatable {
    let id, title: String
    let efforts: [String]
    var supportsFast: Bool?
}

struct AccountChoice: Codable, Identifiable, Equatable {
    let id, title: String
}

struct Provider: Codable, Identifiable, Equatable {
    var accounts: [AccountChoice]?
    var defaultAccount: String?
    let id, title: String
    let available: Bool
    let message, version: String
    let models: [ModelOption]
    let defaultModel: String?
    // Reported by Liny 2.0. An older Mac omits them, so nil never hides an option.
    var images, steering, mcp, quota, resume: Bool?
    var modes: [String]?
    var host: String?
    var supportsCodexFast: Bool?

    func offersFast(for target: Target) -> Bool {
        guard id == "codex", supportsCodexFast == true, target.provider == id, target.botID.isEmpty else {
            return false
        }
        let model = target.model.isEmpty ? defaultModel ?? "" : target.model
        return models.first { $0.id == model }?.supportsFast != false
    }

    func supports(mode: String) -> Bool {
        guard let modes, !modes.isEmpty else { return true }
        return modes.contains(mode)
    }

    func mode(preferring mode: String) -> String {
        supports(mode: mode) ? mode : modes?.first ?? mode
    }

    var capabilities: String {
        let names = ["agent": "开发", "edit": "编辑", "ask": "问答"]
        let work = ["agent", "edit", "ask"].filter { modes?.contains($0) == true }.compactMap { names[$0] }
        let extras = [
            (steering, "引导"), (images, "图片"), (mcp, "MCP"), (resume, "原生续接"), (quota, "额度"),
        ]
        return (work + extras.filter { $0.0 == true }.map(\.1)).joined(separator: "、")
    }
}

func newRequestID() -> String {
    UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
}

struct Bot: Codable, Identifiable, Equatable {
    let id, name, provider, model, effort, mode: String
    let auto: Bool
    var target: Target {
        Target(provider: provider, model: model, effort: effort, mode: mode, botID: id, auto: auto)
    }
}

struct TeamPreset: Codable, Identifiable, Equatable {
    let id, name, revision, flow, summary: String
    let members: [String]
    var verificationCommand: String?

    var reference: TeamPresetReference { TeamPresetReference(id: id, revision: revision) }
}

// Only this reference goes back to the Mac. It resolves the exact settings the user previewed.
struct TeamPresetReference: Codable, Equatable {
    let id, revision: String
}

/// The Mac owns the loop. The phone only shows the latest round and asks for a pause or a resume.
struct Goal: Codable, Equatable {
    let id, objective, command, state, detail: String
    let round: Int
    var previousJID, nextJID: String?
    var canResume: Bool?

    var title: String {
        switch state {
        case "active": "正在推进"
        case "checking": "正在验收"
        case "pausing": "本轮后暂停"
        case "paused": "已暂停"
        case "retrying": "准备重试"
        case "waiting": "等你回答"
        case "blocked": "需要接手"
        case "passed": "目标已完成"
        case "cancelled": "已停止"
        default: "目标进行中"
        }
    }

    var icon: String {
        switch state {
        case "passed": "checkmark.seal"
        case "blocked", "waiting": "hand.raised"
        case "paused", "pausing": "pause.circle"
        case "cancelled": "stop.circle"
        default: "target"
        }
    }

    var isWorking: Bool { ["active", "checking", "pausing", "retrying"].contains(state) }
    var canPause: Bool { ["active", "checking", "retrying"].contains(state) }
    var needsUser: Bool { ["blocked", "waiting", "paused"].contains(state) }
    // An event is one state of one round. Polling the same state again is not a new event.
    var eventID: String { [id, String(round), state].joined(separator: "/") }
}

enum GoalCommand {
    /// iOS turns -- and straight quotes into typographic characters that no shell accepts.
    static func plain(_ text: String) -> String {
        let pairs = [("—", "--"), ("“", "\""), ("”", "\""), ("‘", "'"), ("’", "'")]
        return pairs.reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    static func clean(_ text: String) -> String { plain(text).trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Typing @ opens the picker, including right after Chinese text. An address such as a@b does not.
func opensMention(from old: String, to new: String) -> Bool {
    guard new == old + "@" else { return false }
    guard let last = old.last else { return true }
    return !(last.isASCII && (last.isLetter || last.isNumber))
}

struct GoalAlert: Identifiable, Equatable {
    let scope, pid, sid, sessionTitle: String
    let goal: Goal
    // Preserve component boundaries even if identifiers contain slashes.
    var id: [String] { [scope, pid, sid, goal.eventID] }
}

/// Compare catalogs without opening conversations. The first one only sets the baseline.
struct GoalWatch {
    // A later pairing can contain a clone with all the same IDs.
    private let scope = UUID().uuidString
    private var seen: Set<GoalAlert.ID>?
    private var states: [[String]: String] = [:]
    private(set) var alerts: [GoalAlert] = []

    mutating func update(_ catalog: Catalog) {
        guard catalog.supportsLiny2 else {
            self = GoalWatch()
            return
        }
        let first = seen == nil
        var known = seen ?? []
        var live = Set<GoalAlert.ID>()
        for session in catalog.sessions {
            guard let goal = session.goal else { continue }
            let event = GoalAlert(
                scope: scope, pid: session.pid, sid: session.id, sessionTitle: session.displayTitle, goal: goal)
            live.insert(event.id)
            let previous = states.updateValue(goal.state, forKey: [session.pid, session.id, goal.id])
            guard known.insert(event.id).inserted, !first else { continue }
            // A pause the user asked for is not news. A goal that paused by itself is.
            if goal.state == "paused", previous == "pausing" { continue }
            if goal.state == "passed" || goal.needsUser { alerts.append(event) }
        }
        seen = known
        alerts.removeAll { !live.contains($0.id) }
    }

    mutating func dismiss(_ id: GoalAlert.ID) { alerts.removeAll { $0.id == id } }
}

/// The Mac freezes the text when it accepts the message. The phone sends only the address.
struct SessionReference: Codable, Equatable, Identifiable {
    let sid, kind, title: String
    var jid, itemID, path, excerpt: String?

    var id: String { [kind, sid, jid ?? "", itemID ?? "", path ?? ""].joined(separator: "\n") }

    var selection: SessionReference {
        var result = self
        result.excerpt = nil
        return result
    }

    var kindLabel: String {
        switch kind {
        case "session": "对话"
        case "import": "导入的对话"
        case "reply": "回答"
        case "member": "成员答复"
        case "change": "文件改动"
        case "check": "验收记录"
        default: "引用"
        }
    }

    var icon: String {
        switch kind {
        case "reply": "text.bubble"
        case "member": "person.bubble"
        case "change": "doc.text"
        case "check": "checklist"
        default: "bubble.left.and.bubble.right"
        }
    }
}

struct CrewMessage: Codable, Equatable, Identifiable {
    let requestID, memberID, senderID, text, state, detail: String
    let created: Double
    var id: String { requestID + "/" + memberID }

    var status: String {
        switch state {
        case "queued", "pending", "busy", "sending": "等待送达"
        case "sent", "delivered", "ok": "已送达"
        case "error", "failed": "未送达"
        default: state
        }
    }
    var failed: Bool { ["error", "failed"].contains(state) }
}

struct Journal: Codable, Equatable {
    let summary: String
    let sources: [String]
}

struct Session: Codable, Identifiable, Equatable {
    let id, pid, title: String
    let updated: Double
    let provider, model, effort, mode: String
    let auto: Bool
    let botID, status: String
    let running, unread: Bool
    let groupID: String?
    var attentionReason: String?
    var attentionID: String?
    var goal: Goal?
    var imported: Bool?
    var codexFast: Bool?
    var codexAccount: String?
    var activeID: String?
    var lastTurnID: String?
    var lastPhase: String?

    var reference: SessionReference {
        SessionReference(sid: id, kind: imported == true ? "import" : "session", title: displayTitle)
    }

    var target: Target {
        Target(
            provider: provider, model: model, effort: effort, mode: mode, botID: botID,
            auto: botID.isEmpty ? nil : auto, codexFast: provider == "codex" && botID.isEmpty ? codexFast : nil,
            codexAccount: provider == "codex" && botID.isEmpty ? codexAccount : nil)
    }

    // A team can assign different models and permissions to the same Bot.
    func usesAssignment(for choice: Target) -> Bool {
        groupID?.isEmpty == false && !botID.isEmpty && choice.botID == botID
    }
}

// Opaque identifiers belong to the connected computer. Commands and sources
// are display metadata, never paths to resolve on the phone.
struct PhonePrompt: Decodable, Identifiable, Hashable {
    enum Kind: String, Decodable { case prompt, skill }
    let id, version, command, description, hint, source: String
    let kind: Kind
}

struct Catalog: Codable, Equatable {
    let projects: [Project]
    let sessions: [Session]
    var providers: [Provider]
    let bots: [Bot]
    let selected: String
    let revision: Int
    var teamPresets: [TeamPreset]? = nil
    var orchestration: Bool? = nil
    var questions: [PhoneQuestion]?
    var liny2: Bool? = nil
    var receiptLookup: Bool? = nil
    var imageSend: Bool? = nil
    var imageMaxBytes: Int? = nil
    var promptTemplates: Bool? = nil
    var providersTag: String? = nil
    var providersUnchanged: Bool? = nil
    var supportsOrchestration: Bool { orchestration == true }
    var supportsLiny2: Bool { liny2 == true }

    func preset(matching reference: TeamPresetReference?) -> TeamPreset? {
        guard let reference else { return nil }
        return teamPresets?.first { $0.reference == reference }
    }

    func projectName(_ id: String) -> String {
        id == "scratch" ? "自由对话" : projects.first { $0.id == id }?.name ?? "原项目"
    }

    func name(_ target: Target) -> String {
        if !target.botID.isEmpty { return bots.first { $0.id == target.botID }?.name ?? "原 Bot" }
        return providers.first { $0.id == target.provider }?.title ?? target.provider
    }

    func peerLabels(_ peers: [Session]) -> [String: String] {
        var labels: [String: String] = [:]
        for (name, members) in Dictionary(grouping: peers, by: { name($0.target) }) {
            let models = Set(members.map(\.model))
            let distinctModels = !models.contains("") && models.count == members.count
            // Replies change recency. Keep the same numbers when the menu reorders.
            for (index, member) in members.sorted(by: { $0.id < $1.id }).enumerated() {
                let suffix = distinctModels ? " · " + member.model : " \(index + 1)"
                labels[member.id] = members.count == 1 ? name : name + suffix
            }
        }
        return labels
    }
}

struct FileChange: Codable, Identifiable, Equatable {
    let path: String
    let plus, minus: Int
    // Swift String equality folds canonically equivalent filenames.
    var id: Data { Data(path.utf8) }
    static func == (left: Self, right: Self) -> Bool {
        left.plus == right.plus && left.minus == right.minus && left.path.utf8.elementsEqual(right.path.utf8)
    }
}

struct ConversationStep: Codable, Identifiable, Equatable {
    let id, kind, body: String
    var name, state, detail, provider: String?
    var canStop: Bool?
    var memberID, followUpJID, mergeState, mergeDetail, crewStatus, scopeWarning: String?
    var checkID, checkState, checkDetail: String?
    var changedPaths, dependencies, writeScopes: [String]?

    // Before 2.0 a conflict replaced the state of a member that had already replied.
    private var legacyConflict: (reply: String, reason: String)? {
        guard kind == "subagent", state == "error", (mergeState ?? "").isEmpty, let detail,
            let mark = detail.range(of: "未并入主持人的副本。", options: .backwards)
        else { return nil }
        return (
            detail[..<mark.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines),
            detail[mark.lowerBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    var executionState: String? { legacyConflict == nil ? state : "ok" }
    var response: String? { legacyConflict?.reply ?? detail }
    var mergeNote: String? { legacyConflict?.reason ?? mergeDetail }
    var finished: Bool { ["ok", "error", "stopped"].contains(executionState ?? "") }

    var mergeLabel: String? {
        guard let mergeState, !mergeState.isEmpty else { return legacyConflict == nil ? nil : "未合并" }
        switch mergeState {
        case "merged", "ok", "applied", "done": return "已并入主持人副本"
        case "unchanged" where changedPaths?.isEmpty == false: return "主持人副本中已包含相同内容"
        case "conflict": return "合并有冲突"
        case "pending", "waiting", "queued": return "等待合并"
        case "merging", "busy", "running": return "正在合并"
        case "none" where state == "busy": return nil
        case "none", "clean", "unchanged", "empty": return "没有改动"
        case "skipped": return "未合并"
        case "error", "failed": return "合并失败"
        case "blocked": return "暂缓合并"
        default: return mergeState
        }
    }

    var mergeNeedsAttention: Bool {
        legacyConflict != nil || ["conflict", "error", "failed", "blocked"].contains(mergeState ?? "")
    }

    var crewLabel: String? {
        guard let crewStatus, !crewStatus.isEmpty else { return nil }
        let names = [
            "waiting": "等待前置成员", "queued": "排队中", "pending": "排队中", "running": "进行中", "busy": "进行中",
            "done": "已回复", "ok": "已回复", "error": "未完成", "failed": "未完成", "stopped": "已停止",
        ]
        return names[crewStatus] ?? crewStatus
    }

    /// The original card ID is also the identity of members created before 2.0.
    var followUpMember: String? {
        guard kind == "subagent", finished, !(provider ?? "").isEmpty else { return nil }
        return (memberID ?? "").isEmpty ? id : memberID
    }
}

struct Approval: Codable, Identifiable, Equatable {
    struct Choice: Codable, Identifiable, Equatable {
        let id, label: String
    }
    let id, title, detail: String
    let choices: [Choice]
}

struct QuestionKey: Hashable, Codable {
    let jid, id: String
}

struct PhoneQuestion: Codable, Equatable {
    let id, jid, sid, pid, title, detail, member, project: String
    let groupID: String?
    let kind: String
    let choices: [Approval.Choice]?
    let acceptsText: Bool

    var key: QuestionKey { QuestionKey(jid: jid, id: id) }
    var options: [Approval.Choice] { choices ?? [] }
    var isApproval: Bool { kind == "approval" }
    var acceptsAnswer: Bool { kind == "clarification" && acceptsText }
}

enum QuestionResponse {
    case choice(String)
    case text(String)
    case dismiss
}

/// The Mac resolves the participant, session, and model from this job and question.
/// Only one of choice, answer and dismiss is sent. IDs from providers may be opaque.
struct QuestionReply: Codable, Equatable {
    let jid, id: String
    private(set) var requestID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    private(set) var choice, answer: String?
    private(set) var dismiss: Bool?
    var key: QuestionKey { QuestionKey(jid: jid, id: id) }

    init?(_ question: PhoneQuestion, _ response: QuestionResponse, retry: QuestionReply? = nil) {
        jid = question.jid
        id = question.id
        switch response {
        case .choice(let selected):
            guard question.options.contains(where: { $0.id == selected }) else { return nil }
            choice = selected
        case .text(let text):
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard question.acceptsAnswer, !value.isEmpty else { return nil }
            answer = value
        case .dismiss:
            guard question.kind == "clarification" else { return nil }
            dismiss = true
        }
        if let retry, retry.key == key, retry.choice == choice, retry.answer == answer, retry.dismiss == dismiss {
            requestID = retry.requestID
        }
    }
}

struct CandidateVerification: Codable, Equatable, Identifiable {
    let id, state, source, output, host, command: String
    let started, ended: TimeInterval
    let exitCode: Int?

    // The Mac ranks candidates only when the result and exit code agree.
    var passedCheck: Bool { state == "passed" && exitCode == 0 }

    var title: String {
        switch state {
        case "running": "正在验收"
        case "passed": passedCheck ? "验收通过" : (exitCode == nil ? "缺少退出码" : "退出码异常")
        case "failed": "验收未通过"
        case "error": "验收出错"
        case "cancelled": "验收已取消"
        case "interrupted": "验收已中断"
        default: "验收状态未知"
        }
    }
}

struct SteeringTarget: Codable, Equatable {
    let provider, model, botID: String

    func matches(_ recipient: Target, in catalog: Catalog) -> Bool {
        guard provider == recipient.provider, botID == recipient.botID else { return false }
        if recipient.model.isEmpty, !model.isEmpty {
            return model == (catalog.providers.first { $0.id == provider }?.defaultModel ?? "")
        }
        return model == recipient.model
    }
}

struct Turn: Codable, Identifiable, Equatable {
    let id, prompt, answer, provider, botName, model, status: String
    let running, canCancel, canApply, canUndo: Bool
    let error, activity: String
    let files: [FileChange]
    let phase, localOp, groupID, assignment: String?
    var steps: [ConversationStep]?
    var approval: Approval?
    var steerTarget: SteeringTarget?
    var reviewTarget: Target?
    var promoteTo: String?
    var recoverable: Bool?
    var stage: String?
    var questions: [PhoneQuestion]?
    var verification: CandidateVerification?
    var earlierVerifications: [CandidateVerification]?
    var teamFlow: String?
    var teamwork: String?
    var teamProposal: PhoneTeamProposal?
    var goal: Goal?
    var canResume: Bool?
    var sessionRefs: [SessionReference]?
    var crewMessages: [CrewMessage]?
    var imageCount: Int?
    // Optional desktop writeback details. Omission is distinct from an empty list.
    var merge, mergeError: String?
    var written, conflicts, pendingPaths: [String]?
    var replyText: String {
        guard let steps else { return answer }
        return steps.filter { $0.kind == "text" }.map(\.body).joined(separator: "\n\n")
    }

    var crew: [ConversationStep] { steps?.filter { $0.kind == "subagent" && !($0.memberID ?? "").isEmpty } ?? [] }

    var canPauseGoal: Bool { goal?.canPause == true && (goal?.nextJID ?? "").isEmpty }
    var canResumeGoal: Bool {
        guard let goal, ["paused", "blocked"].contains(goal.state) else { return false }
        return canResume == true || goal.canResume == true
    }

    /// Only material the reader can already see is offered, never tool steps or reasoning.
    func references(in session: Session, catalog: Catalog) -> [ReferenceChoice] {
        guard !running else { return [] }
        let base = session.displayTitle
        func make(_ kind: String, _ title: String, item: String? = nil, path: String? = nil) -> SessionReference {
            SessionReference(sid: session.id, kind: kind, title: title, jid: id, itemID: item, path: path)
        }
        var result: [ReferenceChoice] = []
        let reply = replyText
        if !reply.isEmpty {
            result.append(ReferenceChoice(reference: make("reply", base + " · 回答"), label: "这一轮的回答", preview: reply))
        }
        let labels = catalog.crewLabels(steps?.filter { $0.kind == "subagent" } ?? [])
        for step in steps ?? [] where step.kind == "subagent" && step.executionState == "ok" {
            guard let text = step.response, !text.isEmpty else { continue }
            let name = labels[step.id] ?? "成员"
            result.append(
                ReferenceChoice(
                    reference: make("member", base + " · " + name, item: step.id), label: name + "的答复", preview: text))
        }
        for file in files {
            result.append(
                ReferenceChoice(
                    reference: make("change", base + " · " + file.path, path: file.path), label: file.path,
                    preview: "+\(file.plus) −\(file.minus)"))
        }
        let checks = [verification].compactMap { $0 } + (earlierVerifications ?? [])
        for check in checks where check.state != "running" {
            result.append(
                ReferenceChoice(
                    reference: make("check", base + " · " + check.title, item: check.id), label: check.title,
                    preview: [check.command, check.output].filter { !$0.isEmpty }.joined(separator: "\n\n")))
        }
        return result
    }
}

struct ReferenceChoice: Identifiable, Equatable {
    let reference: SessionReference
    let label, preview: String
    var id: String { reference.id }
}

extension Catalog {
    /// Keyed by card, because two members can share a provider and a model.
    func crewLabels(_ steps: [ConversationStep]) -> [String: String] {
        guard !steps.isEmpty else { return [:] }
        let titles = Dictionary(providers.lazy.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        var totals: [String: Int] = [:]
        let names = steps.map { step in
            let name = step.provider.flatMap { titles[$0] } ?? step.name ?? "成员"
            totals[name, default: 0] += 1
            return name
        }
        var ordinals: [String: Int] = [:]
        var labels: [String: String] = [:]
        labels.reserveCapacity(steps.count)
        for (step, name) in zip(steps, names) {
            if totals[name] == 1 {
                labels[step.id] = name
            } else {
                let number = ordinals[name, default: 0] + 1
                ordinals[name] = number
                labels[step.id] = "\(name) \(number)"
            }
        }
        return labels
    }
}

struct Conversation: Codable, Equatable {
    let session: Session
    let timeline: TurnTimeline
    var team: TeamOverview?
    var journal: Journal?

    // Preserve the wire format and existing array-based adapters. The app reads
    // the collection directly so a last-turn update never copies the prefix.
    private enum CodingKeys: String, CodingKey { case session, timeline = "turns", team, journal }
    var turns: [Turn] { timeline.array }
    var goalTurn: Turn? { timeline.goal.map { timeline[$0] } }

    init(session: Session, turns: [Turn], team: TeamOverview? = nil, journal: Journal? = nil) {
        self.init(session: session, timeline: TurnTimeline(turns), team: team, journal: journal)
    }

    init(session: Session, timeline: TurnTimeline, team: TeamOverview?, journal: Journal?) {
        self.session = session
        self.timeline = timeline
        self.team = team
        self.journal = journal
    }
}

struct Target: Codable, Identifiable, Equatable {
    var provider: String
    var model = ""
    var effort = ""
    var mode = "agent"
    var botID = ""
    var auto: Bool? = nil
    var assignment: String? = nil
    var slotID: String? = nil
    var memberID: String? = nil
    var dependencies: [String]? = nil
    var writeScopes: [String]? = nil
    var followUpJID: String? = nil
    var codexFast: Bool?
    var codexAccount: String?
    var id: String { slotID ?? (botID.isEmpty ? "agent:" + provider : "bot:" + botID) }

    /// A supported host needs an explicit standard speed to override the CLI's own default.
    func withCodexSpeed(in catalog: Catalog?) -> Target {
        var result = self
        if provider == "codex", botID.isEmpty, followUpJID == nil,
            let agent = catalog?.providers.first(where: { $0.id == provider })
        {
            result.codexAccount = codexAccount ?? agent.defaultAccount
            result.codexFast = agent.supportsCodexFast == true ? codexFast == true && agent.offersFast(for: self) : nil
        } else {
            result.codexAccount = nil
            result.codexFast = nil
        }
        return result
    }

    var usesCrewFields: Bool {
        memberID != nil || followUpJID != nil || dependencies?.isEmpty == false || writeScopes?.isEmpty == false
    }

    static func crewProblem(_ members: [Target]) -> String? {
        let ids = members.compactMap(\.memberID)
        guard Set(ids).count == ids.count else { return "协作成员标识重复，请移除后重新添加。" }
        for scope in members.flatMap({ $0.writeScopes ?? [] }) {
            let value = scope.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("/") || value.hasPrefix("~") || value.split(separator: "/").contains("..") {
                return "修改范围请填写项目内的相对路径。"
            }
        }
        var waiting: [(id: String, needs: Set<String>)] = []
        for member in members {
            let needs = Set(member.dependencies ?? [])
            guard needs.isSubset(of: ids), needs.isEmpty || member.memberID != nil else {
                return "前置成员已移除，请重新选择。"
            }
            waiting.append((member.memberID ?? "", needs))
        }
        var done = Set<String>()
        while !waiting.isEmpty {
            let ready = waiting.filter { $0.needs.isSubset(of: done) }
            guard !ready.isEmpty else { return "成员之间互相等待，请调整前置成员。" }
            // Remove only this layer before its completion unlocks the next one.
            waiting.removeAll { $0.needs.isSubset(of: done) }
            done.formUnion(ready.map(\.id))
        }
        return nil
    }
}

struct ReplyPlan {
    let session: Session
    let recipient: Target
    let auto: Bool

    init(session: Session, selection: Target, auto: Bool, catalog: Catalog) {
        self.session = session
        if session.usesAssignment(for: selection) {
            recipient = session.target
        } else {
            recipient =
                catalog.bots.first { $0.id == selection.botID }?.target
                ?? selection.withCodexSpeed(in: catalog)
        }
        self.auto = recipient.auto ?? auto
    }

    func submission(prompt: String) -> Submission {
        Submission(
            pid: session.pid, sid: session.id, prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            auto: auto, targets: [recipient])
    }
}

struct Submission: Codable, Equatable {
    var requestID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let pid, sid, prompt: String
    let auto: Bool
    var targets: [Target]
    var teamPreset: TeamPresetReference? = nil
    var teamFlow: String? = nil
    var collaborators: [Target]? = nil
    var steerTo: String? = nil
    var goalCommand: String? = nil
    var sessionRefs: [SessionReference]? = nil
    var images: [PhoneImageItem]? = nil

    func withCodexSpeed(in catalog: Catalog?) -> Submission {
        var result = self
        result.targets = targets.map { $0.withCodexSpeed(in: catalog) }
        result.collaborators = collaborators?.map { $0.withCodexSpeed(in: catalog) }
        return result
    }

    var usesWork: Bool {
        goalCommand != nil || sessionRefs != nil || collaborators?.contains(where: \.usesCrewFields) == true
    }

    // Older Mac versions deliberately ignore unknown /send fields. Use a distinct
    // route so a downgrade cannot silently turn an invitation or a steer into a plain turn.
    var route: String {
        if images != nil { return "/send-images" }
        if usesWork { return "/work" }
        return teamFlow != nil || collaborators != nil || steerTo != nil || targets.contains { $0.assignment != nil }
            ? "/compose" : "/send"
    }

    /// Everything /work adds, checked before the request leaves the phone.
    private var workIssue: String? {
        guard usesWork else { return nil }
        guard teamFlow == nil, teamPreset == nil, steerTo == nil, targets.count == 1, let host = targets.first,
            host.assignment == nil
        else { return "目标模式、引用和成员依赖需要一位主持人，不能与团队流程或模板同用。" }
        if let goalCommand {
            if pid == "scratch" { return "目标模式需要先选择项目。" }
            if host.mode == "ask" { return "目标模式需要使用开发或编辑模式。" }
            if goalCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写目标的验收命令。" }
        }
        if sessionRefs?.isEmpty == true { return "请重新选择引用内容。" }
        if let collaborators {
            guard !collaborators.isEmpty, collaborators.allSatisfy({ $0.botID.isEmpty }) else { return "请重新选择协作助手。" }
            return Target.crewProblem(collaborators)
        }
        return nil
    }

    func workProblem(in catalog: Catalog) -> String? {
        guard usesWork else { return nil }
        if !catalog.supportsLiny2 { return "当前电脑不支持目标、引用或成员依赖。请更新电脑上的 Liny，或清除这些设置。" }
        return workIssue
    }

    var hasRecipients: Bool {
        if let images { return !images.isEmpty && hasImageRecipient }
        if usesWork { return workIssue == nil }
        if let teamPreset {
            return route == "/send" && sid.isEmpty && targets.isEmpty && !auto
                && !teamPreset.id.isEmpty && !teamPreset.revision.isEmpty
        }
        if let teamFlow {
            let minimum = ["parallel": 2, "relay": 2, "synthesis": 2, "review": 3]
            guard let count = minimum[teamFlow] else { return false }
            return targets.count >= count && sid.isEmpty && collaborators == nil && steerTo == nil
        }
        if targets.contains(where: { $0.assignment != nil }) { return false }
        if let steerTo { return !sid.isEmpty && !steerTo.isEmpty && targets.count == 1 && collaborators == nil }
        if let collaborators {
            return targets.count == 1 && !collaborators.isEmpty && collaborators.allSatisfy { $0.botID.isEmpty }
        }
        return !targets.isEmpty && (sid.isEmpty || targets.count == 1)
    }
}

/// Result of an authenticated read. Missing records are not rejections,
/// and a malformed response can never authorize a second submission.
struct ReceiptLookup: Codable, Equatable {
    let requestID: String
    let found: Bool
    var sids: [String]? = nil
    var jids: [String]? = nil
    var hasImages: Bool? = nil

    func resolved(for value: Submission) throws -> Receipt? {
        guard requestID == value.requestID else { throw LinkFailure.invalidReply }
        if !found {
            guard sids == nil, jids == nil else { throw LinkFailure.invalidReply }
            return nil
        }
        guard let sids, let jids, hasImages == (value.images?.isEmpty == false) else {
            throw LinkFailure.invalidReply
        }
        let receipt = Receipt(sids: sids, jids: jids)
        guard receipt.initialSession(for: value) != nil else { throw LinkFailure.invalidReply }
        return receipt
    }
}

struct Receipt: Codable, Equatable {
    let sids, jids: [String]

    func initialSession(for value: Submission, catalog: Catalog? = nil, savedFlow: String? = nil) -> String? {
        guard !sids.isEmpty, sids.count == jids.count, value.hasRecipients,
            sids.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }),
            jids.allSatisfy({ !$0.isEmpty && $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) }),
            Set(sids).count == sids.count, Set(jids).count == jids.count
        else { return nil }
        // The Mac expands a preset. A retry may outlive that revision in the catalog.
        if let reference = value.teamPreset {
            let preset = catalog?.preset(matching: reference)
            if let preset, preset.members.count != sids.count { return nil }
            // Older pending records have no saved flow. Use only an exact revision or keep their prior destination.
            switch savedFlow ?? preset?.flow {
            case "parallel", "competition": return sids.first
            default: return sids.last
            }
        }
        guard sids.count == value.targets.count, value.sid.isEmpty || sids.first == value.sid else { return nil }
        return (value.teamFlow ?? "parallel") == "parallel" ? sids.first : sids.last
    }
}

struct PhoneTeamProposal: Codable, Equatable {
    struct Member: Codable, Equatable {
        let provider: String
        var enabled: Bool?
        var assignment: String?
    }
    struct Scope: Codable, Equatable {
        let writeScopes: [String]
        let dependencies: [Int]
        var readOnly: Bool?
    }
    let members: [Member]
    var writePlan: String?
    var scopePlan: [Scope]?

    var targets: [Target]? {
        guard let scopePlan, scopePlan.count == members.count else { return nil }
        return members.indices.map { i in
            let item = members[i]
            return Target(provider: item.provider, mode: scopePlan[i].readOnly == true ? "ask" : "agent",
                          assignment: item.assignment, slotID: String(i),
                          memberID: String(i), dependencies: scopePlan[i].dependencies.map(String.init),
                          writeScopes: scopePlan[i].writeScopes)
        }
    }

    static func plan(_ rows: [Target]) -> [Scope] {
        rows.map { target in
            Scope(writeScopes: target.trimmedScopes,
                  dependencies: (target.dependencies ?? []).compactMap(Int.init))
        }
    }
}

extension Target {
    var trimmedScopes: [String] {
        (writeScopes ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    struct Overlap: Equatable {
        let first, second: Int
        let paths: [String]
    }

    // One invitation always belongs to one project. Compare whole components
    // within that invitation, ignoring read-only work and all ordered pairs.
    static func writeOverlaps(_ rows: [Target]) -> [Overlap] {
        var upstream = [Set<String>]()
        var scopes = [[String]]()
        for row in rows {
            var seen = Set<String>(), pending = row.dependencies ?? []
            while let id = pending.popLast() {
                guard seen.insert(id).inserted else { continue }
                pending += rows.first { $0.memberID == id }?.dependencies ?? []
            }
            upstream.append(seen)
            let role = row.assignment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let readOnly = row.mode == "ask" || ["只读", "[只读", "【只读"].contains { role.hasPrefix($0) }
            scopes.append(readOnly ? [] : row.trimmedScopes.map { path in
                let normalized = path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
                return normalized.isEmpty ? "." : normalized
            })
        }
        var result = [Overlap]()
        for i in rows.indices where !scopes[i].isEmpty {
            for j in rows.indices where j > i && !scopes[j].isEmpty {
                if upstream[i].contains(rows[j].memberID ?? "") || upstream[j].contains(rows[i].memberID ?? "") { continue }
                var shared = [String](), seen = Set<String>()
                for a in scopes[i] {
                    for b in scopes[j] {
                        let x = a.lowercased(), y = b.lowercased()
                        let path: String
                        if x == "." || y.hasPrefix(x + "/") { path = b }
                        else if x == y || y == "." || x.hasPrefix(y + "/") { path = a }
                        else { continue }
                        if seen.insert(path.lowercased()).inserted { shared.append(path) }
                    }
                }
                if !shared.isEmpty { result.append(Overlap(first: i, second: j, paths: shared)) }
            }
        }
        return result
    }
}

enum TurnAction: Equatable {
    case cancel, apply, undo, recover, retryTeam
    case retestDelivery(checkID: String)
    case startTeam(requestID: String, scopePlan: [PhoneTeamProposal.Scope]?)
    case reviseDelivery(requestID: String, text: String, handoff: String?, checkID: String?, notes: [String] = [])
    case promote(to: String)
    case cancelMember(String)
    case approve(requestID: String, choice: String)
    // Retries carry the original request ID, so the Mac can recognize a repeated message.
    case pauseGoal(requestID: String)
    case resumeGoal(requestID: String, text: String)
    case messageMember(requestID: String, memberID: String, text: String)
    case addMember(requestID: String, member: Target)

    enum Field: Encodable, Equatable {
        case text(String)
        case member(Target)
        case scopePlan([PhoneTeamProposal.Scope])
        case notes([String])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let value): try container.encode(value)
            case .member(let value): try container.encode(value)
            case .scopePlan(let plan): try container.encode(plan)
            case .notes(let notes): try container.encode(notes)
            }
        }
    }

    var name: String {
        switch self {
        case .cancel: "cancel"
        case .apply: "apply"
        case .undo: "undo"
        case .recover: "recover"
        case .retryTeam: "retryTeam"
        case .retestDelivery: "retestDelivery"
        case .startTeam: "startTeam"
        case .reviseDelivery: "reviseDelivery"
        case .promote: "promote"
        case .cancelMember: "cancelMember"
        case .approve: "codexApproval"
        case .pauseGoal: "pauseGoal"
        case .resumeGoal: "resumeGoal"
        case .messageMember: "messageMember"
        case .addMember: "addMember"
        }
    }

    func payload(id: String) -> [String: Field] {
        var body: [String: Field] = ["id": .text(id), "action": .text(name)]
        switch self {
        case .promote(let target): body["steerTo"] = .text(target)
        case .cancelMember(let member): body["member"] = .text(member)
        case .approve(let request, let choice):
            body["requestId"] = .text(request)
            body["choice"] = .text(choice)
        case .retestDelivery(let check): body["checkID"] = .text(check)
        case .startTeam(let request, let plan):
            body["requestID"] = .text(request)
            if let plan { body["scopePlan"] = .scopePlan(plan) }
        case .reviseDelivery(let request, let text, let handoff, let check, let notes):
            if !notes.isEmpty { body["notes"] = .notes(notes) }
            body["requestID"] = .text(request)
            body["text"] = .text(text)
            if let handoff, !handoff.isEmpty { body["handoff"] = .text(handoff) }
            if let check, !check.isEmpty { body["checkID"] = .text(check) }
        case .pauseGoal(let request): body["requestID"] = .text(request)
        case .resumeGoal(let request, let text):
            body["requestID"] = .text(request)
            if !text.isEmpty { body["text"] = .text(text) }
        case .messageMember(let request, let member, let text):
            body["requestID"] = .text(request)
            body["memberID"] = .text(member)
            body["text"] = .text(text)
        case .addMember(let request, let member):
            body["requestID"] = .text(request)
            body["member"] = .member(member)
        default: break
        }
        return body
    }
}

extension Catalog {
    // The Mac sends no paths. Keep same-named folders distinguishable in pickers
    // and conversation titles without guessing where they live.
    func projectLabel(_ id: String) -> String {
        if id == "scratch" { return "自由对话" }
        let project = projects.first { $0.id == id }
        let raw = project?.name ?? "原项目"
        let name = raw.isEmpty ? "未命名项目" : raw
        var siblings = Set(
            projects.lazy.filter {
                $0.id != id && ($0.name.isEmpty ? "未命名项目" : $0.name) == name
            }.map(\.id))
        if name == "原项目" {
            let known = Set(projects.map(\.id))
            siblings.formUnion(sessions.lazy.map(\.pid).filter { $0 != id && !known.contains($0) })
        }
        if project != nil && siblings.isEmpty && name != "自由对话" { return name }
        var length = 6
        while length < id.count && siblings.contains(where: { $0.prefix(length) == id.prefix(length) }) {
            length += 1
        }
        return name + " · " + id.prefix(length)
    }
}

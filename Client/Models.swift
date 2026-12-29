import Foundation

enum Identity {
    static func new() -> String { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
    static let root: URL = {
        if let value = ProcessInfo.processInfo.environment["MINICODE_HOME"], !value.isEmpty {
            return URL(filePath: value, directoryHint: .isDirectory)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiniCode", isDirectory: true)
    }()
    static let libraryURL = root.appendingPathComponent("Library.json")
    static let media = root.appendingPathComponent("Media", isDirectory: true)
}

struct Attachment: Codable, Identifiable, Hashable {
    var id = Identity.new()
    var kind, name, path: String
    var isImage: Bool { kind == "image" }
    var url: URL { URL(fileURLWithPath: path) }
}

enum Mode: String, CaseIterable, Codable {
    case agent, edit, ask
    var title: String {
        switch self {
        case .agent: return "开发"
        case .edit: return "编辑"
        case .ask: return "问答"
        }
    }
    var icon: String {
        switch self {
        case .agent: return "command"
        case .edit: return "pencil.line"
        case .ask: return "message"
        }
    }
    var help: String {
        switch self {
        case .agent: return "读写项目、执行命令，使用已启用的电脑和 MCP 工具"
        case .edit: return "优先用文件工具修改项目"
        case .ask: return "只读项目并回答问题"
        }
    }
}

enum CodexAccess: String, Codable, CaseIterable {
    case ask, auto, full
}

struct CodexApproval: Codable, Identifiable, Equatable {
    struct Choice: Codable, Identifiable, Equatable {
        var id, label: String
    }
    var id, title, detail: String
    var choices: [Choice]
}

struct Options: Codable, Equatable {
    var mode: Mode = .agent
    var model = "claude-opus-5-6"
    var effort = "high"
    var auto = true
    var provider: String?
    var botID: String?
    var codexAccess: CodexAccess?
    var codexFast: Bool?
    var codexAccount: String?
    var agent: String { provider.flatMap { $0.isEmpty ? nil : $0 } ?? "claude" }
    /// Exact IDs match the choices in the composer, preferences and main menu.
    /// The separate empty choice follows the CLI's own default.
    static let versions = [
        ("opus", "claude-opus-5-6", "Opus 5.6"),
        ("fable", "claude-fable-5-2", "Fable 5.2"),
        ("sonnet", "claude-sonnet-5-6", "Sonnet 5.6"),
        ("haiku", "claude-haiku-5-5", "Haiku 5.5"),
    ]
    static func versioned(_ model: String) -> String {
        versions.first { $0.0 == model }?.1 ?? model
    }
    static let efforts = ["", "low", "medium", "high", "xhigh", "max"]

    static func display(_ name: String) -> String {
        if name.isEmpty { return "跟随 Claude Code" }
        if let preset = versions.first(where: { $0.1 == name }) { return preset.2 }
        guard name.hasPrefix("claude-") else { return name }
        let parts = name.dropFirst(7).split(separator: "-")
        if parts.count >= 2, Int(parts[1]) != nil {
            let minor = parts.count > 2 && Int(parts[2]) != nil ? ".\(parts[2])" : ""
            return "\(parts[0].capitalized) \(parts[1])\(minor)"
        }
        return name
    }
    static func strength(_ value: String) -> String {
        switch value {
        case "none": return "关闭"
        case "minimal": return "极低"
        case "ultra": return "极高"
        case "low": return "低"
        case "medium": return "中等"
        case "high": return "高"
        case "xhigh": return "很高"
        case "max": return "最高"
        default: return "自动"
        }
    }
}

struct ModelChoice: Codable, Identifiable, Equatable {
    var id: String
    var alias: String
    var title: String
    var efforts: [String]
    /// Absent in older directories that did not publish speed tiers.
    var supportsFast: Bool?
}

struct ModelCatalog {
    let shortcuts: [ModelChoice]
    let others: [ModelChoice]
    let cliDefault: ModelChoice?
    var all: [ModelChoice] { shortcuts + others }
    var defaultTitle: String { cliDefault.map { "跟随 Claude Code · " + $0.title } ?? "跟随 Claude Code" }

    init(_ rows: [ModelChoice]?) {
        let received = rows ?? []
        let actual = received.filter { !$0.id.isEmpty && $0.alias != "default" }
        cliDefault = received.first { $0.alias == "default" }
        var seen = Set<String>()
        var top = [ModelChoice]()
        for (alias, pinned, title) in Options.versions {
            let fallback = ModelChoice(
                id: pinned, alias: alias, title: title, efforts: Array(Options.efforts.dropFirst()))
            let match = actual.first { $0.alias == alias } ?? actual.first { $0.id == pinned }
            if let choice = match ?? (actual.isEmpty ? fallback : nil), seen.insert(choice.id).inserted {
                top.append(choice)
            }
        }
        shortcuts = top
        others = actual.filter { seen.insert($0.id).inserted }
    }

    func choice(_ id: String) -> ModelChoice? {
        if id.isEmpty { return cliDefault }
        return all.first { $0.id == id } ?? all.first { $0.alias == id }
    }

    func title(_ id: String) -> String {
        if id.isEmpty { return "跟随 Claude Code" }
        return choice(id)?.title ?? Options.display(id)
    }

    func extras(custom: String, selected: String) -> [String] {
        var seen = Set(all.map(\.id) + [""])
        return [custom.trimmed, selected].filter { seen.insert($0).inserted }
    }

    func levels(for id: String) -> [String] {
        guard let info = choice(id) else { return Options.efforts }
        return Options.efforts.filter { $0.isEmpty || info.efforts.contains($0) }
    }

    func effort(_ options: Options) -> String {
        levels(for: options.model).contains(options.effort) ? options.effort : ""
    }
}

/// The same provider can be invited more than once, with different models or assignments.
struct DraftMember: Codable, Equatable, Identifiable {
    var id = Identity.new()
    var options: Options
    var assignment = ""
    var dependencies, writeScopes: [String]?
    var followUpJID: String?
}

struct Draft: Codable, Equatable {
    var text = ""
    var attachments: [Attachment] = []
    var members: [DraftMember]?
    /// The user saw whom the wording would invite and chose the host alone.
    var solo: Bool?
    /// The members came from this turn's suggested division of labor.
    var proposalJID: String?
    var goalCommand: String?
    var sessionRefs: [SessionReference]?
    var needsSeparateTurn: Bool { goalCommand != nil || sessionRefs?.isEmpty == false }
    var hasContent: Bool {
        if !attachments.isEmpty { return true }
        let whitespace = CharacterSet.whitespacesAndNewlines
        return text.unicodeScalars.contains { !whitespace.contains($0) }
    }
    var isBlank: Bool { !hasContent && members?.isEmpty != false && !needsSeparateTurn }

    /// This is a cue for the Return key only. The engine decides whom to invite.
    var requestsCollaboration: Bool {
        if members?.isEmpty == false { return true }
        if solo == true { return false }
        guard !text.isEmpty, let cue = Self.collaborationCue else { return false }
        let prompt = text.replacingOccurrences(
            of: #"(?m)^[ \t]*>.*|`{3}[\s\S]*?(?:`{3}|$)|`[^`]*`|“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*""#,
            with: " ", options: .regularExpression)
        return cue.firstMatch(in: prompt, range: NSRange(prompt.startIndex..., in: prompt)) != nil
    }

    private static let collaborationCue: NSRegularExpression? = {
        let start = #"(?:^|[，。！？；,!?;\n])(?:你|再|也|请|先|可以|能不能|帮我|替我|麻烦|顺便|去|向|让它|继续|我想|只|那|[ \t])*"#
        let name = #"(?:chat[ -]?gpt|gpt|codex|openai|claude|克劳德|opus|sonnet|haiku|fable|"#
            + #"gemini|antigravity|反重力|grok|deep[ -]?seek|深度求索)"#
        let ask = #"(?:问问|问一问|问一下|问下|追问|咨询|请教|听听|询问|ask|consult)\s*@?"#
        let invite = #"(?:让|请|找|叫|交给|派给|邀请|调用|安排|用|协作|协同|联合|联手|配合|带上|带着|加上|拉上|叫上)\s*@?"#
        let group = #"(?:全部|所有|其[他它]|其余|各个|多位|多个|每个)[^，。！？；,\n]{0,8}(?:模型|智能体|助手|agent|平台)"#
        let plan = #"(?:你来|自行|自己|安排|自动|自由)分工|分头[做工干]|分工协作|自动分配任务"#
            + #"|(?:要求你?)?(?:直接|同时|并行)?(?:开启|开|启动|派出|召集)\s*[1-9][0-9]{0,2}\s*[个位名]?\s*(?:子\s*agents?|sub[- ]?agents?|子智能体)(?=\s*(?:$|[，。！；,!\n]|来|去|一起|全面|同时|并行|分头|协同|共同|执行|开工|工作|分工|协作|审查|审核|检查|复核|开发|优化|修复|测试|排查|处理|完成|干活))"#
            + #"|自动(?:协作|组队|协同)|(?:全员|大家|你们|所有人)(?:一起|都)?(?:上|出动|开工|分工|协作)"#
            + #"|(?:多模型|多智能体|团队)(?:协作|合作|分工)(?:完成|处理|解决|搞定|实现|开发|优化|做)|组队(?:完成|处理|解决|搞定|做|干)"#
        let action = #"(?:负责|分工|并行|协作|一起|分别|帮忙|审查|评审|复核|看看|分析|处理|干活|配合|打下手|协助|主导|牵头|主力)"#
        let direct = "\(ask)(?:\(name)|[它他她])|\(invite)(?:\(name)|\(group))"
        let shared = "(?:\(name)|\(group))" + #"[^\n。！？]{0,32}"# + action
        return try? NSRegularExpression(
            pattern: "\(start)(?:\(direct)|\(shared)|\(plan)|@\(name))", options: .caseInsensitive)
    }()
}

struct Project: Identifiable, Codable, Equatable {
    var id = Identity.new()
    var path: String
    var name: String { path == Identity.chat.path ? "自由对话" : (path as NSString).lastPathComponent }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    /// Foundation shortens /private/var and /private/tmp whereas Python's
    /// Path.resolve() keeps those prefixes in persisted turn records.
    func matchesFolder(_ other: String) -> Bool {
        if path == other { return true }
        guard path.hasPrefix("/"), other.hasPrefix("/") else { return false }
        return url.resolvingSymlinksInPath().standardizedFileURL.path
            == URL(fileURLWithPath: other, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
    }
    var folded = false
    var hidden = false
    /// Local selections, keyed by project workflow ID with the selected command's digest.
    var automaticWorkflows: [String: String]?
}

struct Conversation: Identifiable, Codable, Equatable {
    var id = Identity.new()
    var pid: String
    var label = ""
    var updated = Date.now.timeIntervalSince1970
    var pinned = false
    var archived = false
    var unread = false
    var options = Options()
    var draft = Draft()
    var imported: HistoryOrigin?
    var importedLabel: String?
    /// Explicit branches only, keyed by the parent turn. Older libraries omit this local navigation index.
    var branchSessionIDs: [String: [String]]?
    // Absent in MiniCode and Liny 1.9.2. Do not infer ownership from the label alone.
    var titleSource: TitleSource?
    var title: String { label.isEmpty ? "新对话" : label }
}

struct CodexProfile: Codable, Equatable, Identifiable {
    var id = Identity.new()
    var title: String
    var disabled: Bool?
    var directory: URL { Identity.root.appendingPathComponent("CodexAccounts").appendingPathComponent(id) }
}

struct Library: Codable, Equatable {
    var codexProfiles: [CodexProfile]?
    var defaultCodexAccount: String?
    var projects: [Project] = []
    var sessions: [Conversation] = []
    var selected: String?
    var expandedTeamPlans: Set<String>?
    var pending: [Submission] = []
    // Retain only the IDs until the engine has removed the corresponding local journals.
    var deletedSessions: Set<String>?
    var defaults = Options(model: "", effort: "")
    var startDraft = Draft()
    var appearance = "system"
    var notifications = true
    var customModel = ""
    var cachedModels: [ModelChoice]?
    var compact = false
    var showTools = true
    var showUsage = false
    var autoTeam: Bool?
    var disabledAgents: [String]?
    var modelSources: [ModelSource]?
    var claudeTarget: String? = ""
    var legacyClaudeTarget: String?
    var agents: [AgentInfo]?
    var bots: [BotProfile]?
    var mobileReceipts: [String: PhoneReceipt]?
    var agentPreferences: [String: Options]?
    var tabOrder: [String]?
    var closedTabs: [String]?
    var hiddenTools: [String]?
    var webNotes: [String: [WebNote]]?
    var schedules: [Routine]?
    var teams: [TeamPreset]?
    var projectMemories: [ProjectMemory]?
    var savedReviews: ReviewNotes?
    var reviewNotes: ReviewNotes {
        get { savedReviews ?? ReviewNotes() }
        set { savedReviews = newValue }
    }

}

struct AgentMember: Codable, Equatable {
    var provider, model, effort, assignment: String
    var codexAccess: CodexAccess?
    var codexFast: Bool?
    var codexAccount: String?
    /// Only in a routing preview. A named but switched-off agent is still listed.
    var enabled: Bool?
    var memberID, followUpJID: String?
    var dependencies, writeScopes: [String]?
}

/// A division of labor the host suggested at the end of its answer. The user starts it.
struct TeamProposal: Codable, Equatable {
    struct Member: Codable, Equatable, Identifiable {
        var memberID, provider, assignment: String
        var writeScopes, dependencies: [String]?
        var id: String { memberID }
        var readOnly: Bool { assignment.hasPrefix("只读") }
    }
    var id: String
    var task = ""
    var host = ""
    var members: [Member]
    /// Project files the host wrote. Members claim tasks from them instead of holding fixed roles.
    var docs: [String]?
    var isPool: Bool { docs?.isEmpty == false }
    /// open, started or dismissed.
    var state: String
    var startedJID: String?
    var isOpen: Bool { state == "open" }

    /// The same wording the engine uses when it starts the round unchanged.
    var prompt: String {
        var parts = [isPool ? "按上一轮整理的需求文档和任务清单拆解任务，开始开发。" : "按上一轮提出的分工开始协作，成员完成后由你汇总。"]
        if !task.isEmpty { parts.append("共同目标\n" + task) }
        if !host.isEmpty { parts.append("你自己承担的部分\n" + host) }
        return parts.joined(separator: "\n\n")
    }
}

/// What the engine would start for the current draft. Sending decides again.
struct RoutePreview: Codable, Equatable {
    var members: [AgentMember] = []
    var planning = false
    var choose: Int?
    var lead: AgentMember?
    /// The host turns the documents into a task pool and free seats claim from it.
    var swarm: Bool?
    var isEmpty: Bool { members.isEmpty && lead == nil }
}

struct RouteHint: Equatable {
    var sid: String?
    var text: String
    var preview: RoutePreview
}

struct RouteRequest: Encodable {
    var op = "route"
    var ticket: String
    var sid, prompt, provider, model: String
    var mode: Mode
    var attachments: [Attachment]
    var members, agentPresets: [AgentMember]
    var modelCatalog: [String: [String]]
}

struct Submission: Codable, Identifiable, Equatable {
    var op = "send"
    var jid = Identity.new()
    var sid, project, prompt: String
    var mode: Mode
    var model, effort: String
    var auto: Bool
    var attachments: [Attachment]
    var rejection: String?
    var provider, botID, botName, groupID, instruction: String?
    var assignment: String?
    var importSource: String?
    var codexAccess: CodexAccess?
    var codexFast: Bool?
    var codexAccount: String?
    var steerTo: String?
    var consultModel, consultEffort: String?
    var members, agentPresets: [AgentMember]?
    var modelCatalog: [String: [String]]?
    var teamFlow: TeamFlow?
    var teamInputs: [String]?
    var verificationCommand: String?
    var revisionOf, revisionCheck: String?
    var memoryRefs: [MemoryReference]?
    var solo: Bool?
    var swarm: Bool?
    var proposalSource: String?
    /// The sender lets the host start one suggested round without asking.
    var autoTeam: Bool?
    var goalCommand: String?
    var sessionRefs: [SessionReference]?
    var projectWorkflows: [ProjectWorkflowInvocation]?
    var agent: String { provider.flatMap { $0.isEmpty ? nil : $0 } ?? "claude" }
    var id: String { jid }
}

struct Step: Codable, Identifiable, Equatable {
    var id, kind, body, name, state, detail: String
    var outputID: String?
    var commandTarget, commandDirectory: String?
    var memberID, followUpJID, mergeState, mergeDetail, crewStatus, scopeWarning: String?
    var checkID, checkState, checkDetail: String?
    var changedPaths, dependencies, writeScopes: [String]?
    var attachments: [Attachment]?
    var memoryRefs: [MemoryReference]?
    var provider: String?
    // A working member's latest messages and tool steps, oldest first.
    var updates: [Step]?
    var updatedAt: TimeInterval?
    var earlierUpdates: Int?
    // The later turn that still collects this member, and how often its task was claimed.
    var movedTo, lastFailure: String?
    var attempts: Int?
    var isUnclaimed: Bool { state == "busy" && crewStatus == "等待领取" }
    private static let macBookExec = "mcp__liny__macbook_exec"
    var isWaitingForMember: Bool { state == "busy" && (crewStatus == "等待前置任务" || crewStatus == "waiting") }
    var isCommand: Bool { name == "Bash" || name == Self.macBookExec }
    /// One line for a collapsed member card, taken from its newest step.
    var latestUpdate: String? {
        guard let last = updates?.last else { return nil }
        // Walk from the relevant edge instead of splitting a multi-page update.
        var remaining = last.body[...]
        if last.kind == "tool" {
            let label = last.label(for: provider ?? "")
            while !remaining.isEmpty {
                let end = remaining.firstIndex(where: \.isNewline) ?? remaining.endIndex
                let first = String(remaining[..<end]).trimmed
                if !first.isEmpty { return label + " " + first }
                remaining = remaining[end...].dropFirst()
            }
            return label
        }
        var line = ""
        while !remaining.isEmpty {
            let split = remaining.lastIndex(where: \.isNewline)
            let start = split.map { remaining.index(after: $0) } ?? remaining.startIndex
            line = String(remaining[start...]).trimmed
            if !line.isEmpty, !line.hasPrefix("```") { break }
            guard let split, split != remaining.startIndex else { return nil }
            remaining = remaining[..<split]
        }
        let plain = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        let text = String(plain.drop { "#>-* ".contains($0) })
        return text.isEmpty ? nil : text
    }
    func updateAge(at now: Date) -> String? {
        guard let updatedAt else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince1970 - updatedAt))
        if seconds < 10 { return "刚刚更新" }
        if seconds < 60 { return "\(seconds) 秒前更新" }
        return seconds < 3600 ? "\(seconds / 60) 分钟前更新" : "\(seconds / 3600) 小时前更新"
    }
    func label(for agent: String) -> String {
        if name == "Bash" && agent == "claude" { return "Claude 命令" }
        if name == Self.macBookExec, let commandTarget {
            return commandTarget == "project" ? "本机 · 原项目" : "本机 · 本轮副本"
        }
        return label
    }

    func fullOutputURL(job: String) -> URL? {
        func isToken(_ s: String) -> Bool {
            s.utf8.count == 32 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        guard let ref = outputID, isToken(job), isToken(ref) else { return nil }
        return Identity.root.appendingPathComponent("Runs").appendingPathComponent(job)
            .appendingPathComponent("ToolOutput").appendingPathComponent(ref + ".txt")
    }
    var label: String {
        switch name {
        case "Read": return "读取"
        case "Edit", "MultiEdit": return "编辑"
        case "Write": return "写入"
        case "Glob": return "查找"
        case "Grep": return "搜索"
        case "Bash": return "执行"
        case Self.macBookExec: return "本机命令"
        case "WebFetch": return "获取"
        case "WebSearch": return "搜索网页"
        default: return name
        }
    }
    var icon: String {
        switch name {
        case "Read": return "doc.text"
        case "Edit", "MultiEdit", "Write": return "square.and.pencil"
        case "Glob", "Grep": return "magnifyingglass"
        case "Bash", Self.macBookExec: return "terminal"
        default: return "wrench.and.screwdriver"
        }
    }
}

struct Change: Codable, Identifiable, Equatable {
    var path, kind: String
    var plus, minus: Int
    var binary: Bool
    var id: String { path }
    var title: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var label: String {
        switch kind {
        case "added": return "新增"
        case "deleted": return "删除"
        default: return "修改"
        }
    }
}

struct CandidateCheck: Codable, Identifiable, Equatable {
    var id, state, command, source, host, output: String
    var started, ended: TimeInterval
    var exitCode: Int?
    var workflowID, workflowName, requestID: String?
}

struct GoalRound: Codable, Identifiable, Equatable {
    var id, objective, command, state, detail: String
    var round: Int
    var previousJID, nextJID: String?
    var canResume: Bool?
    var title: String {
        switch state {
        case "checking": return "正在验收"
        case "pausing": return "本轮后暂停"
        case "paused": return "目标已暂停"
        case "retrying": return "已接续到下一轮"
        case "waiting": return "等我回答"
        case "blocked": return "目标需要处理"
        case "passed": return "目标验收通过"
        case "cancelled": return "目标已停止"
        default: return "正在推进目标"
        }
    }
}

struct CrewMessage: Codable, Identifiable, Equatable {
    var requestID, memberID, senderID, text, state, detail: String
    var created: Double
    var id: String { requestID }
}

struct SessionJournal: Codable, Equatable {
    var summary: String
    var sources: [String]
}

struct ProposalScope: Codable {
    var writeScopes: [String]
    var dependencies: [Int]
}

struct WorkControl: Encodable {
    var op, jid, action: String
    var requestID = Identity.new()
    var ticket = Identity.new()
    var memberID, text: String?
    var member: AgentMember?
    var scopePlan: [ProposalScope]?
}

struct Turn: Codable, Identifiable, Equatable {
    var jid, sid, project, prompt, model, effort: String
    var mode: Mode
    var auto: Bool
    var attachments: [Attachment]
    var started, accepted, ended: Double
    var phase, error: String
    var blocks: [Step]
    var liveModel, native: String
    var files: [Change]
    var conflicts, written: [String]
    var pendingPaths: [String]?
    var merge, mergeError, branch: String
    var fileCount, byteCount, inputTokens, outputTokens, cachedTokens, writeTokens, duration, steps: Int
    var recoverable: Bool?
    var canStop: Bool?
    var canSteer, canPromote: Bool?
    var provider, botID, botName, groupID: String?
    var assignment: String?
    var codexAccess: CodexAccess?
    var codexFast: Bool?
    var codexAccount: String?
    var codexApproval: CodexApproval?
    var approvalMemberJID: String?
    var teamFlow: TeamFlow?
    var teamInputs, teamMissing, teamInherited: [String]?
    var teamSnapshot: String?
    var verificationCommand: String?
    var revisionOf, revisionCheck: String?
    var verifications: [CandidateCheck]?
    var memoryRefs: [MemoryReference]?
    var controlNotice: String?
    var questions: [ModelQuestion]?
    var questionOnly: Bool?
    var responseJID, questionSource: String?
    /// "plan" while the host divides the work, "members" while invited agents run.
    var teamwork: String?
    var teamProposal: TeamProposal?
    var proposalFrom: String?
    var goal: GoalRound?
    var crewMessages: [CrewMessage]?
    var sessionRefs: [SessionReference]?
    var interrupted: Bool?
    var swarm: Bool?
    var lateFrom: String?
    /// Members moved here from an earlier round. They work outside the conversation's queue.
    var isDetached: Bool { lateFrom != nil && teamwork == "members" && !done }
    /// The host can take what is finished while the others keep working in a later round.
    var canWrap: Bool {
        guard phase == "run", teamwork == "members", lateFrom == nil, goal == nil, canCancel else { return false }
        let states = Set(blocks.lazy.filter { $0.kind == "subagent" }.map(\.state))
        return states.contains("ok") && states.contains("busy")
    }
    var isTeamSummary: Bool { teamFlow?.hasLead == true && (teamInputs?.count ?? 0) >= (teamFlow == .review ? 2 : 1) }
    var teamStage: String? {
        switch teamFlow {
        case .relay: return "第 \((teamInputs?.count ?? 0) + 1) 步"
        case .review: return isTeamSummary ? "汇总" : teamInputs?.isEmpty == false ? "复核" : "执行"
        case .synthesis: return isTeamSummary ? "汇总" : "并行"
        case .competition: return "候选"
        default: return nil
        }
    }
    var teamNotice: String? {
        guard let count = teamMissing?.count, count > 0 else { return nil }
        return "有 \(count) 位成员未交付结果"
    }
    var pendingApproval: CodexApproval? {
        guard phase == "run", let codexApproval else { return nil }
        let worker = blocks.contains { $0.kind == "subagent" && $0.provider == "codex" && $0.state == "busy" }
        return agent == "codex" || worker ? codexApproval : nil
    }
    func acceptsSteering(from agent: String, botID: String?, model: String) -> Bool {
        AgentCapabilities.lookup(agent).steering && canSteer == true && !done && phase != "queued" && recoverable != true
            && self.agent == agent && (self.botID ?? "") == (botID ?? "") && self.model == model
    }

    func promotion(to target: Turn?) -> [String: String]? {
        // Each member owns a conversation. A follow-up can steer that member,
        // but its original team assignment must remain a separate task.
        guard phase == "queued", canPromote == true, recoverable != true,
            (groupID ?? "").isEmpty, (assignment ?? "").isEmpty,
            let target, target.sid == sid, target.project == project, target.jid != jid,
            target.codexAccount == codexAccount,
            target.acceptsSteering(from: agent, botID: botID, model: model)
        else { return nil }
        return ["op": "promote", "jid": jid, "steerTo": target.jid]
    }

    func cancelMemberRequest(_ member: String) -> [String: String]? {
        guard phase == "run", canCancel,
              blocks.contains(where: { $0.kind == "subagent" && $0.id == member && $0.state == "busy" })
        else { return nil }
        return ["op": "cancelMember", "jid": jid, "member": member]
    }

    func approvalReply(requestID: String, choice: String) -> [String: String]? {
        guard let request = pendingApproval, request.id == requestID,
            request.choices.contains(where: { $0.id == choice })
        else { return nil }
        return ["op": "codexApproval", "jid": jid, "requestId": requestID, "choice": choice]
    }
    var agent: String { provider.flatMap { $0.isEmpty ? nil : $0 } ?? "claude" }
    var person: String { botName.flatMap { $0.isEmpty ? nil : $0 } ?? AgentInfo.short(agent) }
    var executionHost: String?
    var location: String { executionHost ?? (agent == "claude" ? "远程 Mac" : AgentCapabilities.lookup(agent).host) }

    var id: String { jid }
    var done: Bool { ["done", "cancelled", "error"].contains(phase) }
    var actionableProposal: TeamProposal? {
        guard phase == "done", let teamProposal, teamProposal.isOpen, !teamProposal.members.isEmpty else { return nil }
        return teamProposal
    }
    var canCancel: Bool { !done && (canStop ?? !["merge", "receive", "stopping"].contains(phase)) }
    var canApply: Bool { phase == "done" && ["preview", "partial", "conflict", "reverted"].contains(merge) }
    var canUndo: Bool { phase == "done" && !written.isEmpty }
    func memberTitle(_ step: Step, name: String) -> String {
        var number = 0
        var mine: Int?
        for peer in blocks where peer.kind == "subagent" && peer.provider == step.provider {
            number += 1
            if mine == nil, peer.id == step.id { mine = number }
            if number > 1, let mine { return "\(name) \(mine)" }
        }
        return name
    }
    var totalPlus: Int { files.reduce(0) { $0 + $1.plus } }
    var totalMinus: Int { files.reduce(0) { $0 + $1.minus } }
    var answer: String { blocks.filter { $0.kind == "text" }.map(\.body).joined(separator: "\n\n") }
    var failure: Bool { phase == "error" || interrupted == true || goal?.state == "blocked" || !mergeError.isEmpty }
    var title: String {
        if interrupted == true { return "请求中断，部分改动已保留" }
        if let goal, done || phase == "verify" { return goal.title }
        switch phase {
        case "done" where needsReply, "run" where needsReply: return "等我回答"
        case "waiting":
            if isTeamSummary { return "等待 \(teamInputs?.count ?? 0) 位成员结束后汇总" }
            return teamFlow == .review ? "等待执行结果" : "等待上一步完成"
        case "queued": return "等待上一轮完成"
        case "prepare": return "整理项目文件"
        case "verify": return "正在验收候选方案"
        case "upload": return agent == "claude" ? "启动 Claude Code" : "启动 " + AgentInfo.short(agent)
        case "run":
            if pendingApproval != nil { return "等待你批准" }
            if teamwork == "plan" { return person + " 正在分工" }
            if teamwork == "members" {
                let busy = blocks.filter { $0.kind == "subagent" && $0.state == "busy" }
                if isDetached { return "\(busy.count) 位成员继续执行，可照常发送新任务" }
                let unclaimed = busy.filter { $0.isUnclaimed }.count
                if unclaimed > 0 {
                    let queued = busy.filter { $0.isWaitingForMember }.count
                    return "\(busy.count - unclaimed - queued) 项进行中，\(unclaimed + queued) 项待领取"
                }
                let waiting = busy.filter { $0.isWaitingForMember }.count
                if waiting > 0 {
                    let working = busy.count - waiting
                    return (working > 0 ? "\(working) 人工作中，" : "") + "\(waiting) 人等待前置任务"
                }
                return busy.isEmpty ? "正在合并成员的改动" : "\(busy.count) 位成员正在工作"
            }
            return person + " 正在工作"
        case "offline": return "等待重新连接"
        case "receive": return "正在取回文件"
        case "merge": return "核对本地改动"
        case "stopping": return "正在停止"
        case "cancelled": return "已停止"
        case "error": return "未完成"
        default: return "已完成"
        }
    }
    var mergeTitle: String {
        switch merge {
        case "applied": return "已合并到本机"
        case "unchanged": return "本机已有相同内容"
        case "partial":
            return conflicts.isEmpty
                ? "已合并 \(written.count) 个文件，仍有修改待处理" : "已合并 \(written.count) 个文件，\(conflicts.count) 个冲突"
        case "conflict": return "需要处理冲突"
        case "undoConflict": return conflicts.isEmpty ? "撤回未完成" : "撤回遇到冲突"
        case "reverted": return "已撤回"
        case "preview":
            if let goal, !done && goal.state != "passed" {
                return phase == "verify" ? "验收中，尚未合并" : "待验收"
            }
            return auto && !done ? "正在合并" : "待合并"
        default: return title
        }
    }
    var elapsed: String {
        let end = ended > 0 ? ended : Date.now.timeIntervalSince1970
        return Self.timeLabel(end - started)
    }

    static func timeLabel(_ interval: TimeInterval) -> String {
        let sec = max(0, Int(interval))
        if sec < 60 { return "\(sec) 秒" }
        if sec < 3600 { return "\(sec/60) 分 \(sec%60) 秒" }
        return "\(sec/3600) 小时 \(sec%3600/60) 分"
    }
    var shortModel: String {
        let selected = liveModel.isEmpty ? model : liveModel
        if selected.isEmpty && agent != "claude" { return AgentInfo.short(agent) }
        return Options.display(selected)
    }

    var summary: String {
        if phase == "error" { return error }
        if phase == "cancelled" { return "已停止任务" }
        if !files.isEmpty { return "\(files.count) 个文件 · \(mergeTitle)" }
        return "已完成 · \(elapsed)"
    }
}

struct DeviceStatus: Codable, Equatable {
    var online = false
    var version = ""
    var auth = false
    var message = "正在检查 Claude Code…"
    var authState: String?
    var plan: String?
    var models: [ModelChoice]?
    var subscription: String { plan.flatMap { $0.isEmpty ? nil : "Claude " + $0 } ?? "Claude" }
    var ready: Bool { online && auth }
    var title: String { ready ? "已连接" : (online ? "未登录" : "未连接") }
}

struct Event: Decodable {
    var kind: String
    var turn: Turn?
    var device: DeviceStatus?
    var quota: QuotaSnapshot?
    var toolCheck: ToolCheck?
    var action, jid, message, path, text: String?
    var providerInfo: AgentInfo?
    var source: String?
    var records: [DiscoveredSession]?
    var ticket: String?
    var imported: HistoryOrigin?
    var routing: RoutePreview?
    var capabilities: [AgentCapabilities]?
    var sid: String?
    var journal: SessionJournal?
}

extension String {
    var compactPathLabel: String { count <= 13 ? self : String(prefix(6)) + "…" + String(suffix(5)) }
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var shortened: String {
        let value = replacingOccurrences(of: "\n", with: " ").trimmed
        if value.isEmpty { return "图片或附件" }
        if let end = value.firstIndex(where: { "。？！\n；".contains($0) }),
            value.distance(from: value.startIndex, to: end) >= 4
        {
            return String(value[..<end].prefix(46))
        }
        return String(value.prefix(46))
    }
}

extension Double {
    var relativeLabel: String {
        let delta = max(0, Int(Date.now.timeIntervalSince1970 - self))
        let date = Date(timeIntervalSince1970: self)
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(delta/60)分" }
        if Calendar.current.isDateInToday(date) { return "\(delta/3600)时" }
        if Calendar.current.isDateInYesterday(date) { return "昨天" }
        let f = Calendar.current.dateComponents([.month, .day], from: date)
        return "\(f.month ?? 1)/\(f.day ?? 1)"
    }
}

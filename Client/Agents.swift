import AppKit
import Foundation
import Security

extension Identity {
    static var chat: URL { root.appendingPathComponent("Chat", isDirectory: true) }
}

struct ModelSearchRequest: Identifiable {
    let id: String
    let session: String?
}

struct AgentInfo: Codable, Equatable, Identifiable {
    var id, title: String
    var available: Bool
    var version, message: String
    var models: [ModelChoice]
    var defaultModel: String?
    var authState: String?
    var plan: String?
    var loginLabel: String? {
        switch authState {
        case "official": return plan.flatMap { $0.isEmpty ? nil : $0 } ?? "官方账号"
        case "key": return "API 密钥"
        case "missing": return "未安装"
        case "signedOut": return "未登录"
        case "unknown": return "状态未确认"
        default: return nil
        }
    }
    static var ids: [String] { AgentCapabilities.all.map(\.id) }
    static var local: [String] { AgentCapabilities.all.filter(\.local).map(\.id) }
    static var initiallyOff: [String] { AgentCapabilities.all.filter(\.defaultOff).map(\.id) }
    static var quotaIDs: [String] { AgentCapabilities.all.filter(\.quota).map(\.id) }
    static var mcpIDs: [String] { AgentCapabilities.all.filter(\.mcp).map(\.id) }
    static func short(_ key: String) -> String { AgentCapabilities.lookup(key).short }
    static func name(_ key: String) -> String { AgentCapabilities.lookup(key).title }
    static func modes(_ key: String) -> [Mode] {
        let supported = AgentCapabilities.lookup(key).modes
        return Mode.allCases.filter { supported.contains($0.rawValue) }
    }
    var capabilities: AgentCapabilities { AgentCapabilities.lookup(id) }
    var short: String { capabilities.short }
    var host: String { capabilities.host }
    var hasLargeDirectory: Bool { id != "claude" && models.count > 40 }

    func menuModels(selected: String) -> [ModelChoice] {
        guard hasLargeDirectory else { return models }
        var items = Array(models.prefix(6))
        if !selected.isEmpty, !items.contains(where: { $0.id == selected }),
           let chosen = models.first(where: { $0.id == selected }) {
            items.insert(chosen, at: 0)
        }
        return items
    }

    func matchingModels(_ query: String) -> [ModelChoice] {
        let raw = query.trimmed
        let term = raw.lowercased()
        guard !term.isEmpty else { return models }
        // Prefer an exact, case-sensitive ID even if an earlier label contains it.
        var exact: [ModelChoice] = []
        var matches: [ModelChoice] = []
        for item in models {
            if item.id == raw { exact.append(item) }
            else if item.id.lowercased().contains(term) || item.title.lowercased().contains(term) {
                matches.append(item)
            }
        }
        return exact + matches
    }
    var autoTitle: String {
        if let key = defaultModel, let model = models.first(where: { $0.id == key }) {
            return "默认 · " + model.title
        }
        return "跟随智能体"
    }
}

struct PhoneReceipt: Codable, Equatable {
    var sids, jids: [String]
    // Legacy and text requests have no image signature. A text receipt cannot
    // acknowledge an upload that accidentally reused the same request ID.
    var imageSignature: String?
}

struct BotProfile: Codable, Equatable, Identifiable {
    var id = Identity.new()
    var name = ""
    var instruction = ""
    var memory = ""
    var options = Options(model: "", effort: "")
    var role: String {
        var parts = ["你是 \(name)。", instruction.trimmed]
        if !memory.trimmed.isEmpty { parts.append("长期备注\n" + memory.trimmed) }
        return parts.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    static let starting: [BotProfile] = [
        BotProfile(
            id: "10100000000000000000000000000001", name: "开发搭档", instruction: "先读项目相关代码，完成需求，运行合适的测试。汇报实际改动和仍需确认的事项。"),
        BotProfile(
            id: "10100000000000000000000000000002", name: "代码审查",
            instruction: "独立检查实现是否符合需求，按影响排序，给出文件路径、复现步骤和针对性改进建议。不要修改文件。",
            options: Options(mode: .ask, model: "", effort: "", provider: "codex")),
        BotProfile(
            id: "10100000000000000000000000000003", name: "交互设计",
            instruction: "从界面和真实使用场景出发，找出操作冗余和信息不清的地方，给出可直接实施的中文文案与交互方案。",
            options: Options(mode: .ask, model: "", effort: "", provider: "agy")),
    ]
}

struct Recipient: Identifiable, Equatable, Codable {
    var options: Options
    var assignment = ""
    // Each editor row can target a different model from the same provider.
    var slotID: String?
    var dependencies, writeScopes: [String]?
    var followUpJID: String?
    var id: String { slotID ?? options.botID ?? options.agent }
}

// Group identifiers are only unique within their originating project.
struct GroupSelection: Hashable, Identifiable {
    let groupID, pid: String
    var id: Self { self }
}

struct TeamDraft: Identifiable {
    var id = Identity.new()
    var members: [Recipient]
    var prompt: String
    var sid: String?
    var original: Draft
    var flow: TeamFlow = .parallel
    var lead: Recipient?
    var verificationCommand = ""
    var recipients: [Recipient] {
        if flow == .competition { return members.map(\.candidate) }
        guard flow.hasLead, let lead else { return members }
        return members + [lead]
    }
}

private extension Draft {
    // The team editor owns the prompt, but independent jobs only carry a guest's
    // model and assignment. Keep the source if any other draft data stays behind.
    func transfersToTeam(_ content: Draft, recipients: [Recipient]) -> Bool {
        guard attachments == content.attachments, goalCommand == content.goalCommand,
            sessionRefs == content.sessionRefs, solo != true, proposalJID == nil
        else { return false }
        return (members ?? []).allSatisfy { member in
            guard member.dependencies?.isEmpty != false, member.writeScopes?.isEmpty != false,
                member.followUpJID == nil
            else { return false }
            return recipients.contains {
                $0.slotID == member.id && $0.options == member.options && $0.assignment == member.assignment
            }
        }
    }
}

struct DispatchFailure: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Keep one text analysis for the composer. Session, model, enabled providers
/// and explicit member choices are read live, even when two drafts share text.
@MainActor
final class DraftRoutingCache {
    final class Analysis {
        let text: String
        let revision: UInt64
        lazy var hasText = Draft(text: text).hasContent
        lazy var trimmed = text.trimmed
        lazy var collaborationCue = Draft(text: text).requestsCollaboration
        private var preview: (text: String, matches: Bool)?

        init(text: String, revision: UInt64) {
            self.text = text
            self.revision = revision
        }

        func matches(_ hint: String) -> Bool {
            if let preview, Workspace.sameDraftText(preview.text, hint) { return preview.matches }
            let matches = hint == trimmed
            preview = (hint, matches)
            return matches
        }
    }

    private var current = Analysis(text: "", revision: 0)

    func resolve(_ text: String) -> Analysis {
        if !Workspace.sameDraftText(current.text, text) {
            current = Analysis(text: text, revision: current.revision &+ 1)
        }
        return current
    }
}

@MainActor extension Workspace {
    func isEnabled(_ id: String) -> Bool {
        AgentInfo.ids.contains(id) && !(library.disabledAgents ?? AgentInfo.initiallyOff).contains(id)
    }
    var enabledIDs: [String] {
        let disabled = library.disabledAgents ?? AgentInfo.initiallyOff
        return AgentInfo.ids.filter { !disabled.contains($0) }
    }
    var agents: [AgentInfo] { enabledIDs.map(info) }
    var enabledBots: [BotProfile] { bots.filter { isEnabled($0.options.agent) } }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard AgentInfo.ids.contains(id), enabled != isEnabled(id) else { return }
        let previous = library
        var disabled = Set(library.disabledAgents ?? AgentInfo.initiallyOff)
        if enabled { disabled.remove(id) } else { disabled.insert(id) }
        library.disabledAgents = disabled.sorted()
        // Only the starting choice for new chats changes. A session may own a schedule.
        normalizeDefaultAgent()
        guard save() else {
            library = previous
            return
        }
        if id == "claude" {
            checking = enabled
            device = DeviceStatus()
        } else {
            agentChecks.remove(id)
            localAgents[id] = nil
        }
        if !enabled {
            discovery.remove(id)
            preferSignedInClient()
        }
        syncAgents()
        quotas.setProviders(enabledIDs)
        if ready && enabled {
            if id == "claude" { bridge.post(["op": "doctor"]) } else { refreshAgents([id]) }
            if DiscoveryIndex.sources.contains(id) { scanHistory() }
        }
    }

    func normalizeDefaultAgent() {
        let old = library.defaults
        guard !isEnabled(old.agent), let next = enabledIDs.first else { return }
        if old.botID == nil {
            var known = library.agentPreferences ?? [:]
            known[old.agent] = old
            library.agentPreferences = known
        }
        library.defaults = preset(next, previous: old)
    }

    @discardableResult
    func loadDeepSeekKey() -> String {
        do {
            let key = try DeepSeekKeyFile().read()
            hasDeepSeekKey = !key.isEmpty
            deepSeekKeyError = nil
            return key
        } catch {
            hasDeepSeekKey = false
            deepSeekKeyError = error.localizedDescription
            return ""
        }
    }

    func syncAgents() {
        guard booted else { return }
        let key = isEnabled("deepseek") ? loadDeepSeekKey() : ""
        var configured = [ModelConnection]()
        var problems = [String: String]()
        for row in modelSources {
            do {
                let secret = isEnabled(row.id) ? try storedKey(row) : ""
                configured.append(try ModelConnection(row, apiKey: secret))
            } catch {
                problems[row.id] = error.localizedDescription
                if let config = try? ModelConnection(row, apiKey: "") { configured.append(config) }
            }
        }
        sourceErrors = problems
        bridge.post(AgentConfiguration(
            enabled: enabledIDs.filter { problems[$0] == nil }, deepseekKey: key,
            deletedSessions: library.deletedSessions, claudeTarget: library.claudeTarget, legacyClaudeTarget: library.legacyClaudeTarget,
            customProviders: configured))
    }

    private func refreshDeepSeekKey() {
        syncAgents()
        quotas.reset("deepseek")
        if ready { refreshAgents(["deepseek"]) }
    }

    func migrateDeepSeekKey() async {
        guard !migratingDeepSeekKey, !hasDeepSeekKey else { return }
        migratingDeepSeekKey = true
        defer { migratingDeepSeekKey = false }
        do {
            // macOS can request authorization for the old item. Keep the UI responsive.
            let removed = try await Task.detached { try DeepSeekKeyFile().migrate() }.value
            hasDeepSeekKey = true
            deepSeekKeyError = nil
            if isEnabled("deepseek") { refreshDeepSeekKey() }
            if !removed {
                deepSeekKeyError = "已改用本机文件，但旧密钥仍在钥匙串中。可在「钥匙串访问」中删除旧条目。"
            }
        } catch { deepSeekKeyError = error.localizedDescription }
    }

    func updateDeepSeekKey(_ value: String) {
        let key = value.trimmed
        do {
            try DeepSeekKeyFile().write(key)
            deepSeekKeyError = nil
            hasDeepSeekKey = !key.isEmpty
            if key.isEmpty {
                setEnabled("deepseek", false)
                if isEnabled("deepseek") {
                    // Even if saving the switch failed, forget the key in the running engine.
                    refreshDeepSeekKey()
                }
            } else if !isEnabled("deepseek") {
                setEnabled("deepseek", true)
            } else {
                refreshDeepSeekKey()
            }
        } catch { deepSeekKeyError = error.localizedDescription }
    }
    func disabledMessage(_ id: String) -> String {
        enabledIDs.isEmpty ? "还没有启用智能体，请在设置中开启。" : AgentInfo.short(id) + " 已停用，请切换智能体或在设置中重新启用。"
    }
    var bots: [BotProfile] {
        get { library.bots ?? BotProfile.starting }
        set { library.bots = newValue }
    }
    func bot(_ options: Options) -> BotProfile? {
        guard let id = options.botID else { return nil }
        return bots.first { $0.id == id }
    }
    func info(_ id: String) -> AgentInfo {
        if !isEnabled(id) {
            return AgentInfo(id: id, title: AgentInfo.name(id), available: false, version: "", message: "已停用", models: [])
        }
        if id == "claude" {
            return AgentInfo(
                id: id, title: AgentInfo.name(id), available: device.ready, version: device.version,
                message: device.ready ? device.subscription + " 已连接" : device.message, models: catalog.all,
                authState: device.authState, plan: device.plan)
        }
        if let profile = source(id) {
            let error = sourceErrors[id]
            return AgentInfo(
                id: id, title: profile.title, available: error == nil, version: "",
                message: error ?? (profile.format.title + " · 发送时连接"), models: choices(for: profile),
                defaultModel: profile.models.first)
        }
        if var actual = localAgents[id] {
            if actual.models.isEmpty, let cached = library.agents?.first(where: { $0.id == id }) {
                actual.models = cached.models
                if actual.defaultModel?.isEmpty != false { actual.defaultModel = cached.defaultModel }
            }
            return actual
        }
        let cache = library.agents?.first { $0.id == id }
        return AgentInfo(
            id: id, title: AgentInfo.name(id), available: false, version: cache?.version ?? "", message: "正在检查本机连接…",
            models: cache?.models ?? [], defaultModel: cache?.defaultModel)
    }
    func refreshAgents(_ ids: [String] = AgentInfo.local) {
        for id in ids where AgentInfo.local.contains(id) && isEnabled(id) && source(id) == nil {
            agentChecks.insert(id)
            bridge.post(["op": "providers", "provider": id])
        }
    }
    func accountInfo(_ o: Options) -> AgentInfo {
        if let id = o.accountID, isEnabled("codex"), let account = profileInfo[id] { return account }
        return info(o.agent)
    }

    func modelName(_ o: Options) -> String {
        if o.agent == "claude" { return catalog.title(o.model) }
        if isEnabled(o.agent), let profile = source(o.agent) {
            let id = o.model.isEmpty ? profile.models.first ?? "" : o.model
            return profile.modelTitles?[id] ?? (id.isEmpty ? "默认模型" : id)
        }
        let agent = accountInfo(o)
        if o.model.isEmpty {
            return agent.models.first { $0.id == agent.defaultModel }?.title ?? "默认模型"
        }
        return agent.models.first { $0.id == o.model }?.title ?? o.model
    }
    func levels(_ o: Options) -> [String] {
        let capabilities = AgentCapabilities.lookup(o.agent)
        if !capabilities.local { return capabilities.levels(catalog.levels(for: o.model)) }
        if capabilities.efforts.isEmpty { return [""] }
        let choice = accountInfo(o)
        let row = choice.models.first { $0.id == (o.model.isEmpty ? choice.defaultModel : o.model) }
        return capabilities.levels(row?.efforts ?? [])
    }
    func effort(for o: Options) -> String { levels(o).contains(o.effort) ? o.effort : "" }
    func offersCodexFast(_ o: Options) -> Bool {
        guard o.agent == "codex", isEnabled("codex") else { return false }
        let agent = accountInfo(o)
        let id = o.model.isEmpty ? agent.defaultModel : o.model
        return agent.models.first { $0.id == id }?.supportsFast != false
    }

    /// Speed is independent of effort. A new Codex request always specifies
    /// Standard or Fast, even when the native CLI has a different default.
    func codexSpeed(for o: Options) -> Bool? {
        guard o.agent == "codex" else { return nil }
        return o.codexFast == true && offersCodexFast(o)
    }

    var codexAccess: CodexAccess {
        get { options.codexAccess ?? library.defaults.codexAccess ?? .full }
        set {
            options.codexAccess = newValue
            library.defaults.codexAccess = newValue
        }
    }
    func preset(_ key: String, previous: Options? = nil) -> Options {
        var fresh =
            library.agentPreferences?[key]
            ?? (library.defaults.agent == key
                ? library.defaults : Options(model: "", effort: "", provider: key))
        if let previous {
            fresh.mode = previous.mode
            fresh.auto = previous.auto
            if previous.agent == key && previous.botID == nil { fresh = previous }
        }
        let modes = AgentInfo.modes(key)
        if !modes.contains(fresh.mode), let first = modes.first { fresh.mode = first }
        // Permission follows the conversation, independent of per-model preferences.
        fresh.codexAccess = previous?.codexAccess ?? library.defaults.codexAccess
        // Switching providers preserves speed only within this conversation.
        fresh.codexFast = previous?.codexFast
        fresh.codexAccount = previous == nil ? library.defaultCodexAccount : previous?.codexAccount
        fresh.botID = nil
        return fresh
    }
    func chooseAgent(_ key: String) {
        guard isEnabled(key) else { return }
        let prior = options
        if prior.botID == nil {
            var known = library.agentPreferences ?? [:]
            known[prior.agent] = prior
            library.agentPreferences = known
        }
        options = preset(key, previous: prior)
        focusID += 1
    }
    func chooseClaudeModel(_ model: String) {
        chooseModel(model, for: "claude")
    }
    func chooseModel(_ model: String, for agent: String) {
        guard isEnabled(agent) else { return }
        if options.agent != agent { chooseAgent(agent) }
        options.model = model
    }
    func requestModel(_ o: Options) -> String {
        guard o.model.isEmpty else { return o.model }
        if let profile = source(o.agent), isEnabled(o.agent) { return profile.models.first ?? "" }
        return o.agent == "deepseek" ? info(o.agent).defaultModel ?? "" : ""
    }

    var draftMembers: [DraftMember] {
        get { draft.members ?? [] }
        set {
            let existing = Set(newValue.map(\.id))
            var copy = draft
            copy.members = newValue.isEmpty ? nil : newValue.map { row in
                var value = row
                value.dependencies = row.dependencies?.filter(existing.contains)
                return value
            }
            // Without its members the draft is no longer the suggested round.
            if newValue.isEmpty { copy.proposalJID = nil }
            draft = copy
        }
    }

    func invite(_ provider: String) {
        guard isEnabled(provider) else { return }
        draftMembers.append(DraftMember(options: preset(provider, previous: options)))
    }

    func inviteOthers() {
        let selected = Set(draftMembers.map { $0.options.agent } + [options.agent])
        for provider in enabledIDs where !selected.contains(provider) { invite(provider) }
    }

    func memberModels(_ provider: String) -> [ModelChoice] {
        memberModels(for: info(provider))
    }
    func memberModels(for agent: AgentInfo) -> [ModelChoice] {
        var models = agent.models
        let custom = library.customModel.trimmed
        if agent.id == "claude", !custom.isEmpty, !models.contains(where: { $0.id == custom }) {
            models.append(ModelChoice(id: custom, alias: "", title: Options.display(custom), efforts: []))
        }
        return models
    }

    func configureCollaboration(_ request: inout Submission) throws {
        try configureCollaboration(
            &request, host: options, collaborators: draftMembers.map {
                Recipient(options: $0.options, assignment: $0.assignment, slotID: $0.id,
                          dependencies: $0.dependencies, writeScopes: $0.writeScopes, followUpJID: $0.followUpJID)
            })
    }

    /// A phone may be editing a different session from the Mac. Only the sender's
    /// chosen host and guests determine this turn's routing and permissions.
    func configureCollaboration(
        _ request: inout Submission, host: Options, collaborators: [Recipient]
    ) throws {
        let access = host.codexAccess ?? library.defaults.codexAccess ?? .full
        func member(_ choice: Options, assignment: String = "") -> AgentMember {
            AgentMember(
                provider: choice.agent, model: requestModel(choice), effort: effort(for: choice),
                assignment: assignment.trimmed, codexAccess: choice.agent == "codex" ? access : nil,
                codexFast: codexSpeed(for: choice), codexAccount: choice.accountID)
        }
        let catalog = Dictionary(uniqueKeysWithValues: enabledIDs.map { ($0, memberModels($0).map(\.id)) })
        if !collaborators.isEmpty {
            request.members = try collaborators.map { row in
                try validateAccount(row.options)
                let choice = row.options
                guard isEnabled(choice.agent) else { throw DispatchFailure(disabledMessage(choice.agent)) }
                guard row.followUpJID != nil || choice.model.isEmpty || catalog[choice.agent]?.contains(choice.model) == true else {
                    throw DispatchFailure("请为 \(AgentInfo.short(choice.agent)) 重新选择协作模型。")
                }
                var result = member(choice, assignment: row.assignment)
                result.memberID = row.slotID
                result.dependencies = row.dependencies
                result.writeScopes = row.writeScopes
                result.followUpJID = row.followUpJID
                return result
            }
        }
        request.agentPresets = enabledIDs.map { member(preset($0, previous: host)) }
        request.modelCatalog = catalog
    }
    // MARK: Routing preview

    /// Changes whenever the engine might route the current draft differently.
    var routeSignature: Int {
        var hasher = Hasher()
        hasher.combine(library.selected)
        hasher.combine(options.agent)
        hasher.combine(requestModel(options))
        hasher.combine(options.mode)
        hasher.combine(enabledIDs)
        hasher.combine(draftRouting.resolve(draft.text).revision)
        for item in draft.attachments { hasher.combine(item.name) }
        for member in draftMembers {
            hasher.combine(member.options.agent)
            hasher.combine(!Draft(text: member.assignment).hasContent)
        }
        hasher.combine(ready)
        return hasher.finalize()
    }

    /// The preview that belongs to the selected conversation. An earlier answer stays
    /// visible while the next one is on its way, so the strip does not blink while typing.
    var visibleRoute: RouteHint? {
        guard let hint = routeHint, hint.sid == library.selected, isEnabled(options.agent),
            draftRouting.resolve(draft.text).hasText || (hint.preview.swarm == true && !draft.attachments.isEmpty)
        else { return nil }
        if !draftMembers.isEmpty { return hint.preview.planning ? hint : nil }
        return hint.preview.isEmpty ? nil : hint
    }

    /// Return must start a fresh turn when this message brings in other agents.
    var invitesCollaboration: Bool {
        let content = draft
        if content.needsSeparateTurn || content.members?.isEmpty == false { return true }
        guard content.solo != true else { return false }
        let analysis = draftRouting.resolve(content.text)
        if analysis.collaborationCue { return true }
        guard let hint = routeHint, hint.sid == library.selected, !hint.preview.members.isEmpty else { return false }
        return analysis.matches(hint.text)
    }

    func requestRoute() {
        let text = draftRouting.resolve(draft.text).trimmed
        // Two documents can start a round without any wording.
        guard ready, !text.isEmpty || draft.attachments.count > 1, text.count <= 20000, isEnabled(options.agent),
            options.botID == nil || bot(options) != nil
        else {
            routeHint = nil
            routeAsked = nil
            return
        }
        var probe = Submission(
            sid: library.selected ?? "", project: "", prompt: text, mode: options.mode,
            model: requestModel(options), effort: "", auto: false, attachments: [])
        guard (try? configureCollaboration(&probe)) != nil else {
            routeHint = nil
            routeAsked = nil
            return
        }
        let ticket = Identity.new()
        routeAsked = (ticket, library.selected, text)
        bridge.post(
            RouteRequest(
                ticket: ticket, sid: probe.sid, prompt: text, provider: options.agent, model: probe.model,
                mode: options.mode, attachments: draft.attachments, members: probe.members ?? [], agentPresets: probe.agentPresets ?? [],
                modelCatalog: probe.modelCatalog ?? [:]))
    }

    func acceptRoute(_ event: Event) {
        guard let asked = routeAsked, asked.ticket == event.ticket, let preview = event.routing else { return }
        routeAsked = nil
        routeHint = RouteHint(sid: asked.sid, text: asked.text, preview: preview)
    }

    /// Turn the inferred roster into editable members. They then take precedence over the wording.
    func adoptRoute() {
        guard let hint = visibleRoute, draftMembers.isEmpty else { return }
        let rows = hint.preview.members.filter { $0.enabled != false && isEnabled($0.provider) }
        let ids = Set(rows.compactMap(\.memberID))
        draftMembers = rows.map { row in
            var choice = preset(row.provider, previous: options)
            choice.model = row.model.isEmpty || memberModels(row.provider).contains { $0.id == row.model }
                ? row.model : ""
            if !row.effort.isEmpty { choice.effort = row.effort }
            if row.provider == "codex" { choice.codexAccount = row.codexAccount }
            return DraftMember(
                id: row.memberID ?? Identity.new(), options: choice, assignment: row.assignment,
                dependencies: row.dependencies?.filter(ids.contains), writeScopes: row.writeScopes,
                followUpJID: row.followUpJID)
        }
        draft.solo = nil
    }

    /// Start exactly what the host suggested. The engine queues the round, so a retry cannot start it twice.
    func startProposal(_ t: Turn, scopePlan: [ProposalScope]? = nil) async throws {
        guard let proposal = t.actionableProposal else { throw DispatchFailure("这份分工建议已处理或暂不可用。") }
        if let stopped = proposal.members.first(where: { !isEnabled($0.provider) }) {
            throw DispatchFailure("\(AgentInfo.short(stopped.provider)) 已停用。请在「模型与智能体」中启用，或点「调整」换一位成员。")
        }
        try await control(WorkControl(op: "teamProposal", jid: t.jid, action: "start", scopePlan: scopePlan))
    }

    func dismissProposal(_ t: Turn, reopen: Bool = false) async throws {
        try await control(WorkControl(op: "teamProposal", jid: t.jid, action: reopen ? "reopen" : "dismiss"))
    }

    /// Put the suggestion into the composer, where members, models and wording can be changed before sending.
    func adjustProposal(_ t: Turn) {
        guard let proposal = t.actionableProposal else { return }
        guard t.sid == library.selected else { tell("请先打开这份建议所在的对话。"); return }
        let rows = proposal.members.filter { isEnabled($0.provider) }
        guard !rows.isEmpty else { tell("建议的成员都已停用，请先在「模型与智能体」中启用。"); return }
        var copy = draft
        copy.members = rows.map { row in
            DraftMember(
                id: row.memberID, options: preset(row.provider, previous: options), assignment: proposal.isPool ? "" : row.assignment,
                dependencies: row.dependencies?.filter { id in rows.contains { $0.memberID == id } },
                writeScopes: row.writeScopes)
        }
        if copy.text.trimmed.isEmpty { copy.text = proposal.prompt }
        copy.solo = nil
        copy.proposalJID = t.jid
        for name in proposal.docs ?? [] {
            let path = URL(fileURLWithPath: t.project).appendingPathComponent(name).path
            guard !copy.attachments.contains(where: { $0.path == path }) else { continue }
            copy.attachments.append(
                Attachment(id: Identity.new(), kind: "reference", name: (name as NSString).lastPathComponent, path: path))
        }
        draft = copy
        focusID += 1
        if rows.count < proposal.members.count { tell("已停用的成员没有放入，可在「协作」里补上其他成员。") }
    }

    func hostRoute(_ lead: AgentMember) {
        guard isEnabled(lead.provider) else { return }
        chooseModel(
            lead.model.isEmpty || memberModels(lead.provider).contains { $0.id == lead.model }
                ? lead.model : preset(lead.provider).model, for: lead.provider)
        focusID += 1
    }

    func saveBot(_ bot: BotProfile) {
        var copy = bot
        copy.name = copy.name.trimmed
        copy.options.botID = nil
        guard !copy.name.isEmpty else { return }
        var all = bots
        if let i = all.firstIndex(where: { $0.id == copy.id }) { all[i] = copy } else { all.append(copy) }
        bots = all
        if library.defaults.botID == copy.id { library.defaults = botOptions(copy) }
        for i in library.sessions.indices where library.sessions[i].options.botID == copy.id {
            var changed = copy.options
            changed.botID = copy.id
            changed.codexAccess = library.sessions[i].options.codexAccess ?? changed.codexAccess
            library.sessions[i].options = changed
        }
        save()
    }
    func removeBot(_ id: String) {
        bots.removeAll { $0.id == id }
        for i in library.sessions.indices where library.sessions[i].options.botID == id {
            library.sessions[i].options.botID = nil
        }
        if library.defaults.botID == id { library.defaults.botID = nil }
        save()
    }
    func botOptions(_ b: BotProfile) -> Options {
        var o = b.options
        o.botID = b.id
        o.codexAccess = o.codexAccess ?? library.defaults.codexAccess
        return o
    }
    func startBot(_ b: BotProfile, new: Bool = false) {
        guard isEnabled(b.options.agent) else { tell(disabledMessage(b.options.agent)); return }
        settingsPage = nil
        do {
            let p = try currentProject ?? scratch()
            if !new, let prior = ordered.first(where: { $0.pid == p.id && $0.options.botID == b.id }) {
                select(prior.id)
                return
            }
            let before = library.selected == nil ? library.startDraft : Draft()
            newConversation(p.id, force: true)
            options = botOptions(b)
            if !before.isBlank {
                draft = before
                library.startDraft = Draft()
            }
        } catch { tell(error.localizedDescription) }
    }
    func scratch() throws -> Project {
        try FileManager.default.createDirectory(
            at: Identity.chat, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let pid = register(Identity.chat.path)
        guard let result = project(pid) else { throw DispatchFailure("无法建立自由对话。") }
        return result
    }
    func openScratch(transfer: Bool = false) {
        do {
            let previous = transfer ? draft : Draft()
            let origin = library.selected
            let destination = try scratch()
            let previousOptions = options
            newConversation(destination.id, force: true)
            options = previousOptions
            if previousOptions.botID == nil { options.mode = .ask }
            if transfer {
                draft = previous
                setDraft(Draft(), for: origin)
            }
        } catch { tell(error.localizedDescription) }
    }
    func submission(
        sid: String, project: Project, content: Draft, options o: Options, group: String? = nil,
        assignment: String = ""
    ) -> Submission {
        let bot = bot(o)
        let instruction = [bot?.role ?? "", assignment.trimmed.isEmpty ? "" : "你本次负责的部分\n" + assignment.trimmed].filter
        { !$0.isEmpty }.joined(separator: "\n\n")
        let consultant = o.agent == "deepseek" && isEnabled("codex") ? preset("codex") : nil
        let citations = project.id.isEmpty ? [] : memoryReferences(project: project, query: content.text)
        return Submission(
            sid: sid, project: project.path, prompt: content.text, mode: o.mode, model: requestModel(o),
            effort: effort(for: o), auto: o.auto, attachments: content.attachments,
            provider: o.agent, botID: bot?.id, botName: bot?.name, groupID: group,
            instruction: instruction.isEmpty ? nil : instruction,
            assignment: assignment.trimmed.isEmpty ? nil : assignment.trimmed,
            importSource: library.sessions.first(where: { $0.id == sid })?.imported?.source,
            codexAccess: o.agent == "codex" ? (o.codexAccess ?? library.defaults.codexAccess ?? .full) : nil,
            codexFast: codexSpeed(for: o), codexAccount: o.accountID,
            consultModel: consultant?.model, consultEffort: consultant.map { effort(for: $0) },
            memoryRefs: citations.isEmpty ? nil : citations,
            goalCommand: content.goalCommand, sessionRefs: content.sessionRefs?.uniqueSources.map { source in
                var ref = source
                ref.excerpt = nil
                return ref
            },
            projectWorkflows: group == nil && o.mode != .ask && content.goalCommand == nil
                ? self.project(project.id)?.workflowSnapshot() : nil)
    }

    func validate(_ content: Draft, for selection: Options, project: Project) throws {
        try validateAccount(selection)
        let profile = AgentCapabilities.lookup(selection.agent)
        guard profile.modes.contains(selection.mode.rawValue) else {
            throw DispatchFailure("当前智能体不支持这个工作模式。")
        }
        if !profile.images && content.attachments.contains(where: \.isImage) {
            throw DispatchFailure("\(profile.short) 不支持图片，请移除图片或切换智能体。")
        }
        guard let command = content.goalCommand else { return }
        guard project.path != Identity.chat.path, selection.mode != .ask else {
            throw DispatchFailure("持续目标需要在项目中选择编辑或开发模式。")
        }
        guard !content.text.trimmed.isEmpty, TeamFlow.validCheckCommand(command) else {
            throw DispatchFailure("请填写目标和要在 Mac 上运行的验收命令。")
        }
    }

    func phoneActiveTurn(_ sid: String) -> Turn? {
        turns[sid]?.first { !$0.done && $0.phase != "queued" }
    }

    /// One local transaction before posting. Phone requests never replace a Mac draft
    /// or steal its current selection. A retried phone send returns the original ids.
    @discardableResult
    func dispatch(
        content: Draft, pid: String, sid: String?, recipients: [Recipient], requestID: String? = nil,
        consumeDraft: Bool = false, editedFrom: Draft? = nil, flow: TeamFlow = .parallel, verificationCommand: String? = nil,
        phone: Bool = false, collaborators: [Recipient] = [], steerTo: String? = nil,
        imageSignature: String? = nil
    ) throws -> PhoneReceipt {
        if let id = requestID, let record = library.mobileReceipts?[id] {
            guard record.imageSignature == imageSignature else { throw DispatchFailure("原请求内容已变，请重新发送。") }
            return record
        }
        guard content.hasContent, !recipients.isEmpty, sid == nil || recipients.count == 1,
            recipients.allSatisfy({ AgentInfo.ids.contains($0.options.agent) })
        else { throw DispatchFailure("请填写任务并选择智能体。") }
        guard recipients.count >= flow.minimumCount else { throw DispatchFailure(flow.minimumMessage) }
        if flow == .competition && !TeamFlow.validCheckCommand(verificationCommand) {
            throw DispatchFailure("请填写本组共用的验收命令。")
        }
        let hosted = (phone || !collaborators.isEmpty) && recipients.count == 1 && recipients[0].assignment.trimmed.isEmpty
        guard collaborators.isEmpty || (hosted && collaborators.allSatisfy { $0.options.botID == nil }) else {
            throw DispatchFailure("请在单人对话中选择协作智能体。")
        }
        if steerTo != nil {
            guard collaborators.isEmpty, !content.requestsCollaboration, !content.needsSeparateTurn else {
                throw DispatchFailure("协作需要单独执行，请将这条消息排队发送。")
            }
            guard hosted, sid != nil else { throw DispatchFailure("请在原对话中引导正在执行的任务。") }
        }
        for member in recipients where !isEnabled(member.options.agent) {
            throw DispatchFailure(disabledMessage(member.options.agent))
        }
        for member in recipients where member.options.botID != nil {
            guard let current = bot(member.options), current.options.agent == member.options.agent else {
                throw DispatchFailure("Bot 配置已变更，请重新选择成员。")
            }
        }
        let before = library
        var saved = false
        defer { if !saved { library = before } }
        let p: Project
        if pid == "scratch" {
            p = try scratch()
        } else if let existing = project(pid), !existing.hidden {
            p = existing
        } else {
            throw DispatchFailure("找不到指定项目，请在 Mac 上打开。")
        }
        if let id = sid, !library.sessions.contains(where: { $0.id == id && $0.pid == p.id && !$0.archived }) {
            throw DispatchFailure("当前对话不在这个项目中。")
        }
        if content.goalCommand != nil && (recipients.count != 1 || flow != .parallel) {
            throw DispatchFailure("持续目标使用单个主持人，可以在同一轮邀请多位成员。")
        }
        for recipient in recipients { try validate(content, for: recipient.options, project: p) }
        let group = recipients.count > 1 ? Identity.new() : nil
        var batch = [Submission]()
        for (index, target) in recipients.enumerated() {
            var o = flow == .competition ? target.candidate.options : target.options
            var job: Submission
            if let id = sid, let i = library.sessions.firstIndex(where: { $0.id == id }) {
                o.codexAccess = o.codexAccess ?? library.sessions[i].options.codexAccess
                if o.botID == nil && library.sessions[i].options.botID == nil {
                    o.codexFast = o.codexFast ?? library.sessions[i].options.codexFast
                }
                library.sessions[i].updated = Date.now.timeIntervalSince1970
                library.sessions[i].suggestTitle(content.text, attachments: content.attachments)
                if steerTo == nil && library.sessions[i].draft.isBlank { library.sessions[i].options = o }
                job = submission(sid: id, project: p, content: content, options: o, assignment: target.assignment)
            } else {
                let stage = flow.stage(at: index, count: recipients.count)
                var entry = Conversation(pid: p.id, options: o)
                entry.suggestTitle(content.text, attachments: content.attachments, stage: stage)
                library.sessions.append(entry)
                job = submission(
                    sid: entry.id, project: p, content: content, options: o, group: group,
                    assignment: target.assignment)
                if flow != .parallel {
                    job.teamFlow = flow
                    job.teamInputs = flow.inputs(earlier: batch, final: index == recipients.count - 1)
                }
                if flow == .competition { job.verificationCommand = verificationCommand }
            }
            if hosted {
                if let steerTo {
                    guard let active = phoneActiveTurn(job.sid), active.jid == steerTo,
                        p.matchesFolder(active.project),
                        active.acceptsSteering(from: job.agent, botID: job.botID, model: job.model)
                    else { throw DispatchFailure("原任务已无法接收这条引导，请刷新后重试或排队发送。") }
                    job.steerTo = steerTo
                }
                try configureCollaboration(&job, host: o, collaborators: collaborators)
                // A phone image upload addresses one recipient. Its caption
                // must not trigger a second upload via inferred collaboration.
                if imageSignature != nil { job.solo = true }
            }
            batch.append(job)
        }
        if consumeDraft, !phone, draft == (editedFrom ?? content), draft.transfersToTeam(content, recipients: recipients) {
            draft = Draft()
        }
        let receipt = PhoneReceipt(sids: batch.map(\.sid), jids: batch.map(\.jid), imageSignature: imageSignature)
        if let key = requestID {
            if library.mobileReceipts == nil { library.mobileReceipts = [:] }
            library.mobileReceipts?[key] = receipt
        }
        library.pending += batch
        guard save() else { throw DispatchFailure("无法保存任务，当前消息还没有发出。") }
        saved = true
        if ready { for cmd in batch { bridge.post(cmd) } } else { connect() }
        return receipt
    }
    func prepareTeam() {
        guard let fallback = enabledIDs.first else { settingsPage = .agents; return }
        var first = isEnabled(options.agent) ? options : preset(fallback)
        if currentProject == nil && first.botID == nil { first.mode = .ask }
        var members = [Recipient(options: first)]
        let others = agents.filter { $0.id != first.agent }
        if !draftMembers.isEmpty {
            members += draftMembers.map { Recipient(options: $0.options, assignment: $0.assignment, slotID: $0.id) }
        } else if let companion = others.first(where: { $0.available }) ?? others.first {
            var other = preset(companion.id, previous: first)
            other.mode = .ask
            members.append(Recipient(options: other))
        }
        teamDraft = TeamDraft(
            members: members, prompt: draft.text, sid: library.selected, original: draft)
    }
    func runTeam(_ team: TeamDraft) throws {
        guard team.sid == library.selected, processing == 0 else { throw DispatchFailure("请回到原会话，等待附件载入。") }
        // Imports finish in the live draft while the team editor is open.
        let source = draft
        var original = team.original
        guard source.attachments.map(\.id) == original.attachments.map(\.id) else {
            throw DispatchFailure("附件已变更，请回到原会话检查附件后重新打开多人协作。")
        }
        for i in original.attachments.indices where original.attachments[i].kind == "importing" {
            original.attachments[i] = source.attachments[i]
        }
        guard !team.flow.hasLead || team.lead != nil else { throw DispatchFailure("请选择汇总人。") }
        let result = try dispatch(
            content: Draft(text: team.prompt, attachments: source.attachments),
            pid: currentProject?.id ?? "scratch",
            sid: nil, recipients: team.recipients,
            consumeDraft: true, editedFrom: original,
            flow: team.flow, verificationCommand: team.verificationCommand)
        teamDraft = nil
        let openFirst = team.flow == .parallel || team.flow == .competition || team.flow == .review
        if let id = openFirst ? result.sids.first : result.sids.last { select(id) }
    }

    // Earlier versions opened every member at dispatch. Once replay has
    // identified the groups, keep the selected member in the group's first slot.
    func consolidateTeamTabs() {
        guard let order = library.tabOrder, order.count > 1 else { return }
        var seen = Set<String>()
        let selected = library.selected
        let compact = order.compactMap { id -> String? in
            guard let team = conversationTeam(id) else { return id }
            guard seen.insert(team.primary).inserted else { return nil }
            if let selected, team.members.contains(selected) { return selected }
            return id
        }
        if compact != order { editTabs { $0.tabOrder = compact } }
    }

    func trackTab(_ id: String) {
        let reopen = library.closedTabs?.contains(id) == true
        let append = library.tabOrder?.contains(id) != true
        guard reopen || append else { return }
        let existing = conversationTeam(id).flatMap { team in
            library.tabOrder?.firstIndex { team.members.contains($0) }
        }
        editTabs { state in
            if reopen { state.closedTabs?.removeAll { $0 == id } }
            if let existing, append {
                state.tabOrder?[existing] = id
            } else if append {
                if state.tabOrder == nil { state.tabOrder = [] }
                state.tabOrder?.append(id)
            }
        }
    }
    func closeTab(_ id: String) {
        let tabs = openTabs
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        closeTabs([id], leaving: library.tabOrder?.filter { $0 != id } ?? [])
        if library.selected == id {
            let rest = openTabs
            if rest.isEmpty {
                library.selected = nil
                inspectorVisible = false
                refreshProject()
                focusID += 1
            } else {
                select(rest[min(index, rest.count - 1)].id)
            }
        }
    }

    private func closeTabs(_ ids: [String], leaving order: [String]) {
        let closing = Set(ids)
        editTabs { state in
            state.closedTabs = (state.closedTabs ?? []).filter { !closing.contains($0) } + ids
            state.tabOrder = order
        }
    }

    var lastClosedTab: String? {
        let candidates = Set(library.sessions.lazy.filter { !$0.archived }.map(\.id))
        return library.closedTabs?.last(where: { candidates.contains($0) })
    }

    func reopenTab() {
        if let id = lastClosedTab { select(id) }
    }

    func closeNeighbors(of id: String, rightOnly: Bool) {
        let ids = openTabs.map(\.id)
        guard let index = ids.firstIndex(of: id) else { return }
        let rest = rightOnly ? Array(ids.prefix(index + 1)) : [id]
        let keep = Set(rest)
        var closing = ids.filter { !keep.contains($0) }
        guard !closing.isEmpty else { return }
        let selected = library.selected.flatMap { closing.contains($0) ? $0 : nil }
        if let selected {
            closing.removeAll { $0 == selected }
            closing.append(selected)
        }
        closeTabs(closing, leaving: rest)
        if selected != nil { select(id) }
    }
}

// Encoded only on the private engine pipe, never as part of a Library or Submission.
private struct AgentConfiguration: Encodable {
    let op = "configureAgents"
    let enabled: [String]
    let deepseekKey: String
    let deletedSessions: Set<String>?
    let claudeTarget, legacyClaudeTarget: String?
    let customProviders: [ModelConnection]
}

extension Options {
    var accountID: String? { agent == "codex" && codexAccount != "default" ? codexAccount : nil }
}

extension Workspace {
    var activeProfiles: [CodexProfile] {
        [CodexProfile(id: "default", title: "系统账号")] + (library.codexProfiles ?? []).filter { $0.disabled != true }
    }

    func accountTitle(_ id: String?) -> String {
        guard let id, id != "default" else { return "系统账号" }
        return library.codexProfiles?.first { $0.id == id }?.title ?? "原账号"
    }

    func validateAccount(_ choice: Options) throws {
        if let id = choice.accountID, !activeProfiles.contains(where: { $0.id == id }) {
            throw DispatchFailure("原 Codex 账号已停用，请在账号中心启用或另选账号。")
        }
    }

    func refreshProfile(_ id: String) {
        guard id != "default", isEnabled("codex"), activeProfiles.contains(where: { $0.id == id }) else { return }
        profileStatus[id] = "正在检查…"
        bridge.post(["op": "codexProfile", "ticket": id])
    }

    func makeDefault(_ id: String) {
        guard activeProfiles.contains(where: { $0.id == id }) else { return }
        library.defaultCodexAccount = id == "default" ? nil : id
        if library.defaults.botID == nil { library.defaults.codexAccount = library.defaultCodexAccount }
        save()
    }

    func toggleProfile(_ id: String) {
        guard let index = library.codexProfiles?.firstIndex(where: { $0.id == id }) else { return }
        let disable = library.codexProfiles?[index].disabled != true
        library.codexProfiles?[index].disabled = disable
        if disable && library.defaultCodexAccount == id { makeDefault("default") }
        if !disable { refreshProfile(id) }
        save()
    }

    func addProfile(_ name: String, existing: URL? = nil) throws {
        let title = name.trimmed
        guard !title.isEmpty, title != "系统账号", library.codexProfiles?.contains(where: { $0.title == title }) != true
        else { throw DispatchFailure("请为账号填写不同的名称。") }
        let row = CodexProfile(title: title)
        let manager = FileManager.default
        let folder = row.directory
        if let existing {
            let resolved = existing.resolvingSymlinksInPath().standardizedFileURL.path
            let system = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? manager.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
            guard resolved != URL(fileURLWithPath: system).resolvingSymlinksInPath().standardizedFileURL.path,
                library.codexProfiles?.contains(where: { $0.directory.resolvingSymlinksInPath().standardizedFileURL.path == resolved }) != true
            else { throw DispatchFailure("这个配置目录已绑定到其他账号。") }
            try manager.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.createSymbolicLink(atPath: folder.path, withDestinationPath: resolved)
        } else {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        library.codexProfiles = (library.codexProfiles ?? []) + [row]
        save()
        refreshProfile(row.id)
    }
}

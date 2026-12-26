import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "通用"
    case sidebar = "侧栏"
    case agents = "模型与智能体"
    case bots = "我的 Bot"
    case phone = "手机控制"
    case tools = "电脑与 MCP 工具"

    var id: Self { self }
}

enum SidebarTool: String, CaseIterable {
    case inbox = "任务收件箱"
    case board = "任务看板"
    case routines = "定时任务"
    case team = "多人协作"
    case discovery = "已有会话与项目"
    case files = "快速打开文件"
    case actions = "快捷操作"
    case browser = "网页预览"
    case trees = "Git 工作树"
    case usage = "用量统计"
    case bots = "我的 Bot"
    case phone = "手机控制"
    case tools = "电脑与 MCP 工具"

    static let defaultHidden = allCases.filter { $0 != .inbox }.map(\.rawValue)
}

@MainActor
final class Workspace: ObservableObject {
    static let shared = Workspace()
    @Published var library = Library() { didSet { deferSave() } }
    @Published private(set) var turns: [String: [Turn]] = [:]
    @Published var ready = false
    @Published var journals: [String: SessionJournal] = [:]
    @Published var device = DeviceStatus()
    @Published var checking = true
    @Published var localOps: [String: String] = [:]
    @Published var memorySheet: MemoryEditorRequest?
    @Published var focusID = 0
    @Published var searchID = 0
    @Published var query = ""
    @Published var sidebarVisible = true
    @Published var inspectorVisible = false {
        didSet { if inspectorVisible { webOpen = false } }
    }
    @Published var webOpen = false
    @Published var previewURL: URL?
    @Published var quickOpen = false
    @Published var quickActionsOpen = false
    @Published var usageOpen = false
    @Published var boardOpen = false
    @Published var worktreesOpen = false
    @Published var discoveryOpen = false
    @Published var discovery = DiscoveryIndex()
    var discoveryQuery = ""
    @Published var historyImport: HistoryBatch?
    @Published var importReport: String?
    @Published var inspectID: String?
    @Published var inspectPath: String?
    @Published var diffText: String?
    @Published var settingsPage: SettingsPage?
    @Published var archivedOpen = false
    @Published var tasksOpen = false
    @Published var routinesOpen = false
    @Published var shortcutsOpen = false
    var routineTimer: Timer?
    @Published var renameID: String?
    @Published var localAgents = [String: AgentInfo]()
    @Published var agentChecks = Set<String>()
    @Published var hasDeepSeekKey = false
    @Published var keychainError: String?
    @Published var sourceErrors = [String: String]()
    @Published var modelDirectory: Event?
    private var firstLaunch = false
    @Published var teamDraft: TeamDraft?
    @Published var routeHint: RouteHint?
    var routeAsked: (ticket: String, sid: String?, text: String)?
    @Published var focusedGroupSheet: GroupSelection?
    let phone = PhoneLink()
    var pendingDiff = [String: PendingPhoneDiff]()
    var pendingAnswers = [String: CheckedContinuation<Void, Error>]()

    @Published var toast: String?
    private var lease: LibraryLease?
    var searchRequested = false
    var processing: Int { draft.attachments.filter { $0.kind == "importing" }.count }
    @Published var branch = ""
    @Published var selectedProjectMissing = false
    @Published var scrollID = 0
    @Published var revealTurnID: String?

    let bridge = EngineConnection()
    let quotas = QuotaCenter()
    let tools = ToolManager()
    private var saving: DispatchWorkItem?
    private var pendingToast: DispatchWorkItem?
    private(set) var booted = false
    private var lastCheck = Date.distantPast
    private var consecutiveFailures = 0
    private(set) var closing = false
    private var bringingUp = false
    private var askedForAlert = false
    private var disabledSaves = false
    private var unread: Int { library.sessions.filter { $0.unread && !$0.archived }.count }

    init() {
        do {
            try FileManager.default.createDirectory(
                at: Identity.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(
                at: Identity.media, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lease = try LibraryLease(directory: Identity.root)
            if FileManager.default.fileExists(atPath: Identity.libraryURL.path) {
                var saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
                if saved.defaults.agent == "claude", saved.defaults.model != saved.customModel.trimmed {
                    saved.defaults.model = Options.versioned(saved.defaults.model)
                }
                saved.startDraft.attachments.removeAll { $0.kind == "importing" }
                for i in saved.sessions.indices {
                    if saved.sessions[i].options.agent == "claude",
                        saved.sessions[i].options.model != saved.customModel.trimmed
                    {
                        saved.sessions[i].options.model = Options.versioned(saved.sessions[i].options.model)
                    }
                    saved.sessions[i].draft.attachments.removeAll { $0.kind == "importing" }
                }
                if saved.claudeTarget == nil {
                    saved.claudeTarget = ClaudeLocation.migrationTarget
                    if let host = saved.claudeTarget, !host.isEmpty { saved.legacyClaudeTarget = host }
                }
                library = saved
                installSources()
                normalizeDefaultAgent()
            } else {
                firstLaunch = true
                library.claudeTarget = ClaudeLocation.configuredTarget ?? ""
                installSources()
            }
        } catch {
            if lease == nil {
                disabledSaves = true
                toast = "本地记录目录暂不可用。\(error.localizedDescription)"
                return
            }
            // Preserve the unreadable library; turn journals can still rebuild all conversations.
            if FileManager.default.fileExists(atPath: Identity.libraryURL.path) {
                do {
                    try FileManager.default.copyItem(
                        at: Identity.libraryURL,
                        to: Identity.root.appendingPathComponent("Library-recovery-\(Identity.new()).json"))
                } catch { disabledSaves = true }
            }
            toast = "无法读取项目索引，将从本地对话记录恢复。"
        }
    }

    func shows(_ tool: SidebarTool) -> Bool {
        !(library.hiddenTools ?? SidebarTool.defaultHidden).contains(tool.rawValue)
    }

    func setSidebarTool(_ tool: SidebarTool, visible: Bool) {
        var hidden = library.hiddenTools ?? SidebarTool.defaultHidden
        hidden.removeAll { $0 == tool.rawValue }
        if !visible { hidden.append(tool.rawValue) }
        library.hiddenTools = hidden
    }

    func boot() {
        guard !booted, lease != nil else { return }
        if firstLaunch {
            // Respect the installed CLI's default model and inspect all official clients once.
            library.disabledAgents = ["deepseek"]
        }
        booted = true
        quotas.setProviders(enabledIDs)
        tools.load()
        if let id = library.selected { trackTab(id) }
        bridge.onEvent = { [weak self] event in self?.receive(event) }
        bridge.onExit = { [weak self] reason in self?.stopped(reason) }
        Alerts.shared.prepare()
        Alerts.shared.openConversation = { [weak self] id in
            self?.select(id)
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
        }
        armRoutines()
        phone.start(workspace: self)
        connect()
        refreshProject()
        badge()
        DispatchQueue.main.async { self.focusID += 1 }
    }

    private func stopped(_ reason: String) {
        disconnectAnswers()
        quotas.stop()
        tools.stop()
        ready = false
        modelDirectory = nil
        discovery.stop()
        if historyImport != nil {
            historyImport = nil
            importReport = "连接已中断，已导入的会话会保留。可重新导入剩余会话。"
        }
        for read in pendingDiff.values { read.finish(nil) }
        pendingDiff.removeAll()
        localOps = [:]
        checking = false
        bringingUp = false
        guard !closing else { return }
        tell(reason)
        device = DeviceStatus(message: reason)
        consecutiveFailures += 1
        let backoff = min(25.0, Double(consecutiveFailures) * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff) { [weak self] in
            guard let self, !self.ready, !self.closing else { return }
            self.connect()
        }
    }

    func connect() {
        guard !bringingUp else { return }
        if ready {
            refreshAgents()
            checking = isEnabled("claude")
            lastCheck = Date()
            bridge.post(["op": "reconnect"])
            return
        }
        bringingUp = true
        checking = isEnabled("claude")
        do {
            try bridge.open()
            syncAgents()
        } catch { stopped("本地服务无法启动。\(error.localizedDescription)") }
    }

    func resume() {
        guard booted else { return }
        quotas.tick()
        if Date().timeIntervalSince(lastCheck) > 120 || (isEnabled("claude") && !device.ready)
            || active.contains(where: { $0.phase == "offline" })
        {
            connect()
        }
        refreshProject()
        if let id = library.selected { markRead(id) }
        if Date().timeIntervalSince(discovery.scanned) > 60 { scanHistory() }
        if phone.enabled && !phone.online && !phone.connecting { phone.resume() }
    }

    func close() {
        disconnectAnswers()
        closing = true
        quotas.stop()
        routineTimer?.invalidate()
        phone.stop()
        save()
        bridge.close()
    }

    /// Choose a working account only on an untouched, empty first launch.
    private func preferSignedInClient() {
        guard booted, firstLaunch, !checking, agentChecks.isEmpty else { return }
        firstLaunch = false
        guard library.sessions.isEmpty, library.pending.isEmpty, library.startDraft.isBlank,
              library.defaults == Options(model: "", effort: ""), library.agentPreferences == nil,
              !device.ready, let signedIn = agents.first(where: { $0.available && $0.authState == "official" })
        else { return }
        library.defaults = preset(signedIn.id)
    }

    func receive(_ event: Event) {
        switch event.kind {
        case "answerReceipt", "controlReceipt": finishAnswer(event)
        case "journal":
            if let sid = event.sid, library.deletedSessions?.contains(sid) != true {
                journals[sid] = event.journal
            }
        case "routing": acceptRoute(event)
        case "modelDirectory":
            modelDirectory = event
        case "capabilities":
            if let rows = event.capabilities { installSources(rows) }
        case "ready":
            if let catalog = event.capabilities {
                let before = enabledIDs
                installSources(catalog)
                if before != enabledIDs { syncAgents() }
                quotas.setProviders(enabledIDs)
            }
            restoreConversationTitles()
            tools.request = { [weak self] key, ticket in
                self?.bridge.post(["op":"toolCheck","id":key,"ticket":ticket])
            }
            ready = true
            bringingUp = false
            consecutiveFailures = 0
            // Also cover deletes made between the startup handshake and the end of replay.
            for id in library.deletedSessions ?? [] {
                bridge.post(["op": "deleteSession", "sid": id])
            }
            if booted {
                quotas.start { [weak self] id in
                    self?.bridge.post(["op": "quota", "provider": id])
                }
            }
            for request in library.pending where request.rejection == nil {
                // The engine records a disabled team source as a failed attempt,
                // allowing the other branches to finish and report its absence.
                if request.teamFlow != nil || isEnabled(request.agent) {
                    bridge.post(request)
                } else if let index = library.pending.firstIndex(where: { $0.id == request.id }) {
                    library.pending[index].rejection = disabledMessage(request.agent)
                }
            }
            if library.selected == nil {
                if library.tabOrder == nil { library.selected = listedConversations.first?.id }
                if let id = library.selected { trackTab(id) }
                refreshProject()
            }
            if inspectorVisible, let path = inspectPath, let jid = inspectID { fetchDiff(jid, path) }
            connect()
            scanHistory()
        case "sessionDeleted":
            if let id = event.ticket, library.deletedSessions?.contains(id) == true {
                library.deletedSessions?.remove(id)
                if library.deletedSessions?.isEmpty == true { library.deletedSessions = nil }
            }
        case "importHistory":
            acceptHistory(event)
        case "discovery":
            if let source = event.source, isEnabled(source) { discovery.receive(event) }
        case "toolCheck":
            if let check = event.toolCheck { tools.receive(check, ticket: event.ticket) }
        case "quota":
            if let snapshot = event.quota, isEnabled(snapshot.provider) { quotas.receive(snapshot) }
        case "provider":
            defer { preferSignedInClient() }
            if let agent = event.providerInfo, isEnabled(agent.id) {
                agentChecks.remove(agent.id)
                localAgents[agent.id] = agent
                if !agent.models.isEmpty {
                    var cache = library.agents ?? []
                    cache.removeAll { $0.id == agent.id }
                    cache.append(agent)
                    library.agents = cache.sorted { $0.id < $1.id }
                }
            }
        case "device":
            defer { preferSignedInClient() }
            if let info = event.device, isEnabled("claude") {
                device = info
                if info.auth, let rows = info.models,
                    rows.contains(where: { $0.alias != "default" && !$0.id.isEmpty }),
                    rows != library.cachedModels
                {
                    library.cachedModels = rows
                }
            }
            checking = false
        case "problem":
            if let jid = event.jid {
                localOps[jid] = nil
                if let i = library.pending.firstIndex(where: { $0.jid == jid }) {
                    library.pending[i].rejection = event.message ?? "任务未发出"
                    save()
                    return
                }
            }
            tell(event.message ?? "无法完成操作")
        case "local":
            if let jid = event.jid { localOps[jid] = event.action?.isEmpty == true ? nil : event.action }
        case "diff":
            if let id = event.jid, let path = event.path {
                pendingDiff.removeValue(forKey: id + "/" + path)?.finish(event.text)
            }
            if event.jid == inspectID && event.path == inspectPath { diffText = event.text }
        case "turn":
            if let t = event.turn { update(t) }
        default: break
        }
    }

    private func update(_ t: Turn) {
        let id = t.sid
        guard library.deletedSessions?.contains(id) != true else { return }
        // A steering message keeps its submission ID inside the original turn.
        // Reconcile before "ready" can replay the durable outbox on reconnect.
        let steered = Set(t.blocks.compactMap { $0.kind == "steer" ? $0.id : nil })
        func acknowledged(_ request: Submission) -> Bool {
            request.sid == id && (request.jid == t.jid || steered.contains(request.jid))
        }
        if library.pending.contains(where: acknowledged) {
            library.pending.removeAll(where: acknowledged)
        }
        var rows = turns[id, default: []]
        if !steered.isEmpty { rows.removeAll { $0.phase == "queued" && steered.contains($0.jid) } }
        if t.phase == "queued" && rows.contains(where: { row in
            row.blocks.contains { $0.kind == "steer" && $0.id == t.jid }
        }) { return }
        let old = rows.firstIndex(where: { $0.id == t.id })
        let previous = old.map { rows[$0] }
        if let old {
            rows[old] = t
        } else {
            rows.append(t)
            rows.sort { $0.started < $1.started }
        }
        if previous != t { turns[id] = rows }
        if !library.sessions.contains(where: { $0.id == id }) {
            let pid = register(t.project, makeVisible: false)
            let entry = Conversation(
                id: id, pid: pid, updated: t.started,
                options: Options(
                    mode: t.mode, model: t.model, effort: t.effort, auto: t.auto, provider: t.provider, botID: t.botID,
                    codexAccess: t.codexAccess)
            )
            library.sessions.append(entry)
        }
        if t.agent == "claude" && t.phase == "offline", device.online {
            device = DeviceStatus(message: t.error)
        } else if t.agent == "claude" && !device.ready && t.phase == "run" && !t.liveModel.isEmpty {
            device = DeviceStatus(
                online: true, version: device.version, auth: true, message: "Claude Code 已连接。",
                plan: device.plan, models: device.models)
        }
        guard ready else { return }
        if previous == nil || steered.contains(where: { key in previous?.blocks.contains { $0.id == key } != true }) {
            updateConversationTitle(id, rows: rows)
        }
        if let i = library.sessions.firstIndex(where: { $0.id == id }), t.done && previous?.done != true {
            var providers = Set([t.agent])
            for step in t.blocks where step.kind == "consult" || step.kind == "subagent" {
                if let provider = step.provider, !provider.isEmpty { providers.insert(provider) }
                else if step.kind == "consult" { providers.insert("codex") }
            }
            for provider in providers where isEnabled(provider) { quotas.taskFinished(provider) }
            let current =
                NSApp.isActive && library.selected == id
                && NSApp.windows.contains(where: { $0.isVisible && $0.isMainWindow })
            library.sessions[i].updated = t.ended
            if !current && t.goal?.state != "retrying" {
                library.sessions[i].unread = true
                badge()
                if library.notifications && t.phase != "cancelled" {
                    Alerts.shared.show(
                        t, title: library.sessions[i].title, project: (t.project as NSString).lastPathComponent)
                }
            }
            if current, let goal = t.goal, ["blocked", "passed", "paused", "waiting"].contains(goal.state) {
                tell(goal.title + " · 第 \(goal.round) 轮")
            }
            if id == library.selected && inspectorVisible && inspectID == nil && !t.files.isEmpty { inspect(t) }
            save()
        } else if let previous, previous.done, t.done, t.merge != previous.merge {
            if id == library.selected { tell(t.mergeTitle) }
        }
    }

    func deferSave() {
        guard !disabledSaves else { return }
        saving?.cancel()
        let job = DispatchWorkItem { [weak self] in self?.save() }
        saving = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: job)
    }

    @discardableResult
    func save() -> Bool {
        saving?.cancel()
        saving = nil
        guard !disabledSaves, lease != nil else {
            tell("本地记录目录暂不可写，已保留草稿。")
            return false
        }
        do {
            let bytes = try JSONEncoder().encode(library)
            try bytes.write(to: Identity.libraryURL, options: .atomic)
            return true
        } catch {
            tell("本地记录未保存。\(error.localizedDescription)")
            return false
        }
    }

    func tell(_ message: String) {
        pendingToast?.cancel()
        toast = message
        let job = DispatchWorkItem { [weak self] in self?.toast = nil }
        pendingToast = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: job)
    }

    func badge() {
        NSApp.dockTile.badgeLabel = unread == 0 ? nil : "\(unread)"
    }
    func markRead(_ id: String) {
        if let i = library.sessions.firstIndex(where: { $0.id == id }), library.sessions[i].unread {
            library.sessions[i].unread = false
            badge()
        }
    }

    var catalog: ModelCatalog { ModelCatalog(library.cachedModels) }
    var activeEffort: String { effort(for: options) }
    var effortLabel: String { Options.strength(activeEffort) }
    var current: Conversation? { library.sessions.first { $0.id == library.selected } }
    var currentProject: Project? {
        guard let id = current?.pid else { return nil }
        return project(id)
    }
    var history: [Turn] { turns[library.selected ?? ""] ?? [] }
    var active: [Turn] { turns.values.flatMap { $0 }.filter { !$0.done }.sorted { $0.started < $1.started } }
    var currentRunning: Turn? { history.first { !$0.done && $0.phase != "queued" } ?? history.first { !$0.done } }
    var steeringTarget: String? {
        guard let run = currentRunning, isEnabled(options.agent), !invitesCollaboration,
            run.acceptsSteering(from: options.agent, botID: options.botID, model: requestModel(options))
        else { return nil }
        return run.jid
    }
    var outbox: [Submission] { library.pending.filter { $0.sid == library.selected } }
    var ordered: [Conversation] {
        library.sessions.filter { !$0.archived }.sorted { a, b in
            a.pinned != b.pinned ? a.pinned : a.updated > b.updated
        }
    }
    // Drafts remain available to tabs, new-conversation reuse and the task board.
    private func hasMessages(_ item: Conversation) -> Bool {
        item.imported != nil || turns[item.id]?.isEmpty == false || library.pending.contains { $0.sid == item.id }
    }
    var listedConversations: [Conversation] { ordered.filter(hasMessages) }
    var changes: [Turn] { history.filter { !$0.files.isEmpty }.reversed() }
    var inspected: Turn? {
        guard let id = inspectID else { return changes.first }
        return history.first { $0.jid == id }
    }
    var recentProjects: [Project] { library.projects.filter { !$0.hidden } }
    func project(_ id: String) -> Project? { library.projects.first { $0.id == id } }
    var draft: Draft {
        get { current?.draft ?? library.startDraft }
        set { setDraft(newValue, for: library.selected) }
    }
    var options: Options {
        get { current?.options ?? library.defaults }
        set {
            if let i = library.sessions.firstIndex(where: { $0.id == library.selected }) {
                library.sessions[i].options = newValue
            } else {
                library.defaults = newValue
            }
        }
    }
    func setDraft(_ value: Draft, for id: String?) {
        if let i = library.sessions.firstIndex(where: { $0.id == id }) {
            library.sessions[i].draft = value
        } else if id == nil {
            library.startDraft = value
        }
    }
    func setText(_ text: String, for id: String?) {
        if let i = library.sessions.firstIndex(where: { $0.id == id }) {
            if library.sessions[i].draft.text != text { library.sessions[i].draft.text = text }
        } else if id == nil && library.startDraft.text != text {
            library.startDraft.text = text
        }
    }
    func adoptDefaults(_ old: Options, _ new: Options) {
        guard let i = library.sessions.firstIndex(where: { $0.id == library.selected }),
            !routines.contains(where: { $0.sid == library.sessions[i].id }),
            history.isEmpty, outbox.isEmpty, library.sessions[i].options == old
        else { return }
        library.sessions[i].options = new
    }

    func retry(_ request: Submission, asTurn: Bool = false) {
        guard isEnabled(request.agent) else { tell(disabledMessage(request.agent)); return }
        guard let i = library.pending.firstIndex(where: { $0.id == request.id }) else { return }
        library.pending[i].rejection = nil
        if asTurn { library.pending[i].steerTo = nil }
        guard save() else {
            library.pending[i] = request
            return
        }
        if ready { bridge.post(library.pending[i]) } else { connect() }
    }

    func editRejected(_ request: Submission) {
        guard request.rejection != nil,
            let i = library.sessions.firstIndex(where: { $0.id == request.sid }),
            library.pending.contains(where: { $0.id == request.id })
        else { return }
        if library.sessions[i].draft.isBlank {
            select(request.sid)
        } else {
            newConversation(library.sessions[i].pid, force: true)
        }
        let members = request.members?.map {
            DraftMember(id: $0.memberID ?? Identity.new(),
                options: Options(mode: request.mode, model: $0.model, effort: $0.effort, auto: false,
                                 provider: $0.provider, codexAccess: $0.codexAccess), assignment: $0.assignment,
                dependencies: $0.dependencies, writeScopes: $0.writeScopes, followUpJID: $0.followUpJID)
        }
        draft = Draft(text: promptWithAssignment(request.prompt, request.assignment), attachments: request.attachments,
                      members: members, solo: request.solo, goalCommand: request.goalCommand, sessionRefs: request.sessionRefs)
        options = Options(
            mode: request.mode, model: request.model, effort: request.effort, auto: request.auto,
            provider: request.provider, botID: request.botID,
            codexAccess: request.codexAccess ?? library.sessions[i].options.codexAccess)
        library.pending.removeAll { $0.id == request.id }
        focusID += 1
        save()
    }

    func fill(_ text: String, mode: Mode? = nil) {
        draft.text = draft.text.isEmpty ? text : draft.text + "\n" + text
        if let mode { options.mode = mode }
        focusID += 1
    }

    @discardableResult
    func register(_ path: String, makeVisible: Bool = true) -> String {
        if let i = library.projects.firstIndex(where: { $0.path == path }) {
            if makeVisible {
                library.projects[i].hidden = false
                library.projects[i].folded = false
            }
            return library.projects[i].id
        }
        let item = Project(path: path)
        library.projects.insert(item, at: 0)
        return item.id
    }

    func chooseProject(submit: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = "打开项目"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = !submit
        panel.prompt = "打开项目"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { openProject(url) }
        if submit && currentProject != nil { send() }
    }

    func openProject(_ input: URL) {
        let url = input.resolvingSymlinksInPath().standardizedFileURL
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            tell("请选择项目文件夹。")
            return
        }
        let retained = library.selected == nil ? library.startDraft : Draft()
        let pid = register(url.path)
        if !retained.isBlank {
            newConversation(pid, force: true)
            draft = retained
            library.startDraft = Draft()
        } else if let existing = ordered.filter({ $0.pid == pid }).max(by: { $0.updated < $1.updated }) {
            select(existing.id)
        } else {
            newConversation(pid)
        }
    }

    func refreshProject() {
        if previewProject != current?.pid {
            previewProject = current?.pid
            previewURL = nil
            webOpen = false
        }
        branch = ""
        selectedProjectMissing = false
        guard let folder = currentProject?.url else { return }
        selectedProjectMissing = !FileManager.default.fileExists(atPath: folder.path)
        var folderOrParent = folder
        while folderOrParent.path != "/" {
            var path = folderOrParent.appendingPathComponent(".git")
            var dir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path.path, isDirectory: &dir) {
                if !dir.boolValue, let text = try? String(contentsOf: path, encoding: .utf8),
                    text.hasPrefix("gitdir: ")
                {
                    path = URL(fileURLWithPath: String(text.dropFirst(8)).trimmed, relativeTo: folderOrParent)
                }
                if let head = try? String(contentsOf: path.appendingPathComponent("HEAD"), encoding: .utf8) {
                    branch =
                        head.hasPrefix("ref: refs/heads/")
                        ? String(head.dropFirst(16)).trimmed : String(head.prefix(8))
                }
                break
            }
            folderOrParent.deleteLastPathComponent()
        }
    }

    func newConversation(_ projectID: String? = nil, force: Bool = false) {
        guard let pid = projectID ?? current?.pid ?? recentProjects.first?.id else {
            chooseProject()
            return
        }
        if !force,
            let old = ordered.first(where: { item in
                item.pid == pid && item.imported == nil && !item.pinned && item.options == library.defaults && item.label.isEmpty
                    && item.draft.isBlank && (turns[item.id]?.isEmpty ?? true)
                    && !library.pending.contains(where: { $0.sid == item.id })
                    && !routines.contains(where: { $0.sid == item.id })
            })
        {
            select(old.id)
            return
        }
        let thread = Conversation(pid: pid, options: library.defaults)
        library.sessions.append(thread)
        select(thread.id)
    }

    func select(_ id: String) {
        revealTurnID = nil
        guard let i = library.sessions.firstIndex(where: { $0.id == id }) else { return }
        if library.selected != id {
            inspectID = nil
            inspectPath = nil
            diffText = nil
            inspectorVisible = false
        }
        library.selected = id
        trackTab(id)
        library.sessions[i].archived = false
        let pid = library.sessions[i].pid
        if let p = library.projects.firstIndex(where: { $0.id == pid }) {
            library.projects[p].folded = false
            library.projects[p].hidden = false
        }
        markRead(id)
        query = ""
        archivedOpen = false
        tasksOpen = false
        refreshProject()
        focusID += 1
    }
    func rename(_ id: String, _ value: String) {
        if let i = library.sessions.firstIndex(where: { $0.id == id }), !value.trimmed.isEmpty {
            library.sessions[i].label = value.trimmed
            library.sessions[i].titleSource = .manual
            save()
        }
        renameID = nil
    }
    func togglePin(_ id: String) {
        if let i = library.sessions.firstIndex(where: { $0.id == id }) { library.sessions[i].pinned.toggle() }
    }
    func archive(_ id: String) {
        if let i = library.sessions.firstIndex(where: { $0.id == id }) {
            library.sessions[i].archived = true
            library.tabOrder?.removeAll { $0 == id }
            if library.selected == id { leaveSelection() }
            badge()
        }
    }
    func deleteConversation(_ id: String) {
        guard let item = library.sessions.first(where: { $0.id == id }) else { return }
        let before = library
        let jobs = Set((turns[id] ?? []).map(\.id))
        library.sessions.removeAll { $0.id == id }
        library.tabOrder?.removeAll { $0 == id }
        library.closedTabs?.removeAll { $0 == id }
        library.pending.removeAll { $0.sid == id }
        for job in jobs { library.savedReviews?.removeAll(for: job) }
        // Keep the schedule editable so it can be assigned to another conversation.
        for i in routines.indices where routines[i].sid == id { library.schedules?[i].enabled = false }
        library.deletedSessions = (library.deletedSessions ?? []).union([id])
        if before.selected == id {
            let rows = listedConversations
            library.selected = openTabs.last?.id ?? rows.first(where: { $0.pid == item.pid })?.id ?? rows.first?.id
        }
        // The selection, outbox and deletion must survive a restart together.
        guard save() else {
            library = before
            tell("未能保存，已保留这条对话。")
            return
        }
        turns[id] = nil
        for job in jobs { localOps[job] = nil }
        if renameID == id { renameID = nil }
        if before.selected == id {
            inspectID = nil
            inspectPath = nil
            diffText = nil
            inspectorVisible = false
            revealTurnID = nil
            if let next = library.selected { select(next) } else { refreshProject() }
        }
        badge()
        armRoutines()
        if ready { bridge.post(["op": "deleteSession", "sid": id]) }
    }
    func leaveSelection() {
        if let next = listedConversations.first {
            select(next.id)
        } else {
            library.selected = nil
            inspectorVisible = false
            refreshProject()
        }
    }
    func hideProject(_ pid: String) {
        if let p = library.projects.firstIndex(where: { $0.id == pid }) { library.projects[p].hidden = true }
        for i in library.sessions.indices where library.sessions[i].pid == pid { library.sessions[i].archived = true }
        if current?.pid == pid { leaveSelection() }
        badge()
    }
    func toggleFold(_ pid: String) {
        if let i = library.projects.firstIndex(where: { $0.id == pid }) { library.projects[i].folded.toggle() }
    }
    func moveSelection(_ step: Int) {
        let groups = Dictionary(grouping: listedConversations, by: \.pid)
        let rows = recentProjects.flatMap { groups[$0.id] ?? [] }
        guard !rows.isEmpty else { return }
        let idx = rows.firstIndex(where: { $0.id == library.selected }) ?? (step > 0 ? -1 : 0)
        select(rows[(idx + step + rows.count) % rows.count].id)
    }
    func search() {
        searchRequested = true
        sidebarVisible = true
        searchID += 1
    }
    func matches(_ text: String) -> [Conversation] {
        let term = text.trimmed
        return library.sessions.filter { s in
            guard hasMessages(s) else { return false }
            return s.title.localizedCaseInsensitiveContains(term)
                || s.importedLabel?.localizedCaseInsensitiveContains(term) == true
                || (project(s.pid)?.name.localizedCaseInsensitiveContains(term) ?? false)
                || (turns[s.id] ?? []).contains {
                    $0.prompt.localizedCaseInsensitiveContains(term)
                        || $0.blocks.contains { $0.kind == "steer" && $0.body.localizedCaseInsensitiveContains(term) }
                        || $0.answer.localizedCaseInsensitiveContains(term)
                }
        }.sorted { $0.updated > $1.updated }
    }

    func send(steerTo target: String? = nil) {
        guard draft.hasContent, processing == 0 else { return }
        guard isEnabled(options.agent) else { tell(disabledMessage(options.agent)); return }
        // AppKit may still have the previous Return action while the editor updates.
        let steerTo = target != nil && target == currentRunning?.jid && invitesCollaboration ? nil : target
        if let steerTo, steerTo != steeringTarget {
            tell("原任务已无法接收引导，消息已留在输入框。")
            return
        }
        if let id = options.botID, !bots.contains(where: { $0.id == id && $0.options.agent == options.agent }) {
            tell("Bot 配置已变更，请重新选择。")
            return
        }
        if currentProject == nil { openScratch(transfer: true) }
        guard let project = currentProject, let id = library.selected else { return }
        guard let idx = library.sessions.firstIndex(where: { $0.id == id }) else { return }
        var cmd = submission(sid: id, project: project, content: draft, options: options)
        do {
            try validate(draft, for: options, project: project)
            try configureCollaboration(&cmd)
        } catch { tell(error.localizedDescription); return }
        if draft.solo == true && draftMembers.isEmpty { cmd.solo = true }
        if !draftMembers.isEmpty, let source = draft.proposalJID {
            if let prior = history.first(where: { $0.jid == source }), prior.teamProposal?.isOpen != true {
                if let target = prior.teamProposal?.startedJID {
                    revealTurnID = target
                    tell("这份分工已开始，未重复派发。调整内容仍在输入框里。")
                } else {
                    tell("这份分工已处理，调整内容仍在输入框里。可先恢复原建议再发送。")
                }
                return
            }
            cmd.proposalSource = source
        }
        if library.autoTeam == true, draftMembers.isEmpty, draft.solo != true, steerTo == nil { cmd.autoTeam = true }
        cmd.steerTo = steerTo
        let before = library.sessions[idx]
        library.sessions[idx].suggestTitle(cmd.prompt, attachments: cmd.attachments)
        library.sessions[idx].updated = Date.now.timeIntervalSince1970
        library.pending.append(cmd)
        library.sessions[idx].draft = Draft()
        guard save() else {
            library.sessions[idx] = before
            library.pending.removeAll { $0.id == cmd.id }
            return
        }
        focusID += 1
        scrollID += 1
        routeHint = nil
        routeAsked = nil
        if ready { bridge.post(cmd) } else { connect() }
        if library.notifications && !askedForAlert {
            askedForAlert = true
            Alerts.shared.request()
        }
    }

    private func promptWithAssignment(_ prompt: String, _ assignment: String?) -> String {
        guard let assignment, !assignment.trimmed.isEmpty else { return prompt }
        return ["你本次负责的部分\n" + assignment, prompt].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func retryGemini(_ t: Turn) {
        guard t.agent == "agy", t.phase == "error", t.blocks.isEmpty, t.native.isEmpty,
            let session = library.sessions.first(where: { $0.id == t.sid })
        else { return }
        let previous = Options(mode: t.mode, model: t.model, effort: t.effort, auto: t.auto, provider: "agy", botID: t.botID)
        do {
            try dispatch(
                content: Draft(text: t.prompt, attachments: t.attachments), pid: session.pid, sid: t.sid,
                recipients: [Recipient(options: previous, assignment: t.assignment ?? "")])
            scrollID += 1
        } catch { tell(error.localizedDescription) }
    }

    func reuse(_ t: Turn, newThread: Bool = false, steering: Step? = nil) {
        if newThread, let pid = library.sessions.first(where: { $0.id == t.sid })?.pid {
            newConversation(pid, force: true)
        }
        var copy = draft
        copy.members = nil
        if steering == nil, let refs = t.sessionRefs {
            copy.sessionRefs = ((copy.sessionRefs ?? []) + refs).uniqueSources
        }
        let message = steering?.body ?? promptWithAssignment(t.prompt, t.assignment)
        if !message.isEmpty {
            if copy.text.trimmed.isEmpty { copy.text = message } else { copy.text += "\n" + message }
        }
        let attachments = steering.map { $0.attachments ?? [] } ?? t.attachments
        for a in attachments where !copy.attachments.contains(a) { copy.attachments.append(a) }
        draft = copy
        focusID += 1
    }

    func control(_ request: WorkControl) async throws {
        guard ready else { throw DispatchFailure("本地服务正在连接，请稍后重试。") }
        try await withCheckedThrowingContinuation { continuation in
            pendingAnswers[request.ticket] = continuation
            bridge.post(request)
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                self?.pendingAnswers.removeValue(forKey: request.ticket)?.resume(
                    throwing: DispatchFailure("尚未收到处理回执，请刷新后查看。"))
            }
        }
    }

    func respondToCodex(jid: String, requestID: String, choice: String) {
        guard let turn = currentRunning, turn.jid == jid,
            turn.approvalReply(requestID: requestID, choice: choice) != nil
        else { return }
        guard ready else {
            connect()
            tell("正在恢复本地服务，请稍后重试。")
            return
        }
        Task {
            do {
                try await sendAnswer(
                    for: turn, id: requestID, choice: choice, answer: nil, dismiss: false, requestID: Identity.new())
            } catch { tell(error.localizedDescription) }
        }
    }

    func command(_ op: String, _ t: Turn, steerTo target: String? = nil) {
        if !ready {
            connect()
            tell("正在恢复本地服务，请稍后重试。")
            return
        }
        if op == "promote" {
            guard isEnabled(t.agent), let target, let item = history.first(where: { $0.jid == t.jid }),
                let request = item.promotion(to: currentRunning), request["steerTo"] == target
            else { return }
            bridge.post(request)
            return
        }
        if ["apply", "undo"].contains(op) { localOps[t.id] = op }
        bridge.post(["op": op, "jid": t.id])
    }
    private var previewProject: String?
    func openWeb(_ url: URL? = nil) {
        inspectorVisible = false
        previewProject = current?.pid
        if let url { previewURL = url }
        webOpen = true
    }
    func closeDetail() {
        inspectorVisible = false
        webOpen = false
    }
    func toggleWeb() {
        if webOpen { webOpen = false } else { openWeb() }
    }
    func toggleInspector() {
        if inspectorVisible {
            inspectorVisible = false
        } else if let item = inspected {
            inspect(item, path: inspectPath)
        } else {
            inspectorVisible = true
        }
    }
    func inspect(_ t: Turn, path: String? = nil) {
        inspectorVisible = true
        inspectID = t.id
        if let target = path ?? t.files.first?.path { fetchDiff(t.id, target) }
    }
    func fetchDiff(_ id: String, _ path: String) {
        inspectID = id
        inspectPath = path
        diffText = nil
        bridge.post(["op": "diff", "jid": id, "path": path])
    }

    func addFiles() {
        let panel = NSOpenPanel()
        panel.title = "添加图片或文件"
        panel.prompt = "添加"
        panel.directoryURL = currentProject?.url
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        if panel.runModal() == .OK { attach(panel.urls) }
    }

    func attach(_ urls: [URL]) {
        for u in urls {
            let url = u.resolvingSymlinksInPath()
            if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image), type != .svg {
                importAttachment(source: .file(url), image: true)
            } else if let project = currentProject, url.path.hasPrefix(project.path + "/") {
                draft.attachments.append(Attachment(kind: "reference", name: url.lastPathComponent, path: url.path))
            } else if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                openProject(url)
            } else {
                importAttachment(source: .file(url), image: false)
            }
        }
    }

    enum Source {
        case file(URL)
        case paste(Data)
    }
    func pasteImages(_ data: [Data]) { for item in data { importAttachment(source: .paste(item), image: true) } }
    private func importAttachment(source: Source, image: Bool) {
        // Reserve an ordered slot in the draft. It follows the draft into a newly chosen project.
        let slot = Attachment(kind: "importing", name: "正在添加", path: "")
        draft.attachments.append(slot)
        focusID += 1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result<Attachment, Error> {
                let name: String
                let bytes: Data
                switch source {
                case .file(let url):
                    name = url.lastPathComponent
                    bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                case .paste(let data):
                    name = "截图"
                    bytes = data
                }
                let file: Data
                let ext: String
                if image {
                    (file, ext) = try ImagePayload.prepare(bytes)
                } else {
                    guard String(data: bytes, encoding: .utf8) != nil, !bytes.contains(0) else {
                        throw CocoaError(.fileReadInapplicableStringEncoding)
                    }
                    file = bytes
                    ext = "txt"
                }
                let dest = Identity.media.appendingPathComponent(Identity.new() + "." + ext)
                try file.write(to: dest, options: .atomic)
                return Attachment(id: slot.id, kind: image ? "image" : "file", name: name, path: dest.path)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.finishImport(slot.id, result: result)
            }
        }
    }

    private func finishImport(_ id: String, result: Result<Attachment, Error>) {
        let session = library.sessions.first { $0.draft.attachments.contains(where: { $0.id == id }) }
        var target = session?.draft ?? library.startDraft
        guard let index = target.attachments.firstIndex(where: { $0.id == id }) else {
            if let item = try? result.get() { try? FileManager.default.removeItem(at: item.url) }
            return
        }
        switch result {
        case .success(let item): target.attachments[index] = item
        case .failure(let err):
            target.attachments.remove(at: index)
            tell("无法添加这个附件。\(err.localizedDescription)")
        }
        setDraft(target, for: session?.id)
    }

    func removeAttachment(_ id: String) { draft.attachments.removeAll { $0.id == id } }
    func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        tell("已复制")
    }
}

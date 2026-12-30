import SwiftUI

struct InboxView: View {
    @ObservedObject var computers: ComputerDirectory
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var shortcuts = HomeShortcutRouter.shared
    @State private var previousVisit: InboxDigest.Snapshot?
    @State private var sheet: Page?
    @State private var reconnecting = false
    @AppStorage("liny.projectOrder") private var order: ProjectOrder = .recent

    private enum Page: Identifiable, Hashable {
        case compose(String?)
        case drafts
        case link
        case computers
        case deliveries
        var id: Self { self }

        var shortcut: HomeShortcut? {
            switch self {
            case .compose: .compose
            case .drafts: .drafts
            default: nil
            }
        }
    }

    var body: some View {
        NavigationStack(path: $store.path) {
            Group {
                if let catalog = store.catalog {
                    ProjectList(catalog: catalog, order: order, previousVisit: previousVisit) { sheet = .compose($0) }
                } else if store.issue.isEmpty {
                    ProgressView("正在同步电脑上的项目…")
                } else {
                    ContentUnavailableView {
                        Label("暂时无法连接电脑", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(store.issue)
                    } actions: {
                        VStack(spacing: 12) {
                            if reconnecting {
                                ProgressView("正在重新连接…")
                            } else {
                                Button("重新连接") {
                                    reconnecting = true
                                    Task {
                                        defer { reconnecting = false }
                                        await store.refresh()
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("inbox.retry")
                            }
                            Button("检查连接设置") { sheet = .link }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if store.addressSync != .current && store.hasLocalDrafts {
                    Button("继续写草稿") { sheet = .drafts }
                        .buttonStyle(.bordered).padding(.bottom)
                        .accessibilityIdentifier("inbox.offlineDrafts")
                }
            }
            .navigationTitle("项目")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Button { sheet = .computers } label: {
                        VStack(spacing: 0) {
                            Label("全部电脑", systemImage: "chevron.down")
                                .font(.subheadline.weight(.semibold))
                            Text(computers.name(computers.current))
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.accessibilityIdentifier("inbox.computers")
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        sheet = .link
                    } label: {
                        Image(systemName: store.issue.isEmpty ? "laptopcomputer" : "exclamationmark.icloud")
                    }
                    .accessibilityLabel("电脑连接").accessibilityIdentifier("inbox.connection")
                }
                if !store.recentReceipts.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { sheet = .deliveries } label: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .accessibilityLabel("发送记录").accessibilityIdentifier("inbox.deliveries")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("项目排序", selection: $order) {
                            ForEach(ProjectOrder.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("项目排序")
                    .accessibilityValue(order.rawValue)
                    .accessibilityIdentifier("inbox.sort")
                    .disabled(store.catalog == nil)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        sheet = .compose(nil)
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("新任务").accessibilityIdentifier("inbox.compose")
                    .disabled(store.catalog == nil)
                }
            }
            .navigationDestination(for: PhoneRoute.self) { route in
                switch route {
                case .project(let id):
                    ProjectSessionsView(projectID: id) { sheet = .compose(id) }
                case .questions(let projectID):
                    QuestionInbox(projectID: projectID)
                case .question(let key):
                    QuestionInbox(projectID: nil, initialQuestion: key)
                case .session(let sid):
                    ConversationView(sid: sid)
                        .toolbar {
                            let peers = store.peers(sid)
                            if peers.count > 1 {
                                ToolbarItem(placement: .topBarTrailing) {
                                    PeerMenu(sid: sid, peers: peers)
                                }
                            }
                        }
                }
            }
        }
        .modifier(QuestionReviewScope())
        .onChange(of: scenePhase, initial: true) { old, phase in
            // Keep the comparison fixed while browsing and across ordinary polls.
            if old == phase || phase == .background { previousVisit = store.savedInboxVisit }
        }
        .onChange(of: store.lastUpdate) { _, time in
            // First pairing starts with the items already present. Later changes
            // can still be marked during this same foreground visit.
            guard previousVisit == nil, time != nil, let catalog = store.catalog else { return }
            previousVisit = store.savedInboxVisit ?? InboxDigest(catalog: catalog, questions: store.questions).snapshot
        }
        .safeAreaInset(edge: .top, spacing: 0) { DraftStorageNotice() }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let alert = store.goalAlerts.first {
                GoalBanner(alert: alert, remaining: store.goalAlerts.count - 1)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            DeliveryBar()
        }
        .onChange(of: scenePhase == .active ? shortcuts.pending : nil, initial: true) { _, item in
            if item != nil { openShortcut() }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if sheet == nil && shortcuts.pending != nil && scenePhase == .active {
                HomeShortcutNotice(shortcuts: shortcuts, resume: { openShortcut() })
            }
        }
        .sheet(item: $sheet, onDismiss: { openShortcut(afterDismissal: true) }) { page in
            NavigationStack {
                switch page {
                case .compose(let projectID): NewTaskView(projectID: projectID)
                case .link: ConnectionView()
                case .computers: ComputerInbox(directory: computers) { sheet = nil }
                case .deliveries: DeliveryHistory()
                case .drafts:
                    OfflineDraftList { target in
                        switch target {
                        case .task(let pid): sheet = .compose(pid)
                        case .reply(let sid):
                            store.openSession(sid)
                            sheet = nil
                        default: break
                        }
                    }
                }
            }
            .id(page)
            .safeAreaInset(edge: .top, spacing: 0) {
                HomeShortcutNotice(shortcuts: shortcuts, visible: page.shortcut)
            }
            .onAppear {
                if page.shortcut != nil { store.enterComposer() }
            }
            .onDisappear {
                if page.shortcut != nil { store.leaveComposer() }
            }
        }
    }

    private func openShortcut(afterDismissal: Bool = false) {
        let covered = sheet != nil || (!afterDismissal && shortcuts.hasPresentation)
        guard let target = shortcuts.take(
            active: scenePhase == .active, paired: store.paired, hasSheet: covered, visible: sheet?.shortcut)
        else { return }
        switch target {
        case .questions:
            let path = HomeShortcut.questionPath(from: store.path)
            if path != store.path { store.path = path }
        case .compose:
            sheet = .compose(nil)
        case .drafts:
            sheet = .drafts
        }
    }
}

private struct PeerMenu: View {
    let sid: String
    let peers: [Session]
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        // /state may still show the open conversation as unread until the next poll.
        let unread = peers.filter { $0.id != sid && $0.unread }
        let labels = store.catalog?.peerLabels(peers) ?? [:]
        Menu {
            if unread.isEmpty {
                rows(peers, labels: labels)
            } else {
                Section("未读 \(unread.count)") { rows(unread, labels: labels) }
                Section("其他对话") {
                    rows(peers.filter { $0.id == sid || !$0.unread }, labels: labels)
                }
            }
        } label: {
            Image(systemName: unread.isEmpty ? "person.2" : "person.2.fill")
        }
        .accessibilityLabel("同组对话")
        .accessibilityValue(unread.isEmpty ? "" : "\(unread.count) 个未读")
        .accessibilityIdentifier("thread.peers")
    }

    private func rows(_ items: [Session], labels: [String: String]) -> some View {
        ForEach(items) { item in
            Button {
                guard store.currentSessionID == sid, sid != item.id else { return }
                store.switchPeer(to: item.id)
            } label: {
                let team = store.currentTeam
                let member = team?.members.first { $0.sid == item.id }
                let name = member.flatMap { team?.label(for: $0) } ?? labels[item.id] ?? item.provider
                let status = member?.status ?? store.catalog.map { item.statusLabel(in: $0) } ?? item.status
                Label(
                    status.isEmpty ? name : name + " · " + status,
                    systemImage: sid == item.id ? "checkmark" : item.unread ? "bubble.left.fill" : "bubble.left")
            }
        }
    }
}

private struct ConnectionView: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @State private var disconnecting = false
    @State private var failure = ""
    @State private var editingAddress = false
    @State private var newAddress = ""
    @State private var addressIssue = ""
    @State private var addressTask: Task<Void, Never>?
    @State private var scanner = false

    private var connectionStatus: String {
        if store.pairing { return "正在验证新地址" }
        switch store.addressSync {
        case .waiting: return "地址已保存，等待同步"
        case .current: return "已连接"
        case .interrupted: return "同步中断，正在重连"
        }
    }

    private func updateAddress(_ raw: String) {
        guard !store.pairing else { return }
        addressIssue = ""
        addressTask?.cancel()
        addressTask = Task {
            let result = await store.updateAddress(raw, reportIssue: false)
            guard !Task.isCancelled else { return }
            switch result {
            case .saved:
                newAddress = ""
                editingAddress = false
                await store.refresh()
            case .failed(let message):
                addressIssue = "未更改地址，仍使用原配对。" + message
            case .cancelled: break
            }
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("电脑", value: connectionStatus)
                    .accessibilityIdentifier("connection.status")
                if let address = store.address {
                    LabeledContent("已保存地址", value: address).font(.subheadline)
                    if editingAddress {
                        SecureField("粘贴新地址或配对链接", text: $newAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .accessibilityIdentifier("connection.address")
                            .onChange(of: newAddress) { _, _ in
                                if store.pairing { addressTask?.cancel() }
                                addressIssue = ""
                            }
                        if !addressIssue.isEmpty {
                            Text(addressIssue).font(.footnote).foregroundStyle(.red)
                                .accessibilityIdentifier("connection.addressIssue")
                        }
                        Button("更新地址，保留配对") { updateAddress(newAddress) }
                            .disabled(newAddress.isEmpty || store.pairing)
                            .accessibilityIdentifier("connection.saveAddress")
                        Button("扫码更新地址") { scanner = true }.disabled(store.pairing)
                        Button("取消") {
                            addressTask?.cancel()
                            addressIssue = ""
                            newAddress = ""
                            editingAddress = false
                        }
                    } else {
                        Button("更改连接地址") { newAddress = ""; editingAddress = true }
                            .accessibilityIdentifier("connection.changeAddress")
                    }
                }
                if let time = store.lastUpdate { LabeledContent("上次同步") { Text(time, style: .time) } }
                if !store.issue.isEmpty { Text(store.issue).font(.footnote).foregroundStyle(.secondary) }
                Button("立即同步") { Task { await store.refresh() } }
            } footer: {
                if let catalog = store.catalog, !catalog.supportsOrchestration {
                    Text("当前电脑支持基础接续。你可以发起新任务、继续对话和查看文件变更。")
                } else if let catalog = store.catalog, !catalog.supportsLiny2 {
                    Text("当前电脑未提供持续目标、引用或成员消息功能。")
                } else {
                    Text("使用手机时，请保持电脑唤醒、联网并运行 Liny。")
                }
            }
            if let providers = store.catalog?.providers {
                Section(store.addressSync == .current ? "智能体" : "智能体（上次同步）") {
                    ForEach(providers) { agent in
                        LabeledContent {
                            Text(agent.available ? (agent.message == "发送时连接" ? agent.message : "已连接")
                                 : agent.message.isEmpty ? "未连接" : agent.message)
                                .font(.subheadline).multilineTextAlignment(.trailing)
                        } label: {
                            HStack {
                                AgentIcon(provider: agent.id)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(agent.title)
                                    if !agent.capabilities.isEmpty {
                                        Text(agent.capabilities).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Section {
                Button("解除配对", role: .destructive) {
                    disconnecting = true
                    Task {
                        defer { disconnecting = false }
                        do { try await store.disconnect() } catch { failure = error.localizedDescription }
                    }
                }
                .accessibilityIdentifier("connection.revoke")
                .disabled(disconnecting || store.sending || store.pairing)
                if disconnecting { ProgressView("正在解除配对…") }
                if !failure.isEmpty {
                    Text(failure).font(.footnote)
                    Button("仅移除本机配对记录", role: .destructive) {
                        do { try store.forget() } catch { failure = error.localizedDescription }
                    }
                    Text("电脑离线时，可稍后在「手机控制」中移除这台 iPhone。").font(.footnote)
                }
            }
        }
        .sheet(isPresented: $scanner) {
            QRScanner { value in
                scanner = false
                updateAddress(value)
            }
        }
        .navigationTitle("电脑连接").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
    }
}

// The only list combining identities. Underlying sessions and actions continue
// to belong to one PhoneStore. Group by state after combining, not before.
struct ComputerTask: Identifiable {
    struct ID: Hashable {
        let host, pid, sid: String
    }

    enum Lane: String, CaseIterable {
        case attention = "待处理", running = "运行中", finished = "完成"
    }

    let host: ComputerDirectory.Host
    let project: String
    let session: Session
    let lane: Lane
    let status: String
    var id: ID { ID(host: host.id, pid: session.pid, sid: session.id) }

    @MainActor static func rows(_ host: ComputerDirectory.Host) -> [ComputerTask] {
        guard host.store.paired, let catalog = host.store.catalog else { return [] }
        let projects = Dictionary(catalog.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { p, _ in p })
        return catalog.sessions.compactMap { session in
            let items = host.store.reminders(for: session.id)
            let reason = items.first { !host.store.ignoredReminders.contains(.init(entry: $0)) }?.reason
            // A hidden review or failure is not a completed task.
            if reason == nil && !session.running && !items.isEmpty { return nil }
            return Self(host: host, project: projects[session.pid] ?? "自由对话", session: session,
                        lane: reason != nil ? .attention : session.running ? .running : .finished,
                        status: reason ?? session.status)
        }
    }
}

private struct ComputerInbox: View {
    @ObservedObject var directory: ComputerDirectory
    let close: () -> Void
    @State private var filter: String?
    @State private var pending: ComputerDirectory.Host?
    @State private var editing: ComputerDirectory.Host?
    @State private var alias = ""
    @State private var tasks: [String: [ComputerTask]] = [:]

    private func choose(_ host: ComputerDirectory.Host, _ session: Session? = nil) {
        close()
        directory.select(host, session: session)
    }

    var body: some View {
        let available = directory.hosts.filter { $0.store.paired }
        let rows = available.filter { filter == nil || $0.id == filter }.flatMap { tasks[$0.id] ?? [] }
            .sorted { $0.session.updated > $1.session.updated }
        List {
            Section {
                ForEach(available) { host in
                    ComputerLine(store: host.store, name: directory.name(host), current: host.id == directory.current.id) {
                        choose(host)
                    } rename: {
                        editing = host
                        alias = directory.name(host)
                    }
                }
                Button {
                    pending = directory.slotForPairing()
                } label: {
                    Label("添加电脑", systemImage: "plus.circle")
                }.accessibilityIdentifier("computers.add")
            } footer: {
                Text("选择电脑可打开项目列表。离线电脑保留上次同步的任务，配对和草稿各自独立。")
            }
            Picker("任务范围", selection: $filter) {
                Text("全部电脑").tag(String?.none)
                ForEach(available) { host in Text(directory.name(host)).tag(Optional(host.id)) }
            }.accessibilityIdentifier("computers.filter")
            ForEach(ComputerTask.Lane.allCases, id: \.self) { lane in
                let section = rows.filter { $0.lane == lane }
                if !section.isEmpty {
                    Section("\(lane.rawValue) · \(section.count)") {
                        ForEach(section) { item in
                            Button { choose(item.host, item.session) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(directory.name(item.host) + " · " + item.project)
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text((item.session.unread ? "● " : "") + item.session.displayTitle)
                                        .font(.body.weight(.medium)).lineLimit(2)
                                    Text(item.status).font(.caption).foregroundStyle(.secondary)
                                }
                            }.foregroundStyle(.primary)
                            .modifier(ReminderActions(store: item.host.store, sid: item.session.id))
                        }
                    }
                }
            }
            if rows.isEmpty { Text("暂无已同步的任务").foregroundStyle(.secondary) }
        }
        .background {
            // Poll independently even if the computer row scrolls off-screen.
            ForEach(available) { host in
                ComputerPoll(store: host.store, selected: host.id == directory.current.id) {
                    tasks[host.id] = ComputerTask.rows(host)
                    if !host.store.paired, filter == host.id { filter = nil }
                }
            }
        }
        .navigationTitle("全部电脑")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("完成", action: close) }
        }
        .alert("电脑名称", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("名称", text: $alias)
            Button("保存") { if let editing { directory.rename(editing, alias) } }
            Button("取消", role: .cancel) {}
        }
        .sheet(item: $pending) { host in
            AddComputer(store: host.store) {
                pending = nil
                choose(host)
            }
        }
    }
}

private struct ComputerLine: View {
    @ObservedObject var store: PhoneStore
    let name: String
    let current: Bool
    let open: () -> Void
    let rename: () -> Void
    var body: some View {
        HStack {
            Button(action: open) {
                VStack(alignment: .leading) {
                    Label(name, systemImage: current ? "checkmark.circle.fill" : "laptopcomputer")
                    Text(store.addressSync == .current ? "已连接 · 未读 \(store.projectIndex.counts.unread)" :
                            store.addressSync == .waiting ? "同步中" : "暂时离线")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("改名", action: rename).font(.subheadline)
        }.buttonStyle(.borderless)
    }
}

private struct ComputerPoll: View {
    @ObservedObject var store: PhoneStore
    let selected: Bool
    let update: () -> Void
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Color.clear
            .onChange(of: store.lastUpdate, initial: true) { _, _ in update() }
            .onChange(of: store.paired) { _, _ in update() }
            .onChange(of: store.ignoredReminders) { _, _ in update() }
            .task(id: phase) {
                if !selected && phase == .active { await store.poll() }
            }
    }
}

private struct AddComputer: View {
    @ObservedObject var store: PhoneStore
    let finish: () -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            PairingView().environmentObject(store)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(store.pairing) }
                }
        }
        .interactiveDismissDisabled(store.pairing)
        .onChange(of: store.paired) { _, paired in if paired { finish() } }
    }
}

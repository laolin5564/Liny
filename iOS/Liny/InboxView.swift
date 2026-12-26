import SwiftUI

struct InboxView: View {
    @EnvironmentObject private var store: PhoneStore
    @State private var sheet: Page?
    @State private var failedRetry: (message: String, prompt: String)?
    @AppStorage("liny.projectOrder") private var order: ProjectOrder = .recent

    private enum Page: Identifiable, Hashable {
        case compose(String?)
        case link
        var id: Self { self }
    }

    var body: some View {
        NavigationStack(path: $store.path) {
            Group {
                if let catalog = store.catalog {
                    ProjectList(catalog: catalog, order: order) { sheet = .compose($0) }
                } else if store.issue.isEmpty {
                    ProgressView("正在同步电脑上的项目…")
                } else {
                    ContentUnavailableView {
                        Label("暂时无法连接电脑", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(store.issue)
                    } actions: {
                        Button("重新连接") { Task { await store.refresh() } }
                    }
                }
            }
            .navigationTitle("项目")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        sheet = .link
                    } label: {
                        Image(systemName: store.issue.isEmpty ? "laptopcomputer" : "exclamationmark.icloud")
                    }
                    .accessibilityLabel("电脑连接").accessibilityIdentifier("inbox.connection")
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
                case .session(let sid):
                    ConversationView(sid: sid)
                        .toolbar {
                            let peers = store.peers(sid)
                            if peers.count > 1 {
                                let labels = store.catalog?.peerLabels(peers) ?? [:]
                                ToolbarItem(placement: .topBarTrailing) {
                                    Menu {
                                        ForEach(peers) { item in
                                            Button {
                                                store.switchPeer(to: item.id)
                                            } label: {
                                                let team = store.currentTeam
                                                let member = team?.members.first { $0.sid == item.id }
                                                let name =
                                                    member.flatMap { team?.label(for: $0) }
                                                    ?? labels[item.id] ?? item.provider
                                                Label(
                                                    name + " · " + (member?.status ?? item.status),
                                                    systemImage: sid == item.id ? "checkmark" : "bubble.left")
                                            }
                                        }
                                    } label: {
                                        Image(systemName: "person.2")
                                    }
                                    .accessibilityLabel("同组对话").accessibilityIdentifier("thread.peers")
                                }
                            }
                        }
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let alert = store.goalAlerts.first {
                GoalBanner(alert: alert, remaining: store.goalAlerts.count - 1)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let pending = store.pending, !store.sending {
                PendingBar(value: pending) { message in
                    failedRetry = (message, pending.prompt)
                }
            } else if let failedRetry {
                VStack(alignment: .leading, spacing: 6) {
                    Text(failedRetry.message).font(.footnote.bold())
                    Text(failedRetry.prompt).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("复制原文") { UIPasteboard.general.string = failedRetry.prompt }
                        Spacer()
                        Button("关闭") { self.failedRetry = nil }
                    }
                }
                .padding(.horizontal).padding(.vertical, 8).background(.bar)
            }
        }
        .sheet(item: $sheet) { page in
            NavigationStack {
                switch page {
                case .compose(let projectID): NewTaskView(projectID: projectID)
                case .link: ConnectionView()
                }
            }
            .onDisappear {
                if case .compose = page { store.leaveComposer() }
            }
        }
    }
}

private struct PendingBar: View {
    let value: Submission
    let onRejected: (String) -> Void
    @EnvironmentObject private var store: PhoneStore
    @State private var error = ""

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(error.isEmpty ? "尚未收到电脑的回执" : error).font(.footnote.bold())
                Text(value.prompt).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("重试") {
                Task {
                    do { try await store.send(value) } catch {
                        if store.pending == nil {
                            onRejected(error.localizedDescription)
                        } else {
                            self.error = error.localizedDescription
                        }
                    }
                }
            }
            Menu {
                Button("复制内容") { UIPasteboard.general.string = value.prompt }
                Button("放弃重试", role: .destructive) {
                    do { try store.discardPending() } catch { self.error = error.localizedDescription }
                }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 36, height: 44)
            }
        }
        .padding(.horizontal).padding(.vertical, 6).background(.bar)
    }
}

private struct ConnectionView: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @State private var disconnecting = false
    @State private var failure = ""
    @State private var editingAddress = false
    @State private var newAddress = ""
    @State private var scanner = false

    private func updateAddress(_ raw: String) {
        Task {
            await store.updateAddress(raw)
            if store.issue.isEmpty {
                editingAddress = false
                await store.refresh()
            }
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent(
                    "电脑", value: !store.issue.isEmpty ? "正在重连" : store.lastUpdate == nil ? "连接中" : "已连接")
                if let address = store.address {
                    LabeledContent("连接地址", value: address).font(.subheadline)
                    if editingAddress {
                        SecureField("粘贴新地址或配对链接", text: $newAddress)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .accessibilityIdentifier("connection.address")
                        Button("更新地址，保留配对") { updateAddress(newAddress) }
                            .disabled(newAddress.isEmpty || store.pairing)
                            .accessibilityIdentifier("connection.saveAddress")
                        Button("扫码更新地址") { scanner = true }.disabled(store.pairing)
                        Button("取消") { editingAddress = false }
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
                Section("智能体") {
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

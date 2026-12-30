import SwiftUI

struct ProjectSessionsView: View {
    let projectID: String
    let compose: () -> Void
    @EnvironmentObject private var store: PhoneStore
    @State private var scope = ConversationScope.all
    @State private var query = ""

    var body: some View {
        Group {
            if let catalog = store.catalog,
                let project = store.projectIndex.groups.first(where: { $0.id == projectID })
            {
                let matches = project.matching(query: query)
                let sessions = scope.select(matches)
                List {
                    SyncIssueRow()
                    QuestionLink(projectID: projectID)
                    if !project.canCompose {
                        Label("电脑上已找不到这个项目，仍可查看保留的对话。", systemImage: "folder.badge.questionmark")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if project.sessions.isEmpty {
                        ContentUnavailableView {
                            Label("还没有对话", systemImage: "bubble.left.and.bubble.right")
                        } description: {
                            Text("在「\(project.name)」中发起第一个任务。")
                        } actions: {
                            Button("新建任务", action: compose).buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("project.firstTask")
                        }
                        .listRowSeparator(.hidden)
                    } else {
                        ListControls(
                            query: $query, scope: $scope,
                            counts: query.isEmpty ? project.counts : ConversationCounts(matches),
                            prompt: "搜索对话标题、状态或智能体")
                        if sessions.isEmpty {
                            NoMatches(scope: $scope, query: $query, total: matches.count)
                        }
                        SessionRows(project: project, sessions: sessions, catalog: catalog)
                    }
                }
                .listStyle(.plain)
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await store.refresh() }
                .navigationTitle(project.name)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        PinButton(id: projectID).labelStyle(.iconOnly)
                    }
                    if project.canCompose {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("新任务", systemImage: "square.and.pencil", action: compose)
                                .accessibilityIdentifier("project.compose")
                        }
                    }
                }
            } else if store.catalog == nil && store.issue.isEmpty {
                ProgressView("正在同步项目…")
            } else {
                ContentUnavailableView {
                    Label("暂时找不到项目", systemImage: "folder.badge.questionmark")
                } description: {
                    Text(store.issue.isEmpty ? "项目可能已在电脑上隐藏或移除。" : store.issue)
                } actions: {
                    Button("重新同步") { Task { await store.refresh() } }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

// Keep search in the list so it survives a round trip through a pushed
// conversation, including iOS versions that move system search to the bottom.
struct ListSearch: View {
    @Binding var query: String
    let prompt: String
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $query, prompt: Text(prompt).foregroundColor(.secondary))
                .focused($editing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { editing = false }
                .accessibilityIdentifier("list.search")
            if !query.isEmpty {
                Button {
                    query = ""
                    editing = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("清除搜索")
                .accessibilityIdentifier("list.clear")
            }
        }
        .padding(.leading, 12).padding(.trailing, query.isEmpty ? 12 : 0)
        .frame(minHeight: 44)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .buttonStyle(.plain)
    }
}

struct ListControls: View {
    @Binding var query: String
    @Binding var scope: ConversationScope
    let counts: ConversationCounts
    let prompt: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 12) {
            ListSearch(query: $query, prompt: prompt)
            if typeSize.isAccessibilitySize {
                Menu {
                    picker.pickerStyle(.inline)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal.decrease")
                        Text(scope == .all ? "全部对话" : "\(scope.rawValue) \(counts[scope])")
                        Spacer()
                        Image(systemName: "chevron.down").font(.footnote)
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("filter.menu")
            } else {
                picker.pickerStyle(.segmented)
            }
        }
        .listRowSeparator(.hidden)
    }

    private var picker: some View {
        Picker("对话筛选", selection: $scope) {
            ForEach(ConversationScope.allCases, id: \.self) { filter in
                let count = counts[filter]
                let showCount = filter != .all && count > 0
                Text(filter.rawValue + (showCount ? " \(count)" : "")).tag(filter)
            }
        }
    }
}

struct NoMatches: View {
    @Binding var scope: ConversationScope
    @Binding var query: String
    let total: Int

    private var searching: Bool { !query.allSatisfy(\.isWhitespace) }
    private var hiddenByScope: Bool { searching && scope != .all && total > 0 }

    var body: some View {
        ContentUnavailableView {
            Label(message, systemImage: searching ? "text.magnifyingglass" : "checkmark.circle")
        } description: {
            if searching && !hiddenByScope {
                Text("列表搜索包含项目名、对话标题、状态和智能体等信息，不含聊天正文。")
            }
        } actions: {
            Button(actionTitle) {
                if searching && !hiddenByScope {
                    query = ""
                } else {
                    scope = .all
                }
            }
            .accessibilityIdentifier("filter.reset")
        }
        .listRowSeparator(.hidden)
    }

    private var actionTitle: String {
        if hiddenByScope { return "查看全部 \(total) 个匹配对话" }
        return searching ? "清除搜索" : "查看全部"
    }

    private var message: String {
        if hiddenByScope { return "「\(scope.rawValue)」中没有匹配的对话" }
        if searching { return "当前列表没有匹配项" }
        switch scope {
        case .attention: return "暂无待处理的对话"
        case .unread: return "没有未读对话"
        case .active: return "没有进行中的对话"
        case .all: return "暂无对话"
        }
    }
}

struct SyncIssueRow: View {
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        if !store.issue.isEmpty {
            Button {
                Task { await store.refresh() }
            } label: {
                HStack {
                    Label(store.issue, systemImage: "wifi.exclamationmark").foregroundStyle(.secondary)
                    Spacer()
                    Text("重试").fixedSize()
                }
                .font(.footnote)
            }
        }
    }
}

struct SessionRows: View {
    let project: ProjectGroup
    let sessions: [Session]
    let catalog: Catalog

    var body: some View {
        let labels = memberLabels()
        ForEach(sessions) { session in
            SessionLink(session: session, catalog: catalog, memberLabel: labels[session.id])
        }
    }

    // Number same-name teammates from the complete group so filtering and
    // incoming replies cannot change which conversation “Codex 2” opens.
    private func memberLabels() -> [String: String] {
        let groups = Set(sessions.compactMap(\.groupID)).subtracting([""])
        guard !groups.isEmpty else { return [:] }
        let members = project.sessions.filter { groups.contains($0.groupID ?? "") }
        var labels: [String: String] = [:]
        for peers in Dictionary(grouping: members, by: \.groupID).values where peers.count > 1 {
            labels.merge(catalog.peerLabels(peers)) { first, _ in first }
        }
        return labels
    }
}

private struct SessionLink: View {
    let session: Session
    let catalog: Catalog
    let memberLabel: String?
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationLink(value: PhoneRoute.session(session.id)) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    if session.unread {
                        Circle().fill(Color.accentColor).frame(width: 8, height: 8)
                            .accessibilityLabel("未读")
                    }
                    Text(session.displayTitle).font(.headline).foregroundStyle(.primary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    Spacer(minLength: 4)
                    if !typeSize.isAccessibilitySize { UpdateTime(timestamp: session.updated) }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { metadata }.fixedSize()
                    VStack(alignment: .leading, spacing: 5) { metadata }
                }
                if let draft = store.replyDrafts[session.id] {
                    HStack(spacing: 6) {
                        Text("草稿").foregroundStyle(.tint)
                        Text(draft).lineLimit(1)
                    }
                    .font(.footnote)
                }
                if typeSize.isAccessibilitySize { UpdateTime(timestamp: session.updated) }
            }
            .padding(.vertical, 6).padding(.trailing, 4)
            .accessibilityElement(children: .combine)
        }
        .accessibilityIdentifier("session.open." + session.id)
        .modifier(ReminderActions(store: store, sid: session.id))
    }

    @ViewBuilder private var metadata: some View {
        HStack(spacing: 6) {
            if !(session.groupID ?? "").isEmpty {
                Image(systemName: "person.2").accessibilityLabel("协作任务")
            }
            AgentIcon(provider: session.provider, model: session.model, size: 16)
            Text(memberLabel ?? catalog.name(session.target))
        }
        .font(.subheadline).foregroundStyle(.secondary)
        HStack(spacing: 4) {
            if session.needsAttention {
                Image(systemName: "exclamationmark.circle")
            } else if session.running {
                Image(systemName: "clock")
            }
            Text(session.statusLabel(in: catalog))
        }
        .font(.footnote)
        .foregroundStyle(session.running || session.needsAttention ? Color.accentColor : Color.secondary)
        if let goal = session.goal {
            Label(goal.title, systemImage: goal.icon).font(.footnote).foregroundStyle(goal.tint)
        }
    }

}

struct UpdateTime: View {
    let timestamp: Double

    var body: some View {
        if timestamp > 0 {
            Text(Date(timeIntervalSince1970: timestamp), format: .relative(presentation: .numeric))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
        }
    }
}

/// A conversation can have both an older review and a new failure. Never
/// dismiss an entire thread when the user selected a single reminder.
struct ReminderActions: ViewModifier {
    @ObservedObject var store: PhoneStore
    let sid: String

    func body(content: Content) -> some View {
        let items = store.reminders(for: sid)
        let pairing = store.draftSession
        if items.isEmpty {
            content
        } else {
            content
                .swipeActions {
                    // Offer the next visible reminder first. The context menu lists every choice.
                    if let item = items.first(where: { !store.ignoredReminders.contains(.init(entry: $0)) }) ?? items.first {
                        action(item, pairing: pairing, detailed: items.count > 1).tint(.indigo)
                    }
                }
                .contextMenu {
                    ForEach(items) { item in
                        action(item, pairing: pairing, detailed: items.count > 1)
                    }
                }
        }
    }

    private func action(_ item: InboxDigest.Entry, pairing: UUID, detailed: Bool) -> some View {
        let hidden = store.ignoredReminders.contains(.init(entry: item))
        let verb = hidden ? "恢复提醒" : "忽略"
        return Button(detailed ? verb + " · " + item.reason : verb, systemImage: hidden ? "eye" : "eye.slash") {
            store.setIgnored(!hidden, entry: item, pairing: pairing)
        }
    }
}

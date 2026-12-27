import SwiftUI

struct ProjectList: View {
    let catalog: Catalog
    let order: ProjectOrder
    let previousVisit: InboxDigest.Snapshot?
    let compose: (String) -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query = ""
    @State private var scope = ConversationScope.all

    var body: some View {
        let results = store.projectIndex.results(
            scope: scope, query: query, pinned: store.pinnedProjects, order: order)
        List {
            SyncIssueRow()
            if scope == .all && query.allSatisfy(\.isWhitespace) {
                InboxChanges(catalog: catalog, previous: previousVisit)
            } else {
                QuestionLink()
            }
            ListControls(
                query: $query, scope: $scope, counts: results.counts,
                prompt: "搜索项目、对话标题或智能体")
            if results.rows.isEmpty {
                NoMatches(scope: $scope, query: $query, total: results.counts.total)
            }
            ForEach(results.rows) { result in
                let project = result.project
                if let matches = result.matches {
                    Section {
                        SessionRows(project: project, sessions: matches, catalog: catalog)
                    } header: {
                        Button {
                            store.path.append(.project(project.id))
                        } label: {
                            HStack(spacing: 8) {
                                ProjectSymbol(project: project)
                                let label = scope == .all ? "匹配" : scope.rawValue
                                let count = Text("\(label) \(matches.count) · 共 \(project.counts.total)")
                                    .font(.footnote).foregroundStyle(Color.secondary)
                                let title = Text(project.name).font(.headline).foregroundStyle(Color.primary)
                                ViewThatFits(in: .horizontal) {
                                    HStack(spacing: 4) {
                                        title.fixedSize()
                                        Spacer(minLength: 0)
                                        count.fixedSize()
                                    }
                                    VStack(alignment: .leading, spacing: 3) {
                                        title.lineLimit(typeSize.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                                        count
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                DisclosureArrow()
                            }
                            .frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .textCase(nil)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 0, trailing: 16))
                        .accessibilityHint("查看这个项目的全部对话")
                        .accessibilityIdentifier("project.open." + project.id)
                    }
                } else {
                    ProjectRow(project: project, catalog: catalog) { compose(project.id) }
                }
            }
            if catalog.projects.isEmpty && catalog.sessions.isEmpty && scope == .all
                && query.allSatisfy(\.isWhitespace)
            {
                Text("在电脑上用 Liny 打开文件夹，项目就会显示在这里。")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .refreshable { await store.refresh() }
        .listSectionSpacing(4)
        .scrollDismissesKeyboard(.interactively)
    }
}

private struct ProjectRow: View {
    let project: ProjectGroup
    let catalog: Catalog
    let compose: () -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var iconWidth: CGFloat = 29
    private var pinned: Bool { store.pinnedProjects.contains(project.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                store.path.append(.project(project.id))
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    ProjectSymbol(project: project)
                        .font(.title2)
                        .frame(width: iconWidth)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(project.name).font(.headline).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                                .truncationMode(.middle)
                            if pinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption).foregroundStyle(.tint).accessibilityLabel("已置顶")
                            }
                            Spacer(minLength: 0)
                            if let latest = project.latest, !typeSize.isAccessibilitySize {
                                UpdateTime(timestamp: latest.updated)
                            }
                            DisclosureArrow()
                        }
                        ProjectSummary(counts: project.counts)
                        if typeSize.isAccessibilitySize, let latest = project.latest {
                            UpdateTime(timestamp: latest.updated)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityHint("查看全部对话")
            .accessibilityIdentifier("project.open." + project.id)

            if let session = project.latest {
                Button {
                    store.path.append(.session(session.id))
                } label: {
                    HStack(spacing: 7) {
                        let large = typeSize.isAccessibilitySize
                        let layout =
                            large
                            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                            : AnyLayout(HStackLayout(spacing: 7))
                        layout {
                            if store.replyDrafts[session.id] != nil {
                                Text("草稿").font(.footnote).foregroundStyle(.tint)
                            } else {
                                HStack(spacing: 5) {
                                    AgentIcon(provider: session.provider, model: session.model, size: 15)
                                    Text(shortName(session) + (large ? "" : " ·"))
                                        .font(.footnote).lineLimit(1).foregroundStyle(.secondary)
                                }
                            }
                            Text(session.displayTitle).font(.subheadline)
                                .foregroundStyle(Color.primary.opacity(0.78)).lineLimit(large ? nil : 1)
                        }
                        .padding(.vertical, large ? 8 : 0)
                        Spacer(minLength: 2)
                        Text(project.canCompose ? "续聊" : "查看")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.tint).fixedSize()
                    }
                    .padding(.leading, typeSize.isAccessibilitySize ? 0 : iconWidth + 12)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                // The rotor can reach this action without first reading the project button.
                .accessibilityValue(Text(verbatim: project.name))
                .accessibilityHint("打开这个项目最近更新的对话")
                .accessibilityIdentifier("project.resume." + project.id)
            }
        }
        .buttonStyle(.plain)
        .padding(.top, 10)
        .padding(.bottom, project.latest == nil ? 12 : 0)
        .alignmentGuide(.listRowSeparatorLeading) { _ in iconWidth + 12 }
        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
        .swipeActions(edge: .leading) {
            PinButton(id: project.id).tint(.accentColor)
        }
        .swipeActions(edge: .trailing) {
            if project.canCompose {
                Button("新任务", systemImage: "square.and.pencil", action: compose).tint(.accentColor)
            }
        }
        .contextMenu {
            if project.canCompose {
                Button("新任务", systemImage: "square.and.pencil", action: compose)
            }
            PinButton(id: project.id)
        }
    }

    private func shortName(_ session: Session) -> String {
        if !session.botID.isEmpty { return catalog.name(session.target) }
        switch session.provider {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "agy": return "Antigravity"
        case "grok": return "Grok"
        default: return catalog.name(session.target)
        }
    }
}

private struct ProjectSummary: View {
    let counts: ConversationCounts

    var body: some View {
        Group {
            if counts.total == 0 {
                Text("暂无对话")
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { summary }.fixedSize()
                    VStack(alignment: .leading, spacing: 4) { summary }
                }
            }
        }
        .font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private var summary: some View {
        Text("\(counts.total) 个对话")
        if counts.active > 0 {
            HStack(spacing: 4) {
                Image(systemName: "clock").accessibilityHidden(true)
                Text("\(counts.active) 进行中")
            }
            .foregroundStyle(Color.accentColor)
        }
        if counts.attention > 0 {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                Text("\(counts.attention) 待处理")
            }
            .foregroundStyle(Color.accentColor)
        }
        if counts.unread > 0 {
            Text("\(counts.unread) 未读").fontWeight(.medium).foregroundStyle(Color.primary)
        }
    }
}

struct ProjectSymbol: View {
    let project: ProjectGroup
    var body: some View {
        Image(systemName: project.isScratch ? "bubble.left.and.bubble.right.fill" : "folder.fill")
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(project.isScratch || !project.canCompose ? Color.secondary : Color.accentColor)
            .accessibilityHidden(true)
    }
}

private struct DisclosureArrow: View {
    var body: some View {
        Image(systemName: "chevron.forward").font(.footnote.bold())
            .foregroundStyle(.tertiary).accessibilityHidden(true)
    }
}

struct PinButton: View {
    let id: String
    @EnvironmentObject private var store: PhoneStore
    var body: some View {
        let pinned = store.pinnedProjects.contains(id)
        Button {
            store.togglePin(id)
        } label: {
            Label(pinned ? "取消置顶" : "置顶项目", systemImage: pinned ? "pin.slash" : "pin")
        }
        .accessibilityIdentifier("project.pin")
    }
}

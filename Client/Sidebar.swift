import AppKit
import SwiftUI

struct Sidebar: View {
    @EnvironmentObject private var ws: Workspace
    @FocusState private var searching: Bool
    @State private var recentLimits: [Project.ID: Int] = [:]
    private let pageSize = 5

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Spacer()
                IconAction("sidebar.left", "隐藏侧栏  ⌘B") { ws.sidebarVisible = false }
            }.padding(.trailing, 11).frame(height: 51).background(WindowDragArea())

            VStack(spacing: 2) {
                Button {
                    ws.newConversation()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "square.and.pencil").frame(width: 17)
                        Text("新对话").fontWeight(.medium)
                        Spacer()
                        Text("⌘N").font(.system(size: 11)).foregroundStyle(Ink.hint)
                    }.padding(.horizontal, 10).frame(height: 34)
                }.buttonStyle(HoverStyle())
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").frame(width: 17).foregroundStyle(Ink.muted)
                    TextField("搜索对话", text: $ws.query, prompt: Text("搜索对话").foregroundStyle(Ink.muted))
                        .textFieldStyle(.plain).focused($searching)
                        .onSubmit {
                            if let first = ws.matches(ws.query).first, !ws.query.trimmed.isEmpty {
                                ws.select(first.id)
                            }
                        }.onExitCommand {
                            ws.query = ""
                            searching = false
                            ws.focusID += 1
                        }
                    if !ws.query.isEmpty {
                        IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 15) { ws.query = "" }
                    } else if !searching {
                        Text("⌘K").font(.system(size: 11)).foregroundStyle(Ink.hint)
                    }
                }.padding(.horizontal, 10).frame(height: 33)
                    .background(searching ? Ink.input : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(searching ? Ink.rim : .clear))
                    .contentShape(Rectangle()).onTapGesture { searching = true }
            }.padding(.horizontal, 10)
            ScrollViewReader { reader in
                let sessions = ws.query.trimmed.isEmpty ? ws.listedConversations : []
                ScrollView {
                    if ws.query.trimmed.isEmpty {
                        VStack(spacing: 2) { toolRows }.padding(.horizontal, 10).padding(.top, 2)
                    }
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if ws.query.trimmed.isEmpty {
                            projects(reader, conversations: sessions)
                        } else {
                            searchResults
                        }
                    }.padding(.horizontal, 10).padding(.top, 18).padding(.bottom, 14)
                }
                .onChange(of: scrollTarget(in: sessions)) { _, id in
                    if let id { DispatchQueue.main.async { reader.scrollTo(id) } }
                }
            }
            footer
        }
        .onChange(of: ws.searchID) { _, _ in focusSearch() }
        .onAppear { if ws.searchRequested { focusSearch() } }
    }

    @ViewBuilder private var toolRows: some View {
        if ws.shows(.discovery) {
            navigation("bubble.left.and.text.bubble.right", "已有会话与项目", "⌥⌘O") { ws.showDiscovery() }
        }
        if ws.shows(.inbox) {
            Button {
                ws.tasksOpen = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "tray").frame(width: 17)
                    Text("任务收件箱")
                    Spacer()
                    if ws.active.count > 0 {
                        Waiting(size: 10)
                        Text("\(ws.active.count)").monospacedDigit().foregroundStyle(Ink.muted)
                    } else {
                        Text("⌘J").font(.system(size: 11)).foregroundStyle(Ink.hint)
                    }
                }.padding(.horizontal, 10).frame(height: 33)
            }.buttonStyle(HoverStyle())
        }
        if ws.shows(.board) { navigation("rectangle.split.3x1", "任务看板", "⇧⌘K") { ws.boardOpen = true } }
        if ws.shows(.routines) {
            Button {
                ws.routinesOpen = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.2.circlepath").frame(width: 17)
                    Text("定时任务")
                    Spacer()
                    if ws.routines.contains(where: { $0.enabled }) {
                        Text(String(ws.routines.filter { $0.enabled }.count)).monospacedDigit().foregroundStyle(
                            Ink.muted)
                    }
                }.padding(.horizontal, 10).frame(height: 33)
            }.buttonStyle(HoverStyle())
        }
        if ws.shows(.team) { navigation("person.2", "多人协作", "⇧⌘T") { ws.prepareTeam() } }
        if ws.shows(.bots) {
            navigation("person.crop.square", "我的 Bot", String(ws.bots.count)) { ws.settingsPage = .bots }
        }
        if ws.shows(.phone) { PhoneShortcut(phone: ws.phone) { ws.settingsPage = .phone } }
        if ws.shows(.tools) {
            navigation("desktopcomputer", "电脑与 MCP 工具", "⌥⌘M") { ws.settingsPage = .tools }
        }
        if ws.shows(.files) { navigation("doc.text.magnifyingglass", "快速打开文件", "⌘P") { ws.showProjectTool(.files) } }
        if ws.shows(.actions) { navigation("bolt", "快捷操作", "⇧⌘P") { ws.quickActionsOpen = true } }
        if ws.shows(.browser) { navigation("safari", "网页预览", "⇧⌘E") { ws.toggleWeb() } }
        if ws.shows(.trees) { navigation("arrow.triangle.branch", "Git 工作树", "⇧⌘G") { ws.showProjectTool(.trees) } }
        if ws.shows(.usage) { navigation("chart.bar", "用量统计", "⇧⌘U") { ws.usageOpen = true } }
    }

    private func navigation(_ symbol: String, _ title: String, _ detail: String, _ action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 17)
                Text(title)
                Spacer()
                Text(detail).font(.system(size: 11)).foregroundStyle(Ink.hint)
            }.padding(.horizontal, 10).frame(height: 32)
        }.buttonStyle(HoverStyle())
    }
    private func focusSearch() {
        DispatchQueue.main.async {
            guard ws.searchRequested else { return }
            searching = true
            ws.searchRequested = false
        }
    }

    // The first send inserts the selected row without changing the selected tab.
    private func scrollTarget(in conversations: [Conversation]) -> String? {
        guard let id = ws.library.selected, let row = conversations.first(where: { $0.id == id }),
            let folder = ws.project(row.pid), !folder.hidden, !folder.folded
        else { return nil }
        return id
    }

    private func projects(_ reader: ScrollViewProxy, conversations: [Conversation]) -> some View {
        let sessions = Dictionary(grouping: conversations, by: \.pid)
        let selectedID = ws.library.selected
        return Group {
            HStack {
                Text("项目").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
                Spacer()
                IconAction("square.and.arrow.down", "导入项目与会话  ⌥⌘O", size: 13, length: 24) { ws.showDiscovery() }
                IconAction("folder.badge.plus", "打开项目  ⌘O", size: 13, length: 24) { ws.chooseProject() }
            }.padding(.leading, 10).padding(.trailing, 5).padding(.bottom, 3)
            if ws.recentProjects.isEmpty {
                Button {
                    ws.chooseProject()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "plus").font(.system(size: 13)).frame(width: 17)
                        Text("添加项目")
                        Spacer()
                        Text("⌘O").font(.system(size: 11))
                    }.foregroundStyle(Ink.muted).padding(.horizontal, 10).frame(height: 32)
                }.buttonStyle(HoverStyle())
            }
            ForEach(ws.recentProjects) { project in
                let items = sessions[project.id] ?? []
                // Only rows after the pins are paged.
                let pinnedCount = items.prefix(while: \.pinned).count
                let recentCount = items.count - pinnedCount
                let limit = recentLimits[project.id] ?? pageSize
                let visibleCount = pinnedCount + limit
                FolderHeader(project: project)
                    .id(project.id)
                    .onChange(of: project.folded ? 0 : recentCount, initial: true) { _, count in
                        if count < limit && limit > pageSize {
                            recentLimits[project.id] = count > pageSize ? count : nil
                        }
                    }
                if !project.folded {
                    ForEach(items.prefix(visibleCount)) { session in
                        SessionRow(item: session).id(session.id)
                    }
                    if recentCount > pageSize {
                        HStack(spacing: 2) {
                            if recentCount > limit {
                                // Give scrollTo a target even when a search or tab opens a hidden row.
                                let selected = items.dropFirst(visibleCount).first { $0.id == selectedID }
                                pageButton("显示更多", "chevron.down", selected: selected != nil) {
                                    recentLimits[project.id] = min(recentCount, limit + pageSize)
                                }
                                .id(selected?.id ?? "more-\(project.id)")
                                .help(selected.map { "当前对话：\($0.title)" } ?? "显示更多对话")
                            }
                            if limit > pageSize {
                                pageButton("收起", "chevron.up") {
                                    recentLimits[project.id] = nil
                                    DispatchQueue.main.async { reader.scrollTo(project.id) }
                                }
                            }
                        }
                    } else if items.isEmpty {
                        Button {
                            ws.newConversation(project.id)
                        } label: {
                            Text("新建对话").font(.system(size: 12)).foregroundStyle(Ink.muted)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 34).frame(
                                    height: 28)
                        }.buttonStyle(HoverStyle())
                    }
                }
                Spacer().frame(height: 4)
            }
        }
    }

    private func pageButton(_ title: String, _ symbol: String, selected: Bool = false, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 10, weight: .medium)).frame(width: 14)
                Text(title).font(.system(size: 12)).fixedSize()
            }
            .foregroundStyle(selected ? Ink.text : Ink.muted)
            .padding(.leading, 13).frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: ws.library.compact ? 26 : 28)
        }
        .buttonStyle(HoverStyle(chosen: selected))
        .accessibilityLabel(title)
    }

    private var searchResults: some View {
        let matches = ws.matches(ws.query)
        return Group {
            navigation("bubble.left.and.text.bubble.right", "搜索已有会话与项目", "⌥⌘O") { ws.showDiscovery(ws.query) }
            Text("搜索结果  \(matches.count)").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
                .padding(.leading, 10).padding(.bottom, 7)
            ForEach(matches) { item in
                Button {
                    ws.select(item.id)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.system(size: 13)).lineLimit(1)
                        Text((ws.project(item.pid)?.name ?? "") + (item.archived ? " · 已归档" : ""))
                            .font(.system(size: 11)).foregroundStyle(Ink.muted).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(9)
                }.buttonStyle(HoverStyle())
                    .contextMenu {
                        Button("删除对话", role: .destructive) { ws.deleteConversation(item.id) }
                    }
            }
            if matches.isEmpty {
                Text("试试项目名称或对话里的关键词").font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .padding(.horizontal, 10).padding(.top, 5)
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 5) {
            Button {
                ws.archivedOpen = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "archivebox").frame(width: 17)
                    Text("已归档")
                    Spacer()
                }.foregroundStyle(Ink.muted).padding(.horizontal, 10).frame(height: 31)
            }.buttonStyle(HoverStyle())
            DividerLine().padding(.horizontal, 7)
            HStack(spacing: 2) {
                Button {
                    ws.settingsPage = .general
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 17)
                        Text("设置")
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 10).frame(height: 34)
                }.buttonStyle(HoverStyle()).help("设置  ⌘,")
                Button {
                    ws.settingsPage = .agents
                } label: {
                    HStack(spacing: 6) {
                        if ws.agents.isEmpty {
                            StatusDot(color: Ink.hint)
                        } else if ws.checking || !ws.agentChecks.isEmpty {
                            Waiting(size: 10)
                        } else {
                            StatusDot(color: ws.agents.contains(where: { $0.available }) ? Ink.green : Ink.amber)
                        }
                        Text(ws.agents.isEmpty ? "未启用智能体" : "\(ws.agents.filter(\.available).count)/\(ws.agents.count) 已连接")
                            .font(.system(size: 11.5)).foregroundStyle(Ink.muted).monospacedDigit()
                    }.padding(.horizontal, 9).frame(height: 34)
                }.buttonStyle(HoverStyle()).help("智能体连接状态  ⌥⌘A").accessibilityLabel("智能体连接状态")
            }
        }.padding(.horizontal, 10).padding(.bottom, 8)
    }
}

private struct FolderHeader: View {
    @EnvironmentObject var ws: Workspace
    let project: Project
    @State private var hover = false
    var body: some View {
        HStack(spacing: 2) {
            Button {
                ws.toggleFold(project.id)
            } label: {
                HStack(spacing: 8) {
                    Image(
                        systemName: hover || project.folded
                            ? (project.folded ? "chevron.right" : "chevron.down") : "folder"
                    )
                    .font(.system(size: hover || project.folded ? 11 : 14, weight: .medium)).frame(width: 17)
                    .foregroundStyle(Ink.muted)
                    Text(project.name).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }.padding(.leading, 10).frame(height: 31).contentShape(Rectangle())
            }.buttonStyle(.plain)
            IconAction("plus", "在此项目新建对话", size: 12, length: 24) { ws.newConversation(project.id) }
                .opacity(hover ? 1 : 0.65)
        }.padding(.trailing, 5)
            .background(hover ? Ink.hover : .clear, in: RoundedRectangle(cornerRadius: 7))
            .onHover { hover = $0 }
            .help(project.path)
            .contextMenu {
                Button("新对话") { ws.newConversation(project.id) }
                Button("在 Cursor 中打开") { ws.openInCursor(project.url) }
                Button("在 Finder 中显示") { ws.reveal(project.url) }
                Button("复制项目路径") { ws.copy(project.path) }
                Divider()
                Button("隐藏项目并归档对话") { ws.hideProject(project.id) }
            }
    }
}

extension Conversation {
    func sidebarLogo(latest: Turn?) -> AgentLogo {
        let provider = AgentLogo(id: options.agent, size: 14)
        guard options.agent == "agy" else { return provider }
        let model: String
        if let latest, latest.agent == "agy" {
            model = latest.liveModel.isEmpty ? latest.model : latest.liveModel
        } else {
            // Imported history inherits a local preset that can't identify the original model.
            guard imported?.source != "agy" else { return provider }
            model = options.model
        }
        // Liny's Antigravity runner chooses a Gemini model when no model is specified.
        let gemini = model.isEmpty || model.lowercased().hasPrefix("gemini")
        return AgentLogo(id: options.agent, size: 14, gemini: gemini)
    }
}

private struct SessionRow: View {
    @EnvironmentObject var ws: Workspace
    let item: Conversation
    @State private var over = false
    private var latest: Turn? { ws.turns[item.id]?.last }
    private var running: Bool { ws.turns[item.id]?.contains(where: { !$0.done }) == true }
    var body: some View {
        HStack(spacing: 0) {
            Button {
                ws.select(item.id)
            } label: {
                HStack(spacing: 6) {
                    ZStack {
                        if running {
                            Waiting(size: 10)
                        } else if item.unread {
                            StatusDot(color: Ink.accent)
                        } else if item.pinned {
                            Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(Ink.muted)
                        } else if latest?.failure == true || latest?.conflicts.isEmpty == false {
                            Image(systemName: "exclamationmark.circle").font(.system(size: 11)).foregroundStyle(
                                Ink.amber)
                        } else {
                            item.sidebarLogo(latest: latest)
                        }
                    }.frame(width: 14)
                    Text(item.title).lineLimit(1).truncationMode(.tail).font(
                        .system(size: 13, weight: item.unread || ws.library.selected == item.id ? .semibold : .regular)
                    )
                    .foregroundStyle(ws.library.selected == item.id ? Ink.text : Ink.text.opacity(0.88))
                    Spacer(minLength: 2)
                }.padding(.leading, 13).frame(height: ws.library.compact ? 26 : 31).contentShape(Rectangle())
            }.buttonStyle(.plain).help(item.title)
            if over {
                HStack(spacing: 2) {
                    Button {
                        ws.togglePin(item.id)
                    } label: {
                        Image(systemName: item.pinned ? "pin.fill" : "pin")
                            .rotationEffect(.degrees(40))
                            .foregroundStyle(item.pinned ? Ink.text : Ink.muted)
                            .frame(width: 24, height: 24)
                    }
                    .help(pinTitle).accessibilityLabel(pinTitle)
                    Button {
                        ws.archive(item.id)
                    } label: {
                        Image(systemName: "archivebox").foregroundStyle(Ink.muted)
                            .frame(width: 24, height: 24)
                    }
                    .help("归档对话").accessibilityLabel("归档对话")
                }
                .font(.system(size: 12))
                .buttonStyle(HoverStyle(radius: 12))
                .fixedSize().padding(.trailing, 5)
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    Text(item.updated.relativeLabel).foregroundStyle(Ink.hint).font(.system(size: 10.5))
                        .monospacedDigit().lineLimit(1)
                }.padding(.trailing, 10).allowsHitTesting(false)
            }
        }
        .background(
            ws.library.selected == item.id ? Ink.selection : over ? Ink.hover : .clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .contentShape(Rectangle())
        .onHover { over = $0 }.contextMenu { actions }
    }
    private var pinTitle: String { item.pinned ? "取消置顶" : "置顶对话" }
    @ViewBuilder private var actions: some View {
        Button("重新命名") { ws.renameID = item.id }
        Button(pinTitle) { ws.togglePin(item.id) }
        Button("复制对话编号") { ws.copy(item.id) }
        Divider()
        Button("归档对话") { ws.archive(item.id) }
        Button("删除对话", role: .destructive) { ws.deleteConversation(item.id) }
    }
}

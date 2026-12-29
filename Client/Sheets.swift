import AppKit
import SwiftUI

extension SettingsPage {
    fileprivate var icon: String {
        switch self {
        case .general: "gearshape"
        case .sidebar: "sidebar.left"
        case .agents: "cpu"
        case .bots: "person.crop.square"
        case .phone: "iphone"
        case .tools: "desktopcomputer"
        }
    }

    fileprivate var shortcut: KeyboardShortcut? {
        switch self {
        case .general: KeyboardShortcut(",")
        case .sidebar: nil
        case .agents: KeyboardShortcut("a", modifiers: [.command, .option])
        case .bots: KeyboardShortcut("b", modifiers: [.command, .option])
        case .phone: KeyboardShortcut("m", modifiers: [.command, .shift])
        case .tools: KeyboardShortcut("m", modifiers: [.command, .option])
        }
    }
}

struct SettingsTabs: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var page: SettingsPage
    var canLeave: () -> Bool = { true }

    var body: some View {
        HStack(spacing: 4) {
            ForEach(SettingsPage.allCases) { tab in
                Button {
                    if page != tab && canLeave() { page = tab }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tab.icon).font(.system(size: 17)).frame(height: 21)
                        Text(tab.rawValue).font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(page == tab ? Ink.accent : Ink.muted)
                    .frame(minWidth: 68).padding(.horizontal, 8).frame(height: 53)
                }
                .buttonStyle(HoverStyle(chosen: page == tab))
                .keyboardShortcut(tab.shortcut)
                .accessibilityLabel(tab.rawValue)
                .accessibilityAddTraits(page == tab ? .isSelected : [])
            }
            Spacer()
            Button("完成") { if canLeave() { dismiss() } }
                .buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
        }.padding(.horizontal, 20).padding(.vertical, 9).background(Ink.side)
        DividerLine()
    }
}

struct PreferencesView: View {
    @EnvironmentObject var ws: Workspace
    @State var page: SettingsPage
    @State private var tools = ToolSettings.Edits()
    @State private var refused = false

    var body: some View {
        VStack(spacing: 0) {
            if page == .tools {
                ToolSettings(
                    manager: ws.tools, enabledIDs: ws.enabledIDs, page: $page, selected: $tools.selected, drafts: $tools.drafts,
                    fresh: $tools.fresh)
            } else {
                SettingsTabs(page: $page)
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        switch page {
                        case .general:
                            if ws.isEnabled("claude") {
                                connection
                                DividerLine()
                            }
                            defaults
                            DividerLine()
                            presentation
                            DividerLine()
                            storage
                            if AppUpdater.shared.enabled {
                                DividerLine()
                                UpdatePanel(updater: .shared, running: ws.runningCount, writing: ws.isWritingFiles)
                            }
                        case .sidebar:
                            SidebarSettings()
                        case .agents, .bots:
                            AgentSettings(showBots: page == .bots)
                        case .phone:
                            PhonePane(phone: ws.phone)
                        case .tools:
                            EmptyView()
                        }
                    }.padding(.horizontal, 30).padding(.vertical, 24).frame(maxWidth: .infinity, alignment: .leading)
                }.id(page)
            }
        }
        .frame(width: 740, height: min(650, max(530, (NSScreen.main?.visibleFrame.height ?? 800) - 135)))
        .background(Ink.canvas)
        .foregroundStyle(Ink.text)
        .tint(Ink.accent)
    }
    private var connection: some View {
        let location = "Claude Code · " + ClaudeLocation.label(ws.library.claudeTarget)
        return HStack(spacing: 15) {
            Image(systemName: ws.library.claudeTarget == "" ? "desktopcomputer" : "network").font(.system(size: 31, weight: .light)).foregroundStyle(Ink.muted)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Text(location).font(.system(size: 15, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).help(location)
                    StatusDot(color: ws.device.ready ? Ink.green : Ink.amber)
                    Text(ws.checking ? "检查中" : ws.device.title).foregroundStyle(Ink.muted).fixedSize()
                }
                if ws.device.auth && !ws.device.version.isEmpty {
                    Text("\(ws.device.subscription) · Claude Code \(ws.device.version)").font(.system(size: 12))
                        .foregroundStyle(Ink.muted)
                } else {
                    Text(ws.device.message).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Button {
                ws.connect()
            } label: {
                HStack {
                    if ws.checking { Waiting(size: 10) }
                    Text("检查连接")
                }
            }.disabled(ws.checking).buttonStyle(SoftStyle()).fixedSize()
        }
    }
    private var defaults: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("新对话默认值").font(.system(size: 14, weight: .semibold))
            AgentOptionsForm(options: $ws.library.defaults)
            Text(ws.library.defaults.mode.help + "。项目使用本机已保存的版本。")
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
            if ws.isEnabled("claude"), ws.library.defaults.agent == "claude" {
                HStack {
                    Text("自定义模型")
                    Spacer()
                    TextField("完整模型名或别名", text: $ws.library.customModel)
                        .textFieldStyle(.roundedBorder).frame(width: 208)
                        .onChange(of: ws.library.customModel) { old, _ in
                            if !old.trimmed.isEmpty && ws.library.defaults.model == old.trimmed
                                && ws.catalog.choice(old.trimmed) == nil
                            {
                                ws.library.defaults.model = ""
                            }
                        }
                }
            }
        }.onChange(of: ws.library.defaults) { before, after in ws.adoptDefaults(before, after) }
    }
    private var presentation: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("外观与提醒").font(.system(size: 14, weight: .semibold))
            LabeledContent("外观") {
                Picker("外观", selection: $ws.library.appearance) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }.labelsHidden().pickerStyle(.segmented).frame(width: 224)
            }
            Group {
                Toggle("显示已完成的文件、搜索等工具步骤", isOn: $ws.library.showTools)
                    .help("命令单独折叠，本轮结束后自动隐藏。")
                Toggle("在回复下方显示输出用量", isOn: $ws.library.showUsage)
                Toggle("在后台任务完成时通知我", isOn: $ws.library.notifications)
                    .onChange(of: ws.library.notifications) { _, newValue in
                        refused = false
                        if newValue {
                            Alerts.shared.request { allowed in
                                refused = ws.library.notifications && !allowed
                            }
                        }
                    }
                Toggle("主持人提出分工后直接开始协作", isOn: Binding(
                    get: { ws.library.autoTeam == true }, set: { ws.library.autoTeam = $0 ? true : nil }))
                    .help("只对你之后发出的消息生效，每条消息最多自动开始一轮。关闭时由你在分工卡片上确认。")
            }.toggleStyle(.switch).controlSize(.small)
            if refused && ws.library.notifications {
                Text("系统通知未开启。可在系统设置的“通知”里允许 Liny。")
                    .foregroundStyle(Ink.amber).font(.system(size: 12))
            }
        }
    }
    private var storage: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本地记录").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("在 Finder 中查看") { ws.reveal(Identity.root) }.buttonStyle(SoftStyle())
            }
            Text("历史、草稿和撤回记录保存在这台 Mac。在「模型与智能体」中可设置 Claude 执行位置和模型服务。")
                .font(.system(size: 12)).lineSpacing(3).foregroundStyle(Ink.muted)
            if !AppUpdater.shared.enabled {
                Text("Liny \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                    .font(.system(size: 11)).foregroundStyle(Ink.hint)
            }
        }
    }
}

private struct SidebarSettings: View {
    @EnvironmentObject var ws: Workspace

    var body: some View {
        let tools = SidebarTool.allCases
        let count = tools.filter { ws.shows($0) }.count
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 10) {
                Text("在侧栏显示").font(.system(size: 17, weight: .semibold))
                Text("\(count) / \(tools.count) 项").monospacedDigit().foregroundStyle(Ink.muted)
                    .accessibilityLabel("侧栏已显示 \(count) 项，共 \(tools.count) 项")
                Spacer()
                Button("全部显示") { set(tools, visible: true) }.disabled(count == tools.count)
                Button("全部隐藏") { set(tools, visible: false) }.disabled(count == 0)
                Button("恢复默认布局", action: reset).help("只显示任务收件箱，保持当前会话列表密度")
            }.buttonStyle(SoftStyle())
            HStack(alignment: .top, spacing: 32) {
                section("任务", [.inbox, .board, .routines, .team])
                section("工作区", [.discovery, .actions, .files, .browser, .trees, .usage])
                section("设置", [.bots, .phone, .tools])
            }
            DividerLine()
            Toggle("紧凑显示会话列表", isOn: $ws.library.compact).toggleStyle(.switch).controlSize(.small)
        }
    }

    private func section(_ title: String, _ tools: [SidebarTool]) -> some View {
        let allShown = tools.allSatisfy { ws.shows($0) }
        let action = allShown ? "隐藏这组" : "显示这组"
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title).fontWeight(.medium).foregroundStyle(Ink.muted)
                Spacer()
                Button(action) { set(tools, visible: !allShown) }
                    .buttonStyle(.link).accessibilityLabel("\(action) · \(title)")
            }.font(.system(size: 12))
            ForEach(tools, id: \.self) { tool in
                Toggle(
                    tool.rawValue,
                    isOn: Binding(
                        get: { ws.shows(tool) },
                        set: { ws.setSidebarTool(tool, visible: $0) }
                    )
                ).toggleStyle(.checkbox)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    // Keep settings for tools from newer clients. Publish a group change just once.
    private func set(_ tools: [SidebarTool], visible: Bool) {
        let names = tools.map(\.rawValue)
        var hidden = ws.library.hiddenTools ?? SidebarTool.defaultHidden
        hidden.removeAll { names.contains($0) }
        if !visible { hidden.append(contentsOf: names) }
        ws.library.hiddenTools = hidden
    }

    private func reset() {
        let unknown = (ws.library.hiddenTools ?? []).filter { SidebarTool(rawValue: $0) == nil }
        ws.library.hiddenTools = unknown.isEmpty ? nil : unknown + SidebarTool.defaultHidden
    }
}

struct SheetTop: View {
    let title: String
    var subtitle: String = ""
    var dismiss: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 17, weight: .semibold)).fixedSize()
            if !subtitle.isEmpty {
                Text(subtitle).foregroundStyle(Ink.muted).font(.system(size: 12))
                    .lineLimit(1).truncationMode(.middle).help(subtitle)
            }
            Spacer()
            Button("完成", action: dismiss).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction).fixedSize()
        }.padding(.horizontal, 22).padding(.vertical, 15)
        DividerLine()
    }
}

struct ArchiveBrowser: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selection: String?
    @State private var focusRequest = 0
    @State private var index = ArchiveIndex()
    @State private var failedDeletion: String?

    var body: some View {
        let results = index.resolve(ws, query: search)
        let selected = results.selectedID(selection)
        VStack(spacing: 0) {
            SheetTop(title: "已归档", subtitle: "\(results.total) 条对话", dismiss: { dismiss() })
            if results.total == 0 {
                ContentUnavailableView(
                    "暂无已归档的对话", systemImage: "archivebox",
                    description: Text("将鼠标移到侧栏的对话上，点击右侧的归档按钮。")
                ).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                searchBar
                if let failedDeletion {
                    Label("未能保存，已保留「\(failedDeletion)」。", systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12)).foregroundStyle(Ink.amber).lineLimit(1)
                        .truncationMode(.middle).padding(.horizontal, 22).padding(.vertical, 4)
                }
                if results.rows.isEmpty {
                    ContentUnavailableView {
                        Label("没有匹配的归档对话", systemImage: "text.magnifyingglass")
                    } description: {
                        Text("试试更短的关键词，或只输入项目名。")
                    } actions: {
                        Button("清空搜索", action: clearSearch)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(results.rows) { item in
                                    row(item, selected: item.id == selected).id(item.id)
                                }
                            }.padding(.horizontal, 12).padding(.vertical, 6)
                        }
                        .onChange(of: [search, selected ?? ""], initial: true) { _, _ in
                            if let selected { proxy.scrollTo(selected) }
                        }
                    }
                }
                DividerLine()
                HStack {
                    Text(search.trimmed.isEmpty ? "按最近更新排序" : "找到 \(results.rows.count) 条")
                    Spacer()
                    Text("↑ ↓ 选择    ↩ 恢复并打开    Esc 关闭")
                }.font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    .padding(.horizontal, 22).frame(height: 34)
            }
        }.frame(width: 540, height: 440).background(Ink.canvas)
    }

    private var searchBar: some View {
        HStack(spacing: 7) {
            IconAction("magnifyingglass", "聚焦搜索框 ⌘F", length: 24) {
                focusRequest &+= 1
            }.keyboardShortcut("f")
            FileSearchField(
                text: Binding(get: { search }, set: changeSearch),
                move: move, enter: submit, cancel: { dismiss() },
                placeholder: "搜索对话标题、项目名或路径", label: "搜索已归档对话", focusRequest: focusRequest,
                page: { move($0 * 5) }
            ).frame(maxWidth: .infinity).frame(height: 24)
            if search.isEmpty {
                Text("⌘F").font(.system(size: 11)).foregroundStyle(Ink.hint).accessibilityHidden(true)
            } else {
                IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 22, action: clearSearch)
            }
        }.padding(.horizontal, 8).frame(height: 34)
            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 4)
    }

    private func row(_ item: ArchiveIndex.Row, selected: Bool) -> some View {
        HStack(spacing: 4) {
            Button {
                restore(item.id)
            } label: {
                HStack(spacing: 10) {
                    AgentGlyph(id: item.agent, size: 16).frame(width: 20)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.title).font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 6) {
                            Text(item.project).truncationMode(.middle)
                            Text("·  " + item.updated.relativeLabel).fixedSize()
                            if item.draft { Text("草稿").foregroundStyle(Ink.accent).fixedSize() }
                        }.lineLimit(1).font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    }
                    Spacer(minLength: 4)
                    Text("恢复").foregroundStyle(Ink.accent).font(.system(size: 12)).fixedSize()
                }.padding(10)
            }.buttonStyle(HoverStyle(chosen: selected))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint("恢复并打开此对话")
                .help(item.title + "\n" + (item.path ?? item.project))
            Button(role: .destructive) {
                remove(item.id)
            } label: {
                Image(systemName: "trash").foregroundStyle(Ink.muted).frame(width: 30, height: 30)
            }.buttonStyle(HoverStyle())
                .help("删除对话").accessibilityLabel("删除对话").accessibilityHint(Text(verbatim: item.title))
        }
    }

    private func changeSearch(_ value: String) {
        search = value
        selection = nil
        failedDeletion = nil
    }

    private func clearSearch() {
        changeSearch("")
        focusRequest &+= 1
    }

    private func move(_ step: Int) {
        let rows = index.resolve(ws, query: search).rows
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selection } ?? 0
        selection = rows[min(max(0, current + step), rows.count - 1)].id
    }

    private func submit() {
        if let id = index.resolve(ws, query: search).selectedID(selection) { restore(id) }
    }

    private func restore(_ id: String) {
        guard ws.conversation(id)?.archived == true else { return }
        ws.select(id)
        dismiss()
    }

    private func remove(_ id: String) {
        guard let item = ws.conversation(id), item.archived else { return }
        let results = index.resolve(ws, query: search)
        ws.deleteConversation(id)
        // The workspace toast is behind this sheet if the deletion was rolled back.
        failedDeletion = ws.conversation(id) == nil ? nil : item.title
        guard failedDeletion == nil, results.selectedID(selection) == id,
            let offset = results.rows.firstIndex(where: { $0.id == id })
        else { return }
        let rows = index.resolve(ws, query: search).rows
        selection = rows.isEmpty ? nil : rows[min(offset, rows.count - 1)].id
    }
}

// Streaming a reply does not change the archive. Compare just the two arrays
// backing its rows, whose storage is shared between changes.
private final class ArchiveIndex {
    struct Row: Identifiable {
        let id, title, project, agent: String
        let path: String?
        let updated: TimeInterval
        let draft: Bool
    }

    struct Results {
        let total: Int
        let rows: [Row]

        func selectedID(_ selection: String?) -> String? {
            if let selection, rows.contains(where: { $0.id == selection }) { return selection }
            return rows.first?.id
        }
    }

    private var sessions: [Conversation]?
    private var folders: [Project]?
    private var ordered: [Row] = []
    private var last: (query: String, results: Results)?

    @MainActor
    func resolve(_ ws: Workspace, query: String) -> Results {
        if sessions != ws.library.sessions || folders != ws.library.projects {
            let projects = Dictionary(ws.library.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let groups = Dictionary(grouping: projects.values, by: \.name)
            let labels = projects.mapValues { project in
                // The built-in conversation folder is named Chat on disk. Keep its searchable Chinese label.
                guard project.path != Identity.chat.path, (groups[project.name]?.count ?? 0) > 1 else {
                    return project.name
                }
                return (project.path as NSString).abbreviatingWithTildeInPath
            }
            ordered = ws.library.sessions.filter(\.archived).map { item in
                let project = projects[item.pid]
                return Row(
                    id: item.id, title: item.title, project: labels[item.pid] ?? "原项目不可用",
                    agent: item.options.agent, path: project?.path, updated: item.updated, draft: !item.draft.isBlank)
            }.sorted { $0.updated > $1.updated }
            sessions = ws.library.sessions
            folders = ws.library.projects
            last = nil
        }
        if let last, last.query == query { return last.results }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        var matches = ordered
        if !terms.isEmpty {
            matches = ordered.filter { row in
                terms.allSatisfy { term in
                    row.title.localizedStandardContains(term) || row.project.localizedStandardContains(term)
                        || row.path?.localizedStandardContains(term) == true
                }
            }
        }
        let results = Results(total: ordered.count, rows: matches)
        last = (query, results)
        return results
    }
}

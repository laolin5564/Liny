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
        HStack(spacing: 15) {
            Image(systemName: ws.library.claudeTarget == "" ? "desktopcomputer" : "network").font(.system(size: 31, weight: .light)).foregroundStyle(Ink.muted)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Text("Claude Code · " + ClaudeLocation.label(ws.library.claudeTarget)).font(.system(size: 15, weight: .semibold))
                    StatusDot(color: ws.device.ready ? Ink.green : Ink.amber)
                    Text(ws.checking ? "检查中" : ws.device.title).foregroundStyle(Ink.muted)
                }
                if ws.device.auth && !ws.device.version.isEmpty {
                    Text("\(ws.device.subscription) · Claude Code \(ws.device.version)").font(.system(size: 12))
                        .foregroundStyle(Ink.muted)
                } else {
                    Text(ws.device.message).font(.system(size: 12)).foregroundStyle(Ink.muted)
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
            }.disabled(ws.checking).buttonStyle(SoftStyle())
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
                Picker("", selection: $ws.library.appearance) {
                    Text("跟随系统").tag("system")
                    Text("浅色").tag("light")
                    Text("深色").tag("dark")
                }.labelsHidden().pickerStyle(.segmented).frame(width: 224)
            }
            Group {
                Toggle("显示已完成的工具步骤", isOn: $ws.library.showTools)
                Toggle("在回复下方显示输出用量", isOn: $ws.library.showUsage)
                Toggle("在后台任务完成时通知我", isOn: $ws.library.notifications)
                    .onChange(of: ws.library.notifications) { _, newValue in
                        if newValue { Alerts.shared.request { allowed in refused = !allowed } }
                    }
                Toggle("主持人提出分工后直接开始协作", isOn: Binding(
                    get: { ws.library.autoTeam == true }, set: { ws.library.autoTeam = $0 ? true : nil }))
                    .help("只对你之后发出的消息生效，每条消息最多自动开始一轮。关闭时由你在分工卡片上确认。")
            }.toggleStyle(.switch).controlSize(.small)
            if refused {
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
            Text("Liny \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                .font(.system(size: 11)).foregroundStyle(Ink.hint)
        }
    }
}

private struct SidebarSettings: View {
    @EnvironmentObject var ws: Workspace

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("在侧栏显示").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("恢复默认布局") { ws.library.hiddenTools = nil }.buttonStyle(SoftStyle())
            }
            HStack(alignment: .top, spacing: 36) {
                section("任务", [.inbox, .board, .routines, .team])
                section("工作区", [.discovery, .actions, .files, .browser, .trees, .usage])
                section("设置", [.bots, .phone, .tools])
            }
            DividerLine()
            Toggle("紧凑显示会话列表", isOn: $ws.library.compact).toggleStyle(.switch).controlSize(.small)
        }
    }

    private func section(_ title: String, _ tools: [SidebarTool]) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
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
}

struct SheetTop: View {
    let title: String
    var subtitle: String = ""
    var dismiss: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 17, weight: .semibold))
            if !subtitle.isEmpty { Text(subtitle).foregroundStyle(Ink.muted).font(.system(size: 12)) }
            Spacer()
            Button("完成", action: dismiss).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
        }.padding(.horizontal, 22).padding(.vertical, 15)
        DividerLine()
    }
}

struct ArchiveBrowser: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) var dismiss
    var rows: [Conversation] { ws.library.sessions.filter(\.archived).sorted { $0.updated > $1.updated } }
    var body: some View {
        VStack(spacing: 0) {
            SheetTop(title: "已归档", subtitle: "\(rows.count) 条对话", dismiss: { dismiss() })
            if rows.isEmpty {
                ContentUnavailableView("暂无已归档的对话", systemImage: "archivebox", description: Text("将鼠标移到侧栏的对话上，点击右侧的归档按钮。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(rows) { item in
                            HStack(spacing: 6) {
                                Button {
                                    ws.select(item.id)
                                    dismiss()
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(item.title).lineLimit(1)
                                            Text((ws.project(item.pid)?.name ?? "") + "  ·  " + item.updated.relativeLabel)
                                                .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                                        }
                                        Spacer()
                                        Text("恢复").foregroundStyle(Ink.accent)
                                    }.padding(10)
                                }
                                Button(role: .destructive) {
                                    ws.deleteConversation(item.id)
                                } label: {
                                    Image(systemName: "trash").foregroundStyle(Ink.muted).frame(width: 30, height: 30)
                                }
                                .help("删除对话").accessibilityLabel("删除对话")
                            }.buttonStyle(HoverStyle())
                        }
                    }.padding(12)
                }
            }
        }.frame(width: 520, height: 440).background(Ink.canvas)
    }
}

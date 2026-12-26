import AppKit
import SwiftUI

enum ShortcutCategory: String, CaseIterable, Identifiable, Sendable {
    case composer = "输入与编辑"
    case conversation = "对话与导航"
    case workspace = "工作区与面板"
    case settings = "模型与设置"
    case sheets = "弹窗与检索"

    var id: Self { self }

    var icon: String {
        switch self {
        case .composer: return "text.cursor"
        case .conversation: return "bubble.left.and.bubble.right"
        case .workspace: return "square.grid.2x2"
        case .settings: return "slider.horizontal.3"
        case .sheets: return "magnifyingglass"
        }
    }
}

enum ShortcutAction: Equatable, Sendable {
    case newConversation
    case scratchConversation
    case openProject
    case addAttachment
    case focusComposer
    case searchConversations
    case previousConversation
    case nextConversation
    case prepareTeam
    case tasksInbox
    case routines
    case reconnect
    case toggleSidebar
    case toggleInspector
    case quickOpen
    case quickActions
    case projectMemory
    case toggleWeb
    case gitWorktrees
    case taskBoard
    case usageSummary
    case discovery
    case reopenTab
    case settings(SettingsPage)
}

struct ShortcutItem: Identifiable, Equatable, Sendable {
    let id: String
    let category: ShortcutCategory
    let title: String
    let detail: String
    let keys: [String]
    let keywords: [String]
    let action: ShortcutAction?

    init(
        id: String, category: ShortcutCategory, title: String, detail: String, keys: [String],
        keywords: [String] = [], action: ShortcutAction? = nil
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.detail = detail
        self.keys = keys
        self.keywords = keywords
        self.action = action
    }

    var keyText: String { keys.joined(separator: " ") }
}

enum ShortcutCatalog {
    static func items(claudeEnabled: Bool = true) -> [ShortcutItem] {
        [
            // 输入与编辑
            ShortcutItem(
                id: "composer.send", category: .composer,
                title: "发送消息 / 引导任务",
                detail: "发送当前草稿；任务执行中回车可立即引导当前任务",
                keys: ["↩"],
                keywords: ["send", "enter", "return", "steer", "发送", "提交", "引导"]
            ),
            ShortcutItem(
                id: "composer.newline", category: .composer,
                title: "输入换行",
                detail: "在输入框中插入新行，不影响中文输入法选词",
                keys: ["⇧", "↩"],
                keywords: ["newline", "shift", "option", "alt", "⌥↩", "回车", "换行", "多行"]
            ),
            ShortcutItem(
                id: "composer.queue", category: .composer,
                title: "加入发送队列",
                detail: "当前任务执行中按顺序排队发送，不打断进行中的任务",
                keys: ["⌘", "↩"],
                keywords: ["queue", "cmd+enter", "command+return", "排队", "队列"]
            ),
            ShortcutItem(
                id: "composer.reference", category: .composer,
                title: "引用历史内容",
                detail: "在输入框开头或空白后输入 @，引用会话、回答、成员答复、变更或验收",
                keys: ["@"],
                keywords: ["at", "ref", "reference", "citation", "引用", "会话", "回答", "变更", "验收"]
            ),
            ShortcutItem(
                id: "composer.focus", category: .composer,
                title: "回到输入框",
                detail: "将键盘焦点快速切回当前对话的输入框",
                keys: ["⌘", "L"],
                keywords: ["focus", "input", "editor", "输入框", "焦点"],
                action: .focusComposer
            ),
            ShortcutItem(
                id: "composer.attach", category: .composer,
                title: "添加图片或文件",
                detail: "选择本机文件或图片加入草稿（也可直接 ⌘V 粘贴或拖入）",
                keys: ["⇧", "⌘", "O"],
                keywords: ["attach", "file", "image", "upload", "附件", "图片", "文件", "截图"],
                action: .addAttachment
            ),
            ShortcutItem(
                id: "composer.stop", category: .composer,
                title: "停止当前任务",
                detail: "中止当前正在执行的任务或子任务",
                keys: ["⌘", "."],
                keywords: ["stop", "cancel", "abort", "停止", "取消", "中断"]
            ),

            // 对话与导航
            ShortcutItem(
                id: "chat.new", category: .conversation,
                title: "新对话",
                detail: "在当前项目中新建一条对话",
                keys: ["⌘", "N"],
                keywords: ["new", "chat", "conversation", "新建", "对话"],
                action: .newConversation
            ),
            ShortcutItem(
                id: "chat.scratch", category: .conversation,
                title: "自由对话",
                detail: "开启不绑定项目文件夹的临时自由对话",
                keys: ["⇧", "⌘", "N"],
                keywords: ["scratch", "free", "chat", "自由", "临时"],
                action: .scratchConversation
            ),
            ShortcutItem(
                id: "chat.openProject", category: .conversation,
                title: "打开项目",
                detail: "选择本地项目文件夹加入侧栏并开始工作",
                keys: ["⌘", "O"],
                keywords: ["open", "folder", "project", "打开", "项目", "目录"],
                action: .openProject
            ),
            ShortcutItem(
                id: "chat.search", category: .conversation,
                title: "搜索对话",
                detail: "打开侧栏并聚焦搜索框，按标题、项目或消息内容检索",
                keys: ["⌘", "K"],
                keywords: ["search", "find", "sidebar", "搜索", "查找", "对话"],
                action: .searchConversations
            ),
            ShortcutItem(
                id: "chat.previous", category: .conversation,
                title: "上一个对话",
                detail: "按侧栏顺序切换到上一条对话",
                keys: ["⇧", "⌘", "["],
                keywords: ["prev", "previous", "switch", "上一个", "切换"],
                action: .previousConversation
            ),
            ShortcutItem(
                id: "chat.next", category: .conversation,
                title: "下一个对话",
                detail: "按侧栏顺序切换到下一条对话",
                keys: ["⇧", "⌘", "]"],
                keywords: ["next", "switch", "下一个", "切换"],
                action: .nextConversation
            ),
            ShortcutItem(
                id: "chat.reopenTab", category: .conversation,
                title: "恢复刚关闭的标签",
                detail: "重新打开最近一次关闭的对话标签页",
                keys: ["⌥", "⌘", "T"],
                keywords: ["tab", "reopen", "restore", "标签", "恢复"],
                action: .reopenTab
            ),
            ShortcutItem(
                id: "chat.team", category: .conversation,
                title: "多人协作",
                detail: "创建多智能体独立对话组，支持并行、汇总与竞赛",
                keys: ["⇧", "⌘", "T"],
                keywords: ["team", "collab", "multi", "多人", "协作", "团队", "竞赛"],
                action: .prepareTeam
            ),
            ShortcutItem(
                id: "chat.inbox", category: .conversation,
                title: "任务收件箱",
                detail: "集中查看所有进行中、已完成和待处理的任务",
                keys: ["⌘", "J"],
                keywords: ["inbox", "tasks", "收件箱", "任务"],
                action: .tasksInbox
            ),
            ShortcutItem(
                id: "chat.routines", category: .conversation,
                title: "定时任务",
                detail: "查看与管理按计划自动执行的定时任务",
                keys: ["⇧", "⌘", "J"],
                keywords: ["routine", "schedule", "cron", "定时", "计划"],
                action: .routines
            ),
            ShortcutItem(
                id: "chat.reconnect", category: .conversation,
                title: claudeEnabled ? "刷新模型连接" : "刷新智能体连接",
                detail: "重新检查连接状态与可用模型列表",
                keys: ["⇧", "⌘", "R"],
                keywords: ["reconnect", "refresh", "connect", "mini", "重连", "刷新", "连接"],
                action: .reconnect
            ),

            // 工作区与面板
            ShortcutItem(
                id: "workspace.sidebar", category: .workspace,
                title: "显示或隐藏侧栏",
                detail: "切换左侧项目与对话列表栏，窄窗口下腾出阅读空间",
                keys: ["⌘", "B"],
                keywords: ["sidebar", "toggle", "侧栏", "边栏", "窄窗口"],
                action: .toggleSidebar
            ),
            ShortcutItem(
                id: "workspace.diff", category: .workspace,
                title: "查看或隐藏文件差异",
                detail: "切换右侧代码变更与差异审查面板",
                keys: ["⇧", "⌘", "D"],
                keywords: ["diff", "changes", "inspector", "review", "差异", "变更", "审查"],
                action: .toggleInspector
            ),
            ShortcutItem(
                id: "workspace.quickOpen", category: .workspace,
                title: "快速打开文件",
                detail: "按文件名或路径快速预览源码，支持 路径:行号 跳转并引用",
                keys: ["⌘", "P"],
                keywords: ["quickopen", "file", "source", "文件", "源码", "跳转"],
                action: .quickOpen
            ),
            ShortcutItem(
                id: "workspace.quickActions", category: .workspace,
                title: "快捷操作",
                detail: "管理与插入常用提示词，或在项目终端运行常用命令",
                keys: ["⇧", "⌘", "P"],
                keywords: ["actions", "prompt", "command", "snippet", "快捷操作", "提示词", "命令"],
                action: .quickActions
            ),
            ShortcutItem(
                id: "workspace.memory", category: .workspace,
                title: "项目记忆",
                detail: "查看和编辑跨模型共享的项目约定与个人偏好",
                keys: ["⇧", "⌘", "I"],
                keywords: ["memory", "note", "rule", "记忆", "约定", "偏好"],
                action: .projectMemory
            ),
            ShortcutItem(
                id: "workspace.web", category: .workspace,
                title: "网页预览与批注",
                detail: "打开或关闭内置网页预览面板，支持页面元素批注",
                keys: ["⇧", "⌘", "E"],
                keywords: ["web", "browser", "preview", "网页", "预览", "批注"],
                action: .toggleWeb
            ),
            ShortcutItem(
                id: "workspace.worktrees", category: .workspace,
                title: "Git 工作树",
                detail: "查看与切换当前项目的 Git Worktree",
                keys: ["⇧", "⌘", "G"],
                keywords: ["git", "worktree", "branch", "工作树", "分支"],
                action: .gitWorktrees
            ),
            ShortcutItem(
                id: "workspace.board", category: .workspace,
                title: "任务看板",
                detail: "按状态分栏查看项目内的任务与进展",
                keys: ["⇧", "⌘", "K"],
                keywords: ["board", "kanban", "看板", "进展"],
                action: .taskBoard
            ),
            ShortcutItem(
                id: "workspace.usage", category: .workspace,
                title: "用量统计与额度",
                detail: "查看各智能体的 Token 消耗与订阅额度详情",
                keys: ["⇧", "⌘", "U"],
                keywords: ["usage", "quota", "token", "用量", "统计", "额度"],
                action: .usageSummary
            ),
            ShortcutItem(
                id: "workspace.discovery", category: .workspace,
                title: "导入已有会话与项目",
                detail: "扫描并导入本机 Claude、Codex、Antigravity 的历史会话",
                keys: ["⌥", "⌘", "O"],
                keywords: ["discovery", "import", "history", "导入", "历史", "发现"],
                action: .discovery
            ),

            // 模型与设置
            ShortcutItem(
                id: "settings.shortcuts", category: .settings,
                title: "打开快捷键速查",
                detail: "随时查看并搜索全部快捷键",
                keys: ["⌘", "/"],
                keywords: ["shortcut", "help", "keymap", "cheat", "快捷键", "速查", "帮助"]
            ),
            ShortcutItem(
                id: "settings.claudeModels", category: .settings,
                title: "切换 Claude 快捷模型",
                detail: "在 Opus、Fable、Sonnet、Haiku 之间快速切换（需启用 Claude）",
                keys: ["⌘", "1–4"],
                keywords: ["model", "claude", "opus", "fable", "sonnet", "haiku", "模型", "切换"]
            ),
            ShortcutItem(
                id: "settings.general", category: .settings,
                title: "通用设置",
                detail: "配置新对话默认值、深浅外观、通知与本地记录",
                keys: ["⌘", ","],
                keywords: ["settings", "preferences", "appearance", "dark", "设置", "外观", "深色"],
                action: .settings(.general)
            ),
            ShortcutItem(
                id: "settings.agents", category: .settings,
                title: "智能体设置",
                detail: "检测官方账号、切换 Claude 主机、添加或编辑模型 API",
                keys: ["⌥", "⌘", "A"],
                keywords: ["agent", "provider", "api", "deepseek", "智能体", "连接"],
                action: .settings(.agents)
            ),
            ShortcutItem(
                id: "settings.bots", category: .settings,
                title: "我的 Bot",
                detail: "新建和编辑带有固定分工与长期备注的 Bot",
                keys: ["⌥", "⌘", "B"],
                keywords: ["bot", "role", "preset", "角色", "长期备注"],
                action: .settings(.bots)
            ),
            ShortcutItem(
                id: "settings.phone", category: .settings,
                title: "手机控制",
                detail: "设置局域网或中继连接，管理已配对设备",
                keys: ["⇧", "⌘", "M"],
                keywords: ["phone", "mobile", "qr", "手机", "配对", "扫码"],
                action: .settings(.phone)
            ),
            ShortcutItem(
                id: "settings.tools", category: .settings,
                title: "电脑与 MCP 工具",
                detail: "管理本机屏幕、浏览器及外部 MCP 服务权限",
                keys: ["⌥", "⌘", "M"],
                keywords: ["mcp", "tool", "computer", "工具", "电脑"],
                action: .settings(.tools)
            ),

            // 弹窗与检索
            ShortcutItem(
                id: "sheet.navigate", category: .sheets,
                title: "上下选择列表项",
                detail: "在引用选择、快速打开、快捷操作列表中移动高亮项",
                keys: ["↑", "↓"],
                keywords: ["up", "down", "arrow", "list", "列表", "选择", "预览"]
            ),
            ShortcutItem(
                id: "sheet.refFilter", category: .sheets,
                title: "切换引用来源类型",
                detail: "在引用选择弹窗中按全部、会话、回答、成员答复、变更、验收、导入会话筛选",
                keys: ["⌘", "1–7"],
                keywords: ["filter", "reference", "引用", "筛选", "类型"]
            ),
            ShortcutItem(
                id: "sheet.confirm", category: .sheets,
                title: "确认弹窗提交",
                detail: "在引用选择、快速打开、快捷操作、多人协作中确认并执行",
                keys: ["⌘", "↩"],
                keywords: ["confirm", "submit", "done", "确认", "完成", "插入"]
            ),
            ShortcutItem(
                id: "sheet.save", category: .sheets,
                title: "保存编辑表单",
                detail: "在项目记忆、Bot、定时任务、快捷操作、工具配置中保存修改",
                keys: ["⌘", "S"],
                keywords: ["save", "保存", "表单"]
            ),
            ShortcutItem(
                id: "sheet.findSource", category: .sheets,
                title: "源码内查找",
                detail: "在差异面板或源码预览中搜索文本",
                keys: ["⌘", "F"],
                keywords: ["find", "source", "code", "查找", "源码"]
            ),
            ShortcutItem(
                id: "sheet.refreshDiscovery", category: .sheets,
                title: "刷新历史扫描",
                detail: "在「已有会话与项目」面板中重新扫描本地会话",
                keys: ["⌘", "R"],
                keywords: ["refresh", "rescan", "刷新", "扫描"]
            ),
            ShortcutItem(
                id: "sheet.dismiss", category: .sheets,
                title: "关闭弹窗或退出搜索",
                detail: "关闭当前弹窗、清空检索焦点或取消编辑",
                keys: ["Esc"],
                keywords: ["esc", "escape", "close", "cancel", "关闭", "取消", "退出"]
            ),
        ]
    }

    static func normalizeKeyQuery(_ text: String) -> String {
        var value = text.lowercased()
        let replacements: [(String, String)] = [
            ("command", "⌘"), ("cmd", "⌘"),
            ("shift", "⇧"),
            ("option", "⌥"), ("opt", "⌥"), ("alt", "⌥"),
            ("control", "⌃"), ("ctrl", "⌃"),
            ("return", "↩"), ("enter", "↩"),
            ("escape", "esc"),
            ("+", ""), (" ", ""),
        ]
        for (source, target) in replacements {
            value = value.replacingOccurrences(of: source, with: target)
        }
        return value
    }

    static func search(
        query: String, category: ShortcutCategory? = nil, claudeEnabled: Bool = true
    ) -> [ShortcutItem] {
        let base = items(claudeEnabled: claudeEnabled).filter { category == nil || $0.category == category }
        let terms = query.trimmed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard !terms.isEmpty else { return base }
        return base.filter { item in
            let compactKeys = item.keys.joined().lowercased()
            let haystack = [item.title, item.detail, item.category.rawValue, item.keyText] + item.keywords
            return terms.allSatisfy { term in
                if haystack.contains(where: { $0.localizedCaseInsensitiveContains(term) }) { return true }
                let normalized = normalizeKeyQuery(term)
                return !normalized.isEmpty && compactKeys.contains(normalized)
            }
        }
    }

    static func grouped(
        query: String, category: ShortcutCategory? = nil, claudeEnabled: Bool = true
    ) -> [(category: ShortcutCategory, items: [ShortcutItem])] {
        let found = search(query: query, category: category, claudeEnabled: claudeEnabled)
        let buckets = Dictionary(grouping: found, by: \.category)
        return ShortcutCategory.allCases.compactMap { group in
            guard let rows = buckets[group], !rows.isEmpty else { return nil }
            return (group, rows)
        }
    }
}

struct ShortcutSheet: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var category: ShortcutCategory?
    @FocusState private var searching: Bool

    private var groups: [(category: ShortcutCategory, items: [ShortcutItem])] {
        ShortcutCatalog.grouped(query: query, category: category, claudeEnabled: ws.isEnabled("claude"))
    }

    private var totalCount: Int {
        groups.reduce(0) { $0 + $1.items.count }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchAndFilters
            DividerLine()
            content
            DividerLine()
            footer
        }
        .frame(width: 680, height: 504)
        .background(Ink.canvas)
        .foregroundStyle(Ink.text)
        .tint(Ink.accent)
        .onAppear {
            DispatchQueue.main.async { searching = true }
        }
        .accessibilityIdentifier("shortcutSheet")
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("快捷键速查").font(.system(size: 17, weight: .semibold))
                Text("按 ⌘/ 随时打开，支持按功能名称、说明或按键搜索")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            Spacer(minLength: 8)
            Button("完成") { dismiss() }
                .buttonStyle(SoftStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("shortcutSheet.close")
        }
        .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 12)
    }

    private var searchAndFilters: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(Ink.muted)
                    .accessibilityHidden(true)
                TextField("搜索快捷键，例如 侧栏、差异、引用、⌘P 或 ⇧⌘T", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused($searching)
                    .accessibilityIdentifier("shortcutSheet.search")
                    .onExitCommand {
                        if query.isEmpty { dismiss() } else { query = "" }
                    }
                if !query.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 20) { query = "" }
                }
            }
            .padding(.horizontal, 10).frame(height: 34)
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(searching ? Ink.accent.opacity(0.6) : Ink.rim)
            )
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    categoryButton(nil, title: "全部", icon: "square.grid.2x2")
                    ForEach(ShortcutCategory.allCases) { item in
                        categoryButton(item, title: item.rawValue, icon: item.icon)
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
        }
        .padding(.horizontal, 20).padding(.bottom, 12)
    }

    private func categoryButton(_ value: ShortcutCategory?, title: String, icon: String) -> some View {
        let selected = category == value
        return Button {
            category = value
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 11))
                Text(title).font(.system(size: 12, weight: selected ? .semibold : .regular))
            }
            .foregroundStyle(selected ? Ink.accent : Ink.muted)
            .padding(.horizontal, 9).frame(height: 26)
            .background(selected ? Ink.accent.opacity(0.11) : Ink.flat, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? Ink.accent.opacity(0.35) : Ink.line))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("shortcutSheet.category." + (value?.rawValue ?? "all"))
    }

    @ViewBuilder private var content: some View {
        if groups.isEmpty {
            ContentUnavailableView {
                Label("没有匹配的快捷键", systemImage: "keyboard")
            } description: {
                Text("换个关键词试试，或切换到「全部」分类查看。")
            } actions: {
                Button("清空筛选") {
                    query = ""
                    category = nil
                }.buttonStyle(SoftStyle())
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(groups, id: \.category) { section in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: section.category.icon)
                                    .font(.system(size: 11.5)).foregroundStyle(Ink.accent)
                                Text(section.category.rawValue)
                                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.muted)
                                Text("\(section.items.count)")
                                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.hint)
                            }
                            .padding(.horizontal, 4)
                            VStack(spacing: 0) {
                                ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                                    if index > 0 { DividerLine().padding(.horizontal, 10) }
                                    row(item)
                                }
                            }
                            .background(Ink.input, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(Ink.line)
                            )
                        }
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func row(_ item: ShortcutItem) -> some View {
        let body = HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text)
                Text(item.detail).font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                ForEach(Array(item.keys.enumerated()), id: \.offset) { _, cap in
                    KeyCap(label: cap)
                }
            }.fixedSize()
        }
        .padding(.horizontal, 12).padding(.vertical, 9)

        if let action = item.action {
            Button {
                run(action)
            } label: {
                body
            }
            .buttonStyle(HoverStyle(radius: 8))
            .help("点击立即执行 · \(item.title)")
            .accessibilityLabel("\(item.title)，\(item.keyText)，\(item.detail)")
            .accessibilityIdentifier("shortcutSheet.row." + item.id)
        } else {
            body
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(item.title)，\(item.keyText)，\(item.detail)")
                .accessibilityIdentifier("shortcutSheet.row." + item.id)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text("共 \(totalCount) 项快捷键").monospacedDigit()
            Spacer(minLength: 4)
            Text("点击可执行项立即打开 · Esc 关闭")
        }
        .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
        .padding(.horizontal, 20).frame(height: 38)
    }

    private func run(_ action: ShortcutAction) {
        dismiss()
        DispatchQueue.main.async {
            switch action {
            case .newConversation: ws.newConversation()
            case .scratchConversation: ws.openScratch()
            case .openProject: ws.chooseProject()
            case .addAttachment: ws.addFiles()
            case .focusComposer: ws.focusID += 1
            case .searchConversations: ws.search()
            case .previousConversation: ws.moveSelection(-1)
            case .nextConversation: ws.moveSelection(1)
            case .prepareTeam: ws.prepareTeam()
            case .tasksInbox: ws.tasksOpen = true
            case .routines: ws.routinesOpen = true
            case .reconnect: ws.connect()
            case .toggleSidebar: ws.sidebarVisible.toggle()
            case .toggleInspector: ws.toggleInspector()
            case .quickOpen: ws.showProjectTool(.files)
            case .quickActions: ws.quickActionsOpen = true
            case .projectMemory: ws.openProjectMemory()
            case .toggleWeb: ws.toggleWeb()
            case .gitWorktrees: ws.showProjectTool(.trees)
            case .taskBoard: ws.boardOpen = true
            case .usageSummary: ws.usageOpen = true
            case .discovery: ws.showDiscovery()
            case .reopenTab: ws.reopenTab()
            case .settings(let page): ws.settingsPage = page
            }
        }
    }
}

private struct KeyCap: View {
    let label: String
    var body: some View {
        Text(label)
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .foregroundStyle(Ink.text)
            .padding(.horizontal, 6)
            .frame(minWidth: 23, minHeight: 22)
            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Ink.rim)
            )
    }
}

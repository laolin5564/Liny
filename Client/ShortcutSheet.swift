import Accessibility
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
    case findInConversation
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
    case switchConversation
    case largeDraft
    case previousTab
    case lastViewedTab
    case nextTab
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
    let searchableText: String
    let keyForms: [String]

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
        searchableText = ([title, detail, category.rawValue, keys.joined(separator: " ")] + keywords)
            .joined(separator: "\n")
        let combinations = [keys.joined()] + keywords.filter { $0.contains("⌥") || $0.contains("+") }
        keyForms = combinations.map { ShortcutCatalog.normalizeKeyQuery($0) }
    }

    // VoiceOver can skip punctuation entirely at the user's preferred verbosity.
    private static let spokenNames = [
        "⌘": "Command", "⌥": "Option", "⌃": "Control", "⇧": "Shift",
        "↩": "回车", "↑": "向上键", "↓": "向下键", "@": "艾特",
        "/": "斜杠", ",": "逗号", ".": "句点", "[": "左方括号", "]": "右方括号",
        "1–4": "1 至 4", "1–7": "1 至 7",
    ]

    var keyText: String {
        if keys == ["↑", "↓"] { return "向上键或向下键" }
        return keys.map { Self.spokenNames[$0] ?? $0 }.joined(separator: " ")
    }
}

enum ShortcutCatalog {
    // Both variants are immutable. A keypress need only normalize the query.
    private static let full = makeItems(claudeEnabled: true)
    private static let standard = makeItems(claudeEnabled: false).filter { $0.id != "settings.claudeModels" }

    static func items(claudeEnabled: Bool = true) -> [ShortcutItem] {
        claudeEnabled ? full : standard
    }

    private static func makeItems(claudeEnabled: Bool) -> [ShortcutItem] {
        [
            // 输入与编辑
            ShortcutItem(
                id: "composer.send", category: .composer,
                title: "发送消息 / 引导任务",
                detail: "发送当前草稿。任务支持引导时，回车可直接补充要求",
                keys: ["↩"],
                keywords: ["send", "enter", "return", "steer", "发送", "提交", "引导"]
            ),
            ShortcutItem(
                id: "composer.newline", category: .composer,
                title: "输入换行",
                detail: "在输入框中插入新行，也可用 ⌥↩",
                keys: ["⇧", "↩"],
                keywords: ["newline", "shift", "option", "alt", "⌥↩", "回车", "换行", "多行"]
            ),
            ShortcutItem(
                id: "composer.queue", category: .composer,
                title: "加入发送队列",
                detail: "任务执行中将草稿排队发送。当前没有运行中的任务时直接发送",
                keys: ["⌘", "↩"],
                keywords: ["queue", "cmd+enter", "command+return", "排队", "队列"]
            ),
            ShortcutItem(
                id: "composer.templates", category: .composer,
                title: "填入提示词或技能",
                detail: "在草稿开头输入 /，用 ↑↓ 选择，Tab 填入，Esc 收起。回车仍发送原文",
                keys: ["/"], keywords: ["prompt", "skill", "slash", "斜杠", "模板", "提示词", "技能"]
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
                detail: "选择本机文件或图片加入草稿，也可以直接拖入输入框",
                keys: ["⇧", "⌘", "O"],
                keywords: ["attach", "file", "image", "upload", "附件", "图片", "文件", "截图"],
                action: .addAttachment
            ),
            ShortcutItem(
                id: "composer.paste", category: .composer,
                title: "粘贴到草稿", detail: "在输入框粘贴文字、截图或复制的文件",
                keys: ["⌘", "V"], keywords: ["paste", "clipboard", "剪贴板", "附件", "图片"]
            ),
            ShortcutItem(
                id: "composer.reply", category: .composer,
                title: "回复待答问题", detail: "在问题卡片的答复框中，把输入的文字发回原对话",
                keys: ["⌘", "↩"], keywords: ["answer", "reply", "提问", "回答"]
            ),
            ShortcutItem(
                id: "composer.largeDraft", category: .composer,
                title: "大窗编辑草稿", detail: "在独立编辑区写长消息，回车换行，修改同步到原草稿",
                keys: ["⌥", "⌘", "L"], keywords: ["draft", "放大", "长文", "草稿"],
                action: .largeDraft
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
                id: "chat.find", category: .conversation,
                title: "查找当前对话",
                detail: "按提问、回答、引导、成员回复或文件名查找，使用上下方向键和回车跳转",
                keys: ["⌘", "F"],
                keywords: ["find", "message", "查找", "本轮", "对话", "文件名"],
                action: .findInConversation
            ),
            ShortcutItem(
                id: "chat.search", category: .conversation,
                title: "搜索对话",
                detail: "在侧栏按标题、项目、消息或改动路径检索。用 ↑↓ 选择，回车打开",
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
                id: "chat.switch", category: .conversation,
                title: "切换对话与草稿", detail: "按项目、标题或草稿内容查找，也能找回已关闭标签里的草稿",
                keys: ["⌥", "⌘", "K"], keywords: ["switch", "未读", "进行中", "已打开"],
                action: .switchConversation
            ),
            ShortcutItem(
                id: "chat.lastViewed", category: .conversation,
                title: "切回上次查看的标签", detail: "在最近查看的两个已打开标签之间来回切换",
                keys: ["⌥", "⌘", "J"], keywords: ["recent", "tab", "上次", "最近", "来回"],
                action: .lastViewedTab
            ),
            ShortcutItem(
                id: "chat.previousTab", category: .conversation,
                title: "上一个标签", detail: "按标签栏顺序向左循环切换",
                keys: ["⌃", "⇧", "Tab"], keywords: ["previous", "tab"], action: .previousTab
            ),
            ShortcutItem(
                id: "chat.nextTab", category: .conversation,
                title: "下一个标签", detail: "按标签栏顺序向右循环切换",
                keys: ["⌃", "Tab"], keywords: ["next", "tab"], action: .nextTab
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
                detail: "为多位成员分配任务，可选并行、汇总、接力、复核或竞赛",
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
                detail: "按项目或来源查找并导入已启用的智能体历史会话",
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
                detail: "1 至 4 依次对应 Opus、Fable、Sonnet、Haiku，可用项见「模型」菜单",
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
                detail: "在速查、引用选择、快速打开和快捷操作中移动高亮项",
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
                id: "sheet.toggleReference", category: .sheets,
                title: "勾选或取消引用", detail: "在引用列表中切换高亮项的选中状态。选好后按 ⌘↩ 完成",
                keys: ["↩"], keywords: ["reference", "多选", "回车"]
            ),
            ShortcutItem(
                id: "sheet.inboxBack", category: .sheets,
                title: "返回收件箱列表", detail: "从「对照结果」返回任务列表",
                keys: ["⌘", "["], keywords: ["inbox", "back", "比较"]
            ),
            ShortcutItem(
                id: "sheet.previousOverlap", category: .sheets,
                title: "上一个重叠文件", detail: "在收件箱对照结果中循环查看多个任务共同改动的文件",
                keys: ["⌥", "⌘", "↑"], keywords: ["inbox", "previous", "对比"]
            ),
            ShortcutItem(
                id: "sheet.nextOverlap", category: .sheets,
                title: "下一个重叠文件", detail: "在收件箱对照结果中循环查看多个任务共同改动的文件",
                keys: ["⌥", "⌘", "↓"], keywords: ["inbox", "next", "对比"]
            ),
            ShortcutItem(
                id: "sheet.confirm", category: .sheets,
                title: "确认弹窗提交",
                detail: "确认引用或协作，在快捷操作中把选中内容插入草稿",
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
                id: "sheet.replaceDraft", category: .sheets,
                title: "查找与替换草稿内容", detail: "在大窗编辑草稿时，打开查找与替换栏",
                keys: ["⌘", "F"], keywords: ["find", "replace", "draft"]
            ),
            ShortcutItem(
                id: "sheet.findSource", category: .sheets,
                title: "源码内查找",
                detail: "在差异或源码预览中搜索文本，大文件仅查找当前页",
                keys: ["⌘", "F"],
                keywords: ["find", "source", "code", "查找", "源码"]
            ),
            ShortcutItem(
                id: "sheet.nextSourceMatch", category: .sheets,
                title: "下一个匹配项", detail: "在源码预览中跳到下一处匹配的文本",
                keys: ["⌘", "G"], keywords: ["next", "match", "查找"]
            ),
            ShortcutItem(
                id: "sheet.previousSourceMatch", category: .sheets,
                title: "上一个匹配项", detail: "在源码预览中跳到上一处匹配的文本",
                keys: ["⇧", "⌘", "G"], keywords: ["previous", "match", "查找"]
            ),
            ShortcutItem(
                id: "sheet.quoteSource", category: .sheets,
                title: "引用源码到草稿",
                detail: "快速打开文件后，引用选中的代码。未选中时引用光标所在行",
                keys: ["⌘", "↩"],
                keywords: ["quote", "source", "代码", "引用", "行号"]
            ),
            ShortcutItem(
                id: "sheet.focusPath", category: .sheets,
                title: "回到文件搜索框", detail: "在快速打开中重新输入文件名、路径或目标行号",
                keys: ["⌘", "L"], keywords: ["path", "file", "跳转"]
            ),
            ShortcutItem(
                id: "sheet.focusSearch", category: .sheets,
                title: "回到面板搜索框",
                detail: "在速查、对话查找、归档、快捷操作、引用、工作树、定时任务、收件箱、看板和项目记忆中聚焦搜索框",
                keys: ["⌘", "F"],
                keywords: ["filter", "search", "筛选"]
            ),
            ShortcutItem(
                id: "sheet.newAction", category: .sheets,
                title: "新建快捷操作", detail: "在快捷操作列表中新建提示词或终端命令",
                keys: ["⌥", "⌘", "N"], keywords: ["snippet", "action"]
            ),
            ShortcutItem(
                id: "sheet.editAction", category: .sheets,
                title: "编辑快捷操作", detail: "在快捷操作中修改选中的提示词或命令",
                keys: ["⌥", "⌘", "E"], keywords: ["edit", "action"]
            ),
            ShortcutItem(
                id: "sheet.copyAction", category: .sheets,
                title: "复制快捷操作", detail: "复制快捷操作全文，或在对话查找中复制完整消息或文件路径",
                keys: ["⇧", "⌘", "C"], keywords: ["copy", "action"]
            ),
            ShortcutItem(
                id: "sheet.refreshDiscovery", category: .sheets,
                title: "刷新当前列表",
                detail: "刷新对话查找、快速打开、快捷操作、Git 工作树或已有会话与项目的列表",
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
        var value = text.folding(options: .widthInsensitive, locale: nil).lowercased()
        let replacements: [(String, String)] = [
            ("command", "⌘"), ("cmd", "⌘"),
            ("shift", "⇧"),
            ("option", "⌥"), ("opt", "⌥"), ("alt", "⌥"),
            ("control", "⌃"), ("ctrl", "⌃"),
            ("return", "↩"), ("enter", "↩"), ("回车", "↩"),
            ("escape", "esc"), ("tab", "⇥"),
            ("+", ""), (" ", ""),
        ]
        for (source, target) in replacements {
            value = value.replacingOccurrences(of: source, with: target)
        }
        // The same Mac chord is commonly written as cmd+shift+p, ⇧⌘P or ⌘⇧P.
        let modifiers = "⌃⌥⇧⌘"
        let ordered = String(modifiers.filter { value.contains($0) })
        let key = String(value.filter { !modifiers.contains($0) })
        switch key {
        case "up", "uparrow", "arrowup", "上箭头", "向上键": return ordered + "↑"
        case "down", "downarrow", "arrowdown", "下箭头", "向下键": return ordered + "↓"
        case "。", "句点": return ordered + "."
        case "逗号": return ordered + ","
        case "斜杠": return ordered + "/"
        case "【", "左方括号": return ordered + "["
        case "】", "右方括号": return ordered + "]"
        default: return ordered + key
        }
    }

    private struct Term {
        let word: String
        let normalized: String
        let key: Character?

        init(_ word: String) {
            self.word = word
            let normalized = ShortcutCatalog.normalizeKeyQuery(word)
            self.normalized = normalized
            let suffix = normalized.drop(while: { "⌃⌥⇧⌘".contains($0) })
            key = suffix.count == 1 && normalized.count > 1 ? suffix.first : nil
        }

        var isModifier: Bool {
            !normalized.isEmpty && normalized.allSatisfy { "⌃⌥⇧⌘".contains($0) }
        }

        static func split(_ text: String) -> [Term] {
            let parts = text.split(whereSeparator: \.isWhitespace).map { Term(String($0)) }
            var terms: [Term] = []
            var modifiers = ""
            for part in parts {
                if part.isModifier {
                    modifiers += part.normalized
                    continue
                }
                if !modifiers.isEmpty {
                    if part.word == "+" || part.word == "＋" { continue }
                    let chord = Term(modifiers + part.normalized)
                    if chord.key != nil {
                        terms.append(chord)
                        modifiers = ""
                        continue
                    }
                    terms.append(Term(modifiers))
                    modifiers = ""
                }
                terms.append(part)
            }
            if !modifiers.isEmpty { terms.append(Term(modifiers)) }
            return terms
        }

        func matches(_ item: ShortcutItem) -> Bool {
            if let key {
                // A complete chord must match all modifiers, even inside a longer query.
                return item.keyForms.contains { form in
                    if form == normalized { return true }
                    guard let digit = key.wholeNumberValue, digit > 0, let end = form.last?.wholeNumberValue,
                        form.hasSuffix("1–\(end)")
                    else { return false }
                    return digit <= end && form.dropLast(3) == normalized.dropLast()
                }
            }
            return item.searchableText.localizedStandardContains(word)
                || (!normalized.isEmpty && item.keyForms.contains { $0.contains(normalized) })
        }
    }

    static func search(
        query: String, category: ShortcutCategory? = nil, claudeEnabled: Bool = true
    ) -> [ShortcutItem] {
        let base = items(claudeEnabled: claudeEnabled).filter { category == nil || $0.category == category }
        let text = query.trimmed
        guard !text.isEmpty else { return base }
        let whole = Term(text)
        if whole.key != nil || !text.contains(where: \.isWhitespace) { return base.filter(whole.matches) }
        let terms = Term.split(text)
        return base.filter { item in terms.allSatisfy { $0.matches(item) } }
    }

    /// A title or keyword takes precedence over a passing mention in another command's description.
    static func preferred(in items: [ShortcutItem], query: String) -> ShortcutItem? {
        let text = query.trimmed
        guard !text.isEmpty, items.count > 1 else { return items.first }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        return items.first { $0.title.localizedCaseInsensitiveCompare(text) == .orderedSame }
            ?? items.first { item in
                item.keywords.contains { $0.localizedCaseInsensitiveCompare(text) == .orderedSame }
            }
            ?? items.first { item in words.allSatisfy { item.title.localizedStandardContains($0) } }
            ?? items.first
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
    @Environment(\.workspacePanel) private var panel
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var category: ShortcutCategory?
    @State private var selectedID: String?
    @State private var focusRequest = 0
    @State private var cache = ResultCache()

    private struct Results {
        let groups: [(category: ShortcutCategory, items: [ShortcutItem])]
        let items: [ShortcutItem]
        var selected: ShortcutItem?

        init(query: String, category: ShortcutCategory?, claude: Bool) {
            var groups = ShortcutCatalog.grouped(query: query, category: category, claudeEnabled: claude)
            if !query.isEmpty,
                let best = ShortcutCatalog.preferred(in: groups.flatMap(\.items), query: query),
                let section = groups.firstIndex(where: { $0.category == best.category }),
                let row = groups[section].items.firstIndex(where: { $0.id == best.id })
            {
                var group = groups.remove(at: section)
                group.items.remove(at: row)
                group.items.insert(best, at: 0)
                groups.insert(group, at: 0)
            }
            let rows = groups.flatMap(\.items)
            self.groups = groups
            items = rows
            selected = rows.first
        }
    }

    // Arrow navigation and unrelated conversation updates reuse the last filtered groups.
    private final class ResultCache {
        private var last: (query: String, category: ShortcutCategory?, claude: Bool, results: Results)?

        func resolve(_ query: String, _ category: ShortcutCategory?, claude: Bool, selection: String?) -> Results {
            var rows: Results
            if let last, last.query == query, last.category == category, last.claude == claude {
                rows = last.results
            } else {
                rows = Results(query: query, category: category, claude: claude)
                last = (query, category, claude, rows)
            }
            if let selection, let item = rows.items.first(where: { $0.id == selection }) {
                rows.selected = item
            }
            return rows
        }
    }

    private struct ScrollTarget: Equatable {
        let query: String
        let category: ShortcutCategory?
        let id: String?
    }

    private var results: Results {
        cache.resolve(query, category, claude: ws.isEnabled("claude"), selection: selectedID)
    }

    var body: some View {
        let matches = results
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "keyboard").foregroundStyle(Ink.accent).accessibilityHidden(true)
                Text("快捷键速查").font(.system(size: 16, weight: .semibold))
                Text("⌘/").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(SoftStyle())
                    .accessibilityIdentifier("shortcutSheet.close")
            }.padding(.horizontal, 19).frame(height: 49)
            searchAndFilters
            DividerLine()
            content(matches)
            DividerLine()
            footer(matches)
        }
        .frame(width: 680, height: 504)
        .background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onExitCommand { escape() }
        .accessibilityIdentifier("shortcutSheet")
    }

    private var searchAndFilters: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted).accessibilityHidden(true)
                FileSearchField(
                    text: Binding(
                        get: { query },
                        set: { value in
                            if value != query {
                                query = value
                                selectedID = nil
                            }
                        }),
                    move: move, enter: activate, cancel: escape,
                    placeholder: "搜索功能或组合键，例如「项目记忆」「⌘P」「cmd+回车」",
                    label: "搜索快捷键", focusRequest: focusRequest
                )
                .frame(maxWidth: .infinity).frame(height: 22)
                .accessibilityIdentifier("shortcutSheet.search")
                if !query.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 20) { resetSearch() }
                }
                Button {
                    focusRequest += 1
                } label: {
                    KeyCap(label: "⌘F")
                }
                .buttonStyle(.plain).keyboardShortcut("f")
                .accessibilityLabel("回到搜索框").help("选中搜索词  ⌘F")
            }
            .padding(.horizontal, 10).frame(height: 36)
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Ink.rim))

            Picker(
                "快捷键分类",
                selection: Binding(
                    get: { category },
                    set: { value in
                        category = value
                        selectedID = nil
                        focusRequest += 1
                    })
            ) {
                Text("全部").tag(nil as ShortcutCategory?).accessibilityIdentifier("shortcutSheet.category.all")
                ForEach(ShortcutCategory.allCases) { item in
                    Text(item.rawValue).tag(Optional(item))
                        .accessibilityIdentifier("shortcutSheet.category." + item.rawValue)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
        }
        .padding(.horizontal, 18).padding(.bottom, 12)
    }

    @ViewBuilder private func content(_ matches: Results) -> some View {
        if matches.items.isEmpty {
            ContentUnavailableView {
                Label("没有匹配的快捷键", systemImage: "keyboard")
            } description: {
                Text(category == nil ? "可以输入功能名称，也可以直接输入组合键。" : "可以保留关键词，试试其他分类。")
            } actions: {
                if category != nil {
                    Button("在全部分类中搜索") {
                        category = nil
                        selectedID = nil
                        focusRequest += 1
                    }.buttonStyle(SoftStyle())
                }
                Button("清空搜索") { resetSearch() }.buttonStyle(SoftStyle())
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(matches.groups, id: \.category) { section in
                            HStack(spacing: 6) {
                                Image(systemName: section.category.icon).foregroundStyle(Ink.accent)
                                Text(section.category.rawValue)
                                Text("\(section.items.count)").monospacedDigit()
                            }
                            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Ink.muted)
                            .padding(.horizontal, 9).padding(.top, 10).padding(.bottom, 4).id(section.category)
                            ForEach(section.items) { item in
                                row(item, selected: item.id == matches.selected?.id).id(item.id)
                            }
                        }
                    }.padding(.horizontal, 11).padding(.bottom, 10)
                }
                .onChange(of: ScrollTarget(query: query, category: category, id: matches.selected?.id)) {
                    old, target in
                    guard let id = target.id else { return }
                    if old.query != target.query || old.category != target.category {
                        if let group = matches.groups.first { proxy.scrollTo(group.category, anchor: .top) }
                    } else {
                        proxy.scrollTo(id)
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func row(_ item: ShortcutItem, selected: Bool) -> some View {
        let label = HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.system(size: 13, weight: .medium))
                Text(item.detail).font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                ForEach(Array(item.keys.enumerated()), id: \.offset) { _, cap in
                    KeyCap(label: cap)
                }
            }.fixedSize()
            Image(systemName: selected ? "return" : "arrow.up.forward")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(selected ? Ink.accent : Ink.hint)
                .opacity(item.action == nil ? 0 : 1).frame(width: 14)
        }
        .padding(.horizontal, 11).padding(.vertical, 7)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(item.title)，\(item.keyText)，\(item.detail)")

        if let action = item.action {
            let unavailable = unavailableAction(action)
            Button {
                run(action)
            } label: {
                label
            }
            .buttonStyle(HoverStyle(chosen: selected, radius: 8))
            .disabled(unavailable)
            .help(unavailable ? unavailableHint(action) : item.title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("shortcutSheet.row." + item.id)
        } else {
            label.background(selected ? Ink.selection : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("shortcutSheet.row." + item.id)
        }
    }

    private func footer(_ matches: Results) -> some View {
        HStack(spacing: 10) {
            Text("\(matches.items.count) 项").monospacedDigit()
            if let item = matches.selected {
                Text("↑↓ 选择")
                if let action = item.action, unavailableAction(action) {
                    Text(unavailableHint(action))
                } else if item.action != nil {
                    Text("↩ \(item.title)").foregroundStyle(Ink.accent)
                } else {
                    Text("在对应界面使用此快捷键")
                }
            }
            Spacer(minLength: 4)
            Text(query.isEmpty ? "Esc 关闭" : "Esc 清空搜索")
        }
        .lineLimit(1).font(.system(size: 11.5)).foregroundStyle(Ink.muted)
        .padding(.horizontal, 20).frame(height: 36).background(Ink.flat)
    }

    // Read current state for each command. The field editor may dispatch ↑ / ↓ / ↩ before the next frame.
    private func move(_ delta: Int) {
        let matches = results
        guard let index = matches.items.firstIndex(where: { $0.id == matches.selected?.id }) else { return }
        let next = max(0, min(index + delta, matches.items.count - 1))
        guard next != index else { return }
        let row = matches.items[next]
        selectedID = row.id
        if NSWorkspace.shared.isVoiceOverEnabled {
            AccessibilityNotification.Announcement(
                "\(row.title)，\(row.keyText)，第 \(next + 1) 项，共 \(matches.items.count) 项"
            ).post()
        }
    }

    private func activate() {
        if let action = results.selected?.action { run(action) }
    }

    private func escape() {
        if query.isEmpty { dismiss() } else { resetSearch() }
    }

    private func resetSearch() {
        query = ""
        selectedID = nil
        focusRequest += 1
    }

    private func unavailableHint(_ action: ShortcutAction) -> String {
        action == .reopenTab ? "没有可恢复的标签" : "没有其他可切换的标签"
    }

    private func unavailableAction(_ action: ShortcutAction) -> Bool {
        if action == .lastViewedTab { return ws.previousOpenTab == nil }
        if action == .reopenTab { return ws.lastClosedTab == nil }
        return (action == .previousTab || action == .nextTab) && !ws.canCycleTab
    }

    private func run(_ action: ShortcutAction) {
        guard !unavailableAction(action) else { return }
        dismiss()
        DispatchQueue.main.async {
            switch action {
            case .newConversation: ws.newConversation()
            case .scratchConversation: ws.openScratch()
            case .openProject: ws.chooseProject()
            case .addAttachment: ws.addFiles()
            case .focusComposer: ws.focusID += 1
            case .findInConversation: ws.findOpen = true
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
            case .switchConversation: panel.wrappedValue = .conversations
            case .largeDraft: panel.wrappedValue = .draft(ws.library.selected)
            case .previousTab: ws.cycleTab(-1)
            case .lastViewedTab: ws.returnToPreviousTab()
            case .nextTab: ws.cycleTab(1)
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

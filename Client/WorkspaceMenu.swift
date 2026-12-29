import AppKit
import SwiftUI

enum WorkspacePanel: Identifiable, Hashable {
    case conversations
    case draft(String?)
    var id: Self { self }
}

private struct WorkspacePanelKey: EnvironmentKey {
    static let defaultValue: Binding<WorkspacePanel?> = .constant(nil)
}

extension EnvironmentValues {
    var workspacePanel: Binding<WorkspacePanel?> {
        get { self[WorkspacePanelKey.self] }
        set { self[WorkspacePanelKey.self] = newValue }
    }
}

struct WorkspaceMenuItems: View {
    @Environment(\.workspacePanel) private var panel
    @ObservedObject var ws: Workspace
    var keys = true

    private func item(
        _ title: String, _ icon: String, _ key: KeyEquivalent,
        _ modifiers: EventModifiers = [.command, .shift], action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Label(title, systemImage: icon) }
            .keyboardShortcut(keys ? KeyboardShortcut(key, modifiers: modifiers) : nil)
    }
    var body: some View {
        item("切换对话与草稿…", "rectangle.stack", "k", [.command, .option]) {
            panel.wrappedValue = .conversations
        }
        item("大窗编辑草稿…", "square.and.pencil", "l", [.command, .option]) {
            panel.wrappedValue = .draft(ws.library.selected)
        }
        Divider()
        item("已有会话与项目…", "bubble.left.and.text.bubble.right", "o", [.command, .option]) { ws.showDiscovery() }
        item("快速打开文件…", "doc.text.magnifyingglass", "p", [.command]) { ws.showProjectTool(.files) }
        item("快捷操作…", "bolt", "p") { ws.quickActionsOpen = true }
        item("项目记忆…", "bookmark", "i") { ws.openProjectMemory() }
        item(ws.webOpen ? "关闭网页预览" : "网页预览与批注", "safari", "e") { ws.toggleWeb() }
        item("Git 工作树…", "arrow.triangle.branch", "g") { ws.showProjectTool(.trees) }
        item("多仓库联合工作区…", "square.stack.3d.up", "g", [.command, .option]) { ws.repoWorkspacesOpen = true }
        Divider()
        Button {
            ws.tasksOpen = true
        } label: {
            Label("任务收件箱…", systemImage: "tray")
        }
        item("任务看板…", "rectangle.split.3x1", "k") { ws.boardOpen = true }
        Button { ws.routinesOpen = true } label: { Label("定时任务…", systemImage: "clock.arrow.2.circlepath") }
        item("用量统计…", "chart.bar", "u") { ws.usageOpen = true }
        item("电脑与 MCP 工具…", "desktopcomputer", "m", [.command, .option]) { ws.settingsPage = .tools }
        Divider()
        item("上一个标签", "chevron.left", .tab, [.control, .shift]) { ws.cycleTab(-1) }
            .disabled(!ws.canCycleTab)
        item("下一个标签", "chevron.right", .tab, [.control]) { ws.cycleTab(1) }
            .disabled(!ws.canCycleTab)
        Button {
            ws.returnToPreviousTab()
        } label: {
            Label("切回上次查看的标签", systemImage: "arrow.uturn.left")
        }.disabled(ws.previousOpenTab == nil)
        item("恢复刚关闭的标签", "arrow.uturn.backward", "t", [.command, .option]) { ws.reopenTab() }
            .disabled(ws.lastClosedTab == nil)
        Button { ws.shortcutsOpen = true } label: { Label("快捷键速查…", systemImage: "keyboard") }
        Button("自定义侧栏…") { ws.settingsPage = .sidebar }
    }
}

struct WorkspaceMenu: View {
    @Environment(\.workspacePanel) private var panel
    @ObservedObject var ws: Workspace

    var body: some View {
        HStack(spacing: 5) {
            IconAction("square.and.pencil", "大窗编辑草稿  ⌥⌘L", size: 15) {
                panel.wrappedValue = .draft(ws.library.selected)
            }.accessibilityIdentifier("workspace.editDraft")
            Menu {
                WorkspaceMenuItems(ws: ws, keys: false)
            } label: {
                Image(systemName: "square.grid.2x2").font(.system(size: 15)).frame(width: 24, height: 28)
            }.compactMenu().help("工作区工具").accessibilityLabel("工作区工具")
        }
    }
}

extension Workspace {
    enum ProjectTool { case files, trees }
    func showProjectTool(_ tool: ProjectTool) {
        if currentProject == nil { chooseProject() }
        guard currentProject != nil else { return }
        switch tool {
        case .files: quickOpen = true
        case .trees: worktreesOpen = true
        }
    }
}

enum ConversationScope: String, CaseIterable {
    case all = "全部"
    case tabs = "已打开"
    case drafts = "草稿"
    case unread = "未读"
    case running = "进行中"

    func accepts(_ item: Conversation, open: Bool, listed: Bool, live: Bool) -> Bool {
        guard !item.archived else { return false }
        switch self {
        case .all: return open || listed || !item.draft.isBlank || item.unread || live
        case .tabs: return open
        case .drafts: return !item.draft.isBlank
        case .unread: return item.unread
        case .running: return live
        }
    }

    func includesHome(_ draft: Draft, terms: [String]) -> Bool {
        guard self == .all || self == .drafts, !draft.isBlank else { return false }
        return terms.allSatisfy { "首页草稿".localizedStandardContains($0) || draft.matchesSwitcherTerm($0) }
    }

    static func adjacent<ID: Equatable>(_ ids: [ID], to id: ID?, step: Int, wrap: Bool) -> ID? {
        guard let index = ids.firstIndex(where: { $0 == id }) else {
            return step > 0 ? ids.first : ids.last
        }
        let next = index + step
        if ids.indices.contains(next) { return ids[next] }
        guard wrap else { return nil }
        return step > 0 ? ids.first : ids.last
    }

    static func matches(_ terms: [String], in item: Conversation, project: String) -> Bool {
        terms.allSatisfy { term in
            item.title.localizedStandardContains(term) || project.localizedStandardContains(term)
                || item.draft.matchesSwitcherTerm(term)
        }
    }
}

extension Draft {
    // A closed draft may consist solely of attachments, references or a goal.
    fileprivate func matchesSwitcherTerm(_ term: String) -> Bool {
        if text.localizedStandardContains(term) { return true }
        if attachments.contains(where: { $0.name.localizedStandardContains(term) }) { return true }
        if sessionRefs?.contains(where: { $0.title.localizedStandardContains(term) }) == true { return true }
        if members?.contains(where: { $0.assignment.localizedStandardContains(term) }) == true { return true }
        return goalCommand?.localizedStandardContains(term) == true
    }

    fileprivate var switcherPreview: String {
        let excerpt = String(text.prefix(140)).trimmed
        if !excerpt.isEmpty { return excerpt }
        if let attachment = attachments.first { return "附件 · " + attachment.name }
        if let reference = sessionRefs?.first { return "引用 · " + reference.title }
        if let members, !members.isEmpty { return "\(members.count) 位协作成员" }
        return goalCommand == nil ? "" : "持续目标"
    }
}

@MainActor extension Workspace {
    var canCycleTab: Bool {
        openTabs.count > 1 || (library.selected == nil && !openTabs.isEmpty)
    }

    func cycleTab(_ step: Int) {
        let ids = openTabs.map(\.id)
        guard canCycleTab,
            let id = ConversationScope.adjacent(ids, to: library.selected, step: step, wrap: true)
        else { return }
        select(id)
    }

    func moveTab(_ id: String, by step: Int) {
        let ids = openTabs.map(\.id)
        guard var order = library.tabOrder, ids.contains(id),
            let other = ConversationScope.adjacent(ids, to: id, step: step, wrap: false),
            let from = order.firstIndex(of: id), let to = order.firstIndex(of: other)
        else { return }
        order.swapAt(from, to)
        editTabs { $0.tabOrder = order }
    }
}

struct ConversationSwitcher: View {
    @ObservedObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var scope = ConversationScope.all
    @State private var selection: Target?
    @State private var focusRequest = 0
    @State private var cache = Cache()

    private enum Target: Hashable {
        case home
        case session(String)
    }

    private enum Activity: String {
        case sending = "待发送"
        case queued = "排队中"
        case running = "进行中"
    }

    private struct Row: Identifiable {
        let id: Target
        let title, project, agent: String
        let draft: Draft
        let unread, open: Bool
        let activity: Activity?
    }

    private var current: Target { ws.library.selected.map(Target.session) ?? .home }

    // The library and listed array share storage between updates. A streamed text delta
    // changes neither. Avoid body-text searches until a row, running session or query changes.
    private struct Inputs: Equatable {
        let scope: ConversationScope
        let query: String
        let library: Library
        let listed: [Conversation]
        let running: [String: Activity]
    }

    private final class Cache {
        private var last: (inputs: Inputs, rows: [Row])?

        @MainActor func results(_ ws: Workspace, scope: ConversationScope, query: String) -> [Row] {
            var running = [String: Activity]()
            for turn in ws.active where running[turn.sid] != .running {
                running[turn.sid] = turn.phase == "queued" ? .queued : .running
            }
            let inputs = Inputs(
                scope: scope, query: query, library: ws.library, listed: ws.listedConversations,
                running: running)
            if let last, last.inputs == inputs { return last.rows }
            let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
            let queued = Set(ws.library.pending.lazy.filter { $0.rejection == nil }.map(\.sid))
            let projects = Dictionary(ws.library.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
            var seen = Set<String>()
            var rows: [Row] = []
            if scope.includesHome(ws.library.startDraft, terms: terms) {
                rows.append(
                    Row(
                        id: .home, title: "首页草稿", project: "", agent: ws.library.defaults.agent,
                        draft: ws.library.startDraft, unread: false, open: false, activity: nil))
            }
            func include(_ item: Conversation, open: Bool, listed: Bool) {
                guard seen.insert(item.id).inserted else { return }
                let activity: Activity? = running[item.id] ?? (queued.contains(item.id) ? .sending : nil)
                guard scope.accepts(item, open: open, listed: listed, live: activity != nil) else { return }
                let name = projects[item.pid] ?? ""
                guard ConversationScope.matches(terms, in: item, project: name) else { return }
                rows.append(
                    Row(
                        id: .session(item.id), title: item.title, project: name, agent: item.options.agent,
                        draft: item.draft, unread: item.unread, open: open, activity: activity))
            }
            // Follow the visible tab order first. A closed, unsent draft is absent from the sidebar.
            for item in ws.openTabs { include(item, open: true, listed: false) }
            if scope != .tabs {
                for item in inputs.listed { include(item, open: false, listed: true) }
                for item in ws.library.sessions.reversed() { include(item, open: false, listed: false) }
            }
            last = (inputs, rows)
            return rows
        }
    }

    private var results: [Row] { cache.results(ws, scope: scope, query: query) }

    private func picked(_ rows: [Row]) -> Target? {
        if let selection, rows.contains(where: { $0.id == selection }) { return selection }
        return rows.first?.id
    }

    private func move(_ step: Int) {
        let rows = results
        selection = ConversationScope.adjacent(rows.map(\.id), to: picked(rows), step: step, wrap: true)
    }

    private func open(_ target: Target?) {
        guard let target else { return }
        switch target {
        case .home:
            guard !ws.library.startDraft.isBlank else { return }
            // Home is not a session. Preserve every open tab and its current order.
            ws.revealTurnID = nil
            ws.inspectID = nil
            ws.inspectPath = nil
            ws.diffText = nil
            ws.inspectorVisible = false
            ws.library.selected = nil
            ws.query = ""
            ws.refreshProject()
            ws.focusID += 1
        case .session(let id):
            guard ws.conversation(id)?.archived == false else { return }
            if id == ws.library.selected { ws.focusID += 1 } else { ws.select(id) }
        }
        dismiss()
    }

    var body: some View {
        let rows = results
        let active = picked(rows)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                FileSearchField(
                    text: Binding(
                        get: { query },
                        set: { newValue in
                            query = newValue
                            selection = nil
                        }
                    ),
                    move: move, enter: { open(picked(results)) }, cancel: { dismiss() },
                    placeholder: "搜索对话标题、项目或草稿内容", label: "切换对话与草稿", focusRequest: focusRequest
                ).frame(height: 26)
                if !query.isEmpty {
                    IconAction("xmark.circle.fill", "清除搜索") {
                        query = ""
                        selection = nil
                        focusRequest += 1
                    }
                }
                Button("关闭") { dismiss() }.buttonStyle(SoftStyle())
            }.padding(.horizontal, 18).padding(.vertical, 12)
            HStack {
                Picker("范围", selection: $scope) {
                    ForEach(ConversationScope.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    .onChange(of: scope) { _, _ in
                        selection = nil
                        focusRequest += 1
                    }
                Spacer()
                Text("\(rows.count) 条").monospacedDigit().foregroundStyle(Ink.muted)
            }.padding(.horizontal, 18).padding(.bottom, 12)
            DividerLine()
            if rows.isEmpty {
                VStack(spacing: 12) {
                    Text(query.isEmpty ? "这个范围内没有对话" : "没有匹配的对话").foregroundStyle(Ink.muted)
                    if scope != .all || !query.isEmpty {
                        Button("查看全部对话") {
                            query = ""
                            scope = .all
                            selection = nil
                            focusRequest += 1
                        }.buttonStyle(SoftStyle())
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(rows) { row in
                                result(row, selected: row.id == active).id(row.id)
                            }
                        }.padding(8)
                    }.onChange(of: active, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
            DividerLine()
            HStack {
                Text("↑ ↓  选择     ↩  打开     Esc  关闭")
                Spacer()
                Text("⌃Tab  切换已打开的标签")
            }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 18).frame(height: 36)
        }
        .frame(width: 600, height: 448).background(Ink.canvas)
        .onAppear { selection = current }
        .onExitCommand { dismiss() }
    }

    private func result(_ row: Row, selected: Bool) -> some View {
        let draft = row.draft.switcherPreview
        return Button {
            open(row.id)
        } label: {
            HStack(spacing: 10) {
                AgentGlyph(id: row.agent, size: 17)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if row.unread { StatusDot(color: Ink.accent, size: 6) }
                        Text(row.title).font(.system(size: 13, weight: .medium))
                            .truncationMode(.middle).foregroundStyle(Ink.text)
                        if let activity = row.activity {
                            Text(activity.rawValue).fixedSize()
                                .foregroundStyle(activity == .running ? Ink.green : Ink.muted)
                        }
                        if !row.draft.isBlank && row.id != .home {
                            Text("草稿").fixedSize().foregroundStyle(Ink.accent)
                        }
                    }
                    HStack(spacing: 6) {
                        if !row.project.isEmpty {
                            Text(row.project).truncationMode(.middle)
                                .frame(maxWidth: draft.isEmpty ? nil : 180, alignment: .leading)
                                .layoutPriority(1)
                        }
                        if !draft.isEmpty { Text(draft) }
                    }.foregroundStyle(Ink.muted)
                }
                Spacer(minLength: 8)
                if row.id == current {
                    Label("当前", systemImage: "checkmark").foregroundStyle(Ink.accent)
                } else if row.open {
                    Text("已打开").foregroundStyle(Ink.muted)
                }
            }
            .font(.system(size: 11)).lineLimit(1).padding(.horizontal, 12).frame(height: 49)
        }.buttonStyle(HoverStyle(chosen: selected)).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(row.unread ? "未读" : "")
    }
}

struct DraftEditorSheet: View {
    @ObservedObject var ws: Workspace
    let session: String?

    var body: some View {
        // A navigation event can change the active tab while this sheet is open.
        let original = ws.conversation(session)
        let source = session == nil ? ws.library.startDraft : original?.draft
        DraftEditorContent(
            ws: ws, session: session, title: original?.title ?? (session == nil ? "首页草稿" : "原对话已删除"),
            text: source?.text, attachments: source?.attachments.count ?? 0,
            references: source?.sessionRefs?.count ?? 0
        ).equatable()
    }
}

// Streaming in any tab publishes workspace changes. Only the text, title and
// counts affect this sheet; keep its controls and editor out of those updates.
private struct DraftEditorContent: View, Equatable {
    let ws: Workspace
    let session: String?
    let title: String
    let text: String?
    let attachments, references: Int
    @Environment(\.dismiss) private var dismiss
    @State private var controls = DraftTextArea.Controls()

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.ws === rhs.ws, lhs.session == rhs.session, lhs.title == rhs.title,
            lhs.attachments == rhs.attachments, lhs.references == rhs.references
        else { return false }
        guard let a = lhs.text, let b = rhs.text else { return lhs.text == nil && rhs.text == nil }
        return Workspace.sameDraftText(a, b)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "square.and.pencil").foregroundStyle(Ink.accent)
                Text("编辑草稿").font(.system(size: 16, weight: .semibold)).fixedSize()
                Text(title)
                    .foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                Spacer()
                if text != nil {
                    IconAction("arrow.up.to.line", "移到草稿开头  ⌘↑") { controls.move(toEnd: false) }
                    IconAction("arrow.down.to.line", "移到草稿末尾  ⌘↓") { controls.move(toEnd: true) }
                }
                Button("查找与替换") { controls.find() }
                    .buttonStyle(SoftStyle()).fixedSize().keyboardShortcut("f").disabled(text == nil)
                Button("完成") { dismiss() }.buttonStyle(SolidStyle()).fixedSize()
                    .help("保留草稿，回到输入框  Esc")
            }.padding(.horizontal, 20).frame(height: 54)
            DividerLine()
            if let text {
                DraftTextArea(ws: ws, session: session, text: text, controls: controls)
                    .equatable().id(session).frame(maxWidth: .infinity, maxHeight: .infinity)
                DividerLine()
                HStack(spacing: 14) {
                    Text("回车换行，修改会同步到原草稿")
                    Spacer()
                    if attachments > 0 { Text("\(attachments) 个附件") }
                    if references > 0 { Text("\(references) 条引用") }
                    DraftCharacterCount(text: text).equatable()
                }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 20).frame(height: 36)
            } else {
                Text("原对话已删除").foregroundStyle(Ink.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(
            minWidth: 560, idealWidth: 700, maxWidth: .infinity,
            minHeight: 320, idealHeight: 440, maxHeight: .infinity
        )
        .background(Ink.canvas)
        .onDisappear {
            if ws.library.selected == session { ws.focusID += 1 }
        }
        .onExitCommand { dismiss() }
    }
}

// Ignore streaming updates and count graphemes off the main thread for long pastes.
private struct DraftCharacterCount: View, Equatable {
    let text: String
    @State private var count: Int?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        Workspace.sameDraftText(lhs.text, rhs.text)
    }

    var body: some View {
        Text(count.map { "\($0) 字" } ?? "统计中…")
            .monospacedDigit().fixedSize()
            .task(id: text) {
                guard !Task.isCancelled else { return }
                if text.utf8.count < 8_192 {
                    count = text.count
                    return
                }
                if count != nil { count = nil }
                // Count after typing settles. Replacing a document cancels the old result.
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let total = await Task.detached(priority: .utility) { [text] in text.count }.value
                if !Task.isCancelled { count = total }
            }
    }
}

private struct DraftTextArea: NSViewRepresentable, Equatable {
    let ws: Workspace
    let session: String?
    let text: String
    let controls: Controls

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.session == rhs.session && lhs.controls === rhs.controls
            && Workspace.sameDraftText(lhs.text, rhs.text)
    }

    @MainActor final class Controls {
        weak var editor: NSTextView?

        func find() {
            guard let editor else { return }
            editor.window?.makeFirstResponder(editor)
            let sender = NSMenuItem()
            sender.tag = NSTextFinder.Action.showReplaceInterface.rawValue
            editor.performTextFinderAction(sender)
        }

        func move(toEnd: Bool) {
            guard let editor else { return }
            editor.window?.makeFirstResponder(editor)
            let offset = toEnd ? editor.textStorage?.length ?? 0 : 0
            let target = NSRange(location: offset, length: 0)
            editor.setSelectedRange(target)
            editor.scrollRangeToVisible(target)
        }
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        let ws: Workspace
        let session: String?
        let history = UndoManager()
        var applied: String
        var replacing = false

        init(_ owner: DraftTextArea) {
            ws = owner.ws
            session = owner.session
            applied = owner.text
        }

        func undoManager(for view: NSTextView) -> UndoManager? { history }

        func textDidChange(_ notification: Notification) {
            guard !replacing, let view = notification.object as? NSTextView else { return }
            // Do not re-read the entire text storage when SwiftUI echoes our own edit.
            applied = view.string
            ws.setText(applied, for: session)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        controls.editor = view
        view.drawsBackground = false
        if view.textLayoutManager == nil { view.layoutManager?.allowsNonContiguousLayout = true }
        view.isRichText = false
        view.importsGraphics = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.textContainerInset = NSSize(width: 16, height: 14)
        view.font = .systemFont(ofSize: 15)
        view.textColor = .labelColor
        view.string = text
        view.delegate = context.coordinator
        view.setAccessibilityLabel("草稿正文，回车换行")
        let end = NSRange(location: view.textStorage?.length ?? 0, length: 0)
        view.setSelectedRange(end)
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window else { return }
            window.makeFirstResponder(view)
            view.scrollRangeToVisible(view.selectedRange())
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        guard let view = scroll.documentView as? NSTextView else { return }
        controls.editor = view
        guard !view.hasMarkedText(), !Workspace.sameDraftText(coordinator.applied, text) else { return }
        let selection = view.selectedRange()
        coordinator.replacing = true
        defer { coordinator.replacing = false }
        view.breakUndoCoalescing()
        view.string = text
        coordinator.applied = text
        coordinator.history.removeAllActions()
        // An external replacement can put an old UTF-16 offset inside an emoji or accent.
        guard let contents = view.textStorage?.mutableString else { return }
        let start = min(selection.location, contents.length)
        let length = min(selection.length, contents.length - start)
        if length > 0 {
            let range = NSRange(location: start, length: length)
            view.setSelectedRange(contents.rangeOfComposedCharacterSequences(for: range))
        } else {
            let cursor =
                start == contents.length ? start : contents.rangeOfComposedCharacterSequence(at: start).location
            view.setSelectedRange(NSRange(location: cursor, length: 0))
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? NSTextView)?.delegate = nil
        coordinator.history.removeAllActions()
    }
}

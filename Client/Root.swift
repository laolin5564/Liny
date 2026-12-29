import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Fit the preferred widths without writing a temporary window constraint back into the scene.
struct WorkspaceSplit {
    static let sidebarDefault: CGFloat = 248
    static let changesDefault: CGFloat = 443
    static let webDefault: CGFloat = 600
    let sidebarRange: ClosedRange<CGFloat>
    let detailRange: ClosedRange<CGFloat>
    let sidebar: CGFloat
    let detail: CGFloat
    let panelWidth: CGFloat
    let column: CGFloat
    let canShowSidebar: Bool
    let overlay: Bool

    init(
        width: CGFloat, showSidebar: Bool, showChanges: Bool, web: Bool,
        sidebarWidth: CGFloat, detailWidth: CGFloat
    ) {
        let hasDetail = showChanges || web
        let minimumDetail: CGFloat = web ? 430 : 334
        let minimumContent: CGFloat = 505
        let capacity = width - (hasDetail ? minimumContent + minimumDetail : 530)
        canShowSidebar = !hasDetail || capacity >= 212
        sidebarRange = 212...max(212, min(352, capacity))
        sidebar = showSidebar && canShowSidebar ? max(212, min(sidebarWidth, sidebarRange.upperBound)) : 0
        let space = width - sidebar - minimumContent
        overlay = hasDetail && space < minimumDetail
        detailRange = minimumDetail...max(minimumDetail, web ? space : min(780, space))
        detail = hasDetail && !overlay ? max(minimumDetail, min(detailWidth, detailRange.upperBound)) : 0
        panelWidth = overlay ? max(0, min(width - 90, web ? 720 : 520)) : detail
        column = max(0, width - sidebar - detail)
    }
}

// Keep only layout and menu values across updates. The sidebar, tabs,
// conversation and detail views keep their own live Workspace subscriptions.
private struct WorkspaceDisplay: Equatable {
    struct Title: Equatable {
        let id, title: String
        let pinned: Bool
        let count: Int
        let native: String?
        let plus, minus: Int?
    }

    let project: Project?
    let title: Title?
    let sidebarVisible, inspectorVisible, webOpen, showTabs: Bool
    let group, revealTurnID: String?
    let focusID, searchID: Int

    @MainActor init(_ ws: Workspace) {
        let current = ws.current
        project = current.flatMap { ws.project($0.pid) }
        if let current, project != nil {
            let header = ws.conversationHeader
            title = Title(
                id: current.id, title: current.title, pinned: current.pinned, count: ws.history.count,
                native: header.native, plus: header.changes?.plus, minus: header.changes?.minus
            )
        } else {
            title = nil
        }
        sidebarVisible = ws.sidebarVisible
        inspectorVisible = ws.inspectorVisible
        webOpen = ws.webOpen
        showTabs = ws.openTabs.count > 1
        group = ws.currentGroup
        revealTurnID = ws.revealTurnID
        focusID = ws.focusID
        searchID = ws.searchID
    }
}

private struct WorkspacePanes: View, Equatable {
    let ws: Workspace
    let display: WorkspaceDisplay

    @MainActor init(ws: Workspace) {
        self.ws = ws
        display = WorkspaceDisplay(ws)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.display == rhs.display
    }

    @SceneStorage("liny.sidebarWidth") private var sidebarWidth: Double = WorkspaceSplit.sidebarDefault
    @SceneStorage("liny.changesWidth") private var detailWidth: Double = WorkspaceSplit.changesDefault
    @SceneStorage("liny.webWidth") private var webWidth: Double = WorkspaceSplit.webDefault
    @GestureState private var sidebarPreview: CGFloat? = nil
    @GestureState private var changesPreview: CGFloat? = nil
    @GestureState private var webPreview: CGFloat? = nil
    @State private var restoreSidebar = false
    @State private var minimizedWebProject: String?

    private var webProject: String { display.project?.id ?? "scratch" }
    private var minimized: Bool { !display.webOpen && !display.inspectorVisible && minimizedWebProject == webProject }

    // Going back to the editor in a small window should not discard an unfinished web note.
    private func revealConversation() {
        guard ws.webOpen || ws.inspectorVisible else { return }
        if ws.webOpen { minimizedWebProject = webProject }
        ws.closeDetail()
    }

    var body: some View {
        GeometryReader { rect in
            // Lay out the restored sidebar in the first uncovered frame. A temporary full-width
            // conversation would rewrap text twice during a narrow-window tab switch.
            let split = WorkspaceSplit(
                width: rect.size.width, showSidebar: display.sidebarVisible || restoreSidebar,
                showChanges: display.inspectorVisible, web: display.webOpen,
                sidebarWidth: sidebarPreview ?? CGFloat(sidebarWidth),
                detailWidth: display.webOpen ? (webPreview ?? CGFloat(webWidth)) : (changesPreview ?? CGFloat(detailWidth))
            )
            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    if split.sidebar > 0 {
                        Sidebar()
                            .frame(width: split.sidebar)
                            .background(Ink.side)
                            .overlay(alignment: .trailing) {
                                PaneDivider(
                                    width: $sidebarWidth, dragging: sidebarPreview != nil,
                                    visible: split.sidebar, range: split.sidebarRange,
                                    standard: WorkspaceSplit.sidebarDefault, name: "侧栏", leading: true
                                ).tracking($sidebarPreview)
                            }
                    }
                    VStack(spacing: 0) {
                        TopBar(ws: ws, display: display, split: split, minimizedWeb: minimized)
                        if display.showTabs { ConversationTabs() }
                        if let group = display.group, let project = display.project {
                            TeamStrip(group: GroupSelection(groupID: group, pid: project.id))
                        }
                        StudioSurface()
                            .environment(\.promptCovered, split.overlay)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity)
                    .layoutPriority(1)
                }
                .padding(.trailing, split.detail)
                .disabled(split.overlay)
                .accessibilityHidden(split.overlay)
                if split.overlay {
                    Color.black.opacity(0.12).onTapGesture {
                        revealConversation()
                        // A retained web note can still own the field editor while hidden.
                        if display.webOpen { ws.focusID += 1 }
                    }
                }
                // Retain web navigation, edits and review state when switching to an overlay.
                if display.inspectorVisible || display.webOpen || minimized {
                    detail
                        .frame(width: minimized ? min(720, rect.size.width) : split.panelWidth)
                        .opacity(minimized ? 0 : 1)
                        .disabled(minimized)
                        .allowsHitTesting(!minimized)
                        .accessibilityHidden(minimized)
                        .overlay(alignment: .leading) {
                            if split.detail > 0 {
                                PaneDivider(
                                    width: display.webOpen ? $webWidth : $detailWidth,
                                    dragging: (display.webOpen ? webPreview : changesPreview) != nil,
                                    visible: split.detail, range: split.detailRange,
                                    standard: display.webOpen ? WorkspaceSplit.webDefault : WorkspaceSplit.changesDefault,
                                    name: display.webOpen ? "网页预览" : "文件变更", leading: false
                                ).tracking(display.webOpen ? $webPreview : $changesPreview).id(display.webOpen)
                            }
                        }
                        .shadow(color: split.overlay ? .black.opacity(0.12) : .clear, radius: 8, x: -4, y: 0)
                }
            }
            .background(Ink.canvas)
            .onChange(of: split.overlay) { _, covered in
                if covered, let editor = NSApp.keyWindow?.firstResponder as? PromptTextView {
                    editor.window?.makeFirstResponder(nil)
                }
            }
            .onChange(of: display.focusID) { _, _ in
                if split.overlay && !ws.reviewOwnsNavigation { revealConversation() }
            }
            .onChange(of: display.revealTurnID) { _, target in
                if target != nil, split.overlay, !ws.reviewOwnsNavigation { revealConversation() }
            }
            .onChange(of: display.searchID) { _, _ in
                if !split.canShowSidebar { revealConversation() }
            }
            .onChange(of: split.canShowSidebar, initial: true) { _, fits in
                // Keep the menu and ⌘B in sync with the actual sidebar, restoring only automatic collapses.
                if !fits, ws.sidebarVisible {
                    restoreSidebar = true
                    ws.sidebarVisible = false
                } else if fits, restoreSidebar {
                    restoreSidebar = false
                    if !ws.sidebarVisible { ws.sidebarVisible = true }
                }
            }
            .onChange(of: display.sidebarVisible) { _, visible in
                if visible, !split.canShowSidebar { revealConversation() }
            }
            .onChange(of: webProject) { _, _ in minimizedWebProject = nil }
            .onChange(of: display.webOpen || display.inspectorVisible) { _, shown in
                if shown { minimizedWebProject = nil }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if display.webOpen || minimized {
            WebPreview().id(webProject)
        } else {
            ChangesPanel()
        }
    }
}

struct RootView: View {
    @StateObject private var studio = PaneStudio()
    @EnvironmentObject private var ws: Workspace
    @State private var targeted = false
    @State private var showRename = false
    @State private var newName = ""

    var body: some View {
        WorkspacePanes(ws: ws).equatable().environmentObject(studio)
            .overlay(alignment: .top) { if let value = ws.toast { toast(value) } }
            .overlay {
                if targeted {
                    RoundedRectangle(cornerRadius: 16).strokeBorder(
                        Ink.accent, style: .init(lineWidth: 2, dash: [6, 4])
                    )
                    .background(Ink.accent.opacity(0.06)).padding(6)
                    .allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                for url in urls {
                    if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                        ws.openProject(url)
                    } else {
                        ws.attach([url])
                    }
                }
                return !urls.isEmpty
            } isTargeted: {
                targeted = $0
            }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            QuotaBar(center: ws.quotas) { ws.usageOpen = true }
        }
        .background(Ink.canvas)
        .ignoresSafeArea()
        .tint(Ink.accent)
        .foregroundStyle(Ink.text)
        .font(.system(size: 13))
        .sheet(isPresented: $ws.routinesOpen) { RoutineView().environmentObject(ws) }
        .sheet(item: $ws.memorySheet) { ProjectMemoryView(request: $0).environmentObject(ws) }
        .sheet(item: $ws.teamDraft) { TeamComposer(team: $0).environmentObject(ws) }
        .sheet(item: $ws.focusedGroupSheet) { TeamResults(group: $0).environmentObject(ws) }
        .sheet(item: $ws.settingsPage) { page in
            PreferencesView(page: page).environmentObject(ws)
        }
        .sheet(isPresented: $ws.tasksOpen) { TaskBrowser().environmentObject(ws) }
        .sheet(isPresented: $ws.archivedOpen) { ArchiveBrowser().environmentObject(ws) }
        .conversationFindPanel(ws)
        .sheet(item: $ws.modelSearch) { request in
            let selected = ws.options.agent == request.id ? ws.options.model : ws.preset(request.id).model
            ModelSearchSheet(agent: ws.info(request.id), selected: selected) { id in
                guard request.session == ws.library.selected else { return }
                ws.chooseModel(id, for: request.id)
            }
            .onChange(of: ws.library.selected) { _, _ in ws.modelSearch = nil }
        }
        .sheet(isPresented: $ws.quickOpen) { QuickOpen().environmentObject(ws) }
        .sheet(isPresented: $ws.quickActionsOpen) { QuickActionsView().environmentObject(ws) }
        .sheet(isPresented: $ws.usageOpen) { UsageView().environmentObject(ws) }
        .sheet(isPresented: $ws.worktreesOpen) { WorktreesView().environmentObject(ws) }
        .sheet(isPresented: $ws.repoWorkspacesOpen) { RepoWorkspaceView().environmentObject(ws) }
        .sheet(isPresented: $ws.discoveryOpen) { DiscoveryView(initialQuery: ws.discoveryQuery).environmentObject(ws) }
        .sheet(isPresented: $ws.boardOpen) { TaskBoard().environmentObject(ws) }
        .sheet(isPresented: $ws.shortcutsOpen) { ShortcutSheet().environmentObject(ws) }
        .sheet(isPresented: $ws.updateOpen) { UpdateSheet().environmentObject(ws) }
        .onChange(of: ws.renameID) { _, value in
            if let value, let item = ws.conversation(value) {
                if let team = ws.conversationTeam(value), team.primary == value {
                    newName = team.title
                } else {
                    newName = item.label
                }
                showRename = true
            }
        }
        .alert("重新命名对话", isPresented: $showRename) {
            TextField("对话名称", text: $newName)
            Button("取消", role: .cancel) { ws.renameID = nil }
            Button("保存") { if let id = ws.renameID { ws.rename(id, newName) } }.disabled(newName.trimmed.isEmpty)
        }
    }

    private func toast(_ value: String) -> some View {
        let message = Text(verbatim: value).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
        let shape = RoundedRectangle(cornerRadius: 10)
        return HStack(spacing: 5) {
            ViewThatFits(in: .vertical) {
                message
                ScrollView { message.frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 128).id(value)
            }
            .textSelection(.enabled)
            .contextMenu { Button("复制完整提示") { ws.copy(value) } }
            if value.utf8.count > 96 || value.contains("\n") {
                IconAction("doc.on.doc", "复制完整提示", size: 12, length: 24) { ws.copy(value) }
            }
            IconAction("xmark", "关闭提示", size: 11, length: 24) { ws.dismissToast() }
        }
        .padding(.vertical, 6).padding(.leading, 14).padding(.trailing, 6)
        .background(Ink.input, in: shape)
        .onHover { ws.holdToast($0) }
        .onDisappear { ws.holdToast(false) }
        .shadow(color: .black.opacity(0.14), radius: 9, x: 0, y: 3)
        .frame(maxWidth: 500, maxHeight: 140, alignment: .top).padding(.top, 49)
    }
}

private struct PaneDivider: View {
    @Binding var width: Double
    let dragging: Bool
    let visible: CGFloat
    let range: ClosedRange<CGFloat>
    let standard: CGFloat
    let name: String
    let leading: Bool
    @State private var hovering = false

    var body: some View {
        let active = hovering || dragging
        Rectangle().fill(active ? Ink.accent.opacity(0.72) : Ink.line)
            .frame(width: active ? 2 : 1)
            .frame(width: 12)
            .contentShape(Rectangle())
            .onHover(perform: hover)
            .onDisappear { hover(false) }
    }

    func tracking(_ preview: GestureState<CGFloat?>) -> some View {
        self
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .updating(preview) { value, live, _ in
                        let next = proposed(value.translation.width)
                        if next != (live ?? origin) { live = next }
                    }
                    .onEnded { value in
                        // Commit once. Cancellation and a round trip to the clamped edge
                        // both preserve the user's wider preference for the next window.
                        let next = proposed(value.translation.width)
                        if next != origin { width = next }
                    }
            )
            .onTapGesture(count: 2) { width = standard }
            .offset(x: leading ? 5.5 : -5.5)
            .focusable(true, interactions: .activate)
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                guard key.modifiers.intersection([.shift, .command, .option, .control]).isEmpty else {
                    return .ignored
                }
                let delta: CGFloat = key.key == .rightArrow ? 16 : -16
                resize(visible + (leading ? delta : -delta))
                return .handled
            }
            .help("拖动或用左右方向键调整\(name)宽度，双击恢复默认宽度")
            .accessibilityElement()
            .accessibilityLabel("\(name)宽度")
            .accessibilityValue("\(Int(visible)) 点")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(visible + 16)
                case .decrement: resize(visible - 16)
                @unknown default: break
                }
            }
            .accessibilityAction(named: "恢复默认宽度") { width = standard }
    }

    // The saved preference stays fixed throughout the drag, even when a width
    // preview has already moved this divider relative to the window.
    private var origin: CGFloat { min(range.upperBound, max(range.lowerBound, CGFloat(width))) }

    private func proposed(_ delta: CGFloat) -> CGFloat {
        min(range.upperBound, max(range.lowerBound, origin + (leading ? delta : -delta).rounded()))
    }

    private func resize(_ proposed: CGFloat) {
        let next = min(range.upperBound, max(range.lowerBound, proposed.rounded()))
        if next != visible && next != width { width = next }
    }

    private func hover(_ over: Bool) {
        guard over != hovering else { return }
        hovering = over
        if over { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
    }
}

private struct TopBar: View {
    let ws: Workspace
    let display: WorkspaceDisplay
    let split: WorkspaceSplit
    let minimizedWeb: Bool
    private var sidebar: Bool { split.sidebar > 0 }

    // The traffic lights and sidebar toggle share the leading edge when the sidebar collapses.
    private var room: CGFloat { split.column - (sidebar ? 0 : 100) }
    private var compact: Bool { room < 555 }

    var body: some View {
        HStack(spacing: compact ? 2 : 5) {
            if !sidebar {
                IconAction("sidebar.left", "显示侧栏  ⌘B") {
                    ws.sidebarVisible = true
                }
            }
            if let current = display.title, let folder = display.project {
                projectMenu(folder)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Ink.hint).accessibilityHidden(true)
                titleMenu(current)
                Spacer(minLength: 4)
                StudioMenu()
                findRounds
                tools
                if !compact {
                    DividerLine(vertical: true).frame(height: 15).padding(.horizontal, 3)
                }
                inspectorButton
            } else {
                Text("Liny").font(.system(size: 15, weight: .semibold)).padding(.leading, 4)
                Spacer()
                tools
                IconAction("folder.badge.plus", "打开项目  ⌘O") { ws.chooseProject() }
            }
        }
        .padding(.leading, sidebar ? (compact ? 10 : 16) : 84)
        .padding(.trailing, compact ? 8 : 14).frame(height: 51)
        .background(WindowDragArea())
    }

    @ViewBuilder private var findRounds: some View {
        let count = display.title?.count ?? 0
        if count > 1 && room >= 600 {
            Button {
                ws.findOpen = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium))
                    Text("\(count) 轮").font(.system(size: 12, weight: .medium)).monospacedDigit()
                }
                .foregroundStyle(Ink.muted).padding(.horizontal, 9).frame(height: 28)
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
            }.buttonStyle(HoverStyle()).fixedSize().help("按轮次浏览或查找当前对话  ⌘F")
                .accessibilityLabel("查找当前对话，共 \(count) 轮")
        } else {
            IconAction("magnifyingglass", "查找当前对话  ⌘F") { ws.findOpen = true }
                .accessibilityLabel("查找当前对话，共 \(count) 轮")
        }
    }

    @ViewBuilder private var tools: some View {
        if minimizedWeb {
            IconAction("safari", "返回网页预览  ⇧⌘E", active: true) { ws.openWeb() }
        }
        if room >= 660 {
            IconAction("bolt", "快捷操作  ⇧⌘P") { ws.quickActionsOpen = true }
        }
        IconAction("person.2", "多人协作  ⇧⌘T") { ws.prepareTeam() }
        WorkspaceMenu(ws: ws)
    }

    private func projectMenu(_ folder: Project) -> some View {
        Menu {
            Text(folder.path)
            Button("快速打开文件…") { ws.quickOpen = true }
            Button("Git 工作树…") { ws.worktreesOpen = true }
            Button("联合工作区…") { ws.repoWorkspacesOpen = true }
            Divider()
            Button("在 Cursor 中打开") { ws.openInCursor(folder.url) }
            Button("在 Finder 中显示") { ws.reveal(folder.url) }
            Button("复制项目路径") { ws.copy(folder.path) }
            Divider()
            Button("新对话") { ws.newConversation(folder.id) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "folder").font(.system(size: 13, weight: .medium))
                if !compact {
                    Text(folder.name.compactPathLabel).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: min(168, room * 0.2), alignment: .leading)
                }
            }.font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
                .padding(.horizontal, 5).frame(height: 28)
        }.compactMenu().help(folder.path).accessibilityLabel("项目菜单，" + folder.name)
    }

    private func titleMenu(_ current: WorkspaceDisplay.Title) -> some View {
        Menu {
            Button("查找当前对话…") { ws.findOpen = true }
            if current.count > 1 {
                Button("回到第一轮") {
                    guard ws.library.selected == current.id else { return }
                    ws.revealTurnID = ws.history.first?.id
                }
                Button("回到最新消息") {
                    guard ws.library.selected == current.id else { return }
                    ws.revealTurnID = nil
                    ws.scrollID += 1
                }
            }
            Divider()
            Button("重新命名") { ws.renameID = current.id }
            Button(current.pinned ? "取消置顶" : "置顶对话") { ws.togglePin(current.id) }
            Button("复制对话编号") { ws.copy(current.id) }
            if let native = current.native {
                Button("复制原生会话 ID") { ws.copy(native) }
            }
            Divider()
            Button("归档对话") { ws.archive(current.id) }
            Button("删除对话", role: .destructive) { ws.deleteConversation(current.id) }
        } label: {
            HStack(spacing: compact ? 4 : 6) {
                if current.pinned {
                    Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(Ink.accent)
                }
                Text(current.title).font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Ink.text).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Ink.hint).accessibilityHidden(true)
            }.padding(.horizontal, 4).frame(height: 28)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 420, alignment: .leading).tint(Ink.text)
            .help(current.title).accessibilityLabel("对话菜单，" + current.title)
    }

    private var inspectorButton: some View {
        Button {
            ws.toggleInspector()
        } label: {
            HStack(spacing: 6) {
                if room >= 740, !display.inspectorVisible,
                    let plus = display.title?.plus, let minus = display.title?.minus
                {
                    ChangeCount(plus: plus, minus: minus)
                }
                Image(systemName: "sidebar.right").font(.system(size: 14, weight: .medium))
                    .foregroundStyle(display.inspectorVisible ? Ink.accent : Ink.muted)
            }.padding(.horizontal, 6).frame(minWidth: 28, minHeight: 28)
        }.buttonStyle(HoverStyle(chosen: display.inspectorVisible))
            .help(display.inspectorVisible ? "隐藏文件差异  ⇧⌘D" : "查看文件差异  ⇧⌘D")
            .accessibilityLabel(display.inspectorVisible ? "隐藏文件差异" : "查看文件差异")
    }
}

struct WindowDragArea: NSViewRepresentable {
    final class Background: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
        }
    }
    func makeNSView(context: Context) -> Background { Background() }
    func updateNSView(_ nsView: Background, context: Context) {}
}

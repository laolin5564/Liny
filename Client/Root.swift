import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @EnvironmentObject private var ws: Workspace
    @State private var sidebarWidth: CGFloat = 248
    @State private var detailWidth: CGFloat = 443
    @State private var webWidth: CGFloat = 600
    @State private var original: CGFloat?
    @State private var targeted = false
    @State private var showRename = false
    @State private var newName = ""

    var body: some View {
        GeometryReader { rect in
            let detailVisible = ws.inspectorVisible || ws.webOpen
            let useSidebar = ws.sidebarVisible && (!detailVisible || rect.size.width >= (ws.webOpen ? 1220 : 1120))
            let sideWidth = useSidebar ? min(sidebarWidth, max(212, rect.size.width - 530)) : 0
            let available = rect.size.width - sideWidth
            let width = min(ws.webOpen ? webWidth : detailWidth, max(334, available - 505))
            let detailOverlay = detailVisible && available < (ws.webOpen ? 935 : 866)
            ZStack(alignment: .trailing) {
                HStack(spacing: 0) {
                    if useSidebar {
                        Sidebar()
                            .frame(width: sideWidth)
                            .background(Ink.side)
                            .overlay(alignment: .trailing) { splitter(side: true) }
                    }
                    VStack(spacing: 0) {
                        TopBar(sidebar: useSidebar)
                        if ws.openTabs.count > 1 { ConversationTabs() }
                        if let group = ws.currentGroup { TeamStrip(group: group) }
                        ConversationPane().frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity)
                    .layoutPriority(1)
                    if detailVisible && !detailOverlay {
                        detail
                            .frame(width: width)
                            .overlay(alignment: .leading) { splitter(side: false) }
                    }
                }
                if detailOverlay {
                    Color.black.opacity(0.12).onTapGesture { ws.closeDetail() }
                    detail.frame(width: min(rect.size.width - 90, ws.webOpen ? 720 : 520))
                        .shadow(color: .black.opacity(0.12), radius: 8, x: -4, y: 0)
                }
            }
            .background(Ink.canvas)
            .onChange(of: ws.searchID) { _, _ in
                if !useSidebar { ws.closeDetail() }
            }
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
        .sheet(item: $ws.focusedGroupSheet) { TeamResults(group: $0.id).environmentObject(ws) }
        .sheet(item: $ws.settingsPage) { page in
            PreferencesView(page: page).environmentObject(ws)
        }
        .sheet(isPresented: $ws.tasksOpen) { TaskBrowser().environmentObject(ws) }
        .sheet(isPresented: $ws.archivedOpen) { ArchiveBrowser().environmentObject(ws) }
        .sheet(isPresented: $ws.quickOpen) { QuickOpen().environmentObject(ws) }
        .sheet(isPresented: $ws.quickActionsOpen) { QuickActionsView().environmentObject(ws) }
        .sheet(isPresented: $ws.usageOpen) { UsageView().environmentObject(ws) }
        .sheet(isPresented: $ws.worktreesOpen) { WorktreesView().environmentObject(ws) }
        .sheet(isPresented: $ws.discoveryOpen) { DiscoveryView(initialQuery: ws.discoveryQuery).environmentObject(ws) }
        .sheet(isPresented: $ws.boardOpen) { TaskBoard().environmentObject(ws) }
        .sheet(isPresented: $ws.shortcutsOpen) { ShortcutSheet().environmentObject(ws) }
        .onChange(of: ws.renameID) { _, value in
            if let value, let item = ws.library.sessions.first(where: { $0.id == value }) {
                newName = item.label
                showRename = true
            }
        }
        .alert("重新命名对话", isPresented: $showRename) {
            TextField("对话名称", text: $newName)
            Button("取消", role: .cancel) { ws.renameID = nil }
            Button("保存") { if let id = ws.renameID { ws.rename(id, newName) } }.disabled(newName.trimmed.isEmpty)
        }
    }

    @ViewBuilder private var detail: some View {
        if ws.webOpen {
            WebPreview().id(ws.current?.pid ?? "scratch")
        } else {
            ChangesPanel()
        }
    }

    private func splitter(side: Bool) -> some View {
        ZStack {
            Rectangle().fill(Color.clear).frame(width: 8)
            DividerLine(vertical: true)
        }
        .contentShape(Rectangle())
        .onHover { active in
            if active { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { value in
                if original == nil { original = side ? sidebarWidth : (ws.webOpen ? webWidth : detailWidth) }
                if side {
                    sidebarWidth = max(212, min(352, (original ?? 248) + value.translation.width))
                } else if ws.webOpen {
                    webWidth = max(430, (original ?? 600) - value.translation.width)
                } else {
                    detailWidth = max(334, min(780, (original ?? 443) - value.translation.width))
                }
            }.onEnded { _ in original = nil }
        )
        .offset(x: side ? 3.5 : -3.5)
    }

    private func toast(_ value: String) -> some View {
        HStack(spacing: 8) {
            Text(value).font(.system(size: 13)).lineLimit(4).textSelection(.enabled)
            IconAction("xmark", "关闭提示", size: 10, length: 20) { ws.toast = nil }
        }.padding(.vertical, 7).padding(.leading, 14).padding(.trailing, 6)
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 10))
            .shadow(color: .black.opacity(0.14), radius: 9, x: 0, y: 3)
            .frame(maxWidth: 500).padding(.top, 49)
    }
}

private struct TopBar: View {
    @EnvironmentObject var ws: Workspace
    let sidebar: Bool
    var body: some View {
        HStack(spacing: 8) {
            if !sidebar {
                IconAction("sidebar.left", "显示侧栏  ⌘B") {
                    ws.sidebarVisible = true
                    ws.closeDetail()
                }
            }
            if let current = ws.current, let folder = ws.currentProject {
                Menu {
                    Button("重新命名") { ws.renameID = current.id }
                    Button(current.pinned ? "取消置顶" : "置顶对话") { ws.togglePin(current.id) }
                    Button("复制对话编号") { ws.copy(current.id) }
                    if let native = ws.history.last(where: { !$0.native.isEmpty })?.native {
                        Button("复制原生会话 ID") { ws.copy(native) }
                    }
                    Divider()
                    Button("归档对话") { ws.archive(current.id) }
                    Button("删除对话", role: .destructive) { ws.deleteConversation(current.id) }
                } label: {
                    HStack(spacing: 5) {
                        Text(current.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(
                            Ink.muted)
                    }.padding(.horizontal, 3).padding(.vertical, 4)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 270, alignment: .leading).tint(Ink.text)
                    .help(current.title)
                Spacer(minLength: 0)
                Menu {
                    Button("快速打开文件…") { ws.quickOpen = true }
                    Button("Git 工作树…") { ws.worktreesOpen = true }
                    Divider()
                    Button("在 Cursor 中打开") { ws.openInCursor(folder.url) }
                    Button("在 Finder 中显示") { ws.reveal(folder.url) }
                    Button("复制项目路径") { ws.copy(folder.path) }
                    Divider()
                    Button("新对话") { ws.newConversation(folder.id) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder")
                        Text(folder.name.compactPathLabel).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.down").font(.system(size: 9))
                    }.font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
                }.menuStyle(.borderlessButton).menuIndicator(.hidden)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 178, alignment: .trailing).tint(
                        Ink.muted
                    )
                    .help(folder.path)
                IconAction("person.2", "多人协作  ⇧⌘T") { ws.prepareTeam() }
                WorkspaceMenu(ws: ws)
                Button {
                    ws.toggleInspector()
                } label: {
                    HStack(spacing: 6) {
                        if let t = ws.changes.first { ChangeCount(plus: t.totalPlus, minus: t.totalMinus) }
                        Image(systemName: "sidebar.right").font(.system(size: 15)).foregroundStyle(
                            ws.inspectorVisible ? Ink.accent : Ink.muted)
                    }.padding(.horizontal, 6).frame(height: 28)
                }.buttonStyle(HoverStyle(chosen: ws.inspectorVisible)).help("查看文件差异  ⇧⌘D").accessibilityLabel("查看文件差异")
            } else {
                Text("Liny").font(.system(size: 15, weight: .semibold)).padding(.leading, 4)
                Spacer()
                IconAction("person.2", "多人协作  ⇧⌘T") { ws.prepareTeam() }
                WorkspaceMenu(ws: ws)
                IconAction("folder.badge.plus", "打开项目  ⌘O") { ws.chooseProject() }
            }
        }
        .padding(.leading, sidebar ? 19 : 84)
        .padding(.trailing, 17).frame(height: 51)
        .background(WindowDragArea())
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

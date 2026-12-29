import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let linyOpenEditor = Notification.Name("LinyOpenEditor")
    static let linyShowChat = Notification.Name("LinyShowChat")
    static let linyEditorQuote = Notification.Name("LinyEditorQuote")
}

private let paneType = UTType(exportedAs: "cn.laolin.minicode.pane")
func paneProvider(_ id: String) -> NSItemProvider {
    let item = NSItemProvider()
    item.registerDataRepresentation(forTypeIdentifier: paneType.identifier, visibility: .ownProcess) { complete in
        complete(Data(id.utf8), nil)
        return nil
    }
    return item
}

struct PaneDetail: Codable, Equatable {
    let session: String?
    let review: Bool
    let turn: String?
    let path: String?
    let web: Bool
    let page: URL?

    @MainActor init(_ ws: Workspace) {
        session = ws.library.selected
        review = ws.inspectorVisible
        turn = ws.inspectID
        path = ws.inspectPath
        web = ws.webOpen
        page = ws.previewURL
    }
}

@MainActor final class PaneStudio: ObservableObject {
    @Published private(set) var layout = PaneLayout()
    private var project: String?
    private var previous: [PaneLayout] = []
    private var detached = [String: [PaneTab]]()
    var hiddenTerminals: [PaneTab] { detached[project ?? ""] ?? [] }
    private var terminals = [String: WorkspaceTerminal]()
    private var documents = [String: WorkspaceDocument]()
    private var restored = Set<String>()
    private var store: URL? {
        guard let project, !project.isEmpty, project.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return Identity.root.appendingPathComponent("PaneLayouts").appendingPathComponent(project + ".json")
    }

    private var pendingReview: PaneDetail?
    private var currentSession: String?

    func remember(_ detail: PaneDetail) {
        guard detail.session == currentSession, let store else { return }
        if pendingReview != nil && !detail.review && !detail.web { return }
        pendingReview = nil
        try? JSONEncoder().encode(detail).write(to: store.appendingPathExtension("detail"), options: .atomic)
    }

    func restoreReview(_ ws: Workspace) {
        guard let detail = pendingReview, detail.session == ws.library.selected, let sid = detail.session,
              let id = detail.turn, let turn = ws.indexedTurn(id, in: sid) else { return }
        pendingReview = nil
        guard !ws.webOpen, !ws.inspectorVisible, !turn.files.isEmpty else { return }
        let path = turn.files.first { $0.path == detail.path }?.path
        ws.inspect(turn, path: path)
    }

    func detach(_ tab: PaneTab, ws: Workspace) {
        guard let project, tab.kind == .terminal, terminals[tab.id] != nil else { return }
        detached[project, default: []].append(tab)
        previous.removeAll()
        var next = layout
        next.close(tab.id)
        apply(next, ws: ws)
    }

    func reattach(_ tab: PaneTab, ws: Workspace) {
        guard let project else { return }
        detached[project]?.removeAll { $0.id == tab.id }
        open(tab, ws: ws)
    }

    func shutdown() {
        for doc in documents.values where doc.isDirty {
            do { try doc.preserveDraft() } catch { NSLog("编辑草稿保存失败：%@", error.localizedDescription) }
        }
        for terminal in terminals.values { terminal.terminate() }
        terminals.removeAll()
    }

    func terminal(_ tab: PaneTab) -> WorkspaceTerminal {
        if let current = terminals[tab.id] { return current }
        let shell = WorkspaceTerminal(directory: tab.path, remote: tab.remote)
        terminals[tab.id] = shell
        return shell
    }

    func document(_ tab: PaneTab) -> WorkspaceDocument {
        if let current = documents[tab.path] { return current }
        let editor = WorkspaceDocument(url: URL(fileURLWithPath: tab.path),
            recoveryDirectory: Identity.root.appendingPathComponent("EditorDrafts"))
        documents[tab.path] = editor
        return editor
    }

    private func set(_ next: PaneLayout, undo: Bool = false) {
        guard layout != next else { return }
        if undo {
            previous.append(layout)
            if previous.count > 30 { previous.removeFirst() }
        }
        layout = next
        guard let url = store else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
        } catch { NSLog("无法保存 Liny 工作区布局：%@", error.localizedDescription) }
    }
    func sync(_ ws: Workspace, reveal: Bool = false) {
        guard let session = ws.current else {
            currentSession = nil; pendingReview = nil
            project = nil; layout = PaneLayout(); previous.removeAll(); return
        }
        let changed = project != session.pid
        if currentSession != session.id { pendingReview = nil }
        currentSession = session.id
        if changed {
            project = session.pid
            previous.removeAll()
            let saved = store.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(PaneLayout.self, from: $0) }
            layout = saved ?? PaneLayout()
            if let url = store?.appendingPathExtension("detail"),
               let data = try? Data(contentsOf: url), let detail = try? JSONDecoder().decode(PaneDetail.self, from: data),
               !ws.webOpen, !ws.inspectorVisible {
                if detail.web { ws.openWeb(detail.page) }
                else if detail.review && detail.session == session.id {
                    pendingReview = detail
                    restoreReview(ws)
                }
            }
            for tab in layout.groups.flatMap(\.tabs) where tab.kind == .terminal && terminals[tab.id] == nil {
                restored.insert(tab.id)
            }
        }
        var next = layout
        let open = Set(ws.openTabs.map(\.id)).union([session.id])
        for t in next.groups.flatMap(\.tabs) where t.kind == .chat && !open.contains(t.id) { next.close(t.id) }
        if (reveal && !changed) || next.current == nil || next.owner(session.id) == nil ||
            (next.current?.current?.kind == .chat && next.current?.selected != session.id) {
            next.select(.chat(session.id))
        }
        set(next)
    }
    private func apply(_ next: PaneLayout, ws: Workspace, undo: Bool = false) {
        set(next, undo: undo)
        if let active = next.current?.current, active.kind == .chat {
            if ws.library.selected != active.id { ws.select(active.id) }
            if ws.library.selected == active.id && currentSession != active.id {
                currentSession = active.id
                pendingReview = nil
            }
        }
    }
    func choose(_ tab: PaneTab, ws: Workspace) {
        if tab.kind == .chat && ws.conversation(tab.id)?.pid != project { ws.select(tab.id); return }
        var next = layout
        next.select(tab)
        apply(next, ws: ws)
    }
    func move(_ tab: PaneTab, to target: String, edge: DockEdge, ws: Workspace) {
        if tab.kind == .chat && ws.conversation(tab.id)?.pid != project {
            ws.tell("请在同一个项目中分屏，切换项目时会恢复各自布局。")
            return
        }
        var next = layout
        next.dock(tab, to: target, at: edge)
        apply(next, ws: ws, undo: true)
    }
    func open(_ tab: PaneTab, ws: Workspace, edge: DockEdge = .right) {
        if layout.owner(tab.id) != nil || layout.current == nil { choose(tab, ws: ws) }
        else if let g = layout.current { move(tab, to: g.id, edge: edge, ws: ws) }
    }
    func addConversation(_ edge: DockEdge, ws: Workspace) {
        guard let g = layout.current else { return }
        ws.newConversation(force: true)
        if let current = ws.current { move(.chat(current.id), to: g.id, edge: edge, ws: ws) }
    }
    func resize(_ key: String, ratio: Double) {
        var next = layout
        next.root = next.root?.resized(key, ratio)
        set(next, undo: true)
    }
    func swap(_ a: String, _ b: String) {
        var next = layout
        next.swap(a,b)
        set(next, undo: true)
    }
    func zoom(_ tab: PaneTab, ws: Workspace) {
        var next = layout
        next.select(tab)
        next.maximized.toggle()
        apply(next, ws: ws, undo: true)
    }
    var canUndo: Bool { !previous.isEmpty }
    func undo(_ ws: Workspace) {
        guard var next = previous.popLast() else { return }
        // Reverting a split must not close a running shell or discard unsaved files.
        for t in layout.groups.flatMap(\.tabs) where next.owner(t.id) == nil {
            let before = next.current?.current
            next.select(t)
            if let before { next.select(before) }
        }
        apply(next, ws: ws)
    }
    func close(_ tab: PaneTab, ws: Workspace) {
        if tab.kind == .editor, documents[tab.path]?.isDirty == true {
            ws.tell("文件还有未保存的编辑，请先保存或在编辑器中还原。"); return
        }
        previous.removeAll()
        var next = layout
        next.close(tab.id)
        if tab.kind == .terminal { terminals.removeValue(forKey: tab.id)?.terminate(); restored.remove(tab.id) }
        if tab.kind == .editor { documents[tab.path] = nil }
        if tab.kind == .chat { ws.closeTab(tab.id) }
        apply(next, ws: ws)
    }
    func needsRestart(_ tab: PaneTab) -> Bool { restored.contains(tab.id) }
    func restart(_ tab: PaneTab) { restored.remove(tab.id); objectWillChange.send() }
    func edit(_ url: URL, line: Int?, ws: Workspace) {
        let tab = PaneTab.editor(url.standardizedFileURL.path)
        if let line { document(tab).goTo(line: line) }
        open(tab, ws: ws)
    }
}

struct StudioMenu: View {
    @State private var choosingHost = false
    @State private var destination = ""
    @EnvironmentObject var studio: PaneStudio
    @EnvironmentObject var ws: Workspace
    var body: some View {
        Menu {
            Button("向右拆分新对话") { studio.addConversation(.right, ws: ws) }
                .keyboardShortcut("d", modifiers: [.command,.option])
            Button("向下拆分新对话") { studio.addConversation(.bottom, ws: ws) }
            ForEach(studio.hiddenTerminals) { tab in
                Button("重新连接终端 · " + (tab.remote ?? URL(fileURLWithPath: tab.path).lastPathComponent) + " · " + tab.id.prefix(6)) {
                    studio.reattach(tab, ws: ws)
                }
            }
            if let project = ws.currentProject {
                Button("新建终端") { studio.open(.shell(project.path), ws: ws) }
                    .keyboardShortcut("`", modifiers: [.command,.option])
                Button("连接 SSH 主机…") { choosingHost = true }
                Button("打开文件编辑…") {
                    let panel = NSOpenPanel()
                    panel.directoryURL = project.url
                    panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK {
                        for url in panel.urls { studio.open(.editor(url.path), ws: ws, edge: .center) }
                    }
                }
            }
            Button("联合工作区…") { ws.repoWorkspacesOpen = true }
            Divider()
            Button("撤销布局调整") { studio.undo(ws) }.disabled(!studio.canUndo)
            if let tab = studio.layout.current?.current {
                Button(studio.layout.maximized ? "恢复分屏" : "最大化当前栏") {
                    studio.zoom(tab, ws: ws)
                }.disabled(studio.layout.groups.count < 2)
            }
            if let selected = ws.current { Button("回到对话") { studio.choose(.chat(selected.id), ws: ws) } }
        } label: { Image(systemName:"rectangle.split.2x1").frame(width:28,height:28) }
            .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize()
            .help("分屏、终端和代码编辑器").accessibilityLabel("分屏工作区")
            .sheet(isPresented: $choosingHost) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("连接 SSH 主机").font(.headline)
                    TextField("SSH 配置别名或 用户名@主机", text: $destination)
                    Text("使用本机 SSH 配置，在终端中完成登录。").foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        Button("取消") { choosingHost = false }.keyboardShortcut(.cancelAction)
                        Button("连接") {
                            let target = destination.trimmed
                            choosingHost = false
                            if let project = ws.currentProject {
                                studio.open(.shell(project.path, remote: target), ws: ws)
                            }
                        }.keyboardShortcut(.defaultAction).disabled(destination.trimmed.isEmpty)
                    }
                }.padding(22).frame(width: 390)
            }
    }
}

struct StudioSurface: View {
    @EnvironmentObject private var ws: Workspace
    @EnvironmentObject private var studio: PaneStudio
    var body: some View {
        GeometryReader { area in
            let tree = studio.layout.root
            let narrow = (tree?.minimum.width ?? 0) > area.size.width || (tree?.minimum.height ?? 0) > area.size.height
            if let tree, let g = studio.layout.current,
                studio.layout.groups.count > 1 || g.tabs.contains(where: { $0.kind != .chat }) {
                if narrow || studio.layout.maximized {
                    StudioGroup(group:g, collapsed:true)
                } else {
                    StudioBranch(node:tree)
                }
            } else {
                ConversationPane()
                    .modifier(PaneDrop(group:studio.layout.current?.id))
            }
        }
        .onAppear { studio.sync(ws) }
        .onChange(of: PaneDetail(ws)) { old, detail in
            if old.session == detail.session { studio.remember(detail) }
        }
        .onChange(of: ws.history.count) { _, _ in studio.restoreReview(ws) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            studio.remember(PaneDetail(ws))
            studio.shutdown()
        }
        .onChange(of: ws.library.selected) { _, _ in studio.sync(ws, reveal: true) }
        .onChange(of: ws.library.tabOrder) { _, _ in studio.sync(ws) }
        .onReceive(NotificationCenter.default.publisher(for: .linyShowChat)) { _ in studio.sync(ws, reveal: true) }
        .onReceive(NotificationCenter.default.publisher(for: .linyOpenEditor)) { note in
            if let url = note.object as? URL { studio.edit(url, line: note.userInfo?["line"] as? Int, ws: ws) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .linyEditorQuote)) { note in
            guard let text = note.object as? String, let sid = ws.library.selected else { return }
            ws.setText(ws.draft.text + (ws.draft.text.isEmpty ? "" : "\n") + text, for: sid)
            studio.choose(.chat(sid), ws: ws)
            ws.focusID += 1
        }
    }
}

private struct StudioBranch: View {
    @EnvironmentObject var studio: PaneStudio
    let node: PaneTree
    @GestureState private var delta: CGFloat = 0
    var body: some View {
        switch node {
        case .group(let g): StudioGroup(group:g, collapsed:false)
        case let .split(key,h,r,a,b):
            GeometryReader { box in
                let total = max(1,(h ? box.size.width : box.size.height)-6)
                let start = total * r
                let left = h ? a.minimum.width : a.minimum.height
                let right = h ? b.minimum.width : b.minimum.height
                let size = max(left,min(total-right,start+delta))
                let layout = h ? AnyLayout(HStackLayout(spacing:0)) : AnyLayout(VStackLayout(spacing:0))
                layout {
                    StudioBranch(node:a).frame(width:h ? size:nil,height:h ? nil:size)
                    Ink.side.frame(width:h ? 6:nil,height:h ? nil:6)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance:1, coordinateSpace:.global)
                            .updating($delta) { drag,d,_ in d = h ? drag.translation.width : drag.translation.height }
                            .onEnded { drag in
                                let offset = h ? drag.translation.width : drag.translation.height
                                studio.resize(key, ratio: max(left,min(total-right,start+offset))/total)
                            })
                        .onTapGesture(count:2) { studio.resize(key,ratio:0.5) }
                        .accessibilityLabel("调整分屏比例")
                        .accessibilityAdjustableAction { d in studio.resize(key,ratio:r+(d == .increment ? 0.05 : -0.05)) }
                    StudioBranch(node:b)
                }
            }
        }
    }
}

private struct PaneDrop: ViewModifier {
    @EnvironmentObject var ws: Workspace
    @EnvironmentObject var studio: PaneStudio
    let group: String?
    @State private var edge: DockEdge?
    func body(content: Content) -> some View {
        GeometryReader { geo in
            content.frame(width:geo.size.width,height:geo.size.height)
                .overlay {
                    if let edge {
                        let f: CGFloat = edge == .center ? 1 : 0.5
                        RoundedRectangle(cornerRadius:8).fill(Ink.accent.opacity(0.15))
                            .overlay(Text(edge.rawValue).padding(6).background(Ink.input, in:Capsule()))
                            .frame(width:geo.size.width*(edge.horizontal ? f:1),height:geo.size.height*(edge.horizontal ? 1:f))
                            .offset(x:edge.horizontal ? (edge.first ? -1:1)*geo.size.width/4:0,
                                    y:edge.horizontal || edge == .center ? 0:(edge.first ? -1:1)*geo.size.height/4)
                            .allowsHitTesting(false)
                    }
                }
                .onDrop(of:[paneType],delegate:PaneDropTarget(size:geo.size,edge:$edge) { id, side in
                    guard let group else { return }
                    let tab = studio.layout.groups.flatMap(\.tabs).first { $0.id == id }
                    guard tab != nil || ws.conversation(id) != nil else { return }
                    studio.move(tab ?? .chat(id),to:group,edge:side,ws:ws)
                })
        }
    }
}
private struct PaneDropTarget: DropDelegate {
    let size: CGSize
    @Binding var edge: DockEdge?
    let perform: @MainActor (String, DockEdge) -> Void
    func dropUpdated(info: DropInfo) -> DropProposal? {
        edge = DockEdge.at(info.location,size:size)
        return DropProposal(operation:.move)
    }
    func dropExited(info: DropInfo) { edge = nil }
    func performDrop(info: DropInfo) -> Bool {
        edge = nil
        guard let item = info.itemProviders(for:[paneType]).first else { return false }
        let side = DockEdge.at(info.location,size:size)
        item.loadDataRepresentation(forTypeIdentifier:paneType.identifier) { data,_ in
            guard let data, let id = String(data:data,encoding:.utf8) else { return }
            Task { @MainActor in perform(id,side) }
        }
        return true
    }
}

private struct StudioGroup: View {
    @EnvironmentObject private var studio: PaneStudio
    @EnvironmentObject private var ws: Workspace
    let group: PaneGroup
    let collapsed: Bool
    private var active: Bool { studio.layout.focus == group.id }
    private var tabs: [PaneTab] { collapsed ? studio.layout.groups.flatMap(\.tabs) : group.tabs }
    private func title(_ tab: PaneTab) -> String {
        switch tab.kind {
        case .terminal: return tab.remote.map { "SSH · " + $0 } ?? ("终端 · " + URL(fileURLWithPath:tab.path).lastPathComponent)
        case .chat: return ws.conversation(tab.id)?.title ?? "对话已关闭"
        case .editor: return URL(fileURLWithPath:tab.path).lastPathComponent
        }
    }
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:3) {
                ScrollViewReader { scroll in
                    ScrollView(.horizontal, showsIndicators:false) {
                        HStack(spacing:2) {
                            ForEach(tabs) { t in
                                Button {
                                    studio.choose(t,ws:ws)
                                } label: {
                                    Label(title(t),systemImage:t.kind == .editor ? "doc.text" : (t.kind == .terminal ? "terminal" : "bubble.left"))
                                        .lineLimit(1).frame(maxWidth:160).padding(.horizontal,7).frame(height:26)
                                        .background(t.id == group.selected ? Ink.input : Color.clear, in:RoundedRectangle(cornerRadius:5))
                                }.buttonStyle(.plain).help(t.path.isEmpty ? title(t) : t.path)
                                    .onDrag { paneProvider(t.id) }.id(t.id)
                                    .contextMenu { actions(t) }
                            }
                        }
                    }.onChange(of:group.selected, initial:true) { _,id in scroll.scrollTo(id) }
                }
                if let tab = group.current {
                    Menu { actions(tab) } label: { Image(systemName:"ellipsis.circle") }
                        .menuIndicator(.hidden).menuStyle(.borderlessButton).fixedSize().accessibilityLabel("分栏操作")
                    IconAction("xmark",tab.kind == .terminal ? "关闭终端并结束进程" : "关闭标签",size:10,length:22) {
                        studio.close(tab,ws:ws)
                    }
                }
            }.font(.system(size:12)).padding(.horizontal,5).frame(height:32).background(Ink.side)
            Rectangle().fill(active ? Ink.accent : Ink.hint.opacity(0.25)).frame(height:1)
            if let tab = group.current {
                content(tab)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .clipped()
                    .id(tab.id)
                    .simultaneousGesture(TapGesture().onEnded {
                        if !active && tab.kind != .chat { studio.choose(tab,ws:ws) }
                    })
            }
        }.clipped().modifier(PaneDrop(group:group.id))
    }

    @ViewBuilder private func actions(_ tab: PaneTab) -> some View {
        if tab.kind == .terminal && !studio.needsRestart(tab) {
            Button("关闭视图，保留终端") { studio.detach(tab, ws: ws) }
            Button("结束终端进程") { studio.close(tab, ws: ws) }
        }
        let targets = studio.layout.groups
        if let origin = studio.layout.owner(tab.id) {
            if origin.tabs.count > 1 {
                ForEach(DockEdge.allCases.filter { $0 != .center }, id:\.self) { edge in
                    Button("拆分到" + edge.rawValue) { studio.move(tab,to:origin.id,edge:edge,ws:ws) }
                }
            }
            ForEach(targets.filter { $0.id != origin.id }) { other in
                if let otherTab = other.current {
                    Button("合并到 " + title(otherTab)) { studio.move(tab,to:other.id,edge:.center,ws:ws) }
                    Button("交换位置 · " + title(otherTab)) { studio.swap(tab.id,otherTab.id) }
                }
            }
            if targets.count > 1 {
                Button(studio.layout.maximized ? "恢复分屏" : "最大化此栏") { studio.zoom(tab,ws:ws) }
            }
            Button("撤销布局调整") { studio.undo(ws) }.disabled(!studio.canUndo)
        }
    }

    @ViewBuilder private func content(_ tab: PaneTab) -> some View {
        switch tab.kind {
        case .terminal:
            if studio.needsRestart(tab) {
                VStack {
                    Text("已恢复布局，上次的终端进程未连接。")
                    Button(tab.remote == nil ? "在原目录新建终端" : "重新连接 SSH 主机") { studio.restart(tab) }
                }
            } else if FileManager.default.fileExists(atPath:tab.path) {
                WorkspaceTerminalView(terminal:studio.terminal(tab))
            } else { Text("找不到原目录 " + tab.path) }
        case .editor:
            let candidate = tab.path.hasPrefix(Identity.root.appendingPathComponent("CandidateEdits").path + "/")
            let doc = studio.document(tab)
            let location = candidate ? "候选副本 · 保存不改变原交付或本机项目" : (doc.networkVolume ? "远端挂载" : "本机")
            VStack(spacing: 0) {
                Text(location + "  " + tab.path)
                    .font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.muted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(5).help(tab.path)
                WorkspaceEditorView(document:doc)
            }
        case .chat:
            if ws.library.selected == tab.id {
                ConversationPane()
                    .simultaneousGesture(TapGesture().onEnded { if !active { studio.choose(tab,ws:ws) } })
            } else if let item = ws.conversation(tab.id) {
                CompanionConversation(item:item) { studio.choose(tab,ws:ws) }
            }
        }
    }
}

// Only the active conversation owns global keyboard commands, modal pickers and
// inspectors. Inactive panes keep their own transcript and draft keyed by SID.
private struct CompanionConversation: View {
    @EnvironmentObject private var ws: Workspace
    let item: Conversation
    let activate: () -> Void
    @FocusState private var editing: Bool
    var body: some View {
        VStack(spacing:8) {
            ScrollView {
                LazyVStack(alignment:.leading,spacing:12) {
                    ForEach(ws.turns[item.id] ?? []) { t in
                        VStack(alignment:.leading,spacing:7) {
                            Text(t.prompt).padding(8).background(Ink.side,in:RoundedRectangle(cornerRadius:9))
                            Text(t.shortModel + " · " + (t.done ? t.summary : "进行中"))
                                .font(.caption).foregroundStyle(Ink.muted)
                            Text(t.answer.isEmpty ? (t.blocks.last?.body ?? "") : t.answer)
                                .fixedSize(horizontal:false,vertical:true)
                            if !t.files.isEmpty {
                                Button("查看 \(t.files.count) 个文件") { activate(); ws.inspect(t) }
                            }
                        }.textSelection(.enabled)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.defaultScrollAnchor(.bottom)
            Button(action:activate) {
                Label("切换到此对话 · " + ws.modelName(item.options), systemImage:"arrow.up.left.and.arrow.down.right")
            }.buttonStyle(.plain).foregroundStyle(Ink.muted)
            if !item.draft.attachments.isEmpty {
                Text(item.draft.attachments.map(\.name).joined(separator:" · ")).lineLimit(1).font(.caption)
            }
            TextField("补充要求…",text:Binding(get:{ ws.conversation(item.id)?.draft.text ?? "" },
                set:{ ws.setText($0,for:item.id) }),axis:.vertical)
                .lineLimit(1...5).textFieldStyle(.roundedBorder).focused($editing)
                .onChange(of:editing) { _,yes in if yes { activate() } }
            HStack {
                Button("添加附件") { activate(); ws.addFiles() }
                Spacer()
                if let t = ws.runningTurn(in:item.id) { Button("停止") { ws.command("cancel",t) } }
                Button("发送") {
                    activate()
                    if ws.library.selected == item.id { ws.send() }
                }.disabled(!item.draft.hasContent)
            }
        }.padding(12)
        .dropDestination(for:URL.self) { urls,_ in
            activate()
            guard ws.library.selected == item.id else { return false }
            ws.attach(urls)
            return true
        }
    }
}

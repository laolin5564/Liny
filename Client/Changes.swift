import AppKit
import Combine
import Darwin
import SwiftUI

private struct ReviewEdit: Identifiable {
    let turn: String
    let note: ReviewNote
    let existing: Bool
    var id: ReviewNote.ID { note.id }
}

extension Turn {
    /// Scope the existing handoff to one text patch, retaining the originating session, agent and job.
    func reviewConflict(at path: String) -> Turn? {
        guard conflicts.contains(path), !written.contains(path), let file = files.first(where: { $0.path == path })
        else { return nil }
        var scoped = self
        scoped.files = [file]
        scoped.conflicts = [path]
        return scoped.conflictedFiles.isEmpty ? nil : scoped
    }
}

/// Keep menu labels across streaming updates without retaining turns or their message blocks.
private final class ReviewHistory {
    struct Item: Identifiable {
        let id, prompt, title: String
    }

    private var session: String?
    private var revision: UInt64?
    private var items: [Item] = []

    @MainActor func resolve(_ ws: Workspace) -> [Item] {
        let selected = ws.library.selected
        let current = selected.flatMap { ws.reviewRevision($0) }
        if selected == session, current != nil, current == revision { return items }
        let turns = ws.history
        var count = 0
        for i in turns.indices.reversed() where !turns[i].files.isEmpty {
            let id = turns[i].id
            let prompt = turns[i].prompt
            if count == items.count || items[count].id != id || items[count].prompt != prompt {
                let item = Item(id: id, prompt: prompt, title: String(prompt.shortened.prefix(28)))
                if count == items.count { items.append(item) } else { items[count] = item }
            }
            count += 1
        }
        if count < items.count { items.removeLast(items.count - count) }
        session = selected
        revision = current
        return items
    }
}

@MainActor extension Workspace {
    // inspect(_:path:) requests a fresh review even when the same file is already visible.
    // Within the panel, changing files and reconnecting use fetchDiff without reopening it.
    var reviewRequests: AnyPublisher<Void, Never> {
        $inspectorVisible.dropFirst().filter { $0 }.map { _ in () }.eraseToAnyPublisher()
    }
}

struct ChangesPanel: View {
    @EnvironmentObject var ws: Workspace
    @State private var reviewHistory = ReviewHistory()
    @State private var navigation = ReviewNavigation()
    @State private var wrap = false
    @State private var editor: ReviewEdit?
    @State private var showSource = false
    @State private var visit = 0
    @State private var refresh = 0

    var body: some View {
        GeometryReader { bounds in panel(height: bounds.size.height) }
    }

    private func panel(height: CGFloat) -> some View {
        let inspected = ws.inspected
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 13, weight: .medium)).foregroundStyle(
                    Ink.muted)
                VStack(alignment: .leading, spacing: 1) {
                    Text("文件变更").font(.system(size: 14, weight: .semibold))
                    if let t = inspected, t.done {
                        Text("已确认写入 \(t.written.count) 个文件")
                            .font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.muted).lineLimit(1)
                            .help("本轮实际写入且尚未撤回的文件数，不含本机已有的相同内容")
                    }
                }
                Spacer(minLength: 3)
                if let t = inspected {
                    ChangeCount(plus: t.totalPlus, minus: t.totalMinus)
                }
                IconAction("xmark", "关闭文件变更", size: 12, length: 24) { ws.inspectorVisible = false }
            }
            .padding(.horizontal, 15).frame(height: 51).background(WindowDragArea())
            DividerLine()
            if let t = inspected {
                ReviewFiles(
                    height: height, files: t.files, conflicts: t.conflicts, written: t.written,
                    pending: t.pendingPaths, merge: t.merge,
                    annotated: ws.library.reviewNotes[t.id].map(\.id.file), current: ws.inspectPath,
                    open: { path in
                        // Re-selecting a file must not tear down its text view and lose the reading position.
                        if ws.inspectPath != path || ws.inspectID != t.id || ws.diffText == nil {
                            ws.fetchDiff(t.id, path)
                        }
                    }, copy: { ws.copy($0) },
                    history: { history(t) }, actions: { fileActions(t, $0) }
                ).id("\(visit)/\(t.id)")
                DividerLine()
                code(t)
                let hasLines = !showSource && ws.diffText?.contains("@@ ") == true
                if hasLines || !ws.library.reviewNotes[t.id].isEmpty {
                    reviewBar(t, hasLines: hasLines)
                }
                DividerLine()
                MergeActions(turn: t).padding(14)
            } else {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "text.page").font(.system(size: 24, weight: .light)).foregroundStyle(Ink.muted)
                    Text("还没有文件变更").font(.system(size: 14, weight: .medium))
                    Text("智能体修改项目后，可以在这里查看差异。")
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    Spacer()
                }.frame(maxWidth: .infinity)
            }
        }
        .background(Ink.canvas)
        .onReceive(ws.reviewRequests) { _ in
            showSource = false
            visit += 1
        }
        .onChange(of: ws.inspectID) { _, _ in showSource = false }
        .sheet(item: $editor) { edit in
            ReviewEditor(note: edit.note, existing: edit.existing) { note in
                if let note {
                    ws.library.reviewNotes.set(note, for: edit.turn)
                } else {
                    ws.library.reviewNotes.remove(edit.id, for: edit.turn)
                }
            }
        }
    }

    private func reviewBar(_ turn: Turn, hasLines: Bool) -> some View {
        let notes = ws.library.reviewNotes[turn.id]
        return HStack(spacing: 6) {
            if hasLines {
                ReviewJump(navigation: navigation) { ws.tell($0) }
                    .id(turn.id + "/" + (ws.inspectPath ?? ""))
                Spacer(minLength: 0)
            }
            RevisionButton(turn: turn)
            if notes.isEmpty {
                Label("点行号批注", systemImage: "text.bubble")
                    .foregroundStyle(Ink.muted).lineLimit(1).help("点行号或右键代码添加批注")
            } else {
                Menu {
                    ForEach(notes) { note in
                        Button {
                            editor = ReviewEdit(turn: turn.id, note: note, existing: true)
                        } label: {
                            Text("\(note.id.file) · \(note.id.location.label)")
                            Text(note.message.shortened)
                        }
                    }
                } label: {
                    Label("\(notes.count) 条批注", systemImage: "text.bubble.fill")
                }.compactMenu().help("查看、编辑或删除本轮批注")
                if !hasLines { Spacer(minLength: 0) }
                Button {
                    var draft = ws.draft
                    draft.text = ws.library.reviewNotes.append(to: draft.text, for: turn.id)
                    ws.draft = draft
                    ws.focusID += 1
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("追加到草稿").fixedSize()
                        Image(systemName: "text.badge.plus")
                    }
                }
                .buttonStyle(SoftStyle()).accessibilityLabel("追加到草稿")
                .help("将本轮所有文件的批注放到对话草稿末尾")
            }
        }.font(.system(size: 12))
            .padding(.horizontal, 13).frame(maxWidth: .infinity, minHeight: 35, alignment: .leading)
            .background(Ink.flat)
    }

    private func history(_ t: Turn) -> some View {
        let items = reviewHistory.resolve(ws)
        let session = t.sid
        let selected = t.id
        let title =
            selected == items.first?.id
            ? "最近一次变更" : String((items.first { $0.id == selected }?.title ?? t.prompt.shortened).prefix(12))
        return Menu {
            ForEach(items) { item in
                Button {
                    guard ws.library.selected == session,
                        let turn = ws.indexedTurn(item.id, in: session), !turn.files.isEmpty
                    else { return }
                    ws.inspect(turn)
                } label: {
                    if selected == item.id { Label(item.title, systemImage: "checkmark") } else { Text(item.title) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: 95, alignment: .trailing)
                Image(systemName: "chevron.down").font(.system(size: 9))
            }.foregroundStyle(Ink.muted).font(.system(size: 11.5))
        }.compactMenu().accessibilityLabel("选择变更轮次").accessibilityValue(title)
            .help("选择会话中不同轮次的修改")
    }

    private func target(_ t: Turn, _ change: Change) -> ProjectSource? {
        guard ws.current?.id == t.sid, ws.currentProject?.matchesFolder(t.project) == true else { return nil }
        return ProjectSource(
            turn: t.id, session: t.sid, project: FileSearch.physicalRoot(t.project), path: change.path)
    }

    @ViewBuilder private func fileActions(_ t: Turn, _ path: String) -> some View {
        if let conflict = t.reviewConflict(at: path) {
            Button("仅将此文件的冲突交给 \(t.person) 处理") {
                // Resolve against the latest recorded result, even if the menu stayed open during a merge.
                guard let current = ws.inspected, current.id == t.id, ws.localOps[t.id] == nil,
                    let scoped = current.reviewConflict(at: path)
                else { return }
                ws.resolveConflicts(scoped)
            }.disabled(ws.localOps[t.id] != nil || !ws.canResolveConflicts(conflict))
            Divider()
        }
        Button("编辑候选副本…") {
            ws.bridge.post(["op": "editorCopy", "jid": t.id, "path": path])
        }
        Button("复制相对路径") { ws.copy(path) }
        if let change = t.files.first(where: { $0.path == path }), let file = target(t, change) {
            Button("复制完整路径") { ws.copy(file.fullPath) }
            Divider()
            Button("在 Liny 编辑本机文件") {
                NotificationCenter.default.post(name: .linyOpenEditor, object: URL(fileURLWithPath: file.fullPath))
            }
            Button("在 Cursor 中打开") { open(file, cursor: true) }
            Button("在 Finder 中显示") { open(file, cursor: false) }
        }
    }

    private func open(_ file: ProjectSource, cursor: Bool) {
        Task {
            let present = await Task.detached(priority: .userInitiated) { file.version() != nil }.value
            guard file.matches(ws) else { return }
            guard present else { return ws.tell(ProjectSource.unavailable) }
            let url = URL(fileURLWithPath: file.fullPath, isDirectory: false)
            if cursor { ws.openInCursor(url) } else { ws.reveal(url) }
        }
    }

    private func copySource(_ file: ProjectSource) {
        Task {
            let content = await Task.detached(priority: .userInitiated) { file.read() }.value
            guard file.matches(ws), ws.inspectPath == file.path else { return }
            switch content {
            case .text(let page, _): ws.copy(page.text)
            case .notice(let message): ws.tell(message)
            }
        }
    }

    @ViewBuilder private func code(_ t: Turn) -> some View {
        if let file = ws.inspectPath {
            let change = t.files.first(where: { $0.path == file })
            let source = change.flatMap { target(t, $0) }
            let patch = ws.diffText
            let failed = patch?.hasPrefix("无法载入差异。") == true
            let binary = change?.binary == true
            let hasPatch = patch?.isEmpty == false && !failed && !binary
            HStack(spacing: 3) {
                Text(verbatim: file).font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .lineLimit(1).truncationMode(.head).help(file).textSelection(.enabled)
                Spacer(minLength: 3)
                if source != nil {
                    Picker("查看内容", selection: $showSource) {
                        Text("差异").tag(false)
                        Text("本机源码").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
                    .accessibilityIdentifier("changeContent")
                    .help("差异来自所选轮次，本机源码显示项目中当前保存的文件。")
                }
                if showSource, let source {
                    IconAction("arrow.clockwise", "重新读取本机文件", size: 12, length: 24) { refresh += 1 }
                    IconAction("doc.on.doc", "复制本机完整源码", size: 12, length: 24) { copySource(source) }
                } else if hasPatch {
                    IconAction("text.justify.left", wrap ? "关闭自动换行" : "自动换行", active: wrap, size: 12, length: 24) {
                        wrap.toggle()
                    }
                    IconAction("doc.on.doc", "复制补丁", size: 12, length: 24) {
                        if let patch { ws.copy(patch) }
                    }
                }
                Menu {
                    fileActions(t, file)
                    if !binary {
                        Divider()
                        Button("重新载入差异") {
                            showSource = false
                            ws.fetchDiff(t.id, file)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 22, height: 22)
                }.compactMenu().accessibilityLabel("文件操作").help("文件操作")
            }.padding(.horizontal, 12).frame(height: 37).background(Ink.flat)
            if showSource, let source {
                ProjectSourcePane(file: source, refresh: $refresh)
                    .id(source)
                    .onChange(of: t.merge) { _, _ in refresh += 1 }
                    .onChange(of: ws.localOps[t.id]) { _, op in if op == nil { refresh += 1 } }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) {
                        _ in
                        refresh += 1
                    }
            } else if let body = patch, hasPatch {
                let notes = ws.library.reviewNotes[t.id].filter { $0.id.file == file }
                DiffText(value: body, wrap: wrap, marked: Set(notes.map { $0.id.location }), navigation: navigation,
                         locationKey: "Liny.Diff." + t.id + "/" + file) {
                    rows, index in
                    guard let note = ReviewNote(file: file, rows: rows, index: index) else { return }
                    let saved = notes.first { $0.id == note.id }
                    editor = ReviewEdit(turn: t.id, note: saved ?? note, existing: saved != nil)
                }
                .id(t.id + "/" + file).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if binary || patch != nil {
                VStack(spacing: 9) {
                    let notice = binary ? "二进制文件无法显示逐行差异。" : "没有可显示的差异。"
                    Text(verbatim: failed ? (patch ?? notice) : notice)
                        .multilineTextAlignment(.center).textSelection(.enabled)
                    if failed || !binary {
                        Button("重新载入差异") { ws.fetchDiff(t.id, file) }.buttonStyle(.link)
                    }
                }
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 8) {
                    Waiting()
                    Text(ws.ready ? "正在载入差异…" : "等待本机引擎连接…").font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            Spacer()
        }
    }
}

/// Changing the filter must not request a diff or move the user's selection.
struct ReviewFileIndex {
    enum Scope: String, CaseIterable {
        case all = "全部"
        case conflicts = "有冲突"
        case annotated = "有批注"
        case written = "已写入"
        case added = "新增"
        case modified = "修改"
        case deleted = "删除"
    }

    struct Input: Equatable {
        let files: [Change]
        let conflicts, written, annotated: [String]
        let query: String
        let scope: Scope
        var pending: [String]? = nil
        var merge: String = ""
    }

    /// A streaming reply can invalidate the surrounding panel without changing this list.
    final class Cache {
        private var cached: (input: Input, index: ReviewFileIndex)?

        func resolve(_ input: Input) -> ReviewFileIndex {
            if let cached, cached.input == input { return cached.index }
            let index = ReviewFileIndex(
                files: input.files, conflicts: input.conflicts, written: input.written,
                annotated: input.annotated, query: input.query, scope: input.scope,
                pending: input.pending, merge: input.merge)
            cached = (input, index)
            return index
        }
    }

    let conflicts, written, annotated: Set<String>
    private let pending: Set<String>?
    private let merge: String
    let rows: [Change]

    enum Writeback {
        case written, undoConflict, conflict, matched, pending, unreported
    }

    func writeback(_ path: String) -> Writeback {
        if written.contains(path) { return conflicts.contains(path) ? .undoConflict : .written }
        if conflicts.contains(path) { return .conflict }
        if merge == "applied" || merge == "unchanged" { return .matched }
        if merge == "preview" || merge == "partial" || merge == "conflict" {
            if let pending { return pending.contains(path) ? .pending : .matched }
            if merge == "preview" { return .pending }
        }
        // Legacy turns and partial undos may not identify which other files already matched.
        return .unreported
    }

    init(
        files: [Change], conflicts: [String], written: [String], annotated: [String],
        query: String, scope: Scope, pending: [String]? = nil, merge: String = ""
    ) {
        let conflicts = Set(conflicts)
        let written = Set(written)
        let annotated = Set(annotated)
        self.conflicts = conflicts
        self.written = written
        self.annotated = annotated
        self.pending = pending.map { Set($0) }
        self.merge = merge
        // Accept a pasted project-relative path such as ./Client/Changes.swift.
        let terms = query.split(whereSeparator: \.isWhitespace).map {
            $0.hasPrefix("./") && $0.count > 2 ? String($0.dropFirst(2)) : String($0)
        }
        if scope == .all && terms.isEmpty {
            rows = files
            return
        }
        rows = files.filter { file in
            switch scope {
            case .all: break
            case .conflicts: guard conflicts.contains(file.path) else { return false }
            case .written: guard written.contains(file.path) else { return false }
            case .annotated: guard annotated.contains(file.path) else { return false }
            case .added: guard file.kind == "added" else { return false }
            case .deleted: guard file.kind == "deleted" else { return false }
            case .modified: guard file.kind != "added", file.kind != "deleted" else { return false }
            }
            return terms.allSatisfy { file.path.localizedStandardContains($0) }
        }
    }

    func neighbors(of current: String?) -> (previous: String?, next: String?, visible: Bool) {
        guard let current, let index = rows.firstIndex(where: { $0.path == current }) else {
            return (rows.last?.path, rows.first?.path, false)
        }
        return (
            index > 0 ? rows[index - 1].path : nil,
            index + 1 < rows.count ? rows[index + 1].path : nil,
            true
        )
    }

    static func listHeight(available: CGFloat, filtering: Bool, count: Int) -> CGFloat {
        // At the smallest window height leave room for the source, its paging bar and review controls.
        let budget = min(180, available - 407) - (filtering ? 37 : 0)
        return min(max(41, budget), CGFloat(count) * 32 + 9)
    }
}

private struct ReviewFiles<History: View, Actions: View>: View {
    let height: CGFloat
    let files: [Change]
    let conflicts, written: [String]
    let pending: [String]?
    let merge: String
    let annotated: [String]
    let current: String?
    let open: (String) -> Void
    let copy: (String) -> Void
    @ViewBuilder let history: () -> History
    @ViewBuilder let actions: (String) -> Actions
    @State private var collapsed = false
    @State private var filtering = false
    @State private var query = ""
    @State private var scope = ReviewFileIndex.Scope.all
    @FocusState private var typing: Bool
    @State private var cache = ReviewFileIndex.Cache()

    private var currentIndex: ReviewFileIndex {
        cache.resolve(
            .init(
                files: files, conflicts: conflicts, written: written, annotated: annotated,
                query: query, scope: scope, pending: pending, merge: merge))
    }

    private func step(forward: Bool) {
        let paths = currentIndex.neighbors(of: current)
        if let path = forward ? paths.next : paths.previous { open(path) }
    }

    var body: some View {
        let index = currentIndex
        let (previous, next, visible) = index.neighbors(of: current)
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                IconAction(
                    collapsed ? "chevron.right" : "chevron.down", collapsed ? "展开文件" : "收起文件",
                    size: 10, length: 20
                ) { collapsed.toggle() }
                Text(filtering ? "\(index.rows.count)/\(files.count)" : "\(files.count) 个文件")
                    .font(.system(size: 12, weight: .medium)).monospacedDigit().lineLimit(1)
                    .help("本轮共有 \(files.count) 个文件，当前显示 \(index.rows.count) 个")
                IconAction(
                    "line.3.horizontal.decrease.circle", filtering ? "清除并关闭筛选" : "按路径和状态筛选",
                    active: filtering, size: 13, length: 22
                ) {
                    if filtering {
                        clearFilter()
                    } else {
                        collapsed = false
                        filtering = true
                        typing = true
                    }
                }
                Spacer(minLength: 0)
                history()
                if files.count > 1 {
                    Divider().frame(height: 12).padding(.horizontal, 2)
                    IconAction("chevron.up", "上一个文件", size: 11, length: 21) {
                        step(forward: false)
                    }.disabled(previous == nil)
                    IconAction("chevron.down", "下一个文件", size: 11, length: 21) {
                        step(forward: true)
                    }.disabled(next == nil)
                }
            }
            .padding(.horizontal, 9).frame(height: 34).background(Ink.flat.opacity(0.45))

            if !collapsed {
                if filtering { filterBar(index, currentVisible: visible) }
                if index.rows.isEmpty {
                    HStack(spacing: 8) {
                        if files.isEmpty {
                            Text("本轮没有文件变更")
                        } else {
                            Text(scope == .all ? "没有匹配的文件" : "「\(scope.rawValue)」中没有匹配的文件")
                                .lineLimit(1)
                            Button("清除筛选") { clearFilter() }.buttonStyle(.link).fixedSize()
                        }
                    }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .frame(maxWidth: .infinity, minHeight: 41)
                } else {
                    list(index)
                }
            }
        }
    }

    private func clearFilter() {
        scope = .all
        query = ""
        filtering = false
        typing = false
    }

    private func filterBar(_ index: ReviewFileIndex, currentVisible: Bool) -> some View {
        HStack(spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted).accessibilityHidden(true)
                TextField("筛选文件名或路径", text: $query)
                    .textFieldStyle(.plain).focused($typing)
                    .onSubmit {
                        guard let first = currentIndex.rows.first else { return }
                        open(first.path)
                    }
                    .onExitCommand { clearFilter() }
                    .help("空格分隔多个关键词，回车查看首项，Esc 清除筛选")
                    .accessibilityIdentifier("review.filter")
                if !query.isEmpty {
                    IconAction("xmark.circle.fill", "清空路径", size: 12, length: 18) {
                        query = ""
                        typing = true
                    }
                }
            }
            .padding(.horizontal, 7).frame(height: 27)
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(typing ? Ink.accent : Ink.rim))
            Picker("变更状态", selection: $scope) {
                ForEach(ReviewFileIndex.Scope.allCases, id: \.self) { value in
                    Text(value.rawValue).tag(value)
                }
            }
            .labelsHidden().controlSize(.small).fixedSize().help("按变更状态筛选")
            if current != nil, !index.rows.isEmpty, !currentVisible {
                IconAction("scope", "当前文件不在结果中，清除筛选并定位", size: 12, length: 22) {
                    clearFilter()
                }
            }
            IconAction("doc.on.doc", "复制筛选出的 \(index.rows.count) 个相对路径", size: 12, length: 22) {
                let paths = currentIndex.rows.map(\.path)
                if !paths.isEmpty { copy(paths.joined(separator: "\n")) }
            }.disabled(index.rows.isEmpty)
        }
        .font(.system(size: 12)).padding(.horizontal, 11).padding(.vertical, 5)
    }

    private func list(_ index: ReviewFileIndex) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(index.rows) { file in
                        Button {
                            open(file.path)
                        } label: {
                            row(file, index)
                        }
                        .buttonStyle(HoverStyle(chosen: file.path == current))
                        .accessibilityAddTraits(file.path == current ? .isSelected : [])
                        .help(file.path).id(file.path).contextMenu { actions(file.path) }
                    }
                }.padding(.vertical, 5).padding(.horizontal, 7)
            }
            .frame(
                height: ReviewFileIndex.listHeight(available: height, filtering: filtering, count: index.rows.count)
            )
            .onChange(of: current, initial: true) { _, path in if let path { reader.scrollTo(path) } }
            .onChange(of: query) { _, _ in scrollAfterFiltering(reader) }
            .onChange(of: scope) { _, _ in scrollAfterFiltering(reader) }
        }
    }

    private func scrollAfterFiltering(_ reader: ScrollViewProxy) {
        if query.isEmpty, scope == .all, let current {
            reader.scrollTo(current)
        } else if let first = currentIndex.rows.first {
            reader.scrollTo(first.path, anchor: .top)
        }
    }

    private func row(_ file: Change, _ index: ReviewFileIndex) -> some View {
        HStack(spacing: 7) {
            Image(
                systemName: file.kind == "added" ? "plus.square" : file.kind == "deleted" ? "minus.square" : "doc.text"
            )
            .font(.system(size: 12)).accessibilityLabel(file.label)
            .foregroundStyle(file.kind == "added" ? Ink.green : file.kind == "deleted" ? Ink.red : Ink.muted)
            .frame(width: 15)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: file.title).lineLimit(1).truncationMode(.middle)
                if !file.folder.isEmpty {
                    Text(verbatim: file.folder).lineLimit(1).truncationMode(.head)
                        .font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: file.path))
            if index.annotated.contains(file.path) {
                Image(systemName: "text.bubble.fill").font(.system(size: 11)).foregroundStyle(Ink.accent)
                    .help("有批注").accessibilityLabel("有批注")
            }
            Group {
                switch index.writeback(file.path) {
                case .written:
                    Label("已写入", systemImage: "checkmark").foregroundStyle(Ink.green)
                case .undoConflict:
                    Label("已写入 · 撤回冲突", systemImage: "exclamationmark.triangle").foregroundStyle(Ink.amber)
                        .help("本轮已写入，撤回遇到冲突").accessibilityLabel("已写入，撤回冲突")
                case .conflict:
                    Label("冲突", systemImage: "exclamationmark.triangle").foregroundStyle(Ink.amber)
                case .matched:
                    Text("无需写入").foregroundStyle(Ink.muted).help("合并时本机已有相同内容，没有写入")
                case .pending:
                    Text("待合并").foregroundStyle(Ink.muted)
                case .unreported:
                    EmptyView()
                }
            }
            .font(.system(size: 11)).fixedSize()
            if file.binary {
                Text("二进制").foregroundStyle(Ink.muted).font(.system(size: 11)).fixedSize()
            } else {
                ChangeCount(plus: file.plus, minus: file.minus)
            }
        }.font(.system(size: 12.5)).padding(.horizontal, 8).frame(height: 30)
    }
}

private struct ReviewEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var note: ReviewNote
    let existing: Bool
    let save: (ReviewNote?) -> Void
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(existing ? "编辑批注" : "添加批注").font(.headline)
            HStack {
                Text(note.id.file).lineLimit(1).truncationMode(.middle).help(note.id.file)
                Spacer()
                Text(note.id.location.label).fixedSize()
            }.font(.system(size: 12)).foregroundStyle(Ink.muted)
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: note.excerpt)
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .fixedSize().padding(8)
            }.frame(height: 70).background(Ink.flat, in: RoundedRectangle(cornerRadius: 6))
            TextField("这里需要怎样改？", text: $note.message, axis: .vertical)
                .lineLimit(3...7).textFieldStyle(.roundedBorder).focused($typing)
            HStack {
                if existing {
                    Button("删除批注", role: .destructive) {
                        save(nil)
                        dismiss()
                    }
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存批注") {
                    save(note)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction).disabled(note.message.trimmed.isEmpty)
            }
        }.padding(20).frame(width: 440).onAppear { typing = true }
    }
}

extension NSAttributedString.Key {
    fileprivate static let reviewPadding = NSAttributedString.Key("LinyReviewPadding")
}

/// A weak connection keeps jumps local to the currently displayed patch.
@MainActor final class ReviewNavigation {
    fileprivate weak var text: ReviewTextView?
}

private struct ReviewJump: View {
    let navigation: ReviewNavigation
    let notify: (String) -> Void
    @State private var old = false
    @State private var line = ""

    var body: some View {
        HStack(spacing: 2) {
            IconAction("chevron.up", "上一处改动  ⌥⌘↑", size: 11, length: 20) { navigation.text?.step(forward: false) }
            IconAction("chevron.down", "下一处改动  ⌥⌘↓", size: 11, length: 20) { navigation.text?.step(forward: true) }
            Menu {
                Button("新行") { old = false }
                Button("旧行") { old = true }
            } label: {
                HStack(spacing: 2) {
                    Text(old ? "旧行" : "新行")
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }
            }.compactMenu().help("选择要定位的行号列")
            TextField("行号", text: $line)
                .controlSize(.small).frame(width: 58).accessibilityIdentifier("review.line")
                .help("输入行号并按回车，选中差异中的对应行")
                .onSubmit {
                    guard let number = Int(line.trimmed), number > 0 else { return notify("请输入正整数行号。") }
                    guard let text = navigation.text else { return }
                    let row = text.rows.firstIndex { (old ? $0.location?.old : $0.location?.new) == number }
                    guard let row else { return notify("这份差异没有显示\(old ? "旧行" : "新行") \(number)。") }
                    text.selectRow(row)
                }
        }
    }
}

/// UTF-16 ranges come from the displayed string, independent of soft wrapping and source line endings.
struct ReviewLayout {
    private(set) var gutters: [NSRange] = []
    private(set) var changes: [Int] = []
    private var changing = false

    mutating func append(_ row: ReviewLine, at offset: Int, columns: Int) {
        let change = row.location.map { $0.old == nil || $0.new == nil } ?? false
        if change && !changing { changes.append(gutters.count) }
        if change || !row.text.hasPrefix("\\") { changing = change }
        gutters.append(NSRange(location: offset, length: row.location == nil ? 2 : columns))
    }

    private func boundary(_ count: Int, before: (Int) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if before(mid) { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func row(at offset: Int) -> Int? {
        let after = boundary(gutters.count) { gutters[$0].location <= offset }
        return after > 0 ? after - 1 : nil
    }

    func step(from cursor: Int, forward: Bool) -> Int? {
        guard !changes.isEmpty else { return nil }
        let next = boundary(changes.count) {
            let start = NSMaxRange(gutters[changes[$0]])
            return forward ? start <= cursor : start < cursor
        }
        if forward { return changes[next == changes.count ? 0 : next] }
        return changes[next == 0 ? changes.count - 1 : next - 1]
    }
}

/// Gutter metadata never enters the selected patch text. Code behaves like normal NSTextView text.
private final class ReviewTextView: NSTextView {
    var rows: [ReviewLine] = []
    var positions = ReviewLayout()
    var review: (([ReviewLine], Int) -> Void)?

    func selectRow(_ index: Int) {
        let range = NSRange(location: NSMaxRange(positions.gutters[index]), length: rows[index].text.utf16.count)
        window?.makeFirstResponder(self)
        setSelectedRange(range)
        scrollRangeToVisible(NSRange(location: range.location, length: 0))
    }

    func step(forward: Bool) {
        if let row = positions.step(from: selectedRange().location, forward: forward) { selectRow(row) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == [.command, .option], event.keyCode == 125 || event.keyCode == 126 {
            step(forward: event.keyCode == 125)
            return true
        }
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command && key == "f" { return findInPatch(.showFindInterface) }
        if flags == .command && key == "g" { return findInPatch(.nextMatch) }
        if flags == [.command, .shift] && key == "g" { return findInPatch(.previousMatch) }
        return super.performKeyEquivalent(with: event)
    }

    private func findInPatch(_ action: NSTextFinder.Action) -> Bool {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        performTextFinderAction(sender)
        return true
    }

    // Never copy the rendered line numbers or the two display spaces before a hunk header.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let textStorage else { return false }
        let source = textStorage.string as NSString
        let selections = selectedRanges.compactMap { value -> String? in
            let range = value.rangeValue
            guard range.length > 0, range.location <= source.length, range.length <= source.length - range.location
            else { return nil }
            var part = ""
            textStorage.enumerateAttribute(.reviewPadding, in: range, options: .longestEffectiveRangeNotRequired) {
                padding, slice, _ in
                if padding == nil { part.append(source.substring(with: slice)) }
            }
            return part.isEmpty ? nil : part
        }
        return !selections.isEmpty && pasteboard.setString(selections.joined(separator: "\n"), forType: .string)
    }

    private func row(at event: NSEvent, gutterOnly: Bool) -> Int? {
        guard let layoutManager, let textContainer, let textStorage else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let pt = NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: pt, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
            layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(pt)
        else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        guard index < textStorage.length, let row = positions.row(at: index), rows[row].location != nil,
            !gutterOnly || NSLocationInRange(index, positions.gutters[row])
        else { return nil }
        return row
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty,
            let index = row(at: event, gutterOnly: true)
        {
            review?(rows, index)
        } else {
            super.mouseDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event)
        guard let index = row(at: event, gutterOnly: false) else { return menu }
        let result = menu ?? NSMenu()
        let action = NSMenuItem(title: "批注此行…", action: #selector(comment(_:)), keyEquivalent: "")
        action.tag = index
        action.target = self
        result.insertItem(.separator(), at: 0)
        result.insertItem(action, at: 0)
        return result
    }

    @objc private func comment(_ item: NSMenuItem) { review?(rows, item.tag) }
}

/// A local source preview always belongs to the selected project and turn.
/// Read from a verified descriptor. O_NOFOLLOW_ANY covers every path component.
struct ProjectSource: Hashable, Sendable {
    let turn, session, project, path: String
    var fullPath: String { project + "/" + path }
    static let unavailable = "本机项目中找不到可读取的普通文件。请检查文件位置和读取权限。"
    private static let pagingThreshold = 2 * 1024 * 1024

    init?(turn: String, session: String, project: String, path: String) {
        // Darwin parses slash bytes, even next to a Unicode combining mark.
        let slash = UInt8(ascii: "/")
        guard project.utf8.first == slash, !project.utf8.contains(0), !path.utf8.contains(0),
            !project.utf8.split(separator: slash).contains(where: { $0.elementsEqual("..".utf8) }),
            path.utf8.split(separator: slash, omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8) })
        else { return nil }
        self.turn = turn
        self.session = session
        self.project = project
        self.path = path
    }

    @MainActor func matches(_ ws: Workspace) -> Bool {
        ws.current?.id == session && ws.inspected?.id == turn && ws.currentProject?.matchesFolder(project) == true
    }

    struct Version: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds, nanoseconds: Int
    }

    enum Content: Sendable {
        case text(SourcePage, Version)
        case notice(String)
    }

    private func version(_ fd: Int32) -> Version? {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Version(
            device: info.st_dev, inode: info.st_ino, size: info.st_size,
            seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    func version() -> Version? {
        let fd = Darwin.open(fullPath, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        return version(fd)
    }

    // Passing nil is reserved for the explicit "copy full source" command.
    func read(around line: Int? = nil) -> Content {
        guard let current = version() else { return .notice(Self.unavailable) }
        let fd = Darwin.open(fullPath, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .notice(Self.unavailable) }
        defer { Darwin.close(fd) }
        guard version(fd) == current else { return .notice(Self.unavailable) }
        do {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let page: SourcePage
            if let line, current.size > Self.pagingThreshold {
                page = try SourcePage.read(file, around: line)
            } else {
                var bytes = try file.readToEnd() ?? Data()
                guard bytes.count == current.size else { return .notice(Self.unavailable) }
                if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
                let utf16 = bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF])
                guard let text = String(data: bytes, encoding: utf16 ? .utf16 : .utf8),
                    !text.utf8.contains(where: { $0 < 9 || (14...31).contains($0) })
                else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                if text.isEmpty { return .notice("本机文件为空。") }
                page = SourcePage(text: text, firstLine: 1, hasMore: false)
            }
            guard version(fd) == current, version() == current else {
                return .notice("文件已变化，请刷新本机源码。")
            }
            return .text(page, current)
        } catch CocoaError.fileReadInapplicableStringEncoding {
            return .notice("这是二进制文件或暂不支持的文本编码，无法预览源码。")
        } catch {
            return .notice(Self.unavailable)
        }
    }

    func quote(_ fragments: [SourceFragment]) -> String {
        fragments.map { quote($0.first, $0.last, $0.text) }.joined(separator: "\n")
    }

    func quote(_ start: Int, _ end: Int, _ selection: String) -> String {
        let lines = start == end ? "第 \(start) 行" : "第 \(start)–\(end) 行"
        let ticks = selection.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
        let fence = String(repeating: "`", count: max(3, ticks + 1))
        let newline = selection.utf8.last == 10 || selection.utf8.last == 13 ? "" : "\n"
        return "\(path) \(lines)\n\(fence)\n\(selection)\(newline)\(fence)\n"
    }
}

/// One reader for Quick Open and the local side of the diff. Quotes use the displayed version.
struct SourceReader<Footer: View>: View {
    let file: ProjectSource
    let line: Int?
    let refresh: Int
    var controls: SourcePreviewControls? = nil
    let quote: ([SourceFragment], ProjectSource.Version) -> Void
    @ViewBuilder let footer: (SourceLines?, Int, ProjectSource.Version?) -> Footer

    private struct Request: Equatable {
        let line: Int
        let refresh: Int
    }

    private enum Result {
        case page(SourceLines, ProjectSource.Version)
        case notice(String)
    }

    @State private var pageLine: Int?
    @State private var result: Result?
    @State private var loadedRefresh: Int?

    var body: some View {
        let target = pageLine ?? line ?? 1
        let request = Request(line: target, refresh: refresh)
        return VStack(spacing: 0) {
            switch result {
            case .page(let source, let version) where covers(source, target):
                if source.firstLine > 1 || source.hasMore {
                    HStack(spacing: 10) {
                        Text("第 \(source.firstLine)–\(source.lastLine) 行").monospacedDigit()
                        Spacer()
                        Button("上一页") { pageLine = source.firstLine - 1 }.disabled(source.firstLine == 1)
                        Button("下一页") { pageLine = source.lastLine + 1 }.disabled(!source.hasMore)
                    }
                    .controlSize(.small).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .padding(.horizontal, 12).frame(height: 32).background(Ink.flat)
                }
                SourcePreview(source: source, filename: file.path, line: pageLine ?? line, controls: controls) {
                    quote($0, version)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
                footer(source, target, version)
            case .notice(let message):
                Text(message).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .multilineTextAlignment(.center).padding(18).frame(maxWidth: .infinity, maxHeight: .infinity)
                footer(nil, target, nil)
            default:
                Waiting().frame(maxWidth: .infinity, maxHeight: .infinity)
                footer(nil, target, nil)
            }
        }
        .onChange(of: line) { _, _ in pageLine = nil }
        .task(id: request) {
            if loadedRefresh == refresh, case .page(let source, _) = result, covers(source, target) { return }
            let task = Task.detached(priority: .userInitiated) { [file] () -> Result in
                switch file.read(around: target) {
                case .text(let page, let version):
                    return .page(SourceLines(page.text, firstLine: page.firstLine, hasMore: page.hasMore), version)
                case .notice(let message): return .notice(message)
                }
            }
            let value = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled else { return }
            result = value
            loadedRefresh = refresh
        }
    }

    private func covers(_ source: SourceLines, _ target: Int) -> Bool {
        target >= source.firstLine && (target <= source.lastLine || !source.hasMore)
    }
}

private struct ProjectSourcePane: View {
    @EnvironmentObject private var ws: Workspace
    let file: ProjectSource
    @Binding var refresh: Int
    @StateObject private var controls = SourcePreviewControls()

    var body: some View {
        SourceReader(file: file, line: nil, refresh: refresh, controls: controls) { fragments, version in
            Task {
                let current = await Task.detached(priority: .userInitiated) { file.version() }.value
                guard file.matches(ws), ws.inspectPath == file.path else { return }
                guard current == version else {
                    refresh += 1
                    return ws.tell("本机文件已变化，请重新选择要引用的内容。")
                }
                ws.fill(file.quote(fragments))
            }
        } footer: { page, target, _ in
            if let page {
                let paged = page.firstLine > 1 || page.hasMore
                DividerLine()
                HStack(spacing: 6) {
                    IconAction("magnifyingglass", paged ? "在当前页查找" : "在源码中查找", size: 12, length: 24) {
                        controls.find()
                    }
                    if paged {
                        Button("复制本页") { ws.copy(page.text) }.buttonStyle(.plain)
                            .help("复制当前页的完整内容")
                    }
                    Spacer(minLength: 2)
                    Button {
                        controls.quote()
                    } label: {
                        Label(controls.quoteTitle(for: page, target: target), systemImage: "text.quote")
                            .lineLimit(1)
                    }
                    .buttonStyle(SoftStyle())
                    .help("将代码和原始行号追加到对话草稿")
                }
                .font(.system(size: 12)).padding(.horizontal, 10).frame(height: 37)
            }
        }
    }
}

/// A single selectable text view also supports selection spanning multiple hunks.
struct DiffText: NSViewRepresentable {
    var value: String
    var wrap: Bool
    var marked: Set<ReviewLine.Location> = []
    var navigation: ReviewNavigation? = nil
    var locationKey: String? = nil
    var onComment: (([ReviewLine], Int) -> Void)?
    @Environment(\.colorScheme) private var appearance
    final class Cache {
        var locationKey: String?
        var previous: String?
        var wrap: Bool?
        var tone: ColorScheme?
        var marked: Set<ReviewLine.Location> = []
    }
    func makeCoordinator() -> Cache { Cache() }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Cache) {
        if let key = coordinator.locationKey {
            let y = view.contentView.bounds.origin.y
            UserDefaults.standard.set(Double(y), forKey: key)
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroller = NSScrollView()
        scroller.hasVerticalScroller = true
        scroller.hasHorizontalScroller = true
        scroller.autohidesScrollers = true
        scroller.drawsBackground = false
        let text = ReviewTextView(usingTextLayoutManager: false)
        text.drawsBackground = false
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.usesFindBar = true
        text.allowsUndo = false
        text.textContainerInset = NSSize(width: 0, height: 8)
        text.textContainer?.lineFragmentPadding = 0
        text.isVerticallyResizable = true
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.minSize = NSSize(width: 0, height: 0)
        text.setAccessibilityLabel("补丁内容")
        scroller.documentView = text
        return scroller
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        let cache = context.coordinator
        guard let text = view.documentView as? ReviewTextView else { return }
        cache.locationKey = locationKey
        navigation?.text = text
        text.review = onComment
        let reflow = cache.wrap != wrap
        if reflow {
            cache.wrap = wrap
            view.hasHorizontalScroller = !wrap
            text.isHorizontallyResizable = !wrap
            text.autoresizingMask = wrap ? .width : []
            text.textContainer?.containerSize = NSSize(
                width: wrap ? max(260, view.contentSize.width) : CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude)
            text.textContainer?.widthTracksTextView = wrap
            if wrap { text.setFrameSize(NSSize(width: view.contentSize.width, height: text.frame.height)) }
        }
        let changed = cache.previous.map { !Workspace.sameDraftText($0, value) } ?? true
        if changed || appearance != cache.tone {
            let selections = text.selectedRanges
            let origin = view.contentView.bounds.origin
            cache.previous = value
            cache.tone = appearance
            cache.marked = marked
            if changed { text.rows = ReviewLine.parse(value) }
            let formatted = Self.format(text.rows, dark: appearance == .dark, marked: marked)
            text.positions = formatted.positions
            text.textStorage?.setAttributedString(formatted.text)
            text.sizeToFit()
            if changed {
                text.scrollToBeginningOfDocument(nil)
                if let locationKey {
                    let y = UserDefaults.standard.double(forKey: locationKey)
                    if y > 0 {
                        view.contentView.scroll(to: NSPoint(x: 0, y: min(y, max(0, text.frame.height - view.contentSize.height))))
                        view.reflectScrolledClipView(view.contentView)
                    }
                }
            } else {
                // Updating colors does not change any character offsets.
                text.selectedRanges = selections
                view.contentView.scroll(to: origin)
                view.reflectScrolledClipView(view.contentView)
            }
        } else {
            if marked != cache.marked, let storage = text.textStorage {
                // A note changes only its gutter. Keep the text, selection, layout and find results intact.
                let delta = cache.marked.symmetricDifference(marked)
                cache.marked = marked
                storage.beginEditing()
                for (index, row) in text.rows.enumerated() {
                    guard let location = row.location, delta.contains(location) else { continue }
                    let style = Self.noteStyle(dark: appearance == .dark, active: marked.contains(location))
                    storage.addAttributes(style, range: text.positions.gutters[index])
                }
                storage.endEditing()
            }
            // Disabling wrapping must restore the horizontal document size even when the patch is unchanged.
            if reflow { text.sizeToFit() }
        }
    }

    static func format(_ patch: String, dark: Bool) -> NSAttributedString {
        format(ReviewLine.parse(patch), dark: dark, marked: []).text
    }

    private static func paint(_ v: Int) -> NSColor {
        NSColor(
            srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
            blue: CGFloat(v & 255) / 255, alpha: 1)
    }

    private static func noteStyle(dark: Bool, active: Bool) -> [NSAttributedString.Key: Any] {
        [
            .foregroundColor: paint(active ? (dark ? 0xFFAC80 : 0xAE4119) : (dark ? 0x9E9FA6 : 0x737570)),
            .underlineStyle: active ? NSUnderlineStyle.single.rawValue : 0,
            .toolTip: active ? "编辑批注" : "添加批注",
        ]
    }

    private static func format(
        _ rows: [ReviewLine], dark: Bool, marked: Set<ReviewLine.Location>
    ) -> (text: NSAttributedString, positions: ReviewLayout) {
        let out = NSMutableAttributedString()
        var positions = ReviewLayout()
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let nums = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let format = NSMutableParagraphStyle()
        format.minimumLineHeight = 20
        format.lineSpacing = 1
        let gutter = ReviewLine.Gutter(rows)
        let sample = String(repeating: "0", count: gutter.columns) as NSString
        format.headIndent = ceil(sample.size(withAttributes: [.font: nums]).width)
        format.defaultTabInterval = 28
        format.tabStops = []
        let regular = paint(dark ? 0xEAE8E6 : 0x2D2E2B)
        let faded = paint(dark ? 0x9E9FA6 : 0x737570)
        let plus = paint(dark ? 0x96E0A9 : 0x196439)
        let minus = paint(dark ? 0xFFB3A9 : 0x9A322B)
        let regularBG = NSColor.clear
        let greenBG = paint(dark ? 0x233B2D : 0xE6F6E9)
        let redBG = paint(dark ? 0x492C2B : 0xFCE9E8)
        let labelBG = paint(dark ? 0x273746 : 0xEAF2FA)
        let label = paint(dark ? 0xA8CCE7 : 0x376485)
        // Row identity lives in ReviewLayout, so all lines of one kind share the same attributes.
        typealias Style = [NSAttributedString.Key: Any]
        func code(_ color: NSColor, _ background: NSColor) -> Style {
            [.font: font, .foregroundColor: color, .backgroundColor: background, .paragraphStyle: format]
        }
        func style(_ color: NSColor, _ background: NSColor) -> (body: Style, plain: Style, annotated: Style) {
            let base: Style = [
                .font: nums, .backgroundColor: background, .paragraphStyle: format,
                .reviewPadding: true, .cursor: NSCursor.pointingHand,
            ]
            return (
                code(color, background),
                base.merging(noteStyle(dark: dark, active: false)) { _, new in new },
                base.merging(noteStyle(dark: dark, active: true)) { _, new in new }
            )
        }
        let added = style(plus, greenBG)
        let removed = style(minus, redBG)
        let unchanged = style(regular, regularBG)
        let header = code(label, labelBG)
        let metadata = code(faded, regularBG)
        for row in rows {
            positions.append(row, at: out.length, columns: gutter.columns)
            let body: Style
            if let location = row.location {
                let colors = location.old == nil ? added : location.new == nil ? removed : unchanged
                let attributes = marked.contains(location) ? colors.annotated : colors.plain
                out.append(NSAttributedString(string: gutter.numbers(location), attributes: attributes))
                body = colors.body
            } else {
                body = row.isHunk ? header : metadata
                var padding = body
                padding[.reviewPadding] = true
                out.append(NSAttributedString(string: "  ", attributes: padding))
            }
            out.append(NSAttributedString(string: row.text + "\n", attributes: body))
        }
        return (out, positions)
    }
}

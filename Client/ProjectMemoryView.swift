import SwiftUI

struct ProjectMemoryView: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    let request: MemoryEditorRequest

    private struct Search: Equatable {
        var filter = MemoryFilter()
        var items: [ProjectMemory] = []
    }

    private struct PendingNavigation {
        let search: Search
        var moves: [Int] = []
        var open = false
    }

    @State private var editing: ProjectMemory?
    @State private var search = Search()
    @State private var completed: Search?
    @State private var results = MemoryResults()
    @State private var pendingNavigation: PendingNavigation?
    @State private var preferredID: String?
    @State private var focusID = 0
    @State private var notice: String?

    init(request: MemoryEditorRequest) {
        self.request = request
        _editing = State(initialValue: request.draft)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let editing {
                MemoryEditor(project: request.project, initial: editing, items: search.items, close: closeEditor)
                    .id(editing.id)
            } else {
                header
                toolbar
                DividerLine()
                browser.frame(maxWidth: .infinity, maxHeight: .infinity)
                DividerLine()
                footer
            }
        }
        .frame(width: 744, height: 526).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onChange(of: ws.library.projectMemories, initial: true) { _, _ in
            search.items = ws.memories(in: request.project)
        }
        .task(id: search) {
            let snapshot = search
            let matches = await snapshot.filter.matching(snapshot.items)
            guard !Task.isCancelled, snapshot == search else { return }
            let pending = pendingNavigation
            pendingNavigation = nil
            var next = results
            next.replace(matches, reset: completed?.filter != snapshot.filter, prefer: preferredID)
            if let pending, pending.search == snapshot, editing == nil {
                // Replay in order so an arrow at either end of the list stays a no-op.
                for delta in pending.moves { next.select(next.selected + delta) }
                if pending.open { editing = next.current }
            }
            results = next
            preferredID = nil
            completed = snapshot
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("项目记忆").font(.system(size: 19, weight: .semibold)).fixedSize()
            Text(verbatim: request.project.name).font(.system(size: 13)).foregroundStyle(Ink.muted)
                .lineLimit(1).truncationMode(.middle).help(request.project.path)
            Spacer(minLength: 8)
            Button("完成") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
        }.padding(.horizontal, 20).padding(.top, 17)
    }

    private func changeFilter(_ filter: MemoryFilter) {
        guard search.filter != filter else { return }
        pendingNavigation = nil
        preferredID = nil
        notice = nil
        search.filter = filter
    }

    private var toolbar: some View {
        HStack(spacing: 16) {
            HStack(spacing: 7) {
                IconAction("magnifyingglass", "搜索记忆 ⌘F", size: 13, length: 20) { focusID += 1 }
                    .keyboardShortcut("f")
                FileSearchField(
                    text: Binding(
                        get: { search.filter.query },
                        set: { changeFilter(MemoryFilter(query: $0, scope: search.filter.scope)) }),
                    move: move, enter: editSelection, cancel: { dismiss() },
                    placeholder: "搜索标题和内容", label: "搜索项目记忆", focusRequest: focusID
                )
                .frame(maxWidth: .infinity).frame(height: 22)
                .accessibilityIdentifier("memory.search")
                if !search.filter.query.isEmpty {
                    IconAction("xmark.circle.fill", "清除搜索", size: 12, length: 20) {
                        changeFilter(MemoryFilter(scope: search.filter.scope))
                        focusID += 1
                    }
                } else {
                    Text("⌘F").font(.system(size: 11)).foregroundStyle(Ink.hint).accessibilityHidden(true)
                }
            }.padding(.horizontal, 8).frame(height: 32)
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
            Picker(
                "范围",
                selection: Binding(
                    get: { search.filter.scope },
                    set: { changeFilter(MemoryFilter(query: search.filter.query, scope: $0)) })
            ) {
                Text("全部").tag(MemoryScope?.none)
                ForEach(MemoryScope.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 230)
                .accessibilityIdentifier("memory.filter")
            Button {
                pendingNavigation = nil
                editing = ProjectMemory(
                    pid: request.project.id, title: "", body: "", scope: search.filter.scope ?? .project)
            } label: {
                Label("新建记忆", systemImage: "plus")
            }.buttonStyle(SolidStyle()).accessibilityIdentifier("memory.add")
        }.font(.system(size: 13)).padding(.horizontal, 20).frame(height: 60)
    }

    @ViewBuilder private var browser: some View {
        if search.items.isEmpty {
            ContentUnavailableView(
                "还没有记忆", systemImage: "bookmark",
                description: Text("点「新建记忆」写下项目约定，也可以从对话中保存一条消息。"))
        } else if completed != search {
            Label("正在查找记忆…", systemImage: "magnifyingglass")
                .font(.system(size: 13)).foregroundStyle(Ink.muted)
        } else if let current = results.current {
            HStack(spacing: 0) {
                list.frame(width: 270).background(Ink.side)
                DividerLine(vertical: true)
                detail(current).id(current.id).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            ContentUnavailableView {
                Label("没有匹配的记忆", systemImage: "magnifyingglass")
            } description: {
                Text(search.filter.query.trimmed.isEmpty ? "这个范围里还没有记忆。" : "试试更短的关键词，或查看全部范围。")
            } actions: {
                Button("显示全部记忆") {
                    changeFilter(MemoryFilter())
                    focusID += 1
                }.buttonStyle(SoftStyle())
            }
        }
    }

    private var list: some View {
        let rows = results.items
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(rows.indices, id: \.self) { position in
                        let item = rows[position]
                        let chosen = results.selected == position
                        Button {
                            select(item, at: position)
                        } label: {
                            MemoryListRow(item: item, filter: search.filter, chosen: chosen).equatable()
                        }
                        .buttonStyle(HoverStyle(chosen: chosen))
                        .simultaneousGesture(
                            TapGesture(count: 2).onEnded { _ in
                                select(item, at: position, edit: true)
                            }
                        )
                        .help("单击预览，连按两次编辑")
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                        .accessibilityIdentifier("memory.entry." + item.id)
                        .id(position)
                    }
                }.padding(8)
            }
            .onChange(of: results.selected, initial: true) { _, index in reader.scrollTo(index) }
            .onKeyPress(.downArrow) {
                move(1)
                return .handled
            }
            .onKeyPress(.upArrow) {
                move(-1)
                return .handled
            }
            .onKeyPress(.return) {
                editSelection()
                return .handled
            }
        }
    }

    private func detail(_ item: ProjectMemory) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Label(item.scope.title, systemImage: item.scope == .personal ? "person" : "folder")
                Text(item.policy.title)
                Spacer(minLength: 6)
                Button {
                    select(item, at: results.selected, edit: true)
                } label: {
                    Label("编辑", systemImage: "pencil")
                }.buttonStyle(SoftStyle()).help("编辑选中的记忆").accessibilityIdentifier("memory.edit")
            }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                .padding(.horizontal, 20).frame(height: 54)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let heading = item.reference.displayHeading {
                        Text(verbatim: heading).font(.system(size: 16, weight: .semibold))
                    }
                    Text(verbatim: item.body).font(.system(size: 14)).lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20).padding(.bottom, 18)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            DividerLine().padding(.horizontal, 20)
            HStack(spacing: 9) {
                Text("第 \(item.revision) 版")
                Text(Date(timeIntervalSince1970: item.updated), format: .dateTime.year().month().day().hour().minute())
                Spacer(minLength: 6)
                MemorySourceLink(reference: item.reference)
            }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                .padding(.horizontal, 20).frame(height: 44)
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            if let notice {
                Text(verbatim: notice).lineLimit(1).truncationMode(.middle).help(notice)
            } else {
                Text("个人偏好适用于所有项目。")
            }
            Spacer(minLength: 6)
            if completed == search, results.current != nil {
                Label("选择", systemImage: "arrow.up.arrow.down")
                Label("编辑", systemImage: "return")
                Text("\(results.selected + 1) / \(results.items.count)").monospacedDigit()
                    .accessibilityLabel("第 \(results.selected + 1) 条，共 \(results.items.count) 条")
            }
        }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 20).frame(height: 42)
    }

    // A pointer event may arrive after the query or row order has changed.
    // Only keyboard commands should carry over to a pending search.
    private func select(_ item: ProjectMemory, at position: Int, edit: Bool = false) {
        guard editing == nil, completed == search, results.items.indices.contains(position),
            results.items[position].id == item.id
        else { return }
        results.select(position)
        if edit { editSelection() }
    }

    private func move(_ delta: Int) {
        guard editing == nil else { return }
        if completed == search {
            results.select(results.selected + delta)
        } else {
            if pendingNavigation?.search != search { pendingNavigation = PendingNavigation(search: search) }
            if pendingNavigation?.open != true { pendingNavigation?.moves.append(delta) }
        }
    }

    private func editSelection() {
        guard editing == nil else { return }
        // AppKit can deliver Return before the asynchronous search has completed.
        guard completed == search else {
            if pendingNavigation?.search != search { pendingNavigation = PendingNavigation(search: search) }
            pendingNavigation?.open = true
            return
        }
        pendingNavigation = nil
        editing = results.current
    }

    private func closeEditor(saved: ProjectMemory?) {
        guard request.draft == nil else {
            dismiss()
            return
        }
        let items = ws.memories(in: request.project)
        search.items = items
        notice = nil
        if let saved {
            if let item = items.first(where: { $0.id == saved.id }) {
                // Keep each filter that still applies after editing.
                var filter = search.filter
                if let scope = filter.scope, scope != item.scope { filter.scope = nil }
                if !filter.includes(item) { filter.query = "" }
                changeFilter(filter)
                if completed != search { preferredID = item.id }
            } else if !saved.applies(to: request.project) {
                let destination = ws.project(saved.pid)?.path ?? "原项目"
                notice = "已保存到「\(destination)」"
            }
        }
        editing = nil
    }
}

private struct MemoryListRow: View, Equatable {
    let item: ProjectMemory
    let filter: MemoryFilter
    let chosen: Bool

    var body: some View {
        let heading = item.reference.displayHeading
        VStack(alignment: .leading, spacing: 5) {
            if let heading {
                highlighted(filter.snippet(in: heading)).font(.system(size: 14, weight: .medium)).lineLimit(1)
            }
            highlighted(filter.snippet(in: item.body))
                .font(.system(size: heading == nil ? 14 : 13))
                .foregroundStyle(heading == nil ? Ink.text : Ink.muted)
                .lineLimit(heading == nil ? 2 : 1).lineSpacing(2)
            HStack(spacing: 6) {
                Image(systemName: item.scope == .personal ? "person" : "folder")
                    .foregroundStyle(chosen ? Ink.accent : Ink.muted)
                    .accessibilityLabel(item.scope.title)
                Text(item.policy.title)
                Spacer(minLength: 4)
                Text(item.updated.relativeLabel).monospacedDigit()
            }.font(.system(size: 11.5)).foregroundStyle(Ink.muted)
        }.multilineTextAlignment(.leading)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func highlighted(_ text: String) -> Text {
        var title = AttributedString(text)
        for term in filter.words {
            if let range = title.range(
                of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
            {
                title[range].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        return Text(title)
    }
}

private struct MemoryEditor: View {
    @EnvironmentObject private var ws: Workspace
    let project: Project
    let initial: ProjectMemory
    let items: [ProjectMemory]
    let close: (ProjectMemory?) -> Void
    @State private var draft: ProjectMemory
    @State private var destinationSettings:
        [String: (title: String, pid: String, scope: MemoryScope, policy: MemoryPolicy)] = [:]
    @State private var showHistory = false
    @State private var restorations: [(before: ProjectMemory, source: MemoryRevision)] = []
    @State private var problem = ""
    @FocusState private var writing: Bool

    init(project: Project, initial: ProjectMemory, items: [ProjectMemory], close: @escaping (ProjectMemory?) -> Void) {
        self.project = project
        self.initial = initial
        self.items = items
        self.close = close
        _draft = State(initialValue: initial.editable)
    }

    private var existing: ProjectMemory? { items.first { $0.id == draft.id } }
    private var fromMessage: Bool { initial.sourceJID != nil && !items.contains { $0.id == initial.id } }

    var body: some View {
        let current = existing
        let blank = draft.body.trimmed.isEmpty
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(current == nil ? "新建记忆" : "编辑记忆")
                    .font(.system(size: 19, weight: .semibold)).fixedSize()
                Text(verbatim: current?.title ?? project.name).foregroundStyle(Ink.muted)
                    .lineLimit(1).truncationMode(.middle).help(current?.title ?? project.path)
                Spacer(minLength: 6)
                MemorySourceLink(reference: draft.reference)
                if let current {
                    Button {
                        showHistory = true
                    } label: {
                        Label("第 \(current.revision) 版", systemImage: "clock.arrow.circlepath")
                    }.buttonStyle(SoftStyle()).fixedSize().help("查看版本记录")
                        .accessibilityIdentifier("memory.history")
                        .popover(isPresented: $showHistory) {
                            MemoryHistory(item: current, project: project, canRestore: !fromMessage) { version in
                                restorations.append((draft, version))
                                draft = current.restoring(version).editable
                                problem = ""
                                showHistory = false
                                writing = true
                            }
                        }
                }
            }.font(.system(size: 13)).frame(height: 32)
            if fromMessage && !items.isEmpty {
                Picker("保存为", selection: Binding(get: { draft.id }, set: chooseDestination)) {
                    Text("新记忆").tag(initial.id)
                    Divider()
                    ForEach(items) { entry in
                        Text(verbatim: "更正「\(entry.title)」 · \(entry.scope.title) · 第 \(entry.revision) 版")
                            .tag(entry.id)
                    }
                }.accessibilityIdentifier("memory.correct")
                    .help("切换时保留当前正文，分别记住各条记忆的标题、范围和引用方式。")
            }
            if let restoration = restorations.last {
                HStack {
                    Label("已载入第 \(restoration.source.id) 版，保存更改将生成新版本。", systemImage: "arrow.uturn.backward")
                        .foregroundStyle(Ink.muted)
                    Spacer()
                    Button("撤销载入") {
                        guard let previous = restorations.popLast() else { return }
                        draft = previous.before
                        problem = ""
                        writing = true
                    }.buttonStyle(.link).help("回到载入前的编辑内容")
                        .accessibilityIdentifier("memory.restore.undo")
                }.font(.system(size: 12))
            }
            TextField("标题，留空时取正文开头", text: $draft.title)
                .textFieldStyle(.plain).font(.system(size: 15, weight: .medium))
                .accessibilityIdentifier("memory.title")
            TextEditor(text: $draft.body).font(.system(size: 14)).lineSpacing(3).scrollContentBackground(.hidden)
                .padding(9).background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(writing ? Ink.accent : Ink.rim))
                .focused($writing).accessibilityLabel("记忆内容").accessibilityIdentifier("memory.body")
            options
            Text(problem.isEmpty ? hint : problem).foregroundStyle(problem.isEmpty ? Ink.muted : Ink.red)
                .font(.system(size: 12)).lineLimit(2).truncationMode(.middle).help(problem.isEmpty ? hint : problem)
            HStack(spacing: 10) {
                if !fromMessage, let current {
                    Button("删除记忆", role: .destructive) {
                        if ws.deleteProjectMemory(current) { close(nil) } else { problem = "未能删除，请检查本地记录目录。" }
                    }.buttonStyle(.plain).foregroundStyle(Ink.red).accessibilityIdentifier("memory.delete")
                }
                Spacer()
                Button("取消") { close(nil) }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button(current == nil ? "保存" : "保存更正") {
                    if ws.saveProjectMemory(draft) { close(draft) } else { problem = "未能保存，请检查本地记录目录。" }
                }
                .buttonStyle(SolidStyle()).keyboardShortcut("s", modifiers: .command)
                .disabled(blank).opacity(blank ? 0.5 : 1).help("保存记忆 ⌘S")
                .accessibilityIdentifier("memory.save")
            }
        }.padding(20).onAppear { writing = true }
    }

    private var options: some View {
        // Keep the restored origin selectable even after temporarily trying another scope.
        let originalID = existing?.pid ?? initial.pid
        let origin = restorations.last?.source.pid ?? originalID
        return HStack(spacing: 20) {
            Picker(
                "范围",
                selection: Binding(
                    get: { draft.scope == .personal ? nil : Optional(draft.pid) },
                    set: { draft.setScope(projectID: $0, originalID: origin) })
            ) {
                if origin != project.id && (draft.scope == .project || !restorations.isEmpty) {
                    Text("原项目").tag(Optional(origin))
                }
                Text("本项目").tag(Optional(project.id))
                Text("个人偏好").tag(String?.none)
            }.frame(width: 292).accessibilityIdentifier("memory.scope")
            Picker("引用", selection: $draft.policy) {
                ForEach(MemoryPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
            }.accessibilityIdentifier("memory.policy")
        }.font(.system(size: 13)).pickerStyle(.segmented)
    }

    private var hint: String {
        let folder = draft.pid == project.id ? project.name : ws.project(draft.pid)?.path ?? "原项目"
        let scope = draft.scope == .personal ? "所有项目和自由对话" : "「\(folder)」"
        switch draft.policy {
        case .always: return "\(scope)的每次提问都会带上这条记忆。已发送的消息保留原来的版本。"
        case .relevant: return "在\(scope)中，提问与标题或内容有相关词时引用。已发送的消息保留原来的版本。"
        case .disabled: return "保留在本机，新消息不再引用。已发送的消息保留原来的版本。"
        }
    }

    private func chooseDestination(_ id: String) {
        guard id != draft.id, let entry = id == initial.id ? initial : items.first(where: { $0.id == id })
        else { return }
        destinationSettings[draft.id] = (draft.title, draft.pid, draft.scope, draft.policy)
        var next = entry.corrected(by: draft).editable
        if let settings = destinationSettings[id] {
            next.title = settings.title
            next.pid = settings.pid
            next.scope = settings.scope
            next.policy = settings.policy
        }
        draft = next
        problem = ""
    }
}

/// Keep the version selector and restore action reachable even for a long document.
private struct MemoryHistory: View {
    @EnvironmentObject private var ws: Workspace
    let item: ProjectMemory
    let project: Project
    let canRestore: Bool
    let restore: (MemoryRevision) -> Void
    @State private var selection: Int?

    private var version: MemoryRevision {
        guard let selection, let match = item.history.first(where: { $0.id == selection }) else { return item.version }
        return match
    }

    private func scopeTitle(_ version: MemoryRevision) -> String {
        if version.scope == .personal { return version.scope.title }
        let pid = version.pid ?? item.pid
        return pid == project.id ? project.name : ws.project(pid)?.path ?? "原项目"
    }

    var body: some View {
        let shown = version
        let ref = shown.reference
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Picker("版本记录", selection: Binding(get: { shown.id }, set: { selection = $0 })) {
                    Text("第 \(item.revision) 版（当前）").tag(item.revision)
                    ForEach(item.history.reversed()) { previous in
                        Text("第 \(previous.id) 版").tag(previous.id)
                    }
                }.frame(width: 204).accessibilityIdentifier("memory.history.version")
                Spacer()
                Text(
                    Date(timeIntervalSince1970: shown.updated), format: .dateTime.year().month().day().hour().minute()
                )
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }.padding(.horizontal, 18).frame(height: 50)
            DividerLine()
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    if let heading = ref.displayHeading { Text(verbatim: heading).fontWeight(.semibold) }
                    Text(verbatim: ref.body).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }.font(.system(size: 14)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            }.id(shown.id).frame(maxWidth: .infinity, maxHeight: .infinity)
            DividerLine()
            HStack(spacing: 10) {
                Text(verbatim: scopeTitle(shown)).lineLimit(1).truncationMode(.middle).help(scopeTitle(shown))
                Text(shown.policy.title).fixedSize()
                MemorySourceLink(reference: ref)
                Spacer(minLength: 4)
                if canRestore && shown.id != item.revision {
                    Button("恢复到编辑框") { restore(shown) }
                        .buttonStyle(SoftStyle()).fixedSize().help("恢复内容、来源、范围和引用方式")
                        .accessibilityIdentifier("memory.restore.\(shown.id)")
                }
            }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 18).frame(height: 50)
        }.frame(width: 470, height: 350).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
    }
}

private struct MemorySourceLink: View {
    @EnvironmentObject private var ws: Workspace
    let reference: MemoryReference
    var beforeJump: () -> Void = {}

    var body: some View {
        if let source = ws.memorySource(reference) {
            Button("查看原文") {
                beforeJump()
                ws.showMemorySource(reference)
            }
            .buttonStyle(.link).help(source.prompt.shortened).accessibilityIdentifier("memory.source")
        } else if reference.sourceJID != nil {
            Text("原文暂不可用").font(.system(size: 12)).foregroundStyle(Ink.hint)
        }
    }
}

/// Only changing the project or the memory snapshot rebuilds the index.
struct MemoryPreview: View {
    @EnvironmentObject private var ws: Workspace
    let project: Project
    let query: String

    var body: some View {
        PreviewLookup(project: project, query: query, entries: ws.library.projectMemories ?? []).equatable()
    }
}

/// Ignore unrelated streaming updates, even when a broad query matches many rows.
private struct PreviewLookup: View, Equatable {
    let project: Project
    let query: String
    let entries: [ProjectMemory]
    @State private var index: MemoryIndex?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.project == rhs.project && lhs.query == rhs.query && lhs.entries == rhs.entries
    }

    var body: some View {
        let ready = index?.matches(project: project, memories: entries) == true
        MemoryButton(project: project, references: ready ? index?.references(query: query) ?? [] : [], preview: true)
            .task(id: entries) {
                if let prepared = await MemoryIndex.prepare(project: project, memories: entries), !Task.isCancelled {
                    index = prepared
                }
            }
            .id(project.id)
    }
}

struct MemoryCitations: View {
    @EnvironmentObject private var ws: Workspace
    let sid: String
    let references: [MemoryReference]

    var body: some View {
        let session = ws.library.sessions.first { $0.id == sid }
        MemoryButton(project: session.flatMap { ws.project($0.pid) }, references: references, preview: false)
    }
}

private struct MemoryButton: View {
    @EnvironmentObject private var ws: Workspace
    let project: Project?
    let references: [MemoryReference]
    let preview: Bool
    @State private var opened = false

    var body: some View {
        Button {
            if references.isEmpty { ws.openProjectMemory(project) } else { opened = true }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: references.isEmpty ? "bookmark" : "bookmark.fill")
                if !references.isEmpty {
                    Text(preview ? "\(references.count)" : "本次引用 \(references.count) 条记忆").monospacedDigit()
                }
            }.font(.system(size: 12)).padding(.horizontal, 5).frame(height: preview ? 28 : 24)
                .foregroundStyle(references.isEmpty ? Ink.muted : Ink.accent)
        }
        .buttonStyle(HoverStyle())
        .accessibilityLabel(preview ? "项目记忆，预计引用 \(references.count) 条" : "本次引用 \(references.count) 条记忆")
        .accessibilityIdentifier(preview ? "memory.preview" : "memory.citations")
        .help(references.isEmpty ? "管理项目记忆" : preview ? "查看发送时会引用的记忆" : "查看当时引用的记忆")
        .popover(isPresented: $opened) { details }
    }

    private var details: some View {
        VStack(spacing: 0) {
            HStack {
                Text(preview ? "本次将引用" : "本次引用").fontWeight(.semibold)
                Spacer()
                if let project {
                    Button("管理记忆") {
                        opened = false
                        ws.openProjectMemory(project)
                    }.buttonStyle(.link)
                }
            }.padding(14)
            DividerLine()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(references) { ref in
                        let current = ws.library.projectMemories?.first { $0.id == ref.id }
                        if let heading = ref.displayHeading { Text(verbatim: heading).fontWeight(.medium) }
                        Text(verbatim: ref.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        HStack {
                            Text("第 \(ref.revision) 版")
                            if !preview, current?.revision != ref.revision {
                                Text(current.map { "现为第 \($0.revision) 版" } ?? "已删除")
                            }
                            MemorySourceLink(reference: ref) { opened = false }
                            Spacer()
                            if let project, let current, current.applies(to: project) {
                                Button("更正") {
                                    opened = false
                                    ws.memorySheet = MemoryEditorRequest(project: project, draft: current)
                                }.buttonStyle(.link)
                            }
                        }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                        DividerLine()
                    }
                }.padding(14)
            }
        }.frame(width: 396, height: 300).tint(Ink.accent)
    }
}

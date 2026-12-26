import SwiftUI

struct ProjectMemoryView: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    let request: MemoryEditorRequest
    @State private var editing: ProjectMemory?
    @State private var search = ""

    init(request: MemoryEditorRequest) {
        self.request = request
        _editing = State(initialValue: request.draft)
    }

    var body: some View {
        let items = ws.memories(in: request.project)
        VStack(spacing: 0) {
            if let editing {
                MemoryEditor(project: request.project, initial: editing, items: items) {
                    if request.draft == nil {
                        self.editing = nil
                    } else {
                        dismiss()
                    }
                }
            } else {
                SheetTop(title: "项目记忆", subtitle: request.project.name) { dismiss() }
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.hint)
                    TextField("搜索标题和内容", text: $search).textFieldStyle(.plain)
                    if !search.isEmpty {
                        IconAction("xmark.circle.fill", "清除搜索") { search = "" }
                    }
                    Button {
                        search = ""
                        editing = ProjectMemory(pid: request.project.id, title: "", body: "")
                    } label: {
                        Label("新建记忆", systemImage: "plus")
                    }.buttonStyle(SolidStyle()).accessibilityIdentifier("memory.add")
                }.padding(.horizontal, 22).frame(height: 54)
                DividerLine()
                browser(items).frame(maxWidth: .infinity, maxHeight: .infinity)
                DividerLine()
                Text("不同模型和 Bot 共用这里的记忆。个人偏好适用于所有项目，项目记忆只在当前项目中引用。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 22).padding(.vertical, 14)
            }
        }
        .frame(width: 680, height: 492).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
    }

    @ViewBuilder private func browser(_ items: [ProjectMemory]) -> some View {
        let found = items.filter {
            search.trimmed.isEmpty || $0.title.localizedStandardContains(search.trimmed)
                || $0.body.localizedStandardContains(search.trimmed)
        }
        if items.isEmpty {
            ContentUnavailableView(
                "还没有记忆", systemImage: "bookmark",
                description: Text("可以直接写下项目约定，也可以从对话中保存一条消息或结论。"))
        } else if found.isEmpty {
            ContentUnavailableView("没有匹配的记忆", systemImage: "magnifyingglass")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(found) { item in
                        Button {
                            editing = item
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                let heading = item.reference.displayHeading
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(verbatim: heading ?? item.body).font(.system(size: 14, weight: .medium))
                                        .lineLimit(heading == nil ? 2 : 1)
                                    Spacer(minLength: 4)
                                    Text(item.scope.title + " · " + item.policy.title)
                                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                                    Image(systemName: "chevron.right").foregroundStyle(Ink.hint)
                                }
                                if heading != nil { Text(verbatim: item.body).lineLimit(2).foregroundStyle(Ink.muted) }
                                Text("第 \(item.revision) 版 · \(item.updated.relativeLabel)")
                                    .font(.system(size: 11)).foregroundStyle(Ink.hint)
                            }.multilineTextAlignment(.leading).padding(12)
                        }.buttonStyle(HoverStyle()).accessibilityIdentifier("memory.entry." + item.id)
                        DividerLine()
                    }
                }.padding(.horizontal, 10)
            }
        }
    }
}

private struct MemoryEditor: View {
    @EnvironmentObject private var ws: Workspace
    let project: Project
    let initial: ProjectMemory
    let items: [ProjectMemory]
    let close: () -> Void
    @State private var draft: ProjectMemory
    @State private var showHistory = false
    @State private var problem = ""
    @FocusState private var writing: Bool

    init(project: Project, initial: ProjectMemory, items: [ProjectMemory], close: @escaping () -> Void) {
        self.project = project
        self.initial = initial
        self.items = items
        self.close = close
        _draft = State(initialValue: initial)
    }

    private var existing: ProjectMemory? { items.first { $0.id == draft.id } }
    private var fromMessage: Bool { initial.sourceJID != nil && !items.contains { $0.id == initial.id } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(existing == nil ? "新建记忆" : "更正记忆").font(.system(size: 17, weight: .semibold))
                Text(verbatim: project.name).foregroundStyle(Ink.muted).lineLimit(1).help(project.path)
                Spacer()
                if let existing {
                    Button("第 \(existing.revision) 版") { showHistory = true }
                        .buttonStyle(.link).popover(isPresented: $showHistory) { history(existing) }
                }
                MemorySourceLink(reference: draft.reference)
            }
            if fromMessage && !items.isEmpty {
                Picker("保存为", selection: Binding(get: { draft.id }, set: chooseDestination)) {
                    Text("新记忆").tag(initial.id)
                    Divider()
                    ForEach(items) { entry in
                        Text(verbatim: "更正「\(entry.title)」 · \(entry.scope.title)").tag(entry.id)
                    }
                }.accessibilityIdentifier("memory.correct")
            }
            TextField("标题，留空时取正文开头", text: $draft.title)
                .textFieldStyle(.plain).font(.system(size: 15, weight: .medium))
                .accessibilityIdentifier("memory.title")
            TextEditor(text: $draft.body).font(.system(size: 14)).scrollContentBackground(.hidden)
                .padding(7).background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.rim))
                .focused($writing).accessibilityLabel("记忆内容").accessibilityIdentifier("memory.body")
            HStack(spacing: 18) {
                Picker("范围", selection: $draft.scope) {
                    ForEach(MemoryScope.allCases, id: \.self) { Text($0.title).tag($0) }
                }.frame(width: 228).accessibilityIdentifier("memory.scope")
                Picker("引用", selection: $draft.policy) {
                    ForEach(MemoryPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }.accessibilityIdentifier("memory.policy")
            }.pickerStyle(.segmented)
            Text(problem.isEmpty ? hint : problem).foregroundStyle(problem.isEmpty ? Ink.muted : Ink.red)
                .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if !fromMessage, let existing {
                    Button("删除记忆", role: .destructive) {
                        if ws.deleteProjectMemory(existing) { close() } else { problem = "未能删除，请检查本地记录目录。" }
                    }.buttonStyle(.plain).foregroundStyle(Ink.red).accessibilityIdentifier("memory.delete")
                }
                Spacer()
                Button("取消", action: close).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button(existing == nil ? "保存" : "保存更正") {
                    if draft.scope == .project { draft.pid = project.id }
                    if ws.saveProjectMemory(draft) { close() } else { problem = "未能保存，请检查本地记录目录。" }
                }
                .buttonStyle(SolidStyle()).keyboardShortcut("s", modifiers: .command)
                .disabled(draft.body.trimmed.isEmpty).opacity(draft.body.trimmed.isEmpty ? 0.5 : 1)
                .accessibilityIdentifier("memory.save")
            }
        }.padding(22).onAppear { writing = true }
    }

    private var hint: String {
        let scope = draft.scope == .personal ? "所有项目和自由对话" : "「\(project.name)」"
        switch draft.policy {
        case .always: return "\(scope)的每次提问都会带上这条记忆。已发送的消息保留原来的版本。"
        case .relevant: return "在\(scope)中，提问与标题或内容有相关词时引用。已发送的消息保留原来的版本。"
        case .disabled: return "保留在本机，新消息不再引用。已发送的消息保留原来的版本。"
        }
    }

    private func chooseDestination(_ id: String) {
        let entry = items.first { $0.id == id } ?? initial
        draft = entry.corrected(by: draft)
    }

    private func history(_ item: ProjectMemory) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(([item.version] + item.history.reversed())) { version in
                    let ref = version.reference
                    HStack {
                        Text("第 \(ref.revision) 版 · \(version.scope.title) · \(version.policy.title)")
                        Spacer()
                        Text(
                            Date(timeIntervalSince1970: version.updated),
                            format: .dateTime.month().day().hour().minute())
                    }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                    if let heading = ref.displayHeading { Text(verbatim: heading).fontWeight(.medium) }
                    Text(verbatim: ref.body).textSelection(.enabled)
                    MemorySourceLink(reference: ref)
                    DividerLine()
                }
            }.padding(16)
        }.frame(width: 420, height: 316)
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

/// Keep the tokenized index local to the composer. A streaming turn never rebuilds it.
struct MemoryPreview: View {
    @EnvironmentObject private var ws: Workspace
    let project: Project
    let query: String
    @State private var index: MemoryIndex?

    var body: some View {
        let entries = ws.library.projectMemories ?? []
        let matches = index?.projectID == project.id ? index?.references(query: query) : nil
        MemoryButton(project: project, references: matches ?? [], preview: true)
            .onChange(of: entries, initial: true) { _, items in
                index = MemoryIndex(project: project, memories: items)
            }
            .id(project.id)
    }
}

struct MemoryCitations: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn

    var body: some View {
        if let references = turn.memoryRefs, !references.isEmpty {
            let session = ws.library.sessions.first { $0.id == turn.sid }
            MemoryButton(project: session.flatMap { ws.project($0.pid) }, references: references, preview: false)
        }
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

import AppKit
import SwiftUI

struct QuickActionsView: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var actions = QuickActions(file: Identity.root.appendingPathComponent("QuickActions.json"))
    @State private var target: Target?
    @State private var loadError: String?
    @State private var error: String?
    @State private var editor: QuickAction?
    @State private var query = ""
    @State private var filter: QuickAction.Kind?
    @State private var selection: UUID?
    @State private var copied: UUID?
    @FocusState private var searching: Bool

    // Keep the originating draft even if a notification selects another conversation.
    private struct Target {
        var session: String?
        var project: Project?
    }

    private var draftText: String? {
        guard let sid = target?.session else { return ws.library.startDraft.text }
        return ws.library.sessions.first { $0.id == sid }?.draft.text
    }

    private var found: [QuickAction] {
        actions.matching(project: target?.project?.path, kind: filter, query: query)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let editor {
                QuickActionForm(
                    item: editor, project: target?.project,
                    existing: actions.items.contains { $0.id == editor.id },
                    cancel: { self.editor = nil }, save: save)
            } else {
                SheetTop(title: "快捷操作", subtitle: target?.project?.name ?? "全局", dismiss: { dismiss() })
                if let loadError {
                    ContentUnavailableView {
                        Label("无法读取快捷操作", systemImage: "doc.badge.ellipsis")
                    } description: {
                        Text(loadError)
                    } actions: {
                        Button("重新读取", action: reload)
                        Button("显示文件") { ws.reveal(actions.file) }
                    }
                } else {
                    browser
                }
            }
        }
        .frame(width: 710, height: 474)
        .background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onAppear {
            guard target == nil else { return }
            let project = ws.currentProject
            target = Target(session: ws.library.selected, project: project?.path == Identity.chat.path ? nil : project)
            reload()
        }
    }

    private var browser: some View {
        let matches = found
        let selected = matches.first { $0.id == selection } ?? matches.first
        return VStack(spacing: 0) {
            HStack(spacing: 16) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                    TextField("搜索名称和内容", text: $query).textFieldStyle(.plain).focused($searching)
                    if !query.isEmpty {
                        IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 20) { query = "" }
                    }
                }
                .padding(.horizontal, 10).frame(height: 30)
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
                Picker("类型", selection: $filter) {
                    Text("全部").tag(QuickAction.Kind?.none)
                    ForEach(QuickAction.Kind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(Optional(kind))
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 186)
            }.padding(.horizontal, 20).padding(.vertical, 12)
            DividerLine()
            if matches.isEmpty {
                ContentUnavailableView(
                    query.isEmpty ? "还没有\(filter?.title ?? "快捷操作")" : "没有匹配的快捷操作",
                    systemImage: "command",
                    description: Text(query.isEmpty ? "点左下角新建，或把草稿存成提示词。" : "试试其他关键词或切换到全部类型。")
                )
                .frame(maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    list(matches, selected: selected?.id)
                    DividerLine(vertical: true)
                    if let selected { detail(selected).id(selected.id) }
                }.frame(maxHeight: .infinity)
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            DividerLine()
            footer(selected)
        }
        .onAppear { searching = true }
        .onChange(of: query) { _, _ in selection = nil }
        .onChange(of: filter) { _, _ in selection = nil }
        .onKeyPress(.downArrow) { move(1, in: matches, from: selected?.id) }
        .onKeyPress(.upArrow) { move(-1, in: matches, from: selected?.id) }
    }

    private func list(_ items: [QuickAction], selected: UUID?) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(items) { item in
                        Button {
                            selection = item.id
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.kind == .prompt ? "text.bubble" : "terminal")
                                    .frame(width: 18).foregroundStyle(selected == item.id ? Ink.accent : Ink.muted)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: item.title).fontWeight(.medium).lineLimit(1)
                                    Text((item.projectPath == nil ? "全局" : "当前项目") + " · " + item.kind.title)
                                        .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                                }
                                Spacer(minLength: 0)
                            }.padding(.horizontal, 10).frame(height: 52)
                        }.buttonStyle(HoverStyle(chosen: item.id == selected)).id(item.id)
                    }
                }.padding(9)
            }
            .onChange(of: selected, initial: true) { _, id in if let id { reader.scrollTo(id) } }
        }.frame(width: 238).background(Ink.side)
    }

    private func detail(_ item: QuickAction) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 6) {
                Text(verbatim: item.title).font(.system(size: 15, weight: .semibold))
                    .lineLimit(1).help(item.title)
                Spacer(minLength: 0)
                IconAction(copied == item.id ? "checkmark" : "doc.on.doc", "复制内容") {
                    ws.copy(item.content)
                    copied = item.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == item.id { copied = nil } }
                }
                IconAction("square.and.pencil", "编辑") { edit(item) }
                Menu {
                    Button("创建副本") { edit(item.duplicate()) }
                    Button("删除", role: .destructive) {
                        do {
                            try actions.remove(item.id)
                            selection = nil
                            error = nil
                        } catch { self.error = "删除失败。\(error.localizedDescription)" }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 22, height: 24)
                }.compactMenu().accessibilityLabel("更多操作")
            }
            ScrollView {
                Text(verbatim: item.content)
                    .font(.system(size: 13.5, design: item.kind == .command ? .monospaced : .default))
                    .lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: .infinity)
            if item.kind == .command {
                let path = target?.project?.path
                Label(path.map { "本机终端 · " + $0 } ?? "打开项目后，可在项目目录运行", systemImage: "folder")
                    .font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(1)
                    .truncationMode(.middle).help(path ?? "")
            }
        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func footer(_ selected: QuickAction?) -> some View {
        HStack(spacing: 12) {
            Button {
                edit(QuickAction(kind: filter ?? .prompt, projectPath: target?.project?.path))
            } label: {
                Label("新建", systemImage: "plus")
            }.buttonStyle(SoftStyle())
            if let text = draftText, !text.trimmed.isEmpty {
                Button("草稿存为提示词") {
                    edit(QuickAction(content: text, projectPath: target?.project?.path))
                }.buttonStyle(.plain).help("仅保存草稿文字，原文和附件仍在对话中")
            }
            Spacer(minLength: 0)
            if let selected {
                let label = draftText?.isEmpty == true ? "插入草稿" : "追加到草稿"
                if selected.kind == .command && target?.project != nil {
                    Button(label) { insert(selected) }.buttonStyle(SoftStyle())
                    Button {
                        run(selected)
                    } label: {
                        Label("在终端运行", systemImage: "terminal")
                    }.buttonStyle(SolidStyle())
                } else {
                    Button(label) { insert(selected) }.buttonStyle(SolidStyle()).keyboardShortcut(
                        .return, modifiers: .command)
                }
            }
        }.padding(.horizontal, 20).frame(height: 62)
    }

    private func move(_ step: Int, in rows: [QuickAction], from id: UUID?) -> KeyPress.Result {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return .ignored }
        selection = rows[min(rows.count - 1, max(0, index + step))].id
        return .handled
    }

    private func reload() {
        do {
            try actions.load()
            loadError = nil
        } catch { loadError = error.localizedDescription }
    }

    private func edit(_ item: QuickAction) {
        error = nil
        editor = item
    }

    private func save(_ item: QuickAction) throws {
        try actions.save(item)
        query = ""
        filter = nil
        selection = item.id
        editor = nil
    }

    private func insert(_ item: QuickAction) {
        guard let target, let draftText else {
            error = "原对话已不存在，请重新打开快捷操作。"
            return
        }
        ws.setText(item.added(to: draftText), for: target.session)
        if let id = target.session, id != ws.library.selected { ws.select(id) }
        dismiss()
        DispatchQueue.main.async { ws.focusID += 1 }
    }

    private func run(_ item: QuickAction) {
        guard let project = target?.project else { return }
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            error = "未找到 macOS 终端。"
            return
        }
        do {
            let script = try item.makeCommandFile(
                project: project.url, temporaryDirectory: FileManager.default.temporaryDirectory)
            NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init()) { _, failure in
                DispatchQueue.main.async {
                    if let failure {
                        try? FileManager.default.removeItem(at: script)
                        error = "无法打开终端。\(failure.localizedDescription)"
                    } else {
                        dismiss()
                    }
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}

private struct QuickActionForm: View {
    @State var item: QuickAction
    let project: Project?
    let existing: Bool
    let cancel: () -> Void
    let save: (QuickAction) throws -> Void
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(existing ? "编辑快捷操作" : "新建快捷操作").font(.system(size: 17, weight: .semibold))
                Spacer()
                Picker("类型", selection: $item.kind) {
                    ForEach(QuickAction.Kind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 152)
            }
            HStack(spacing: 14) {
                TextField("名称，留空使用内容首行", text: $item.name).textFieldStyle(.roundedBorder).controlSize(.large)
                if let project {
                    Picker("范围", selection: $item.projectPath) {
                        Text("全局").tag(String?.none)
                        Text("当前项目 · " + project.name).tag(Optional(project.path))
                    }.frame(width: 232).help(project.path)
                } else {
                    Text("全局").foregroundStyle(Ink.muted)
                }
            }
            ActionEditor(text: $item.content, kind: item.kind)
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(8)
                .background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.rim))
                .accessibilityLabel(item.kind.title + "内容")
            if let issue { Text(issue).foregroundStyle(Ink.red).textSelection(.enabled) }
            HStack(spacing: 12) {
                Text(item.kind == .prompt ? "插入后可继续编辑，再从对话发送。" : "点击「在终端运行」时，才会在本机用 zsh 执行。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer()
                Button("取消", action: cancel).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try save(item) } catch { issue = error.localizedDescription }
                }.buttonStyle(SolidStyle()).disabled(!item.isValid).opacity(item.isValid ? 1 : 0.48)
                    .keyboardShortcut("s")
            }
        }.padding(22)
    }
}

/// Shell syntax must retain straight quotes, double hyphens and literal substitutions.
struct ActionEditor: NSViewRepresentable {
    @Binding var text: String
    var kind: QuickAction.Kind

    final class Coordinator: NSObject, NSTextViewDelegate {
        var value: Binding<String>
        init(_ value: Binding<String>) { self.value = value }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { value.wrappedValue = view.string }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        let input = scroll.documentView as! NSTextView
        scroll.drawsBackground = false
        input.drawsBackground = false
        input.isRichText = false
        input.allowsUndo = true
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isAutomaticSpellingCorrectionEnabled = false
        input.isContinuousSpellCheckingEnabled = false
        input.delegate = context.coordinator
        if text.isEmpty {
            DispatchQueue.main.async { [weak input] in input?.window?.makeFirstResponder(input) }
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let input = scroll.documentView as? NSTextView else { return }
        context.coordinator.value = $text
        guard !input.hasMarkedText() else { return }
        if input.string != text { input.string = text }
        let font: NSFont =
            kind == .command ? .monospacedSystemFont(ofSize: 14, weight: .regular) : .systemFont(ofSize: 14)
        if input.font != font { input.font = font }
        input.setAccessibilityLabel(kind.title + "内容")
    }
}

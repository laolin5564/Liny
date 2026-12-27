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
    @State private var scope: QuickAction.Scope = .all
    @State private var focusRequest = 0
    @State private var selection: UUID?
    @State private var inserted = false
    @State private var copied: UUID?
    @State private var savedCopy: UUID?
    @State private var removals: [QuickActions.Removal] = []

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
        actions.matching(project: target?.project?.path, kind: filter, query: query, scope: scope)
    }

    private var hasFilters: Bool { filter != nil || scope != .all }
    private var newProjectPath: String? { scope == .global ? nil : target?.project?.path }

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
                        Button("重新读取", action: reload).keyboardShortcut("r")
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

    // AppKit can deliver Return and arrow commands before SwiftUI has drawn the new results.
    private func current(_ rows: [QuickAction]) -> QuickAction? {
        rows.first { $0.id == selection } ?? rows.first
    }

    private var searchText: Binding<String> {
        Binding(
            get: { query },
            set: { value in
                // Trailing spaces between search terms must not reset the highlighted result.
                if value.split(whereSeparator: \.isWhitespace) != query.split(whereSeparator: \.isWhitespace) {
                    selection = nil
                }
                query = value
            })
    }

    private func clearSearch() {
        searchText.wrappedValue = ""
        focusRequest += 1
    }

    private func resettingSelection<Value>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding(
            get: { binding.wrappedValue },
            set: { value in
                binding.wrappedValue = value
                selection = nil
            })
    }

    private var toolbar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                Button {
                    focusRequest += 1
                } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                }.buttonStyle(.plain).keyboardShortcut("f").help("搜索快捷操作 ⌘F")
                    .accessibilityLabel("聚焦搜索框")
                FileSearchField(
                    text: searchText, move: { _ = move($0) }, enter: insertSelection,
                    cancel: { dismiss() }, placeholder: "搜索名称和内容", label: "搜索快捷操作",
                    focusRequest: focusRequest, page: { _ = move($0 * 5) }
                ).frame(maxWidth: .infinity).frame(height: 22)
                    .accessibilityIdentifier("actions.search")
                if !query.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 20, action: clearSearch)
                } else {
                    Text("⌘F").font(.system(size: 11)).foregroundStyle(Ink.hint).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
            Picker("类型", selection: resettingSelection($filter)) {
                Text("全部").tag(QuickAction.Kind?.none)
                ForEach(QuickAction.Kind.allCases, id: \.self) { kind in
                    Text(kind.title).tag(Optional(kind))
                }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 178)
                .accessibilityIdentifier("actions.kind")
            if target?.project != nil {
                Picker("范围", selection: resettingSelection($scope)) {
                    ForEach(QuickAction.Scope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.menu).frame(width: 105)
                    .accessibilityIdentifier("actions.scope")
            }
            IconAction("arrow.clockwise", "重新读取快捷操作 ⌘R", size: 13, action: reload)
                .keyboardShortcut("r")
        }.padding(.horizontal, 20).frame(height: 54)
    }

    private var browser: some View {
        let matches = found
        let selected = current(matches)
        return VStack(spacing: 0) {
            toolbar
            DividerLine()
            if matches.isEmpty {
                emptyResults
            } else {
                HStack(spacing: 0) {
                    list(matches, selected: selected?.id)
                    DividerLine(vertical: true)
                    if let selected { detail(selected).id(selected.id) }
                }.frame(maxHeight: .infinity)
            }
            if let error {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    Text(error).textSelection(.enabled)
                    Spacer()
                    IconAction("xmark", "收起错误信息", size: 11, length: 22) { self.error = nil }
                }.font(.system(size: 12)).foregroundStyle(Ink.red)
                    .padding(.horizontal, 20).padding(.vertical, 6)
            }
            DividerLine()
            footer(selected)
        }
    }

    private var emptyResults: some View {
        let available = actions.items.contains { $0.projectPath == nil || $0.projectPath == target?.project?.path }
        let searching = !query.trimmed.isEmpty
        return ContentUnavailableView {
            Label(
                available ? "没有匹配的快捷操作" : "还没有快捷操作",
                systemImage: available ? "magnifyingglass" : "bolt")
        } description: {
            if !available {
                Text("点「新建」保存常用的提示词或终端命令。")
            } else if searching {
                Text("试试更短的关键词，多个关键词之间用空格分隔。")
            } else {
                Text("当前筛选条件下还没有快捷操作。")
            }
        } actions: {
            if searching { Button("清空搜索", action: clearSearch) }
            if hasFilters {
                Button("显示全部") {
                    filter = nil
                    scope = .all
                    selection = nil
                    clearSearch()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func list(_ items: [QuickAction], selected: UUID?) -> some View {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let selectedIndex = items.firstIndex { $0.id == selected }
        return VStack(spacing: 0) {
            HStack {
                Text("\(items.count) 项").monospacedDigit()
                Spacer()
                Text("↑↓ 选择   ↩ 插入草稿").accessibilityHidden(true)
            }.font(.system(size: 11.5)).foregroundStyle(Ink.muted).padding(.horizontal, 16).frame(height: 32)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(items) { item in
                            row(item, chosen: item.id == selected, words: words).id(item.id)
                        }
                    }.padding(.horizontal, 8).padding(.bottom, 8)
                }
                .onChange(of: selected, initial: true) { _, id in if let id { reader.scrollTo(id) } }
                .onChange(of: selectedIndex) { _, _ in if let selected { reader.scrollTo(selected) } }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.isEmpty else { return .ignored }
                    insertSelection()
                    return .handled
                }
            }
        }.frame(width: 250).background(Ink.side)
    }

    private func highlighted(_ value: String, words: [String]) -> Text {
        guard !words.isEmpty else { return Text(verbatim: value) }
        var result = AttributedString(value)
        for word in words {
            if let range = result.range(of: word, options: [.caseInsensitive, .widthInsensitive]) {
                result[range].backgroundColor = Ink.accent.opacity(0.16)
                result[range].foregroundColor = Ink.text
                result[range].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        return Text(result)
    }

    private func row(_ item: QuickAction, chosen: Bool, words: [String]) -> some View {
        let title = item.title
        let metadata = item.scope.rawValue + " · " + item.kind.title
        let excerpt = item.matchedExcerpt(for: words)
        return Button {
            selection = item.id
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.kind == .prompt ? "text.bubble" : "terminal")
                    .frame(width: 18).foregroundStyle(chosen ? Ink.accent : Ink.muted)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    highlighted(title, words: words).fontWeight(chosen ? .semibold : .medium).lineLimit(1)
                    highlighted(excerpt ?? metadata, words: words)
                        .font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(1)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 10).frame(height: 52)
        }
        .buttonStyle(HoverStyle(chosen: chosen))
        .help(title + " · " + metadata)
        .accessibilityLabel(Text(verbatim: title + "，" + metadata))
        .accessibilityHint(Text(verbatim: excerpt ?? "选择并查看内容"))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("actions.item." + item.id.uuidString)
        .contextMenu {
            Button("插入草稿") { insert(item) }
            Button("复制内容") { copyContent(item) }
            Divider()
            Button("编辑") { edit(item) }
            moreActions(item)
        }
    }

    @ViewBuilder private func moreActions(_ item: QuickAction) -> some View {
        Button("创建副本") { edit(item.duplicate()) }
        Divider()
        Button("删除", role: .destructive) { delete(item) }
    }

    private func detail(_ item: QuickAction) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.title).font(.system(size: 15, weight: .semibold))
                        .lineLimit(1).help(item.title)
                    Text(item.kind.title + " · " + item.scope.rawValue)
                        .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                }
                Spacer(minLength: 0)
                IconAction(
                    copied == item.id ? "checkmark" : "doc.on.doc",
                    copied == item.id ? "已复制" : "复制内容 ⇧⌘C"
                ) {
                    if let latest = current(found) { copyContent(latest) }
                }.keyboardShortcut("c", modifiers: [.shift, .command])
                IconAction("square.and.pencil", "编辑 ⌥⌘E") {
                    if let latest = current(found) { edit(latest) }
                }.keyboardShortcut("e", modifiers: [.option, .command])
                Menu {
                    moreActions(item)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 22, height: 24)
                }.compactMenu().accessibilityLabel("更多操作")
            }
            if savedCopy == item.id {
                Label("另一窗口已改动原项，当前内容已另存为副本。", systemImage: "doc.on.doc")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            ScrollView {
                Text(verbatim: item.content)
                    .font(.system(size: 14, design: item.kind == .command ? .monospaced : .default))
                    .lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(item.kind == .command ? 12 : 0)
                    .background(item.kind == .command ? Ink.flat : Color.clear, in: RoundedRectangle(cornerRadius: 8))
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
                edit(QuickAction(kind: filter ?? .prompt, projectPath: newProjectPath))
            } label: {
                Label("新建", systemImage: "plus")
            }.buttonStyle(SoftStyle()).keyboardShortcut("n", modifiers: [.option, .command])
                .help("新建快捷操作 ⌥⌘N")
            if let text = draftText, !text.trimmed.isEmpty {
                Button("草稿存为提示词") {
                    edit(QuickAction(content: text, projectPath: newProjectPath))
                }.buttonStyle(.plain).keyboardShortcut("s", modifiers: [.shift, .command])
                    .help("草稿存为提示词 ⇧⌘S。原文和附件仍在对话中。")
            }
            if let removed = removals.last {
                Button(action: undoDelete) {
                    Label("撤销删除", systemImage: "arrow.uturn.backward")
                }.buttonStyle(SoftStyle()).help("恢复「" + removed.item.title + "」")
                    .accessibilityLabel(Text(verbatim: "撤销删除「" + removed.item.title + "」"))
                    .accessibilityIdentifier("actions.undoDelete")
            }
            Spacer(minLength: 0)
            if let selected {
                let label = draftText?.isEmpty == true ? "插入草稿" : "追加到草稿"
                let insertButton = Button(label, action: insertSelection)
                    .keyboardShortcut(.return, modifiers: .command).help(label + " ⌘↩")
                if selected.kind == .command && target?.project != nil {
                    insertButton.buttonStyle(SoftStyle())
                    Button {
                        run(selected)
                    } label: {
                        Label("在终端运行", systemImage: "terminal")
                    }.buttonStyle(SolidStyle())
                } else {
                    insertButton.buttonStyle(SolidStyle())
                }
            }
        }.padding(.horizontal, 20).frame(height: 62)
    }

    private func move(_ step: Int) -> KeyPress.Result {
        let rows = found
        guard !rows.isEmpty else { return .ignored }
        let index = rows.firstIndex(where: { $0.id == selection }) ?? 0
        selection = rows[min(rows.count - 1, max(0, index + step))].id
        return .handled
    }

    private func reload() {
        let previous = current(found)?.id
        do {
            try actions.load()
            let rows = found
            selection = rows.first { $0.id == previous }?.id ?? rows.first?.id
            error = nil
            savedCopy = nil
            loadError = nil
        } catch { loadError = error.localizedDescription }
    }

    private func edit(_ item: QuickAction) {
        error = nil
        editor = item
    }

    private func copyContent(_ item: QuickAction) {
        ws.copy(item.content)
        copied = item.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == item.id { copied = nil } }
    }

    private func delete(_ item: QuickAction) {
        let rows = found
        let active = current(rows)?.id
        let index = rows.firstIndex { $0.id == item.id } ?? 0
        do {
            if let removal = try actions.remove(item.id) { removals.append(removal) }
            let remaining = found
            if let active, remaining.contains(where: { $0.id == active }) {
                selection = active
            } else {
                selection = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)].id
            }
            if savedCopy == item.id { savedCopy = nil }
            error = nil
        } catch { self.error = "删除失败。\(error.localizedDescription)" }
    }

    private func undoDelete() {
        guard let removal = removals.last else { return }
        do {
            let restored = try actions.restore(removal)
            removals.removeLast()
            reveal(restored, original: removal.item.id)
        } catch { self.error = "恢复失败。\(error.localizedDescription)" }
    }

    private func save(_ item: QuickAction) throws {
        let savedID = try actions.save(item)
        reveal(savedID, original: item.id)
        editor = nil
    }

    /// Preserve each search control that still includes the saved or restored item.
    private func reveal(_ id: UUID, original: UUID) {
        guard let saved = actions.items.first(where: { $0.id == id }),
            saved.projectPath == nil || saved.projectPath == target?.project?.path
        else {
            selection = nil
            error = "另一窗口已更改这条快捷操作的适用范围。"
            return
        }
        if let kind = filter, kind != saved.kind { filter = nil }
        if scope != .all && scope != saved.scope { scope = .all }
        if !query.isEmpty && !found.contains(where: { $0.id == id }) { query = "" }
        selection = id
        savedCopy = id == original ? nil : id
        error = nil
    }

    private func insertSelection() {
        if let latest = current(found) { insert(latest) }
    }

    private func insert(_ item: QuickAction) {
        // Key repeat can deliver another Return before the sheet finishes closing.
        guard !inserted, editor == nil, loadError == nil else { return }
        guard let target, let draftText else {
            error = "原对话已不存在，请重新打开快捷操作。"
            return
        }
        inserted = true
        ws.setText(item.added(to: draftText), for: target.session)
        if let id = target.session, id != ws.library.selected { ws.select(id) }
        dismiss()
        DispatchQueue.main.async { ws.focusID += 1 }
    }

    private func run(_ displayed: QuickAction) {
        // A search or an arrow key may have changed the selection before this button was redrawn.
        guard let item = current(found), item == displayed, item.kind == .command, let project = target?.project else {
            return
        }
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
        let validation = item.validationIssue
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(existing ? "编辑快捷操作" : "新建快捷操作").font(.system(size: 17, weight: .semibold))
                Spacer()
                Picker("类型", selection: $item.kind) {
                    ForEach(QuickAction.Kind.allCases, id: \.self) { kind in Text(kind.title).tag(kind) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 152)
                    .accessibilityIdentifier("actions.editor.kind")
            }
            HStack(spacing: 14) {
                TextField("名称，留空使用内容首行", text: $item.name).textFieldStyle(.roundedBorder)
                    .controlSize(.large).accessibilityLabel("名称，留空使用内容首行")
                    .accessibilityIdentifier("actions.editor.name")
                if let project {
                    Picker("范围", selection: $item.projectPath) {
                        Text("全局").tag(String?.none)
                        Text("当前项目 · " + project.name).tag(Optional(project.path))
                    }.frame(width: 232).lineLimit(1).truncationMode(.middle)
                        .help(item.projectPath == nil ? "所有项目都能使用" : project.path)
                } else {
                    Text("全局").foregroundStyle(Ink.muted)
                }
            }
            ActionEditor(text: $item.content, kind: item.kind)
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(8)
                .background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.rim))
                .overlay(alignment: .topLeading) {
                    if item.content.isEmpty {
                        Text(item.kind == .prompt ? "输入要插入草稿的提示词…" : "输入在项目目录运行的 zsh 命令…")
                            .font(.system(size: 14)).foregroundStyle(Ink.hint)
                            .padding(.leading, 14).padding(.top, 9)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .accessibilityLabel(item.kind.title + "内容")
                .accessibilityIdentifier("actions.editor.content")
            if let problem = issue ?? (item.content.isEmpty ? nil : validation) {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
            }
            HStack(spacing: 12) {
                Text(item.kind == .prompt ? "插入草稿后，可以继续编辑再发送。" : "在项目中点「在终端运行」后，用本机 zsh 执行。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer()
                Button("取消", action: cancel).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try save(item) } catch { issue = error.localizedDescription }
                }.buttonStyle(SolidStyle()).disabled(validation != nil).opacity(validation == nil ? 1 : 0.48)
                    .keyboardShortcut("s").help(validation ?? "保存快捷操作 ⌘S")
                    .accessibilityIdentifier("actions.editor.save")
            }
        }.padding(22).onChange(of: item) { _, _ in issue = nil }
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

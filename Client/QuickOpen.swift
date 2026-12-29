import AppKit
import SwiftUI

struct QuickOpen: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let project = ws.currentProject, let session = ws.current {
                QuickFiles(project: project, session: session.id).id([session.id, project.id, project.path])
            } else {
                VStack(spacing: 0) {
                    SheetTop(title: "快速打开", dismiss: { dismiss() })
                    ContentUnavailableView(
                        "请先打开项目", systemImage: "folder",
                        description: Text("按 ⌘O 选择项目文件夹后，可以按文件名或路径搜索。")
                    ).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }.frame(width: 740, height: 502).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
    }
}

private struct QuickFiles: View {
    @Environment(\.dismiss) private var dismiss
    let project: Project
    let session: String
    @State private var search = FileSearch()
    @State private var input = ""
    @State private var focusRequest = 0
    @State private var scanned: Int?
    @State private var failed = false
    @State private var results = FileResults()
    @State private var recent: [String] = []
    @State private var revision = 0
    @State private var includeAll = false
    @State private var visible = 100
    @State private var selectionVersion = 0
    @State private var closing = false

    private var key: String { "Liny.quickOpen." + project.id }
    private var query: FileQuery { FileQuery(input, root: project.path) }
    private var desired: FileResults.Search { .init(revision: revision, term: query.term) }
    private var request: FileResults.Search? { scanned == revision ? desired : nil }
    private var ready: Bool { results.search == desired }
    private var searchText: Binding<String> {
        Binding(
            get: { input },
            set: { value in
                let next = FileQuery(value, root: project.path)
                let previous = query
                if next != previous { selectionVersion += 1 }
                if next.term != previous.term {
                    results.cancelKeys()
                    results.expanded = false
                }
                input = value
            })
    }
    private var selectedFile: ProjectSource? {
        guard let path = results.path else { return nil }
        return ProjectSource(
            turn: "", session: session, project: FileSearch.physicalRoot(project.path), path: path)
    }

    var body: some View {
        // State can change before SwiftUI cancels the previous task or replaces its buttons.
        let scanID = revision
        let all = includeAll
        let job = request
        let selection = selectionVersion
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if results.expanded {
                    IconAction("sidebar.left", "显示文件列表并返回搜索框", size: 15) {
                        results.expanded = false
                        focusRequest += 1
                    }
                }
                HStack(spacing: 6) {
                    Button {
                        focusRequest += 1
                    } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: 14))
                            .foregroundStyle(Ink.muted).frame(width: 20, height: 24)
                    }.buttonStyle(.plain).keyboardShortcut("l")
                        .accessibilityLabel("聚焦文件搜索框").help("重新输入文件名或路径  ⌘L")
                    FileSearchField(
                        text: searchText, move: { press($0 < 0 ? .up : .down) },
                        enter: { press(.enter) }, cancel: close,
                        placeholder: "文件名或路径，可加 :行号 跳转", focusRequest: focusRequest,
                        page: { press($0 < 0 ? .up : .down, steps: 8) }
                    ).frame(maxWidth: .infinity).frame(height: 22)
                        .accessibilityIdentifier("quickOpen.search")
                    if !input.isEmpty {
                        IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 21, action: clearSearch)
                    } else {
                        Text("⌘L").font(.system(size: 11)).foregroundStyle(Ink.muted).accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 10).frame(height: 32)
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
                Text(project.name).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 140, alignment: .trailing).help(project.path)
                Toggle("全部文件", isOn: Binding(get: { includeAll }, set: changeScope))
                    .toggleStyle(.checkbox).fixedSize().help("搜索范围包括隐藏文件、依赖与构建产物")
                IconAction("arrow.clockwise", "重新扫描项目  ⌘R", size: 13, action: rescan)
                    .keyboardShortcut("r")
                Button("关闭", action: close).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).frame(height: 53)
            DividerLine()
            if failed {
                ContentUnavailableView {
                    Label("无法读取项目", systemImage: "folder.badge.questionmark")
                } description: {
                    Text("请检查目录位置和读取权限。\n\(project.path)").textSelection(.enabled)
                } actions: {
                    Button("重新扫描", action: rescan)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !ready && (results.search?.revision != revision || results.path == nil) {
                HStack(spacing: 10) {
                    Waiting()
                    Text(scanned == revision ? "正在搜索…" : "正在读取项目文件…").foregroundStyle(Ink.muted)
                }.frame(maxHeight: .infinity)
            } else if let file = selectedFile {
                HStack(spacing: 0) {
                    if !results.expanded {
                        list.frame(width: 245).background(Ink.side)
                        DividerLine(vertical: true)
                    }
                    QuickSource(
                        file: file, line: query.line,
                        isCurrent: { !closing && selection == selectionVersion && ready && selectedFile == file },
                        remember: { remember(file.path) }, close: close
                    ).id(file).frame(maxWidth: .infinity)
                }.disabled(!ready)
            } else {
                ContentUnavailableView {
                    Label(query.term.isEmpty ? "项目中没有可预览的文件" : "没有匹配的文件", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(includeAll ? "试试更短的文件名，或检查项目目录。" : "隐藏文件、依赖和构建产物可在「全部文件」中查找。")
                } actions: {
                    if !input.isEmpty { Button("清空搜索", action: clearSearch) }
                    if !includeAll { Button("搜索全部文件") { changeScope(true) } }
                    if input.isEmpty && includeAll { Button("重新扫描", action: rescan) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: scanID) {
            guard !Task.isCancelled, scanID == revision else { return }
            failed = false
            recent = UserDefaults.standard.stringArray(forKey: key) ?? []
            do {
                try await search.scan(project.url, recent: recent, includeAll: all)
                guard !Task.isCancelled, scanID == revision else { return }
                scanned = scanID
            } catch {
                guard !Task.isCancelled, scanID == revision else { return }
                failed = true
            }
        }
        .task(id: job) {
            guard !closing, let job, job == request, results.search != job,
                let paths = try? await search.matches(job.term), !closing, !Task.isCancelled, job == request
            else { return }
            let opened = results.replace(with: paths, for: job)
            visible = max(100, results.selected + 100)
            for path in opened { remember(path) }
        }
        .onDisappear { closing = true }
    }

    // Moving the selection changes button styling, but not the highlighted path.
    private struct PathLabel: View, Equatable {
        let path: String
        let projectName: String
        let words: [String]

        var body: some View {
            let name = path as NSString
            let folder = name.deletingLastPathComponent
            VStack(alignment: .leading, spacing: 3) {
                highlighted(name.lastPathComponent)
                    .font(.system(size: 13, weight: .medium))
                highlighted(folder.isEmpty ? projectName : folder)
                    .font(.system(size: 11)).foregroundStyle(Ink.muted)
            }.lineLimit(1).truncationMode(.middle)
        }

        private func highlighted(_ value: String) -> Text {
            guard !words.isEmpty else { return Text(verbatim: value) }
            var label = AttributedString(value)
            for word in words {
                if let range = label.range(of: word, options: .caseInsensitive) {
                    label[range].foregroundColor = Ink.accent
                    label[range].inlinePresentationIntent = .stronglyEmphasized
                }
            }
            return Text(label)
        }
    }

    private func symbol(_ path: NSString) -> String {
        switch path.pathExtension.lowercased() {
        case "swift": return "swift"
        case "md", "txt", "rst": return "doc.text"
        case "json", "toml", "yml", "yaml": return "curlybraces"
        case "png", "jpg", "jpeg", "webp", "svg": return "photo"
        default: return "chevron.left.forwardslash.chevron.right"
        }
    }

    private var list: some View {
        let paths = results.paths
        let selected = results.selected
        let projectName = project.name
        let displayed = results.search
        let words = (displayed?.term ?? "").split { $0.isWhitespace || $0 == "/" }.map(String.init)
        return VStack(spacing: 0) {
            HStack {
                if ready {
                    Text("\(selected + 1) / \(paths.count)").monospacedDigit()
                        .accessibilityLabel("选中第 \(selected + 1) 个文件，共 \(paths.count) 个")
                    Spacer(minLength: 4)
                    Text("↑↓ 选择   ↩ 展开").help("也可用 Page Up 和 Page Down 翻页选择")
                } else {
                    Text("正在搜索…")
                    Spacer()
                }
            }.font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(1)
                .padding(.horizontal, 14).frame(height: 32)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(0..<min(paths.count, visible), id: \.self) { index in
                            let path = paths[index]
                            let name = path as NSString
                            let isRecent = recent.contains(path)
                            Button {
                                guard !closing, displayed == request, ready, !results.expanded,
                                    results.paths.indices.contains(index), results.paths[index] == path
                                else { return }
                                if index != results.selected { selectionVersion += 1 }
                                results.selected = index
                                press(.enter)
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: symbol(name))
                                        .frame(width: 16).foregroundStyle(index == selected ? Ink.accent : Ink.muted)
                                    PathLabel(path: path, projectName: projectName, words: words).equatable()
                                    Spacer(minLength: 0)
                                    if isRecent {
                                        Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(Ink.muted)
                                    }
                                }.padding(.horizontal, 9).frame(height: 44)
                            }.buttonStyle(HoverStyle(chosen: index == selected))
                                .id(index).help(isRecent ? "最近打开 · \(path)" : path)
                                .accessibilityLabel(isRecent ? "最近打开，\(path)" : path)
                                .accessibilityHint("展开文件预览")
                                .accessibilityAddTraits(index == selected ? .isSelected : [])
                                .onAppear {
                                    if displayed == results.search, index + 1 == visible, visible < paths.count {
                                        visible += 100
                                    }
                                }
                        }
                    }.padding(.horizontal, 6).padding(.bottom, 6)
                }
                .onChange(of: results.search?.term) { _, _ in reader.scrollTo(results.selected, anchor: .top) }
                .onChange(of: selected) { _, next in reader.scrollTo(next) }
                .onAppear { reader.scrollTo(selected) }
            }
        }
    }

    private func clearSearch() {
        results.expanded = false
        searchText.wrappedValue = ""
        focusRequest += 1
    }

    private func close() {
        closing = true
        results.cancelKeys()
        dismiss()
    }

    private func changeScope(_ value: Bool) {
        guard value != includeAll else { return }
        includeAll = value
        rescan()
    }

    private func rescan() {
        selectionVersion += 1
        results.cancelKeys()
        revision += 1
    }

    private func press(_ key: FileResults.Key, steps: Int = 1) {
        guard !closing, !failed else { return }
        let job = desired
        let previous = results.selected
        // Use the same bounded navigation and pending-key queue during an in-flight search.
        for _ in 0..<steps {
            if let path = results.press(key, for: job) { remember(path) }
        }
        if results.selected != previous { selectionVersion += 1 }
        if results.selected >= visible { visible += 100 }
    }

    private func remember(_ path: String) {
        recent = [path] + recent.filter { $0 != path }.prefix(19)
        UserDefaults.standard.set(recent, forKey: key)
    }
}

private struct QuickSource: View {
    @EnvironmentObject private var ws: Workspace
    let file: ProjectSource
    let line: Int?
    let isCurrent: () -> Bool
    let remember: () -> Void
    let close: () -> Void
    @State private var verificationID = 0
    @State private var reload = 0
    @State private var warning: String?
    @StateObject private var controls = SourcePreviewControls()

    private var url: URL { URL(fileURLWithPath: file.fullPath, isDirectory: false) }
    private var html: Bool { ["html", "htm"].contains(url.pathExtension.lowercased()) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(file.path).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                    .truncationMode(.middle).help(file.path).textSelection(.enabled)
                Spacer(minLength: 2)
                if controls.available {
                    IconAction(
                        "magnifyingglass", controls.isPaged ? "查找当前页  ⌘F" : "查找文件内容  ⌘F",
                        size: 13, length: 26, action: controls.find
                    ).keyboardShortcut("f")
                }
                IconAction("doc.on.doc", "复制相对路径", size: 12, length: 26) {
                    if isCurrent() { ws.copy(file.path) }
                }
                IconAction("square.and.pencil", "在 Liny 中编辑", size: 13, length: 26) {
                    verified {
                        close()
                        NotificationCenter.default.post(name: .linyOpenEditor, object: url, userInfo: ["line":line ?? 1])
                    }
                }
                IconAction("folder", "在访达中显示", size: 13, length: 26) {
                    verified { ws.reveal(url) }
                }
                IconAction("arrow.up.forward.square", "在 Cursor 中打开", size: 14, length: 26) {
                    verified { ws.openInCursor(url) }
                }
            }.padding(.horizontal, 12).frame(height: 38)
            DividerLine()
            SourceReader(file: file, line: line, refresh: reload, controls: controls) { selections, version in
                quote(selections, version)
            } footer: { source, target, _ in
                DividerLine()
                if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12)).foregroundStyle(Ink.amber)
                        .padding(.horizontal, 12).padding(.top, 10).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 8) {
                    if let source {
                        Text(source.hasMore || source.firstLine > 1 ? "仅查找本页" : "\(source.lastLine) 行")
                            .monospacedDigit().foregroundStyle(Ink.muted).lineLimit(1)
                            .help("拖选代码后按 ⌘↩ 引用所选内容")
                    }
                    Spacer(minLength: 1)
                    if html {
                        Button("网页预览") {
                            verified {
                                close()
                                ws.openWeb(url)
                            }
                        }.buttonStyle(SoftStyle())
                    }
                    Button("添加附件") {
                        verified {
                            ws.attach([url])
                            ws.focusID += 1
                            close()
                        }
                    }.buttonStyle(SoftStyle())
                    if let source {
                        Button(action: controls.quote) {
                            HStack(spacing: 7) {
                                Text(controls.quoteTitle(for: source, target: target))
                                Text("⌘↩").font(.system(size: 11)).accessibilityHidden(true)
                            }.fixedSize()
                        }
                        .buttonStyle(SolidStyle()).keyboardShortcut(.return, modifiers: .command)
                        .help("引用所选内容到草稿。未选择文字时引用光标所在行。")
                        .onDisappear { verificationID += 1 }  // Paging also replaces the quote target.
                    }
                }.font(.system(size: 11.5)).padding(.horizontal, 12).frame(height: 54)
            }
        }
        .onChange(of: line) { _, _ in warning = nil }
        .onDisappear { verificationID += 1 }
    }

    private func quote(_ fragments: [SourceFragment], _ version: ProjectSource.Version) {
        verified(version) {
            ws.fill(file.quote(fragments))
            close()
        }
    }

    private func verified(_ expected: ProjectSource.Version? = nil, action: @escaping @MainActor () -> Void) {
        guard isCurrent() else { return }
        verificationID += 1
        let ticket = verificationID
        Task { @MainActor in
            guard ticket == verificationID, isCurrent() else { return }
            let current = await Task.detached(priority: .userInitiated) { file.version() }.value
            guard ticket == verificationID, isCurrent(),
                file.session == ws.current?.id, let project = ws.currentProject,
                file.project == FileSearch.physicalRoot(project.path)
            else { return }
            guard let current, expected == nil || current == expected else {
                warning = "文件已变化，请重新选择。"
                reload += 1
                return
            }
            warning = nil
            remember()
            action()
        }
    }
}

/// NSTextField lets the input method consume arrows and Return while choosing a candidate.
// SwiftUI can construct the overlay before it is attached to a window.
// Start editing once the actual field is mounted, including delayed mounts.
private final class FileSearchInput: NSTextField {
    var initialFocus: ((FileSearchInput, NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, initialFocus != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, let focus = self.initialFocus else { return }
            self.initialFocus = nil
            focus(self, window)
        }
    }
}

struct FileSearchField: NSViewRepresentable {
    @Binding var text: String
    let move: (Int) -> Void
    let enter: () -> Void
    let cancel: () -> Void
    var placeholder = "输入文件名或路径，添加 :行号 跳转"
    var label = "快速打开项目文件"
    var focusRequest = 0
    var page: ((Int) -> Void)? = nil
    var beforeFocus: ((NSView?) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FileSearchInput()
        field.font = .systemFont(ofSize: 15)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingHead
        field.placeholderString = placeholder
        field.setAccessibilityLabel(label)
        field.setAccessibilityHelp("按上下方向键选择结果，按回车确认。")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.initialFocus = { [beforeFocus] field, window in
            beforeFocus?(window.firstResponder as? NSView)
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let refocus = context.coordinator.control.focusRequest != focusRequest
        context.coordinator.control = self
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
        if refocus {
            DispatchQueue.main.async { [weak field] in
                guard let field, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
                    field.window?.makeFirstResponder(field) == true
                else { return }
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var control: FileSearchField
        init(_ field: FileSearchField) { control = field }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { control.text = field.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveDown(_:)): self.control.move(1)
            case #selector(NSResponder.moveUp(_:)): self.control.move(-1)
            case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)):
                guard let page = self.control.page else { return false }
                page(1)
            case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)):
                guard let page = self.control.page else { return false }
                page(-1)
            case #selector(NSResponder.insertNewline(_:)): self.control.enter()
            case #selector(NSResponder.cancelOperation(_:)): self.control.cancel()
            default: return false
            }
            return true
        }
    }
}

import AppKit
import Darwin
import SwiftUI

private struct ReviewEdit: Identifiable {
    let turn: String
    let note: ReviewNote
    let existing: Bool
    var id: ReviewNote.ID { note.id }
}

struct ChangesPanel: View {
    @EnvironmentObject var ws: Workspace
    @State private var wrap = false
    @State private var listHidden = false
    @State private var editor: ReviewEdit?
    @State private var showSource = false
    @State private var refresh = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 13, weight: .medium)).foregroundStyle(
                    Ink.muted)
                Text("文件变更").font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 3)
                if let t = ws.inspected {
                    ChangeCount(plus: t.totalPlus, minus: t.totalMinus)
                }
                IconAction("xmark", "关闭文件变更", size: 12, length: 24) { ws.inspectorVisible = false }
            }
            .padding(.horizontal, 15).frame(height: 51).background(WindowDragArea())
            DividerLine()
            if let t = ws.inspected {
                history(t)
                if !listHidden { fileList(t) }
                DividerLine()
                code(t)
                if (!showSource && ws.diffText?.contains("@@ ") == true) || !ws.library.reviewNotes[t.id].isEmpty {
                    reviewBar(t)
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

    private func reviewBar(_ turn: Turn) -> some View {
        let notes = ws.library.reviewNotes[turn.id]
        return HStack(spacing: 6) {
            if notes.isEmpty {
                Label("点行号或右键代码添加批注", systemImage: "text.bubble")
                    .foregroundStyle(Ink.muted)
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
                Spacer(minLength: 4)
                Button("追加到草稿") {
                    var draft = ws.draft
                    draft.text = ws.library.reviewNotes.append(to: draft.text, for: turn.id)
                    ws.draft = draft
                    ws.focusID += 1
                }.buttonStyle(SoftStyle()).help("将本轮所有文件的批注放到对话草稿末尾")
            }
        }.font(.system(size: 12))
            .padding(.horizontal, 13).frame(maxWidth: .infinity, minHeight: 35, alignment: .leading)
            .background(Ink.flat)
    }

    private func history(_ t: Turn) -> some View {
        HStack(spacing: 8) {
            IconAction(listHidden ? "chevron.right" : "chevron.down", "展开或收起文件", size: 10, length: 18) {
                listHidden.toggle()
            }
            Text("\(t.files.count) 个文件").font(.system(size: 12, weight: .medium))
            Spacer(minLength: 5)
            Menu {
                ForEach(ws.changes) { item in
                    Button {
                        ws.inspect(item)
                    } label: {
                        let name = String(item.prompt.shortened.prefix(28))
                        if t.id == item.id { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(t.id == ws.changes.first?.id ? "最近一次变更" : String(t.prompt.shortened.prefix(12)))
                    Image(systemName: "chevron.down").font(.system(size: 9))
                }.foregroundStyle(Ink.muted).font(.system(size: 11.5))
            }.compactMenu().help("选择会话中不同轮次的修改")
        }.frame(height: 34).padding(.horizontal, 13).background(Ink.flat.opacity(0.45))
    }

    private func fileList(_ t: Turn) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(t.files) { f in
                        Button {
                            ws.fetchDiff(t.id, f.path)
                        } label: {
                            HStack(spacing: 7) {
                                Image(
                                    systemName: f.kind == "added"
                                        ? "plus.square" : f.kind == "deleted" ? "minus.square" : "doc.text"
                                )
                                .font(.system(size: 12))
                                .foregroundStyle(
                                    f.kind == "added" ? Ink.green : f.kind == "deleted" ? Ink.red : Ink.muted
                                )
                                .frame(width: 15)
                                Text(f.title).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                                if !f.folder.isEmpty {
                                    Text(f.folder).lineLimit(1).truncationMode(.head).font(.system(size: 11))
                                        .layoutPriority(-1)
                                        .foregroundStyle(Ink.hint)
                                }
                                Spacer(minLength: 2)
                                if ws.library.reviewNotes[t.id].contains(where: { $0.id.file == f.path }) {
                                    Image(systemName: "text.bubble.fill").font(.system(size: 11))
                                        .foregroundStyle(Ink.accent).help("有待发送的批注")
                                }
                                if t.conflicts.contains(f.path) {
                                    Label("冲突", systemImage: "exclamationmark.triangle").font(.system(size: 11))
                                        .fixedSize()
                                        .foregroundStyle(Ink.amber)
                                } else if t.written.contains(f.path) {
                                    Image(systemName: "checkmark").font(.system(size: 11)).foregroundStyle(Ink.green)
                                }
                                if f.binary {
                                    Text("二进制").foregroundStyle(Ink.muted).font(.system(size: 11))
                                } else {
                                    ChangeCount(plus: f.plus, minus: f.minus)
                                }
                            }.font(.system(size: 12.5)).padding(.horizontal, 8).frame(height: 30)
                        }.buttonStyle(HoverStyle(chosen: f.path == ws.inspectPath))
                            .help(f.path).id(f.path).contextMenu { fileActions(t, f.path) }
                    }
                }.padding(.vertical, 5).padding(.horizontal, 7)
            }.frame(height: min(180, CGFloat(t.files.count) * 32 + 9))
                .onChange(of: ws.inspectPath) { _, path in if let path { reader.scrollTo(path) } }
        }
    }
    private func target(_ t: Turn, _ path: String) -> ProjectSource? {
        guard ws.current?.id == t.sid, ws.currentProject?.matchesFolder(t.project) == true,
            t.files.contains(where: { $0.path == path })
        else { return nil }
        return ProjectSource(turn: t.id, session: t.sid, project: t.project, path: path)
    }

    @ViewBuilder private func fileActions(_ t: Turn, _ path: String) -> some View {
        Button("复制相对路径") { ws.copy(path) }
        if let file = target(t, path) {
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
            case .text(let text, _): ws.copy(text)
            case .notice(let message): ws.tell(message)
            }
        }
    }

    @ViewBuilder private func code(_ t: Turn) -> some View {
        if let file = ws.inspectPath {
            let source = target(t, file)
            HStack(spacing: 3) {
                Text(file).font(.system(size: 11.5, weight: .medium, design: .monospaced)).lineLimit(1).truncationMode(
                    .middle
                )
                .help(file).textSelection(.enabled)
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
                    IconAction("doc.on.doc", "复制本机源码", size: 12, length: 24) { copySource(source) }
                } else {
                    IconAction("text.justify.left", "自动换行", active: wrap, size: 12, length: 24) { wrap.toggle() }
                    IconAction("doc.on.doc", "复制补丁", size: 12, length: 24) {
                        if let body = ws.diffText { ws.copy(body) }
                    }.disabled(ws.diffText == nil)
                }
                Menu {
                    fileActions(t, file)
                } label: {
                    Image(systemName: "ellipsis").frame(width: 22, height: 22)
                }.compactMenu()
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
            } else if let body = ws.diffText {
                let notes = ws.library.reviewNotes[t.id].filter { $0.id.file == file }
                DiffText(value: body, wrap: wrap, marked: Set(notes.map { $0.id.location })) { rows, index in
                    guard let note = ReviewNote(file: file, rows: rows, index: index) else { return }
                    let saved = notes.first { $0.id == note.id }
                    editor = ReviewEdit(turn: t.id, note: saved ?? note, existing: saved != nil)
                }
                .id(t.id + "/" + file).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Waiting().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            Spacer()
        }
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
    fileprivate static let reviewGutter = NSAttributedString.Key("LinyReviewGutter")
}

/// Gutter metadata never enters the selected patch text. Code behaves like normal NSTextView text.
private final class ReviewTextView: NSTextView {
    var rows: [ReviewLine] = []
    var review: (([ReviewLine], Int) -> Void)?

    private func row(at event: NSEvent, gutterOnly: Bool) -> Int? {
        guard let layoutManager, let textContainer, let textStorage else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let pt = NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: pt, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
            layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(pt)
        else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        guard index < textStorage.length else { return nil }
        let start =
            gutterOnly
            ? index : (textStorage.string as NSString).lineRange(for: NSRange(location: index, length: 0)).location
        return textStorage.attribute(.reviewGutter, at: start, effectiveRange: nil) as? Int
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
    static let unavailable = "本机项目中找不到可读取的普通文件。可切回差异查看本轮修改。"
    private static let limit = 2 * 1024 * 1024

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
        ws.current?.id == session && ws.currentProject?.path == project && ws.inspected?.id == turn
    }

    struct Version: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds, nanoseconds: Int
    }

    enum Content: Sendable {
        case text(String, Version)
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

    func read() -> Content {
        guard let current = version() else { return .notice(Self.unavailable) }
        let large = Content.notice("文件超过 2 MB，可从右上角菜单在 Cursor 中打开。")
        guard current.size <= Self.limit else { return large }
        let fd = Darwin.open(fullPath, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .notice(Self.unavailable) }
        defer { Darwin.close(fd) }
        guard version(fd) == current else { return .notice(Self.unavailable) }
        do {
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var bytes = try file.read(upToCount: Self.limit + 1) ?? Data()
            guard bytes.count <= Self.limit else { return large }
            guard bytes.count == current.size, version(fd) == current, version() == current else {
                return .notice("文件已变化，请刷新本机源码。")
            }
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
            let utf16 = bytes.starts(with: [0xFF, 0xFE]) || bytes.starts(with: [0xFE, 0xFF])
            guard let text = String(data: bytes, encoding: utf16 ? .utf16 : .utf8),
                !text.utf8.contains(where: { $0 < 9 || (14...31).contains($0) })
            else { return .notice("这是二进制文件或暂不支持的文本编码，无法预览源码。") }
            return text.isEmpty ? .notice("本机文件为空。") : .text(text, current)
        } catch {
            return .notice(Self.unavailable)
        }
    }

    func quote(_ start: Int, _ end: Int, _ selection: String) -> String {
        let lines = start == end ? "第 \(start) 行" : "第 \(start)–\(end) 行"
        let ticks = selection.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
        let fence = String(repeating: "`", count: max(3, ticks + 1))
        let newline = selection.utf8.last == 10 || selection.utf8.last == 13 ? "" : "\n"
        return "\(path) \(lines)\n\(fence)\n\(selection)\(newline)\(fence)\n"
    }
}

private struct ProjectSourcePane: View {
    @EnvironmentObject private var ws: Workspace
    let file: ProjectSource
    @Binding var refresh: Int
    @State private var content: ProjectSource.Content?

    var body: some View {
        Group {
            switch content {
            case .text(let text, let version):
                SourcePreview(text: text, filename: file.path, line: nil) { first, last, selected in
                    Task {
                        let current = await Task.detached(priority: .userInitiated) { file.version() }.value
                        guard file.matches(ws), ws.inspectPath == file.path else { return }
                        guard current == version else {
                            refresh += 1
                            return ws.tell("本机文件已变化，请重新选择要引用的内容。")
                        }
                        ws.fill(file.quote(first, last, selected))
                    }
                }
                .help("选中代码后右键引用到对话，按 ⌘F 查找。")
            case .notice(let message):
                Text(message).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .multilineTextAlignment(.center).padding(20)
            case nil:
                Waiting()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: refresh) {
            let value = await Task.detached(priority: .userInitiated) { file.read() }.value
            guard !Task.isCancelled, file.matches(ws), ws.inspectPath == file.path else { return }
            content = value
        }
    }
}

/// A single selectable text view also supports selection spanning multiple hunks.
struct DiffText: NSViewRepresentable {
    var value: String
    var wrap: Bool
    var marked: Set<ReviewLine.Location> = []
    var onComment: (([ReviewLine], Int) -> Void)?
    @Environment(\.colorScheme) private var appearance
    final class Cache {
        var previous: String?
        var wrap: Bool?
        var tone: ColorScheme?
        var marked: Set<ReviewLine.Location> = []
    }
    func makeCoordinator() -> Cache { Cache() }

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
        text.review = onComment
        if cache.wrap != wrap {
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
        if value != cache.previous || appearance != cache.tone || marked != cache.marked {
            let changed = cache.previous != value
            cache.previous = value
            cache.tone = appearance
            cache.marked = marked
            if changed { text.rows = ReviewLine.parse(value) }
            text.textStorage?.setAttributedString(Self.format(text.rows, dark: appearance == .dark, marked: marked))
            text.sizeToFit()
            if changed { text.scrollToBeginningOfDocument(nil) }
        }
    }

    static func format(_ patch: String, dark: Bool) -> NSAttributedString {
        format(ReviewLine.parse(patch), dark: dark, marked: [])
    }

    private static func format(
        _ rows: [ReviewLine], dark: Bool, marked: Set<ReviewLine.Location>
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let nums = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let format = NSMutableParagraphStyle()
        format.minimumLineHeight = 20
        format.lineSpacing = 1
        format.headIndent = 83
        format.defaultTabInterval = 28
        format.tabStops = []
        func paint(_ v: Int) -> NSColor {
            NSColor(
                srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
                blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        let regular = paint(dark ? 0xEAE8E6 : 0x2D2E2B)
        let faded = paint(dark ? 0x9E9FA6 : 0x737570)
        let plus = paint(dark ? 0x96E0A9 : 0x196439)
        let minus = paint(dark ? 0xFFB3A9 : 0x9A322B)
        let regularBG = NSColor.clear
        let greenBG = paint(dark ? 0x233B2D : 0xE6F6E9)
        let redBG = paint(dark ? 0x492C2B : 0xFCE9E8)
        let labelBG = paint(dark ? 0x273746 : 0xEAF2FA)
        let label = paint(dark ? 0xA8CCE7 : 0x376485)
        let accent = paint(dark ? 0xFFAC80 : 0xAE4119)
        for (index, row) in rows.enumerated() {
            let text: String
            let color: NSColor
            let bg: NSColor
            if let location = row.location {
                text = row.text
                color = location.old == nil ? plus : location.new == nil ? minus : regular
                bg = location.old == nil ? greenBG : location.new == nil ? redBG : regularBG
                let number =
                    (location.old.map { String(format: "%5ld", $0) } ?? "     ")
                    + (location.new.map { String(format: "%5ld", $0) } ?? "     ") + "  "
                let annotated = marked.contains(location)
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: nums, .foregroundColor: annotated ? accent : faded,
                    .backgroundColor: bg, .paragraphStyle: format,
                    .underlineStyle: annotated ? NSUnderlineStyle.single.rawValue : 0,
                    .reviewGutter: index, .cursor: NSCursor.pointingHand,
                    .toolTip: annotated ? "编辑批注" : "添加批注",
                ]
                out.append(NSAttributedString(string: number, attributes: attributes))
            } else {
                text = "  " + row.text
                color = row.isHunk ? label : faded
                bg = row.isHunk ? labelBG : regularBG
            }
            out.append(
                NSAttributedString(
                    string: text + "\n",
                    attributes: [.font: font, .foregroundColor: color, .backgroundColor: bg, .paragraphStyle: format]))
        }
        return out
    }
}

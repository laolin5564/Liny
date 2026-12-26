import AppKit
import SwiftUI

struct QuickOpen: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            if let project = ws.currentProject, let session = ws.current {
                QuickFiles(project: project, session: session.id).id(session.id)
            } else {
                VStack(spacing: 0) {
                    SheetTop(title: "快速打开", dismiss: { dismiss() })
                    ContentUnavailableView(
                        "请先打开项目", systemImage: "folder",
                        description: Text("按 ⌘O 选择项目文件夹后，可以按文件名或路径搜索。"))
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
    @State private var scanned = false
    @State private var failed = false
    @State private var indexedTerm: String?
    @State private var pendingEnter = false
    @State private var paths: [String] = []
    @State private var selected = 0
    @State private var expanded = false
    @State private var recent: [String] = []
    @State private var revision = 0
    @State private var includeAll = false
    @State private var visible = 100

    private var key: String { "Liny.quickOpen." + project.id }
    private var query: FileQuery { FileQuery(input) }
    private var selectedFile: ProjectSource? {
        guard indexedTerm == query.term, paths.indices.contains(selected) else { return nil }
        return ProjectSource(
            turn: "", session: session, project: FileSearch.physicalRoot(project.path), path: paths[selected])
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if expanded {
                    IconAction("sidebar.left", "显示文件列表", size: 15) { expanded = false }
                } else {
                    Image(systemName: "magnifyingglass").font(.system(size: 16)).foregroundStyle(Ink.muted)
                }
                FileSearchField(text: $input, move: move, enter: enter, cancel: { dismiss() })
                    .frame(maxWidth: .infinity).frame(height: 22)
                if !input.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 21) { input = "" }
                }
                Text(project.name).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 140, alignment: .trailing).help(project.path)
                Toggle("全部文件", isOn: $includeAll)
                    .toggleStyle(.checkbox).fixedSize().help("搜索范围包括隐藏文件、依赖与构建产物")
                    .onChange(of: includeAll) { _, _ in revision += 1 }
                IconAction("arrow.clockwise", "重新扫描项目", size: 13) { revision += 1 }
                Button("关闭") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).frame(height: 53)
            DividerLine()
            if failed {
                ContentUnavailableView(
                    "无法读取项目", systemImage: "folder.badge.questionmark",
                    description: Text("请检查项目目录是否仍在原位置，然后重新扫描。"))
            } else if !scanned || indexedTerm != query.term {
                HStack(spacing: 10) {
                    Waiting()
                    Text(scanned ? "正在搜索…" : "正在读取项目文件…").foregroundStyle(Ink.muted)
                }.frame(maxHeight: .infinity)
            } else if let file = selectedFile {
                HStack(spacing: 0) {
                    if !expanded {
                        list.frame(width: 245).background(Ink.side)
                        DividerLine(vertical: true)
                    }
                    QuickSource(file: file, line: query.line, remember: { remember(file.path) })
                        .id(file).frame(maxWidth: .infinity)
                }
            } else {
                ContentUnavailableView(
                    "没有匹配的文件", systemImage: "doc.text.magnifyingglass",
                    description: Text("可输入文件名或路径片段，例如 Client App.swift:25。"))
            }
        }
        .task(id: revision) {
            scanned = false
            failed = false
            indexedTerm = nil
            recent = UserDefaults.standard.stringArray(forKey: key) ?? []
            do {
                try await search.scan(project.url, recent: recent, includeAll: includeAll)
                if !Task.isCancelled { scanned = true }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .task(id: scanned ? query.term : nil) {
            guard scanned else { return }
            let term = query.term
            guard let results = try? await search.matches(term), !Task.isCancelled else { return }
            paths = results
            indexedTerm = term
            selected = 0
            visible = 100
            if pendingEnter { enter() }
        }
        .onChange(of: input) { _, _ in
            expanded = false
            pendingEnter = false
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(paths.count) 个文件").monospacedDigit()
                Spacer()
                Text("↑↓ 选择   ↩ 展开")
            }.font(.system(size: 11.5)).foregroundStyle(Ink.muted).padding(.horizontal, 14).frame(height: 32)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(0..<min(paths.count, visible), id: \.self) { index in
                            let path = paths[index]
                            let name = path as NSString
                            Button {
                                selected = index
                                enter()
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: recent.contains(path) ? "clock" : "doc.text")
                                        .frame(width: 16).foregroundStyle(index == selected ? Ink.accent : Ink.muted)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(name.lastPathComponent).font(.system(size: 13, weight: .medium))
                                        Text(
                                            name.deletingLastPathComponent.isEmpty
                                                ? project.name : name.deletingLastPathComponent
                                        )
                                        .font(.system(size: 11)).foregroundStyle(Ink.muted)
                                    }.lineLimit(1).truncationMode(.middle)
                                    Spacer(minLength: 0)
                                }.padding(.horizontal, 9).frame(height: 44)
                            }.buttonStyle(HoverStyle(chosen: index == selected)).id(index).help(path)
                                .onAppear { if index + 1 == visible { visible += 100 } }
                        }
                    }.padding(.horizontal, 6).padding(.bottom, 6)
                }
                .onChange(of: selected) { _, next in reader.scrollTo(next) }
                .onAppear { reader.scrollTo(selected) }
            }
        }
    }

    private func move(_ delta: Int) {
        guard selectedFile != nil else { return }
        expanded = false
        selected = max(0, min(paths.count - 1, selected + delta))
        if selected >= visible { visible += 100 }
    }

    private func enter() {
        pendingEnter = indexedTerm != query.term
        guard let file = selectedFile else { return }
        remember(file.path)
        expanded.toggle()
    }

    private func remember(_ path: String) {
        recent = [path] + recent.filter { $0 != path }.prefix(19)
        UserDefaults.standard.set(recent, forKey: key)
    }
}

private struct QuickSource: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    let file: ProjectSource
    let line: Int?
    let remember: () -> Void
    @State private var content: ProjectSource.Content?
    @State private var excerpt: (number: Int, text: String)?
    @State private var reload = 0
    @State private var warning: String?

    private var url: URL { URL(fileURLWithPath: file.fullPath, isDirectory: false) }
    private var html: Bool { ["html", "htm"].contains(url.pathExtension.lowercased()) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text(file.path).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                    .truncationMode(.middle).help(file.path)
                Spacer(minLength: 2)
                IconAction("doc.on.doc", "复制相对路径", size: 12, length: 22) { ws.copy(file.path) }
                IconAction("arrow.up.forward.square", "在 Cursor 中打开", size: 14, length: 22) {
                    verified { ws.openInCursor(url) }
                }
            }.padding(.horizontal, 12).frame(height: 34)
            DividerLine()
            Group {
                switch content {
                case .text(let text, let version):
                    SourcePreview(text: text, filename: file.path, line: line) { first, last, selection in
                        quote(first, last, selection, version)
                    }.task(id: line) {
                        let requested = line ?? 1
                        let next = await Task.detached(priority: .userInitiated) {
                            FileQuery.excerpt(requested, in: text)
                        }.value
                        if !Task.isCancelled { excerpt = next }
                    }
                case .notice(let message):
                    Text(message).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .multilineTextAlignment(.center).padding(18)
                case nil:
                    Waiting()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            DividerLine()
            HStack(spacing: 8) {
                if let warning {
                    Text(warning).font(.system(size: 11.5)).foregroundStyle(Ink.amber)
                } else if case .text = content {
                    Text("选中代码后右键引用").font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                }
                Spacer(minLength: 1)
                if html {
                    Button("网页预览") {
                        verified {
                            dismiss()
                            ws.openWeb(url)
                        }
                    }.buttonStyle(SoftStyle())
                }
                Button("添加附件") {
                    verified {
                        ws.attach([url])
                        ws.focusID += 1
                        dismiss()
                    }
                }.buttonStyle(SoftStyle())
                if let excerpt, case .text(_, let version) = content {
                    Button("引用第 \(excerpt.number) 行") {
                        quote(excerpt.number, excerpt.number, excerpt.text, version)
                    }.buttonStyle(SolidStyle()).keyboardShortcut(.return, modifiers: .command)
                }
            }.padding(.horizontal, 12).frame(height: 54)
        }
        .task(id: reload) {
            content = nil
            excerpt = nil
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
            let value = await Task.detached(priority: .userInitiated) { file.read() }.value
            if !Task.isCancelled { content = value }
        }
        .onChange(of: line) { _, _ in excerpt = nil }
    }

    private func quote(_ first: Int, _ last: Int, _ body: String, _ version: ProjectSource.Version) {
        verified(version) {
            ws.fill(file.quote(first, last, body))
            dismiss()
        }
    }

    private func verified(_ expected: ProjectSource.Version? = nil, action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            let current = await Task.detached(priority: .userInitiated) { file.version() }.value
            guard file.session == ws.current?.id, let project = ws.currentProject,
                file.project == FileSearch.physicalRoot(project.path)
            else { return }
            guard let current, expected == nil || current == expected else {
                warning = "文件已变化，请重新选择。"
                reload += 1
                return
            }
            remember()
            action()
        }
    }
}

/// NSTextField lets the input method consume arrows and Return while choosing a candidate.
private struct FileSearchField: NSViewRepresentable {
    @Binding var text: String
    let move: (Int) -> Void
    let enter: () -> Void
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.font = .systemFont(ofSize: 15)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byTruncatingHead
        field.placeholderString = "输入文件名或路径，添加 :行号 跳转"
        field.setAccessibilityLabel("快速打开项目文件")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.control = self
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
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
            case #selector(NSResponder.insertNewline(_:)): self.control.enter()
            case #selector(NSResponder.cancelOperation(_:)): self.control.cancel()
            default: return false
            }
            return true
        }
    }
}

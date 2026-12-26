import AppKit
import SwiftUI

/// Present in a sheet. Changes reach the draft only after “完成”.
struct SessionReferencePicker: View {
    private struct SearchKey: Equatable {
        var text: String
        var kind: SessionReferenceKind?
        var project: String
        var version: Int
    }

    @ObservedObject private var ws: Workspace
    @Binding private var selection: [SessionReference]
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [SessionReference]
    @State private var index: SessionReferenceIndex?
    @State private var version = 0
    @State private var input = ""
    @State private var kind: SessionReferenceKind?
    @State private var project = ""
    @State private var results: [SessionReferenceCandidate] = []
    @State private var searched: SearchKey?
    @State private var focused: String?
    @State private var visible = 100
    @State private var pendingEnter = false

    init(ws: Workspace, selection: Binding<[SessionReference]>) {
        _ws = ObservedObject(wrappedValue: ws)
        _selection = selection
        _chosen = State(initialValue: selection.wrappedValue.uniqueSources)
    }

    private var key: SearchKey { SearchKey(text: input.trimmed, kind: kind, project: project, version: version) }
    private var current: SessionReferenceCandidate? { results.first { $0.id == focused } }

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            filters
            DividerLine()
            HStack(spacing: 0) {
                list.frame(width: 318).background(Ink.side)
                DividerLine(vertical: true)
                preview.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(maxHeight: .infinity)
            DividerLine()
            footer
        }
        .frame(width: 740, height: 504).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .task(id: ws.sessionReferenceRevision) {
            index = ws.sessionReferenceIndex()
            version += 1
        }
        .task(id: key) { await search(key) }
        .onChange(of: input) { _, _ in pendingEnter = false }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 16)).foregroundStyle(Ink.muted)
                .accessibilityHidden(true)
            ReferenceSearchField(text: $input, move: move, enter: enter, cancel: { dismiss() })
                .frame(maxWidth: .infinity).frame(height: 22)
            if !input.isEmpty {
                IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 22) { input = "" }
            }
            Picker("项目", selection: $project) {
                Text("全部项目").tag("")
                ForEach(index?.projects ?? []) { Text(verbatim: $0.name).tag($0.id) }
            }.labelsHidden().pickerStyle(.menu).frame(width: 176).help("限定来源所在的项目")
                .accessibilityIdentifier("reference.project")
        }.padding(.horizontal, 16).frame(height: 52)
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                filter(nil, "全部", number: 1)
                ForEach(Array(SessionReferenceKind.allCases.enumerated()), id: \.element) { offset, item in
                    filter(item, item.title, number: offset + 2)
                }
            }.padding(.horizontal, 12)
        }.scrollBounceBehavior(.basedOnSize).padding(.bottom, 9)
    }

    private func filter(_ value: SessionReferenceKind?, _ title: String, number: Int) -> some View {
        Button {
            kind = value
        } label: {
            Text(title).font(.system(size: 12, weight: kind == value ? .semibold : .regular))
                .foregroundStyle(kind == value ? Ink.text : Ink.muted)
                .padding(.horizontal, 10).frame(height: 25)
        }
        .buttonStyle(HoverStyle(chosen: kind == value))
        .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
        .help("\(title)  ⌘\(number)")
        .accessibilityAddTraits(kind == value ? .isSelected : [])
        .accessibilityIdentifier("reference.filter." + (value?.rawValue ?? "all"))
    }

    @ViewBuilder private var list: some View {
        if searched == nil {
            HStack(spacing: 9) {
                Waiting()
                Text("正在整理会话…").foregroundStyle(Ink.muted)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.isEmpty {
            ContentUnavailableView(
                index?.candidates.isEmpty == false ? "没有匹配的来源" : "还没有可引用的内容",
                systemImage: "text.magnifyingglass",
                description: Text(
                    index?.candidates.isEmpty == false ? "换个关键词，或查看全部类型和项目。" : "其他对话有结果后，就可以在这里选择。"))
        } else {
            VStack(spacing: 0) {
                HStack {
                    Text("\(results.count) 个来源").monospacedDigit()
                    Spacer()
                    Text("↑↓ 预览   ↩ 选择   ⌘↩ 完成")
                }.font(.system(size: 11)).foregroundStyle(Ink.muted).padding(.horizontal, 14).frame(height: 30)
                rows
            }
        }
    }

    private var rows: some View {
        let selected = Set(chosen.map(\.id))
        let shown = Array(results.prefix(visible))
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(shown) { item in
                        ReferenceRow(item: item, selected: selected.contains(item.id), focused: item.id == focused) {
                            focused = item.id
                            chosen.toggleSource(item.reference)
                        }
                        .onAppear {
                            if item.id == shown.last?.id, visible < results.count { visible += 100 }
                        }
                    }
                }.padding(.horizontal, 6).padding(.bottom, 6)
            }
            .onChange(of: focused) { _, next in
                if let next { reader.scrollTo(next) }
            }
        }
    }

    @ViewBuilder private var preview: some View {
        if let current {
            ReferencePreview(ws: ws, item: current) {
                // The binding may follow the active conversation. Save it before navigation.
                selection = chosen
                dismiss()
                ws.showSessionReference(current.reference)
            }.id(current.id)
        } else {
            Text("选择左侧来源查看内容").font(.system(size: 12)).foregroundStyle(Ink.hint)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if chosen.isEmpty {
                Text("可多选。引用内容会在发送时保存，之后不随原对话改变。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer(minLength: 0)
            } else {
                Text("已选 \(chosen.count)").font(.system(size: 12, weight: .medium)).monospacedDigit().fixedSize()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(chosen) { chip($0) }
                    }.padding(.vertical, 2)
                }.frame(maxWidth: .infinity)
                Button("清空") { chosen = [] }.buttonStyle(.plain).foregroundStyle(Ink.muted)
                    .font(.system(size: 12)).fixedSize()
            }
            Button("关闭") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                .fixedSize().help("关闭并放弃本次更改").accessibilityIdentifier("reference.close")
            Button("完成", action: finish).buttonStyle(SolidStyle())
                .keyboardShortcut(.return, modifiers: .command).fixedSize().help("使用已选引用  ⌘↩")
                .accessibilityIdentifier("reference.done")
        }.padding(.horizontal, 16).frame(height: 56)
    }

    private func chip(_ item: SessionReference) -> some View {
        let available = ws.hasReferenceSource(item)
        return HStack(spacing: 5) {
            Image(systemName: available ? item.source?.icon ?? "quote.opening" : "exclamationmark.triangle")
                .font(.system(size: 11)).foregroundStyle(available ? Ink.muted : Ink.amber)
            // A horizontal scroll view gives the text no width at which to truncate.
            Text(verbatim: item.title.count <= 26 ? item.title : "\(item.title.prefix(12))…\(item.title.suffix(13))")
                .font(.system(size: 12)).lineLimit(1).fixedSize()
            IconAction("xmark", "移除引用 \(item.title)", size: 9, length: 18) {
                chosen.removeAll { $0.id == item.id }
            }
        }
        .padding(.leading, 8).padding(.trailing, 3).frame(height: 26)
        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Ink.line))
        .help(available ? item.title : "来源已不可用，请移除：" + item.title)
    }

    private func search(_ request: SearchKey) async {
        guard let index else { return }
        if !request.text.isEmpty {
            do { try await Task.sleep(for: .milliseconds(70)) } catch { return }
        }
        let found = await index.search(
            request.text, kind: request.kind, projectID: request.project.isEmpty ? nil : request.project)
        guard !Task.isCancelled else { return }
        let refreshed = searched.map {
            $0.text == request.text && $0.kind == request.kind && $0.project == request.project
        } == true
        results = found
        searched = request
        if refreshed, let position = found.firstIndex(where: { $0.id == focused }) {
            visible = max(visible, position + 1)
        } else {
            focused = found.first?.id
            visible = 100
        }
        if pendingEnter { enter() }
    }

    private func move(_ step: Int) {
        guard !results.isEmpty else { return }
        let old = results.firstIndex { $0.id == focused } ?? (step > 0 ? -1 : results.count)
        let next = max(0, min(results.count - 1, old + step))
        if next >= visible { visible = next + 100 }
        focused = results[next].id
    }

    /// A quick Return applies to the text just typed, not to an earlier result list.
    private func enter() {
        pendingEnter = searched != key
        guard !pendingEnter, let current else { return }
        chosen.toggleSource(current.reference)
    }

    private func finish() {
        selection = chosen
        dismiss()
    }
}

private struct ReferenceRow: View {
    let item: SessionReferenceCandidate
    let selected: Bool
    let focused: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14)).foregroundStyle(selected ? Ink.accent : Ink.hint).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: item.source).font(.system(size: 13, weight: .medium))
                            .truncationMode(item.kind == .change ? .middle : .tail)
                        Spacer(minLength: 4)
                        Label(item.kind.title, systemImage: item.kind.icon).labelStyle(.titleAndIcon)
                            .font(.system(size: 11)).foregroundStyle(Ink.muted).fixedSize()
                    }
                    if !item.detail.isEmpty {
                        Text(verbatim: item.detail).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    }
                    HStack(spacing: 6) {
                        Text(verbatim: item.kind == .session ? item.project : item.location)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(item.updated.relativeLabel).fixedSize()
                    }.font(.system(size: 11)).foregroundStyle(Ink.hint)
                }.lineLimit(1)
            }
            .multilineTextAlignment(.leading).padding(.horizontal, 9).padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(HoverStyle(chosen: focused))
        .help(item.projectPath.isEmpty ? item.location : item.location + "\n" + item.projectPath)
        .accessibilityLabel("\(item.kind.title)，\(item.source)，\(item.location)")
        .accessibilityValue(selected ? "已选择" : "未选择")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("reference.row")
    }
}

private struct ReferencePreview: View {
    let ws: Workspace
    let item: SessionReferenceCandidate
    let open: () -> Void
    @State private var text: String?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.source).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    Text(verbatim: item.location).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button("打开原对话", action: open).buttonStyle(SoftStyle()).fixedSize()
                    .help("保留已选引用，打开原对话").accessibilityIdentifier("reference.open")
            }.padding(14)
            DividerLine()
            if !loaded {
                Waiting().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let text, !text.isEmpty {
                ScrollView {
                    ReferenceText(text: text, kind: item.kind).padding(14)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "暂时无法预览", systemImage: "doc.questionmark",
                    description: Text(item.kind == .change ? "补丁可能已清理，或本地服务正在恢复。" : "请检查原对话是否仍保留。"))
            }
        }
        .task {
            // Holding an arrow key shouldn't request every patch along the way.
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            let value = await ws.referencePreview(item.reference)
            guard !Task.isCancelled else { return }
            text = value
            loaded = true
        }
    }
}

private struct ReferenceText: View {
    let text: String
    let kind: SessionReferenceKind?

    var body: some View {
        Group {
            if kind == .change {
                Text(patch).font(.system(size: 12, design: .monospaced))
            } else {
                Text(verbatim: text)
                    .font(kind == .check ? .system(size: 12, design: .monospaced) : .system(size: 13))
                    .lineSpacing(kind == .check ? 1 : 3)
            }
        }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var patch: AttributedString {
        var result = AttributedString()
        for line in text.components(separatedBy: "\n") {
            var part = AttributedString(line + "\n")
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") {
                part.foregroundColor = Ink.muted
            } else if line.hasPrefix("+") {
                part.foregroundColor = Ink.green
            } else if line.hasPrefix("-") {
                part.foregroundColor = Ink.red
            }
            result.append(part)
        }
        return result
    }
}

/// The sent snapshot is authoritative. The live workspace is only used for navigation.
struct SessionReferenceList: View {
    @ObservedObject private var ws: Workspace
    private let references: [SessionReference]
    @State private var opened = false
    @State private var expanded: String?

    init(ws: Workspace, references: [SessionReference]) {
        _ws = ObservedObject(wrappedValue: ws)
        self.references = references.uniqueSources
    }

    var body: some View {
        if let first = references.first {
            Button {
                expanded = first.id
                opened = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: references.count == 1 ? first.source?.icon ?? "quote.opening" : "quote.opening")
                    if references.count == 1 {
                        Text(verbatim: "引用 " + first.title).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("引用 \(references.count) 个来源").monospacedDigit()
                    }
                }.font(.system(size: 12)).foregroundStyle(Ink.accent).padding(.horizontal, 6).frame(height: 24)
            }
            .buttonStyle(HoverStyle())
            .help(references.map(\.title).joined(separator: "\n"))
            .accessibilityLabel("查看本次引用的 \(references.count) 个来源")
            .accessibilityIdentifier("reference.citations")
            .popover(isPresented: $opened) { details }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("本次引用").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("发送时的内容").font(.system(size: 11)).foregroundStyle(Ink.muted)
            }.padding(.horizontal, 14).frame(height: 40)
            DividerLine()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(references) { item in
                        entry(item)
                        DividerLine()
                    }
                }.padding(.horizontal, 8)
            }
        }
        .frame(width: 500, height: 380).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
    }

    @ViewBuilder private func entry(_ item: SessionReference) -> some View {
        let open = expanded == item.id
        Button {
            expanded = open ? nil : item.id
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: item.source?.icon ?? "quote.opening").foregroundStyle(Ink.muted).frame(width: 18)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: item.title).font(.system(size: 13, weight: .medium)).lineLimit(open ? 3 : 1)
                        .truncationMode(.middle).multilineTextAlignment(.leading)
                    Text(item.source?.title ?? "引用").font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
                Spacer(minLength: 4)
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 11))
                    .foregroundStyle(Ink.hint)
            }.padding(.horizontal, 6).padding(.vertical, 9)
        }
        .buttonStyle(HoverStyle()).padding(.vertical, 2)
        .accessibilityValue(open ? "已展开" : "已收起")
        if open {
            VStack(alignment: .leading, spacing: 10) {
                if let excerpt = item.excerpt, !excerpt.isEmpty {
                    ReferenceText(text: excerpt, kind: item.source)
                } else {
                    Text("正文会在消息送达后保存。").font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
                HStack(spacing: 12) {
                    if ws.library.sessions.contains(where: { $0.id == item.sid }) {
                        Button("打开原对话") {
                            opened = false
                            ws.showSessionReference(item)
                        }.buttonStyle(.link).accessibilityIdentifier("reference.source")
                    } else {
                        Text("原对话已删除").foregroundStyle(Ink.hint)
                    }
                    if let excerpt = item.excerpt, !excerpt.isEmpty {
                        Button("复制内容") { ws.copy(excerpt) }.buttonStyle(.link)
                    }
                }.font(.system(size: 12))
            }.padding(.leading, 32).padding(.trailing, 8).padding(.bottom, 12)
        }
    }
}

/// AppKit leaves arrows and Return to the input method while it has marked text.
private struct ReferenceSearchField: NSViewRepresentable {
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
        field.placeholderString = "搜索会话、回答、成员答复、变更或验收"
        field.setAccessibilityLabel("搜索可引用的内容")
        field.setAccessibilityIdentifier("reference.search")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.owner = self
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: ReferenceSearchField
        init(_ owner: ReferenceSearchField) { self.owner = owner }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { owner.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch command {
            case #selector(NSResponder.moveDown(_:)): owner.move(1)
            case #selector(NSResponder.moveUp(_:)): owner.move(-1)
            case #selector(NSResponder.insertNewline(_:)): owner.enter()
            case #selector(NSResponder.cancelOperation(_:)): owner.cancel()
            default: return false
            }
            return true
        }
    }
}

import AppKit
import SwiftUI

/// Present in a sheet. Changes reach the draft only after “完成”.
struct SessionReferencePicker: View {
    @ObservedObject var ws: Workspace
    @Binding var selection: [SessionReference]

    var body: some View {
        // Recompute the workspace revision on workspace changes, not on every keypress.
        ReferenceBrowserView(ws: ws, selection: $selection, revision: ws.sessionReferenceRevision)
    }
}

private struct ReferenceBrowserView: View {
    private typealias Request = SessionReferenceBrowser.Request
    let ws: Workspace
    @Binding var selection: [SessionReference]
    let revision: Int
    @Environment(\.dismiss) private var dismiss
    @State private var origin: String?
    @State private var browser: SessionReferenceBrowser
    @State private var index: SessionReferenceIndex?
    @State private var loadedRevision: Int?
    @State private var input = ""
    @State private var kind: SessionReferenceKind?
    @State private var project = ""
    @State private var focusRequest = 0
    @State private var managing = false
    @State private var closing = false
    @State private var locateRequest = 0

    init(ws: Workspace, selection: Binding<[SessionReference]>, revision: Int) {
        self.ws = ws
        _selection = selection
        self.revision = revision
        _origin = State(initialValue: ws.library.selected)
        _browser = State(initialValue: SessionReferenceBrowser(selection.wrappedValue))
    }

    private var key: Request { Request(text: input.trimmed, kind: kind, project: project, version: revision) }
    private var chosen: [SessionReference] { browser.chosen }

    var body: some View {
        let request = key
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
        .task(id: revision) {
            guard !closing, !Task.isCancelled else { return }
            guard
                let snapshot = await SessionReferenceIndex.prepare(
                    library: ws.library, turns: ws.turns, current: origin, selected: chosen),
                !closing, !Task.isCancelled, ws.sessionReferenceRevision == revision
            else { return }
            index = snapshot
            if !project.isEmpty && !snapshot.projects.contains(where: { $0.id == project }) {
                update(project: "")
            }
            loadedRevision = revision
        }
        .task(id: loadedRevision == revision ? request : nil) {
            guard loadedRevision == revision, browser.searched != request else { return }
            await search(request)
        }
        .onDisappear {
            closing = true
            browser.clearPending()
        }
    }

    private func update(project next: String) {
        guard project != next else { return }
        browser.clearPending()
        project = next
        focusRequest += 1
    }

    private var searchText: Binding<String> {
        Binding(
            get: { input },
            set: { next in
                if next.trimmed != input.trimmed {
                    browser.clearPending()
                }
                input = next
            })
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 7) {
                Button {
                    focusRequest += 1
                } label: {
                    Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(Ink.muted)
                }
                .buttonStyle(.plain).keyboardShortcut("f")
                .accessibilityLabel("搜索引用来源").help("聚焦搜索框  ⌘F")
                FileSearchField(
                    text: searchText, move: { press($0 < 0 ? .up : .down) },
                    enter: { press(.toggle) }, cancel: cancel,
                    placeholder: "搜索会话、回答、成员答复、变更或验收", label: "搜索可引用的内容",
                    focusRequest: focusRequest
                )
                .frame(maxWidth: .infinity).frame(height: 22)
                .accessibilityIdentifier("reference.search")
                if !input.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 22) {
                        searchText.wrappedValue = ""
                        focusRequest += 1
                    }
                } else {
                    Text("⌘F").font(.system(size: 11)).foregroundStyle(Ink.hint).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10).frame(height: 33)
            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
            Picker("项目", selection: Binding(get: { project }, set: { update(project: $0) })) {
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
            if kind != value {
                browser.clearPending()
                kind = value
            }
            focusRequest += 1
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
        if browser.searched != key {
            HStack(spacing: 9) {
                Waiting()
                Text(index == nil ? "正在整理会话…" : "正在查找来源…").foregroundStyle(Ink.muted)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if browser.results.isEmpty {
            if index?.candidates.isEmpty == false {
                ContentUnavailableView {
                    Label("没有匹配的来源", systemImage: "text.magnifyingglass")
                } description: {
                    Text("可更换搜索词，或在全部项目中查找。")
                } actions: {
                    Button("清除所有筛选") { reset() }.buttonStyle(SoftStyle())
                }
            } else {
                ContentUnavailableView(
                    "还没有可引用的内容", systemImage: "text.quote",
                    description: Text("对话有结果后，就可以在这里选择。"))
            }
        } else {
            VStack(spacing: 0) {
                HStack {
                    Text("\(browser.results.count) 个来源").monospacedDigit()
                    Spacer()
                    Text("↑↓ 预览   ↩ 勾选或取消   ⌘↩ 完成")
                }.font(.system(size: 11)).foregroundStyle(Ink.muted).padding(.horizontal, 14).frame(height: 30)
                rows
            }
        }
    }

    private var rows: some View {
        let selected = Set(chosen.map(\.id))
        let shown = browser.results.prefix(browser.visible)
        let loadAfter = shown.count < browser.results.count ? shown.last?.id : nil
        let focused = browser.current?.id
        let request = key
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(shown) { item in
                        let id = item.id
                        ReferenceRow(item: item, selected: selected.contains(id), focused: id == focused) {
                            guard !closing, request == key, browser.searched == request, browser.reveal(id)
                            else { return }
                            press(.toggle)
                        }
                        .id(id)
                        .onAppear { if id == loadAfter { browser.loadMore(after: id) } }
                    }
                }.padding(.horizontal, 6).padding(.bottom, 6)
            }
            .onChange(of: focused, initial: true) { _, next in
                if let next { reader.scrollTo(next) }
            }
            .onChange(of: locateRequest) { _, _ in
                // The user may have scrolled away without changing the focused row.
                if let focused { reader.scrollTo(focused) }
            }
        }
    }

    @ViewBuilder private var preview: some View {
        if browser.searched == key, let current = browser.current {
            ReferencePreview(
                ws: ws, item: current, selected: chosen.contains { $0.id == current.id },
                toggle: {
                    guard browser.searched == key, current.id == browser.current?.id else { return }
                    press(.toggle)
                },
                open: {
                    guard browser.searched == key, current.id == browser.current?.id else { return }
                    if save() { ws.showSessionReference(current.reference) }
                }
            ).id(current.id)
        } else if browser.searched == key {
            Text("选择左侧来源查看内容").font(.system(size: 12)).foregroundStyle(Ink.hint)
        } else {
            Color.clear
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if chosen.isEmpty {
                Text("可多选。发送时保存引用内容，之后不随原对话改变。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer(minLength: 0)
            } else {
                Button {
                    managing.toggle()
                } label: {
                    Label("已选 \(chosen.count)", systemImage: "checklist").monospacedDigit()
                }
                .buttonStyle(SoftStyle()).fixedSize().help("查看和移除已选引用")
                .accessibilityIdentifier("reference.manage")
                .popover(isPresented: $managing) { chosenList }
                ScrollViewReader { reader in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 6) {
                            ForEach(chosen) { item in chip(item).id(item.id) }
                        }.padding(.vertical, 2)
                    }.frame(maxWidth: .infinity)
                        .onChange(of: chosen.last?.id) { _, id in if let id { reader.scrollTo(id) } }
                }
                Button("清空") {
                    browser.clearPending()
                    browser.chosen.removeAll()
                }.buttonStyle(.plain).foregroundStyle(Ink.muted).font(.system(size: 12)).fixedSize()
            }
            Button("取消", action: cancel).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                .fixedSize().help("关闭并放弃本次更改").accessibilityIdentifier("reference.close")
            Button("完成", action: finish).buttonStyle(SolidStyle())
                .keyboardShortcut(.return, modifiers: .command).fixedSize().help("将已选引用放入草稿  ⌘↩")
                .accessibilityIdentifier("reference.done")
        }.padding(.horizontal, 16).frame(height: 56)
    }

    private var chosenList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("已选引用 · \(chosen.count)").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text("点击定位来源").font(.system(size: 11.5)).foregroundStyle(Ink.muted)
            }.padding(.horizontal, 14).frame(height: 38)
            DividerLine()
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(chosen) { item in
                        HStack(spacing: 5) {
                            sourceButton(item, compact: false)
                            removeButton(item)
                        }
                    }
                }.padding(8)
            }.frame(height: min(250, CGFloat(chosen.count) * 52 + 16))
        }.frame(width: 390).foregroundStyle(Ink.text).background(Ink.canvas)
    }

    private func chip(_ item: SessionReference) -> some View {
        HStack(spacing: 3) {
            sourceButton(item, compact: true)
            removeButton(item)
        }
        .padding(.leading, 4).padding(.trailing, 3).frame(height: 26)
        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Ink.line))
    }

    private func sourceButton(_ item: SessionReference, compact: Bool) -> some View {
        let loading = loadedRevision != revision
        let missing = !loading && index?.sourceIDs.contains(item.id) != true
        let symbol = missing ? "exclamationmark.triangle" : (item.source?.icon ?? "quote.opening")
        let hint = loading ? "正在整理会话" : (missing ? "当前列表中没有此来源" : "定位来源")
        return Button {
            guard !closing, loadedRevision == revision, let index, index.sourceIDs.contains(item.id) else { return }
            managing = false
            let alreadyFocused = browser.current?.id == item.id
            if browser.searched != key || !browser.reveal(item.id) {
                reset()
                // With all filters cleared the index is already in result order. Locate
                // before the next Return can toggle an unrelated first search result.
                browser.replace(index.candidates, for: key)
                _ = browser.reveal(item.id)
            }
            if alreadyFocused { locateRequest += 1 }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11)).foregroundStyle(missing ? Ink.amber : Ink.muted)
                Text(verbatim: item.title).font(.system(size: 12)).lineLimit(compact ? 1 : 2)
                    .truncationMode(.middle).multilineTextAlignment(.leading)
            }
            .frame(maxWidth: compact ? 175 : .infinity, minHeight: compact ? 22 : 42, alignment: .leading)
            .padding(.horizontal, 4)
        }
        .buttonStyle(HoverStyle(radius: 5)).disabled(loading || missing)
        .help(hint + " · " + item.title)
    }

    private func removeButton(_ item: SessionReference) -> some View {
        IconAction("xmark", "移除引用 \(item.title)", size: 10, length: 20) {
            browser.chosen.removeAll { $0.id == item.id }
            if chosen.isEmpty { managing = false }
        }
    }

    private func reset() {
        browser.clearPending()
        kind = nil
        project = ""
        input = ""
        focusRequest += 1
    }

    private func search(_ request: Request) async {
        guard !closing, let index, key == request, browser.searched != request, !Task.isCancelled else { return }
        // Coalesce typing across multiple pages. Clearing and switching filters stay immediate.
        if index.candidates.count > 100, !request.text.isEmpty, let previous = browser.searched,
            previous.text != request.text, previous.kind == request.kind, previous.project == request.project,
            !browser.hasPendingSelection
        {
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard !closing, key == request, !Task.isCancelled else { return }
        }
        let found = await index.search(
            request.text, kind: request.kind, projectID: request.project.isEmpty ? nil : request.project)
        guard !closing, !Task.isCancelled, loadedRevision == request.version, key == request else { return }
        // A workspace update can arrive before SwiftUI cancels this search. Recheck only
        // when a queued Return would change a selection, not for ordinary typing.
        if browser.hasPendingSelection && ws.sessionReferenceRevision != request.version { return }
        if browser.replace(found, for: request) { save() }
    }

    private func press(_ command: SessionReferenceBrowser.Key) {
        guard !closing else { return }
        browser.press(command, for: key)
    }

    private func finish() {
        guard !closing, browser.canFinish(for: key) else { return }
        save()
    }

    // Closing the sheet starts an animation. Don't wait for SwiftUI to cancel a pending search.
    private func cancel() {
        guard !closing else { return }
        closing = true
        browser.clearPending()
        dismiss()
    }

    @discardableResult
    private func save() -> Bool {
        guard !closing else { return false }
        closing = true
        browser.clearPending()
        if ws.library.selected == origin {
            selection = chosen
        } else if var draft = origin == nil ? ws.library.startDraft : ws.conversation(origin)?.draft {
            // A notification can select a different conversation while this sheet is open.
            draft.sessionRefs = chosen.isEmpty ? nil : chosen
            ws.setDraft(draft, for: origin)
            ws.tell("引用已保存到原对话草稿。")
        } else {
            ws.tell("原对话已删除，无法保存本次引用。")
        }
        dismiss()
        return true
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
    let selected: Bool
    let toggle: () -> Void
    let open: () -> Void
    @State private var text: String?
    @State private var loaded = false
    @State private var retry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.source).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                    Text(verbatim: item.location).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 6) {
                    Button(action: toggle) {
                        Label(selected ? "移除引用" : "加入引用", systemImage: selected ? "minus" : "plus")
                    }
                    .buttonStyle(SoftStyle()).fixedSize().accessibilityIdentifier("reference.toggle")
                    Button("打开原对话", action: open).buttonStyle(.link).font(.system(size: 12)).fixedSize()
                        .help("保留已选引用，打开原对话").accessibilityIdentifier("reference.open")
                }
            }.padding(14)
            DividerLine()
            if !loaded {
                Waiting().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let text, !text.isEmpty {
                ScrollView {
                    ReferenceText(text: text, kind: item.kind).padding(14)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("暂时无法预览", systemImage: "doc.questionmark")
                } description: {
                    Text(item.kind == .change ? "补丁可能已清理，或本地服务正在恢复。" : "请检查原对话是否仍保留。")
                } actions: {
                    Button("重新读取") { retry += 1 }.buttonStyle(SoftStyle())
                }
            }
        }
        .task(id: retry) {
            loaded = false
            // Only delay external reads while holding down an arrow key.
            if item.kind == .change || item.kind == .imported {
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            }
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

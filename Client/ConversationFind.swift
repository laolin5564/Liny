import SwiftUI

// Imported rows are immutable and belong to one local copy. A model-native UUID
// can occur in multiple projects, so scope links by the local session instead.
enum ImportedMessageLink {
    static func id(_ sid: String, _ index: Int) -> String { "imported/\(sid)/\(index)" }

    static func index(_ link: String, session: String, count: Int) -> Int? {
        guard link.hasPrefix("imported/"), let suffix = link.split(separator: "/").last,
            let index = Int(suffix), index >= 0, index < count, link == id(session, index)
        else { return nil }
        return index
    }
}

/// One result per round, newest first. Capture only a small window of text,
/// including when a log line spans many screens.
struct RoundMatch: Identifiable, Equatable, Sendable {
    let id: String
    let ordinal: Int?
    let origin: String
    let prefix: String
    let matched: String
    let suffix: String
    enum Content: Equatable, Sendable {
        case step(String)
        case file(String)
        case member(String)
        case memberReply(String)
    }
    var content: Content?
    var importedIndex: Int?

    enum Scope: String, CaseIterable, Sendable {
        case all = "全部"
        case prompts = "提问"
        case answers = "回答"
        case steering = "引导"
        case members = "成员"
        case files = "文件"
    }

    static func find(
        _ text: String, turns: [Turn], pending: [Submission], scope: Scope = .all,
        cancelled: () -> Bool = { false }
    ) -> [Self] {
        find(text, turns: turns, pending: pending, scope: scope, cancelled: cancelled, preview: { _ in })
    }

    static func find(
        _ text: String, turns: [Turn], pending: [Submission], scope: Scope,
        cancelled: () -> Bool,
        imported: () -> (session: String, messages: [ImportedMessage])? = { nil },
        preview: ([Self]) -> Void
    ) -> [Self] {
        guard !cancelled() else { return [] }
        let term = text.trimmed
        let probe = SearchProbe(term, mode: .round)
        var rows: [Self] = []
        func append(_ match: Self) {
            rows.append(match)
            // First Return can jump immediately. The second preview fills the visible
            // list while older turns are still being scanned. Never truncate the final list.
            if rows.count == 1 || rows.count == 12 { preview(rows) }
        }

        func row(_ source: String, _ label: String, _ id: String, _ ordinal: Int?) -> Self? {
            if term.isEmpty {
                return Self(id: id, ordinal: ordinal, origin: label, prefix: String(source.prefix(150)), matched: "", suffix: "")
            }
            guard probe.mayMatch(source), !cancelled(),
                let range = source.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]),
                !cancelled()
            else { return nil }
            let before = source[..<range.lowerBound].suffix(32)
            let hit = source[range].prefix(100)
            // A long pasted query can itself be clipped. Don't splice unrelated
            // trailing text directly onto the first part of that match.
            let after = source[hit.endIndex...].prefix(hit.endIndex == range.upperBound ? 78 : 0)
            return Self(id: id, ordinal: ordinal, origin: label,
                        prefix: (before.startIndex == source.startIndex ? "" : "…") + before,
                matched: String(hit),
                        suffix: after + (after.endIndex == source.endIndex ? "" : "…"))
        }
        for request in pending.reversed() {
            if cancelled() { return [] }
            guard scope == .all || scope == (request.steerTo == nil ? .prompts : .steering) else { continue }
            let label = request.rejection == nil ? "待发送" : "发送失败"
            if let found = row(request.prompt, label, request.id, nil) { append(found) }
        }
        for i in turns.indices.reversed() {
            if cancelled() { return [] }
            let turn = turns[i]
            var result = scope == .all || scope == .prompts ? row(turn.prompt, "提问", turn.id, i + 1) : nil
            var hasMember = scope == .members
            if result == nil, scope == .all || scope == .answers || scope == .steering {
                for step in turn.blocks {
                    if cancelled() { return [] }
                    let kind: Scope
                    switch step.kind {
                    case "text": kind = .answers
                    case "steer": kind = .steering
                    case "subagent":
                        hasMember = scope == .all
                        continue
                    default: continue
                    }
                    guard scope == .all || scope == kind, !step.body.isEmpty,
                        var found = row(step.body, kind.rawValue, turn.id, i + 1)
                    else { continue }
                    found.content = .step(step.id)
                    result = found
                    break
                }
            }
            if result == nil, scope == .all || scope == .files {
                for file in turn.files {
                    if cancelled() { return [] }
                    if var found = row(file.path, "文件", turn.id, i + 1) {
                        found.content = .file(file.path)
                        result = found
                        break
                    }
                }
            }
            // Visible text and file matches win over collapsed member cards. Delay
            // touching the potentially large member output until both have missed.
            if result == nil, hasMember {
                for step in turn.blocks {
                    if cancelled() { return [] }
                    guard step.kind == "subagent" else { continue }
                    let reply: String?
                    if step.state == "ok" {
                        // The query is already trimmed. Search the original storage
                        // instead of trimming a potentially huge reply for every key.
                        if term.isEmpty {
                            let start = step.detail.drop(while: { $0.isWhitespace })
                            reply = start.isEmpty ? nil : String(start.prefix(150))
                        } else {
                            reply = step.detail
                        }
                    } else {
                        reply = step.referenceAnswer
                    }
                    if let reply, var found = row(reply, "成员回复", turn.id, i + 1) {
                        found.content = .memberReply(step.id)
                        result = found
                        break
                    }
                    if !step.body.isEmpty, var found = row(step.body, "成员分工", turn.id, i + 1) {
                        found.content = .member(step.id)
                        result = found
                        break
                    }
                }
            }
            if let match = result { append(match) }
        }
        // Live and pending hits remain available before any snapshot I/O.
        if !cancelled(), scope == .all || scope == .prompts || scope == .answers, let source = imported() {
            for index in source.messages.indices.reversed() {
                if cancelled() { return [] }
                let message = source.messages[index]
                let prompt = message.role == .user
                guard scope == .all || scope == (prompt ? .prompts : .answers),
                    var match = row(message.text, prompt ? "历史提问" : "历史回答",
                                    ImportedMessageLink.id(source.session, index), nil)
                else { continue }
                match.importedIndex = index
                append(match)
            }
        }
        return cancelled() ? [] : rows
    }

    var copyLabel: String {
        if case .file = content { return "复制路径" }
        return "复制消息"
    }

    private func source(in turns: [Turn]) -> Turn? {
        // Reordering and acknowledgement can change the ordinal while the sheet is open.
        if let ordinal, ordinal > 0, ordinal <= turns.count, turns[ordinal - 1].id == id {
            return turns[ordinal - 1]
        }
        return turns.first { $0.id == id }
    }

    // Resolve the complete source on demand. A preview can be truncated at both ends.
    func textToCopy(turns: [Turn], pending: [Submission], imported: [ImportedMessage] = []) -> String? {
        if let index = importedIndex { return imported.indices.contains(index) ? imported[index].text : nil }
        if let turn = source(in: turns) {
            switch content {
            case .step(let key), .member(let key): return turn.blocks.first { $0.id == key }?.body
            case .memberReply(let key): return turn.blocks.first { $0.id == key }?.referenceAnswer
            case .file(let path): return turn.files.first { $0.path == path }?.path
            case nil: return turn.prompt
            }
        }
        // Even a numbered, queued round may have been promoted to an inline
        // instruction while the sheet was open. It keeps its original ID.
        guard content == nil else { return nil }
        if let queued = pending.first(where: { $0.id == id }) { return queued.prompt }
        for turn in turns.reversed() {
            if let sent = turn.blocks.first(where: { $0.kind == "steer" && $0.id == id }) { return sent.body }
        }
        return nil
    }

    @MainActor func reveal(in ws: Workspace, term: String? = nil) -> Bool {
        guard let sid = ws.library.selected else { return false }
        if let index = importedIndex {
            guard let origin = ws.current?.imported,
                ImportedMessageLink.index(id, session: sid, count: origin.count) == index
            else { return false }
            ws.revealTurnID = id
            if !matched.isEmpty { ws.revealText = term ?? matched }
            return true
        }
        let turn = ws.indexedTurn(id, in: sid)
        // A pending message may have become a turn or a steering step during the search.
        guard turn != nil || ws.outbox.contains(where: { $0.id == id })
                || ws.steeringParent(id, in: sid) != nil
        else { return false }
        ws.revealTurnID = id
        if content == nil, !matched.isEmpty { ws.revealText = term ?? matched }
        if let turn, let content {
            switch content {
            case .member, .memberReply: break
            case .step(let step):
                ws.revealContent = (id, step)
                if !matched.isEmpty { ws.revealText = term ?? matched }
            case .file(let path):
                if turn.files.contains(where: { $0.path == path }) { ws.revealContent = (id, nil) }
            }
        }
        return true
    }
}

/// The field can send arrows and Return before a background search has finished.
struct RoundSearchSelection {
    struct Request: Hashable, Sendable {
        let session: String?
        let term: String
        let scope: RoundMatch.Scope
        let generation: Int
    }

    private(set) var rows: [RoundMatch] = []
    private(set) var selected = 0
    private(set) var loaded: Request?
    private(set) var complete = false
    private var waiting: Request?
    private var offset = 0
    private var jump = false

    var current: RoundMatch? { rows.indices.contains(selected) ? rows[selected] : nil }

    mutating func cancel() {
        waiting = nil
        offset = 0
        jump = false
    }

    mutating func move(_ step: Int, for request: Request) {
        if loaded == request, waiting == nil, complete || rows.indices.contains(selected + step) {
            guard !rows.isEmpty else { return }
            selected = (selected + step + rows.count) % rows.count
        } else {
            if waiting != request { cancel() }
            guard !jump else { return }
            waiting = request
            offset += step
            if loaded == request, rows.indices.contains(selected + offset) {
                selected += offset
                cancel()
            }
        }
    }

    mutating func submit(_ request: Request) -> RoundMatch? {
        if loaded == request, waiting == nil { return current }
        if waiting != request { cancel() }
        waiting = request
        jump = true
        return nil
    }

    mutating func replace(_ results: [RoundMatch], for request: Request, complete: Bool = true) -> RoundMatch? {
        // A manual refresh can prepend newer rounds or remove the selected round.
        var previous: RoundMatch?
        if let loaded, loaded.session == request.session, loaded.term == request.term,
            loaded.scope == request.scope
        {
            previous = current
        }
        let retained = previous.flatMap { old -> Int? in
            if results.indices.contains(selected), results[selected].id == old.id { return selected }
            if let index = results.firstIndex(where: { $0.id == old.id }) { return index }
            guard old.content == nil else { return nil }
            return results.firstIndex {
                $0.origin == RoundMatch.Scope.steering.rawValue && $0.content == .step(old.id)
            }
        }
        // A prefix cannot prove a retained selection disappeared or tell us where
        // to wrap on ↑. Preserve the navigation intent until the answer is known.
        if !complete, previous != nil, retained == nil { return nil }
        rows = results
        selected = retained ?? 0
        loaded = request
        self.complete = complete
        if !complete, waiting == request, !rows.indices.contains(selected + offset) { return nil }
        defer { cancel() }
        guard waiting == request, !rows.isEmpty else { return nil }
        selected = (selected + offset % rows.count + rows.count) % rows.count
        guard jump, previous == nil || retained != nil else { return nil }
        return current
    }
}

extension View {
    // A native sheet animates out before the matched text can receive a
    // selection. Keep the finder in the same window as the transcript.
    @MainActor func conversationFindPanel(_ ws: Workspace) -> some View {
        overlay(alignment: .top) {
            if ws.findOpen {
                ZStack(alignment: .top) {
                    Color.black.opacity(0.06).contentShape(Rectangle())
                        .onTapGesture { ws.findOpen = false }.accessibilityHidden(true)
                    ConversationFind().environmentObject(ws)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line) }
                        .shadow(color: .black.opacity(0.19), radius: 20, y: 8)
                        .padding(.horizontal, 12).padding(.top, 42).padding(.bottom, 10)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("查找当前对话")
            }
        }
    }
}

struct ConversationFind: View {
    @EnvironmentObject private var ws: Workspace
    @State private var priorFocus: NSView?
    @State private var input = ""
    @State private var scope = RoundMatch.Scope.all
    @State private var selection = RoundSearchSelection()
    @State private var generation = 0
    @State private var focusRequest = 0
    @State private var copied: String?
    @State private var closing = false
    @State private var snapshot: Snapshot?
    @State private var importedMessages: [ImportedMessage] = []
    @State private var importUnavailable = false

    private struct Snapshot {
        let revision: UInt64?
        let outbox: [Submission]
    }

    private var revision: UInt64? {
        ws.library.selected.flatMap { ws.historyRevision($0) }
    }

    private struct Batch: Sendable {
        let rows: [RoundMatch]
        let complete: Bool
        let imported: [ImportedMessage]
        var importUnavailable = false
    }

    private typealias Request = RoundSearchSelection.Request
    private var request: Request {
        Request(session: ws.library.selected, term: input.trimmed, scope: scope, generation: generation)
    }

    private var searchText: Binding<String> {
        Binding(
            get: { input },
            set: { value in
                if input.trimmed != value.trimmed {
                    changeQuery()
                }
                input = value
            })
    }

    private func selectScope(_ value: RoundMatch.Scope) {
        guard value != scope else { return }
        scope = value
        changeQuery()
        focusRequest &+= 1
    }

    private func changeQuery() {
        // A → B → A before B finishes is a new search. Only an explicit
        // refresh should wait for the previously selected round to reappear.
        selection = RoundSearchSelection()
        copied = nil
        generation &+= 1
    }

    private func refresh() {
        selection.cancel()
        copied = nil
        generation &+= 1
    }

    var body: some View {
        let query = request
        VStack(spacing: 0) {
            toolbar
            DividerLine()
            if selection.loaded == query && importUnavailable {
                Label("导入副本暂时无法读取，仅搜索了在 Liny 中续聊的内容。", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18).padding(.top, 8)
                    .accessibilityIdentifier("find.importUnavailable")
            }
            if selection.loaded != query {
                ProgressView().controlSize(.small).frame(maxHeight: .infinity)
            } else if selection.rows.isEmpty {
                noMatches
            } else {
                Results(
                    rows: selection.rows, selectedID: selection.current?.id,
                    open: { open($0, for: query) }, copy: { copy($0, for: query) }
                ).equatable().id(query)
            }
            DividerLine()
            footer(for: query)
        }
        .frame(maxWidth: 610, maxHeight: 466)
        .background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .task(id: query) { await search(query) }
        .onDisappear {
            closing = true
            if ws.revealTurnID == nil, let priorFocus, let window = priorFocus.window {
                if window.makeFirstResponder(priorFocus) {
                    MessageMarkdown.resumeSelection(in: priorFocus)
                }
            }
            priorFocus = nil
        }
    }

    private func search(_ query: Request) async {
        // SwiftUI coalesces edits in one update. Start the newest query
        // immediately, including when Return arrived with the edit.
        guard !closing, !Task.isCancelled, query == request else { return }
        let captured = Snapshot(revision: revision, outbox: ws.outbox)
        let (stream, continuation) = AsyncStream<Batch>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let worker = Task.detached(priority: .userInitiated) {
            [history = ws.history, queue = captured.outbox, origin = ws.current?.imported] in
            defer { continuation.finish() }
            var imported: [ImportedMessage] = []
            var unreadable = false
            let found = RoundMatch.find(
                query.term, turns: history, pending: queue, scope: query.scope, cancelled: { Task.isCancelled },
                imported: {
                    guard let sid = query.session, let origin, !Task.isCancelled else { return nil }
                    guard let rows = try? ImportedTranscript.read(root: Identity.root, sid: sid, origin: origin)
                    else {
                        unreadable = true
                        return nil
                    }
                    imported = rows
                    return (sid, rows)
                },
                preview: { continuation.yield(Batch(rows: $0, complete: false, imported: imported)) })
            if !Task.isCancelled {
                continuation.yield(Batch(rows: found, complete: true, imported: imported, importUnavailable: unreadable))
            }
        }
        await withTaskCancellationHandler {
            defer { worker.cancel() }
            for await batch in stream {
                guard !closing, !Task.isCancelled, query == request else { return }
                snapshot = captured
                importedMessages = batch.imported
                importUnavailable = batch.importUnavailable
                if let target = selection.replace(batch.rows, for: query, complete: batch.complete) {
                    open(target, for: query)
                    return
                }
            }
        } onCancel: {
            // Don't wait for the main actor to consume another preview.
            worker.cancel()
        }
    }

    private var toolbar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 7) {
                    IconAction("magnifyingglass", "聚焦搜索框 ⌘F", length: 24) {
                        focusRequest &+= 1
                    }.keyboardShortcut("f")
                    FileSearchField(
                        text: searchText, move: move, enter: submit, cancel: close,
                        placeholder: "查找当前对话中的消息或文件名", label: "查找当前对话",
                        focusRequest: focusRequest,
                        beforeFocus: { view in
                            if let editor = view as? NSTextView, editor.isFieldEditor { return }
                            priorFocus = view
                        }
                    ).frame(maxWidth: .infinity).frame(height: 24)
                    if !input.isEmpty {
                        IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 22, action: clear)
                    } else {
                        Text("⌘F").font(.system(size: 11)).foregroundStyle(Ink.hint).accessibilityHidden(true)
                    }
                }.padding(.horizontal, 8).frame(height: 34)
                    .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
                if selection.loaded == request, let snapshot,
                    snapshot.revision != revision || snapshot.outbox != ws.outbox
                {
                    Button("有更新，刷新", action: refresh).buttonStyle(SoftStyle())
                        .keyboardShortcut("r").help("对话内容已更新，刷新后保留选中轮次  ⌘R")
                } else {
                    IconAction("arrow.clockwise", "刷新当前对话 ⌘R", size: 13, action: refresh).keyboardShortcut("r")
                }
                Button("关闭", action: close).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }
            Picker("搜索范围", selection: Binding(get: { scope }, set: selectScope)) {
                ForEach(RoundMatch.Scope.allCases, id: \.self) { kind in
                    Text(kind.rawValue).tag(kind)
                }
            }.labelsHidden().pickerStyle(.segmented)
        }.padding(.horizontal, 18).padding(.vertical, 12)
    }

    private var noMatches: some View {
        let filtered = scope != .all
        let empty = input.trimmed.isEmpty && !filtered
        return ContentUnavailableView {
            Label(empty && !importUnavailable ? "还没有对话记录" : "没有匹配的结果", systemImage: "text.magnifyingglass")
        } description: {
            if importUnavailable {
                Text("恢复本机导入副本后，按 ⌘R 重新查找。")
            } else if filtered {
                Text("当前只查找「\(scope.rawValue)」，可以扩大搜索范围。")
            } else if empty {
                Text("发送第一条消息后，可以从这里跳转到任意一轮。")
            } else {
                Text("试试更短的关键词，或按 ⌘K 搜索其他对话。")
            }
        } actions: {
            if filtered { Button("搜索全部") { selectScope(.all) } }
            if !input.isEmpty { Button("清空搜索", action: clear) }
        }
    }

    // A stream tick may change the refresh indicator without changing the
    // snapshot. Keep the list mounted and only revisit it for new rows or
    // keyboard navigation. The outer query ID also replaces both actions.
    private struct Results: View, Equatable {
        let rows: [RoundMatch]
        let selectedID: String?
        let open: (RoundMatch) -> Void
        let copy: (RoundMatch) -> Void

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.selectedID == rhs.selectedID && lhs.rows == rhs.rows
        }

        var body: some View {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(rows) { row in
                            let chosen = row.id == selectedID
                            Button {
                                open(row)
                            } label: {
                                ResultLabel(row: row, selected: chosen).equatable()
                            }.buttonStyle(HoverStyle(chosen: chosen))
                                .accessibilityAddTraits(chosen ? .isSelected : [])
                                .contextMenu {
                                    Button(row.copyLabel) { copy(row) }
                                }.id(row.id)
                        }
                    }.padding(9)
                }
                .onChange(of: selectedID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func footer(for query: Request) -> some View {
        HStack(spacing: 10) {
            if selection.loaded != query {
                Text("正在查找…")
            } else if !selection.complete {
                Text("第 \(selection.selected + 1) 项 · 查找中").monospacedDigit()
            } else if selection.rows.isEmpty {
                Text(ws.current?.imported == nil ? "0 轮" : "0 项")
            } else {
                let unit = ws.current?.imported == nil ? "轮" : "项"
                Text("\(selection.selected + 1) / \(selection.rows.count) \(unit)").monospacedDigit()
            }
            Text(ws.current?.title ?? "").lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if selection.loaded == query, let row = selection.current {
                Button {
                    copy(row, for: query)
                } label: {
                    Label(
                        copied == row.id ? "已复制" : row.copyLabel,
                        systemImage: copied == row.id ? "checkmark" : "doc.on.doc"
                    ).padding(.horizontal, 7).frame(height: 27)
                }.buttonStyle(HoverStyle()).fixedSize().keyboardShortcut("c", modifiers: [.shift, .command])
                    .help("\(row.copyLabel) ⇧⌘C")
            }
            ViewThatFits(in: .horizontal) {
                Text("↑ ↓ 选择    ↩ 跳转    Esc 关闭").fixedSize()
                Text("↩ 跳转").fixedSize()
                EmptyView()
            }
        }.font(.system(size: 12)).foregroundStyle(Ink.muted)
            .padding(.horizontal, 18).frame(height: 41).background(Ink.side)
    }

    private struct ResultLabel: View, Equatable {
        let row: RoundMatch
        let selected: Bool

        var body: some View {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        if let number = row.ordinal { Text("第 \(number) 轮").monospacedDigit() }
                        Text(row.origin).foregroundStyle(Ink.accent)
                    }.font(.system(size: 11.5, weight: .medium)).foregroundStyle(Ink.muted)
                    Text(preview).font(.system(size: 13.5)).lineLimit(2).multilineTextAlignment(.leading)
                }
                Spacer()
                Image(systemName: "return").foregroundStyle(Ink.muted).opacity(selected ? 1 : 0).accessibilityHidden(
                    true)
            }.padding(.horizontal, 12).padding(.vertical, 9).contentShape(Rectangle())
        }

        private var preview: AttributedString {
            // Keep the match on screen even when the preceding fragment contains many line breaks.
            func part(_ text: String) -> AttributedString {
                AttributedString(String(text.map { $0.isNewline || $0 == "\t" ? " " : $0 }))
            }
            var match = part(row.matched)
            match.foregroundColor = Ink.text
            match.backgroundColor = Ink.amber.opacity(0.18)
            match.inlinePresentationIntent = .stronglyEmphasized
            return part(row.prefix) + match + part(row.suffix)
        }
    }

    private func clear() {
        searchText.wrappedValue = ""
        focusRequest &+= 1
    }

    private func move(_ step: Int) {
        copied = nil
        selection.move(step, for: request)
    }

    private func submit() {
        let query = request
        if let target = selection.submit(query) { open(target, for: query) }
    }

    private func open(_ row: RoundMatch, for query: Request) {
        guard !closing, selection.loaded == query, query == request else { return }
        guard row.reveal(in: ws, term: query.term) else {
            refresh()
            return
        }
        if row.importedIndex != nil { ws.revealImported = importedMessages }
        close()
    }

    private func copy(_ row: RoundMatch, for query: Request) {
        guard !closing, selection.loaded == query, query == request else { return }
        guard let text = row.textToCopy(turns: ws.history, pending: ws.outbox, imported: importedMessages) else {
            refresh()
            return
        }
        ws.copy(text)
        copied = row.id
        focusRequest &+= 1
    }

    private func close() {
        closing = true
        selection.cancel()
        ws.findOpen = false
    }
}

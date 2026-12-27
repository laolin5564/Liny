import SwiftUI

extension InboxLane {
    fileprivate var title: String {
        switch self {
        case .attention: return "待处理"
        case .running: return "进行中"
        case .unread: return "未读"
        case .history: return "历史"
        }
    }

    fileprivate var color: Color {
        switch self {
        case .attention: return Ink.amber
        case .running: return Ink.accent
        case .unread: return Ink.green
        case .history: return Ink.muted
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .attention: return "exclamationmark.circle"
        case .running: return "circle.lefthalf.filled"
        case .unread: return "envelope.badge"
        case .history: return "clock"
        }
    }
}

private enum InboxFilter: Hashable {
    case all, questions, overlaps
    case lane(InboxLane)

    func includes(_ lane: InboxLane) -> Bool { self == .all || self == .lane(lane) }

    var emptyTitle: String {
        switch self {
        case .all: return "暂无任务"
        case .overlaps: return "没有重叠的待合并改动"
        case .questions: return "暂时没有待回答的问题"
        case .lane(let lane): return "暂无" + lane.title + "任务"
        }
    }
}

struct TaskBrowser: View {
    @EnvironmentObject private var ws: Workspace
    @State private var snapshots = InboxSnapshots()

    var body: some View {
        InboxContent(
            ws: ws, index: snapshots.current(library: ws.library, turns: ws.turns),
            questions: ws.inboxQuestions, pending: ws.library.pending)
    }
}

/// Keep counts, visible sections, and Return in the search field in the same order.
private struct InboxListing {
    let results: InboxResults
    let questions: [InboxQuestion]
    let queue: [InboxLane: [Submission]]
    let files: [InboxOverlap]
    let filter: InboxFilter

    init(index: InboxIndex, questions: [InboxQuestion], pending: [Submission], filter: InboxFilter, search: String) {
        self.filter = filter
        results = index.results(for: search)
        files = index.sharedFiles(matching: search)
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        self.questions =
            words.isEmpty ? questions : questions.filter { $0.matchesQuestion(search, original: index[$0.jid]) }
        let matches = pending.filter { entry in
            words.allSatisfy { word in
                [
                    entry.prompt, entry.assignment ?? "", entry.jid, entry.project, entry.model,
                    entry.rejection ?? "待发送",
                ]
                .contains { $0.localizedCaseInsensitiveContains(word) }
            }
        }
        queue = Dictionary(grouping: matches) { $0.rejection == nil ? InboxLane.running : .attention }
    }

    var visibleQuestions: [InboxQuestion] { filter == .all || filter == .questions ? questions : [] }

    func count(_ lane: InboxLane) -> Int {
        (results.lanes[lane]?.count ?? 0) + (queue[lane]?.count ?? 0)
    }

    var sections: [InboxLane] { InboxLane.allCases.filter { filter.includes($0) && count($0) > 0 } }

    var empty: Bool {
        filter == .overlaps ? files.isEmpty : visibleQuestions.isEmpty && sections.isEmpty
    }

    var summary: String {
        switch filter {
        case .all:
            let total = results.items.count + queue.values.reduce(0) { $0 + $1.count }
            if total == 0 && !questions.isEmpty { return "\(questions.count) 个问题" }
            if !questions.isEmpty { return "\(total) 项任务 · \(questions.count) 个问题" }
            return "\(total) 项任务"
        case .questions: return "\(questions.count) 个问题"
        case .overlaps: return "\(files.count) 个文件"
        case .lane(let lane): return "\(count(lane)) 项任务"
        }
    }
}

private struct InboxContent: View {
    let ws: Workspace
    let index: InboxIndex
    let questions: [InboxQuestion]
    let pending: [Submission]
    @Environment(\.dismiss) private var dismiss
    @State private var filter = InboxFilter.all
    @State private var replies: [String: QuestionReplyDraft] = [:]
    @State private var search = ""
    @State private var selected: [String] = []
    @State private var comparing = false
    @State private var shared: InboxOverlap.ID?
    @State private var sourceTask: String?
    @State private var returnTo: InboxOverlap.ID?
    @State private var returnTask: String?
    @State private var missingSession: String?
    @FocusState private var searching: Bool

    private var listing: InboxListing {
        InboxListing(index: index, questions: questions, pending: pending, filter: filter, search: search)
    }

    private var picks: [InboxItem] {
        if let shared {
            var owners = index.sharing(shared.path, in: shared.project)
            // With three or more owners the newest pair may omit the task
            // whose overlap link the user just followed.
            if let sourceTask, let position = owners.firstIndex(where: { $0.id == sourceTask }), position != 0 {
                let origin = owners.remove(at: position)
                owners.insert(origin, at: 0)
            }
            return owners
        }
        return selected.compactMap { index[$0] }
    }

    private func visiblePicks(_ picked: [InboxItem], in list: InboxListing) -> [InboxItem] {
        let candidates = picked.filter { list.filter.includes($0.lane) }
        guard !candidates.isEmpty, !search.trimmed.isEmpty else { return candidates }
        let ids = Set(candidates.map(\.id))
        let matches = Set(list.results.items.lazy.map(\.id).filter(ids.contains))
        return candidates.filter { matches.contains($0.id) }
    }

    var body: some View {
        let list = listing
        let picked = picks
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if comparing {
                    Button(action: back) {
                        Label("返回列表", systemImage: "chevron.left")
                    }.buttonStyle(.plain).foregroundStyle(Ink.accent).keyboardShortcut("[")
                    DividerLine(vertical: true).frame(height: 16)
                }
                Text(comparing ? "对照结果" : "任务收件箱").font(.system(size: 19, weight: .semibold))
                Text(comparing ? "\(picked.count) 项任务" : list.summary)
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).monospacedDigit()
                Spacer()
                if !comparing { searchField } else if !picked.isEmpty { handoff(picked) }
                Button("完成") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 20).frame(height: 60)
            if let missingSession, ws.conversation(missingSession) == nil {
                HStack {
                    Label("找不到原对话，可将任务交给新对话。", systemImage: "exclamationmark.circle")
                    Spacer()
                    IconAction("xmark", "关闭提示", size: 10, length: 20) { self.missingSession = nil }
                }.font(.system(size: 12)).foregroundStyle(Ink.amber)
                    .padding(.horizontal, 20).padding(.bottom, 8)
            }
            if comparing {
                DividerLine()
                if let shared {
                    let files = sourceTask.map { index.sharedFiles(forTask: $0) } ?? list.files
                    fileNavigation(shared, files: files)
                }
                if picked.isEmpty {
                    ContentUnavailableView(
                        shared == nil ? "所选任务已移除" : "该文件已无重叠的待合并改动",
                        systemImage: "checkmark.circle"
                    ).frame(maxHeight: .infinity)
                } else {
                    InboxComparison(items: picked, path: shared?.path, open: open).id(shared)
                }
            } else {
                filters(list)
                DividerLine()
                if list.empty {
                    emptyState
                } else {
                    rows(list)
                }
                DividerLine()
                selectionBar(picked, list: list)
            }
        }
        .frame(width: 820, height: 584).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onChange(of: questions.map(\.questionCardKey)) { _, keys in
            let live = Set(keys)
            replies = replies.filter { live.contains($0.key) }
        }
        .onChange(of: ObjectIdentifier(index)) { _, _ in
            if selected.contains(where: { index[$0] == nil }) {
                selected.removeAll { index[$0] == nil }
            }
        }
        .onChange(of: ScrollKey(filter: filter, search: search)) { _, _ in
            returnTo = nil
            returnTask = nil
            missingSession = nil
        }
        .onChange(of: comparing) { _, _ in missingSession = nil }
    }

    private func rows(_ list: InboxListing) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if filter == .overlaps {
                        ForEach(list.files) { file in
                            OverlapRow(file: file) { compare(file.id) }.id(file.id)
                        }
                    } else {
                        if !list.visibleQuestions.isEmpty {
                            sectionHeader("等我回答", list.visibleQuestions.count, "questionmark.bubble", Ink.accent)
                            ForEach(list.visibleQuestions, id: \.questionCardKey) { question in
                                questionCard(question)
                            }
                        }
                        ForEach(list.sections, id: \.self) { section in
                            sectionHeader(section.title, list.count(section), section.symbol, section.color)
                            ForEach(list.queue[section] ?? []) { request in pendingRow(request) }
                            ForEach(list.results.lanes[section] ?? []) { item in
                                InboxRow(
                                    item: item, selected: selected.contains(item.id), search: search,
                                    toggle: { toggle(item.id) }, open: { open(item, $0) },
                                    handoff: { ws.handoff([item]) },
                                    compare: { path in
                                        sourceTask = item.id
                                        compare(.init(project: item.turn.project, path: path))
                                    }
                                )
                                .id(item.id)
                            }
                        }
                    }
                }.padding(.horizontal, 12).padding(.bottom, 12)
            }
            .onAppear {
                if filter == .overlaps, let returnTo, list.files.contains(where: { $0.id == returnTo }) {
                    reader.scrollTo(returnTo, anchor: .center)
                } else if let returnTask {
                    reader.scrollTo(returnTask, anchor: .center)
                }
                returnTo = nil
                returnTask = nil
            }
            .id(ScrollKey(filter: filter, search: search))
        }
    }

    private struct ScrollKey: Hashable {
        let filter: InboxFilter
        let search: String
    }

    private func sectionHeader(_ title: String, _ count: Int, _ symbol: String, _ color: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(color).frame(width: 16)
            Text(title).fontWeight(.semibold)
            Text("\(count)").monospacedDigit().foregroundStyle(Ink.muted)
            DividerLine().padding(.leading, 4)
        }.font(.system(size: 13)).padding(.horizontal, 8).padding(.top, 16).padding(.bottom, 6)
    }

    private func questionCard(_ item: InboxQuestion) -> some View {
        let key = item.questionCardKey
        return QuestionCard(
            item: item,
            replyDraft: Binding(
                get: { replies[key] ?? QuestionReplyDraft() },
                set: { replies[key] = $0.isEmpty ? nil : $0 }
            ),
            openConversation: { reveal(item.sid, item.jid) }
        ).padding(.horizontal, 8).padding(.bottom, 7)
    }

    private func reveal(_ sid: String, _ jid: String, path: String? = nil) {
        guard ws.conversation(sid) != nil else {
            missingSession = sid
            return
        }
        ws.select(sid)
        ws.revealTurnID = jid
        guard let path else { return }
        guard let current = ws.history.first(where: { $0.id == jid }),
            current.files.contains(where: { $0.path == path })
        else {
            ws.tell("该文件已不在本轮改动中。")
            return
        }
        ws.inspect(current, path: path)
    }

    private func open(_ item: InboxItem, _ path: String?) {
        reveal(item.turn.sid, item.id, path: path)
    }

    private func openFirst() {
        guard !search.trimmed.isEmpty else { return }
        // Re-read the query: a fast Return can precede the next SwiftUI render.
        let list = listing
        if filter == .overlaps {
            if let file = list.files.first { compare(file.id) }
        } else if let question = list.visibleQuestions.first {
            let path = filter == .all ? index[question.jid]?.matchedPath(search) : nil
            reveal(question.sid, question.jid, path: path)
        } else if let lane = list.sections.first {
            if let entry = list.queue[lane]?.first {
                reveal(entry.sid, entry.jid)
            } else if let item = list.results.lanes[lane]?.first {
                open(item, item.matchedPath(search))
            }
        }
    }

    private func compare(_ key: InboxOverlap.ID) {
        shared = key
        comparing = true
    }

    private func back() {
        returnTo = shared
        if shared != nil { returnTask = sourceTask }
        sourceTask = nil
        shared = nil
        comparing = false
    }

    private func fileNavigation(_ key: InboxOverlap.ID, files: [InboxOverlap]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "square.on.square").foregroundStyle(Ink.accent)
            Text(verbatim: key.path).lineLimit(1).truncationMode(.middle)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .help(key.path).textSelection(.enabled)
            IconAction("doc.on.doc", "复制文件路径", size: 12, length: 24) { ws.copy(key.path) }
            Spacer(minLength: 6)
            if let n = files.firstIndex(where: { $0.id == key }), files.count > 1 {
                Text("\(n + 1) / \(files.count)").font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.muted)
                IconAction("chevron.up", "上一个重叠文件", size: 12) {
                    compare(files[(n + files.count - 1) % files.count].id)
                }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
                IconAction("chevron.down", "下一个重叠文件", size: 12) {
                    compare(files[(n + 1) % files.count].id)
                }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
            }
        }.padding(.horizontal, 20).frame(height: 42).background(Ink.flat)
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.removeAll { $0 == id } } else { selected.append(id) }
    }

    private func handoff(_ items: [InboxItem]) -> some View {
        Button("交给新对话") { ws.handoff(items) }
            .buttonStyle(SoftStyle())
            .help("用第一项所在的项目创建对话，带上需求、回复和改动清单，可以另选智能体")
    }

    private func selectionBar(_ picked: [InboxItem], list: InboxListing) -> some View {
        HStack(spacing: 12) {
            if picked.isEmpty {
                Text(list.empty ? "" : footer)
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer()
            } else {
                let visible = visiblePicks(picked, in: list)
                Menu {
                    ForEach(picked) { item in
                        Button("移除 · \(item.projectName) · \(item.turn.prompt.shortened)") { toggle(item.id) }
                    }
                } label: {
                    Text("已选 \(picked.count) 项").monospacedDigit().fontWeight(.medium)
                }.menuStyle(.borderlessButton).fixedSize().help("从选择中移除指定任务")
                if visible.count < picked.count {
                    Text("其中 \(picked.count - visible.count) 项不在当前列表")
                        .font(.system(size: 12)).foregroundStyle(Ink.muted).monospacedDigit()
                }
                Button("清除选择") { selected.removeAll() }.buttonStyle(.plain).foregroundStyle(Ink.muted)
                Spacer()
                handoff(picked)
                Button("对照结果") {
                    returnTask = visible.last?.id
                    comparing = true
                }.buttonStyle(SolidStyle())
                    .disabled(picked.count < 2).opacity(picked.count < 2 ? 0.5 : 1)
            }
        }.padding(.horizontal, 20).frame(height: 50)
    }

    private var footer: String {
        if !search.trimmed.isEmpty {
            if filter == .overlaps { return "按回车对照首个文件。对照时会列出该文件的所有相关任务。" }
            if filter == .questions { return "按回车打开首个问题所在的对话。" }
            return "按回车打开首项。匹配到文件时直接查看差异。"
        }
        switch filter {
        case .questions: return "回复会发回原对话。标记已处理不会发送消息。"
        case .overlaps: return "每个文件只列一次。点开文件，并排查看各对话的改动。"
        default: return "勾选多项任务，可并排查看回复和文件改动。"
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(
                search.trimmed.isEmpty ? filter.emptyTitle : "没有匹配的结果",
                systemImage: search.trimmed.isEmpty ? "tray" : "magnifyingglass")
        } description: {
            Text(emptyDescription)
        } actions: {
            if !search.trimmed.isEmpty {
                Button("清空搜索") {
                    search = ""
                    searching = true
                }.buttonStyle(SoftStyle())
            }
            if filter != .all {
                Button("查看全部任务") {
                    filter = .all
                    search = ""
                }.buttonStyle(SoftStyle())
            }
        }.frame(maxHeight: .infinity)
    }

    private var emptyDescription: String {
        if !search.trimmed.isEmpty { return "换个问题、成员、文件名或任务编号试试。" }
        if filter == .overlaps { return "同一项目的多个对话有待合并的同一文件时，会显示在这里。" }
        return filter == .questions
            ? "需要你选择或补充信息的问题会集中显示在这里。" : "各项目的执行进度和待合并改动都会显示在这里。"
    }

    private func filters(_ list: InboxListing) -> some View {
        HStack(spacing: 4) {
            tab("全部", .all, nil)
            tab("等我回答", .questions, list.questions.count)
            tab("改动重叠", .overlaps, list.files.count)
            Spacer(minLength: 4)
            ForEach(InboxLane.allCases, id: \.self) { lane in
                tab(lane.title, .lane(lane), list.count(lane))
            }
        }.padding(.horizontal, 16)
    }

    private func tab(_ title: String, _ choice: InboxFilter, _ count: Int?) -> some View {
        let active = filter == choice
        return Button {
            filter = choice
        } label: {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 13, weight: active ? .semibold : .medium))
                if let count {
                    Text("\(count)").monospacedDigit().font(.system(size: 12))
                        .foregroundStyle(active ? Ink.accent : Ink.muted)
                }
            }.lineLimit(1).padding(.horizontal, 8).frame(height: 30)
                .foregroundStyle(active ? Ink.accent : Ink.text)
        }.buttonStyle(HoverStyle()).padding(.bottom, 6)
            .overlay(alignment: .bottom) {
                if active { Capsule().fill(Ink.accent).frame(height: 2).padding(.horizontal, 7) }
            }
            .accessibilityAddTraits(active ? .isSelected : [])
            .help(choice == .overlaps ? "按文件对照多个对话的待合并改动" : title)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Button {
                searching = true
            } label: {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
            }.buttonStyle(.plain).keyboardShortcut("f").help("搜索任务和问题 ⌘F")
            TextField("搜索问题、项目、文件或模型", text: $search).textFieldStyle(.plain)
                .focused($searching).accessibilityLabel("搜索任务和问题").accessibilityIdentifier("inbox.search")
                .onSubmit(openFirst)
            if !search.isEmpty {
                IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 20) {
                    search = ""
                    searching = true
                }
            } else if !searching {
                Text("⌘F").font(.system(size: 11)).foregroundStyle(Ink.hint)
            }
        }.padding(.horizontal, 9).frame(width: 280, height: 32)
            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(searching ? Ink.accent : Ink.line))
    }

    private func pendingRow(_ entry: Submission) -> some View {
        Button {
            reveal(entry.sid, entry.jid)
        } label: {
            HStack {
                Image(systemName: entry.rejection == nil ? "clock" : "exclamationmark.triangle")
                    .foregroundStyle(entry.rejection == nil ? Ink.muted : Ink.red)
                Text(entry.prompt.shortened).lineLimit(1)
                Spacer()
                Text(entry.rejection ?? "待发送").foregroundStyle(Ink.muted).lineLimit(1)
            }.padding(10)
        }.buttonStyle(HoverStyle())
    }
}

private struct OverlapRow: View {
    let file: InboxOverlap
    let compare: () -> Void

    var body: some View {
        let path = file.id.path as NSString
        let folder = path.deletingLastPathComponent
        let project = folder.isEmpty ? file.projectName : file.projectName + " / " + folder
        let pair = InboxPair().resolve(file.tasks, shared: true)
        let members = [pair.left, pair.right].compactMap { $0?.turn.person }.joined(separator: "、")
        Button(action: compare) {
            HStack(spacing: 12) {
                Image(systemName: file.hasConflict ? "exclamationmark.triangle" : "doc.on.doc")
                    .foregroundStyle(file.hasConflict ? Ink.red : Ink.muted)
                    .font(.system(size: 15)).frame(width: 20)
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: path.lastPathComponent).font(.system(size: 14, weight: .semibold))
                        .truncationMode(.middle)
                    Text(verbatim: project).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .truncationMode(.middle)
                }.frame(maxWidth: .infinity, alignment: .leading)
                if file.hasConflict {
                    Text("合并冲突").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.red)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(file.conversationCount) 个对话 · \(file.tasks.count) 项任务")
                    Text(verbatim: members + (file.tasks.count > 2 ? "…" : "")).foregroundStyle(Ink.muted)
                }.font(.system(size: 12)).monospacedDigit().frame(width: 160, alignment: .leading)
                Label("对照", systemImage: "rectangle.split.2x1")
                    .foregroundStyle(Ink.accent).font(.system(size: 13, weight: .medium))
            }.lineLimit(1).padding(.horizontal, 10).padding(.vertical, 13)
        }.buttonStyle(HoverStyle()).help(file.id.project + "\n" + file.id.path)
            .accessibilityLabel("对照 \(file.projectName) 的 \(file.id.path)，\(file.conversationCount) 个对话")
            .overlay(alignment: .bottom) { DividerLine().padding(.leading, 42) }
    }
}

/// Highlight a short visible label, never the complete response or prompt.
func taskSearchLabel(_ text: String, query: String) -> Text {
    if query.isEmpty { return Text(verbatim: text) }
    var label = AttributedString(text)
    for word in query.split(whereSeparator: \.isWhitespace) {
        if let range = label.range(
            of: String(word), options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive])
        {
            label[range].inlinePresentationIntent = .stronglyEmphasized
            label[range].backgroundColor = Ink.amber.opacity(0.16)
            label[range].foregroundColor = Ink.text
        }
    }
    return Text(label)
}

private struct InboxStatus: View {
    let item: InboxItem
    var path: String?

    var body: some View {
        let turn = item.turn
        let reason = item.reviewReason(for: path)
        let problem =
            path != nil && !turn.conflicts.isEmpty
            ? turn.conflicts.contains(path ?? "")
            : turn.failure || turn.merge == "conflict" || turn.merge == "undoConflict" || !turn.conflicts.isEmpty
        let color = problem ? Ink.red : item.lane.color
        HStack(spacing: 5) {
            if problem {
                Image(systemName: "exclamationmark.circle")
            } else if item.lane == .running && turn.phase != "queued" && turn.phase != "offline" {
                Waiting(size: 10)
            } else if turn.phase == "queued" {
                Image(systemName: "clock")
            }
            Text(reason).lineLimit(1).help(reason)
        }.font(.system(size: 12, weight: .medium)).foregroundStyle(color)
    }
}

private struct InboxRow: View {
    @EnvironmentObject var ws: Workspace
    let item: InboxItem
    let selected: Bool
    let search: String
    let toggle: () -> Void
    let open: (String?) -> Void
    let handoff: () -> Void
    let compare: (String) -> Void
    private var turn: Turn { item.turn }

    var body: some View {
        let matched = item.matchedPath(search)
        HStack(spacing: 8) {
            Toggle("选择对照", isOn: Binding(get: { selected }, set: { _ in toggle() }))
                .toggleStyle(.checkbox).labelsHidden().help("选择任务以对照结果")
                .accessibilityLabel("选择任务 " + turn.prompt.shortened)
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    open(nil)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            taskSearchLabel(item.displayTitle(search), query: search)
                                .font(.system(size: 14, weight: .medium)).lineLimit(1)
                            Spacer(minLength: 4)
                            InboxStatus(item: item).layoutPriority(1)
                        }
                        HStack(spacing: 7) {
                            taskSearchLabel(item.projectName, query: search).truncationMode(.middle)
                            Text("·")
                            taskSearchLabel(turn.inboxModel, query: search).truncationMode(.middle)
                            Text("·")
                            Text(turn.started.relativeLabel)
                            if !turn.files.isEmpty { ChangeCount(plus: turn.totalPlus, minus: turn.totalMinus) }
                        }.lineLimit(1).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 9).padding(.horizontal, 6)
                }.buttonStyle(HoverStyle()).help(item.sessionName + "\n" + turn.prompt)
                if let matched, !item.overlaps.contains(matched) {
                    Button {
                        open(matched)
                    } label: {
                        Label(matched, systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(Ink.accent).padding(.horizontal, 6).padding(.bottom, 6)
                    }.buttonStyle(.plain).help("查看差异\n" + matched)
                }
                if let first = item.overlaps.first {
                    overlapLink(matched.flatMap { item.overlaps.contains($0) ? $0 : nil } ?? first)
                }
            }
            if !turn.files.isEmpty {
                Button("差异") { open(matched ?? BoardIndex.reviewPath(turn)) }
                    .buttonStyle(SoftStyle()).help(matched ?? "查看文件差异")
            }
            if turn.canCancel {
                Button("停止") { ws.command("cancel", turn) }.buttonStyle(SoftStyle())
            }
            Menu {
                Button("交给新对话", action: handoff)
                Button("复制任务编号") { ws.copy(turn.id) }
                Button("复制需求") { ws.copy(turn.prompt) }
                if !turn.answer.isEmpty { Button("复制回复") { ws.copy(turn.answer) } }
                if turn.canApply { Button("合并到本机") { ws.command("apply", turn) } }
                if turn.canUndo { Button("撤回本轮") { ws.command("undo", turn) } }
            } label: {
                Image(systemName: "ellipsis").frame(width: 24, height: 28)
            }.compactMenu().help("任务操作").accessibilityLabel("任务操作")
        }.padding(.horizontal, 8).background(
            selected ? Ink.accent.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private func overlapLink(_ path: String) -> some View {
        HStack(spacing: 8) {
            Button {
                compare(path)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.on.square")
                    Text("对照重叠改动")
                    Text(verbatim: path).lineLimit(1).truncationMode(.middle)
                        .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Ink.muted)
                }
            }.buttonStyle(.plain).help(path)
            if item.overlaps.count > 1 {
                Menu {
                    ForEach(item.overlaps, id: \.self) { file in
                        Button(file) { compare(file) }
                    }
                } label: {
                    Text("全部 \(item.overlaps.count) 个文件")
                }.menuStyle(.borderlessButton).fixedSize().help("选择其他重叠文件")
            }
        }.font(.system(size: 12)).foregroundStyle(Ink.amber).padding(.leading, 6).padding(.bottom, 8)
    }
}

/// Each side can stay in place while the other switches to another result.
/// Selections survive progress updates, but removed jobs never become stale columns.
private struct InboxComparison: View {
    let items: [InboxItem]
    let path: String?
    let open: (InboxItem, String?) -> Void
    @State private var pair = InboxPair()

    var body: some View {
        let (left, right) = pair.resolve(items, shared: path != nil)
        HStack(spacing: 0) {
            if let left { column(left, opposite: right?.id, onLeft: true) }
            if let right {
                DividerLine(vertical: true)
                column(right, opposite: left?.id, onLeft: false)
            }
        }
    }

    private func column(_ item: InboxItem, opposite: String?, onLeft: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if items.count > 2 {
                    Menu {
                        ForEach(items) { option in
                            Button {
                                pair = .choosing(option.id, onLeft: onLeft, current: item.id, opposite: opposite)
                            } label: {
                                let title = option.turn.inboxModel + " · " + option.turn.prompt.shortened
                                if option.id == item.id {
                                    Label(title, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: title)
                                }
                            }
                        }
                    } label: {
                        Text(item.turn.inboxModel).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    }.menuStyle(.borderlessButton).help("切换这一栏的任务")
                } else {
                    Text(item.turn.inboxModel).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                        .help(item.turn.inboxModel)
                }
                Spacer(minLength: 4)
                InboxStatus(item: item, path: path)
            }.font(.system(size: 14)).padding(.horizontal, 16).padding(.top, 15)
            Text(item.projectName + " · " + item.sessionName)
                .font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(1).help(item.sessionName)
                .padding(.horizontal, 16).padding(.top, 5).padding(.bottom, 12)
            DividerLine()
            ComparisonBody(item: item, path: path, open: { open(item, $0) }).id(item.id)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct ComparisonBody: View {
    let item: InboxItem
    let path: String?
    let open: (String?) -> Void
    private var turn: Turn { item.turn }

    var body: some View {
        let focus = path.flatMap { value in turn.files.first { $0.path == value } }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let focus { fileRow(focus) }
                Text(turn.prompt).font(.system(size: 13)).textSelection(.enabled)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
                if let role = turn.assignment, !role.isEmpty {
                    Label(role, systemImage: "person.2").font(.callout).foregroundStyle(Ink.muted)
                        .textSelection(.enabled)
                }
                if !turn.answer.isEmpty { MessageMarkdown(text: turn.answer) }
                if !turn.done { Label(turn.title, systemImage: "clock").foregroundStyle(Ink.muted) }
                if !turn.error.isEmpty { Text(turn.error).foregroundStyle(Ink.red).textSelection(.enabled) }
                if !turn.mergeError.isEmpty { Text(turn.mergeError).foregroundStyle(Ink.red).textSelection(.enabled) }
                if path == nil && !turn.files.isEmpty {
                    DividerLine()
                    LazyVStack(spacing: 2) {
                        ForEach(turn.files) { file in fileRow(file) }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        DividerLine()
        HStack {
            Button("打开对话") { open(nil) }.buttonStyle(SoftStyle())
            Spacer()
            if let target = focus?.path ?? BoardIndex.reviewPath(turn) {
                Button("查看差异") { open(target) }.buttonStyle(SoftStyle()).help(target)
            }
        }.padding(14)
    }

    private func fileRow(_ file: Change) -> some View {
        Button {
            open(file.path)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "doc.text").foregroundStyle(Ink.muted)
                Text(verbatim: file.path).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if file.binary {
                    Text("二进制").foregroundStyle(Ink.muted)
                } else {
                    ChangeCount(plus: file.plus, minus: file.minus)
                }
                Image(systemName: "arrow.up.forward").font(.system(size: 10)).foregroundStyle(Ink.muted)
            }.font(.system(size: 12, design: .monospaced)).padding(.vertical, 6).padding(.horizontal, 4)
        }.buttonStyle(HoverStyle()).help("查看差异\n" + file.path)
    }
}

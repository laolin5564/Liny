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
}

private enum InboxFilter: Hashable {
    case all, questions
    case lane(InboxLane)

    func includes(_ lane: InboxLane) -> Bool { self == .all || self == .lane(lane) }

    var emptyTitle: String {
        switch self {
        case .all: return "暂无任务"
        case .questions: return "暂时没有待回答的问题"
        case .lane(let lane): return "暂无" + lane.title + "任务"
        }
    }
}

struct TaskBrowser: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) var dismiss
    @State private var filter = InboxFilter.all
    @State private var replies: [String: QuestionReplyDraft] = [:]
    @State private var search = ""
    @State private var selected: [String] = []
    @State private var comparing = false

    var body: some View {
        let index = InboxIndex(library: ws.library, turns: ws.turns)
        let results = index.matching(lane: nil, query: search)
        let questions = ws.inboxQuestions
        let matching = matchingQuestions(questions, in: index)
        let picks = selected.compactMap { id in index.items.first { $0.id == id } }
        let queue = ws.library.pending.filter { entry in
            search.split(whereSeparator: \.isWhitespace).allSatisfy { word in
                [entry.prompt, entry.assignment ?? "", entry.jid, entry.project, entry.model].contains {
                    $0.localizedCaseInsensitiveContains(String(word))
                }
            }
        }
        VStack(spacing: 0) {
            SheetTop(
                title: comparing ? "对照结果" : "任务收件箱",
                subtitle: comparing ? "\(picks.count) 项任务" : "所有项目 · \(results.count + queue.count) 项任务",
                dismiss: { dismiss() })
            if comparing {
                HStack {
                    Button {
                        comparing = false
                    } label: {
                        Label("返回列表", systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    handoff(picks)
                }.padding(.horizontal, 22).padding(.vertical, 12)
                DividerLine()
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(picks) { item in
                            ComparisonColumn(item: item, open: { open(item, diff: $0) })
                                .frame(width: 357)
                            DividerLine(vertical: true)
                        }
                    }
                }
            } else {
                filters(results, queue, questionCount: matching.count)
                let filtered = results.filter { filter.includes($0.lane) }
                let pending = queue.filter { filter.includes($0.inboxLane) }
                let visible = filter == .all || filter == .questions ? matching : []
                if filtered.isEmpty && pending.isEmpty && visible.isEmpty {
                    ContentUnavailableView(
                        search.trimmed.isEmpty ? filter.emptyTitle : "没有匹配的结果",
                        systemImage: filter == .questions ? "questionmark.bubble" : "tray",
                        description: Text(emptyDescription)
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            if !visible.isEmpty {
                                questionSection(visible)
                            }
                            ForEach(InboxLane.allCases, id: \.self) { section in
                                let rows = filtered.filter { $0.lane == section }
                                let waiting = pending.filter { $0.inboxLane == section }
                                if !rows.isEmpty || !waiting.isEmpty {
                                    HStack(spacing: 7) {
                                        StatusDot(color: section.color)
                                        Text(section.title).fontWeight(.medium)
                                        Text("\(rows.count + waiting.count)").monospacedDigit().foregroundStyle(
                                            Ink.muted)
                                        DividerLine()
                                    }.font(.system(size: 12)).padding(.horizontal, 8).padding(.top, 12).padding(
                                        .bottom, 4)
                                    ForEach(waiting) { request in pendingRow(request) }
                                    ForEach(rows) { item in
                                        InboxRow(
                                            item: item, selected: selected.contains(item.id),
                                            toggle: { toggle(item.id) }, open: { open(item, diff: $0) },
                                            handoff: { ws.handoff([item]) })
                                    }
                                }
                            }
                        }.padding(.horizontal, 14).padding(.bottom, 12)
                    }
                }
                DividerLine()
                HStack {
                    if picks.isEmpty {
                        Text(filter == .questions ? "回复会发回原对话。标记已处理不会发送消息。" : "勾选多项任务，可并排查看回复和文件改动。")
                            .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        Spacer()
                    } else {
                        Button("清除选择") { selected.removeAll() }.buttonStyle(.plain).foregroundStyle(Ink.muted)
                        Text("已选 \(picks.count) 项").monospacedDigit()
                        Spacer()
                        handoff(picks)
                        Button("对照结果") { comparing = true }.buttonStyle(SolidStyle())
                            .disabled(picks.count < 2).opacity(picks.count < 2 ? 0.5 : 1)
                    }
                }.padding(.horizontal, 22).frame(height: 52)
            }
        }
        .frame(width: 776, height: 566).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onChange(of: questions.map(\.questionCardKey)) { _, keys in
            let live = Set(keys)
            replies = replies.filter { live.contains($0.key) }
        }
    }

    private func matchingQuestions(_ questions: [InboxQuestion], in index: InboxIndex) -> [InboxQuestion] {
        guard !questions.isEmpty, !search.trimmed.isEmpty else { return questions }
        let originals = Dictionary(index.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return questions.filter { $0.matchesQuestion(search, original: originals[$0.jid]) }
    }

    private var emptyDescription: String {
        if !search.trimmed.isEmpty { return "换个问题、成员、文件名或任务编号试试。" }
        return filter == .questions
            ? "需要你选择或补充信息的问题会集中显示在这里。" : "各项目的执行进度和待合并改动都会显示在这里。"
    }

    @ViewBuilder private func questionSection(_ questions: [InboxQuestion]) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "questionmark.bubble").foregroundStyle(Ink.accent)
            Text("等我回答").fontWeight(.semibold)
            Text("\(questions.count)").monospacedDigit().foregroundStyle(Ink.muted)
            DividerLine()
        }.font(.system(size: 13)).padding(.horizontal, 8).padding(.top, 12).padding(.bottom, 6)
        ForEach(questions, id: \.questionCardKey) { item in
            let key = item.questionCardKey
            QuestionCard(
                item: item,
                replyDraft: Binding(
                    get: { replies[key] ?? QuestionReplyDraft() },
                    set: { replies[key] = $0.isEmpty ? nil : $0 }
                ),
                openConversation: {
                    ws.select(item.sid)
                    ws.revealTurnID = item.jid
                }
            ).padding(.horizontal, 8).padding(.bottom, 7)
        }
    }

    private func open(_ item: InboxItem, diff: Bool) {
        ws.select(item.turn.sid)
        ws.revealTurnID = item.id
        if diff { ws.inspect(item.turn) }
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.removeAll { $0 == id } } else { selected.append(id) }
    }

    private func handoff(_ items: [InboxItem]) -> some View {
        Button("交给新对话") { ws.handoff(items) }
            .buttonStyle(SoftStyle())
            .help("用第一项所在的项目创建对话，带上需求、回复和改动清单，可以另选智能体")
    }

    private func filters(_ results: [InboxItem], _ queue: [Submission], questionCount: Int) -> some View {
        HStack(spacing: 10) {
            Picker("筛选", selection: $filter) {
                Text("全部").tag(InboxFilter.all)
                Text("等我回答 \(questionCount)").tag(InboxFilter.questions)
                ForEach(InboxLane.allCases, id: \.self) { section in
                    let total =
                        results.filter { $0.lane == section }.count + queue.filter { $0.inboxLane == section }.count
                    Text("\(section.title) \(total)").tag(InboxFilter.lane(section))
                }
            }.labelsHidden().pickerStyle(.segmented)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                TextField("问题、项目、文件或模型", text: $search).textFieldStyle(.plain)
                    .accessibilityLabel("搜索任务和问题").accessibilityIdentifier("inbox.search")
                if !search.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 16) { search = "" }
                }
            }.padding(.horizontal, 9).frame(width: 200, height: 28)
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
        }.padding(.horizontal, 22).padding(.top, 12).padding(.bottom, 4)
    }

    private func pendingRow(_ entry: Submission) -> some View {
        Button {
            ws.select(entry.sid)
            ws.revealTurnID = entry.jid
        } label: {
            HStack {
                Image(systemName: entry.rejection == nil ? "clock" : "exclamationmark.triangle")
                Text(entry.prompt.shortened).lineLimit(1)
                Spacer()
                Text(entry.rejection ?? "待发送").foregroundStyle(Ink.muted).lineLimit(1)
            }.padding(10)
        }.buttonStyle(HoverStyle())
    }
}

extension Submission {
    fileprivate var inboxLane: InboxLane { rejection == nil ? .running : .attention }
}

private struct InboxRow: View {
    @EnvironmentObject var ws: Workspace
    let item: InboxItem
    let selected: Bool
    let toggle: () -> Void
    let open: (Bool) -> Void
    let handoff: () -> Void
    private var turn: Turn { item.turn }

    var body: some View {
        HStack(spacing: 7) {
            Toggle("选择对照", isOn: Binding(get: { selected }, set: { _ in toggle() }))
                .toggleStyle(.checkbox).labelsHidden().help("选择任务以对照结果")
            Button {
                open(false)
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        if !turn.done { Waiting(size: 10) }
                        Text(turn.prompt.shortened).lineLimit(1).fontWeight(.medium)
                        Spacer(minLength: 4)
                        Text(item.reason).foregroundStyle(item.lane.color).font(.system(size: 12))
                    }
                    HStack(spacing: 6) {
                        Text(item.projectName).truncationMode(.middle)
                        Text("·")
                        Text(turn.inboxModel)
                        Text("·")
                        Text(turn.started.relativeLabel)
                        if !turn.files.isEmpty { ChangeCount(plus: turn.totalPlus, minus: turn.totalMinus) }
                    }.lineLimit(1).font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    if !item.overlaps.isEmpty {
                        Label("其他对话也在改 " + item.overlaps.joined(separator: "、"), systemImage: "square.on.square")
                            .font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.amber)
                            .help(item.overlaps.joined(separator: "\n"))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8).padding(.horizontal, 6)
            }.buttonStyle(HoverStyle()).help(item.sessionName + "\n" + turn.prompt)
            if !turn.files.isEmpty {
                Button("差异") { open(true) }.buttonStyle(SoftStyle())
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
                Image(systemName: "ellipsis").frame(width: 23, height: 26)
            }.compactMenu().help("任务操作")
        }.padding(.horizontal, 8).background(
            selected ? Ink.accent.opacity(0.065) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct ComparisonColumn: View {
    let item: InboxItem
    let open: (Bool) -> Void
    private var turn: Turn { item.turn }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(turn.inboxModel).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(item.reason).foregroundStyle(item.lane.color)
            }.padding(.horizontal, 16).padding(.top, 14)
            Text(item.projectName + " · " + item.sessionName)
                .font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(1)
                .padding(.horizontal, 16).padding(.vertical, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(turn.prompt).font(.system(size: 13)).textSelection(.enabled)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
                    if let role = turn.assignment, !role.isEmpty {
                        Label(role, systemImage: "person.2").font(.callout).foregroundStyle(Ink.muted)
                            .textSelection(.enabled)
                    }
                    if !turn.answer.isEmpty { MessageMarkdown(text: turn.answer) }
                    if !turn.done { Label(turn.title, systemImage: "clock").foregroundStyle(Ink.muted) }
                    if !turn.error.isEmpty { Text(turn.error).foregroundStyle(Ink.red).textSelection(.enabled) }
                    ForEach(turn.files) { file in
                        HStack {
                            Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                            Spacer()
                            ChangeCount(plus: file.plus, minus: file.minus)
                        }.font(.system(size: 12, design: .monospaced))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
            DividerLine()
            HStack {
                Button("打开对话") { open(false) }.buttonStyle(SoftStyle())
                Spacer()
                if !turn.files.isEmpty { Button("查看差异") { open(true) }.buttonStyle(SoftStyle()) }
            }.padding(12)
        }.frame(maxHeight: .infinity)
    }
}

import SwiftUI

extension BoardLane {
    fileprivate var color: Color {
        switch self {
        case .planned: return Ink.muted
        case .running: return Ink.accent
        case .attention: return Ink.amber
        case .done: return Ink.green
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .planned: return "circle.dashed"
        case .running: return "circle.lefthalf.filled"
        case .attention: return "exclamationmark.circle"
        case .done: return "checkmark.circle.fill"
        }
    }

    fileprivate var emptyText: String {
        switch self {
        case .planned: return "在下方写一条待办"
        case .running: return "暂无执行中的任务"
        case .attention: return "暂无需要处理的任务"
        case .done: return "暂无已完成的任务"
        }
    }
}

struct TaskBoard: View {
    @EnvironmentObject private var ws: Workspace
    @State private var filter: String?

    var body: some View {
        let projects = ws.recentProjects
        BoardContent(
            ws: ws, board: BoardIndex(library: ws.library, turns: ws.turns, project: filter),
            projects: projects, names: Dictionary(grouping: projects, by: \.name).mapValues(\.count),
            filter: $filter)
    }
}

private struct BoardContent: View {
    let ws: Workspace
    let board: BoardIndex
    let projects: [Project]
    let names: [String: Int]
    @Binding var filter: String?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var destination: String?
    @State private var text = ""
    @State private var issue: String?
    @State private var addedID: String?
    @FocusState private var writing: Bool
    @State private var selectedLane: BoardLane?

    var body: some View {
        let matches = board.matching(query)
        let groups = Dictionary(grouping: matches, by: \.lane)
        let lane = selectedLane ?? BoardLane.initialLane(in: groups)
        GeometryReader { bounds in
            let compact = bounds.size.width < 840
            let visible = compact ? (groups[lane] ?? []) : matches
            VStack(spacing: 0) {
                toolbar(count: matches.count, visible: visible, compact: compact)
                DividerLine()
                boardBody(groups, compact: compact, lane: lane)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 18).background(Ink.side)
                DividerLine()
                composer(compact: compact)
            }
        }
        .frame(minWidth: 520, idealWidth: 980, maxWidth: 1440, minHeight: 400, idealHeight: 600, maxHeight: 1000)
        .background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onAppear { chooseDestination(ws.currentProject) }
        .onChange(of: filter) { _, id in
            // Filtering while writing must not retarget an in-progress draft.
            if let id, text.trimmed.isEmpty { chooseDestination(ws.project(id)) }
            if !groups.isEmpty, groups[lane] == nil { selectedLane = BoardLane.initialLane(in: groups) }
        }
        .onChange(of: query) { _, _ in
            if !groups.isEmpty, groups[lane] == nil { selectedLane = BoardLane.initialLane(in: groups) }
        }
        .onChange(of: Set(groups.keys), initial: true) { before, after in
            // Keep the current lane when a higher-priority task arrives during reading.
            guard !after.isEmpty else { return }
            if selectedLane == nil || ((before.isEmpty || before.contains(lane)) && !after.contains(lane)) {
                selectedLane = BoardLane.initialLane(in: groups)
            }
        }
    }

    private func toolbar(count: Int, visible: [BoardCard], compact: Bool) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text("任务看板").font(.system(size: 19, weight: .semibold))
                Text(query.trimmed.isEmpty ? "\(count) 个对话" : "\(count) / \(board.cards.count) 个对话")
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.muted)
                Spacer(minLength: 4)
                if !compact { controls(visible, compact: false) }
                Button("完成") { dismiss() }.buttonStyle(SoftStyle())
                    .keyboardShortcut(searching && !query.isEmpty ? nil : .cancelAction)
            }
            if compact { HStack(spacing: 10) { controls(visible, compact: true) } }
        }.padding(.horizontal, 18).padding(.vertical, 14)
    }

    @ViewBuilder
    private func controls(_ matches: [BoardCard], compact: Bool) -> some View {
        let single = matches.count == 1 && !query.trimmed.isEmpty ? matches.first : nil
        Picker("显示项目", selection: $filter) {
            Text("所有项目").tag(String?.none)
            ForEach(projects) { folder in folderOption(folder) }
        }.labelsHidden().frame(width: 160)
        HStack(spacing: 6) {
            Button {
                searching = true
            } label: {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
            }.buttonStyle(.plain).keyboardShortcut("f")
                .help("搜索看板 ⌘F").accessibilityLabel("搜索看板")
            TextField("搜索任务、状态或待审文件", text: $query)
                .textFieldStyle(.plain).focused($searching)
                .accessibilityLabel("搜索看板").accessibilityIdentifier("board.search")
                .onSubmit { openUniqueResult(compact: compact) }
                .onExitCommand {
                    if query.isEmpty { dismiss() } else { clearSearch() }
                }
            if let single {
                IconAction(
                    "return", single.matchedReview?.matchedPath == nil ? "打开当前列表中唯一的对话" : "查看匹配文件的差异",
                    size: 12, length: 20
                ) { openUniqueResult(compact: compact) }
            }
            if !query.isEmpty {
                IconAction("xmark.circle.fill", "清除搜索", size: 12, length: 20) { clearSearch() }
            } else if !searching {
                Text("⌘F").font(.system(size: 11)).foregroundStyle(Ink.hint)
            }
        }.font(.system(size: 13)).padding(.horizontal, 9).frame(maxWidth: 310).frame(height: 30)
            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(searching ? Ink.accent : Ink.line))
    }

    private func clearSearch() {
        query = ""
        searching = true
    }

    @ViewBuilder
    private func boardBody(_ groups: [BoardLane: [BoardCard]], compact: Bool, lane: BoardLane) -> some View {
        if groups.isEmpty && !query.trimmed.isEmpty {
            ContentUnavailableView {
                Label("没有匹配的对话", systemImage: "magnifyingglass")
            } description: {
                Text(filter == nil ? "试试更短的关键词。" : "试试更短的关键词，或切换到所有项目。")
            } actions: {
                Button("清除搜索", action: clearSearch).buttonStyle(SoftStyle())
                if filter != nil {
                    Button("所有项目") { filter = nil }.buttonStyle(SoftStyle())
                }
            }
        } else if compact {
            VStack(spacing: 0) {
                Picker("任务状态", selection: Binding(get: { lane }, set: { selectedLane = $0 })) {
                    ForEach(BoardLane.allCases, id: \.self) { item in
                        Text("\(item.rawValue)  \(groups[item]?.count ?? 0)").tag(item)
                    }
                }.labelsHidden().pickerStyle(.segmented).padding(.vertical, 12)
                    .accessibilityIdentifier("board.lane")
                list(lane, cards: groups[lane] ?? []).id(lane)
            }
        } else {
            HStack(alignment: .top, spacing: 14) {
                ForEach(BoardLane.allCases, id: \.self) { lane in
                    let cards = groups[lane] ?? []
                    VStack(spacing: 0) {
                        HStack(spacing: 6) {
                            Image(systemName: lane.symbol).foregroundStyle(lane.color)
                            Text(lane.rawValue).fontWeight(.semibold)
                            Text("\(cards.count)").monospacedDigit().foregroundStyle(Ink.muted)
                            Spacer(minLength: 0)
                        }.font(.system(size: 13)).padding(.horizontal, 4).frame(height: 44)
                        list(lane, cards: cards)
                    }.frame(minWidth: 0, maxWidth: .infinity)
                }
            }
        }
    }

    private func projectLabel(_ folder: Project) -> String {
        let sameName = (names[folder.name] ?? 0) > 1
        return sameName && folder.path != Identity.chat.path ? folder.path : folder.name
    }

    private func folderOption(_ folder: Project) -> some View {
        Text(verbatim: projectLabel(folder)).truncationMode(.middle).tag(Optional(folder.id))
    }

    private func chooseDestination(_ folder: Project?) {
        destination = folder?.path == Identity.chat.path ? nil : folder?.id
    }

    @ViewBuilder
    private func list(_ lane: BoardLane, cards: [BoardCard]) -> some View {
        if cards.isEmpty {
            Group {
                if lane == .planned && query.trimmed.isEmpty {
                    Button {
                        writing = true
                    } label: {
                        Label(lane.emptyText, systemImage: "square.and.pencil")
                            .foregroundStyle(Ink.accent).padding(6)
                    }.buttonStyle(HoverStyle())
                } else {
                    Text(query.trimmed.isEmpty ? lane.emptyText : "无匹配").foregroundStyle(Ink.hint)
                }
            }.font(.system(size: 12)).padding(.top, 22)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else {
            let added = lane == .planned ? addedID.flatMap { id in cards.first { $0.id == id }?.id } : nil
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(cards) { row in card(row).id(row.id) }
                    }.padding(.bottom, 14)
                }
                .onChange(of: query) { _, _ in
                    if let first = cards.first { reader.scrollTo(first.id, anchor: .top) }
                }
                .onChange(of: added, initial: true) { _, id in
                    if let id {
                        reader.scrollTo(id, anchor: .top)
                        addedID = nil
                    }
                }
            }.id(filter)
        }
    }

    private func card(_ row: BoardCard) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                open(row)
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    taskSearchLabel(row.title, query: query).font(.system(size: 14, weight: .medium))
                        .lineLimit(3).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        .help(row.prompt.isEmpty ? row.title : row.prompt)
                    HStack(spacing: 5) {
                        taskSearchLabel(projectLabel(row.project), query: query)
                            .lineLimit(1).truncationMode(.head).help(row.project.path)
                        if row.hasDraft && row.lane != .planned {
                            Image(systemName: "square.and.pencil").help("有草稿").accessibilityLabel("有草稿")
                        }
                        Spacer(minLength: 0)
                        Text(row.updated.relativeLabel).fixedSize()
                    }.font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    if row.lane != .planned && row.status != row.lane.rawValue {
                        taskSearchLabel(row.status, query: query).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(row.lane.color).lineLimit(1).help(row.status)
                    }
                    if let snippet = row.draftMatch {
                        taskSearchLabel("草稿 · " + snippet, query: query)
                            .font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(2)
                            .multilineTextAlignment(.leading).help(row.draftText)
                    }
                }.padding(12).contentShape(Rectangle())
            }.buttonStyle(HoverStyle(radius: 12))
            if let first = row.reviews.first {
                DividerLine().padding(.horizontal, 12)
                HStack(spacing: 0) {
                    if let match = row.matchedReview {
                        reviewButton(row, review: match)
                    } else if row.reviews.count == 1 {
                        reviewButton(row, review: first)
                    }
                    if row.reviews.count > 1 {
                        Menu {
                            ForEach(row.reviews) { review in
                                Button(review.reason + " · " + review.turn.prompt.shortened) {
                                    open(row, review: review)
                                }
                            }
                        } label: {
                            if row.matchedReview != nil {
                                Image(systemName: "ellipsis").accessibilityLabel("查看全部待审轮次")
                            } else {
                                Label("\(row.reviews.count) 轮改动待查看", systemImage: "doc.on.doc")
                            }
                        }.menuStyle(.borderlessButton).padding(.horizontal, 10)
                            .frame(maxWidth: row.matchedReview == nil ? .infinity : 56)
                    }
                }.frame(height: 34)
            }
        }
        .font(.system(size: 12))
        .background(Ink.input, in: RoundedRectangle(cornerRadius: 12))
    }

    private func reviewButton(_ row: BoardCard, review: BoardReview) -> some View {
        Button {
            open(row, review: review)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                if let path = review.matchedPath {
                    taskSearchLabel(path, query: query).lineLimit(1).truncationMode(.middle).help(path)
                } else {
                    Text(review.turn.files.isEmpty ? "查看该轮" : "查看差异").fixedSize()
                    if review.id != row.revealID {
                        Text(verbatim: row.matchedReview == nil ? review.reason : review.turn.prompt.shortened)
                            .lineLimit(1).help(review.turn.prompt)
                    }
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 12).frame(height: 34)
        }.buttonStyle(HoverStyle()).foregroundStyle(Ink.accent)
    }

    private func composer(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if let issue { Text(issue).font(.system(size: 12)).foregroundStyle(Ink.red) }
            HStack(spacing: 12) {
                Picker("添加到", selection: $destination) {
                    Text("自由对话").tag(String?.none)
                    ForEach(projects.filter { $0.path != Identity.chat.path }) { folder in
                        folderOption(folder)
                    }
                }.frame(width: compact ? 150 : 206)
                    .help(destination.flatMap { ws.project($0)?.path } ?? "自由对话")
                TextField(compact ? "写一条待办草稿" : "写一条待办，保存为独立对话草稿", text: $text)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .focused($writing).onSubmit(add)
                Button(action: add) { Label("添加待办", systemImage: "plus") }
                    .buttonStyle(SolidStyle()).disabled(text.trimmed.isEmpty).opacity(text.trimmed.isEmpty ? 0.5 : 1)
            }
        }.padding(.horizontal, 18).padding(.vertical, 14)
    }

    private func add() {
        guard !text.trimmed.isEmpty else { return }
        do {
            let entry = try ws.addBoardDraft(text, projectID: destination)
            if filter != nil { filter = entry.pid }
            query = ""
            selectedLane = .planned
            addedID = entry.id
            text = ""
            issue = nil
            writing = true
        } catch { issue = error.localizedDescription }
    }

    private func openUniqueResult(compact: Bool) {
        guard !query.trimmed.isEmpty else { return }
        let matches = board.matching(query)
        let visible: [BoardCard]
        if compact {
            // Return may arrive before onChange has stored the initially displayed lane.
            let groups = Dictionary(grouping: matches, by: \.lane)
            visible = groups[selectedLane ?? BoardLane.initialLane(in: groups)] ?? []
        } else {
            visible = matches
        }
        guard visible.count == 1, let row = visible.first else { return }
        open(row)
    }

    private func open(_ row: BoardCard, review: BoardReview? = nil) {
        // A menu can outlive its source. select silently ignores a removed conversation.
        guard ws.conversation(row.id) != nil else {
            issue = "该对话已移除，请重新选择。"
            return
        }
        let target = review ?? (row.matchedReview?.matchedPath == nil ? nil : row.matchedReview)
        ws.select(row.id)
        ws.revealTurnID = target?.id ?? row.matchedReview?.id ?? row.revealID
        if let target, !target.turn.files.isEmpty {
            if let current = ws.history.first(where: { $0.id == target.id }),
                let path = target.matchedPath ?? BoardIndex.reviewPath(current, query: query),
                current.files.contains(where: { $0.path == path })
            {
                ws.inspect(current, path: path)
            } else {
                ws.tell("该文件已不在本轮改动中。")
            }
        }
        dismiss()
    }
}

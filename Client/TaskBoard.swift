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
    @Environment(\.dismiss) private var dismiss
    @State private var filter: String?
    @State private var destination: String?
    @State private var text = ""
    @State private var issue: String?
    @State private var addedID: String?
    @FocusState private var writing: Bool

    var body: some View {
        let board = BoardIndex(library: ws.library, turns: ws.turns, project: filter)
        VStack(spacing: 0) {
            SheetTop(title: "任务看板", subtitle: "\(board.cards.count) 个对话") { dismiss() }
            HStack {
                Picker("显示", selection: $filter) {
                    Text("所有项目").tag(String?.none)
                    ForEach(ws.recentProjects) { folder in folderOption(folder) }
                }.frame(width: 214)
                Spacer()
                Text("按对话自动分栏，点卡片打开对话。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }.padding(.horizontal, 22).frame(height: 46)
            HStack(alignment: .top, spacing: 10) {
                ForEach(BoardLane.allCases, id: \.self) { lane in
                    column(lane, cards: board.cards.filter { $0.lane == lane })
                }
            }.padding(.horizontal, 16).padding(.bottom, 14)
            DividerLine()
            composer
        }
        .frame(width: 940, height: 560)
        .background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onAppear { chooseDestination(ws.currentProject) }
        .onChange(of: filter) { _, id in
            if let id { chooseDestination(ws.project(id)) }
        }
    }

    private func folderOption(_ folder: Project) -> some View {
        let sameName = ws.recentProjects.contains { $0.id != folder.id && $0.name == folder.name }
        let title = sameName && folder.path != Identity.chat.path ? folder.path : folder.name
        return Text(verbatim: title).tag(Optional(folder.id))
    }

    private func chooseDestination(_ folder: Project?) {
        destination = folder?.path == Identity.chat.path ? nil : folder?.id
    }

    private func column(_ lane: BoardLane, cards: [BoardCard]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: lane.symbol).foregroundStyle(lane.color)
                Text(lane.rawValue).fontWeight(.semibold)
                Spacer()
                Text("\(cards.count)").monospacedDigit().foregroundStyle(Ink.muted)
            }.font(.system(size: 13)).padding(.horizontal, 13).frame(height: 40)
            if cards.isEmpty {
                Text(lane.emptyText).font(.system(size: 12)).foregroundStyle(Ink.hint)
                    .frame(maxWidth: .infinity).padding(.vertical, 28)
                Spacer(minLength: 0)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(cards) { row in card(row).id(row.id) }
                        }.padding(.horizontal, 8).padding(.bottom, 8)
                    }
                    .onChange(of: addedID, initial: true) { _, id in
                        if lane == .planned, let id { reader.scrollTo(id, anchor: .top) }
                    }
                }.id(filter)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Ink.side, in: RoundedRectangle(cornerRadius: 11))
    }

    private func card(_ row: BoardCard) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                open(row)
            } label: {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 5) {
                        Image(systemName: row.project.path == Identity.chat.path ? "bubble.left" : "folder")
                        Text(verbatim: row.project.name).lineLimit(1).help(row.project.path)
                        Spacer(minLength: 0)
                        Text(row.updated.relativeLabel).fixedSize()
                    }.font(.system(size: 11)).foregroundStyle(Ink.muted)
                    Text(verbatim: row.title).font(.system(size: 13, weight: .medium))
                        .lineLimit(3).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 5) {
                        Text(row.status).foregroundStyle(row.lane.color).lineLimit(1)
                        Spacer(minLength: 0)
                        if row.hasDraft && row.lane != .planned {
                            Text("有草稿").foregroundStyle(Ink.muted).fixedSize()
                        }
                    }.font(.system(size: 11.5))
                }.padding(11).contentShape(Rectangle())
            }.buttonStyle(HoverStyle())
            if let first = row.reviews.first {
                DividerLine().padding(.horizontal, 10)
                if row.reviews.count == 1 {
                    Button {
                        open(row, review: first)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.text.magnifyingglass")
                            Text(first.turn.files.isEmpty ? "查看该轮" : "查看差异")
                            Spacer(minLength: 0)
                            if first.id != row.revealID { Text(first.reason).lineLimit(1) }
                        }.padding(.horizontal, 11).frame(height: 31)
                    }.buttonStyle(HoverStyle()).foregroundStyle(Ink.accent)
                } else {
                    Menu {
                        ForEach(row.reviews) { review in
                            Button(review.reason + " · " + review.turn.prompt.shortened) {
                                open(row, review: review)
                            }
                        }
                    } label: {
                        Label("\(row.reviews.count) 轮改动待查看", systemImage: "doc.on.doc")
                    }.menuStyle(.borderlessButton).padding(.horizontal, 10).frame(height: 31)
                }
            }
        }
        .font(.system(size: 12))
        .background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.line))
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let issue { Text(issue).font(.system(size: 12)).foregroundStyle(Ink.red) }
            HStack(spacing: 12) {
                Picker("添加到", selection: $destination) {
                    Text("自由对话").tag(String?.none)
                    ForEach(ws.recentProjects.filter { $0.path != Identity.chat.path }) { folder in
                        folderOption(folder)
                    }
                }.frame(width: 220)
                TextField("写一条待办，保存为独立对话草稿", text: $text)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .focused($writing).onSubmit(add)
                Button(action: add) { Label("添加待办", systemImage: "plus") }
                    .buttonStyle(SolidStyle()).disabled(text.trimmed.isEmpty).opacity(text.trimmed.isEmpty ? 0.5 : 1)
            }
        }.padding(.horizontal, 22).padding(.vertical, 15)
    }

    private func add() {
        guard !text.trimmed.isEmpty else { return }
        do {
            let entry = try ws.addBoardDraft(text, projectID: destination)
            if filter != nil { filter = entry.pid }
            addedID = entry.id
            text = ""
            issue = nil
            writing = true
        } catch { issue = error.localizedDescription }
    }

    private func open(_ row: BoardCard, review: InboxItem? = nil) {
        ws.select(row.id)
        ws.revealTurnID = review?.id ?? row.revealID
        if let review, !review.turn.files.isEmpty {
            ws.inspect(review.turn, path: BoardIndex.reviewPath(review.turn))
        }
        dismiss()
    }
}

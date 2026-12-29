import SwiftUI

/// Opening and browsing the tree never changes the active conversation or its draft.
struct ConversationTreeView: View {
    @ObservedObject var ws: Workspace
    let project: Project
    var initialSelection: String?
    @State private var tree: ConversationTree?

    private var revision: Int {
        var hash = Hasher()
        hash.combine(ws.referenceRevision)
        for session in ws.library.sessions where session.pid == project.id {
            hash.combine(session.id)
            hash.combine(session.title)
            hash.combine(session.archived)
            let last = ws.turns[session.id]?.last
            hash.combine(last?.jid)
            hash.combine(last?.phase)
            if last == nil {
                hash.combine(session.draft.text)
                hash.combine(session.draft.sessionRefs?.map(\.id))
            }
        }
        for request in ws.library.pending { hash.combine(request.jid) }
        return hash.finalize()
    }

    var body: some View {
        Group {
            if let tree {
                TreeBrowser(ws: ws, project: project, tree: tree, current: ws.library.selected,
                            initialSelection: initialSelection)
            } else {
                ProgressView("正在整理会话树")
            }
        }
        .frame(
            minWidth: 700, idealWidth: 880, maxWidth: .infinity,
            minHeight: 410, idealHeight: 610, maxHeight: .infinity
        )
        .foregroundStyle(Ink.text).background(Ink.canvas).tint(Ink.accent)
        .task(id: revision) {
            let library = ws.library, turns = ws.turns, pid = project.id
            let work = Task.detached(priority: .userInitiated) {
                ConversationTree(projectID: pid, library: library, turns: turns, cancelled: { Task.isCancelled })
            }
            let snapshot = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            if !Task.isCancelled { tree = snapshot }
        }
    }
}

private struct TreeBrowser: View {
    typealias Node = ConversationTree.Node
    typealias Round = ConversationTree.Round
    let ws: Workspace
    let project: Project
    let tree: ConversationTree
    let current: String?
    let initialSelection: String?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: String?
    @State private var baseline: String?
    @State private var collapsed = Set<String>()
    @State private var focusRequest = 0
    @State private var locateRequest = 0

    private var selected: Node? { selection.flatMap { tree.nodes[$0] } }
    private var pinned: Node? { baseline.flatMap { tree.nodes[$0] } }

    var body: some View {
        let rows = tree.rows(query: query, collapsed: collapsed)
        VStack(spacing: 0) {
            header
            DividerLine()
            GeometryReader { bounds in
                HStack(spacing: 0) {
                    navigation(rows).frame(width: min(360, max(258, bounds.size.width * 0.34))).background(Ink.side)
                    DividerLine(vertical: true)
                    if let selected, !rows.isEmpty {
                        details(selected)
                    } else {
                        VStack(spacing: 9) {
                            Image(systemName: tree.nodes.isEmpty ? "arrow.triangle.branch" : "magnifyingglass")
                                .font(.system(size: 22))
                            Text(tree.nodes.isEmpty ? "这个项目还没有对话" : "没有匹配的对话")
                            if !query.isEmpty { Button("清空搜索") { query = "" }.buttonStyle(SoftStyle()) }
                        }.foregroundStyle(Ink.muted).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .onAppear {
            if selection == nil { locate(initialSelection ?? current ?? tree.roots.first) }
        }
        .onChange(of: query) {
            if query.trimmed.isEmpty {
                locate(selection ?? current ?? tree.roots.first)
            } else {
                selection = rows.first(where: \.matched)?.id
            }
        }
        .onChange(of: rows.map(\.id)) {
            if let selection, rows.contains(where: { $0.id == selection }) { return }
            selection = rows.first(where: \.matched)?.id ?? rows.first?.id
        }
        .onExitCommand(perform: cancel)
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(Ink.accent)
            Text("会话树").font(.system(size: 15, weight: .semibold))
            Text(verbatim: project.name).lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.muted)
                .help(project.path)
            Text("\(tree.nodes.count) 个对话").font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize()
            Spacer()
            if let current, tree.nodes[current] != nil {
                IconAction("scope", "定位当前对话", size: 14) { locate(current) }
                    .accessibilityIdentifier("tree.locate")
            }
            if pinned != nil {
                Button("结束对比") { baseline = nil }.buttonStyle(SoftStyle())
                    .accessibilityIdentifier("tree.compare")
            } else {
                Button { compare() } label: { Label("对比", systemImage: "rectangle.split.2x1") }
                    .buttonStyle(SoftStyle()).disabled(tree.nodes.count < 2 || selected == nil)
                    .accessibilityIdentifier("tree.compare")
                    .help("固定所选对话，优先对比同一轮的其他分支。可在左侧改选。")
            }
            Button("关闭") { dismiss() }.buttonStyle(SoftStyle())
        }.frame(height: 51).padding(.horizontal, 15)
    }

    private func navigation(_ rows: [ConversationTree.Row]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button { focusRequest += 1 } label: {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                }.buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel("搜索会话树")
                FileSearchField(
                    text: $query, move: { delta in
                        guard !rows.isEmpty else { return }
                        let index = rows.firstIndex { $0.id == selection } ?? 0
                        selection = rows[min(rows.count - 1, max(0, index + delta))].id
                    }, enter: { if let selected { open(selected) } }, cancel: cancel,
                    placeholder: "搜索对话、结论、文件或验收", label: "搜索会话树", focusRequest: focusRequest
                ).frame(maxWidth: .infinity).frame(height: 22).accessibilityIdentifier("tree.search")
                if !query.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 13, length: 20) { query = "" }
                }
            }
            .padding(.horizontal, 9).frame(height: 33)
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 8)).padding(10)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            if let node = tree.nodes[row.id] {
                                TreeNodeRow(
                                    node: node, row: row, selected: selection == row.id,
                                    active: current == row.id, pinned: pinned?.id == row.id,
                                    folded: collapsed.contains(row.id), searching: !query.trimmed.isEmpty,
                                    select: { selection = row.id }, fold: { fold(row.id, rows: rows) }
                                ).id(row.id)
                            }
                        }
                    }.padding(.horizontal, 6).padding(.bottom, 8)
                }
                .onChange(of: selection, initial: true) {
                    if let selection { reader.scrollTo(selection) }
                }
                .onChange(of: locateRequest) {
                    if let selection { reader.scrollTo(selection, anchor: .center) }
                }
            }
        }
    }

    private func details(_ node: Node) -> some View {
        let other = pinned.flatMap { $0.id == node.id ? nil : $0 }
        return VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if pinned?.id == node.id {
                        Text("已固定这条对话，请在左侧选另一条对比。").foregroundStyle(Ink.accent)
                    }
                    HStack(alignment: .top, spacing: 12) {
                        if let other {
                            summary(other, caption: "A · 已固定")
                            DividerLine(vertical: true)
                        }
                        summary(node, caption: other == nil ? nil : "B · 已选择")
                    }
                    DividerLine()
                    if let other {
                        comparison(other, node)
                    } else {
                        files(node)
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }.id([node.id, other?.id ?? ""])
            DividerLine()
            HStack(spacing: 8) {
                if let latest = node.rounds.last {
                    Menu {
                        ForEach(node.rounds.reversed()) { round in
                            Button(round.label) { branch(round) }
                        }
                    } label: {
                        Label("从第 \(latest.number) 轮分支", systemImage: "arrow.triangle.branch")
                    } primaryAction: { branch(latest) }
                    .fixedSize().accessibilityIdentifier("tree.branch")
                    .help("点击从最近可用的一轮新建分支，展开菜单可选其他轮次")
                }
                Spacer()
                Button(other == nil ? "打开对话" : "打开 B 对话") { open(node) }
                    .buttonStyle(SolidStyle()).accessibilityIdentifier("tree.open")
            }.frame(height: 55).padding(.horizontal, 15)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func summary(_ node: Node, caption: String?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let caption { Text(caption).font(.caption.weight(.medium)).foregroundStyle(Ink.accent) }
            Text(verbatim: node.name).font(.system(size: 15, weight: .semibold)).lineLimit(2)
                .help(node.name)
            Text(verbatim: node.model).font(.caption).foregroundStyle(Ink.muted).lineLimit(2)
            Text(verbatim: "\(node.count) 轮 · " + (node.archived ? "已归档 · " : "") + node.status)
                .font(.caption).foregroundStyle(node.failed ? Ink.red : Ink.muted)
            if let round = node.parent, let parent = tree.nodes[round.sid] {
                Button { jump(round) } label: {
                    Label {
                        Text(verbatim: "\(parent.name) · \(round.label)").lineLimit(2).multilineTextAlignment(.leading)
                    } icon: { Image(systemName: "arrow.turn.up.left") }
                }.buttonStyle(.plain).font(.caption).foregroundStyle(Ink.accent)
                    .accessibilityIdentifier(node.id == selection ? "tree.origin" : "tree.baseline.origin")
                    .help("回到「\(parent.name)」\(round.label)")
            }
            if !node.prompt.isEmpty {
                Text(verbatim: node.prompt).lineLimit(3).foregroundStyle(Ink.muted).help(node.prompt)
            }
            heading("最近回答", node.answerRound)
            if node.conclusion.isEmpty {
                Text("暂无已结束的文字回答").foregroundStyle(Ink.muted)
            } else {
                Text(verbatim: node.conclusion).lineSpacing(2).lineLimit(8).textSelection(.enabled)
                    .help(node.conclusion)
            }
            heading("最近验收", node.checkRound)
            if node.checks.isEmpty {
                Text("暂无验收记录").foregroundStyle(Ink.muted)
            } else {
                ForEach(node.checks) { check in
                    VStack(alignment: .leading, spacing: 3) {
                        if let name = check.workflowName, !name.isEmpty {
                            Text(verbatim: name).fontWeight(.medium).lineLimit(2).help(name)
                        }
                        Text(verbatim: check.checkTitle + (check.exitCode.map { " · 退出码 \($0)" } ?? ""))
                            .foregroundStyle(check.passedCheck ? Ink.green : check.state == "running" ? Ink.amber : Ink.red)
                        Text(verbatim: check.command).font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Ink.muted).lineLimit(2).help(check.command).textSelection(.enabled)
                    }
                }
            }
        }
        .font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func heading(_ title: String, _ round: Round?) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: title).font(.system(size: 12, weight: .semibold))
            if let round {
                Button("第 \(round.number) 轮 ↗") { jump(round) }
                    .font(.caption).buttonStyle(.plain).foregroundStyle(Ink.accent)
                    .help("回到\(round.label)")
            }
        }.padding(.top, 4)
    }

    private func files(_ node: Node) -> some View {
        LazyVStack(alignment: .leading, spacing: 7) {
            heading("最近变更 · \(node.files.count) 个文件", node.fileRound)
            if let status = node.fileStatus { Text(verbatim: status).foregroundStyle(Ink.muted) }
            ForEach(node.files.indices, id: \.self) { index in
                let file = node.files[index]
                HStack {
                    Text(verbatim: file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                    Spacer(minLength: 4)
                    change(file, round: node.fileRound)
                }
            }
        }.font(.system(size: 12))
    }

    private func comparison(_ a: Node, _ b: Node) -> some View {
        let rows = ConversationTree.compare(a, b)
        return LazyVStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("最近变更").bold()
                Spacer()
                heading("A", a.fileRound).frame(width: 111)
                heading("B", b.fileRound).frame(width: 111)
            }
            if a.fileStatus != nil || b.fileStatus != nil {
                HStack(spacing: 6) {
                    Spacer()
                    Text(verbatim: a.fileStatus ?? "—").frame(width: 111)
                    Text(verbatim: b.fileStatus ?? "—").frame(width: 111)
                }.font(.caption).foregroundStyle(Ink.muted)
            }
            if rows.isEmpty { Text("两条对话都没有文件变更记录").foregroundStyle(Ink.muted) }
            ForEach(rows) { row in
                HStack(spacing: 6) {
                    Text(verbatim: row.path).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading).help(row.path)
                    change(row.left, round: a.fileRound).frame(width: 111)
                    change(row.right, round: b.fileRound).frame(width: 111)
                }
            }
        }.font(.system(size: 12))
    }

    @ViewBuilder private func change(_ file: Change?, round: Round?) -> some View {
        if let file, let round {
            Button { jump(round, path: file.path) } label: {
                HStack(spacing: 4) {
                    Text(file.label)
                    if file.binary {
                        Text("二进制")
                    } else {
                        Text("+\(file.plus)").foregroundStyle(Ink.green)
                        Text("−\(file.minus)").foregroundStyle(Ink.red)
                    }
                }.font(.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            }.buttonStyle(.plain).help("查看「\(file.path)」第 \(round.number) 轮的差异")
        } else {
            Text("—").foregroundStyle(Ink.hint).accessibilityLabel("没有这个文件的变更")
        }
    }

    private func fold(_ id: String, rows: [ConversationTree.Row]) {
        if collapsed.remove(id) != nil { return }
        collapsed.insert(id)
        if let selection, let here = rows.firstIndex(where: { $0.id == id }),
            rows.dropFirst(here + 1).prefix(while: { $0.depth > rows[here].depth }).contains(where: { $0.id == selection })
        {
            self.selection = id
        }
    }

    private func locate(_ id: String?) {
        guard let id = id.flatMap({ tree.nodes[$0]?.id }) ?? tree.roots.first else { return }
        query = ""
        selection = id
        var ancestor = tree.nodes[id]?.parent
        while let parent = ancestor {
            collapsed.remove(parent.sid)
            ancestor = tree.nodes[parent.sid]?.parent
        }
        locateRequest += 1
    }

    private func compare() {
        guard let selected else { return }
        baseline = selected.id
        let parent = selected.parent.flatMap { tree.nodes[$0.sid] }
        let siblings = parent?.children.filter { $0 != selected.id } ?? []
        let sameRound = siblings.first { tree.nodes[$0]?.parent?.id == selected.parent?.id }
        let nearby = sameRound ?? siblings.first ?? selected.children.first ?? parent?.id
        locate(nearby ?? tree.roots.first { $0 != selected.id })
    }

    private func cancel() {
        if !query.isEmpty { query = "" } else { dismiss() }
    }

    private func open(_ node: Node) {
        guard ws.conversation(node.id)?.pid == project.id else { return }
        dismiss()
        ws.select(node.id)
    }

    private func jump(_ round: Round, path: String? = nil) {
        guard ws.conversation(round.sid)?.pid == project.id else { return }
        let source = SessionReference(sid: round.sid, kind: path == nil ? "reply" : "change",
                                      title: round.question, jid: round.id, path: path)
        if ws.showSessionReference(source) { dismiss() }
    }

    private func branch(_ round: Round) {
        if ws.branchConversation(sid: round.sid, jid: round.id, projectID: project.id) {
            dismiss()
        } else {
            ws.tell("这轮已不可用，请重新选择分支起点。")
        }
    }
}

private struct TreeNodeRow: View {
    let node: ConversationTree.Node
    let row: ConversationTree.Row
    let selected, active, pinned, folded, searching: Bool
    let select, fold: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if !row.guides.isEmpty {
                Canvas { canvas, size in
                    var lines = Path()
                    for (i, more) in row.guides.enumerated() {
                        let x = CGFloat(i) * 14 + 10
                        let end = i == row.guides.count - 1
                        if more || end {
                            lines.move(to: CGPoint(x: x, y: 0))
                            lines.addLine(to: CGPoint(x: x, y: more ? size.height : size.height / 2))
                        }
                        if end {
                            lines.move(to: CGPoint(x: x, y: size.height / 2))
                            lines.addLine(to: CGPoint(x: size.width + 4, y: size.height / 2))
                        }
                    }
                    canvas.stroke(lines, with: .color(Ink.rim), lineWidth: 1.3)
                }.frame(width: CGFloat(row.guides.count) * 14)
            }
            if !node.children.isEmpty && !searching {
                IconAction(folded ? "chevron.right" : "chevron.down", folded ? "展开分支" : "收起分支",
                           size: 10, length: 20, action: fold)
            } else {
                Image(systemName: node.parent == nil ? "bubble.left" : "circle.fill")
                    .font(.system(size: node.parent == nil ? 11 : 6)).frame(width: 20)
                    .foregroundStyle(active || row.matched ? Ink.accent : Ink.hint)
            }
            Button(action: select) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(verbatim: node.name).font(.system(size: 13, weight: selected || row.matched ? .semibold : .regular))
                            .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        if active { Text("当前").foregroundStyle(Ink.accent).fixedSize() }
                        if pinned { Text("A").bold().foregroundStyle(Ink.accent).fixedSize() }
                    }
                    HStack(spacing: 4) {
                        if let origin = node.parent {
                            Text("从第 \(origin.number) 轮").fixedSize()
                        } else {
                            Text("\(node.count) 轮")
                        }
                        Text("·")
                        Text(verbatim: node.archived ? "已归档" : node.status)
                            .foregroundStyle(node.failed ? Ink.red : Ink.muted).lineLimit(1)
                    }.foregroundStyle(Ink.muted)
                }
                .font(.system(size: 11)).padding(.horizontal, 6).frame(height: 47)
            }
            .buttonStyle(HoverStyle(chosen: selected))
            .accessibilityIdentifier("tree.node." + node.id)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue("第 \(row.depth + 1) 层，\(node.status)")
            .help(node.name + (node.parent.map { "\n从" + $0.label + " 分支" } ?? ""))
        }.frame(height: 47)
    }
}

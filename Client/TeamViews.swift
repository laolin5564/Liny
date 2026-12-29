import SwiftUI

struct PhoneShortcut: View {
    @ObservedObject var phone: PhoneLink
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "iphone").frame(width: 17)
                Text("手机控制")
                Spacer(minLength: 4)
                if phone.online { StatusDot(color: Ink.green, size: 6) }
                Text(phone.label).font(.system(size: 11)).foregroundStyle(Ink.muted).lineLimit(1)
            }.padding(.horizontal, 10).frame(height: 33)
        }.buttonStyle(HoverStyle()).help("配对手机，管理已连接设备  ⇧⌘M")
    }
}

struct ConversationTabs: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.workspacePanel) private var panel

    private struct Selection: Equatable {
        let id: String?
        let order: [String]?
        let width: CGFloat
    }

    var body: some View {
        let ws = self.ws
        let tabs = ws.openTabs
        let previous = ws.previousOpenTab
        let selected = ws.library.selected
        let order = ws.library.tabOrder
        let firstID = tabs.first?.id
        let lastID = tabs.last?.id
        let queued = Set(ws.library.pending.lazy.filter { $0.rejection == nil }.map(\.sid))
        let canReopen = ws.library.closedTabs?.reversed().contains { ws.conversation($0)?.archived == false } == true
        HStack(spacing: 5) {
            IconAction("arrow.left.arrow.right", previousHint(previous), size: 12, length: 26) {
                ws.returnToPreviousTab()
            }
            .accessibilityIdentifier("tabs.lastViewed")
            .disabled(previous == nil)
            DividerLine(vertical: true).frame(height: 15)
            GeometryReader { size in
                let width = floor(size.size.width)
                let tabWidth = Self.tabWidth(available: width, count: tabs.count)
                // While all tabs fit, switching or resizing needs no scroll task.
                let overflow = width > 0 && (tabWidth + 3) * CGFloat(tabs.count) + 3 > width
                let target = overflow ? Selection(id: selected, order: order, width: width) : nil
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 3) {
                            ForEach(tabs) { item in
                                ConversationTab(
                                    ws: ws, tab: TabLabel(item, project: ws.project(item.pid)?.name ?? ""),
                                    selected: selected == item.id,
                                    live: queued.contains(item.id) || ws.hasRunningTurn(in: item.id),
                                    first: item.id == firstID, last: item.id == lastID,
                                    canReopen: canReopen
                                ).equatable().frame(width: tabWidth).id(item.id)
                                    .onDrag { paneProvider(item.id) }
                            }
                        }.padding(.horizontal, 3)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .task(id: target) {
                        guard let id = target?.id else { return }
                        // A keyboard repeat can replace the target before the new tab exists.
                        await Task.yield()
                        guard !Task.isCancelled, ws.library.selected == id, ws.library.tabOrder == order else {
                            return
                        }
                        proxy.scrollTo(id)
                    }
                }
            }.frame(height: 31)
            DividerLine(vertical: true).frame(height: 15)
            Button {
                panel.wrappedValue = .conversations
            } label: {
                HStack(spacing: 5) {
                    Text("\(tabs.count)").monospacedDigit()
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }.font(.system(size: 12, weight: .medium)).padding(.horizontal, 7)
                    .frame(height: 27).foregroundStyle(Ink.muted)
            }.buttonStyle(HoverStyle()).help("切换对话与草稿  ⌥⌘K")
                .accessibilityLabel("切换对话与草稿，已打开 \(tabs.count) 个标签")
            IconAction("plus", "在当前项目新开对话", size: 12, length: 26) {
                ws.newConversation(force: true)
            }
        }.padding(.horizontal, 10).padding(.vertical, 4).background(Ink.side)
    }

    // Stable hit targets while a draft becomes a title, or a background task finishes.
    static func tabWidth(available: CGFloat, count: Int) -> CGFloat {
        let slots = CGFloat(max(1, count))
        return max(138, min(206, floor((available - 6 - 3 * (slots - 1)) / slots)))
    }

    private func previousHint(_ item: Conversation?) -> String {
        guard let item else { return "切回上次查看的标签  ⌥⌘J" }
        let tab = TabLabel(item, project: ws.project(item.pid)?.name ?? "")
        return "切回「\(tab.title)」  ⌥⌘J\n" + tab.project
    }
}

// Capture only fields displayed in the strip. A streaming delta or a keystroke
// after the first line does not need to rebuild every visible menu and button.
struct TabLabel: Equatable {
    let id: String
    let title: String
    let project: String
    let agent: String
    let pinned: Bool
    let unread: Bool
    let hasDraft: Bool
    let usesDraft: Bool

    init(_ item: Conversation, project: String) {
        id = item.id
        self.project = project
        agent = item.options.agent
        pinned = item.pinned
        unread = item.unread
        let draft = item.draft
        let hasText = draft.text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
        usesDraft = item.label.isEmpty && hasText
        let preview = usesDraft ? String(String(draft.text.prefix(54)).trimmed.prefix { !$0.isNewline }) : ""
        title = preview.isEmpty ? item.title : preview
        hasDraft = hasText || !draft.attachments.isEmpty || draft.members?.isEmpty == false || draft.needsSeparateTurn
    }
}

private struct ConversationTab: View, Equatable {
    let ws: Workspace
    let tab: TabLabel
    let selected: Bool
    let live: Bool
    let first: Bool
    let last: Bool
    let canReopen: Bool
    @State private var hover = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.tab == rhs.tab && lhs.selected == rhs.selected && lhs.live == rhs.live
            && lhs.first == rhs.first && lhs.last == rhs.last && lhs.canReopen == rhs.canReopen
    }

    private var hint: String {
        let parts = [
            tab.project, tab.title, live ? "进行中" : "", tab.unread ? "未读" : "",
            tab.hasDraft ? "有草稿" : "", tab.pinned ? "已置顶" : "",
        ]
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        let hint = self.hint
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        HStack(spacing: 2) {
            Button {
                if ws.library.selected == tab.id { NotificationCenter.default.post(name: .linyShowChat, object:nil); ws.focusID += 1 } else { ws.select(tab.id) }
            } label: {
                HStack(spacing: 6) {
                    Group {
                        if live { Waiting(size: 12) } else { AgentGlyph(id: tab.agent, size: 12) }
                    }.frame(width: 15)
                    Text(tab.title).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                        .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                    if tab.unread { StatusDot(color: Ink.accent, size: 6) }
                    if tab.hasDraft {
                        Image(systemName: "pencil").font(.system(size: 11)).foregroundStyle(Ink.accent)
                    }
                }.foregroundStyle(selected ? Ink.text : Ink.muted).padding(.leading, 9)
                    .frame(height: 30).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(hint)
                .accessibilityAddTraits(selected ? .isSelected : [])
            IconAction("xmark", "关闭此标签，保留对话与草稿", size: 9, length: 22) { ws.closeTab(tab.id) }
                .opacity(hover || selected ? 1 : 0.58)
        }.padding(.trailing, 3)
            .background(selected ? Ink.input : hover ? Ink.hover : .clear, in: shape)
            .overlay {
                if selected {
                    shape.strokeBorder(Ink.accent.opacity(0.24), lineWidth: 1).allowsHitTesting(false)
                }
            }
            // Kept apart from the border: sharing one overlay centers the bar over the title.
            .overlay(alignment: .bottom) {
                if selected {
                    Capsule().fill(Ink.accent).frame(width: 32, height: 2).allowsHitTesting(false)
                }
            }
            .onHover { hover = $0 }.help(hint)
            .contextMenu {
                Button("重新命名") { ws.renameID = tab.id }
                if tab.usesDraft {
                    Button("复制草稿") { if let row = ws.conversation(tab.id) { ws.copy(row.draft.text) } }
                } else {
                    Button("复制对话标题") { ws.copy(tab.title) }
                }
                Button(tab.pinned ? "取消置顶" : "置顶对话") { ws.togglePin(tab.id) }
                Divider()
                Button("向左移动标签") { ws.moveTab(tab.id, by: -1) }.disabled(first)
                Button("向右移动标签") { ws.moveTab(tab.id, by: 1) }.disabled(last)
                Divider()
                Button("关闭标签") { ws.closeTab(tab.id) }
                Button("关闭其他标签") { ws.closeNeighbors(of: tab.id, rightOnly: false) }
                Button("关闭右侧标签") { ws.closeNeighbors(of: tab.id, rightOnly: true) }.disabled(last)
                Button("恢复刚关闭的标签") { ws.reopenTab() }.disabled(!canReopen)
                Divider()
                Button("删除对话", role: .destructive) { ws.deleteConversation(tab.id) }
            }
    }
}

@MainActor extension Workspace {
    // A member can have retries and ordinary follow-ups in the same session.
    // Open the selected attempt even if a newer response has arrived meanwhile.
    fileprivate func openTeamResult(_ sid: String, id: String, reply: Bool = false) {
        if focusedGroupSheet != nil { focusedGroupSheet = nil }
        if library.selected == sid { NotificationCenter.default.post(name: .linyShowChat, object: nil) }
        select(sid)
        guard library.selected == sid else { return }
        revealTurnID = id
        if reply, let step = indexedTurn(id, in: sid)?.transcriptLastReply {
            revealContent = (id, step)
        }
    }
}

extension GroupMember {
    fileprivate var responseLabel: String? {
        if turn?.pendingApproval != nil { return "待批准" }
        if turn?.needsReply == true { return "待回答" }
        return nil
    }

    fileprivate var hasProblem: Bool {
        !issue.isEmpty || pending?.rejection != nil || turn?.failure == true || turn?.phase == "cancelled"
            || turn?.phase == "offline" || turn?.conflicts.isEmpty == false
    }

    fileprivate var resultStatus: String {
        if let responseLabel { return responseLabel }
        guard let turn else { return status }
        if turn.recoverable == true && turn.phase == "error" { return "待收取" }
        if turn.phase == "done" && !turn.error.isEmpty { return "执行出错" }
        if turn.phase == "run", let step = turn.blocks.last, step.kind == "tool", step.state == "busy" {
            let tool = step.label(for: turn.agent)
            if !tool.isEmpty { return "进行中 · " + tool }
        }
        if turn.done && (hasProblem || InboxIndex.reviewAlreadyMatched(turn)) { return InboxIndex.reason(turn) }
        return status
    }
}

struct TeamStrip: View {
    @EnvironmentObject var ws: Workspace
    let group: GroupSelection
    var body: some View {
        let members = ws.groupMembers(group)
        let competition = members.first?.flow == .competition
        let expanded = ws.library.expandedTeamPlans?.contains(group.groupID) == true
        HStack(spacing: 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(members) { entry in
                        let unread = ws.conversation(entry.sid)?.unread == true
                        let status = entry.resultStatus
                        Button {
                            if entry.responseLabel != nil || entry.pending?.rejection != nil {
                                ws.openTeamResult(entry.sid, id: entry.id)
                            } else {
                                ws.select(entry.sid)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                AgentGlyph(id: entry.agent, size: 12)
                                Text(entry.tabLabel(in: members))
                                    .font(.system(size: 12, weight: unread ? .semibold : .medium)).lineLimit(1)
                                if let label = entry.responseLabel {
                                    Text(label)
                                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.amber)
                                } else if competition, let check = entry.turn?.verifications?.last {
                                    if check.state == "running" { Waiting(size: 10) }
                                    let baseline = entry.turn?.files.isEmpty == true && check.passedCheck
                                    Text(baseline ? "基线通过" : check.checkTitle)
                                        .font(.system(size: 11)).foregroundStyle(check.checkColor)
                                } else if entry.hasProblem {
                                    Text(status).font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.red)
                                } else if entry.turn?.phase == "waiting" {
                                    Image(systemName: "clock").font(.system(size: 10)).foregroundStyle(Ink.muted)
                                } else if entry.waiting {
                                    Waiting(size: 10)
                                } else {
                                    let color = entry.warning ? Ink.amber : unread ? Ink.accent : Ink.green
                                    StatusDot(color: color, size: 6)
                                }
                            }.padding(.horizontal, 7).frame(height: 25)
                        }.buttonStyle(HoverStyle(chosen: ws.library.selected == entry.sid))
                            .accessibilityAddTraits(ws.library.selected == entry.sid ? .isSelected : [])
                            .accessibilityValue(status)
                            .help(
                                (entry.turn?.inboxModel ?? entry.name) + " · " + status
                                    + (unread ? " · 未读" : "") + (entry.issue.isEmpty ? "" : "\n" + entry.issue))
                    }
                }
            }
            Button {
                var plans = ws.library.expandedTeamPlans ?? []
                if expanded { plans.remove(group.groupID) } else { plans.insert(group.groupID) }
                ws.library.expandedTeamPlans = plans
            } label: {
                Label("执行计划", systemImage: expanded ? "chevron.up" : "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12, weight: .medium))
            }.buttonStyle(.plain).foregroundStyle(expanded ? Ink.accent : Ink.text)
                .accessibilityIdentifier("team.plan.toggle")
            Button {
                ws.focusedGroupSheet = group
            } label: {
                Label(competition ? "竞赛结果" : "对照本组", systemImage: competition ? "trophy" : "rectangle.split.2x1")
                    .font(.system(size: 12, weight: .medium))
            }.buttonStyle(.plain).foregroundStyle(Ink.accent)
        }.padding(.horizontal, 14).frame(height: 37)
        if expanded {
            ExecutionMap(group: group, nodes: ExecutionNode.plan(members) { ws.groupJobIDs(group.groupID, in: $0) })
        }
        DividerLine()
    }
}

struct TransferMenu: View {
    @EnvironmentObject var ws: Workspace
    let turn: Turn
    var body: some View {
        Menu {
            TransferTargets(turns: [turn])
        } label: {
            Image(systemName: "arrowshape.turn.up.right").font(.system(size: 12)).frame(width: 23, height: 23)
        }.compactMenu().disabled(ws.enabledIDs.isEmpty)
            .help("将任务和回复放入另一位成员的新对话草稿").accessibilityLabel("交接任务")
    }
}

struct TransferTargets: View {
    @EnvironmentObject var ws: Workspace
    let turns: [Turn]
    var group: GroupSelection? = nil
    var body: some View {
        ForEach(ws.agents) { a in
            Button(a.title) { ws.forwardResults(turns, to: ws.preset(a.id, previous: ws.options), in: group) }
        }
        if !ws.enabledBots.isEmpty {
            Divider()
            ForEach(ws.enabledBots) { b in
                Button(b.name + " · " + AgentInfo.short(b.options.agent)) {
                    ws.forwardResults(turns, to: ws.botOptions(b), in: group)
                }
            }
        }
    }
}

struct TeamResults: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    let group: GroupSelection
    @State private var showingUsage = false
    @State private var lastProblem: String?
    var body: some View {
        let members = ws.groupMembers(group)
        if members.first?.flow == .competition {
            CompetitionView(group: group, members: members)
        } else {
            results(members)
        }
    }

    private func results(_ members: [GroupMember]) -> some View {
        let turns = members.compactMap(\.turn)
        let finished = turns.filter(\.done)
        let awaiting = members.filter { $0.responseLabel != nil }
        let problems = members.filter(\.hasProblem)
        let lead = members.first { $0.turn?.isTeamSummary == true }
        let versions = Set(turns.compactMap(\.teamSnapshot).filter { !$0.isEmpty })
        let size = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1180, height: 800)
        let visible = CGFloat(max(2, min(4, members.count)))
        let width = min(size.width - 96, 42 + visible * 332 + (visible - 1) * 12)
        let column = max(282, floor((width - 42 - (visible - 1) * 12) / visible))
        return ScrollViewReader { reader in
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text(members.compactMap(\.flow).first?.title ?? "对照本组").font(.system(size: 19, weight: .semibold))
                    Text("\(finished.count) / \(members.count) 已结束").font(.system(size: 12)).foregroundStyle(Ink.muted)
                    Spacer()
                    Button("用量与耗时") { showingUsage.toggle() }
                        .buttonStyle(SoftStyle()).disabled(turns.isEmpty)
                        .popover(isPresented: $showingUsage) { TeamUsageDetails(attempts: ws.teamAttempts(group)) }
                    if let lead {
                        Button(lead.turn?.done == true ? "查看汇总" : "打开汇总任务") {
                            ws.openTeamResult(lead.sid, id: lead.id, reply: lead.responseLabel == nil)
                        }.buttonStyle(SoftStyle())
                    }
                    Menu("手动交接…") { TransferTargets(turns: finished, group: group) }
                        .disabled(finished.isEmpty || ws.enabledIDs.isEmpty).fixedSize().help("把已结束的任务整理成新草稿")
                    Button("完成") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                }
                HStack(spacing: 12) {
                    if let pending = awaiting.first {
                        Button {
                            ws.openTeamResult(pending.sid, id: pending.id)
                        } label: {
                            Label("\(awaiting.count) 位待处理", systemImage: "bubble.left")
                        }.buttonStyle(.plain).foregroundStyle(Ink.amber).fixedSize()
                            .help("打开" + pending.tabLabel(in: members) + "的待处理任务")
                    }
                    if !problems.isEmpty {
                        let index = problems.firstIndex { $0.sid == lastProblem }
                        let next = problems[((index ?? -1) + 1) % problems.count]
                        Button {
                            lastProblem = next.sid
                            reader.scrollTo(next.sid, anchor: .center)
                        } label: {
                            Label("\(problems.count) 项异常", systemImage: "exclamationmark.circle")
                        }.buttonStyle(.plain).foregroundStyle(Ink.red).fixedSize()
                            .help("定位到" + next.tabLabel(in: members) + "，再次点击查看下一项")
                            .accessibilityIdentifier("team.nextProblem")
                    }
                    if let prompt = turns.first?.prompt ?? members.first?.pending?.prompt, !prompt.isEmpty {
                        Text(verbatim: prompt).font(.system(size: 13)).foregroundStyle(Ink.muted)
                            .lineLimit(2).textSelection(.enabled)
                    }
                }.font(.system(size: 12, weight: .medium))
                if versions.count > 1 {
                    Label("成员开始时的项目内容不同。核对改动时，请对照各列的版本编号。", systemImage: "square.stack.3d.up")
                        .font(.system(size: 12)).foregroundStyle(Ink.amber)
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(members, id: \.sid) { item in
                            let related = item.turn?.done == true && item.turn?.teamInputs?.isEmpty == false
                            ResultColumn(
                                ws: ws, group: group, item: item, name: item.tabLabel(in: members),
                                focused: item.hasProblem && lastProblem == item.sid,
                                revision: item.turn.flatMap { ws.turnRevision($0) },
                                relatedRevision: related ? ws.searchRevision : nil,
                                local: ws.localOps[item.id], source: AgentCapabilities.lookup(item.agent)
                            ).equatable().frame(width: column).id(item.sid)
                        }
                    }.padding(1)
                }
            }.padding(20).frame(width: width, height: min(528, size.height - 70)).background(Ink.canvas)
        }
    }
}

struct TeamUsageDetails: View {
    @EnvironmentObject private var ws: Workspace
    let attempts: [Turn]

    var body: some View {
        let summary = TeamUsageSummary(attempts)
        let counts =
            "\(attempts.count) 次任务记录"
            + (summary.replies > 0 ? " · \(summary.replies) 次答复后继续" : "")
            + (summary.retries > 0 ? " · \(summary.retries) 次重跑" : "")
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本组用量").font(.system(size: 16, weight: .semibold))
                Spacer()
                Text(counts).font(.callout).foregroundStyle(Ink.muted)
            }
            ScrollView {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let now = context.date.timeIntervalSince1970
                    VStack(alignment: .leading, spacing: 10) {
                        Text(summary.elapsed(at: now).map { "本组用时 " + Turn.timeLabel($0) } ?? "本组用时记录不全")
                            .monospacedDigit().font(.callout).foregroundStyle(Ink.muted)
                        ForEach(attempts) { turn in
                            if turn.id != attempts.first?.id { DividerLine() }
                            row(turn, now: now)
                        }
                    }
                }
            }.frame(height: min(346, 26 + CGFloat(attempts.count) * 79))
            Text("并行时段只计一次，任务间的空档不计。启动前含排队、等待前序和准备，启动后含执行和收取结果。用量按平台分列，— 表示未记录或为零。")
                .font(.system(size: 11)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
        }.padding(18).frame(width: 456).background(Ink.canvas)
    }

    private func row(_ turn: Turn, now: TimeInterval) -> some View {
        var totals = UsageTotals()
        totals.add(turn)
        let known = totals.reported > 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text([turn.teamStage, turn.inboxModel].compactMap { $0 }.joined(separator: " · "))
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(turn.title).lineLimit(1).foregroundStyle(turn.failure ? Ink.red : Ink.muted)
                Button("打开原记录") {
                    ws.openTeamResult(turn.sid, id: turn.id, reply: true)
                }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                    .help(turn.assignment?.isEmpty == false ? turn.assignment ?? "" : "定位到本次任务的原始答复")
                    .accessibilityIdentifier("team.attempt." + turn.id)
            }
            Text(TeamUsageSummary.timing(turn, at: now)).monospacedDigit().foregroundStyle(Ink.muted)
            if known {
                HStack(spacing: 14) {
                    stat(.input, totals)
                    stat(.output, totals)
                    stat(.read, totals)
                    stat(.write, totals)
                }.monospacedDigit().foregroundStyle(Ink.muted)
            } else {
                Text(turn.done ? (turn.accepted > 0 ? "未上报用量" : "未收到执行回执") : "等待用量数据")
                    .foregroundStyle(Ink.muted)
            }
        }.font(.system(size: 12)).textSelection(.enabled)
    }

    private func stat(_ metric: UsageMetric, _ totals: UsageTotals) -> some View {
        Text(metric.rawValue + " " + metric.display(totals))
            .help(metric.description(totals)).accessibilityLabel(metric.description(totals))
    }
}

// A sibling's stream must not join every answer or recalculate independent
// retries. Finished steps with inputs still observe changes to earlier attempts.
private struct ResultColumn: View, Equatable {
    let ws: Workspace
    let group: GroupSelection
    let item: GroupMember
    let name: String
    let focused: Bool
    let revision, relatedRevision: UInt64?
    let local: String?
    let source: AgentCapabilities

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.group == rhs.group && lhs.item.sid == rhs.item.sid && lhs.item.id == rhs.item.id
            && lhs.revision == rhs.revision && lhs.relatedRevision == rhs.relatedRevision
            && lhs.name == rhs.name && lhs.focused == rhs.focused && lhs.local == rhs.local && lhs.source == rhs.source
            && (lhs.revision != nil || (lhs.item.turn == rhs.item.turn && lhs.item.pending == rhs.item.pending))
    }

    var body: some View {
        let turn = item.turn
        let status = local.map { $0 == "undo" ? "正在撤回" : "正在合并" } ?? item.resultStatus
        let retry = local == nil ? turn.flatMap { ws.teamRetryLabel($0) } : nil
        let text = turn?.answer ?? ""
        let answer = text.contains { !$0.isWhitespace } ? text : ""
        let warning = item.warning || item.responseLabel != nil
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                AgentGlyph(id: item.agent)
                Text(name).lineLimit(1).truncationMode(.middle).font(.system(size: 14, weight: .semibold)).help(name)
                Spacer(minLength: 0)
                if item.responseLabel != nil {
                    Image(systemName: "bubble.left").foregroundStyle(Ink.amber)
                } else if turn?.phase == "waiting" {
                    Image(systemName: "clock").foregroundStyle(Ink.muted)
                } else if item.waiting || local != nil {
                    Waiting(size: 11)
                }
                Text(status).lineLimit(1).font(.system(size: 11))
                    .foregroundStyle(item.hasProblem ? Ink.red : warning ? Ink.amber : Ink.muted)
                    .help(status)
            }
            if let turn {
                HStack(spacing: 5) {
                    Text(turn.shortModel).lineLimit(1).truncationMode(.middle)
                    Text("· " + turn.location).fixedSize()
                    Spacer()
                    if let digest = turn.teamSnapshot, !digest.isEmpty {
                        Text(digest.prefix(8)).fontDesign(.monospaced).help("开始执行时的项目内容版本")
                    }
                }.font(.system(size: 11)).foregroundStyle(Ink.muted)
            }
            DividerLine()
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    if !item.issue.isEmpty { issue(item.issue) }
                    if let turn {
                        if !turn.mergeError.isEmpty && turn.mergeError != item.issue { issue(turn.mergeError) }
                        if item.responseLabel != nil,
                            let question = turn.pendingApproval?.title
                                ?? turn.questions?.first(where: \.pending)?.question
                        {
                            Label(question, systemImage: "bubble.left").foregroundStyle(Ink.amber)
                        }
                        if retry == nil, turn.teamInputs?.isEmpty == false, let hint = ws.teamRetryHint(turn) {
                            Label(hint, systemImage: "arrow.triangle.branch").font(.callout).foregroundStyle(Ink.amber)
                        }
                        if let notice = turn.teamNotice {
                            Label(notice, systemImage: "exclamationmark.circle").foregroundStyle(Ink.amber)
                        }
                    }
                    if let role = item.assignment, !role.isEmpty {
                        Label(role, systemImage: "person.2").font(.callout).foregroundStyle(Ink.muted)
                    }
                    if !answer.isEmpty {
                        MessageMarkdown(text: answer, streaming: item.waiting).equatable()
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        originalReplies(status)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }.id(item.id)
            if let turn, !turn.files.isEmpty { files(turn) }
            HStack(spacing: 5) {
                if local == nil { operation(retry: retry) }
                Spacer(minLength: 0)
                if !answer.isEmpty {
                    IconAction("doc.on.doc", "复制原始答复", size: 12) { ws.copy(answer) }
                }
                Button(item.responseLabel != nil ? "去处理" : answer.isEmpty ? "打开任务" : "查看原答") {
                    ws.openTeamResult(item.sid, id: item.id, reply: item.responseLabel == nil)
                }.buttonStyle(SoftStyle()).accessibilityIdentifier("team.open." + item.id)
            }
        }.padding(13).background(Ink.input, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(focused ? Ink.red : Ink.line).allowsHitTesting(false))
    }

    // A step may have delivered a consultation or a member answer without
    // any text from its host. Keep each source separate from the host reply.
    @ViewBuilder private func originalReplies(_ status: String) -> some View {
        let replies =
            item.turn?.blocks.filter {
                ($0.kind == "consult" || $0.kind == "subagent") && $0.state == "ok" && !$0.detail.isEmpty
            } ?? []
        if replies.isEmpty && item.issue.isEmpty { Text(status).foregroundStyle(Ink.muted) }
        ForEach(replies) { step in
            HStack {
                let author = step.kind == "consult" ? "ChatGPT" : step.provider.map(AgentInfo.short) ?? "协作成员"
                Text(step.name.isEmpty ? author : author + " · " + step.name).font(.callout).foregroundStyle(Ink.muted)
                Spacer()
                IconAction("doc.on.doc", "复制这份原答", size: 12) { ws.copy(step.detail) }
            }
            MessageMarkdown(text: step.detail).equatable().fixedSize(horizontal: false, vertical: true)
        }
    }

    private func issue(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Text(verbatim: text).foregroundStyle(Ink.red).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            IconAction("doc.on.doc", "复制错误信息", size: 12, length: 21) { ws.copy(text) }
        }
    }

    @ViewBuilder private func operation(retry: String?) -> some View {
        if let pending = item.pending, pending.rejection != nil {
            Button("重试发送") {
                ws.retryTeamSubmission(pending, in: group)
            }.buttonStyle(SoftStyle()).accessibilityIdentifier("team.resend." + pending.id)
        } else if let turn = item.turn {
            RevisionButton(turn: turn)
            if turn.phase == "error", turn.recoverable == true {
                Button("继续收取原任务") { ws.command("recover", turn) }
                    .buttonStyle(SoftStyle()).accessibilityIdentifier("team.recover." + turn.id)
            } else if turn.canCancel {
                Button("停止") { ws.command("cancel", turn) }.buttonStyle(SoftStyle())
            } else if let retry {
                Button(retry) {
                    ws.retryTeam(turn, in: group)
                }.buttonStyle(SoftStyle()).accessibilityIdentifier("team.retry." + turn.id)
            }
        }
    }

    private func files(_ turn: Turn) -> some View {
        HStack(spacing: 6) {
            Button {
                inspect(turn)
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("\(turn.files.count) 个文件")
                        ChangeCount(plus: turn.totalPlus, minus: turn.totalMinus)
                    }.fixedSize()
                    Text("查看差异")
                }
            }.buttonStyle(.plain).foregroundStyle(Ink.accent).help("查看文件差异，合并或撤回")
            Spacer(minLength: 0)
            if !turn.written.isEmpty {
                Menu("已写回 \(turn.written.count) 个") {
                    ForEach(turn.written, id: \.self) { path in
                        Button(path) { inspect(turn, path: path) }
                    }
                }.fixedSize().help("选择已写回本机的文件查看差异")
            }
        }.font(.system(size: 12))
    }

    private func inspect(_ turn: Turn, path: String? = nil) {
        ws.openTeamResult(turn.sid, id: turn.id)
        guard ws.library.selected == turn.sid else { return }
        ws.inspect(turn, path: path)
    }
}

struct TeamComposer: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) var dismiss
    @State var team: TeamDraft
    @State private var problem = ""
    @FocusState private var writing: Bool

    private var startHint: String? {
        let recipients = team.recipients
        guard recipients.count >= team.flow.minimumCount else { return team.flow.minimumMessage }
        if team.flow.hasLead && team.lead == nil { return "请选择汇总人。" }
        if let index = recipients.firstIndex(where: { !ws.teamMemberAvailable($0) }) {
            let role = team.flow.hasLead && index == team.members.count ? "汇总人" : "第 \(index + 1) 位成员"
            return "\(role)已停用或 Bot 配置已变更。点名称更换。"
        }
        if ws.processing > 0 { return "正在载入 \(ws.processing) 个附件…" }
        if team.original.attachments.isEmpty && team.prompt.trimmed.isEmpty { return "请填写共同任务。" }
        if team.flow == .competition && !TeamFlow.validCheckCommand(team.verificationCommand) {
            return "请填写一条共用的验收命令，或从快捷操作中选择。"
        }
        return nil
    }
    private var startTitle: String {
        switch team.flow {
        case .parallel: return "发给 \(team.members.count) 位成员"
        case .synthesis: return "开始并行与汇总"
        case .relay: return "开始 \(team.members.count) 步接力"
        case .review: return "开始执行与复核"
        case .competition: return "开始竞赛"
        }
    }
    private var flowBinding: Binding<TeamFlow> {
        Binding(
            get: { team.flow },
            set: { value in
                team.flow = value
                problem = ""
                if value.hasLead && team.lead == nil {
                    let first = team.members.first?.options ?? ws.options
                    team.lead = ws.teamLead(for: ws.isEnabled(ws.options.agent) ? ws.options : first)
                }
            })
    }

    var body: some View {
        let hint = startHint
        let message = problem.isEmpty ? (hint ?? footer) : problem
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("多人协作").font(.system(size: 19, weight: .semibold))
                Text(ws.currentProject?.name ?? "自由对话").foregroundStyle(Ink.muted).lineLimit(1)
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button(startTitle) {
                    do { try ws.runTeam(team) } catch { problem = error.localizedDescription }
                }.buttonStyle(SolidStyle()).disabled(hint != nil).opacity(hint == nil ? 1 : 0.48)
                    .keyboardShortcut(.return, modifiers: .command).help(hint ?? "\(startTitle)  ⌘↩")
            }
            ZStack(alignment: .topLeading) {
                if team.prompt.isEmpty {
                    Text("写下大家共同的任务…").foregroundStyle(Ink.hint).padding(.horizontal, 13).padding(.vertical, 8)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $team.prompt).font(.system(size: 14)).scrollContentBackground(.hidden).padding(8)
                    .accessibilityLabel("共同任务").focused($writing)
            }.frame(height: 76).background(Ink.input, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Ink.rim))
            Picker("协作方式", selection: flowBinding) {
                ForEach(TeamFlow.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }.labelsHidden().pickerStyle(.segmented).accessibilityLabel("协作方式")
            Text(team.flow.explanation).font(.system(size: 12)).foregroundStyle(Ink.muted)
            if team.flow == .competition {
                CheckCommandField(command: $team.verificationCommand, project: ws.currentProject?.path)
            }
            HStack(spacing: 8) {
                Text(team.flow == .competition ? "候选方案" : "成员和分工").font(.system(size: 13, weight: .semibold))
                if !team.original.attachments.isEmpty {
                    Text("共享 \(team.original.attachments.count) 个附件").foregroundStyle(Ink.muted)
                }
                Spacer()
                TeamPresetMenu(draft: $team)
                Menu {
                    RecipientChoices { option in
                        var o = option
                        if o.botID == nil && team.flow != .competition && AgentInfo.modes(o.agent).contains(.ask) {
                            o.mode = .ask
                        }
                        team.members.append(Recipient(options: o, slotID: Identity.new()))
                    }
                } label: {
                    Label("添加成员", systemImage: "plus")
                }.fixedSize().disabled(ws.enabledIDs.isEmpty).help("同一智能体可以添加多次，分别指定模型和职责")
            }
            DividerLine()
            memberList
            if team.flow.hasLead, let lead = Binding($team.lead) {
                DividerLine()
                TeamMemberEditor(member: lead, stage: "汇总人")
                    .padding(.horizontal, 2)
            }
            Text(message)
                .font(.system(size: 12)).foregroundStyle(problem.isEmpty ? Ink.muted : Ink.red).lineLimit(2)
                .help(message).textSelection(.enabled)
        }.padding(21).frame(width: 682, height: 600).background(Ink.canvas).tint(Ink.accent)
            .onAppear { writing = true }
            .onChange(of: team.prompt) { problem = "" }
            .onChange(of: team.recipients) { problem = "" }
            .onChange(of: team.verificationCommand) { problem = "" }
            .onChange(of: team.flow) { problem = "" }
    }

    private var memberList: some View {
        let count = team.recipients.count
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 9) {
                    ForEach($team.members) { $member in
                        let key = member.id
                        let index = team.members.firstIndex { $0.id == key } ?? 0
                        TeamMemberEditor(
                            member: $member, stage: team.flow.stage(at: index, count: count),
                            competition: team.flow == .competition,
                            moveUp: index > 0 ? { team.move(key, by: -1) } : nil,
                            moveDown: index + 1 < team.members.count ? { team.move(key, by: 1) } : nil,
                            remove: { team.members.removeAll { $0.id == key } })
                        .id(key)
                        if key != team.members.last?.id { DividerLine() }
                    }
                    if team.members.isEmpty {
                        Text(ws.enabledIDs.isEmpty ? "请先在设置中启用智能体。" : "先添加智能体或 Bot。").foregroundStyle(Ink.hint)
                    }
                }.padding(.top, 3).padding(.horizontal, 2)
            }.scrollBounceBehavior(.basedOnSize)
                .onChange(of: team.members.map(\.id)) { before, after in
                    if after.count == before.count + 1, after.dropLast().elementsEqual(before), let last = after.last {
                        proxy.scrollTo(last, anchor: .bottom)
                    } else if before.count < after.count, let first = after.first {
                        proxy.scrollTo(first, anchor: .top)
                    }
                }
        }
    }

    private var footer: String {
        let total = team.recipients.count
        if team.original.needsSeparateTurn {
            return "本次只共享共同任务和附件。持续目标和对话引用会保留在原草稿中。"
        }
        if team.flow == .competition {
            return "共 \(total) 个独立候选。每份交付在单独副本中运行命令，退出码为 0 即通过。不会自动合并。"
        }
        if team.flow.hasLead {
            return "共 \(total) 项任务，含 1 次汇总。每项都在独立会话和项目副本中执行。"
        }
        return "共 \(total) 项任务，每项使用独立会话和项目副本。可为同一智能体选择多个模型。"
    }
}

private struct RecipientChoices: View {
    @EnvironmentObject var ws: Workspace
    let choose: (Options) -> Void
    var body: some View {
        ForEach(ws.agents) { agent in
            Button(agent.title) { choose(ws.preset(agent.id)) }
        }
        if !ws.enabledBots.isEmpty {
            Divider()
            ForEach(ws.enabledBots) { bot in
                Button(bot.name + " · " + AgentInfo.short(bot.options.agent)) { choose(ws.botOptions(bot)) }
            }
        }
    }
}

private struct TeamMemberEditor: View {
    @EnvironmentObject var ws: Workspace
    @Binding var member: Recipient
    @State private var searchingModels = false
    let stage: String?
    var competition = false
    var moveUp: (() -> Void)?
    var moveDown: (() -> Void)?
    var remove: (() -> Void)?

    var body: some View {
        let info = ws.info(member.options.agent)
        let name = ws.bot(member.options)?.name ?? info.short
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                if let stage {
                    Text(stage).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(remove == nil ? Ink.accent : Ink.muted).fixedSize()
                }
                AgentGlyph(id: info.id, size: 16)
                Menu {
                    RecipientChoices { option in
                        var replacement = option
                        if option.botID == nil {
                            if AgentInfo.modes(option.agent).contains(member.options.mode) {
                                replacement.mode = member.options.mode
                            }
                            replacement.auto = member.options.auto
                        }
                        member.slotID = member.id
                        member.options = replacement
                    }
                } label: {
                    Text(name).lineLimit(1).font(.system(size: 13, weight: .semibold))
                }.menuStyle(.borderlessButton).frame(maxWidth: 116, alignment: .leading)
                    .help("更换智能体或 Bot · " + info.host)
                if !ws.teamMemberAvailable(member) {
                    Text("请更换").foregroundStyle(Ink.amber)
                } else if !info.available && !ws.isChecking(info.id) {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(Ink.amber).help(info.message)
                }
                modelMenu(info)
                Spacer(minLength: 2)
                if !competition && member.options.mode != .ask {
                    Toggle("自动合并", isOn: $member.options.auto).toggleStyle(.checkbox).controlSize(.small).fixedSize()
                }
                Picker(
                    "模式",
                    selection: Binding(
                        get: { competition ? member.candidate.options.mode : member.options.mode },
                        set: { member.options.mode = $0 }
                    )
                ) {
                    ForEach(AgentInfo.modes(member.options.agent).filter { !competition || $0 != .ask }, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }.labelsHidden().frame(width: 80)
                if let remove {
                    Menu {
                        Button("上移") { moveUp?() }.disabled(moveUp == nil)
                        Button("下移") { moveDown?() }.disabled(moveDown == nil)
                        Divider()
                        Button("移除成员", role: .destructive, action: remove)
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 23, height: 23)
                    }.compactMenu().help("调整顺序或移除 " + name).accessibilityLabel("调整顺序或移除 " + name)
                }
            }
            TextField(
                competition ? "指定实现思路（可选）" : "给 " + name + " 单独补充分工（可选）",
                text: $member.assignment, axis: .vertical
            )
            .lineLimit(1...3).textFieldStyle(.roundedBorder).controlSize(.large)
        }
    }

    private func modelMenu(_ info: AgentInfo) -> some View {
        Menu {
            Button(info.id == "claude" ? ws.catalog.defaultTitle : info.autoTitle) {
                member.options.model = ""
                member.options.effort = ws.effort(for: member.options)
            }
            if info.hasLargeDirectory {
                Button("搜索全部 \(info.models.count) 个模型…") { searchingModels = true }
            }
            ForEach(info.menuModels(selected: member.options.model)) { model in
                Button(model.menuTitle(for: info)) {
                    member.options.model = model.id
                    member.options.effort = ws.effort(for: member.options)
                }
            }
            if member.options.agent == "codex" { CodexAccountPicker(choice: $member.options.codexAccount) }
                if ws.offersCodexFast(member.options) {
                Toggle(
                    "快速模式 · 额度消耗更快",
                    isOn: Binding(
                        get: { member.options.codexFast == true }, set: { member.options.codexFast = $0 }))
            }
            if ws.levels(member.options).count > 1 {
                Divider()
                Menu("思考强度") {
                    ForEach(ws.levels(member.options), id: \.self) { level in
                        Button(Options.strength(level)) { member.options.effort = level }
                    }
                }
            }
        } label: {
            Text(ws.modelName(member.options)).lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton).frame(maxWidth: 166).help(ws.modelName(member.options))
        .sheet(isPresented: $searchingModels) {
            ModelSearchSheet(agent: info, selected: member.options.model) { id in
                member.options.model = id
                member.options.effort = ws.effort(for: member.options)
            }
        }
    }
}

/// Wide windows show parallel nodes in columns. The same stages become
/// a single scrollable list in compact windows and on the paired phone.
private struct ExecutionMap: View {
    @EnvironmentObject private var ws: Workspace
    let group: GroupSelection
    let nodes: [ExecutionNode]

    var body: some View {
        let stages = Dictionary(grouping: nodes, by: \.stage)
        let focused = nodes.first { $0.member.sid == ws.library.selected }?.id
        VStack(spacing: 4) {
            HStack {
                Text("\(stages.count) 个阶段 · \(nodes.count) 位成员").foregroundStyle(Ink.muted)
                Spacer()
                Button("导出计划") { export() }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                    .help("导出只读 HTML，可在 Windows、Linux 和手机上打开")
            }.font(.system(size: 11))
            GeometryReader { proxy in
                let compact = proxy.size.width < 525
                ScrollViewReader { scroll in
                    ScrollView(compact ? .vertical : [.horizontal, .vertical]) {
                        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                        layout {
                            ForEach(stages.keys.sorted(), id: \.self) { stage in
                                VStack(alignment: .leading, spacing: 5) {
                                    Text((stage > 1 ? (compact ? "↓ " : "→ ") : "") + "阶段 \(stage)")
                                        .font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.muted)
                                    ForEach(stages[stage] ?? []) { node in
                                        card(node).id(node.id)
                                    }
                                }.frame(width: compact ? max(1, proxy.size.width - 4) : 248)
                            }
                        }.padding(1)
                    }.onChange(of: focused, initial: true) { _, id in
                        if let id { scroll.scrollTo(id, anchor: .center) }
                    }
                }
            }.frame(height: 183)
        }.padding(.horizontal, 14).padding(.bottom, 8)
    }

    @ViewBuilder private func card(_ node: ExecutionNode) -> some View {
        let member = node.member
        let active = ws.library.selected == member.sid
        let files = node.files.joined(separator: "、")
        let target = member.responseLabel ?? (member.waiting ? "打开进度" : "查看与补充")
        VStack(alignment: .leading, spacing: 4) {
            Button {
                ws.openTeamResult(member.sid, id: member.id)
                if member.responseLabel == nil { ws.focusID += 1 }
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        AgentGlyph(id: member.agent, size: 12)
                        Text(node.title).fontWeight(.medium)
                        Spacer(minLength: 3)
                        Text("第 \(node.attempt) 次").foregroundStyle(Ink.muted)
                    }
                    Text(node.host + " · " + member.resultStatus)
                        .foregroundStyle(member.hasProblem ? Ink.red : Ink.muted)
                    if !node.dependencySummary.isEmpty {
                        Text(node.dependencySummary).lineLimit(3).help(node.dependencySummary)
                            .foregroundStyle(node.affectedBy.isEmpty ? Ink.muted : Ink.amber)
                    }
                    if let turn = member.turn {
                        TimelineView(.periodic(from: .now, by: turn.done ? 3600 : 1)) { context in
                            Text(turn.teamTiming(at: context.date.timeIntervalSince1970)).foregroundStyle(Ink.muted)
                        }
                        if !files.isEmpty { Text(files).truncationMode(.middle).help(files) }
                    }
                    Text(target + " ›").foregroundStyle(Ink.accent)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("team.plan." + member.id)
            HStack {
                if let turn = member.turn {
                    RevisionButton(turn: turn)
                    if let retry = ws.teamRetryLabel(turn) {
                        Button(retry) { ws.retryTeam(turn, in: group) }.buttonStyle(SoftStyle())
                    } else if let hint = ws.teamRetryHint(turn) {
                        Text(hint).foregroundStyle(Ink.amber).help(hint)
                    }
                } else if let pending = member.pending, pending.rejection != nil {
                    Button("重试发送") { ws.retryTeamSubmission(pending, in: group) }.buttonStyle(SoftStyle())
                }
            }
        }.font(.system(size: 11)).lineLimit(1).padding(9)
            .background(Ink.side, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(active ? Ink.accent : Ink.muted.opacity(0.24)))
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Liny-执行计划.html"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try ExecutionNode.report(nodes).write(to: url, atomically: true, encoding: .utf8) }
        catch { ws.tell(error.localizedDescription) }
    }
}

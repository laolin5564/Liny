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
    var body: some View {
        HStack(spacing: 3) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(ws.openTabs) { tab in
                            ConversationTab(tab: tab).id(tab.id)
                        }
                    }.padding(.horizontal, 9)
                }.onChange(of: ws.library.selected, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            DividerLine(vertical: true).frame(height: 14)
            IconAction("plus", "在当前项目新开对话", size: 12, length: 25) {
                ws.newConversation(force: true)
            }
        }.padding(.trailing, 10).padding(.vertical, 5).background(Ink.side)
    }
}

private struct ConversationTab: View {
    @EnvironmentObject var ws: Workspace
    @State private var hover = false
    let tab: Conversation
    var body: some View {
        let selected = ws.library.selected == tab.id
        let live =
            (ws.turns[tab.id] ?? []).contains { !$0.done }
            || ws.library.pending.contains { $0.sid == tab.id && $0.rejection == nil }
        HStack(spacing: 1) {
            Button {
                ws.select(tab.id)
            } label: {
                HStack(spacing: 6) {
                    if live { Waiting(size: 11) } else { AgentGlyph(id: tab.options.agent, size: 12) }
                    Text(tab.title).font(.system(size: 12, weight: selected ? .medium : .regular))
                        .lineLimit(1).truncationMode(.tail).frame(maxWidth: 128, alignment: .leading)
                    if tab.unread { StatusDot(color: Ink.accent, size: 6) }
                    if !tab.draft.isBlank { Image(systemName: "pencil").font(.system(size: 10)) }
                }.foregroundStyle(selected ? Ink.text : Ink.muted).padding(.leading, 9)
                    .frame(height: 27).contentShape(Rectangle())
            }.buttonStyle(.plain)
            IconAction("xmark", "关闭此标签，保留对话", size: 9, length: 20) { ws.closeTab(tab.id) }
                .opacity(hover || selected ? 1 : 0.44)
        }.padding(.trailing, 3)
            .background(selected ? Ink.input : hover ? Ink.hover : .clear, in: RoundedRectangle(cornerRadius: 7))
            .onHover { hover = $0 }.help((ws.project(tab.pid)?.name ?? "") + " · " + tab.title)
            .contextMenu {
                Button("重新命名") { ws.renameID = tab.id }
                Button(tab.pinned ? "取消置顶" : "置顶对话") { ws.togglePin(tab.id) }
                Divider()
                Button("关闭标签") { ws.closeTab(tab.id) }
                Button("关闭其他标签") { ws.closeNeighbors(of: tab.id, rightOnly: false) }
                Button("关闭右侧标签") { ws.closeNeighbors(of: tab.id, rightOnly: true) }
                    .disabled(ws.openTabs.last?.id == tab.id)
                Button("恢复刚关闭的标签") { ws.reopenTab() }.disabled(ws.lastClosedTab == nil)
                Divider()
                Button("删除对话", role: .destructive) { ws.deleteConversation(tab.id) }
            }
    }
}

@MainActor extension Workspace {
    func forwardResults(_ results: [Turn], to target: Options) {
        let index = InboxIndex(library: library, turns: turns)
        let entries = results.compactMap { turn in index.items.first { $0.id == turn.id } }
        focusedGroupSheet = nil
        handoff(entries, to: target)
    }
}

struct TeamStrip: View {
    @EnvironmentObject var ws: Workspace
    let group: String
    var body: some View {
        let members = ws.groupMembers(group)
        let competition = members.first?.flow == .competition
        HStack(spacing: 7) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(members) { entry in
                        Button {
                            ws.select(entry.sid)
                        } label: {
                            HStack(spacing: 5) {
                                AgentGlyph(id: entry.agent, size: 12)
                                Text(entry.tabLabel(in: members)).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                if competition, let check = entry.turn?.verifications?.last {
                                    if check.state == "running" { Waiting(size: 10) }
                                    let baseline = entry.turn?.files.isEmpty == true && check.passedCheck
                                    Text(baseline ? "基线通过" : check.checkTitle)
                                        .font(.system(size: 11)).foregroundStyle(check.checkColor)
                                } else if entry.turn?.phase == "waiting" {
                                    Image(systemName: "clock").font(.system(size: 10)).foregroundStyle(Ink.muted)
                                } else if entry.waiting && entry.turn?.pendingApproval == nil {
                                    Waiting(size: 10)
                                } else {
                                    StatusDot(color: entry.warning ? Ink.amber : Ink.green, size: 6)
                                }
                            }.padding(.horizontal, 7).frame(height: 25)
                        }.buttonStyle(HoverStyle(chosen: ws.library.selected == entry.sid))
                            .help((entry.turn?.inboxModel ?? entry.name) + " · " + entry.status)
                    }
                }
            }
            Button {
                ws.focusedGroupSheet = GroupSelection(id: group)
            } label: {
                Label(competition ? "竞赛结果" : "对照本组", systemImage: competition ? "trophy" : "rectangle.split.2x1")
                    .font(.system(size: 12, weight: .medium))
            }.buttonStyle(.plain).foregroundStyle(Ink.accent)
        }.padding(.horizontal, 14).frame(height: 37)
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
    var body: some View {
        ForEach(ws.agents) { a in
            Button(a.title) { ws.forwardResults(turns, to: ws.preset(a.id, previous: ws.options)) }
        }
        if !ws.enabledBots.isEmpty {
            Divider()
            ForEach(ws.enabledBots) { b in
                Button(b.name + " · " + AgentInfo.short(b.options.agent)) {
                    ws.forwardResults(turns, to: ws.botOptions(b))
                }
            }
        }
    }
}

struct TeamResults: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    let group: String
    @State private var showingUsage = false
    var body: some View {
        let members = ws.groupMembers(group)
        if members.first?.flow == .competition {
            CompetitionView(group: group, members: members)
        } else {
            results(members)
        }
    }

    private func results(_ members: [GroupMember]) -> some View {
        let finished = members.compactMap(\.turn).filter(\.done)
        let lead = members.first { $0.turn?.isTeamSummary == true }
        let flow = members.compactMap { $0.turn?.teamFlow }.first
        let versions = Set(members.compactMap { $0.turn?.teamSnapshot }.filter { !$0.isEmpty })
        let available = (NSScreen.main?.visibleFrame.width ?? 1180) - 96
        let visible = CGFloat(max(2, min(4, members.count)))
        let width = min(available, 42 + visible * 332 + (visible - 1) * 12)
        let column = max(282, floor((width - 42 - (visible - 1) * 12) / visible))
        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(flow?.title ?? "对照本组").font(.system(size: 19, weight: .semibold))
                Text("\(members.filter{!$0.waiting}.count) / \(members.count) 已结束").font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
                Spacer()
                Button("用量与耗时") { showingUsage.toggle() }
                    .buttonStyle(SoftStyle()).disabled(!members.contains { $0.turn != nil })
                    .popover(isPresented: $showingUsage) { TeamUsageDetails(attempts: ws.teamAttempts(group)) }
                if let lead {
                    Button(lead.turn?.done == true ? "查看汇总" : "打开汇总任务") {
                        ws.focusedGroupSheet = nil
                        ws.select(lead.sid)
                    }.buttonStyle(SoftStyle())
                }
                Menu("手动交接…") { TransferTargets(turns: finished) }
                    .disabled(finished.isEmpty || ws.enabledIDs.isEmpty).fixedSize().help("把已结束的任务整理成新草稿")
                Button("完成") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }
            if let prompt = members.compactMap(\.turn).first?.prompt, !prompt.isEmpty {
                Text(prompt).font(.system(size: 13)).foregroundStyle(Ink.muted).lineLimit(2).textSelection(.enabled)
            }
            if versions.count > 1 {
                Label("成员开始时的项目内容不同。核对改动时，请对照各列的版本编号。", systemImage: "square.stack.3d.up")
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    ForEach(members) { item in ResultColumn(item: item).frame(width: column) }
                }.padding(1)
            }
        }.padding(20).frame(width: width, height: 528).background(Ink.canvas)
    }
}

struct TeamUsageDetails: View {
    let attempts: [Turn]

    var body: some View {
        let retries = attempts.count - Set(attempts.map(\.sid)).count
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("本组用量").font(.system(size: 16, weight: .semibold))
                Spacer()
                Text("\(attempts.count) 次任务记录" + (retries > 0 ? "，含 \(retries) 次重跑" : ""))
                    .foregroundStyle(Ink.muted)
            }
            ScrollView {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(attempts) { turn in
                            if turn.id != attempts.first?.id { DividerLine() }
                            row(turn, now: context.date.timeIntervalSince1970)
                        }
                    }
                }
            }.frame(height: min(346, CGFloat(attempts.count) * 79))
            Text("用量按各平台回报的 tokens 分列。启动前含排队、等待前序和准备时间，启动后含执行与收取结果。")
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
            }
            Text(turn.teamTiming(at: now)).monospacedDigit().foregroundStyle(Ink.muted)
            if known {
                HStack(spacing: 14) {
                    stat("输入", totals.input)
                    stat("输出", totals.output)
                    stat("缓存读", totals.cacheRead)
                    stat("缓存写", totals.cacheWrite)
                }.monospacedDigit().foregroundStyle(Ink.muted)
            } else {
                Text(turn.done ? (turn.accepted > 0 ? "未上报用量" : "未收到执行回执") : "等待用量数据")
                    .foregroundStyle(Ink.muted)
            }
        }.font(.system(size: 12)).textSelection(.enabled)
    }

    private func stat(_ label: String, _ count: Int) -> some View {
        Text(label + " " + UsageSummary.short(count))
            .help(label + " " + UsageSummary.exact(count) + " tokens")
    }
}

private struct ResultColumn: View {
    @EnvironmentObject var ws: Workspace
    let item: GroupMember
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                AgentGlyph(id: item.agent)
                Text(item.label).lineLimit(1).font(.system(size: 14, weight: .semibold))
                Spacer()
                if item.turn?.phase == "waiting" {
                    Image(systemName: "clock").foregroundStyle(Ink.muted)
                } else if item.waiting {
                    Waiting(size: 11)
                }
                Text(item.status).lineLimit(1).font(.system(size: 11)).foregroundStyle(
                    item.warning ? Ink.amber : Ink.muted
                ).help(item.status)
            }
            if let turn = item.turn {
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
                    if let turn = item.turn, let hint = ws.teamRetryHint(turn) {
                        Label(hint, systemImage: "arrow.triangle.branch").font(.callout).foregroundStyle(Ink.amber)
                    }
                    if let notice = item.turn?.teamNotice {
                        Label(notice, systemImage: "exclamationmark.circle").foregroundStyle(Ink.amber)
                    }
                    if let role = item.assignment, !role.isEmpty {
                        Label(role, systemImage: "person.2").font(.callout).foregroundStyle(Ink.muted)
                    }
                    if let t = item.turn, !t.answer.isEmpty {
                        MessageMarkdown(text: t.answer).equatable().fixedSize(horizontal: false, vertical: true)
                    }
                    if !item.issue.isEmpty { Text(item.issue).foregroundStyle(Ink.red) }
                    if (item.turn?.answer.isEmpty ?? true) && item.issue.isEmpty {
                        Text(item.status).foregroundStyle(Ink.muted)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            HStack(spacing: 5) {
                if let t = item.turn {
                    if !t.files.isEmpty {
                        Button {
                            ws.focusedGroupSheet = nil
                            ws.select(item.sid)
                            ws.inspect(t)
                        } label: {
                            ChangeCount(plus: t.totalPlus, minus: t.totalMinus)
                        }.buttonStyle(.plain)
                    }
                    if t.canCancel { Button("停止") { ws.command("cancel", t) }.buttonStyle(SoftStyle()) }
                    if let retry = ws.teamRetryLabel(t) {
                        Button(retry) { ws.retryTeam(t) }.buttonStyle(SoftStyle())
                    }
                    if !t.answer.isEmpty { IconAction("doc.on.doc", "复制回复", size: 12) { ws.copy(t.answer) } }
                }
                Spacer()
                Button("打开会话") {
                    ws.focusedGroupSheet = nil
                    ws.select(item.sid)
                }.buttonStyle(SoftStyle())
            }
        }.padding(13).background(Ink.input, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
    }
}

struct TeamComposer: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) var dismiss
    @State var team: TeamDraft
    @State private var problem = ""
    @FocusState private var writing: Bool

    private var countOK: Bool {
        team.recipients.count >= team.flow.minimumCount && (!team.flow.hasLead || team.lead != nil)
    }
    private var canSend: Bool {
        (!team.prompt.trimmed.isEmpty || !team.original.attachments.isEmpty) && countOK
            && ws.processing == 0 && team.recipients.allSatisfy { ws.teamMemberAvailable($0) }
            && (team.flow != .competition || TeamFlow.validCheckCommand(team.verificationCommand))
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("多人协作").font(.system(size: 19, weight: .semibold))
                Text(ws.currentProject?.name ?? "自由对话").foregroundStyle(Ink.muted).lineLimit(1)
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button(startTitle) {
                    do { try ws.runTeam(team) } catch { problem = error.localizedDescription }
                }.buttonStyle(SolidStyle()).disabled(!canSend).opacity(canSend ? 1 : 0.48)
                    .keyboardShortcut(.return, modifiers: .command)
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
                        if o.botID == nil && team.flow != .competition { o.mode = .ask }
                        team.members.append(Recipient(options: o, slotID: Identity.new()))
                    }
                } label: {
                    Label("添加成员", systemImage: "plus")
                }.fixedSize().disabled(ws.enabledIDs.isEmpty).help("同一智能体可以添加多次，分别指定模型和职责")
            }
            DividerLine()
            ScrollView {
                VStack(spacing: 9) {
                    ForEach($team.members) { $member in
                        let key = member.id
                        let index = team.members.firstIndex { $0.id == key } ?? 0
                        TeamMemberEditor(
                            member: $member, stage: team.flow.stage(at: index, count: team.recipients.count),
                            competition: team.flow == .competition,
                            moveUp: index > 0 ? { team.move(key, by: -1) } : nil,
                            moveDown: index + 1 < team.members.count ? { team.move(key, by: 1) } : nil,
                            remove: { team.members.removeAll { $0.id == key } })
                        if key != team.members.last?.id { DividerLine() }
                    }
                    if team.members.isEmpty {
                        Text(ws.enabledIDs.isEmpty ? "请先在设置中启用智能体。" : "先添加智能体或 Bot。").foregroundStyle(Ink.hint)
                    }
                }.padding(.top, 3).padding(.horizontal, 2)
            }
            if team.flow.hasLead, let lead = Binding($team.lead) {
                DividerLine()
                TeamMemberEditor(member: lead, stage: "汇总人")
                    .padding(.horizontal, 2)
            }
            Text(footer)
                .font(.system(size: 12)).foregroundStyle(problem.isEmpty ? Ink.muted : Ink.red).lineLimit(2)
        }.padding(21).frame(width: 682, height: 600).background(Ink.canvas).tint(Ink.accent)
            .onAppear { writing = true }
    }

    private var footer: String {
        if !problem.isEmpty { return problem }
        if !countOK { return team.flow.minimumMessage }
        if team.recipients.contains(where: { !ws.teamMemberAvailable($0) }) {
            return "有成员已停用或 Bot 配置已变更。点成员名称可以更换。"
        }
        let total = team.recipients.count
        if team.flow == .competition {
            if !TeamFlow.validCheckCommand(team.verificationCommand) {
                return "请填写一条共用的验收命令，或从快捷操作中选择。"
            }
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
                            replacement.mode = member.options.mode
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
                    }.compactMenu().help("调整顺序或移除 " + name)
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
            ForEach(info.models) { model in
                Button(model.title) {
                    member.options.model = model.id
                    member.options.effort = ws.effort(for: member.options)
                }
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
    }
}

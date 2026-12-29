import SwiftUI

/// A single coordinated turn in this conversation. The separate team editor starts independent chats.
struct CollaborationPicker: View {
    @EnvironmentObject private var ws: Workspace
    @State private var showing = false

    var body: some View {
        let selected = !ws.draftMembers.isEmpty
        Button { showing.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                if selected {
                    Label("协作 \(ws.draftMembers.count)", systemImage: "person.2").monospacedDigit().fixedSize()
                }
                Label("协作", systemImage: "person.2").fixedSize()
                Image(systemName: "person.2").fixedSize()
            }
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(selected ? Ink.accent : Ink.muted)
            .padding(.horizontal, 6).frame(height: 28)
        }
        .buttonStyle(HoverStyle(chosen: selected))
        .help("配置本轮协作成员、分工和前置任务，由当前智能体主持并汇总")
        .accessibilityLabel(selected ? "本轮协作，已选 \(ws.draftMembers.count) 位成员" : "本轮协作")
        .accessibilityIdentifier("collaborationPicker")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            CollaborationEditor().environmentObject(ws)
        }
        .onChange(of: ws.library.selected) { _, _ in showing = false }
    }
}

struct InvitedAgents: View {
    @EnvironmentObject private var ws: Workspace

    var body: some View {
        let sid = ws.library.selected
        let host = ws.bot(ws.options)?.name ?? AgentInfo.short(ws.options.agent)
        HStack(spacing: 8) {
            Text(host + " 主持")
                .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 112, alignment: .leading)
                .help("本轮由 \(host) 主持并汇总")
            DividerLine(vertical: true).frame(height: 14)
            if ws.visibleRoute?.preview.planning == true {
                Text("先分工")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Ink.accent)
                    .padding(.horizontal, 7).frame(height: 22)
                    .background(Ink.accent.opacity(0.10), in: Capsule())
                    .overlay(Capsule().strokeBorder(Ink.accent.opacity(0.30)))
                    .fixedSize()
                    .help("成员没有各自的分工时，主持人先划分互不重叠的任务，再让成员同时开始")
            }
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(ws.draftMembers.enumerated()), id: \.element.id) { index, member in
                            InvitedMemberChip(sid: sid, index: index, member: member)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: ws.draftMembers.count) { before, after in
                    if after > before, let id = ws.draftMembers.last?.id { scroll.scrollTo(id, anchor: .trailing) }
                }
            }
            .frame(height: 26).id(sid)
        }
        .font(.system(size: 12)).foregroundStyle(Ink.muted)
        .frame(minHeight: 26).padding(.horizontal, 14)
        .accessibilityElement(children: .contain).accessibilityIdentifier("invitedAgents")
    }
}

extension Workspace {
    /// A late edit must never target a different member after a removal or a conversation switch.
    fileprivate func editableMember(_ row: DraftMember, in sid: String?) -> Binding<DraftMember> {
        Binding(
            get: {
                guard self.library.selected == sid else { return row }
                return self.draftMembers.first { $0.id == row.id } ?? row
            },
            set: { value in
                guard self.library.selected == sid, value.id == row.id else { return }
                var members = self.draftMembers
                guard let index = members.firstIndex(where: { $0.id == row.id }) else { return }
                guard members[index] != value else { return }
                members[index] = value
                self.draftMembers = members
            })
    }
}

private struct InvitedMemberChip: View {
    @EnvironmentObject private var ws: Workspace
    let sid: String?
    let index: Int
    let member: DraftMember
    @State private var editing = false

    private func finish() {
        editing = false
        if ws.library.selected == sid { ws.focusID += 1 }
    }

    private func remove() {
        guard ws.library.selected == sid else { return }
        ws.draftMembers.removeAll { $0.id == member.id }
        finish()
    }

    var body: some View {
        let disabled = !ws.isEnabled(member.options.agent)
        let name = disabled ? AgentInfo.short(member.options.agent) + " 已停用" : ws.modelName(member.options)
        let label = (ws.draftMembers.count > 1 ? "\(index + 1) · " : "") + name
        let assigned = !member.assignment.trimmed.isEmpty
        HStack(spacing: 3) {
            Button {
                editing = true
            } label: {
                HStack(spacing: 4) {
                    AgentLogo(id: member.options.agent, size: 14)
                    Text(label).lineLimit(1).truncationMode(.middle).frame(maxWidth: 148)
                        .foregroundStyle(disabled ? Ink.amber : Ink.text)
                    Image(systemName: assigned ? "text.alignleft" : "pencil")
                        .font(.system(size: 10)).foregroundStyle(assigned ? Ink.accent : Ink.muted)
                }
                .frame(height: 25).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                disabled
                    ? ws.disabledMessage(member.options.agent)
                    : label + " · " + (assigned ? member.assignment : "点击设置分工、模型和前置任务")
            )
            .accessibilityLabel("编辑 " + label + " 的分工")
            .accessibilityValue(assigned ? member.assignment : "未设置分工")
            .accessibilityIdentifier("invitedMember.edit")
            .popover(isPresented: $editing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("成员分工").fontWeight(.medium)
                        Spacer()
                        Button("完成", action: finish).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                    }
                    InvitedMemberEditor(
                        member: ws.editableMember(member, in: sid), focusWhenShown: true, remove: remove)
                }
                .font(.system(size: 12.5)).foregroundStyle(Ink.text).tint(Ink.accent)
                .padding(12).frame(width: 444).background(Ink.canvas)
            }
            IconAction("xmark", "移除 " + label, size: 10, length: 21, action: remove)
        }
        .padding(.leading, 8).padding(.trailing, 2).frame(height: 25)
        .background(disabled ? Ink.amber.opacity(0.10) : Ink.flat, in: Capsule())
        .overlay(Capsule().strokeBorder(disabled ? Ink.amber.opacity(0.45) : Ink.line))
        .contextMenu {
            Button("编辑分工…") { editing = true }
            if assigned { Button("复制分工") { ws.copy(member.assignment) } }
            Divider()
            Button("移除成员", action: remove)
        }
    }
}

/// Shows whom the wording of this draft will invite before it is sent.
struct RoutingHint: View {
    @EnvironmentObject private var ws: Workspace
    let hint: RouteHint

    // Repeated unassigned seats share one preview. Editing still opens every role.
    private var groups: [(member: AgentMember, count: Int)] {
        var result: [(member: AgentMember, count: Int)] = []
        var first = [String: Int]()
        for member in hint.preview.members {
            if member.assignment.isEmpty && member.followUpJID == nil && hint.preview.members.count > 6 {
                let key = member.provider + "\n" + member.model + "\n" + member.effort
                if let index = first[key] {
                    result[index].count += 1
                    continue
                }
                first[key] = result.count
            }
            result.append((member, 1))
        }
        return result
    }

    var body: some View {
        let host = ws.bot(ws.options)?.name ?? AgentInfo.short(ws.options.agent)
        let route = hint.preview
        let groups = groups
        let invite = route.members.count > 6 ? "将邀请 \(route.members.count) 位" : "将邀请"
        let prefix = route.choose.map { $0 > 0 ? "将从中选 \($0) 位" : invite } ?? invite
        let swarm = route.swarm == true
        let summary = swarm ? "\(host) 拆解任务，空闲成员自动领取" : route.planning ? "\(host) 先分工再汇总" : "\(host) 汇总"
        let summaryHelp =
            swarm
            ? "主持人阅读需求文档和任务清单，拆成任务池。成员做完一项再领一项，失败的任务换人重做，最后由主持人整合"
            : route.planning
            ? "主持人先给成员划分互不重叠的任务，成员同时执行，最后由主持人合并改动并答复"
            : "成员同时执行各自的任务，最后由主持人合并改动并答复"
        VStack(alignment: .leading, spacing: 6) {
            if !route.members.isEmpty {
                if ws.draft.solo == true {
                    HStack(spacing: 8) {
                        Image(systemName: "person").foregroundStyle(Ink.muted)
                        Text("本轮只发给 \(host)，不邀请协作成员")
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        action("恢复邀请", "按当前消息内容邀请协作成员") { ws.draft.solo = nil }
                            .accessibilityIdentifier("routeRestore")
                    }.frame(minHeight: 24)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            Image(systemName: "person.2").foregroundStyle(Ink.accent)
                            Text(prefix).fixedSize()
                            HStack(spacing: 6) {
                                ForEach(groups.indices, id: \.self) { i in chip(groups[i].member, count: groups[i].count) }
                            }.fixedSize()
                            Text(summary).lineLimit(1).fixedSize().help(summaryHelp)
                            Spacer(minLength: 4)
                            action("调整", "转为可编辑的成员名单，逐一设定模型、分工和前置任务") { ws.adoptRoute() }
                                .accessibilityIdentifier("routeAdopt")
                            action("只发给 \(host)", "本轮不邀请协作成员") { ws.draft.solo = true }
                                .accessibilityIdentifier("routeSolo")
                        }.frame(minHeight: 26)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Image(systemName: "person.2").foregroundStyle(Ink.accent)
                                Text("\(prefix) · \(summary)")
                                    .lineLimit(1).truncationMode(.middle)
                                    .help(summaryHelp)
                                Spacer(minLength: 4)
                                action("调整", "转为可编辑的成员名单，逐一设定模型、分工和前置任务") { ws.adoptRoute() }
                                    .accessibilityIdentifier("routeAdopt")
                                ViewThatFits(in: .horizontal) {
                                    action("只发给 \(host)", "本轮不邀请协作成员") { ws.draft.solo = true }
                                        .accessibilityIdentifier("routeSolo")
                                    action("只发给主持人", "本轮不邀请协作成员") { ws.draft.solo = true }
                                        .accessibilityIdentifier("routeSolo")
                                }
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(groups.indices, id: \.self) { i in chip(groups[i].member, count: groups[i].count) }
                                }
                            }.scrollBounceBehavior(.basedOnSize)
                        }
                    }
                }
            }
            if let lead = route.lead, ws.draft.solo != true {
                let name = label(lead)
                let leadHelp = "切换当前对话的智能体，本轮及后续消息由它主持"
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Image(systemName: "flag").foregroundStyle(Ink.amber)
                        Text("消息里指定 \(name) 担任主力，目前由 \(host) 主持").fixedSize()
                        Spacer(minLength: 4)
                        action("改由 \(name) 主持", leadHelp) { ws.hostRoute(lead) }
                            .accessibilityIdentifier("routeLead")
                    }.frame(minHeight: 24)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: "flag").foregroundStyle(Ink.amber)
                            Text("消息里指定 \(name) 担任主力，目前由 \(host) 主持")
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        HStack {
                            Spacer(minLength: 0)
                            action("改由 \(name) 主持", leadHelp) { ws.hostRoute(lead) }
                                .accessibilityIdentifier("routeLead")
                        }
                    }
                }
            }
        }
        .font(.system(size: 12)).foregroundStyle(Ink.muted)
        .padding(.horizontal, 14)
        .accessibilityElement(children: .contain).accessibilityIdentifier("routingHint")
    }

    private func chip(_ member: AgentMember, count: Int) -> some View {
        let label = label(member)
        let off = member.enabled == false
        return HStack(spacing: 4) {
            AgentLogo(id: member.provider, size: 14)
            Text(off ? AgentInfo.short(member.provider) + " 已停用" : label)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 140)
            if count > 1 { Text("× \(count)").monospacedDigit().fixedSize() }
            if member.dependencies?.isEmpty == false {
                Image(systemName: "arrow.turn.down.right").accessibilityLabel("等待前置任务")
            }
        }
        .padding(.horizontal, 8).frame(height: 24)
        .foregroundStyle(off ? Ink.amber : Ink.text)
        .background(off ? Ink.amber.opacity(0.10) : Ink.flat, in: Capsule())
        .overlay(Capsule().strokeBorder(off ? Ink.amber.opacity(0.45) : Ink.line))
        .help(
            off
                ? ws.disabledMessage(member.provider)
                : member.assignment.isEmpty
                    ? label + (hint.preview.planning ? " · 由主持人分工" : " · 处理这条消息")
                    : label + " · " + member.assignment)
    }

    /// A logo alone does not say which agent follows its own default model.
    private func label(_ member: AgentMember) -> String {
        member.model.isEmpty
            ? AgentInfo.short(member.provider)
            : ws.modelName(Options(model: member.model, effort: member.effort, provider: member.provider))
    }

    private func action(_ title: String, _ help: String, _ run: @escaping () -> Void) -> some View {
        Button(title) {
            guard ws.library.selected == hint.sid else { return }
            let focus = ws.focusID
            run()
            if focus == ws.focusID { ws.focusID += 1 }
        }
        .buttonStyle(.plain).foregroundStyle(Ink.accent).lineLimit(1).fixedSize()
        .help(help)
    }
}

struct CollaborationEditor: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss

    private func inviteButton(_ agent: AgentInfo, count: Int, in sid: String?) -> some View {
        Button {
            if ws.library.selected == sid { ws.invite(agent.id) }
        } label: {
            HStack(spacing: 4) {
                AgentLogo(id: agent.id, size: 15)
                Text(agent.short).lineLimit(1).truncationMode(.middle).frame(maxWidth: 136)
                if count > 0 {
                    Text("\(count)").monospacedDigit().foregroundStyle(Ink.accent)
                }
            }.padding(.horizontal, 6).frame(height: 27)
        }
        .buttonStyle(HoverStyle(chosen: count > 0))
        .help("添加 " + agent.title + "，可重复添加并选择不同模型")
        .accessibilityLabel("添加 " + agent.short).accessibilityIdentifier("invite." + agent.id)
        .accessibilityValue("已添加 \(count) 位")
    }

    var body: some View {
        let sid = ws.library.selected
        let name = ws.bot(ws.options)?.name ?? AgentInfo.short(ws.options.agent)
        let members = ws.draftMembers
        let counts = Dictionary(grouping: members, by: { $0.options.agent }).mapValues(\.count)
        let agents = ws.agents
        let remaining = agents.filter { $0.id != ws.options.agent && counts[$0.id] == nil }.count
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                AgentLogo(id: ws.options.agent, size: 18)
                Text(name + " 主持").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(ws.modelName(ws.options)).lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.muted)
                Spacer(minLength: 4)
                Button("完成") {
                    dismiss()
                    if ws.library.selected == sid { ws.focusID += 1 }
                }
                .buttonStyle(SoftStyle()).fixedSize().keyboardShortcut(.cancelAction)
            }
            let summary = PlannedWriter.summary(
                members.enumerated().map { $1.writer($0, repository: ws.current?.pid ?? "") },
                readOnly: ws.options.mode == .ask)
            if !summary.isEmpty {
                ScrollView {
                    Text(summary).foregroundStyle(Ink.amber).frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }.frame(maxHeight: 66)
            }
            Text("成员默认并行。选好前置任务后，后续成员会拿到前置成员的成果。")
                .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                if agents.isEmpty {
                    Text("还没有启用智能体").foregroundStyle(Ink.muted)
                    Spacer()
                    Button("智能体设置") {
                        dismiss()
                        ws.settingsPage = .agents
                    }.buttonStyle(SoftStyle())
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: 3) {
                            ForEach(agents) { agent in
                                inviteButton(agent, count: counts[agent.id] ?? 0, in: sid)
                            }
                        }
                    }.scrollBounceBehavior(.basedOnSize)
                }
                if remaining > 0 {
                    Button(members.isEmpty ? "邀请其余 \(remaining) 位" : "补齐 \(remaining) 位") {
                        if ws.library.selected == sid { ws.inviteOthers() }
                    }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                    .help("邀请其余 \(remaining) 位已启用智能体，保留现有成员和分工")
                }
            }
            if !members.isEmpty {
                DividerLine()
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(members) { member in
                                InvitedMemberEditor(member: ws.editableMember(member, in: sid)) {
                                    guard ws.library.selected == sid else { return }
                                    ws.draftMembers.removeAll { $0.id == member.id }
                                }
                            }
                        }
                    }
                    .frame(height: min(352, CGFloat(members.count * 140 - 8)))
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: members.count) { before, after in
                        if after > before, let id = members.last?.id { scroll.scrollTo(id, anchor: .bottom) }
                    }
                }
                HStack {
                    let assigned = members.filter { !$0.assignment.trimmed.isEmpty }.count
                    Text("\(members.count) 位成员 · \(assigned) 位已分工").foregroundStyle(Ink.muted).monospacedDigit()
                    Spacer()
                    Button("清空成员") {
                        if ws.library.selected == sid { ws.draftMembers = [] }
                    }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent)
                    .help("移除全部 \(members.count) 位成员及其分工和前置任务")
                }
            }
        }
        .font(.system(size: 12.5)).foregroundStyle(Ink.text).tint(Ink.accent)
        .padding(16).frame(width: 480)
        .background(Ink.canvas)
    }
}

private struct InvitedMemberEditor: View {
    @EnvironmentObject private var ws: Workspace
    @Binding var member: DraftMember
    var focusWhenShown = false
    let remove: () -> Void
    @FocusState private var assigning: Bool
    @State private var searchingModels = false

    private func chooseModel(_ model: String, for agent: AgentInfo) {
        guard member.options.agent == agent.id, ws.isEnabled(agent.id) else { return }
        var options = member.options
        options.model = model
        options.effort = ws.effort(for: options)
        member.options = options
    }

    private func modelMenu(_ agent: AgentInfo) -> some View {
        let selected = member.options.model
        let title = agent.id == "claude" ? ws.catalog.defaultTitle : agent.autoTitle
        // Keep custom Claude entries, but never instantiate a native menu item for every API model.
        let choices = agent.hasLargeDirectory ? agent.menuModels(selected: selected) : ws.memberModels(for: agent)
        return Menu {
            Button {
                chooseModel("", for: agent)
            } label: {
                if selected.isEmpty { Label(title, systemImage: "checkmark") } else { Text(title) }
            }
            if agent.hasLargeDirectory {
                Button("搜索全部 \(agent.models.count) 个模型…") { searchingModels = true }
            }
            ForEach(choices) { model in
                Button {
                    chooseModel(model.id, for: agent)
                } label: {
                    if selected == model.id {
                        Label(model.menuTitle(for: agent), systemImage: "checkmark")
                    } else {
                        Text(verbatim: model.menuTitle(for: agent))
                    }
                }
            }
        } label: {
            Text(ws.modelName(member.options)).lineLimit(1).truncationMode(.middle)
        }
        .menuStyle(.borderlessButton).frame(maxWidth: 184)
        .help(selected.isEmpty ? title : selected)
        .accessibilityLabel("选择 " + agent.short + " 协作模型")
        .accessibilityValue(ws.modelName(member.options))
        .popover(isPresented: $searchingModels) {
            ModelSearchSheet(agent: agent, selected: selected) { chooseModel($0, for: agent) }
        }
    }

    var body: some View {
        let agent = ws.info(member.options.agent)
        let id = member.id
        let number = (ws.draftMembers.firstIndex(where: { $0.id == id }) ?? 0) + 1
        let name = "\(number) · " + agent.short
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                AgentLogo(id: agent.id, size: 15)
                Text(name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 102, alignment: .leading).help(agent.title)
                if ws.isEnabled(agent.id) {
                    modelMenu(agent)
                    Spacer(minLength: 0)
                    if member.options.agent == "codex" { CodexAccountPicker(choice: $member.options.codexAccount) }
                if ws.offersCodexFast(member.options) {
                        CodexSpeedButton(choice: $member.options.codexFast)
                    }
                    let levels = ws.levels(member.options)
                    if levels.count > 1 {
                        Picker("思考强度", selection: Binding(
                            get: { ws.effort(for: member.options) }, set: { member.options.effort = $0 }
                        )) {
                            ForEach(levels, id: \.self) { level in Text(Options.strength(level)).tag(level) }
                        }.labelsHidden().frame(width: 82).controlSize(.small)
                    }
                } else {
                    Text("已停用").foregroundStyle(Ink.amber)
                    Spacer()
                }
                IconAction("xmark", "移除成员 \(name)", size: 11, length: 23, action: remove)
                    .accessibilityIdentifier("invitedMember.remove.\(id)")
            }
            TextField("分工（可选）", text: $member.assignment, axis: .vertical)
                .lineLimit(1...4).textFieldStyle(.roundedBorder)
                .focused($assigning)
                .onAppear { if focusWhenShown { assigning = true } }
                .accessibilityLabel(name + " 的分工")
                .accessibilityIdentifier("invitedMember.assignment")
            DraftMemberPlan(member: $member)
        }
        .padding(9)
        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Ink.line))
    }
}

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
    }
}

struct InvitedAgents: View {
    @EnvironmentObject private var ws: Workspace

    var body: some View {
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
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(ws.draftMembers.enumerated()), id: \.element.id) { index, member in
                        let disabled = !ws.isEnabled(member.options.agent)
                        let baseName = disabled
                            ? AgentInfo.short(member.options.agent) + " 已停用"
                            : ws.modelName(member.options)
                        let label = (ws.draftMembers.count > 1 ? "\(index + 1) · " : "") + baseName
                        HStack(spacing: 4) {
                            AgentLogo(id: member.options.agent, size: 14)
                            Text(label).lineLimit(1).truncationMode(.middle).frame(maxWidth: 148)
                                .foregroundStyle(disabled ? Ink.amber : Ink.text)
                            IconAction("xmark", "移除 " + label, size: 9, length: 18) {
                                ws.draftMembers.removeAll { $0.id == member.id }
                            }
                        }
                        .padding(.leading, 8).padding(.trailing, 4).frame(height: 24)
                        .background(disabled ? Ink.amber.opacity(0.10) : Ink.flat, in: Capsule())
                        .overlay(Capsule().strokeBorder(disabled ? Ink.amber.opacity(0.45) : Ink.line))
                        .help(
                            disabled
                                ? ws.disabledMessage(member.options.agent)
                                : member.assignment.trimmed.isEmpty ? label : label + " · " + member.assignment)
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
        }
        .font(.system(size: 12)).foregroundStyle(Ink.muted)
        .frame(minHeight: 26).padding(.horizontal, 14)
        .accessibilityElement(children: .contain).accessibilityIdentifier("invitedAgents")
    }
}

/// Shows whom the wording of this draft will invite before it is sent.
struct RoutingHint: View {
    @EnvironmentObject private var ws: Workspace
    let hint: RouteHint

    var body: some View {
        let host = ws.bot(ws.options)?.name ?? AgentInfo.short(ws.options.agent)
        let route = hint.preview
        let prefix = route.choose.map { $0 > 0 ? "将从中选 \($0) 位" : "将邀请" } ?? "将邀请"
        let summary = route.planning ? "\(host) 先分工再汇总" : "\(host) 汇总"
        let summaryHelp =
            route.planning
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
                                ForEach(Array(route.members.enumerated()), id: \.offset) { _, member in chip(member) }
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
                                    ForEach(Array(route.members.enumerated()), id: \.offset) { _, member in chip(member) }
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

    private func chip(_ member: AgentMember) -> some View {
        let label = label(member)
        let off = member.enabled == false
        return HStack(spacing: 4) {
            AgentLogo(id: member.provider, size: 14)
            Text(off ? AgentInfo.short(member.provider) + " 已停用" : label)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 140)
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
        Button(title, action: run).buttonStyle(.plain).foregroundStyle(Ink.accent).lineLimit(1).fixedSize()
            .help(help)
    }
}

struct CollaborationEditor: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let name = ws.bot(ws.options)?.name ?? AgentInfo.short(ws.options.agent)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                AgentLogo(id: ws.options.agent, size: 18)
                Text(name + " 主持").font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Text(ws.modelName(ws.options)).lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.muted)
                Spacer(minLength: 4)
                Button("完成") { dismiss(); ws.focusID += 1 }.buttonStyle(SoftStyle()).fixedSize()
            }
            Text("成员默认并行。选好前置任务后，后续成员会拿到前置成员的成果。")
                .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(ws.agents) { agent in
                            Button { ws.invite(agent.id) } label: {
                                HStack(spacing: 4) {
                                    AgentLogo(id: agent.id, size: 15)
                                    Text(agent.short).lineLimit(1)
                                }.padding(.horizontal, 6).frame(height: 27)
                            }
                            .buttonStyle(HoverStyle())
                            .help("添加 " + agent.short + "，可重复添加并选择不同模型")
                            .accessibilityLabel("添加 " + agent.short).accessibilityIdentifier("invite." + agent.id)
                        }
                    }
                }.scrollBounceBehavior(.basedOnSize)
                Button("全选") { ws.inviteOthers() }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                    .help("邀请当前主持人以外的已启用智能体")
            }
            if !ws.draftMembers.isEmpty {
                DividerLine()
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(spacing: 8) {
                            ForEach($ws.draftMembers) { $member in
                                InvitedMemberEditor(member: $member)
                            }
                        }
                    }
                    .frame(height: min(352, CGFloat(ws.draftMembers.count * 116 - 8)))
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: ws.draftMembers.count) { before, after in
                        if after > before, let id = ws.draftMembers.last?.id { scroll.scrollTo(id, anchor: .bottom) }
                    }
                }
                HStack {
                    Text("本轮共 \(ws.draftMembers.count) 位成员").foregroundStyle(Ink.muted).monospacedDigit()
                    Spacer()
                    Button("清空成员") { ws.draftMembers = [] }.buttonStyle(.plain).foregroundStyle(Ink.accent)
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

    var body: some View {
        let agent = ws.info(member.options.agent)
        let id = member.id
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                AgentLogo(id: agent.id, size: 15)
                Text("\((ws.draftMembers.firstIndex(where: { $0.id == id }) ?? 0) + 1) · " + agent.short)
                    .fontWeight(.medium).lineLimit(1).fixedSize()
                if ws.isEnabled(agent.id) {
                    Menu {
                        Button(agent.id == "claude" ? ws.catalog.defaultTitle : agent.autoTitle) { member.options.model = "" }
                        ForEach(ws.memberModels(agent.id)) { model in
                            Button { member.options.model = model.id } label: {
                                if member.options.model == model.id { Label(model.title, systemImage: "checkmark") }
                                else { Text(model.title) }
                            }
                        }
                    } label: {
                        Text(ws.modelName(member.options)).lineLimit(1).truncationMode(.middle)
                    }.menuStyle(.borderlessButton).frame(maxWidth: 184)
                        .accessibilityLabel("选择 " + agent.short + " 协作模型")
                    Spacer(minLength: 0)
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
                IconAction("xmark", "移除 " + agent.short, size: 11, length: 23) {
                    ws.draftMembers.removeAll { $0.id == id }
                }
            }
            TextField("分工（可选）", text: $member.assignment)
                .textFieldStyle(.roundedBorder).accessibilityLabel(agent.short + " 的分工")
            DraftMemberPlan(member: $member)
        }
        .padding(9)
        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Ink.line))
    }
}

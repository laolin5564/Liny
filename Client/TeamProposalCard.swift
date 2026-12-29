import SwiftUI

/// The host's proposal and the round it started, including starts from another device.
struct TeamProposalCard: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    let proposal: TeamProposal
    @State private var sending = false
    @State private var error = ""
    @State private var expandedMember: String?

    private var stopped: [String] {
        var names = [String]()
        for member in proposal.members where !ws.isEnabled(member.provider) {
            let name = AgentInfo.short(member.provider)
            if !names.contains(name) { names.append(name) }
        }
        return names
    }
    private var host: String { turn.person }
    private var editing: Bool {
        ws.library.selected == turn.sid && ws.draft.proposalJID == turn.jid && !ws.draftMembers.isEmpty
    }

    var body: some View {
        Group {
            switch proposal.state {
            case "started": started
            case "dismissed":
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        settled("person.2.slash", "已忽略这份分工建议。")
                        Button("恢复") { run { try await ws.dismissProposal(turn, reopen: true) } }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent).font(.system(size: 12))
                            .fixedSize().disabled(sending)
                        if sending { Waiting(size: 12) }
                    }
                    errorMessage
                }
            default: open
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("proposal." + proposal.id)
    }

    @ViewBuilder private var errorMessage: some View {
        if !error.isEmpty {
            Label(error, systemImage: "exclamationmark.circle").font(.system(size: 12))
                .foregroundStyle(Ink.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func settled(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.system(size: 12)).foregroundStyle(Ink.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var started: some View {
        if let id = proposal.startedJID, let next = ws.history.first(where: { $0.id == id }) {
            HStack(spacing: 8) {
                let status = switch next.phase {
                case "queued", "waiting": "协作已排队"
                case "cancelled": "协作已停止"
                case "error": "协作未完成"
                case "done": next.needsReply ? "协作等你回答" : (next.failure ? "协作需要处理" : "协作已完成")
                    case "offline", "stopping", "receive", "merge", "run": next.title
                default: "协作进行中"
                }
                VStack(alignment: .leading, spacing: 3) {
                    settled("person.2.fill", status)
                    let cards = next.blocks.filter { $0.kind == "subagent" }
                    if cards.count > 6 {
                        let finished = cards.filter { $0.state != "busy" }.count
                        let issues = cards.filter {
                            $0.state == "error" || ["conflict", "blocked", "error"].contains($0.mergeState ?? "")
                        }.count
                        let suffix = issues == 0 ? "" : " · \(issues) 位需处理"
                        Text("\(finished) / \(cards.count) 位已结束" + suffix)
                            .monospacedDigit().font(.system(size: 12))
                            .foregroundStyle(issues == 0 ? Ink.muted : Ink.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button("查看协作") { ws.revealTurnID = id }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Ink.accent).fixedSize()
                    .accessibilityIdentifier("proposal.show." + proposal.id)
            }
        } else {
            settled("person.2.fill", "已按这份分工开始协作。")
        }
    }

    private var open: some View {
        let disabledNames = stopped
        let canStart = disabledNames.isEmpty
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "person.2").foregroundStyle(Ink.accent)
                Text(proposal.isPool ? "需求文档和任务清单已写好" : "\(host) 建议 \(proposal.members.count) 位成员协作").fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if sending { Waiting(size: 12) }
            }.font(.system(size: 12.5))
            if let docs = proposal.docs, !docs.isEmpty {
                ForEach(docs, id: \.self) { name in
                    Label(name, systemImage: "doc.text").font(.system(size: 12)).textSelection(.enabled)
                }
                note("可以先打开文档修改。开始后按文档拆成任务，以下席位做完一项再领一项。", Ink.muted)
            }
            ProposalMemberList(members: proposal.members, readOnly: turn.mode == .ask) {
                ForEach(Array(proposal.members.enumerated()), id: \.element.id) { index, member in
                    chip(index + 1, member)
                }
            }
            if let expandedMember, let member = proposal.members.first(where: { $0.id == expandedMember }) {
                assignment(member)
            }
            let plan = proposal.isPool ? "" : proposal.writePlan(repository: turn.project, readOnly: turn.mode == .ask)
            if !plan.isEmpty {
                DisclosureGroup("查看修改范围 · " + (plan.contains("预计重叠") ? "预计重叠" : "部分未声明")) {
                    note(plan + "\n可在「调整」中修改范围或指定先后，也可按原计划并行。", Ink.amber)
                }.font(.system(size: 12))
            }
            if !canStart {
                let someEnabled = proposal.members.contains { ws.isEnabled($0.provider) }
                let warning =
                    someEnabled
                    ? disabledNames.joined(separator: "、") + " 已停用。可重新启用，或在输入框中更换成员。"
                    : "建议的成员都已停用。请先启用需要的成员。"
                note(warning, Ink.amber)
                Button("打开「模型与智能体」") { ws.settingsPage = .agents }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).font(.system(size: 12))
            } else if turn.mode == .ask {
                note("原分工使用问答模式，成员只做只读分析。需要改文件可在输入框中切到编辑或开发模式。", Ink.muted)
            }
            if editing {
                note("已放入输入框。要采用调整后的分工，请从输入框发送。", Ink.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions(canStart: canStart) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { actions(canStart: canStart) }
            }.disabled(sending)
            errorMessage
        }
        .padding(13).frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.input, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Ink.rim))
    }

    private func chip(_ number: Int, _ member: TeamProposal.Member) -> some View {
        let off = !ws.isEnabled(member.provider)
        let expanded = expandedMember == member.id
        let name = AgentInfo.short(member.provider)
        let hint = expanded ? "收起分工" : "查看分工"
        let status = off ? "，已停用" : (turn.mode == .ask || member.readOnly ? "，只读" : "")
        let scope = member.writeScopes?.joined(separator: "、") ?? ""
        return Button {
            expandedMember = expanded ? nil : member.id
        } label: {
            HStack(spacing: 4) {
                Text("\(number) · " + name)
                if off {
                    Text("已停用").fixedSize()
                } else if turn.mode == .ask || member.readOnly {
                    Text("只读").foregroundStyle(Ink.muted).fixedSize()
                }
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
            }
            .font(.system(size: 12)).foregroundStyle(off ? Ink.amber : Ink.text)
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(off ? Ink.amber.opacity(0.12) : Ink.flat, in: Capsule())
            .overlay(Capsule().stroke(expanded ? Ink.accent : (off ? Ink.amber.opacity(0.5) : Ink.line)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(member.assignment + (scope.isEmpty ? "" : "\n文件范围 · " + scope))
        .accessibilityLabel(Text("第 \(number) 位，\(name)\(status)，\(member.assignment)"))
        .accessibilityHint(Text(hint))
        .accessibilityIdentifier("proposal.member." + member.id)
    }

    private func assignment(_ member: TeamProposal.Member) -> some View {
        let dependencies = Set(member.dependencies ?? [])
        let before = proposal.members.enumerated().compactMap { index, other in
            dependencies.contains(other.id) ? String(index + 1) : nil
        }
        return VStack(alignment: .leading, spacing: 5) {
            Text(member.assignment).font(.system(size: 13)).foregroundStyle(Ink.text)
            if let scopes = member.writeScopes, !scopes.isEmpty {
                note("文件范围 · " + scopes.joined(separator: "、"), Ink.muted)
            }
            if !before.isEmpty {
                note("等待第 " + before.joined(separator: "、") + " 位成员完成", Ink.muted)
            }
        }
        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    }

    private func note(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func actions(canStart: Bool) -> some View {
        Button(editing ? "按原分工开始" : proposal.isPool ? "开始开发" : "开始协作") {
            run {
                try await ws.startProposal(turn)
                if ws.library.selected == turn.sid { ws.scrollID += 1 }
            }
        }
        .buttonStyle(SolidStyle()).disabled(!canStart).opacity(canStart ? 1 : 0.5)
            .help("按这份分工派发给成员，完成后由 \(host) 汇总")
            .accessibilityIdentifier("proposal.start." + proposal.id)
        Button(editing ? "继续调整" : "调整") {
            error = ""
            if editing {
                // Reapplying the proposal would overwrite edited assignments and models.
                ws.focusID += 1
            } else {
                ws.adjustProposal(turn)
            }
        }.buttonStyle(SoftStyle())
            .help(editing ? "回到输入框，保留已调整的分工" : "放进输入框，可以改成员、模型和分工后再发送")
            .accessibilityIdentifier("proposal.adjust." + proposal.id)
        Button("忽略") { run { try await ws.dismissProposal(turn) } }.buttonStyle(SoftStyle())
            .accessibilityIdentifier("proposal.dismiss." + proposal.id)
    }

    private func run(_ work: @escaping () async throws -> Void) {
        guard !sending else { return }
        sending = true
        error = ""
        Task {
            do { try await work() } catch let failure { error = failure.localizedDescription }
            sending = false
        }
    }
}

/// Keep every invitee visible, including disabled members at the end of a long roster.
private struct ProposalRoster: Layout {
    private func frames(_ views: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0, bottom: CGFloat = 0
        return views.map { view in
            var size = view.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0 && x + size.width > width {
                x = 0
                y = bottom + 6
            }
            let rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
            bottom = max(bottom, rect.maxY)
            x = rect.maxX + 6
            return rect
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let cells = frames(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: cells.map(\.maxX).max() ?? 0, height: cells.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, rect) in zip(subviews, frames(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }
}

private struct ProposalMemberList<Chips: View>: View {
    @EnvironmentObject private var ws: Workspace
    let members: [TeamProposal.Member]
    let readOnly: Bool
    @ViewBuilder let chips: () -> Chips

    var body: some View {
        if members.count > 6 {
            let disabled = Set(members.map(\.provider)).filter { !ws.isEnabled($0) }
            ProposalDirectory(members: members, disabled: disabled, readOnly: readOnly)
        } else {
            ProposalRoster { chips() }
        }
    }
}

/// Keep the actions in reach. Filtering never changes the roster sent to the engine.
private struct ProposalDirectory: View {
    let members: [TeamProposal.Member]
    let disabled: Set<String>
    let readOnly: Bool
    @State private var query = ""
    @State private var onlyDisabled = false

    var body: some View {
        let term = query.trimmed
        let matches = members.indices.filter { index in
            let member = members[index]
            if onlyDisabled && !disabled.isEmpty && !disabled.contains(member.provider) { return false }
            return term.isEmpty || String(index + 1) == term
                || AgentInfo.short(member.provider).localizedCaseInsensitiveContains(term)
                || member.provider.localizedCaseInsensitiveContains(term)
                || member.assignment.localizedCaseInsensitiveContains(term)
                || (member.writeScopes ?? []).contains { $0.localizedCaseInsensitiveContains(term) }
        }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").accessibilityHidden(true)
                TextField("搜索编号、成员、分工或路径", text: $query)
                    .textFieldStyle(.plain).foregroundStyle(Ink.text).accessibilityLabel("搜索分工")
                    .accessibilityIdentifier("proposal.search")
                if !query.isEmpty {
                    IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 20) { query = "" }
                }
                Text("\(matches.count) / \(members.count)").monospacedDigit().fixedSize()
                    .accessibilityLabel("找到 \(matches.count) 位，共 \(members.count) 位")
            }.padding(.horizontal, 8).frame(height: 28)
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 6))
            if !disabled.isEmpty {
                Toggle("只看已停用成员", isOn: $onlyDisabled).toggleStyle(.checkbox)
                    .controlSize(.small).accessibilityIdentifier("proposal.disabledOnly")
            }
            if matches.isEmpty {
                Text("没有匹配的分工").frame(maxWidth: .infinity, minHeight: 52)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(matches, id: \.self) { index in
                            if index != matches.first { DividerLine() }
                            row(index, members[index])
                        }
                    }
                }
                .id(matches)
                .frame(height: CGFloat(min(matches.count, 4)) * 61 - 1)
                .scrollBounceBehavior(.basedOnSize)
            }
        }.font(.system(size: 12)).foregroundStyle(Ink.muted)
            .onChange(of: disabled) { _, ids in if ids.isEmpty { onlyDisabled = false } }
    }

    private func row(_ index: Int, _ member: TeamProposal.Member) -> some View {
        let off = disabled.contains(member.provider)
        let paths = (member.writeScopes ?? []).joined(separator: "、")
        let count = member.dependencies?.count ?? 0
        return HStack(alignment: .top, spacing: 8) {
            Text("\(index + 1)").monospacedDigit().frame(minWidth: 24, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(AgentInfo.short(member.provider)).fontWeight(.medium)
                        .foregroundStyle(Ink.text).lineLimit(1).truncationMode(.middle)
                    if off { Text("已停用").foregroundStyle(Ink.amber).fixedSize() }
                    else if readOnly || member.readOnly { Text("只读").fixedSize() }
                    if count > 0 { Text("前置 \(count) 项").fixedSize() }
                }
                Text(verbatim: member.assignment).lineLimit(1).foregroundStyle(Ink.text)
                if !paths.isEmpty {
                    Text(verbatim: paths).lineLimit(1).truncationMode(.middle)
                }
            }
        }.frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .padding(.vertical, 4).padding(.trailing, 8)
            .help(member.assignment + (paths.isEmpty ? "" : "\n范围 " + paths))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("proposal.member." + member.id)
    }
}

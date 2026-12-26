import SwiftUI

/// The host's proposal and the round it started, including starts from another device.
struct TeamProposalCard: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    let proposal: TeamProposal
    @State private var sending = false
    @State private var error = ""

    private var stopped: [String] {
        var names = [String]()
        for member in proposal.members where !ws.isEnabled(member.provider) {
            let name = AgentInfo.short(member.provider)
            if !names.contains(name) { names.append(name) }
        }
        return names
    }
    private var host: String { AgentInfo.short(turn.agent) }

    var body: some View {
        Group {
            switch proposal.state {
            case "started": started
            case "dismissed":
                HStack(spacing: 8) {
                    settled("person.2.slash", "已忽略这份分工建议。")
                    Button("恢复") { run { try await ws.dismissProposal(turn, reopen: true) } }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent).font(.system(size: 12)).fixedSize().disabled(sending)
                }
            default: open
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("proposal." + proposal.id)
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
                default: "协作进行中"
                }
                settled("person.2.fill", status)
                Button("查看协作") { ws.revealTurnID = id }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Ink.accent).fixedSize()
                    .accessibilityIdentifier("proposal.show." + proposal.id)
            }
        } else {
            settled("person.2.fill", "已按这份分工开始协作。")
        }
    }

    private var open: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Image(systemName: "person.2").foregroundStyle(Ink.accent)
                Text("\(host) 建议 \(proposal.members.count) 位成员协作").fontWeight(.medium)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if sending { Waiting(size: 12) }
            }.font(.system(size: 12.5))
            ProposalRoster {
                ForEach(Array(proposal.members.enumerated()), id: \.element.id) { index, member in
                    chip(index + 1, member)
                }
            }
            if !proposal.members.contains(where: { ws.isEnabled($0.provider) }) {
                note("建议的成员都已停用。请先在「智能体」中启用需要的成员。", Ink.amber)
            } else if !stopped.isEmpty {
                note(stopped.joined(separator: "、") + " 已停用。启用后再开始，或点「调整」换一位成员。", Ink.amber)
            } else if turn.mode == .ask {
                note("当前是问答模式，成员只做只读分析。需要改文件请点「调整」后切到编辑或开发模式。", Ink.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { actions }
            }.disabled(sending)
            if !error.isEmpty {
                Label(error, systemImage: "exclamationmark.circle").font(.system(size: 12))
                    .foregroundStyle(Ink.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(13).frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.input, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Ink.rim))
    }

    private func chip(_ number: Int, _ member: TeamProposal.Member) -> some View {
        let off = !ws.isEnabled(member.provider)
        let scope = member.writeScopes?.joined(separator: "、") ?? ""
        let name = AgentInfo.short(member.provider)
        let label = name + (off ? "，已停用" : "") + "，" + member.assignment
        let hint = member.assignment + (scope.isEmpty ? "" : "\n范围 " + scope)
        let content = HStack(spacing: 4) {
            Text("\(number) · " + name)
            if off { Text("已停用").fixedSize() }
            else if turn.mode == .ask || member.readOnly { Text("只读").foregroundStyle(Ink.muted).fixedSize() }
        }
        return content.font(.system(size: 12)).foregroundStyle(off ? Ink.amber : Ink.text)
        .lineLimit(1).truncationMode(.middle)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(off ? Ink.amber.opacity(0.12) : Ink.flat, in: Capsule())
        .overlay(Capsule().stroke(off ? Ink.amber.opacity(0.5) : Ink.line))
        .help(hint)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityIdentifier("proposal.member." + member.id)
    }

    private func note(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var actions: some View {
        Button("开始协作") {
            run {
                try await ws.startProposal(turn)
                ws.scrollID += 1
            }
        }
            .buttonStyle(SolidStyle()).disabled(!stopped.isEmpty).opacity(stopped.isEmpty ? 1 : 0.5)
            .help("按这份分工派发给成员，完成后由 \(host) 汇总")
            .accessibilityIdentifier("proposal.start." + proposal.id)
        Button("调整") { ws.adjustProposal(turn) }.buttonStyle(SoftStyle())
            .help("放进输入框，可以改成员、模型和分工后再发送")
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

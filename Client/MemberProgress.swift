import SwiftUI

extension Turn {
    // Dependencies use member IDs, not child job IDs. Match GuestReply's
    // per-provider numbering without scanning all the cards once per dependency.
    func memberWaitNote(for item: Step) -> String? {
        guard item.isWaitingForMember, !done, let ids = item.dependencies, !ids.isEmpty else { return nil }
        var missing = Set(ids)
        var counts = [String: Int]()
        var pending = [(provider: String, number: Int, status: String)]()
        for peer in blocks where peer.kind == "subagent" {
            let provider = peer.provider ?? ""
            counts[provider, default: 0] += 1
            guard let id = peer.memberID, missing.remove(id) != nil, peer.state != "ok" else { continue }
            let status: String
            switch peer.state {
            case "stopped": status = "已停止"
            case "error": status = "执行失败"
            default: status = peer.isWaitingForMember ? "等待前置任务" : peer.crewStatus ?? ""
            }
            pending.append((provider, counts[provider, default: 0], status))
        }
        var names = pending.map { peer in
            var name = peer.provider.isEmpty ? "受邀智能体" : AgentInfo.short(peer.provider)
            if counts[peer.provider, default: 0] > 1 { name += " \(peer.number)" }
            if !peer.status.isEmpty && peer.status != "执行中" { name += "（\(peer.status)）" }
            return name
        }
        if !missing.isEmpty { names.append("\(missing.count) 位成员状态不明") }
        return names.isEmpty ? "前置成员均已回复，等待派发" : "尚未就绪 · " + names.joined(separator: "、")
    }
}

// Keep the first minute's five-second precision. After that the label changes
// only on a minute/hour boundary measured from the actual update.
struct MemberAgeSchedule: TimelineSchedule {
    let stamp: TimeInterval

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> some Sequence<Date> {
        sequence(first: startDate) { date in
            let elapsed = max(0, date.timeIntervalSince1970 - stamp)
            let unit: TimeInterval = elapsed < 60 ? 5 : elapsed < 3600 ? 60 : 3600
            let next = max(10, ((elapsed / unit).rounded(.down) + 1) * unit)
            let boundary = Date(timeIntervalSince1970: stamp + next)
            // A Date round trip can fall just short of the same boundary.
            return boundary > date ? boundary : date.addingTimeInterval(0.001)
        }
    }
}

/// What one member is doing now. Collapsed cards show the newest step, an
/// expanded card lists the recent messages and tools until the reply arrives.
struct MemberProgress: View, Equatable {
    let ws: Workspace
    let item: Step
    let expanded: Bool
    let turnDone: Bool
    let owner: String
    let waiting: String?

    init(ws: Workspace, item: Step, expanded: Bool, turnDone: Bool, owner: String = "", waiting: String? = nil) {
        self.ws = ws
        self.item = item
        self.expanded = expanded
        self.turnDone = turnDone
        self.owner = owner
        self.waiting = waiting
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        let a = lhs.item, b = rhs.item
        guard lhs.ws === rhs.ws, lhs.expanded == rhs.expanded, lhs.turnDone == rhs.turnDone,
            lhs.owner == rhs.owner, lhs.waiting == rhs.waiting, a.id == b.id, a.provider == b.provider,
            a.state == b.state, a.crewStatus == b.crewStatus, a.updatedAt == b.updatedAt
        else { return false }
        if !lhs.expanded {
            let x = a.updates?.last, y = b.updates?.last
            return x?.kind == y?.kind && x?.state == y?.state && x?.name == y?.name
                && x?.commandTarget == y?.commandTarget && Workspace.sameDraftText(x?.body ?? "", y?.body ?? "")
        }
        guard a.detail.isEmpty == b.detail.isEmpty, a.earlierUpdates == b.earlierUpdates,
            a.updates == b.updates else { return false }
        return zip(a.updates ?? [], b.updates ?? []).allSatisfy { x, y in
            Workspace.sameDraftText(x.body, y.body) && Workspace.sameDraftText(x.detail, y.detail)
        }
    }

    // Commands and their output are only of interest while the turn is running.
    private var updates: [Step] {
        let all = item.updates ?? []
        guard turnDone else { return all }
        return all.filter { !$0.isTranscriptCommand }
    }
    private var working: Bool { !turnDone && item.state == "busy" && !item.isWaitingForMember && !item.isUnclaimed }
    private var reconnecting: Bool { working && item.crewStatus == "等待重连" }
    private var live: Bool {
        working && !reconnecting && item.crewStatus != "准备执行" && item.crewStatus != "接收改动"
            && item.crewStatus != "正在停止"
    }

    @ViewBuilder private var age: some View {
        if working, let stamp = item.updatedAt, stamp > 0, stamp <= Date.distantFuture.timeIntervalSince1970 {
            TimelineView(MemberAgeSchedule(stamp: stamp)) { context in
                Text(item.updateAge(at: context.date) ?? "").monospacedDigit().foregroundStyle(Ink.hint)
            }.fixedSize()
        }
    }

    // Keep the operation and the changing end of a streamed line or long path.
    private func preview(_ line: String) -> String {
        guard line.index(line.startIndex, offsetBy: 257, limitedBy: line.endIndex) != nil else { return line }
        return String(line.prefix(128)) + "…" + String(line.suffix(127))
    }

    // The collapsed line, also used for copying and accessibility, never
    // contains the command itself.
    private var latest: String? {
        guard let step = item.updates?.last else { return nil }
        guard step.isTranscriptCommand else {
            guard let text = item.latestUpdate else { return nil }
            if step.kind == "tool", step.state == "error" { return "失败 · " + text }
            if step.kind == "tool", step.state == "stopped" { return "已停止 · " + text }
            return text
        }
        switch step.state {
        case "busy": return live ? "正在执行命令" : "执行命令"
        case "ok": return "命令已执行"
        case "error": return "命令执行失败"
        case "stopped": return "命令已停止"
        default: return "执行命令"
        }
    }

    // A frozen snapshot cannot tell us whether its last tool is still running.
    private func displayedTool(_ step: Step) -> Step {
        guard step.state == "busy", !live else { return step }
        var snapshot = step
        snapshot.state = "snapshot"
        return snapshot
    }

    var body: some View {
        if let waiting {
            Text(verbatim: waiting).lineLimit(expanded ? nil : 2).fixedSize(horizontal: false, vertical: true)
                .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 4)
                .help(waiting).textSelection(.enabled).accessibilityIdentifier("memberWaiting-" + item.id)
        }
        if expanded {
            let updates = self.updates
            if !updates.isEmpty {
                recent(updates)
            } else if live && item.detail.isEmpty {
                Text("等待成员发来首条进展。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 4)
            }
        } else if working, let latest {
            HStack(spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(reconnecting ? "断线前" : "最新").fontWeight(.medium).foregroundStyle(Ink.muted).fixedSize()
                    Text(verbatim: preview(latest)).lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.text)
                    Spacer(minLength: 0)
                    age
                }.accessibilityElement(children: .combine)
                    .accessibilityIdentifier("memberLatest-" + item.id)
                    .contextMenu {
                        Button("复制最新进展") { ws.copy(latest) }
                    }
                    .accessibilityAction(named: "复制最新进展") { ws.copy(latest) }
                let title = owner.isEmpty ? "复制最新进展" : "复制 \(owner) 的最新进展"
                IconAction("doc.on.doc", title, size: 11, length: 22) { ws.copy(latest) }
                    .accessibilityIdentifier("copyMemberLatest-" + item.id)
            }.font(.system(size: 12)).padding(.horizontal, 4)
        }
    }

    private func recent(_ updates: [Step]) -> some View {
        let streamingID = live ? updates.last?.id : nil
        return VStack(alignment: .leading, spacing: 8) {
            DividerLine()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    progressTitle
                    earlier
                    Spacer(minLength: 0)
                    age
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        progressTitle
                        Spacer(minLength: 0)
                        age
                    }
                    earlier
                }
            }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 4)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(updates) { step in
                        if step.kind == "tool" {
                            ToolRow(ws: ws, item: displayedTool(step), jid: item.id, agent: item.provider ?? "")
                                .equatable()
                        } else {
                            MessageMarkdown(
                                text: step.body, streaming: step.id == streamingID
                            ).equatable().fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: 340).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("memberUpdates-" + item.id)
            DividerLine()
        }
    }

    private var progressTitle: some View {
        Text(progressLabel).fontWeight(.medium).fixedSize()
    }

    private var progressLabel: String {
        if reconnecting { return "断线前的进展" }
        if working { return "最新进展" }
        switch item.state {
        case "error": return "失败前的进展"
        case "stopped": return "停止前的进展"
        default: return "成员进展"
        }
    }

    @ViewBuilder private var earlier: some View {
        if let count = item.earlierUpdates, count > 0 {
            Text("更早的 \(count) 步未显示").fixedSize(horizontal: false, vertical: true)
        }
    }
}

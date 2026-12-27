import Foundation

struct TeamOverview: Codable, Equatable, Identifiable {
    let id, flow: String
    let members: [Member]
    var recommendedID: String?
    var explanation: String?
    var passed: Int?

    struct Member: Codable, Equatable, Identifiable {
        let id, sid, name, stage, status: String
        let running, delivered: Bool
        let model, assignment, preview, notice, issue, retry, hint: String?
        let timing, usage, snapshot: String?
        let attempts: Int?
        let recoverable: Bool?
        var verification: CandidateVerification?
        var needsReply: Bool?
        var phase: String?
        var inputSIDs, missingSIDs: [String]?

        var label: String {
            [stage, name, model == name ? nil : model].compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: " · ")
        }

        // Older Macs may offer a retry on a clarification-only result.
        var awaitingReply: Bool {
            needsReply == true || ["等我回答", "待批准", "等待你批准"].contains(status)
        }

        var progressLabel: String {
            if !running, !delivered, !awaitingReply {
                if ["已完成", "已结束", "已汇总"].contains(status) { return "已结束 · 未交付" }
                // Old hosts used this prefix even when the summary came back empty.
                if status.hasPrefix("已汇总 · ") {
                    return "已结束 · 未交付" + String(status.dropFirst("已汇总".count))
                }
            }
            return status
        }

        var recoveryAction: TurnAction? {
            guard !id.isEmpty, !sid.isEmpty, !running, !awaitingReply,
                verification?.state != "running" else { return nil }
            if recoverable == true { return .recover }
            guard let retry, !retry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .retryTeam
        }

        var actionLabel: String? {
            guard let action = recoveryAction else { return nil }
            return action == .recover ? "继续收取原任务" : retry
        }
    }

    var title: String {
        switch flow {
        case "parallel": return "直接并行"
        case "synthesis": return "并行后汇总"
        case "relay": return "顺序接力"
        case "review": return "先做后评"
        case "competition": return "方案竞赛"
        default: return "团队任务"
        }
    }

    var finished: Int { members.filter { !$0.running }.count }
    var delivered: Int { members.filter(\.delivered).count }
    var differentSnapshots: Bool { Set(members.compactMap(\.snapshot).filter { !$0.isEmpty }).count > 1 }
    var attempts: Int { members.reduce(0) { $0 + ($1.attempts ?? 0) } }

    func awaitingReply(_ member: Member, questions: [PhoneQuestion]) -> Bool {
        member.awaitingReply || questions.contains {
            $0.jid == member.id && $0.sid == member.sid && (($0.groupID ?? "").isEmpty || $0.groupID == id)
        }
    }

    // Preserve dispatch order and numbering. A blocked dependent can finish
    // without delivering anything, so prefer the upstream action over its hint.
    func focus(questions: [PhoneQuestion] = []) -> Member? {
        if let waiting = members.first(where: { awaitingReply($0, questions: questions) }) { return waiting }
        if let original = members.first(where: { $0.recoveryAction == .recover }) { return original }
        if flow == "competition", recommendedID != nil { return nil }
        if let failed = members.first(where: { !$0.delivered && $0.recoveryAction == .retryTeam }) { return failed }
        if let updated = members.first(where: { $0.recoveryAction == .retryTeam }) { return updated }
        if let blocked = members.first(where: {
            !$0.running && !$0.delivered && (!($0.issue ?? "").isEmpty || !($0.hint ?? "").isEmpty)
        }) {
            // A producer retry runs in its original session. The reviewers still
            // show their earlier errors until that new attempt has finished.
            let inputs = Set(blocked.inputSIDs ?? [])
            return members.first { $0.running && inputs.contains($0.sid) } ?? blocked
        }
        return members.first { $0.phase == "waiting" && dependencyNote(for: $0) != nil }
    }

    func dependencyNote(for member: Member) -> String? {
        // Missing results belong to the attempt being read. A peer may already
        // have delivered a newer result by the time the user sees this card.
        let missing = !(member.missingSIDs ?? []).isEmpty
        let blocked = member.phase == "error" && !member.delivered && member.recoveryAction == nil
        guard missing || member.phase == "waiting" || blocked else { return nil }
        let ids = Set((missing ? member.missingSIDs : member.inputSIDs) ?? [])
        let sources = members.filter {
            $0.sid != member.sid && ids.contains($0.sid) && (missing || $0.running || $0.awaitingReply)
        }
        guard !sources.isEmpty else { return nil }
        let names = sources.map { label(for: $0) }.joined(separator: "、")
        if missing { return "本次缺少「\(names)」的结果" }
        if blocked { return "「\(names)」还在处理，结束后再看能否重试本步。" }
        return "等待「\(names)」"
    }

    func recoveryAction(
        for member: Member, from displayed: TeamOverview, questions: [PhoneQuestion] = []
    ) -> TurnAction? {
        guard id == displayed.id, flow == displayed.flow, !awaitingReply(member, questions: questions),
            displayed.members.contains(member), members.first(where: { $0.sid == member.sid }) == member,
            let action = member.recoveryAction else { return nil }
        // The summary's task ID can stay the same while an upstream retry
        // replaces the inputs. Do not send a tap against a different plan.
        if action == .retryTeam, let inputs = member.inputSIDs {
            for sid in inputs {
                guard let original = displayed.members.first(where: { $0.sid == sid }),
                    let live = members.first(where: { $0.sid == sid }),
                    original.id == live.id, original.delivered == live.delivered else { return nil }
            }
        }
        return action
    }

    // The same Bot and model can fill two roles. Number them in dispatch
    // order, keyed by conversation rather than by the current attempt.
    func label(for member: Member) -> String {
        let label = member.label
        let matches = members.filter { $0.label == label }
        guard matches.count > 1, let index = matches.firstIndex(where: { $0.sid == member.sid }) else { return label }
        return label + " \(index + 1)"
    }
}

#if os(iOS)
    import SwiftUI

    struct TeamOverviewView: View {
        let team: TeamOverview
        @EnvironmentObject private var store: PhoneStore
        @Environment(\.dismiss) private var dismiss
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var working = Set<String>()

        var body: some View {
            ScrollViewReader { proxy in
                if let current = store.currentTeam, current.id == team.id {
                    let questions = store.questions
                    List {
                        Section {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(current.title).font(.headline)
                                ProgressView(
                                    value: Double(current.finished), total: Double(max(1, current.members.count)))
                                Text("\(current.finished) / \(current.members.count) 已结束 · \(current.delivered) 人已交付")
                                    .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                                    .accessibilityIdentifier("team.progress")
                                if let target = current.focus(questions: questions) {
                                    focusButton(target, in: current, questions: questions, proxy: proxy)
                                }
                                if current.flow == "competition" {
                                    if let passed = current.passed {
                                        Text("\(passed) 份方案有改动并通过验收").font(.subheadline.weight(.medium))
                                    }
                                    if let suggested = current.members.first(where: { $0.id == current.recommendedID })
                                    {
                                        let recommendation = "优先查看 " + current.label(for: suggested)
                                        Button {
                                            open(suggested, in: current, recommended: true)
                                        } label: {
                                            Label(recommendation, systemImage: "star")
                                                .font(.subheadline.bold()).multilineTextAlignment(.leading)
                                                .frame(minHeight: 44)
                                        }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel(Text(recommendation))
                                        .accessibilityHint("打开推荐方案的对话")
                                        .accessibilityIdentifier("team.recommended")
                                    }
                                    if let reason = current.explanation, !reason.isEmpty {
                                        Text(reason).font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }.padding(.vertical, 4)
                            if current.attempts > 0 {
                                NavigationLink {
                                    TeamUsageView(groupID: current.id)
                                } label: {
                                    Label("用量与耗时", systemImage: "chart.bar")
                                }
                                .accessibilityIdentifier("team.usage")
                            }
                        } footer: {
                            if current.differentSnapshots {
                                Label("成员开始时的项目内容不同，可对照各自的版本编号。", systemImage: "square.stack.3d.up")
                            }
                        }
                        // A retry replaces the task ID, not the member's place in the list.
                        ForEach(current.members, id: \.sid) { member in
                            Section {
                                memberView(member, in: current, questions: questions).id(member.sid)
                            }
                        }
                    }
                    .refreshable { await store.refresh() }
                } else {
                    ContentUnavailableView("团队信息已更新", systemImage: "person.2")
                }
            }
            .navigationTitle("对照本组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("team.close")
                }
            }
        }

        private func open(_ member: TeamOverview.Member, in current: TeamOverview, recommended: Bool = false) {
            guard store.openTeamTurn(member, in: current, recommended: recommended) else { return }
            dismiss()
        }

        private func focusButton(
            _ member: TeamOverview.Member, in current: TeamOverview, questions: [PhoneQuestion], proxy: ScrollViewProxy
        ) -> some View {
            let reply = current.awaitingReply(member, questions: questions)
            let detail = reply ? "待我处理"
                : (member.actionLabel.map { "可" + $0 } ?? current.dependencyNote(for: member) ?? member.progressLabel)
            return Button {
                if reply {
                    open(member, in: current)
                } else {
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(member.sid, anchor: .top) }
                }
            } label: {
                Label(current.label(for: member) + " · " + detail,
                      systemImage: reply ? "questionmark.bubble" : "arrow.down.to.line")
                    .multilineTextAlignment(.leading).font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityHint(reply ? "打开原任务" : "定位成员卡片，查看详情")
            .accessibilityIdentifier("team.focus")
        }

        private func memberView(
            _ member: TeamOverview.Member, in current: TeamOverview, questions: [PhoneQuestion]
        ) -> some View {
            VStack(alignment: .leading, spacing: 9) {
                Button {
                    open(member, in: current)
                } label: {
                    HStack {
                        Text(current.label(for: member)).font(.headline).multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        if store.currentSessionID == member.sid {
                            Text("当前").font(.caption).fixedSize()
                        } else {
                            Image(systemName: "chevron.right").font(.footnote.bold())
                        }
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityHint("打开这位成员的原任务")
                .accessibilityIdentifier("team.peer." + member.sid)
                Label(
                    member.progressLabel,
                    systemImage: member.running
                        ? "clock" : member.delivered ? "checkmark.circle" : "exclamationmark.circle"
                ).font(.subheadline.weight(.medium)).foregroundStyle(member.running ? Color.accentColor : .primary)
                memberEvidence(member, in: current)
                if let action = member.actionLabel, !current.awaitingReply(member, questions: questions) {
                    TeamRecoveryControl(member: member, team: current, action: action, working: $working)
                        .id([current.id, member.id, action, member.verification?.id ?? ""])
                }
                if current.differentSnapshots, let snapshot = member.snapshot, !snapshot.isEmpty {
                    Text("起始版本 " + snapshot).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if let assignment = member.assignment, !assignment.isEmpty {
                    Text(assignment).font(.subheadline).foregroundStyle(.secondary)
                }
                if let preview = member.preview, !preview.isEmpty {
                    Divider()
                    // The host already sends a bounded excerpt. Let it wrap at larger text sizes.
                    Text(verbatim: preview).font(.callout).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }.padding(.bottom, 6)
        }

        @ViewBuilder private func memberEvidence(_ member: TeamOverview.Member, in current: TeamOverview) -> some View {
            if let attempts = member.attempts, attempts > 1 {
                Text("本组累计 \(attempts) 次任务").font(.footnote).foregroundStyle(.secondary)
            }
            if let dependency = current.dependencyNote(for: member) {
                Text(dependency).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("team.inputs." + member.sid)
            }
            if let notice = member.notice { Text(notice).font(.subheadline).foregroundStyle(.secondary) }
            if let hint = member.hint { Text(hint).font(.subheadline).foregroundStyle(.secondary) }
            if let issue = member.issue, !issue.isEmpty {
                Text(issue).font(.subheadline).foregroundStyle(.red).textSelection(.enabled)
            }
            if let verification = member.verification {
                VerificationCard(check: verification).id(verification.id)
            }
        }
    }

    private struct TeamRecoveryControl: View {
        let member: TeamOverview.Member
        let team: TeamOverview
        let action: String
        @EnvironmentObject private var store: PhoneStore
        @Binding var working: Set<String>
        private var busy: Bool { working.contains(member.id) }
        @State private var checkOnly = false
        @State private var feedback = ""

        var body: some View {
            Button {
                submit()
            } label: {
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Label(checkOnly ? "核对原任务" : action, systemImage: checkOnly ? "arrow.triangle.2.circlepath"
                            : member.recoveryAction == .recover ? "tray.and.arrow.down" : "arrow.clockwise")
                }.frame(minHeight: 32)
            }
            .buttonStyle(.bordered).disabled(busy)
            .accessibilityHint(checkOnly ? "只同步进度" : member.recoveryAction == .recover
                ? "沿用原任务，不重新执行" : "仅为这一步创建新尝试")
            .accessibilityIdentifier("team.retry." + member.sid)
            if !feedback.isEmpty {
                Text(feedback).font(.footnote).foregroundStyle(checkOnly ? Color.secondary : .red)
                    .textSelection(.enabled).accessibilityIdentifier("team.feedback." + member.sid)
            }
        }

        private func refreshConfirmed() async -> Bool {
            let previous = store.lastUpdate
            let sid = store.currentSessionID
            await store.refresh()
            return store.issue.isEmpty && store.currentSessionID == sid && store.lastUpdate != previous
        }

        private func submit() {
            guard working.insert(member.id).inserted else { return }
            Task {
                defer { working.remove(member.id) }
                guard let current = store.currentTeam,
                    let operation = current.recoveryAction(for: member, from: team, questions: store.questions)
                else {
                    feedback = "这一步已更新，请查看当前结果。"
                    return
                }
                if checkOnly {
                    if await refreshConfirmed() {
                        checkOnly = false
                        feedback = ""
                    } else {
                        feedback = "进度还未同步。\(store.issue)"
                    }
                    return
                }
                feedback = ""
                do {
                    try await store.act(operation, id: member.id)
                    // An accepted action can precede the next visible task update.
                    // This control disappears when the attempt or action changes.
                    feedback = "电脑已受理，正在同步进度。"
                    checkOnly = true
                } catch LinkFailure.rejected(let reason) {
                    feedback = reason
                } catch {
                    // Do not repeat a write after a lost reply. Refresh the same
                    // session and let a new attempt replace this card.
                    guard store.currentTeam?.id == team.id else { return }
                    checkOnly = !(await refreshConfirmed())
                    feedback = checkOnly ? "等待电脑确认。\(store.issue)" : "未收到回执，已重新同步当前进度。"
                }
            }
        }
    }

    private struct TeamUsageView: View {
        let groupID: String
        @EnvironmentObject private var store: PhoneStore

        var body: some View {
            List {
                if let team = store.currentTeam, team.id == groupID {
                    Section {
                        ForEach(team.members, id: \.sid) { member in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(team.label(for: member)).font(.headline)
                                Text(member.progressLabel).font(.subheadline.weight(.medium))
                                if let timing = member.timing, !timing.isEmpty, timing != member.status {
                                    Text(timing).font(.subheadline).foregroundStyle(.secondary)
                                }
                                if let usage = member.usage, !usage.isEmpty {
                                    if let attempts = member.attempts, attempts > 1 {
                                        Text("\(attempts) 次用量合计").font(.subheadline.weight(.medium))
                                    }
                                    Text(usage).font(.subheadline)
                                } else if !member.running {
                                    Text("暂无用量记录").font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            .monospacedDigit().textSelection(.enabled).padding(.vertical, 5)
                        }
                    } header: {
                        Text("共 \(team.attempts) 次任务记录")
                    } footer: {
                        Text("耗时显示各成员最新一次任务。启动前含排队、等待和准备，启动后含执行与收取结果。用量按平台上报的 tokens 分列，含重跑。")
                    }
                } else {
                    ContentUnavailableView("团队信息已更新", systemImage: "person.2")
                }
            }
            .navigationTitle("用量与耗时")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.refresh() }
        }
    }
#endif

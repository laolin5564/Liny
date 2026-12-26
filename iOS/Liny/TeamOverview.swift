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

        var label: String {
            [stage, name, model == name ? nil : model].compactMap { $0 }.filter { !$0.isEmpty }
                .joined(separator: " · ")
        }

        var actionLabel: String? { recoverable == true ? "继续收取原任务" : retry }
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
        @State private var working = Set<String>()
        @State private var failures = [String: String]()

        var body: some View {
            Group {
                if let current = store.conversation?.team, current.id == team.id {
                    List {
                        Section {
                            VStack(alignment: .leading, spacing: 10) {
                                Text(current.title).font(.headline)
                                ProgressView(
                                    value: Double(current.finished), total: Double(max(1, current.members.count)))
                                Text("\(current.finished) / \(current.members.count) 已结束 · \(current.delivered) 人已交付")
                                    .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                                    .accessibilityIdentifier("team.progress")
                                if current.flow == "competition", let reason = current.explanation {
                                    if let passed = current.passed {
                                        Text("\(passed) 份方案有改动并通过验收").font(.subheadline.weight(.medium))
                                    }
                                    if let suggested = current.members.first(where: { $0.id == current.recommendedID })
                                    {
                                        let recommendation = "优先查看 " + current.label(for: suggested)
                                        Label(recommendation, systemImage: "star")
                                            .font(.subheadline.bold()).foregroundStyle(Color.accentColor)
                                            .accessibilityElement(children: .ignore)
                                            .accessibilityLabel(Text(recommendation))
                                            .accessibilityIdentifier("team.recommended")
                                    }
                                    Text(reason).font(.footnote).foregroundStyle(.secondary)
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
                        ForEach(current.members) { member in
                            Section {
                                memberView(member, in: current)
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

        private func memberView(_ member: TeamOverview.Member, in current: TeamOverview) -> some View {
            VStack(alignment: .leading, spacing: 9) {
                Button {
                    dismiss()
                    if store.currentSessionID != member.sid { store.switchPeer(to: member.sid) }
                } label: {
                    HStack {
                        Text(current.label(for: member)).font(.headline).multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        if store.currentSessionID == member.sid {
                            Text("当前").font(.caption)
                        } else {
                            Image(systemName: "chevron.right").font(.footnote.bold())
                        }
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityHint(store.currentSessionID == member.sid ? "返回当前对话" : "打开成员对话")
                .accessibilityIdentifier("team.peer." + member.sid)
                Label(
                    member.status,
                    systemImage: member.running
                        ? "clock" : member.delivered ? "checkmark.circle" : "exclamationmark.circle"
                ).font(.subheadline.weight(.medium)).foregroundStyle(member.running ? Color.accentColor : .primary)
                if current.differentSnapshots, let snapshot = member.snapshot, !snapshot.isEmpty {
                    Text("起始版本 " + snapshot).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                if let assignment = member.assignment, !assignment.isEmpty {
                    Text(assignment).font(.subheadline).foregroundStyle(.secondary)
                }
                if let preview = member.preview, !preview.isEmpty {
                    Divider()
                    Text(verbatim: preview).font(.callout).lineLimit(6).textSelection(.enabled)
                }
                if let issue = member.issue, !issue.isEmpty {
                    Text(issue).font(.subheadline).foregroundStyle(.red).textSelection(.enabled)
                }
                if let verification = member.verification {
                    VerificationCard(check: verification)
                }
                if let notice = member.notice { Text(notice).font(.subheadline).foregroundStyle(.secondary) }
                if let hint = member.hint { Text(hint).font(.subheadline).foregroundStyle(.secondary) }
                if let action = member.actionLabel, !action.isEmpty {
                    Button {
                        retry(member)
                    } label: {
                        if working.contains(member.id) {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(action, systemImage: "arrow.clockwise")
                        }
                    }
                    .buttonStyle(.bordered).disabled(working.contains(member.id))
                    .accessibilityIdentifier("team.retry." + member.sid)
                }
                if let message = failures[member.id] {
                    Text(message).font(.footnote).foregroundStyle(.red)
                }
            }.padding(.bottom, 6)
        }

        private func retry(_ member: TeamOverview.Member) {
            guard working.insert(member.id).inserted else { return }
            failures[member.id] = nil
            Task {
                defer { working.remove(member.id) }
                do {
                    try await store.act(member.recoverable == true ? .recover : .retryTeam, id: member.id)
                } catch {
                    failures[member.id] = error.localizedDescription
                    await store.refresh()
                }
            }
        }
    }

    private struct TeamUsageView: View {
        let groupID: String
        @EnvironmentObject private var store: PhoneStore

        var body: some View {
            List {
                if let team = store.conversation?.team, team.id == groupID {
                    Section {
                        ForEach(team.members) { member in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(team.label(for: member)).font(.headline)
                                Text(member.timing ?? member.status).font(.subheadline).foregroundStyle(.secondary)
                                if let usage = member.usage {
                                    if let attempts = member.attempts, attempts > 1 {
                                        Text("\(attempts) 次用量合计").font(.subheadline.weight(.medium))
                                    }
                                    Text(usage).font(.subheadline)
                                }
                            }
                            .monospacedDigit().textSelection(.enabled).padding(.vertical, 5)
                        }
                    } header: {
                        Text("共 \(team.attempts) 次任务记录")
                    } footer: {
                        Text("耗时显示各成员最新一次任务。启动前含排队、等待和准备，启动后含执行与收取结果。用量按平台上报的 tokens 分列，含重跑。")
                    }
                }
            }
            .navigationTitle("用量与耗时")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await store.refresh() }
        }
    }
#endif

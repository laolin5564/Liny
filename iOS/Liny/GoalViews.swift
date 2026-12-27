import Accessibility
import SwiftUI

extension Goal {
    var tint: Color {
        switch state {
        case "passed": .green
        case "blocked", "waiting": .orange
        case "paused", "cancelled": .secondary
        default: .accentColor
        }
    }
}

/// Form section shared by a new task and a reply. nil keeps an ordinary message.
struct GoalOptions: View {
    @Binding var command: String?
    var focusOnOpen = false
    @State private var suspendedCommand = ""
    @FocusState private var editing: Bool

    private var enabled: Binding<Bool> {
        Binding(
            get: { command != nil },
            set: { on in
                if on {
                    command = command ?? suspendedCommand
                    suspendedCommand = ""
                    editing = true
                } else if let current = command {
                    // Only the open form remembers a temporary toggle. Submission still sees nil.
                    suspendedCommand = current
                    editing = false
                    command = nil
                }
            })
    }

    var body: some View {
        Section {
            Toggle(isOn: enabled) {
                Label("目标模式", systemImage: "target")
            }
            .accessibilityIdentifier("goal.enabled")
            if let current = command {
                TextField(
                    "验收命令，例如 swift test",
                    text: Binding(
                        get: { command ?? "" },
                        // A field that is going away must not turn the goal back on.
                        set: { if command != nil { command = GoalCommand.plain($0) } }), axis: .vertical
                )
                .lineLimit(1...4).font(.callout.monospaced())
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($editing)
                .onAppear { if focusOnOpen && current.isEmpty { editing = true } }
                .accessibilityLabel("验收命令")
                .accessibilityIdentifier("goal.command")
            }
        } footer: {
            if let current = command {
                if current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("请输入每轮结束后要在电脑上运行的验收命令。关闭目标模式即可按普通任务发送。")
                } else {
                    Text("每轮结束后，电脑会运行这条命令，直到通过或需要你接手。若开启自动合并，验收通过后才会合并。")
                }
            }
        }
    }
}

struct GoalEditor: View {
    @Binding var command: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form { GoalOptions(command: $command, focusOnOpen: true) }
            .navigationTitle("目标模式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("goal.done")
                }
            }
    }
}

struct GoalCard: View {
    let turn: Turn
    let goal: Goal

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Label(goal.title, systemImage: goal.icon)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(goal.tint)
                Spacer(minLength: 4)
                Text("第 \(goal.round) 轮").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize()
            }
            if !goal.detail.isEmpty {
                Text(verbatim: goal.detail).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
            }
            GoalControls(turn: turn)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("goal.card." + goal.state)
    }
}

/// Stopping at once stays on the ordinary stop button. These act between rounds.
struct GoalControls: View {
    let turn: Turn
    @EnvironmentObject private var store: PhoneStore
    @State private var working = false
    @State private var resuming = false
    @State private var failure = ""

    var body: some View {
        if turn.canPauseGoal || turn.canResumeGoal {
            VStack(alignment: .leading, spacing: 6) {
                if turn.canPauseGoal {
                    Button {
                        pause()
                    } label: {
                        if working {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("正在请求暂停…")
                            }
                        } else {
                            Label("本轮后暂停", systemImage: "pause")
                        }
                    }
                    .disabled(working).accessibilityIdentifier("goal.pause")
                    if !failure.isEmpty {
                        Text(verbatim: failure).foregroundStyle(.red).textSelection(.enabled)
                    }
                } else if turn.canResumeGoal {
                    Button {
                        resuming = true
                    } label: {
                        Label("继续目标", systemImage: "play")
                    }
                    .accessibilityIdentifier("goal.resume")
                }
            }
            .font(.footnote).buttonStyle(.bordered)
            .onChange(of: turn.canPauseGoal) { failure = "" }
            .sheet(isPresented: $resuming) {
                NavigationStack { ResumeGoal(job: turn.id) }.presentationDetents([.medium, .large])
            }
        }
    }

    private func pause() {
        guard !working else { return }
        working = true
        failure = ""
        Task {
            defer { working = false }
            do { try await store.act(id: turn.id) { .pauseGoal(requestID: $0) } } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private struct ResumeGoal: View {
    let job: String
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        CrewComposer(
            title: "继续目标", prompt: "补充说明（可选）", action: "继续", draftKey: "resume:" + job, optional: true
        ) { text in
            try await store.act(id: job) { .resumeGoal(requestID: $0, text: text) }
            // A receipt can also mean the Mac tried and failed to start the next round.
            // CrewComposer clears the note only when this closure returns successfully.
            let turns = store.conversation?.timeline
            let previous = turns?.turn(id: job)?.goal
            let linked = previous?.nextJID?.isEmpty == false || turns?.contains { $0.goal?.previousJID == job } == true
            guard linked else {
                if let previous, previous.state == "blocked", !previous.detail.isEmpty {
                    throw LinkFailure.rejected(previous.detail)
                }
                throw LinkFailure.rejected("已收到电脑回执，尚未看到下一轮。补充说明已保留，请查看最新进展。")
            }
        } footer: {
            Text("可以说明调整后的做法、已处理的阻碍或新的限制。")
        }
    }
}

struct ProgressSheet: View {
    let sid: String
    let reveal: (String) -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if let detail = store.conversation, detail.session.id == sid {
                if let turn = detail.goalTurn, let goal = turn.goal { goalSection(turn, goal, detail) }
                if let index = detail.timeline.crew { crewSection(detail.timeline[index]) }
                if let journal = detail.journal, !journal.summary.isEmpty {
                    Section("关键进展") {
                        AnswerText(text: journal.summary).equatable()
                        let ids = Set(journal.sources)
                        ForEach(detail.timeline.rows.filter { ids.contains($0.id) }) { row in
                            let turn = detail.timeline[row.index]
                            link(turn.id, turn.prompt.isEmpty ? "查看来源" : turn.prompt, icon: "text.quote")
                        }
                    }
                }
            } else {
                ContentUnavailableView("进展已更新", systemImage: "clock.arrow.circlepath")
            }
        }
        .navigationTitle("进展")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }.accessibilityIdentifier("progress.done")
            }
        }
    }

    private func goalSection(_ turn: Turn, _ goal: Goal, _ detail: Conversation) -> some View {
        Section("目标") {
            VStack(alignment: .leading, spacing: 8) {
                Label(goal.title, systemImage: goal.icon).font(.headline).foregroundStyle(goal.tint)
                if !goal.objective.isEmpty {
                    Text(verbatim: goal.objective).textSelection(.enabled)
                }
                if !goal.detail.isEmpty {
                    Text(verbatim: goal.detail).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                }
                GoalControls(turn: turn).id("progress.controls." + turn.id)
            }
            .padding(.vertical, 4)
            LabeledContent("轮次") { Text("第 \(goal.round) 轮").monospacedDigit() }
            if !goal.command.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("验收命令").font(.subheadline)
                    Text(verbatim: goal.command).font(.callout.monospaced())
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            if let check = turn.verification { VerificationCard(check: check) }
            ForEach(detail.timeline.rows.filter { detail.timeline[$0.index].goal?.id == goal.id }) { row in
                let round = detail.timeline[row.index]
                if let item = round.goal {
                    link(round.id, "第 \(item.round) 轮 · \(item.title)", icon: item.icon)
                }
            }
        }
    }

    private func crewSection(_ turn: Turn) -> some View {
        let labels = store.catalog?.crewLabels(turn.steps?.filter { $0.kind == "subagent" } ?? []) ?? [:]
        return Section("协作成员") {
            ForEach(turn.crew) { step in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        AgentIcon(provider: step.provider ?? "", model: step.name ?? "")
                        Text(labels[step.id] ?? "成员").fontWeight(.medium)
                        Spacer(minLength: 4)
                        Text(step.executionLabel).foregroundStyle(.secondary)
                    }
                    if let merge = step.mergeLabel {
                        let warns = step.mergeNeedsAttention
                        Label(merge, systemImage: warns ? "exclamationmark.triangle" : "arrow.triangle.merge")
                            .font(.footnote).foregroundStyle(warns ? Color.orange : Color.secondary)
                    }
                    if !step.body.isEmpty {
                        Text(verbatim: step.body).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                .font(.subheadline).padding(.vertical, 3).accessibilityElement(children: .combine)
            }
            link(turn.id, "查看这轮任务", icon: "arrow.up.forward")
        }
    }

    private func link(_ job: String, _ title: String, icon: String) -> some View {
        Button {
            dismiss()
            reveal(job)
        } label: {
            Label {
                Text(verbatim: title).lineLimit(2).multilineTextAlignment(.leading)
            } icon: {
                Image(systemName: icon)
            }
        }
    }
}

struct GoalBanner: View {
    let alert: GoalAlert
    let remaining: Int
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: alert.goal.icon).font(.title3).foregroundStyle(alert.goal.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(alert.goal.title + (remaining > 0 ? " · 还有 \(remaining) 条" : "")).font(.footnote.bold())
                Text(verbatim: alert.sessionTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("查看") { store.openGoal(alert) }.font(.subheadline.weight(.medium))
                .frame(minHeight: 44).accessibilityIdentifier("goal.alert.open")
            Button {
                store.dismissGoal(alert)
            } label: {
                Image(systemName: "xmark").font(.footnote.bold()).foregroundStyle(.secondary)
                    .frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("关闭提示")
        }
        .padding(.horizontal).padding(.vertical, 3).background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("goal.alert")
        .onChange(of: alert.id, initial: true) {
            AccessibilityNotification.Announcement(alert.goal.title + "，" + alert.sessionTitle).post()
        }
    }
}

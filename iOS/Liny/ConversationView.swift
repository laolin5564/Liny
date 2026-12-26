import SwiftUI

struct ConversationView: View {
    let sid: String
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        Group {
            if let detail = store.conversation, detail.session.id == sid, let catalog = store.catalog {
                ThreadView(detail: detail, catalog: catalog)
                    .id(sid)
                    .navigationTitle(detail.session.displayTitle)
                    .toolbar {
                        ToolbarItem(placement: .principal) {
                            VStack(spacing: 1) {
                                Text(detail.session.displayTitle).font(.headline)
                                Text(catalog.projectLabel(detail.session.pid))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .lineLimit(1)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("thread.title")
                        }
                    }
            } else if !store.issue.isEmpty {
                ContentUnavailableView {
                    Label("无法读取对话", systemImage: "exclamationmark.bubble")
                } description: {
                    Text(store.issue)
                } actions: {
                    Button("重试") { Task { await store.refresh() } }
                }
            } else {
                ProgressView("正在读取对话…")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ThreadView: View {
    let detail: Conversation
    let catalog: Catalog
    @EnvironmentObject private var store: PhoneStore
    @State private var options = false
    @State private var inviting = false
    @State private var comparing = false
    @State private var picking = false
    @State private var settingGoal = false
    @State private var showingProgress = false
    @State private var revealed: String?
    @State private var submitting = false
    @State private var failure = ""
    @State private var following = true
    @FocusState private var focused: Bool
    @State private var keyboardTop: CGFloat = .greatestFiniteMagnitude
    @State private var bottom: CGFloat = 0

    // The store clears only a draft matching the acknowledged submission.
    // This view never writes over text entered after the request was sent.
    private var draft: Binding<String> {
        let id = detail.session.id
        return Binding(
            get: { store.replyDrafts[id] ?? "" },
            set: { value in
                store.replyDrafts[id] = value.isEmpty ? nil : value
            })
    }

    private var active: Turn? {
        detail.turns.first { $0.running && $0.phase != "queued" } ?? detail.turns.first(where: \.running)
    }

    private var members: Binding<[Target]> {
        let id = detail.session.id
        return Binding(
            get: { store.replyMembers[id] ?? [] },
            set: { store.replyMembers[id] = $0.isEmpty ? nil : $0 })
    }

    private var goalCommand: Binding<String?> {
        let id = detail.session.id
        return Binding(get: { store.replyGoals[id] }, set: { store.replyGoals[id] = $0 })
    }

    private var references: [SessionReference] { store.replyRefs[detail.session.id] ?? [] }

    private func setReferences(_ values: [SessionReference]) {
        // Compare the same bytes that were sent when a late receipt clears this draft.
        store.replyRefs[detail.session.id] = values.isEmpty ? nil : values.map(\.selection)
    }

    private var request: Submission {
        var value = reply.submission(prompt: draft.wrappedValue)
        value.collaborators = store.replyMembers[detail.session.id]
        value.goalCommand = goalCommand.wrappedValue.map(GoalCommand.clean)
        value.sessionRefs = store.replyRefs[detail.session.id]
        return value
    }

    private var problem: String? {
        request.workProblem(in: catalog) ?? catalog.modeIssue(reply.recipient)
    }

    private var steerTo: String? {
        guard let active, catalog.supportsOrchestration, members.wrappedValue.isEmpty, references.isEmpty,
            goalCommand.wrappedValue == nil,
            active.steerTarget?.matches(reply.recipient, in: catalog) == true
        else { return nil }
        return active.id
    }

    private var reply: ReplyPlan {
        let settings = store.replyOptions[detail.session.id]
        return ReplyPlan(
            session: detail.session, selection: settings?.target ?? detail.session.target,
            auto: settings?.auto ?? detail.session.auto, catalog: catalog)
    }

    private var settings: Binding<ReplyOptions> {
        let id = detail.session.id
        return Binding(
            get: { ReplyOptions(target: reply.recipient, auto: store.replyOptions[id]?.auto ?? detail.session.auto) },
            set: { new in
                let plan = ReplyPlan(session: detail.session, selection: new.target, auto: new.auto, catalog: catalog)
                store.replyOptions[id] = ReplyOptions(target: plan.recipient, auto: new.auto)
            })
    }

    var body: some View {
        VStack(spacing: 0) {
            if !store.issue.isEmpty {
                HStack {
                    Label(store.issue, systemImage: "wifi.exclamationmark")
                    Spacer()
                    Button("重试") { Task { await store.refresh() } }
                }
                .font(.footnote).padding(.horizontal).padding(.vertical, 8)
                .background(.bar)
            }
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    if let team = detail.team {
                        Button {
                            focused = false
                            comparing = true
                        } label: {
                            HStack {
                                Label(team.title, systemImage: "person.3")
                                Text("\(team.finished)/\(team.members.count)").monospacedDigit().foregroundStyle(
                                    Color.secondary)
                                Spacer(minLength: 4)
                                Text("对照本组")
                                Image(systemName: "chevron.right").font(.caption.bold())
                            }
                            .font(.subheadline).frame(minHeight: 44).padding(.horizontal)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("thread.team")
                        Divider()
                    }
                    if hasProgress {
                        progressButton
                        Divider()
                    }
                    if let review = detail.earlierReview {
                        Button {
                            focused = false
                            following = false
                            withAnimation { proxy.scrollTo(review.id, anchor: .top) }
                        } label: {
                            HStack {
                                Label("较早的任务 · " + review.reason, systemImage: "exclamationmark.circle")
                                Spacer()
                                Text("查看")
                                Image(systemName: "arrow.up")
                            }
                            .font(.subheadline).padding(.horizontal).frame(minHeight: 44)
                            .background(Color(.secondarySystemBackground))
                        }
                        .accessibilityIdentifier("thread.review")
                    }
                    timeline(proxy)
                    composer(proxy).fixedSize(horizontal: false, vertical: true)
                }
                .onChange(of: revealed) { _, job in
                    guard let job else { return }
                    revealed = nil
                    following = false
                    withAnimation { proxy.scrollTo(job, anchor: .top) }
                }
                // Keep the send button above the Chinese keyboard candidate bar.
                .padding(.bottom, max(0, bottom - keyboardTop))
                .onGeometryChange(for: CGFloat.self) {
                    $0.frame(in: .global).maxY
                } action: {
                    bottom = $0
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification))
                {
                    if let rect = $0.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect {
                        keyboardTop = rect.minY
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                    keyboardTop = .greatestFiniteMagnitude
                }
            }
        }
        .sheet(isPresented: $options) {
            NavigationStack {
                ReplyOptionsView(
                    catalog: catalog, session: detail.session,
                    target: settings.target, auto: settings.auto)
            }
        }
        .sheet(isPresented: $inviting) {
            NavigationStack {
                CollaborationEditor(catalog: catalog, host: reply.recipient, members: members)
            }
        }
        .sheet(isPresented: $comparing) {
            if let team = detail.team { NavigationStack { TeamOverviewView(team: team) } }
        }
        .background { workSheets }
    }

    private var workSheets: some View {
        Color.clear
            .sheet(isPresented: $picking) {
                SessionReferencePicker(catalog: catalog, selection: references, excluding: detail.session.id) { values in
                    setReferences(values)
                    if !values.isEmpty, draft.wrappedValue.hasSuffix("@") { draft.wrappedValue.removeLast() }
                }
            }
            .sheet(isPresented: $settingGoal) {
                NavigationStack { GoalEditor(command: goalCommand) }.presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showingProgress) {
                NavigationStack { ProgressSheet(sid: detail.session.id) { revealed = $0 } }
                    .presentationDetents([.medium, .large])
            }
    }

    private var hasProgress: Bool {
        detail.goalTurn != nil || detail.journal?.summary.isEmpty == false
            || detail.turns.last?.crew.isEmpty == false
    }

    private var progressButton: some View {
        let goal = detail.goalTurn?.goal
        return Button {
            focused = false
            showingProgress = true
        } label: {
            HStack(spacing: 8) {
                if let goal {
                    Label("目标 · " + goal.title, systemImage: goal.icon).foregroundStyle(goal.tint)
                    Text("第 \(goal.round) 轮").monospacedDigit().foregroundStyle(Color.secondary)
                } else {
                    Label("会话进展", systemImage: "list.bullet.clipboard")
                }
                Spacer(minLength: 4)
                Text("查看进展")
                Image(systemName: "chevron.right").font(.caption.bold())
            }
            .font(.subheadline).lineLimit(1).frame(minHeight: 44).padding(.horizontal).contentShape(Rectangle())
        }
        .accessibilityIdentifier("thread.progress")
    }

    private var workMenu: some View {
        Menu {
            Button("引用其他对话", systemImage: "at") {
                focused = false
                picking = true
            }
            .accessibilityIdentifier("reply.mention")
            if detail.session.pid != "scratch" {
                Button(goalCommand.wrappedValue == nil ? "设为目标" : "编辑目标", systemImage: "target") {
                    focused = false
                    if goalCommand.wrappedValue == nil { goalCommand.wrappedValue = "" }
                    settingGoal = true
                }
                .accessibilityIdentifier("reply.goal")
            }
        } label: {
            Image(systemName: "plus").font(.body.weight(.medium)).frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(submitting)
        .accessibilityLabel("添加引用或目标")
        .accessibilityIdentifier("reply.add")
    }

    @ViewBuilder private var additions: some View {
        if let command = goalCommand.wrappedValue {
            HStack(spacing: 8) {
                Button {
                    focused = false
                    settingGoal = true
                } label: {
                    HStack(spacing: 6) {
                        Label("目标", systemImage: "target").foregroundStyle(.tint)
                        Text(verbatim: command.isEmpty ? "填写验收命令" : command).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(Color.secondary)
                    }
                    .frame(minHeight: 40).contentShape(Rectangle())
                }
                Spacer(minLength: 0)
                Button {
                    goalCommand.wrappedValue = nil
                } label: {
                    Image(systemName: "xmark").font(.caption2.bold()).foregroundStyle(Color.secondary)
                        .frame(width: 36, height: 40).contentShape(Rectangle())
                }
                .accessibilityLabel("取消目标模式")
            }
            .font(.footnote).buttonStyle(.plain).disabled(submitting).padding(.horizontal)
        }
        if !references.isEmpty {
            ReferenceChips(references: references) { item in
                setReferences(references.filter { $0.id != item.id })
            }
            .disabled(submitting).padding(.bottom, 6)
        }
        if let problem {
            Label(problem, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal).padding(.bottom, 6)
                .accessibilityIdentifier("reply.problem")
        }
    }

    private func timeline(_ proxy: ScrollViewProxy) -> some View {
        let activeID = active?.id
        return GeometryReader { viewport in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(detail.turns) { turn in
                        let agent = catalog.providers.first { $0.id == turn.provider }?.title ?? turn.provider
                        TurnView(turn: turn, agent: agent, sid: detail.session.id, showsStop: activeID != turn.id)
                            .equatable().id(turn.id)
                    }
                }
                .padding(.horizontal).padding(.top, 16)
                .onGeometryChange(for: Bool.self) {
                    $0.frame(in: .scrollView).maxY <= viewport.size.height + 48
                } action: { nearEnd in
                    following = nearEnd
                }
                Color.clear.frame(height: 12).id("thread-end")
            }
            .overlay {
                if detail.turns.isEmpty {
                    ContentUnavailableView(
                        "还没有消息", systemImage: "bubble.left.and.bubble.right",
                        description: Text("在下方输入第一条消息。"))
                }
            }
            .overlay(alignment: .bottom) {
                if !following {
                    Button {
                        withAnimation { jumpToEnd(proxy) }
                    } label: {
                        Image(systemName: "arrow.down").font(.body.bold()).frame(width: 44, height: 44)
                            .background(.regularMaterial, in: Circle()).shadow(color: .black.opacity(0.1), radius: 3)
                    }
                    .padding(.bottom, 8)
                    .accessibilityLabel("回到最新消息")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await store.refresh() }
            .onChange(of: detail.turns, initial: true) { _, _ in
                if let job = store.revealQuestionJob, detail.turns.contains(where: { $0.id == job }) {
                    store.revealQuestionJob = nil
                    following = false
                    proxy.scrollTo(job, anchor: .bottom)
                } else if following {
                    jumpToEnd(proxy)
                }
            }
            .onChange(of: viewport.size.height) { _, _ in
                if following { jumpToEnd(proxy) }
            }
        }
    }

    private func jumpToEnd(_ proxy: ScrollViewProxy) {
        following = true
        proxy.scrollTo("thread-end", anchor: .bottom)
    }

    private func composer(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            if let active {
                HStack(spacing: 8) {
                    if active.approval != nil {
                        Button {
                            focused = false
                            following = false
                            withAnimation { proxy.scrollTo(active.id, anchor: .bottom) }
                        } label: {
                            Label("查看批准请求", systemImage: "hand.raised")
                        }
                    } else if let hint = approvalHint(for: active.status) {
                        Label(hint, systemImage: "laptopcomputer").foregroundStyle(.tint)
                    } else {
                        ProgressView().controlSize(.small)
                        Text(active.activity.isEmpty ? active.status : active.activity).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    if active.canCancel {
                        TaskActions(turn: active, stopOnly: true).id(active.id)
                    }
                }
                .font(.footnote).frame(minHeight: 42).padding(.horizontal)
            }
            if !failure.isEmpty {
                HStack {
                    Text(failure).font(.footnote).foregroundStyle(.red)
                    Spacer()
                    Button {
                        failure = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .accessibilityLabel("关闭错误提示")
                }.padding(.horizontal).padding(.top, 8)
            }
            HStack(spacing: 8) {
                Button {
                    focused = false
                    options = true
                } label: {
                    HStack(spacing: 5) {
                        AgentIcon(provider: reply.recipient.provider, model: reply.recipient.model, size: 16)
                        Text(catalog.name(reply.recipient)).fontWeight(.medium).layoutPriority(1)
                        Text(optionSummary).foregroundStyle(Color.secondary)
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("reply.options")
                Spacer(minLength: 0)
                if catalog.supportsOrchestration || !members.wrappedValue.isEmpty {
                    Button {
                        focused = false
                        inviting = true
                    } label: {
                        let count = members.wrappedValue.count
                        Label(count == 0 ? "协作" : "\(count) 位助手", systemImage: "person.2")
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("reply.collaboration")
                    .layoutPriority(2)
                }
            }
            .lineLimit(1).font(.footnote).disabled(submitting)
            .padding(.horizontal)
            additions
            HStack(alignment: .bottom, spacing: 6) {
                if catalog.supportsLiny2 { workMenu }
                TextField(active == nil ? "继续对话" : "追加需求", text: draft, axis: .vertical)
                    .lineLimit(1...6)
                    .focused($focused)
                    .disabled(submitting)
                    .accessibilityIdentifier("reply.prompt")
                    .padding(.vertical, 11).padding(.leading, catalog.supportsLiny2 ? 0 : 14)
                    .onChange(of: draft.wrappedValue) { old, new in
                        if catalog.supportsLiny2, focused, opensMention(from: old, to: new) {
                            focused = false
                            picking = true
                        }
                    }
                if let steerTo {
                    Button {
                        send(proxy, steerTo: steerTo)
                    } label: {
                        Text("引导").font(.subheadline.weight(.medium))
                            .fixedSize().frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("引导当前任务").accessibilityIdentifier("reply.steer")
                    .disabled(!canSend)
                    Divider().frame(height: 20).padding(.bottom, 12)
                }
                Button {
                    send(proxy)
                } label: {
                    Group {
                        if submitting {
                            ProgressView()
                        } else if active != nil {
                            Text("排队").font(.subheadline.weight(.semibold)).fixedSize()
                        } else {
                            Image(systemName: "arrow.up.circle.fill").font(.system(size: 33))
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(canSend ? Color.accentColor : Color.secondary.opacity(0.5))
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityLabel(active == nil ? "发送消息" : "排队发送")
                .padding(.trailing, active == nil ? 0 : 6)
                .accessibilityIdentifier("reply.send")
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22))
            .padding(.horizontal, 12).padding(.bottom, 8)
        }
        .background(.background)
    }

    private var optionSummary: String {
        let plan = reply
        let recipient = plan.recipient
        let mode = ["ask": "问答", "agent": "开发", "edit": "编辑"][recipient.mode] ?? recipient.mode
        let merge = recipient.mode == "ask" ? "" : (plan.auto ? "自动合并" : "手动合并")
        let effort = recipient.effort.isEmpty ? "" : strength(recipient.effort)
        return [recipient.model, effort, mode, merge].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var canSend: Bool {
        !submitting && !store.sending && store.pending == nil
            && !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && problem == nil
    }

    private func send(_ proxy: ScrollViewProxy, steerTo: String? = nil) {
        guard canSend else { return }
        var value = self.request
        value.steerTo = steerTo
        let request = value
        failure = ""
        submitting = true
        focused = false
        jumpToEnd(proxy)
        Task {
            defer { submitting = false }
            do {
                try await store.send(request)
            } catch {
                // The shared outbox owns uncertain deliveries and retries the original request ID.
                if store.pending?.requestID != request.requestID {
                    failure = error.localizedDescription
                }
            }
        }
    }
}

private struct TurnView: View, Equatable {
    let turn: Turn
    let agent: String
    let sid: String
    let showsStop: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            request
            HStack(spacing: 6) {
                AgentIcon(provider: turn.provider, model: turn.model)
                Text(turn.botName.isEmpty ? agent : turn.botName).fontWeight(.semibold)
                if turn.model != agent {
                    Text(turn.model).foregroundStyle(.secondary).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Text(status).foregroundStyle(turn.running ? Color.accentColor : .secondary)
                    .layoutPriority(1)
            }
            .font(.footnote).lineLimit(1)
            let role = [turn.stage, turn.assignment].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            if !role.isEmpty {
                Text(role).font(.subheadline).foregroundStyle(.secondary)
            }
            if let steps = turn.steps {
                ForEach(steps) { step in
                    switch step.kind {
                    case "text": AnswerText(text: step.body).equatable()
                    case "steer": SteeringNote(step: step, sid: sid)
                    case "subagent", "consult": GuestReply(step: step, turn: turn, sid: sid)
                    default: EmptyView()
                    }
                }
            } else if !turn.answer.isEmpty {
                AnswerText(text: turn.answer).equatable()
            }
            CrewFooter(turn: turn, sid: sid)
            if let goal = turn.goal { GoalCard(turn: turn, goal: goal) }
            TurnQuestions(turn: turn, sid: sid)
            if !turn.error.isEmpty {
                Label(turn.error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    .font(.callout).textSelection(.enabled)
                if turn.phase == "rejected" && !turn.prompt.isEmpty {
                    RestorePrompt(sid: sid, text: turn.prompt)
                }
            }
            Group {
                if let check = turn.verification {
                    VerificationCard(check: check).id(check.id)
                }
                if !turn.files.isEmpty {
                    ChangedFiles(turn: turn)
                }
            }
            HStack(spacing: 8) {
                let reply = turn.replyText
                if !reply.isEmpty {
                    CopyButton(value: reply, title: "复制回复")
                    ReplyMenu(text: reply, sid: sid)
                }
                Spacer()
                if (showsStop && turn.canCancel) || turn.canUndo || turn.canApply
                    || turn.recoverable == true || turn.promoteTo != nil
                {
                    TaskActions(turn: turn, stopOnly: false)
                }
            }.font(.footnote)
        }
    }

    @ViewBuilder private var request: some View {
        if !turn.prompt.isEmpty {
            Text(verbatim: turn.prompt).textSelection(.enabled)
                .padding(.vertical, 10).padding(.horizontal, 14)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
                .padding(.leading, 25).frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.bottom, turn.sessionRefs?.isEmpty == false ? 0 : 6)
        }
        if let references = turn.sessionRefs, !references.isEmpty {
            SentReferences(references: references).padding(.bottom, 6)
        }
    }

    private var status: String {
        switch turn.localOp {
        case "apply": return "正在合并"
        case "undo": return "正在撤回"
        case "cancel": return "正在停止"
        default: return turn.approval != nil ? "待批准" : approvalHint(for: turn.status) ?? turn.status
        }
    }
}

private struct TaskActions: View {
    let turn: Turn
    let stopOnly: Bool
    @EnvironmentObject private var store: PhoneStore
    @State private var working: TurnAction?
    @State private var failure = ""

    var body: some View {
        VStack(alignment: .trailing) {
            HStack {
                if let target = turn.promoteTo, !stopOnly {
                    action(.promote(to: target), "立即引导", "arrow.turn.up.left")
                }
                if turn.canCancel {
                    action(.cancel, turn.phase == "queued" ? "取消排队" : "停止", "stop.fill")
                }
                if !stopOnly {
                    if turn.recoverable == true { action(.recover, "继续收取原任务", "arrow.clockwise") }
                    if turn.canUndo { action(.undo, "撤回", "arrow.uturn.backward") }
                    if turn.canApply { action(.apply, "合并", "checkmark") }
                }
            }
            .disabled(working != nil || !(turn.localOp ?? "").isEmpty)
            if !failure.isEmpty {
                Text(failure).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private func action(_ op: TurnAction, _ title: String, _ icon: String) -> some View {
        Button {
            guard working == nil else { return }
            failure = ""
            working = op
            Task {
                defer { working = nil }
                do { try await store.act(op, id: turn.id) } catch { failure = error.localizedDescription }
            }
        } label: {
            if working == op {
                ProgressView().controlSize(.small)
            } else {
                Label(title, systemImage: icon)
            }
        }
        .buttonStyle(.bordered)
        .tint(op == .cancel ? .red : .accentColor)
        .accessibilityIdentifier("turn.\(op.name)")
    }
}

struct CopyButton: View {
    let value: String
    let title: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = value
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .frame(minWidth: 36, minHeight: 36).contentShape(Rectangle())
        }
        .foregroundStyle(.secondary).accessibilityLabel(copied ? "已复制" : title)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

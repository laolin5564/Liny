import SwiftUI

struct ConversationView: View {
    let sid: String
    @EnvironmentObject private var store: PhoneStore
    @State private var index = ThreadIndex.Cache()

    var body: some View {
        Group {
            if let detail = store.conversation, detail.session.id == sid, let catalog = store.catalog {
                ThreadView(detail: detail, catalog: catalog, index: index.read(detail, revision: store.turnsRevision))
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

// Keyboard, draft and scroll changes all invalidate the view. Keep the navigation
// targets for one snapshot, without retaining another copy of the transcript.
private struct ThreadIndex {
    let revision: Int
    let active: Int?
    let goal: Int?
    let reviews: TurnReviewIndex
    let hasCrew: Bool

    final class Cache {
        private struct Key: Equatable {
            let sid: String
            let revision, count: Int
            let attentionID, attentionReason: String?
        }

        private var last: (key: Key, index: ThreadIndex)?

        func read(_ detail: Conversation, revision: Int) -> ThreadIndex {
            let session = detail.session
            // Even a turnsUnchanged reply may carry a new attention target.
            let key = Key(
                sid: session.id, revision: revision, count: detail.timeline.count,
                attentionID: session.attentionID, attentionReason: session.attentionReason)
            if let last, last.key == key { return last.index }
            let turns = detail.timeline
            let index = ThreadIndex(
                revision: revision, active: turns.active, goal: turns.goal,
                reviews: TurnReviewIndex(detail), hasCrew: turns.last?.hasCrewMember == true)
            last = (key, index)
            return index
        }
    }
}

private struct ThreadView: View {
    let detail: Conversation
    let catalog: Catalog
    let index: ThreadIndex
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var options = false
    @State private var inviting = false
    @State private var comparing = false
    @State private var picking: ReferencePickerRequest?
    @State private var imageInput = PhoneImageInput()
    @State private var settingGoal = false
    @State private var showingProgress = false
    @State private var finding = false
    @State private var reviewingFiles = false
    @StateObject private var fileRequests = TurnFileRequests()
    @State private var beforeSearch: ThreadReadingAnchor?
    @State private var beforeKeyboardResize: ThreadReadingAnchor?
    @State private var refocusAfterFind = false
    @State private var revealed: String?
    @State private var submitting = false
    @State private var failure = ""
    @Environment(\.scenePhase) private var scenePhase
    @State private var reading = ThreadReadingTracker()
    @State private var restoreRequest: ThreadReadingAnchor?
    @State private var following = true
    @State private var endRequest = 0
    @State private var resolveLastTurn = false
    @State private var missedRequest: Int?
    @State private var lastPosition: ThreadPosition?
    @State private var scrolling = false
    @GestureState private var draggingThread = false
    @State private var focused = false
    @State private var composing = false
    @State private var keyboardTop: CGFloat = .greatestFiniteMagnitude
    @State private var bottom: CGFloat = 0

    private var compactWriting: Bool {
        focused && verticalSize == .compact && keyboardTop != .greatestFiniteMagnitude
    }

    // The store clears only a draft matching the acknowledged submission.
    // This view never writes over text entered after the request was sent.
    private var draft: Binding<String> {
        let id = detail.session.id
        let pairing = store.draftSession
        return Binding(
            get: { store.replyDrafts[id] ?? "" },
            set: { value in
                guard pairing == store.draftSession else { return }
                store.replyDrafts[id] = value.isEmpty ? nil : value
            })
    }

    private var selection: Binding<NSRange?> {
        let id = detail.session.id
        let pairing = store.draftSession
        return Binding(
            get: { store.replySelections[id] },
            set: { range in
                guard pairing == store.draftSession else { return }
                store.replySelections[id] = range
            })
    }

    private var active: Turn? {
        index.active.map { detail.timeline[$0] }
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

    private var imageDraft: Binding<PhoneImageDraft> {
        let id = detail.session.id
        let pairing = store.draftSession
        return Binding(
            get: { store.replyImages[id] ?? PhoneImageDraft() },
            set: { value in
                guard pairing == store.draftSession else { return }
                store.replyImages[id] = value.isEmpty ? nil : value
            })
    }

    private var request: Submission {
        var value = reply.submission(prompt: draft.wrappedValue)
        value.images = imageDraft.wrappedValue.attachments
        value.collaborators = store.replyMembers[detail.session.id]
        value.goalCommand = goalCommand.wrappedValue.map(GoalCommand.clean)
        value.sessionRefs = store.replyRefs[detail.session.id]
        return value
    }

    private var problem: String? {
        if let saved = store.optionsForReply(detail.session.id)?.target {
            if !saved.botID.isEmpty && !detail.session.usesAssignment(for: saved) {
                guard let bot = catalog.bots.first(where: { $0.id == saved.botID }) else {
                    return "草稿中的 Bot 已移除，请在续聊设置中重新选择。"
                }
                if saved.configuration != bot.target { return "Bot 的配置已更新，请在续聊设置中查看。" }
            } else if saved.botID.isEmpty && !catalog.providers.contains(where: { $0.id == saved.provider }) {
                return "草稿中的智能体已移除，请在续聊设置中重新选择。"
            }
        }
        let value = request
        return value.imageProblem(in: catalog) ?? value.workProblem(in: catalog) ?? catalog.modeIssue(reply.recipient)
    }

    private var steerTo: String? {
        guard let active, catalog.supportsOrchestration, members.wrappedValue.isEmpty, references.isEmpty,
            goalCommand.wrappedValue == nil, imageDraft.wrappedValue.items.isEmpty,
            active.steerTarget?.matches(reply.recipient, in: catalog) == true
        else { return nil }
        return active.id
    }

    private var reply: ReplyPlan {
        let settings = store.optionsForReply(detail.session.id)
        return ReplyPlan(
            session: detail.session, selection: settings?.target ?? detail.session.target,
            auto: settings?.auto ?? detail.session.auto, catalog: catalog)
    }

    private var settings: Binding<ReplyOptions> {
        let id = detail.session.id
        return Binding(
            get: { store.optionsForReply(id) ?? ReplyOptions(target: reply.recipient, auto: detail.session.auto) },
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
                    if let team = detail.team, !compactWriting {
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
                    if hasProgress && !compactWriting {
                        progressButton
                        Divider()
                    }
                    if let review = index.reviews.primary, !compactWriting {
                        Button {
                            focused = false
                            reading.interrupt()
                            following = false
                            withAnimation(reduceMotion ? nil : .default) {
                                proxy.scrollTo(review.id, anchor: review.files ? .bottom : .top)
                            }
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
                    guard let job, store.currentSessionID == detail.session.id else { return }
                    revealed = nil
                    guard detail.timeline.position(of: job) != nil else { return }
                    reading.interrupt()
                    following = false
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(job, anchor: .top) }
                }
                // Keep the send button above the Chinese keyboard candidate bar.
                .padding(.bottom, focused ? max(0, bottom - keyboardTop) : 0)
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
                    if !following, !scrolling, !draggingThread, !reading.moving,
                        beforeSearch == nil, reading.restoring == nil, restoreRequest == nil,
                        store.currentSessionID == detail.session.id, store.revealQuestionJob == nil
                    {
                        beforeKeyboardResize = reading.holdPosition()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidChangeFrameNotification)) { _ in
                    defer { beforeKeyboardResize = nil }
                    // A drag, search result or explicit jump cancels the saved position.
                    guard let anchor = beforeKeyboardResize, reading.restoring == anchor,
                        !following, beforeSearch == nil, store.currentSessionID == detail.session.id else { return }
                    restoreRequest = anchor
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
                    keyboardTop = .greatestFiniteMagnitude
                }
            }
        }
        .toolbar {
            if index.reviews.hasResults {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("文件结果", systemImage: "doc.text.magnifyingglass") {
                        focused = false
                        reviewingFiles = true
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityValue("\(index.reviews.waiting.count) 轮待处理")
                    .accessibilityIdentifier("thread.reviews")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("查找正文", systemImage: "magnifyingglass") {
                    beforeSearch = following ? nil : reading.holdPosition()
                    refocusAfterFind = focused
                    focused = false
                    finding = true
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("f")
                .accessibilityIdentifier("thread.find")
            }
        }
        .sheet(isPresented: $finding, onDismiss: {
            guard store.currentSessionID == detail.session.id else { return }
            focused = refocusAfterFind
            defer { beforeSearch = nil }
            if let anchor = beforeSearch, detail.timeline.position(of: anchor.turnID) != nil,
                store.revealQuestionJob == nil
            {
                following = false
                reading.resumeAfterSearch(anchor)
                restoreRequest = anchor
            } else if following {
                jumpToEnd()
            } else if beforeSearch != nil {
                reading.interrupt()
            }
        }) {
            ThreadFindSheet(sid: detail.session.id)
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
        .environmentObject(fileRequests)
        .environment(\.focusQuotedReply, { sid in
            guard sid == detail.session.id, store.currentSessionID == sid else { return }
            focused = true
        })
        .onChange(of: index.revision) { _, _ in fileRequests.reconcile(detail.timeline) }
    }

    private var workSheets: some View {
        Color.clear
            .sheet(item: $picking) { request in
                SessionReferencePicker(catalog: catalog, selection: references, excluding: detail.session.id) {
                    values in
                    setReferences(values)
                    if request.shouldRemoveTrigger(from: draft.wrappedValue, hasSelection: !values.isEmpty) {
                        draft.wrappedValue.removeLast()
                    }
                }
            }
            .sheet(isPresented: $reviewingFiles) {
                NavigationStack { TurnReviewHistory(sid: detail.session.id) }
                    .presentationDetents([.medium, .large])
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
        index.goal != nil || detail.journal?.summary.isEmpty == false || index.hasCrew
    }

    private var progressButton: some View {
        let goal = index.goal.flatMap { detail.timeline[$0].goal }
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
            PhoneImageActions(input: $imageInput)
            if catalog.supportsLiny2 {
                Button("引用其他对话", systemImage: "at") {
                    focused = false
                    picking = ReferencePickerRequest()
                }
                .accessibilityIdentifier("reply.mention")
            }
            if catalog.supportsLiny2, detail.session.pid != "scratch" {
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
        .accessibilityLabel(catalog.supportsLiny2 ? "添加图片、引用或目标" : "添加图片")
        .accessibilityIdentifier("reply.add")
    }

    @ViewBuilder private var additions: some View {
        if !compactWriting, let command = goalCommand.wrappedValue {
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
        if !compactWriting, !references.isEmpty {
            ReferenceChips(references: references) { item in
                setReferences(references.filter { $0.id != item.id })
            }
            .disabled(submitting).padding(.bottom, 6)
        }
        if let problem {
            Label(problem, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.secondary)
                .lineLimit(compactWriting ? 1 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal).padding(.bottom, 6)
                .accessibilityIdentifier("reply.problem")
        }
    }

    private func timeline(_ proxy: ScrollViewProxy) -> some View {
        let pinEnd = following && !scrolling && !draggingThread && restoreRequest == nil
        let request = pinEnd && (resolveLastTurn || lastPosition != .end) ? endRequest : 0
        return GeometryReader { viewport in
            ScrollView {
                ThreadRows(
                    turns: detail.timeline, revision: index.revision, providers: catalog.providers,
                    sid: detail.session.id, activeID: active?.id
                )
                .equatable().padding(.horizontal).padding(.top, 16)
                // Track the actual end outside the lazy stack. Its estimated height
                // can jump by many screens when the keyboard changes the viewport.
                Color.clear.frame(height: 12).id("thread-end")
                    .background { ThreadScrollHost(reader: reading) }
                    .onGeometryChange(for: ThreadMeasurement.self) { geometry in
                        ThreadMeasurement(
                            distance: geometry.frame(in: .scrollView).maxY - viewport.size.height, pinEnd: pinEnd)
                    } action: {
                        updatePosition($0.position)
                    }
            }
            .environment(\.threadReader, reading)
            .trackThreadScroll($scrolling, fallback: $draggingThread, following: pinEnd)
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
                guard pinEnd, !reading.moving, reading.restoring == nil,
                    store.currentSessionID == detail.session.id, store.revealQuestionJob == nil,
                    !detail.timeline.isEmpty else { return }
                reading.settleKeyboard()
                // The footer can still report the old viewport's 100% while
                // the lazy stack is remeasuring a tall, wrapped last answer.
                // Resolve that row again once the keyboard has actually left.
                resolveLastTurn = true
                endRequest &+= 1
            }
            .onChange(of: viewport.size) { old, size in
                // Rotation and keyboard dismissal can both leave a blank lazy
                // stack with the spacer at 100%. Coalesce with the end request.
                guard old.width > 0, size.width > 0, size.height > 0, pinEnd, !reading.moving,
                    reading.restoring == nil, store.currentSessionID == detail.session.id,
                    store.revealQuestionJob == nil, !detail.timeline.isEmpty
                else { return }
                resolveLastTurn = true
                endRequest &+= 1
            }
            .overlay {
                if detail.timeline.isEmpty {
                    ContentUnavailableView(
                        "还没有消息", systemImage: "bubble.left.and.bubble.right",
                        description: Text("在下方输入第一条消息。"))
                }
            }
            .overlay(alignment: .bottom) {
                if !detail.timeline.isEmpty, lastPosition == .away, !following || missedRequest == endRequest {
                    Button {
                        // An explicit tap also stops a scroll still coasting from a swipe.
                        proxy.scrollTo("thread-end", anchor: .bottom)
                        jumpToEnd()
                    } label: {
                        Image(systemName: "arrow.down").font(.body.bold()).frame(width: 44, height: 44)
                            .background(.regularMaterial, in: Circle()).shadow(color: .black.opacity(0.1), radius: 3)
                    }
                    .padding(.bottom, 8)
                    .accessibilityLabel("回到最新消息")
                    .accessibilityIdentifier("thread.latest")
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await store.refresh() }
            .onChange(of: ThreadUpdate(revision: index.revision, job: store.revealQuestionJob), initial: true) {
                _, update in
                guard store.currentSessionID == detail.session.id else { return }
                let saved = reading.open(detail, store: store)
                if let job = update.job, detail.timeline.position(of: job) != nil {
                    reading.interrupt()
                    store.revealQuestionJob = nil
                    focused = false
                    following = false
                    proxy.scrollTo(job, anchor: .bottom)
                } else if let saved {
                    following = false
                    restoreRequest = saved
                } else if pinEnd && !reading.moving && reading.restoring == nil && lastPosition != .end {
                    jumpToEnd()
                }
            }
            .onChange(of: scrolling || draggingThread) { _, moving in
                if moving && beforeSearch == nil { reading.interrupt() }
            }
            .onChange(of: following) { _, value in reading.setFollowing(value) }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { reading.flush() }
            }
            .onDisappear { reading.flush() }
            .task(id: restoreRequest) {
                guard let saved = restoreRequest, !Task.isCancelled else { return }
                await reading.restore(saved, proxy: proxy, sid: detail.session.id, viewport: viewport.size.height)
                guard !Task.isCancelled, restoreRequest == saved else { return }
                restoreRequest = nil
            }
            .task(id: request) {
                // A proxy request made during the first layout can be lost. Let the
                // stack mount, then verify the actual bottom after it measures new rows.
                guard request != 0 else { return }
                let resolving = resolveLastTurn
                defer {
                    if !Task.isCancelled, request == endRequest, resolving { resolveLastTurn = false }
                }
                await Task.yield()
                for (step, delay) in [16, 32, 64, 128].enumerated() {
                    guard !Task.isCancelled, request == endRequest, following,
                        store.currentSessionID == detail.session.id,
                        !scrolling, !draggingThread, !reading.moving, reading.restoring == nil,
                        restoreRequest == nil
                    else { return }
                    if resolving, let last = detail.timeline.last {
                        proxy.scrollTo(step < 2 ? last.id : "thread-end", anchor: .bottom)
                    } else {
                        guard lastPosition != .end else { return }
                        proxy.scrollTo("thread-end", anchor: .bottom)
                    }
                    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                }
                // A late size change (e.g. keyboard animation) must still follow.
                // Expose the manual shortcut if the proxy made no progress.
                if !Task.isCancelled, request == endRequest, lastPosition == .away { missedRequest = request }
            }
        }
    }

    private func updatePosition(_ position: ThreadPosition) {
        guard store.currentSessionID == detail.session.id else { return }
        if lastPosition != position { lastPosition = position }
        if let job = store.revealQuestionJob, detail.timeline.position(of: job) != nil { return }
        guard reading.restoring == nil, restoreRequest == nil, beforeSearch == nil else { return }
        if scrolling || draggingThread || reading.moving {
            following = position != .away
        } else if position == .end {
            following = true
        } else if following {
            // Lazy estimates, the keyboard and streamed text can all move the end.
            endRequest &+= 1
        }
    }

    private func jumpToEnd() {
        reading.interrupt()
        following = true
        endRequest &+= 1
    }

    @ViewBuilder private var keyboardTools: some View {
        if compactWriting && (!references.isEmpty || goalCommand.wrappedValue != nil) {
            Button {
                focused = false
            } label: {
                HStack(spacing: 4) {
                    if goalCommand.wrappedValue != nil {
                        Label("目标", systemImage: "target")
                    }
                    if !references.isEmpty {
                        Label("\(references.count) 条引用", systemImage: "at")
                    }
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityHint("收起键盘，查看完整内容")
        }
        if compactWriting, let active, active.canCancel {
            TaskActions(turn: active, stopOnly: true).id(active.id)
        }
        Button {
            focused = false
        } label: {
            Image(systemName: "keyboard.chevron.compact.down")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("收起键盘").accessibilityIdentifier("reply.dismissKeyboard")
    }

    private func composer(_ proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            if let active, !compactWriting {
                HStack(spacing: 8) {
                    if active.approval != nil {
                        Button {
                            focused = false
                            reading.interrupt()
                            following = false
                            withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(active.id, anchor: .bottom) }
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
                if catalog.promptTemplates == true {
                    PhonePromptButton(pid: detail.session.pid, sid: detail.session.id, focused: $focused) { text, range in
                        draft.wrappedValue = text
                        selection.wrappedValue = range
                    }
                    .disabled(composing)
                    .layoutPriority(2)
                }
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
                if focused { keyboardTools }
            }
            .lineLimit(1).font(.footnote).disabled(submitting)
            .padding(.horizontal)
            PhoneImageTray(draft: imageDraft, input: $imageInput, compact: compactWriting)
                .disabled(submitting).padding(.horizontal, 12)
                .onChange(of: imageDraft.wrappedValue) { failure = "" }
            additions
            HStack(alignment: .bottom, spacing: 6) {
                workMenu
                TaskPromptEditor(
                    text: draft, selection: selection, focused: $focused,
                    placeholder: active == nil ? "继续对话" : "追加需求", identifier: "reply.prompt",
                    label: "回复内容", composing: $composing, lineLimit: 1...(compactWriting ? 2 : 6)
                )
                .disabled(submitting)
                .padding(.vertical, 10)
                .onChange(of: draft.wrappedValue) { old, new in
                    if catalog.supportsLiny2, focused, !composing, opensMention(from: old, to: new) {
                        focused = false
                        picking = ReferencePickerRequest(mentionPrompt: new)
                    }
                }
                if let steerTo {
                    Button {
                        send(steerTo: steerTo)
                    } label: {
                        Text("引导").font(.subheadline.weight(.medium))
                            .fixedSize().frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("引导当前任务").accessibilityIdentifier("reply.steer")
                    .disabled(!canSend)
                    Divider().frame(height: 20).padding(.bottom, 12)
                }
                Button {
                    send()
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
        let speed = recipient.codexFast == true ? "快速" : ""
        return [speed, recipient.model, effort, mode, merge].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var canSend: Bool {
        store.currentSessionID == detail.session.id && !composing && !submitting && !store.sending && store.pending == nil
            && !imageInput.unfinished && imageDraft.wrappedValue.pendingImport == nil
            && request.hasContent && problem == nil
    }

    private func send(steerTo: String? = nil) {
        guard canSend, steerTo == nil || imageDraft.wrappedValue.items.isEmpty else { return }
        var value = self.request
        value.steerTo = steerTo
        let request = value
        let version = store.draftRevision(.reply(detail.session.id))
        let pairing = store.draftSession
        failure = ""
        submitting = true
        focused = false
        jumpToEnd()
        Task {
            defer { submitting = false }
            do {
                guard pairing == store.draftSession else { return }
                try await store.send(request, draftRevision: version)
            } catch {
                // The shared outbox owns uncertain deliveries and retries the original request ID.
                if store.pending?.requestID != request.requestID {
                    switch error as? LinkFailure {
                    case .rejected(let reason): failure = "未受理 · " + reason
                    case .storage: failure = "未发出 · " + error.localizedDescription
                    default: failure = error.localizedDescription
                    }
                }
            }
        }
    }
}

private enum ThreadPosition { case end, near, away }

private struct ThreadMeasurement: Equatable {
    let position: ThreadPosition
    private let gap: CGFloat

    init(distance: CGFloat, pinEnd: Bool) {
        position = distance <= 1 ? .end : (distance <= 48 ? .near : .away)
        // Recheck a moving target even when two lazy estimates both say "away".
        // While reading history, emit only threshold crossings, never each pixel.
        gap = pinEnd && distance > 1 ? distance.rounded() : 0
    }
}

private struct ThreadUpdate: Equatable {
    let revision: Int
    let job: String?
}

extension View {
    @ViewBuilder fileprivate func trackThreadScroll(
        _ scrolling: Binding<Bool>, fallback: GestureState<Bool>, following: Bool
    ) -> some View {
        if #available(iOS 18, *) {
            defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
                .onScrollPhaseChange { _, phase in
                    // A touch on a code action can resize a reply without scrolling.
                    let moving = phase == .interacting || phase == .decelerating
                    if scrolling.wrappedValue != moving { scrolling.wrappedValue = moving }
                }
        } else {
            // iOS 17 has no scroll phases. Don't pull a reader back to a streaming
            // reply during a vertical drag, or treat code scrolling as leaving the end.
            simultaneousGesture(
                DragGesture().updating(fallback) { value, dragging, _ in
                    dragging = abs(value.translation.height) > abs(value.translation.width)
                }
            )
        }
    }
}

private struct ThreadRows: View, Equatable {
    let turns: TurnTimeline
    let revision: Int
    let providers: [Provider]
    let sid: String
    let activeID: String?

    // PhoneStore advances the revision for both full replacements and streamed
    // last-turn edits. Typing and moving the keyboard don't invalidate the stack.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sid == rhs.sid && lhs.revision == rhs.revision && lhs.turns.count == rhs.turns.count
            && lhs.activeID == rhs.activeID && lhs.providers == rhs.providers
    }

    var body: some View {
        // Keep the last answer and the end marker in the same measured layout.
        // A lazy stack can report its estimated bottom while the last row is
        // still below the keyboard after a resize. Older turns stay lazy.
        VStack(alignment: .leading, spacing: 24) {
            if turns.count > 1 {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(turns.rows.dropLast()) { row in
                        message(row)
                    }
                }
            }
            if let last = turns.rows.last { message(last) }
        }
    }

    private func message(_ row: TurnTimeline.Row) -> some View {
        let turn = turns[row.index]
        let agent = providers.first { $0.id == turn.provider }?.title ?? turn.provider
        return TurnView(
            turn: turn, agent: agent, sid: sid, showsStop: activeID != turn.id,
            snapshot: turns.snapshotID, tailRevision: row.index == turns.endIndex - 1 ? revision : nil
        )
        .equatable().modifier(ThreadReadingRow(id: turn.id)).id(turn.id)
    }
}

private struct TurnRevisionControl: View {
    let turn: Turn
    let groupID: String
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        if let team = store.currentTeam, team.id == groupID,
            let member = team.members.first(where: { $0.id == turn.id && $0.canRevise == true }) {
            RevisionControl(member: member, groupID: groupID,
                            checks: [turn.verification].compactMap { $0 } + (turn.earlierVerifications ?? []))
                .id(turn.id)
        }
    }
}

private struct TurnView: View, Equatable {
    let turn: Turn
    let agent: String
    let sid: String
    let showsStop: Bool
    let snapshot: UUID
    let tailRevision: Int?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.showsStop == rhs.showsStop, lhs.sid == rhs.sid, lhs.agent == rhs.agent else { return false }
        // A validated patch preserves all earlier content. The store already
        // compared the last turn off the main thread, including exact bytes.
        if lhs.snapshot == rhs.snapshot {
            return lhs.turn.id == rhs.turn.id && lhs.tailRevision == rhs.tailRevision
        }
        return lhs.turn.matchesTranscript(rhs.turn)
    }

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
            if let proposal = turn.teamProposal, !turn.running, !proposal.members.isEmpty {
                ProposalControl(proposal: proposal, jid: turn.id, sid: sid).id(turn.id)
            }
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
                    TurnFileNotice(turn: turn)
                    if let groupID = turn.groupID {
                        TurnRevisionControl(turn: turn, groupID: groupID)
                    }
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
                    TaskActions(turn: turn, stopOnly: false, sid: sid)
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
        if let count = turn.imageCount, count > 0 {
            Label("\(count) 张图片", systemImage: "photo.on.rectangle")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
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
    var sid: String? = nil
    @EnvironmentObject private var store: PhoneStore
    @EnvironmentObject private var fileRequests: TurnFileRequests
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
            .disabled(working != nil || fileRequests.active.contains(turn.id) || !(turn.localOp ?? "").isEmpty)
            if !failure.isEmpty {
                Text(failure).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private func action(_ op: TurnAction, _ title: String, _ icon: String) -> some View {
        let device = store.draftSession
        return Button {
            guard working == nil else { return }
            failure = ""
            working = op
            Task {
                defer { working = nil }
                if op == .apply || op == .undo {
                    guard let sid else { return }
                    await fileRequests.submit(op, turn: turn, sid: sid, device: device, store: store)
                    return
                }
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
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .foregroundStyle(.secondary).accessibilityLabel(copied ? "已复制" : title)
        .onChange(of: value) { _, _ in
            if copied { copied = false }
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = false
        }
    }
}

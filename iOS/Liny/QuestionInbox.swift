import SwiftUI

/// Keep a reader's position across polls. Only live keys are actionable. A
/// local move never calls /answer, including when the current item is approval.
struct QuestionQueue: Equatable {
    private(set) var active: [QuestionKey] = []
    private(set) var later: [QuestionKey] = []
    private(set) var current: QuestionKey?
    private var history: [QuestionKey] = []
    var previous: QuestionKey? { history.last }

    mutating func sync(
        _ keys: [QuestionKey], initial: QuestionKey? = nil, deferred: [QuestionKey]? = nil
    ) {
        let live = Set(keys)
        later = (deferred ?? later).filter { live.contains($0) && $0 != initial }
        var seen = Set(later)
        let old = active
        active = old.filter { live.contains($0) && seen.insert($0).inserted }
        active.append(contentsOf: keys.filter { seen.insert($0).inserted })
        if let initial, live.contains(initial) {
            current = initial
        } else if let selected = current, let index = old.firstIndex(of: selected) {
            // If two adjacent items resolve together, continue after both.
            let available = Set(active)
            current = old[index...].first(where: available.contains) ?? active.first
        } else {
            current = active.first
        }
        history.removeAll { !live.contains($0) || $0 == current }
    }

    mutating func select(_ key: QuestionKey) {
        guard key != current, active.contains(key) || later.contains(key) else { return }
        remember()
        restore(key)
    }

    mutating func skip() {
        guard active.count > 1, let current, let index = active.firstIndex(of: current) else { return }
        select(active[(index + 1) % active.count])
    }

    mutating func postpone() {
        guard let selected = current, let index = active.firstIndex(of: selected) else { return }
        remember()
        later.append(active.remove(at: index))
        current = active.isEmpty ? nil : active[index % active.count]
        history.removeAll { $0 == current }
    }

    mutating func back() {
        if let key = history.popLast() { restore(key) }
    }

    private mutating func remember() {
        guard let current else { return }
        history.removeAll { $0 == current }
        history.append(current)
    }

    private mutating func restore(_ key: QuestionKey) {
        if let index = later.firstIndex(of: key) {
            active.append(later.remove(at: index))
        }
        history.removeAll { $0 == key }
        current = key
    }
}

/// A paired InboxView owns this state. Returning from the transcript preserves
/// the original card, but leaving a pairing drops the queue and its metadata.
@Observable final class QuestionReview {
    var later: [QuestionKey] = []
    var selection: [String?: QuestionKey] = [:]
    var opened: PhoneQuestion?
    var editors: [QuestionKey: QuestionEditor] = [:]

    func preferred(in projectID: String?) -> QuestionKey? {
        guard let key = selection[projectID], !later.contains(key) else { return nil }
        return key
    }
    private var sources: [QuestionKey: PhoneQuestion] = [:]

    func update(_ items: [PhoneQuestion], drafts: Set<QuestionKey>) {
        let keys = Set(items.map(\.key))
        later.removeAll { !keys.contains($0) }
        selection = selection.filter { keys.contains($0.value) }
        editors = editors.filter { keys.contains($0.key) }
        sources = sources.filter { drafts.contains($0.key) }
        for item in items where drafts.contains(item.key) { sources[item.key] = item }
    }

    @MainActor func recoverable(in projectID: String?, excluding items: [PhoneQuestion], store: PhoneStore)
        -> [PhoneQuestion]
    {
        let live = Set(items.map(\.key))
        // Old drafts may predate persisted metadata. Use only an exact key
        // seen in this pairing, never a best guess from a title or member.
        return store.questionDrafts.keys.compactMap { key -> PhoneQuestion? in
            guard !live.contains(key), let item = store.questionDraftSources[key] ?? sources[key],
                item.key == key, projectID == nil || item.pid == projectID
            else { return nil }
            return item
        }.sorted { ($0.jid, $0.id) < ($1.jid, $1.id) }
    }
}

struct QuestionReviewScope: ViewModifier {
    @EnvironmentObject private var store: PhoneStore
    @State private var review = QuestionReview()

    func body(content: Content) -> some View {
        content.environment(review)
            .onChange(of: store.questions, initial: true) { _, items in
                review.update(items, drafts: Set(store.questionDrafts.keys))
            }
            .onChange(of: Set(store.questionDrafts.keys)) { _, keys in
                review.update(store.questions, drafts: keys)
            }
            .onChange(of: store.currentSessionID) { _, sid in
                if review.opened?.sid != sid { review.opened = nil }
            }
    }
}

struct QuestionLink: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(QuestionReview.self) private var review: QuestionReview?
    var projectID: String?

    var body: some View {
        let items = store.inboxQuestions.filter { projectID == nil || $0.pid == projectID }
        let deferred = Set(review?.later ?? [])
        let preferred = review?.preferred(in: projectID)
        let first = items.first { $0.key == preferred } ?? items.first { !deferred.contains($0.key) } ?? items.first
        if let first {
            NavigationLink(value: PhoneRoute.questions(projectID)) {
                HStack(spacing: 12) {
                    Image(systemName: "questionmark.bubble")
                        .font(.title2).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("等我回答").font(.headline)
                        Text(verbatim: first.member + " · " + first.title).font(.subheadline)
                            .foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Text("\(items.count)").font(.headline.monospacedDigit()).foregroundStyle(.tint)
                }.padding(.vertical, 5)
            }.accessibilityIdentifier("questions.open")
        } else if let drafts = review?.recoverable(in: projectID, excluding: store.questions, store: store), !drafts.isEmpty {
            NavigationLink(value: PhoneRoute.questions(projectID)) {
                Label("查看保留的答复草稿（\(drafts.count)）", systemImage: "doc.text")
            }.accessibilityIdentifier("questions.drafts")
        }
    }
}

struct QuestionInbox: View {
    private enum ReadingTarget: Hashable {
        case current(QuestionKey)
        case deferred(QuestionKey)
        case empty
    }

    @EnvironmentObject private var store: PhoneStore
    @Environment(QuestionReview.self) private var review: QuestionReview?
    @Environment(\.dynamicTypeSize) private var textSize
    @FocusState private var editing: QuestionKey?
    @AccessibilityFocusState private var reading: ReadingTarget?
    @State private var queue = QuestionQueue()
    @State private var started = false
    @State private var missing = false
    let projectID: String?
    var initialQuestion: QuestionKey? = nil

    var body: some View {
        let items = store.inboxQuestions.filter { projectID == nil || $0.pid == projectID }
        let byKey = Dictionary(uniqueKeysWithValues: items.map { ($0.key, $0) })
        let active = queue.active.compactMap { byKey[$0] }
        let later = queue.later.compactMap { byKey[$0] }
        let drafts = review?.recoverable(in: projectID, excluding: store.questions, store: store) ?? []
        List {
            SyncIssueRow()
            if missing {
                Label("刚才选的问题已不在待答列表中", systemImage: "info.circle")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if items.isEmpty {
                if store.catalog == nil {
                    if store.issue.isEmpty {
                        ProgressView("正在同步待答问题…").accessibilityIdentifier("questions.loading")
                    }
                } else if store.catalog?.questions == nil {
                    Label("这台电脑未提供待答列表，请到原对话查看。", systemImage: "info.circle")
                        .accessibilityIdentifier("questions.unavailable")
                } else if !store.issue.isEmpty {
                    Label("上次同步时没有待答问题", systemImage: "clock")
                } else if drafts.isEmpty {
                    ContentUnavailableView("没有待回答的问题", systemImage: "checkmark.bubble")
                        .accessibilityElement(children: .combine)
                        .accessibilityFocused($reading, equals: .empty)
                        .accessibilityIdentifier("questions.empty")
                } else {
                    Label("没有待回答的问题", systemImage: "checkmark.bubble")
                        .accessibilityFocused($reading, equals: .empty)
                        .accessibilityIdentifier("questions.empty")
                }
            } else if let key = queue.current, let question = byKey[key] {
                Section {
                    origin(question)
                        .listRowSeparator(.hidden, edges: .bottom)
                        .accessibilityFocused($reading, equals: .current(key))
                    QuestionCard(question: question, inboxFocus: $editing).id(key)
                        .listRowSeparator(.hidden, edges: .top)
                }
            }
            if active.count > 1 {
                Section("其他待答 · \(active.count - 1)") {
                    ForEach(active.filter { $0.key != queue.current }, id: \.key) { question in
                        row(question, deferred: false)
                    }
                }
            }
            if !later.isEmpty {
                Section("稍后处理 · \(later.count)") {
                    ForEach(later, id: \.key) { question in
                        row(question, deferred: true)
                            .accessibilityFocused($reading, equals: .deferred(question.key))
                    }
                }
            }
            if !drafts.isEmpty {
                Section(store.catalog?.questions == nil ? "本机答复草稿" : "已离开待答列表，草稿仍在本机") {
                    ForEach(drafts, id: \.key) { question in
                        if let text = store.questionDrafts[question.key] {
                            VStack(alignment: .leading, spacing: 6) {
                                origin(question, recovered: true)
                                Text(verbatim: question.title).font(.headline).accessibilityAddTraits(.isHeader)
                                Text(verbatim: text).font(.body).textSelection(.enabled)
                                CopyButton(value: text, title: "复制答复草稿")
                                    .accessibilityIdentifier("question.recover")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .contentMargins(.top, 10, for: .scrollContent)
        .listSectionSpacing(12)
        // Rebuild only on an actual move, never on a poll or late receipt for
        // another card. A long answer must not leave the next title offscreen.
        .id(queue.current)
        .onChange(of: items.map(\.key), initial: true) { _, keys in
            let target = started ? nil : initialQuestion
            if let target { missing = !keys.contains(target) }
            let saved = started ? nil : review?.preferred(in: projectID)
            queue.sync(keys, initial: target ?? saved, deferred: started ? nil : review?.later)
            started = true
        }
        .onChange(of: queue) { old, next in
            if old.current != next.current {
                editing = nil
                if old.current != nil { missing = false }
            }
            // Keep focus on the same controls during a poll. If the last
            // active card goes away, land on a way back in or the empty state.
            if old.current != next.current || (next.current == nil && old.later.first != next.later.first) {
                reading = next.current.map(ReadingTarget.current)
                    ?? next.later.first.map(ReadingTarget.deferred) ?? .empty
            }
            if let review {
                review.selection[projectID] = next.current
                let visible = Set(next.active + next.later)
                review.later = review.later.filter { !visible.contains($0) } + next.later
            }
        }
        .toolbar {
            if let key = queue.current, let current = byKey[key],
                let entry = store.reminders(for: current.sid).first(where: { $0.question == current })
            {
                let pairing = store.draftSession
                ToolbarItem(placement: .topBarTrailing) {
                    Button("忽略") { store.setIgnored(true, entry: entry, pairing: pairing) }
                        .accessibilityHint("仅隐藏这条提醒，保留答复草稿")
                        .accessibilityIdentifier("question.ignore")
                }
            }
            if items.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ForEach(active + later, id: \.key) { question in
                            Button { queue.select(question.key) } label: {
                                Text(verbatim: question.member + " · " + question.title)
                                Text(verbatim: project(question) + (queue.later.contains(question.key) ? " · 稍后" : ""))
                            }
                        }
                    } label: {
                        HStack {
                            Image(systemName: "list.bullet")
                            Text("\(items.count)").monospacedDigit()
                        }
                    }
                    .accessibilityLabel("跳转到问题，共 \(items.count) 条")
                    .accessibilityIdentifier("questions.jump")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if queue.previous != nil || queue.current != nil { navigation }
        }
        .navigationTitle("等我回答").navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .scrollDismissesKeyboard(.interactively)
    }

    private var navigation: some View {
        HStack(spacing: 8) {
            if editing != nil {
                Button { editing = nil } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .resizable().scaledToFit().frame(width: 24, height: 24)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("收起键盘")
                .accessibilityIdentifier("question.dismissKeyboard")
            }
            if queue.previous != nil {
                navigationButton("上一条", icon: "chevron.backward", id: "question.back") { queue.back() }
                    .accessibilityHint("返回刚才查看的问题")
            }
            if queue.current != nil {
                navigationButton("移到稍后", icon: "clock", id: "question.later") { queue.postpone() }
                    .accessibilityHint("保留草稿，移到稍后处理列表，不提交答复")
            }
            if queue.active.count > 1 {
                navigationButton("下一条", icon: "chevron.forward", id: "question.skip", trailing: true) { queue.skip() }
                    .accessibilityHint("只切换问题，这条仍在待答列表，保留草稿")
            }
        }
        .buttonStyle(.borderless).padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 50).background(.bar)
    }

    // Keep the bar one row tall above the keyboard. The full label remains
    // available to VoiceOver and the large content viewer at every width.
    private func navigationButton(
        _ title: String, icon: String, id: String, trailing: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    if !trailing { Image(systemName: icon) }
                    Text(verbatim: title)
                    if trailing { Image(systemName: icon) }
                }.fixedSize()
                Text(verbatim: title).fixedSize()
                Image(systemName: icon).resizable().scaledToFit().frame(width: 23, height: 23)
            }
            .font(.body.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: icon) }
        .accessibilityIdentifier(id)
    }

    private func project(_ question: PhoneQuestion) -> String {
        store.catalog?.projectLabel(question.pid) ?? question.project
    }

    private func origin(_ question: PhoneQuestion, recovered: Bool = false) -> some View {
        let pairing = store.draftSession
        return Button {
            guard pairing == store.draftSession, store.openQuestion(question, recovered: recovered) else { return }
            editing = nil
            review?.opened = question
        } label: {
            let layout = textSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: project(question) + " · " + question.member)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
                    if let session = store.catalog?.sessions.first(where: {
                        $0.id == question.sid && $0.pid == question.pid
                    }) {
                        Text(verbatim: session.displayTitle).font(.subheadline).foregroundStyle(Color.secondary)
                            .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Label("原对话", systemImage: "arrow.up.forward.app")
                    .font(.subheadline).foregroundStyle(.tint).layoutPriority(1)
            }
            .multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(recovered ? "question.recover.open" : "question.open")
        .accessibilityHint("查看原对话中的这条问题")
    }

    private func row(_ question: PhoneQuestion, deferred: Bool) -> some View {
        Button { queue.select(question.key) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: project(question) + " · " + question.member)
                        .font(.subheadline).foregroundStyle(Color.secondary)
                    Text(verbatim: question.title).font(.body).foregroundStyle(Color.primary)
                        .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                    if store.answering.contains(question.key) {
                        Label("正在提交", systemImage: "clock").font(.caption)
                    } else if let issue = review?.editors[question.key]?.failure, !issue.isEmpty {
                        Label(issue, systemImage: "exclamationmark.circle").font(.caption).lineLimit(2)
                    } else if store.questionDrafts[question.key] != nil {
                        Label("有草稿", systemImage: "pencil").font(.caption)
                    }
                }
                Spacer()
                if deferred { Text("继续").font(.subheadline).foregroundStyle(.tint).layoutPriority(1) }
                else { Image(systemName: "chevron.forward").font(.footnote).foregroundStyle(.tertiary).accessibilityHidden(true) }
            }
            .multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(deferred ? "移回待答列表并继续处理" : "切换到这条问题")
        .accessibilityIdentifier(deferred ? "question.resume" : "question.select")
    }
}

/// Both the transcript and the inbox read the live catalog, so an answer on the
/// Mac removes the same card in both places. Older Macs only have turn.approval.
struct TurnQuestions: View {
    let turn: Turn
    let sid: String
    @EnvironmentObject private var store: PhoneStore
    @Environment(QuestionReview.self) private var review: QuestionReview?

    var body: some View {
        let items = store.questions.filter { $0.jid == turn.id && $0.sid == sid }
        let opened = review?.opened
        let target = opened?.jid == turn.id && opened?.sid == sid ? opened : nil
        let liveKey = target.flatMap { store.isCurrentQuestion($0) ? $0.key : nil }
        // The transcript scrolls to the bottom of the turn. Put the requested
        // card at that edge without changing the identity of any other draft.
        let ordered = items.filter { $0.key != liveKey } + items.filter { $0.key == liveKey }
        ForEach(ordered, id: \.key) { question in
            if question.key == liveKey {
                Label("从待答打开的原问题", systemImage: "arrow.turn.down.right")
                    .font(.footnote.bold()).foregroundStyle(.tint)
                    .accessibilityIdentifier("question.original")
            }
            QuestionCard(question: question)
        }
        if let target, liveKey == nil {
            VStack(alignment: .leading, spacing: 4) {
                Text("原问题已不在待答列表中").font(.footnote).foregroundStyle(.secondary)
                Text(verbatim: target.title).font(.subheadline.bold())
                if !target.detail.isEmpty { Text(verbatim: target.detail).font(.subheadline) }
            }.textSelection(.enabled)
        }
        if let approval = turn.approval, store.catalog?.questions == nil,
            !items.contains(where: { $0.id == approval.id }),
            !store.answered.contains(QuestionKey(jid: turn.id, id: approval.id))
        {
            ApprovalCard(request: approval, job: turn.id).id(approval.id)
        }
    }
}

/// Keep selection prefixes and transmission feedback with their original card
/// while the user skips ahead or opens the full conversation.
struct QuestionEditor {
    var insertedPrefix = ""
    var failure = ""
}

private struct QuestionCard: View {
    let question: PhoneQuestion
    var inboxFocus: FocusState<QuestionKey?>.Binding? = nil
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @FocusState private var localFocus: QuestionKey?
    @State private var pending: QuestionResponse?
    @Environment(QuestionReview.self) private var review: QuestionReview?
    @State private var local = QuestionEditor()

    private var editor: QuestionEditor {
        get { review?.editors[question.key] ?? local }
        nonmutating set {
            if let review { review.editors[question.key] = newValue }
            else { local = newValue }
        }
    }

    private var focus: FocusState<QuestionKey?>.Binding { inboxFocus ?? $localFocus }
    private var working: Bool { pending != nil || store.answering.contains(question.key) }

    private var draft: Binding<String> {
        Binding(
            get: { store.questionDrafts[question.key] ?? "" },
            set: { value in
                if !value.hasPrefix(editor.insertedPrefix) { editor.insertedPrefix = "" }
                store.questionDrafts[question.key] = value.isEmpty ? nil : value
            })
    }

    var body: some View {
        if question.isApproval {
            let request = Approval(
                id: question.id, title: question.title, detail: question.detail, choices: question.options)
            ApprovalCard(request: request, job: question.jid, question: question)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: question.title)
                    .font(inboxFocus == nil ? .headline : .title3.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("question.title")
                if !question.detail.isEmpty {
                    Text(verbatim: question.detail).font(.body).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !question.options.isEmpty {
                    choiceActions
                }
                ForEach(question.options) { choice in
                    Button {
                        respond(.choice(choice.id))
                    } label: {
                        HStack {
                            Text(verbatim: choice.label).foregroundStyle(Color.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            if case .choice(let id)? = pending, id == choice.id {
                                ProgressView().controlSize(.small)
                            }
                        }.frame(maxWidth: .infinity, minHeight: 32)
                    }.buttonStyle(.bordered).disabled(working)
                        .accessibilityHint(question.acceptsAnswer ? "直接发送这个选项，不附加输入框里的文字" : "直接发送这个选项")
                        .accessibilityIdentifier("question.choice." + choice.id)
                }
                if question.acceptsAnswer { answerField }
                if working {
                    ProgressView("正在提交…").controlSize(.small)
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else if question.kind == "clarification" {
                    Button { respond(.dismiss) } label: {
                        Label("无需答复，标为已处理", systemImage: "checkmark.circle")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("question.dismiss")
                    .accessibilityHint("从待答列表移除，不发送答复")
                }
                if !editor.failure.isEmpty && !working {
                    Label(editor.failure, systemImage: "exclamationmark.circle")
                        .font(.subheadline).foregroundStyle(.primary).textSelection(.enabled)
                        .accessibilityIdentifier("question.error")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(inboxFocus == nil ? 14 : 0)
            .background(inboxFocus == nil ? Color(.secondarySystemBackground) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var choiceActions: some View {
        let layout = textSize >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text("点选即发送该项").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if question.acceptsAnswer {
                Menu {
                    ForEach(question.options) { choice in
                        Button { insertChoice(choice.label) } label: { Text(verbatim: choice.label) }
                    }
                } label: {
                    Label("带入选项编辑", systemImage: "pencil")
                        .labelStyle(.titleAndIcon)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).disabled(working)
                .accessibilityHint("将选项放进输入框，可以补充说明后再回答")
                .accessibilityIdentifier("question.insert")
            }
        }
        .font(.subheadline)
    }

    private var answerField: some View {
        // Keep the action beside the last line of text when the keyboard
        // appears. A shorter viewport still scrolls the complete draft.
        let lines = verticalSize == .compact || textSize.isAccessibilitySize ? 2 : 6
        return HStack(alignment: .bottom, spacing: 10) {
            TextField("输入答复", text: draft, prompt: Text("输入答复").foregroundColor(.secondary), axis: .vertical)
                .lineLimit(1...lines).textFieldStyle(.plain).font(.body)
                .focused(focus, equals: question.key)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityIdentifier("question.text")
            Button { respond(.text(draft.wrappedValue)) } label: {
                if textSize.isAccessibilitySize {
                    Image(systemName: "arrow.up").resizable().scaledToFit().frame(width: 20, height: 20)
                } else {
                    Text("回答").fontWeight(.semibold).fixedSize()
                }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityLabel("回答")
            .accessibilityHint("发送输入框中的答复")
            .accessibilityIdentifier("question.answer")
            .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .disabled(working)
    }

    private func insertChoice(_ label: String) {
        guard !working else { return }
        var text = draft.wrappedValue
        // Only replace a prefix that this card added. Keep any manually edited wording.
        if !editor.insertedPrefix.isEmpty, text.hasPrefix(editor.insertedPrefix) {
            text.removeFirst(editor.insertedPrefix.count)
        }
        let prefix = label + "\n"
        editor.insertedPrefix = ""
        if text == label {
            text = prefix
        } else if !text.hasPrefix(prefix) {
            text = prefix + text
            editor.insertedPrefix = prefix
        }
        draft.wrappedValue = text
        focus.wrappedValue = question.key
    }

    private func respond(_ response: QuestionResponse) {
        guard !working else { return }
        pending = response
        if focus.wrappedValue == question.key { focus.wrappedValue = nil }
        editor.failure = ""
        Task {
            defer { pending = nil }
            do {
                try await store.answer(question, with: response)
            } catch {
                guard store.questions.contains(where: { $0.key == question.key }) else { return }
                if let issue = error as? LinkFailure, issue == .offline || issue == .invalidReply {
                    editor.failure = "等待电脑确认。下拉同步可核对这条答复。"
                } else {
                    editor.failure = error.localizedDescription
                }
            }
        }
    }
}

struct VerificationCard: View {
    let check: CandidateVerification
    @State private var expanded = false

    private var icon: String {
        switch check.state {
        case "running": "clock"
        case "passed": check.passedCheck ? "checkmark.circle" : "exclamationmark.circle"
        case "failed", "error": "exclamationmark.circle"
        default: "pause.circle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                expanded.toggle()
            } label: {
                HStack {
                    Label(check.title, systemImage: icon).font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    if let code = check.exitCode {
                        Text("退出码 \(code)").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(minHeight: 40).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("verification.toggle")
            if expanded {
                if !check.host.isEmpty { Text(verbatim: "执行设备 · " + check.host) }
                if !check.source.isEmpty { Text(verbatim: "候选版本 · " + check.source) }
                if check.started > 0 {
                    Text(Date(timeIntervalSince1970: check.started), format: .dateTime.month().day().hour().minute())
                        .foregroundStyle(.secondary)
                }
                Text("验收命令").fontWeight(.medium)
                Text(verbatim: check.command).font(.footnote.monospaced()).textSelection(.enabled)
                    .accessibilityIdentifier("verification.command")
                if !check.output.isEmpty {
                    Text("输出节选").fontWeight(.medium)
                    Text(verbatim: check.output).font(.footnote.monospaced()).textSelection(.enabled)
                        .accessibilityIdentifier("verification.output")
                }
            }
        }
        .font(.subheadline).padding(.horizontal, 12).padding(.vertical, expanded ? 10 : 2)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

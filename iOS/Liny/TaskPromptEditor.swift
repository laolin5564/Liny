import SwiftUI
import UIKit

// Only a single-line slash command is replaceable. A path, a different
// command or a multiline description is ordinary text and stays intact.
struct PhonePromptInput {
    let text, prefix, arguments: String

    init(_ text: String) {
        self.text = text
        let command = text.prefix { !$0.isWhitespace }
        if command.first == "/", !text.contains(where: \.isNewline),
            !command.dropFirst().contains("/"), !command.contains("\\"), command != "/" || text == "/"
        {
            prefix = String(command)
            arguments = String(text[command.endIndex...].drop(while: \.isWhitespace))
        } else {
            prefix = ""
            arguments = ""
        }
    }

    func replacesText(_ item: PhonePrompt) -> Bool {
        text.isEmpty || (!prefix.isEmpty && item.command.lowercased().hasPrefix(prefix.lowercased()))
    }

    func inserting(_ expansion: String, for item: PhonePrompt) -> String {
        replacesText(item) ? expansion : text + "\n\n" + expansion
    }
}

struct PhonePromptButton: View {
    @EnvironmentObject private var store: PhoneStore
    let pid, sid: String
    @Binding var focused: Bool
    let apply: (String, NSRange) -> Void
    @State private var presented: PhoneStore.PromptDraft?
    @State private var resume = false

    var body: some View {
        Button {
            let draft = store.promptDraft(pid: pid, sid: sid)
            guard store.isCurrent(draft) else { return }
            resume = focused
            focused = false
            presented = draft
        } label: {
            Label("技能", systemImage: "wand.and.stars").frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("技能与提示词模板")
        .accessibilityIdentifier(sid.isEmpty ? "newTask.prompts" : "reply.prompts")
        .sheet(item: $presented, onDismiss: {
            if resume { focused = true }
            resume = false
        }) { draft in
            PhonePromptPicker(draft: draft) { text in
                guard presented?.id == draft.id, store.isCurrent(draft) else { return }
                apply(text, NSRange(location: text.utf16.count, length: 0))
                presented = nil
            }
            .onChange(of: store.isCurrent(draft), initial: true) { _, current in
                if !current, presented?.id == draft.id { presented = nil }
            }
        }
    }
}

private struct PhonePromptPicker: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    let draft: PhoneStore.PromptDraft
    let input: PhonePromptInput
    let insert: (String) -> Void
    @State private var query: String
    @State private var items = [PhonePrompt]()
    @State private var selected: PhonePrompt?
    @State private var loading: UUID? = UUID()
    @State private var failure = ""
    @State private var arguments: [String: String] = [:]

    init(draft: PhoneStore.PromptDraft, insert: @escaping (String) -> Void) {
        self.draft = draft
        self.insert = insert
        input = PhonePromptInput(draft.text)
        _query = State(initialValue: input.prefix == "/" ? "" : input.prefix)
    }

    private var matches: [PhonePrompt] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if search.isEmpty { return items }
        return items.filter { item in
            [item.command, item.description, item.source].contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if loading != nil {
                    ProgressView("正在读取电脑上的技能与模板…")
                } else if !failure.isEmpty {
                    ContentUnavailableView("无法读取目录", systemImage: "wifi.exclamationmark", description: Text(failure))
                } else if items.isEmpty {
                    ContentUnavailableView("暂无技能或模板", systemImage: "wand.and.stars",
                        description: Text("在电脑上添加技能或提示词模板后，点右上角刷新。"))
                } else {
                    directory
                }
            }
            .navigationTitle("技能与模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.accessibilityIdentifier("prompts.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("刷新目录", systemImage: "arrow.clockwise") { loading = UUID() }
                        .accessibilityIdentifier("prompts.reload")
                }
            }
            .navigationDestination(item: $selected) { item in
                PhonePromptArguments(
                    draft: draft, input: input, item: item,
                    args: Binding(
                        get: { arguments[item.command] ?? (input.replacesText(item) ? input.arguments : "") },
                        set: { arguments[item.command] = $0 })
                ) { text in
                    if selected == item { insert(text) }
                }
            }
        }
        .task(id: loading) {
            guard let request = loading else { return }
            do {
                let result = try await store.prompts(for: draft)
                guard !Task.isCancelled, request == loading else { return }
                items = result
                failure = ""
            } catch {
                guard !Task.isCancelled, request == loading else { return }
                failure = error.localizedDescription
            }
            loading = nil
        }
    }

    private var directory: some View {
        let results = matches
        return List {
            ForEach([PhonePrompt.Kind.skill, .prompt], id: \.self) { kind in
                let group = results.filter { $0.kind == kind }
                if !group.isEmpty {
                    Section(kind == .skill ? "技能" : "提示词模板") {
                        ForEach(group) { item in
                            Button {
                                selected = item
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: item.command).font(.headline).foregroundStyle(.tint)
                                        if !item.description.isEmpty {
                                            Text(verbatim: item.description).font(.subheadline).lineLimit(2)
                                        }
                                        Text(verbatim: item.source).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("prompts.item." + item.command)
                        }
                    }
                }
            }
        }
        .overlay { if results.isEmpty { ContentUnavailableView.search(text: query) } }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索命令、用途或来源")
    }
}

private struct PhonePromptArguments: View {
    @EnvironmentObject private var store: PhoneStore
    let draft: PhoneStore.PromptDraft
    let input: PhonePromptInput
    let item: PhonePrompt
    @Binding var args: String
    let insert: (String) -> Void
    @State private var selection: NSRange?
    @State private var focused = false
    @State private var composing = false
    @State private var expanding: UUID?
    @State private var failure = ""

    private var editing: Binding<String> {
        Binding(get: { args }, set: { value in
            // Invalidate synchronously, even for canonically equal Unicode edits.
            expanding = nil
            failure = ""
            args = value
        })
    }

    var body: some View {
        Form {
            Section {
                if !item.description.isEmpty { Text(verbatim: item.description) }
                Text(verbatim: item.source).font(.footnote).foregroundStyle(.secondary)
            } header: {
                Text(item.kind == .skill ? "技能" : "提示词模板")
            }
            Section {
                TaskPromptEditor(
                    text: editing, selection: $selection, focused: $focused,
                    placeholder: "输入参数", identifier: "prompts.args", label: "参数",
                    composing: $composing, lineLimit: 2...5, codeInput: true)
            } header: {
                Text("参数")
            } footer: {
                if !item.hint.isEmpty { Text(verbatim: item.hint) }
            }
            Section {
                Button {
                    focused = false
                    failure = ""
                    expanding = UUID()
                } label: {
                    if expanding != nil { ProgressView("正在展开…") }
                    else { Text("填入草稿") }
                }
                .disabled(composing || expanding != nil)
                .accessibilityIdentifier("prompts.insert")
                if !failure.isEmpty {
                    Text(failure).foregroundStyle(.red).accessibilityIdentifier("prompts.error")
                }
            } footer: {
                Text(input.replacesText(item) ? "填入后可以继续编辑，确认内容后再发送。" : "将追加到已有正文下方，填入后可以继续编辑。")
            }
        }
        .navigationTitle(item.command)
        .onDisappear { expanding = nil }
        .task(id: expanding) {
            guard let request = expanding else { return }
            let sent = args
            do {
                let text = try await store.expandPrompt(item, args: sent, for: draft)
                guard !Task.isCancelled, request == expanding, sent.utf8.elementsEqual(args.utf8) else { return }
                insert(input.inserting(text, for: item))
            } catch {
                guard !Task.isCancelled, request == expanding else { return }
                failure = error.localizedDescription
            }
            expanding = nil
        }
    }
}

// UIKit reports both the selection and the Chinese input method's marked range on iOS 17.
// Resizing this same text view preserves dictation, the undo stack and the insertion point.
struct TaskPromptEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange?
    let focused: Binding<Bool>
    let placeholder: String
    let identifier: String
    let label: String
    let composing: Binding<Bool>
    let lineLimit: ClosedRange<Int>
    let expandedHeight: CGFloat?
    let codeInput: Bool
    @Environment(\.isEnabled) private var enabled

    init(
        text: Binding<String>, selection: Binding<NSRange?>, focused: Binding<Bool>,
        placeholder: String, identifier: String, label: String, composing: Binding<Bool> = .constant(false),
        lineLimit: ClosedRange<Int> = 5...10, expandedHeight: CGFloat? = nil, codeInput: Bool = false
    ) {
        _text = text
        _selection = selection
        self.focused = focused
        self.placeholder = placeholder
        self.identifier = identifier
        self.label = label
        self.composing = composing
        self.lineLimit = lineLimit
        self.expandedHeight = expandedHeight
        self.codeInput = codeInput
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PromptView {
        let view = PromptView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 1, left: 0, bottom: 1, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.keyboardDismissMode = .interactive
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if codeInput {
            view.autocorrectionType = .no
            view.autocapitalizationType = .none
            view.smartDashesType = .no
            view.smartQuotesType = .no
        }
        view.hint.font = view.font
        view.hint.adjustsFontForContentSizeCategory = true
        view.hint.textColor = .placeholderText
        view.hint.numberOfLines = 0
        view.hint.isAccessibilityElement = false
        view.hint.isUserInteractionEnabled = false
        view.addSubview(view.hint)
        return view
    }

    func updateUIView(_ view: PromptView, context: Context) {
        let coordinator = context.coordinator
        coordinator.owner = self
        coordinator.updating = true
        defer { coordinator.updating = false }
        view.accessibilityIdentifier = identifier
        view.accessibilityLabel = label
        view.hint.text = placeholder
        if view.isEditable != enabled { view.isEditable = enabled }
        // Never replace the IME's transient text or its selection during a catalog refresh.
        if view.markedTextRange == nil {
            let replaced = !(view.text ?? "").utf8.elementsEqual(text.utf8)
            if replaced { view.text = text }
            if replaced || (selection != nil && selection != view.selectedRange) {
                view.selectedRange = Self.validSelection(selection, in: text)
                view.revealSelection = true
                view.setNeedsLayout()
            }
        }
        view.hint.isHidden = view.hasText
        let wantsFocus = enabled && focused.wrappedValue
        if wantsFocus != view.isFirstResponder {
            // Wait for a newly mounted Form row or a closing sheet to reach its window.
            DispatchQueue.main.async { [weak view, weak coordinator] in
                guard let view, let coordinator, view.delegate === coordinator,
                    (coordinator.owner.focused.wrappedValue && view.isEditable) == wantsFocus
                else { return }
                if wantsFocus {
                    view.becomeFirstResponder()
                } else {
                    view.resignFirstResponder()
                }
            }
        }
    }

    static func dismantleUIView(_ view: PromptView, coordinator: Coordinator) {
        view.delegate = nil
    }

    // Locations in a restored draft are UTF-16 offsets. A stale range can also point
    // inside an emoji or a combining sequence after a reference trigger was removed.
    nonisolated static func validSelection(_ range: NSRange?, in text: String) -> NSRange {
        let end = text.utf16.count
        guard let range, range.location >= 0, range.location <= end, range.length >= 0,
            range.length <= end - range.location, Range(range, in: text) != nil
        else { return NSRange(location: end, length: 0) }
        return range
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PromptView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let font = uiView.font else { return nil }
        let line = font.lineHeight
        let padding = uiView.textContainerInset.top + uiView.textContainerInset.bottom
        if let expandedHeight {
            return CGSize(width: width, height: max(ceil(line + padding), expandedHeight))
        }
        let minimum = ceil(line * CGFloat(lineLimit.lowerBound) + padding)
        let maximum = ceil(line * CGFloat(lineLimit.upperBound) + padding)
        let fit = uiView.sizeThatFits(CGSize(width: width, height: maximum))
        return CGSize(width: width, height: min(maximum, max(minimum, ceil(fit.height))))
    }

    final class PromptView: UITextView {
        let hint = UILabel()
        var revealSelection = false
        private var previousSize = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            let height = hint.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
            hint.frame = CGRect(x: 0, y: textContainerInset.top, width: bounds.width, height: height)
            let resized = bounds.size != previousSize
            previousSize = bounds.size
            if bounds.width > 0, bounds.height > 0, markedTextRange == nil,
                revealSelection || (resized && isFirstResponder)
            {
                revealSelection = false
                scrollRangeToVisible(selectedRange)
            }
        }

        // Confirming an unchanged candidate can end marking without a text change.
        override func unmarkText() {
            super.unmarkText()
            (delegate as? Coordinator)?.recordSelection(self)
        }
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var owner: TaskPromptEditor
        var updating = false

        init(_ owner: TaskPromptEditor) { self.owner = owner }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !updating { owner.focused.wrappedValue = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            guard !updating else { return }
            owner.focused.wrappedValue = false
            owner.composing.wrappedValue = false
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !updating else { return }
            (textView as? PromptView)?.hint.isHidden = textView.hasText
            owner.text = textView.text ?? ""
            recordSelection(textView)
            textView.invalidateIntrinsicContentSize()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            recordSelection(textView)
        }

        func recordSelection(_ textView: UITextView) {
            guard !updating else { return }
            let marked = textView.markedTextRange != nil
            if owner.composing.wrappedValue != marked { owner.composing.wrappedValue = marked }
            let range = textView.selectedRange
            if range.location != NSNotFound && owner.selection != range { owner.selection = range }
        }
    }
}

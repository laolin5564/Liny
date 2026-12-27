import AppKit
import SwiftUI

extension InboxQuestion {
    // CLI request IDs are local to an individual job, even across two
    // simultaneous requests made by the same provider.
    var questionCardKey: String { jid + "/" + id }

    func matchesQuestion(_ query: String, original: InboxItem?) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        var fields = [title, detail, member, project, groupID, id, jid, sid, pid, kind, "等我回答"]
        fields.append(kind == "clarification" ? "需要答复" : "等待审批")
        fields.append(contentsOf: choices.map(\.label))
        if let original {
            let turn = original.turn
            fields += [
                original.sessionName, original.projectName, turn.project, turn.prompt, turn.agent,
                turn.shortModel, turn.model, turn.liveModel, turn.assignment ?? "",
            ]
            fields.append(contentsOf: turn.files.map(\.path))
        }
        return words.allSatisfy { word in
            fields.contains { $0.localizedCaseInsensitiveContains(String(word)) }
        }
    }
}

struct QuestionReplyDraft {
    enum Pending: Equatable {
        case text
        case choice(String)
        case dismiss
    }

    var text = ""
    var insertedPrefix = ""
    var pending: Pending?
    var error = ""
    var sending: Bool { pending != nil }
    var isEmpty: Bool { text.isEmpty && !sending && error.isEmpty }
}

/// The inbox owns drafts while the search filter changes. The same component
/// in the transcript can keep its own draft without touching the composer.
struct QuestionCard: View {
    let item: InboxQuestion
    var replyDraft: Binding<QuestionReplyDraft>?
    var openConversation: (() -> Void)?

    var body: some View {
        QuestionEditor(item: item, replyDraft: replyDraft, openConversation: openConversation)
            .id(item.questionCardKey)
    }
}

private struct QuestionEditor: View {
    @EnvironmentObject private var ws: Workspace
    let item: InboxQuestion
    let replyDraft: Binding<QuestionReplyDraft>?
    let openConversation: (() -> Void)?
    @State private var localDraft = QuestionReplyDraft()
    @FocusState private var editingReply: Bool

    private var draft: Binding<QuestionReplyDraft> { replyDraft ?? $localDraft }
    private var clarification: Bool { item.kind == "clarification" }

    private var detail: String? {
        item.detail.trimmed.isEmpty || item.detail == item.title ? nil : item.detail
    }

    var body: some View {
        let state = draft.wrappedValue
        VStack(alignment: .leading, spacing: 10) {
            header
            Text(verbatim: item.title)
                .font(.system(size: 14, weight: .medium)).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if let detail {
                Text(verbatim: detail)
                    .font(.system(size: 12.5, design: clarification ? .default : .monospaced))
                    .foregroundStyle(clarification ? Ink.muted : Ink.text).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(clarification ? 0 : 9)
                    .background(clarification ? Color.clear : Ink.flat, in: RoundedRectangle(cornerRadius: 7))
            }
            if !item.choices.isEmpty {
                QuestionOptions {
                    ForEach(item.choices) { choice in
                        let submitting = state.pending == .choice(choice.id)
                        Button {
                            submit(.choice(choice.id))
                        } label: {
                            Text(verbatim: choice.label).multilineTextAlignment(.leading)
                                .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        }
                        .buttonStyle(SoftStyle())
                        .overlay {
                            if submitting { RoundedRectangle(cornerRadius: 7).strokeBorder(Ink.accent) }
                        }
                        .opacity(state.sending && !submitting ? 0.55 : 1)
                        .help(choiceHelp)
                        .accessibilityHint(choiceHelp)
                        .accessibilityValue(submitting ? "正在提交" : "")
                        .accessibilityIdentifier("question.choice." + item.questionCardKey + "." + choice.id)
                    }
                    if clarification && item.acceptsText {
                        Menu("带入选项") {
                            ForEach(item.choices) { choice in
                                Button {
                                    insertChoice(choice.label)
                                } label: {
                                    Text(verbatim: choice.label)
                                }
                            }
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("把选项放在答复开头，补充说明后再发送")
                        .accessibilityIdentifier("question.insert." + item.questionCardKey)
                    }
                }.disabled(state.sending)
            }
            if clarification && item.acceptsText { replyField(state) }
            if !state.error.isEmpty {
                Label {
                    Text(verbatim: state.error).textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.circle")
                }
                .font(.system(size: 12)).foregroundStyle(Ink.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(13).frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.input, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.rim))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("question." + item.questionCardKey)
    }

    private var choiceHelp: String {
        guard clarification else { return "提交这个审批选项" }
        return item.acceptsText ? "只发送这个选项。要补充说明，请用「带入选项」。" : "发送这个选项"
    }

    private func insertChoice(_ label: String) {
        var value = draft.wrappedValue
        guard !value.sending else { return }
        // Replace only the prefix we inserted. Leave a manually edited answer intact.
        if !value.insertedPrefix.isEmpty && value.text.hasPrefix(value.insertedPrefix) {
            value.text.removeFirst(value.insertedPrefix.count)
        }
        let prefix = label + "\n"
        value.insertedPrefix = ""
        if value.text == label {
            value.text = prefix
        } else if !value.text.hasPrefix(prefix) {
            value.text = prefix + value.text
            value.insertedPrefix = prefix
        }
        value.error = ""
        draft.wrappedValue = value
        editingReply = true
    }

    private var replyText: Binding<String> {
        let state = draft
        return Binding(
            get: { state.wrappedValue.text },
            set: { text in
                var value = state.wrappedValue
                guard !value.sending, value.text != text else { return }
                value.text = text
                if !text.hasPrefix(value.insertedPrefix) { value.insertedPrefix = "" }
                value.error = ""
                state.wrappedValue = value
            })
    }

    private func replyField(_ state: QuestionReplyDraft) -> some View {
        let empty = state.text.trimmed.isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField(item.choices.isEmpty ? "输入答复…" : "也可输入其他答复…", text: replyText, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...6).controlSize(.large)
                .focused($editingReply)
                .accessibilityLabel("答复 " + item.title)
                .accessibilityIdentifier("question.answer." + item.questionCardKey)
                .onSubmit { submit(.text) }
                .submitScope()
            Button("回复") { submit(.text) }
                .buttonStyle(SolidStyle()).fixedSize().disabled(empty).opacity(empty || state.sending ? 0.5 : 1)
                .keyboardShortcut(editingReply ? KeyboardShortcut(.return, modifiers: .command) : nil)
                .help("将输入的文字回复到原对话  ⌘↩")
                .accessibilityIdentifier("question.send." + item.questionCardKey)
        }.disabled(state.sending)
    }

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                source.fixedSize()
                Spacer(minLength: 0)
                HStack(spacing: 12) { actions }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 5) {
                source
                QuestionOptions { actions }
            }
        }.font(.system(size: 12)).foregroundStyle(Ink.muted)
    }

    private var status: String {
        switch draft.wrappedValue.pending {
        case .none: return clarification ? "需要答复" : "等待审批"
        case .text: return "正在回复"
        case .choice: return "正在提交选择"
        case .dismiss: return "正在标记已处理"
        }
    }

    private var source: some View {
        HStack(spacing: 7) {
            HStack(spacing: 4) {
                if draft.wrappedValue.sending {
                    Waiting(size: 12)
                } else {
                    Image(systemName: clarification ? "questionmark.bubble" : "list.bullet.rectangle")
                }
                Text(status).fontWeight(.medium)
            }
            .fixedSize().foregroundStyle(Ink.accent).accessibilityElement(children: .ignore)
            .accessibilityLabel(status)
            if !item.project.isEmpty {
                Text(verbatim: item.project).lineLimit(1).truncationMode(.middle).help(item.project)
                Text("·").accessibilityHidden(true)
            }
            Text(verbatim: item.member).lineLimit(1).truncationMode(.middle).help(item.member)
        }
    }

    @ViewBuilder private var actions: some View {
        IconAction("doc.on.doc", clarification ? "复制问题和上下文" : "复制审批内容", size: 12, length: 22) {
            ws.copy(detail.map { item.title + "\n" + $0 } ?? item.title)
        }
        if clarification {
            Button("标记已处理") { submit(.dismiss) }
                .buttonStyle(.plain).disabled(draft.wrappedValue.sending).fixedSize()
                .help("从待答列表移除，不发送回复")
                .accessibilityIdentifier("question.dismiss." + item.questionCardKey)
        }
        if let openConversation {
            Button(action: openConversation) {
                Label("原对话", systemImage: "arrow.up.forward")
            }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                .accessibilityIdentifier("question.open." + item.questionCardKey)
        }
    }

    private func submit(_ action: QuestionReplyDraft.Pending) {
        let state = draft
        var value = state.wrappedValue
        guard !value.sending else { return }
        if action == .text, editingReply, (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true {
            return
        }
        let answer = action == .text ? value.text.trimmed : ""
        if action == .text && (!clarification || !item.acceptsText || answer.isEmpty) { return }
        value.pending = action
        value.error = ""
        state.wrappedValue = value
        Task { @MainActor in
            do {
                switch action {
                case .text: try await ws.reply(to: item, answer: answer)
                case .choice(let id): try await ws.reply(to: item, choice: id)
                case .dismiss: try await ws.reply(to: item, dismiss: true)
                }
                if state.wrappedValue.pending == action { state.wrappedValue = QuestionReplyDraft() }
            } catch {
                var failed = state.wrappedValue
                guard failed.pending == action else { return }
                failed.pending = nil
                failed.error = error.localizedDescription
                state.wrappedValue = failed
            }
        }
    }
}

/// Keep short options together. Measure long labels at the actual card width so the next row clears every line.
private struct QuestionOptions: Layout {
    private func frames(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var bottom: CGFloat = 0
        return subviews.map { view in
            let size = view.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
            if x > 0 && x + size.width > width {
                x = 0
                y = bottom + 7
            }
            let rect = CGRect(origin: CGPoint(x: x, y: y), size: size)
            bottom = max(bottom, rect.maxY)
            x = rect.maxX + 7
            return rect
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let cells = frames(subviews, width: width)
        let occupied = cells.map(\.maxX).max() ?? 0
        return CGSize(width: width.isFinite ? width : occupied, height: cells.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(subviews, width: bounds.width)) {
            view.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

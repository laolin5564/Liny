import SwiftUI

extension InboxQuestion {
    // CLI request IDs are local to an individual job, even across two
    // simultaneous requests made by the same provider.
    var questionCardKey: String { jid + "/" + id }

    func matchesQuestion(_ query: String, original: InboxItem?) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        var fields = [title, detail, member, project, groupID, id, jid, sid, pid, kind, "等我回答"]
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
    var text = ""
    var sending = false
    var error = ""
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

    private var draft: Binding<QuestionReplyDraft> { replyDraft ?? $localDraft }
    private var clarification: Bool { item.kind == "clarification" }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            header
            Text(verbatim: item.title)
                .font(.system(size: 14, weight: .medium)).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if !item.detail.trimmed.isEmpty && item.detail != item.title {
                Text(verbatim: item.detail).font(.system(size: 12.5)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if !item.choices.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 7) { choices }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) { choices }
                }
                .disabled(draft.wrappedValue.sending)
            }
            if clarification && item.acceptsText {
                HStack(spacing: 8) {
                    TextField(item.choices.isEmpty ? "输入答复…" : "也可输入其他答复…", text: draft.text, axis: .vertical)
                        .textFieldStyle(.roundedBorder).lineLimit(1...4).controlSize(.large)
                        .accessibilityLabel("答复 " + item.title)
                        .accessibilityIdentifier("question.answer." + item.questionCardKey)
                        .onSubmit { sendText() }
                    let empty = draft.wrappedValue.text.trimmed.isEmpty
                    Button("回复") { sendText() }.buttonStyle(SolidStyle()).disabled(empty).opacity(empty ? 0.5 : 1)
                        .accessibilityIdentifier("question.send." + item.questionCardKey)
                }.disabled(draft.wrappedValue.sending)
            }
            if !draft.wrappedValue.error.isEmpty {
                Label(draft.wrappedValue.error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Ink.rim))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("question." + item.questionCardKey)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: clarification ? "questionmark.bubble" : "list.bullet.rectangle")
                .foregroundStyle(Ink.accent)
            Text(verbatim: item.project).truncationMode(.middle).help(item.project)
            Text("·")
            Text(verbatim: item.member).fontWeight(.medium).help(item.member)
            Spacer(minLength: 4)
            if draft.wrappedValue.sending { Waiting(size: 12) }
            if clarification {
                Button("标记已处理") { submit(dismiss: true) }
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
        }.font(.system(size: 12)).lineLimit(1).foregroundStyle(Ink.muted)
    }

    private var choices: some View {
        ForEach(item.choices, id: \.id) { choice in
            Button {
                submit(choice: choice.id)
            } label: {
                Text(verbatim: choice.label).multilineTextAlignment(.leading).fixedSize(
                    horizontal: false, vertical: true)
            }.buttonStyle(SoftStyle())
                .accessibilityIdentifier("question.choice." + item.questionCardKey + "." + choice.id)
        }
    }

    private func sendText() {
        let value = draft.wrappedValue.text.trimmed
        guard clarification && item.acceptsText && !value.isEmpty else { return }
        submit(answer: value)
    }

    private func submit(choice: String? = nil, answer: String? = nil, dismiss: Bool = false) {
        let state = draft
        guard !state.wrappedValue.sending else { return }
        state.wrappedValue.sending = true
        state.wrappedValue.error = ""
        Task { @MainActor in
            do {
                try await ws.reply(to: item, choice: choice, answer: answer, dismiss: dismiss)
                state.wrappedValue = QuestionReplyDraft()
            } catch {
                state.wrappedValue.sending = false
                state.wrappedValue.error = error.localizedDescription
            }
        }
    }
}

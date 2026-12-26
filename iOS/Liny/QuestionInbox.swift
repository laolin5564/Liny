import SwiftUI

struct QuestionLink: View {
    @EnvironmentObject private var store: PhoneStore
    var projectID: String?

    var body: some View {
        let items = store.questions.filter { projectID == nil || $0.pid == projectID }
        if let first = items.first {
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
        }
    }
}

struct QuestionInbox: View {
    @EnvironmentObject private var store: PhoneStore
    let projectID: String?

    var body: some View {
        let items = store.questions.filter { projectID == nil || $0.pid == projectID }
        List {
            SyncIssueRow()
            if items.isEmpty {
                ContentUnavailableView("没有待回答的问题", systemImage: "checkmark.bubble")
                    .accessibilityIdentifier("questions.empty")
            }
            ForEach(items, id: \.key) { question in
                Section {
                    QuestionCard(question: question)
                    Button {
                        store.openQuestion(question)
                    } label: {
                        Label("查看原对话", systemImage: "arrow.up.forward.app")
                    }.accessibilityIdentifier("question.open")
                } header: {
                    let project = store.catalog?.projectLabel(question.pid) ?? question.project
                    Text(verbatim: project + " · " + question.member).textCase(nil)
                }
            }
        }
        .navigationTitle("等我回答").navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.refresh() }
        .scrollDismissesKeyboard(.interactively)
    }
}

/// Both the transcript and the inbox read the live catalog, so an answer on the
/// Mac removes the same card in both places. Older Macs only have turn.approval.
struct TurnQuestions: View {
    let turn: Turn
    let sid: String
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        let items = store.questions.filter { $0.jid == turn.id && $0.sid == sid }
        ForEach(items, id: \.key) { question in
            QuestionCard(question: question)
        }
        if let approval = turn.approval, store.catalog?.questions == nil,
            !items.contains(where: { $0.id == approval.id }),
            !store.answered.contains(QuestionKey(jid: turn.id, id: approval.id))
        {
            ApprovalCard(request: approval, job: turn.id).id(approval.id)
        }
    }
}

private struct QuestionCard: View {
    let question: PhoneQuestion
    @EnvironmentObject private var store: PhoneStore
    @State private var failure = ""

    private var draft: Binding<String> {
        Binding(
            get: { store.questionDrafts[question.key] ?? "" },
            set: { store.questionDrafts[question.key] = $0.isEmpty ? nil : $0 })
    }

    var body: some View {
        if question.isApproval {
            let request = Approval(
                id: question.id, title: question.title, detail: question.detail, choices: question.options)
            ApprovalCard(request: request, job: question.jid, question: question)
        } else {
            let working = store.answering.contains(question.key)
            VStack(alignment: .leading, spacing: 10) {
                Label(question.title, systemImage: "questionmark.bubble").font(.headline)
                    .accessibilityIdentifier("question.title")
                if !question.detail.isEmpty {
                    Text(verbatim: question.detail).font(.subheadline).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                ForEach(question.options) { choice in
                    Button {
                        respond(.choice(choice.id))
                    } label: {
                        Text(verbatim: choice.label).frame(maxWidth: .infinity, minHeight: 30)
                    }.buttonStyle(.bordered).disabled(working)
                        .accessibilityIdentifier("question.choice." + choice.id)
                }
                if question.acceptsAnswer {
                    TextField("输入答复", text: draft, axis: .vertical)
                        .lineLimit(1...6).textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("question.text")
                }
                HStack {
                    if question.kind == "clarification" {
                        Button("已处理") { respond(.dismiss) }
                            .buttonStyle(.borderless).accessibilityIdentifier("question.dismiss")
                            .accessibilityHint("从列表移除，不向模型发送答复")
                    }
                    Spacer()
                    if working { ProgressView().controlSize(.small) }
                    if question.acceptsAnswer {
                        Button("回答") { respond(.text(draft.wrappedValue)) }
                            .buttonStyle(.borderedProminent).accessibilityIdentifier("question.answer")
                            .disabled(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }.disabled(working)
                if !failure.isEmpty { Text(failure).font(.footnote).foregroundStyle(.red) }
            }
            .padding(14).background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func respond(_ response: QuestionResponse) {
        failure = ""
        Task {
            do { try await store.answer(question, with: response) } catch { failure = error.localizedDescription }
        }
    }
}

struct VerificationCard: View {
    let check: CandidateVerification
    @State private var expanded = false

    private var icon: String {
        switch check.state {
        case "running": "clock"
        case "passed": "checkmark.circle"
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

import SwiftUI

extension PhoneStore {
    func appendDraft(_ text: String, sid: String, reviewTarget: Target? = nil) {
        let previous = replyDrafts[sid] ?? ""
        // Only seed an untouched draft. Its saved target survives a poll or a relaunch.
        if let reviewTarget, previous.isEmpty, draftRevision(.reply(sid)) == nil, optionsForReply(sid) == nil,
            let session = conversation?.session, session.id == sid
        {
            replyOptions[sid] = ReplyOptions(target: reviewTarget, auto: reviewTarget.auto ?? session.auto)
        }
        let appended = previous.isEmpty ? text : previous + "\n\n" + text
        replyDrafts[sid] = appended
        replySelections[sid] = NSRange(location: appended.utf16.count, length: 0)
    }
}

struct SteeringNote: View {
    let step: ConversationStep
    let sid: String

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            Text(verbatim: step.body).textSelection(.enabled)
                .padding(.horizontal, 13).padding(.vertical, 9)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
            VStack(alignment: .trailing, spacing: 4) {
                switch step.state {
                case "sent":
                    Label("已引导", systemImage: "checkmark").accessibilityIdentifier("steer.sent")
                case "error", "failed":
                    Label(step.detail?.nonempty ?? "未能送达引导", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red).textSelection(.enabled)
                    RestorePrompt(sid: sid, text: step.body)
                default: Label("正在引导", systemImage: "clock")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

struct RestorePrompt: View {
    let sid: String
    let text: String
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        Button("放回输入框") { store.appendDraft(text, sid: sid) }.font(.footnote)
    }
}

extension String {
    fileprivate var nonempty: String? { isEmpty ? nil : self }
}

struct GuestReply: View {
    let step: ConversationStep
    let turn: Turn
    let sid: String
    @EnvironmentObject private var store: PhoneStore
    @State private var expanded = false
    private var job: String { turn.id }
    @State private var stopping = false
    @State private var error = ""

    private var provider: String { step.provider ?? (step.kind == "consult" ? "codex" : "") }
    private var name: String {
        store.catalog?.providers.first { $0.id == provider }?.title
            ?? ["codex": "ChatGPT", "agy": "Gemini", "claude": "Claude", "grok": "Grok", "deepseek": "DeepSeek"][
                provider]
            ?? "受邀助手"
    }

    // Two members can share a platform and a model. Use the same numbers everywhere.
    private var crewLabels: [String: String] {
        guard step.kind == "subagent" else { return [:] }
        return store.catalog?.crewLabels(turn.steps?.filter { $0.kind == "subagent" } ?? []) ?? [:]
    }

    private func label(for member: String, in labels: [String: String]) -> String {
        turn.crew.first { $0.memberID == member }.flatMap { labels[$0.id] } ?? "其他成员"
    }

    @ViewBuilder private func crewDetails(_ labels: [String: String]) -> some View {
        if let merge = step.mergeLabel {
            let warns = step.mergeNeedsAttention
            VStack(alignment: .leading, spacing: 3) {
                Label(merge, systemImage: warns ? "exclamationmark.triangle" : "arrow.triangle.merge")
                    .foregroundStyle(warns ? Color.orange : Color.secondary)
                if let note = step.mergeNote?.nonempty, warns || expanded {
                    Text(verbatim: note).foregroundStyle(.secondary).lineLimit(expanded ? nil : 2)
                        .textSelection(.enabled)
                }
            }
            .font(.footnote).accessibilityIdentifier("guest.merge." + step.id)
        }
        let issue: String? =
            switch step.checkState {
            case "failed": "联合验收未通过"
            case "error": "未能执行联合验收"
            case "interrupted": "联合验收中断"
            default: nil
            }
        if let detail = step.checkDetail?.nonempty ?? issue, expanded || step.checkState != "none" {
            let symbol = step.checkState == "passed" ? "checkmark.circle" : "list.clipboard"
            Label(detail, systemImage: issue == nil ? symbol : "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(issue == nil ? Color.secondary : Color.orange)
                .lineLimit(expanded ? nil : 2).textSelection(.enabled)
                .accessibilityIdentifier("guest.check." + step.id)
        }
        if let warning = step.scopeWarning?.nonempty {
            Label(warning, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.orange)
                .lineLimit(expanded ? nil : 2).accessibilityIdentifier("guest.scope." + step.id)
        }
        if expanded {
            let details: [(String, [String])] = [
                ("前置成员", (step.dependencies ?? []).map { label(for: $0, in: labels) }),
                ("修改范围", step.writeScopes ?? []), ("改动文件", step.changedPaths ?? []),
            ].filter { !$0.1.isEmpty }
            ForEach(details, id: \.0) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.0).foregroundStyle(.secondary)
                    Text(verbatim: item.1.joined(separator: "\n")).textSelection(.enabled)
                }
                .font(.footnote)
            }
        }
    }

    private func heading(_ title: String, status: String, failed: Bool) -> some View {
        let identity = Text(verbatim: title).fontWeight(.medium).foregroundStyle(.primary)
        let model = step.name == name ? nil : step.name?.nonempty
        let state = Text(status).foregroundStyle(failed ? Color.red : Color.secondary)
        return HStack(spacing: 7) {
            AgentIcon(provider: provider, model: step.name ?? "")
            // Keep member numbers and the outcome legible when a long model name competes for space.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) {
                    identity
                    if let model {
                        Text(verbatim: model).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    state
                }.lineLimit(1)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        identity.truncationMode(.middle)
                        Spacer(minLength: 0)
                        state.layoutPriority(1)
                    }
                    if let model {
                        Text(verbatim: model).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(expanded ? nil : 1).truncationMode(.middle)
                    }
                }.padding(.vertical, 5)
            }
            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.bold())
        }
        .font(.subheadline)
        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
    }

    var body: some View {
        let labels = crewLabels
        let known = store.catalog?.providers.contains { $0.id == provider } == true
        let title = known ? labels[step.id] ?? name : name
        let failed = ["error", "failed"].contains(step.executionState ?? "")
        let status = failed ? "未完成" : step.executionLabel
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button {
                    expanded.toggle()
                } label: {
                    heading(title, status: status, failed: failed)
                }
                .accessibilityHint(expanded ? "收起" : (failed ? "查看分工和失败详情" : "查看分工和原回复"))
                .accessibilityIdentifier("guest.expand." + step.id)
                if step.canStop == true {
                    Button {
                        guard !stopping else { return }
                        stopping = true
                        error = ""
                        Task {
                            defer { stopping = false }
                            do { try await store.act(.cancelMember(step.id), id: job) } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    } label: {
                        Group {
                            if stopping {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "stop.circle").font(.title3).foregroundStyle(.red)
                            }
                        }.frame(width: 44, height: 44)
                    }
                    .disabled(stopping)
                    .accessibilityLabel("停止 \(title) 的子任务")
                    .accessibilityIdentifier("guest.stop." + step.id)
                }
            }
            if step.followUpJID?.nonempty != nil {
                Label("定向追问", systemImage: "arrowshape.turn.up.left").font(.caption).foregroundStyle(.secondary)
            }
            if !step.body.isEmpty {
                Text(verbatim: step.body).font(.subheadline).foregroundStyle(.secondary).lineLimit(expanded ? nil : 2)
                    .textSelection(.enabled)
            }
            crewDetails(labels)
            if !error.isEmpty && step.canStop == true {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.red).textSelection(.enabled)
            }
            MemberActions(step: step, turn: turn, sid: sid, name: title)
            if let response = step.response?.nonempty {
                if expanded {
                    Divider()
                    HStack {
                        Text(failed ? "失败详情" : "原回复").foregroundStyle(.secondary)
                        Spacer()
                        CopyButton(value: response, title: failed ? "复制失败详情" : "复制原回复")
                        ReplyMenu(text: response, sid: sid)
                    }.font(.footnote)
                    AnswerText(text: response).equatable()
                } else if failed {
                    Text(verbatim: response).font(.footnote).foregroundStyle(.red).lineLimit(3).truncationMode(.head)
                        .accessibilityIdentifier("guest.failure." + step.id)
                }
            }
        }
        .padding(.horizontal, 12).padding(.top, 2).padding(.bottom, 12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct ApprovalCard: View {
    let request: Approval
    let job: String
    var question: PhoneQuestion?
    @EnvironmentObject private var store: PhoneStore
    @State private var working: String?
    @State private var failure = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(request.title, systemImage: "hand.raised").font(.headline)
            if !request.detail.isEmpty {
                Text(verbatim: request.detail).font(.callout.monospaced()).textSelection(.enabled)
            }
            ForEach(request.choices) { choice in
                Button {
                    guard working == nil else { return }
                    working = choice.id
                    failure = ""
                    Task {
                        defer { working = nil }
                        do {
                            if let question {
                                try await store.answer(question, with: .choice(choice.id))
                            } else {
                                try await store.act(.approve(requestID: request.id, choice: choice.id), id: job)
                            }
                        } catch {
                            failure = error.localizedDescription
                        }
                    }
                } label: {
                    HStack {
                        Text(choice.label)
                        if working == choice.id { ProgressView().controlSize(.small) }
                    }.frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.bordered)
                .disabled(working != nil || question.map { store.answering.contains($0.key) } == true)
                .accessibilityIdentifier("approval." + choice.id)
            }
            if !failure.isEmpty { Text(failure).font(.footnote).foregroundStyle(.red) }
        }
        .padding(14).background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct ReplyMenu: View {
    let text: String
    let sid: String
    @EnvironmentObject private var store: PhoneStore
    @State private var selection: String?

    var body: some View {
        Menu {
            Button("选择文本", systemImage: "selection.pin.in.out") { selection = text }
                .accessibilityIdentifier("reply.select")
            Button("引用到输入框", systemImage: "text.quote") {
                let quote = text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
                store.appendDraft(quote + "\n\n", sid: sid)
            }.accessibilityIdentifier("reply.quote")
            ShareLink(item: text)
        } label: {
            Image(systemName: "ellipsis").frame(width: 36, height: 36).contentShape(Rectangle())
        }
        .foregroundStyle(.secondary)
        .accessibilityLabel("回复操作")
        .accessibilityIdentifier("reply.more")
        .sheet(isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } })) {
            NavigationStack {
                // Freeze this copy during selection. Streaming updates can otherwise move the handles.
                SelectableReply(text: selection ?? "")
                    .navigationTitle("选择文本").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            CopyButton(value: selection ?? "", title: "复制全文")
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { selection = nil }.accessibilityIdentifier("selection.done")
                        }
                    }
            }
        }
    }
}

private struct SelectableReply: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = .init(top: 16, left: 14, bottom: 20, right: 14)
        view.accessibilityIdentifier = "selection.text"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
}

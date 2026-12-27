import SwiftUI

extension ConversationStep {
    /// Execution only. A merge problem is shown separately and does not hide a delivered reply.
    var executionLabel: String {
        switch executionState {
        case "busy": crewLabel ?? "进行中"
        case "ok": "已回复"
        case "error": "未完成"
        case "stopped": "已停止"
        default: crewLabel ?? "协作中"
        }
    }
}

/// One text and one action. The draft lives in the store, so closing the sheet keeps it.
struct CrewComposer<Footer: View>: View {
    let title, prompt, action, draftKey: String
    var optional = false
    let submit: (String) async throws -> Void
    @ViewBuilder let footer: () -> Footer
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var failure = ""
    @FocusState private var focused: Bool

    private var text: String { store.crewDrafts[draftKey] ?? "" }
    private var value: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section {
                TextField(
                    prompt,
                    text: Binding(
                        get: { text }, set: { store.crewDrafts[draftKey] = $0.isEmpty ? nil : $0 }),
                    axis: .vertical
                )
                .lineLimit(3...10).focused($focused).disabled(working)
                .onChange(of: text) { _, _ in failure = "" }
                .accessibilityIdentifier("crew.text")
            } footer: {
                footer()
            }
            if !failure.isEmpty {
                Label(failure, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.red)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { focused = !optional }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    send()
                } label: {
                    if working { ProgressView().accessibilityLabel(Text("正在" + action)) } else { Text(action) }
                }
                .disabled(working || (!optional && value.isEmpty))
                .accessibilityIdentifier("crew.send")
            }
        }
    }

    private func send() {
        guard !working else { return }
        let draft = text
        let sent = value
        working = true
        failure = ""
        Task {
            defer { working = false }
            do {
                try await submit(sent)
                if text.utf8.elementsEqual(draft.utf8) { store.crewDrafts[draftKey] = nil }
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct MemberActions: View {
    let step: ConversationStep
    let turn: Turn
    let sid: String
    let name: String
    @EnvironmentObject private var store: PhoneStore
    @State private var page: Page?

    private enum Page: String, Identifiable {
        case message, followUp
        var id: Self { self }
    }

    private var canMessage: Bool { turn.running && !step.finished && !(step.memberID ?? "").isEmpty }

    var body: some View {
        if store.catalog?.supportsLiny2 == true, canMessage || step.followUpMember != nil {
            Button {
                page = canMessage ? .message : .followUp
            } label: {
                Label(canMessage ? "发消息" : "追问", systemImage: canMessage ? "paperplane" : "arrowshape.turn.up.left")
            }
            .font(.footnote).buttonStyle(.bordered)
            .accessibilityLabel((canMessage ? "给\(name)发消息" : "追问\(name)"))
            .accessibilityIdentifier((canMessage ? "guest.message." : "guest.followUp.") + step.id)
            .sheet(item: $page) { page in
                NavigationStack {
                    switch page {
                    case .message: message
                    case .followUp: followUp
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    private var message: some View {
        CrewComposer(
            title: "发给\(name)", prompt: "补充要求或回答问题", action: "发送",
            draftKey: "message:\(sid):\(turn.id):\(step.id)"
        ) { text in
            try await store.act(id: turn.id) {
                .messageMember(requestID: $0, memberID: step.memberID ?? "", text: text)
            }
        } footer: {
            Text("只发给这位成员，不会打断其他成员。")
        }
    }

    private var followUp: some View {
        CrewComposer(
            title: "追问\(name)", prompt: "想继续问什么？", action: "发送",
            draftKey: "follow:\(sid):\(turn.id):\(step.id)"
        ) { text in
            let request = try store.followUp(step, sid: sid, text: text)
            do {
                try await store.send(request)
            } catch {
                // Once saved, the shared outbox owns the retry and keeps the request ID.
                if store.pending?.requestID != request.requestID { throw error }
            }
        } footer: {
            Text("会附上这位成员原来的分工和答复，由主持人在本对话中汇总新的回复。")
        }
    }
}

struct CrewFooter: View {
    let turn: Turn
    let sid: String
    @EnvironmentObject private var store: PhoneStore
    @State private var adding = false
    @State private var expanded = false

    private var canAdd: Bool {
        store.catalog?.supportsLiny2 == true && turn.running && turn.phase != "queued" && !turn.crew.isEmpty
            && (turn.teamwork == "members" || (turn.teamwork == nil && turn.crew.contains { !$0.finished }))
    }

    var body: some View {
        let messages = turn.crewMessages ?? []
        if canAdd || !messages.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        messageButton(messages).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        addButton.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        messageButton(messages)
                        addButton
                    }
                }
                if expanded {
                    let names = memberNames
                    ForEach(messages) { row($0, names: names) }
                }
            }
            .font(.footnote)
            .sheet(isPresented: $adding) {
                if let catalog = store.catalog {
                    NavigationStack {
                        AddMemberView(
                            catalog: catalog, turn: turn,
                            mode: store.conversation?.session.mode ?? "agent")
                    }
                }
            }
        }
    }

    @ViewBuilder private func messageButton(_ messages: [CrewMessage]) -> some View {
        if !messages.isEmpty {
            let failed = messages.filter(\.failed).count
            Button {
                expanded.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label(
                        "成员消息 \(messages.count)",
                        systemImage: expanded ? "chevron.up" : "bubble.left.and.bubble.right"
                    )
                    if failed > 0 {
                        Text("\(failed) 条未送达").foregroundStyle(.red)
                    }
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityHint(expanded ? "收起成员消息" : "展开成员消息")
            .accessibilityIdentifier("crew.messages")
        }
    }

    @ViewBuilder private var addButton: some View {
        if canAdd {
            Button {
                adding = true
            } label: {
                Label("添加成员", systemImage: "person.badge.plus").frame(minHeight: 30)
            }
            .buttonStyle(.bordered).accessibilityIdentifier("crew.add")
        }
    }

    private var memberNames: [String: String] {
        let steps = turn.steps?.filter { $0.kind == "subagent" } ?? []
        let labels = store.catalog?.crewLabels(steps) ?? [:]
        var names = [String: String]()
        for step in steps {
            guard let id = step.memberID, !id.isEmpty, names[id] == nil else { continue }
            names[id] = labels[step.id] ?? step.name
        }
        return names
    }

    private func row(_ message: CrewMessage, names: [String: String]) -> some View {
        let route = [names[message.senderID], "发给 " + (names[message.memberID] ?? "成员")].compactMap { $0 }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(route.joined(separator: " ")).fontWeight(.medium)
                Spacer(minLength: 4)
                Text(message.status).foregroundStyle(message.failed ? Color.red : Color.secondary)
                    .layoutPriority(1)
            }
            Text(verbatim: message.text).font(.subheadline).textSelection(.enabled)
            if !message.detail.isEmpty {
                Text(verbatim: message.detail).foregroundStyle(message.failed ? Color.red : Color.secondary)
            }
            if message.failed { RestorePrompt(sid: sid, text: message.text) }
        }
        .padding(11).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct AddMemberView: View {
    let catalog: Catalog
    let turn: Turn
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    // Keep one identity across retries. A new ID would add a second person.
    @State private var member: Target
    @State private var working = false
    @State private var failure = ""

    init(catalog: Catalog, turn: Turn, mode: String) {
        self.catalog = catalog
        self.turn = turn
        let provider = catalog.providers.first(where: \.available) ?? catalog.providers.first
        _member = State(
            initialValue: Target(provider: provider?.id ?? "", mode: mode, memberID: newRequestID()))
    }

    private var provider: Provider? { catalog.providers.first { $0.id == member.provider } }

    private var peers: [CrewPeer] {
        let labels = catalog.crewLabels(turn.steps?.filter { $0.kind == "subagent" } ?? [])
        return turn.crew.compactMap { step in
            step.memberID.map { CrewPeer(id: $0, name: labels[step.id] ?? "成员") }
        }
    }

    // Existing members have no new prerequisites, so only the new row needs checking.
    private var problem: String? {
        Target.crewProblem(peers.map { Target(provider: "", memberID: $0.id) } + [member.assigned])
    }

    private var ready: Bool {
        !working && provider != nil && problem == nil
            && !(member.assignment ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section {
                Picker("平台", selection: providerID) {
                    ForEach(catalog.providers) { Text($0.title).tag($0.id) }
                }
                .accessibilityIdentifier("crew.provider")
                ModelSettings(provider: provider, target: $member, identifier: "crew.new")
                AssignmentField(target: $member, identifier: "crew.assignment", required: true)
                CrewOptions(target: $member, peers: peers, identifier: "new")
            } footer: {
                if let issue = problem ?? connectionIssue(provider) {
                    Label(issue, systemImage: "exclamationmark.circle")
                } else {
                    Text("新成员会加入正在进行的这一轮，请写明分工。")
                }
            }
            if !failure.isEmpty {
                Label(failure, systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.red)
            }
        }
        .disabled(working)
        .onChange(of: member) { _, _ in failure = "" }
        .navigationTitle("添加成员")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    add()
                } label: {
                    if working { ProgressView() } else { Text("添加") }
                }
                .disabled(!ready).accessibilityIdentifier("crew.add.confirm")
            }
        }
    }

    private var providerID: Binding<String> {
        Binding(
            get: { member.provider },
            set: { id in
                guard id != member.provider else { return }
                member.provider = id
                member.model = ""
                member.effort = ""
                member.codexFast = nil
            })
    }

    private func add() {
        guard ready else { return }
        let value = member.assigned.withCodexSpeed(in: catalog)
        working = true
        failure = ""
        Task {
            defer { working = false }
            do {
                try await store.act(id: turn.id) { .addMember(requestID: $0, member: value) }
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

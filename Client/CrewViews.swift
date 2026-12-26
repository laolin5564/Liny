import SwiftUI

private func scopes(_ text: String) -> [String] {
    text.components(separatedBy: CharacterSet(charactersIn: ",，、\n"))
        .map(\.trimmed).filter { !$0.isEmpty }
}

private struct Predecessor: Identifiable {
    let id, title: String
}

private struct Dependencies: View {
    let peers: [Predecessor]
    @Binding var selected: [String]
    var body: some View {
        Menu {
            Button("无需等待") { selected = [] }
            Divider()
            ForEach(peers) { peer in
                Toggle(peer.title, isOn: Binding(
                    get: { selected.contains(peer.id) },
                    set: { enabled in
                        selected.removeAll { $0 == peer.id }
                        if enabled { selected.append(peer.id) }
                    }))
            }
        } label: {
            Text(selected.isEmpty ? "并行开始" : "等待 \(selected.count) 人")
        }.frame(width: 108).controlSize(.small).disabled(peers.isEmpty)
            .help(peers.filter { selected.contains($0.id) }.map(\.title).joined(separator: "\n"))
    }
}

struct DraftMemberPlan: View {
    @EnvironmentObject private var ws: Workspace
    @Binding var member: DraftMember
    @State private var input = ""

    private var peers: [Predecessor] {
        ws.draftMembers.enumerated().compactMap { number, other in
            guard other.id != member.id else { return nil }
            let name = "\(number + 1) · \(AgentInfo.short(other.options.agent))"
            let suffix = other.assignment.trimmed.isEmpty ? ws.modelName(other.options) : other.assignment
            return Predecessor(id: other.id, title: name + " · " + String(suffix.prefix(28)))
        }
    }
    private var conflicts: String {
        let names = ws.draftMembers.enumerated().compactMap { number, other -> String? in
            guard other.id != member.id, member.dependencies?.contains(other.id) != true,
                other.dependencies?.contains(member.id) != true else { return nil }
            for path in member.writeScopes ?? [] {
                let a = path.hasSuffix("/") ? path : path + "/"
                for scope in other.writeScopes ?? [] {
                    let b = scope.hasSuffix("/") ? scope : scope + "/"
                    if a.hasPrefix(b) || b.hasPrefix(a) { return "成员 \(number + 1)" }
                }
            }
            return nil
        }
        return names.joined(separator: "、")
    }

    var body: some View {
        HStack(spacing: 6) {
            TextField("改动范围（可选，用逗号分隔路径）", text: $input)
                .textFieldStyle(.roundedBorder).controlSize(.small)
                .onAppear { input = (member.writeScopes ?? []).joined(separator: "，") }
                .onChange(of: input) { _, value in member.writeScopes = scopes(value) }
            if !conflicts.isEmpty {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.amber)
                    .help("与" + conflicts + "的范围重叠。可调整分工、设置前置任务或保持并行。")
                    .accessibilityLabel("与" + conflicts + "的范围重叠")
            }
            Dependencies(peers: peers, selected: Binding(
                get: { member.dependencies ?? [] }, set: { member.dependencies = $0 }))
        }
    }
}

private extension Turn {
    var participants: [Predecessor] {
        blocks.filter { $0.kind == "subagent" }.enumerated().compactMap { number, step in
            guard let id = step.memberID else { return nil }
            let name = AgentInfo.short(step.provider ?? agent)
            return Predecessor(id: id, title: "\(number + 1) · \(name) · \(step.body.prefix(24))")
        }
    }
}

struct CrewAddButton: View {
    @ObservedObject var ws: Workspace
    let turn: Turn
    @State private var visible = false
    var body: some View {
        Button { visible = true } label: {
            Label("追加成员", systemImage: "person.badge.plus")
        }.buttonStyle(SoftStyle()).accessibilityIdentifier("crewAdd")
            .popover(isPresented: $visible) {
                CrewCompose(ws: ws, turn: turn, target: nil)
            }
    }
}

struct CrewCardActions: View {
    let ws: Workspace
    let turn: Turn
    let step: Step
    let expanded: Bool
    @State private var visible = false
    private var merging: String {
        switch step.mergeState {
        case "pending": return "待汇入"
        case "merged": return "已汇入主持人副本"
        case "unchanged": return "无文件改动"
        case "conflict": return "合并冲突"
        case "blocked": return "未汇入"
        case "error": return "合并出错"
        default: return ""
        }
    }
    private var messages: [CrewMessage] {
        (turn.crewMessages ?? []).filter { $0.memberID == step.memberID }
    }
    private var warning: Bool { ["conflict", "error", "blocked"].contains(step.mergeState ?? "") }
    private func sender(_ message: CrewMessage) -> String {
        if message.senderID == "host" { return "主持人" }
        return turn.participants.first { $0.id == message.senderID }?.title ?? "原成员"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                if let status = step.crewStatus, !status.isEmpty { Text(status) }
                if !merging.isEmpty {
                    Label(merging, systemImage: warning ? "exclamationmark.triangle" : "arrow.triangle.merge")
                        .foregroundStyle(warning ? Ink.amber : Ink.muted)
                }
                Spacer()
                if step.memberID != nil && step.state == "busy" && turn.teamwork == "members" && !turn.done {
                    Button("发消息") { visible = true }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                        .accessibilityIdentifier("crewMessage-" + step.id)
                } else if turn.done && step.referenceAnswer != nil {
                    Button("追问这位成员") { visible = true }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                        .accessibilityIdentifier("crewFollowUp-" + step.id)
                }
            }.popover(isPresented: $visible) {
                CrewCompose(ws: ws, turn: turn, target: step)
            }
            if let detail = step.mergeDetail, !detail.isEmpty, expanded || warning {
                Text(verbatim: detail).foregroundStyle(warning ? Ink.amber : Ink.muted)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if let detail = step.checkDetail, !detail.isEmpty, expanded || step.checkState != "none" {
                Label(detail, systemImage: step.checkState == "passed" ? "checkmark.circle" : "list.clipboard")
                    .foregroundStyle(["error", "failed", "interrupted"].contains(step.checkState ?? "") ? Ink.amber : Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = step.scopeWarning, !note.isEmpty {
                Text(verbatim: note).foregroundStyle(Ink.amber).textSelection(.enabled)
            }
            if expanded {
                if let paths = step.writeScopes, !paths.isEmpty { Text("负责范围 · " + paths.joined(separator: "、")) }
                if let ids = step.dependencies, !ids.isEmpty {
                    let names = turn.participants.filter { ids.contains($0.id) }.map(\.title)
                    Text("前置任务 · " + names.joined(separator: "、"))
                }
                if let paths = step.changedPaths, !paths.isEmpty {
                    Text("提交文件 · " + paths.joined(separator: "、")).textSelection(.enabled)
                }
            }
            if !messages.isEmpty {
                if !expanded && messages.count > 1 { Text("共 \(messages.count) 条协作消息，展开查看全部") }
                ForEach(expanded ? messages : Array(messages.suffix(1))) { message in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(sender(message) + " → " + message.detail)
                            .foregroundStyle(message.state == "error" ? Ink.amber : Ink.muted)
                        Text(verbatim: message.text).lineLimit(expanded ? nil : 2).textSelection(.enabled)
                            .foregroundStyle(Ink.text)
                    }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
                }
            }
        }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 4)
    }
}

private struct CrewCompose: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var ws: Workspace
    let turn: Turn
    let target: Step?
    @State private var selected = ""
    @State private var model = ""
    @State private var text = ""
    @State private var path = ""
    @State private var dependencies: [String] = []
    @State private var issue = ""
    @State private var busy = false
    @State private var requestID = Identity.new()
    @State private var memberID = Identity.new()
    @FocusState private var focused: Bool

    private var followUp: Bool { target != nil && turn.done }
    private var title: String { target == nil ? "追加成员" : followUp ? "追问这位成员" : "追加分工或消息" }
    private var provider: String { target?.provider ?? (selected.isEmpty ? ws.enabledIDs.first ?? "" : selected) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if let target {
                Text(AgentInfo.short(provider) + " · " + target.body).lineLimit(3).foregroundStyle(Ink.muted)
            } else {
                HStack {
                    Picker("智能体", selection: Binding(get: { provider }, set: { selected = $0; model = "" })) {
                        ForEach(ws.enabledIDs, id: \.self) { id in Text(AgentInfo.short(id)).tag(id) }
                    }
                    Picker("模型", selection: $model) {
                        Text("跟随默认").tag("")
                        ForEach(ws.memberModels(provider).filter { !$0.id.isEmpty }) { item in
                            Text(item.title).tag(item.id)
                        }
                    }.labelsHidden()
                }
                HStack {
                    TextField("改动范围，用逗号分隔路径", text: $path)
                    Dependencies(peers: turn.participants, selected: $dependencies)
                }
            }
            TextField(target == nil ? "给新成员的分工" : "输入给这位成员的消息", text: $text, axis: .vertical)
                .lineLimit(3...8).focused($focused).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("crewText")
            if !issue.isEmpty { Text(verbatim: issue).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(followUp ? "发起追问" : "发送") { send() }.keyboardShortcut(.defaultAction)
                    .disabled(busy || text.trimmed.isEmpty || provider.isEmpty)
            }
        }.frame(width: 378).padding(17).font(.system(size: 13)).onAppear { focused = true }
    }

    private func send() {
        let host = Options(mode: turn.mode, model: turn.model, effort: turn.effort, auto: turn.auto,
                           provider: turn.agent, botID: turn.botID, codexAccess: turn.codexAccess)
        var choice = ws.preset(provider, previous: host)
        choice.model = target?.name ?? model
        let message = text.trimmed
        if followUp, let target {
            do {
                guard let session = ws.library.sessions.first(where: { $0.id == turn.sid }) else {
                    throw DispatchFailure("找不到原对话。")
                }
                let guest = Recipient(options: choice, assignment: message, slotID: target.memberID, followUpJID: target.id)
                try ws.dispatch(content: Draft(text: message), pid: session.pid, sid: turn.sid,
                                recipients: [Recipient(options: host)], collaborators: [guest])
                ws.scrollID += 1
                dismiss()
            } catch { issue = error.localizedDescription }
            return
        }
        var request = WorkControl(op: "crew", jid: turn.id, action: target == nil ? "add" : "message",
                                  requestID: requestID)
        if let target {
            request.memberID = target.memberID
            request.text = message
        } else {
            request.member = AgentMember(provider: provider, model: ws.requestModel(choice), effort: ws.effort(for: choice),
                                         assignment: message, codexAccess: provider == "codex" ? host.codexAccess : nil,
                                         memberID: memberID, dependencies: dependencies, writeScopes: scopes(path))
        }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await ws.control(request); dismiss() }
            catch { issue = error.localizedDescription }
        }
    }
}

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
                Toggle(
                    peer.title,
                    isOn: Binding(
                        get: { selected.contains(peer.id) },
                        set: { enabled in
                            guard enabled != selected.contains(peer.id) else { return }
                            if enabled { selected.append(peer.id) } else { selected.removeAll { $0 == peer.id } }
                        }))
            }
        } label: {
            Text(selected.isEmpty ? "并行开始" : "等待 \(selected.count) 人")
        }.frame(width: 108).controlSize(.small).disabled(peers.isEmpty)
            .accessibilityLabel("前置任务")
            .help(
                selected.isEmpty
                    ? "默认并行，选择需要先完成的成员"
                    : peers.filter { selected.contains($0.id) }.map(\.title).joined(separator: "\n"))
    }
}

struct DraftMemberPlan: View {
    @EnvironmentObject private var ws: Workspace
    @Binding var member: DraftMember
    @State private var input: String?

    private var peers: [Predecessor] {
        let id = member.id
        return ws.draftMembers.enumerated().compactMap { number, other in
            guard other.id != id else { return nil }
            let name = "\(number + 1) · \(AgentInfo.short(other.options.agent))"
            let suffix = other.assignment.trimmed.isEmpty ? ws.modelName(other.options) : other.assignment
            return Predecessor(id: other.id, title: name + " · " + String(suffix.prefix(28)))
        }
    }
    private func conflicts() -> String {
        let repo = ws.current?.pid ?? ""
        let writers = ws.draftMembers.enumerated().map { $1.writer($0, repository: repo) }
        let id = member.id
        let matches = PlannedWriter.intersections(writers, readOnly: ws.options.mode == .ask)
        let ids = Set(matches.filter { $0.first == id || $0.second == id }.flatMap { [$0.first, $0.second] })
        return writers.filter { $0.id != id && ids.contains($0.id) }.map(\.name).joined(separator: "、")
    }

    var body: some View {
        let paths = member.writeScopes ?? []
        let overlap = conflicts()
        // Keep the exact separators while typing. Only commit changed paths, never write on appearance.
        let scopeText = Binding<String>(
            get: { input ?? paths.joined(separator: "，") },
            set: { value in
                input = value
                let edited = scopes(value)
                if edited != (member.writeScopes ?? []) { member.writeScopes = edited.isEmpty ? nil : edited }
            })
        HStack(spacing: 6) {
            TextField("改动范围（可选，逗号分隔）", text: scopeText)
                .textFieldStyle(.roundedBorder).controlSize(.small)
                .accessibilityLabel("改动范围")
                .help(paths.isEmpty ? "可用中英文逗号、顿号或换行分隔路径" : paths.joined(separator: "\n"))
                .onChange(of: paths) { _, value in
                    if let input, scopes(input) != value { self.input = nil }
                }
            if !overlap.isEmpty {
                Label("重叠", systemImage: "exclamationmark.triangle").foregroundStyle(Ink.amber)
                    .font(.system(size: 11)).fixedSize()
                    .help("与" + overlap + "的范围重叠。可调整分工、设置前置任务或保持并行。")
                    .accessibilityLabel("与" + overlap + "的范围重叠")
            }
            Dependencies(
                peers: peers,
                selected: Binding(get: { member.dependencies ?? [] }, set: { member.dependencies = $0 }))
        }
    }
}

private extension Turn {
    var participants: [Predecessor] {
        blocks.filter { $0.kind == "subagent" }.enumerated().compactMap { number, step in
            guard let id = step.memberID else { return nil }
            let name = AgentInfo.short(step.provider ?? agent)
            let task = step.body.prefix(24).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let title = "\(number + 1) · \(name)" + (task.isEmpty ? "" : " · " + task)
            return Predecessor(id: id, title: title)
        }
    }
}

extension CrewMessage {
    fileprivate var receipt: (symbol: String, label: String) {
        switch state {
        case "queued": return ("clock", "等待派发")
        case "pending": return ("clock", "等待回执")
        case "sent": return ("checkmark.circle", "已送达")
        case "error": return ("exclamationmark.triangle", "发送失败")
        default: return ("envelope", "协作消息")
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
    @State private var reassigning = false

    private func reassign() {
        guard !reassigning else { return }
        reassigning = true
        var request = WorkControl(op: "crew", jid: turn.id, action: "reassign")
        request.memberID = step.memberID
        Task { @MainActor in
            do { try await ws.control(request) } catch { ws.tell(error.localizedDescription) }
            reassigning = false
        }
    }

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
    private var warning: Bool { ["conflict", "error", "blocked"].contains(step.mergeState ?? "") }
    private var sharedFiles: [String] {
        guard let changed = step.changedPaths, !changed.isEmpty else { return [] }
        let other = Set(turn.blocks.filter { $0.kind == "subagent" && $0.id != step.id }
            .flatMap { $0.changedPaths ?? [] }.map { $0.lowercased() })
        return changed.filter { other.contains($0.lowercased()) }
    }
    private var canFollowUp: Bool {
        guard turn.done else { return false }
        if step.state == "ok" { return step.detail.contains { !$0.isWhitespace } }
        return step.referenceAnswer != nil
    }
    var body: some View {
        let messages = (turn.crewMessages ?? []).filter { $0.memberID == step.memberID }
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                if let status = step.crewStatus, !status.isEmpty {
                    Text(step.isWaitingForMember ? "等待前置任务" : status)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !merging.isEmpty {
                    Label(merging, systemImage: warning ? "exclamationmark.triangle" : "arrow.triangle.merge")
                        .foregroundStyle(warning ? Ink.amber : Ink.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let attempts = step.attempts, attempts > 1 {
                    Text("第 \(attempts) 次领取").fixedSize().help(step.lastFailure ?? "")
                }
                Spacer(minLength: 0)
                if turn.swarm == true, step.state == "busy", !step.isUnclaimed, !step.isWaitingForMember,
                    turn.teamwork == "members", !turn.done
                {
                    Button("换人", action: reassign).buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                        .disabled(reassigning)
                        .help("停止这次执行，把任务放回任务池，由其他空闲成员重新完成。")
                        .accessibilityIdentifier("crewReassign-" + step.id)
                }
                if step.memberID != nil && step.state == "busy" && turn.teamwork == "members" && !turn.done {
                    Button("发消息") { visible = true }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                        .accessibilityIdentifier("crewMessage-" + step.id)
                } else if canFollowUp {
                    Button("追问这位成员") { visible = true }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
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
                let failed = ["error", "failed", "interrupted"].contains(step.checkState ?? "")
                let symbol = step.checkState == "passed" ? "checkmark.circle" : "list.clipboard"
                Label(detail, systemImage: failed ? "exclamationmark.triangle" : symbol)
                    .foregroundStyle(failed ? Ink.amber : Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = step.scopeWarning, !note.isEmpty {
                Text(verbatim: note.replacingOccurrences(of: "工作范围重叠，", with: "预计重叠，"))
                    .foregroundStyle(Ink.amber).textSelection(.enabled)
            }
            let shared = sharedFiles
            if !shared.isEmpty {
                Text("实际重叠 · " + shared.joined(separator: "、")).textSelection(.enabled)
            }
            if expanded {
                if let paths = step.writeScopes, !paths.isEmpty {
                    Text("负责范围 · " + paths.joined(separator: "、")).textSelection(.enabled)
                }
                if let ids = step.dependencies, !ids.isEmpty {
                    let peers = turn.participants
                    let names = ids.map { id in peers.first { $0.id == id }?.title ?? "成员 \(id.prefix(8))" }
                    Text("前置任务 · " + names.joined(separator: "、")).textSelection(.enabled)
                }
                if let paths = step.changedPaths, !paths.isEmpty {
                    Text("改动文件（\(paths.count)）").fontWeight(.medium)
                    Text(verbatim: paths.joined(separator: "\n"))
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !messages.isEmpty { receipts(messages) }
        }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 4)
    }

    @ViewBuilder private func receipts(_ messages: [CrewMessage]) -> some View {
        if !expanded && messages.count > 1 {
            let failed = messages.dropLast().filter { $0.state == "error" }.count
            if failed > 0 {
                Label("此前有 \(failed) 条消息发送失败，展开查看", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Ink.amber)
            } else {
                Text("共 \(messages.count) 条协作消息，展开查看全部")
            }
        }
        let visibleMessages = expanded ? messages : Array(messages.suffix(1))
        let peers = visibleMessages.contains { $0.senderID != "host" } ? turn.participants : []
        ForEach(visibleMessages) { message in
            let sender = message.senderID == "host" ? "主持人" : peers.first { $0.id == message.senderID }?.title ?? "原成员"
            let receipt = message.receipt
            VStack(alignment: .leading, spacing: 3) {
                let detail = message.detail.isEmpty ? receipt.label : message.detail
                Label(sender + " · " + detail, systemImage: receipt.symbol)
                    .foregroundStyle(message.state == "error" ? Ink.amber : Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: message.text).lineLimit(expanded ? nil : 2).textSelection(.enabled)
                    .foregroundStyle(Ink.text)
            }.padding(7).frame(maxWidth: .infinity, alignment: .leading)
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
        }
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
    @State private var acknowledged = false
    @State private var previous: WorkControl?
    @FocusState private var focused: Bool

    private var followUp: Bool { target != nil && turn.done }
    private var title: String { target == nil ? "追加成员" : followUp ? "追问这位成员" : "追加分工或消息" }
    private var provider: String {
        if let target { return target.provider.flatMap { $0.isEmpty ? nil : $0 } ?? turn.agent }
        return selected.isEmpty ? ws.enabledIDs.first ?? "" : selected
    }
    private var fields: [String] { [text, selected, model, path] + dependencies }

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
            if !issue.isEmpty {
                Text(verbatim: issue).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
            } else if acknowledged {
                Label("上一条请求已接收，当前修改还未发送", systemImage: "checkmark.circle")
                    .foregroundStyle(Ink.muted)
            }
            HStack {
                Spacer()
                if busy { Waiting(size: 12) }
                Button(busy ? "关闭" : "取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(busy ? "等待回执" : followUp ? "发起追问" : "发送") { send() }.keyboardShortcut(.defaultAction)
                    .disabled(busy || text.trimmed.isEmpty || provider.isEmpty)
            }
        }.frame(width: 378).padding(17).font(.system(size: 13)).onAppear { focused = true }
    }

    private func send() {
        guard !busy else { return }
        issue = ""
        acknowledged = false
        let host = Options(mode: turn.mode, model: turn.model, effort: turn.effort, auto: turn.auto,
            provider: turn.agent, botID: turn.botID, codexAccess: turn.codexAccess,
            codexFast: turn.codexFast, codexAccount: turn.codexAccount)
        var choice = ws.preset(provider, previous: host)
        choice.model = target?.name ?? model
        let message = text.trimmed
        if followUp, let target {
            do {
                guard let session = ws.library.sessions.first(where: { $0.id == turn.sid }) else {
                    throw DispatchFailure("找不到原对话。")
                }
                let guest = Recipient(
                    options: choice, assignment: message, slotID: target.memberID, followUpJID: target.id)
                try ws.dispatch(content: Draft(text: message), pid: session.pid, sid: turn.sid,
                                recipients: [Recipient(options: host)], collaborators: [guest])
                ws.scrollID += 1
                dismiss()
            } catch { issue = error.localizedDescription }
            return
        }
        var request = WorkControl(op: "crew", jid: turn.id, action: target == nil ? "add" : "message")
        if let target {
            request.memberID = target.memberID
            request.text = message
        } else {
            request.member = AgentMember(
                provider: provider, model: ws.requestModel(choice), effort: ws.effort(for: choice),
                assignment: message, codexAccess: provider == "codex" ? host.codexAccess : nil,
                codexFast: ws.codexSpeed(for: choice), codexAccount: choice.accountID, memberID: previous?.member?.memberID ?? Identity.new(),
                dependencies: dependencies, writeScopes: scopes(path))
        }
        // A lost receipt can be retried with the same payload and a fresh local ticket.
        // An edited request must not collide with the first request or its new member.
        if let prior = previous, prior.jid == request.jid, prior.action == request.action,
            prior.memberID == request.memberID, prior.text == request.text, prior.member == request.member
        {
            request.requestID = prior.requestID
        } else if previous != nil && request.member != nil {
            request.member?.memberID = Identity.new()
        }
        previous = request
        busy = true
        let submitted = fields
        Task { @MainActor in
            defer { busy = false }
            do {
                try await ws.control(request)
                if fields == submitted {
                    dismiss()
                } else {
                    previous = nil
                    acknowledged = true
                }
            } catch { issue = error.localizedDescription }
        }
    }
}

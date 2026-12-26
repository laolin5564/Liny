import AppKit
import QuickLook
import SwiftUI

// Pending and accepted messages share a wire ID, but have different row state.
private enum TranscriptID: Hashable {
    case turn(String)
    case pending(String)
    case step(String, String)
    case summary(String)
    case footer(String)
    case end
}

// Keep indices into the immutable turns snapshot instead of copying each turn
// into every row. A long run can contain hundreds of separate tool calls.
private struct TranscriptRow: Identifiable {
    let id: TranscriptID
    let turn: Int
    var step: Int?
    var steerTo: String?

    static func rows(_ turns: [Turn], showTools: Bool, active: Turn?) -> [Self] {
        var result = [Self]()
        for i in turns.indices {
            let t = turns[i]
            result.append(Self(id: .turn(t.id), turn: i, steerTo: t.promotion(to: active)?["steerTo"]))
            guard t.phase != "queued" else { continue }
            var afterGuests: Int?
            var waiting = false
            var hasSummary = false
            for j in t.blocks.indices {
                let step = t.blocks[j]
                if step.kind == "tool" && !showTools && step.state != "busy" && step.state != "error" { continue }
                result.append(Self(id: .step(t.id, step.id), turn: i, step: j))
                if step.kind == "subagent" {
                    afterGuests = result.count
                    waiting = waiting || step.state == "busy"
                    hasSummary = false
                } else if afterGuests != nil, step.kind == "text", !step.body.isEmpty {
                    hasSummary = true
                }
            }
            // The host can also speak before delegating. Only mark the answer after the last guest.
            if let afterGuests, !waiting, hasSummary || ["prepare", "upload", "run"].contains(t.phase) {
                result.insert(Self(id: .summary(t.id), turn: i), at: afterGuests)
            }
            if t.done || !t.files.isEmpty { result.append(Self(id: .footer(t.id), turn: i)) }
        }
        return result
    }
}

extension Submission {
    fileprivate var transcriptID: TranscriptID { .pending(id) }
}

struct Transcript: View {
    @EnvironmentObject var ws: Workspace
    let column: CGFloat
    @State private var autoFollow = true
    @State private var initialized = false
    @State private var initialTailPending = true
    @State private var iconOver = false
    @State private var imported: [ImportedMessage]?
    @State private var importError = false
    @State private var lastHeight: CGFloat = 0

    // An outbox row can become a turn between the inbox click and the next layout.
    private var revealTarget: TranscriptID? {
        guard let id = ws.revealTurnID else { return nil }
        if ws.history.contains(where: { $0.id == id }) { return .turn(id) }
        if let parent = ws.history.first(where: { $0.blocks.contains { $0.kind == "steer" && $0.id == id } }) {
            return .step(parent.id, id)
        }
        return ws.outbox.contains { $0.id == id } ? .pending(id) : nil
    }
    private struct EndPosition: Equatable {
        let height: CGFloat
        let nearEnd: Bool
        let atStart: Bool
    }
    var body: some View {
        GeometryReader { box in
            let height = box.size.height
            let turns = ws.history
            let showUsage = ws.library.showUsage
            let active = ws.currentRunning.flatMap { ws.isEnabled($0.agent) ? $0 : nil }
            let rows = TranscriptRow.rows(turns, showTools: ws.library.showTools, active: active)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if let origin = ws.current?.imported {
                            if let imported {
                                ForEach(imported.indices, id: \.self) { index in
                                    ImportedBubble(message: imported[index], origin: origin, column: column)
                                        .padding(.bottom, 16)
                                }
                                HistoryBoundary(origin: origin, sameAgent: ws.options.agent == origin.source)
                                    .padding(.bottom, 16)
                            } else if importError {
                                Label("无法读取导入的聊天记录，请检查本机资料库。", systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(Ink.amber)
                            } else {
                                HStack { Waiting(); Text("正在读取历史消息…") }.foregroundStyle(Ink.muted)
                            }
                        }
                        ForEach(rows) { row in
                            TranscriptItem(
                                ws: ws, turn: turns[row.turn], row: row, column: column, showUsage: showUsage
                            )
                        }
                        ForEach(ws.outbox, id: \.transcriptID) { request in
                            OutboxItem(request: request, column: column).padding(.top, 16)
                        }
                        Color.clear.frame(height: 17).id(TranscriptID.end)
                    }
                    .padding(.top, 18).frame(width: column)
                    .frame(maxWidth: .infinity)
                    // Read the whole stack, even when its last row has been recycled.
                    // Moving within history doesn't publish a new coordinate for
                    // every pixel. Content growth counts separately from scrolling.
                    .onGeometryChange(for: EndPosition.self) { geo in
                        let frame = geo.frame(in: .named("thread"))
                        return EndPosition(height: frame.height, nearEnd: frame.maxY <= height + 4,
                                           atStart: abs(frame.minY) < 1)
                    } action: { position in
                        let resized = position.height != lastHeight
                        lastHeight = position.height
                        if position.nearEnd || !position.atStart { initialTailPending = false }
                        if position.nearEnd {
                            autoFollow = true
                        } else if initialized && autoFollow {
                            if resized {
                                // A streamed paragraph can grow by more than a screen.
                                // Recheck the intent after the new rows have been laid out.
                                DispatchQueue.main.async {
                                    guard autoFollow, ws.revealTurnID == nil else { return }
                                    reader.scrollTo(TranscriptID.end, anchor: .bottom)
                                }
                            } else {
                                autoFollow = false
                            }
                        }
                    }
                }
                .coordinateSpace(name: "thread")
                .task(id: ws.library.selected) {
                    // LazyVStack can drop the first scroll request while estimating a long history.
                    // Retry only if the viewport never left the very top of this conversation.
                    guard initialTailPending, ws.revealTurnID == nil else { return }
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                    guard initialTailPending, initialized, autoFollow, ws.revealTurnID == nil else { return }
                    reader.scrollTo(TranscriptID.end, anchor: .bottom)
                }
                .task(id: ws.library.selected) {
                    guard let session = ws.current, let origin = session.imported else { return }
                    let root = Identity.root
                    let rows = await Task.detached(priority: .userInitiated) {
                        try? ImportedTranscript.read(root: root, sid: session.id, origin: origin)
                    }.value
                    guard !Task.isCancelled, ws.library.selected == session.id else { return }
                    importError = rows == nil
                    imported = rows
                    DispatchQueue.main.async {
                        guard autoFollow, ws.revealTurnID == nil else { return }
                        reader.scrollTo(TranscriptID.end, anchor: .bottom)
                    }
                }
                .onChange(of: ws.scrollID) { _, _ in
                    autoFollow = true
                    DispatchQueue.main.async {
                        guard ws.revealTurnID == nil else { return }
                        reader.scrollTo(TranscriptID.end, anchor: .bottom)
                    }
                }
                .onChange(of: revealTarget, initial: true) { _, id in
                    if let id {
                        initialTailPending = false
                        autoFollow = false
                        DispatchQueue.main.async {
                            guard revealTarget == id else { return }
                            reader.scrollTo(id, anchor: .top)
                            initialized = true
                            ws.revealTurnID = nil
                        }
                    } else if !initialized {
                        DispatchQueue.main.async {
                            guard ws.revealTurnID == nil else { return }
                            reader.scrollTo(TranscriptID.end, anchor: .bottom)
                            initialized = true
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    if initialized && !autoFollow {
                        Button {
                            autoFollow = true
                            withAnimation(.easeOut(duration: 0.15)) { reader.scrollTo(TranscriptID.end, anchor: .bottom) }
                        } label: {
                            Image(systemName: "arrow.down").font(.system(size: 14, weight: .medium))
                                .frame(width: 32, height: 32).background(iconOver ? Ink.flat : Ink.input, in: Circle())
                                .overlay(Circle().stroke(Ink.line))
                        }.buttonStyle(.plain).onHover { iconOver = $0 }
                            .shadow(color: .black.opacity(0.07), radius: 5, x: 0, y: 2)
                            .padding(.bottom, 4).accessibilityLabel("回到最新消息")
                    }
                }
            }
        }
    }
}

private struct OutboxItem: View {
    @EnvironmentObject var ws: Workspace
    let request: Submission
    let column: CGFloat
    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if !request.attachments.isEmpty { AttachmentStrip(items: request.attachments) }
            if !request.prompt.isEmpty {
                Text(request.prompt).font(.system(size: 14.5)).lineSpacing(4)
                    .textSelection(.enabled).padding(13)
                    .background(Ink.flat, in: RoundedRectangle(cornerRadius: 17))
                    .frame(maxWidth: column * 0.79, alignment: .trailing)
            }
            if let message = request.rejection {
                Text(message).foregroundStyle(Ink.amber).textSelection(.enabled)
                HStack {
                    Text("\(AgentInfo.short(request.agent)) · \(request.mode.title)").foregroundStyle(Ink.muted)
                    Button("重新编辑") { ws.editRejected(request) }.buttonStyle(SoftStyle())
                    if request.steerTo != nil {
                        Button(ws.currentRunning == nil ? "单独发送" : "改为排队") {
                            ws.retry(request, asTurn: true)
                        }.buttonStyle(SoftStyle())
                    } else {
                        Button("重试") { ws.retry(request) }.buttonStyle(SoftStyle())
                    }
                }
            } else {
                HStack(spacing: 7) {
                    Waiting(size: 11)
                    Text(ws.ready ? (request.steerTo == nil ? "正在提交" : "正在提交引导") : "已保存在本机，连接恢复后自动发送")
                    if !ws.ready { Button("重新连接") { ws.connect() }.buttonStyle(.plain).foregroundStyle(Ink.accent) }
                }.foregroundStyle(Ink.muted)
            }
        }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .trailing)
    }
}

// One lazy child per header, response step or footer. These rows use the
// workspace for commands only. Values that affect rendering are explicit.
private struct TranscriptItem: View {
    let ws: Workspace
    let turn: Turn
    let row: TranscriptRow
    let column: CGFloat
    let showUsage: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let index = row.step {
                let step = turn.blocks[index]
                if step.kind == "text" {
                    MessageMarkdown(text: step.body, streaming: !turn.done && index == turn.blocks.count - 1)
                        .equatable().fixedSize(horizontal: false, vertical: true)
                } else if step.kind == "tool" {
                    ToolRow(ws: ws, item: step, jid: turn.id, agent: turn.agent).equatable()
                } else if step.kind == "consult" || step.kind == "subagent" {
                    GuestReply(ws: ws, turn: turn, item: step, stopRequest: turn.cancelMemberRequest(step.id))
                } else if step.kind == "steer" {
                    UserMessage(ws: ws, t: turn, column: column, steering: step).padding(.vertical, 4)
                } else {
                    Text(step.body).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            } else if case .summary = row.id {
                HStack(spacing: 7) {
                    AgentLogo(id: turn.agent, size: 16)
                    Text(turn.done ? "\(turn.person) 汇总" : "\(turn.person) 正在汇总")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    DividerLine()
                }.padding(.top, 4)
            } else if case .footer = row.id {
                TurnFooter(ws: ws, t: turn, showUsage: showUsage)
            } else {
                TurnHeader(ws: ws, t: turn, column: column, steerTo: row.steerTo)
                    .padding(.top, row.turn > 0 ? 16 : 0)
            }
        }
    }
}

private struct TurnHeader: View {
    let ws: Workspace
    let t: Turn
    let column: CGFloat
    let steerTo: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            UserMessage(ws: ws, t: t, column: column)
            if let refs = t.sessionRefs, !refs.isEmpty {
                SessionReferenceList(ws: ws, references: refs)
            }
            if let goal = t.goal { GoalBanner(ws: ws, turn: t, goal: goal) }
            if t.teamwork == "members" && !t.done {
                CrewAddButton(ws: ws, turn: t)
            }
            if let stage = t.teamStage, let group = t.groupID, let inputs = t.teamInputs, !inputs.isEmpty {
                Button { ws.focusedGroupSheet = GroupSelection(id: group) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: t.isTeamSummary ? "text.justify.left" : "arrow.triangle.branch")
                        Text(stage + " · " + (t.phase == "waiting" ? t.title : "前序任务 \(inputs.count) 项"))
                        if let notice = t.teamNotice { Text(notice).foregroundStyle(Ink.amber) }
                        if t.phase == "done", let action = ws.teamRetryLabel(t) {
                            Text("可" + action).foregroundStyle(Ink.accent)
                        }
                        Image(systemName: "chevron.right").font(.system(size: 10))
                    }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.buttonStyle(.plain).help("查看本组的成员和交付记录")
            }
            if t.phase == "queued" {
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                    Text("排队中")
                    if let steerTo {
                        Button("立即引导") { ws.command("promote", t, steerTo: steerTo) }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent)
                            .accessibilityIdentifier("promoteTask")
                            .help("将这条消息交给当前任务处理，并从队列移除")
                    }
                    Button("取消排队") { ws.command("cancel", t) }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                }.font(.system(size: 12)).foregroundStyle(Ink.muted).frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                header
            }
        }
    }

    private var header: some View {
        let guests = t.blocks.filter { $0.kind == "subagent" }
        return HStack(alignment: .center, spacing: 7) {
            if guests.isEmpty {
                AgentGlyph(id: t.agent, size: 18)
            } else {
                AgentLogo(id: t.agent, size: 18)
            }
            Text(t.person).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            if !guests.isEmpty {
                Text("主持").font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            if !t.liveModel.isEmpty {
                Text(t.shortModel).lineLimit(1).truncationMode(.middle).font(.system(size: 11.5)).foregroundStyle(
                    Ink.muted)
            }
            if guests.isEmpty && !t.done && t.phase != "offline" {
                Waiting(size: 10)
            }
            Spacer()
            if !guests.isEmpty {
                Text("已回复 \(guests.filter { $0.state == "ok" }.count)/\(guests.count)")
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.muted).fixedSize()
            } else if !t.done && t.blocks.isEmpty {
                Text(t.title).font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
        }
    }
}

private struct TurnFooter: View {
    let ws: Workspace
    let t: Turn
    let showUsage: Bool
    @State private var showStats = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if t.phase == "error" || t.interrupted == true {
                issue
            } else if t.phase == "cancelled" {
                HStack(spacing: 8) {
                    Image(systemName: "stop.circle")
                    Text("本轮已停止")
                    Button("放回输入框") { ws.reuse(t) }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                }.foregroundStyle(Ink.muted).font(.system(size: 12))
            }
            if !t.files.isEmpty { ChangeSummary(turn: t) }
            if t.done && t.needsReply {
                ForEach(t.inboxQuestions(pid: ws.current?.pid ?? ""), id: \.questionCardKey) { question in
                    QuestionCard(item: question)
                }
            }
            if t.phase == "done", let proposal = t.teamProposal, !proposal.members.isEmpty {
                TeamProposalCard(turn: t, proposal: proposal).id(proposal.id + proposal.state)
            }
            if t.runningCheck != nil || t.done && (!t.files.isEmpty || t.verifications?.isEmpty == false) {
                VerificationButton(turn: t)
            }
            if t.done { actions }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private var issue: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "exclamationmark.circle")
                Text(t.error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }.foregroundStyle(Ink.red).font(.system(size: 13))
            if let hint = ws.teamRetryHint(t) {
                Text(hint).font(.callout).foregroundStyle(Ink.muted)
            }
            HStack {
                if t.recoverable == true {
                    Button("继续收取原任务") { ws.command("recover", t) }.buttonStyle(SoftStyle())
                }
                if let retry = ws.teamRetryLabel(t) {
                    Button(retry) { ws.retryTeam(t) }.buttonStyle(SoftStyle())
                } else if t.agent == "agy", t.blocks.isEmpty, t.native.isEmpty, (t.groupID ?? "").isEmpty {
                    Button("用反重力重试") { ws.retryGemini(t) }.buttonStyle(SoftStyle())
                }
                Button("放回输入框") { ws.reuse(t) }.buttonStyle(SoftStyle())
                Button("以这条消息新建对话") { ws.reuse(t, newThread: true) }.buttonStyle(SoftStyle())
            }
        }
    }
    private var actions: some View {
        HStack(spacing: 6) {
            if t.blocks.contains(where: { $0.kind == "text" && !$0.body.isEmpty }) {
                IconAction("doc.on.doc", "复制完整回复", size: 12, length: 23) { ws.copy(t.answer) }
            }
            TransferMenu(turn: t)
            IconAction("bookmark", "把这条回复记入项目", size: 12, length: 23) { ws.remember(t) }
            Button {
                showStats.toggle()
            } label: {
                HStack(spacing: 5) {
                    Text(t.elapsed)
                    if showUsage {
                        Text("·")
                        Text("\(t.outputTokens) 输出 tokens")
                    }
                    Image(systemName: "info.circle").font(.system(size: 11))
                }.font(.system(size: 11.5)).foregroundStyle(Ink.hint).padding(3)
            }.buttonStyle(HoverStyle()).popover(isPresented: $showStats, arrowEdge: .bottom) {
                Stats(t: t).environmentObject(ws)
            }.help("查看任务详情")
            Spacer()
            Text(Date(timeIntervalSince1970: t.started), format: .dateTime.hour().minute())
                .font(.system(size: 11.5)).foregroundStyle(Ink.hint)
        }
    }
}

private struct UserMessage: View {
    let ws: Workspace
    let t: Turn
    let column: CGFloat
    var steering: Step?
    @State private var hover = false

    var body: some View {
        let prompt = steering?.body ?? t.prompt
        let files = steering.map { $0.attachments ?? [] } ?? t.attachments
        VStack(alignment: .trailing, spacing: 8) {
            if steering == nil { MemoryCitations(turn: t) }
            if steering == nil, let role = t.assignment, !role.isEmpty {
                Label(role, systemImage: "person.2").font(.callout).foregroundStyle(Ink.muted)
                    .frame(maxWidth: column * 0.79, alignment: .trailing).textSelection(.enabled)
            }
            if !files.isEmpty {
                AttachmentStrip(items: files).frame(maxWidth: column * 0.80, alignment: .trailing)
            }
            if !prompt.isEmpty {
                HStack(spacing: 4) {
                    if hover {
                        IconAction("doc.on.doc", "复制需求", size: 12, length: 24) { ws.copy(prompt) }
                        IconAction("square.and.pencil", "放回输入框", size: 12, length: 24) {
                            ws.reuse(t, steering: steering)
                        }
                    }
                    Text(prompt).font(.system(size: 14.5)).lineSpacing(4).textSelection(.enabled)
                        .padding(.vertical, 11).padding(.horizontal, 15)
                        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                        .frame(maxWidth: column * 0.79, alignment: .trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .contextMenu {
                            Button("复制") { ws.copy(prompt) }
                            Button("记入项目记忆") { ws.remember(t, text: prompt) }
                            Button("放回输入框") { ws.reuse(t, steering: steering) }
                            Button("以这条消息新建对话") { ws.reuse(t, newThread: true, steering: steering) }
                        }
                }.frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let steering {
                HStack(spacing: 6) {
                    switch steering.state {
                    case "sent":
                        Label("已引导", systemImage: "checkmark")
                    case "error":
                        Label(steering.detail.isEmpty ? "未能送达引导" : steering.detail,
                              systemImage: "exclamationmark.circle")
                            .foregroundStyle(Ink.amber).textSelection(.enabled)
                        Button("放回输入框") { ws.reuse(t, steering: steering) }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                    default:
                        Waiting(size: 10)
                        Text("正在引导")
                    }
                }.font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
        }.frame(maxWidth: .infinity, alignment: .trailing)
            .onHover { hover = $0 }
    }
}

private struct GuestReply: View {
    let ws: Workspace
    let turn: Turn
    let item: Step
    let stopRequest: [String: String]?
    @State private var expanded = false

    private var legacy: Bool { item.kind == "consult" }
    private var provider: String { legacy ? "codex" : item.provider ?? "" }
    private var guest: String {
        let name = provider.isEmpty ? "受邀智能体" : AgentInfo.short(provider)
        return legacy ? name : turn.memberTitle(item, name: name)
    }
    private var hasReply: Bool { item.referenceAnswer != nil || (item.state == "ok" && !item.detail.isEmpty) }
    private var status: String {
        if item.isWaitingForMember { return "\(guest) 等待前置任务" }
        if item.state == "error" && item.referenceAnswer != nil { return "\(guest) 已回复 · 合并有冲突" }
        return switch item.state {
        case "busy": legacy ? "正在询问 ChatGPT" : "\(guest) 正在处理"
        case "ok": "\(guest) 已回复"
        case "error": legacy ? "询问 ChatGPT 失败" : "\(guest) 执行失败"
        case "stopped": legacy ? "已停止询问 ChatGPT" : "\(guest) 已停止"
        default: guest
        }
    }
    private var action: String {
        if expanded { return "收起" }
        if hasReply { return "查看原回复" }
        if item.state == "busy" && item.updates?.isEmpty == false { return "查看进展" }
        if !legacy && !item.detail.isEmpty { return "查看详情" }
        if item.updates?.isEmpty == false { return "查看进展" }
        return legacy ? "查看提问" : "查看分工"
    }

    private var disclosure: some View {
        Button {
            // Let the accessibility press finish before inserting native text
            // views into the same row and rebuilding its accessibility tree.
            DispatchQueue.main.async { expanded.toggle() }
        } label: {
            HStack(spacing: 7) {
                AgentLogo(id: provider, size: 16)
                Text(status).fontWeight(.medium).foregroundStyle(item.state == "error" ? Ink.amber : Ink.text)
                    .layoutPriority(1)
                if item.state == "busy" { Waiting(size: 10) }
                if !item.name.isEmpty {
                    Text(item.name).font(.system(size: 11.5)).foregroundStyle(Ink.muted).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Text(action).foregroundStyle(Ink.muted).layoutPriority(1)
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10)).foregroundStyle(Ink.hint)
            }.lineLimit(1).padding(4)
        }.buttonStyle(HoverStyle()).accessibilityIdentifier(legacy ? "chatGPTConsultation" : "subagent-" + item.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                disclosure
                if let stopRequest {
                    let title = "停止 \(guest) 的子任务" + (item.name.isEmpty ? "" : " · " + item.name)
                    IconAction("stop.circle", title, size: 15, length: 24) {
                        guard ws.ready else {
                            ws.connect()
                            ws.tell("正在恢复本地服务，请稍后重试。")
                            return
                        }
                        ws.bridge.post(stopRequest)
                    }.foregroundStyle(Ink.muted).accessibilityIdentifier("stopMember-" + item.id)
                }
            }
            if !item.body.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(legacy ? "提问" : "分工").font(.system(size: 12, weight: .medium)).fixedSize()
                    Text(verbatim: item.body).lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }.foregroundStyle(Ink.muted).padding(.horizontal, 4)
            }
            if !legacy && !hasReply {
                MemberProgress(ws: ws, item: item, expanded: expanded)
            }
            if !legacy {
                CrewCardActions(ws: ws, turn: turn, step: item, expanded: expanded)
            }
            if expanded && hasReply {
                DividerLine()
                HStack {
                    Text("\(guest) 原回复").foregroundStyle(Ink.muted)
                    Spacer()
                    Button("复制原回复") { ws.copy(item.referenceAnswer ?? item.detail) }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                }.font(.system(size: 12))
                MessageMarkdown(text: item.referenceAnswer ?? item.detail).equatable().fixedSize(horizontal: false, vertical: true)
            } else if !hasReply && !item.detail.isEmpty {
                // A conflict can append its explanation to a long reply. Keep the reason visible.
                Text(verbatim: item.detail).lineLimit(expanded || legacy ? nil : 3).truncationMode(.head)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(item.state == "error" ? Ink.amber : Ink.muted).padding(.horizontal, 4)
            }
        }.font(.system(size: 13)).padding(10)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
    }
}

struct ToolRow: View, Equatable {
    let ws: Workspace
    let item: Step
    let jid: String
    let agent: String

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.jid == rhs.jid && lhs.agent == rhs.agent && lhs.item == rhs.item
    }

    @State private var expanded = false
    @State private var fullText: String?
    @State private var failed = false
    @State private var preview: URL?
    private var outputURL: URL? { item.fullOutputURL(job: jid) }
    private var hasDetail: Bool { !item.detail.isEmpty || !item.body.isEmpty || outputURL != nil }
    private var summary: String {
        let directory = item.commandDirectory.flatMap { $0 == "." || $0.isEmpty ? nil : $0 + "  ›  " } ?? ""
        if item.body.index(item.body.startIndex, offsetBy: 280, limitedBy: item.body.endIndex) == nil {
            return directory + item.body
        }
        return directory + String(item.body.prefix(178)) + "…" + String(item.body.suffix(68))
    }
    private var contents: String {
        [item.body, fullText ?? item.detail].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var body: some View {
        let caption = summary
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if hasDetail { expanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    if item.state == "busy" {
                        Waiting(size: 10).frame(width: 17)
                    } else {
                        Image(systemName: item.state == "error" ? "exclamationmark.circle" : item.icon)
                            .frame(width: 17).foregroundStyle(item.state == "error" ? Ink.red : Ink.hint)
                    }
                    Text(item.label(for: agent)).lineLimit(1).layoutPriority(1).foregroundStyle(Ink.muted)
                    if !item.body.isEmpty {
                        Text(caption).lineLimit(1).truncationMode(.middle)
                            .font(.system(size: 12.5, design: .monospaced)).foregroundStyle(Ink.muted)
                    }
                    if hasDetail {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9))
                            .foregroundStyle(Ink.hint)
                    }
                    Spacer(minLength: 2)
                }.font(.system(size: 12.5)).padding(.horizontal, 4).frame(height: 22)
            }.buttonStyle(HoverStyle()).help(item.body.isEmpty ? item.label(for: agent) : caption)
            if expanded && hasDetail {
                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        if let url = outputURL {
                            if failed {
                                Text("未找到完整输出，已显示预览").foregroundStyle(Ink.amber)
                            } else if fullText == nil {
                                Waiting(size: 10)
                                Text("读取完整输出")
                            } else {
                                Button("快速查看") { preview = url }.buttonStyle(.plain)
                            }
                        }
                        Spacer(minLength: 0)
                        if item.isCommand && !item.body.isEmpty {
                            Button("复制命令") { ws.copy(item.body) }.buttonStyle(.plain)
                        }
                        if let output = fullText ?? (item.detail.isEmpty ? nil : item.detail) {
                            Button(outputURL != nil && fullText == nil ? "复制预览" : "复制输出") { ws.copy(output) }
                                .buttonStyle(.plain)
                        }
                    }.font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                        .padding(.horizontal, 12).padding(.top, 9)
                    ScrollView {
                        Text(verbatim: contents).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                            .lineSpacing(3)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }.frame(maxHeight: 237).fixedSize(horizontal: false, vertical: true)
                }.background(Ink.flat, in: RoundedRectangle(cornerRadius: 10))
                    .quickLookPreview($preview)
                    .task(id: outputURL) {
                        fullText = nil
                        failed = false
                        guard let url = outputURL else { return }
                        let loaded = await Task.detached(priority: .userInitiated) {
                            try? String(contentsOf: url, encoding: .utf8)
                        }.value
                        if !Task.isCancelled {
                            fullText = loaded
                            failed = loaded == nil
                        }
                    }
                    .onDisappear { fullText = nil }
            }
        }
    }
}

private struct Stats: View {
    @EnvironmentObject var ws: Workspace
    var t: Turn
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("任务详情").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("复制编号") { ws.copy(t.id) }.buttonStyle(.plain).foregroundStyle(Ink.accent)
            }
            Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 8) {
                row("智能体", AgentInfo.name(t.agent) + " · " + t.location)
                row("模型", t.liveModel.isEmpty ? t.shortModel : t.liveModel)
                row("模式", t.mode.title + " · " + Options.strength(t.effort))
                row("开始于", Date(timeIntervalSince1970: t.started).formatted(date: .abbreviated, time: .standard))
                row("用时", t.elapsed)
                if !t.branch.isEmpty { row("分支", t.branch) }
                row(
                    "项目快照",
                    "\(t.fileCount) 个文件 · "
                        + ByteCountFormatter.string(fromByteCount: Int64(t.byteCount), countStyle: .file))
                row("模型调用", "\(t.steps) 轮")
                row("输入 / 输出", "\(t.inputTokens) / \(t.outputTokens) tokens")
                row("缓存读 / 写", "\(t.cachedTokens) / \(t.writeTokens) tokens")
                if !t.native.isEmpty { row("原生会话", t.native) }
                row("任务编号", t.jid)
            }.font(.system(size: 12)).textSelection(.enabled)
        }.padding(18).frame(width: 338)
    }
    func row(_ name: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(Ink.muted).fixedSize()
            Text(value).lineLimit(3)
        }
    }
}

struct ChangeSummary: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                ws.inspect(turn)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.doc")
                        .foregroundStyle(Ink.muted)
                    Text("\(turn.files.count) 个文件").fontWeight(.medium)
                    ChangeCount(plus: turn.totalPlus, minus: turn.totalMinus)
                    Spacer(minLength: 3)
                    Text("查看差异").foregroundStyle(Ink.muted)
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Ink.muted)
                }.frame(height: 25).padding(.horizontal, 4)
            }.buttonStyle(HoverStyle())
            DividerLine()
            MergeActions(turn: turn)
        }
        .padding(11).overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
        .accessibilityIdentifier("changeSummary")
    }
}

struct MergeActions: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                let conflict = !turn.conflicts.isEmpty || !turn.mergeError.isEmpty
                let applied = turn.merge == "applied" || turn.merge == "unchanged"
                if ws.localOps[turn.id] != nil {
                    Waiting()
                } else {
                    Image(
                        systemName: conflict
                            ? "exclamationmark.triangle" : applied ? "checkmark.circle" : "arrow.triangle.merge"
                    )
                    .foregroundStyle(conflict ? Ink.amber : applied ? Ink.green : Ink.muted)
                }
                Text(ws.localOps[turn.id].map { $0 == "undo" ? "正在撤回" : "正在合并" } ?? turn.mergeTitle)
                    .foregroundStyle(conflict ? Ink.amber : Ink.muted).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if turn.canUndo {
                    Button {
                        ws.command("undo", turn)
                    } label: {
                        Label("撤回", systemImage: "arrow.uturn.backward").fixedSize()
                    }.buttonStyle(SoftStyle()).accessibilityIdentifier("undoMerge")
                }
                if turn.canApply {
                    Button {
                        ws.command("apply", turn)
                    } label: {
                        Text(turn.merge == "preview" ? "合并" : "重新合并").fixedSize()
                    }.buttonStyle(SolidStyle()).accessibilityIdentifier("applyMerge")
                }
            }.disabled(ws.localOps[turn.id] != nil)
            if !turn.mergeError.isEmpty {
                Text(turn.mergeError).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }.font(.system(size: 12))
    }
}

private struct ImportedBubble: View {
    let message: ImportedMessage
    let origin: HistoryOrigin
    let column: CGFloat

    var body: some View {
        Group {
            switch message.role {
            case .user:
                Text(verbatim: message.text).font(.system(size: 14.5)).lineSpacing(4).textSelection(.enabled)
                    .padding(.vertical, 11).padding(.horizontal, 15)
                    .background(Ink.flat, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                    .frame(maxWidth: column * 0.79, alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .fixedSize(horizontal: false, vertical: true)
            case .assistant:
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 7) {
                        AgentGlyph(id: origin.source, size: 18)
                        Text(origin.label).font(.system(size: 14, weight: .semibold))
                        Text("历史回复").font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    }
                    MessageMarkdown(text: message.text).equatable().fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct HistoryBoundary: View {
    let origin: HistoryOrigin
    let sameAgent: Bool

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 12) {
                DividerLine()
                Label("从 \(origin.label) 导入 \(origin.count) 条消息", systemImage: "square.and.arrow.down")
                    .fixedSize()
                DividerLine()
            }
            Text("从这里开始在 Liny 独立续聊，原会话不变。")
            if !origin.hasAssistant {
                Text("原记录只读到了用户消息，没有可显示的回复。").foregroundStyle(Ink.amber)
            } else if origin.source == "agy" {
                Text("反重力仅提供搜索索引已收录的文字。")
            }
            if !sameAgent {
                Text("上方导入的原文只发给 \(origin.label)。其他智能体可以接着下方的对话聊。")
            } else if origin.partial {
                Text("这段记录较长。首轮会带上开头的问题和最近的消息，上方仍可翻阅全部已导入文字。")
            }
        }.multilineTextAlignment(.center).font(.system(size: 12)).foregroundStyle(Ink.muted)
            .frame(maxWidth: .infinity)
    }
}

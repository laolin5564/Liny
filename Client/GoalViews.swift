import SwiftUI

/// A regular draft stays a regular draft until the user turns on the goal.
struct GoalDraft: View {
    @EnvironmentObject private var ws: Workspace
    @FocusState private var editing: Bool

    static func preferredWritableMode(for agent: String) -> Mode? {
        let modes = AgentInfo.modes(agent)
        if modes.contains(.agent) { return .agent }
        return modes.contains(.edit) ? .edit : nil
    }

    private func returnToMessage(_ sid: String?) {
        guard ws.library.selected == sid else { return }
        editing = false
        ws.focusID += 1
    }

    var body: some View {
        let sid = ws.library.selected
        let agent = ws.options.agent
        let preferred = Self.preferredWritableMode(for: agent)
        let needsWritableMode = ws.options.mode == .ask || !AgentInfo.modes(agent).contains(ws.options.mode)
        let tint = needsWritableMode ? Ink.amber : Ink.accent
        let command = Binding<String>(
            get: { ws.library.selected == sid ? ws.draft.goalCommand ?? "" : "" },
            set: { value in
                // The field editor may commit after switching chats or cancelling the goal.
                guard ws.library.selected == sid, let old = ws.draft.goalCommand, old != value else { return }
                ws.draft.goalCommand = value
            })
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Label("持续目标", systemImage: "target")
                    .fontWeight(.medium).foregroundStyle(tint).fixedSize()
                if needsWritableMode, let preferred {
                    Text(ws.options.mode == .ask ? "问答模式无法验收" : "当前模式不可用")
                        .foregroundStyle(Ink.amber).lineLimit(1)
                    Spacer(minLength: 4)
                    Button("切换到\(preferred.title)") {
                        guard ws.library.selected == sid, ws.draft.goalCommand != nil, ws.options.agent == agent,
                            AgentInfo.modes(agent).contains(preferred)
                        else { return }
                        ws.options.mode = preferred
                        if TeamFlow.validCheckCommand(command.wrappedValue) {
                            returnToMessage(sid)
                        } else {
                            editing = true
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                    .accessibilityIdentifier("goalSwitchMode")
                } else if needsWritableMode {
                    Text("请切换到支持编辑或开发的智能体")
                        .foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                } else {
                    Text(ws.options.auto ? "验收通过后自动合并" : "验收通过后手动合并")
                        .foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                }
                IconAction("xmark", "取消持续目标，保留消息", size: 11, length: 22) {
                    guard ws.library.selected == sid else { return }
                    ws.draft.goalCommand = nil
                    returnToMessage(sid)
                }
            }
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "terminal").foregroundStyle(Ink.muted).padding(.top, 2)
                TextField("Mac 验收命令，例如 npm test", text: command, axis: .vertical)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1...5)
                    .focused($editing)
                    .onExitCommand { returnToMessage(sid) }
                    .onAppear { if !TeamFlow.validCheckCommand(command.wrappedValue) { editing = true } }
                    .accessibilityLabel("Mac 验收命令")
                    .accessibilityIdentifier("goalCommand")
                    .id(sid)
                if let history = ws.history.last(where: { $0.goal != nil })?.goal,
                    TeamFlow.validCheckCommand(history.command), history.command != command.wrappedValue
                {
                    Button("上次命令") {
                        command.wrappedValue = history.command
                        returnToMessage(sid)
                    }
                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                    .help(history.command)
                }
                if editing {
                    IconAction("arrow.turn.down.left", "返回消息输入框  Esc", size: 11, length: 18) {
                        returnToMessage(sid)
                    }
                }
            }
            .padding(8)
            .background(Ink.canvas, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(editing ? Ink.accent.opacity(0.6) : Ink.rim)
            )
            if command.wrappedValue.utf8.contains(0) {
                Label("命令中有空字符，请删除后再发送。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(
                    command.wrappedValue.trimmed.isEmpty
                        ? "填入验收命令，再在下方写下要达成的目标。"
                        : "在项目副本里反复修复并验收，可暂停或停止。"
                )
                .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 12)).padding(10)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(tint.opacity(0.28)))
        .padding(.horizontal, 10)
        .accessibilityElement(children: .contain).accessibilityIdentifier("goalDraft")
    }
}

struct GoalBanner: View {
    @ObservedObject var ws: Workspace
    let turn: Turn
    let goal: GoalRound
    @State private var expanded = false
    @State private var note = ""
    @State private var submitting = false
    @State private var failure: String?
    private var color: Color {
        if goal.state == "passed" { return Ink.green }
        if goal.state == "blocked" || goal.state == "waiting" { return Ink.amber }
        if ["retrying", "cancelled", "paused"].contains(goal.state) { return Ink.muted }
        return Ink.accent
    }

    private var symbol: String {
        switch goal.state {
        case "passed": return "checkmark.seal.fill"
        case "blocked": return "exclamationmark.triangle"
        case "paused", "pausing": return "pause.circle"
        case "waiting": return "questionmark.bubble"
        case "cancelled": return "stop.circle"
        case "retrying": return "arrow.turn.down.right"
        default: return "target"
        }
    }

    private func run(_ action: String) {
        guard !submitting, ws.library.selected == turn.sid else { return }
        let request = WorkControl(op: "goalControl", jid: turn.id, action: action,
                                  text: action == "resume" ? note.trimmed : nil)
        failure = nil
        submitting = true
        Task { @MainActor in
            defer { submitting = false }
            do {
                try await ws.control(request)
                // A receipt can still mean the next round could not start.
                // Keep the note for retry until the engine links the next turn.
            } catch {
                guard ws.turns[turn.sid]?.first(where: { $0.id == turn.id })?.goal == goal else { return }
                failure = error.localizedDescription
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: symbol)
                        Text("第 \(goal.round) 轮 · " + goal.title).fontWeight(.medium).monospacedDigit()
                            .lineLimit(2).multilineTextAlignment(.leading)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 10))
                    }
                }.buttonStyle(.plain).foregroundStyle(color)
                    .help(expanded ? "收起目标和验收命令" : "展开目标和验收命令")
                    .accessibilityValue(expanded ? "已展开" : "已收起")
                Spacer(minLength: 4)
                if let next = goal.nextJID {
                    Button("下一轮") { ws.revealTurnID = next }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                } else if submitting {
                    HStack(spacing: 5) {
                        Waiting().accessibilityHidden(true)
                        Text("正在提交…").foregroundStyle(Ink.muted)
                    }.fixedSize()
                } else if ["active", "checking"].contains(goal.state) {
                    Button("本轮后暂停") { run("pause") }.buttonStyle(SoftStyle()).fixedSize()
                        .accessibilityIdentifier("goalPause")
                } else if goal.canResume == true {
                    Button("继续目标") { run("resume") }.buttonStyle(SoftStyle()).fixedSize()
                        .accessibilityIdentifier("goalResume")
                }
            }
            if !goal.detail.isEmpty && (goal.state != "retrying" || expanded) {
                Text(verbatim: goal.detail).lineLimit(expanded ? nil : 3).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if expanded {
                Text(verbatim: goal.objective).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "terminal").foregroundStyle(Ink.muted)
                    Text(verbatim: goal.command).font(.system(size: 12, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    IconAction("doc.on.doc", "复制验收命令", size: 12, length: 22) { ws.copy(goal.command) }
                }
                if let previous = goal.previousJID {
                    Button("查看上一轮") { ws.revealTurnID = previous }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                }
            }
            if goal.canResume == true && goal.nextJID == nil {
                TextField("继续前补充要求（可选）", text: $note, axis: .vertical).lineLimit(1...5)
                    .textFieldStyle(.roundedBorder).disabled(submitting)
                    .accessibilityLabel("继续前补充要求（可选）")
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Ink.red).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .font(.system(size: 12.5)).padding(11)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(color.opacity(0.24)))
        .onChange(of: goal) { _, current in
            failure = nil
            if current.nextJID != nil { note = "" }
        }
    }
}

struct JournalButton: View {
    @EnvironmentObject private var ws: Workspace
    @State private var showing = false
    let journal: SessionJournal

    var body: some View {
        Button { showing = true } label: {
            Label("进展", systemImage: "list.bullet.clipboard").fixedSize()
                .padding(.horizontal, 5).frame(height: 22)
        }
        .buttonStyle(HoverStyle())
        .help("查看当前对话的进展、更正和验收记录")
        .accessibilityLabel("查看对话进展")
        .accessibilityIdentifier("conversationProgress")
        .sheet(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Text("对话进展").font(.system(size: 17, weight: .semibold))
                    Spacer()
                    Button("复制") { ws.copy(journal.summary) }.buttonStyle(SoftStyle())
                    Button("完成") { showing = false }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                }
                Text("由当前对话的可见消息和执行记录整理，不会自动写入项目记忆。")
                    .font(.callout).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                DividerLine()
                ScrollView {
                    Text(verbatim: journal.summary).font(.system(size: 13.5)).lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                if !journal.sources.isEmpty {
                    // The summary numbers only its sources, which can skip turns.
                    let prompts = Dictionary(ws.history.map { ($0.id, $0.prompt) }, uniquingKeysWith: { a, _ in a })
                    DividerLine()
                    HStack(spacing: 8) {
                        Text("查看来源").foregroundStyle(Ink.muted).fixedSize()
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 6) {
                                ForEach(Array(journal.sources.enumerated()), id: \.offset) { index, id in
                                    Button("第 \(index + 1) 轮") {
                                        showing = false
                                        ws.revealTurnID = id
                                    }
                                    .buttonStyle(SoftStyle()).fixedSize()
                                    .disabled(prompts[id] == nil)
                                    .help(prompts[id] ?? "此轮记录已不可用")
                                }
                            }
                        }.frame(height: 32).scrollBounceBehavior(.basedOnSize)
                    }
                }
            }
            .padding(22)
            .frame(width: 620, height: 500)
            .background(Ink.canvas)
            .foregroundStyle(Ink.text)
            .tint(Ink.accent)
        }
        .onChange(of: ws.library.selected) { _, _ in showing = false }
    }
}

struct DraftReferenceStrip: View {
    @EnvironmentObject private var ws: Workspace
    let references: [SessionReference]
    let open: () -> Void

    var body: some View {
        let sid = ws.library.selected
        HStack(spacing: 8) {
            Button(action: open) {
                HStack(spacing: 4) {
                    Image(systemName: "at").font(.system(size: 11, weight: .medium))
                    Text(references.count > 1 ? "引用 \(references.count)" : "引用")
                        .fontWeight(.medium).monospacedDigit()
                }
                .foregroundStyle(Ink.muted)
                .padding(.horizontal, 5).frame(height: 22)
            }
            .buttonStyle(HoverStyle())
            .fixedSize()
            .help("管理本轮引用的来源")
            .accessibilityLabel("管理引用，已选 \(references.count) 项")
            ScrollViewReader { scroll in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 6) {
                        ForEach(references) { ref in
                            DraftReferenceChip(sid: sid, reference: ref, manage: open)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: references.count) { before, after in
                    if after > before, let last = references.last { scroll.scrollTo(last.id, anchor: .trailing) }
                }
            }
            .frame(height: 26).id(sid)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .accessibilityElement(children: .contain).accessibilityIdentifier("draftReferenceStrip")
    }
}

/// Refresh only for this source. Global search revisions also change on draft keystrokes.
private enum DraftReferenceSource: Equatable {
    case missing
    case imported(HistoryOrigin)
    case session(count: Int, latest: String?, ended: Double?, running: [String])
    case item(Turn)

    @MainActor static func read(_ reference: SessionReference, in ws: Workspace) -> Self {
        guard let conversation = ws.conversation(reference.sid) else { return .missing }
        if reference.source == .imported {
            guard let origin = conversation.imported else { return .missing }
            return .imported(origin)
        }
        guard let turns = ws.turns[reference.sid] else { return .missing }
        if reference.source == .session, reference.jid == nil {
            let last = turns.last(where: \.done)
            // Earlier parallel rounds can finish after the newest one. Ignore their live tokens.
            let running =
                ws.hasRunningTurn(in: reference.sid) ? ws.active.filter { $0.sid == reference.sid }.map(\.jid) : []
            return .session(count: turns.count, latest: last?.jid, ended: last?.ended, running: running)
        }
        guard let jid = reference.jid, let turn = turns.last(where: { $0.jid == jid }) else { return .missing }
        return .item(turn)
    }
}

private struct DraftReferenceChip: View {
    @EnvironmentObject private var ws: Workspace
    let sid: String?
    let reference: SessionReference
    let manage: () -> Void
    @State private var previewing = false
    @State private var available = true

    private func remove() {
        guard ws.library.selected == sid, var selection = ws.draft.sessionRefs else { return }
        previewing = false
        selection.removeAll { $0.id == reference.id }
        ws.draft.sessionRefs = selection.isEmpty ? nil : selection
        ws.focusID += 1
    }

    private func reveal() {
        guard ws.library.selected == sid else { return }
        previewing = false
        ws.showSessionReference(reference)
    }

    var body: some View {
        // Checking a whole session can assemble six excerpts. Skip that work on unrelated draft edits.
        let source = DraftReferenceSource.read(reference, in: ws)
        let tint = available ? Ink.accent : Ink.amber
        HStack(spacing: 3) {
            Button {
                previewing = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: available ? (reference.source?.icon ?? "at") : "exclamationmark.triangle")
                        .font(.system(size: 11))
                    Text(verbatim: reference.title).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 180, alignment: .leading)
                }
                .frame(height: 25).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help((available ? "预览引用 · " : "来源已不可用 · ") + reference.title)
            .accessibilityLabel((available ? "预览引用，" : "来源已不可用，") + reference.title)
            .accessibilityIdentifier("draftReference.preview")
            .popover(isPresented: $previewing, arrowEdge: .bottom) {
                DraftReferencePreview(reference: reference, available: available, reveal: reveal, remove: remove) {
                    previewing = false
                    if ws.library.selected == sid { ws.focusID += 1 }
                }
            }
            IconAction("xmark", "移除引用 " + reference.title, size: 10, length: 21, action: remove)
        }
        .foregroundStyle(tint)
        .padding(.leading, 8).padding(.trailing, 2).frame(height: 25)
        .background(tint.opacity(0.10), in: Capsule())
        .overlay(Capsule().strokeBorder(tint.opacity(available ? 0.30 : 0.45)))
        .onChange(of: source, initial: true) { _, _ in
            available = ws.hasReferenceSource(reference)
        }
        .contextMenu {
            Button("预览引用") { previewing = true }
            if available { Button("打开原对话", action: reveal) }
            Button("管理引用…", action: manage)
            Divider()
            Button("移除这条引用", action: remove)
        }
    }
}

private struct DraftReferencePreview: View {
    @EnvironmentObject private var ws: Workspace
    let reference: SessionReference
    let available: Bool
    let reveal: () -> Void
    let remove: () -> Void
    let finish: () -> Void
    @State private var attempt = 0
    private struct Request: Equatable {
        let source: DraftReferenceSource
        let attempt: Int
    }
    @State private var loaded: Request?
    @State private var text: String?

    private var request: Request? {
        guard available else { return nil }
        return Request(source: DraftReferenceSource.read(reference, in: ws), attempt: attempt)
    }

    var body: some View {
        let target = request
        let code = reference.source == .change || reference.source == .check
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(verbatim: reference.title).font(.system(size: 13, weight: .semibold))
                    .lineLimit(2).truncationMode(.middle).help(reference.title)
                Spacer(minLength: 0)
                Button("完成", action: finish).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }
            DividerLine()
            Group {
                if !available {
                    Label("找不到引用来源，可以移除这条引用。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Ink.amber)
                } else if loaded != target {
                    Waiting().accessibilityLabel("正在读取引用")
                } else if let text, !text.isEmpty {
                    ScrollView {
                        Text(verbatim: text)
                            .font(code ? .system(size: 12, design: .monospaced) : .system(size: 13))
                            .lineSpacing(code ? 1 : 3).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                } else {
                    VStack(spacing: 10) {
                        Text("暂时无法预览这条引用").foregroundStyle(Ink.muted)
                        Button("重新读取") { attempt += 1 }.buttonStyle(SoftStyle())
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            DividerLine()
            HStack(spacing: 10) {
                Button("移除引用", action: remove).buttonStyle(.plain).foregroundStyle(Ink.muted)
                Spacer()
                if available, loaded == target, let text, !text.isEmpty {
                    Button("复制预览") {
                        guard target == request else { return }
                        ws.copy(text)
                    }.buttonStyle(SoftStyle())
                }
                if available { Button("打开原对话", action: reveal).buttonStyle(SoftStyle()) }
            }
        }
        .font(.system(size: 12)).foregroundStyle(Ink.text).tint(Ink.accent)
        .padding(14).frame(width: 424, height: available ? 294 : 156).background(Ink.canvas)
        .task(id: target) {
            guard !Task.isCancelled else { return }
            loaded = nil
            text = nil
            guard let target, target == request else { return }
            let result = await ws.referencePreview(reference)
            guard !Task.isCancelled, target == request else { return }
            text = result
            loaded = target
        }
    }
}

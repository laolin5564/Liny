import SwiftUI

/// A regular draft stays a regular draft until the user turns on the goal.
struct GoalDraft: View {
    @EnvironmentObject private var ws: Workspace
    @FocusState private var editing: Bool

    private var needsWritableMode: Bool { ws.options.mode == .ask }
    private var preferredWritableMode: Mode {
        AgentInfo.modes(ws.options.agent).contains(.agent) ? .agent : .edit
    }
    private var tint: Color { needsWritableMode ? Ink.amber : Ink.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Label("持续目标", systemImage: "target")
                    .fontWeight(.medium).foregroundStyle(tint).fixedSize()
                if needsWritableMode {
                    Text("问答模式不可用，需切回\(preferredWritableMode.title)模式")
                        .foregroundStyle(Ink.amber).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button("切换模式") { ws.options.mode = preferredWritableMode }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                        .accessibilityIdentifier("goalSwitchMode")
                } else {
                    Text(ws.options.auto ? "验收通过后自动合并" : "验收通过后手动合并")
                        .foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 4)
                }
                IconAction("xmark", "取消持续目标，保留消息", size: 11, length: 20) { ws.draft.goalCommand = nil }
            }
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "terminal").foregroundStyle(Ink.muted).padding(.top, 2)
                TextField("在 Mac 上运行的验收命令，例如 npm test", text: Binding(
                    get: { ws.draft.goalCommand ?? "" }, set: { ws.draft.goalCommand = $0 }
                ), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1...5)
                    .focused($editing)
                    .accessibilityIdentifier("goalCommand")
                if let history = ws.history.last(where: { $0.goal != nil })?.goal {
                    Button("上次命令") { ws.draft.goalCommand = history.command }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                        .help(history.command)
                }
            }
            .padding(8)
            .background(Ink.canvas, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(editing ? Ink.accent.opacity(0.6) : Ink.rim)
            )
            Text("在项目副本里反复修复并验收。你可以随时停止，或让它在本轮结束后暂停。")
                .foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12)).padding(10)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(tint.opacity(0.28)))
        .padding(.horizontal, 10)
        .onAppear { if ws.draft.goalCommand?.isEmpty == true { editing = true } }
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
    private var color: Color {
        if goal.state == "blocked" || goal.state == "waiting" { return Ink.amber }
        if goal.state == "retrying" || goal.state == "cancelled" { return Ink.muted }
        return Ink.accent
    }

    private func run(_ action: String) {
        let request = WorkControl(op: "goalControl", jid: turn.id, action: action,
                                  text: action == "resume" ? note.trimmed : nil)
        submitting = true
        Task { @MainActor in
            defer { submitting = false }
            do {
                try await ws.control(request)
                note = ""
            } catch { ws.tell(error.localizedDescription) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: goal.state == "passed" ? "checkmark.seal.fill" : "target")
                        Text("第 \(goal.round) 轮 · " + goal.title).fontWeight(.medium).monospacedDigit()
                            .lineLimit(2).multilineTextAlignment(.leading)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 10))
                    }
                }.buttonStyle(.plain).foregroundStyle(color)
                Spacer(minLength: 4)
                if let next = goal.nextJID {
                    Button("下一轮") { ws.revealTurnID = next }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                } else if ["active", "checking"].contains(goal.state) {
                    Button("本轮后暂停") { run("pause") }.buttonStyle(SoftStyle()).disabled(submitting).fixedSize()
                        .accessibilityIdentifier("goalPause")
                } else if goal.canResume == true {
                    Button("继续目标") { run("resume") }.buttonStyle(SoftStyle()).disabled(submitting).fixedSize()
                        .accessibilityIdentifier("goalResume")
                }
            }
            if goal.state != "retrying" || expanded {
                Text(verbatim: goal.detail).lineLimit(expanded ? nil : 3).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if expanded {
                Text(verbatim: goal.objective).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: goal.command).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                if let previous = goal.previousJID {
                    Button("查看上一轮") { ws.revealTurnID = previous }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                }
            }
            if goal.canResume == true {
                TextField("继续前补充要求（可选）", text: $note, axis: .vertical).lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
            }
        }
        .font(.system(size: 12.5)).padding(11)
        .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(color.opacity(0.24)))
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
                    DividerLine()
                    HStack(spacing: 8) {
                        Text("查看来源").foregroundStyle(Ink.muted).fixedSize()
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(journal.sources.enumerated()), id: \.element) { index, id in
                                    let round = (ws.history.firstIndex { $0.id == id } ?? index) + 1
                                    Button("第 \(round) 轮") {
                                        showing = false
                                        ws.revealTurnID = id
                                    }.buttonStyle(SoftStyle()).help(ws.history.first { $0.id == id }?.prompt ?? "")
                                }
                            }
                        }.scrollBounceBehavior(.basedOnSize)
                    }
                }
            }
            .padding(22)
            .frame(width: 620, height: 500)
            .background(Ink.canvas)
            .foregroundStyle(Ink.text)
            .tint(Ink.accent)
        }
    }
}

struct DraftReferenceStrip: View {
    @EnvironmentObject private var ws: Workspace
    let references: [SessionReference]
    let open: () -> Void

    var body: some View {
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
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(references) { ref in
                        let available = ws.hasReferenceSource(ref)
                        let tint = available ? Ink.accent : Ink.amber
                        HStack(spacing: 5) {
                            Button(action: open) {
                                HStack(spacing: 5) {
                                    Image(systemName: available ? (ref.source?.icon ?? "at") : "exclamationmark.triangle")
                                        .font(.system(size: 11))
                                    Text(verbatim: ref.title).lineLimit(1).truncationMode(.middle)
                                        .frame(maxWidth: 180, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)
                            .help(available ? ref.title : "来源已不可用，请移除：" + ref.title)
                            IconAction("xmark", "移除这条引用", size: 10, length: 18) {
                                ws.draft.sessionRefs?.removeAll { $0.id == ref.id }
                                if ws.draft.sessionRefs?.isEmpty == true { ws.draft.sessionRefs = nil }
                            }
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(tint)
                        .padding(.leading, 8).padding(.trailing, 3).frame(height: 25)
                        .background(tint.opacity(0.10), in: Capsule())
                        .overlay(Capsule().strokeBorder(tint.opacity(available ? 0.30 : 0.45)))
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .accessibilityElement(children: .contain).accessibilityIdentifier("draftReferenceStrip")
    }
}

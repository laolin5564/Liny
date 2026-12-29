import QuickLook
import SwiftUI

extension CandidateCheck {
    var checkColor: Color {
        switch state {
        case "passed" where passedCheck: return Ink.green
        case "running": return Ink.accent
        case "failed", "error": return Ink.red
        default: return Ink.amber
        }
    }
}

/// Use the same plain-text editor as Quick Actions so macOS never substitutes
/// curly quotes, hyphens or spell corrections into shell commands.
struct CheckCommandField: View {
    @Binding var command: String
    let project: String?
    @State private var saved: [QuickAction] = []

    var body: some View {
        HStack(spacing: 9) {
            Label("验收命令", systemImage: "terminal")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted).fixedSize()
            ZStack(alignment: .topLeading) {
                if command.isEmpty {
                    Text("例如 npm test 或 bash tools/check.sh")
                        .font(.system(size: 13)).foregroundStyle(Ink.hint).padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                ActionEditor(text: $command, kind: .command)
                    .accessibilityLabel("验收命令").accessibilityIdentifier("competition.command")
            }.frame(height: 35).padding(.vertical, 6).padding(.horizontal, 5)
                .background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.rim))
            if !saved.isEmpty {
                Menu {
                    ForEach(saved) { item in
                        Button(item.title) { command = item.content }.help(item.content)
                    }
                } label: {
                    Label("快捷操作", systemImage: "bolt")
                }.fixedSize().controlSize(.small).help("填入当前项目或全局保存的命令")
            }
        }.onChange(of: project, initial: true) { _, path in
            var actions = QuickActions(file: Identity.root.appendingPathComponent("QuickActions.json"))
            try? actions.load()
            saved = actions.matching(project: path, kind: .command, query: "").filter(\.isValid)
        }
    }
}

struct CompetitionView: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    let group: GroupSelection
    let members: [GroupMember]
    @State private var selected: String?
    @State private var command: String
    @State private var showingUsage = false
    @State private var showAnswer = false
    @State private var revealSuggestion = false

    init(group: GroupSelection, members: [GroupMember]) {
        self.group = group
        self.members = members
        let saved = UserDefaults.standard.string(forKey: "Liny.Candidate." + group.groupID)
        _selected = State(initialValue: members.first { $0.sid == saved }?.sid)
        let latest = Set(members.compactMap { $0.turn?.verifications?.last?.command })
        let initial = members.compactMap(\.verificationCommand).first ?? ""
        _command = State(initialValue: latest.count == 1 ? latest.first ?? initial : initial)
    }

    var body: some View {
        let turns = members.compactMap(\.turn)
        let comparison = CompetitionComparison(members)
        let suggested = members.first { $0.id == comparison.recommendedID }
        let focus = members.first { $0.sid == selected } ?? suggested ?? members.first
        let size = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1180, height: 800)
        let width = min(size.width - 64, 930)
        let height = min(size.height - 70, 662)
        let listHeight = min(CGFloat(members.count) * 66, max(62, height - 464))
        VStack(alignment: .leading, spacing: height < 620 ? 7 : 10) {
            header(turns, comparison: comparison)
            if let prompt = turns.first?.prompt, !prompt.isEmpty {
                Text(verbatim: prompt).font(.system(size: 13)).lineLimit(1)
                    .foregroundStyle(Ink.muted).textSelection(.enabled).help(prompt)
            }
            HStack(spacing: 7) {
                if let suggested {
                    Button {
                        if selected == suggested.sid { revealSuggestion.toggle() } else { selected = suggested.sid }
                    } label: {
                        Label("建议先看 " + (suggested.stage ?? suggested.name), systemImage: "checkmark.seal")
                            .fontWeight(.semibold).foregroundStyle(Ink.green)
                    }.buttonStyle(.plain).fixedSize().help("定位到" + suggested.label)
                }
                Text(comparison.explanation).foregroundStyle(Ink.muted)
            }.font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                CheckCommandField(command: $command, project: ws.project(group.pid)?.path)
                let requests = turns.compactMap { $0.verifyRequest(command: command) }
                Button("统一验收（\(requests.count)）") { ws.sendCheckRequests(requests) }
                    .buttonStyle(SoftStyle()).disabled(requests.isEmpty).opacity(requests.isEmpty ? 0.5 : 1)
                    .help("用上方命令验收所有已交付且当前未在验收的候选。不会重新调用模型。")
                    .accessibilityIdentifier("competition.verifyAll")
            }
            DividerLine()
            ScrollViewReader { reader in
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(members, id: \.sid) { member in
                            CompetitionRow(member: member, chosen: member.sid == focus?.sid, compact: width < 800) {
                                selected = member.sid
                            }
                        }
                    }
                }
                .onChange(of: focus?.sid, initial: true) { _, sid in
                    guard let sid else { return }
                    // A new verification can change the recommendation while someone reads a result.
                    selected = sid
                    reader.scrollTo(sid)
                }
                .onChange(of: revealSuggestion) { _, _ in
                    if let suggested { reader.scrollTo(suggested.sid) }
                }
            }.frame(height: listHeight)
            DividerLine()
            if let focus {
                candidateDetails(focus).id(focus.id)
            }
            Spacer(minLength: 0)
        }.padding(20)
            .onChange(of: selected) { _, sid in
                UserDefaults.standard.set(sid, forKey: "Liny.Candidate." + group.groupID)
            }
            .frame(width: width, height: height)
            .background(Ink.canvas).tint(Ink.accent)
    }

    private func header(_ turns: [Turn], comparison: CompetitionComparison) -> some View {
        let finished = turns.filter(\.done)
        return HStack(spacing: 10) {
            Text("竞赛结果").font(.system(size: 19, weight: .semibold))
            Text("\(members.count) 个候选 · \(comparison.passed) 份改动通过验收")
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
            Spacer()
            Button("用量与耗时") { showingUsage.toggle() }
                .buttonStyle(SoftStyle()).disabled(turns.isEmpty)
                .popover(isPresented: $showingUsage) { TeamUsageDetails(attempts: ws.teamAttempts(group)) }
            Menu("手动交接…") { TransferTargets(turns: finished, group: group) }
                .disabled(finished.isEmpty || ws.enabledIDs.isEmpty).fixedSize()
            Button("完成") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder private func candidateDetails(_ member: GroupMember) -> some View {
        let hasChecks = member.turn?.verifications?.isEmpty == false
        HStack(spacing: 9) {
            Text(member.label).font(.system(size: 14, weight: .semibold)).lineLimit(1).help(member.label)
            if let assignment = member.assignment, !assignment.isEmpty {
                Text(assignment).lineLimit(1).foregroundStyle(Ink.muted).help(assignment).layoutPriority(-1)
            }
            Spacer()
            if hasChecks {
                Picker("查看内容", selection: $showAnswer) {
                    Text("验收").tag(false)
                    Text("答复").tag(true)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            if let turn = member.turn {
                if ws.teamRetryLabel(turn) != nil {
                    Button("从头重做") { ws.retryTeam(turn, in: group) }.buttonStyle(SoftStyle())
                        .help("用最初的项目版本和验收命令重新调用该模型")
                }
                RevisionButton(turn: turn)
                CheckAction(turn: turn, command: command)
            } else if let pending = member.pending, pending.rejection != nil {
                Button("重试发送") { ws.retryTeamSubmission(pending, in: group) }.buttonStyle(SoftStyle())
            }
            Button(member.turn?.needsReply == true ? "回答问题" : "打开会话") {
                ws.focusedGroupSheet = nil
                ws.select(member.sid)
                if ws.library.selected == member.sid { ws.revealTurnID = member.id }
            }.buttonStyle(SoftStyle())
        }.lineLimit(1)
        if !member.issue.isEmpty {
            Text(verbatim: member.issue).foregroundStyle(Ink.red).textSelection(.enabled).lineLimit(3)
                .help(member.issue)
        }
        if let turn = member.turn, hasChecks {
            // Keep the chosen historical check mounted while comparing its output with the reply.
            CheckHistory(turn: turn, showAnswer: showAnswer)
        } else {
            CandidateAnswer(text: member.turn?.answer.nilIfBlank ?? member.status)
        }
    }
}

private struct CandidateAnswer: View {
    let text: String

    var body: some View {
        ScrollView {
            Text(verbatim: text)
                .font(.system(size: 14)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
    }
}

private struct CompetitionRow: View {
    @EnvironmentObject private var ws: Workspace
    let member: GroupMember
    let chosen: Bool
    let compact: Bool
    let choose: () -> Void

    var body: some View {
        let turn = member.turn
        HStack(spacing: compact ? 6 : 12) {
            Button(action: choose) {
                HStack(spacing: compact ? 6 : 12) {
                    AgentGlyph(id: member.agent, size: 18)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(member.label).font(.system(size: 13, weight: .semibold)).help(member.label)
                        Text(turn?.shortModel ?? member.status).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 4) {
                        if let check = turn?.verifications?.last {
                            Text(turn?.files.isEmpty == true && check.passedCheck ? "基线通过" : check.checkTitle)
                                .fontWeight(.medium).foregroundStyle(check.checkColor)
                            if !compact {
                                HStack(spacing: 5) {
                                    if let code = check.exitCode { Text("退出码 \(code) ·") }
                                    CheckTime(check: check)
                                }.foregroundStyle(Ink.muted)
                            }
                        } else {
                            Text(member.issue.isEmpty ? member.status : "未完成")
                                .foregroundStyle(member.issue.isEmpty ? Ink.muted : Ink.red)
                        }
                        if compact, let turn,
                            turn.candidateStatus != member.status || turn.verifications?.isEmpty == false
                        {
                            candidateStatus
                        }
                    }.frame(width: compact ? 110 : 154, alignment: .leading)
                    if !compact {
                        VStack(alignment: .leading, spacing: 4) {
                            candidateStatus
                            if let seconds = turn?.candidateSeconds {
                                Text("交付 " + Turn.timeLabel(Double(seconds))).foregroundStyle(Ink.muted)
                            }
                        }.frame(width: 136, alignment: .leading)
                    }
                }.frame(maxWidth: .infinity, minHeight: 58).contentShape(Rectangle())
            }.buttonStyle(.plain).help("查看此候选的验收记录和输出")
                .accessibilityAddTraits(chosen ? .isSelected : [])
            if let turn, !turn.files.isEmpty {
                Button {
                    ws.focusedGroupSheet = nil
                    ws.select(turn.sid)
                    guard ws.library.selected == turn.sid else { return }
                    ws.revealTurnID = turn.id
                    ws.inspect(turn)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(turn.files.count) 个文件").foregroundStyle(Ink.accent)
                        ViewThatFits(in: .horizontal) {
                            ChangeCount(plus: turn.totalPlus, minus: turn.totalMinus)
                            Text("查看差异").foregroundStyle(Ink.muted)
                        }
                    }.frame(width: compact ? 80 : 102, alignment: .leading)
                }.buttonStyle(.plain).help("查看文件差异，增加 \(turn.totalPlus) 行，删除 \(turn.totalMinus) 行")
                    .accessibilityLabel("查看\(member.label)的 \(turn.files.count) 个文件差异")
            } else {
                Text(turn?.phase == "done" ? "0 个文件" : "—").foregroundStyle(Ink.muted)
                    .frame(width: compact ? 80 : 102, alignment: .leading)
            }
            HStack(spacing: 6) {
                if let turn { actions(turn) }
            }.frame(width: compact ? 126 : 145, alignment: .trailing)
        }.font(.system(size: 12)).monospacedDigit().lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 12).frame(height: 62)
            .background(chosen ? Ink.flat : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(chosen ? Ink.accent : .clear).allowsHitTesting(false))
    }

    private var candidateStatus: some View {
        let status = member.turn?.candidateStatus ?? member.status
        return Text(status).foregroundStyle(member.turn?.canUndo == true ? Ink.green : Ink.text).help(status)
    }

    @ViewBuilder private func actions(_ turn: Turn) -> some View {
        if let action = ws.localOps[turn.id] {
            Waiting()
            Text(action == "undo" ? "正在撤回" : "正在合并")
        } else if turn.recoverable == true {
            Button("继续收取") { ws.command("recover", turn) }.buttonStyle(SoftStyle())
        } else if turn.pendingApproval != nil {
            Button("查看请求") {
                ws.focusedGroupSheet = nil
                ws.select(turn.sid)
                if ws.library.selected == turn.sid { ws.revealTurnID = turn.id }
            }.buttonStyle(SoftStyle())
        } else if turn.canCancel && turn.phase != "verify" {
            Button("停止") { ws.command("cancel", turn) }.buttonStyle(SoftStyle())
        } else {
            if turn.canUndo {
                Button("撤回") { ws.command("undo", turn) }.buttonStyle(SoftStyle())
            }
            if turn.canApply && !turn.files.isEmpty {
                Button(turn.merge == "preview" ? "采纳" : "再合并") {
                    choose()
                    ws.command("apply", turn)
                }.buttonStyle(SolidStyle()).accessibilityIdentifier("competition.apply.\(turn.id)")
            }
        }
    }
}

/// Ordinary changed tasks share the same check history and cancellation flow.
struct VerificationButton: View {
    let turn: Turn
    @State private var visible = false
    @State private var command = ""

    var body: some View {
        if turn.canVerify || turn.verifications?.isEmpty == false {
            Button {
                command = turn.verifications?.last?.command ?? turn.verificationCommand ?? ""
                visible = true
            } label: {
                let check = turn.verifications?.last
                Label(check?.checkTitle ?? "验收", systemImage: "terminal")
                    .foregroundStyle(check?.checkColor ?? Ink.text)
            }.buttonStyle(SoftStyle()).fixedSize().accessibilityIdentifier("verifyCandidate")
                .popover(isPresented: $visible) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("验收交付副本").font(.headline)
                            Spacer()
                            WorkflowCheckMenu(turn: turn)
                            CheckAction(turn: turn, command: command)
                        }
                        CheckCommandField(command: $command, project: turn.project)
                        Text(
                            turn.teamFlow == .competition
                                ? "从本组起始版本还原这份候选，在本机验收。退出码为 0 即通过。"
                                : "在当前项目的副本上叠加本轮改动后验收。退出码为 0 即通过。"
                        )
                        .foregroundStyle(Ink.muted).font(.system(size: 12))
                        if turn.verifications?.isEmpty == false {
                            DividerLine()
                            CheckHistory(turn: turn).frame(height: 224)
                        }
                    }.padding(16).frame(width: 576).background(Ink.canvas)
                }
        }
    }
}

private struct CheckAction: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    let command: String

    var body: some View {
        if let stop = turn.stopCheckRequest {
            Button("停止验收") { ws.sendCheckRequests([stop]) }.buttonStyle(SoftStyle())
                .accessibilityIdentifier("competition.stopCheck")
        } else if turn.canVerify {
            let request = turn.verifyRequest(command: command, repeating: turn.verifications?.last)
            Button(turn.verifications?.isEmpty == false ? "仅重测" : "开始验收") {
                if let request { ws.sendCheckRequests([request]) }
            }.buttonStyle(SoftStyle()).disabled(request == nil).opacity(request == nil ? 0.5 : 1)
                .help("在这一份交付副本上运行上方的验收命令")
                .accessibilityIdentifier("competition.verify")
        }
    }
}

private struct CheckTime: View {
    let check: CandidateCheck

    var body: some View {
        if check.state == "running" {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(check.elapsed(at: context.date.timeIntervalSince1970))
            }
        } else {
            Text(check.elapsed(at: check.ended))
        }
    }
}

struct CheckHistory: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    var showAnswer = false
    @State private var historicalID: String?
    @State private var preview: URL?
    @State private var missingLog = false

    var body: some View {
        let checks = turn.verifications ?? []
        if showAnswer {
            CandidateAnswer(text: turn.answer.nilIfBlank ?? "本轮没有文字答复。")
        } else if let latest = checks.last {
            let check = checks.first { $0.id == historicalID } ?? latest
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 9) {
                    if checks.count > 1 {
                        Menu(historicalID == nil ? "最近验收" : "历史验收") {
                            Button("跟随最近验收") { historicalID = nil }
                            Divider()
                            ForEach(checks.reversed()) { record in
                                let date = Date(timeIntervalSince1970: record.started)
                                Button([date.formatted(date: .abbreviated, time: .standard), record.workflowName, record.checkTitle]
                                    .compactMap { $0 }.joined(separator: " · "))
                                {
                                    historicalID = record.id
                                }
                            }
                        }.fixedSize().controlSize(.small)
                    }
                    Text(check.checkTitle).foregroundStyle(check.checkColor).fontWeight(.medium)
                    if let code = check.exitCode { Text("退出码 \(code) ·") }
                    CheckTime(check: check)
                    Text(check.host).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    RevisionButton(turn: turn, selectedCheck: check.id)
                    Button("完整日志") {
                        if let url = check.logURL(job: turn.id), FileManager.default.fileExists(atPath: url.path) {
                            preview = url
                        } else {
                            missingLog = true
                        }
                    }.buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                }
                HStack(spacing: 8) {
                    if let workflow = check.workflowName {
                        Text(verbatim: workflow).lineLimit(1).help(workflow)
                    }
                    if let snapshot = turn.teamSnapshot, !snapshot.isEmpty {
                        Text("起始版本 " + snapshot.prefix(8)).help(snapshot)
                    }
                    if !check.source.isEmpty { Text("候选版本 " + check.source.prefix(8)).help(check.source) }
                    Text(
                        Date(timeIntervalSince1970: check.started),
                        format: .dateTime.month().day().hour().minute().second())
                }.foregroundStyle(Ink.muted).font(.system(size: 11))
                HStack {
                    Text(verbatim: check.command).fontDesign(.monospaced).lineLimit(2)
                        .truncationMode(.middle).help(check.command).textSelection(.enabled)
                    Spacer()
                    IconAction("doc.on.doc", "复制本次验收命令", size: 11, length: 20) { ws.copy(check.command) }
                }
                if missingLog { Text("尚未找到这次验收的完整日志。").foregroundStyle(Ink.amber) }
                ScrollView {
                    Text(verbatim: check.output.nilIfBlank ?? (check.state == "running" ? "等待命令输出…" : "命令没有输出。"))
                        .font(.system(size: 12, design: .monospaced)).lineSpacing(3).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }.defaultScrollAnchor(.bottom).id(check.id)
                    .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
            }.font(.system(size: 12)).monospacedDigit()
                .quickLookPreview($preview)
                .onChange(of: check.id, initial: true) { _, _ in
                    missingLog = false
                    preview = nil
                    if historicalID != check.id { historicalID = nil }
                }
        }
    }
}

extension String {
    fileprivate var nilIfBlank: String? { trimmed.isEmpty ? nil : self }
}

struct RevisionButton: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    var selectedCheck: String?
    @State private var visible = false
    @State private var message = ""
    @State private var handoff = ""
    @State private var selected = Set<ReviewNote.ID>()
    @State private var problem = ""

    var body: some View {
        if turn.canReviseDelivery {
            Button("退回续改") {
                selected = Set(ws.library.reviewNotes[turn.id].map(\.id))
                problem = ""
                visible = true
            }.buttonStyle(SoftStyle()).accessibilityIdentifier("team.revise." + turn.id)
                .popover(isPresented: $visible) { revisionForm }
        }
    }

    private var revisionForm: some View {
        let notes = ws.library.reviewNotes[turn.id]
        let checks = turn.verifications ?? []
        let check = checks.first { $0.id == selectedCheck } ?? checks.last
        return VStack(alignment: .leading, spacing: 10) {
            Text("续改交付版本 " + turn.id.prefix(8)).font(.headline)
            Text("在独立副本中保留原改动，完成后手动合并。").foregroundStyle(Ink.muted)
            Picker("交给", selection: $handoff) {
                Text("原成员 · " + turn.person).tag("")
                ForEach(ws.enabledIDs, id: \.self) { target in
                    Text("转交 · " + AgentInfo.short(target)).tag(target)
                }
            }
            if let check {
                Text(check.checkTitle + (check.passedCheck ? " · 修改后重测" : " · 携带失败日志并重测"))
                    .foregroundStyle(check.checkColor)
                Text(verbatim: check.command).font(.system(size: 11, design: .monospaced))
                    .lineLimit(3).help(check.command)
            }
            if !notes.isEmpty {
                Text("随附批注").fontWeight(.medium)
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(notes) { note in
                            Toggle(isOn: Binding(get: { selected.contains(note.id) }, set: { included in
                                if included { selected.insert(note.id) } else { selected.remove(note.id) }
                            })) {
                                Text(note.id.file + " · " + note.id.location.label + "　" + note.message)
                                    .lineLimit(2).help(note.message)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 110)
            }
            TextField("需要修正的问题或补充要求", text: $message, axis: .vertical)
                .lineLimit(3...7).textFieldStyle(.roundedBorder)
            if !problem.isEmpty { Text(problem).foregroundStyle(Ink.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("取消") { visible = false }.buttonStyle(SoftStyle())
                Button("发送续改") {
                    do {
                        try ws.reviseDelivery(turn, feedback: message, handoff: handoff, checkID: check?.id,
                                              notes: notes.filter { selected.contains($0.id) })
                        visible = false
                        message = ""
                        handoff = ""
                    } catch { problem = error.localizedDescription }
                }.buttonStyle(SolidStyle())
            }
        }.lineLimit(nil).padding(16).frame(width: 390)
    }
}

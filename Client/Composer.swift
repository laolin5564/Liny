import AppKit
import QuickLook
import SwiftUI

struct ConversationPane: View {
    @EnvironmentObject private var ws: Workspace
    var body: some View {
        GeometryReader { box in
            let inset = max(16, min(32, (box.size.width - 510) / 6))
            let diameter = max(0, min(box.size.width - inset * 2, 786))
            let compact = box.size.height < 490
            if ws.history.isEmpty && ws.outbox.isEmpty && ws.current?.imported == nil {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        Spacer(minLength: compact ? 8 : 24)
                        StartView(compact: compact).padding(.bottom, compact ? 10 : 16)
                        Composer(start: true)
                        if let folder = ws.currentProject, folder.path != Identity.chat.path {
                            Suggestions().padding(.top, compact ? 8 : 14)
                        } else {
                            StartActions().padding(.top, compact ? 8 : 14)
                        }
                        Spacer(minLength: compact ? 10 : 24)
                        Color.clear.frame(height: compact ? 0 : min(60, (box.size.height - 490) / 3))
                    }
                    .frame(width: min(diameter, 728)).frame(minHeight: box.size.height)
                    .frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 0) {
                    Transcript(column: diameter)
                        .id(ws.library.selected)
                    ConversationInput(width: diameter, available: box.size.height)
                        .padding(.top, compact ? 5 : 9).padding(.bottom, compact ? 8 : 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// Keep a single text view mounted when the window shrinks or draft tools expand.
// Only an overflowing composer needs to scroll, independently of the transcript.
private struct ConversationInput: View {
    @EnvironmentObject private var ws: Workspace
    let width: CGFloat
    let available: CGFloat
    @State private var measured: CGFloat = 160

    private struct ScrollTarget: Equatable {
        let session: String?
        let approval: String?
        let focus: Int
    }

    var body: some View {
        let limit = max(0, available - min(136, available * 0.3))
        let target = ScrollTarget(
            session: ws.library.selected, approval: ws.currentRunning?.pendingApproval?.id, focus: ws.focusID)
        ScrollViewReader { reader in
            ScrollView(.vertical) {
                Composer(start: false)
                    .frame(width: width)
                    .onGeometryChange(for: CGFloat.self) {
                        ceil($0.size.height)
                    } action: {
                        measured = $0
                    }
                    .id("conversation.input")
            }
            .frame(width: width, height: min(limit, measured))
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(target.approval == nil ? .bottom : .top)
            .onChange(of: target) { previous, current in
                // Switching tabs also increments focusID. Reveal a pending
                // approval first, but let a subsequent ⌘L reach the editor.
                if previous.session != current.session || previous.approval != current.approval {
                    reader.scrollTo("conversation.input", anchor: current.approval == nil ? .bottom : .top)
                } else if measured > limit {
                    reader.scrollTo("conversation.input", anchor: .bottom)
                }
            }
        }
    }
}

private struct StartActions: View {
    @EnvironmentObject private var ws: Workspace

    var body: some View {
        ViewThatFits(in: .horizontal) {
            actions(keys: true).fixedSize()
            actions(keys: false)
        }
    }

    private func actions(keys: Bool) -> some View {
        HStack(spacing: 8) {
            action("folder", "打开项目", "⌘O", keys) { ws.chooseProject() }
            action("clock.arrow.circlepath", "导入会话", "⌥⌘O", keys) { ws.showDiscovery() }
            action("slider.horizontal.3", "模型设置", "⌥⌘A", keys) { ws.settingsPage = .agents }
        }
    }

    private func action(
        _ icon: String, _ title: String, _ shortcut: String, _ keys: Bool, _ execute: @escaping () -> Void
    ) -> some View {
        Button(action: execute) {
            HStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 13)).foregroundStyle(Ink.accent)
                Text(title).font(.system(size: 13, weight: .medium))
                if keys {
                    Text(shortcut).font(.system(size: 11)).foregroundStyle(Ink.hint).padding(.leading, 2)
                        .accessibilityHidden(true)
                }
            }
            .lineLimit(1).foregroundStyle(Ink.muted)
            .padding(.horizontal, 11).frame(height: 34).contentShape(Rectangle())
        }.buttonStyle(HoverStyle()).help(title + "  " + shortcut).accessibilityLabel(title)
    }
}

private struct StartView: View {
    @EnvironmentObject private var ws: Workspace
    let compact: Bool
    @State private var continuing = false

    var body: some View {
        let agents = ws.agents
        let project = ws.currentProject.flatMap { $0.path == Identity.chat.path ? nil : $0 }
        VStack(alignment: .leading, spacing: compact ? 10 : 20) {
            HStack(spacing: 10) {
                if let folder = project {
                    Image(systemName: "folder.fill")
                        .symbolRenderingMode(.hierarchical).font(.system(size: compact ? 20 : 24, weight: .medium))
                        .foregroundStyle(Ink.accent).accessibilityHidden(true)
                    Text(folder.name).font(.system(size: compact ? 21 : 25, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).help(folder.path)
                } else {
                    MiniLogo(size: compact ? 28 : 34)
                    Text("Liny").font(.system(size: compact ? 24 : 29, weight: .bold, design: .rounded))
                    if !compact {
                        Text(agents.isEmpty ? "连接模型，开始第一段对话" : "直接提问，或拖入项目文件夹")
                            .font(.system(size: 13)).foregroundStyle(Ink.muted)
                            .lineLimit(1).minimumScaleFactor(0.9)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    continuing.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                        Text("继续对话")
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }.font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.muted)
                        .padding(.horizontal, 8).frame(height: 32)
                }.buttonStyle(HoverStyle(chosen: continuing)).fixedSize()
                    .help(ws.currentProject == nil ? "继续已有对话" : "继续当前项目的对话")
                    .popover(isPresented: $continuing) { ResumeConversations { continuing = false } }
            }.padding(.leading, 4)
            if !agents.isEmpty {
                HStack(spacing: 6) {
                    ViewThatFits(in: .horizontal) {
                        if agents.count <= 6, ws.options.botID == nil {
                            HStack(spacing: 3) {
                                ForEach(agents) { agent in agentButton(agent) }
                            }.fixedSize()
                        }
                        agentMenu(agents)
                    }
                    Spacer(minLength: 4)
                    Button {
                        ws.prepareTeam()
                    } label: {
                        Label("组队", systemImage: "person.2.badge.plus")
                            .font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.muted)
                            .padding(.horizontal, 9).frame(height: 32)
                    }.buttonStyle(HoverStyle()).fixedSize().help("多人协作  ⇧⌘T")
                }
            }
        }
        .onChange(of: ws.library.selected) { _, _ in continuing = false }
    }

    private func agentButton(_ agent: AgentInfo) -> some View {
        let sid = ws.library.selected
        let selected = ws.options.agent == agent.id && ws.options.botID == nil
        return Button {
            guard ws.library.selected == sid, !selected else { return }
            ws.chooseAgent(agent.id)
        } label: {
            HStack(spacing: 5) {
                AgentGlyph(id: agent.id, size: 15)
                Text(agent.short).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
                if !agent.available && !ws.isChecking(agent.id) {
                    Image(systemName: "exclamationmark.circle").font(.system(size: 11)).foregroundStyle(Ink.amber)
                }
            }.padding(.horizontal, 10).frame(height: 32)
                .foregroundStyle(selected ? Ink.text : Ink.muted)
                .background(selected ? Ink.accent.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .bottom) {
                    if selected { Capsule().fill(Ink.accent).frame(width: 18, height: 2) }
                }
        }.buttonStyle(HoverStyle(radius: 8)).help(agent.title + " · " + agent.host + " · " + agent.message)
            .accessibilityLabel("选择 " + agent.short)
            .accessibilityValue(agent.available ? agent.host : ws.isChecking(agent.id) ? "检查中" : "待连接")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func agentMenu(_ agents: [AgentInfo]) -> some View {
        let sid = ws.library.selected
        let current = agents.first { $0.id == ws.options.agent }
        return Menu {
            ForEach(agents) { agent in
                let selected = current?.id == agent.id && ws.options.botID == nil
                let status = agent.available ? agent.host : ws.isChecking(agent.id) ? "检查中" : "待连接"
                Button {
                    guard ws.library.selected == sid, !selected else { return }
                    ws.chooseAgent(agent.id)
                } label: {
                    Label(agent.title + " · " + status, systemImage: selected ? "checkmark" : "circle")
                }
            }
            Divider()
            Button("管理智能体…") { ws.settingsPage = .agents }
        } label: {
            HStack(spacing: 7) {
                if let current { AgentGlyph(id: current.id, size: 15) }
                Text(ws.bot(ws.options)?.name ?? current?.short ?? "选择智能体")
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 180, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .medium))
            }.font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text)
                .padding(.horizontal, 10).frame(height: 32)
                .background(Ink.flat, in: RoundedRectangle(cornerRadius: 8))
        }.compactMenu().help("切换智能体")
    }
}

// Keep the library lookup and row construction out of the editor's keystroke path.
private struct ResumeConversations: View {
    @EnvironmentObject private var ws: Workspace
    let close: () -> Void

    private var rows: [Conversation] {
        if let project = ws.currentProject {
            let selected = ws.selectedProjectRowID
            return Array(
                (ws.conversationsByProject[project.id] ?? []).lazy.filter { $0.id != selected }.prefix(6))
        }
        let groups = ws.conversationsByProject
        let recent = ws.recentProjects.flatMap { (groups[$0.id] ?? []).prefix(6) }
        return Array(recent.sorted { a, b in
            a.pinned != b.pinned ? a.pinned : a.updated > b.updated
        }.prefix(6))
    }

    var body: some View {
        let items = rows
        VStack(alignment: .leading, spacing: 3) {
            Text(ws.currentProject == nil ? "已有对话" : "当前项目的对话")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
                .padding(.horizontal, 9).padding(.vertical, 6)
            if items.isEmpty {
                Text("这里还没有其他对话").font(.system(size: 13)).foregroundStyle(Ink.muted)
                    .padding(.horizontal, 9).padding(.vertical, 10)
            }
            ForEach(items) { item in
                let team = ws.conversationTeam(item.id)
                Button {
                    close()
                    ws.selectProjectRow(item.id)
                } label: {
                    HStack(spacing: 9) {
                        if team != nil {
                            Image(systemName: "person.2.fill").font(.system(size: 12)).foregroundStyle(Ink.muted)
                        } else if ws.hasRunningTurn(in: item.id) {
                            Waiting(size: 13)
                        } else {
                            AgentGlyph(id: item.options.agent, size: 14)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.system(size: 13, weight: item.unread ? .semibold : .regular))
                                .lineLimit(1).truncationMode(.middle)
                            if ws.currentProject == nil, let folder = ws.project(item.pid) {
                                Text(folder.name).font(.system(size: 11)).lineLimit(1).foregroundStyle(Ink.muted)
                            }
                        }
                        Spacer(minLength: 4)
                        if item.unread { StatusDot(color: Ink.accent, size: 6) }
                        Text(item.updated.relativeLabel).font(.system(size: 11)).foregroundStyle(Ink.muted)
                    }.padding(.horizontal, 9).frame(minHeight: ws.currentProject == nil ? 44 : 34)
                }.buttonStyle(HoverStyle()).help(item.title)
            }
            DividerLine().padding(.vertical, 4)
            Button {
                close()
                ws.search()
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").frame(width: 17)
                    Text("搜索全部对话")
                    Spacer()
                    Text("⌘K").foregroundStyle(Ink.hint)
                }.padding(.horizontal, 9).frame(height: 32)
            }.buttonStyle(HoverStyle())
        }.padding(8).frame(width: 328)
    }
}

private struct Suggestions: View {
    @EnvironmentObject var ws: Workspace
    var body: some View {
        let writable = GoalDraft.preferredWritableMode(for: ws.options.agent)
        HStack(spacing: 6) {
            suggestion("map", "熟悉项目", "请梳理这个项目的目录结构、主要入口和核心流程，并告诉我应该从哪里开始阅读。", .ask)
            suggestion("doc.text.magnifyingglass", "审查代码", "请检查当前项目中最值得关注的代码问题，按影响排序，给出对应文件、原因和可复现条件。", .ask)
            if let writable {
                suggestion("checklist", "补充测试", "找到当前项目里缺少覆盖的关键逻辑，补充相应测试，并说明如何在本机运行。", writable)
            } else {
                suggestion("checklist", "设计测试", "找出缺少覆盖的关键逻辑，给出测试用例、预期结果和运行方法。", .ask)
            }
        }.frame(maxWidth: .infinity)
    }
    private func suggestion(_ icon: String, _ label: String, _ prompt: String, _ mode: Mode) -> some View {
        Button {
            ws.fill(prompt, mode: mode)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(Ink.accent)
                Text(label)
                Image(systemName: "arrow.up.left").font(.system(size: 9, weight: .medium)).foregroundStyle(Ink.hint)
                    .accessibilityHidden(true)
            }
            .font(.system(size: 12.5, weight: .medium)).lineLimit(1)
            .foregroundStyle(Ink.muted).padding(.horizontal, 11).frame(height: 34)
        }.buttonStyle(HoverStyle()).help("填入输入框 · \(mode.title)模式\n\(prompt)")
            .accessibilityLabel(label)
            .accessibilityHint("填入提示词并切换到\(mode.title)模式")
    }
}

struct Composer: View {
    @EnvironmentObject var ws: Workspace
    @StateObject private var promptMenu = PromptMenu()
    var start: Bool
    @State private var height: CGFloat = 44
    @State private var editorFocused = false
    @State private var compactDraft = false
    private struct ReferenceTarget: Identifiable {
        let id: String?
        let editorFocus: Int?
    }
    @State private var referenceTarget: ReferenceTarget?
    private var longDraft: Bool { height >= 120 }
    private func draft(for sid: String?) -> Draft? {
        guard let sid else { return ws.library.startDraft }
        return ws.conversation(sid)?.draft
    }
    private func chooseReferences(for sid: String?) {
        guard ws.library.selected == sid else { return }
        referenceTarget = ReferenceTarget(id: sid, editorFocus: editorFocused ? ws.focusID : nil)
    }
    private func referenceSelection(for sid: String?) -> Binding<[SessionReference]> {
        // A notification can switch conversations while the sheet is open.
        Binding(get: { draft(for: sid)?.sessionRefs ?? [] }, set: { refs in
            guard var value = draft(for: sid) else { return }
            value.sessionRefs = refs.isEmpty ? nil : refs
            ws.setDraft(value, for: sid)
        })
    }
    var body: some View {
        let sid = ws.library.selected
        let home = sid == nil ? PromptEditor.HomeHandoff() : nil
        let target = ws.steeringTarget
        let draft = ws.draft
        let hasMembers = draft.members?.isEmpty == false
        let hint = hasMembers ? nil : ws.visibleRoute
        let hasTopStrip =
            draft.goalCommand != nil || draft.sessionRefs?.isEmpty == false || hasMembers
            || hint != nil || !draft.attachments.isEmpty
        VStack(alignment: .leading, spacing: 8) {
            if ws.selectedProjectMissing {
                Label("找不到原来的项目文件夹，请检查位置或磁盘连接。", systemImage: "folder.badge.questionmark")
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let host = ws.accountInfo(ws.options)
            if !ws.isEnabled(host.id) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(ws.disabledMessage(host.id)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("智能体设置") { ws.settingsPage = .agents }.buttonStyle(.plain).underline().fixedSize()
                }.font(.system(size: 12)).foregroundStyle(Ink.muted)
            } else if !ws.isChecking(host.id) && !host.available {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(host.message).lineLimit(2).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true).help(host.message)
                    Spacer(minLength: 4)
                    Button("模型设置") { ws.settingsPage = .agents }.buttonStyle(.plain).fixedSize()
                    if host.id == "grok" {
                        Button("复制命令") { ws.copy("grok login --oauth") }.buttonStyle(.plain).fixedSize()
                    }
                    Button("刷新") { ws.connect() }.buttonStyle(.plain).underline().fixedSize()
                }.font(.system(size: 12)).foregroundStyle(Ink.amber)
            }
            if let run = ws.currentRunning {
                RunBar(turn: run)
                if let request = run.pendingApproval {
                    CodexApprovalCard(jid: run.jid, request: request).id(request.id)
                }
            }
            VStack(alignment: .leading, spacing: start ? 10 : 6) {
                if hasTopStrip {
                    VStack(alignment: .leading, spacing: 8) {
                        if draft.goalCommand != nil { GoalDraft().id(sid) }
                        if let refs = draft.sessionRefs, !refs.isEmpty {
                            HStack(spacing: 0) {
                                DraftReferenceStrip(references: refs) { chooseReferences(for: sid) }
                                if let anchor = refs.first(where: { $0.source == .session && $0.jid != nil }) {
                                    Button("插入近期问答") {
                                        guard ws.library.selected == sid else { return }
                                        guard let text = ws.draftQuotingBranch(anchor) else {
                                            ws.tell("找不到原对话，请检查分支引用。")
                                            return
                                        }
                                        let current = ws.draft.text
                                        if text == current {
                                            ws.tell("这段问答已在草稿中。")
                                        } else {
                                            promptMenu.target.insert(text, replacing: current)
                                        }
                                    }
                                    .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                                    .font(.system(size: 12)).padding(.trailing, 14)
                                    .help("快照已附在引用中。需要直接编辑时，可将截至分支点的最近六轮问答摘录另放进正文。")
                                    .accessibilityIdentifier("draft.branch.quote")
                                }
                            }
                        }
                        if hasMembers {
                            InvitedAgents()
                        } else if let hint {
                            RoutingHint(hint: hint)
                        }
                        if !draft.attachments.isEmpty {
                            AttachmentStrip(items: draft.attachments, editable: true)
                                .id(sid)
                                .padding(.horizontal, 12)
                        }
                    }.padding(.top, 10)
                }
                if let input = PromptInvocation(draft.text) {
                    PromptMenuView(menu: promptMenu, input: input, draft: draft.text)
                }
                editor(for: sid, target: target, hasTopStrip: hasTopStrip, home: home)
                toolbar(for: sid, target: target, home: home)
            }
            .modifier(ComposerSurface(start: start, editorFocused: $editorFocused))
            if let project = ws.currentProject {
                footer(project)
            }
        }
        .sheet(item: $referenceTarget) { target in
            SessionReferencePicker(ws: ws, selection: referenceSelection(for: target.id))
                .onDisappear {
                    // Only return to the editor that opened the picker. A notification
                    // or a jump to a reference may have moved focus elsewhere.
                    if ws.library.selected == target.id, ws.focusID == target.editorFocus, !ws.reviewOwnsNavigation {
                        ws.focusID += 1
                    }
                }
        }
        .onChange(of: sid) { _, _ in compactDraft = false }
        .onChange(of: longDraft) { _, isLong in
            if !isLong { compactDraft = false }
        }
        .task(id: ws.routeSignature) {
            // Wait for a pause in typing. The engine answers from local rules only.
            try? await Task.sleep(nanoseconds: 280_000_000)
            if !Task.isCancelled { ws.requestRoute() }
        }
    }

    private func toolbar(for sid: String?, target: String?, home: PromptEditor.HomeHandoff?) -> some View {
        ComposerTools {
            HStack(spacing: 3) {
                IconAction("paperclip", "添加图片或文件  ⇧⌘O", size: 15, length: 30) {
                    if ws.library.selected == sid { ws.addFiles() }
                }.accessibilityIdentifier("addAttachment")
                IconAction(
                    "at", "引用会话、回答、成员答复、变更或验收（输入 @）",
                    active: ws.draft.sessionRefs?.isEmpty == false, size: 15, length: 28
                ) {
                    chooseReferences(for: sid)
                }.accessibilityIdentifier("referenceConversation")
                DividerLine(vertical: true).frame(height: 16).padding(.horizontal, 4)
                AgentChooser()
                if ws.currentProject == nil {
                    Button {
                        ws.chooseProject()
                    } label: {
                        Label("选项目", systemImage: "folder.badge.plus")
                            .fontWeight(.medium).padding(.horizontal, 6).frame(height: 28).foregroundStyle(Ink.accent)
                    }.buttonStyle(HoverStyle()).fixedSize().accessibilityIdentifier("openProject")
                } else {
                    modePicker(for: sid)
                }
                if ws.isEnabled("codex"), ws.options.agent == "codex" {
                    if ws.options.botID == nil {
                        CodexAccountPicker(choice: Binding(get: { ws.options.codexAccount }, set: { value in
                            if sid == ws.library.selected { ws.options.codexAccount = value }
                        })).id(sid)
                    }
                    CodexPermissionMenu().id(sid)
                }
                if !ws.enabledIDs.isEmpty || !ws.draftMembers.isEmpty {
                    CollaborationPicker().id(sid)
                        .contextMenu {
                            ForEach(ws.enabledIDs, id: \.self) { id in
                                Button("本轮邀请 " + AgentInfo.short(id)) {
                                    if ws.library.selected == sid { ws.invite(id) }
                                }
                            }
                        }
                        .help("配置本轮成员和分工，右键可直接邀请一位成员")
                }
                if let project = ws.currentProject {
                    MemoryPreview(project: project, query: ws.draft.text).id(project.id)
                }
            }
            HStack(spacing: 6) {
                if longDraft {
                    IconAction(
                        compactDraft ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
                        compactDraft ? "展开输入框" : "收起输入框，保留草稿", size: 12, length: 28
                    ) {
                        guard ws.library.selected == sid else { return }
                        compactDraft.toggle()
                        if editorFocused { ws.focusID += 1 }
                    }.accessibilityIdentifier("composer.resize")
                }
                if ws.offersCodexFast(ws.options) {
                    CodexSpeedButton(choice: ws.composerSpeed(for: sid))
                }
                if !ws.enabledIDs.isEmpty { modelMenu }
                sendButton(for: sid, target: target, home: home).fixedSize()
            }
        }
        .font(.system(size: 12.5)).padding(.horizontal, 11)
        .padding(.top, start ? 0 : 6).padding(.bottom, start ? 10 : 8)
        .background {
            if !start {
                UnevenRoundedRectangle(bottomLeadingRadius: 16, bottomTrailingRadius: 16)
                    .fill(Ink.flat.opacity(0.55))
            }
        }
    }

    private func placeholder(target: String?) -> String {
        if !ws.isEnabled(ws.options.agent) { return "选择智能体后发送…" }
        let name = ws.bot(ws.options)?.name ?? AgentInfo.short(ws.options.agent)
        if ws.draft.goalCommand != nil { return "写下要达成的目标和验收要求…" }
        if !ws.draftMembers.isEmpty { return "输入共同任务，由 \(name) 主持并汇总…" }
        if ws.currentRunning == nil, ws.history.isEmpty,
            let other = ws.agents.first(where: { $0.id != ws.options.agent && $0.available })?.id
        {
            return "给 \(name) 发消息，或说「带上 \(AgentInfo.short(other)) 一起做」"
        }
        if target != nil { return "补充要求，回车引导当前任务，⌘↩ 排队…" }
        if ws.queueing { return "当前任务完成后发给 \(name)…" }
        if let previous = ws.history.last(where: { $0.phase == "done" }), previous.agent != ws.options.agent {
            return "和 \(name) 继续聊，发送时会带上之前的对话文字…"
        }
        return "给 \(name) 发消息，输入 / 选提示词或技能…"
    }

    private func editor(
        for sid: String?, target: String?, hasTopStrip: Bool, home: PromptEditor.HomeHandoff?
    ) -> some View {
        let binding = Binding<String>(
            get: { draft(for: sid ?? home?.id)?.text ?? "" },
            set: { text in
                if let home, ws.library.selected != home.id { return }
                ws.setText(text, for: sid ?? home?.id)
            })
        return ZStack(alignment: .topLeading) {
            PromptEditor(
                text: binding, height: $height, focusID: ws.focusID,
                onSend: { send(for: sid, steerTo: target, home: home) },
                onImages: { if ws.library.selected == (sid ?? home?.id) { ws.pasteImages($0) } },
                onFiles: { if ws.library.selected == (sid ?? home?.id) { ws.attach($0) } },
                onQueue: target == nil ? nil : { send(for: sid) },
                onReference: { chooseReferences(for: sid) },
                completionTarget: promptMenu.target,
                onCompletionKey: { key in
                    guard ws.library.selected == sid else { return false }
                    return promptMenu.handle(key, in: ws)
                },
                onFocusChange: { value in
                    if ws.library.selected == sid { editorFocused = value }
                },
                compact: longDraft && compactDraft, projectPath: ws.currentProject?.path, handoff: home,
                position: (workspace: ws, session: sid),
                transcriptSelection: { window in
                    guard let sid, sid == ws.library.selected, let saved = ws.transcriptSelections[sid] else { return nil }
                    return MessageMarkdown.selectedView(in: window, row: saved.row)
                }
            )
            .id(sid)
            .frame(height: longDraft && compactDraft ? 64 : max(height, start ? 64 : 44))
            .accessibilityIdentifier("editor")
            if ws.draft.text.isEmpty {
                Text(placeholder(target: target))
                    .foregroundStyle(Ink.muted).font(.system(size: 15)).lineLimit(2)
                    .padding(.top, 0.5).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 17).padding(.top, hasTopStrip ? 2 : 17)
    }

    private func modePicker(for sid: String?) -> some View {
        let agent = ws.options.agent
        let modes = AgentInfo.modes(agent)
        let selection = Binding<Mode>(
            get: { ws.options.mode },
            set: { mode in
                guard ws.library.selected == sid, ws.options.agent == agent, ws.options.mode != mode else { return }
                ws.options.mode = mode
            })
        return ViewThatFits(in: .horizontal) {
            if modes.count > 1, modes.contains(ws.options.mode) {
                Picker("工作模式", selection: selection) {
                    ForEach(modes, id: \.self) { mode in
                        Text(mode.title).tag(mode).help(mode.help)
                    }
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
                .accessibilityIdentifier("modePicker")
            }
            modeMenu(modes, selection: selection)
        }
    }

    private func modeMenu(_ modes: [Mode], selection: Binding<Mode>) -> some View {
        Menu {
            ForEach(modes, id: \.self) { mode in
                Button {
                    selection.wrappedValue = mode
                } label: {
                    Label(
                        mode.title + "  ·  " + mode.help,
                        systemImage: ws.options.mode == mode ? "checkmark" : mode.icon)
                }
            }
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    Image(systemName: ws.options.mode.icon)
                    Text(ws.options.mode.title).fontWeight(.medium)
                    caret
                }.fixedSize()
                HStack(spacing: 3) {
                    Image(systemName: ws.options.mode.icon)
                    caret
                }.fixedSize()
            }.padding(.horizontal, 6).frame(height: 28).foregroundStyle(Ink.muted)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).tint(Ink.muted)
            .help(ws.options.mode.title + " · " + ws.options.mode.help)
            .accessibilityIdentifier("modeMenu")
            .accessibilityLabel("工作模式，" + ws.options.mode.title)
    }

    private var modelMenu: some View {
        let enabled = ws.isEnabled(ws.options.agent)
        let title = enabled ? ws.modelName(ws.options) : "选择模型"
        let effort = enabled ? ws.activeEffort : ""
        let display = effort.isEmpty ? title : title + " · " + Options.strength(effort)
        return Menu {
            ModelMenuContents(ws: ws, includePrimary: true)
        } label: {
            Text(display).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.text)
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 4).frame(height: 28)
        }.menuStyle(.borderlessButton).frame(minWidth: 68, maxWidth: 175, alignment: .trailing).fixedSize(
            horizontal: false, vertical: true
        ).layoutPriority(-1).tint(Ink.muted)
            .help("切换智能体、模型和思考强度 · \(display)")
            .accessibilityIdentifier("modelMenu")
            .accessibilityLabel("选择智能体、模型和思考强度，\(display)")
    }

    private var caret: some View { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }

    private var sendBlockReason: String? {
        let draft = ws.draft
        if draft.attachments.contains(where: { $0.kind == "importing" }) {
            return "附件正在载入，请在载入后重新发送。"
        }
        if !ws.isEnabled(ws.options.agent) { return ws.disabledMessage(ws.options.agent) }
        if draft.hasContent { return nil }
        if draft.goalCommand != nil { return "请写下要达成的目标。" }
        if draft.sessionRefs?.isEmpty == false { return "请说明如何使用已引用的内容。" }
        if draft.members?.isEmpty == false { return "请填写协作任务。" }
        return "请输入消息或添加附件。"
    }

    private func send(for sid: String?, steerTo target: String? = nil, home: PromptEditor.HomeHandoff? = nil) {
        guard ws.library.selected == sid else { return }
        // Return bypasses the disabled button. Keep an empty Return quiet,
        // but explain why a draft with attachments or options wasn't sent.
        if let reason = sendBlockReason {
            if !ws.draft.isBlank { ws.tell(reason) }
            return
        }
        guard let home else {
            ws.send(steerTo: target)
            return
        }
        guard sid == nil, home.id == nil else { return }
        // Sending on the home screen can create a free chat synchronously.
        // AppKit may deliver more input before SwiftUI replaces this editor.
        let before = ws.library.startDraft
        let count = ws.library.sessions.count
        let pending = ws.library.pending.count
        ws.send(steerTo: target)
        guard ws.library.sessions.count == count + 1, let created = ws.library.sessions.last,
            ws.currentProject?.path == Identity.chat.path, ws.library.startDraft == Draft()
        else { return }
        // Validation may have left the transferred draft intact for editing.
        let queued = ws.library.pending.count == pending + 1 ? ws.library.pending.last?.sid : nil
        home.follow(
            created: created.id, selected: ws.library.selected, queued: queued, retainedDraft: created.draft == before)
    }

    @ViewBuilder private func sendButton(
        for sid: String?, target: String?, home: PromptEditor.HomeHandoff?
    ) -> some View {
        let blocked = sendBlockReason
        let actionHeight: CGFloat = start ? 32 : 34
        if let target {
            HStack(spacing: 5) {
                Button {
                    send(for: sid)
                } label: {
                    HStack(spacing: 4) {
                        Text("排队")
                        Text("⌘↩").font(.system(size: 11)).accessibilityHidden(true)
                    }.padding(.horizontal, 8).frame(height: actionHeight).foregroundStyle(Ink.muted)
                }.buttonStyle(HoverStyle())
                    .accessibilityIdentifier("queueTask").accessibilityLabel("加入队列")
                    .help(blocked ?? "当前任务完成后按顺序发送  ⌘↩")
                    .accessibilityHint(blocked ?? "当前任务完成后按顺序发送")
                Button {
                    send(for: sid, steerTo: target)
                } label: {
                    HStack(spacing: 4) {
                        Text("引导")
                        Image(systemName: "return").font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 11).frame(height: actionHeight)
                }.buttonStyle(ComposerSendStyle())
                    .accessibilityIdentifier("steerTask").accessibilityLabel("引导当前任务")
                    .help(blocked ?? "立即补充给当前任务，沿用本轮设置  ↩")
                    .accessibilityHint(blocked ?? "立即补充给当前任务，沿用本轮设置")
            }.font(.system(size: 12.5, weight: .medium)).fixedSize().disabled(blocked != nil)
        } else {
            let queueing = ws.queueing
            let label = queueing ? "加入队列" : "发送"
            Button {
                send(for: sid, home: home)
            } label: {
                if queueing {
                    Label("排队", systemImage: "text.badge.plus")
                        .font(.system(size: 12.5, weight: .medium))
                        .padding(.horizontal, 11).frame(height: actionHeight)
                } else {
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold))
                        .frame(width: 34, height: 34)
                }
            }.buttonStyle(ComposerSendStyle()).disabled(blocked != nil)
                .accessibilityIdentifier("sendTask").accessibilityLabel(label)
                .help(blocked ?? label + "  ↩    换行  ⇧↩")
                .accessibilityHint(
                    blocked ?? (queueing ? "当前任务完成后按顺序发送" : "回车发送，Shift 加回车换行"))
        }
    }

    private func footer(_ project: Project) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                footerLocation(project, compact: false)
                Spacer(minLength: 6)
                footerControls(project)
            }
            HStack(spacing: 6) {
                footerLocation(project, compact: true)
                Spacer(minLength: 4)
                footerControls(project)
            }
            VStack(alignment: .leading, spacing: 4) {
                footerLocation(project, compact: false)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    footerControls(project)
                }
            }
        }
        .font(.system(size: 11.5)).foregroundStyle(Ink.muted).padding(.horizontal, 9).padding(.top, 1)
    }

    private func footerLocation(_ project: Project, compact: Bool) -> some View {
        HStack(spacing: compact ? 8 : 10) {
            Menu {
                ForEach(ws.recentProjects) { p in
                    Button {
                        ws.openProject(p.url)
                    } label: {
                        if p.id == project.id { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
                    }
                }
                Divider()
                Button("打开其他项目…") { ws.chooseProject() }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                    Text(project.name.compactPathLabel)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: compact ? 104 : 154, alignment: .leading)
                    caret
                }
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true).tint(Ink.muted)
            .help(project.path)
            if !ws.branch.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                    Text(ws.branch).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: compact ? 88 : 140, alignment: .leading)
                }.help(ws.branch)
            }
        }
    }

    private func footerControls(_ project: Project) -> some View {
        let sid = ws.library.selected
        let goalActive = ws.draft.goalCommand != nil
        let goalColor: Color = !goalActive ? Ink.muted : (ws.options.mode == .ask ? Ink.amber : Ink.accent)
        return HStack(spacing: 8) {
            if let journal = ws.journals[ws.library.selected ?? ""], !journal.summary.isEmpty {
                JournalButton(journal: journal)
            }
            if project.path != Identity.chat.path {
                ProjectWorkflowButton(project: project)
                Button {
                    guard ws.library.selected == sid else { return }
                    if ws.draft.goalCommand == nil {
                        if ws.options.mode == .ask,
                            let writable = GoalDraft.preferredWritableMode(for: ws.options.agent)
                        {
                            ws.options.mode = writable
                        }
                        ws.draft.goalCommand = ""
                    } else { ws.draft.goalCommand = nil }
                } label: {
                    Label("持续目标", systemImage: "target").fixedSize()
                        .foregroundStyle(goalColor)
                        .padding(.horizontal, 5).frame(height: 22)
                }
                .buttonStyle(HoverStyle(chosen: goalActive))
                .accessibilityIdentifier("goalMode")
                .help("按你指定的 Mac 验收命令反复修复并验收")
            }
            if ws.options.mode == .ask {
                Label(ws.options.agent == "codex" ? "不合并" : "只读", systemImage: "eye").fixedSize()
            } else {
                Menu {
                    Button {
                        if ws.library.selected == sid, !ws.options.auto { ws.options.auto = true }
                    } label: {
                        Label("自动合并无冲突的修改", systemImage: ws.options.auto ? "checkmark" : "arrow.triangle.merge")
                    }
                    Button {
                        if ws.library.selected == sid, ws.options.auto { ws.options.auto = false }
                    } label: {
                        Label("查看差异后手动合并", systemImage: !ws.options.auto ? "checkmark" : "doc.text.magnifyingglass")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: ws.options.auto ? "arrow.triangle.merge" : "doc.text.magnifyingglass")
                        Text(ws.options.auto ? "自动合并" : "手动合并")
                        caret
                    }
                }.compactMenu().help("本次对话的写回方式")
            }
        }.fixedSize()
    }
}

// Keep hover and focus changes out of the editor and its routing calculations.
private struct ComposerSurface: ViewModifier {
    let start: Bool
    @Binding var editorFocused: Bool
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hover = false

    func body(content: Content) -> some View {
        let focused = appearsActive && editorFocused
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let rim = hover ? Ink.hint.opacity(0.65) : Ink.rim
        return
            content
            .background(Ink.input, in: shape)
            .overlay {
                shape.strokeBorder(
                    focused ? Ink.accent.opacity(start ? 0.8 : 0.95) : rim,
                    lineWidth: focused ? 1.5 : 1
                )
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: focused)
                .allowsHitTesting(false)
            }
            .onHover { hover = $0 }
    }
}

/// Measure the model and delivery actions first. If the tool menus no longer
/// fit, move delivery to a second row without recreating any open popovers.
private struct ComposerTools: Layout {
    struct Frames {
        let width: CGFloat
        let tools: CGRect
        let delivery: CGRect
    }

    func makeCache(subviews: Subviews) -> Frames? { nil }

    private func frames(_ views: Subviews, width: CGFloat?) -> Frames {
        let ideal = views[1].sizeThatFits(.unspecified)
        let gap: CGFloat = 8
        let limit: CGFloat
        if let width, width.isFinite {
            limit = max(0, width)
        } else {
            limit = views[0].sizeThatFits(.unspecified).width + gap + ideal.width
        }
        // Give the model menu a chance to truncate before moving the entire
        // delivery group down. Send, queue and resize keep their full targets.
        let toolsMinimum: CGFloat = 290
        let budget = max(0, limit - gap - toolsMinimum)
        var delivery = ideal
        if budget > 0, budget < ideal.width {
            delivery = views[1].sizeThatFits(ProposedViewSize(width: budget, height: nil))
        }
        let available = max(0, limit - gap - delivery.width)
        var wrap = available < toolsMinimum
        var tools = views[0].sizeThatFits(ProposedViewSize(width: wrap ? limit : available, height: nil))
        if !wrap, tools.width > available {
            wrap = true
            tools = views[0].sizeThatFits(ProposedViewSize(width: limit, height: nil))
        }
        if wrap {
            let row = ProposedViewSize(width: limit, height: nil)
            delivery = ideal.width <= limit ? ideal : views[1].sizeThatFits(row)
        }
        let height = max(tools.height, delivery.height)
        let left = CGRect(
            x: 0, y: wrap ? 0 : (height - tools.height) / 2,
            width: wrap ? limit : available, height: tools.height)
        let right = CGRect(
            x: max(0, limit - delivery.width), y: wrap ? tools.height + 5 : (height - delivery.height) / 2,
            width: delivery.width, height: delivery.height)
        return Frames(width: limit, tools: left, delivery: right)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Frames?) -> CGSize {
        let rects = frames(subviews, width: proposal.width)
        cache = rects
        return CGSize(width: rects.delivery.maxX, height: max(rects.tools.maxY, rects.delivery.maxY))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Frames?) {
        // A parent can probe several widths. Only reuse the final matching measurement.
        let rects = cache.flatMap { $0.width == bounds.width ? $0 : nil } ?? frames(subviews, width: bounds.width)
        cache = nil
        for (view, frame) in zip(subviews, [rects.tools, rects.delivery]) {
            view.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

private struct ComposerSendStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SendContent(config: configuration)
    }

    private struct SendContent: View {
        let config: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            config.label
                .foregroundStyle(enabled ? Color.white : Ink.muted)
                .background(enabled ? Ink.button : Ink.selection, in: Capsule())
                .overlay {
                    Capsule().fill(Color.black.opacity(enabled && hover ? 0.09 : 0))
                        .allowsHitTesting(false)
                }
                .contentShape(Capsule())
                .opacity(config.isPressed ? 0.76 : 1)
                .onHover { hover = $0 }
        }
    }
}

private struct RunBar: View {
    @EnvironmentObject var ws: Workspace
    let turn: Turn
    @State private var wrapping: String?

    private func wrap() {
        let jid = turn.jid
        wrapping = jid
        Task { @MainActor in
            do { try await ws.control(WorkControl(op: "crew", jid: jid, action: "wrap")) }
            catch { ws.tell(error.localizedDescription) }
            if wrapping == jid { wrapping = nil }
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            if turn.pendingApproval != nil {
                Image(systemName: "hand.raised").foregroundStyle(Ink.accent)
            } else if turn.phase == "offline" {
                Image(systemName: "wifi.slash").foregroundStyle(Ink.amber)
            } else {
                Waiting(size: 12)
            }
            let executing = turn.phase == "run" && turn.accepted > 0 && turn.pendingApproval == nil
            let status = executing ? turn.person + " · " + turn.location + " 执行中" : turn.title
            Text(status)
                .fontWeight(.medium).lineLimit(1).foregroundStyle(Ink.text)
                .help(turn.accepted > 0 ? "本轮已送达 " + turn.location + "，可在此查看进度。" : "本轮尚未送达 " + turn.location + "。")
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(turn.elapsed).monospacedDigit().fixedSize()
            }
            let queued = ws.queuedCount(in: turn.sid)
            if queued > 0 {
                Text("\(queued) 条排队").foregroundStyle(Ink.muted).monospacedDigit().fixedSize()
            }
            Spacer(minLength: 4)
            if turn.canWrap {
                Button(action: wrap) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.triangle.merge")
                        Text("先汇总已完成").fontWeight(.medium)
                    }.foregroundStyle(Ink.accent).frame(height: 28).padding(.horizontal, 9)
                }.buttonStyle(HoverStyle()).fixedSize().disabled(wrapping == turn.jid)
                    .accessibilityIdentifier("wrapRound")
                    .help("主持人现在开始整合已交付的部分。其余成员保留进度继续执行，结果在后续轮次交回。")
            }
            if turn.canCancel {
                let stop = turn.phase == "queued" ? "取消排队" : turn.teamwork == "members" ? "停止整轮" : "停止"
                Button { [sid = turn.sid, jid = turn.jid] in
                    guard let active = ws.currentRunning, active.sid == sid, active.jid == jid,
                        active.canCancel
                    else { return }
                    ws.command("cancel", active)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.circle.fill").font(.system(size: 14))
                        Text(stop).fontWeight(.medium)
                    }
                    .foregroundStyle(Ink.red).frame(height: 28).padding(.horizontal, 9)
                }.buttonStyle(HoverStyle()).fixedSize()
                    .accessibilityIdentifier("stopTask")
                    .accessibilityLabel(stop == "停止" ? "停止当前任务" : stop)
                    .help(stop + " · " + turn.person + "  ⌘.")
            }
        }.foregroundStyle(Ink.muted).font(.system(size: 12)).padding(.horizontal, 6)
    }
}

struct AttachmentStrip: View {
    @EnvironmentObject var ws: Workspace
    var items: [Attachment]
    var editable = false
    @State private var preview: URL?
    @State private var gallery: [URL] = []

    var body: some View {
        // A lazy horizontal stack can derive its height from the first visible
        // child. Reserve the correct lane even if a document precedes a photo.
        let rowHeight: CGFloat = editable ? 48 : (items.contains(where: \.isImage) ? 160 : 36)
        ScrollViewReader { reader in
            GeometryReader { viewport in
                ScrollView(.horizontal, showsIndicators: false) {
                    // Align the actual previews, not just their scroll view. Wider rows
                    // still start with the first attachment and scroll in the original order.
                    Group {
                        if items.count == 1, let first = items.first {
                            attachment(first).id(first.id)
                        } else {
                            LazyHStack(spacing: 8) {
                                ForEach(items) { item in attachment(item) }
                            }
                        }
                    }
                    .frame(minWidth: editable ? nil : viewport.size.width, alignment: .trailing)
                    .frame(height: rowHeight)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .frame(height: rowHeight)
            .onChange(of: items.count) { old, count in
                if editable, count > old, let added = items.last {
                    reader.scrollTo(added.id, anchor: .trailing)
                }
            }
            .onChange(of: items.last) { before, after in
                // The import placeholder keeps its ID, but the final name can be wider.
                if editable, let after, before?.id == after.id, before?.kind == "importing" {
                    reader.scrollTo(after.id, anchor: .trailing)
                }
            }
        }
        .quickLookPreview($preview, in: gallery)
        .onChange(of: preview) { _, value in
            if value == nil { gallery.removeAll() }
        }
    }

    // Build the original-file list only on demand. Quick Look can then navigate
    // the whole message with the arrow keys even when most thumbnails are offscreen.
    private func open(_ item: Attachment) {
        var seen = Set<URL>()
        gallery = items.compactMap { entry in
            guard entry.kind != "importing", !entry.path.isEmpty else { return nil }
            let url = entry.url
            return seen.insert(url).inserted ? url : nil
        }
        preview = item.url
    }

    private func attachment(_ item: Attachment) -> some View {
        let sid = editable ? ws.library.selected : nil
        let importing = item.kind == "importing"
        let reference = item.kind == "reference"
        let name = item.name.isEmpty ? "附件" : item.name
        return HStack(spacing: 4) {
            if importing {
                HStack(spacing: 7) {
                    Waiting(size: 13)
                    Text("正在添加").font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.padding(.leading, 11)
            } else {
                Button {
                    open(item)
                } label: {
                    if item.isImage {
                        Thumbnail(url: item.url, small: editable)
                    } else {
                        HStack(spacing: 7) {
                            Image(systemName: reference ? "link" : "doc.text").foregroundStyle(Ink.muted)
                            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: 165).foregroundStyle(Ink.text)
                        }
                        .font(.system(size: 12.5, weight: .medium))
                        .padding(.leading, 11).padding(.trailing, editable ? 0 : 11)
                        .frame(height: editable ? 44 : 36)
                    }
                }.buttonStyle(.plain).help(reference ? item.path : name)
                    .accessibilityLabel("预览附件 " + name)
                    .accessibilityIdentifier("attachment.preview." + item.id)
                    .accessibilityHint(items.count > 1 ? "打开后可用方向键浏览同一条消息的其他附件" : "打开快速查看")
            }
            if editable {
                IconAction("xmark", "移除附件 " + name, size: 11, length: 24) {
                    if ws.library.selected == sid { ws.removeAttachment(item.id) }
                }
                .accessibilityIdentifier("attachment.remove." + item.id)
                .padding(.trailing, 4)
            }
        }
        .frame(height: editable ? 48 : nil)
        .padding(.leading, editable && item.isImage ? 3 : 0)
        .background(
            !editable && item.isImage ? Color.clear : Ink.flat,
            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

private struct Thumbnail: View {
    @Environment(\.displayScale) private var scale
    var url: URL
    var small: Bool
    @State private var loaded: (request: AttachmentThumbnail.Request, image: CGImage?)?

    var body: some View {
        let request = AttachmentThumbnail.Request(url: url, small: small, scale: scale)
        let shape = RoundedRectangle(cornerRadius: small ? 6 : 8, style: .continuous)
        let image = loaded?.request.url == url ? loaded?.image : nil
        let width = image.map { min(290, 160 * CGFloat($0.width) / CGFloat($0.height)) } ?? 290
        Group {
            if let image {
                Image(decorative: image, scale: scale).resizable().scaledToFit()
                    .clipShape(shape)
            } else {
                let failed = loaded?.request == request
                VStack(spacing: 6) {
                    Image(systemName: failed ? "exclamationmark.triangle" : "photo")
                        .foregroundStyle(failed ? Ink.amber : Ink.muted)
                    if failed && !small {
                        Text("缩略图不可用，点按查看原图").font(.system(size: 12)).foregroundStyle(Ink.muted)
                    }
                }
            }
        }
        .frame(width: small ? 74 : width, height: small ? 42 : 160)
        .background(Ink.flat, in: shape)
        .contentShape(shape)
        .task(id: request) {
            // Keep a matching preview across reuse and display-scale changes.
            if loaded?.request == request, loaded?.image != nil { return }
            let result = await AttachmentThumbnail.shared.preview(request)
            guard !Task.isCancelled else { return }
            loaded = (request, result)
        }
        // Do not let recycled rows pin every decoded bitmap in a long thread.
        .onDisappear { loaded = nil }
    }
}

extension AttachmentThumbnail {
    // Liny imports each image under a unique, immutable name in Media. Do not
    // reuse a preview for a mutable file in a project or an older external path.
    private static let previews: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 128
        return cache
    }()

    fileprivate func preview(_ request: Request) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        guard request.url.deletingLastPathComponent().path == Identity.media.path else {
            return load(request.url, edge: request.edge)
        }
        let key = "\(request.edge)|\(request.url.path)" as NSString
        if let image = Self.previews.object(forKey: key) { return image }
        guard let image = load(request.url, edge: request.edge), !Task.isCancelled else { return nil }
        Self.previews.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

/// The speed applies to a new turn. Steering adds text to an existing turn.
struct CodexSpeedButton: View {
    @Binding var choice: Bool?

    var body: some View {
        let fast = choice == true
        Button {
            choice = !fast
        } label: {
            Image(systemName: fast ? "bolt.fill" : "bolt")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(fast ? Ink.fast : Ink.muted)
                .frame(width: 26, height: 26)
                .background(fast ? Ink.fast.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(HoverStyle())
        .accessibilityIdentifier("codexFast")
        .accessibilityLabel("ChatGPT 快速模式")
        .accessibilityValue(fast ? "已开启" : "已关闭")
        .help(
            fast
                ? "快速模式已开启，额度消耗更快。点击恢复标准速度，从下一轮生效。"
                : "开启快速模式，下一轮回答更快，额度消耗也更快。")
    }
}

private extension Workspace {
    func composerSpeed(for sid: String?) -> Binding<Bool?> {
        Binding(
            get: { self.options.codexFast },
            set: { speed in
                guard self.library.selected == sid, self.offersCodexFast(self.options) else { return }
                self.options.codexFast = speed
            })
    }
}

/// Both the native menu bar and the composer read the same live catalog.
struct ModelMenuContents: View {
    @ObservedObject var ws: Workspace
    var includePrimary: Bool

    var body: some View {
        let sid = ws.library.selected
        let current = ws.options.agent
        let others = ws.enabledIDs.filter { $0 != current }
        if ws.isEnabled(current) {
            let agent = ws.info(current)
            Section(agent.short) {
                choices(for: agent, primary: includePrimary)
            }
            if ws.offersCodexFast(ws.options) {
                let speed = ws.composerSpeed(for: sid)
                Toggle(isOn: Binding(get: { speed.wrappedValue == true }, set: { speed.wrappedValue = $0 })) {
                    Label("快速模式 · 额度消耗更快", systemImage: "bolt.fill")
                }
            }
            let levels = ws.levels(ws.options)
            if levels.count > 1 {
                let selection = Binding<String>(
                    get: { levels.contains(ws.options.effort) ? ws.options.effort : "" },
                    set: { value in
                        guard ws.library.selected == sid, ws.options.agent == current,
                            ws.levels(ws.options).contains(value)
                        else { return }
                        ws.options.effort = value
                    })
                Menu("思考强度　" + Options.strength(selection.wrappedValue)) {
                    Picker("思考强度", selection: selection) {
                        ForEach(levels, id: \.self) { item in
                            Text(Options.strength(item)).tag(item)
                        }
                    }.pickerStyle(.inline).labelsHidden()
                }
            }
        }
        if !others.isEmpty {
            Section("在当前对话中切换") {
                ForEach(others, id: \.self) { id in
                    Menu(AgentInfo.short(id)) {
                        choices(for: ws.info(id), primary: true)
                    }
                }
            }
        }
        Divider()
        if current == "claude" && ws.isEnabled(current) {
            Button("设置默认模型…") { ws.settingsPage = .general }
        }
        Button("智能体设置…") { ws.settingsPage = .agents }
    }

    @ViewBuilder private func choices(for agent: AgentInfo, primary: Bool) -> some View {
        if agent.id == "claude" {
            let catalog = ws.catalog
            let selected = ws.options.agent == agent.id ? ws.options.model : ws.preset(agent.id).model
            let extras = catalog.extras(custom: ws.library.customModel, selected: selected)
            if primary {
                ForEach(catalog.shortcuts) { item in model(agent.id, item.id, item.title) }
            }
            if !catalog.others.isEmpty || !extras.isEmpty {
                Menu("更多模型") {
                    ForEach(catalog.others) { item in model(agent.id, item.id, item.title) }
                    if !extras.isEmpty && !catalog.others.isEmpty { Divider() }
                    ForEach(extras, id: \.self) { id in model(agent.id, id, Options.display(id)) }
                }
            }
            model(agent.id, "", catalog.defaultTitle)
        } else {
            let selected = ws.options.agent == agent.id ? ws.options.model : ws.preset(agent.id).model
            if agent.hasLargeDirectory {
                Button("搜索全部 \(agent.models.count) 个模型…") { [sid = ws.library.selected] in
                    guard ws.library.selected == sid else { return }
                    ws.modelSearch = ModelSearchRequest(id: agent.id, session: sid)
                }
            }
            ForEach(agent.menuModels(selected: selected)) { item in
                model(agent.id, item.id, item.menuTitle(for: agent))
            }
            if !agent.models.isEmpty { Divider() }
            model(agent.id, "", agent.autoTitle)
        }
    }

    private func model(_ agent: String, _ id: String, _ title: String) -> some View {
        Button { [sid = ws.library.selected] in
            guard ws.library.selected == sid, ws.options.agent != agent || ws.options.model != id else { return }
            ws.chooseModel(id, for: agent)
        } label: {
            if ws.options.agent == agent && ws.options.model == id {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

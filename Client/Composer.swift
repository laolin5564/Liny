import AppKit
import QuickLook
import SwiftUI

struct ConversationPane: View {
    @EnvironmentObject private var ws: Workspace
    var body: some View {
        GeometryReader { box in
            let inset: CGFloat = box.size.width < 590 ? 16 : 32
            let diameter = min(box.size.width - inset * 2, 786)
            if ws.history.isEmpty && ws.outbox.isEmpty && ws.current?.imported == nil {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        Spacer(minLength: 22)
                        StartView().padding(.bottom, 25)
                        Composer(start: true)
                        if ws.currentProject != nil {
                            Suggestions().padding(.top, 20)
                        } else {
                            Text("直接输入即可对话，开发时拖入项目文件夹或按 ⌘O")
                                .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.top, 18)
                        }
                        Spacer(minLength: 60)
                        Spacer().frame(height: min(65, box.size.height * 0.09))
                    }
                    .frame(width: min(diameter, 728)).frame(minHeight: box.size.height)
                    .frame(maxWidth: .infinity)
                }.scrollBounceBehavior(.basedOnSize)
            } else {
                VStack(spacing: 0) {
                    Transcript(column: diameter)
                        .id(ws.library.selected)
                    Composer(start: false)
                        .frame(width: diameter)
                        .padding(.top, 9).padding(.bottom, 15)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct StartView: View {
    @EnvironmentObject private var ws: Workspace
    var body: some View {
        VStack(alignment: .center, spacing: 16) {
            if let folder = ws.currentProject, folder.path != Identity.chat.path {
                Image(systemName: "folder").font(.system(size: 29, weight: .light)).foregroundStyle(Ink.accent)
                Text(folder.name).font(.system(size: 24, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            } else {
                MiniLogo(size: 48)
                Text("今天想做什么？").font(.system(size: 25, weight: .semibold))
            }
            ViewThatFits(in: .horizontal) {
                agentStrip
                ScrollView(.horizontal, showsIndicators: false) { agentStrip }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private var agentStrip: some View {
        HStack(spacing: 4) {
            ForEach(ws.agents) { agent in
                let selected = ws.options.agent == agent.id && ws.options.botID == nil
                Button {
                    ws.chooseAgent(agent.id)
                } label: {
                    HStack(spacing: 5) {
                        AgentGlyph(id: agent.id, size: 15)
                        Text(agent.short).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                            .lineLimit(1)
                        if !agent.available && !ws.isChecking(agent.id) {
                            Image(systemName: "exclamationmark.circle").font(.system(size: 10)).foregroundStyle(
                                Ink.amber)
                        }
                    }.padding(.horizontal, 8).frame(height: 31)
                        .foregroundStyle(selected ? Ink.text : Ink.muted)
                }.buttonStyle(HoverStyle(chosen: selected)).help(
                    agent.title + " · " + agent.host + " · " + agent.message
                )
                .accessibilityLabel("选择 " + agent.short)
            }
            DividerLine(vertical: true).frame(height: 14).padding(.horizontal, 3)
            IconAction("person.2.badge.plus", "多人协作  ⇧⌘T", size: 14, length: 30) { ws.prepareTeam() }
        }.fixedSize()
    }
}

private struct Suggestions: View {
    @EnvironmentObject var ws: Workspace
    var body: some View {
        HStack(spacing: 6) {
            suggestion("map", "熟悉项目", "请梳理这个项目的目录结构、主要入口和核心流程，并告诉我应该从哪里开始阅读。", .ask)
            suggestion("doc.text.magnifyingglass", "审查代码", "请检查当前项目中最值得关注的代码问题，按影响排序，给出对应文件、原因和可复现条件。", .ask)
            suggestion("checklist", "补充测试", "找到当前项目里缺少覆盖的关键逻辑，补充相应测试，并说明如何在本机运行。", .agent)
        }.frame(maxWidth: .infinity)
    }
    private func suggestion(_ icon: String, _ label: String, _ prompt: String, _ mode: Mode) -> some View {
        Button {
            ws.fill(prompt, mode: mode)
        } label: {
            Label(label, systemImage: icon).font(.system(size: 12.5))
                .foregroundStyle(Ink.muted).padding(.horizontal, 10).padding(.vertical, 7)
        }.buttonStyle(HoverStyle()).help(prompt)
    }
}

struct Composer: View {
    @EnvironmentObject var ws: Workspace
    var start: Bool
    @State private var height: CGFloat = 44
    @State private var hover = false
    @State private var choosingReferences = false
    private var editing: Bool { ws.draft.hasContent }
    private var hasTopStrip: Bool {
        ws.draft.goalCommand != nil || ws.draft.sessionRefs?.isEmpty == false || !ws.draftMembers.isEmpty
            || ws.visibleRoute != nil || !ws.draft.attachments.isEmpty || ws.processing > 0
    }
    private var referenceSelection: Binding<[SessionReference]> {
        Binding(get: { ws.draft.sessionRefs ?? [] }, set: { ws.draft.sessionRefs = $0.isEmpty ? nil : $0 })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if ws.selectedProjectMissing {
                Label("找不到原来的项目文件夹，请检查位置或磁盘连接。", systemImage: "folder.badge.questionmark")
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let host = ws.info(ws.options.agent)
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
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if host.capabilities.transport == "api" || host.id == "claude" {
                        Button("模型设置") { ws.settingsPage = .agents }.buttonStyle(.plain).fixedSize()
                    }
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
            VStack(alignment: .leading, spacing: 10) {
                if hasTopStrip {
                    VStack(alignment: .leading, spacing: 8) {
                        if ws.draft.goalCommand != nil { GoalDraft() }
                        if let refs = ws.draft.sessionRefs, !refs.isEmpty {
                            DraftReferenceStrip(references: refs) { choosingReferences = true }
                        }
                        if !ws.draftMembers.isEmpty {
                            InvitedAgents()
                        } else if let hint = ws.visibleRoute {
                            RoutingHint(hint: hint)
                        }
                        if !ws.draft.attachments.isEmpty || ws.processing > 0 {
                            AttachmentStrip(items: ws.draft.attachments, editable: true)
                                .padding(.horizontal, 12)
                        }
                    }.padding(.top, 10)
                }
                editor
                HStack(spacing: 3) {
                    IconAction("plus", "添加图片或文件  ⇧⌘O", size: 16, length: 29) { ws.addFiles() }
                        .accessibilityIdentifier("addAttachment")
                    IconAction(
                        "at", "引用会话、回答、成员答复、变更或验收（输入 @）",
                        active: ws.draft.sessionRefs?.isEmpty == false, size: 15, length: 26
                    ) {
                        choosingReferences = true
                    }.accessibilityIdentifier("referenceConversation")
                    AgentChooser()
                    if ws.currentProject == nil {
                        Button {
                            ws.chooseProject()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "folder.badge.plus")
                                Text("选项目").fontWeight(.medium)
                            }.padding(.horizontal, 8).frame(height: 28).foregroundStyle(Ink.accent)
                        }.buttonStyle(HoverStyle()).fixedSize().accessibilityIdentifier("openProject")
                    } else {
                        modeMenu
                    }
                    if ws.isEnabled("codex"), ws.options.agent == "codex" {
                        CodexPermissionMenu()
                    }
                    if !ws.enabledIDs.isEmpty || !ws.draftMembers.isEmpty {
                        CollaborationPicker().id(ws.library.selected)
                    }
                    if let project = ws.currentProject {
                        MemoryPreview(project: project, query: ws.draft.text).id(project.id)
                    }
                    Spacer(minLength: 4)
                    if !ws.enabledIDs.isEmpty { modelMenu }
                    sendButton.padding(.leading, 4).layoutPriority(2)
                }
                .padding(.horizontal, 11).padding(.bottom, 10)
            }
            .background(Ink.input, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .shadow(color: .black.opacity(0.045), radius: 6, x: 0, y: 2)
            .overlay {
                RoundedRectangle(cornerRadius: 19, style: .continuous)
                    .strokeBorder((editing || hover) ? Ink.hint.opacity(0.56) : Ink.rim, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .onHover { hover = $0 }
            if let project = ws.currentProject {
                footer(project)
            }
        }
        .sheet(isPresented: $choosingReferences, onDismiss: { ws.focusID += 1 }) {
            SessionReferencePicker(ws: ws, selection: referenceSelection)
        }
        .animation(.easeOut(duration: 0.15), value: ws.draft.attachments.count)
        .task(id: ws.routeSignature) {
            // Wait for a pause in typing. The engine answers from local rules only.
            try? await Task.sleep(nanoseconds: 280_000_000)
            if !Task.isCancelled { ws.requestRoute() }
        }
    }

    private var placeholder: String {
        if !ws.isEnabled(ws.options.agent) { return "选择智能体后发送…" }
        let name = ws.bot(ws.options)?.name ?? AgentInfo.short(ws.options.agent)
        if ws.draft.goalCommand != nil { return "写下要达成的目标和验收要求…" }
        if !ws.draftMembers.isEmpty { return "输入共同任务，由 \(name) 主持并汇总…" }
        if ws.currentRunning == nil, ws.history.isEmpty,
            let other = ws.enabledIDs.first(where: { $0 != ws.options.agent })
        {
            return "给 \(name) 发消息，也可以说「带上 \(AgentInfo.short(other)) 一起做」或「你们分工」…"
        }
        if ws.steeringTarget != nil { return "补充要求，回车引导当前任务，⌘↩ 排队…" }
        if ws.currentRunning != nil { return "当前任务完成后发给 \(name)…" }
        if let previous = ws.history.last(where: { $0.phase == "done" }), previous.agent != ws.options.agent {
            return "和 \(name) 继续聊，发送时会带上之前的对话文字…"
        }
        return "给 \(name) 发消息…"
    }

    private var editor: some View {
        let sid = ws.library.selected
        let target = ws.steeringTarget
        let binding = Binding<String>(get: { ws.draft.text }, set: { value in ws.setText(value, for: sid) })
        return ZStack(alignment: .topLeading) {
            PromptEditor(
                text: binding, height: $height, focusID: ws.focusID, onSend: { ws.send(steerTo: target) },
                onImages: { ws.pasteImages($0) }, onFiles: { ws.attach($0) },
                onQueue: target == nil ? nil : { ws.send() }, onReference: { choosingReferences = true }
            )
            .id(sid)
            .frame(height: max(height, start ? 64 : 44))
            .accessibilityIdentifier("editor")
            if ws.draft.text.isEmpty {
                Text(placeholder)
                    .foregroundStyle(Ink.hint).font(.system(size: 14)).lineLimit(2)
                    .padding(.top, 0.5).allowsHitTesting(false)
            }
        }
        .padding(.horizontal, 17).padding(.top, hasTopStrip ? 2 : 17)
    }

    private var modeMenu: some View {
        Menu {
            ForEach(AgentInfo.modes(ws.options.agent), id: \.self) { mode in
                Button {
                    ws.options.mode = mode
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
            .accessibilityLabel("工作模式，" + ws.options.mode.title)
    }

    private var modelMenu: some View {
        let enabled = ws.isEnabled(ws.options.agent)
        let title = enabled ? ws.modelName(ws.options) : "选择模型"
        let shortTitle = title.count > 19 ? String(title.prefix(15)) + "…" : title
        let display = !enabled || ws.activeEffort.isEmpty ? shortTitle : shortTitle + " · " + ws.effortLabel
        return Menu {
            ModelMenuContents(ws: ws, includePrimary: true)
        } label: {
            Text(display).font(.system(size: 12.5, weight: .medium))
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 5).frame(height: 27)
        }.menuStyle(.borderlessButton).frame(minWidth: 44, maxWidth: 175, alignment: .trailing).fixedSize(
            horizontal: false, vertical: true
        ).layoutPriority(-1).tint(Ink.muted)
            .help("切换智能体、模型和思考强度 · \(title)")
            .accessibilityIdentifier("modelMenu")
            .accessibilityLabel("选择智能体、模型和思考强度，\(display)")
    }

    private var caret: some View { Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) }
    @ViewBuilder private var sendButton: some View {
        let canSend = editing && ws.processing == 0 && ws.isEnabled(ws.options.agent)
        if let target = ws.steeringTarget {
            HStack(spacing: 4) {
                Button {
                    ws.send()
                } label: {
                    Text("排队").padding(.horizontal, 7).frame(height: 30).foregroundStyle(Ink.muted)
                }.buttonStyle(HoverStyle())
                    .accessibilityIdentifier("queueTask").accessibilityLabel("加入队列")
                    .help("当前任务完成后按顺序发送  ⌘↩")
                Button {
                    ws.send(steerTo: target)
                } label: {
                    HStack(spacing: 4) {
                        Text("引导")
                        Image(systemName: "arrow.up").font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 10).frame(height: 30)
                    .foregroundStyle(canSend ? Color.white : Ink.hint)
                    .background(canSend ? Ink.button : Ink.selection, in: Capsule())
                }.buttonStyle(.plain)
                    .accessibilityIdentifier("steerTask").accessibilityLabel("引导当前任务")
                    .help("立即补充给当前任务，沿用本轮设置  ↩")
            }.font(.system(size: 12.5, weight: .medium)).fixedSize().disabled(!canSend)
        } else {
            let label = ws.currentRunning == nil ? "发送" : "加入队列"
            Button {
                ws.send()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(canSend ? Color.white : Ink.hint)
                    .frame(width: 32, height: 32)
                    .background(canSend ? Ink.button : Ink.selection, in: Circle())
            }.buttonStyle(.plain).disabled(!canSend)
                .accessibilityIdentifier("sendTask").accessibilityLabel(label)
                .help(label + "  ↩    换行  ⇧↩")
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
        let goalActive = ws.draft.goalCommand != nil
        let goalColor: Color = !goalActive ? Ink.muted : (ws.options.mode == .ask ? Ink.amber : Ink.accent)
        return HStack(spacing: 8) {
            if let journal = ws.journals[ws.library.selected ?? ""], !journal.summary.isEmpty {
                JournalButton(journal: journal)
            }
            if project.path != Identity.chat.path {
                Button {
                    if ws.draft.goalCommand == nil {
                        if ws.options.mode == .ask {
                            ws.options.mode = AgentInfo.modes(ws.options.agent).contains(.agent) ? .agent : .edit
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
                        ws.options.auto = true
                    } label: {
                        Label("自动合并无冲突的修改", systemImage: ws.options.auto ? "checkmark" : "arrow.triangle.merge")
                    }
                    Button {
                        ws.options.auto = false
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

private struct RunBar: View {
    @EnvironmentObject var ws: Workspace
    let turn: Turn
    var body: some View {
        HStack(spacing: 8) {
            if turn.pendingApproval != nil {
                Image(systemName: "hand.raised").foregroundStyle(Ink.accent)
            } else if turn.phase == "offline" {
                Image(systemName: "wifi.slash").foregroundStyle(Ink.amber)
            } else {
                Waiting(size: 12)
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(
                    (turn.phase == "run" && turn.accepted > 0 && turn.pendingApproval == nil
                        ? turn.location + " 执行中" : turn.title) + " · "
                        + turn.elapsed
                )
                .monospacedDigit()
                .lineLimit(1).truncationMode(.tail)
                .help(turn.accepted > 0 ? "本轮已送达 " + turn.location + "，可在此查看进度。" : "本轮尚未送达 " + turn.location + "。")
            }
            let queued = ws.history.filter { $0.phase == "queued" }.count
            if queued > 0 {
                Text("\(queued) 条排队").foregroundStyle(Ink.muted).monospacedDigit().fixedSize()
            }
            Spacer(minLength: 4)
            if turn.canCancel {
                Button {
                    ws.command("cancel", turn)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill").font(.system(size: 9))
                        Text("停止")
                    }
                    .padding(.vertical, 5).padding(.horizontal, 7)
                }.buttonStyle(HoverStyle()).fixedSize().help("停止当前任务  ⌘.")
            }
        }.foregroundStyle(Ink.muted).font(.system(size: 12)).padding(.horizontal, 6)
    }
}

struct AttachmentStrip: View {
    @EnvironmentObject var ws: Workspace
    var items: [Attachment]
    var editable = false
    @State private var preview: URL?
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items) { item in
                    ZStack(alignment: .topTrailing) {
                        Button {
                            if item.kind != "importing" { preview = item.url }
                        } label: {
                            if item.kind == "importing" {
                                Waiting().frame(width: 62, height: 45)
                            } else if item.isImage {
                                Thumbnail(url: item.url, small: editable)
                            } else {
                                Label(item.name, systemImage: item.kind == "reference" ? "link" : "doc.text")
                                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 167)
                                    .font(.system(size: 12)).padding(10)
                                    .background(Ink.flat, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Ink.line))
                            }
                        }.buttonStyle(.plain).help(item.name)
                        if editable {
                            Button {
                                ws.removeAttachment(item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(Ink.text, Ink.input).font(.system(size: 16))
                            }.buttonStyle(.plain).accessibilityLabel("移除附件").padding(3)
                        }
                    }
                }
            }
        }.fixedSize(horizontal: false, vertical: true).quickLookPreview($preview)
    }
}

private struct Thumbnail: View {
    var url: URL
    var small: Bool
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(Ink.hint).frame(width: 55, height: 47)
            }
        }
        .frame(maxWidth: small ? 103 : 290, maxHeight: small ? 68 : 160)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: url) { image = NSImage(contentsOf: url) }
    }
}

/// Both the native menu bar and the composer read the same live catalog.
struct ModelMenuContents: View {
    @ObservedObject var ws: Workspace
    var includePrimary: Bool

    var body: some View {
        let current = ws.options.agent
        let others = ws.agents.filter { $0.id != current }
        if !others.isEmpty {
            Section("在当前对话中切换") {
                ForEach(others) { agent in
                    Menu(agent.short) {
                        choices(for: agent, primary: true)
                    }
                }
            }
        }
        if ws.isEnabled(current) {
            let agent = ws.info(current)
            Section(agent.short) {
                choices(for: agent, primary: includePrimary)
            }
            if ws.levels(ws.options).count > 1 {
                Menu("思考强度　" + ws.effortLabel) {
                    Picker("思考强度", selection: Binding(get: { ws.activeEffort }, set: { ws.options.effort = $0 })) {
                        ForEach(ws.levels(ws.options), id: \.self) { item in
                            Text(Options.strength(item)).tag(item)
                        }
                    }.pickerStyle(.inline).labelsHidden()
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
            ForEach(agent.models) { item in model(agent.id, item.id, item.title) }
            if !agent.models.isEmpty { Divider() }
            model(agent.id, "", agent.autoTitle)
        }
    }

    private func model(_ agent: String, _ id: String, _ title: String) -> some View {
        Button {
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

import SwiftUI

extension NewTaskDraft {
    mutating func chooseTargets(_ choices: [Target], in catalog: Catalog? = nil) {
        explicitModes.formIntersection(choices.map(\.id))
        let previous = targets
        targets = choices
        guard let first = previous.first, explicitModes.contains(first.id) else { return }
        for index in targets.indices {
            let choice = targets[index]
            if choice.botID.isEmpty && !previous.contains(where: { $0.id == choice.id }) {
                // RecipientPicker already chose a supported mode for this provider.
                let provider = catalog?.providers.first { $0.id == choice.provider }
                guard provider?.supports(mode: first.mode) != false else { continue }
                targets[index].mode = first.mode
                explicitModes.insert(choice.id)
            }
        }
    }

    mutating func move(_ id: String, by offset: Int) {
        guard let index = targets.firstIndex(where: { $0.id == id }), targets.indices.contains(index + offset)
        else { return }
        targets.swapAt(index, index + offset)
    }

    mutating func duplicate(_ id: String) {
        guard let index = targets.firstIndex(where: { $0.id == id }) else { return }
        let copy = targets[index].duplicate()
        if explicitModes.contains(id) { explicitModes.insert(copy.id) }
        targets.insert(copy, at: index + 1)
    }

    func stage(for target: Target) -> String? {
        guard targets.count > 1, let index = targets.firstIndex(where: { $0.id == target.id }) else { return nil }
        return flow.stage(index, count: targets.count)
    }

    private var submittedFlow: String? {
        guard targets.count > 1, flow != .parallel || targets.contains(where: { $0.assigned.assignment != nil })
        else { return nil }
        return flow.rawValue
    }

    private var invites: [Target]? {
        guard targets.count == 1, !collaborators.isEmpty else { return nil }
        return collaborators.map { member in
            var invite = member.assigned
            invite.mode = targets[0].mode
            return invite
        }
    }

    var requiresOrchestration: Bool { submittedFlow != nil || invites != nil }

    var usesWork: Bool {
        goalCommand != nil || !sessionRefs.isEmpty || invites?.contains(where: \.usesCrewFields) == true
    }

    mutating func clearWork() {
        goalCommand = nil
        sessionRefs.removeAll()
        if teamPreset == nil, targets.count == 1 {
            collaborators = Target.crew(collaborators, detailed: false)
        }
    }

    mutating func clearOrchestration() {
        flow = .parallel
        collaborators.removeAll()
        for index in targets.indices { targets[index].assignment = nil }
    }

    func problem(in catalog: Catalog) -> String? {
        if pid != "scratch", !catalog.projects.contains(where: { $0.id == pid }) {
            return "项目已移除，请重新选择。"
        }
        if !imageDraft.items.isEmpty, let problem = submission().imageProblem(in: catalog) { return problem }
        if let teamPreset {
            if goalCommand != nil || !sessionRefs.isEmpty {
                return "分工模板不能与目标模式或引用同用。请改为手选成员，或清除目标和引用。"
            }
            guard let current = catalog.teamPresets?.first(where: { $0.id == teamPreset.id }) else {
                return "电脑上已找不到这个模板，请重新选择分工。"
            }
            return current.revision == teamPreset.revision ? nil : "电脑上的模板已更新，请重新选择分工模板。"
        }
        if targets.isEmpty { return "请选择智能体或 Bot。" }
        if !catalog.supportsOrchestration && requiresOrchestration {
            return "当前电脑不支持这次分工。可更新电脑或清除分工。"
        }
        if targets.count == 2 && flow == .review {
            return "先做后评需要执行、复核和汇总三位成员，请再添加一位。"
        }
        if let invites,
            invites.contains(where: { member in
                !catalog.providers.contains { $0.id == member.provider }
            })
        {
            return "协作助手已停用，请在「本轮协作」中移除或更换。"
        }
        if usesWork, let issue = submission().workProblem(in: catalog) { return issue }
        for target in targets {
            if let issue = catalog.modeIssue(target) { return issue }
            if !target.botID.isEmpty {
                guard let bot = catalog.bots.first(where: { $0.id == target.botID }) else {
                    return "请选择成员，移除已失效的 Bot。"
                }
                if target.configuration != bot.target { return "请在「\(bot.name)」下更新 Bot 配置。" }
            } else if !catalog.providers.contains(where: { $0.id == target.provider }) {
                return "智能体列表已更新，请重新选择。"
            }
        }
        return nil
    }

    func submission() -> Submission {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if let teamPreset {
            return Submission(
                pid: pid, sid: "", prompt: text, auto: false, targets: [],
                teamPreset: teamPreset.reference, images: imageDraft.attachments)
        }
        let merge = targets.count == 1 ? targets.first?.auto ?? auto : auto
        // Only the visible mode is submitted. Keep the other draft when switching back.
        let recipients = targets.count == 1 ? targets.map(\.configuration) : targets.map(\.assigned)
        var request = Submission(pid: pid, sid: "", prompt: text, auto: merge, targets: recipients)
        request.images = imageDraft.attachments
        request.teamFlow = submittedFlow
        request.collaborators = invites
        request.goalCommand = goalCommand.map(GoalCommand.clean)
        request.sessionRefs = sessionRefs.isEmpty ? nil : sessionRefs.map(\.selection)
        return request
    }
}

// Keep the trigger with this sheet so cancelling also discards its snapshot.
struct ReferencePickerRequest: Identifiable {
    let id = UUID()
    var mentionPrompt: String?

    func shouldRemoveTrigger(from prompt: String, hasSelection: Bool) -> Bool {
        guard hasSelection, let mentionPrompt, prompt.last == "@" else { return false }
        return prompt.utf8.elementsEqual(mentionPrompt.utf8)
    }
}

struct NewTaskView: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    let projectID: String?

    init(projectID: String? = nil) {
        self.projectID = projectID
    }

    var body: some View {
        Group {
            if let catalog = store.catalog {
                TaskDraftHost(
                    catalog: catalog, projectID: projectID ?? store.newTaskProjects.first,
                    pairing: store.draftSession)
                    .id(store.draftSession)
            } else if store.issue.isEmpty {
                ProgressView("正在获取项目和智能体…")
            } else {
                ContentUnavailableView {
                    Label("暂时无法连接电脑", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(store.issue)
                } actions: {
                    Button("重试") { Task { await store.refresh() } }
                }
            }
        }
        .navigationTitle("新任务")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
                    .accessibilityHint("保留未发送的草稿")
                    .accessibilityIdentifier("newTask.close")
            }
        }
    }
}

// The sheet owns the selected project, while the store owns every edit.
// Binding writes are synchronous even when a keyboard edit and dismissal coincide.
private struct TaskDraftHost: View {
    @EnvironmentObject private var store: PhoneStore
    let catalog: Catalog
    let pairing: UUID
    @State private var seed: NewTaskDraft
    // Replacing a draft invalidates its bindings. The keyboard and editor
    // size follow the person switching projects, independent of that draft.
    @State private var writing = false
    @State private var expanded = false
    @State private var editor = UUID()

    init(catalog: Catalog, projectID: String?, pairing: UUID) {
        self.catalog = catalog
        self.pairing = pairing
        _seed = State(initialValue: NewTaskDraft(catalog: catalog, projectID: projectID))
    }

    var body: some View {
        let project = seed.pid
        let generation = editor
        let draft = Binding<NewTaskDraft>(
            get: { store.newTaskDrafts[project] ?? seed },
            set: { value in
                guard pairing == store.draftSession, generation == editor, value.pid == project else { return }
                store.saveNewTaskDraft(value)
            })
        TaskForm(catalog: catalog, draft: draft, selectProject: selectProject, discard: discard,
            writing: $writing, expanded: $expanded)
            .id(editor)
    }

    private func selectProject(_ pid: String) {
        guard pairing == store.draftSession, pid != seed.pid else { return }
        let old = seed.pid
        if store.newTaskDrafts[pid] == nil, var current = store.newTaskDrafts[old],
            !store.awaitingDraftReceipt(.task(old))
        {
            current.chooseProject(pid, in: store.catalog ?? catalog)
            store.moveNewTaskDraft(current, from: old)
        }
        seed = NewTaskDraft(catalog: store.catalog ?? catalog, projectID: pid)
        // End editing before switching, so a late UITextView or picker callback
        // cannot replace the new project's content with the old project's text.
        editor = UUID()
    }

    private func discard() {
        guard pairing == store.draftSession else { return }
        store.clearNewTaskDraft(seed.pid)
        seed = NewTaskDraft(catalog: store.catalog ?? catalog, projectID: seed.pid)
        editor = UUID()
    }
}

private struct TaskForm: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var typeSize
    let catalog: Catalog
    @Binding var draft: NewTaskDraft
    let selectProject: (String) -> Void
    let discard: () -> Void
    @Binding var writing: Bool
    @Binding var expanded: Bool
    @State private var visible = false
    @State private var requestID: String?
    @State private var failure = ""
    @State private var submitting = false
    @State private var imageInput = PhoneImageInput()
    @State private var editingCollaboration = false
    @State private var pickingReference: ReferencePickerRequest?
    @State private var resumeWriting = false
    @State private var composing = false
    @State private var switchingProject = false
    @State private var resumeAfterProject = false
    @State private var chosenProject: String?

    private var retry: Submission? {
        guard let pending = store.pending, pending.requestID == requestID else { return nil }
        return pending
    }

    private var canReference: Bool {
        catalog.supportsLiny2 && draft.teamPreset == nil && draft.targets.count == 1
    }

    private var canSend: Bool {
        if submitting || store.sending || composing { return false }
        if store.pending != nil { return retry != nil }
        return !imageInput.unfinished && draft.imageDraft.pendingImport == nil && draft.problem(in: catalog) == nil
            && (!draft.imageDraft.items.isEmpty || !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var notice: String {
        if submitting { return "" }
        if retry != nil {
            let reason = store.pendingIssue.isEmpty ? failure : store.pendingIssue
            return "等待电脑确认。" + (reason.isEmpty ? "" : reason + "。") + "重试会重新提交原请求，电脑未受理才会执行。"
        }
        if store.pending != nil { return "正在等待上一条任务的回执。" }
        if !failure.isEmpty { return failure }
        if draft.teamPreset != nil || !draft.targets.isEmpty, let problem = draft.problem(in: catalog) {
            return problem
        }
        return store.issue
    }

    private func fields(height: CGFloat) -> some View {
        Form {
            Group {
                Section {
                    projectPicker
                        .id("task.project")
                    TaskPromptEditor(
                        text: $draft.prompt, selection: $draft.selection, focused: $writing,
                        placeholder: "希望完成什么任务？", identifier: "newTask.prompt", label: "任务内容",
                        composing: $composing, lineLimit: verticalSize == .compact ? 2...4 : 5...10,
                        expandedHeight: expanded ? height - 24 : nil, codeInput: true
                    )
                    .id("task.prompt")
                    PhoneImageTray(draft: $draft.imageDraft, input: $imageInput, showActions: true)
                    if canReference || !draft.sessionRefs.isEmpty {
                        ReferenceRows(references: $draft.sessionRefs, canAdd: canReference) {
                            writing = false
                            pickingReference = ReferencePickerRequest()
                        }
                    }
                }
                if draft.goalCommand != nil
                    || (catalog.supportsLiny2 && draft.teamPreset == nil && draft.targets.count == 1
                        && draft.pid != "scratch")
                {
                    GoalOptions(command: $draft.goalCommand)
                }
                if draft.teamPreset == nil
                    ? draft.usesWork && !catalog.supportsLiny2
                    : draft.goalCommand != nil || !draft.sessionRefs.isEmpty
                {
                    Section {
                        Button(draft.teamPreset == nil && draft.targets.count == 1 ? "清除目标、引用和成员依赖" : "清除目标和引用") {
                            draft.clearWork()
                        }
                    }
                }
                assignments
                if draft.teamPreset == nil {
                    ForEach(draft.targets) { target in
                        TargetOptions(
                            catalog: catalog, target: $draft.targets.member(target), stage: draft.stage(for: target)
                        ) {
                            guard draft.targets.contains(where: { $0.id == target.id }) else { return }
                            draft.explicitModes.insert(target.id)
                        }
                    }
                    if draft.targets.contains(where: { $0.botID.isEmpty && $0.mode != "ask" }) {
                        MergeOptions(auto: $draft.auto, includesBots: draft.targets.contains { !$0.botID.isEmpty })
                    }
                }
            }
            .disabled(submitting || retry != nil)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { scroll in
                fields(height: geometry.size.height - geometry.safeAreaInsets.bottom)
                    .onChange(of: expanded) {
                        scroll.scrollTo(expanded ? "task.prompt" : "task.project", anchor: .top)
                    }
            }
        }
        .sheet(
            isPresented: $switchingProject,
            onDismiss: {
                let resume = resumeAfterProject && !submitting && retry == nil
                if let chosenProject {
                    self.chosenProject = nil
                    selectProject(chosenProject)
                }
                if resume { writing = true }
                resumeAfterProject = false
            }
        ) {
            NavigationStack {
                TaskProjectPicker(selection: draft.pid) { chosenProject = $0 }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { switchingProject = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $editingCollaboration) {
            if let host = draft.targets.first {
                NavigationStack {
                    CollaborationEditor(catalog: catalog, host: host, members: $draft.collaborators)
                }
            }
        }
        .sheet(
            item: $pickingReference,
            onDismiss: {
                if resumeWriting && !submitting && retry == nil { writing = true }
                resumeWriting = false
            }
        ) { request in
            SessionReferencePicker(catalog: catalog, selection: draft.sessionRefs) { choices in
                draft.sessionRefs = choices
                if request.shouldRemoveTrigger(from: draft.prompt, hasSelection: !choices.isEmpty) {
                    draft.prompt.removeLast()
                }
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .onChange(of: draft.prompt) { old, new in
            failure = ""
            if canReference, writing, !composing, opensMention(from: old, to: new) {
                resumeWriting = true
                writing = false
                pickingReference = ReferencePickerRequest(mentionPrompt: new)
            }
        }
        .onChange(of: draft.imageDraft) { failure = "" }
        .onChange(of: draft.goalCommand) { failure = "" }
        .onChange(of: draft.sessionRefs) { failure = "" }
        .onChange(of: draft.targets) { failure = "" }
        .onChange(of: draft.flow) { failure = "" }
        .onChange(of: draft.collaborators) { failure = "" }
        .onChange(of: draft.teamPreset) { failure = "" }
        .onChange(of: draft.pid) { failure = "" }
        .onChange(of: draft.auto) { failure = "" }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                DraftStorageNotice()
                statusBar
                if (writing || expanded) && !submitting && retry == nil { writingBar }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if catalog.promptTemplates == true {
                    PhonePromptButton(pid: draft.pid, sid: "", focused: $writing) { text, selection in
                        var updated = draft
                        updated.prompt = text
                        updated.selection = selection
                        draft = updated
                    }
                    .disabled(composing || submitting || retry != nil)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if !store.newTaskDrafts.isEmpty { draftMenu }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(action: submit) {
                    if submitting {
                        ProgressView().accessibilityLabel("正在发送")
                    } else {
                        Text(sendTitle)
                    }
                }
                .accessibilityIdentifier("newTask.send")
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
    }

    private var sendTitle: String {
        if retry != nil { return "按原编号重试" }
        if draft.teamPreset == nil && draft.targets.count > 1 {
            return draft.flow == .parallel ? "并行发送" : "开始协作"
        }
        return "发送"
    }

    private var recipientPicker: some View {
        RecipientPicker(
            catalog: catalog,
            selection: Binding(get: { draft.targets }, set: { draft.chooseTargets($0, in: catalog) }),
            defaultMode: draft.pid == "scratch" ? "ask" : "agent")
    }

    private var writingBar: some View {
        let recipient = draft.teamPreset?.name ?? recipients
        return HStack(spacing: 4) {
            Button(action: openProjects) {
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: projectTitle).font(.subheadline.weight(.medium))
                        if !typeSize.isAccessibilitySize && verticalSize != .compact {
                            Text(verbatim: recipient).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("切换项目，当前项目\(projectTitle)，\(recipient)")
            .accessibilityIdentifier("newTask.switchProject")
            if draft.teamPreset == nil {
                NavigationLink {
                    recipientPicker
                } label: {
                    Image(systemName: "person.2")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("选择成员，当前为\(recipient)")
                .accessibilityIdentifier("newTask.quickRecipients")
            }
            Button { expanded.toggle() } label: {
                Image(systemName: expanded
                    ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(expanded ? "收起输入框" : "展开输入框")
            .accessibilityIdentifier("newTask.expand")
            if writing {
                Button { writing = false } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("收起键盘")
                .accessibilityIdentifier("newTask.dismissKeyboard")
            }
            Divider().frame(height: 22)
            Button(action: submit) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 31))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("\(sendTitle)，\(projectTitle)，\(recipient)")
            .accessibilityIdentifier("newTask.quickSend")
            .disabled(!canSend)
        }
        .padding(.leading, 16).padding(.trailing, 8)
        .background(.bar)
    }

    private var draftMenu: some View {
        Menu {
            ForEach(store.newTaskProjects, id: \.self) { pid in
                if let saved = store.newTaskDrafts[pid] {
                    Button {
                        chooseProject(pid)
                    } label: {
                        Label(catalog.projectLabel(pid), systemImage: pid == draft.pid ? "checkmark" : "doc.text")
                        if saved.imageDraft.items.isEmpty {
                            Text(saved.prompt.isEmpty ? "已保存任务设置" : String(saved.prompt.prefix(50)))
                        } else {
                            Text("\(saved.imageDraft.items.count) 张图片 " + String(saved.prompt.prefix(50)))
                        }
                    }
                }
            }
            if store.newTaskDrafts[draft.pid] != nil {
                Button("清空当前草稿", systemImage: "trash", role: .destructive, action: discard)
                    .accessibilityIdentifier("newTask.discard")
            }
        } label: {
            Image(systemName: "doc.on.doc")
        }
        .disabled(submitting || retry != nil)
        .accessibilityLabel("新任务草稿，共 \(store.newTaskDrafts.count) 份")
        .accessibilityIdentifier("newTask.drafts")
    }

    @ViewBuilder private var statusBar: some View {
        if let previous = store.pending, retry == nil {
            // Resolve an earlier request without closing this draft.
            PendingBar(value: previous) {
                failure = "上一条任务已受理，可在首页的发送记录中查看。"
            } onRejected: {
                failure = "上一条任务未受理，关闭此页可取回原文。"
            }
            .id(previous.requestID)
        } else {
            let message = notice
            if !message.isEmpty {
                HStack(spacing: 12) {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    if let retry {
                        Menu {
                            Button("复制内容") { UIPasteboard.general.string = retry.prompt }
                            Button("复制请求编号") { UIPasteboard.general.string = retry.requestID }
                            Button("放弃核对，保留草稿", role: .destructive) {
                                guard !store.sending, store.pending == retry else { return }
                                do {
                                    try store.discardPending()
                                    requestID = nil
                                    failure = "电脑可能已收到原任务。再次发送会新建任务。"
                                } catch {
                                    failure = error.localizedDescription
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("待确认任务操作")
                        .disabled(store.sending)
                    }
                }
                .padding(.horizontal).padding(.vertical, 8)
                .background(.bar)
            }
        }
    }

    private var assignments: some View {
        Section {
            if draft.teamPreset != nil || catalog.teamPresets?.isEmpty == false {
                NavigationLink {
                    TeamPresetPicker(selection: $draft.teamPreset)
                } label: {
                    LabeledContent {
                        Text(draft.teamPreset?.name ?? "手选成员").lineLimit(2).multilineTextAlignment(.trailing)
                    } label: {
                        Label("分工模板", systemImage: "person.3")
                    }
                }
                .accessibilityIdentifier("newTask.teamPreset")
            }
            if let preset = draft.teamPreset {
                Text(preset.summary).font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityIdentifier("newTask.summary")
                if preset.flow == "competition", let command = preset.verificationCommand, !command.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("电脑验收命令", systemImage: "checklist").font(.subheadline.weight(.medium))
                        Text(verbatim: command).font(.footnote.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("newTask.verificationCommand")
                    }
                }
                ForEach(Array(preset.members.enumerated()), id: \.offset) { index, member in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                        Text(member).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("newTask.member.\(index)")
                    }
                    .font(.subheadline)
                }
            } else {
                NavigationLink {
                    recipientPicker
                } label: {
                    LabeledContent {
                        Text(recipients).lineLimit(2).multilineTextAlignment(.trailing)
                    } label: {
                        Label("成员", systemImage: "person.2")
                    }
                }
                .accessibilityIdentifier("newTask.recipients")
                if catalog.supportsOrchestration {
                    if draft.targets.count > 1 {
                        teamControls
                    } else if draft.targets.count == 1 {
                        collaboration
                    }
                } else if draft.requiresOrchestration {
                    Button("清除分工") { draft.clearOrchestration() }
                }
            }
        } footer: {
            if draft.teamPreset == nil {
                if draft.targets.count > 1 {
                    Text(draft.flow.explanation)
                } else if draft.targets.isEmpty {
                    Text("请选择智能体或 Bot，可多选。")
                } else if catalog.supportsOrchestration, let host = draft.targets.first {
                    Text(
                        draft.collaborators.isEmpty
                            ? "多选成员可分别对话。邀请助手时，主持人会在同一对话里汇总。"
                            : "\(catalog.name(host)) 主持。助手并行处理，由主持人汇总回复。")
                } else {
                    Text("添加成员即可并行派发。")
                }
            }
        }
    }

    @ViewBuilder private var teamControls: some View {
        Picker(selection: $draft.flow) {
            ForEach(ManualTaskFlow.allCases, id: \.self) { flow in
                Text(flow.title).tag(flow)
            }
        } label: {
            Label("协作流程", systemImage: "arrow.triangle.branch")
        }
        .accessibilityIdentifier("newTask.flow")
        NavigationLink {
            RoleEditor(catalog: catalog, draft: $draft)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Label("顺序与分工", systemImage: "list.number")
                Text(draft.flow.preview(catalog.compositionLabels(draft.targets)))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("newTask.roles")
    }

    private var collaboration: some View {
        Button {
            writing = false
            editingCollaboration = true
        } label: {
            LabeledContent {
                Text(
                    draft.collaborators.isEmpty
                        ? "邀请助手" : catalog.compositionLabels(draft.collaborators).joined(separator: "、")
                )
                .lineLimit(2).multilineTextAlignment(.trailing)
            } label: {
                Label("本轮协作", systemImage: "person.badge.plus")
            }
        }
        .accessibilityIdentifier("newTask.collaboration")
    }

    private var projectTitle: String {
        draft.pid == "scratch" || catalog.projects.contains(where: { $0.id == draft.pid })
            ? catalog.projectLabel(draft.pid) : "已移除"
    }

    private func openProjects() {
        chosenProject = nil
        resumeAfterProject = writing
        writing = false
        switchingProject = true
    }

    private func chooseProject(_ id: String) {
        writing = false
        selectProject(id)
    }

    private var projectPicker: some View {
        Button(action: openProjects) {
            LabeledContent {
                Text(verbatim: projectTitle).foregroundStyle(.tint).lineLimit(2).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption.bold())
            } label: {
                Label("项目", systemImage: draft.pid == "scratch" ? "bubble.left" : "folder").foregroundStyle(.primary)
            }
        }
        .accessibilityLabel("项目，\(projectTitle)")
        .accessibilityIdentifier("newTask.project")
    }

    private var recipients: String {
        if draft.targets.isEmpty { return "选择成员" }
        if draft.targets.count > 2 { return "\(draft.targets.count) 位成员" }
        return catalog.compositionLabels(draft.targets).joined(separator: "、")
    }

    private func submit() {
        guard canSend else { return }
        let checking = retry != nil
        let value = retry ?? draft.submission()
        let version = store.draftRevision(.task(draft.pid))
        let pairing = store.draftSession
        requestID = value.requestID
        writing = false
        failure = ""
        submitting = true
        Task {
            defer { submitting = false }
            do {
                if checking && store.pending != value { return }
                guard pairing == store.draftSession else { return }
                try await store.send(value, draftRevision: version)
                if visible && pairing == store.draftSession { dismiss() }
            } catch LinkFailure.rejected(let reason) {
                failure = "未受理 · " + reason
            } catch LinkFailure.storage where !checking {
                failure = "未发出 · " + LinkFailure.storage.localizedDescription
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

private struct TeamPresetPicker: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: TeamPreset?

    var body: some View {
        List {
            choice(nil)
            if let templates = store.catalog?.teamPresets, !templates.isEmpty {
                Section("电脑上的分工模板") {
                    ForEach(templates) { choice($0) }
                }
            }
        }
        .navigationTitle("分工模板")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func choice(_ preset: TeamPreset?) -> some View {
        let selected = selection?.reference == preset?.reference
        return Button {
            selection = preset
            dismiss()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(preset?.name ?? "手选成员")
                    if let preset {
                        Text(preset.summary).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("preset." + (preset?.id ?? "manual"))
    }
}

extension ProjectIndex {
    // Only use titles already present in the index. Looking up conversation details would mark them read.
    func taskProjects(query: String, pinned: Set<String>, order: ProjectOrder) -> [ProjectGroup] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return results(scope: .all, query: "", pinned: pinned, order: order).rows.map(\.project).filter { project in
            project.canCompose && words.allSatisfy {
                project.name.localizedStandardContains($0)
                    || project.latest?.displayTitle.localizedStandardContains($0) == true
            }
        }
    }
}

private struct TaskProjectPicker: View {
    let selection: String
    let choose: (String) -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("liny.projectOrder") private var order: ProjectOrder = .recent
    @State private var query = ""

    var body: some View {
        List {
            ListSearch(query: $query, prompt: "搜索项目或最近对话").listRowSeparator(.hidden)
            if store.catalog != nil {
                let rows = store.projectIndex.taskProjects(
                    query: query, pinned: store.pinnedProjects, order: order)
                if rows.isEmpty {
                    ContentUnavailableView.search(text: query).listRowSeparator(.hidden)
                }
                ForEach(rows) { project in
                    Button {
                        choose(project.id)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            ProjectSymbol(project: project)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: project.name).foregroundStyle(.primary)
                                if let latest = project.latest {
                                    Text(verbatim: latest.displayTitle).font(.footnote)
                                        .lineLimit(1).foregroundStyle(.secondary)
                                }
                            }
                            if store.newTaskDrafts[project.id] != nil {
                                Text("草稿").font(.caption).foregroundStyle(.tint)
                            }
                            if store.pinnedProjects.contains(project.id) {
                                Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                                    .accessibilityLabel("已置顶")
                            }
                            Spacer(minLength: 4)
                            if selection == project.id {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(project.id == selection ? .isSelected : [])
                    .accessibilityIdentifier("choose.project." + project.id)
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("选择项目")
        .navigationBarTitleDisplayMode(.inline)
    }
}

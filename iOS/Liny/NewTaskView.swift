import SwiftUI

struct NewTaskDraft {
    private(set) var pid: String
    var prompt = ""
    // Keep the preview and its revision together while the Mac refreshes the catalog.
    var teamPreset: TeamPreset?
    var targets: [Target]
    var flow = ManualTaskFlow.parallel
    var collaborators: [Target] = []
    // nil means an ordinary task. An empty command is an unfinished goal, never a silent downgrade.
    var goalCommand: String?
    var sessionRefs: [SessionReference] = []
    var auto: Bool
    var explicitModes: Set<String> = []
    private var inherited: (targets: [Target], auto: Bool)

    init(catalog: Catalog, projectID: String? = nil) {
        let current = catalog.sessions.first { $0.id == catalog.selected }
        let project = projectID ?? catalog.projects.first { $0.id == current?.pid }?.id ?? "scratch"
        let selected: Session?
        if let projectID, current?.pid != projectID {
            // Mac may put an older pinned conversation first.
            selected = catalog.sessions.lazy.filter { $0.pid == projectID }.max { $0.updated < $1.updated }
        } else {
            selected = current?.pid == project ? current : nil
        }
        pid = project
        auto = selected?.auto ?? true
        if let session = selected, session.botID.isEmpty,
            catalog.providers.contains(where: { $0.id == session.provider })
        {
            targets = [session.target]
            explicitModes.insert(session.target.id)
        } else if let bot = catalog.bots.first(where: { $0.id == selected?.botID }) {
            targets = [bot.target]
        } else if let first = catalog.providers.first(where: \.available) ?? catalog.providers.first {
            targets = [Target(provider: first.id, mode: first.mode(preferring: project == "scratch" ? "ask" : "agent"))]
        } else {
            targets = []
        }
        inherited = (targets, auto)
    }

    mutating func chooseProject(_ id: String, in catalog: Catalog) {
        guard id != pid else { return }
        let next = NewTaskDraft(catalog: catalog, projectID: id)
        // Replace defaults from the previous project, preserving the user's edits and parallel team.
        if auto == inherited.auto { auto = next.auto }
        if targets == inherited.targets && collaborators.isEmpty {
            targets = next.targets
            explicitModes = next.explicitModes
        } else {
            for index in targets.indices
            where targets[index].botID.isEmpty && !explicitModes.contains(targets[index].id) {
                targets[index].mode = id == "scratch" ? "ask" : "agent"
            }
        }
        pid = id
        inherited = next.inherited
    }

    mutating func chooseTargets(_ choices: [Target]) {
        explicitModes.formIntersection(choices.map(\.id))
        let previous = targets
        targets = choices
        guard let first = previous.first, explicitModes.contains(first.id) else { return }
        for index in targets.indices {
            let choice = targets[index]
            if choice.botID.isEmpty && !previous.contains(where: { $0.id == choice.id }) {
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
        collaborators = Target.crew(collaborators, detailed: false)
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
        if let issue = submission().workProblem(in: catalog) { return issue }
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
                pid: pid, sid: "", prompt: text, auto: false, targets: [], teamPreset: teamPreset.reference)
        }
        let merge = targets.count == 1 ? targets.first?.auto ?? auto : auto
        // Only the visible mode is submitted. Keep the other draft when switching back.
        let recipients = targets.count == 1 ? targets.map(\.configuration) : targets.map(\.assigned)
        var request = Submission(pid: pid, sid: "", prompt: text, auto: merge, targets: recipients)
        request.teamFlow = submittedFlow
        request.collaborators = invites
        request.goalCommand = goalCommand.map(GoalCommand.clean)
        request.sessionRefs = sessionRefs.isEmpty ? nil : sessionRefs.map(\.selection)
        return request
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
                TaskForm(catalog: catalog, projectID: projectID)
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
                Button(store.sending || store.pending != nil ? "关闭" : "取消") { dismiss() }
            }
        }
    }
}

private struct TaskForm: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    let catalog: Catalog
    @State private var draft: NewTaskDraft
    @State private var requestID: String?
    @State private var failure = ""
    @State private var submitting = false
    @State private var editingCollaboration = false
    @State private var pickingReference = false
    @FocusState private var writing: Bool

    init(catalog: Catalog, projectID: String?) {
        self.catalog = catalog
        _draft = State(initialValue: NewTaskDraft(catalog: catalog, projectID: projectID))
    }

    private var retry: Submission? {
        guard let pending = store.pending, pending.requestID == requestID else { return nil }
        return pending
    }

    private var canSend: Bool {
        if submitting || store.sending { return false }
        if store.pending != nil { return retry != nil }
        return draft.problem(in: catalog) == nil
            && !draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var notice: String {
        if submitting { return "" }
        if retry != nil { return "尚未收到电脑的回执。重试会核对原任务，避免重复派发。" }
        if store.pending != nil { return "另有任务等待回执，请关闭此页后重试。" }
        if !failure.isEmpty { return failure }
        if draft.teamPreset != nil || !draft.targets.isEmpty, let problem = draft.problem(in: catalog) {
            return problem
        }
        return store.issue
    }

    var body: some View {
        Form {
            Group {
                Section {
                    projectPicker
                    TextField("希望完成什么任务？", text: $draft.prompt, axis: .vertical)
                        .lineLimit(5...10)
                        .focused($writing)
                        .accessibilityLabel("任务内容")
                        .accessibilityIdentifier("newTask.prompt")
                    if catalog.supportsLiny2 || !draft.sessionRefs.isEmpty {
                        ReferenceRows(references: $draft.sessionRefs, canAdd: catalog.supportsLiny2) {
                            writing = false
                            pickingReference = true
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
                    Section { Button("清除目标、引用和成员依赖") { draft.clearWork() } }
                }
                assignments
                if draft.teamPreset == nil {
                    ForEach($draft.targets) { $target in
                        TargetOptions(catalog: catalog, target: $target, stage: draft.stage(for: target)) {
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
        .sheet(isPresented: $editingCollaboration) {
            if let host = draft.targets.first {
                NavigationStack {
                    CollaborationEditor(catalog: catalog, host: host, members: $draft.collaborators)
                }
            }
        }
        .sheet(isPresented: $pickingReference) {
            SessionReferencePicker(catalog: catalog, selection: draft.sessionRefs) { choices in
                draft.sessionRefs = choices
                if !choices.isEmpty, draft.prompt.hasSuffix("@") { draft.prompt.removeLast() }
            }
        }
        .onChange(of: draft.prompt) { old, new in
            failure = ""
            if catalog.supportsLiny2, writing, opensMention(from: old, to: new) {
                writing = false
                pickingReference = true
            }
        }
        .onChange(of: draft.goalCommand) { failure = "" }
        .onChange(of: draft.sessionRefs) { failure = "" }
        .onChange(of: draft.targets) { failure = "" }
        .onChange(of: draft.flow) { failure = "" }
        .onChange(of: draft.collaborators) { failure = "" }
        .onChange(of: draft.teamPreset) { failure = "" }
        .onChange(of: draft.pid) { failure = "" }
        .safeAreaInset(edge: .bottom) {
            if !notice.isEmpty {
                Label(notice, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.bar)
            }
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: submit) {
                    if submitting {
                        ProgressView().accessibilityLabel("正在发送")
                    } else if retry != nil {
                        Text("重试")
                    } else if draft.teamPreset == nil && draft.targets.count > 1 {
                        Text(draft.flow == .parallel ? "并行发送" : "开始协作")
                    } else {
                        Text("发送")
                    }
                }
                .accessibilityIdentifier("newTask.send")
                .disabled(!canSend)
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
                    RecipientPicker(
                        catalog: catalog,
                        selection: Binding(get: { draft.targets }, set: { draft.chooseTargets($0) }),
                        defaultMode: draft.pid == "scratch" ? "ask" : "agent")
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

    private var projectPicker: some View {
        NavigationLink {
            TaskProjectPicker(selection: draft.pid) { id in
                draft.chooseProject(id, in: store.catalog ?? catalog)
            }
        } label: {
            LabeledContent {
                Text(
                    draft.pid == "scratch" || catalog.projects.contains(where: { $0.id == draft.pid })
                        ? catalog.projectLabel(draft.pid) : "已移除"
                )
                .foregroundStyle(.tint).lineLimit(2).truncationMode(.middle)
            } label: {
                Label("项目", systemImage: draft.pid == "scratch" ? "bubble.left" : "folder")
            }
        }
        .accessibilityIdentifier("newTask.project")
    }

    private var recipients: String {
        if draft.targets.isEmpty { return "选择成员" }
        if draft.targets.count > 2 { return "\(draft.targets.count) 位成员" }
        return draft.targets.map(catalog.name).joined(separator: "、")
    }

    private func submit() {
        guard canSend else { return }
        let value = retry ?? draft.submission()
        requestID = value.requestID
        writing = false
        failure = ""
        submitting = true
        Task {
            defer { submitting = false }
            do {
                try await store.send(value)
                dismiss()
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

private struct TaskProjectPicker: View {
    let selection: String
    let choose: (String) -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @AppStorage("liny.projectOrder") private var order: ProjectOrder = .recent
    @State private var query = ""

    var body: some View {
        List {
            ListSearch(query: $query, prompt: "搜索项目").listRowSeparator(.hidden)
            if store.catalog != nil {
                let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
                let rows = store.projectIndex.results(
                    scope: .all, query: "", pinned: store.pinnedProjects, order: order
                ).rows.map(\.project).filter { project in
                    project.canCompose && words.allSatisfy { project.name.localizedStandardContains($0) }
                }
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
                            Text(project.name).foregroundStyle(.primary)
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

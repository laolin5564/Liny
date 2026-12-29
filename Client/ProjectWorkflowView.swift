import SwiftUI

struct ProjectWorkflowButton: View {
    @EnvironmentObject private var ws: Workspace
    let project: Project
    @State private var visible = false

    var body: some View {
        Button { visible = true } label: {
            Label("工作流", systemImage: "list.bullet.rectangle")
                .fixedSize().padding(.horizontal, 5).frame(height: 22)
        }
        .buttonStyle(HoverStyle()).help("管理项目工作流，在改动副本上验收")
        .accessibilityIdentifier("workflows.open")
        .sheet(isPresented: $visible) {
            ProjectWorkflowView(ws: ws, projectID: project.id, sid: ws.library.selected)
        }
    }
}

/// Keep the selected project and conversation fixed while the sheet is open.
struct ProjectWorkflowView: View {
    @ObservedObject var ws: Workspace
    let projectID: String
    let sid: String?
    @Environment(\.dismiss) private var dismiss
    @State private var list = ProjectWorkflowCatalog.Listing()
    @State private var selected: String?
    @State private var round: String?
    @State private var editing: ProjectWorkflow?
    @State private var issue: String?
    @State private var reload = 0
    @State private var loaded = false

    private var project: Project? { ws.project(projectID) }
    private var candidates: [(number: Int, turn: Turn)] {
        guard let sid, let project, ws.conversation(sid)?.pid == projectID else { return [] }
        return (ws.turns[sid] ?? []).enumerated().reversed().compactMap { index, turn in
            guard !turn.files.isEmpty, project.matchesFolder(turn.project),
                  turn.canVerify || turn.verifications?.isEmpty == false else { return nil }
            return (index + 1, turn)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            DividerLine()
            if let project {
                if let item = editing {
                    WorkflowEditor(item: item, creating: item.id.isEmpty, cancel: { editing = nil }) { value in
                        try project.workflows.save(value)
                        selected = value.id
                        editing = nil
                        refresh()
                    }
                } else {
                    HStack(spacing: 0) {
                        navigation(project).frame(width: 211).background(Ink.side)
                        DividerLine(vertical: true)
                        details(project).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            } else {
                ContentUnavailableView("项目已移除", systemImage: "folder.badge.questionmark")
            }
            if let issue {
                DividerLine()
                Text(issue).font(.callout).foregroundStyle(Ink.red).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12).textSelection(.enabled)
            }
        }
        .frame(minWidth: 704, idealWidth: 780, minHeight: 480, idealHeight: 580)
        .foregroundStyle(Ink.text).background(Ink.canvas).tint(Ink.accent)
        .environmentObject(ws)
        .task(id: reload) {
            guard let catalog = project?.workflows else { return }
            let fresh = await Task.detached { catalog.list() }.value
            guard !Task.isCancelled else { return }
            list = fresh
            if !fresh.items.contains(where: { $0.id == selected }) { selected = fresh.items.first?.id }
            loaded = true
        }
    }

    private func refresh() { issue = nil; reload += 1 }

    private var header: some View {
        HStack(spacing: 10) {
            Label("项目工作流", systemImage: "list.bullet.rectangle").font(.headline)
            Text(project?.name ?? "").foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
            Spacer()
            if editing == nil, let project {
                IconAction("folder", "在访达中打开 .liny/workflows") {
                    do { NSWorkspace.shared.open(try project.workflows.folder()) }
                    catch { issue = error.localizedDescription }
                }
                IconAction("arrow.clockwise", "刷新工作流") { refresh() }
                Button { issue = nil; editing = ProjectWorkflow() } label: {
                    Label("新建工作流", systemImage: "plus")
                }.buttonStyle(SoftStyle()).accessibilityIdentifier("workflows.new")
            }
            IconAction("xmark", "关闭工作流") { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(.horizontal, 18).padding(.vertical, 13)
    }

    private func navigation(_ project: Project) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                Text(".liny/workflows").font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Ink.muted).padding(.horizontal, 9).padding(.vertical, 6)
                ForEach(list.items) { flow in
                    let active = flow.trigger == .afterChanges && project.automaticWorkflows?[flow.id] == flow.digest
                    Button {
                        selected = flow.id
                        issue = nil
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: flow.name).lineLimit(2).fontWeight(.medium)
                            HStack(spacing: 5) {
                                Image(systemName: active ? "bolt.fill" : "play")
                                Text(active ? "自动运行" : "手动运行")
                            }.font(.caption).foregroundStyle(active ? Ink.accent : Ink.muted)
                        }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(selected == flow.id ? Ink.selection : .clear, in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("workflows.item.\(flow.id)")
                }
                ForEach(list.issues, id: \.self) { message in
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(Ink.amber).padding(8).textSelection(.enabled)
                }
            }.padding(10)
        }
    }

    @ViewBuilder private func details(_ project: Project) -> some View {
        if let item = list.items.first(where: { $0.id == selected }) {
            let rows = candidates
            let turn = rows.first(where: { $0.turn.id == round })?.turn ?? rows.first?.turn
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.name).font(.title3.weight(.semibold)).textSelection(.enabled)
                            Text(verbatim: item.id + ".json").font(.caption).foregroundStyle(Ink.muted)
                        }
                        Spacer()
                        Button("编辑") { issue = nil; editing = item }
                            .buttonStyle(SoftStyle()).accessibilityIdentifier("workflows.edit")
                    }
                    if !item.description.isEmpty { Text(verbatim: item.description).foregroundStyle(Ink.muted) }
                    Text(verbatim: item.command).font(.system(size: 12, design: .monospaced))
                        .lineSpacing(3).textSelection(.enabled)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 9))
                    if item.trigger == .afterChanges { automatic(item, project) }
                    DividerLine()
                    if let turn {
                        HStack {
                            Picker("验收对象", selection: Binding(get: { turn.id }, set: { round = $0 })) {
                                ForEach(rows, id: \.turn.id) { entry in
                                    Text("第 \(entry.number) 轮 · \(entry.turn.files.count) 个文件 · \(entry.turn.prompt.prefix(40))")
                                        .tag(entry.turn.id)
                                }
                            }.labelsHidden().frame(maxWidth: .infinity)
                            if let stop = turn.stopCheckRequest {
                                Button("停止验收") { ws.sendCheckRequests([stop]) }.buttonStyle(SoftStyle())
                            } else {
                                Button { run(item, turn) } label: {
                                    Label("运行", systemImage: "play.fill")
                                }.buttonStyle(SolidStyle()).disabled(!turn.canVerify)
                                    .accessibilityIdentifier("workflows.run")
                            }
                        }
                        Text("在所选轮次的独立副本上运行。结果不改变自动合并设置。")
                            .font(.callout).foregroundStyle(Ink.muted)
                        if turn.verifications?.isEmpty == false {
                            Text("本轮验收记录").font(.headline)
                            CheckHistory(turn: turn).frame(height: 203).id(turn.id)
                        }
                    } else {
                        Label("当前对话有文件改动后，可在这里选择轮次，单独运行验收。", systemImage: "doc.on.doc")
                            .font(.callout).foregroundStyle(Ink.muted)
                    }
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if loaded {
            ContentUnavailableView {
                Label("还没有可用的工作流", systemImage: "terminal")
            } description: {
                Text("新建一条验收命令，或将 JSON 文件放入项目的 .liny/workflows 目录后刷新。")
                    .frame(maxWidth: 308)
            } actions: {
                Button("新建工作流") { editing = ProjectWorkflow() }.buttonStyle(SolidStyle())
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func automatic(_ item: ProjectWorkflow, _ project: Project) -> some View {
        let pin = project.automaticWorkflows?[item.id]
        return VStack(alignment: .leading, spacing: 5) {
            Toggle("文件改动后自动运行", isOn: Binding(get: { pin == item.digest }, set: { enabled in
                do { try ws.setWorkflow(item, projectID: project.id, enabled: enabled); issue = nil }
                catch { issue = error.localizedDescription }
            }))
            .toggleStyle(.switch).controlSize(.small).accessibilityIdentifier("workflows.auto")
            if let pin, pin != item.digest {
                Text("命令已修改，重新打开开关即可使用新命令。").foregroundStyle(Ink.amber)
            }
            Text("对这个项目之后提交的普通编辑和开发任务生效。").font(.caption).foregroundStyle(Ink.muted)
        }
    }

    private func run(_ item: ProjectWorkflow, _ turn: Turn) {
        do { try ws.runWorkflow(item, turn: turn); issue = nil }
        catch { issue = error.localizedDescription }
    }
}

private struct WorkflowEditor: View {
    @State var item: ProjectWorkflow
    let creating: Bool
    let cancel: () -> Void
    let save: (ProjectWorkflow) throws -> Void
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(creating ? "新建工作流" : "编辑工作流").font(.title3.bold())
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("文件名")
                    TextField("例如 check，不含 .json", text: $item.id)
                        .disabled(!creating).accessibilityIdentifier("workflows.id")
                }
                GridRow {
                    Text("名称")
                    TextField("留空时使用文件名", text: $item.name).accessibilityIdentifier("workflows.name")
                }
                GridRow {
                    Text("说明")
                    TextField("选填", text: $item.description)
                }
                GridRow {
                    Text("触发方式")
                    Picker("触发方式", selection: $item.trigger) {
                        ForEach(ProjectWorkflow.Trigger.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 225)
                }
            }.textFieldStyle(.roundedBorder)
            Text("在本机副本中运行的命令").fontWeight(.medium)
            ActionEditor(text: $item.command, kind: .command)
                .accessibilityLabel("工作流命令").accessibilityIdentifier("workflows.command")
                .padding(8).frame(minHeight: 80).background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.rim))
            if let issue { Text(issue).foregroundStyle(Ink.red) }
            HStack {
                Text(item.trigger == .afterChanges ? "保存后可在列表中开启自动运行。" : "保存到 .liny/workflows 供项目复用。")
                    .font(.callout).foregroundStyle(Ink.muted)
                Spacer()
                Button("取消", action: cancel).buttonStyle(SoftStyle())
                Button("保存工作流") {
                    if creating { item.id = item.id.trimmed }
                    do { try save(item) } catch { issue = error.localizedDescription }
                }.buttonStyle(SolidStyle()).keyboardShortcut("s").accessibilityIdentifier("workflows.save")
            }
        }.padding(22)
    }
}

/// The per-turn shortcut uses the same resolver and command as the manager.
struct WorkflowCheckMenu: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    @State private var entries: [ProjectWorkflow] = []
    var body: some View {
        HStack(spacing: 0) {
            if turn.canVerify && !turn.files.isEmpty && !entries.isEmpty {
                Menu {
                    ForEach(entries) { item in
                        Button(item.name) {
                            do { try ws.runWorkflow(item, turn: turn) }
                            catch { ws.tell(error.localizedDescription) }
                        }.help(item.command)
                    }
                } label: { Label("运行工作流", systemImage: "play") }
                    .fixedSize().controlSize(.small)
            }
        }
        .task(id: turn.id) {
            guard let session = ws.conversation(turn.sid), let project = ws.project(session.pid),
                  project.matchesFolder(turn.project) else { return }
            let catalog = project.workflows
            let items = await Task.detached { catalog.list().items }.value
            if !Task.isCancelled { entries = items }
        }
    }
}

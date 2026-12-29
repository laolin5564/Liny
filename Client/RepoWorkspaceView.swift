import AppKit
import SwiftUI

@MainActor
private final class RepoWorkspaceViewModel: ObservableObject {
    @Published var catalog: RepoWorkspaceCatalog
    @Published var selectedWorkspaceID: String?
    @Published var selectedTaskID: String?
    @Published var inspections: [String: RepoInspection] = [:]
    @Published var searchHits: [CrossRepoSearchHit] = []
    @Published var busy = false
    @Published var notice = ""
    @Published var errorText = ""

    private let store: RepoWorkspaceStore

    init(store: RepoWorkspaceStore = RepoWorkspaceStore()) {
        self.store = store
        self.catalog = store.catalog
        self.selectedWorkspaceID = store.catalog.activeWorkspaceID ?? store.catalog.workspaces.first?.id
        self.selectedTaskID = currentWorkspace?.tasks.first?.id
    }

    var currentWorkspace: RepoWorkspace? {
        guard let id = selectedWorkspaceID else { return catalog.workspaces.first }
        return catalog.workspaces.first { $0.id == id }
    }

    var currentTask: MultiRepoTask? {
        guard let ws = currentWorkspace else { return nil }
        if let id = selectedTaskID, let match = ws.tasks.first(where: { $0.id == id }) {
            return match
        }
        return ws.tasks.first
    }

    func reload() {
        store.reload()
        catalog = store.catalog
        if selectedWorkspaceID == nil || currentWorkspace == nil {
            selectedWorkspaceID = catalog.activeWorkspaceID ?? catalog.workspaces.first?.id
        }
        syncSelectedTask()
    }

    func selectWorkspace(_ id: String) {
        selectedWorkspaceID = id
        try? store.setActiveWorkspace(id: id)
        catalog = store.catalog
        syncSelectedTask()
        errorText = ""
        refreshInspections()
    }

    func createWorkspace(name: String) {
        perform {
            let created = try self.store.createWorkspace(name: name)
            self.catalog = self.store.catalog
            self.selectedWorkspaceID = created.id
            self.selectedTaskID = nil
            self.notice = "已创建联合工作区「\(created.name)」"
        }
    }

    func renameWorkspace(id: String, name: String) {
        perform {
            let updated = try self.store.renameWorkspace(id: id, name: name)
            self.catalog = self.store.catalog
            self.notice = "已重命名为「\(updated.name)」"
        }
    }

    func deleteWorkspace(id: String) {
        perform {
            try self.store.deleteWorkspace(id: id)
            self.catalog = self.store.catalog
            self.selectedWorkspaceID = self.catalog.activeWorkspaceID ?? self.catalog.workspaces.first?.id
            self.syncSelectedTask()
            self.notice = "已删除联合工作区"
        }
    }

    func addRepository(directory: URL, alias: String? = nil, owner: String = "", testCommand: String = "") {
        guard let wsID = selectedWorkspaceID else { return }
        perform {
            let entry = try self.store.addRepository(
                to: wsID,
                directory: directory,
                alias: alias,
                owner: owner,
                testCommand: testCommand
            )
            self.catalog = self.store.catalog
            self.notice = "已加入仓库「\(entry.displayName)」"
            self.refreshInspections()
        }
    }

    func updateRepository(
        repoID: String,
        alias: String,
        branch: String,
        baseCommit: String,
        owner: String,
        testCommand: String
    ) {
        guard let wsID = selectedWorkspaceID else { return }
        perform {
            let entry = try self.store.updateRepository(
                in: wsID,
                repoID: repoID,
                alias: alias,
                branch: branch,
                baseCommit: baseCommit,
                owner: owner,
                testCommand: testCommand
            )
            self.catalog = self.store.catalog
            self.notice = "已更新仓库「\(entry.displayName)」设置"
        }
    }

    func refreshBaseline(repoID: String) {
        guard let wsID = selectedWorkspaceID else { return }
        perform {
            let entry = try self.store.refreshRepositoryBaseline(in: wsID, repoID: repoID)
            self.catalog = self.store.catalog
            self.notice = "已刷新「\(entry.displayName)」基线为 \(entry.shortBaseCommit.isEmpty ? "无提交" : entry.shortBaseCommit)"
            self.refreshInspections()
        }
    }

    func removeRepository(repoID: String) {
        guard let wsID = selectedWorkspaceID else { return }
        perform {
            try self.store.removeRepository(from: wsID, repoID: repoID)
            self.catalog = self.store.catalog
            self.notice = "已从联合工作区移除仓库"
        }
    }

    func refreshInspections() {
        guard let repos = currentWorkspace?.repos else {
            inspections = [:]
            return
        }
        let entries = repos
        Task.detached(priority: .userInitiated) {
            var map: [String: RepoInspection] = [:]
            for repo in entries {
                if let info = try? RepoWorkspaceGit.inspect(at: URL(fileURLWithPath: repo.identity.rootPath, isDirectory: true)) {
                    map[repo.id] = info
                }
            }
            let result = map
            await MainActor.run { [weak self] in
                self?.inspections = result
            }
        }
    }

    func search(query: String, repoIDs: Set<String>, includeContent: Bool) {
        guard let wsID = selectedWorkspaceID else {
            searchHits = []
            return
        }
        let storeURL = store.storeURL
        let filter: Set<String>? = repoIDs.isEmpty ? nil : repoIDs
        Task.detached(priority: .userInitiated) {
            let localStore = RepoWorkspaceStore(storeURL: storeURL)
            let hits = (try? localStore.searchFiles(
                in: wsID,
                query: query,
                repoIDs: filter,
                includeContent: includeContent
            )) ?? []
            await MainActor.run { [weak self] in
                self?.searchHits = hits
            }
        }
    }

    func createTask(title: String, prompt: String) {
        guard let wsID = selectedWorkspaceID else { return }
        perform {
            let task = try self.store.createTask(in: wsID, title: title, prompt: prompt)
            self.catalog = self.store.catalog
            self.selectedTaskID = task.id
            self.notice = "已创建联合任务「\(task.title)」"
        }
    }

    func runRepoTest(taskID: String, repoID: String, command: String? = nil) {
        guard let wsID = selectedWorkspaceID else { return }
        runAsyncTaskAction("正在运行单仓测试…") { storeURL in
            let local = RepoWorkspaceStore(storeURL: storeURL)
            let record = try local.runRepoTest(in: wsID, taskID: taskID, repoID: repoID, commandOverride: command)
            return "「\(record.repoAlias)」测试：\(record.test.status.title)"
        }
    }

    func refreshRepoDiff(taskID: String, repoID: String) {
        guard let wsID = selectedWorkspaceID else { return }
        runAsyncTaskAction("正在刷新差异…") { storeURL in
            let local = RepoWorkspaceStore(storeURL: storeURL)
            let record = try local.refreshRepoDiff(in: wsID, taskID: taskID, repoID: repoID)
            return "已刷新「\(record.repoAlias)」差异（\(record.diff.files.count) 个文件）"
        }
    }

    func writebackRepo(taskID: String, repoID: String) {
        guard let wsID = selectedWorkspaceID else { return }
        runAsyncTaskAction("正在执行单仓写回…") { storeURL in
            let local = RepoWorkspaceStore(storeURL: storeURL)
            let task = try local.writebackRepo(in: wsID, taskID: taskID, repoID: repoID)
            return "单仓写回已更新，任务整体状态：\(task.status.title)"
        }
    }

    func retryRepo(taskID: String, repoID: String) {
        guard let wsID = selectedWorkspaceID else { return }
        runAsyncTaskAction("正在执行单仓重试…") { storeURL in
            let local = RepoWorkspaceStore(storeURL: storeURL)
            let task = try local.retryRepo(in: wsID, taskID: taskID, repoID: repoID)
            return "单仓重试已完成，任务整体状态：\(task.status.title)"
        }
    }

    func rollbackRepo(taskID: String, repoID: String) {
        guard let wsID = selectedWorkspaceID else { return }
        runAsyncTaskAction("正在执行单仓撤回…") { storeURL in
            let local = RepoWorkspaceStore(storeURL: storeURL)
            let task = try local.rollbackRepo(in: wsID, taskID: taskID, repoID: repoID)
            return "单仓撤回已完成，任务整体状态：\(task.status.title)"
        }
    }

    private func syncSelectedTask() {
        guard let ws = currentWorkspace else {
            selectedTaskID = nil
            return
        }
        if let id = selectedTaskID, ws.tasks.contains(where: { $0.id == id }) { return }
        selectedTaskID = ws.tasks.first?.id
    }

    private func perform(_ block: () throws -> Void) {
        errorText = ""
        notice = ""
        do {
            try block()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func runAsyncTaskAction(_ label: String, work: @escaping @Sendable (URL) throws -> String) {
        guard !busy else { return }
        busy = true
        errorText = ""
        notice = label
        let storeURL = store.storeURL
        Task.detached(priority: .userInitiated) {
            do {
                let message = try work(storeURL)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.store.reload()
                    self.catalog = self.store.catalog
                    self.busy = false
                    self.notice = message
                    self.refreshInspections()
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.store.reload()
                    self.catalog = self.store.catalog
                    self.busy = false
                    self.notice = ""
                    self.errorText = error.localizedDescription
                }
            }
        }
    }
}

struct RepoWorkspaceView: View {
    private enum SectionTab: String, CaseIterable, Identifiable {
        case repos = "仓库成员"
        case search = "跨仓搜索"
        case tasks = "任务汇总"
        var id: Self { self }
    }

    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = RepoWorkspaceViewModel()

    @State private var activeTab: SectionTab = .repos
    @State private var showCreateWorkspace = false
    @State private var newWorkspaceName = ""
    @State private var renamingWorkspaceID: String?
    @State private var renameWorkspaceText = ""

    @State private var searchQuery = ""
    @State private var searchContent = false
    @State private var selectedSearchRepos: Set<String> = []

    @State private var showCreateTask = false
    @State private var newTaskTitle = ""
    @State private var newTaskPrompt = ""

    var body: some View {
        VStack(spacing: 0) {
            SheetTop(
                title: "多仓库联合工作区",
                subtitle: model.currentWorkspace.map { "\($0.name) · \($0.repos.count) 个本地仓库" } ?? "本地多仓"
            ) {
                dismiss()
            }
            if !model.errorText.isEmpty {
                banner(text: model.errorText, color: Ink.red, icon: "exclamationmark.triangle") {
                    model.errorText = ""
                }
            } else if !model.notice.isEmpty {
                banner(text: model.notice, color: Ink.accent, icon: "checkmark.circle") {
                    model.notice = ""
                }
            }
            HStack(spacing: 0) {
                sidebar
                    .frame(width: 224)
                    .background(Ink.side)
                DividerLine(vertical: true)
                detailArea
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 960, height: 640)
        .background(Ink.canvas)
        .foregroundStyle(Ink.text)
        .tint(Ink.accent)
        .onAppear {
            model.reload()
            model.refreshInspections()
        }
        .alert("新建联合工作区", isPresented: $showCreateWorkspace) {
            TextField("例如：订单系统全栈", text: $newWorkspaceName)
            Button("取消", role: .cancel) { newWorkspaceName = "" }
            Button("创建") {
                let name = newWorkspaceName
                newWorkspaceName = ""
                model.createWorkspace(name: name)
            }.disabled(newWorkspaceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("命名后即可加入多个本地 Git 仓库，并按仓记录分支、基线提交和负责人。")
        }
        .alert("重命名联合工作区", isPresented: Binding(
            get: { renamingWorkspaceID != nil },
            set: { if !$0 { renamingWorkspaceID = nil } }
        )) {
            TextField("联合工作区名称", text: $renameWorkspaceText)
            Button("取消", role: .cancel) { renamingWorkspaceID = nil }
            Button("保存") {
                if let id = renamingWorkspaceID {
                    model.renameWorkspace(id: id, name: renameWorkspaceText)
                }
                renamingWorkspaceID = nil
            }.disabled(renameWorkspaceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .sheet(isPresented: $showCreateTask) {
            VStack(alignment: .leading, spacing: 14) {
                Text("新建多仓联合任务").font(.system(size: 16, weight: .semibold))
                TextField("任务标题（例如：登录接口联调）", text: $newTaskTitle)
                    .textFieldStyle(.roundedBorder)
                TextField("任务说明或验收要求（可选）", text: $newTaskPrompt, axis: .vertical)
                    .lineLimit(2...5)
                    .textFieldStyle(.roundedBorder)
                Text("将按当前联合工作区登记的各仓身份、分支、基线提交和负责人创建汇总记录。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                HStack {
                    Spacer()
                    Button("取消") { showCreateTask = false }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                    Button("创建任务") {
                        let title = newTaskTitle
                        let prompt = newTaskPrompt
                        newTaskTitle = ""
                        newTaskPrompt = ""
                        showCreateTask = false
                        model.createTask(title: title, prompt: prompt)
                    }.buttonStyle(SolidStyle()).keyboardShortcut(.defaultAction)
                        .disabled(newTaskTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(22).frame(width: 440)
        }
    }

    private func banner(text: String, color: Color, icon: String, clear: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            Text(verbatim: text).lineLimit(2).textSelection(.enabled)
            Spacer(minLength: 0)
            IconAction("xmark", "关闭提示", size: 11, length: 22, action: clear)
        }
        .font(.system(size: 12))
        .foregroundStyle(color)
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(color.opacity(0.08))
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("联合工作区").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.muted)
                Spacer()
                Button {
                    newWorkspaceName = ""
                    showCreateWorkspace = true
                } label: {
                    Label("新建", systemImage: "plus")
                }.buttonStyle(SoftStyle()).controlSize(.small)
            }.padding(.horizontal, 12).padding(.vertical, 10)
            DividerLine()
            if model.catalog.workspaces.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("尚未创建联合工作区").font(.system(size: 13, weight: .medium))
                    Text("旧资料没有联合工作区时，继续按原单仓项目打开。")
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(model.catalog.workspaces) { item in
                            let selected = item.id == model.selectedWorkspaceID
                            Button {
                                model.selectWorkspace(item.id)
                                selectedSearchRepos.removeAll()
                                if activeTab == .search { triggerSearch() }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "square.stack.3d.up")
                                        .foregroundStyle(selected ? Ink.accent : Ink.muted)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: item.name)
                                            .font(.system(size: 13, weight: selected ? .semibold : .medium))
                                            .lineLimit(1).truncationMode(.middle)
                                        Text("\(item.repos.count) 仓 · \(item.tasks.count) 个任务")
                                            .font(.system(size: 11)).foregroundStyle(Ink.muted)
                                    }
                                    Spacer(minLength: 0)
                                }.padding(.horizontal, 9).padding(.vertical, 7)
                            }
                            .buttonStyle(HoverStyle(chosen: selected))
                            .contextMenu {
                                Button("重命名…") {
                                    renamingWorkspaceID = item.id
                                    renameWorkspaceText = item.name
                                }
                                Divider()
                                Button("删除联合工作区", role: .destructive) {
                                    model.deleteWorkspace(id: item.id)
                                }
                            }
                        }
                    }.padding(8)
                }
            }
        }
    }

    // MARK: Detail Area

    @ViewBuilder
    private var detailArea: some View {
        if let workspace = model.currentWorkspace {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Picker("视图", selection: $activeTab) {
                        ForEach(SectionTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                    Spacer()
                    if model.busy { Waiting(size: 12) }
                    Text("身份依据：规范化根路径 + Git 目录")
                        .font(.system(size: 11)).foregroundStyle(Ink.hint)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                DividerLine()

                switch activeTab {
                case .repos:
                    reposTab(workspace)
                case .search:
                    searchTab(workspace)
                case .tasks:
                    tasksTab(workspace)
                }
            }
        } else {
            ContentUnavailableView {
                Label("创建多仓库联合工作区", systemImage: "square.stack.3d.up")
            } description: {
                Text("把前端、服务端等本地 Git 仓库加入同一个联合工作区，按仓追踪分支、基线提交、负责人与任务交付。未配置时原有项目仍按单仓打开。")
            } actions: {
                Button("新建联合工作区") {
                    newWorkspaceName = ""
                    showCreateWorkspace = true
                }.buttonStyle(SolidStyle())
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Tab 1 - Repositories

    private func reposTab(_ workspace: RepoWorkspace) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    chooseLocalRepositories()
                } label: {
                    Label("加入本地仓库…", systemImage: "folder.badge.plus")
                }.buttonStyle(SolidStyle())

                let knownProjects = ws.library.projects.filter { !$0.hidden && $0.path != Identity.chat.path }
                if !knownProjects.isEmpty {
                    Menu {
                        ForEach(knownProjects) { project in
                            Button(project.name + "  ·  " + project.path) {
                                model.addRepository(directory: project.url)
                            }
                        }
                    } label: {
                        Label("从已打开项目加入", systemImage: "plus.square.on.folder")
                    }.menuStyle(.borderedButton)
                }

                Spacer()
                Button {
                    model.refreshInspections()
                } label: {
                    Label("刷新仓库状态", systemImage: "arrow.clockwise")
                }.buttonStyle(SoftStyle())
            }.padding(.horizontal, 18).padding(.vertical, 11)
            DividerLine()

            if workspace.repos.isEmpty {
                ContentUnavailableView {
                    Label("尚未加入本地仓库", systemImage: "folder")
                } description: {
                    Text("点击「加入本地仓库…」选择前端、服务端等 Git 目录。仓库身份按规范化根路径与 Git 目录绑定，不依赖分支名。")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(workspace.repos) { repo in
                            RepoMemberCard(
                                repo: repo,
                                inspection: model.inspections[repo.id],
                                onSave: { alias, branch, baseCommit, owner, testCmd in
                                    model.updateRepository(
                                        repoID: repo.id,
                                        alias: alias,
                                        branch: branch,
                                        baseCommit: baseCommit,
                                        owner: owner,
                                        testCommand: testCmd
                                    )
                                },
                                onRefreshBaseline: { model.refreshBaseline(repoID: repo.id) },
                                onOpenSingleRepo: {
                                    ws.openProject(URL(fileURLWithPath: repo.identity.rootPath, isDirectory: true))
                                    dismiss()
                                },
                                onReveal: {
                                    ws.reveal(URL(fileURLWithPath: repo.identity.rootPath, isDirectory: true))
                                },
                                onRemove: { model.removeRepository(repoID: repo.id) }
                            )
                        }
                    }.padding(16)
                }
            }
        }
    }

    private func chooseLocalRepositories() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "加入联合工作区"
        if panel.runModal() == .OK {
            for url in panel.urls {
                model.addRepository(directory: url)
            }
        }
    }

    // MARK: Tab 2 - Cross-Repo Search

    private func searchTab(_ workspace: RepoWorkspace) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                        TextField("跨仓搜索文件名、路径或内容（可加 :行号）", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .onSubmit { triggerSearch() }
                        if !searchQuery.isEmpty {
                            IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 20) {
                                searchQuery = ""
                                triggerSearch()
                            }
                        }
                    }
                    .padding(.horizontal, 9).frame(height: 31)
                    .background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.rim))

                    Toggle("搜索内容", isOn: $searchContent)
                        .toggleStyle(.checkbox)
                        .onChange(of: searchContent) { _, _ in triggerSearch() }

                    Button("搜索") { triggerSearch() }
                        .buttonStyle(SolidStyle())
                }

                if !workspace.repos.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            repoFilterChip(title: "全部仓库 (\(workspace.repos.count))", selected: selectedSearchRepos.isEmpty) {
                                selectedSearchRepos.removeAll()
                                triggerSearch()
                            }
                            ForEach(workspace.repos) { repo in
                                let chosen = selectedSearchRepos.contains(repo.id)
                                repoFilterChip(title: repo.displayName, selected: chosen) {
                                    if chosen { selectedSearchRepos.remove(repo.id) }
                                    else { selectedSearchRepos.insert(repo.id) }
                                    triggerSearch()
                                }
                            }
                        }
                    }
                }
            }.padding(.horizontal, 18).padding(.vertical, 11)
            DividerLine()

            if workspace.repos.isEmpty {
                ContentUnavailableView("请先在「仓库成员」中加入本地仓库", systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.searchHits.isEmpty {
                ContentUnavailableView {
                    Label(searchQuery.isEmpty ? "输入关键词开始跨仓搜索" : "没有找到匹配结果", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text("前后端同名文件会附带仓库标识、分支与负责人，避免误认归属。")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(model.searchHits) { hit in
                            searchHitRow(hit)
                        }
                    }.padding(14)
                }
            }
        }
        .onAppear { triggerSearch() }
        .onChange(of: searchQuery) { _, _ in triggerSearch() }
    }

    private func triggerSearch() {
        model.search(query: searchQuery, repoIDs: selectedSearchRepos, includeContent: searchContent)
    }

    private func repoFilterChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: .medium))
                .padding(.horizontal, 9).padding(.vertical, 4)
                .foregroundStyle(selected ? Color.white : Ink.text)
                .background(selected ? Ink.accent : Ink.flat, in: Capsule())
        }.buttonStyle(.plain)
    }

    private func searchHitRow(_ hit: CrossRepoSearchHit) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").foregroundStyle(Ink.muted).frame(width: 16)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: hit.repoAlias)
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Ink.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(Ink.accent)
                    Text(verbatim: hit.relativePath)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    if let line = hit.matchLine {
                        Text(":\(line)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.muted)
                    }
                    if hit.hasDuplicateName {
                        Text("同名文件")
                            .font(.system(size: 10.5, weight: .medium))
                            .padding(.horizontal, 6).padding(.vertical, 1.5)
                            .background(Ink.amber.opacity(0.15), in: Capsule())
                            .foregroundStyle(Ink.amber)
                            .help("工作区内多个仓库存在同名文件，已按仓库标识区分")
                    }
                }
                HStack(spacing: 10) {
                    Text("分支：\(hit.repoBranch.isEmpty ? "未知" : hit.repoBranch)")
                    if !hit.repoOwner.isEmpty { Text("负责人：\(hit.repoOwner)") }
                    Text(verbatim: hit.repoIdentity.rootPath).lineLimit(1).truncationMode(.middle)
                }.font(.system(size: 11)).foregroundStyle(Ink.muted)
                if let snippet = hit.snippet, !snippet.isEmpty {
                    Text(verbatim: snippet)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Ink.text)
                        .lineLimit(2)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
            IconAction("doc.on.doc", "复制完整路径") { ws.copy(hit.absolutePath) }
            IconAction("folder", "在 Finder 中显示") { ws.reveal(URL(fileURLWithPath: hit.absolutePath)) }
            Button("编辑") {
                var info: [AnyHashable: Any] = [:]
                if let line = hit.matchLine { info["line"] = line }
                NotificationCenter.default.post(
                    name: .linyOpenEditor,
                    object: URL(fileURLWithPath: hit.absolutePath),
                    userInfo: info
                )
                dismiss()
            }.buttonStyle(SoftStyle())
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Ink.flat.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: Tab 3 - Task Summary

    private func tasksTab(_ workspace: RepoWorkspace) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if !workspace.tasks.isEmpty {
                    Picker("任务", selection: Binding(
                        get: { model.currentTask?.id ?? "" },
                        set: { model.selectedTaskID = $0 }
                    )) {
                        ForEach(workspace.tasks) { task in
                            Text("\(task.title) · \(task.status.title)").tag(task.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 340)
                }
                Spacer()
                Button {
                    newTaskTitle = ""
                    newTaskPrompt = ""
                    showCreateTask = true
                } label: {
                    Label("新建联合任务", systemImage: "plus")
                }.buttonStyle(SolidStyle()).disabled(workspace.repos.isEmpty)
            }.padding(.horizontal, 18).padding(.vertical, 10)
            DividerLine()

            if let task = model.currentTask {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        taskHeader(task)
                        ForEach(task.records) { record in
                            RepoTaskRecordCard(
                                record: record,
                                busy: model.busy,
                                onRunTest: { model.runRepoTest(taskID: task.id, repoID: record.repoID) },
                                onRefreshDiff: { model.refreshRepoDiff(taskID: task.id, repoID: record.repoID) },
                                onWriteback: { model.writebackRepo(taskID: task.id, repoID: record.repoID) },
                                onRetry: { model.retryRepo(taskID: task.id, repoID: record.repoID) },
                                onRollback: { model.rollbackRepo(taskID: task.id, repoID: record.repoID) }
                            )
                        }
                    }.padding(16)
                }
            } else {
                ContentUnavailableView {
                    Label("暂无联合任务汇总", systemImage: "checklist")
                } description: {
                    Text("创建联合任务后，可逐仓查看测试、差异、写回与撤回；单仓失败时整体显示「部分完成」，并支持单仓重试和单仓撤回。")
                } actions: {
                    if !workspace.repos.isEmpty {
                        Button("新建联合任务") { showCreateTask = true }.buttonStyle(SolidStyle())
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func taskHeader(_ task: MultiRepoTask) -> some View {
        let applied = task.records.filter { $0.state == .applied }.count
        let failed = task.records.filter { $0.state == .failed }.count
        let reverted = task.records.filter { $0.state == .reverted }.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(verbatim: task.title).font(.system(size: 16, weight: .semibold))
                statusPill(task.status.title, color: taskStatusColor(task.status))
                Spacer()
                Text("共 \(task.records.count) 仓 · 已写回 \(applied) · 失败 \(failed) · 已撤回 \(reverted)")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).monospacedDigit()
            }
            if !task.prompt.isEmpty {
                Text(verbatim: task.prompt).font(.system(size: 12.5)).foregroundStyle(Ink.muted)
            }
            if task.status == .partialCompleted {
                Text("部分仓库未完成：其余仓库的交付和各自未提交改动已保留，可对单个仓库执行「单仓重试」或「单仓撤回」。")
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
            }
        }
        .padding(14)
        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 10))
    }

    private func taskStatusColor(_ status: MultiRepoTaskStatus) -> Color {
        switch status {
        case .completed: return Ink.green
        case .partialCompleted: return Ink.amber
        case .failed: return Ink.red
        case .running: return Ink.accent
        case .pending, .reverted: return Ink.muted
        }
    }
}

private func statusPill(_ title: String, color: Color) -> some View {
    HStack(spacing: 5) {
        StatusDot(color: color, size: 6)
        Text(verbatim: title).font(.system(size: 11.5, weight: .semibold))
    }
    .foregroundStyle(color)
    .padding(.horizontal, 8).padding(.vertical, 3)
    .background(color.opacity(0.12), in: Capsule())
}

// MARK: - Repo Member Card

private struct RepoMemberCard: View {
    let repo: WorkspaceRepoEntry
    let inspection: RepoInspection?
    let onSave: (String, String, String, String, String) -> Void
    let onRefreshBaseline: () -> Void
    let onOpenSingleRepo: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    @State private var alias: String
    @State private var branch: String
    @State private var baseCommit: String
    @State private var owner: String
    @State private var testCommand: String
    @State private var showIdentity = false

    init(
        repo: WorkspaceRepoEntry,
        inspection: RepoInspection?,
        onSave: @escaping (String, String, String, String, String) -> Void,
        onRefreshBaseline: @escaping () -> Void,
        onOpenSingleRepo: @escaping () -> Void,
        onReveal: @escaping () -> Void,
        onRemove: @escaping () -> Void
    ) {
        self.repo = repo
        self.inspection = inspection
        self.onSave = onSave
        self.onRefreshBaseline = onRefreshBaseline
        self.onOpenSingleRepo = onOpenSingleRepo
        self.onReveal = onReveal
        self.onRemove = onRemove
        _alias = State(initialValue: repo.alias)
        _branch = State(initialValue: repo.branch)
        _baseCommit = State(initialValue: repo.baseCommit)
        _owner = State(initialValue: repo.owner)
        _testCommand = State(initialValue: repo.testCommand)
    }

    private var hasEdits: Bool {
        alias != repo.alias || branch != repo.branch || baseCommit != repo.baseCommit
            || owner != repo.owner || testCommand != repo.testCommand
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(Ink.accent)
                Text(verbatim: repo.displayName).font(.system(size: 14, weight: .semibold))
                if let info = inspection {
                    if info.isDirty {
                        statusPill("未提交改动 \(info.uncommittedPaths.count) 项", color: Ink.amber)
                    } else {
                        statusPill("工作树干净", color: Ink.green)
                    }
                    if info.branch != repo.branch && !repo.branch.isEmpty {
                        statusPill("当前分支 \(info.branch)", color: Ink.red)
                    }
                }
                Spacer()
                Button("单仓打开", action: onOpenSingleRepo).buttonStyle(SoftStyle())
                IconAction("folder", "在 Finder 中显示", action: onReveal)
                IconAction("trash", "从联合工作区移除", action: onRemove)
            }

            HStack(spacing: 10) {
                field("仓库别名", text: $alias, placeholder: "例如 frontend")
                field("负责人", text: $owner, placeholder: "例如 前端/Gemini")
                VStack(alignment: .leading, spacing: 3) {
                    Text("分支").font(.system(size: 11)).foregroundStyle(Ink.muted)
                    HStack(spacing: 4) {
                        TextField("分支名", text: $branch).textFieldStyle(.roundedBorder)
                        if let branches = inspection?.branches, !branches.isEmpty {
                            Menu {
                                ForEach(branches, id: \.self) { b in
                                    Button(b) { branch = b }
                                }
                            } label: {
                                Image(systemName: "chevron.down.circle")
                            }.menuStyle(.borderlessButton).fixedSize().help("选择本地分支")
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("基线提交").font(.system(size: 11)).foregroundStyle(Ink.muted)
                    HStack(spacing: 6) {
                        TextField("HEAD 提交哈希", text: $baseCommit)
                            .font(.system(size: 12, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                        Button("刷新基线", action: onRefreshBaseline).buttonStyle(SoftStyle())
                    }
                }
                field("测试命令", text: $testCommand, placeholder: "例如 npm test 或 swift test")
            }

            HStack(spacing: 10) {
                Button {
                    showIdentity.toggle()
                } label: {
                    Label(showIdentity ? "隐藏仓库身份" : "查看仓库身份（根路径 + Git 目录）", systemImage: showIdentity ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                }.buttonStyle(.plain)
                Spacer()
                if hasEdits {
                    Button("保存仓配置") {
                        onSave(alias, branch, baseCommit, owner, testCommand)
                    }.buttonStyle(SolidStyle())
                }
            }

            if showIdentity {
                VStack(alignment: .leading, spacing: 4) {
                    Text("规范化根路径：\(repo.identity.rootPath)")
                    Text("规范化 Git 目录：\(repo.identity.gitDir)")
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Ink.muted)
                .textSelection(.enabled)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Ink.input, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(13)
        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: repo) { _, updated in
            alias = updated.alias
            branch = updated.branch
            baseCommit = updated.baseCommit
            owner = updated.owner
            testCommand = updated.testCommand
        }
    }

    private func field(_ label: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.system(size: 11)).foregroundStyle(Ink.muted)
            TextField(placeholder, text: text).textFieldStyle(.roundedBorder)
        }
    }
}

// MARK: - Per-Repo Task Record Card

private struct RepoTaskRecordCard: View {
    let record: RepoTaskRecord
    let busy: Bool
    let onRunTest: () -> Void
    let onRefreshDiff: () -> Void
    let onWriteback: () -> Void
    let onRetry: () -> Void
    let onRollback: () -> Void

    @State private var showDiff = false
    @State private var showTestLog = false

    private var stateColor: Color {
        switch record.state {
        case .applied: return Ink.green
        case .failed: return Ink.red
        case .running: return Ink.accent
        case .staged: return Ink.amber
        case .pending, .reverted: return Ink.muted
        }
    }

    private var testColor: Color {
        switch record.test.status {
        case .passed: return Ink.green
        case .failed: return Ink.red
        case .running: return Ink.accent
        case .notRun: return Ink.muted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(verbatim: record.repoAlias).font(.system(size: 14, weight: .semibold))
                statusPill(record.state.title, color: stateColor)
                Text("分支 \(record.branch.isEmpty ? "-" : record.branch)")
                    .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                if !record.shortBaseCommit.isEmpty {
                    Text("基线 \(record.shortBaseCommit)")
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.hint)
                }
                if !record.owner.isEmpty {
                    Text("负责人：\(record.owner)").font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                }
                Spacer()
                if record.attemptCount > 0 {
                    Text("第 \(record.attemptCount) 次").font(.system(size: 11)).foregroundStyle(Ink.hint)
                }
            }

            HStack(spacing: 14) {
                HStack(spacing: 5) {
                    Text("测试：").foregroundStyle(Ink.muted)
                    Text(record.test.status.title).foregroundStyle(testColor).fontWeight(.medium)
                    if let code = record.test.exitCode {
                        Text("(退出码 \(code))").foregroundStyle(Ink.hint).monospacedDigit()
                    }
                }
                HStack(spacing: 5) {
                    Text("差异：").foregroundStyle(Ink.muted)
                    if record.diff.isEmpty {
                        Text("无差异").foregroundStyle(Ink.hint)
                    } else {
                        Text("\(record.diff.files.count) 文件")
                        ChangeCount(plus: record.diff.totalPlus, minus: record.diff.totalMinus)
                    }
                }
                HStack(spacing: 5) {
                    Text("写回：").foregroundStyle(Ink.muted)
                    Text(verbatim: record.writebackState).fontWeight(.medium)
                }
                if !record.preservedUncommittedPaths.isEmpty {
                    Text("已保留未提交改动 \(record.preservedUncommittedPaths.count) 项")
                        .font(.system(size: 11))
                        .foregroundStyle(Ink.amber)
                        .help(record.preservedUncommittedPaths.joined(separator: "\n"))
                }
                Spacer()
            }.font(.system(size: 12))

            if !record.errorMessage.isEmpty {
                Text(verbatim: record.errorMessage)
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.red)
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Ink.red.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 8) {
                Button("运行测试", action: onRunTest).buttonStyle(SoftStyle()).disabled(busy)
                Button("刷新差异", action: onRefreshDiff).buttonStyle(SoftStyle()).disabled(busy)
                if !record.diff.isEmpty {
                    Button(showDiff ? "收起差异" : "查看差异") { showDiff.toggle() }.buttonStyle(SoftStyle())
                }
                if !record.test.output.isEmpty {
                    Button(showTestLog ? "收起日志" : "测试日志") { showTestLog.toggle() }.buttonStyle(SoftStyle())
                }
                if !record.deliveredFiles.isEmpty && record.state != .applied {
                    Button("写回", action: onWriteback).buttonStyle(SoftStyle()).disabled(busy)
                }
                Spacer()
                if record.state == .failed {
                    Button("单仓重试", action: onRetry).buttonStyle(SolidStyle()).disabled(busy)
                } else {
                    Button("单仓重试", action: onRetry).buttonStyle(SoftStyle()).disabled(busy)
                }
                Button("单仓撤回", action: onRollback)
                    .buttonStyle(SoftStyle())
                    .disabled(busy || !record.canRollback)
            }

            if showDiff && !record.diff.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(record.diff.files) { file in
                        HStack {
                            Text(verbatim: file.path).font(.system(size: 11.5, design: .monospaced))
                            Spacer()
                            Text(file.kind).font(.system(size: 11)).foregroundStyle(Ink.muted)
                            ChangeCount(plus: file.plus, minus: file.minus)
                        }
                    }
                    if !record.diff.patch.isEmpty {
                        ScrollView(.horizontal) {
                            Text(verbatim: record.diff.patch)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 160)
                        .padding(8)
                        .background(Ink.input, in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(10)
                .background(Ink.canvas, in: RoundedRectangle(cornerRadius: 8))
            }

            if showTestLog && !record.test.output.isEmpty {
                ScrollView {
                    Text(verbatim: record.test.output)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .padding(8)
                .background(Ink.input, in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .padding(13)
        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 10))
    }
}

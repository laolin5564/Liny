import AppKit
import SwiftUI

struct WorktreesView: View {
    private enum Field: Hashable { case search, branch }

    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?
    @State private var project: URL?
    @State private var openedRoot: String?
    @State private var repo: GitWorktrees?
    @State private var results: GitWorktrees.SearchResult?
    @State private var selectedPath: String?
    @State private var adding = true
    @State private var branch = ""
    @State private var existing = ""
    @State private var base = "HEAD"
    @State private var newBranch = true
    @State private var parent: URL?
    @State private var loading = false
    @State private var creating = false
    @State private var issue = ""

    private var name: String { newBranch ? branch.trimmed : existing }

    var body: some View {
        VStack(spacing: 0) {
            SheetTop(title: "Git 工作树", subtitle: repo?.root.lastPathComponent ?? project?.lastPathComponent ?? "") {
                dismiss()
            }.lineLimit(1).truncationMode(.middle).disabled(creating)
            if let repo, let results {
                browser(repo, results)
                if !issue.isEmpty { errorBar }
                DividerLine()
                form(repo).disabled(creating)
            } else if loading || issue.isEmpty {
                ProgressView("正在读取本地分支…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("无法读取工作树", systemImage: "arrow.triangle.branch")
                } description: {
                    Text(issue).textSelection(.enabled)
                } actions: {
                    Button("重新读取") { Task { await load() } }.buttonStyle(SoftStyle()).keyboardShortcut("r")
                }
            }
        }.frame(width: 710, height: 530).background(Ink.canvas).foregroundStyle(Ink.text)
            .tint(Ink.accent).interactiveDismissDisabled(creating)
            .task { await load() }
    }

    // A field edit updates the displayed rows and Return target together. Editing the
    // creation form or moving focus should never rescan the worktrees.
    private func updateSearch(_ query: String) {
        guard let repo, query != results?.query else { return }
        selectedPath = nil
        results = repo.search(query)
    }

    // Return only opens an explicit choice or a unique filtered result.
    private func moveSelection(_ key: KeyPress) -> KeyPress.Result {
        guard !creating, !loading, let rows = results?.rows, !rows.isEmpty,
            key.modifiers.intersection([.shift, .command, .option, .control]).isEmpty,
            (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
        else { return .ignored }
        let step = key.key == .downArrow ? 1 : -1
        var index =
            selectedPath.flatMap { path in rows.firstIndex { $0.path == path } }
            ?? (step > 0 ? -1 : rows.count)
        for _ in rows.indices {
            index = (index + step + rows.count) % rows.count
            if canOpen(rows[index]) {
                selectedPath = rows[index].path
                return .handled
            }
        }
        return .ignored
    }

    private func browser(_ repo: GitWorktrees, _ result: GitWorktrees.SearchResult) -> some View {
        let rows = result.rows
        let searching = result.isFiltering
        let target = focus == .search ? (selectedPath ?? result.singleMatch?.path) : nil
        let query = Binding(get: { results?.query ?? "" }, set: updateSearch)
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 7) {
                    Button {
                        focus = .search
                    } label: {
                        Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted).frame(width: 20, height: 24)
                    }.buttonStyle(.plain).keyboardShortcut("f").help("搜索工作树  ⌘F")
                        .accessibilityLabel("搜索工作树")
                    TextField("搜索分支、路径或提交编号", text: query)
                        .textFieldStyle(.plain).focused($focus, equals: .search)
                        .accessibilityIdentifier("worktrees.search")
                        .accessibilityHint("上下键选择工作树，回车打开")
                        .onKeyPress(keys: [.upArrow, .downArrow], action: moveSelection)
                        .onSubmit {
                            guard let result = results, !creating, !loading else { return }
                            let choice = selectedPath.flatMap { path in result.rows.first { $0.path == path } }
                            guard let item = choice ?? result.singleMatch, canOpen(item) else { return }
                            open(URL(fileURLWithPath: item.path, isDirectory: true))
                        }
                    if !result.query.isEmpty {
                        IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 20) { clearSearch() }
                    }
                }.padding(.horizontal, 8).frame(height: 31)
                    .background(Ink.input, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(focus == .search ? Ink.accent : Ink.rim))
                Text(searching ? "匹配 \(rows.count) / \(repo.trees.count)" : "\(rows.count) 个工作树")
                    .font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.muted).fixedSize()
                Button {
                    Task { await load() }
                } label: {
                    Group {
                        if loading { Waiting() } else { Image(systemName: "arrow.clockwise") }
                    }.frame(width: 28, height: 28)
                }.buttonStyle(HoverStyle()).keyboardShortcut("r").disabled(loading || creating)
                    .accessibilityLabel("刷新工作树和本地分支").help("刷新工作树和本地分支  ⌘R")
            }.padding(.horizontal, 21).frame(height: 52)

            if rows.isEmpty {
                VStack(spacing: 10) {
                    if searching {
                        Label("没有匹配的工作树", systemImage: "magnifyingglass").foregroundStyle(Ink.muted)
                        Button("清空搜索") { clearSearch() }.buttonStyle(SoftStyle())
                    } else {
                        Label("暂无工作树", systemImage: "arrow.triangle.branch").foregroundStyle(Ink.muted)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(rows) { item in
                                row(
                                    item, current: item.path == repo.root.path && ws.currentProject?.url == project,
                                    selected: target == item.path
                                )
                            }
                        }.padding(.horizontal, 14).padding(.bottom, 10)
                    }.onChange(of: result.query) { _, _ in
                        if let first = rows.first { proxy.scrollTo(first.id, anchor: .top) }
                    }.onChange(of: target) { _, path in
                        if let path { proxy.scrollTo(path) }
                    }
                }
            }
        }
    }

    private func clearSearch() {
        updateSearch("")
        focus = .search
    }

    private var errorBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
            Text(verbatim: issue).lineLimit(2).help(issue).textSelection(.enabled)
            Spacer(minLength: 0)
            IconAction("doc.on.doc", "复制完整错误信息", size: 12, length: 22) { ws.copy(issue) }
            IconAction("xmark", "关闭提示", size: 11, length: 22) { issue = "" }
        }.foregroundStyle(Ink.red).font(.system(size: 12))
            .padding(.horizontal, 22).padding(.vertical, 7).background(Ink.red.opacity(0.06))
    }

    private func canOpen(_ item: GitTree) -> Bool {
        !item.bare && (ws.currentProject?.url != project || item.path != openedRoot)
    }

    private func row(_ item: GitTree, current: Bool, selected: Bool) -> some View {
        let url = URL(fileURLWithPath: item.path, isDirectory: true)
        let enabled = canOpen(item) && !creating && !loading
        let highlighted = selected && enabled
        let hasCommit = item.head.contains(where: { $0 != "0" })
        return HStack(spacing: 11) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(current ? Ink.accent : Ink.muted)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(verbatim: item.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(
                        item.label)
                    if current { Text("当前").font(.caption).foregroundStyle(Ink.accent).fixedSize() }
                    if item.locked {
                        Label("已锁定", systemImage: "lock").font(.caption).foregroundStyle(Ink.muted).fixedSize()
                    }
                    if item.branch != nil && hasCommit {
                        Text(item.head.prefix(8)).font(.system(size: 11, design: .monospaced)).foregroundStyle(
                            Ink.hint
                        ).fixedSize().help(item.head)
                    }
                }
                Text(verbatim: item.path).foregroundStyle(Ink.muted).font(.system(size: 12)).lineLimit(1)
                    .truncationMode(.middle).help(item.path).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            IconAction("doc.on.doc", "复制工作树路径") { ws.copy(item.path) }
            IconAction("folder", "在 Finder 中打开") {
                if !NSWorkspace.shared.open(url) { issue = "Finder 无法打开目录：\(item.path)" }
            }
            Button(highlighted ? "打开 ↩" : "打开") { open(url) }
                .buttonStyle(SoftStyle()).fixedSize().frame(minWidth: 72, alignment: .trailing)
                .disabled(!enabled).opacity(enabled ? 1 : 0.45)
                .accessibilityLabel("打开工作树 \(item.label)")
                .accessibilityValue(item.path)
        }.padding(9)
            .background(
                highlighted ? Ink.accent.opacity(0.12) : (current ? Ink.flat : Color.clear),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .accessibilityAddTraits(highlighted ? .isSelected : [])
            .contentShape(Rectangle())
            .contextMenu {
                Button("复制路径") { ws.copy(item.path) }
                if let branch = item.branch { Button("复制分支名") { ws.copy(branch) } }
                if hasCommit {
                    Button("复制提交编号") { ws.copy(item.head) }
                    Divider()
                    Button("从此提交新建工作树") {
                        base = item.head
                        newBranch = true
                        adding = true
                        focus = .branch
                    }.disabled(creating)
                }
            }
    }

    private func destination(_ repo: GitWorktrees) -> URL {
        let suggested = repo.suggestedPath(for: name)
        guard let parent else { return suggested }
        return name.isEmpty ? parent : parent.appendingPathComponent(suggested.lastPathComponent)
    }

    private func form(_ repo: GitWorktrees) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Button {
                    adding.toggle()
                    if adding && newBranch { focus = .branch }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: adding ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).frame(width: 12)
                        Text("添加工作树").font(.system(size: 14, weight: .semibold))
                    }.padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityValue(adding ? "已展开" : "已收起")
                Spacer()
                if adding {
                    Picker("分支类型", selection: $newBranch) {
                        Text("新建分支").tag(true)
                        Text("已有分支").tag(false)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 200)
                } else if !name.isEmpty {
                    Text(verbatim: name).lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.muted).help(name)
                }
            }
            if adding {
                if newBranch {
                    HStack {
                        TextField("新分支名，例如 feature/login", text: $branch)
                            .focused($focus, equals: .branch).accessibilityLabel("新分支名")
                        Text("起点").foregroundStyle(Ink.muted)
                        TextField("HEAD、分支、标签或提交", text: $base)
                            .frame(width: 210).accessibilityLabel("分支起点").help(base)
                    }.textFieldStyle(.roundedBorder).controlSize(.large)
                        .onSubmit { create(repo) }
                } else if repo.availableBranches.isEmpty {
                    Text("本地分支都已有工作树，可直接在上方打开。").foregroundStyle(Ink.muted)
                } else {
                    Picker("本地分支", selection: $existing) {
                        if existing.isEmpty { Text("请选择本地分支").tag("") }
                        ForEach(repo.availableBranches, id: \.self) { item in Text(verbatim: item).tag(item) }
                    }.lineLimit(1).truncationMode(.middle).help(existing)
                }
                if newBranch || !repo.availableBranches.isEmpty { destinationControls(repo) }
            }
        }.padding(.horizontal, 22).padding(.vertical, 14)
    }

    private func destinationControls(_ repo: GitWorktrees) -> some View {
        let folder = destination(repo)
        let ready = !name.isEmpty && !creating && !loading
        return Group {
            HStack {
                Text(name.isEmpty ? "上级目录" : "目录").foregroundStyle(Ink.muted).fixedSize()
                Text(verbatim: folder.path).lineLimit(1).truncationMode(.middle).help(folder.path)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
                IconAction("doc.on.doc", "复制目录路径", size: 13) { ws.copy(folder.path) }
                if parent != nil {
                    IconAction("arrow.uturn.backward", "恢复默认目录", size: 13) { parent = nil }
                }
                Button("更改上级目录…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    panel.directoryURL = parent ?? repo.suggestedPath(for: "").deletingLastPathComponent()
                    panel.prompt = "选取"
                    if panel.runModal() == .OK { parent = panel.url }
                }.buttonStyle(SoftStyle()).fixedSize()
            }
            HStack {
                Text("新目录从提交创建，未提交的改动留在原工作树。").font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer()
                if creating { Waiting() }
                Button(creating ? "正在创建…" : "创建并打开") { create(repo) }
                    .disabled(!ready).buttonStyle(SolidStyle()).opacity(ready || creating ? 1 : 0.45)
            }
        }
    }

    private func load() async {
        guard !loading && !creating else { return }
        guard let url = project ?? ws.currentProject?.url else {
            issue = "请先打开一个 Git 项目。"
            return
        }
        project = url
        loading = true
        issue = ""
        defer { loading = false }
        do {
            let (info, opened) = try await Task.detached {
                let info = try GitWorktrees.list(at: url)
                // A project can point at a subfolder. Opening its entire worktree is still useful.
                let isRoot = url.resolvingSymlinksInPath().path == info.root.resolvingSymlinksInPath().path
                return (info, isRoot ? info.root.path : nil)
            }.value
            guard !Task.isCancelled else { return }
            if repo == nil {
                existing = info.availableBranches.first ?? ""
                focus = info.trees.count > 1 ? .search : .branch
            } else if !existing.isEmpty && !info.availableBranches.contains(existing) {
                // Don't silently change the target of “创建并打开” if a different window took the branch.
                existing = ""
                if !newBranch { issue = "原分支已删除或已在其他工作树打开。" }
            }
            openedRoot = opened
            repo = info
            selectedPath = nil
            results = info.search(results?.query ?? "")
        } catch { issue = error.localizedDescription }
    }

    private func open(_ url: URL, created: Bool = false) {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            issue =
                created
                ? "工作树已创建，但无法打开目录。按 ⌘R 刷新后重试打开：\(url.path)"
                : "工作树目录不存在或暂时无法读取：\(url.path)"
            return
        }
        dismiss()
        ws.openProject(url)
    }

    private func create(_ repo: GitWorktrees) {
        guard adding, !loading, !creating, !name.isEmpty else { return }
        let url = destination(repo)
        let chosen = name
        let parentRef = newBranch ? base.trimmed : nil
        creating = true
        issue = ""
        Task {
            defer { creating = false }
            do {
                try await Task.detached { try repo.add(branch: chosen, base: parentRef, at: url) }.value
                open(url, created: true)
            } catch { issue = error.localizedDescription }
        }
    }
}

import AppKit
import SwiftUI

struct WorktreesView: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var repo: GitWorktrees?
    @State private var branch = ""
    @State private var existing = ""
    @State private var base = "HEAD"
    @State private var newBranch = true
    @State private var parent: URL?
    @State private var loading = true
    @State private var creating = false
    @State private var issue = ""

    private var name: String { newBranch ? branch.trimmed : existing }

    var body: some View {
        VStack(spacing: 0) {
            SheetTop(title: "Git 工作树", subtitle: repo?.root.lastPathComponent ?? ws.currentProject?.name ?? "") {
                dismiss()
            }.disabled(creating)
            if loading {
                ProgressView("正在读取本地分支…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let repo {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(repo.trees) { item in row(item, current: item.path == repo.root.path) }
                    }.padding(.horizontal, 14).padding(.vertical, 10)
                }
                DividerLine()
                form(repo).disabled(creating)
            } else {
                ContentUnavailableView {
                    Label("无法读取工作树", systemImage: "arrow.triangle.branch")
                } description: {
                    Text(issue).textSelection(.enabled)
                } actions: {
                    Button("重新读取") { Task { await load() } }.buttonStyle(SoftStyle())
                }
            }
        }.frame(width: 700, height: 510).background(Ink.canvas).foregroundStyle(Ink.text)
            .tint(Ink.accent).interactiveDismissDisabled(creating)
            .task { await load() }
    }

    private func row(_ item: GitTree, current: Bool) -> some View {
        let url = URL(fileURLWithPath: item.path, isDirectory: true)
        return HStack(spacing: 11) {
            Image(systemName: "arrow.triangle.branch").foregroundStyle(current ? Ink.accent : Ink.muted)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(item.label).fontWeight(.medium).lineLimit(1)
                    if current { Text("当前").font(.caption).foregroundStyle(Ink.accent) }
                    if item.locked { Image(systemName: "lock").foregroundStyle(Ink.muted).help("此工作树已锁定") }
                    if item.branch != nil {
                        Text(item.head.prefix(8)).font(.system(size: 11, design: .monospaced)).foregroundStyle(
                            Ink.hint)
                    }
                }
                Text(item.path).foregroundStyle(Ink.muted).font(.system(size: 12)).lineLimit(1)
                    .truncationMode(.middle).help(item.path).textSelection(.enabled)
            }
            Spacer()
            IconAction("folder", "在 Finder 中显示") { ws.reveal(url) }
            Button("打开") { open(url) }.buttonStyle(SoftStyle())
                .disabled(item.bare || ws.currentProject?.path == url.resolvingSymlinksInPath().path || creating)
        }.padding(9).background(current ? Ink.flat : Color.clear, in: RoundedRectangle(cornerRadius: 8))
    }

    private func destination(_ repo: GitWorktrees) -> URL {
        let suggested = repo.suggestedPath(for: name)
        guard let parent else { return suggested }
        return name.isEmpty ? parent : parent.appendingPathComponent(suggested.lastPathComponent)
    }

    private func form(_ repo: GitWorktrees) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("添加工作树").font(.system(size: 14, weight: .semibold))
                Spacer()
                Picker("分支类型", selection: $newBranch) {
                    Text("新建分支").tag(true)
                    Text("已有分支").tag(false)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 200)
            }
            if newBranch {
                HStack {
                    TextField("新分支名，例如 feature/login", text: $branch)
                    Text("起点").foregroundStyle(Ink.muted)
                    TextField("HEAD、分支、标签或提交", text: $base).frame(width: 210)
                }.textFieldStyle(.roundedBorder).controlSize(.large)
            } else if repo.availableBranches.isEmpty {
                Text("本地分支都已有工作树，可直接在上方打开。").foregroundStyle(Ink.muted)
            } else {
                Picker("本地分支", selection: $existing) {
                    ForEach(repo.availableBranches, id: \.self) { item in Text(item).tag(item) }
                }
            }
            HStack {
                Text("目录").foregroundStyle(Ink.muted)
                Text(destination(repo).path).lineLimit(1).truncationMode(.middle).help(destination(repo).path)
                Spacer()
                Button("更改上级目录…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    panel.prompt = "选取"
                    if panel.runModal() == .OK { parent = panel.url }
                }.buttonStyle(SoftStyle())
            }
            if !issue.isEmpty { Text(issue).lineLimit(3).help(issue).foregroundStyle(Ink.red).textSelection(.enabled) }
            HStack {
                Text("从提交创建独立目录，当前未提交的改动留在原处。").font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer()
                if creating { ProgressView().controlSize(.small) }
                Button(creating ? "正在创建…" : "创建并打开") { create(repo) }
                    .disabled(name.isEmpty).buttonStyle(SolidStyle()).opacity(name.isEmpty ? 0.45 : 1)
                    .keyboardShortcut(.defaultAction)
            }
        }.padding(.horizontal, 22).padding(.vertical, 18)
    }

    private func load() async {
        guard let url = ws.currentProject?.url else {
            issue = "请先打开一个 Git 项目。"
            loading = false
            return
        }
        loading = true
        issue = ""
        defer { loading = false }
        do {
            let info = try await Task.detached { try GitWorktrees.list(at: url) }.value
            repo = info
            existing = info.availableBranches.first ?? ""
        } catch { issue = error.localizedDescription }
    }

    private func open(_ url: URL) {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            issue = "工作树目录不存在或暂时无法读取。"
            return
        }
        dismiss()
        ws.openProject(url)
    }

    private func create(_ repo: GitWorktrees) {
        let url = destination(repo)
        let chosen = name
        let parentRef = newBranch ? base.trimmed : nil
        creating = true
        issue = ""
        Task {
            defer { creating = false }
            do {
                try await Task.detached { try repo.add(branch: chosen, base: parentRef, at: url) }.value
                open(url)
            } catch { issue = error.localizedDescription }
        }
    }
}

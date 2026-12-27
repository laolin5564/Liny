import Foundation

struct GitTree: Identifiable, Equatable, Sendable {
    var path: String
    var branch: String?
    var head = ""
    var locked = false
    var bare = false
    var id: String { path }
    var label: String {
        if bare { return "裸仓库" }
        return branch ?? "分离的 HEAD · \(head.prefix(8))"
    }
}

struct GitWorktrees: Sendable {
    struct Problem: LocalizedError {
        var errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    let root: URL
    let trees: [GitTree]
    let branches: [String]

    let availableBranches: [String]
    private let occupiedPaths: Set<String>

    init(root: URL, trees: [GitTree], branches: [String]) {
        self.root = root
        self.trees = trees
        self.branches = branches
        let busy = Set(trees.compactMap(\.branch))
        availableBranches = branches.filter { !busy.contains($0) }
        occupiedPaths = Set(trees.map { $0.path.lowercased() })
    }

    struct SearchResult: Sendable {
        let query: String
        let rows: [GitTree]
        let isFiltering: Bool

        // Showing the only worktree on initial load isn't a request to open it.
        var singleMatch: GitTree? { isFiltering && rows.count == 1 ? rows.first : nil }
    }

    func search(_ query: String) -> SearchResult {
        let unfiltered = SearchResult(query: query, rows: trees, isFiltering: false)
        guard !query.isEmpty else { return unfiltered }
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return unfiltered }
        let rows = trees.filter { tree in
            let label = tree.label
            return terms.allSatisfy { term in
                label.localizedCaseInsensitiveContains(term) || tree.path.localizedCaseInsensitiveContains(term)
                    || tree.head.localizedCaseInsensitiveContains(term)
            }
        }
        return SearchResult(query: query, rows: rows, isFiltering: true)
    }

    func suggestedPath(for branch: String) -> URL {
        let main = trees.first.map { URL(fileURLWithPath: $0.path, isDirectory: true) } ?? root
        let folder = main.deletingLastPathComponent().appendingPathComponent(
            main.lastPathComponent + ".worktrees", isDirectory: true)
        let leaf = branch.replacingOccurrences(of: "/", with: "-")
        guard !leaf.isEmpty else { return folder }
        // feature/a and feature-a share a leaf. Avoid registered trees without probing disk on each keystroke.
        var candidate = folder.appendingPathComponent(leaf, isDirectory: true)
        var suffix = 2
        while occupiedPaths.contains(candidate.path.lowercased()) {
            candidate = folder.appendingPathComponent("\(leaf)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        return candidate
    }

    static func parse(_ porcelain: String) -> [GitTree] {
        var result: [GitTree] = []
        for line in porcelain.split(separator: "\0") {
            if line.hasPrefix("worktree ") {
                result.append(GitTree(path: String(line.dropFirst(9))))
                continue
            }
            guard let last = result.indices.last else { continue }
            if line.hasPrefix("branch refs/heads/") {
                result[last].branch = String(line.dropFirst("branch refs/heads/".count))
            } else if line.hasPrefix("HEAD ") {
                result[last].head = String(line.dropFirst(5))
            } else if line == "bare" {
                result[last].bare = true
            } else if line == "locked" || line.hasPrefix("locked ") {
                result[last].locked = true
            }
        }
        return result
    }

    static func list(at project: URL) throws -> Self {
        let location = try git(project, ["rev-parse", "--show-toplevel"])
        // Remove only Git's LF. In Swift a path's final CR plus that LF forms one Character.
        let bytes = location.utf8
        let path = bytes.last == 10 ? String(decoding: bytes.dropLast(), as: UTF8.self) : location
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let items = parse(try git(root, ["worktree", "list", "--porcelain", "-z"]))
        let branches = try git(root, ["for-each-ref", "--format=%(refname:strip=2)", "refs/heads"])
        return Self(root: root, trees: items, branches: branches.split(separator: "\n").map(String.init))
    }

    /// Resolve a new branch against the current worktree's committed state, never its dirty files.
    func add(branch: String, base: String?, at url: URL) throws {
        guard !branch.isEmpty, !branch.hasPrefix("-"), !branch.utf8.contains(0), branch != "HEAD",
            !branch.hasPrefix("@{-")
        else { throw Problem("请输入有效的 Git 分支名。") }
        if let base {
            _ = try Self.git(root, ["check-ref-format", "--branch", branch])
            guard !base.utf8.contains(0) else { throw Problem("无效的起点。") }
            let ref = base.isEmpty ? "HEAD" : base
            let hash = try Self.git(root, ["rev-parse", "--verify", "--end-of-options", ref + "^{commit}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try Self.git(root, ["worktree", "add", "-b", branch, "--", url.path, hash])
        } else {
            guard availableBranches.contains(branch) else { throw Problem("请选择一个尚未打开的本地分支。") }
            // The picker may outlive a local branch. A short name alone can resolve to a tag or remote.
            let ref = "refs/heads/" + branch
            let current = try Self.git(root, ["for-each-ref", "--format=%(refname)%00%(worktreepath)", ref])
            guard current == ref + "\0\n" else {
                throw Problem("分支已删除或已在其他工作树打开。按 ⌘R 刷新工作树和本地分支。")
            }
            _ = try Self.git(root, ["worktree", "add", "--", url.path, branch])
        }
    }

    @discardableResult
    static func git(_ directory: URL, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
        // A launching shell or Git hook may otherwise override -C with a different repository or index.
        var environment = ProcessInfo.processInfo.environment
        for key in [
            "GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_PREFIX",
            "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        ] {
            environment[key] = nil
        }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        // Capture diagnostics separately so hooks and progress lines can't corrupt porcelain records.
        let errorURL = FileManager.default.temporaryDirectory.appendingPathComponent("liny-git-" + UUID().uuidString)
        try Data().write(to: errorURL, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: errorURL) }
        let errors = try FileHandle(forWritingTo: errorURL)
        defer { try? errors.close() }
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: try Data(contentsOf: errorURL), as: UTF8.self).trimmingCharacters(
                in: .whitespacesAndNewlines)
            if message.contains("not a git repository") { throw Problem("当前文件夹不属于 Git 仓库。请选择一个 Git 项目。") }
            throw Problem(message.isEmpty ? "Git 退出，状态码 \(process.terminationStatus)。" : message)
        }
        return String(decoding: data, as: UTF8.self)
    }
}

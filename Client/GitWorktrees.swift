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

    var availableBranches: [String] {
        let busy = Set(trees.compactMap(\.branch))
        return branches.filter { !busy.contains($0) }
    }

    func suggestedPath(for branch: String) -> URL {
        let main = trees.first.map { URL(fileURLWithPath: $0.path) } ?? root
        let folder = main.deletingLastPathComponent().appendingPathComponent(main.lastPathComponent + ".worktrees")
        let leaf = branch.replacingOccurrences(of: "/", with: "-")
        return leaf.isEmpty ? folder : folder.appendingPathComponent(leaf)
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
        let root = URL(
            fileURLWithPath: location.hasSuffix("\n") ? String(location.dropLast()) : location, isDirectory: true)
        let items = parse(try git(root, ["worktree", "list", "--porcelain", "-z"]))
        let branches = try git(root, ["for-each-ref", "--format=%(refname:strip=2)", "refs/heads"])
        return Self(root: root, trees: items, branches: branches.split(separator: "\n").map(String.init))
    }

    /// Resolve a new branch against the current worktree's committed state, never its dirty files.
    func add(branch: String, base: String?, at url: URL) throws {
        guard !branch.isEmpty, !branch.hasPrefix("-"), !branch.utf8.contains(0), branch != "HEAD",
            !branch.hasPrefix("@{-")
        else { throw Problem("请输入有效的 Git 分支名。") }
        _ = try Self.git(root, ["check-ref-format", "--branch", branch])
        if let base {
            guard !base.utf8.contains(0) else { throw Problem("无效的起点。") }
            let ref = base.isEmpty ? "HEAD" : base
            let hash = try Self.git(root, ["rev-parse", "--verify", "--end-of-options", ref + "^{commit}"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try Self.git(root, ["worktree", "add", "-b", branch, "--", url.path, hash])
        } else {
            guard availableBranches.contains(branch) else { throw Problem("请选择一个尚未打开的本地分支。") }
            _ = try Self.git(root, ["worktree", "add", "--", url.path, branch])
        }
    }

    @discardableResult
    static func git(_ directory: URL, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + arguments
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

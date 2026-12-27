import Foundation

@main enum GitWorktreesTests {
    private static func searchCases() {
        let main = GitTree(path: "/demo/主项目", branch: "main", head: "cd1200008888")
        let login = GitTree(path: "/demo/甲组/Blue Sky", branch: "feature/登录", head: "ab1298765432")
        let export = GitTree(path: "/demo/乙组/Blue", branch: "feature/导出", head: "ab1255551234")
        let detached = GitTree(path: "/demo/归档", head: "ff0088776655")
        let root = URL(fileURLWithPath: main.path, isDirectory: true)
        let trees = [main, login, export, detached]
        let repo = GitWorktrees(root: root, trees: trees, branches: ["main", "unused"])

        let empty = repo.search("")
        precondition(!empty.isFiltering && empty.rows == trees && empty.singleMatch == nil)
        let shared = repo.search("BLUE  ab12")
        precondition(shared.isFiltering && shared.rows == [login, export] && shared.singleMatch == nil)
        let mixed = repo.search("  5432\tFEATURE/登录\n甲组  sky ")
        precondition(mixed.rows == [login] && mixed.singleMatch == login)
        precondition(repo.search("乙组 AB12").singleMatch == export)
        precondition(repo.search("分离的 head 6655").singleMatch == detached)
        precondition(repo.search("登录 乙组").rows.isEmpty)
        precondition(repo.search("unused").rows.isEmpty)

        // A refresh can change the unique match without changing what the user typed.
        let refreshed = GitWorktrees(root: root, trees: [export], branches: [])
        precondition(refreshed.search(shared.query).singleMatch == export)
        let whitespace = refreshed.search(" \t\n ")
        precondition(whitespace.rows == [export] && !whitespace.isFiltering && whitespace.singleMatch == nil)
        precondition(refreshed.search("").singleMatch == nil && refreshed.search(mixed.query).singleMatch == nil)
    }

    static func main() throws {
        searchCases()
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        let root = temp.appendingPathComponent("林's demo", isDirectory: true)
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        let source = sub.appendingPathComponent("hello.txt")
        try Data("v1".utf8).write(to: source)
        precondition((try? GitWorktrees.list(at: root)) == nil)
        try GitWorktrees.git(root, ["init", "-b", "main"])
        try GitWorktrees.git(root, ["add", "."])
        try GitWorktrees.git(
            root,
            [
                "-c", "user.name=Test", "-c", "user.email=test@example.org", "-c", "commit.gpgsign=false", "commit",
                "-m", "v1",
            ])
        try GitWorktrees.git(root, ["branch", "spare"])
        try Data("v2".utf8).write(to: source)
        let repo = try GitWorktrees.list(at: sub)
        precondition(
            repo.root.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path
                && repo.trees.first?.branch == "main")
        precondition(repo.availableBranches == ["spare"])
        let destination = repo.suggestedPath(for: "feature/新")
        precondition(destination.lastPathComponent == "feature-新")
        try repo.add(branch: "feature/新", base: "HEAD", at: destination)
        let inside = try GitWorktrees.list(at: destination)
        precondition(inside.trees.count == 2 && inside.trees.last?.branch == "feature/新")
        precondition(inside.suggestedPath(for: "spare") == repo.suggestedPath(for: "spare"))
        let copy = try String(contentsOf: destination.appendingPathComponent("sub/hello.txt"), encoding: .utf8)
        let local = try String(contentsOf: source, encoding: .utf8)
        precondition(copy == "v1" && local == "v2")
        let second = temp.appendingPathComponent("独立 目录\n末尾\r")
        for (branch, base) in [("main", nil), ("--detach", "HEAD"), ("bad ref", "HEAD"), ("ok", "--help")] {
            precondition((try? repo.add(branch: branch, base: base, at: second)) == nil)
        }
        try inside.add(branch: "spare", base: nil, at: second)
        try GitWorktrees.git(root, ["worktree", "lock", second.path])
        let result = try GitWorktrees.list(at: second)
        precondition(
            result.availableBranches.isEmpty
                && result.trees.contains {
                    $0.locked
                        && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path
                            == second.resolvingSymlinksInPath().path
                })
        let alternate = result.suggestedPath(for: "feature-新")
        precondition(alternate.lastPathComponent == "feature-新-2")
        try result.add(branch: "feature-新", base: "", at: alternate)
        let updated = try GitWorktrees.list(at: alternate)
        precondition(updated.trees.contains { $0.path == destination.path && $0.branch == "feature/新" })
        precondition(updated.trees.contains { $0.path == alternate.path && $0.branch == "feature-新" })

        // Another session may take the selected branch or delete it while leaving a same-named tag.
        let stale = temp.appendingPathComponent("stale")
        precondition((try? inside.add(branch: "spare", base: nil, at: stale)) == nil)
        try GitWorktrees.git(root, ["branch", "old"])
        try GitWorktrees.git(root, ["tag", "old"])
        let previous = try GitWorktrees.list(at: root)
        try GitWorktrees.git(root, ["branch", "-D", "old"])
        precondition((try? previous.add(branch: "old", base: nil, at: stale)) == nil)
        precondition(!fm.fileExists(atPath: stale.path))

        // A launcher may retain a Git hook's environment. The selected directory must still win.
        setenv("GIT_DIR", root.appendingPathComponent(".git").path, 1)
        setenv("GIT_WORK_TREE", root.path, 1)
        defer {
            unsetenv("GIT_DIR")
            unsetenv("GIT_WORK_TREE")
        }
        let linked = try GitWorktrees.list(at: second)
        precondition(linked.root == result.root)
        let odd = GitWorktrees.parse("worktree /tmp/t\nwo\0HEAD 12345678\0detached\0\0worktree /tmp/a\0bare\0")
        precondition(odd.count == 2 && odd.first?.path == "/tmp/t\nwo" && odd.last?.bare == true)
        print("Git worktrees: local refs, stale selection, path collisions, special paths and isolation passed")
    }
}

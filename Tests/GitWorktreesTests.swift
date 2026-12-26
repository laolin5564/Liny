import Foundation

@main enum GitWorktreesTests {
    static func main() throws {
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
        let second = temp.appendingPathComponent("独立 目录")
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
        let odd = GitWorktrees.parse("worktree /tmp/t\nwo\0HEAD 12345678\0detached\0\0worktree /tmp/a\0bare\0")
        precondition(odd.count == 2 && odd.first?.path == "/tmp/t\nwo" && odd.last?.bare == true)
        print("Git worktrees: local refs, dirty source, linked trees, paths and errors passed")
    }
}

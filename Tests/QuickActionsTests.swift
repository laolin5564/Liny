import Foundation

@main
enum QuickActionsTests {
    static func main() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(
            "liny-quick-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try testLibrary(root)
        try testCommand(root)
        print("Quick actions passed: scope, search, editing, persistence, drafts and synthetic zsh paths")
    }

    static func testLibrary(_ root: URL) throws {
        let file = root.appendingPathComponent("QuickActions.json")
        var store = QuickActions(file: file)
        try store.load()
        precondition(!store.items.isEmpty && !FileManager.default.fileExists(atPath: file.path))
        for action in store.items { try store.remove(action.id) }
        try store.load()
        precondition(store.items.isEmpty)

        let global = QuickAction(name: "  复核  ", content: "check Swift")
        var local = QuickAction(kind: .command, content: "printf 'Swift'\n  printf '🚀'\n", projectPath: "/a")
        try store.save(local)
        try store.save(global)
        try store.save(QuickAction(name: "Other", content: "Swift", projectPath: "/b"))
        precondition(store.matching(project: "/a", kind: nil, query: "").map(\.id) == [local.id, global.id])
        precondition(store.matching(project: nil, kind: nil, query: "SWIFT").map(\.title) == ["复核"])
        precondition(store.matching(project: "/a", kind: nil, query: "当前项目  swift\n🚀").first?.name == "printf 'Swift'")
        precondition(store.matching(project: "/a", kind: .command, query: "check").isEmpty)
        precondition(store.matching(project: "/b", kind: .prompt, query: "全局 check").count == 1)

        local.name = "检查"
        local.projectPath = nil
        try store.save(local)
        let copy = local.duplicate()
        precondition(copy.id != local.id && copy.content == local.content && copy.kind == local.kind)
        try store.save(copy)
        try store.remove(local.id)
        var other = QuickActions(file: file)
        try other.load()
        precondition(other.items == store.items && other.items.count == 3)
        precondition(other.items.first == copy)
        precondition(global.added(to: "") == "check Swift")
        precondition(global.added(to: "保留原文  ") == "保留原文  \ncheck Swift")
        precondition(global.added(to: "草稿\n") == "草稿\ncheck Swift")

        do {
            try other.save(QuickAction(content: " \n "))
            fatalError("blank content accepted")
        } catch QuickActionError.invalidContent {}
        let corrupt = Data("bad data".utf8)
        try corrupt.write(to: file)
        do {
            try other.load()
            fatalError("invalid JSON accepted")
        } catch is DecodingError {}
        let untouched = try Data(contentsOf: file)
        precondition(untouched == corrupt && other.items == store.items)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try other.remove(copy.id)
            fatalError("write to directory succeeded")
        } catch {}
        precondition(other.items == store.items)
    }

    static func testCommand(_ root: URL) throws {
        let temp = root.appendingPathComponent("临时 '路径\n$PWD", isDirectory: true)
        let project = temp.appendingPathComponent("项目 'x' \n$(printf danger); $HOME", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let command = QuickAction(
            kind: .command, content: "printf '%s' \"$PWD\"\r\nprintf ' %s' 'ok'\n",
            projectPath: project.path)
        let file = try command.makeCommandFile(project: project, temporaryDirectory: temp)
        precondition(FileManager.default.isExecutableFile(atPath: file.path))
        // Only a synthetic printf command runs, directly in a fresh zsh process. Terminal is never opened.
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-f", file.path]
        shell.currentDirectoryURL = root
        let pipe = Pipe()
        shell.standardOutput = pipe
        try shell.run()
        shell.waitUntilExit()
        let result = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        precondition(shell.terminationStatus == 0 && result == project.path + " ok", "wrong working directory")
        precondition(!FileManager.default.fileExists(atPath: file.path))
        do {
            _ = try command.makeCommandFile(project: root, temporaryDirectory: temp)
            fatalError("wrong project accepted")
        } catch QuickActionError.wrongProject {}
        do {
            _ = try QuickAction(content: "test").makeCommandFile(project: project, temporaryDirectory: temp)
            fatalError("prompt converted to command")
        } catch QuickActionError.invalidContent {}
        do {
            _ = try QuickAction(kind: .command, content: "pwd")
                .makeCommandFile(project: root.appendingPathComponent("missing"), temporaryDirectory: temp)
            fatalError("missing directory accepted")
        } catch QuickActionError.missingDirectory {}
    }
}

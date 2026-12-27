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
        try testKeyboardSearch(root)
        testExcerpts()
        try testConcurrentEdits(root)
        try testUndoDelete(root)
        try testCommandBytes(root)
        try testParallelWrites(root)
        try testCommand(root)
        print("Quick actions passed: scopes, excerpts, undo, concurrent edits, persistence, drafts and zsh paths")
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
        precondition(store.matching(project: "/a", kind: nil, query: "Swift").map(\.id) == [local.id, global.id])
        precondition(store.matching(project: "/a", kind: nil, query: "Swift", scope: .project).map(\.id) == [local.id])
        precondition(store.matching(project: "/a", kind: nil, query: "Swift", scope: .global).map(\.id) == [global.id])
        let all = store.matching(project: "/a", kind: nil, query: "Swift", scope: .all)
        precondition(all.map(\.id) == [local.id, global.id])
        precondition(store.matching(project: "/a", kind: .prompt, query: "Swift", scope: .project).isEmpty)
        precondition(store.matching(project: "/a", kind: .command, query: "Swift", scope: .global).isEmpty)
        precondition(store.matching(project: nil, kind: nil, query: "Swift", scope: .project).isEmpty)
        let otherProject = store.matching(project: "/b", kind: nil, query: "Swift", scope: .project)
        precondition(otherProject.map(\.title) == ["Other"])
        precondition(store.matching(project: "/b", kind: nil, query: "Swift").map(\.title) == ["Other", "复核"])
        precondition(store.matching(project: "/a", kind: nil, query: "命令").map(\.id) == [local.id])
        precondition(store.matching(project: "/a", kind: nil, query: "提示词").map(\.id) == [global.id])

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
        do {
            try other.save(global)
            fatalError("stale editor overwrote corrupt data")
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

    static func testKeyboardSearch(_ root: URL) throws {
        let file = root.appendingPathComponent("Keyboard.json")
        let body = QuickAction(name: "说明", content: "请先检查 git status", projectPath: "/a")
        let starts = QuickAction(kind: .command, name: "查状态", content: "git status -sb", projectPath: "/a")
        let longer = QuickAction(name: "Git status 检查", content: "长名称", projectPath: "/a")
        let inner = QuickAction(name: "查看 Git status", content: "名称中间", projectPath: "/a")
        let exact = QuickAction(name: "Git status", content: "精确匹配")
        let other = QuickAction(name: "Git status", content: "另一项目", projectPath: "/b")
        let all = [body, starts, inner, longer, other, exact]
        let data = try JSONEncoder().encode(all)
        try data.write(to: file)
        var store = QuickActions(file: file)
        try store.load()
        func rows(_ query: String, _ kind: QuickAction.Kind? = nil, _ scope: QuickAction.Scope = .all) -> [QuickAction] {
            store.matching(project: "/a", kind: kind, query: query, scope: scope)
        }
        precondition(rows("  ") == [body, starts, inner, longer, exact])
        precondition(rows("git status") == [exact, longer, inner, starts, body])
        precondition(rows("ＧＩＴ　Ｓｔａｔｕｓ") == [exact, longer, inner, starts, body])
        precondition(rows("git status", .prompt, .project) == [longer, inner, body])
        precondition(rows("git status", nil, .global) == [exact])
        precondition(rows("当前项目 命令 Ｇｉｔ") == [starts])
        precondition(rows("git 缺失").isEmpty)
        precondition(starts.matchedExcerpt(for: ["ＧＩＴ"]) == "git status -sb")
        precondition(exact.matchedExcerpt(for: ["ＧＩＴ"]) == nil)
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == data && store.items == all)
    }

    static func testExcerpts() {
        let body = String(repeating: "🐱", count: 120) + "\r\n Swift\t实测 " + String(repeating: "尾", count: 120)
        let action = QuickAction(name: "复核", content: body)
        precondition(action.matchedExcerpt(for: ["全局", "提示词", "复核"]) == nil)
        let excerpt = action.matchedExcerpt(for: ["全局", "复核", "sWiFt"]) ?? ""
        precondition(excerpt.contains("Swift 实测") && excerpt.hasPrefix("…") && excerpt.hasSuffix("…"))
        precondition(!excerpt.contains("\r\n") && excerpt.count <= 66)
        let unnamed = QuickAction(content: "第一行\n  第二行", projectPath: "/a")
        precondition(unnamed.matchedExcerpt(for: ["当前项目", "第一行"]) == nil)
        precondition(unnamed.matchedExcerpt(for: ["第二行"]) == "第一行 第二行")
        precondition(QuickAction(kind: .command, content: "pwd\0").validationIssue != nil)
        precondition(QuickAction(kind: .command, content: "\n  ").validationIssue != nil)
    }

    static func testConcurrentEdits(_ root: URL) throws {
        let file = root.appendingPathComponent("Shared.json")
        var first = QuickActions(file: file)
        try first.load()
        var second = QuickActions(file: file)
        try second.load()
        precondition(first.items == second.items)
        let presets = first.items
        let left = QuickAction(name: "左边", content: "左边编辑")
        let right = QuickAction(name: "右边", content: "右边编辑")
        try first.save(left)
        try second.save(right)
        precondition(second.items == [right, left] + presets, "second writer discarded the first write")
        try first.remove(presets[0].id)
        precondition(first.items == [right, left] + presets.dropFirst())
        var revised = right
        revised.content = "右边更新"
        try second.save(revised)
        precondition(second.items == [revised, left] + presets.dropFirst(), "stale edit restored a deleted preset")
        try first.load()
        precondition(first.items == second.items)

        // Two edits of the same item preserve both versions and select the one just saved.
        let snapshot = first
        let query = "左边 编辑"
        precondition(first.matching(project: nil, kind: nil, query: query) == [left])
        var a = left
        a.content = "窗口 A"
        try first.save(a)
        precondition(first.matching(project: nil, kind: nil, query: query).isEmpty)
        precondition(snapshot.matching(project: nil, kind: nil, query: query) == [left])
        var unchanged = snapshot
        let sameID = try unchanged.save(left)
        precondition(sameID == left.id && unchanged.items == first.items, "unchanged save discarded newer edits")
        var identical = snapshot
        try identical.save(a)
        precondition(identical.items == first.items, "identical concurrent edits must not create duplicates")
        var b = left
        b.content = "窗口 B"
        let saved = try second.save(b)
        precondition(saved != left.id && second.items.contains(a))
        precondition(second.items.first?.id == saved && second.items.first?.content == b.content)

        var stale = snapshot
        do {
            try stale.remove(left.id)
            preconditionFailure("stale deletion discarded another editor's changes")
        } catch QuickActionError.changed {}
        precondition(stale.items == second.items)
        try second.remove(left.id)
        a.content = "删除后编辑"
        let restored = try first.save(a)
        precondition(restored != left.id && !first.items.contains { $0.id == left.id })
        precondition(first.items.first?.id == restored && first.items.first?.content == a.content)
        try stale.remove(left.id)
        precondition(stale.items == first.items, "deleting an already removed item must be idempotent")
    }

    static func testUndoDelete(_ root: URL) throws {
        let file = root.appendingPathComponent("Undo.json")
        var store = QuickActions(file: file)
        try store.load()
        let shared = store.items
        let local = QuickAction(name: "项目专用", content: "复核", projectPath: "/a")
        try store.save(local)
        var stale = store
        guard let first = try store.remove(local.id), let second = try store.remove(shared[0].id) else {
            preconditionFailure("missing undo receipt")
        }
        let gone = try stale.remove(local.id)
        precondition(gone == nil, "already deleted items cannot be claimed by a second window")
        let extra = QuickAction(name: "别处新增", content: "别处内容")
        try stale.save(extra)
        try store.restore(second)
        try store.restore(first)
        precondition(store.items == [extra, local] + shared, "undo lost position or another window's insertion")
        try store.restore(first)
        precondition(store.items == [extra, local] + shared, "repeated undo duplicated an identical item")

        guard let removed = try store.remove(local.id) else { preconditionFailure("missing undo receipt") }
        try stale.load()
        var changed = local
        changed.content = "另一个项目的内容"
        changed.projectPath = "/b"
        try stale.save(changed)
        try store.load()
        let restored = try store.restore(removed)
        precondition(restored != local.id && store.items.contains(changed), "undo overwrote newer edits after refresh")
        let result = store.matching(project: "/a", kind: nil, query: "", scope: .project)
        precondition(result.count == 1 && result[0].id == restored && result[0].content == local.content)
        precondition(store.matching(project: "/b", kind: nil, query: "", scope: .project) == [changed])
        precondition(store.matching(project: nil, kind: nil, query: "复核", scope: .global).isEmpty)
        try stale.load()
        precondition(stale.items == store.items)
    }

    static func testCommandBytes(_ root: URL) throws {
        var writer = QuickActions(file: root.appendingPathComponent("CommandBytes.json"))
        try writer.load()
        let original = QuickAction(kind: .command, name: "原样输出", content: "printf 'é'")
        try writer.save(original)
        var stale = writer
        var edited = original
        edited.content = "printf 'e\u{301}'"
        precondition(original.content == edited.content && original != edited)
        try writer.save(edited)
        do {
            try stale.remove(original.id)
            preconditionFailure("a stale deletion lost a byte-level command edit")
        } catch QuickActionError.changed {}

        guard let removal = try stale.remove(edited.id) else { preconditionFailure("missing command undo receipt") }
        try writer.load()
        try writer.save(original)
        let restored = try stale.restore(removal)
        precondition(restored != original.id && stale.items.contains(original))
        let copy = stale.items.first { $0.id == restored }
        precondition(copy?.content.utf8.elementsEqual(edited.content.utf8) == true)
    }

    static func testParallelWrites(_ root: URL) throws {
        let file = root.appendingPathComponent("Parallel.json")
        var store = QuickActions(file: file)
        try store.load()
        let initial = store
        let edits = (0..<12).map { QuickAction(name: "窗口 \($0)", content: "同时保存 \($0)") }
        DispatchQueue.concurrentPerform(iterations: edits.count) { i in
            var editor = initial
            do { try editor.save(edits[i]) } catch { preconditionFailure("concurrent save failed: \(error)") }
        }
        try store.load()
        let expected = edits + initial.items
        precondition(store.items.count == expected.count && expected.allSatisfy(store.items.contains))
        precondition(store.matching(project: nil, kind: nil, query: "同时保存").count == edits.count)
        precondition(store.matching(project: nil, kind: .command, query: "同时保存").isEmpty)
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

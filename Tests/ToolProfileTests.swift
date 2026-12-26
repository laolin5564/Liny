import Foundation

@MainActor @main
enum ToolProfileTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(Identity.new())
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let manager = ToolManager(root: root)
        manager.load()
        let file = root.appendingPathComponent("Tools.json")
        let attrs = try fm.attributesOfItem(atPath: file.path)
        precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        precondition(manager.profile.servers.map(\.id) == ["desktop", "browser"])
        precondition(manager.profile.servers.allSatisfy { $0.enabled && $0.providers == AgentInfo.ids })
        precondition(manager.profile.canRunMacBookCommands)
        var added = ToolServer(name: "回声", command: "node", args: ["a b", "--test"], providers: ["grok"])
        manager.save(added)
        manager.setEnabled(false)
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        precondition(legacy.removeValue(forKey: "macbookCommands") as? Bool == true)
        try JSONSerialization.data(withJSONObject: legacy).write(to: file)
        let saved = ToolManager(root: root)
        saved.load()
        precondition(!saved.profile.enabled && saved.profile.servers.last == added)
        precondition(saved.profile.macbookCommands && !saved.profile.canRunMacBookCommands)
        saved.setEnabled(true)
        precondition(saved.profile.canRunMacBookCommands)
        saved.setMacBookCommands(false)
        saved.setEnabled(false)
        saved.setEnabled(true)
        manager.load()
        precondition(
            manager.profile.enabled && !manager.profile.macbookCommands && manager.profile.servers.last == added)
        saved.setMacBookCommands(true)
        manager.load()
        precondition(manager.profile.canRunMacBookCommands)
        var ticket = ""
        saved.request = { id, value in
            precondition(added.id == id)
            ticket = value
        }
        saved.test(added.id)
        precondition(!ticket.isEmpty && saved.testing.contains(added.id))
        let check = ToolCheck(id: added.id, ok: true, names: ["echo"], message: "完成")
        added.args = ["changed"]
        saved.save(added)
        saved.receive(check, ticket: ticket)
        precondition(saved.checks.isEmpty && saved.testing.isEmpty)
        saved.test(added.id)
        saved.receive(check, ticket: ticket)
        precondition(saved.checks[added.id] == check && saved.testing.isEmpty)
        saved.delete(added.id)
        saved.delete("desktop")
        precondition(saved.profile.servers == ToolServer.defaults && saved.checks.isEmpty)
        testPermissionRefresh(saved)
        let broken = Data("broken".utf8)
        try broken.write(to: file)
        saved.load()
        let original = try Data(contentsOf: file)
        precondition(original == broken && saved.problem != nil && !saved.profile.enabled)
        var step = Step(id: "1", kind: "tool", body: "pwd", name: "mcp__liny__macbook_exec", state: "ok", detail: "")
        precondition(step.label(for: "claude") == "本机命令" && step.icon == "terminal" && step.isCommand)
        step.commandTarget = "project"
        precondition(step.label(for: "claude") == "本机 · 原项目")
        step.commandTarget = "snapshot"
        precondition(step.label(for: "claude") == "本机 · 本轮副本")
        step.name = "Bash"
        precondition(step.label(for: "claude") == "Claude 命令" && step.label(for: "codex") == "执行")
        step.name = "Read"
        precondition(!step.isCommand && step.label(for: "claude") == "读取")
        print("MCP profiles and transient checks OK")
    }

    static func testPermissionRefresh(_ manager: ToolManager) {
        let desktop = ToolServer.defaults.first { $0.id == "desktop" }!
        let custom = ToolServer(name: "自定义服务", command: "custom")
        manager.save(custom)
        var calls = [(id: String, ticket: String)]()
        manager.request = { calls.append(($0, $1)) }
        manager.problem = "保留未完成的编辑提示"
        manager.refreshPermissions()
        manager.refreshPermissions()
        precondition(calls.map(\.id) == ["desktop"] && manager.problem == "保留未完成的编辑提示")
        let result = ToolCheck(
            id: "desktop", ok: false, names: ["desktop_see"],
            message: "LinyVision（截图）已授权\n桌面服务　辅助功能未确认\n")
        precondition(result.permissionLines == ["LinyVision（截图）已授权", "桌面服务　辅助功能未确认"])
        manager.receive(result, ticket: calls[0].ticket)
        precondition(manager.checks["desktop"] == result)
        manager.refreshPermissions(includingBrowser: true)
        precondition(calls.map(\.id) == ["desktop", "desktop", "browser"])
        manager.receive(result, ticket: calls[1].ticket)
        manager.stop()
        manager.receive(ToolCheck(id: "browser", ok: true, names: ["test"], message: ""), ticket: calls[2].ticket)
        manager.refreshPermissions()
        precondition(manager.checks.isEmpty && manager.testing.isEmpty && manager.problem == "保留未完成的编辑提示")

        manager.request = { calls.append(($0, $1)) }
        var edited = desktop
        edited.args.append("custom")
        manager.save(edited)
        manager.refreshPermissions()
        edited = desktop
        edited.command = "custom"
        manager.save(edited)
        manager.refreshPermissions()
        edited = desktop
        edited.enabled = false
        manager.save(edited)
        manager.refreshPermissions()
        manager.save(desktop)
        manager.setEnabled(false)
        manager.refreshPermissions(includingBrowser: true)
        precondition(calls.count == 3)
        manager.setEnabled(true)
        manager.refreshPermissions()
        manager.receive(result, ticket: calls[1].ticket)
        precondition(calls.map(\.id) == ["desktop", "desktop", "browser", "desktop"])
        precondition(manager.testing == ["desktop"] && manager.checks.isEmpty)
        manager.stop()
    }
}

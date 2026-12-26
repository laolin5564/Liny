import Foundation

/// Disconnected desktop fixture. No engine launch, provider account, network or keychain.
@main @MainActor
enum ProviderPluginTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("liny-plugins-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.path, 1)

        let old = try JSONDecoder().decode(Event.self, from: Data(#"{"kind":"ready"}"#.utf8))
        precondition(old.capabilities == nil)
        let defaults = AgentCapabilities.all
        defer { AgentCapabilities.install(defaults) }
        let ws = Workspace()
        ws.receive(old)
        precondition(!ws.booted && ws.ready)
        precondition(AgentInfo.ids == ["claude", "codex", "agy", "grok", "deepseek"])
        precondition(AgentInfo.initiallyOff == ["grok", "deepseek"])
        precondition(AgentCapabilities.lookup("").host == "本机")
        precondition(!AgentCapabilities.lookup("grok").images)
        precondition(AgentCapabilities.lookup("deepseek").host == "官方 API")
        precondition(AgentInfo.name("former_plugin") == "former_plugin")
        precondition(!ws.isEnabled("former_plugin"))

        let custom: [String: Any] = [
            "id": "offline_echo", "title": "离线回声", "short": "回声", "transport": "cli",
            "images": false, "modes": ["ask"], "efforts": ["low", "high"], "tools": false,
            "mcp": false, "resume": false, "steering": false, "usage": true, "quota": false,
            "defaultOff": false, "contextChars": 8192,
        ]
        let archived = try JSONEncoder().encode(defaults)
        let builtinRows = try JSONSerialization.jsonObject(with: archived) as! [[String: Any]]
        let message: [String: Any] = ["kind": "ready", "capabilities": builtinRows + [custom]]
        let event = try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: message))
        ws.receive(event)
        let key = "offline_echo"
        precondition(AgentInfo.ids.last == key && AgentInfo.local.last == key)
        precondition(ws.isEnabled(key) && ws.agentChecks.contains(key))
        precondition(AgentInfo.short(key) == "回声" && AgentInfo.name(key) == "离线回声")
        precondition(ws.info(key).host == "本机")
        precondition(!AgentInfo.mcpIDs.contains(key) && !AgentInfo.quotaIDs.contains(key))
        precondition(!ToolServer().providers.contains(key))
        let center = QuotaCenter()
        center.setProviders([key, "codex"])
        precondition(center.providers == ["codex"])
        let cap = AgentCapabilities.lookup(key)
        precondition(cap.usage && !cap.steering && !cap.resume && cap.contextChars == 8192)
        precondition(cap.levels(["", "low", "low", "max", "high"]) == ["", "low", "high"])
        precondition(AgentInfo.modes(key) == [.ask])
        let options = ws.preset(key, previous: Options(mode: .agent))
        precondition(options.agent == key && options.mode == .ask)
        ws.localAgents[key] = AgentInfo(
            id: key, title: cap.title, available: true, version: "2.0.0", message: "已就绪",
            models: [ModelChoice(id: "echo", alias: "", title: "回声模型", efforts: ["low", "max"])],
            defaultModel: "echo")
        precondition(ws.levels(options) == ["", "low"])

        // A malformed update may not break a running picker or produce duplicate IDs.
        AgentCapabilities.install([cap, cap])
        AgentCapabilities.install([])
        precondition(AgentInfo.ids == defaults.map(\.id) + [key])
        AgentCapabilities.install(defaults)
        precondition(!ws.isEnabled(key) && !AgentInfo.ids.contains(key))
        precondition(AgentInfo.name(key) == key)
        print("智能体插件目录、旧版兼容、模型能力与工具和额度筛选通过")
    }
}

import Foundation

@main @MainActor
enum ModelSourceTests {
    private static func reject(_ action: () throws -> Void) {
        do { try action(); fatalError("Expected an invalid configuration to be rejected") } catch {}
    }

    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("liny-sources-" + UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        setenv("MINICODE_HOME", dir.path, 1)
        unsetenv("LINY_CLAUDE_HOST")
        let ws = Workspace()
        precondition(ws.library.claudeTarget == "" && ws.info("claude").host == "本机")
        let legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ws.library)) as! [String: Any]
        let restored = try JSONDecoder().decode(Library.self, from: JSONSerialization.data(withJSONObject:
            legacy.filter { $0.key != "claudeTarget" && $0.key != "modelSources" }))
        precondition(restored.claudeTarget == nil && restored.modelSources == nil)
        precondition(ClaudeLocation.migrationTarget == nil)
        try ws.setClaudeTarget(" builder@host.example ")
        precondition(ws.info("claude").host == "远程 Mac" && ws.library.claudeTarget == "builder@host.example")
        try ws.setClaudeTarget("devbox")
        for bad in ["-oProxyCommand", "devbox;echo", "dev@host:22", "bad host", "a@b@c"] {
            reject { try ws.setClaudeTarget(bad) }
            precondition(ws.library.claudeTarget == "devbox")
        }
        try ws.setClaudeTarget("")
        precondition(ws.info("claude").host == "本机")
        let choices = ["org/model:tag", "tiny@v1", "org/model:tag"]
        let row = ModelSource(id: "example-1", title: "本机示例", baseURL: "http://localhost:9988/v1/", models: choices)
        for bad in ["https://user@example.test", "ftp://host", "https://host?k=x", "http://host/#ok", "http://host:0", "http://a:1234567", "://", "https://a b/"] {
            var test = row
            test.baseURL = bad
            reject { _ = try test.validated() }
        }
        for bad in ["", "hi there", "abc//x", "a/../b", "../model", "-x", "a?x"] {
            precondition(!ModelSource.validModel(bad))
        }
        for bad in ["claude", "codex", "Bad", "2provider", "a/path", "deepseek"] {
            var invalid = row
            invalid.id = bad
            reject { try ws.updateSource(invalid, replacing: nil, key: "", clearKey: false) }
        }
        var plugin = row
        plugin.id = "vendor_plugin"
        var apiPlugin = plugin.capabilities
        apiPlugin.custom = nil
        ws.installSources(AgentCapabilities.all + [apiPlugin])
        try ws.updateSource(row, replacing: nil, key: "", clearKey: false)
        precondition(AgentCapabilities.lookup(plugin.id) == apiPlugin)
        guard let saved = ws.source(row.id) else { fatalError("missing API") }
        precondition(saved.baseURL == "http://localhost:9988/v1" && saved.models == Array(choices.prefix(2)))
        precondition(ws.isEnabled(row.id) && ws.info(row.id).host == "自定义 API")
        precondition(AgentInfo.mcpIDs.contains(row.id) && !AgentInfo.quotaIDs.contains(row.id))
        let agent = ws.info(row.id)
        precondition(agent.available && agent.models.map(\.id) == saved.models && agent.defaultModel == choices.first)
        ws.chooseAgent(row.id)
        precondition(ws.requestModel(ws.options) == choices.first && ws.options.mode == .agent)
        var secret = saved
        secret.credential = Identity.new()
        precondition(secret.canReuseKey(from: secret))
        var other = secret
        other.baseURL = "https://second.example/v1"
        precondition(!other.canReuseKey(from: secret))
        other = secret
        other.format = .anthropic
        other.maxTokens = 4096
        precondition(!other.canReuseKey(from: secret))
        let wire = try ModelConnection(other, apiKey: "synthetic-key", directory: true)
        let data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as! [String: Any]
        precondition(data["protocol"] as? String == "anthropic" && data["apiKey"] as? String == "synthetic-key")
        precondition(data["maxTokens"] as? Int == 4096 && data["models"] as? [String] == [] && data["credential"] == nil)
        reject { _ = try ModelConnection(row, apiKey: "not valid") }
        var edit = saved
        edit.title = "独立示例"
        edit.models.reverse()
        edit.tools = false
        try ws.updateSource(edit, replacing: saved, key: "", clearKey: false)
        precondition(AgentInfo.modes(row.id) == [.ask] && !AgentInfo.mcpIDs.contains(row.id))
        precondition(ws.info(row.id).defaultModel == choices[1] && ws.options.mode == .ask)
        let bytes = try Data(contentsOf: Identity.libraryURL)
        let disk = try JSONDecoder().decode(Library.self, from: bytes)
        precondition(disk.modelSources == [edit] && disk.defaults.agent == row.id)
        precondition(!String(decoding: bytes, as: UTF8.self).contains("synthetic-key"))
        ws.setEnabled(row.id, false)
        precondition(!ws.isEnabled(row.id) && ws.source(row.id) != nil)
        ws.setEnabled(row.id, true)
        try ws.removeSource(edit)
        precondition(ws.source(row.id) == nil && !AgentInfo.ids.contains(row.id) && !ws.isEnabled(row.id))
        print("官方客户端位置迁移、密钥分离、API 地址、模型列表与生命周期通过")
    }
}

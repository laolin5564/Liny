import Foundation

@main @MainActor
enum ModelSourceTests {
    private static func reject(_ action: () throws -> Void) {
        do { try action(); fatalError("Expected an invalid configuration to be rejected") } catch {}
    }

    /// The temporary MINICODE_HOME is the only storage used. Never query a real login keychain.
    private static func checkDeepSeekStorage(_ ws: Workspace) throws {
        let fm = FileManager.default
        let dir = Identity.root.appendingPathComponent("Credentials")
        let file = dir.appendingPathComponent("deepseek.key")
        let store = DeepSeekKeyFile()
        let original = ws.library
        defer { ws.library = original }
        func mode(_ url: URL) throws -> Int {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
        }
        precondition(ws.loadDeepSeekKey().isEmpty && !fm.fileExists(atPath: dir.path))
        ws.updateDeepSeekKey("  sample-first\n")
        precondition(ws.deepSeekKeyError == nil && ws.hasDeepSeekKey && ws.isEnabled("deepseek"))
        let dirMode = try mode(dir), keyMode = try mode(file)
        precondition(dirMode == 0o700 && keyMode == 0o600)
        let library = try Data(contentsOf: Identity.libraryURL)
        precondition(!String(decoding: library, as: UTF8.self).contains("sample-first"))
        ws.setEnabled("deepseek", false)
        let first = try DeepSeekKeyFile().read()
        precondition(first == "sample-first" && !ws.isEnabled("deepseek"))
        ws.updateDeepSeekKey("invalid key")
        precondition(ws.deepSeekKeyError != nil && !ws.isEnabled("deepseek"))
        precondition(ws.loadDeepSeekKey() == "sample-first")
        ws.updateDeepSeekKey("sample-second")
        let replaced = try DeepSeekKeyFile().read()
        precondition(replaced == "sample-second" && ws.isEnabled("deepseek"))
        var erased = false
        reject { _ = try store.migrate(load: { "stale" }, erase: { erased = true }) }
        precondition(!erased && ws.loadDeepSeekKey() == "sample-second")
        ws.updateDeepSeekKey("")
        precondition(!ws.hasDeepSeekKey && !ws.isEnabled("deepseek") && !fm.fileExists(atPath: file.path))
        reject { _ = try store.migrate(load: { "" }, erase: { erased = true }) }
        reject { _ = try store.migrate(load: { throw DispatchFailure("取消") }, erase: { erased = true }) }
        precondition(!erased && ws.loadDeepSeekKey().isEmpty)

        // Do not follow a link into another directory or delete the source on a failed migration.
        let outside = Identity.root.appendingPathComponent("unrelated")
        try Data("fixture".utf8).write(to: outside)
        try fm.createSymbolicLink(at: file, withDestinationURL: outside)
        reject { _ = try store.read() }
        reject { _ = try store.migrate(load: { "old-value" }, erase: { erased = true }) }
        try store.write("")
        let untouched = try Data(contentsOf: outside)
        precondition(!erased && untouched == Data("fixture".utf8))
        let moved = try store.migrate(load: { "sample-migrated" }, erase: {
            let saved = try DeepSeekKeyFile().read()
            precondition(saved == "sample-migrated")
            erased = true
        })
        precondition(erased && moved && ws.loadDeepSeekKey() == "sample-migrated")
        try store.write("")
        let cleaned = try store.migrate(load: { "sample-retained" }, erase: { throw DispatchFailure("拒绝删除") })
        precondition(!cleaned && ws.loadDeepSeekKey() == "sample-retained")
        try store.write("")
        let files = try fm.contentsOfDirectory(atPath: dir.path)
        precondition(files.isEmpty && ws.loadDeepSeekKey().isEmpty)
    }

    private static func checkDraftKeys(_ source: ModelSource) throws {
        var keys = ModelDraftKeys()
        let first = ModelDraftKeys.Scope(template: "one", source: source)
        keys[first] = "synthetic-key"
        var modified = source
        modified.id = "changed"
        modified.baseURL = " " + source.endpoint + "/// "
        precondition(keys[.init(template: "one", source: modified)] == "synthetic-key")
        precondition(keys[.init(template: "two", source: source)].isEmpty)
        precondition(keys[.init(template: nil, source: source)].isEmpty)

        modified.baseURL = "https://second.example/v1"
        precondition(keys[.init(template: "one", source: modified)].isEmpty)
        modified.baseURL = "http://localhost:9988/other"
        let second = ModelDraftKeys.Scope(template: "one", source: modified)
        let local = try ModelConnection(modified, apiKey: keys[second], directory: true)
        precondition(local.apiKey.isEmpty)
        keys[second] = "second-key"
        modified.format = .anthropic
        let third = ModelDraftKeys.Scope(template: "one", source: modified)
        precondition(keys[third].isEmpty)
        keys[third] = "third-key"
        precondition(keys[first] == "synthetic-key" && keys[second] == "second-key")
        keys[second] = ""
        precondition(keys[second].isEmpty && keys[third] == "third-key")
    }

    private static func checkDirectory(_ ws: Workspace, _ original: ModelSource) throws {
        var row = try original.validated()
        let old = try JSONEncoder().encode(row)
        let restored = try JSONDecoder().decode(ModelSource.self, from: old)
        precondition(restored.modelTitles == nil && restored.choices.map(\.title) == row.models)
        try row.addModels("org/model:tag, Vendor/A，Vendor/a\nlocal:Q4；tiny@v1、vision\tvision")
        precondition(row.models == ["org/model:tag", "tiny@v1", "Vendor/A", "Vendor/a", "local:Q4", "vision"])
        let before = row
        reject { try row.addModels("valid/one,bad/../path,two") }
        reject { try row.addModels("，\n、") }
        precondition(row == before)
        let mapping = ["Vendor/A": "  同名  ", "Vendor/a": "同名", "vision": "分\n行", "not-saved": "无关"]
        row.updateTitles(from: mapping.map { ModelChoice(id: $0.key, alias: "", title: $0.value, efforts: []) })
        precondition(row.modelTitles == ["Vendor/A": "同名", "Vendor/a": "同名"])
        let encoded = try JSONEncoder().encode(row)
        let decoded = try JSONDecoder().decode(ModelSource.self, from: encoded)
        precondition(row == decoded)
        let wire = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ModelConnection(row, apiKey: "")))
        let object = wire as! [String: Any]
        precondition(object["modelTitles"] == nil && object["models"] as? [String] == row.models)
        precondition(ws.choices(for: row)[2].title == "同名")
        row.modelTitles?["Vendor/A"] = "已改名"
        precondition(ws.choices(for: row)[2].title == "已改名")
        row.models.removeAll { $0 == "Vendor/A" }
        row = try row.validated()
        precondition(row.modelTitles == ["Vendor/a": "同名"] && ws.choices(for: row)[2].id == "Vendor/a")
        row.include((1...3_000).map { "alpha/m-\($0)" })
        var agent = AgentInfo(id: row.id, title: row.title, available: true, version: "", message: "",
                              models: ws.choices(for: row))
        precondition(agent.hasLargeDirectory && agent.menuModels(selected: "vision").count == 6)
        let quick = agent.menuModels(selected: "alpha/m-3000")
        precondition(quick.count == 7 && quick.first?.id == "alpha/m-3000")
        precondition(agent.matchingModels("同名").map(\.id) == ["Vendor/a"])
        precondition(agent.matchingModels(" ALPHA/M-3000 ").first?.id == "alpha/m-3000")
        agent.models.reverse()
        precondition(agent.matchingModels("alpha/m-3").first?.id == "alpha/m-3")
        precondition(agent.matchingModels("  ") == agent.models && agent.matchingModels("未知").isEmpty)
    }

    private static func checkCleanup(_ ws: Workspace, _ source: ModelSource) throws {
        var original = source
        original.credential = "synthetic-reference"
        ws.library.modelSources = [original]
        var attempts: [String] = []
        func fail(_ reference: String) throws {
            attempts.append(reference)
            throw DispatchFailure("模拟清理失败")
        }
        let kept = try ws.updateSource(original, replacing: original, key: "", clearKey: false, eraseKey: fail)
        precondition(kept == nil && attempts.isEmpty && ws.source(source.id) == original)
        let saved = try ws.updateSource(source, replacing: original, key: "", clearKey: true, eraseKey: fail)
        guard let saved else { fatalError("Expected a pending key cleanup after saving") }
        precondition(ws.source(source.id) == source && saved.issue == "模拟清理失败")
        let retried = saved.attempt { attempts.append($0) }
        precondition(retried == nil && attempts == ["synthetic-reference", "synthetic-reference"])

        original.credential = "synthetic-delete"
        ws.library.modelSources = [original]
        let deleted = try ws.removeSource(original, eraseKey: fail)
        guard let deleted else { fatalError("Expected a pending key cleanup after deleting") }
        precondition(ws.source(source.id) == nil && deleted.result != saved.result)
        guard let pending = deleted.attempt(using: fail) else { fatalError("Expected another retry") }
        let retryDelete = pending.attempt { attempts.append($0) }
        precondition(retryDelete == nil && Array(attempts.suffix(3)) == Array(repeating: "synthetic-delete", count: 3))
        let disk = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(disk.modelSources?.isEmpty == true)
    }

    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("liny-sources-" + UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        setenv("MINICODE_HOME", dir.path, 1)
        unsetenv("LINY_CLAUDE_HOST")
        let ws = Workspace()
        try checkDeepSeekStorage(ws)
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
        try checkDraftKeys(row)
        try checkDirectory(ws, row)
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
        let otherBot = BotProfile(name: "其他服务")
        var customBot = BotProfile(
            name: "示例开发", instruction: "检查代码", memory: "中文回复",
            options: Options(mode: .agent, model: choices[0], effort: "", provider: row.id))
        ws.bots = [otherBot, customBot]
        try ws.updateSource(edit, replacing: saved, key: "", clearKey: false)
        precondition(AgentInfo.modes(row.id) == [.ask] && !AgentInfo.mcpIDs.contains(row.id))
        precondition(ws.info(row.id).defaultModel == choices[1] && ws.options.mode == .ask)
        customBot.options.mode = .ask
        precondition(ws.bots == [otherBot, customBot] && ws.botOptions(ws.bots[1]).mode == .ask)
        let bytes = try Data(contentsOf: Identity.libraryURL)
        let disk = try JSONDecoder().decode(Library.self, from: bytes)
        precondition(disk.modelSources == [edit] && disk.defaults.agent == row.id)
        precondition(disk.bots == [otherBot, customBot])
        precondition(!String(decoding: bytes, as: UTF8.self).contains("synthetic-key"))
        ws.setEnabled(row.id, false)
        precondition(!ws.isEnabled(row.id) && ws.source(row.id) != nil)
        ws.setEnabled(row.id, true)
        try checkCleanup(ws, edit)
        precondition(ws.source(row.id) == nil && !AgentInfo.ids.contains(row.id) && !ws.isEnabled(row.id))
        print("官方客户端位置迁移、密钥分离、API 地址、模型列表与生命周期通过")
    }
}

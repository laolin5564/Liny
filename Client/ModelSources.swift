import Foundation
import Security

enum ModelProtocol: String, Codable, CaseIterable, Identifiable {
    case openai, anthropic, gemini
    var id: String { rawValue }
    var title: String {
        switch self {
        case .openai: "OpenAI Chat Completions"
        case .anthropic: "Anthropic Messages"
        case .gemini: "Gemini generateContent"
        }
    }
    var path: String {
        switch self {
        case .openai: "/chat/completions"
        case .anthropic: "/messages"
        case .gemini: "/models/{模型}:generateContent"
        }
    }
}

/// Public configuration only. Password references are opaque and are rotated on replacement.
struct ModelSource: Codable, Equatable, Identifiable {
    var id = ""
    var title = ""
    var baseURL = ""
    var format = ModelProtocol.openai
    var models: [String] = []
    var stream = true
    var tools = true
    var maxTokens: Int?
    var credential: String?

    var capabilities: AgentCapabilities {
        AgentCapabilities(
            id: id, title: title, short: title, transport: "api", images: true,
            modes: tools ? ["ask", "edit", "agent"] : ["ask"], efforts: [],
            tools: tools, mcp: tools, resume: true, steering: true, usage: true, quota: false,
            defaultOff: false, contextChars: 65_536, custom: true)
    }
    var choices: [ModelChoice] {
        models.map { ModelChoice(id: $0, alias: "", title: $0, efforts: []) }
    }
    var endpoint: String {
        var url = baseURL.trimmed
        while url.hasSuffix("/") { url.removeLast() }
        return url
    }
    static func validModel(_ id: String) -> Bool {
        id.range(of: #"\A[A-Za-z0-9_][A-Za-z0-9_.+:/@~\[\]-]*\z"#, options: .regularExpression) != nil
            && !id.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }
    func validated(requireModels: Bool = true) throws -> Self {
        var next = self
        next.id = id.trimmed
        next.title = title.trimmed
        next.baseURL = endpoint
        guard next.id.range(of: #"\A[a-z][a-z0-9_-]*\z"#, options: .regularExpression) != nil else {
            throw DispatchFailure("提供商 ID 需以小写字母开头，可使用小写字母、数字、短横线或下划线。")
        }
        guard !next.title.isEmpty, next.title.unicodeScalars.allSatisfy({
            $0 == " " || !CharacterSet.controlCharacters.union(.whitespacesAndNewlines).contains($0)
                && ![.privateUse, .unassigned, .format].contains($0.properties.generalCategory)
        }) else { throw DispatchFailure("请输入单行显示名称。") }
        guard !endpoint.contains(where: { $0.isWhitespace || $0.isNewline || "\\?#@".contains($0) }),
              endpoint.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URLComponents(string: endpoint), let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), url.host?.isEmpty == false, url.url != nil,
              url.user == nil, url.password == nil, !endpoint.hasSuffix(":"),
              let authority = endpoint.dropFirst(scheme.count + 3).split(separator: "/", omittingEmptySubsequences: false).first,
              !authority.hasSuffix(":"), (1...65535).contains(url.port ?? 1)
        else { throw DispatchFailure("请填写 HTTP 或 HTTPS 根地址，可带端口和版本路径。地址中不能包含账号、密钥或查询参数。") }
        if format == .anthropic && (maxTokens ?? 8192) <= 0 {
            throw DispatchFailure("最大输出 token 数应为正整数。")
        }
        if format != .anthropic { next.maxTokens = nil }
        var seen = Set<String>()
        next.models = models.map(\.trimmed).filter { seen.insert($0).inserted }
        guard !requireModels || !next.models.isEmpty else { throw DispatchFailure("请添加模型，或从目录选择一个模型。") }
        guard next.models.allSatisfy(Self.validModel) else { throw DispatchFailure("模型 ID 格式有误，请检查路径和版本标签。") }
        return next
    }

    /// Never silently reuse a previous endpoint's password when the address is edited.
    func canReuseKey(from original: Self?) -> Bool {
        guard let original, original.credential != nil else { return false }
        return id.trimmed == original.id && endpoint == original.endpoint && format == original.format
    }
}

/// Only sent down the private engine stdin pipe, never part of Library, a turn or a phone event.
struct ModelConnection: Encodable {
    let id, title, baseURL, apiKey: String
    let `protocol`: ModelProtocol
    let stream, tools: Bool
    let maxTokens: Int?
    let models: [String]

    init(_ source: ModelSource, apiKey: String, directory: Bool = false) throws {
        let cfg = try source.validated(requireModels: !directory)
        id = cfg.id
        title = cfg.title
        baseURL = cfg.baseURL
        self.apiKey = apiKey.trimmed
        guard self.apiKey.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw DispatchFailure("API 密钥含有空格或无效字符，请重新粘贴。")
        }
        self.protocol = cfg.format
        stream = cfg.stream
        maxTokens = cfg.maxTokens
        tools = cfg.tools
        models = directory ? [] : cfg.models
    }
}

struct ModelDirectoryRequest: Encodable {
    let op = "fetchModels"
    let ticket = Identity.new()
    let profile: ModelConnection
}

struct ModelPassword {
    let service, account: String
    static let deepSeek = ModelPassword(service: "deepseek", account: "DeepSeek API Key")
    static func source(_ reference: String) -> Self { Self(service: "models", account: reference) }

    private var query: [String: Any] {
        let app = Bundle.main.bundleIdentifier ?? "cn.laolin.minicode.tests"
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: app + "." + service,
            kSecAttrAccount as String: account,
        ]
    }
    var containsKey: Bool { SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess }
    func read() throws -> String {
        var lookup = query
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            throw DispatchFailure("无法读取本机钥匙串（\(status)）。")
        }
        return key
    }
    func write(_ key: String) throws {
        let match = query as CFDictionary
        var status: OSStatus
        if key.isEmpty {
            status = SecItemDelete(match)
            if status == errSecItemNotFound { return }
        } else {
            guard key.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw DispatchFailure("API 密钥中含有空格或无效字符，请重新粘贴。")
            }
            let value = [kSecValueData as String: Data(key.utf8)]
            status = SecItemUpdate(match, value as CFDictionary)
            if status == errSecItemNotFound {
                var entry = query
                entry[kSecValueData as String] = Data(key.utf8)
                entry[kSecAttrLabel as String] = service == "deepseek" ? "Liny · DeepSeek API Key" : "Liny · 模型 API 密钥"
                status = SecItemAdd(entry as CFDictionary, nil)
            }
        }
        guard status == errSecSuccess else { throw DispatchFailure("无法更新本机钥匙串（\(status)）。") }
    }
}

enum DeepSeekKeychain {
    static var containsKey: Bool { ModelPassword.deepSeek.containsKey }
    static func read() throws -> String { try ModelPassword.deepSeek.read() }
    static func write(_ key: String) throws { try ModelPassword.deepSeek.write(key) }
}

enum ClaudeLocation {
    // nil = an existing remote installation still awaiting its original host. "" = this Mac.
    static func label(_ target: String?) -> String {
        guard let target else { return "待设置" }
        return target.isEmpty ? "本机" : "远程 Mac"
    }
    static func isValid(_ target: String) -> Bool {
        target.isEmpty || target.range(
            of: #"\A(?:[a-zA-Z0-9_][a-zA-Z0-9._-]*@)?[a-zA-Z0-9_][a-zA-Z0-9._-]*\z"#,
            options: .regularExpression) != nil
    }
    static var configuredTarget: String? {
        if let value = ProcessInfo.processInfo.environment["LINY_CLAUDE_HOST"]?.trimmed, isValid(value) {
            return value
        }
        return nil
    }
    static var migrationTarget: String? {
        if let host = configuredTarget { return host }
        guard ProcessInfo.processInfo.environment["MINICODE_HOME"] == nil else { return nil }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/liny/claude-host")
        guard let value = try? String(contentsOf: url, encoding: .utf8).trimmed, !value.isEmpty, isValid(value) else { return nil }
        return value
    }
}

@MainActor extension Workspace {
    var modelSources: [ModelSource] { library.modelSources ?? [] }
    func source(_ id: String) -> ModelSource? { modelSources.first { $0.id == id } }

    func installSources(_ catalog: [AgentCapabilities]? = nil) {
        var items = (catalog ?? AgentCapabilities.all).filter { !$0.userAPI }
        if let i = items.firstIndex(where: { $0.id == "claude" }) {
            items[i].placement = ClaudeLocation.label(library.claudeTarget)
        }
        for model in modelSources where !items.contains(where: { $0.id == model.id }) {
            items.append(model.capabilities)
        }
        AgentCapabilities.install(items)
    }

    func setClaudeTarget(_ target: String) throws {
        let host = target.trimmed
        guard ClaudeLocation.isValid(host) else { throw DispatchFailure("请填写 SSH 别名、主机名或 用户名@主机名。端口和密钥可在 SSH 配置中指定。") }
        guard host != library.claudeTarget else { return }
        let old = library
        if library.claudeTarget == nil && !host.isEmpty { library.legacyClaudeTarget = host }
        library.claudeTarget = host
        library.cachedModels = nil
        guard save() else { library = old; throw DispatchFailure("Claude 的执行位置未保存。") }
        installSources()
        device = DeviceStatus()
        discovery.remove("claude")
        checking = isEnabled("claude")
        syncAgents()
        if checking && ready {
            bridge.post(["op": "doctor"])
            quotas.reset("claude")
            scanHistory()
        }
    }

    func storedKey(_ source: ModelSource) throws -> String {
        guard let ref = source.credential else { return "" }
        let key = try ModelPassword.source(ref).read()
        guard !key.isEmpty else { throw DispatchFailure("钥匙串中未找到密钥，请在设置中重新填写。") }
        return key
    }

    func updateSource(_ source: ModelSource, replacing original: ModelSource?, key: String, clearKey: Bool) throws {
        var next = try source.validated()
        if let original {
            guard next.id == original.id, self.source(next.id) == original else { throw DispatchFailure("配置已更新，请重新打开编辑。") }
        } else if AgentInfo.ids.contains(next.id) {
            throw DispatchFailure("这个提供商 ID 已被使用，请换一个。")
        }
        next.credential = !clearKey && next.canReuseKey(from: original) ? original?.credential : nil
        if !key.trimmed.isEmpty {
            let ref = Identity.new()
            try ModelPassword.source(ref).write(key.trimmed)
            next.credential = ref
        }
        let old = library
        var rows = modelSources
        if let index = rows.firstIndex(where: { $0.id == next.id }) {
            rows[index] = next
        } else {
            rows.append(next)
        }
        library.modelSources = rows
        library.agents?.removeAll { $0.id == next.id }
        if original == nil {
            library.disabledAgents = (library.disabledAgents ?? AgentInfo.initiallyOff).filter { $0 != next.id }
        }
        installSources()
        normalizeDefaultAgent()
        if !next.tools {
            // Keep the selected model, but only offer modes supported by the updated service.
            if library.defaults.agent == next.id { library.defaults.mode = .ask }
            for i in library.sessions.indices where library.sessions[i].options.agent == next.id {
                library.sessions[i].options.mode = .ask
            }
        }
        guard save() else {
            library = old
            installSources()
            if let ref = next.credential, ref != original?.credential { try? ModelPassword.source(ref).write("") }
            throw DispatchFailure("未能保存模型服务配置。")
        }
        reloadSource(next.id)
        if let oldRef = original?.credential, next.credential != oldRef { try ModelPassword.source(oldRef).write("") }
    }

    func removeSource(_ source: ModelSource) throws {
        guard self.source(source.id) == source else { throw DispatchFailure("这项服务已更新，请重新打开设置。") }
        let old = library
        library.modelSources = modelSources.filter { $0.id != source.id }
        library.agents?.removeAll { $0.id == source.id }
        library.disabledAgents?.removeAll { $0 == source.id }
        installSources()
        normalizeDefaultAgent()
        library.agentPreferences?[source.id] = nil
        guard save() else {
            library = old
            installSources()
            throw DispatchFailure("删除失败，模型服务仍然保留。")
        }
        reloadSource(source.id)
        if let ref = source.credential { try ModelPassword.source(ref).write("") }
    }

    private func reloadSource(_ id: String) {
        localAgents[id] = nil
        agentChecks.remove(id)
        syncAgents()
        if ready && isEnabled(id) { refreshAgents([id]) }
    }
}

import Foundation

/// The engine sends this catalog on ready, independently of account or model probes.
/// The fallback keeps older engines, saved conversations and the first launch readable.
struct AgentCapabilities: Codable, Equatable, Identifiable, Sendable {
    let id, title, short, transport: String
    let images: Bool
    let modes, efforts: [String]
    let tools, mcp, resume, steering, usage, quota, defaultOff: Bool
    let contextChars: Int
    var placement: String?
    var custom: Bool?
    var userAPI: Bool { custom == true }

    var local: Bool { transport != "mini" }

    var host: String {
        switch transport {
        case "mini": return placement ?? "远程 Mac"
        case "cli": return "本机"
        case "api": return userAPI ? "自定义 API" : "官方 API"
        default: return "未知位置"
        }
    }

    /// Keep model order. Missing or empty model metadata still means automatic.
    func levels(_ offered: [String]) -> [String] {
        var seen: Set<String> = [""]
        return [""] + offered.filter { efforts.contains($0) && seen.insert($0).inserted }
    }

    private static let fallback: [AgentCapabilities] = {
        let cli = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
        func entry(
            _ id: String, _ title: String, _ short: String, _ transport: String, _ efforts: [String],
            images: Bool = true, defaultOff: Bool = false
        ) -> AgentCapabilities {
            AgentCapabilities(
                id: id, title: title, short: short, transport: transport, images: images,
                modes: ["ask", "edit", "agent"], efforts: efforts, tools: true, mcp: true, resume: true,
                steering: true, usage: true, quota: true, defaultOff: defaultOff, contextChars: 65_536)
        }
        return [
            entry("claude", "Claude Code", "Claude", "mini", ["low", "medium", "high", "xhigh", "max"]),
            entry("codex", "ChatGPT · Codex", "ChatGPT", "cli", cli),
            entry("agy", "Google Antigravity", "Antigravity", "cli", ["none", "low", "medium", "high", "xhigh", "max"]),
            entry("grok", "Grok Build", "Grok", "cli", cli, images: false, defaultOff: true),
            entry("deepseek", "DeepSeek", "DeepSeek", "api", ["none", "low", "high", "max"], defaultOff: true),
        ]
    }()

    private final class Catalog: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [AgentCapabilities]?

        func read() -> [AgentCapabilities]? {
            lock.lock()
            defer { lock.unlock() }
            return rows
        }

        func replace(_ next: [AgentCapabilities]) {
            lock.lock()
            defer { lock.unlock() }
            rows = next
        }
    }

    private static let catalog = Catalog()
    static var all: [AgentCapabilities] { catalog.read() ?? fallback }

    static func install(_ rows: [AgentCapabilities]) {
        guard !rows.isEmpty, Set(rows.map(\.id)).count == rows.count,
            rows.allSatisfy({ !$0.id.isEmpty && !$0.modes.isEmpty && $0.contextChars > 0 })
        else { return }
        catalog.replace(rows)
    }

    static func lookup(_ id: String) -> AgentCapabilities {
        let key = id.isEmpty ? "claude" : id
        if let item = all.first(where: { $0.id == key }) ?? fallback.first(where: { $0.id == key }) {
            return item
        }
        // A removed plugin may still have historical turns. It cannot receive new work.
        return AgentCapabilities(
            id: key, title: key, short: key, transport: "", images: false, modes: [], efforts: [],
            tools: false, mcp: false, resume: false, steering: false, usage: false, quota: false,
            defaultOff: true, contextChars: 65_536)
    }
}

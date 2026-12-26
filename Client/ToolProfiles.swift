import Combine
import Foundation

struct ToolServer: Identifiable, Codable, Equatable {
    var id = Identity.new()
    var name = ""
    var command = ""
    var args = [String]()
    var enabled = true
    var providers = AgentInfo.mcpIDs
    var builtin: Bool { id == "desktop" || id == "browser" }
    static var defaults: [Self] {
        let cli = Identity.root.appendingPathComponent("Tools/playwright/node_modules/@playwright/mcp/cli.js")
        let installed = FileManager.default.isReadableFile(atPath: cli.path)
        return [
            Self(id: "desktop", name: "电脑控制", command: "peekaboo", args: ["mcp", "serve", "--no-remote"]),
            Self(
                id: "browser", name: "浏览器自动化", command: installed ? "node" : "npx",
                args: (installed ? [cli.path] : ["-y", "@playwright/mcp@0.0.88"]) + [
                    "--browser", "chrome", "--isolated",
                ]),
        ]
    }
}
struct ToolProfile: Codable, Equatable {
    var servers = ToolServer.defaults
    var enabled = true
    var macbookCommands = true

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        servers = try values.decode([ToolServer].self, forKey: .servers)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        if values.contains(.macbookCommands) {
            macbookCommands = try values.decode(Bool.self, forKey: .macbookCommands)
        }
    }

    var canRunMacBookCommands: Bool { enabled && macbookCommands }
}

struct ToolCheck: Codable, Equatable {
    var id: String
    var ok: Bool
    var names: [String]
    var message: String

    var permissionLines: [String] {
        message.split(whereSeparator: \.isNewline).map { String($0).trimmed }.filter { !$0.isEmpty }
    }
}

@MainActor
final class ToolManager: ObservableObject {
    @Published private(set) var profile = ToolProfile()
    @Published var checks: [String: ToolCheck] = [:]
    @Published var testing = Set<String>()
    @Published var problem: String?
    private var tickets = [String: String]()
    private let url: URL
    @Published var request: ((String, String) -> Void)?

    init(root: URL = Identity.root) {
        url = root.appendingPathComponent("Tools.json")
    }

    func load() {
        if !FileManager.default.fileExists(atPath: url.path) {
            store(profile)
            return
        }
        do {
            let saved = try JSONDecoder().decode(ToolProfile.self, from: Data(contentsOf: url))
            guard Set(saved.servers.map(\.id)).count == saved.servers.count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            profile = saved
        } catch {
            profile.enabled = false
            problem = "无法读取工具配置，原文件仍在 \(url.path)。"
        }
    }

    private func store(_ next: ToolProfile) {
        do {
            let data = try JSONEncoder().encode(next)
            let tmp = url.deletingLastPathComponent().appendingPathComponent(".tools-\(Identity.new())")
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard
                FileManager.default.createFile(
                    atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]),
                rename(tmp.path, url.path) == 0
            else { throw CocoaError(.fileWriteUnknown) }
            profile = next
            problem = nil
        } catch {
            problem = "未能保存工具配置。\(error.localizedDescription)"
        }
    }

    func setEnabled(_ flag: Bool) {
        var next = profile
        next.enabled = flag
        store(next)
    }

    func setMacBookCommands(_ flag: Bool) {
        var next = profile
        next.macbookCommands = flag
        store(next)
    }

    func save(_ server: ToolServer) {
        guard !server.command.trimmed.isEmpty, !server.name.trimmed.isEmpty else {
            problem = "请填写名称和启动命令。"
            return
        }
        var next = profile
        if let index = next.servers.firstIndex(where: { $0.id == server.id }) {
            let old = next.servers[index]
            if old.command != server.command || old.args != server.args { invalidate(server.id) }
            next.servers[index] = server
        } else {
            next.servers.append(server)
        }
        store(next)
    }

    func delete(_ id: String) {
        var next = profile
        next.servers.removeAll { $0.id == id && !$0.builtin }
        store(next)
        invalidate(id)
    }

    private func invalidate(_ id: String) {
        tickets[id] = nil
        testing.remove(id)
        checks[id] = nil
    }

    /// Opening the panel also checks the default browser. Returning to Liny only refreshes permissions.
    func refreshPermissions(includingBrowser: Bool = false) {
        guard profile.enabled, request != nil else { return }
        for original in ToolServer.defaults where original.id == "desktop" || (includingBrowser && original.id == "browser") {
            guard let saved = profile.servers.first(where: { $0.id == original.id }), saved.enabled,
                saved.command == original.command, saved.args == original.args
            else { continue }
            test(saved.id, automatically: true)
        }
    }

    func test(_ id: String, automatically: Bool = false) {
        guard let request else {
            if !automatically { problem = "本机服务正在连接，请稍后重试。" }
            return
        }
        guard !testing.contains(id), profile.servers.contains(where: { $0.id == id }) else { return }
        let ticket = Identity.new()
        tickets[id] = ticket
        testing.insert(id)
        checks[id] = nil
        if !automatically { problem = nil }
        request(id, ticket)
    }

    func receive(_ check: ToolCheck, ticket: String?) {
        guard let ticket, tickets[check.id] == ticket else { return }
        invalidate(check.id)
        checks[check.id] = check
    }

    func stop() {
        request = nil
        tickets.removeAll()
        testing.removeAll()
        checks.removeAll()
    }
}

import Foundation

struct DiscoveredFolder: Decodable, Identifiable, Equatable {
    let path, name: String
    let remote, available: Bool
    var id: String { (remote ? "mini:" : "local:") + path }
    var canOpen: Bool { !remote && available }
}

struct DiscoveredSession: Decodable, Identifiable {
    let source, origin, native, title: String
    let paths: [String]
    let folders: [DiscoveredFolder]
    let updated: Double
    let linked: String?
    var id: String { source + "/" + native }
    var isProject: Bool { native.isEmpty }
    var agent: String { source == "codex" ? "Codex" : AgentInfo.short(source) }
    var location: String {
        if let name = folders.first?.name { return name }
        if origin.hasSuffix("副本") { return "未关联本机项目" }
        if source == "agy" && !paths.isEmpty { return "原目录已失效" }
        return "未关联项目"
    }
    var codexURL: URL? {
        guard source == "codex", let id = UUID(uuidString: native) else { return nil }
        return URL(string: "codex://threads/" + id.uuidString.lowercased())
    }
    var resumeCommand: String? {
        guard let id = UUID(uuidString: native)?.uuidString.lowercased() else { return nil }
        switch source {
        case "codex": return "codex resume " + id
        case "agy" where origin == "CLI": return "agy --conversation " + id
        case "claude" where ["Mac mini", "远程 Mac", "本机"].contains(origin): return "claude --resume " + id
        default: return nil
        }
    }
    func matches(_ terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        let fields = [title, native, agent, origin, source] + paths + folders.flatMap { [$0.name, $0.path] }
        return terms.allSatisfy { term in fields.contains { $0.localizedCaseInsensitiveContains(term) } }
    }
}

/// Ephemeral metadata only. Library, phone synchronization and task counts stay independent.
struct DiscoveryIndex {
    static let sources = ["codex", "agy", "claude"]
    static let unassigned = "unassigned"
    private(set) var batches = [String: [DiscoveredSession]]()
    private(set) var issues = [String: String]()
    private(set) var loading = Set<String>()
    private(set) var scanned = Date.distantPast
    var count: Int { batches.values.reduce(0) { $0 + $1.lazy.filter { !$0.isProject }.count } }

    mutating func remove(_ id: String) {
        loading.remove(id)
        batches[id] = nil
        issues[id] = nil
        scanned = .distantPast
    }
    mutating func begin(_ sources: [String] = Self.sources) {
        loading = Set(sources)
        scanned = .now
    }
    mutating func stop() {
        loading.removeAll()
        scanned = .distantPast
    }
    mutating func receive(_ event: Event) {
        guard let source = event.source, Self.sources.contains(source) else { return }
        loading.remove(source)
        if let records = event.records {
            var seen = Set<String>()
            batches[source] = records.filter {
                $0.source == source && ($0.isProject || seen.insert($0.id).inserted)
            }
            issues[source] = nil
        } else {
            issues[source] = event.message ?? "暂时无法读取会话。"
        }
    }
    func results(source: String, query: String, folder: String?) -> DiscoveryResults {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let entries = Self.sources.filter { source.isEmpty || source == $0 }
            .flatMap { batches[$0] ?? [] }.filter { $0.matches(terms) }
        return DiscoveryResults(entries, folder: folder)
    }
}

struct DiscoveryResults {
    var folders = [DiscoveredFolder]()
    var counts = [String: Int]()
    var sessions = [DiscoveredSession]()
    var total = 0
    var unassigned: Int { counts[DiscoveryIndex.unassigned, default: 0] }
    init(_ entries: [DiscoveredSession], folder: String?) {
        var unique = [String: DiscoveredFolder]()
        var latest = [String: Double]()
        for row in entries {
            var keys = Set<String>()
            for ref in row.folders where keys.insert(ref.id).inserted {
                if unique[ref.id] == nil || row.isProject { unique[ref.id] = ref }
                latest[ref.id] = max(latest[ref.id] ?? 0, row.updated)
            }
            if row.isProject { continue }
            total += 1
            if keys.isEmpty { keys.insert(DiscoveryIndex.unassigned) }
            for key in keys { counts[key, default: 0] += 1 }
            if let folder, !keys.contains(folder) { continue }
            sessions.append(row)
        }
        folders = unique.values.sorted { a, b in
            if a.remote != b.remote { return !a.remote }
            if latest[a.id] != latest[b.id] { return latest[a.id, default: 0] > latest[b.id, default: 0] }
            return a.id < b.id
        }
        sessions.sort { a, b in a.updated == b.updated ? a.id < b.id : a.updated > b.updated }
    }
}

@MainActor extension Workspace {
    func scanHistory() {
        guard ready, discovery.loading.isEmpty else { return }
        discovery.begin(DiscoveryIndex.sources.filter(isEnabled))
        bridge.post(["op": "discover"])
    }

    func showDiscovery(_ query: String = "") {
        discoveryQuery = query
        discoveryOpen = true
        scanHistory()
    }

    func openFoundProject(_ ref: DiscoveredFolder) {
        guard ref.canOpen else { return }
        discoveryOpen = false
        openProject(URL(fileURLWithPath: ref.path, isDirectory: true))
    }

    func openLinkedSession(_ record: DiscoveredSession) {
        guard let sid = record.linked, library.sessions.contains(where: { $0.id == sid }) else { return }
        discoveryOpen = false
        select(sid)
    }
}

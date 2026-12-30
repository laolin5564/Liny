import Foundation

enum ConversationScope: String, CaseIterable {
    case all = "全部"
    case active = "进行中"
    case attention = "待处理"
    case unread = "未读"

    func includes(_ session: Session) -> Bool {
        switch self {
        case .all: true
        case .active: session.running
        case .attention: session.needsAttention
        case .unread: session.unread
        }
    }

    func select(_ sessions: [Session]) -> [Session] {
        self == .all ? sessions : sessions.filter(includes)
    }
}

enum ProjectOrder: String, CaseIterable {
    case recent = "最近更新"
    case name = "项目名称"
}

// Older Macs describe the same desktop-only action without saying where to take it.
func approvalHint(for status: String) -> String? {
    ["等待你批准", "请在 Mac 上批准"].contains(status) ? "请在 Mac 上批准" : nil
}

private func pendingChanges(_ status: String) -> Bool {
    ["待合并", "撤回未完成"].contains(status) || status.contains("冲突") || status.contains("待处理")
}

extension Turn {
    var hasLegacyReview: Bool {
        !running && !status.isEmpty && status != "已完成" && (localOp ?? "").isEmpty && pendingChanges(status)
    }
}

extension Conversation {
    var earlierReview: (id: String, reason: String)? {
        if let reason = session.attentionReason {
            guard !reason.isEmpty, let id = session.attentionID, let index = timeline.position(of: id),
                index < timeline.count - 1 else { return nil }
            return (id, reason)
        }
        // A legacy Mac sends the individual statuses once the user opens the thread.
        // Never fetch other conversations in the background to discover these.
        guard let index = timeline.legacyReview else { return nil }
        let turn = timeline[index]
        return (turn.id, turn.status)
    }
}

extension Session {
    var displayTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "新对话" : title
    }

    // An empty reason is authoritative. Older Macs only expose the latest status.
    // Fetching /session to infer more here would clear unread flags.
    var needsAttention: Bool {
        if let attentionReason { return !attentionReason.isEmpty }
        if approvalHint(for: status) != nil { return true }
        guard !running else { return false }
        return ["未完成", "未发出"].contains(status) || pendingChanges(status)
    }

    func statusLabel(in catalog: Catalog) -> String {
        if let hint = approvalHint(for: status) { return catalog.supportsOrchestration ? "待批准" : hint }
        let current = status == catalog.name(target) + " 正在工作" ? "进行中" : status
        guard let reason = attentionReason, !reason.isEmpty, reason != current else { return current }
        return running ? current + " · " + reason : reason
    }

    fileprivate func searchText(in catalog: Catalog) -> String {
        let agent = catalog.providers.first { $0.id == provider }
        let fields = [
            displayTitle, status, statusLabel(in: catalog), catalog.name(target), provider, agent?.title ?? "", model,
            agent?.models.first { $0.id == model }?.title ?? "",
        ]
        return fields.joined(separator: "\n").searchKey
    }
}

extension String {
    fileprivate var searchKey: String {
        folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: .current)
    }
}

struct ConversationCounts {
    var total = 0
    var active = 0
    var attention = 0
    var unread = 0

    init(_ sessions: [Session] = []) {
        add(sessions)
    }

    mutating func add(_ sessions: [Session]) {
        for item in sessions {
            total += 1
            if item.running { active += 1 }
            if item.needsAttention { attention += 1 }
            if item.unread { unread += 1 }
        }
    }

    subscript(scope: ConversationScope) -> Int {
        switch scope {
        case .all: total
        case .active: active
        case .attention: attention
        case .unread: unread
        }
    }
}

struct ProjectGroup: Identifiable {
    let id: String
    let name: String
    let canCompose: Bool
    let sessions: [Session]
    let counts: ConversationCounts
    var latest: Session? { sessions.first }
    var isScratch: Bool { id == "scratch" }

    // One normalized string for each session, in display order. Joining with
    // newlines prevents a word from matching across unrelated fields.
    fileprivate let searchText: [String]

    func matching(query: String) -> [Session] {
        let words = query.split(whereSeparator: \.isWhitespace).map { String($0).searchKey }
        return matching(words: words.filter { !name.localizedStandardContains($0) })
    }

    fileprivate func matching(words: [String]) -> [Session] {
        if words.isEmpty { return sessions }
        return sessions.indices.compactMap { index in
            guard words.allSatisfy({ searchText[index].range(of: $0, options: .literal) != nil })
            else { return nil }
            return sessions[index]
        }
    }
}

struct ProjectResult: Identifiable {
    let project: ProjectGroup
    // A name-only search still shows one project row. A session search or status
    // filter exposes the matching conversations directly under each project.
    let matches: [Session]?
    var id: String { project.id }
    var updated: Double { (matches?.first ?? project.latest)?.updated ?? 0 }
}

struct ProjectIndex {
    private(set) var groups: [ProjectGroup] = []
    private(set) var counts = ConversationCounts()

    init() {}

    init(catalog: Catalog, listedSessions: [Session]? = nil) {
        let listed = listedSessions ?? catalog.sessions
        let sessions = Dictionary(grouping: listed, by: \.pid)
        var seen = Set<String>()
        let ids = catalog.projects.map(\.id) + sessions.keys.sorted() + ["scratch"]
        let known = Set(catalog.projects.map(\.id))
        counts = ConversationCounts(listed)
        for id in ids where seen.insert(id).inserted {
            let items = (sessions[id] ?? []).sorted {
                $0.updated != $1.updated ? $0.updated > $1.updated : $0.id < $1.id
            }
            groups.append(
                ProjectGroup(
                    id: id, name: catalog.projectLabel(id), canCompose: id == "scratch" || known.contains(id),
                    sessions: items, counts: ConversationCounts(items),
                    searchText: items.map { $0.searchText(in: catalog) }))
        }
    }

    func results(
        scope: ConversationScope, query: String, pinned: Set<String>, order: ProjectOrder
    ) -> (rows: [ProjectResult], counts: ConversationCounts) {
        let words = query.split(whereSeparator: \.isWhitespace).map { String($0).searchKey }
        // Counts reflect the search before the selected scope is applied, so
        // users can see what switching to any of the other filters will show.
        var matchedCounts = words.isEmpty ? counts : ConversationCounts()
        let results = groups.compactMap { group -> ProjectResult? in
            let remaining = words.filter { !group.name.localizedStandardContains($0) }
            let candidates = group.matching(words: remaining)
            if !words.isEmpty { matchedCounts.add(candidates) }
            if scope == .all && remaining.isEmpty {
                return ProjectResult(project: group, matches: nil)
            }
            let hits = scope.select(candidates)
            return hits.isEmpty ? nil : ProjectResult(project: group, matches: hits)
        }
        let rows = results.sorted { lhs, rhs in
            let left = pinned.contains(lhs.id)
            if left != pinned.contains(rhs.id) { return left }
            if lhs.project.isScratch != rhs.project.isScratch { return !lhs.project.isScratch }
            if order == .recent && lhs.updated != rhs.updated { return lhs.updated > rhs.updated }
            let comparison = lhs.project.name.localizedStandardCompare(rhs.project.name)
            return comparison == .orderedSame ? lhs.id < rhs.id : comparison == .orderedAscending
        }
        return (rows, matchedCounts)
    }
}

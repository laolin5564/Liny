import Darwin
import Foundation

/// Cases are declared in display and classification priority.
enum InboxLane: String, CaseIterable {
    case attention, running, unread, history
}

// Sorting and grouping share the same immutable turn instead of copying its
// attachments, steps, model settings and change list into each collection.
final class InboxItem: Identifiable {
    let id: String
    let turn: Turn
    let lane: InboxLane
    let projectName: String
    let sessionName: String
    let reason: String
    /// Paths still waiting to be merged here and in another conversation of the same project.
    fileprivate(set) var overlaps: [String] = []

    init(turn: Turn, lane: InboxLane, projectName: String, sessionName: String, reason: String) {
        id = turn.jid
        self.turn = turn
        self.lane = lane
        self.projectName = projectName
        self.sessionName = sessionName
        self.reason = reason
    }

    // Query words cannot contain a newline, so a match cannot straddle two fields.
    fileprivate var searchFields: [String] {
        [
            id, projectName, sessionName, turn.prompt, turn.assignment ?? "", turn.model,
            turn.liveModel, turn.shortModel, turn.person, turn.agent, turn.location, turn.project, reason,
        ]
    }

    fileprivate var searchText: String {
        (searchFields + turn.files.map(\.path)).joined(separator: "\n")
    }

    /// When several files match the project name or extension, prefer the one
    /// that actually matches a name in the search, even on a completed turn.
    func matchedPath(_ query: String) -> String? {
        guard !turn.files.isEmpty, !query.isEmpty else { return nil }
        let words = query.split(whereSeparator: \.isWhitespace).map { InboxIndex.fold(String($0)) }
        guard !words.isEmpty else { return nil }
        var best: String?
        var score = 0
        for file in turn.files {
            let text = InboxIndex.fold(file.path)
            let hits = words.reduce(0) { $0 + (InboxIndex.contains(text, word: $1) ? 1 : 0) }
            if hits > score {
                best = file.path
                score = hits
                if hits == words.count { break }
            }
        }
        return best
    }

    /// Use the surrounding text when a match is beyond the one-line task title.
    func displayTitle(_ query: String) -> String {
        let title = turn.prompt.shortened
        guard !query.isEmpty else { return title }
        for part in query.split(whereSeparator: \.isWhitespace) {
            let word = String(part)
            if title.localizedStandardContains(word) { continue }
            guard let match = turn.prompt.localizedStandardRange(of: word) else { continue }
            let head = turn.prompt[..<match.lowerBound]
            let text = String(head.suffix(10)) + String(turn.prompt[match.lowerBound...].prefix(52))
            return (head.prefix(11).count > 10 ? "…" : "")
                + text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        return title
    }

    func reviewReason(for path: String?) -> String {
        guard let path, overlaps.contains(path) else { return reason }
        if turn.conflicts.contains(path) { return "此文件有冲突" }
        // A turn may have a conflict on a different file.
        if !turn.conflicts.isEmpty { return "此文件待合并" }
        return reason
    }
}

/// One entry per file. A search can match just one owner while comparison
/// still needs *all* of the pending edits, including the other conversations.
struct InboxOverlap: Identifiable {
    struct ID: Hashable {
        let project: String
        let path: String
    }
    let id: ID
    let projectName: String
    let tasks: [InboxItem]
    let conversationCount: Int
    let hasConflict: Bool
}

/// Keep the opposite column anchored when switching sides. If one of the
/// tasks disappears after a merge, favor an edit from a different conversation.
struct InboxPair {
    var left: String?
    var right: String?

    func resolve(_ items: [InboxItem], shared: Bool) -> (left: InboxItem?, right: InboxItem?) {
        func alternative(to peer: InboxItem?) -> InboxItem? {
            if shared, let peer, let other = items.first(where: { $0.turn.sid != peer.turn.sid }) {
                return other
            }
            return items.first { $0.id != peer?.id }
        }
        let rhs = right.flatMap { key in items.first { $0.id == key } }
        let lhs = left.flatMap { key in items.first { $0.id == key && $0.id != rhs?.id } } ?? alternative(to: rhs)
        guard let lhs else { return (rhs, nil) }
        return (lhs, rhs ?? alternative(to: lhs))
    }

    static func choosing(_ id: String, onLeft: Bool, current: String, opposite: String?) -> Self {
        let peer = id == opposite ? current : opposite
        return onLeft ? Self(left: id, right: peer) : Self(left: peer, right: id)
    }
}

struct InboxResults {
    let items: [InboxItem]
    let lanes: [InboxLane: [InboxItem]]
    let overlapping: [InboxItem]

    init(_ items: [InboxItem]) {
        self.items = items
        lanes = Dictionary(grouping: items, by: \.lane)
        overlapping = items.filter { !$0.overlaps.isEmpty }
    }

    // A streaming replacement stays in the running lane and cannot own a
    // pending merge. Keep the other lanes and the overlap list untouched.
    fileprivate init(streaming prior: InboxResults, all: [InboxItem]?, updates: [String: InboxItem]) {
        guard let running = prior.lanes[.running] else {
            self = prior
            return
        }
        items = all ?? prior.items.map { updates[$0.id] ?? $0 }
        var groups = prior.lanes
        groups[.running] = running.map { updates[$0.id] ?? $0 }
        lanes = groups
        overlapping = prior.overlapping
    }
}

/// Keep the search index scoped to one open sheet. Unrelated workspace
/// notifications (focus, quota, connection) need no history scan.
final class InboxSnapshots {
    private var projects = [Project]()
    private var sessions = [Conversation]()
    private var histories = [String: [Turn]]()
    private var catalog = [AgentCapabilities]()
    private var index: InboxIndex?

    func current(library: Library, turns: [String: [Turn]]) -> InboxIndex {
        let agents = AgentCapabilities.all
        let sameCatalog = catalog == agents
        if let index, sameCatalog, projects == library.projects, sessions == library.sessions,
            let next = index.streaming(from: histories, to: turns)
        {
            histories = turns
            self.index = next
            return next
        }
        let fresh = InboxIndex(library: library, turns: turns, reusing: sameCatalog ? index : nil)
        projects = library.projects
        sessions = library.sessions
        histories = turns
        catalog = agents
        index = fresh
        return fresh
    }
}

/// A snapshot of every turn across projects, newest first.
final class InboxIndex {
    let items: [InboxItem]
    private let positions: [String: Int]
    private let overlaps: [InboxOverlap]
    private let byFile: [InboxOverlap.ID: Int]
    private var lastFiles: (words: [String], files: [InboxOverlap])?

    // These caches belong to a single snapshot. Selection, tab changes and
    // reply drafts reuse its last query.
    private var corpus: [String]?
    private var previous: (words: [String], results: InboxResults)?

    subscript(_ id: String) -> InboxItem? { positions[id].map { items[$0] } }

    // Compare storage only while both arrays are borrowed. An unrelated
    // session normally has the exact same copy-on-write history as before.
    private static func sharedStorage<T>(_ a: [T], _ b: [T]) -> Bool {
        a.count == b.count && a.withUnsafeBufferPointer { left in
            b.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    /// An unchanged slot and start time preserve the sort keys. Escalate
    /// approvals, completions, retries and reordered history to the full
    /// classifier immediately: any of them can affect other rows.
    fileprivate func streaming(from prior: [String: [Turn]], to current: [String: [Turn]]) -> InboxIndex? {
        guard prior.count == current.count, positions.count == items.count else { return nil }
        var updates: [String: InboxItem] = [:]
        for (sid, history) in current {
            guard let old = prior[sid], old.count == history.count else { return nil }
            if Self.sharedStorage(old, history) { continue }
            for i in history.indices {
                let before = old[i]
                let turn = history[i]
                // A byte-level rewrite of a reply can compare equal under
                // Unicode normalization. Always refresh a replaced block list.
                guard Workspace.sameDraftText(before.prompt, turn.prompt) else { return nil }
                if Self.sharedStorage(before.blocks, turn.blocks), before == turn { continue }
                guard before.id == turn.id, before.sid == turn.sid, before.started == turn.started,
                    before.project == turn.project,
                    let item = self[turn.id], item.lane == .running, !turn.done, turn.pendingApproval == nil
                else { return nil }
                updates[turn.id] = InboxItem(
                    turn: turn, lane: .running, projectName: item.projectName,
                    sessionName: item.sessionName, reason: Self.reason(turn))
            }
        }
        return updates.isEmpty ? self : InboxIndex(streaming: self, updates: updates)
    }

    private init(streaming prior: InboxIndex, updates: [String: InboxItem]) {
        positions = prior.positions
        overlaps = prior.overlaps
        byFile = prior.byFile
        lastFiles = prior.lastFiles
        var rows = prior.items
        var text = prior.corpus
        var searchableChange = false
        for (id, item) in updates {
            guard let i = prior.positions[id] else { continue }
            let old = rows[i]
            if text != nil, old.turn.files != item.turn.files || old.searchFields != item.searchFields {
                text?[i] = Self.fold(item.searchText)
                searchableChange = true
            }
            rows[i] = item
        }
        items = rows
        corpus = text
        if let cached = prior.previous, cached.words.isEmpty || !searchableChange {
            let results = InboxResults(
                streaming: cached.results, all: cached.words.isEmpty ? rows : nil, updates: updates)
            previous = (cached.words, results)
        }
    }

    init(library: Library, turns: [String: [Turn]], reusing prior: InboxIndex? = nil) {
        let sessions = Dictionary(library.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let projects = Dictionary(library.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let projectsByPath = Dictionary(
            library.projects.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })

        let names = projects.mapValues(\.name)
        var rows = [(order: Int, item: InboxItem)]()
        rows.reserveCapacity(turns.values.reduce(0) { $0 + $1.count })
        var pendingRows: [(InboxItem, Set<String>)] = []
        // project path -> file path -> conversations with that file still pending
        var owners = [String: [String: Set<String>]]()

        for (sid, history) in turns {
            let session = sessions[sid]
            let folder = session.flatMap { projects[$0.pid] }
            let latest = Self.latest(history) { _ in true }
            let latestSuccess = Self.latest(history) { $0.phase == "done" }

            for (order, turn) in history.enumerated() {
                let project = folder ?? projectsByPath[turn.project]
                let shelf: String?
                if session?.archived == true {
                    shelf = "已归档"
                } else if project?.hidden == true {
                    shelf = "已隐藏"
                } else {
                    shelf = nil
                }

                let lane: InboxLane
                var reason = Self.reason(turn)
                if turn.needsReply && shelf == nil {
                    lane = .attention
                    reason = "等我回答"
                } else if turn.pendingApproval != nil {
                    lane = .attention
                    reason = "等待你批准"
                } else if !turn.done {
                    lane = .running
                } else if let shelf {
                    lane = .history
                    reason = shelf + " · " + reason
                } else if turn.goal?.nextJID != nil {
                    lane = .history
                } else if turn.goal?.state == "blocked" || turn.interrupted == true {
                    lane = .attention
                } else if turn.phase == "error" {
                    lane = order == latest ? .attention : .history
                } else if Self.needsMergeAttention(turn) {
                    lane = .attention
                } else if session?.unread == true, order == latestSuccess, turn.merge != "reverted" {
                    lane = .unread
                } else {
                    lane = .history
                }

                let item = InboxItem(
                    turn: turn, lane: lane,
                    projectName: project.flatMap { names[$0.id] } ?? (turn.project as NSString).lastPathComponent,
                    sessionName: session?.title ?? turn.prompt.shortened, reason: reason)
                rows.append((order, item))
                if lane == .attention {
                    let pending = Self.pendingPaths(turn)
                    if !pending.isEmpty { pendingRows.append((item, pending)) }
                    for path in pending {
                        owners[turn.project, default: [:]][path, default: []].insert(sid)
                    }
                }
            }
        }

        // Dictionary order is random, so equal start times need a stable total order.
        rows.sort { a, b in
            if a.item.turn.started != b.item.turn.started { return a.item.turn.started > b.item.turn.started }
            if a.order != b.order { return a.order > b.order }
            return a.item.id < b.item.id
        }
        for (item, pending) in pendingRows {
            let paths = owners[item.turn.project] ?? [:]
            item.overlaps = pending.filter { (paths[$0]?.count ?? 0) > 1 }.sorted()
        }
        items = rows.map(\.item)
        var lookup: [String: Int] = [:]
        lookup.reserveCapacity(items.count)
        for (index, item) in items.enumerated() where lookup[item.id] == nil { lookup[item.id] = index }
        positions = lookup

        // Follow task order, with conflicts first. Conversation IDs are
        // distinct from job IDs: two turns in a single chat are not two owners.
        var order: [InboxOverlap.ID] = []
        var grouped: [InboxOverlap.ID: [InboxItem]] = [:]
        var blocked = Set<InboxOverlap.ID>()
        for item in items where !item.overlaps.isEmpty {
            let conflicts = Set(item.turn.conflicts)
            for path in item.overlaps {
                let key = InboxOverlap.ID(project: item.turn.project, path: path)
                if grouped[key] == nil { order.append(key) }
                grouped[key, default: []].append(item)
                if conflicts.contains(path) { blocked.insert(key) }
            }
        }
        let priority = order.filter(blocked.contains) + order.filter { !blocked.contains($0) }
        overlaps = priority.compactMap { key in
            guard let tasks = grouped[key], let first = tasks.first else { return nil }
            return InboxOverlap(
                id: key, projectName: first.projectName, tasks: tasks,
                conversationCount: Set(tasks.map { $0.turn.sid }).count,
                hasConflict: blocked.contains(key))
        }
        byFile = Dictionary(uniqueKeysWithValues: overlaps.enumerated().map { ($0.element.id, $0.offset) })

        // While searching, streamed updates normally change just one task.
        // Reuse only normalized text, never a stale result or an old turn.
        if let prior, let text = prior.corpus, prior.previous?.words.isEmpty == false {
            corpus = items.map { item in
                if let i = prior.positions[item.id] {
                    let old = prior.items[i]
                    if old.sessionName == item.sessionName, old.projectName == item.projectName,
                        old.reason == item.reason, old.turn == item.turn
                    {
                        return text[i]
                    }
                }
                return Self.fold(item.searchText)
            }
        }
    }

    // Fold and normalize once per snapshot. A byte search is exact for valid
    // UTF-8 and avoids repeated locale-aware scans of long paths and prompts.
    fileprivate static func fold(_ value: String) -> String {
        value.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    fileprivate static func contains(_ text: String, word: String) -> Bool {
        guard !word.isEmpty else { return true }
        return text.utf8.withContiguousStorageIfAvailable { bytes in
            word.utf8.withContiguousStorageIfAvailable { term in
                memmem(bytes.baseAddress, bytes.count, term.baseAddress, term.count) != nil
            } ?? (text.range(of: word, options: .literal) != nil)
        } ?? (text.range(of: word, options: .literal) != nil)
    }

    /// All words must match the same task, including project, file and model aliases.
    func results(for query: String) -> InboxResults {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        if let previous, previous.words == words { return previous.results }
        let results: InboxResults
        if words.isEmpty {
            results = InboxResults(items)
        } else {
            let text = corpus ?? items.map { Self.fold($0.searchText) }
            corpus = text
            let terms = words.map(Self.fold)
            let hits = items.indices.compactMap { i -> InboxItem? in
                terms.allSatisfy { Self.contains(text[i], word: $0) } ? items[i] : nil
            }
            results = InboxResults(hits)
        }
        previous = (words, results)
        return results
    }

    func matching(lane: InboxLane?, query: String) -> [InboxItem] {
        let results = results(for: query)
        guard let lane else { return results.items }
        return results.lanes[lane] ?? []
    }

    /// Compare only unfinished edits to this exact path in the same project.
    func sharing(_ path: String, in project: String) -> [InboxItem] {
        let key = InboxOverlap.ID(project: project, path: path)
        return byFile[key].map { overlaps[$0].tasks } ?? []
    }

    func sharedFiles(forTask id: String) -> [InboxOverlap] {
        guard let item = self[id] else { return [] }
        return item.overlaps.compactMap { path in
            byFile[.init(project: item.turn.project, path: path)].map { overlaps[$0] }
        }
    }

    /// Search the current path and one owner's metadata. Matching a different
    /// file on the same turn must not expose its unrelated siblings.
    func sharedFiles(matching query: String) -> [InboxOverlap] {
        guard !overlaps.isEmpty else { return [] }
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return overlaps }
        if let lastFiles, lastFiles.words == words { return lastFiles.files }
        let terms = words.map(Self.fold)
        var found = Set<InboxOverlap.ID>()
        for item in results(for: query).overlapping {
            let fields = Self.fold(item.searchFields.joined(separator: "\n"))
            let required = terms.filter { !Self.contains(fields, word: $0) }
            for path in item.overlaps {
                let key = InboxOverlap.ID(project: item.turn.project, path: path)
                guard !found.contains(key) else { continue }
                if !required.isEmpty {
                    let text = Self.fold(path)
                    guard required.allSatisfy({ Self.contains(text, word: $0) }) else { continue }
                }
                found.insert(key)
            }
        }
        let matches = overlaps.filter { found.contains($0.id) }
        lastFiles = (words, matches)
        return matches
    }

    /// Later entries win when start times are equal.
    private static func latest(_ history: [Turn], where matches: (Turn) -> Bool) -> Int? {
        var result: Int?
        for (index, turn) in history.enumerated() where matches(turn) {
            if let current = result, history[current].started > turn.started { continue }
            result = index
        }
        return result
    }

    static func needsMergeAttention(_ turn: Turn) -> Bool {
        turn.phase == "done" && turn.goal?.nextJID == nil
            && (turn.goal?.state == "blocked" || turn.interrupted == true || !turn.mergeError.isEmpty
                || (["preview", "partial", "conflict", "undoConflict"].contains(turn.merge)
                    && !reviewAlreadyMatched(turn)))
    }

    static func reviewAlreadyMatched(_ turn: Turn) -> Bool {
        turn.phase == "done" && ["preview", "partial"].contains(turn.merge)
            && turn.pendingPaths?.isEmpty == true && turn.mergeError.isEmpty && turn.conflicts.isEmpty
    }

    /// Keep earlier unresolved changes visible in a conversation summary.
    static func attention(in history: [Turn], localOps: [String: String]) -> (id: String, reason: String)? {
        if let open = history.first(where: { $0.needsReply }) { return (open.id, "等我回答") }
        guard let last = latest(history, where: { _ in true }) else { return nil }
        if history[last].phase == "error", localOps[history[last].id] == nil {
            return (history[last].id, reason(history[last]))
        }
        let review = latest(history) { turn in
            localOps[turn.id] == nil && needsMergeAttention(turn)
        }
        guard let review else { return nil }
        return (history[review].id, reason(history[review]))
    }

    /// An undo conflict only concerns written files, so it has nothing waiting to be merged.
    private static func pendingPaths(_ turn: Turn) -> Set<String> {
        guard turn.phase == "done", ["preview", "partial", "conflict"].contains(turn.merge) else { return [] }
        if let paths = turn.pendingPaths { return Set(paths).intersection(turn.files.map(\.path)) }
        // Older engines report only files written, not batches already matching local content.
        return Set(turn.files.map(\.path)).subtracting(turn.written)
    }

    static func reason(_ turn: Turn) -> String {
        if turn.interrupted == true || turn.goal?.state == "blocked" || turn.goal?.nextJID != nil { return turn.title }
        if reviewAlreadyMatched(turn) { return "本机已有相同内容" }
        switch turn.phase {
        case "waiting": return turn.title
        case "queued": return "排队中"
        case "offline": return "离线，等待重连"
        case "stopping": return "正在停止"
        case "cancelled": return "已停止"
        case "error": return "任务失败"
        case "done": break
        default: return "进行中"
        }
        switch turn.merge {
        case "conflict": return "合并冲突"
        case "undoConflict": return "撤回冲突"
        case "partial" where !turn.conflicts.isEmpty: return "部分合并，有冲突"
        default: break
        }
        if !turn.mergeError.isEmpty { return "合并出错" }
        switch turn.merge {
        case "partial": return "部分合并"
        case "preview": return "待合并"
        case "reverted": return "已撤回"
        case "applied": return "已合并"
        default: return turn.teamNotice ?? "已完成"
        }
    }
}

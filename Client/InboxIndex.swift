import Foundation

/// Cases are declared in display and classification priority.
enum InboxLane: String, CaseIterable {
    case attention, running, unread, history
}

struct InboxItem: Identifiable {
    let id: String
    let turn: Turn
    let lane: InboxLane
    let projectName: String
    let sessionName: String
    let reason: String
    /// Paths still waiting to be merged here and in another conversation of the same project.
    let overlaps: [String]
}

/// A pure snapshot of every turn across projects, newest first.
struct InboxIndex {
    let items: [InboxItem]

    init(library: Library, turns: [String: [Turn]]) {
        let sessions = Dictionary(library.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let projects = Dictionary(library.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let projectsByPath = Dictionary(
            library.projects.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })

        var rows = [(order: Int, item: InboxItem, pending: Set<String>)]()
        // project path -> file path -> conversations with that file still pending
        var owners = [String: [String: Set<String>]]()

        for (sid, history) in turns {
            let session = sessions[sid]
            let latest = Self.latest(history) { _ in true }
            let latestSuccess = Self.latest(history) { $0.phase == "done" }

            for (order, turn) in history.enumerated() {
                let project = session.flatMap { projects[$0.pid] } ?? projectsByPath[turn.project]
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

                let pending = lane == .attention ? Self.pendingPaths(turn) : []
                for path in pending {
                    owners[turn.project, default: [:]][path, default: []].insert(sid)
                }
                let item = InboxItem(
                    id: turn.jid, turn: turn, lane: lane,
                    projectName: project?.name ?? (turn.project as NSString).lastPathComponent,
                    sessionName: session?.title ?? turn.prompt.shortened,
                    reason: reason, overlaps: [])
                rows.append((order, item, pending))
            }
        }

        // Dictionary order is random, so equal start times need a stable total order.
        rows.sort { a, b in
            if a.item.turn.started != b.item.turn.started { return a.item.turn.started > b.item.turn.started }
            if a.order != b.order { return a.order > b.order }
            return a.item.id < b.item.id
        }
        items = rows.map { row in
            let item = row.item
            let paths = owners[item.turn.project] ?? [:]
            // Each pending path already has this conversation as an owner.
            let shared = row.pending.filter { (paths[$0]?.count ?? 0) > 1 }.sorted()
            return InboxItem(
                id: item.id, turn: item.turn, lane: item.lane, projectName: item.projectName,
                sessionName: item.sessionName, reason: item.reason, overlaps: shared)
        }
    }

    /// A nil lane searches everything, including history. All words in the query must match.
    func matching(lane: InboxLane?, query: String) -> [InboxItem] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return items.filter { item in
            guard lane == nil || item.lane == lane else { return false }
            guard !words.isEmpty else { return true }
            let turn = item.turn
            let fields =
                [
                    turn.jid, item.projectName, item.sessionName, turn.prompt, turn.assignment ?? "",
                    turn.model, turn.liveModel, turn.shortModel, turn.person, turn.agent, turn.location, turn.project,
                ] + turn.files.map(\.path)
            return words.allSatisfy { word in
                fields.contains { $0.range(of: word, options: .caseInsensitive) != nil }
            }
        }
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

    private static func needsMergeAttention(_ turn: Turn) -> Bool {
        turn.phase == "done" && turn.goal?.nextJID == nil
            && (turn.goal?.state == "blocked" || turn.interrupted == true || !turn.mergeError.isEmpty
                || ["preview", "partial", "conflict", "undoConflict"].contains(turn.merge))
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
            localOps[turn.id] == nil && needsMergeAttention(turn) && !reviewAlreadyMatched(turn)
        }
        guard let review else { return nil }
        return (history[review].id, reason(history[review]))
    }

    /// An undo conflict only concerns written files, so it has nothing waiting to be merged.
    private static func pendingPaths(_ turn: Turn) -> Set<String> {
        guard turn.phase == "done", ["preview", "partial", "conflict"].contains(turn.merge) else { return [] }
        if let paths = turn.pendingPaths { return Set(paths) }
        // Older engines report only files written, not batches already matching local content.
        return Set(turn.files.map(\.path)).subtracting(turn.written)
    }

    private static func reason(_ turn: Turn) -> String {
        if turn.interrupted == true || turn.goal?.state == "blocked" || turn.goal?.nextJID != nil { return turn.title }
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

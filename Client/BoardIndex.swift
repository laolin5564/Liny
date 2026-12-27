import Foundation

enum BoardLane: String, CaseIterable {
    case attention = "待处理"
    case running = "进行中"
    case planned = "待开始"
    case done = "已完成"

    static func initialLane(in groups: [BoardLane: [BoardCard]]) -> BoardLane {
        allCases.first { groups[$0]?.isEmpty == false } ?? .planned
    }
}

struct BoardCard: Identifiable {
    let id: String
    let project: Project
    let lane: BoardLane
    var title: String
    let prompt: String
    let sessionName: String
    let status: String
    let updated: Double
    let hasDraft: Bool
    let draftText: String
    var draftMatch: String?
    let revealID: String?
    let reviews: [BoardReview]
    var matchedReview: BoardReview?
    fileprivate var member: BoardMember?
}

// A team shares a prompt, but each member has a different conversation,
// outbox and files. Use the selected job, never a previous team in this chat.
private final class BoardMember {
    let groupID: String
    let flow: TeamFlow
    var label: String
    let assignment: String?

    init?(turn: Turn) {
        guard let group = turn.groupID, !group.isEmpty else { return nil }
        groupID = group
        flow = turn.teamFlow ?? .parallel
        label = (turn.teamStage ?? "并行") + " · " + turn.person
        assignment = turn.assignment
    }

    init?(job: Submission) {
        guard let group = job.groupID, !group.isEmpty else { return nil }
        groupID = group
        let flow = job.teamFlow ?? .parallel
        self.flow = flow
        let inputs = job.teamInputs?.count ?? 0
        let stage: String
        switch flow {
        case .parallel: stage = "并行"
        case .relay: stage = "第 \(inputs + 1) 步"
        case .review: stage = inputs == 0 ? "执行" : inputs == 1 ? "复核" : "汇总"
        case .synthesis: stage = inputs == 0 ? "并行" : "汇总"
        case .competition: stage = "候选"
        }
        label = stage + " · " + (job.botName.flatMap { $0.isEmpty ? nil : $0 } ?? AgentInfo.short(job.agent))
        assignment = job.assignment
    }

    func matches(_ word: String) -> Bool {
        // Searching for 汇总 should not select every member of 并行后汇总.
        groupID.caseInsensitiveCompare(word) == .orderedSame || flow.title == word
    }
}

// Keep a matched review as a reference: most cards have no pending changes
// and should not reserve space for another full Turn.
final class BoardReview: Identifiable {
    let turn: Turn
    let matchedPath: String?
    private let changeReason: String?
    var reason: String { changeReason ?? InboxIndex.reason(turn) }

    init(turn: Turn, matchedPath: String? = nil, reason: String? = nil) {
        self.turn = turn
        self.matchedPath = matchedPath
        changeReason = reason
    }

    var id: String { turn.id }

    // A blocked goal or interrupted run can need attention after all files
    // have been settled. Review only its remaining changes, with their own
    // status, without changing the original turn used to open the diff.
    fileprivate static func pending(_ turn: Turn) -> BoardReview? {
        if turn.interrupted == true || turn.goal?.state == "blocked" {
            var changes = turn
            changes.interrupted = nil
            changes.goal = nil
            guard !changes.files.isEmpty, InboxIndex.needsMergeAttention(changes) else { return nil }
            return BoardReview(turn: turn, reason: InboxIndex.reason(changes))
        }
        return BoardReview(turn: turn)
    }
}

/// One card per visible conversation. Only unresolved changes need a sorted
/// history. Never construct a project-wide inbox for a single board column.
struct BoardIndex {
    let cards: [BoardCard]

    init(library: Library, turns: [String: [Turn]], project: String? = nil) {
        var projects = [String: Project]()
        for folder in library.projects where !folder.hidden && (project == nil || folder.id == project) {
            if projects[folder.id] == nil { projects[folder.id] = folder }
            if project != nil { break }
        }
        guard !projects.isEmpty else {
            cards = []
            return
        }
        // Only the first rejection (otherwise the first queued request) is
        // displayed. Store its position instead of grouping large submissions.
        var queue = [String: Int]()
        for i in library.pending.indices {
            let sid = library.pending[i].sid
            if let first = queue[sid], library.pending[first].rejection != nil || library.pending[i].rejection == nil {
                continue
            }
            queue[sid] = i
        }

        struct Role: Hashable {
            let project, group, label: String
        }
        var members = [Role: [Int]]()
        var result = [BoardCard]()
        for session in library.sessions where !session.archived {
            guard let folder = projects[session.pid] else { continue }
            let history = turns[session.id] ?? []
            let request = queue[session.id]
            let hasDraft = !session.draft.isBlank
            // Later array entries win timestamp ties, even on out-of-order replay.
            var newest: Int?
            var approval: Int?
            var asking: Int?
            var active: Int?
            var queued: Int?
            var unresolved = [Int]()
            for i in history.indices {
                let started = history[i].started
                func newer(_ previous: Int?) -> Int {
                    if let previous, history[previous].started > started { return previous }
                    return i
                }
                newest = newer(newest)
                switch history[i].phase {
                case "done":
                    if history[i].needsReply { asking = newer(asking) }
                    if InboxIndex.needsMergeAttention(history[i]) { unresolved.append(i) }
                case "error", "cancelled": break
                case "queued": queued = newer(queued)
                default:
                    if history[i].pendingApproval != nil { approval = newer(approval) }
                    active = newer(active)
                }
            }
            if unresolved.count > 1 {
                unresolved.sort { (history[$0].started, $0) > (history[$1].started, $1) }
            }
            let reviews = unresolved.compactMap { BoardReview.pending(history[$0]) }

            let lane: BoardLane
            let status: String
            let target: Int?
            if let i = approval ?? asking {
                (lane, status, target) = (.attention, approval != nil ? "等待你批准" : "等我回答", i)
            } else if let request, library.pending[request].rejection != nil {
                (lane, status, target) = (.attention, "发送失败", nil)
            } else if let i = active ?? queued {
                let turn = history[i]
                (lane, status, target) = (.running, turn.phase == "run" ? turn.title : InboxIndex.reason(turn), i)
            } else if request != nil {
                (lane, status, target) = (.running, "待发送", nil)
            } else if let i = newest, history[i].phase == "error" || history[i].phase == "cancelled" {
                (lane, status, target) = (.attention, InboxIndex.reason(history[i]), i)
            } else if let i = unresolved.first {
                (lane, status, target) = (.attention, InboxIndex.reason(history[i]), i)
            } else if hasDraft {
                (lane, status, target) = (.planned, "未发送草稿", nil)
            } else if let i = newest {
                (lane, status, target) = (.done, InboxIndex.reason(history[i]), i)
            } else {
                continue
            }

            let prompt: String
            let revealID: String?
            let member: BoardMember?
            if let target {
                prompt = history[target].prompt
                revealID = history[target].id
                member = history[target].groupID == nil ? nil : BoardMember(turn: history[target])
            } else if let request {
                prompt = library.pending[request].prompt
                revealID = library.pending[request].jid
                member = library.pending[request].groupID == nil ? nil : BoardMember(job: library.pending[request])
            } else {
                (prompt, revealID, member) = (session.draft.text, nil, nil)
            }
            let title = !session.label.isEmpty && prompt.trimmed.isEmpty ? session.label : prompt.shortened
            let updated =
                newest.map { max(session.updated, history[$0].started, history[$0].ended) }
                ?? max(session.updated, 0)
            if let member {
                let key = Role(project: folder.id, group: member.groupID, label: member.label)
                members[key, default: []].append(result.count)
            }
            result.append(
                BoardCard(
                    id: session.id, project: folder, lane: lane,
                    title: title,
                    prompt: prompt, sessionName: session.label, status: status, updated: updated,
                    hasDraft: hasDraft, draftText: session.draft.text, revealID: revealID, reviews: reviews,
                    member: member))
        }
        // Number identical roles in dispatch order, independent of completion order.
        for slots in members.values {
            for (offset, i) in slots.enumerated() {
                guard let member = result[i].member else { continue }
                if slots.count > 1 { member.label += " \(offset + 1)" }
                result[i].title = member.label + " · " + result[i].title
            }
        }
        result.sort { $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated }
        cards = result
    }

    func matching(_ query: String) -> [BoardCard] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return cards }
        let fileTerms = words.filter { $0.contains("/") || $0.contains(".") }
        return cards.compactMap { card in
            var result = card
            let fields = [card.title, card.sessionName, card.project.name, card.status, card.lane.rawValue]
            var remaining = [String]()
            for word in words {
                if fields.contains(where: { $0.localizedCaseInsensitiveContains(word) })
                    || card.id.caseInsensitiveCompare(word) == .orderedSame
                    || card.revealID?.caseInsensitiveCompare(word) == .orderedSame
                    || card.member?.matches(word) == true
                {
                    continue
                }
                guard let match = card.prompt.localizedStandardRange(of: word) else {
                    if let member = card.member, let assignment = member.assignment,
                        let hit = assignment.localizedStandardRange(of: word)
                    {
                        if result.title == card.title {
                            result.title = member.label + " · " + Self.excerpt(assignment, word: word, match: hit)
                        }
                        continue
                    }
                    if card.hasDraft, card.lane != .planned,
                        card.draftText.localizedStandardContains(word) || "未发送草稿".contains(word)
                    {
                        if result.draftMatch == nil {
                            result.draftMatch =
                                card.draftText.isEmpty ? "附件" : Self.excerpt(card.draftText, word: word)
                        }
                        continue
                    }
                    remaining.append(word)
                    continue
                }
                // Bring the first hit beyond the shortened title into view.
                if result.title == card.title {
                    let snippet = Self.excerpt(card.prompt, word: word, match: match)
                    result.title = card.member.map { $0.label + " · " + snippet } ?? snippet
                }
            }
            if remaining.isEmpty && fileTerms.isEmpty { return result }
            if card.reviews.isEmpty { return remaining.isEmpty ? result : nil }
            // Preserve cross-round matches, but only jump to a review when
            // one round accounts for all terms missing from the main card.
            var missing = Set(remaining)
            var score = (-1, -1)
            let terms = Array(Set(remaining + fileTerms))
            for review in card.reviews {
                let paths = Self.reviewPaths(review.turn)
                let details = [review.reason, review.turn.prompt]
                let hits = remaining.filter { word in
                    review.id.caseInsensitiveCompare(word) == .orderedSame
                        || details.contains { $0.localizedCaseInsensitiveContains(word) }
                        || paths.contains { $0.localizedCaseInsensitiveContains(word) }
                }
                if hits.count == remaining.count {
                    let path = Self.bestPath(paths, words: terms, context: words)
                    if remaining.isEmpty && path == nil { continue }
                    // A newer prompt may mention a file owned by an older
                    // review. Prefer the actual path, keeping newest-first ties.
                    let strength =
                        path.map { candidate in
                            (
                                terms.filter { candidate.localizedCaseInsensitiveContains($0) }.count,
                                words.filter { candidate.localizedCaseInsensitiveContains($0) }.count
                            )
                        } ?? (0, 0)
                    if strength > score {
                        result.matchedReview = BoardReview(turn: review.turn, matchedPath: path, reason: review.reason)
                        score = strength
                    }
                    if strength.0 == terms.count && strength.1 == words.count { return result }
                }
                missing.subtract(hits)
            }
            return missing.isEmpty ? result : nil
        }
    }

    private static func excerpt(_ text: String, word: String, match: Range<String.Index>? = nil) -> String {
        guard let hit = match ?? text.localizedStandardRange(of: word) else { return text.shortened }
        let before = text[..<hit.lowerBound]
        let excerpt = String(before.suffix(12)) + String(text[hit.lowerBound...].prefix(38))
        let prefix = before.prefix(13).count > 12 ? "…" : ""
        return prefix + excerpt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // An explicit pending list excludes unchanged files as well as completed writes.
    // Undo conflicts refer to written files, not the original merge queue.
    private static func reviewPaths(_ turn: Turn) -> [String] {
        let files = turn.files.map(\.path)
        if turn.merge != "undoConflict", turn.conflicts.isEmpty, turn.pendingPaths == nil, turn.written.isEmpty {
            return files
        }
        let available = Set(files)
        let conflicts = turn.conflicts.filter(available.contains)
        if turn.merge == "undoConflict" {
            return conflicts.isEmpty ? turn.written.filter(available.contains) : conflicts
        }
        let pending: [String]
        if let reported = turn.pendingPaths {
            pending = reported.filter(available.contains)
        } else {
            let written = Set(turn.written)
            pending = files.filter { !written.contains($0) }
        }
        return conflicts + pending
    }

    private static func bestPath(_ paths: [String], words: [String], context: [String] = []) -> String? {
        guard !words.isEmpty else { return nil }
        var best: String?
        var score = (0, 0)
        for path in paths {
            let hits = words.filter { path.localizedCaseInsensitiveContains($0) }.count
            guard hits > 0 else { continue }
            let contextHits = context.filter { path.localizedCaseInsensitiveContains($0) }.count
            if hits == words.count && contextHits == context.count { return path }
            if (hits, contextHits) > score { (best, score) = (path, (hits, contextHits)) }
        }
        return best
    }

    static func reviewPath(_ turn: Turn, query: String = "") -> String? {
        let paths = reviewPaths(turn)
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return bestPath(paths, words: words) ?? paths.first ?? turn.files.first?.path
    }
}

extension Workspace {
    /// nil creates a draft in free chat. Neither path changes selection, opens a tab,
    /// copies the composer's attachments or calls the submission pipeline.
    @discardableResult
    func addBoardDraft(_ text: String, projectID: String?) throws -> Conversation {
        guard !text.trimmed.isEmpty else { throw DispatchFailure("请填写待办内容。") }
        let previous = library
        let folder: Project
        if let projectID {
            guard let match = project(projectID), !match.hidden else {
                throw DispatchFailure("找不到这个项目，请重新选择。")
            }
            folder = match
        } else {
            folder = try scratch()
        }
        var options = library.defaults
        if folder.path == Identity.chat.path && options.botID == nil { options.mode = .ask }
        var draft = Conversation(pid: folder.id, options: options, draft: Draft(text: text))
        draft.suggestTitle(text)
        draft.titleSource = .provisional
        library.sessions.append(draft)
        guard save() else {
            library = previous
            throw DispatchFailure("待办未保存，请检查本地记录目录。")
        }
        return draft
    }
}

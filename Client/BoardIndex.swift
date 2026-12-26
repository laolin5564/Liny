import Foundation

enum BoardLane: String, CaseIterable {
    case planned = "待开始"
    case running = "进行中"
    case attention = "待处理"
    case done = "已完成"
}

struct BoardCard: Identifiable {
    let id: String
    let project: Project
    let lane: BoardLane
    let title: String
    let status: String
    let updated: Double
    let hasDraft: Bool
    let revealID: String?
    let reviews: [InboxItem]
}

/// A conversation has one card. The inbox already resolves turn ordering,
/// superseded failures and the merge state of each historical turn.
struct BoardIndex {
    let cards: [BoardCard]

    init(library: Library, turns: [String: [Turn]], project: String? = nil) {
        let projects = Dictionary(
            library.projects.filter { !$0.hidden && (project == nil || $0.id == project) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        let inbox = InboxIndex(library: library, turns: turns)
        let history = Dictionary(grouping: inbox.items, by: { $0.turn.sid })
        let queue = Dictionary(grouping: library.pending, by: \.sid)
        var result = [BoardCard]()
        for session in library.sessions where !session.archived {
            guard let folder = projects[session.pid] else { continue }
            let rows = history[session.id] ?? []
            let requests = queue[session.id] ?? []
            let latest = rows.first
            let hasDraft = !session.draft.isBlank
            let reviews = rows.filter { row in
                let turn = row.turn
                guard row.lane == .attention, turn.phase == "done" else { return false }
                // An explicit empty list means all files already match. A merge
                // failure or an undo conflict still requires attention.
                if ["preview", "partial"].contains(turn.merge), turn.pendingPaths?.isEmpty == true,
                    turn.mergeError.isEmpty, turn.conflicts.isEmpty
                {
                    return false
                }
                return true
            }

            let lane: BoardLane
            let status: String
            let prompt: String
            let target: String?
            if let rejection = requests.first(where: { $0.rejection != nil }) {
                (lane, status, prompt, target) = (.attention, "发送失败", rejection.prompt, rejection.jid)
            } else if let active = rows.first(where: { !$0.turn.done && $0.turn.phase != "queued" })
                ?? rows.first(where: { !$0.turn.done })
            {
                let label = active.turn.phase == "run" ? active.turn.title : active.reason
                (lane, status, prompt, target) = (.running, label, active.turn.prompt, active.id)
            } else if let queued = requests.first {
                (lane, status, prompt, target) = (.running, "待发送", queued.prompt, queued.jid)
            } else if let latest, ["error", "cancelled"].contains(latest.turn.phase) {
                (lane, status, prompt, target) = (.attention, latest.reason, latest.turn.prompt, latest.id)
            } else if let review = reviews.first {
                (lane, status, prompt, target) = (.attention, review.reason, review.turn.prompt, review.id)
            } else if hasDraft {
                (lane, status, prompt, target) = (.planned, "未发送草稿", session.draft.text, nil)
            } else if let latest {
                let label = latest.lane == .attention ? "已完成" : latest.reason
                (lane, status, prompt, target) = (.done, label, latest.turn.prompt, latest.id)
            } else {
                continue
            }

            let title = prompt.trimmed.isEmpty && !session.label.isEmpty ? session.label : prompt.shortened
            result.append(
                BoardCard(
                    id: session.id, project: folder, lane: lane, title: title, status: status,
                    updated: max(session.updated, latest?.turn.started ?? 0, latest?.turn.ended ?? 0),
                    hasDraft: hasDraft, revealID: target, reviews: reviews))
        }
        cards = result.sorted { $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated }
    }

    /// Prefer a file that still needs review, even when the first diff was already applied.
    static func reviewPath(_ turn: Turn) -> String? {
        let paths = Set(turn.files.map(\.path))
        if let conflict = turn.conflicts.first(where: paths.contains) { return conflict }
        if let pending = turn.pendingPaths?.first(where: paths.contains) { return pending }
        if turn.merge == "undoConflict" { return turn.written.first(where: paths.contains) }
        let written = Set(turn.written)
        return turn.files.first { !written.contains($0.path) }?.path ?? turn.files.first?.path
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

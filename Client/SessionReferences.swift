import Foundation

enum SessionReferenceKind: String, CaseIterable, Sendable {
    case session, reply, member, change, check
    case imported = "import"

    var title: String {
        switch self {
        case .session: return "会话"
        case .reply: return "回答"
        case .member: return "成员答复"
        case .change: return "变更"
        case .check: return "验收"
        case .imported: return "导入会话"
        }
    }

    var icon: String {
        switch self {
        case .session: return "bubble.left.and.bubble.right"
        case .reply: return "text.bubble"
        case .member: return "person.2"
        case .change: return "plus.forwardslash.minus"
        case .check: return "checkmark.seal"
        case .imported: return "square.and.arrow.down"
        }
    }
}

/// The picker only identifies a source. The engine freezes `excerpt` when it accepts the message,
/// so a sent reference remains readable after its source changes or is deleted.
struct SessionReference: Codable, Equatable, Identifiable, Sendable {
    var sid, kind, title: String
    var jid, itemID, path, excerpt: String?

    /// Titles and excerpts never affect identity. Conversations can share a name.
    var id: String { [kind, sid, jid ?? "", itemID ?? "", path ?? ""].joined(separator: "\u{1F}") }
    var source: SessionReferenceKind? { SessionReferenceKind(rawValue: kind) }
}

extension Array where Element == SessionReference {
    var uniqueSources: [SessionReference] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }

    mutating func toggleSource(_ reference: SessionReference) {
        if contains(where: { $0.id == reference.id }) {
            removeAll { $0.id == reference.id }
        } else {
            append(reference)
        }
    }
}

extension Step {
    /// A merge conflict doesn't invalidate the member's completed answer.
    /// Older records marked the whole card as failed and appended the merge result.
    var referenceAnswer: String? {
        guard kind == "subagent" else { return nil }
        if state == "ok" { return detail.trimmed.isEmpty ? nil : detail.trimmed }
        guard state == "error", let end = detail.range(of: "未并入主持人的副本。", options: .backwards) else { return nil }
        let answer = String(detail[..<end.lowerBound]).trimmed
        return answer.isEmpty ? nil : answer
    }

    fileprivate var referenceMember: String {
        let agent = provider.flatMap { $0.isEmpty ? nil : AgentInfo.short($0) } ?? "协作成员"
        let label = name.trimmed
        if label.isEmpty || label == agent { return agent }
        return label.hasPrefix(agent) ? label : agent + " · " + label
    }
}

extension Turn {
    fileprivate var hasReferenceContent: Bool { done && (phase == "done" || hasReplyText) }
    fileprivate var hasReplyText: Bool {
        blocks.contains { $0.kind == "text" && $0.body.contains { !$0.isWhitespace } }
    }

    /// A cancelled turn with only a prompt would silently fall back to an earlier answer in a session snapshot.
    var canBranchConversation: Bool {
        done && ((phase == "done" && prompt.contains { !$0.isWhitespace }) || hasReplyText)
    }

    fileprivate var referenceAnswer: String? {
        let text = answer.trimmed
        return done && !text.isEmpty ? text : nil
    }
    fileprivate var referenceQuestion: String { String(prompt.prefix(400)).shortened }
}

private func clipped(_ text: String, _ limit: Int) -> String {
    guard let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex), end < text.endIndex
    else { return text }
    return String(text[..<end]) + "\n…（预览已截断）"
}

private func singleLine(_ text: String) -> String {
    String(text.trimmed.prefix(180)).components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }.joined(separator: " ")
}

struct SessionReferenceCandidate: Identifiable, Sendable {
    let reference: SessionReference
    let kind: SessionReferenceKind
    let projectID, project, projectPath, session: String
    /// What this row selects, then a short part of its text.
    let source, detail: String
    let updated: TimeInterval
    fileprivate let body: [String]

    var id: String { reference.id }
    var location: String { project + " / " + session }

    /// nil when a term is missing. Names rank above matches in the text.
    fileprivate func score(_ terms: [String]) -> Int? {
        func found(_ term: String, _ text: String) -> Bool {
            text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
        }
        var total = 0
        for term in terms {
            if found(term, source) || found(term, session) || found(term, project) {
                total += 2
            } else if found(term, detail) || body.contains(where: { found(term, $0) }) {
                total += 1
            } else {
                return nil
            }
        }
        return total
    }
}

/// The field editor can deliver several commands before an asynchronous search has completed.
struct SessionReferenceBrowser {
    struct Request: Equatable {
        var text = ""
        var kind: SessionReferenceKind?
        var project = ""
        var version = 0

        func sameFilter(as other: Request) -> Bool {
            text == other.text && kind == other.kind && project == other.project
        }
    }

    enum Key: Equatable { case up, down, toggle }
    private(set) var results: [SessionReferenceCandidate] = []
    private(set) var searched: Request?
    private(set) var position = 0
    private(set) var visible = 100
    private var pending: Request?
    private var keys: [Key] = []
    private var finishAfterSelection = false
    var chosen: [SessionReference]

    init(_ selection: [SessionReference]) {
        chosen = selection.uniqueSources
    }

    var current: SessionReferenceCandidate? {
        results.indices.contains(position) ? results[position] : nil
    }

    mutating func clearPending() {
        pending = nil
        keys.removeAll()
        finishAfterSelection = false
    }

    mutating func press(_ key: Key, for request: Request) {
        guard searched == request else {
            if pending?.sameFilter(as: request) != true {
                clearPending()
                pending = request
            }
            if !finishAfterSelection { keys.append(key) }
            return
        }
        guard let current else { return }
        switch key {
        case .up: position = max(0, position - 1)
        case .down: position = min(results.count - 1, position + 1)
        case .toggle: chosen.toggleSource(current.reference)
        }
        if position >= visible { visible = position + 100 }
    }

    var hasPendingSelection: Bool { keys.contains(.toggle) }

    /// A quick ↩ followed by ⌘↩ must include the pending selection.
    mutating func canFinish(for request: Request) -> Bool {
        guard pending?.sameFilter(as: request) == true, hasPendingSelection else { return true }
        finishAfterSelection = true
        return false
    }

    @discardableResult
    mutating func replace(_ found: [SessionReferenceCandidate], for request: Request) -> Bool {
        let restore = searched?.sameFilter(as: request) == true ? current?.id : nil
        let restored = restore.flatMap { id in found.firstIndex { $0.id == id } }
        results = found
        searched = request
        position = restored ?? 0
        visible = restored == nil ? 100 : max(visible, position + 1)
        let lostFocus = restore != nil && restored == nil
        let replay = pending?.sameFilter(as: request) == true && !found.isEmpty && !lostFocus
        let commands = replay ? keys : []
        let finish = replay && finishAfterSelection
        clearPending()
        for key in commands { press(key, for: request) }
        return finish
    }

    mutating func reveal(_ id: String) -> Bool {
        guard let row = results.firstIndex(where: { $0.id == id }) else { return false }
        position = row
        visible = max(visible, position + 1)
        return true
    }

    mutating func loadMore(after id: String) {
        if visible < results.count, results[visible - 1].id == id { visible += 100 }
    }
}

/// A value snapshot, so typing never searches the live transcript on the main thread.
struct SessionReferenceIndex: Sendable {
    struct ProjectOption: Identifiable, Equatable, Sendable {
        let id, name, path: String
    }

    let candidates: [SessionReferenceCandidate]
    let projects: [ProjectOption]
    let sourceIDs: Set<String>

    /// The sheet captures only value snapshots on the main actor. Traversing completed
    /// turns, reading answer text and building the lookup set belong on the worker.
    static func prepare(
        library: Library, turns: [String: [Turn]], current: String?, selected: [SessionReference] = []
    ) async -> Self? {
        guard !Task.isCancelled else { return nil }
        let task = Task.detached(priority: .userInitiated) { () -> SessionReferenceIndex? in
            guard !Task.isCancelled else { return nil }
            let snapshot = SessionReferenceIndex(
                library: library, turns: turns, current: current, selected: selected, cancelled: { Task.isCancelled })
            return Task.isCancelled ? nil : snapshot
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The whole current conversation is already context. Its individual results can still be cited.
    init(
        library: Library, turns: [String: [Turn]], current: String? = nil, selected: [SessionReference] = [],
        cancelled: () -> Bool = { false }
    ) {
        let labels = Self.projectLabels(library.projects)
        let paths = Dictionary(library.projects.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
        var names = [String: Int]()
        for item in library.sessions { names[item.pid + "\n" + item.title, default: 0] += 1 }
        // Index just the selected cutoffs. A separate prefix for every message would be quadratic.
        var cutoffs = [String: [String: String]]()
        for ref in selected where ref.source == .session {
            if let jid = ref.jid { cutoffs[ref.sid, default: [:]][jid] = ref.title }
        }

        var rows = [SessionReferenceCandidate]()
        let sessions = library.sessions.sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.id < $1.id }
        sessionLoop: for item in sessions {
            if cancelled() { break }
            let project = labels[item.pid] ?? "未知项目"
            let repeated = names[item.pid + "\n" + item.title, default: 0] > 1
            let session = repeated ? item.title + " #" + item.id.prefix(6) : item.title
            func add(
                _ kind: SessionReferenceKind, _ source: String, _ detail: String, updated: TimeInterval,
                body: [String], jid: String? = nil, itemID: String? = nil, path: String? = nil
            ) {
                let location = project + " / " + session
                rows.append(
                    SessionReferenceCandidate(
                        reference: SessionReference(
                            sid: item.id, kind: kind.rawValue,
                            title: kind == .session ? (jid == nil ? location : source) : location + " · " + source,
                            jid: jid, itemID: itemID, path: path),
                        kind: kind, projectID: item.pid, project: project, projectPath: paths[item.pid] ?? "",
                        session: session, source: source, detail: singleLine(detail), updated: updated, body: body))
            }

            let history = (turns[item.id] ?? []).filter(\.done)
            let useful = history.filter(\.hasReferenceContent)
            if item.id != current, let last = useful.last {
                let text = useful.flatMap { turn in
                    [turn.prompt] + turn.blocks.filter { $0.kind == "text" }.map(\.body)
                }
                add(
                    .session, session, "\(useful.count) 轮 · 最近：" + last.referenceQuestion, updated: item.updated,
                    body: text + [item.importedLabel ?? ""])
            }
            if let origin = item.imported, origin.count > 0 {
                add(
                    .imported, origin.label + " 导入原文", "\(origin.count) 条消息" + (origin.partial ? " · 部分内容" : ""),
                    updated: item.updated, body: [item.importedLabel ?? "", origin.native])
            }
            for turn in history.reversed() {
                if cancelled() { break sessionLoop }
                let time = turn.ended > 0 ? turn.ended : turn.started
                let question = turn.referenceQuestion
                if let title = cutoffs[item.id]?[turn.jid], turn.hasReferenceContent {
                    add(
                        .session, title, "快照截至「\(question)」", updated: time,
                        body: [turn.prompt] + turn.blocks.filter { $0.kind == "text" }.map(\.body), jid: turn.jid)
                }
                if let answer = turn.referenceAnswer {
                    add(
                        .reply, "\(turn.person) 回答「\(question)」", answer, updated: time,
                        body: [turn.prompt, answer], jid: turn.jid)
                }
                for step in turn.blocks {
                    guard let answer = step.referenceAnswer else { continue }
                    add(
                        .member, turn.memberTitle(step, name: step.referenceMember), answer, updated: time, body: [step.body, answer],
                        jid: turn.jid, itemID: step.id)
                }
                for check in (turn.verifications ?? []).reversed() where check.state != "running" {
                    add(
                        .check, check.checkTitle + " · " + singleLine(check.command), check.output,
                        updated: check.ended > 0 ? check.ended : time, body: [check.command, check.output],
                        jid: turn.jid, itemID: check.id)
                }
                for file in turn.files where !file.binary {
                    if cancelled() { break sessionLoop }
                    add(
                        .change, file.path, "\(file.label) · +\(file.plus) −\(file.minus) · \(question)",
                        updated: time, body: [turn.prompt], jid: turn.jid, path: file.path)
                }
            }
        }
        if cancelled() {
            candidates = []
            projects = []
            sourceIDs = []
            return
        }
        var seen = Set<String>()
        candidates = rows.filter { seen.insert($0.id).inserted }
        sourceIDs = seen
        let used = Set(candidates.map(\.projectID))
        projects = library.projects.filter { used.contains($0.id) }.map {
            ProjectOption(id: $0.id, name: labels[$0.id] ?? $0.name, path: $0.path)
        }
    }

    func matches(_ query: String, kind: SessionReferenceKind? = nil, projectID: String? = nil)
        -> [SessionReferenceCandidate]
    {
        let terms = query.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        guard !Task.isCancelled else { return [] }
        if terms.isEmpty, kind == nil, projectID == nil { return candidates }
        var hits: [(offset: Int, score: Int)] = []
        for (offset, item) in candidates.enumerated() {
            if Task.isCancelled { return [] }
            guard kind == nil || item.kind == kind, projectID == nil || item.projectID == projectID,
                let score = item.score(terms)
            else { continue }
            hits.append((offset, score))
        }
        if !terms.isEmpty { hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.offset < $1.offset } }
        return hits.map { candidates[$0.offset] }
    }

    /// Runs outside the caller's actor and follows cancellation of the caller's task.
    func search(_ query: String, kind: SessionReferenceKind?, projectID: String?) async
        -> [SessionReferenceCandidate]
    {
        matches(query, kind: kind, projectID: projectID)
    }

    /// Add the parent folder only when two projects have the same name.
    private static func projectLabels(_ projects: [Project]) -> [String: String] {
        var labels = [String: String]()
        for group in Dictionary(grouping: projects, by: \.name).values {
            let parents = group.map { ($0.path as NSString).deletingLastPathComponent }
            let short = parents.map { ($0 as NSString).lastPathComponent }
            let distinct = Set(short).count == group.count
            for (index, project) in group.enumerated() {
                let parent = distinct ? short[index] : (parents[index] as NSString).abbreviatingWithTildeInPath
                labels[project.id] = group.count == 1 ? project.name : "\(project.name)（\(parent)）"
            }
        }
        return labels
    }
}

private extension Conversation {
    /// The first submission takes precedence even when it carries no references.
    func initialReferences(first: Turn?, pending: @autoclosure () -> Submission?) -> [SessionReference] {
        if let first { return first.sessionRefs ?? [] }
        if let pending = pending() { return pending.sessionRefs ?? [] }
        return draft.sessionRefs ?? []
    }
}

/// A read-only, project-local view of the existing branch registrations. A normal
/// citation alone never creates an edge. No graph or duplicated transcript is saved.
struct ConversationTree: Sendable {
    struct Round: Identifiable, Sendable {
        let sid, id, question: String
        let number: Int
        var label: String { "第 \(number) 轮 · " + question }
    }

    struct Node: Identifiable, Sendable {
        let id, name, model, status, prompt: String
        let archived, failed: Bool
        let count: Int
        let rounds: [Round]
        let conclusion: String
        let answerRound, fileRound, checkRound: Round?
        let fileStatus: String?
        let files: [Change]
        let checks: [CandidateCheck]
        var parent: Round?
        var children: [String] = []

        fileprivate func matches(_ terms: [String]) -> Bool {
            let texts = [name, model, status, prompt, parent?.question ?? "", conclusion, id]
            return terms.allSatisfy { term in
                texts.contains { $0.localizedStandardContains(term) }
                    || files.contains { $0.path.localizedStandardContains(term) }
                    || checks.contains {
                        $0.command.localizedStandardContains(term) || $0.checkTitle.localizedStandardContains(term)
                            || $0.workflowName?.localizedStandardContains(term) == true
                    }
            }
        }
    }

    struct FileRow: Identifiable, Sendable {
        let id: Data
        let path: String
        var left, right: Change?
    }

    /// Compare recorded paths and edit counts. Equal counts do not imply identical patches.
    static func compare(_ left: Node, _ right: Node) -> [FileRow] {
        var paths = [Data: FileRow]()
        for file in left.files {
            let key = Data(file.path.utf8)
            paths[key] = FileRow(id: key, path: file.path, left: file)
        }
        for file in right.files {
            let key = Data(file.path.utf8)
            paths[key, default: FileRow(id: key, path: file.path)].right = file
        }
        return paths.values.sorted { $0.id.lexicographicallyPrecedes($1.id) }
    }

    private(set) var nodes = [String: Node]()
    private(set) var roots = [String]()

    init(projectID: String, library: Library, turns: [String: [Turn]], cancelled: () -> Bool = { false }) {
        guard !cancelled() else { return }
        var seen = Set<String>()
        let sessions = library.sessions.filter { $0.pid == projectID && seen.insert($0.id).inserted }.sorted {
            $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated
        }
        let counts = Dictionary(grouping: sessions, by: \.title).mapValues(\.count)
        var pending = [String: Submission]()
        for item in library.pending where pending[item.sid] == nil { pending[item.sid] = item }
        var references = [String: [SessionReference]]()
        for session in sessions {
            guard !cancelled() else { return }
            let id = session.id
            let history = turns[id] ?? []
            let request = pending[id]
            references[id] = session.initialReferences(first: history.first, pending: request)
            // Match the engine's snapshot order even when equal-time turns arrived out of order.
            let rows = history.sorted { $0.started == $1.started ? $0.jid < $1.jid : $0.started < $1.started }
            func round(_ i: Int) -> Round {
                Round(sid: id, id: rows[i].jid, question: rows[i].referenceQuestion, number: i + 1)
            }
            let last = rows.last
            let answer = rows.lastIndex { $0.done && $0.hasReplyText }
            let files = rows.lastIndex { !$0.files.isEmpty }
            let checks = rows.lastIndex { $0.verifications?.isEmpty == false }
            let title = session.title + (counts[session.title, default: 0] > 1 ? " #\(id.prefix(6))" : "")
            let agent = last?.person ?? AgentInfo.short(session.options.agent)
            let model = last.flatMap { $0.liveModel.isEmpty ? $0.model : $0.liveModel } ?? session.options.model
            let status = request != nil ? "待发送" : last?.title ?? (session.draft.isBlank ? "空对话" : "草稿")
            nodes[id] = Node(
                id: id, name: title, model: model.isEmpty ? agent : "\(agent) · \(model)", status: status,
                prompt: singleLine(request?.prompt ?? last?.prompt ?? session.draft.text),
                archived: session.archived, failed: last?.failure == true, count: rows.count,
                rounds: rows.indices.filter { rows[$0].canBranchConversation }.map(round),
                conclusion: answer.map { clipped(rows[$0].answer.trimmed, 600) } ?? "",
                answerRound: answer.map(round), fileRound: files.map(round), checkRound: checks.map(round),
                fileStatus: files.flatMap { rows[$0].merge == "none" ? nil : rows[$0].mergeTitle },
                files: files.map { rows[$0].files } ?? [], checks: checks.flatMap { rows[$0].verifications } ?? [])
        }
        for source in sessions {
            guard !cancelled() else { return }
            guard let registrations = source.branchSessionIDs, let parent = nodes[source.id] else { continue }
            for round in parent.rounds {
                for child in registrations[round.id] ?? [] where child != parent.id && nodes[child]?.parent == nil {
                    guard references[child]?.contains(where: {
                        $0.source == .session && $0.sid == parent.id && $0.jid == round.id
                    }) == true else { continue }
                    nodes[child]?.parent = round
                    nodes[parent.id]?.children.append(child)
                }
            }
        }
        // Corrupt or hand-edited records can contain cycles. Break one edge per
        // cycle in this snapshot alone, preserving every reachable conversation.
        var finished = Set<String>()
        for session in sessions where !finished.contains(session.id) {
            var path = Set<String>()
            var id = session.id
            while !finished.contains(id), let parent = nodes[id]?.parent {
                guard path.insert(id).inserted else {
                    nodes[id]?.parent = nil
                    nodes[parent.sid]?.children.removeAll { $0 == id }
                    break
                }
                id = parent.sid
            }
            finished.formUnion(path)
        }
        roots = sessions.compactMap { nodes[$0.id]?.parent == nil ? $0.id : nil }
    }

    struct Row: Identifiable, Sendable {
        let id: String
        let depth: Int
        /// True for levels with more siblings below. Bound the drawing gutter, never the tree.
        let guides: [Bool]
        let matched: Bool
    }

    func rows(query: String = "", collapsed: Set<String> = []) -> [Row] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let matches: Set<String> = terms.isEmpty ? [] : Set(nodes.values.filter { $0.matches(terms) }.map(\.id))
        var visible = Set<String>()
        for match in matches {
            var id = match
            while visible.insert(id).inserted, let parent = nodes[id]?.parent { id = parent.sid }
        }
        var stack = roots.reversed().compactMap { id -> Row? in
            guard terms.isEmpty || visible.contains(id) else { return nil }
            return Row(id: id, depth: 0, guides: [], matched: matches.contains(id))
        }
        var result = [Row]()
        while let row = stack.popLast() {
            result.append(row)
            guard let node = nodes[row.id], !terms.isEmpty || !collapsed.contains(node.id) else { continue }
            var more = false
            for child in node.children.reversed() where terms.isEmpty || visible.contains(child) {
                stack.append(Row(id: child, depth: row.depth + 1, guides: Array(row.guides.suffix(6)) + [more],
                                 matched: matches.contains(child)))
                more = true
            }
        }
        return result
    }
}

@MainActor extension Workspace {
    /// Changes when a source appears, finishes or is renamed, but not for each streamed token.
    var sessionReferenceRevision: Int {
        var hash = Hasher()
        // The turn store already sees every completion, correction and retry.
        // A partial response should not rehash all the finished verifications.
        hash.combine(referenceRevision)
        for project in library.projects { hash.combine(project.path) }
        for item in library.sessions {
            hash.combine(item.id)
            hash.combine(item.pid)
            hash.combine(item.label)
            hash.combine(item.imported?.count)
        }
        return hash.finalize()
    }

    func sessionReferenceIndex() -> SessionReferenceIndex {
        SessionReferenceIndex(library: library, turns: turns, current: library.selected, selected: draft.sessionRefs ?? [])
    }

    /// Start a separate conversation. The engine resolves the anchored snapshot when the user sends the draft.
    func branchConversation(from turn: Turn) {
        guard library.selected == turn.sid, let source = conversation(turn.sid) else { return }
        branchConversation(sid: turn.sid, jid: turn.jid, projectID: source.pid)
    }

    /// A tree selection can point to an unopened sibling. Revalidate before use
    /// without activating, unarchiving or marking the source as read.
    @discardableResult
    func branchConversation(sid: String, jid: String, projectID: String) -> Bool {
        guard let index = library.sessions.firstIndex(where: { $0.id == sid && $0.pid == projectID }),
            let anchor = indexedTurn(jid, in: sid), anchor.canBranchConversation
        else { return false }
        let source = library.sessions[index]
        let reference = SessionReference(
            sid: source.id, kind: SessionReferenceKind.session.rawValue,
            title: "快照 · \(source.title) · 截至「\(anchor.referenceQuestion)」", jid: anchor.jid)
        let child = Conversation(pid: source.pid, options: source.options, draft: Draft(sessionRefs: [reference]))
        var next = library
        var branches = source.branchSessionIDs ?? [:]
        branches[anchor.jid, default: []].append(child.id)
        next.sessions[index].branchSessionIDs = branches
        next.sessions.append(child)
        library = next
        select(child.id)
        if save() {
            let extra = source.imported == nil ? "" : "导入原文需单独引用。"
            tell("已新建分支。发送时会引用截至这轮的对话快照，使用项目当前文件。" + extra)
        }
        return true
    }

    /// Read only explicit children. Removing the citation before the first send detaches the draft.
    func conversationBranches(from turn: Turn) -> [Conversation] {
        guard let source = conversation(turn.sid), let ids = source.branchSessionIDs?[turn.jid] else { return [] }
        return ids.compactMap { sid in
            guard let child = conversation(sid), child.pid == source.pid, child.id != source.id else { return nil }
            let refs = child.initialReferences(first: turns[sid]?.first, pending: library.pending.first { $0.sid == sid })
            guard refs.contains(where: {
                $0.source == .session && $0.sid == source.id && $0.jid == turn.jid
            }) else { return nil }
            return child
        }
    }

    private func referenceTurn(_ reference: SessionReference) -> Turn? {
        guard let jid = reference.jid else { return nil }
        return indexedTurn(jid, in: reference.sid)
    }

    /// Whether the original still exists. A sent reference doesn't need it to show its excerpt.
    func hasReferenceSource(_ reference: SessionReference) -> Bool {
        guard let session = conversation(reference.sid) else { return false }
        switch reference.source {
        case .imported: return session.imported != nil
        case .change:
            guard let path = reference.path else { return false }
            return referenceTurn(reference)?.files.contains { $0.path.utf8.elementsEqual(path.utf8) } == true
        case .session where reference.jid != nil: return referenceTurn(reference)?.hasReferenceContent == true
        case .session, .reply, .member, .check: return referenceText(reference) != nil
        case nil: return false
        }
    }

    /// Opt in to editing excerpts directly, independently of the structured snapshot.
    /// Keep the link and make the quoted material visible and editable before sending.
    func draftQuotingBranch(_ reference: SessionReference) -> String? {
        guard reference.source == .session, reference.jid != nil,
            draft.sessionRefs?.contains(where: { $0.id == reference.id }) == true,
            let recent = referenceText(reference, explainSnapshot: false)
        else { return nil }
        let block = ("分支摘录 · " + reference.title + "\n\n" + recent)
            .components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
        let current = draft.text
        if current.contains(block) { return current }
        return (current.isEmpty ? "" : current + "\n\n") + block + "\n\n"
    }

    /// Text already in memory. Patches and imported transcripts use referencePreview.
    func referenceText(_ reference: SessionReference, explainSnapshot: Bool = true) -> String? {
        guard conversation(reference.sid) != nil else { return nil }
        switch reference.source {
        case .session:
            var rows = turns[reference.sid] ?? []
            if let jid = reference.jid {
                guard let end = referenceTurn(reference), end.hasReferenceContent else { return nil }
                // The engine orders by (started, jid). UI arrival order can differ for equal times.
                rows = rows.filter {
                    $0.project == end.project && ($0.started < end.started || ($0.started == end.started && $0.jid <= jid))
                }
                if rows.last?.jid != jid {
                    rows.sort { $0.started != $1.started ? $0.started < $1.started : $0.jid < $1.jid }
                }
            }
            rows = rows.filter(\.hasReferenceContent)
            guard !rows.isEmpty else { return nil }
            let recent = rows.suffix(6).map { turn in
                let question = turn.prompt.trimmed.isEmpty ? "（图片或附件）" : clipped(turn.prompt.trimmed, 1_200)
                return "用户：\n\(question)\n\n\(turn.person)：\n"
                    + (turn.referenceAnswer.map { clipped($0, 2_400) } ?? "（没有文字回答）")
            }.joined(separator: "\n\n")
            let cutoff = reference.jid == nil || !explainSnapshot ? "" : "发送时会保存截至这轮的对话摘要和近期问答。文件以项目当前内容为准。\n\n"
            return cutoff + (rows.count > 6 ? "预览最近 6 轮，共 \(rows.count) 轮。\n\n" : "") + recent
        case .reply:
            guard let turn = referenceTurn(reference), let answer = turn.referenceAnswer else { return nil }
            return clipped(answer, 20_000)
        case .member:
            let step = referenceTurn(reference)?.blocks.first { $0.id == reference.itemID && $0.kind == "subagent" }
            return step?.referenceAnswer.map { clipped($0, 20_000) }
        case .check:
            guard let check = referenceTurn(reference)?.verifications?.first(where: { $0.id == reference.itemID }),
                check.state != "running"
            else { return nil }
            var lines = [check.checkTitle, "$ " + check.command]
            if let code = check.exitCode { lines.append("退出码 \(code)") }
            if !check.output.isEmpty { lines.append("\n" + check.output) }
            return clipped(lines.joined(separator: "\n"), 20_000)
        case .change, .imported, nil: return nil
        }
    }

    func referencePreview(_ reference: SessionReference) async -> String? {
        switch reference.source {
        case .change: return await referencePatch(reference).map { clipped($0, 20_000) }
        case .imported:
            guard let origin = library.sessions.first(where: { $0.id == reference.sid })?.imported else { return nil }
            let root = Identity.root
            let sid = reference.sid
            return await Task.detached(priority: .userInitiated) { () -> String? in
                guard let messages = try? ImportedTranscript.read(root: root, sid: sid, origin: origin),
                    !messages.isEmpty
                else { return nil }
                let text = messages.suffix(12).map { message in
                    (message.role == .user ? "用户" : origin.label) + "：\n" + clipped(message.text.trimmed, 2_000)
                }.joined(separator: "\n\n")
                return messages.count > 12 ? "预览最近 12 条，共 \(messages.count) 条。\n\n" + text : text
            }.value
        case .session, .reply, .member, .check, nil: return referenceText(reference)
        }
    }

    /// Share an existing read, without changing the file open in the inspector.
    private func referencePatch(_ reference: SessionReference) async -> String? {
        guard ready, hasReferenceSource(reference), let jid = reference.jid, let path = reference.path
        else { return nil }
        let key = PendingPhoneDiff.key(jid, path)
        return await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            if let waiting = pendingDiff[key] {
                waiting.readers.append(continuation)
                return
            }
            let pending = PendingPhoneDiff()
            pending.readers.append(continuation)
            pendingDiff[key] = pending
            bridge.post(["op": "diff", "jid": jid, "path": path])
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak pending] in
                guard let self, let pending, self.pendingDiff[key] === pending else { return }
                self.pendingDiff.removeValue(forKey: key)?.finish(nil)
            }
        }
    }

    @discardableResult
    func showSessionReference(_ reference: SessionReference) -> Bool {
        guard library.sessions.contains(where: { $0.id == reference.sid }) else {
            tell("原对话已删除，已发送的引用正文仍可查看。")
            return false
        }
        select(reference.sid)
        guard let turn = referenceTurn(reference) else {
            if reference.jid != nil { tell("找不到原消息，已打开所在对话。") }
            return true
        }
        revealTurnID = turn.id
        if reference.source == .change, let path = reference.path,
            turn.files.contains(where: { $0.path.utf8.elementsEqual(path.utf8) })
        {
            inspect(turn, path: path)
        }
        return true
    }
}

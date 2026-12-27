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
    fileprivate var hasReferenceContent: Bool { done && (phase == "done" || referenceAnswer != nil) }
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
    static func prepare(library: Library, turns: [String: [Turn]], current: String?) async -> Self? {
        guard !Task.isCancelled else { return nil }
        let task = Task.detached(priority: .userInitiated) { () -> SessionReferenceIndex? in
            guard !Task.isCancelled else { return nil }
            let snapshot = SessionReferenceIndex(
                library: library, turns: turns, current: current, cancelled: { Task.isCancelled })
            return Task.isCancelled ? nil : snapshot
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// The whole current conversation is already context. Its individual results can still be cited.
    init(library: Library, turns: [String: [Turn]], current: String? = nil, cancelled: () -> Bool = { false }) {
        let labels = Self.projectLabels(library.projects)
        let paths = Dictionary(library.projects.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
        var names = [String: Int]()
        for item in library.sessions { names[item.pid + "\n" + item.title, default: 0] += 1 }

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
                            title: kind == .session ? location : location + " · " + source,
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
        SessionReferenceIndex(library: library, turns: turns, current: library.selected)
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
        case .session, .reply, .member, .check: return referenceText(reference) != nil
        case nil: return false
        }
    }

    /// Text already in memory. Patches and imported transcripts use `referencePreview`.
    func referenceText(_ reference: SessionReference) -> String? {
        guard conversation(reference.sid) != nil else { return nil }
        switch reference.source {
        case .session:
            var rows = turns[reference.sid] ?? []
            if let jid = reference.jid {
                guard let end = rows.firstIndex(where: { $0.jid == jid }) else { return nil }
                rows = Array(rows[...end])
            }
            rows = rows.filter(\.hasReferenceContent)
            guard !rows.isEmpty else { return nil }
            let recent = rows.suffix(6).map { turn in
                let question = turn.prompt.trimmed.isEmpty ? "（图片或附件）" : clipped(turn.prompt.trimmed, 1_200)
                return "用户：\n\(question)\n\n\(turn.person)：\n"
                    + (turn.referenceAnswer.map { clipped($0, 2_400) } ?? "（没有文字回答）")
            }.joined(separator: "\n\n")
            return rows.count > 6 ? "预览最近 6 轮，共 \(rows.count) 轮。\n\n" + recent : recent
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

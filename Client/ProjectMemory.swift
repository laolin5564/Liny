import Foundation

enum MemoryPolicy: String, Codable, CaseIterable {
    case relevant, always, disabled

    var title: String {
        switch self {
        case .relevant: return "按相关度"
        case .always: return "每次引用"
        case .disabled: return "停用"
        }
    }
}

enum MemoryScope: String, Codable, CaseIterable {
    case project, personal

    var title: String { self == .project ? "本项目" : "个人偏好" }
}

/// A submission owns this exact snapshot. Never resolve old turns against today's library.
struct MemoryReference: Codable, Identifiable, Equatable {
    let id, title, body: String
    let revision: Int
    var sourceJID: String?
    var sourceSID: String?

    // An automatic title repeats the first sentence. Keep it for retrieval,
    // but show the original text once in the list, history and citations.
    var displayHeading: String? {
        title.isEmpty || title == body || title == body.shortened ? nil : title
    }
}

struct MemoryRevision: Codable, Equatable, Identifiable {
    let reference: MemoryReference
    let scope: MemoryScope
    let policy: MemoryPolicy
    let updated: TimeInterval
    // Older revisions did not record the project that owned this version.
    var pid: String?
    var id: Int { reference.revision }
}

struct ProjectMemory: Codable, Identifiable, Equatable {
    var id = Identity.new()
    var pid: String
    var title: String
    var body: String
    var policy: MemoryPolicy = .relevant
    var scope: MemoryScope = .project
    var sourceJID: String?
    var sourceSID: String?
    var revision = 1
    var updated = Date.now.timeIntervalSince1970
    var history: [MemoryRevision] = []

    var reference: MemoryReference {
        MemoryReference(
            id: id, title: title, body: body, revision: revision, sourceJID: sourceJID, sourceSID: sourceSID)
    }

    var version: MemoryRevision {
        MemoryRevision(reference: reference, scope: scope, policy: policy, updated: updated, pid: pid)
    }

    func applies(to project: Project) -> Bool { scope == .personal || pid == project.id }

    /// A round trip through "本项目" must not move a personal preference to
    /// the project from which its editor happened to be opened.
    mutating func setScope(projectID: String?, originalID: String) {
        scope = projectID == nil ? .personal : .project
        pid = projectID ?? originalID
    }

    /// Keep automatic titles empty while editing, including a message saved for
    /// the first time. Saving then derives the title from the final body.
    var editable: ProjectMemory {
        var entry = self
        if title == body.shortened { entry.title = "" }
        return entry
    }

    /// Restoring changes the editable draft. Saving it creates a new revision,
    /// so both the current version and previously sent citations stay available.
    func restoring(_ version: MemoryRevision) -> ProjectMemory {
        var entry = self
        entry.title = version.reference.title
        entry.body = version.reference.body
        entry.pid = version.pid ?? pid
        entry.scope = version.scope
        entry.policy = version.policy
        entry.sourceSID = version.reference.sourceSID
        entry.sourceJID = version.reference.sourceJID
        return entry
    }

    /// Keep the original identity and policy when a new message corrects an older decision.
    func corrected(by message: ProjectMemory) -> ProjectMemory {
        var entry = self
        entry.body = message.body
        if title == body.shortened { entry.title = message.body.shortened }
        entry.sourceSID = message.sourceSID
        entry.sourceJID = message.sourceJID
        return entry
    }
}

struct MemoryEditorRequest: Identifiable {
    let id = Identity.new()
    let project: Project
    var draft: ProjectMemory?
}

/// On-device matching. Words cover English identifiers. Overlapping Han pairs also cover
/// new product names and short Chinese technical terms not in a system dictionary.
struct MemoryIndex {
    private struct Posting {
        let row: Int
        let weight: Int
    }

    let projectID: String
    private let memories: [ProjectMemory]
    private let always: [MemoryReference]
    private let postings: [String: [Posting]]

    init(project: Project, memories: [ProjectMemory]) {
        projectID = project.id
        self.memories = memories
        var pinned = [Int]()
        var postings = [String: [Posting]]()
        for (row, item) in memories.enumerated() {
            guard item.applies(to: project), item.policy != .disabled, !item.body.trimmed.isEmpty else { continue }
            if item.policy == .always {
                pinned.append(row)
                continue
            }
            // Each unique term contributes once per field, even when the title
            // was automatically derived from the first sentence of the body.
            let title = Self.terms(item.title)
            let body = item.title == item.body ? title : Self.terms(item.body)
            for term in title { postings[term, default: []].append(Posting(row: row, weight: 3)) }
            for term in body { postings[term, default: []].append(Posting(row: row, weight: 1)) }
        }
        self.postings = postings
        always = pinned.sorted { memories[$0].precedes(memories[$1]) }.map { memories[$0].reference }
    }

    func references(query: String) -> [MemoryReference] {
        guard !postings.isEmpty else { return always }
        var scores = [Int: Int]()
        for term in Self.terms(query) {
            guard let matches = postings[term] else { continue }
            for match in matches { scores[match.row, default: 0] += match.weight }
        }
        guard !scores.isEmpty else { return always }
        let ranked = scores.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            return memories[a.key].precedes(memories[b.key])
        }
        return always + ranked.map { memories[$0.key].reference }
    }

    // Share the most recent immutable index between the composer and submission.
    // Array equality is constant time for the same copy-on-write storage. Check the
    // entire snapshot as scope, policy, source and content can all change in place.
    @MainActor private static var recent: Self?

    func matches(project: Project, memories: [ProjectMemory]) -> Bool {
        project.id == projectID && self.memories == memories
    }

    @MainActor static func lookup(project: Project, memories: [ProjectMemory]) -> Self {
        if let recent, recent.matches(project: project, memories: memories) { return recent }
        let index = Self(project: project, memories: memories)
        recent = index
        return index
    }

    @MainActor static func prepare(project: Project, memories: [ProjectMemory]) async -> Self? {
        if let recent, recent.matches(project: project, memories: memories) { return recent }
        let index = await build(project: project, memories: memories)
        guard !Task.isCancelled else { return nil }
        recent = index
        return index
    }

    private static func build(project: Project, memories: [ProjectMemory]) async -> Self {
        Self(project: project, memories: memories)
    }

    // Separate common request phrases before making pairs. Otherwise unrelated tasks
    // starting with “这个项目的…” would both match “个项” and “目的”.
    private static let filler = try? NSRegularExpression(
        pattern: "如何|可以|为什么|什么|是否|这个|那个|一下|一个|一些|需要|帮我|我们|项目|请问|现在|怎么|继续"
            + "|使用|进行|检查|处理|问题|当前|能否|应该|不要|[的了呢吗]|^请(?!求)")
    private static let stop: Set<String> = [
        "the", "and", "for", "are", "how", "what", "why", "with", "this", "that", "project", "please", "check",
        "can", "you", "use", "using", "from", "into", "should", "on", "of", "in", "as", "to", "an", "is", "it",
    ]

    private static func terms(_ text: String) -> Set<String> {
        let folded = text.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        let clean =
            filler?.stringByReplacingMatches(
                in: folded, range: NSRange(folded.startIndex..., in: folded), withTemplate: " ") ?? folded
        var words = Set<String>()
        var previousHan: Character?
        var word = ""
        var prefix = ""
        func finishWord() {
            if word.count > 1 { words.insert(word.lowercased()) }
            if !prefix.isEmpty { words.insert((prefix + word).lowercased()) }
            prefix = ""
            word = ""
        }
        for character in clean {
            let value = character.unicodeScalars.first!.value
            switch value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x323AF:
                finishWord()
                if let previousHan { words.insert(String([previousHan, character])) }
                previousHan = character
            default:
                previousHan = nil
                if character.isLetter || character.isNumber {
                    if character.isUppercase && word.last?.isLowercase == true {
                        if word.count > 1 { words.insert(word.lowercased()) }
                        prefix += word
                        word = ""
                    }
                    word.append(character)
                } else {
                    finishWord()
                }
            }
        }
        finishWord()
        return words.subtracting(stop)
    }
}

extension ProjectMemory {
    fileprivate func precedes(_ other: Self) -> Bool {
        updated != other.updated ? updated > other.updated : id < other.id
    }
}

struct MemoryFilter: Equatable {
    var query = ""
    var scope: MemoryScope?

    var words: [String] { query.split(whereSeparator: \.isWhitespace).map(String.init) }

    func includes(_ item: ProjectMemory) -> Bool { includes(item, terms: words) }

    private func includes(_ item: ProjectMemory, terms: [String]) -> Bool {
        if let scope, scope != item.scope { return false }
        return terms.allSatisfy {
            item.title.localizedStandardContains($0) || item.body.localizedStandardContains($0)
        }
    }

    func matching(_ items: [ProjectMemory]) async -> [ProjectMemory] {
        let terms = words
        if terms.isEmpty && scope == nil { return items }
        var found = [ProjectMemory]()
        for item in items {
            if Task.isCancelled { return [] }
            if includes(item, terms: terms) { found.append(item) }
        }
        return found
    }

    /// A match deep in a long note should be visible before opening the editor.
    /// Slice by Character to preserve composed accents and emoji at both ends.
    func snippet(in text: String) -> String {
        var start = text.startIndex
        for term in words {
            guard let match = text.localizedStandardRange(of: term) else { continue }
            start = text.index(match.lowerBound, offsetBy: -8, limitedBy: text.startIndex) ?? text.startIndex
            break
        }
        let end = text.index(start, offsetBy: 96, limitedBy: text.endIndex) ?? text.endIndex
        let line = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start == text.startIndex ? "" : "…") + line + (end == text.endIndex ? "" : "…")
    }
}

/// Keep the selected identity across a re-sort. After deletion keep the next
/// neighbour in view, or fall back to the previous one at the end of the list.
struct MemoryResults {
    private(set) var items: [ProjectMemory] = []
    private(set) var selected = 0

    var current: ProjectMemory? { items.indices.contains(selected) ? items[selected] : nil }

    mutating func replace(_ values: [ProjectMemory], reset: Bool, prefer id: String? = nil) {
        let target = id ?? (reset ? nil : current?.id)
        items = values
        let position = target.flatMap { key in values.firstIndex { $0.id == key } }
        select(position ?? (reset ? 0 : selected))
    }

    mutating func select(_ index: Int) {
        selected = max(0, min(index, items.count - 1))
    }
}

@MainActor extension Workspace {
    func memories(in project: Project) -> [ProjectMemory] {
        (library.projectMemories ?? []).filter { $0.applies(to: project) }.sorted { $0.precedes($1) }
    }

    func memoryReferences(project: Project, query: String) -> [MemoryReference] {
        MemoryIndex.lookup(project: project, memories: library.projectMemories ?? []).references(query: query)
    }

    func openProjectMemory(_ project: Project? = nil) {
        do {
            let folder = try project ?? currentProject ?? scratch()
            memorySheet = MemoryEditorRequest(project: folder)
        } catch { tell(error.localizedDescription) }
    }

    func remember(_ turn: Turn, text: String? = nil) {
        guard let session = library.sessions.first(where: { $0.id == turn.sid }), let folder = project(session.pid)
        else {
            tell("找不到这条消息所属的项目。")
            return
        }
        let answer = turn.answer.trimmed
        let body = text?.trimmed ?? (answer.isEmpty ? turn.prompt.trimmed : answer)
        let entry = ProjectMemory(
            pid: folder.id, title: body.isEmpty ? "" : body.shortened, body: body, sourceJID: turn.id,
            sourceSID: turn.sid)
        memorySheet = MemoryEditorRequest(project: folder, draft: entry)
    }

    @discardableResult
    func saveProjectMemory(_ value: ProjectMemory) -> Bool {
        var item = value
        item.body = item.body.trimmed
        guard !item.body.isEmpty else { return false }
        item.title = item.title.trimmed.isEmpty ? item.body.shortened : item.title.trimmed
        var rows = library.projectMemories ?? []
        if let index = rows.firstIndex(where: { $0.id == item.id }) {
            let previous = rows[index]
            item.revision = previous.revision
            item.updated = previous.updated
            item.history = previous.history
            if item == previous { return true }
            item.history.append(previous.version)
            item.revision += 1
            item.updated = Date.now.timeIntervalSince1970
            rows[index] = item
        } else {
            item.updated = Date.now.timeIntervalSince1970
            rows.append(item)
        }
        return persistMemories(rows)
    }

    @discardableResult
    func deleteProjectMemory(_ item: ProjectMemory) -> Bool {
        persistMemories((library.projectMemories ?? []).filter { $0.id != item.id })
    }

    private func persistMemories(_ rows: [ProjectMemory]) -> Bool {
        let previous = library.projectMemories
        library.projectMemories = rows.isEmpty ? nil : rows
        guard save() else {
            library.projectMemories = previous
            return false
        }
        return true
    }

    func memorySource(_ reference: MemoryReference) -> Turn? {
        guard let sid = reference.sourceSID, let jid = reference.sourceJID,
            library.sessions.contains(where: { $0.id == sid })
        else { return nil }
        return turns[sid]?.first { $0.id == jid }
    }

    func showMemorySource(_ reference: MemoryReference) {
        guard let original = memorySource(reference) else {
            tell("找不到原始消息。")
            return
        }
        memorySheet = nil
        select(original.sid)
        revealTurnID = original.id
    }
}

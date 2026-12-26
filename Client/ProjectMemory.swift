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
        MemoryRevision(reference: reference, scope: scope, policy: policy, updated: updated)
    }

    func applies(to project: Project) -> Bool { scope == .personal || pid == project.id }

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
    private struct Entry {
        let reference: MemoryReference
        let always: Bool
        let title, body: Set<String>
        let updated: TimeInterval
    }

    let projectID: String
    private let entries: [Entry]

    init(project: Project, memories: [ProjectMemory]) {
        projectID = project.id
        entries = memories.compactMap { item in
            guard item.applies(to: project), item.policy != .disabled, !item.body.trimmed.isEmpty else { return nil }
            let always = item.policy == .always
            return Entry(
                reference: item.reference, always: always, title: always ? [] : Self.terms(item.title),
                body: always ? [] : Self.terms(item.body), updated: item.updated)
        }
    }

    func references(query: String) -> [MemoryReference] {
        guard !entries.isEmpty else { return [] }
        let terms = Self.terms(query)
        var hits: [(entry: Entry, score: Int)] = []
        for entry in entries {
            let score =
                entry.always
                ? Int.max : 3 * terms.intersection(entry.title).count + terms.intersection(entry.body).count
            if score > 0 { hits.append((entry, score)) }
        }
        hits.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.entry.updated != b.entry.updated { return a.entry.updated > b.entry.updated }
            return a.entry.reference.id < b.entry.reference.id
        }
        return hits.map(\.entry.reference)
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

@MainActor extension Workspace {
    func memories(in project: Project) -> [ProjectMemory] {
        (library.projectMemories ?? []).filter { $0.applies(to: project) }.sorted {
            $0.updated != $1.updated ? $0.updated > $1.updated : $0.id < $1.id
        }
    }

    func memoryReferences(project: Project, query: String) -> [MemoryReference] {
        MemoryIndex(project: project, memories: library.projectMemories ?? []).references(query: query)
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
            if item.title == previous.title && previous.title == previous.body.shortened {
                item.title = item.body.shortened
            }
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

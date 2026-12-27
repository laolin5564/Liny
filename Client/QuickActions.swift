import Foundation
import os

private extension String {
    // A Chinese input method may produce full-width Latin letters or punctuation.
    // Search the original string so excerpts and inserted commands keep their bytes.
    func actionMatch(_ word: String, options: String.CompareOptions = []) -> Range<String.Index>? {
        range(of: word, options: options.union([.caseInsensitive, .widthInsensitive]), locale: .current)
    }
}

struct QuickAction: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        case prompt, command
        var title: String { self == .prompt ? "提示词" : "命令" }
    }

    enum Scope: String, CaseIterable {
        case all = "全部范围"
        case project = "当前项目"
        case global = "全局"
    }

    var id = UUID()
    var kind: Kind = .prompt
    var name = ""
    var content = ""
    /// A nil path makes this action available in every project.
    var projectPath: String?

    var scope: Scope { projectPath == nil ? .global : .project }

    // A command can emit different bytes even when Swift considers its text canonically equivalent.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.name == rhs.name && lhs.projectPath == rhs.projectPath
            && lhs.content.utf8.count == rhs.content.utf8.count && lhs.content.utf8.elementsEqual(rhs.content.utf8)
    }

    var validationIssue: String? {
        if content.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) == nil {
            return kind == .command ? "请输入命令。" : "请输入提示词。"
        }
        if kind == .command && content.utf8.contains(0) { return "命令中含有空字符，请删除后再保存。" }
        return nil
    }

    var isValid: Bool { validationIssue == nil }

    var title: String {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty { return label }
        let first = content.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isNewline }
        return String(first.prefix(40))
    }

    func added(to draft: String) -> String {
        if draft.isEmpty || draft.last?.isNewline == true || content.first?.isNewline == true {
            return draft + content
        }
        return draft + "\n" + content
    }

    func duplicate() -> QuickAction {
        QuickAction(kind: kind, name: title + " 副本", content: content, projectPath: projectPath)
    }

    /// Show why a result matched when the relevant term is buried in the body.
    func matchedExcerpt(for words: [String]) -> String? {
        guard !words.isEmpty else { return nil }
        let heading = title
        for word in words {
            guard heading.actionMatch(word) == nil, kind.title.actionMatch(word) == nil,
                scope.rawValue.actionMatch(word) == nil
            else { continue }
            guard let hit = content.actionMatch(word) else { continue }
            let start = content[..<hit.lowerBound].suffix(8).startIndex
            let portion = content[start...].prefix(64)
            let line = portion.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return (start == content.startIndex ? "" : "…") + line + (portion.endIndex == content.endIndex ? "" : "…")
        }
        return nil
    }
}

struct QuickActions {
    let file: URL
    private(set) var items: [QuickAction] = [] {
        didSet { lastSearch = .init(initialState: nil) }
    }

    // Two editors can open the presets before the first save creates the file.
    private static let presets = [
        QuickAction(
            id: UUID(uuidString: "57401CC4-4CED-4B97-8C00-B50B85CD7E95")!, name: "审查改动",
            content: "请审查这次改动，按影响从大到小列出问题，附上文件、行号和复现步骤。"),
        QuickAction(
            id: UUID(uuidString: "4BD08DA9-9270-441E-B5BB-ADF918530C75")!, name: "补充回归测试",
            content: "先用一个会失败的测试复现问题，再修复并重新运行。说明哪些情况已经验证。"),
        QuickAction(
            id: UUID(uuidString: "63F43329-8FC0-406E-9C29-8AC4C6620C37")!, kind: .command,
            name: "查看分支和改动", content: "git status --short --branch"),
        QuickAction(
            id: UUID(uuidString: "94E24DAA-6FC1-48CD-8C50-986D27398355")!, kind: .command,
            name: "查看最近提交", content: "git log -10 --oneline --decorate"),
    ]

    // Selection, copying and draft updates all redraw the sheet with the same search.
    // Copies share this single result only until one of them replaces its items.
    private struct SearchKey: Equatable {
        let project: String?
        let kind: QuickAction.Kind?
        let query: String
        let scope: QuickAction.Scope
        let locale = Locale.current
    }
    private var lastSearch = OSAllocatedUnfairLock<(SearchKey, [QuickAction])?>(initialState: nil)

    init(file: URL) { self.file = file }

    mutating func load() throws {
        items = try read()
    }

    private func read() throws -> [QuickAction] {
        do {
            return try JSONDecoder().decode([QuickAction].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            return Self.presets
        }
    }

    // Return inserts the first result. Prefer a named action to a passing mention in another body.
    private enum Match: Int, CaseIterable {
        case exactTitle, titlePrefix, title, bodyPrefix, mixed, other
    }

    func matching(
        project: String?, kind: QuickAction.Kind?, query: String, scope: QuickAction.Scope = .all
    ) -> [QuickAction] {
        let key = SearchKey(project: project, kind: kind, query: query, scope: scope)
        if let (previous, result) = lastSearch.withLock({ $0 }), previous == key { return result }

        let tokens = query.split(whereSeparator: \.isWhitespace)
        let phrase = tokens.joined(separator: " ")
        let words = tokens.map { token in
            let word = String(token)
            return (
                word: word, global: QuickAction.Scope.global.rawValue.actionMatch(word) != nil,
                local: QuickAction.Scope.project.rawValue.actionMatch(word) != nil,
                prompt: QuickAction.Kind.prompt.title.actionMatch(word) != nil,
                command: QuickAction.Kind.command.title.actionMatch(word) != nil
            )
        }
        func rank(_ item: QuickAction) -> Match? {
            guard !words.isEmpty else { return .other }
            let title = item.title
            var inTitle = false
            var inBody = false
            for term in words {
                if title.actionMatch(term.word) != nil {
                    inTitle = true
                } else if (item.projectPath == nil ? term.global : term.local)
                    || (item.kind == .prompt ? term.prompt : term.command) {
                    continue
                } else if item.content.actionMatch(term.word) != nil {
                    inBody = true
                } else {
                    return nil
                }
            }
            if inTitle && !inBody {
                if let hit = title.actionMatch(phrase, options: .anchored) {
                    return hit.upperBound == title.endIndex ? .exactTitle : .titlePrefix
                }
                return .title
            }
            if inBody && item.content.actionMatch(phrase, options: .anchored) != nil { return .bodyPrefix }
            return inTitle ? .mixed : .other
        }

        // Stable buckets keep project actions first within a tie and preserve empty-query order.
        var local = Array(repeating: [QuickAction](), count: Match.allCases.count)
        var global = local
        for item in items {
            let shared = item.projectPath == nil
            guard shared || item.projectPath == project, kind == nil || item.kind == kind,
                scope == .all || scope == item.scope, let match = rank(item)
            else { continue }
            if shared { global[match.rawValue].append(item) } else { local[match.rawValue].append(item) }
        }
        var result: [QuickAction] = []
        for match in Match.allCases {
            result.append(contentsOf: local[match.rawValue])
            result.append(contentsOf: global[match.rawValue])
        }
        lastSearch.withLock { [result] in $0 = (key, result) }
        return result
    }

    @discardableResult
    mutating func save(_ item: QuickAction) throws -> UUID {
        guard item.isValid else { throw QuickActionError.invalidContent }
        var value = item
        value.name = item.title
        return try update(item.id, to: value).id
    }

    struct Removal {
        let item: QuickAction
        fileprivate let followingID: UUID?
    }

    @discardableResult
    mutating func remove(_ id: UUID) throws -> Removal? {
        try update(id, to: nil).removed
    }

    @discardableResult
    mutating func restore(_ removal: Removal) throws -> UUID {
        try update(removal.item.id, to: removal.item, restoring: removal).id
    }

    private mutating func update(_ id: UUID, to replacement: QuickAction?, restoring: Removal? = nil)
        throws -> (id: UUID, removed: Removal?)
    {
        // Lock a stable sibling: the atomic JSON write replaces the file's inode.
        let lock = Darwin.open(file.path + ".lock", O_RDWR | O_CREAT | O_EXLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(lock) }

        var next = try read()
        let index = next.firstIndex { $0.id == id }
        let current = index.map { next[$0] }
        // Undo expects an absent item, even if a refresh has since loaded a replacement with this ID.
        let original = restoring == nil ? items.first { $0.id == id } : nil
        var savedID = id
        var removed: Removal?
        if let replacement {
            if current == original {
                if let index {
                    next[index] = replacement
                } else if let restoring {
                    let position = restoring.followingID.flatMap { following in
                        next.firstIndex { $0.id == following }
                    }
                    next.insert(replacement, at: position ?? next.endIndex)
                } else {
                    next.insert(replacement, at: 0)
                }
            } else if current != nil, current == replacement || original == replacement {
                // Identical edits, or only the other window made a change.
                items = next
                return (id, nil)
            } else {
                // Preserve both edits, even if another window deleted the original.
                let copy = replacement.duplicate()
                next.insert(copy, at: 0)
                savedID = copy.id
            }
        } else {
            guard let index else {
                items = next
                return (id, nil)
            }
            guard current == original else {
                items = next
                throw QuickActionError.changed
            }
            let item = next.remove(at: index)
            removed = Removal(item: item, followingID: index < next.endIndex ? next[index].id : nil)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(next).write(to: file, options: .atomic)
        items = next
        return (savedID, removed)
    }
}

enum QuickActionError: LocalizedError {
    case invalidContent, missingDirectory, wrongProject, changed
    var errorDescription: String? {
        switch self {
        case .invalidContent: return "请填写有效的内容。"
        case .missingDirectory: return "找不到项目文件夹，请检查它的位置。"
        case .changed: return "这条快捷操作已在其他窗口修改，列表已刷新。"
        case .wrongProject: return "这条命令属于另一个项目。"
        }
    }
}

extension QuickAction {
    /// Prepare a single-use Terminal document. This function never opens or runs it.
    func makeCommandFile(project: URL, temporaryDirectory: URL) throws -> URL {
        guard kind == .command, isValid else { throw QuickActionError.invalidContent }
        guard projectPath == nil || projectPath == project.path else { throw QuickActionError.wrongProject }
        var folder: ObjCBool = false
        guard project.isFileURL, FileManager.default.fileExists(atPath: project.path, isDirectory: &folder),
            folder.boolValue
        else { throw QuickActionError.missingDirectory }

        func quoted(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let file = temporaryDirectory.appendingPathComponent("Liny-\(UUID().uuidString).command")
        // Only the user's command is shell syntax. Both paths are literal, including embedded newlines.
        let script = """
            #!/bin/zsh
            /bin/unlink \(quoted(file.path))
            builtin cd -- \(quoted(project.path)) || exit 1
            \(content.replacingOccurrences(of: "\r\n", with: "\n"))

            """
        try Data(script.utf8).write(to: file, options: .withoutOverwriting)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return file
    }
}

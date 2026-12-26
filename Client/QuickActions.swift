import Foundation

struct QuickAction: Codable, Equatable, Identifiable {
    enum Kind: String, Codable, CaseIterable {
        case prompt, command
        var title: String { self == .prompt ? "提示词" : "命令" }
    }

    var id = UUID()
    var kind: Kind = .prompt
    var name = ""
    var content = ""
    /// A nil path makes this action available in every project.
    var projectPath: String?

    var isValid: Bool {
        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (kind != .command || !content.utf8.contains(0))
    }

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
}

struct QuickActions {
    let file: URL
    private(set) var items: [QuickAction] = []

    private static let presets = [
        QuickAction(name: "审查改动", content: "请审查这次改动，按影响从大到小列出问题，附上文件、行号和复现步骤。"),
        QuickAction(name: "补充回归测试", content: "先用一个会失败的测试复现问题，再修复并重新运行。说明哪些情况已经验证。"),
        QuickAction(kind: .command, name: "查看分支和改动", content: "git status --short --branch"),
        QuickAction(kind: .command, name: "查看最近提交", content: "git log -10 --oneline --decorate"),
    ]

    init(file: URL) { self.file = file }

    mutating func load() throws {
        do {
            items = try JSONDecoder().decode([QuickAction].self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            items = Self.presets
        }
    }

    func matching(project: String?, kind: QuickAction.Kind?, query: String) -> [QuickAction] {
        let words = query.split(whereSeparator: \.isWhitespace)
        let found = items.filter { item in
            guard item.projectPath == nil || item.projectPath == project,
                kind == nil || item.kind == kind
            else { return false }
            let fields = [item.title, item.content, item.kind.title, item.projectPath == nil ? "全局" : "当前项目"]
            return words.allSatisfy { word in fields.contains { $0.localizedCaseInsensitiveContains(String(word)) } }
        }
        return found.filter { $0.projectPath != nil } + found.filter { $0.projectPath == nil }
    }

    mutating func save(_ item: QuickAction) throws {
        guard item.isValid else { throw QuickActionError.invalidContent }
        var value = item
        value.name = item.title
        var next = items
        if let index = next.firstIndex(where: { $0.id == value.id }) {
            next[index] = value
        } else {
            next.insert(value, at: 0)
        }
        try persist(next)
    }

    mutating func remove(_ id: UUID) throws {
        try persist(items.filter { $0.id != id })
    }

    private mutating func persist(_ next: [QuickAction]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(next).write(to: file, options: .atomic)
        items = next
    }
}

enum QuickActionError: LocalizedError {
    case invalidContent, missingDirectory, wrongProject
    var errorDescription: String? {
        switch self {
        case .invalidContent: return "请填写有效的内容。"
        case .missingDirectory: return "找不到项目文件夹，请检查它的位置。"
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

import CryptoKit
import Darwin
import Foundation

/// Only an entire, single-line draft offers completions. Sending never parses commands.
struct PromptInvocation: Equatable {
    let prefix: String
    let arguments: String

    init?(_ text: String) {
        guard text.first == "/", !text.contains(where: \.isNewline) else { return nil }
        let command = text.dropFirst().prefix { !$0.isWhitespace }
        guard !command.contains("/"), !command.contains("\\"),
            !command.isEmpty || text == "/"
        else { return nil }
        prefix = command.lowercased()
        arguments = text[command.endIndex...].trimmingCharacters(in: .whitespaces)
    }

    func matches(_ entries: [PromptChoice]) -> [PromptChoice] {
        guard !prefix.isEmpty else { return entries }
        let matches = entries.filter { $0.id.hasPrefix(prefix) }
        guard let exact = matches.firstIndex(where: { $0.id == prefix }), exact != 0 else { return matches }
        var ranked = matches
        ranked.insert(ranked.remove(at: exact), at: 0)
        return ranked
    }
}

/// Markdown interpolation only. Neither arguments nor substituted text are evaluated.
enum PromptTemplate {
    private static let variables = try! NSRegularExpression(
        pattern: #"\$(?:([1-9][0-9]*|@|ARGUMENTS(?![A-Za-z0-9_]))|\{([1-9][0-9]*|@):-([^}]*)\}|\{@:([1-9][0-9]*)(?::([0-9]+))?\})"#)

    static func expand(_ template: String, arguments: String) -> String {
        let tokens = split(arguments)
        var output = ""
        var start = template.startIndex
        let matches = variables.matches(in: template, range: NSRange(template.startIndex..., in: template))
        guard !matches.isEmpty else { return append(arguments, to: template) }
        for match in matches {
            guard let range = Range(match.range, in: template) else { continue }
            output += template[start..<range.lowerBound]
            start = range.upperBound
            func field(_ index: Int) -> String? {
                Range(match.range(at: index), in: template).map { String(template[$0]) }
            }
            if let key = field(1) ?? field(2) {
                let value: String
                if key == "@" || key == "ARGUMENTS" {
                    value = tokens.joined(separator: " ")
                } else if let index = Int(key), index <= tokens.count {
                    value = tokens[index - 1]
                } else {
                    value = ""
                }
                output += value.isEmpty ? (field(3) ?? "") : value
            } else if let from = field(4).flatMap(Int.init), from <= tokens.count {
                let length = field(5).flatMap(Int.init) ?? tokens.count
                output += tokens.dropFirst(from - 1).prefix(min(length, tokens.count)).joined(separator: " ")
            }
        }
        return output + template[start...]
    }

    static func append(_ arguments: String, to body: String) -> String {
        arguments.isEmpty ? body : body + "\n\n" + arguments
    }

    /// Quotes start at a word boundary. Keep unmatched quotes and ordinary path separators literal.
    private static func split(_ text: String) -> [String] {
        var words = [String]()
        var input = text[...]
        while let first = input.first {
            if first.isWhitespace {
                input.removeFirst()
                continue
            }
            if first == "\"" || first == "'" {
                var rest = input.dropFirst()
                var word = ""
                while let ch = rest.first, ch != first {
                    rest.removeFirst()
                    if ch == "\\", rest.first == first {
                        word.append(rest.removeFirst())
                    } else {
                        word.append(ch)
                    }
                }
                if !rest.isEmpty, rest.dropFirst().first?.isWhitespace != false {
                    words.append(word)
                    input = rest.dropFirst()
                    continue
                }
            }
            let word = input.prefix { !$0.isWhitespace }
            words.append(String(word))
            input = input[word.endIndex...]
        }
        return words
    }
}

struct PromptChoice: Identifiable, Sendable {
    let name, description, hint, source: String
    fileprivate let origin: Origin
    fileprivate let revision: String
    var id: String { name.lowercased() }
    var isSkill: Bool { name.hasPrefix("skill:") }

    fileprivate enum Origin: Sendable {
        case file(PromptFile)
        case saved(UUID)
    }
}

/// The menu shows a short preview. Read the selected file again at insertion time, even after edits.
private struct PromptFile: Sendable {
    let root: URL
    let relative: String
    let skill: Bool
    enum Location: Sendable { case project, personal, bundled }
    let location: Location
    var directory: String { (relative as NSString).deletingLastPathComponent }
    var source: String {
        switch location {
        case .project: relative
        case .personal: "~/" + relative
        case .bundled: "Liny 内置"
        }
    }

    private func read(preview: Bool) throws -> (String, String) {
        // Open relative to the chosen root. A renamed template or directory must not
        // redirect a previously displayed entry through a symlink, or block on a pipe.
        var fd = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        defer { close(fd) }
        let parts = relative.split(separator: "/")
        for (i, component) in parts.enumerated() {
            let flags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            let next = openat(fd, String(component), i == parts.count - 1 ? flags : flags | O_DIRECTORY)
            guard next >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
            close(fd)
            fd = next
        }
        func stamp() throws -> String {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            return "\(info.st_dev)/\(info.st_ino)/\(info.st_size)/\(info.st_mtimespec.tv_sec)/\(info.st_mtimespec.tv_nsec)/\(info.st_ctimespec.tv_sec)/\(info.st_ctimespec.tv_nsec)"
        }
        let revision = try stamp()
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try (preview ? file.read(upToCount: 8192) : file.readToEnd()) ?? Data()
        if preview {
            guard !data.contains(0) else { throw PromptCatalog.Issue.unavailable }
            return (String(decoding: data, as: UTF8.self), revision)
        }
        guard try stamp() == revision else { throw PromptCatalog.Issue.changed }
        guard let text = String(data: data, encoding: .utf8), !text.utf8.contains(0) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return (text, revision)
    }

    func parse(preview: Bool, includeExcerpt: Bool = true) throws -> (choice: PromptChoice, body: String) {
        let (raw, revision) = try read(preview: preview)
        var text = raw
        if text.first == "\u{feff}" { text.removeFirst() }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)[...]
        var fields = [String: String]()
        func delimiter(_ line: Substring) -> Bool {
            line.hasPrefix("---") && line.dropFirst(3).allSatisfy(\.isWhitespace)
        }
        if let first = lines.first, delimiter(first), let end = lines.dropFirst().firstIndex(where: delimiter) {
            // Only the three scalar fields used in the picker need parsing.
            for line in lines[1..<end] {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = String(line[..<colon])
                guard ["description", "argument-hint", "name"].contains(key) else { continue }
                var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if let quote = value.first, quote == "\"" || quote == "'", value.count > 1, value.last == quote {
                    value = String(value.dropFirst().dropLast())
                }
                if !value.isEmpty { fields[key] = value }
            }
            lines = lines[(end + 1)...]
        }
        while lines.first?.allSatisfy(\.isWhitespace) == true { lines.removeFirst() }
        while lines.last?.allSatisfy(\.isWhitespace) == true { lines.removeLast() }
        let body = preview ? "" : lines.joined(separator: "\n")
        let base = (relative as NSString).lastPathComponent
        let name = skill ? (fields["name"] ?? (directory as NSString).lastPathComponent)
            : (base as NSString).deletingPathExtension
        guard PromptCatalog.valid(name), preview || !body.isEmpty else { throw PromptCatalog.Issue.unavailable }
        let choice = PromptChoice(
            name: skill ? "skill:" + name : name,
            description: fields["description"] ?? (includeExcerpt ? String((lines.first ?? "").prefix(100)) : ""),
            hint: fields["argument-hint"] ?? "", source: source,
            origin: .file(self), revision: revision)
        return (choice, body)
    }
}

struct PromptCatalog: Sendable, Equatable {
    let project: URL?
    let home: URL
    let quickActions: URL
    var bundled: URL?

    private func root(for location: PromptFile.Location) -> URL? {
        switch location {
        case .project: project
        case .personal: home
        case .bundled: bundled
        }
    }

    enum Issue: LocalizedError {
        case unavailable, changed
        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法填入这条指令。请检查文件和内容，刷新列表后再试。"
            case .changed: return "模板或技能已变更，请刷新列表后重新选择。"
            }
        }
    }

    fileprivate static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains(where: { $0.isWhitespace || "/\\:".contains($0) })
    }

    private func saved() -> [QuickAction] {
        var actions = QuickActions(file: quickActions)
        guard (try? actions.load()) != nil else { return [] }
        return actions.matching(project: project?.path, kind: .prompt, query: "")
    }

    func discover(includeExcerpts: Bool = true) -> [PromptChoice] {
        var seen = Set<String>()
        var result = [PromptChoice]()
        func add(_ choice: PromptChoice) {
            if seen.insert(choice.id).inserted { result.append(choice) }
        }
        let prompts = saved()
        for location in [PromptFile.Location.project, .personal, .bundled] {
            guard let root = root(for: location) else { continue }
            let folders: [String] = switch location {
            case .project: [".liny", ".pi", ".agents"]
            case .personal: [".liny", ".pi/agent", ".agents"]
            case .bundled: [""]
            }
            for skill in [false, true] {
                folderLoop: for folder in folders where skill || folder != ".agents" {
                    let relative = (folder.isEmpty ? "" : folder + "/") + (skill ? "skills" : "prompts")
                    var dir = root
                    for component in relative.split(separator: "/") {
                        dir.appendPathComponent(String(component), isDirectory: true)
                        var info = stat()
                        if lstat(dir.path, &info) != 0 || info.st_mode & S_IFMT != S_IFDIR { continue folderLoop }
                    }
                    guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path)
                    else { continue }
                    for name in names.sorted() where !name.hasPrefix(".") && (skill || name.lowercased().hasSuffix(".md")) {
                        if Task.isCancelled { return [] }
                        let path = relative + "/" + name + (skill ? "/SKILL.md" : "")
                        let file = PromptFile(root: root, relative: path, skill: skill, location: location)
                        if let item = try? file.parse(preview: true, includeExcerpt: includeExcerpts) { add(item.choice) }
                    }
                }
            }
            if location == .bundled { continue }
            let personal = location == .personal
            for action in prompts where (action.projectPath == nil) == personal && action.isValid {
                let name = action.title.split(whereSeparator: \.isWhitespace).joined(separator: "-")
                guard Self.valid(name) else { continue }
                // Without a name, the desktop derives a title from the body.
                if !includeExcerpts && action.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                add(PromptChoice(name: name, description: includeExcerpts ? String(action.content.prefix(100)) : "", hint: "",
                                 source: personal ? "全局快捷操作" : "项目快捷操作", origin: .saved(action.id),
                                 revision: includeExcerpts ? "" : Self.revision(of: action)))
            }
        }
        return result
    }

    func expand(_ choice: PromptChoice, arguments: String, requireUnchanged: Bool = false) throws -> String {
        switch choice.origin {
        case .saved(let id):
            guard let value = saved().first(where: { $0.id == id }), value.isValid else { throw Issue.unavailable }
            if requireUnchanged && Self.revision(of: value) != choice.revision { throw Issue.changed }
            return PromptTemplate.append(arguments, to: value.content)
        case .file(let file):
            guard file.root == root(for: file.location),
                let (current, body) = try? file.parse(preview: false), current.id == choice.id
            else { throw Issue.unavailable }
            if requireUnchanged && current.revision != choice.revision { throw Issue.changed }
            if file.skill {
                let location = switch file.location {
                case .project: "项目目录 " + file.directory
                case .personal: "个人"
                case .bundled: "Liny 内置"
                }
                let header = "技能：" + choice.name.dropFirst("skill:".count) + "（" + location + "）"
                return PromptTemplate.append(arguments, to: header + "\n\n" + body)
            }
            let text = PromptTemplate.expand(body, arguments: arguments)
            guard !text.allSatisfy(\.isWhitespace) else { throw Issue.unavailable }
            return text
        }
    }

    private static func digest(_ parts: [String]) -> String {
        let input = parts.map { "\($0.utf8.count):" + $0 }.joined()
        return Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
    }

    private static func revision(of action: QuickAction) -> String {
        digest([action.name, action.content, action.projectPath ?? ""])
    }

    /// Scope the opaque handle to the host's project and origin, never to a path supplied by a phone.
    private func descriptor(_ choice: PromptChoice, pid: String) -> [String: String] {
        var key = [pid, project?.path ?? "", choice.name, choice.source]
        switch choice.origin {
        case .file(let file): key += [file.root.path, file.relative]
        case .saved(let id): key.append(id.uuidString)
        }
        return [
            "id": Self.digest(key), "version": Self.digest([choice.revision]), "command": "/" + choice.name,
            "description": choice.description, "hint": choice.hint, "source": choice.source,
            "kind": choice.isSkill ? "skill" : "prompt",
        ]
    }

    func phoneItems(pid: String) -> [[String: String]] {
        discover(includeExcerpts: false).map { descriptor($0, pid: pid) }
    }

    func phoneExpansion(pid: String, id: String, version: String, arguments: String) throws -> String {
        for choice in discover(includeExcerpts: false) {
            let row = descriptor(choice, pid: pid)
            if row["id"] == id && row["version"] == version {
                return try expand(choice, arguments: arguments.trimmingCharacters(in: .whitespacesAndNewlines),
                                  requireUnchanged: true)
            }
        }
        throw Issue.changed
    }
}

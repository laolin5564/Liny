import Darwin
import Foundation

/// Only the suffix is a line number. A colon in the middle of a file name is literal.
struct FileQuery: Equatable, Sendable {
    let term: String
    let line: Int?

    init(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var requested: Int?
        if let separator = text.lastIndex(where: { $0 == ":" || $0 == "：" }) {
            let suffix = text[text.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if suffix.isEmpty || Int(suffix) != nil {
                requested = Int(suffix).map { max(1, $0) }
                text.removeSubrange(separator...)
            }
        }
        if text.hasPrefix("./") { text.removeFirst(2) }
        term = text.trimmingCharacters(in: .whitespaces).lowercased()
        line = requested
    }

    /// Match the source viewer's LF, CR and CRLF handling, including a final blank line.
    static func excerpt(_ number: Int, in text: String) -> (number: Int, text: String) {
        var start = text.startIndex
        var row = 1
        for index in text.indices where text[index] == "\n" || text[index] == "\r" || text[index] == "\r\n" {
            if row >= number { return (row, String(text[start..<index])) }
            row += 1
            start = text.index(after: index)
        }
        return (row, String(text[start...]))
    }
}

/// One index per open sheet. Scans and all per-keystroke ranking run off the main actor.
actor FileSearch {
    private struct Entry {
        let path, folded, name: String
        let order: Int
    }

    private var entries: [Entry] = []
    private static let excluded: Set<String> = [
        "node_modules", "venv", "__pycache__", "target", "dist", "build", "coverage", "deriveddata",
        "credentials", "credentials.json", "secrets.json", "secrets.yaml", "secrets.yml",
        "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "auth.json", "token.json", "tokens.json",
    ]
    private static let privateExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "keychain", "keychain-db", "pyc", "p8", "ppk",
    ]

    private static func allowed(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.first != UInt8(ascii: "."), !excluded.contains(name) else { return false }
        guard let dot = name.lastIndex(of: ".") else { return true }
        return !privateExtensions.contains(String(name[name.index(after: dot)...]))
    }

    // Foundation standardizes /private/tmp and /private/var to their symlink aliases.
    // Expand these system aliases before opening the project with O_NOFOLLOW_ANY.
    static func physicalRoot(_ path: String) -> String {
        if path == "/tmp" || path.hasPrefix("/tmp/") || path == "/var" || path.hasPrefix("/var/") {
            return "/private" + path
        }
        return path
    }

    /// Open directories without following links, even if a directory changes during traversal.
    func scan(_ root: URL, recent: [String] = [], includeAll: Bool = false) throws {
        let base = Self.physicalRoot(root.path)
        var folders = [""]
        var files: [Entry] = []
        let recency = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        while let prefix = folders.popLast() {
            try Task.checkCancellation()
            let folder = prefix.isEmpty ? base : base + "/" + prefix
            let fd = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else {
                if prefix.isEmpty { throw CocoaError(.fileReadNoPermission) }
                continue
            }
            guard let handle = fdopendir(fd) else {
                Darwin.close(fd)
                if prefix.isEmpty { throw CocoaError(.fileReadUnknown) }
                continue
            }
            defer { closedir(handle) }
            while let item = readdir(handle) {
                try Task.checkCancellation()
                let name = withUnsafeBytes(of: item.pointee.d_name) { bytes in
                    String(bytes: bytes.prefix(Int(item.pointee.d_namlen)), encoding: .utf8)
                }
                guard let name, name != ".", name != ".." else { continue }
                let folded = name.lowercased()
                guard includeAll || Self.allowed(folded) else { continue }
                var metadata = stat()
                guard fstatat(fd, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                    includeAll || metadata.st_flags & UInt32(UF_HIDDEN) == 0
                else { continue }
                let path = prefix.isEmpty ? name : prefix + "/" + name
                switch metadata.st_mode & S_IFMT {
                case S_IFDIR: folders.append(path)
                case S_IFREG:
                    files.append(
                        Entry(
                            path: path, folded: path.lowercased(), name: folded,
                            order: recency[path] ?? recent.count))
                default: break
                }
            }
        }
        try Task.checkCancellation()
        files.sort {
            if $0.order != $1.order { return $0.order < $1.order }
            if $0.path.utf8.count != $1.path.utf8.count { return $0.path.utf8.count < $1.path.utf8.count }
            return $0.folded < $1.folded
        }
        try Task.checkCancellation()
        entries = files
    }

    func matches(_ term: String) throws -> [String] {
        try Task.checkCancellation()
        if term.isEmpty { return entries.map(\.path) }
        let tokens = term.split { $0.isWhitespace || $0 == "/" }.map(String.init)
        let last = tokens.last ?? term
        var buckets = Array(repeating: [String](), count: 6)
        for (offset, entry) in entries.enumerated() {
            if offset.isMultiple(of: 128) { try Task.checkCancellation() }
            guard tokens.allSatisfy({ entry.folded.contains($0) }) else { continue }
            let rank: Int
            if entry.folded == term {
                rank = 0
            } else if entry.folded.hasSuffix("/" + term) {
                rank = 1
            } else if entry.name == last {
                rank = 2
            } else if entry.name.hasPrefix(last) {
                rank = 3
            } else if entry.name.contains(last) {
                rank = 4
            } else {
                rank = 5
            }
            buckets[rank].append(entry.path)
        }
        return buckets.flatMap { $0 }
    }
}

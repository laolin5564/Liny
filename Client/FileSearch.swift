import Darwin
import Foundation

/// Only the suffix is a line number. A colon in the middle of a file name is literal.
struct FileQuery: Equatable, Sendable {
    let term: String
    let line: Int?

    init(_ raw: String, root: String? = nil) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var requested: Int?
        if let separator = text.lastIndex(where: { $0 == ":" || $0 == "：" }) {
            let suffix = text[text.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if suffix.isEmpty || Int(suffix) != nil {
                requested = Int(suffix).map { max(1, $0) }
                text.removeSubrange(separator...)
            }
        }
        if let root {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        }
        if text.hasPrefix("./") { text.removeFirst(2) }
        term = text.trimmingCharacters(in: .whitespaces).lowercased()
        line = requested
    }
}

/// SourcePreview and its quote button share one UTF-16 index, built on the file reader.
final class SourceLines: Sendable {
    let text: String
    let units: [UInt16]
    let starts: [Int]
    let hasLongLines: Bool
    let firstLine: Int
    let hasMore: Bool
    var lastLine: Int { firstLine + (starts.count - 1) }

    init(_ text: String, firstLine: Int = 1, hasMore: Bool = false) {
        self.text = text
        self.firstLine = firstLine
        self.hasMore = hasMore
        let units = Array(text.utf16)
        self.units = units
        var starts = [0]
        for i in units.indices {
            let c = units[i]
            if c == 10 || (c == 13 && (i + 1 == units.count || units[i + 1] != 10)) {
                starts.append(i + 1)
            }
        }
        self.starts = starts
        hasLongLines = units.count > 32_768 && starts.indices.contains { i in
            let end = i + 1 < starts.count ? starts[i + 1] : units.count
            return end - starts[i] > 32_768
        }
    }

    func excerpt(_ requested: Int) -> (number: Int, text: String) {
        let number = min(max(firstLine, requested), lastLine) - firstLine + 1
        let start = starts[number - 1]
        var end = number < starts.count ? starts[number] : units.count
        while end > start, units[end - 1] == 10 || units[end - 1] == 13 { end -= 1 }
        return (firstLine + (number - 1), String(decoding: units[start..<end], as: UTF16.self))
    }
}

/// Preserve the chosen path on refresh, even when MRU ordering changes.
struct FileResults {
    struct Search: Equatable {
        let revision: Int
        let term: String
    }

    enum Key { case up, down, enter }

    private(set) var paths: [String] = []
    private(set) var search: Search?
    private var pending: Search?
    private var keys: [Key] = []
    var selected = 0
    var expanded = false

    var path: String? { paths.indices.contains(selected) ? paths[selected] : nil }

    mutating func cancelKeys() {
        pending = nil
        keys.removeAll()
    }

    /// AppKit can deliver an entire sequence before the matching task finishes.
    /// Replay each key in order so that direction changes at either end stay correct.
    mutating func press(_ key: Key, for request: Search) -> String? {
        guard search == request else {
            if pending != request {
                keys.removeAll()
                pending = request
            }
            keys.append(key)
            return nil
        }
        guard let path else { return nil }
        switch key {
        case .up: selected = max(0, selected - 1)
        case .down: selected = min(paths.count - 1, selected + 1)
        case .enter:
            expanded.toggle()
            return path
        }
        expanded = false
        return nil
    }

    @discardableResult
    mutating func replace(with paths: [String], for request: Search) -> [String] {
        let restored = search?.term == request.term ? path.flatMap { paths.firstIndex(of: $0) } : nil
        search = request
        self.paths = paths
        selected = restored ?? 0
        if restored == nil { expanded = false }
        let queued = pending == request ? keys : []
        cancelKeys()
        var opened: [String] = []
        for key in queued {
            if let path = press(key, for: request) { opened.append(path) }
        }
        return opened
    }
}

/// One index per open sheet. Scans and all per-keystroke ranking run off the main actor.
actor FileSearch {
    private struct Entry {
        let path, folded, name: String
        let order: Int
        let byteCount: UInt32
        let isASCII: Bool

        /// ASCII paths have no combining characters. Keep Unicode-aware matching for other paths.
        func contains(_ token: String, in text: String) -> Bool {
            guard isASCII else { return text.contains(token) }
            return text.withCString { bytes in
                token.withCString { memmem(bytes, text.utf8.count, $0, token.utf8.count) != nil }
            }
        }

        func rank(term: String, suffix: String, last: String, single: Bool) -> Int {
            // For one plain word an exact ASCII basename is either the root hit or a suffix hit.
            if single && isASCII {
                if name == last { return folded == term ? 0 : 1 }
            } else {
                if folded == term { return 0 }
                if folded.hasSuffix(suffix) { return 1 }
                if name == last { return 2 }
            }
            if name.hasPrefix(last) { return 3 }
            return contains(last, in: name) ? 4 : 5
        }
    }

    private var entries: [Entry] = []
    // Keep candidates in scan order. A longer query can change rank even for an exact previous hit.
    private struct Match {
        let term: String
        let tokens: [String]
        let candidates: [Int]
        let paths: [String]
    }
    private var previous: [Match] = []
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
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

    /// Read names, vnode types and UF_HIDDEN together instead of calling fstatat for every file.
    /// A volume that omits an attribute must be retried with readdir on a fresh descriptor.
    private static func readBulk(
        _ folder: String, buffer: UnsafeMutableRawBufferPointer, accept: (String, Bool) -> Void
    ) throws -> Bool {
        let fd = Darwin.open(folder, directoryFlags)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr =
            UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_NAME)
            | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_FLAGS)
        // getattrlistbulk(2) packs the requested common attributes in bit order after the returned set.
        let nameField = MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
        let typeField = nameField + MemoryLayout<attrreference_t>.size
        let flagsField = typeField + MemoryLayout<fsobj_type_t>.size
        let header = flagsField + MemoryLayout<UInt32>.size
        while true {
            try Task.checkCancellation()
            let count = getattrlistbulk(fd, &attributes, buffer.baseAddress, buffer.count, 0)
            guard count > 0 else { return count == 0 }
            var offset = 0
            for index in 0..<count {
                if index.isMultiple(of: 128) { try Task.checkCancellation() }
                guard offset <= buffer.count - header else { return false }
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                let returned = buffer.loadUnaligned(fromByteOffset: offset + 4, as: attribute_set_t.self)
                guard length >= header, length <= buffer.count - offset,
                    returned.commonattr == attributes.commonattr
                else { return false }
                let kind = buffer.loadUnaligned(fromByteOffset: offset + typeField, as: fsobj_type_t.self)
                let flags = buffer.loadUnaligned(fromByteOffset: offset + flagsField, as: UInt32.self)
                let field = offset + nameField
                let reference = buffer.loadUnaligned(fromByteOffset: field, as: attrreference_t.self)
                let start = field + Int(reference.attr_dataoffset)
                let end = start + Int(reference.attr_length)
                guard start >= offset + header, end > start + 1, end <= offset + length, buffer[end - 1] == 0
                else { return false }
                offset += length
                guard flags & UInt32(UF_HIDDEN) == 0,
                    kind == UInt32(VDIR.rawValue) || kind == UInt32(VREG.rawValue),
                    let name = String(bytes: buffer[start..<(end - 1)], encoding: .utf8)
                else { continue }
                accept(name, kind == UInt32(VDIR.rawValue))
            }
        }
    }

    /// Open directories without following links, even if a directory changes during traversal.
    func scan(_ root: URL, recent: [String] = [], includeAll: Bool = false) throws {
        try Task.checkCancellation()
        let base = Self.physicalRoot(root.path)
        var folders = [""]
        var files: [Entry] = []
        let recency = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        let buffer: UnsafeMutableRawBufferPointer? = includeAll ? nil : .allocate(byteCount: 64 * 1024, alignment: 8)
        defer { buffer?.deallocate() }
        while let prefix = folders.popLast() {
            try Task.checkCancellation()
            let folder = prefix.isEmpty ? base : base + "/" + prefix
            let parent = prefix.isEmpty ? "" : prefix + "/"
            let foldedParent = parent.lowercased()
            func add(_ name: String, folded: String, directory: Bool) {
                let path = parent + name
                if directory {
                    folders.append(path)
                } else {
                    let length = path.utf8.count
                    files.append(
                        Entry(
                            path: path, folded: foldedParent + folded, name: folded,
                            order: recency[path] ?? recent.count, byteCount: UInt32(length),
                            isASCII: length == path.utf16.count))
                }
            }
            if let buffer {
                let fileCount = files.count
                let folderCount = folders.count
                let complete = try Self.readBulk(folder, buffer: buffer) { name, directory in
                    let folded = name.lowercased()
                    if Self.allowed(folded) { add(name, folded: folded, directory: directory) }
                }
                if complete { continue }
                // Drop partially decoded batches before retrying the same directory.
                files.removeSubrange(fileCount...)
                folders.removeSubrange(folderCount...)
                try Task.checkCancellation()
            }
            let fd = Darwin.open(folder, Self.directoryFlags)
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
                // Without the hidden-file filter readdir normally has everything we need.
                // Unknown types (e.g. on some network volumes) still require fstatat.
                var kind = Int32(item.pointee.d_type)
                if !includeAll || kind == DT_UNKNOWN {
                    var metadata = stat()
                    guard fstatat(fd, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                        includeAll || metadata.st_flags & UInt32(UF_HIDDEN) == 0
                    else { continue }
                    switch metadata.st_mode & S_IFMT {
                    case S_IFDIR: kind = DT_DIR
                    case S_IFREG: kind = DT_REG
                    default: continue
                    }
                }
                switch kind {
                case DT_DIR: add(name, folded: folded, directory: true)
                case DT_REG: add(name, folded: folded, directory: false)
                default: break
                }
            }
        }
        try Task.checkCancellation()
        var comparisons = 0
        try files.sort {
            comparisons &+= 1
            if comparisons.isMultiple(of: 1024) { try Task.checkCancellation() }
            if $0.order != $1.order { return $0.order < $1.order }
            if $0.byteCount != $1.byteCount { return $0.byteCount < $1.byteCount }
            return $0.folded < $1.folded
        }
        try Task.checkCancellation()
        entries = files
        previous.removeAll()
    }

    func matches(_ term: String) throws -> [String] {
        try Task.checkCancellation()
        if let hit = previous.last, hit.term == term { return hit.paths }
        if previous.count == 2, let hit = previous.first, hit.term == term {
            previous.swapAt(0, 1)
            return hit.paths
        }
        if term.isEmpty {
            var paths: [String] = []
            paths.reserveCapacity(entries.count)
            for index in entries.indices {
                if index.isMultiple(of: 128) { try Task.checkCancellation() }
                paths.append(entries[index].path)
            }
            return try remember(Match(term: term, tokens: [], candidates: [], paths: paths))
        }
        // A non-ASCII query can be canonically equivalent to ASCII (e.g. Greek question mark and ";").
        let tokens = term.split { $0.isWhitespace || $0 == "/" }.map {
            String($0).precomposedStringWithCanonicalMapping
        }
        let last = tokens.last ?? term
        let suffix = "/" + term
        let single = tokens.count == 1 && term == last
        var buckets = Array(repeating: [String](), count: 6)
        let prior = previous.last { !$0.term.isEmpty && term.hasPrefix($0.term) }
        let narrowed = prior?.candidates
        // Tokens before the edited word were already checked on the same index.
        let unchanged = zip(tokens, prior?.tokens ?? []).prefix(while: { $0.0 == $0.1 }).count
        let remaining = tokens.dropFirst(unchanged)
        var candidates: [Int] = []
        for offset in 0..<(narrowed?.count ?? entries.count) {
            if offset.isMultiple(of: 128) { try Task.checkCancellation() }
            let index = narrowed?[offset] ?? offset
            let entry = entries[index]
            guard remaining.allSatisfy({ entry.contains($0, in: entry.folded) }) else { continue }
            candidates.append(index)
            let rank = entry.rank(term: term, suffix: suffix, last: last, single: single)
            buckets[rank].append(entry.path)
        }
        try Task.checkCancellation()
        var paths: [String] = []
        if let only = buckets.first(where: { $0.count == candidates.count }) {
            paths = only
        } else {
            paths.reserveCapacity(candidates.count)
            for bucket in buckets {
                try Task.checkCancellation()
                paths.append(contentsOf: bucket)
            }
        }
        return try remember(Match(term: term, tokens: tokens, candidates: candidates, paths: paths))
    }

    // One step of backspace or replacing the last letter can reuse the parent query.
    private func remember(_ match: Match) throws -> [String] {
        try Task.checkCancellation()
        if previous.count == 2 { previous.removeFirst() }
        previous.append(match)
        return match.paths
    }
}

/// Page breaks consume one separator. At EOF a trailing separator still starts a real empty line.
struct SourcePage: Sendable {
    let text: String
    let firstLine: Int
    let hasMore: Bool

    static func read(_ handle: FileHandle, around line: Int, pageLines: Int = 2000) throws -> SourcePage {
        try Task.checkCancellation()
        let invalid = CocoaError(.fileReadInapplicableStringEncoding)
        let header = try handle.read(upToCount: 3) ?? Data()
        let little = header.starts(with: [0xFF, 0xFE])
        let wide = little || header.starts(with: [0xFE, 0xFF])
        let encoding: String.Encoding = wide ? (little ? .utf16LittleEndian : .utf16BigEndian) : .utf8
        let width = wide ? 2 : 1
        var offset = wide ? 2 : (header.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0)
        try handle.seek(toOffset: UInt64(offset))

        let size = max(1, pageLines)
        let target = (max(1, line) - 1) / size
        var page = 0, start = offset, breaks = 0
        var previousCR = false

        // Scan offsets first. A request beyond EOF needs the last page, regardless of file size.
        while let chunk = try handle.read(upToCount: 128 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count % width == 0 else { throw invalid }
            let end = try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int? in
                var i = 0
                while i < bytes.count {
                    let position = offset + i
                    var unit = UInt16(bytes[i])
                    if wide {
                        let next = UInt16(bytes[i + 1])
                        unit = little ? (unit | next << 8) : (unit << 8 | next)
                    }
                    i += width
                    if unit < 9 || (14...31).contains(unit) { throw invalid }
                    let crlf = previousCR && unit == 10
                    previousCR = unit == 13
                    if crlf {
                        if start == position { start += width }
                        continue
                    }
                    guard unit == 10 || unit == 13 else { continue }
                    breaks += 1
                    if breaks == size {
                        if page == target { return position }
                        page += 1
                        start = position + width
                        breaks = 0
                    }
                }
                return nil
            }
            if let end { return try result(end, hasMore: true) }
            offset += chunk.count
        }
        return try result(offset, hasMore: false)

        func result(_ end: Int, hasMore: Bool) throws -> SourcePage {
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(start))
            let data = try handle.read(upToCount: end - start) ?? Data()
            guard data.count == end - start, let text = String(data: data, encoding: encoding) else { throw invalid }
            return SourcePage(text: text, firstLine: 1 + page * size, hasMore: hasMore)
        }
    }
}

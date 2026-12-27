import Foundation

/// Both the line-number gutter and review anchors use this one unified-diff parser.
struct ReviewLine {
    struct Location: Hashable, Codable {
        let old, new: Int?

        var label: String {
            [old.map { "旧行 \($0)" }, new.map { "新行 \($0)" }].compactMap { $0 }.joined(separator: " → ")
        }
    }

    /// Keep both columns aligned across hunks, including one-sided changes.
    struct Gutter {
        private let width: Int
        var columns: Int { 2 * (width + 1) }

        init(_ rows: [ReviewLine]) {
            let largest = rows.reduce(0) { max($0, $1.location?.old ?? 0, $1.location?.new ?? 0) }
            width = max(5, String(largest).utf8.count)
        }

        func numbers(_ location: Location) -> String {
            func column(_ line: Int?) -> String {
                let digits = line.map(String.init) ?? ""
                return String(repeating: " ", count: max(0, width - digits.utf8.count)) + digits
            }
            return column(location.old) + " " + column(location.new) + " "
        }
    }

    let text: String
    var location: Location?
    var isHunk: Bool { text.hasPrefix("@@ ") }

    private var isFileHeader: Bool {
        text.hasPrefix("diff --git ") || text.hasPrefix("index ") || text.hasPrefix("--- ") || text.hasPrefix("+++ ")
    }

    /// The declared lengths disambiguate real "---"/"+++" content from the next file's headers.
    private static func hunk(_ header: some Collection<UInt8>) -> (Range<Int>, Range<Int>)? {
        var tail = header.dropFirst(3)  // "@@ "
        func take(_ character: Unicode.Scalar) -> Bool {
            guard tail.first == UInt8(ascii: character) else { return false }
            tail.removeFirst()
            return true
        }

        func number() -> Int? {
            let digits = tail.prefix { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
            tail = tail[digits.endIndex...]
            return Int(String(decoding: digits, as: UTF8.self))
        }

        func range(_ sign: Unicode.Scalar) -> Range<Int>? {
            guard take(sign), let start = number(), let count = take(",") ? number() : 1,
                (count == 0 || start > 0), count <= Int.max - start
            else { return nil }
            return start..<(start + count)
        }

        guard let old = range("-"), take(" "), let new = range("+"), take(" "), take("@"), take("@"),
            tail.isEmpty || take(" ") || take("\t")
        else { return nil }
        return (old, new)
    }

    static func parse(_ patch: String) -> [Self] {
        var source = patch
        return source.withUTF8 { bytes in
            var rows: [Self] = []
            var old = 0..<0
            var new = 0..<0
            var hasHunk = false
            // Git splits on LF even if the source contains a CR or a Unicode line separator.
            let separator: UInt8 = bytes.contains(10) ? 10 : 13  // Also accept CR-only patches.
            // Read the sign as one byte: a combining mark can join it in a Swift Character.
            var start = 0
            while start < bytes.count {
                let end = bytes[start...].firstIndex(of: separator) ?? bytes.count
                let crlf = separator == 10 && end < bytes.count && end > start && bytes[end - 1] == 13
                let record = bytes[start..<(crlf ? end - 1 : end)]
                let line = String(decoding: record, as: UTF8.self)
                let sign = bytes[start]
                start = end + 1

                var row = Self(text: line)
                if row.isHunk {
                    if !hasHunk {
                        // Binary and mode-only patches have no hunk. Keep their metadata visible.
                        rows.removeAll(where: \.isFileHeader)
                        hasHunk = true
                    }
                    (old, new) = hunk(record) ?? (0..<0, 0..<0)
                } else if !old.isEmpty || !new.isEmpty {
                    switch sign {
                    case UInt8(ascii: "-") where !old.isEmpty:
                        row.location = Location(old: old.popFirst(), new: nil)
                    case UInt8(ascii: "+") where !new.isEmpty:
                        row.location = Location(old: nil, new: new.popFirst())
                    case UInt8(ascii: " ") where !old.isEmpty && !new.isEmpty:
                        row.location = Location(old: old.popFirst(), new: new.popFirst())
                    case UInt8(ascii: "\\"):
                        break  // Missing final newline marker consumes neither side.
                    default:
                        old = 0..<0
                        new = 0..<0
                    }
                }
                if hasHunk && row.location == nil && row.isFileHeader { continue }
                rows.append(row)
            }
            return rows
        }
    }
}

struct ReviewNote: Identifiable, Codable, Equatable {
    struct ID: Hashable, Codable {
        let file: String
        let location: ReviewLine.Location
    }

    let id: ID
    let excerpt: String
    var message = ""

    init?(file: String, rows: [ReviewLine], index: Int) {
        guard rows.indices.contains(index), let location = rows[index].location else { return nil }
        id = ID(file: file, location: location)
        excerpt = (index - 1...index + 1).compactMap { i in
            guard rows.indices.contains(i), rows[i].location != nil else { return nil }
            return (i == index ? "› " : "  ") + rows[i].text
        }.joined(separator: "\n")
    }
}

/// Unsent notes are local to a single turn. Editing a note keeps its original order.
struct ReviewNotes: Codable, Equatable {
    private var batches: [String: [ReviewNote]] = [:]

    subscript(turn: String) -> [ReviewNote] { batches[turn] ?? [] }

    mutating func removeAll(for turn: String) { batches[turn] = nil }

    mutating func set(_ note: ReviewNote, for turn: String) {
        var edited = note
        edited.message = edited.message.trimmingCharacters(in: .whitespacesAndNewlines)
        if edited.message.isEmpty { return }
        if let i = self[turn].firstIndex(where: { $0.id == note.id }) {
            batches[turn]?[i] = edited
        } else {
            batches[turn, default: []].append(edited)
        }
    }

    mutating func remove(_ id: ReviewNote.ID, for turn: String) {
        batches[turn]?.removeAll { $0.id == id }
        if self[turn].isEmpty { batches[turn] = nil }
    }

    mutating func append(to draft: String, for turn: String) -> String {
        guard let notes = batches.removeValue(forKey: turn), !notes.isEmpty else { return draft }
        let entries = notes.enumerated().map { i, note in
            """
            \(i + 1). \(note.id.file) · \(note.id.location.label)
            \(note.excerpt)
            批注：\(note.message)
            """
        }
        let intro = "请按以下批注修改。行号来自当时的差异，› 标出目标行，请结合当前文件定位。"
        return draft + (draft.isEmpty ? "" : "\n\n") + ([intro] + entries).joined(separator: "\n\n")
    }
}

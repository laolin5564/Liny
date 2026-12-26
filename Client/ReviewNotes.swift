import Foundation

/// Both the line-number gutter and review anchors use this one unified-diff parser.
struct ReviewLine {
    struct Location: Hashable, Codable {
        let old, new: Int?

        var label: String {
            [old.map { "旧行 \($0)" }, new.map { "新行 \($0)" }].compactMap { $0 }.joined(separator: " → ")
        }
    }

    let text: String
    var location: Location?
    var isHunk: Bool { text.hasPrefix("@@ ") }

    static func parse(_ patch: String) -> [Self] {
        let hasHunk = patch.hasPrefix("@@ ") || patch.contains("\n@@ ")
        var rows: [Self] = []
        var old = 0
        var new = 0
        var inside = false
        patch.enumerateLines { line, _ in
            var row = Self(text: line)
            if row.isHunk {
                let parts = line.split(separator: " ", maxSplits: 3)
                func start(_ part: Substring, prefix: Character) -> Int? {
                    guard part.first == prefix else { return nil }
                    return Int(part.dropFirst().prefix(while: { $0.isNumber }))
                }
                inside = false
                if parts.count == 4, parts[3].hasPrefix("@@"),
                    let a = start(parts[1], prefix: "-"), let b = start(parts[2], prefix: "+")
                {
                    old = a
                    new = b
                    inside = true
                }
            } else if line.hasPrefix("diff --git ") {
                inside = false
                if hasHunk { return }
            } else if !inside {
                if hasHunk && (line.hasPrefix("index ") || line.hasPrefix("--- ") || line.hasPrefix("+++ ")) {
                    return
                }
            } else if let sign = line.first, " +-".contains(sign), old < Int.max, new < Int.max {
                row.location = Location(old: sign == "+" ? nil : old, new: sign == "-" ? nil : new)
                if sign != "+" { old += 1 }
                if sign != "-" { new += 1 }
            }
            rows.append(row)
        }
        return rows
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

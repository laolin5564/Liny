import CryptoKit
import Foundation

/// The displayed patch, its UTF-16 offsets and the excerpt all come from one immutable snapshot.
struct DiffQuote {
    let lines: [ReviewLine]
    let revision: String
    let columns: Int
    let numbered: IndexSet
    private let offsets: [Int]
    private let spaces: [String]
    private let moves: [String]

    init(patch: String) {
        let lines = ReviewLine.parse(patch)
        let largest = lines.reduce(0) { max($0, $1.location?.old ?? 0, $1.location?.new ?? 0) }
        let digits = max(2, String(largest).utf8.count)
        let columns = digits * 2 + 3
        var numbered = IndexSet()
        var offsets = [0]
        offsets.reserveCapacity(lines.count + 1)
        for (index, line) in lines.enumerated() {
            if line.location != nil { numbered.insert(index) }
            let prefix = line.location == nil ? 0 : columns
            offsets.append(offsets[index] + prefix + line.text.utf16.count + 1)
        }
        self.lines = lines
        self.columns = columns
        self.offsets = offsets
        self.numbered = numbered
        spaces = (0...digits).map { String(repeating: " ", count: $0) }
        moves = lines.prefix(while: { !$0.isHunk }).map(\.text).filter {
            $0.hasPrefix("rename from ") || $0.hasPrefix("rename to ")
                || $0.hasPrefix("copy from ") || $0.hasPrefix("copy to ")
        }
        // Hash the original bytes, including headers and line endings. Older hosts return only text.
        revision = SHA256.hash(data: Data(patch.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func appendPrefix(for line: ReviewLine, to text: inout String) {
        guard let location = line.location else { return }
        func number(_ value: Int?) -> String {
            let digits = value.map(String.init) ?? ""
            return spaces[spaces.count - 1 - digits.utf8.count] + digits
        }
        text += number(location.old)
        text += " "
        text += number(location.new)
        text += "  "
    }

    func prefix(for line: ReviewLine) -> String {
        var text = ""
        appendPrefix(for: line, to: &text)
        return text
    }

    func range(for index: Int) -> NSRange {
        NSRange(location: offsets[index], length: offsets[index + 1] - offsets[index])
    }

    private func row(at offset: Int) -> Int {
        var low = 0
        var high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if offsets[middle + 1] <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }

    func gutterRow(at offset: Int) -> Int? {
        guard offset >= 0, offset < offsets[lines.count] else { return nil }
        let index = row(at: offset)
        return numbered.contains(index) && offset - offsets[index] < columns ? index : nil
    }

    func rows(in range: NSRange) -> IndexSet {
        let length = offsets[lines.count]
        guard range.location >= 0, range.location < length, range.length > 0,
            range.length <= length - range.location
        else { return [] }
        // A selection ending at the next row's first column does not include that row.
        let rows = row(at: range.location)...row(at: NSMaxRange(range) - 1)
        return numbered.intersection(IndexSet(integersIn: rows))
    }

    func selectedLines(in range: NSRange) -> [ReviewLine] {
        rows(in: range).map { lines[$0] }
    }

    func draft(
        in range: NSRange, projectID: String, sessionID: String, turnID: String, path: String,
        projectName: String = "", agent: String = ""
    ) -> String? {
        draft(
            rows: rows(in: range), projectID: projectID, sessionID: sessionID, turnID: turnID,
            path: path, projectName: projectName, agent: agent)
    }

    func draft(
        rows: IndexSet, projectID: String, sessionID: String, turnID: String, path: String,
        projectName: String = "", agent: String = ""
    ) -> String? {
        guard !rows.isEmpty, rows.isSubset(of: numbered) else { return nil }
        let project = projectName.isEmpty ? projectID : "\(projectName)（\(projectID)）"
        let member = agent.isEmpty ? "" : " · 智能体 \(agent)"
        var body = [
            "项目 \(project) · 会话 \(sessionID)",
            "原任务 \(turnID)\(member)",
            "文件 \(path)",
        ]
        body += moves
        body.append("补丁版本 SHA-256 \(revision)")
        for index in rows {
            let line = lines[index]
            if let location = line.location { body.append("> [\(location.label)] " + line.text) }
        }
        body.append("我的意见：")
        return body.joined(separator: "\n")
    }
}

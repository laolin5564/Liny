import Foundation
import SwiftUI

#if os(macOS)
import AppKit

/// 消息正文的原生 Markdown 视图。
struct MessageMarkdown: View, Equatable {
    let text: String
    var streaming = false
    @StateObject private var selection = MDSelection()

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.streaming == rhs.streaming
    }

    // Lazy rows are recreated as they re-enter the viewport. Reuse only
    // completed documents so each intermediate stream prefix isn't retained.
    private final class Document {
        let blocks: [MDBlock]
        init(_ source: String) { blocks = MDParser.parse(source) }
    }
    private static let cache: NSCache<NSString, Document> = {
        let cache = NSCache<NSString, Document>()
        cache.countLimit = 512
        cache.totalCostLimit = 2_000_000
        return cache
    }()

    private var blocks: [MDBlock] {
        if streaming { return MDParser.parse(text) }
        let key = text as NSString
        if let document = Self.cache.object(forKey: key) { return document.blocks }
        let document = Document(text)
        Self.cache.setObject(document, forKey: key, cost: text.utf8.count)
        return document.blocks
    }

    var body: some View {
        MDBlocksView(blocks: blocks, spacing: 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
            .tint(MDTheme.accent)
            .environmentObject(selection)
    }
}

// MARK: - 主题

private enum MDTheme {
    static let bodySize: CGFloat = 14.5
    static let codeSize: CGFloat = 12.5
    static let lineSpacing: CGFloat = 5

    static let accent = dynamic(light: 0xCA5B36, dark: 0xFF946B)
    static let codeBackground = dynamic(light: 0xF8F6F2, dark: 0x262422)
    static let inlineBackground = dynamic(light: 0xF0ECE6, dark: 0x37332F)
    static let hairline = Color.primary.opacity(0.11)

    private static func dynamic(light: Int, dark: Int) -> Color {
        let lightColor = color(light)
        let darkColor = color(dark)
        return Color(
            nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? darkColor : lightColor
            })
    }

    private static func color(_ hex: Int) -> NSColor {
        let red = CGFloat((hex >> 16) & 0xFF) / 255
        let green = CGFloat((hex >> 8) & 0xFF) / 255
        let blue = CGFloat(hex & 0xFF) / 255
        return NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }
}

#endif

// MARK: - macOS 与 iPhone 共用的 Markdown 数据模型

enum MDBlock: Equatable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case code(language: String, text: String)
    case quote([MDBlock])
    case list(MDList)
    case table(MDTable)
    case rule

    var isHeading: Bool {
        if case .heading = self { return true }
        return false
    }
}

struct MDList: Equatable {
    var ordered: Bool
    var start: Int
    var loose: Bool
    var items: [MDListItem]
}

struct MDListItem: Equatable {
    var checked: Bool?
    var blocks: [MDBlock]
}

enum MDColumnAlignment: Equatable {
    case leading, center, trailing
}

struct MDTable: Equatable {
    var alignments: [MDColumnAlignment]
    /// 首行为表头，每行列数均与 alignments 一致。
    var rows: [[String]]
}

// MARK: - 块级解析

private struct MDFence {
    var symbol: Character
    var count: Int
    var indent: Int
    var info: String

    /// 识别围栏起始行；maxIndent 之外的缩进视为普通内容。
    static func opening(_ line: String, maxIndent: Int = 3) -> MDFence? {
        let indent = MDParser.indent(line)
        guard indent <= maxIndent else { return nil }
        let body = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let symbol = body.first, symbol == "`" || symbol == "~" else { return nil }
        let count = body.prefix(while: { $0 == symbol }).count
        guard count >= 3 else { return nil }
        let info = body.dropFirst(count).trimmingCharacters(in: .whitespaces)
        if symbol == "`" && info.contains("`") { return nil }
        return MDFence(symbol: symbol, count: count, indent: indent, info: info)
    }

    func isClosed(by line: String, maxIndent: Int = 3) -> Bool {
        guard let other = MDFence.opening(line, maxIndent: maxIndent) else { return false }
        return other.symbol == symbol && other.count >= count && other.info.isEmpty
    }
}

private struct MDFenceTracker {
    private var fence: MDFence?

    init() {
        fence = nil
    }

    var isOpen: Bool { fence != nil }

    mutating func feed(_ line: String) {
        if let current = fence {
            if current.isClosed(by: line, maxIndent: Int.max) { fence = nil }
        } else {
            fence = MDFence.opening(line, maxIndent: Int.max)
        }
    }
}

private struct MDListMarker {
    var symbol: Character
    var number: Int?
    var indent: Int
    var contentOffset: Int
    var content: String
}

enum MDParser {
    private static let maxDepth = 12

    static func parse(_ source: String) -> [MDBlock] {
        let normalized =
            source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines =
            normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }
        return parse(lines, depth: 0)
    }

    private static func parse(_ lines: [String], depth: Int) -> [MDBlock] {
        var blocks: [MDBlock] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if isBlank(line) {
                i += 1
            } else if let fence = MDFence.opening(line) {
                blocks.append(parseFence(fence, lines, &i))
            } else if indent(line) >= 4 {
                blocks.append(parseIndentedCode(lines, &i))
            } else if let heading = heading(line) {
                if !heading.text.isEmpty {
                    blocks.append(.heading(level: heading.level, text: heading.text))
                }
                i += 1
            } else if isRule(line) {
                blocks.append(.rule)
                i += 1
            } else if depth < maxDepth, isQuote(line) {
                blocks.append(parseQuote(lines, &i, depth: depth))
            } else if depth < maxDepth, let marker = listMarker(line) {
                blocks.append(parseList(marker, lines, &i, depth: depth))
            } else if let alignments = tableAlignments(lines, i) {
                blocks.append(parseTable(alignments, lines, &i))
            } else {
                blocks.append(parseParagraph(lines, &i))
            }
        }
        return blocks
    }

    // MARK: 各类块

    private static func parseFence(_ fence: MDFence, _ lines: [String], _ i: inout Int) -> MDBlock {
        var code: [String] = []
        i += 1
        // 流式输出时可能还没有结束围栏，此时一直取到末尾。
        while i < lines.count {
            let line = lines[i]
            i += 1
            if fence.isClosed(by: line) { break }
            code.append(strip(line, fence.indent))
        }
        let language = fence.info.split(separator: " ").first.map { String($0) } ?? ""
        return .code(language: language, text: code.joined(separator: "\n"))
    }

    private static func parseIndentedCode(_ lines: [String], _ i: inout Int) -> MDBlock {
        var code: [String] = []
        while i < lines.count, isBlank(lines[i]) || indent(lines[i]) >= 4 {
            code.append(strip(lines[i], 4))
            i += 1
        }
        while let last = code.last, isBlank(last) { code.removeLast() }
        return .code(language: "", text: code.joined(separator: "\n"))
    }

    private static func parseQuote(_ lines: [String], _ i: inout Int, depth: Int) -> MDBlock {
        var inner: [String] = []
        var tracker = MDFenceTracker()
        while i < lines.count {
            let line = lines[i]
            if isQuote(line) {
                var content = line.drop(while: { $0 == " " || $0 == "\t" }).dropFirst()
                if content.first == " " { content = content.dropFirst() }
                let stripped = String(content)
                tracker.feed(stripped)
                inner.append(stripped)
            } else if !isBlank(line), !tracker.isOpen,
                let last = inner.last, !isBlank(last),
                !interruptsParagraph(lines, i)
            {
                inner.append(line)
            } else {
                break
            }
            i += 1
        }
        return .quote(parse(inner, depth: depth + 1))
    }

    private static func parseList(
        _ first: MDListMarker, _ lines: [String], _ i: inout Int, depth: Int
    ) -> MDBlock {
        var list = MDList(
            ordered: first.number != nil, start: first.number ?? 1, loose: false, items: []
        )
        var marker = first
        while true {
            i += 1
            let content = itemLines(marker, lines, &i)
            list.items.append(listItem(content, depth: depth))

            guard i < lines.count, !isRule(lines[i]),
                let next = listMarker(lines[i]), next.symbol == first.symbol,
                (next.number != nil) == list.ordered
            else { break }
            if let last = content.last, content.count > 1, isBlank(last) { list.loose = true }
            marker = next
        }
        return .list(list)
    }

    /// 收集一个列表项的全部行，并去掉其外层缩进。
    private static func itemLines(
        _ marker: MDListMarker, _ lines: [String], _ i: inout Int
    ) -> [String] {
        // 模型常在有序列表下只缩进两格，这里放宽从属判断。
        let threshold = min(marker.contentOffset, marker.indent + 2)
        var result = [marker.content]
        var tracker = MDFenceTracker()
        tracker.feed(marker.content)
        var fenceStrip = marker.contentOffset

        while i < lines.count {
            let line = lines[i]
            if isBlank(line) {
                result.append(tracker.isOpen ? strip(line, fenceStrip) : "")
            } else if indent(line) >= threshold {
                let wasOpen = tracker.isOpen
                let columns = wasOpen ? fenceStrip : min(indent(line), marker.contentOffset)
                let stripped = strip(line, columns)
                tracker.feed(stripped)
                if !wasOpen && tracker.isOpen { fenceStrip = columns }
                result.append(stripped)
            } else if !tracker.isOpen, let last = result.last, !isBlank(last),
                listMarker(line) == nil, !interruptsParagraph(lines, i)
            {
                result.append(line)
            } else {
                break
            }
            i += 1
        }
        return result
    }

    private static func listItem(_ content: [String], depth: Int) -> MDListItem {
        var content = content
        var checked: Bool?
        if let first = content.first {
            let prefix = first.prefix(4).lowercased()
            if prefix == "[ ] " { checked = false }
            if prefix == "[x] " { checked = true }
            if checked != nil { content[0] = String(first.dropFirst(4)) }
        }
        return MDListItem(checked: checked, blocks: parse(content, depth: depth + 1))
    }

    private static func parseTable(
        _ alignments: [MDColumnAlignment], _ lines: [String], _ i: inout Int
    ) -> MDBlock {
        var rows = [tableCells(lines[i])]
        i += 2
        while i < lines.count, !isBlank(lines[i]), lines[i].contains("|"),
            !startsBlock(lines[i])
        {
            var cells = tableCells(lines[i])
            let count = alignments.count
            if cells.count > count {
                // 多余单元格并入末列，避免丢失内容。
                let tail = cells[(count - 1)...].joined(separator: " | ")
                cells = Array(cells[..<(count - 1)]) + [tail]
            }
            while cells.count < count { cells.append("") }
            rows.append(cells)
            i += 1
        }
        return .table(MDTable(alignments: alignments, rows: rows))
    }

    private static func parseParagraph(_ lines: [String], _ i: inout Int) -> MDBlock {
        var content = [trimTrailing(lines[i])]
        i += 1
        while i < lines.count, !isBlank(lines[i]), !interruptsParagraph(lines, i) {
            content.append(trimTrailing(lines[i]))
            i += 1
        }
        return .paragraph(content.joined(separator: "\n"))
    }

    // MARK: 行识别

    private static func startsBlock(_ line: String) -> Bool {
        MDFence.opening(line) != nil || heading(line) != nil || isRule(line) || isQuote(line)
    }

    private static func interruptsParagraph(_ lines: [String], _ i: Int) -> Bool {
        let line = lines[i]
        if startsBlock(line) { return true }
        if let marker = listMarker(line), !marker.content.isEmpty,
            marker.number == nil || marker.number == 1
        {
            return true
        }
        return tableAlignments(lines, i) != nil
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        guard indent(line) <= 3 else { return nil }
        let body = line.trimmingCharacters(in: .whitespaces)
        let level = body.prefix(while: { $0 == "#" }).count
        guard level >= 1, level <= 6 else { return nil }
        let rest = body.dropFirst(level)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        // 去掉可选的结尾 #，但保留 “C#” 这类正文。
        var withoutHashes = Substring(text)
        while withoutHashes.last == "#" { withoutHashes = withoutHashes.dropLast() }
        if withoutHashes.isEmpty || withoutHashes.last == " " || withoutHashes.last == "\t" {
            text = withoutHashes.trimmingCharacters(in: .whitespaces)
        }
        return (level, text)
    }

    private static func isRule(_ line: String) -> Bool {
        guard indent(line) <= 3 else { return false }
        var symbol: Character?
        var count = 0
        for character in line where character != " " && character != "\t" {
            guard character == "-" || character == "*" || character == "_" else { return false }
            if let symbol, symbol != character { return false }
            symbol = character
            count += 1
        }
        return count >= 3
    }

    private static func isQuote(_ line: String) -> Bool {
        indent(line) <= 3 && line.first(where: { $0 != " " && $0 != "\t" }) == ">"
    }

    private static func listMarker(_ line: String) -> MDListMarker? {
        let leading = indent(line)
        guard leading <= 3 else { return nil }
        let body = line.drop(while: { $0 == " " || $0 == "\t" })
        guard let first = body.first else { return nil }

        var symbol = first
        var number: Int?
        var width = 1
        if first != "-" && first != "*" && first != "+" {
            let digits = body.prefix(while: { $0 >= "0" && $0 <= "9" })
            guard !digits.isEmpty, digits.count <= 9, let value = Int(digits),
                let delimiter = body.dropFirst(digits.count).first,
                delimiter == "." || delimiter == ")"
            else { return nil }
            symbol = delimiter
            number = value
            width = digits.count + 1
        }

        let rest = String(body.dropFirst(width))
        if isBlank(rest) {
            return MDListMarker(
                symbol: symbol, number: number, indent: leading,
                contentOffset: leading + width + 1, content: ""
            )
        }
        let spaces = indent(rest)
        guard spaces > 0 else { return nil }
        let padding = spaces > 4 ? 1 : spaces
        return MDListMarker(
            symbol: symbol, number: number, indent: leading,
            contentOffset: leading + width + padding, content: strip(rest, padding)
        )
    }

    /// 若第 i 行是表头，返回各列对齐方式。
    private static func tableAlignments(_ lines: [String], _ i: Int) -> [MDColumnAlignment]? {
        guard i + 1 < lines.count, lines[i].contains("|") else { return nil }
        let delimiter = lines[i + 1].trimmingCharacters(in: .whitespaces)
        guard !delimiter.isEmpty,
            delimiter.allSatisfy({ "|:- \t".contains($0) })
        else { return nil }

        let count = tableCells(lines[i]).count
        let cells = tableCells(delimiter)
        let complete =
            cells.count == count && delimiter.contains("|")
            && cells.allSatisfy { cell in
                cell.contains("-") && !cell.contains(" ")
            }
        // 流式输出中分隔行可能只到了一半，提前按表格展示以减少跳动。
        let partial = i + 2 == lines.count && delimiter.hasPrefix("|") && cells.count <= count
        guard complete || partial else { return nil }

        var result = cells.map { cell -> MDColumnAlignment in
            guard cell.count > 1, cell.hasSuffix(":") else { return .leading }
            return cell.hasPrefix(":") ? .center : .trailing
        }
        while result.count < count { result.append(.leading) }
        return result
    }

    private static func tableCells(_ line: String) -> [String] {
        var body = Substring(line.trimmingCharacters(in: .whitespaces))
        if body.first == "|" { body = body.dropFirst() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in body {
            if escaped {
                if character != "|" { current.append("\\") }
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || cells.isEmpty { cells.append(last) }
        return cells
    }

    // MARK: 空白处理

    static func isBlank(_ line: String) -> Bool {
        line.allSatisfy { $0 == " " || $0 == "\t" }
    }

    /// 前导空白的列数，制表位为 4。
    static func indent(_ line: String) -> Int {
        var column = 0
        for character in line {
            if character == " " {
                column += 1
            } else if character == "\t" {
                column += 4 - column % 4
            } else {
                break
            }
        }
        return column
    }

    /// 最多移除指定列数的前导空白，其余缩进原样保留。
    private static func strip(_ line: String, _ columns: Int) -> String {
        guard columns > 0 else { return line }
        var column = 0
        var index = line.startIndex
        while index < line.endIndex, column < columns {
            if line[index] == " " {
                column += 1
            } else if line[index] == "\t" {
                column += 4 - column % 4
            } else {
                break
            }
            index = line.index(after: index)
        }
        let extra = max(0, column - columns)
        return String(repeating: " ", count: extra) + String(line[index...])
    }

    private static func trimTrailing(_ line: String) -> String {
        var result = Substring(line)
        while result.last == " " || result.last == "\t" { result = result.dropLast() }
        return String(result)
    }
}

// MARK: - 行内解析

enum MDInline {
    /// 临时插入的标点，用于补足 CommonMark 在中文旁识别加粗的边界条件，解析后移除。
    private static let boundary: Character = "\u{2056}"

    private static let urlPattern = try? NSRegularExpression(
        pattern: "https?://[A-Za-z0-9\\-._~:/?#\\[\\]@!$&'()*+,;=%]+"
    )

    static func parse(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        let hasBoundary = source.contains(boundary)
        let prepared = hasBoundary ? source : addBoundaries(source)
        var result = (try? AttributedString(markdown: prepared, options: options)) ?? AttributedString(source)
        if !hasBoundary {
            while let range = result.range(of: String(boundary)) {
                result.removeSubrange(range)
            }
        }
        replaceLineBreakTags(&result)
        sanitizeLinks(&result)
        detectLinks(&result)
        return result
    }

    /// 让 `**标题：**正文`、`使用**“引用”**` 等中文常见写法也能识别为加粗。
    private static func addBoundaries(_ source: String) -> String {
        guard source.contains("**") else { return source }
        let characters = Array(source)
        var output = ""
        output.reserveCapacity(source.utf8.count + 16)
        var isOpen = false
        var i = 0

        while i < characters.count {
            let character = characters[i]
            if character == "\\", i + 1 < characters.count {
                output.append(character)
                output.append(characters[i + 1])
                i += 2
                continue
            }
            guard character == "`" || character == "*" else {
                output.append(character)
                i += 1
                continue
            }

            let end = runEnd(characters, i)
            if character == "`" {
                let stop = codeSpanEnd(characters, from: end, ticks: end - i) ?? end
                output.append(contentsOf: characters[i..<stop])
                i = stop
                continue
            }

            let previous: Character? = i > 0 ? characters[i - 1] : nil
            let next: Character? = end < characters.count ? characters[end] : nil
            var before = false
            var after = false
            if end - i == 2 {
                if isOpen {
                    if let previous, !previous.isWhitespace {
                        isOpen = false
                        after = isMark(previous) && isWord(next)
                    }
                } else if let next, !next.isWhitespace {
                    isOpen = true
                    before = isMark(next) && isWord(previous)
                }
            }
            if before { output.append(boundary) }
            output.append(contentsOf: characters[i..<end])
            if after { output.append(boundary) }
            i = end
        }
        return output
    }

    private static func runEnd(_ characters: [Character], _ start: Int) -> Int {
        var end = start
        while end < characters.count, characters[end] == characters[start] { end += 1 }
        return end
    }

    private static func codeSpanEnd(_ characters: [Character], from start: Int, ticks: Int) -> Int? {
        var i = start
        while i < characters.count {
            if characters[i] == "`" {
                let end = runEnd(characters, i)
                if end - i == ticks { return end }
                i = end
            } else {
                i += 1
            }
        }
        return nil
    }

    private static func isMark(_ character: Character) -> Bool {
        character.isPunctuation || character.isSymbol
    }

    private static func isWord(_ character: Character?) -> Bool {
        guard let character else { return false }
        return !character.isWhitespace && !character.isPunctuation
    }

    private static func replaceLineBreakTags(_ text: inout AttributedString) {
        var ranges: [Range<AttributedString.Index>] = []
        for run in text.runs {
            guard let intent = run.inlinePresentationIntent, intent.contains(.inlineHTML) else {
                continue
            }
            let tag = String(text[run.range].characters)
                .lowercased()
                .replacingOccurrences(of: " ", with: "")
            if tag == "<br>" || tag == "<br/>" { ranges.append(run.range) }
        }
        for range in ranges.reversed() {
            text.replaceSubrange(range, with: AttributedString("\n"))
        }
    }

    /// 消息内容不可信，仅允许打开网页和邮件链接。
    private static func sanitizeLinks(_ text: inout AttributedString) {
        let snapshot = text
        for run in snapshot.runs {
            guard let url = run.link else { continue }
            let scheme = url.scheme?.lowercased() ?? ""
            if !["http", "https", "mailto"].contains(scheme) {
                text[run.range].link = nil
            }
        }
    }

    private static func detectLinks(_ text: inout AttributedString) {
        let plain = String(text.characters)
        guard plain.contains("://"), let urlPattern else { return }
        let whole = NSRange(plain.startIndex..<plain.endIndex, in: plain)
        for match in urlPattern.matches(in: plain, range: whole) {
            guard let found = Range(match.range, in: plain) else { continue }
            var candidate = plain[found]
            while let last = candidate.last {
                let unbalanced = last == ")" && !candidate.contains("(")
                guard unbalanced || ".,;:!?'*]".contains(last) else { break }
                candidate = candidate.dropLast()
            }
            guard let url = URL(string: String(candidate)), url.host != nil else { continue }

            let offset = plain.distance(from: plain.startIndex, to: candidate.startIndex)
            let start = text.index(text.startIndex, offsetByCharacters: offset)
            let end = text.index(start, offsetByCharacters: candidate.count)
            let occupied = text[start..<end].runs.contains { run in
                run.link != nil || run.inlinePresentationIntent?.contains(.code) == true
            }
            if !occupied { text[start..<end].link = url }
        }
    }
}

#if os(macOS)
private extension MDInline {
    private static let cache: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 1000
        cache.totalCostLimit = 2_000_000
        return cache
    }()

    static func attributed(_ source: String, size: CGFloat, semibold: Bool) -> NSAttributedString {
        let key = "\(size)|\(semibold)|\(source)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let value = style(parse(source), size: size, semibold: semibold)
        cache.setObject(value, forKey: key, cost: key.length)
        return value
    }

    private static func style(_ text: AttributedString, size: CGFloat, semibold: Bool) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            let weight: NSFont.Weight = semibold || intent.contains(.stronglyEmphasized) ? .semibold : .regular
            var font = NSFont.systemFont(ofSize: size, weight: weight)
            var attributes: [NSAttributedString.Key: Any] = [:]
            if intent.contains(.code) {
                font = .monospacedSystemFont(ofSize: size - 1.5, weight: weight)
                attributes[.backgroundColor] = NSColor(MDTheme.inlineBackground)
            }
            if intent.contains(.emphasized) {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            attributes[.font] = font
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            result.append(NSAttributedString(string: String(text[run.range].characters), attributes: attributes))
        }
        return result
    }
}

// MARK: - 一条回复共享一个选区

/// SwiftUI 仍负责列表、引用和横向滚动的排版。按文档顺序串起各块，
/// 不依赖懒加载时的创建顺序、表格单元格高度或当前滚动位置。
@MainActor
private final class MDSelection: ObservableObject {
    let views = NSHashTable<MDTextView>.weakObjects()

    private var ordered: [MDTextView] {
        views.allObjects.filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
            .sorted { $0.path < $1.path }
    }

    func clear() {
        for view in views.allObjects { view.highlight(0, 0) }
    }

    var hasSelection: Bool {
        views.allObjects.contains { $0.selectionRange.length > 0 }
    }

    func selectAll(except owner: MDTextView) {
        for view in ordered where view !== owner { view.highlight(0, view.length) }
    }

    var string: String {
        var result = ""
        var previous: MDTextView?
        for view in ordered where view.selectionRange.length > 0 {
            if let previous {
                if previous.marker { result += " " }
                else if view.continuesRow { result += "\t" }
                else { result += previous.path.first == view.path.first ? "\n" : "\n\n" }
            }
            result += (view.string as NSString).substring(with: view.selectionRange)
            previous = view
        }
        return result
    }

    /// AppKit tracks the mouse (including autoscroll) in the view where the drag
    /// started. Extend just the out-of-bounds part into the other text views.
    func extend(from owner: MDTextView, anchor: Int, to point: NSPoint, native: NSRange) -> NSRange {
        let parts = ordered
        guard parts.count > 1, let start = parts.firstIndex(of: owner) else { return native }
        // Match the line first, then the cell or bullet on that line. A short
        // last paragraph must still win when the pointer is far to its right.
        func distance(_ view: MDTextView) -> (CGFloat, CGFloat) {
            let rect = view.convert(view.bounds, to: nil)
            let dx = max(0, rect.minX - point.x, point.x - rect.maxX)
            let dy = max(0, rect.minY - point.y, point.y - rect.maxY)
            return (dy, dx)
        }
        let offsets = parts.map(distance)
        let end = offsets.indices.min { offsets[$0] < offsets[$1] } ?? start
        for (index, view) in parts.enumerated() where index != start {
            if index < min(start, end) || index > max(start, end) {
                view.highlight(0, 0)
            } else if index == end {
                let offset = view.offset(at: point)
                view.highlight(start < end ? 0 : offset, start < end ? offset : view.length)
            } else {
                view.highlight(0, view.length)
            }
        }
        if start == end { return native }
        let anchor = min(anchor, owner.length)
        return start < end ? NSRange(location: anchor, length: owner.length - anchor)
            : NSRange(location: 0, length: anchor)
    }
}

private final class MDTextView: NSTextView {
    weak var selection: MDSelection?
    var path = IndexPath()
    var marker = false
    var continuesRow = false
    var length: Int { textStorage?.length ?? 0 }
    private var anchor: Int?

    func offset(at point: NSPoint) -> Int {
        let local = convert(point, from: nil)
        if local.y < bounds.minY { return 0 }
        if local.y >= bounds.maxY { return length }
        return min(length, characterIndexForInsertion(at: local))
    }

    // Only the first responder owns a native selection. Marking other views
    // with real selections would start a text drag when clicked a second time.
    private var highlightRange = NSRange(location: 0, length: 0)
    var selectionRange: NSRange { highlightRange.length > 0 ? highlightRange : selectedRange() }

    func highlight(_ start: Int, _ end: Int) {
        let range = NSRange(location: start, length: end - start)
        guard range != highlightRange, let layoutManager else { return }
        if highlightRange.length > 0 {
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: highlightRange)
        }
        highlightRange = range
        if range.length > 0 {
            layoutManager.addTemporaryAttribute(.backgroundColor, value: NSColor.selectedTextBackgroundColor,
                                                forCharacterRange: range)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        selection?.clear()
        anchor = offset(at: event.locationInWindow)
        defer { anchor = nil }
        super.mouseDown(with: event)
    }

    override func selectionRange(forProposedRange range: NSRange, granularity: NSSelectionGranularity) -> NSRange {
        let native = super.selectionRange(forProposedRange: range, granularity: granularity)
        guard let anchor, let selection, let event = NSApp.currentEvent,
            event.type == .leftMouseDragged || event.type == .leftMouseUp || event.type == .periodic
        else { return native }
        let point = event.type == .periodic ? window?.mouseLocationOutsideOfEventStream : event.locationInWindow
        guard let point else { return native }
        return selection.extend(from: self, anchor: anchor, to: point, native: native)
    }

    override func selectAll(_ sender: Any?) {
        super.selectAll(sender)
        selection?.selectAll(except: self)
    }

    // A drag starting exactly at the end of a paragraph can select only peers.
    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selection?.hasSelection == true }
        return super.validateMenuItem(item)
    }

    override func copy(_ sender: Any?) {
        guard selection?.hasSelection == true else { return }
        _ = writeSelection(to: .general, types: writablePasteboardTypes)
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let selection else { return false }
        return pasteboard.setString(selection.string, forType: .string)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        selection?.clear()
        setSelectedRange(NSRange(location: 0, length: 0))
        return true
    }
}

private struct MDSelectableText: NSViewRepresentable {
    @EnvironmentObject private var selection: MDSelection
    let path: IndexPath
    let text: NSAttributedString
    var lineSpacing: CGFloat = MDTheme.lineSpacing
    var color: NSColor = .labelColor
    var marker = false
    var continuesRow = false

    func makeNSView(context: Context) -> MDTextView {
        let view = MDTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.linkTextAttributes = [.foregroundColor: NSColor(MDTheme.accent)]
        view.isAutomaticLinkDetectionEnabled = false
        return view
    }

    func updateNSView(_ view: MDTextView, context: Context) {
        if view.selection !== selection {
            view.selection?.views.remove(view)
            view.selection = selection
            selection.views.add(view)
        }
        view.path = path
        view.marker = marker
        view.continuesRow = continuesRow
        let content = NSMutableAttributedString(attributedString: text)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        switch context.environment.multilineTextAlignment {
        case .center: style.alignment = .center
        case .trailing: style.alignment = .right
        default: break
        }
        content.addAttributes([.paragraphStyle: style, .foregroundColor: color],
                              range: NSRange(location: 0, length: content.length))
        guard let storage = view.textStorage, !storage.isEqual(to: content) else { return }
        let range = view.selectionRange
        let preserve = range.length > 0 && range.upperBound <= content.length
            && storage.string.utf16.prefix(range.upperBound).elementsEqual(content.string.utf16.prefix(range.upperBound))
        view.highlight(0, 0)
        storage.setAttributedString(content)
        if preserve && view.window?.firstResponder !== view {
            view.highlight(range.location, range.upperBound)
        } else {
            view.setSelectedRange(preserve ? range : NSRange(location: 0, length: 0))
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: MDTextView, context: Context) -> CGSize? {
        guard let layout = view.layoutManager, let container = view.textContainer else { return nil }
        guard proposal.width != 0 else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? max(1, ceil(text.size().width))
        // SwiftUI probes several widths before placement. Restore the live
        // container so a probe never changes line wrapping or hit testing.
        let prior = container.size
        defer { container.size = prior }
        container.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let glyphs = NSRange(location: 0, length: layout.numberOfGlyphs)
        let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
        return CGSize(width: min(width, ceil(bounds.width)), height: ceil(layout.usedRect(for: container).maxY))
    }
}

// MARK: - 视图

private struct MDInlineText: View {
    let path: IndexPath
    let source: String
    var size: CGFloat = MDTheme.bodySize
    var semibold = false
    var lineSpacing: CGFloat = MDTheme.lineSpacing
    var secondary = false
    var continuesRow = false

    var body: some View {
        let value = MDInline.attributed(source, size: size, semibold: semibold)
        MDSelectableText(path: path, text: value, lineSpacing: lineSpacing,
                         color: secondary ? .secondaryLabelColor : .labelColor, continuesRow: continuesRow)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct MDBlocksView: View {
    let blocks: [MDBlock]
    let spacing: CGFloat
    var path = IndexPath()

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(blocks.indices, id: \.self) { index in
                MDBlockView(block: blocks[index], path: path.appending(index)).equatable()
                    .padding(.top, index > 0 && blocks[index].isHeading ? 6 : 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MDBlockView: View, Equatable {
    let block: MDBlock
    let path: IndexPath

    var body: some View {
        switch block {
        case .heading(let level, let text):
            MDInlineText(path: path, source: text, size: headingSize(level), semibold: true,
                         lineSpacing: 3, secondary: level == 6)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            MDInlineText(path: path, source: text)
        case .code(let language, let text):
            MDCodeView(language: language, code: text, path: path)
        case .quote(let blocks):
            MDBlocksView(blocks: blocks, spacing: 9, path: path)
                .padding(.leading, 14)
                .padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.primary.opacity(0.18))
                        .frame(width: 2)
                }
        case .list(let list):
            MDListView(list: list, path: path)
        case .table(let table):
            MDTableView(table: table, path: path)
        case .rule:
            Rectangle()
                .fill(MDTheme.hairline)
                .frame(height: 1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .accessibilityHidden(true)
        }
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 21
        case 2: return 18
        case 3: return 16
        case 4: return 15
        default: return MDTheme.bodySize
        }
    }
}

private struct MDListView: View {
    let list: MDList
    let path: IndexPath

    var body: some View {
        VStack(alignment: .leading, spacing: list.loose ? 10 : 6) {
            ForEach(Array(list.items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    marker(index: index, item: item)
                        .frame(width: markerWidth, alignment: .trailing)
                    MDBlocksView(blocks: item.blocks, spacing: list.loose ? 9 : 6,
                                 path: path.appending(index).appending(1))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var markerWidth: CGFloat {
        guard list.ordered else { return 16 }
        let digits = String(list.start + list.items.count - 1).count
        return CGFloat(digits) * 9.5 + 7
    }

    private func marker(index: Int, item: MDListItem) -> some View {
        let label = item.checked.map { $0 ? "☑" : "☐" } ?? (list.ordered ? "\(list.start + index)." : "•")
        let value = NSAttributedString(string: label, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: MDTheme.bodySize, weight: .regular)
        ])
        return MDSelectableText(path: path.appending(index).appending(0), text: value,
                                color: item.checked == true ? NSColor(MDTheme.accent) : .secondaryLabelColor,
                                marker: true)
            .fixedSize()
            .accessibilityLabel(item.checked.map { $0 ? "已完成" : "未完成" } ?? label)
    }
}

#endif

/// Most snippets and tables already fit. Only install a horizontal scroll
/// view for content that actually overflows the column.
struct MDOverflow<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ViewThatFits(in: .horizontal) {
            content.fixedSize()
            ScrollView(.horizontal) { content }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if os(macOS)
private struct MDCodeView: View {
    let language: String
    let code: String
    let path: IndexPath

    @State private var copied = false
    @State private var copyCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle()
                .fill(MDTheme.hairline)
                .frame(height: 1)
            MDOverflow {
                MDSelectableText(path: path, text: NSAttributedString(string: code.isEmpty ? " " : code,
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: MDTheme.codeSize, weight: .regular)]),
                    lineSpacing: 3.5)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MDTheme.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(MDTheme.hairline, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled { copied = false }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(verbatim: language.isEmpty ? "代码" : language)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.disabled)
            Spacer(minLength: 8)
            Button(action: copy) {
                Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11.5))
                    .fixedSize()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .textSelection(.disabled)
            .help("复制代码")
            .accessibilityLabel(copied ? "已复制代码" : "复制代码")
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private func copy() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copied = pasteboard.setString(code, forType: .string)
        copyCount += 1
    }
}

// MARK: - 表格

private struct MDTableView: View {
    let table: MDTable
    let path: IndexPath

    var body: some View {
        let columns = table.alignments.count
        let cells = table.rows.flatMap { $0 }
        MDOverflow {
            MDTableLayout(alignments: table.alignments, rowCount: table.rows.count) {
                // 子视图顺序由 MDTableLayout 约定：表头底色、单元格、行间线。
                Rectangle()
                    .fill(MDTheme.codeBackground)
                ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                    MDInlineText(path: path.appending(index), source: cell, size: 13.5, semibold: index < columns,
                                 lineSpacing: 3, continuesRow: index % columns != 0)
                        .multilineTextAlignment(textAlignment(table.alignments[index % columns]))
                }
                ForEach(0..<max(0, table.rows.count - 1), id: \.self) { _ in
                    Rectangle()
                        .fill(MDTheme.hairline)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(MDTheme.hairline, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func textAlignment(_ alignment: MDColumnAlignment) -> TextAlignment {
        switch alignment {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

#endif

/// 按内容确定列宽，单列过宽时换行；整体超宽由外层横向滚动承载。
struct MDTableLayout: Layout {
    let alignments: [MDColumnAlignment]
    let rowCount: Int

    private let maxCellWidth: CGFloat
    private let minCellWidth: CGFloat = 36
    private let horizontalPadding: CGFloat = 12
    private let verticalPadding: CGFloat = 8

    init(alignments: [MDColumnAlignment], rowCount: Int, maxCellWidth: CGFloat = 320) {
        self.maxCellWidth = maxCellWidth
        self.alignments = alignments
        self.rowCount = rowCount
    }

    struct Cache {
        var widths: [CGFloat]
        var heights: [CGFloat]
        var sizes: [CGSize]
    }

    func makeCache(subviews: Subviews) -> Cache {
        let columns = alignments.count
        var cache = Cache(
            widths: Array(repeating: minCellWidth, count: columns),
            heights: Array(repeating: 0, count: rowCount),
            sizes: []
        )
        let cellCount = columns * rowCount
        guard subviews.count > cellCount else { return cache }

        for index in 0..<cellCount {
            let ideal = subviews[index + 1].sizeThatFits(.unspecified).width
            let column = index % columns
            cache.widths[column] = max(cache.widths[column], min(maxCellWidth, ideal.rounded(.up)))
        }
        for index in 0..<cellCount {
            let proposal = ProposedViewSize(width: cache.widths[index % columns], height: nil)
            let size = subviews[index + 1].sizeThatFits(proposal)
            cache.sizes.append(size)
            let row = index / columns
            let height = size.height.rounded(.up) + verticalPadding * 2
            cache.heights[row] = max(cache.heights[row], height)
        }
        return cache
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        CGSize(width: totalWidth(cache), height: cache.heights.reduce(0, +))
    }

    func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache
    ) {
        let columns = alignments.count
        let cellCount = columns * rowCount
        guard cache.sizes.count == cellCount, subviews.count > cellCount else { return }
        let width = totalWidth(cache)

        subviews[0].place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: width, height: cache.heights[0])
        )

        var y = bounds.minY
        for row in 0..<rowCount {
            var x = bounds.minX
            for column in 0..<columns {
                let index = row * columns + column
                let columnWidth = cache.widths[column]
                let slack = max(0, columnWidth - cache.sizes[index].width)
                let shift: CGFloat
                switch alignments[column] {
                case .leading: shift = 0
                case .center: shift = slack / 2
                case .trailing: shift = slack
                }
                subviews[index + 1].place(
                    at: CGPoint(x: x + horizontalPadding + shift, y: y + verticalPadding),
                    proposal: ProposedViewSize(width: columnWidth, height: nil)
                )
                x += columnWidth + horizontalPadding * 2
            }
            y += cache.heights[row]

            let lineIndex = 1 + cellCount + row
            if row < rowCount - 1, lineIndex < subviews.count {
                subviews[lineIndex].place(
                    at: CGPoint(x: bounds.minX, y: y),
                    proposal: ProposedViewSize(width: width, height: 1)
                )
            }
        }
    }

    private func totalWidth(_ cache: Cache) -> CGFloat {
        cache.widths.reduce(0, +) + horizontalPadding * 2 * CGFloat(cache.widths.count)
    }
}

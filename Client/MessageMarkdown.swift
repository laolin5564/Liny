import Foundation
import SwiftUI

#if os(macOS)
import AppKit
#endif

// String equality folds canonically equivalent Unicode spellings. Selections
// and source-code copies need the actual scalars even when the glyphs agree.
private func mdSameText(_ lhs: String, _ rhs: String) -> Bool {
    let match = lhs.utf8.withContiguousStorageIfAvailable { left in
        rhs.utf8.withContiguousStorageIfAvailable { right in
            left.count == right.count && (left.baseAddress == right.baseAddress || left.elementsEqual(right))
        }
    }
    if let match, let equal = match { return equal }
    return lhs.utf8.elementsEqual(rhs.utf8)
}

#if os(macOS)
/// 消息正文的原生 Markdown 视图。
struct MessageMarkdown: View, Equatable {
    let text: String
    var streaming = false
    typealias SavedRanges = [IndexPath: (range: NSRange, bytes: Data)]
    @StateObject private var selection: MDSelection
    @StateObject private var stream = MDParser.Stream()

    init(text: String, streaming: Bool = false, bookmark: Binding<SavedRanges>? = nil, row: AnyHashable? = nil) {
        self.text = text
        self.streaming = streaming
        _selection = StateObject(wrappedValue: MDSelection(bookmark, row: row))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.streaming == rhs.streaming && mdSameText(lhs.text, rhs.text)
    }

    // Lazy rows are recreated as they re-enter the viewport. Reuse only
    // completed documents so each intermediate stream prefix isn't retained.
    private final class Document {
        let blocks: [MDBlock]
        init(_ blocks: [MDBlock]) { self.blocks = blocks }
    }
    private static let cache: NSCache<NSString, Document> = {
        let cache = NSCache<NSString, Document>()
        cache.countLimit = 512
        cache.totalCostLimit = 2_000_000
        return cache
    }()

    private var blocks: [MDBlock] {
        if streaming { return stream.update(text) }
        defer { stream.reset() }
        let key = text as NSString
        if let document = Self.cache.object(forKey: key) { return document.blocks }
        let document = Document(stream.current(text) ?? MDParser.parse(text))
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

/// Long prompts are literal text. Share native selection and glyph lookup
/// with replies without interpreting fences, links or other Markdown.
struct TranscriptLiteral: View, Equatable {
    let text: String
    let lineSpacing: CGFloat
    private let row: AnyHashable
    @StateObject private var selection: MDSelection

    init(_ text: String, spacing: CGFloat, bookmark: Binding<MessageMarkdown.SavedRanges>?, row: AnyHashable) {
        self.text = text
        lineSpacing = spacing
        self.row = row
        _selection = StateObject(wrappedValue: MDSelection(bookmark, row: row))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.lineSpacing == rhs.lineSpacing && mdSameText(lhs.text, rhs.text)
    }

    var body: some View {
        MDSelectableText(
            path: IndexPath(index: 0),
            text: NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14.5)]),
            lineSpacing: lineSpacing
        )
        .environmentObject(selection)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension MessageMarkdown {
    // A restored selection may coexist with an insertion point in the composer.
    // Only a visible selection in the current window can receive a Copy command.
    @MainActor static func selectedView(in window: NSWindow, row: AnyHashable) -> NSTextView? {
        func visit(_ view: NSView) -> NSTextView? {
            guard !view.isHidden else { return nil }
            if let text = view as? MDTextView {
                return text.selection?.row == row && text.selectionRange.length > 0 && !text.visibleRect.isEmpty
                    ? text : nil
            }
            for child in view.subviews {
                if let found = visit(child) { return found }
            }
            return nil
        }
        return window.contentView.flatMap(visit)
    }

    // The nested horizontal clip may have been rebuilt after the first
    // updateNSView. Retry at the end of vertical bookmark restoration.
    @MainActor static func revealSelection(in window: NSWindow, row: AnyHashable) {
        guard let text = selectedView(in: window, row: row) as? MDTextView,
            let clip = text.enclosingScrollView?.contentView, clip.documentRect.width > clip.bounds.width + 1,
            let frame = text.glyphFrame(text.selectionRange)
        else { return }
        text.revealHorizontally(frame)
    }

    @MainActor static func resumeSelection(in view: NSView) {
        guard let owner = view as? MDTextView, let selection = owner.selection else { return }
        for part in selection.views.allObjects { selection.restore(part) }
    }

    // Markdown delimiters, links and fences change the mapping between the source
    // and what is painted. Locate glyphs in this row's native text, in document order.
    @MainActor static func matchFrame(_ term: String, row: AnyHashable, in scroll: NSScrollView) -> NSRect? {
        guard let document = scroll.documentView, !term.isEmpty else { return nil }
        var candidates = [MDTextView]()
        func visit(_ view: NSView) {
            if let text = view as? MDTextView {
                if text.selection?.row == row, text.window != nil, !text.isHiddenOrHasHiddenAncestor {
                    candidates.append(text)
                }
            } else {
                for child in view.subviews { visit(child) }
            }
        }
        visit(document)
        for text in candidates.sorted(by: { $0.path < $1.path }) {
            let source = text.string
            guard let range = source.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]),
                let rect = text.glyphFrame(NSRange(range, in: source))
            else { continue }
            if text.enclosingScrollView !== scroll { text.revealHorizontally(rect) }
            return text.convert(rect, to: scroll.contentView)
        }
        return nil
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

    // The containing [MDBlock] is compared before SwiftUI updates each block.
    static func == (lhs: Self, rhs: Self) -> Bool { mdSameBlock(lhs, rhs) }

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

    // Only the top-level stream requests a restart point. A list's loose
    // spacing can change while its last marker is still being typed.
    private struct RowPrefix {
        let line: Int
        let count: Int
        let loose: Bool
    }

    static func parse(_ source: String) -> [MDBlock] {
        let lines =
            source
            .split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
            .map { String($0) }
        return parse(lines, depth: 0)
    }

    private static func parse(
        _ lines: [String], depth: Int, remember: ((RowPrefix) -> Void)? = nil,
        boundary: ((Int, Int) -> Void)? = nil
    ) -> [MDBlock] {
        var blocks: [MDBlock] = []
        var i = 0
        while i < lines.count {
            boundary?(i, blocks.count)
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
                blocks.append(parseList(marker, lines, &i, depth: depth, remember: remember))
            } else if let alignments = tableAlignments(lines, i) {
                blocks.append(parseTable(alignments, lines, &i, remember: remember))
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
        _ first: MDListMarker, _ lines: [String], _ i: inout Int, depth: Int,
        continuing: (list: MDList, prefix: RowPrefix)? = nil, remember: ((RowPrefix) -> Void)? = nil
    ) -> MDBlock {
        var list = continuing?.list ?? MDList(
            ordered: first.number != nil, start: first.number ?? 1, loose: false, items: []
        )
        if let prior = continuing?.prefix {
            list.items.removeSubrange(prior.count...)
            list.loose = prior.loose
        }
        var marker = first
        var prefix: RowPrefix?
        while true {
            // Keep the previous item mutable until the next marker line is
            // terminated. For example, "- " can still become a thematic rule.
            if remember != nil, i + 1 < lines.count, !list.items.isEmpty {
                prefix = RowPrefix(line: i, count: list.items.count, loose: list.loose)
            }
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
        if i == lines.count, let prefix { remember?(prefix) }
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
        _ alignments: [MDColumnAlignment], _ lines: [String], _ i: inout Int,
        continuing: (table: MDTable, prefix: RowPrefix)? = nil, remember: ((RowPrefix) -> Void)? = nil
    ) -> MDBlock {
        var rows: [[String]]
        if let continuing {
            rows = continuing.table.rows
            rows.removeSubrange(continuing.prefix.count...)
        } else {
            rows = [tableCells(lines[i])]
            i += 2
        }
        let firstBodyLine = i
        // A list can start immediately after a table. A pipe in a task's
        // inline code or prose is not evidence for another table row.
        while i < lines.count, !isBlank(lines[i]), lines[i].contains("|"),
            !startsBlock(lines[i]), listMarker(lines[i]) == nil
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
        // The delimiter must be complete and newline-terminated. Revisit the
        // final row, including a blank line that could still acquire a pipe.
        if remember != nil, firstBodyLine < lines.count,
            i == lines.count || (i + 1 == lines.count && isBlank(lines[i]))
        {
            let count = rows.count - (i == lines.count ? 1 : 0)
            remember?(RowPrefix(line: lines.count - 1, count: count, loose: false))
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
        pattern: "https?://[A-Za-z0-9\\-._~:/?#\\[\\]@!$&'()*+,;=%]+",
        options: .caseInsensitive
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
        var cursor = plain.startIndex
        var position = text.startIndex
        for match in urlPattern.matches(in: plain, range: whole) {
            guard let found = Range(match.range, in: plain) else { continue }
            var candidate = plain[found]
            // Strip prose delimiters without breaking /Foo_(bar) or an IPv6 host.
            var parentheses = 0
            var brackets = 0
            for character in candidate {
                switch character {
                case "(": parentheses += 1
                case ")": parentheses -= 1
                case "[": brackets += 1
                case "]": brackets -= 1
                default: break
                }
            }
            while let last = candidate.last {
                if last == ")", parentheses < 0 {
                    parentheses += 1
                } else if last == "]", brackets < 0 {
                    brackets += 1
                } else if !".,;:!?'*".contains(last) {
                    break
                }
                candidate = candidate.dropLast()
            }
            guard let url = URL(string: String(candidate)), url.host != nil else { continue }

            // Matches are ordered. Advance both cursors instead of rescanning a long reply per URL.
            let offset = plain.distance(from: cursor, to: candidate.startIndex)
            let start = text.index(position, offsetByCharacters: offset)
            let end = text.index(start, offsetByCharacters: candidate.count)
            cursor = candidate.endIndex
            position = end
            let occupied = text[start..<end].runs.contains { run in
                run.link != nil || run.inlinePresentationIntent?.contains(.code) == true
            }
            if !occupied { text[start..<end].link = url }
        }
    }
}

#if os(macOS)
extension MDParser {
    /// One rolling snapshot per visible reply. No intermediate prefixes enter the document cache.
    final class Stream: ObservableObject {
        private var source = ""
        private var blocks: [MDBlock] = []
        private var checkpoint = (bytes: 0, blocks: 0)
        private var open: (fence: MDFence, line: Int, plain: Bool)?
        private var prose: (end: Int, whole: Bool)?
        private var rows: (bytes: Int, prefix: RowPrefix)?

        var retainedByteCount: Int { rows?.bytes ?? open?.line ?? checkpoint.bytes }

        func reset() {
            source = ""
            blocks = []
            checkpoint = (0, 0)
            open = nil
            prose = nil
            rows = nil
        }

        func current(_ text: String) -> [MDBlock]? {
            guard mdSameText(text, source) else { return nil }
            return blocks
        }

        func update(_ text: String) -> [MDBlock] {
            let appending = hasSourcePrefix(text)
            if appending && text.utf8.count == source.utf8.count { return blocks }
            // A trailing CR may join the next LF and move the saved line boundary.
            if !appending || source.utf8.last == 13 { reset() }
            let previousEnd = source.utf8.count
            source = text
            if let prose, extendProse(from: prose.end, whole: prose.whole) { return blocks }
            prose = nil
            if let open, extendCode(open.fence, from: open.line, appendAt: open.plain ? previousEnd : nil) {
                return blocks
            }
            open = nil
            if let rows, extendRows(rows.prefix, from: rows.bytes) { return blocks }
            rows = nil
            let base = checkpoint
            let lines = split(from: base.bytes)
            var last = 0
            var stable = (line: 0, blocks: 0)
            var prefix: RowPrefix?
            let tail = MDParser.parse(lines.map(String.init), depth: 0, remember: { prefix = $0 }) { line, count in
                // A block can depend on the next line AND the next line's table delimiter.
                // A closed top-level fence, however, can't absorb the following line.
                if line + 2 < lines.count || (line > last + 1 && MDFence.opening(String(lines[last])) != nil) {
                    stable = (line, count)
                }
                last = line
            }
            if stable.line > 0 { checkpoint = (offset(lines[stable.line]), base.blocks + stable.blocks) }
            blocks.replaceSubrange(base.blocks..., with: tail)
            if let prefix {
                rows = (offset(lines[prefix.line]), prefix)
            } else if last + 1 < lines.count, let fence = MDFence.opening(String(lines[last])),
                let end = lines.last, !fence.isClosed(by: String(end))
            {
                rememberCode(fence, end)
            } else if case .paragraph = tail.last, var end = lines.last, end.first?.isLetter == true {
                // A letter fixes the line as prose. Keep trimmed spaces pending until more text arrives.
                while end.last == " " || end.last == "\t" { end = end.dropLast() }
                let bytes = source.utf8.distance(from: source.utf8.startIndex, to: end.endIndex)
                prose = (bytes, base.bytes == 0 && lines.count == 1)
            }
            return blocks
        }

        private func hasSourcePrefix(_ text: String) -> Bool {
            // Compare the original bytes once, even for canonically equivalent rewrites.
            let match = source.utf8.withContiguousStorageIfAvailable { old in
                text.utf8.withContiguousStorageIfAvailable { new in
                    guard old.count <= new.count else { return false }
                    guard let a = old.baseAddress, let b = new.baseAddress else { return old.isEmpty }
                    return a == b || memcmp(a, b, old.count) == 0
                }
            }
            if let match, let equal = match { return equal }
            return text.utf8.starts(with: source.utf8)
        }

        private func extendProse(from end: Int, whole: Bool) -> Bool {
            let suffix = source.utf8.dropFirst(end)
            // A pipe can turn even a letter-led line into a row of the preceding table.
            guard !suffix.contains(where: { $0 == 10 || $0 == 13 || $0 == 124 }),
                case .paragraph(var text) = blocks.last
            else { return false }
            if whole {
                text = source
            } else {
                text.append(String(decoding: suffix, as: UTF8.self))
            }
            var bytes = source.utf8.count
            while text.last == " " || text.last == "\t" {
                text.removeLast()
                bytes -= 1
            }
            blocks[blocks.count - 1] = .paragraph(text)
            prose = (bytes, whole)
            return true
        }

        private func split(from start: Int) -> [Substring] {
            // All offsets point to a line boundary in an unchanged UTF-8 prefix.
            let index = source.utf8.index(source.utf8.startIndex, offsetBy: start)
            return source[index...].split(omittingEmptySubsequences: false) {
                $0 == "\n" || $0 == "\r" || $0 == "\r\n"
            }
        }

        private func offset(_ line: Substring) -> Int {
            source.utf8.distance(from: source.utf8.startIndex, to: line.startIndex)
        }

        // Resume with the same parser as a full document. If the tail has
        // become another block, leave the old snapshot intact and let the
        // enclosing block checkpoint handle the transition.
        private func extendRows(_ prefix: RowPrefix, from start: Int) -> Bool {
            let lines = split(from: start)
            let suffix = lines.map(String.init)
            var i = 0
            var next: RowPrefix?
            let block: MDBlock
            switch blocks.last {
            case .list(let list):
                guard let first = suffix.first, let marker = MDParser.listMarker(first) else { return false }
                block = MDParser.parseList(marker, suffix, &i, depth: 0, continuing: (list, prefix),
                                           remember: { next = $0 })
            case .table(let table):
                block = MDParser.parseTable(table.alignments, suffix, &i, continuing: (table, prefix),
                                            remember: { next = $0 })
            default: return false
            }
            guard let next else { return false }
            blocks[blocks.count - 1] = block
            rows = (offset(lines[next.line]), next)
            return true
        }

        private func rememberCode(_ fence: MDFence, _ line: Substring) {
            // A non-indented body line starting with another character can
            // never become the closing marker by appending more characters.
            let plain = line.first.map { $0 != " " && $0 != "\t" && $0 != fence.symbol } ?? false
            open = (fence, offset(line), plain)
        }

        private func extendCode(_ fence: MDFence, from start: Int, appendAt: Int?) -> Bool {
            guard case .code(let language, var code) = blocks.last else { return false }
            if let appendAt {
                let delta = source.utf8.dropFirst(appendAt)
                if !delta.contains(10), !delta.contains(13) {
                    code.append(String(decoding: delta, as: UTF8.self))
                    blocks[blocks.count - 1] = .code(language: language, text: code)
                    return true
                }
            }
            let lines = split(from: start)
            guard let end = lines.last else { return false }
            // Revisit only the unfinished line. A closing marker can be split across tokens.
            let suffix = lines.map(String.init)
            guard !suffix.contains(where: { fence.isClosed(by: $0) }) else { return false }
            let first = code.utf8.lastIndex(of: 10).map { code.utf8.index(after: $0) } ?? code.startIndex
            code.removeSubrange(first...)
            code.append(suffix.map { MDParser.strip($0, fence.indent) }.joined(separator: "\n"))
            blocks[blocks.count - 1] = .code(language: language, text: code)
            rememberCode(fence, end)
            return true
        }
    }
}

// Keep AppKit's exact measurements with the immutable attributed text. A
// recreated lazy row can reuse them without retaining a view or a selection.
private final class MDInlineRun {
    struct Probe: Hashable {
        let width: CGFloat
        let spacing: CGFloat
        let alignment: NSTextAlignment
        let scale: CGFloat
    }

    let text: NSAttributedString
    var sizes: [Probe: CGSize] = [:]

    init(_ text: NSAttributedString) { self.text = text }
}

private extension MDInline {
    private static let cache: NSCache<NSString, MDInlineRun> = {
        let cache = NSCache<NSString, MDInlineRun>()
        cache.countLimit = 1000
        cache.totalCostLimit = 2_000_000
        return cache
    }()

    // Most table cells and unformatted prose need only a font. Preserve the full
    // inline pipeline for escapes, entities, links, hard breaks and Markdown syntax.
    // Every syntax character is ASCII. Non-ASCII UTF-8 sequences contain
    // no ASCII bytes, so this also finds tokens beside combining marks.
    private static let inlineSyntax: [Bool] = {
        var table = Array(repeating: false, count: 256)
        for byte in "\\`*_~<>[]&:\t\r\n".utf8 { table[Int(byte)] = true }
        return table
    }()

    private static func hasInlineSyntax(_ source: String) -> Bool {
        let syntax = inlineSyntax
        return source.utf8.withContiguousStorageIfAvailable { bytes in
            bytes.contains { syntax[Int($0)] }
        } ?? source.utf8.contains { syntax[Int($0)] }
    }

    static func attributed(_ source: String, size: CGFloat, semibold: Bool) -> MDInlineRun {
        let key = "\(size)|\(semibold)|\(source)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let value: NSAttributedString
        if !hasInlineSyntax(source) {
            let font = NSFont.systemFont(ofSize: size, weight: semibold ? .semibold : .regular)
            value = NSAttributedString(string: source, attributes: [.font: font])
        } else {
            value = style(parse(source), size: size, semibold: semibold)
        }
        let run = MDInlineRun(value)
        cache.setObject(run, forKey: key, cost: key.length)
        return run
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
    private var crossesBlocks = false
    private let bookmark: Binding<MessageMarkdown.SavedRanges>?

    let row: AnyHashable?

    init(_ bookmark: Binding<MessageMarkdown.SavedRanges>?, row: AnyHashable?) {
        self.bookmark = bookmark
        self.row = row
    }

    // Save the actual selection, never the whole message or an AppKit view.
    // This also covers multi-cell selections whose peers have no native range.
    func remember() {
        guard let bookmark else { return }
        var ranges: MessageMarkdown.SavedRanges = [:]
        for view in views.allObjects {
            let range = view.selectionRange
            guard range.length > 0, range.upperBound <= view.length else { continue }
            let selected = (view.string as NSString).substring(with: range)
            ranges[view.path] = (range, Data(selected.utf8))
        }
        if !ranges.isEmpty { bookmark.wrappedValue = ranges }
    }

    func restore(_ view: MDTextView) {
        guard let bookmark, let saved = bookmark.wrappedValue[view.path] else { return }
        let range = saved.range
        guard range.upperBound <= view.length,
            (view.string as NSString).substring(with: range).utf8.elementsEqual(saved.bytes)
        else {
            // An earlier reply may have been replaced while it was offscreen.
            clear()
            return
        }
        view.restoreSelection(range)
        view.restoreHorizontalPosition(for: range)
    }

    private var ordered: [MDTextView] {
        views.allObjects.filter { $0.window != nil && !$0.isHiddenOrHasHiddenAncestor }
            .sorted { $0.path < $1.path }
    }

    func clear(forget: Bool = true) {
        if forget { bookmark?.wrappedValue = [:] }
        crossesBlocks = false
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
        // Keep native drags inside one paragraph O(1), even beside a large table.
        if owner.bounds.contains(owner.convert(point, from: nil)) {
            if crossesBlocks { clear() }
            return native
        }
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
        crossesBlocks = start != end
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

private struct MDTextStyle: Equatable {
    let spacing: CGFloat
    let alignment: NSTextAlignment
    let color: NSColor
    let code: Bool

    func apply(to value: NSMutableAttributedString) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = spacing
        paragraph.alignment = alignment
        if code { paragraph.lineBreakMode = .byCharWrapping }
        let range = NSRange(location: 0, length: value.length)
        value.addAttributes([.paragraphStyle: paragraph, .foregroundColor: color], range: range)
    }
}

private final class MDTextView: NSTextView {
    weak var selection: MDSelection?
    var path = IndexPath()
    var marker = false
    var continuesRow = false
    var length: Int { textStorage?.length ?? 0 }
    private var anchor: Int?

    // Repeated width probes are common in tables and in ViewThatFits. Each text view
    // owns its measurements, including the unconstrained width of a single code line.
    private weak var rendered: NSAttributedString?
    private var uniformFont: NSFont?
    private var renderedStyle: MDTextStyle?
    private var measurements: [CGFloat: CGSize] = [:]

    // Only a single, font-only run can use the incremental path. Closing a
    // Markdown span or adding a link can restyle characters far before the tail.
    private static func singleFont(_ text: NSAttributedString) -> NSFont? {
        guard text.length > 0 else { return nil }
        var range = NSRange()
        let attributes = text.attributes(at: 0, effectiveRange: &range)
        guard range.length == text.length, attributes.count == 1 else { return nil }
        return attributes[.font] as? NSFont
    }

    func render(_ text: NSAttributedString, style: MDTextStyle) {
        guard rendered !== text || renderedStyle != style, let storage = textStorage else { return }
        let font = Self.singleFont(text)
        defer {
            rendered = text
            uniformFont = font
            renderedStyle = style
        }
        // Compare exact UTF-16 units; canonically equivalent strings may use different offsets.
        if let font, font == uniformFont, renderedStyle == style, storage.length > 0, text.length > storage.length,
            (text.string as NSString).compare(
                storage.string, options: .literal, range: NSRange(location: 0, length: storage.length)
            ) == .orderedSame
        {
            let range = NSRange(location: storage.length, length: text.length - storage.length)
            let suffix = NSMutableAttributedString(attributedString: text.attributedSubstring(from: range))
            style.apply(to: suffix)
            measurements.removeAll(keepingCapacity: true)
            let selected = selectionRange
            highlight(0, 0)
            storage.append(suffix)
            if selected.length > 0 { restoreSelection(selected) }
            return
        }

        let content = NSMutableAttributedString(attributedString: text)
        style.apply(to: content)
        guard !storage.isEqual(to: content) || !mdSameText(storage.string, content.string) else { return }
        let range = selectionRange
        let preserve =
            range.length > 0 && range.upperBound <= min(storage.length, content.length)
            && storage.string.utf16.prefix(range.upperBound)
                .elementsEqual(content.string.utf16.prefix(range.upperBound))
        highlight(0, 0)
        measurements.removeAll(keepingCapacity: true)
        storage.setAttributedString(content)
        restoreSelection(preserve ? range : NSRange(location: 0, length: 0))
    }

    fileprivate func restoreSelection(_ range: NSRange) {
        if range.length > 0 && window?.firstResponder !== self {
            highlight(range.location, range.upperBound)
        } else {
            // Escape can return focus after Find captured this selection.
            // Subsequent keyboard changes must replace the saved highlight.
            highlight(0, 0)
            if selectedRange() != range { setSelectedRange(range) }
        }
    }

    func measure(width proposed: CGFloat?, text: NSAttributedString, run: MDInlineRun?) -> CGSize? {
        guard let layout = layoutManager, let container = textContainer else { return nil }
        let key = proposed.flatMap { $0.isFinite ? $0 : nil } ?? .infinity
        guard key > 0 else { return .zero }
        if let cached = measurements[key] { return cached }
        var probe: MDInlineRun.Probe?
        if let run, run.text === text, rendered === text, let style = renderedStyle, !style.code {
            let request = MDInlineRun.Probe(width: key, spacing: style.spacing, alignment: style.alignment,
                                            scale: window?.backingScaleFactor ?? 0)
            if let cached = run.sizes[request] { return cached }
            probe = request
        }
        let width = key.isFinite ? key : max(1, ceil(text.size().width))
        // Preserve TextKit's incremental layout when a streaming paragraph
        // is probed at its live width. A different height is usable only if
        // this rectangular container demonstrably holds the entire text.
        let prior = container.size
        let target = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        var resize = prior != target
        if resize, prior.width == width, prior.height > 0, text.length >= 4096,
            uniformFont != nil, rendered === text, renderedStyle?.code == false,
            container.exclusionPaths.isEmpty, container.maximumNumberOfLines == 0
        {
            layout.ensureLayout(for: container)
            let covered = layout.glyphRange(for: container)
            resize = covered.location != 0 || covered.length != layout.numberOfGlyphs
                || layout.extraLineFragmentTextContainer != nil || layout.usedRect(for: container).maxY >= prior.height
        }
        // Before the first frame there is no live width to restore. Resetting
        // the container to zero here discards the layout and makes AppKit
        // typeset the entire snippet at zero width during setFrameSize.
        // Preserve real widths for offscreen probes of already mounted views.
        defer { if resize && prior.width > 0 { container.size = prior } }
        if resize { container.size = target }
        if resize || prior == target { layout.ensureLayout(for: container) }
        let glyphs = NSRange(location: 0, length: layout.numberOfGlyphs)
        let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
        let result = CGSize(width: min(width, ceil(bounds.width)), height: ceil(layout.usedRect(for: container).maxY))
        if let run, let probe {
            if run.sizes.count >= 8 { run.sizes.removeAll(keepingCapacity: true) }
            run.sizes[probe] = result
        }
        if measurements.count >= 4 { measurements.removeAll(keepingCapacity: true) }
        measurements[key] = result
        // The second table pass often proposes the exact width just probed.
        if !key.isFinite { measurements[width] = result }
        return result
    }

    func glyphFrame(_ range: NSRange) -> NSRect? {
        guard range.length > 0, range.upperBound <= length,
            let manager = layoutManager, let container = textContainer else { return nil }
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        guard glyphs.length > 0 else { return nil }
        let origin = textContainerOrigin
        return manager.boundingRect(forGlyphRange: glyphs, in: container)
            .offsetBy(dx: origin.x, dy: origin.y)
    }

    func revealHorizontally(_ rect: NSRect) {
        guard let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        var bounds = clip.bounds
        guard clip.documentRect.width > bounds.width + 1 else { return }
        let local = convert(rect, to: clip)
        if local.minX < bounds.minX || local.maxX > bounds.maxX {
            bounds.origin.x = local.minX - 16
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        }
    }

    func restoreHorizontalPosition(for range: NSRange) {
        // SwiftUI hasn't necessarily attached the horizontal clip view in updateNSView.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window != nil, !self.isHiddenOrHasHiddenAncestor,
                self.selectionRange == range, let clip = self.enclosingScrollView?.contentView,
                clip.documentRect.width > clip.bounds.width + 1,
                let rect = self.glyphFrame(range)
            else { return }
            self.revealHorizontally(rect)
        }
    }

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
        highlight(0, 0)
        super.selectAll(sender)
        selection?.selectAll(except: self)
    }

    override func keyDown(with event: NSEvent) {
        // Native cursor movement only changes the first responder's range. Drop
        // peer highlights too so the next copy cannot include a stale selection.
        switch event.specialKey {
        case .leftArrow, .rightArrow, .upArrow, .downArrow, .home, .end:
            selection?.clear()
        default: break
        }
        super.keyDown(with: event)
    }

    // A drag starting exactly at the end of a paragraph can select only peers.
    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selection?.hasSelection == true }
        if item.action == #selector(copyCodeBlock(_:)) { return renderedStyle?.code == true && length > 0 }
        return super.validateMenuItem(item)
    }

    override func copy(_ sender: Any?) {
        guard selection?.hasSelection == true else { return }
        _ = writeSelection(to: .general, types: writablePasteboardTypes)
    }

    // The header can be several screens above a long snippet. Keep AppKit's
    // native Copy command for selections and offer the complete source beside it.
    override func menu(for event: NSEvent) -> NSMenu? {
        let native = super.menu(for: event)
        guard renderedStyle?.code == true, length > 0 else { return native }
        let menu = native?.copy() as? NSMenu ?? NSMenu()
        let action = #selector(copyCodeBlock(_:))
        let copyIndex = menu.items.firstIndex { $0.action == #selector(copy(_:)) }
        let item = NSMenuItem(title: "复制整段代码", action: action, keyEquivalent: "")
        item.target = self
        menu.insertItem(item, at: copyIndex.map { $0 + 1 } ?? 0)
        return menu
    }

    @objc private func copyCodeBlock(_ sender: Any?) {
        if !MDClipboard.copy(string, to: .general) { NSSound.beep() }
    }

    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let selection else { return false }
        return pasteboard.setString(selection.string, forType: .string)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, window?.firstResponder === self { selection?.remember() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func resignFirstResponder() -> Bool {
        selection?.remember()
        guard super.resignFirstResponder() else { return false }
        selection?.clear(forget: false)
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
    var code = false
    var run: MDInlineRun?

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
        view.linkTextAttributes = [
            .foregroundColor: NSColor(MDTheme.accent), .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        view.isAutomaticLinkDetectionEnabled = false
        return view
    }

    func updateNSView(_ view: MDTextView, context: Context) {
        let attach = view.selection !== selection || view.path != path
        if view.selection !== selection {
            view.selection?.views.remove(view)
            view.selection = selection
            selection.views.add(view)
        }
        view.path = path
        view.marker = marker
        view.continuesRow = continuesRow
        let alignment: NSTextAlignment
        switch context.environment.multilineTextAlignment {
        case .center: alignment = .center
        case .trailing: alignment = .right
        default: alignment = .natural
        }
        view.render(text, style: MDTextStyle(spacing: lineSpacing, alignment: alignment, color: color, code: code))
        if attach { selection.restore(view) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: MDTextView, context: Context) -> CGSize? {
        view.measure(width: proposal.width, text: text, run: run)
    }
}

// MARK: - 视图

private struct MDInlineText: View, Equatable {
    let path: IndexPath
    let source: String
    var size: CGFloat = MDTheme.bodySize
    var semibold = false
    var lineSpacing: CGFloat = MDTheme.lineSpacing
    var secondary = false
    var continuesRow = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.size == rhs.size && lhs.semibold == rhs.semibold
            && lhs.lineSpacing == rhs.lineSpacing && lhs.secondary == rhs.secondary
            && lhs.continuesRow == rhs.continuesRow && mdSameText(lhs.source, rhs.source)
    }

    var body: some View {
        let value = MDInline.attributed(source, size: size, semibold: semibold)
        MDSelectableText(path: path, text: value.text, lineSpacing: lineSpacing,
                         color: secondary ? .secondaryLabelColor : .labelColor, continuesRow: continuesRow, run: value)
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

#endif

// A stable table or list in the streaming prefix shares its original array storage.
private func mdSameRows<Element>(
    _ lhs: [Element], _ rhs: [Element], by equal: (Element, Element) -> Bool
) -> Bool {
    guard lhs.count == rhs.count else { return false }
    return lhs.withUnsafeBufferPointer { left in
        rhs.withUnsafeBufferPointer { right in
            left.baseAddress == right.baseAddress || left.elementsEqual(right, by: equal)
        }
    }
}

private func mdSameBlock(_ lhs: MDBlock, _ rhs: MDBlock) -> Bool {
    switch (lhs, rhs) {
    case (.rule, .rule): return true
    case (.paragraph(let a), .paragraph(let b)): return mdSameText(a, b)
    case (.heading(let l, let a), .heading(let r, let b)): return l == r && mdSameText(a, b)
    case (.code(let l, let a), .code(let r, let b)): return mdSameText(l, r) && mdSameText(a, b)
    case (.quote(let a), .quote(let b)): return mdSameRows(a, b, by: mdSameBlock)
    case (.list(let a), .list(let b)):
        guard a.ordered == b.ordered, a.start == b.start, a.loose == b.loose else { return false }
        return mdSameRows(a.items, b.items) { l, r in
            l.checked == r.checked && mdSameRows(l.blocks, r.blocks, by: mdSameBlock)
        }
    case (.table(let a), .table(let b)):
        return a.alignments == b.alignments && mdSameRows(a.rows, b.rows) { mdSameRows($0, $1, by: mdSameText) }
    default: return false
    }
}

#if os(macOS)
private struct MDBlockView: View, Equatable {
    let block: MDBlock
    let path: IndexPath

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && mdSameBlock(lhs.block, rhs.block)
    }

    var body: some View {
        switch block {
        case .heading(let level, let text):
            MDInlineText(
                path: path, source: text, size: headingSize(level), semibold: true,
                lineSpacing: 3, secondary: level == 6
            ).equatable().accessibilityAddTraits(.isHeader)
        case .paragraph(let text):
            MDInlineText(path: path, source: text).equatable()
        case .code(let language, let text):
            MDCodeView(language: language, code: text, path: path).equatable()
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
        let width = markerWidth
        VStack(alignment: .leading, spacing: list.loose ? 10 : 6) {
            ForEach(list.items.indices, id: \.self) { index in
                MDListRow(item: list.items[index], path: path.appending(index),
                          number: list.ordered ? list.start + index : nil,
                          markerWidth: width, loose: list.loose).equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var markerWidth: CGFloat {
        guard list.ordered else { return 16 }
        let digits = String(list.start + list.items.count - 1).count
        return CGFloat(digits) * 9.5 + 7
    }
}

// The marker and nested blocks stay mounted while later list items grow.
// Include the width so a transition such as 9 → 10 still realigns every row.
private struct MDListRow: View, Equatable {
    let item: MDListItem
    let path: IndexPath
    let number: Int?
    let markerWidth: CGFloat
    let loose: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            marker.frame(width: markerWidth, alignment: .trailing)
            MDBlocksView(blocks: item.blocks, spacing: loose ? 9 : 6, path: path.appending(1))
        }
    }

    private var marker: some View {
        let label = item.checked.map { $0 ? "☑" : "☐" } ?? number.map { "\($0)." } ?? "•"
        let value = NSAttributedString(string: label, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: MDTheme.bodySize, weight: .regular)
        ])
        return MDSelectableText(path: path.appending(0), text: value,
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
@MainActor
enum MDClipboard {
    static func copy(_ text: String, table: Bool = false, to board: NSPasteboard) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(text, forType: .string) else { return false }
        if table { item.setString(text, forType: .tabularText) }
        board.clearContents()
        return board.writeObjects([item])
    }
}

private struct MDCopyButton: View {
    let source: MDBlock
    let content: () -> String

    private var table: Bool {
        if case .table = source { return true }
        return false
    }
    @State private var attempt: (source: MDBlock, succeeded: Bool)?
    @State private var copyCount = 0
    // A streaming block may already contain more than the copied snapshot.
    private var feedback: (caption: String, icon: String, label: String, help: String) {
        let title = table ? "复制表格" : "复制代码"
        let help = table ? "复制整张表格，可直接粘贴到电子表格" : title
        guard let attempt, mdSameBlock(attempt.source, source) else {
            return (table ? title : "复制", "doc.on.doc", title, help)
        }
        if attempt.succeeded {
            return ("已复制", "checkmark", table ? "已复制表格" : "已复制代码", help)
        }
        let failure = "\(title)失败，点击重试"
        return ("重试", "arrow.clockwise", failure, failure)
    }

    var body: some View {
        let display = feedback
        Button {
            attempt = (source, MDClipboard.copy(content(), table: table, to: .general))
            copyCount += 1
        } label: {
            Label(display.caption, systemImage: display.icon)
                .font(.system(size: 11.5))
                .frame(minWidth: table ? 68 : 56, minHeight: 22, alignment: .trailing)
                .fixedSize()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .textSelection(.disabled)
        .help(display.help)
        .accessibilityLabel(display.label)
        .task(id: copyCount) {
            guard copyCount > 0 else { return }
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled { attempt = nil }
        }
    }
}

private struct MDCodeView: View, Equatable {
    let language: String
    let code: String
    let path: IndexPath

    @State private var wraps = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && mdSameText(lhs.language, rhs.language) && mdSameText(lhs.code, rhs.code)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle()
                .fill(MDTheme.hairline)
                .frame(height: 1)
            if wraps {
                codeBody
            } else {
                MDOverflow { codeBody }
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
    }

    private var codeBody: some View {
        let font = NSFont.monospacedSystemFont(ofSize: MDTheme.codeSize, weight: .regular)
        let text = NSAttributedString(string: code, attributes: [.font: font])
        return MDSelectableText(path: path, text: text, lineSpacing: 3.5, code: true)
            .fixedSize(horizontal: !wraps, vertical: true)
            .frame(minHeight: ceil(font.ascender - font.descender))
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(verbatim: language.isEmpty ? "代码" : language)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.disabled)
            Spacer(minLength: 0)
            Button {
                wraps.toggle()
            } label: {
                Label("换行", systemImage: "arrow.turn.down.left")
                    .font(.system(size: 11.5, weight: wraps ? .medium : .regular))
                    .foregroundStyle(wraps ? MDTheme.accent : Color.secondary)
                    .frame(minHeight: 22)
                    .fixedSize()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(wraps ? "关闭自动换行" : "自动换行显示长代码，复制时保留原文")
            .accessibilityLabel("代码自动换行")
            .accessibilityValue(wraps ? "已开启" : "已关闭")
            .accessibilityIdentifier("markdown.code.wrap")
            MDCopyButton(source: .code(language: language, text: code)) { code }
                .disabled(code.isEmpty)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }
}

// MARK: - 表格

extension MDTable {
    // Preserve empty columns and quote embedded separators when pasting
    // the displayed cell contents into a spreadsheet.
    var tabSeparatedText: String {
        let special = CharacterSet(charactersIn: "\t\n\r\"")
        return rows.enumerated().map { index, row in
            row.map { source in
                let text = MDInline.attributed(source, size: 13.5, semibold: index == 0).text.string
                guard text.rangeOfCharacter(from: special) != nil else { return text }
                return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }
}

private struct MDTableView: View {
    let table: MDTable
    let path: IndexPath

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("\(max(0, table.rows.count - 1)) 行数据 · \(table.alignments.count) 列")
                    .font(.system(size: 11.5))
                    .lineLimit(1)
                    .textSelection(.disabled)
                Spacer(minLength: 0)
                MDCopyButton(source: .table(table)) { table.tabSeparatedText }
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 2)
            grid
        }
    }

    private var grid: some View {
        let columns = table.alignments.count
        return MDOverflow {
            MDTableLayout(alignments: table.alignments, rowCount: table.rows.count) {
                // 子视图顺序由 MDTableLayout 约定：表头底色、单元格、行间线。
                Rectangle()
                    .fill(MDTheme.codeBackground)
                ForEach(0..<(table.rows.count * columns), id: \.self) { index in
                    let column = index % columns
                    let cell = table.rows[index / columns][column]
                    MDInlineText(
                        path: path.appending(index), source: cell, size: 13.5, semibold: index < columns,
                        lineSpacing: 3, continuesRow: column != 0
                    )
                    .equatable()
                    .multilineTextAlignment(textAlignment(table.alignments[column]))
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
            let column = index % columns
            guard cache.widths[column] < maxCellWidth else { continue }
            let ideal = subviews[index + 1].sizeThatFits(.unspecified).width
            cache.widths[column] = max(cache.widths[column], min(maxCellWidth, ideal.rounded(.up)))
        }
        cache.sizes.reserveCapacity(cellCount)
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

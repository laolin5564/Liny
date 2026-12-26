import AppKit
import SwiftUI

/// Read-only source viewer. `line` is the 1-based line to reveal; nil means the first line.
/// `onQuote` receives the first and last line (1-based, inclusive) and the untouched selected text.
struct SourcePreview: NSViewRepresentable {
    private let text: String
    private let filename: String
    private let line: Int?
    private let onQuote: (Int, Int, String) -> Void
    @Environment(\.colorScheme) private var scheme

    init(text: String, filename: String, line: Int?, onQuote: @escaping (Int, Int, String) -> Void) {
        self.text = text
        self.filename = filename
        self.line = line
        self.onQuote = onQuote
    }

    func makeNSView(context: Context) -> NSView { SourcePreviewSurface(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        guard let surface = view as? SourcePreviewSurface else { return }
        surface.onQuote = onQuote
        let name: NSAppearance.Name = scheme == .dark ? .darkAqua : .aqua
        if surface.appearance?.name != name { surface.appearance = NSAppearance(named: name) }
        surface.show(text: text, filename: filename, line: line)
    }
}

private enum SourcePreviewStyle {
    static let lineHeight: CGFloat = 20
    static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let text = tone(0x2D2E2B, 0xEAE8E6)
    static let faded = tone(0x71726D, 0x9E9FA6)
    static let rule = tone(0xE5E5E2, 0x353638)
    static let string = tone(0x2B6E4C, 0x9BD3AE)
    static let keyword = tone(0x98386C, 0xF09AC0)
    static let base: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.tabStops = []
        paragraph.defaultTabInterval = ("0" as NSString).size(withAttributes: [.font: font]).width * 4
        return [.font: font, .foregroundColor: text, .paragraphStyle: paragraph]
    }()

    private static func tone(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
        }
    }
}

/// Places a fixed gutter next to the scroll view, so numbers are never part of the text.
private final class SourcePreviewSurface: NSView, NSTextViewDelegate {
    var onQuote: ((Int, Int, String) -> Void)?
    let scroller = NSScrollView()
    let textView: SourcePreviewTextView
    private let storage: NSTextStorage
    private let manager: NSLayoutManager
    private let container: NSTextContainer
    private let gutter = SourcePreviewGutter()
    private var text = ""
    private var filename: String?
    private var requested: Int?
    /// The filename can arrive before its text; the next text then still honours `line`.
    private var awaitingText = true
    private var pendingLine: Int?
    private var revealToken = 0
    private var viewportLocked = false
    private var units: [UInt16] = []
    /// UTF-16 offsets of line starts, matching NSRange. Always has at least one entry.
    private var starts = [0]
    private var syntax: SourcePreviewSyntax?
    private var states: [SourcePreviewSyntax.State] = [.code]
    private var painted = Set<Int>()

    override init(frame: NSRect) {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 10_000_000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        self.storage = storage
        self.manager = manager
        self.container = container
        textView = SourcePreviewTextView(frame: .zero, textContainer: container)
        super.init(frame: frame)
        textView.owner = self
        textView.delegate = self
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = []
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.typingAttributes = SourcePreviewStyle.base
        textView.setAccessibilityLabel("源码内容")
        scroller.drawsBackground = false
        scroller.hasVerticalScroller = true
        scroller.hasHorizontalScroller = true
        scroller.autohidesScrollers = true
        scroller.automaticallyAdjustsContentInsets = false
        scroller.documentView = textView
        gutter.owner = self
        gutter.clipsToBounds = true
        addSubview(scroller)
        addSubview(gutter)
        let clip = scroller.contentView
        for view in [clip, textView] as [NSView] {
            view.postsFrameChangedNotifications = true
            view.postsBoundsChangedNotifications = true
            for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(viewportChanged), name: name, object: view)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    // MARK: Content

    func show(text newText: String, filename newName: String, line: Int?) {
        let fileChanged = filename != newName
        let textChanged = text != newText
        let lineChanged = requested != line
        guard fileChanged || textChanged || lineChanged else { return }
        filename = newName
        requested = line
        if fileChanged || textChanged {
            let follow = fileChanged || awaitingText || lineChanged
            awaitingText = newText.isEmpty || !textChanged
            let origin = scroller.contentView.bounds.origin
            let selection = textView.selectedRange()
            let picked = storage.mutableString.substring(with: selection)
            text = newText
            load()
            if !follow {
                // Same file refreshed: keep the reading position, and the selection if it still matches.
                let same =
                    NSMaxRange(selection) <= storage.length
                    && storage.mutableString.substring(with: selection) == picked
                let caret = NSRange(location: min(selection.location, storage.length), length: 0)
                textView.setSelectedRange(same ? selection : caret)
                scrollClip(to: origin)
                return
            }
        }
        let index = min(max(1, line ?? 1), starts.count) - 1
        revealToken += 1
        pendingLine = index
        textView.setSelectedRange(NSRange(location: starts[index], length: 0))
        needsLayout = true
    }

    private func load() {
        viewportLocked = true  // Replacing text resizes views while the caches are being rebuilt.
        units = Array(text.utf16)
        starts = [0]
        for index in units.indices {
            let unit = units[index]
            let crlf = unit == 13 && index + 1 < units.count && units[index + 1] == 10
            if unit == 10 || (unit == 13 && !crlf) { starts.append(index + 1) }
        }
        syntax = units.count > 3_000_000 ? nil : SourcePreviewSyntax.named(filename ?? "")
        states = [.code]
        painted.removeAll()
        manager.allowsNonContiguousLayout = units.count > 200_000
        textView.string = text
        let full = NSRange(location: 0, length: storage.length)
        storage.setAttributes(SourcePreviewStyle.base, range: full)
        manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        textView.typingAttributes = SourcePreviewStyle.base
        textView.sizeToFit()
        viewportLocked = false
        needsLayout = true
    }

    /// Zero-based index of the line containing a UTF-16 offset.
    private func lineIndex(at offset: Int) -> Int {
        var low = 0
        var high = starts.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle } else { high = middle }
        }
        return low
    }

    // MARK: Layout and scrolling

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let digits = CGFloat(max(3, String(starts.count).count))
        let digit = ("0" as NSString).size(withAttributes: [.font: SourcePreviewStyle.numberFont]).width
        let width = ceil(digits * digit) + 22
        gutter.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        scroller.frame = NSRect(x: width, y: 0, width: max(0, bounds.width - width), height: bounds.height)
        let content = scroller.contentSize
        if textView.minSize != content {
            textView.minSize = content
            textView.sizeToFit()
        }
        if let target = pendingLine, content.height > 0, content.width > 0 {
            pendingLine = nil
            jump(to: target)
            // Non-contiguous layout starts from estimated positions; settle once they are refined.
            let token = revealToken
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revealToken == token else { return }
                self.jump(to: target)
            }
        }
        viewportChanged()
    }

    private func jump(to target: Int) {
        let index = min(target, starts.count - 1)
        guard index > 0 else { return scrollClip(to: .zero) }
        textView.scrollRangeToVisible(NSRange(location: starts[index], length: 0))
        guard let y = baseline(ofLine: index) else { return }
        scrollClip(to: NSPoint(x: 0, y: y - scroller.contentView.bounds.height / 3))
    }

    private func scrollClip(to point: NSPoint) {
        let clip = scroller.contentView
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: point, size: clip.bounds.size)).origin)
        scroller.reflectScrolledClipView(clip)
    }

    /// Baseline of a line in text view coordinates.
    func baseline(ofLine index: Int) -> CGFloat? {
        let top = textView.textContainerOrigin.y
        if starts[index] < storage.length {
            let glyph = manager.glyphIndexForCharacter(at: starts[index])
            let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            return top + fragment.minY + manager.location(forGlyphAt: glyph).y
        }
        if storage.length > 0 {
            manager.ensureLayout(forCharacterRange: NSRange(location: storage.length - 1, length: 1))
        }
        let extra = manager.extraLineFragmentRect
        guard extra.height > 0 || storage.length == 0 else { return nil }
        return top + extra.minY + SourcePreviewStyle.lineHeight + SourcePreviewStyle.font.descender
    }

    func visibleLines() -> ClosedRange<Int> {
        guard storage.length > 0 else { return 0...0 }
        let visible = scroller.documentVisibleRect
        let top = textView.textContainerOrigin.y
        func lineAt(_ y: CGFloat) -> Int {
            let glyph = manager.glyphIndex(for: NSPoint(x: 0, y: max(0, y - top)), in: container)
            return lineIndex(at: manager.characterIndexForGlyph(at: glyph))
        }
        let first = lineAt(visible.minY)
        var last = max(first, lineAt(visible.maxY))
        // The empty line after a final newline owns no glyph.
        if last == starts.count - 2, starts[last + 1] == storage.length { last += 1 }
        return first...last
    }

    @objc private func viewportChanged() {
        gutter.needsDisplay = true
        guard !viewportLocked, scroller.contentSize.height > 0 else { return }
        viewportLocked = true
        defer { viewportLocked = false }
        paint(visibleLines())
    }

    func textViewDidChangeSelection(_ notification: Notification) { gutter.needsDisplay = true }

    /// Colours only chunks that come into view. Lexer states are cached per line for later chunks.
    private func paint(_ lines: ClosedRange<Int>) {
        guard let syntax else { return }
        let chunk = 128
        for block in (lines.lowerBound / chunk)...(lines.upperBound / chunk) where painted.insert(block).inserted {
            let first = block * chunk
            while states.count <= first { advance(states.count - 1, syntax, colour: false) }
            for index in first..<min(first + chunk, starts.count) { advance(index, syntax, colour: true) }
        }
    }

    private func advance(_ index: Int, _ syntax: SourcePreviewSyntax, colour: Bool) {
        let range = starts[index]..<(index + 1 < starts.count ? starts[index + 1] : units.count)
        var state = states[index]
        let manager = self.manager
        let visible = colour && range.count <= 10_000  // Minified lines stay plain.
        syntax.scan(units, range, &state) { start, end, color in
            guard visible else { return }
            manager.addTemporaryAttribute(
                .foregroundColor, value: color, forCharacterRange: NSRange(location: start, length: end - start))
        }
        if states.count == index + 1 { states.append(state) }
    }

    // MARK: Actions

    var selections: [NSRange] { textView.selectedRanges.map { $0.rangeValue }.filter { $0.length > 0 } }

    var currentLines: ClosedRange<Int> {
        guard let first = selections.first, let last = selections.last else {
            let index = lineIndex(at: textView.selectedRange().location)
            return index...index
        }
        return lineIndex(at: first.location)...lineIndex(at: NSMaxRange(last) - 1)
    }

    func quote() {
        let lines = currentLines
        var ranges = selections
        if ranges.isEmpty {
            let start = starts[lines.lowerBound]
            var end = lines.lowerBound + 1 < starts.count ? starts[lines.lowerBound + 1] : units.count
            while end > start, units[end - 1] == 10 || units[end - 1] == 13 { end -= 1 }
            ranges = [NSRange(location: start, length: end - start)]
        }
        let value = ranges.map { storage.mutableString.substring(with: $0) }.joined(separator: "\n")
        onQuote?(lines.lowerBound + 1, lines.upperBound + 1, value)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if let focus = window?.firstResponder as? NSView, focus.isDescendant(of: self), flags.contains(.command) {
            let shifted = flags == [.command, .shift]
            if key == "f", flags == .command { return find(.showFindInterface) }
            if key == "g", flags == .command || shifted { return find(shifted ? .previousMatch : .nextMatch) }
        }
        return super.performKeyEquivalent(with: event)
    }

    @discardableResult
    func find(_ action: NSTextFinder.Action) -> Bool {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        textView.performTextFinderAction(sender)
        return true
    }
}

private final class SourcePreviewTextView: NSTextView {
    weak var owner: SourcePreviewSurface?

    // Shows the menu directly: NSTextView would first replace an empty selection with a word.
    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let popup = menu(for: event) { NSMenu.popUpContextMenu(popup, with: event, for: self) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let owner else { return nil }
        if owner.selections.isEmpty {
            let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            setSelectedRange(NSRange(location: index, length: 0))
        }
        let first = owner.currentLines.lowerBound + 1
        let last = owner.currentLines.upperBound + 1
        let popup = NSMenu()
        popup.autoenablesItems = false
        popup.allowsContextMenuPlugIns = false
        func add(_ title: String, _ action: Selector, _ enabled: Bool) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            popup.addItem(item)
        }
        let label = first == last ? "第 \(first) 行" : "第 \(first)–\(last) 行"
        add("引用到对话（\(label)）", #selector(quoteSelection), !string.isEmpty)
        popup.addItem(.separator())
        add("拷贝", #selector(copy(_:)), !owner.selections.isEmpty)
        add("全选", #selector(selectAll(_:)), !string.isEmpty)
        add("查找…", #selector(openFind), true)
        return popup
    }

    @objc private func quoteSelection() { owner?.quote() }
    @objc private func openFind() { owner?.find(.showFindInterface) }
}

private final class SourcePreviewGutter: NSView {
    weak var owner: SourcePreviewSurface?
    override var isFlipped: Bool { true }

    override func scrollWheel(with event: NSEvent) { owner?.scroller.scrollWheel(with: event) }

    override func draw(_ dirtyRect: NSRect) {
        guard let owner else { return }
        SourcePreviewStyle.rule.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
        // The find bar shrinks the clip view; keep numbers out of that strip.
        let clip = owner.scroller.contentView
        let area = convert(clip.bounds, from: clip)
        NSBezierPath(rect: NSRect(x: 0, y: area.minY, width: bounds.width, height: area.height)).addClip()
        let current = owner.currentLines
        let font = SourcePreviewStyle.numberFont
        for index in owner.visibleLines() {
            guard let baseline = owner.baseline(ofLine: index) else { continue }
            let label = String(index + 1) as NSString
            let color = current.contains(index) ? SourcePreviewStyle.text : SourcePreviewStyle.faded
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let y = convert(NSPoint(x: 0, y: baseline), from: owner.textView).y - font.ascender
            let x = bounds.maxX - 11 - label.size(withAttributes: attributes).width
            label.draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
        }
    }
}

/// Small line-oriented lexer. Unknown file types stay plain; regex literals and interpolation are not parsed.
private struct SourcePreviewSyntax {
    enum State {
        case code
        case comment(depth: Int)
        case string(quote: UInt16, count: Int)
    }

    var keywords: Set<String>
    var hash = false  // "#" comments instead of "//" and "/* */"
    var nested = false
    var triple = false
    var backtick = false
    var apostrophe = true

    init(_ words: String) { keywords = Set(words.split(separator: " ").map(String.init)) }

    static func named(_ filename: String) -> SourcePreviewSyntax? {
        let name = (filename as NSString).lastPathComponent.lowercased()
        let suffix = (name as NSString).pathExtension
        var result: SourcePreviewSyntax
        switch suffix.isEmpty ? name : suffix {
        case "swift":
            result = Self(
                "actor any as async await break case catch class continue default defer deinit do else enum extension "
                    + "false fileprivate final for func guard if import in init inout internal is lazy let mutating "
                    + "nil override private protocol public repeat return self Self some static struct subscript "
                    + "super switch throw throws true try typealias unowned var weak where while")
            result.nested = true
            result.triple = true
            result.apostrophe = false
        case "py", "pyi":
            result = Self(
                "False None True and as assert async await break class continue def del elif else except finally for "
                    + "from global if import in is lambda nonlocal not or pass raise return try while with yield")
            result.hash = true
            result.triple = true
        case "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts":
            result = Self(
                "abstract any as async await boolean break case catch class const continue default delete do else enum "
                    + "export extends false finally for from function if implements import in instanceof interface let "
                    + "new null number of private protected public readonly return static string super switch this "
                    + "throw true try type typeof undefined var void while yield")
            result.backtick = true
        case "json", "jsonc", "jsonl":
            result = Self("true false null")
        case "c", "h", "m", "mm", "cc", "cpp", "hpp", "cs", "java", "kt", "go", "rs":
            result = Self(
                "as async auto await bool boolean break byte case catch char class const continue default defer do "
                    + "double else enum extends extern false final finally float fn for func fun go if impl implements "
                    + "import in int interface let long loop match mod mut namespace new nil null nullptr override "
                    + "package private protected pub public range return self static string struct super switch "
                    + "template this throw trait true try type typedef unsafe unsigned use using val var void while")
            result.backtick = suffix == "go"
            result.apostrophe = suffix != "rs"
        case "sh", "bash", "zsh", "rb", "pl", "yaml", "yml", "toml", "makefile", "dockerfile":
            result = Self(
                "begin case class def do done elif else elsif end esac exit export false fi for function if in local "
                    + "module my nil null return self set sub then true unless until while")
            result.hash = true
        default:
            return nil
        }
        return result
    }

    /// Scans one line, carrying multi-line comments and strings over in `state`.
    func scan(_ units: [UInt16], _ range: Range<Int>, _ state: inout State, emit: (Int, Int, NSColor) -> Void) {
        let end = range.upperBound
        var i = range.lowerBound
        func pair(_ a: UInt16, _ b: UInt16) -> Bool { i + 1 < end && units[i] == a && units[i + 1] == b }
        func run(_ unit: UInt16, _ count: Int, _ at: Int) -> Bool {
            at + count <= end && (at..<(at + count)).allSatisfy { units[$0] == unit }
        }
        func closing(_ quote: UInt16, _ count: Int, from start: Int) -> Int? {
            var at = start
            while at < end {
                if run(quote, count, at) { return at + count }
                at += units[at] == 92 ? 2 : 1
            }
            return nil
        }
        func isWord(_ unit: UInt16) -> Bool {
            (48...57).contains(unit) || (65...90).contains(unit) || (97...122).contains(unit) || unit == 95
                || unit == 36 || unit >= 128
        }
        while i < end {
            let start = i
            switch state {
            case .comment(var depth):
                while i < end, depth > 0 {
                    if pair(42, 47) {
                        depth -= 1
                        i += 2
                    } else if nested, pair(47, 42) {
                        depth += 1
                        i += 2
                    } else {
                        i += 1
                    }
                }
                state = depth > 0 ? .comment(depth: depth) : .code
                emit(start, i, SourcePreviewStyle.faded)
            case .string(let quote, let count):
                let close = closing(quote, count, from: i)
                if close != nil { state = .code }
                i = close ?? end
                emit(start, i, SourcePreviewStyle.string)
            case .code:
                let unit = units[i]
                let previous: UInt16 = i > range.lowerBound ? units[i - 1] : 32
                // In shell, `$#`, `${#x}` and `a#b` are not comments.
                if hash ? unit == 35 && !isWord(previous) && previous != 123 : pair(47, 47) {
                    emit(i, end, SourcePreviewStyle.faded)
                    return
                } else if !hash, pair(47, 42) {
                    i += 2
                    state = .comment(depth: 1)
                    emit(start, i, SourcePreviewStyle.faded)
                } else if unit == 34 || (apostrophe && unit == 39) || (backtick && unit == 96) {
                    let count = triple && run(unit, 3, i) ? 3 : 1
                    if count == 3 || unit == 96 {
                        i += count
                        state = .string(quote: unit, count: count)
                        emit(start, i, SourcePreviewStyle.string)
                    } else if let close = closing(unit, 1, from: i + 1) {
                        i = close
                        emit(start, i, SourcePreviewStyle.string)
                    } else {
                        i += 1  // Unclosed, probably an apostrophe.
                    }
                } else if isWord(unit) {
                    while i < end, isWord(units[i]) { i += 1 }
                    if previous != 46, i - start <= 15,
                        keywords.contains(String(decoding: units[start..<i], as: UTF16.self))
                    {
                        emit(start, i, SourcePreviewStyle.keyword)
                    }
                } else {
                    i += 1
                }
            }
        }
    }
}

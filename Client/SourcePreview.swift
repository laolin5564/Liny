import AppKit
import SwiftUI

/// A separate label and body for each selection, including non-contiguous selections.
struct SourceFragment {
    let first, last: Int
    let text: String
}

/// Buttons and shortcuts use the live NSTextView, just like the context menu.
/// Never copy selected text or keep an old page alive while dragging a selection.
@MainActor
final class SourcePreviewControls: ObservableObject {
    private struct Status: Equatable {
        let source: ObjectIdentifier
        let paged: Bool
        let title: String
    }

    @Published private var status: Status?
    private weak var surface: SourcePreviewSurface?
    private var scheduled = false

    var available: Bool { status != nil }
    var isPaged: Bool { status?.paged == true }

    func quoteTitle(for source: SourceLines, target: Int) -> String {
        if let status, status.source == ObjectIdentifier(source) { return status.title }
        return "引用第 \(min(max(source.firstLine, target), source.lastLine)) 行"
    }

    func quote() { surface?.quote() }

    func find() {
        guard let surface else { return }
        surface.window?.makeFirstResponder(surface.textView)
        surface.find(.showFindInterface)
    }

    fileprivate func connect(_ view: SourcePreviewSurface) {
        guard surface !== view || status?.source != ObjectIdentifier(view.source) else { return }
        surface = view
        selectionChanged()
    }

    fileprivate func disconnect(_ view: SourcePreviewSurface) {
        guard surface === view else { return }
        surface = nil
        selectionChanged()
    }

    fileprivate func selectionChanged() {
        // TextKit may send several notifications inside a SwiftUI update or before the next frame.
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            scheduled = false
            let next = surface.map { view in
                Status(
                    source: ObjectIdentifier(view.source),
                    paged: view.source.firstLine > 1 || view.source.hasMore,
                    title: view.quoteTitle)
            }
            if status != next { status = next }
        }
    }
}

/// Read-only viewer. The requested line and quote locations are absolute and one-based.
struct SourcePreview: NSViewRepresentable {
    let source: SourceLines
    let filename: String
    let line: Int?
    var controls: SourcePreviewControls? = nil
    let onQuote: ([SourceFragment]) -> Void
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> NSView { SourcePreviewSurface(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        guard let surface = view as? SourcePreviewSurface else { return }
        if surface.controls !== controls {
            surface.controls?.disconnect(surface)
            surface.controls = controls
        }
        surface.onQuote = onQuote
        let name: NSAppearance.Name = scheme == .dark ? .darkAqua : .aqua
        if surface.appearance?.name != name { surface.appearance = NSAppearance(named: name) }
        surface.show(source: source, filename: filename, line: line)
        controls?.connect(surface)
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        guard let surface = view as? SourcePreviewSurface else { return }
        surface.controls?.disconnect(surface)
        surface.controls = nil
        surface.onQuote = nil
    }
}

private enum SourcePreviewStyle {
    static let lineHeight: CGFloat = 20
    static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let text = tone(0x2D2E2B, 0xEAE8E6)
    static let faded = tone(0x71726D, 0x9E9FA6)
    static let current = tone(0xAE4320, 0xFFAC85)
    static let target = tone(0xFFF0E7, 0x3B2B25)
    static let rule = tone(0xE5E5E2, 0x353638)
    static let string = tone(0x2B6E4C, 0x9BD3AE)
    static let keyword = tone(0x98386C, 0xF09AC0)
    static let base: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.tabStops = []
        paragraph.lineBreakMode = .byCharWrapping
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
    weak var controls: SourcePreviewControls?
    var onQuote: (([SourceFragment]) -> Void)?
    let scroller = NSScrollView()
    let textView: SourcePreviewTextView
    private let storage: NSTextStorage
    private let manager: NSLayoutManager
    private let container: NSTextContainer
    private let gutter = SourcePreviewGutter()
    private(set) var source = SourceLines("")
    var firstLine: Int { source.firstLine }
    private var filename: String?
    private var requested: Int?
    /// The filename can arrive before its text; the next text then still honours `line`.
    private var awaitingText = true
    private var pendingLine: Int?
    private var revealToken = 0
    private var lineAnchor: Int?
    private(set) var wraps = false
    private var viewportLocked = false
    private var units: [UInt16] { source.units }
    /// UTF-16 offsets of line starts, matching NSRange. Always has at least one entry.
    private var starts: [Int] { source.starts }
    private var syntax: SourcePreviewSyntax?
    private static let chunk = 128
    private var blockStates: [SourcePreviewSyntax.State] = [.code]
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
        gutter.toolTip = "点按行号选择整行，按住 Shift 点按另一行可连续选择"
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

    func show(source next: SourceLines, filename newName: String, line: Int?) {
        let fileChanged = filename != newName || firstLine != next.firstLine
        let textChanged = source !== next && source.units != next.units
        let lineChanged = requested != line
        // An unchanged refresh still hands us a new index. Retain only that one for later UI updates.
        if !textChanged, source !== next { source = next }
        guard fileChanged || textChanged || lineChanged else { return }
        revealToken += 1
        lineAnchor = nil
        filename = newName
        requested = line
        if fileChanged || textChanged {
            let follow = fileChanged || awaitingText || lineChanged || pendingLine != nil
            awaitingText = next.text.isEmpty || !textChanged
            let origin = scroller.contentView.bounds.origin
            let selections = textView.selectedRanges
            let caret = min(textView.selectedRange().location, next.units.count)
            // Preserve all ranges together, without copying a potentially large selection.
            let restore =
                !follow && !selections.isEmpty
                && selections.allSatisfy { value in
                    let range = value.rangeValue
                    let limit = min(units.count, next.units.count)
                    guard range.location <= limit, range.length <= limit - range.location else { return false }
                    let offsets = range.location..<NSMaxRange(range)
                    return units[offsets].elementsEqual(next.units[offsets])
                }
            source = next
            load()
            if !follow {
                if restore {
                    textView.selectedRanges = selections
                } else {
                    textView.setSelectedRange(NSRange(location: caret, length: 0))
                }
                scrollClip(to: origin)
                return
            }
        }
        let index = min(max(firstLine, line ?? firstLine), source.lastLine) - firstLine
        pendingLine = index
        textView.needsDisplay = true
        textView.setSelectedRange(NSRange(location: starts[index], length: 0))
        controls?.selectionChanged()
        needsLayout = true
    }

    private func load() {
        viewportLocked = true  // Replacing text resizes views while the caches are being rebuilt.
        syntax = units.count > 3_000_000 ? nil : SourcePreviewSyntax.named(filename ?? "")
        blockStates = [.code]
        painted.removeAll()
        if !wraps, container.size != unwrappedSize { container.size = unwrappedSize }
        manager.allowsNonContiguousLayout = units.count > 200_000
        textView.string = source.text
        let full = NSRange(location: 0, length: storage.length)
        storage.setAttributes(SourcePreviewStyle.base, range: full)
        manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
        textView.typingAttributes = SourcePreviewStyle.base
        // A new surface starts at zero size. Its first layout will fit the text to the real viewport.
        if scroller.contentSize.height > 0 || textView.minSize.height > 0 { textView.sizeToFit() }
        viewportLocked = false
        needsLayout = true
    }

    /// Zero-based index of the line containing a UTF-16 offset.
    private func lineIndex(at offset: Int) -> Int {
        let starts = source.starts
        var low = 0
        var high = starts.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle } else { high = middle }
        }
        return low
    }

    // MARK: Layout and scrolling

    // Still bound minified lines to avoid laying out megabytes of code as a single glyph run.
    private var unwrappedSize: NSSize {
        NSSize(width: source.hasLongLines ? 16_384 : 10_000_000, height: CGFloat.greatestFiniteMagnitude)
    }

    func toggleWrap() {
        revealToken += 1
        let visible = scroller.documentVisibleRect
        let anchor = textView.characterIndexForInsertion(at: NSPoint(x: visible.midX, y: visible.midY))
        viewportLocked = true
        wraps.toggle()
        scroller.hasHorizontalScroller = !wraps
        textView.isHorizontallyResizable = !wraps
        textView.autoresizingMask = wraps ? .width : []
        container.widthTracksTextView = false
        textView.minSize = scroller.contentSize
        if wraps {
            let width = max(1, scroller.contentSize.width - 2 * textView.textContainerInset.width)
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            container.widthTracksTextView = true
            textView.setFrameSize(NSSize(width: scroller.contentSize.width, height: textView.frame.height))
        } else {
            container.size = unwrappedSize
        }
        textView.sizeToFit()
        viewportLocked = false
        textView.scrollRangeToVisible(NSRange(location: min(anchor, storage.length), length: 0))
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        // Resizing and revealing can each post several notifications for intermediate positions.
        let wasLocked = viewportLocked
        viewportLocked = true
        defer {
            viewportLocked = wasLocked
            viewportChanged()
        }
        super.layout()
        let digits = CGFloat(max(3, String(source.lastLine).count))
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
            guard target > 0, manager.allowsNonContiguousLayout else { return }
            let token = revealToken
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revealToken == token else { return }
                self.jump(to: target)
            }
        }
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
        guard !viewportLocked, pendingLine == nil, let syntax, scroller.contentSize.height > 0 else { return }
        viewportLocked = true
        defer { viewportLocked = false }
        paint(visibleLines(), syntax)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        lineAnchor = nil
        revealToken += 1
        gutter.needsDisplay = true
        controls?.selectionChanged()
    }

    /// Painting always starts at a block boundary, so only its entering state is needed.
    private func paint(_ lines: ClosedRange<Int>, _ syntax: SourcePreviewSyntax) {
        let chunk = Self.chunk
        for block in (lines.lowerBound / chunk)...(lines.upperBound / chunk) where painted.insert(block).inserted {
            while blockStates.count <= block { advance(blockStates.count - 1, syntax, colour: false) }
            advance(block, syntax, colour: true)
        }
    }

    private func advance(_ block: Int, _ syntax: SourcePreviewSyntax, colour: Bool) {
        let first = block * Self.chunk
        let units = source.units, starts = source.starts
        let limit = min(first + Self.chunk, starts.count)
        var state = blockStates[block]
        defer {
            if blockStates.count == block + 1 { blockStates.append(state) }
        }
        if !colour, case .code = state {
            let end = limit < starts.count ? starts[limit] : units.count
            guard syntax.mayOpenMultiline(units, starts[first]..<end) else { return }
        }
        let manager = self.manager
        let apply: (Int, Int, NSColor) -> Void = { start, end, color in
            manager.addTemporaryAttribute(
                .foregroundColor, value: color, forCharacterRange: NSRange(location: start, length: end - start))
        }
        for index in first..<limit {
            let range = starts[index]..<(index + 1 < starts.count ? starts[index + 1] : units.count)
            let visible = colour && range.count <= 10_000  // Minified lines stay plain.
            if colour, !visible, case .code = state, !syntax.mayOpenMultiline(units, range) { continue }
            syntax.scan(units, range, &state, emit: visible ? apply : nil)
        }
    }

    // MARK: Actions

    var selections: [NSRange] { textView.selectedRanges.map { $0.rangeValue }.filter { $0.length > 0 } }

    var selectedLines: IndexSet {
        var lines = IndexSet()
        for range in selections {
            lines.insert(integersIn: lineIndex(at: range.location)...lineIndex(at: NSMaxRange(range) - 1))
        }
        if lines.isEmpty { lines.insert(lineIndex(at: textView.selectedRange().location)) }
        return lines
    }

    func selectLine(at point: NSPoint, extending: Bool) {
        guard scroller.documentVisibleRect.contains(point) else { return }
        let y = point.y - textView.textContainerOrigin.y
        guard y >= 0 else { return }
        let index: Int
        if starts.last == storage.length, manager.extraLineFragmentRect.contains(NSPoint(x: 0, y: y)) {
            index = starts.count - 1
        } else {
            let glyph = manager.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
            guard glyph < manager.numberOfGlyphs,
                y < manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).maxY
            else { return }
            index = lineIndex(at: manager.characterIndexForGlyph(at: glyph))
        }
        let anchor = extending ? (lineAnchor ?? lineIndex(at: textView.selectedRange().location)) : index
        let start = starts[min(index, anchor)]
        let next = max(index, anchor) + 1
        let end = next < starts.count ? starts[next] : storage.length
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: start, length: end - start))
        lineAnchor = anchor
    }

    var target: Int? {
        guard let requested else { return nil }
        return min(max(firstLine, requested), source.lastLine) - firstLine
    }

    var quoteTitle: String {
        let ranges = selections
        if ranges.count > 1 { return "引用 \(ranges.count) 处选区" }
        if let range = ranges.first {
            let count = lineIndex(at: NSMaxRange(range) - 1) - lineIndex(at: range.location) + 1
            return count > 1 ? "引用所选 \(count) 行" : "引用选中文字"
        }
        return "引用第 \(firstLine + lineIndex(at: textView.selectedRange().location)) 行"
    }

    func quote() {
        let ranges = selections
        if ranges.isEmpty {
            let row = source.excerpt(firstLine + lineIndex(at: textView.selectedRange().location))
            onQuote?([SourceFragment(first: row.number, last: row.number, text: row.text)])
            return
        }
        onQuote?(
            ranges.map { range in
                SourceFragment(
                    first: firstLine + lineIndex(at: range.location),
                    last: firstLine + lineIndex(at: NSMaxRange(range) - 1),
                    text: storage.mutableString.substring(with: range))
            })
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

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let owner, let index = owner.target, owner.visibleLines().contains(index),
            let baseline = owner.baseline(ofLine: index)
        else { return }
        SourcePreviewStyle.target.setFill()
        let y = floor(baseline - SourcePreviewStyle.font.ascender - 3)
        NSRect(x: rect.minX, y: y, width: rect.width, height: SourcePreviewStyle.lineHeight).intersection(rect).fill()
    }

    // Shows the menu directly: NSTextView would first replace an empty selection with a word.
    override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if let popup = menu(for: event) { NSMenu.popUpContextMenu(popup, with: event, for: self) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let owner else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let index = min(characterIndexForInsertion(at: point), owner.source.units.count)
        // Adjacent glyphs can resolve to the same insertion point. Hit-test the
        // actual character so right-clicking outside either edge drops the old selection.
        let ranges = owner.selections
        var inside = false
        if !ranges.isEmpty, let layoutManager, let textContainer {
            let hit = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            let glyph = layoutManager.glyphIndex(for: hit, in: textContainer)
            if glyph < layoutManager.numberOfGlyphs,
                layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(hit)
            {
                let character = layoutManager.characterIndexForGlyph(at: glyph)
                inside = ranges.contains { NSLocationInRange(character, $0) }
            }
        }
        if !inside {
            setSelectedRange(NSRange(location: index, length: 0))
        }
        let lines = owner.selectedLines
        let first = (lines.first ?? 0) + owner.firstLine
        let last = (lines.last ?? 0) + owner.firstLine
        let popup = NSMenu()
        popup.autoenablesItems = false
        popup.allowsContextMenuPlugIns = false
        func add(_ title: String, _ action: Selector, _ enabled: Bool) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            popup.addItem(item)
        }
        let activeRanges = owner.selections
        let label =
            activeRanges.count > 1
            ? "\(activeRanges.count) 处选区" : first == last ? "第 \(first) 行" : "第 \(first)–\(last) 行"
        add("引用到对话（\(label)）", #selector(quoteSelection), true)
        popup.addItem(.separator())
        add("拷贝", #selector(copy(_:)), !activeRanges.isEmpty)
        add("全选", #selector(selectAll(_:)), !string.isEmpty)
        add("查找…", #selector(openFind), true)
        popup.addItem(.separator())
        add("自动换行", #selector(toggleWrap), true)
        popup.items.last?.state = owner.wraps ? .on : .off
        return popup
    }

    @objc private func quoteSelection() { owner?.quote() }
    @objc private func openFind() { owner?.find(.showFindInterface) }
    @objc private func toggleWrap() { owner?.toggleWrap() }
}

private final class SourcePreviewGutter: NSView {
    weak var owner: SourcePreviewSurface?
    override var isFlipped: Bool { true }

    override func scrollWheel(with event: NSEvent) { owner?.scroller.scrollWheel(with: event) }

    override func mouseDown(with event: NSEvent) {
        guard let owner else { return }
        var point = owner.textView.convert(event.locationInWindow, from: nil)
        point.x = owner.scroller.documentVisibleRect.midX
        owner.selectLine(at: point, extending: event.modifierFlags.contains(.shift))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let owner else { return }
        SourcePreviewStyle.rule.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
        // The find bar shrinks the clip view; keep numbers out of that strip.
        let clip = owner.scroller.contentView
        let area = convert(clip.bounds, from: clip)
        NSBezierPath(rect: NSRect(x: 0, y: area.minY, width: bounds.width, height: area.height)).addClip()
        let current = owner.selectedLines
        let font = SourcePreviewStyle.numberFont
        for index in owner.visibleLines() {
            guard let baseline = owner.baseline(ofLine: index) else { continue }
            let label = String(owner.firstLine + index) as NSString
            let ordinary = current.contains(index) ? SourcePreviewStyle.text : SourcePreviewStyle.faded
            let color = owner.target == index ? SourcePreviewStyle.current : ordinary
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

    /// From .code, only /*, triple quotes or backticks can change the next block's state.
    /// A possible opener inside a comment or string still goes through the normal lexer.
    func mayOpenMultiline(_ units: [UInt16], _ range: Range<Int>) -> Bool {
        if hash && !triple && !backtick { return false }
        let end = range.upperBound
        for i in range {
            let unit = units[i]
            if unit == 47, !hash, i + 1 < end, units[i + 1] == 42 { return true }
            if unit == 96, backtick { return true }
            if triple, unit == 34 || (apostrophe && unit == 39),
                i + 2 < end, units[i + 1] == unit, units[i + 2] == unit
            { return true }
        }
        return false
    }

    /// Scans one line, carrying multi-line comments and strings over in `state`.
    func scan(_ units: [UInt16], _ range: Range<Int>, _ state: inout State, emit: ((Int, Int, NSColor) -> Void)?) {
        let end = range.upperBound
        var i = range.lowerBound
        func pair(_ a: UInt16, _ b: UInt16) -> Bool { i + 1 < end && units[i] == a && units[i + 1] == b }
        func run(_ unit: UInt16, _ count: Int, _ at: Int) -> Bool {
            at + count <= end && (at..<(at + count)).allSatisfy { units[$0] == unit }
        }
        func closing(_ quote: UInt16, _ count: Int, from start: Int) -> Int? {
            var at = start
            while at < end {
                if units[at] == quote && (count == 1 || run(quote, count, at)) { return at + count }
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
                emit?(start, i, SourcePreviewStyle.faded)
            case .string(let quote, let count):
                let close = closing(quote, count, from: i)
                if close != nil { state = .code }
                i = close ?? end
                emit?(start, i, SourcePreviewStyle.string)
            case .code:
                let unit = units[i]
                let previous: UInt16 = i > range.lowerBound ? units[i - 1] : 32
                // In shell, `$#`, `${#x}` and `a#b` are not comments.
                if hash ? unit == 35 && !isWord(previous) && previous != 123 : pair(47, 47) {
                    emit?(i, end, SourcePreviewStyle.faded)
                    return
                } else if !hash, pair(47, 42) {
                    i += 2
                    state = .comment(depth: 1)
                    emit?(start, i, SourcePreviewStyle.faded)
                } else if unit == 34 || (apostrophe && unit == 39) || (backtick && unit == 96) {
                    let count = triple && run(unit, 3, i) ? 3 : 1
                    if count == 3 || unit == 96 {
                        i += count
                        state = .string(quote: unit, count: count)
                        emit?(start, i, SourcePreviewStyle.string)
                    } else if let close = closing(unit, 1, from: i + 1) {
                        i = close
                        emit?(start, i, SourcePreviewStyle.string)
                    } else {
                        i += 1  // Unclosed, probably an apostrophe.
                    }
                } else if isWord(unit) {
                    while i < end, isWord(units[i]) { i += 1 }
                    if emit != nil, previous != 46, i - start <= 15,
                        keywords.contains(String(decoding: units[start..<i], as: UTF16.self))
                    {
                        emit?(start, i, SourcePreviewStyle.keyword)
                    }
                } else {
                    i += 1
                }
            }
        }
    }
}

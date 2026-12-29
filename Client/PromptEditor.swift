import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Only the preview is downsampled. Quick Look and the submitted attachment
/// still read the original file. Keep disk access and decoding off the UI actor.
actor AttachmentThumbnail {
    static let shared = AttachmentThumbnail()

    struct Request: Equatable {
        let url: URL
        let edge: Int

        init(url: URL, small: Bool, scale: CGFloat) {
            self.url = url
            edge = Int(ceil((small ? 74 : 290) * scale))
        }
    }

    func load(_ url: URL, edge: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        return Self.sample(source, edge: edge)
    }

    static func sample(_ source: CGImageSource, edge: Int) -> CGImage? {
        guard !Task.isCancelled, CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(
            source, CGImageSourceGetPrimaryImageIndex(source), options as CFDictionary)
    }
}

private enum PromptCoveredKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var promptCovered: Bool {
        get { self[PromptCoveredKey.self] }
        set { self[PromptCoveredKey.self] = newValue }
    }
}

/// The parent owns the placeholder and attachments. Use .id(sessionID) to give
/// each draft its own editor even when two conversations contain identical text.
struct PromptEditor: NSViewRepresentable {
    enum CompletionKey { case up, down, fill, dismiss }

    /// SwiftUI buttons and the text view use the same undoable edit.
    @MainActor final class CompletionTarget {
        fileprivate weak var view: PromptTextView?
        var revision: UInt64? { view?.revision }

        @discardableResult
        func insert(_ text: String, replacing draft: String) -> Bool {
            view?.insertCompletion(text, replacing: draft) == true
        }
    }

    /// Shared by one home editor's Return action, send button and draft binding.
    /// Never follow a selection change alone, including a notification click.
    @MainActor
    final class HomeHandoff {
        private(set) var id: String?
        fileprivate weak var editor: PromptTextView?

        func follow(created: String, selected: String?, queued: String?, retainedDraft: Bool) {
            guard id == nil, created == selected, created == queued || retainedDraft else { return }
            id = created
            editor?.refreshAfterTransfer(self)
        }
    }

    @Binding var text: String
    @Binding var height: CGFloat
    var focusID: Int
    var onSend: () -> Void
    var onImages: ([Data]) -> Void
    var onFiles: ([URL]) -> Void
    var onQueue: (() -> Void)?
    var onReference: (() -> Void)?
    var completionTarget: CompletionTarget?
    var onCompletionKey: ((CompletionKey) -> Bool)?
    var onFocusChange: ((Bool) -> Void)?
    var compact = false
    var projectPath: String?
    var handoff: HomeHandoff?
    var position: (workspace: AnyObject, session: String?)?
    var transcriptSelection: ((NSWindow) -> NSTextView?)?

    func makeNSView(context: Context) -> NSScrollView {
        let view = PromptTextView.makeScrollView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        (view.documentView as? PromptTextView)?.bind(self, covered: context.environment.promptCovered)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: ()) {
        (view.documentView as? PromptTextView)?.detach()
    }
}

@MainActor
final class PromptTextView: NSTextView {
    private var editor: PromptEditor?
    private var positions: PromptPositions?
    private var restoring: PromptPositions.Mark?
    private let draftUndo = UndoManager()
    private var replacingDraft = false
    fileprivate private(set) var revision: UInt64 = 0
    private var lastText = ""
    private var draftLength = 0
    private var cachedSignature: Int?
    private var awaitingLayout = false
    private var awaitingFocus = false
    private var covered = false
    private var reportingFocus = false
    private var lastFocus: Bool?
    private var revealSelection = false
    private var editingComposition = false
    private weak var confirmedReturn: NSEvent?
    private var measureHeight = true
    private var cappedByBreaks: Bool?

    // Switching tabs restores the insertion point as well as the transcript.
    // Preserve AppKit's editing and IME commands whenever the draft owns a range.
    var copyTarget: NSTextView {
        guard !covered, let window, window.firstResponder === self, selectedRange().length == 0,
              !hasMarkedText(), !editingComposition else { return self }
        return editor?.transcriptSelection?(window) ?? self
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(copy(_:)), copyTarget !== self { return true }
        return super.validateMenuItem(item)
    }

    override func copy(_ sender: Any?) {
        let target = copyTarget
        if target === self { super.copy(sender) }
        else { target.copy(sender) }
    }

    override var undoManager: UndoManager? { draftUndo }

    static func makeScrollView() -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 44))
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.verticalScrollElasticity = .none

        let view = PromptTextView(usingTextLayoutManager: false)
        // Long pastes may put the caret many screens below the height probe.
        // TextKit can lay those two regions out independently.
        view.layoutManager?.allowsNonContiguousLayout = true
        view.isEditable = true
        view.isSelectable = true
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.drawsBackground = false
        view.backgroundColor = .clear
        view.font = .systemFont(ofSize: 15)
        view.textColor = .labelColor
        view.insertionPointColor = .textColor
        view.focusRingType = .none
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.minSize = NSSize(width: 0, height: 44)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.textContainer?.size = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.setFrameSize(scroll.contentSize)
        view.setAccessibilityIdentifier("minicode.prompt")
        view.setAccessibilityLabel("给智能体发送消息")
        scroll.documentView = view
        return scroll
    }

    func bind(_ next: PromptEditor, covered: Bool = false) {
        let firstBinding = editor == nil
        if firstBinding || (editor?.onQueue == nil) != (next.onQueue == nil) {
            let action = next.onQueue == nil ? "回车发送" : "回车引导当前任务，Command 加回车排队"
            setAccessibilityHelp(action + "，Shift 或 Option 加回车换行。可以粘贴截图或拖入文件。")
        }
        self.covered = covered
        if editor?.focusID != next.focusID { awaitingFocus = true }
        if let editor, editor.compact != next.compact { revealSelection = true }
        editor = next
        next.handoff?.editor = self
        next.completionTarget?.view = self
        syncDraft(next.text)
        if firstBinding || awaitingFocus || revealSelection { scheduleLayout() }
        if firstBinding {
            if let position = next.position { enterDraft(position.workspace, session: position.session) }
            reportFocus()
        }
    }

    override var acceptsFirstResponder: Bool { !covered && super.acceptsFirstResponder }

    override func becomeFirstResponder() -> Bool {
        guard !covered else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted { reportFocus() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { reportFocus() }
        return accepted
    }

    // AppKit finishes moving firstResponder after these callbacks. Publish
    // the final state on the next turn, outside SwiftUI's update pass.
    private func reportFocus() {
        guard !reportingFocus, editor?.onFocusChange != nil else { return }
        reportingFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reportingFocus = false
            guard let report = self.editor?.onFocusChange else { return }
            let focused = self.window?.firstResponder === self
            guard focused != self.lastFocus else { return }
            self.lastFocus = focused
            report(focused)
        }
    }

    fileprivate func refreshAfterTransfer(_ handoff: PromptEditor.HomeHandoff) {
        guard let editor, editor.handoff === handoff else { return }
        syncDraft(editor.text)
    }

    // Swift's canonical equivalence can hide a change in UTF-16 selection offsets.
    // Rebinding the same Swift string during streaming should also stay constant-time.
    private static func sameDraft(_ old: String, _ new: String) -> Bool {
        let contiguous = old.utf8.withContiguousStorageIfAvailable { a in
            new.utf8.withContiguousStorageIfAvailable { b in
                a.count == b.count && (a.baseAddress == b.baseAddress || a.elementsEqual(b))
            }
        }
        if let contiguous, let result = contiguous { return result }
        // A binding can echo the same Cocoa-backed string without UTF-8 storage.
        return (old as NSString) === (new as NSString) || old.utf16.elementsEqual(new.utf16)
    }

    private func recordDraft(_ text: String, length: Int) {
        revision &+= 1
        lastText = text
        draftLength = length
        cachedSignature = nil
        cappedByBreaks = nil
    }

    private var draftSignature: Int {
        if let cachedSignature { return cachedSignature }
        let signature = PromptPositions.Mark.signature(of: lastText)
        cachedSignature = signature
        return signature
    }

    private func syncDraft(_ text: String) {
        // SwiftUI also refreshes while streaming. Replacing identical text would
        // discard the selection and interrupt marked text from the input method.
        guard !Self.sameDraft(lastText, text) else { return }
        replacingDraft = true
        if hasMarkedText() { unmarkText() }
        breakUndoCoalescing()
        string = text
        recordDraft(text, length: textStorage?.length ?? text.utf16.count)
        draftUndo.removeAllActions()
        setSelectedRange(NSRange(location: draftLength, length: 0))
        revealSelection = true
        replacingDraft = false
        invalidateHeight()
    }

    func detach() {
        leaveDraft()
        editor = nil
        awaitingFocus = false
        lastFocus = nil
        draftUndo.removeAllActions()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            registerForDraggedTypes(acceptableDragTypes)
            invalidateHeight()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldWidth = frame.width
        super.setFrameSize(newSize)
        if oldWidth != newSize.width { invalidateHeight() }
    }

    private func invalidateHeight() {
        measureHeight = true
        scheduleLayout()
    }

    // At 15 pt, sixteen hard breaks exceed the cap regardless of wrapping.
    // Cache the proof across resizes. Count CR and LF separately so a CRLF
    // pair never contributes two lines. All uncertain cases go to TextKit.
    private var hasEnoughBreaks: Bool {
        if let cappedByBreaks { return cappedByBreaks }
        var lf = 0, cr = 0
        if draftLength >= 16 {
            for byte in lastText.utf8.prefix(8192) {
                if byte == 10 { lf += 1 } else if byte == 13 { cr += 1 }
                if lf == 16 || cr == 16 { break }
            }
        }
        let result = lf == 16 || cr == 16
        cappedByBreaks = result
        return result
    }

    private func measuredHeight(_ manager: NSLayoutManager, in container: NSTextContainer) -> CGFloat {
        let cap: CGFloat = 184
        if draftLength == 0, (font?.pointSize ?? 15) <= 15 { return 44 }
        if hasEnoughBreaks, (font?.pointSize ?? 0) >= 15 { return cap }
        let probe = NSRect(x: 0, y: 0, width: container.size.width, height: cap + 44)
        manager.ensureLayout(forBoundingRect: probe, in: container)
        // A trailing newline occupies its own insertion-point line.
        let bottom = max(manager.usedRect(for: container).maxY, manager.extraLineFragmentRect.maxY)
        return min(cap, max(44, ceil(bottom)))
    }

    private func scheduleLayout() {
        guard !awaitingLayout else { return }
        awaitingLayout = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.awaitingLayout = false
            guard let editor = self.editor else { return }
            // A pending focus request must not type into a draft behind the narrow-window inspector.
            if self.awaitingFocus, !self.covered, let window = self.window {
                self.awaitingFocus = false
                if window.firstResponder !== self { window.makeFirstResponder(self) }
            }
            guard let manager = self.layoutManager, let container = self.textContainer,
                container.size.width > 0
            else { return }
            if self.measureHeight {
                self.measureHeight = false
                let height = self.measuredHeight(manager, in: container)
                if editor.height != height { editor.height = height }
            }
            if self.revealSelection {
                self.revealSelection = false
                self.scrollRangeToVisible(self.selectedRange())
            }
        }
    }

    override func didChangeText() {
        super.didChangeText()
        if !editingComposition { publishEdit() }
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !editingComposition, !replacingDraft else {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            return
        }
        let alreadyMarked = hasMarkedText()
        let previous = markedRange()
        if !alreadyMarked { breakUndoCoalescing() }
        // Candidate navigation can update just the selected syllable or its
        // attributes. Compare only the marked run, never a long unchanged draft.
        var prior: String?
        if previous.length > 0, previous.length < draftLength,
            replacementRange.location == NSNotFound || replacementRange == previous,
            let storage = textStorage, storage.length == draftLength,
            PromptPositions.Mark.fits(previous, in: draftLength)
        {
            prior = storage.mutableString.substring(with: previous)
        }
        editingComposition = true
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        editingComposition = false
        if alreadyMarked { finishCompositionIfNeeded() }
        if let prior, markedRange() == previous, let storage = textStorage, storage.length == draftLength,
            storage.mutableString.compare(prior, options: .literal, range: previous) == .orderedSame
        {
            if string is NSAttributedString { invalidateHeight() }
            return
        }
        publishEdit()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard !editingComposition, !replacingDraft, hasMarkedText() else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        // AppKit may unmark and notify partway through a candidate commit.
        // Publish just the final text, and keep the next typing out of its undo.
        editingComposition = true
        super.insertText(string, replacementRange: replacementRange)
        editingComposition = false
        finishCompositionIfNeeded()
        publishEdit()
    }

    override func unmarkText() {
        let finishing = !editingComposition && !replacingDraft && hasMarkedText()
        super.unmarkText()
        if finishing { finishCompositionIfNeeded() }
    }

    private func finishCompositionIfNeeded() {
        guard !hasMarkedText() else { return }
        breakUndoCoalescing()
        // An input context may commit before forwarding the very same Return
        // to keyDown. Never swallow a later, deliberately separate keystroke.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 {
            confirmedReturn = event
        }
    }

    private func publishEdit() {
        guard !replacingDraft, let editor else { return }
        var updated = string
        // Share one native buffer with the binding and its streaming rebinds.
        updated.makeContiguousUTF8()
        let length = textStorage?.length ?? updated.utf16.count
        guard length != draftLength || !Self.sameDraft(lastText, updated) else { return }
        recordDraft(updated, length: length)
        editor.text = updated
        invalidateHeight()
    }

    private static let referenceBoundaries = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "，。！？（【"))

    private var atReferenceBoundary: Bool {
        // Typing over a selection is a replacement, even at the start of a line.
        let selection = selectedRange()
        guard selection.length == 0 else { return false }
        let start = selection.location
        if start == 0 { return true }
        guard let storage = textStorage, start > 0, start <= storage.length,
            let previous = Unicode.Scalar(storage.mutableString.character(at: start - 1))
        else { return false }
        return Self.referenceBoundaries.contains(previous)
    }

    fileprivate func insertCompletion(_ text: String, replacing draft: String) -> Bool {
        guard let editor, !covered, !editingComposition, !hasMarkedText(),
              Self.sameDraft(lastText, draft), Self.sameDraft(editor.text, draft) else { return false }
        // The private draft manager can group two distinct actions in one run loop
        // pass, e.g. a keyboard completion immediately followed by an AX press.
        breakUndoCoalescing()
        if draftUndo.groupsByEvent && draftUndo.groupingLevel == 1 {
            draftUndo.endUndoGrouping()
            draftUndo.beginUndoGrouping()
        }
        insertText(text, replacementRange: NSRange(location: 0, length: draftLength))
        breakUndoCoalescing()
        window?.makeFirstResponder(self)
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event === confirmedReturn { return }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        // Check once before AppKit dispatch. Confirming a candidate can remove
        // the marked range in the middle of handling this very keystroke.
        guard !editingComposition, !hasMarkedText() else {
            if isReturn { confirmedReturn = event }
            super.keyDown(with: event)
            return
        }
        if !covered, let completion = editor?.onCompletionKey,
            event.modifierFlags.intersection([.command, .control, .shift, .option]).isEmpty,
            lastText.first == "/",
            selectedRange().length == 0 || (event.keyCode == 48 && selectedRange().length == draftLength)
        {
            let key: PromptEditor.CompletionKey? = switch event.keyCode {
            case 126: .up
            case 125: .down
            case 48: .fill
            case 53: .dismiss
            default: nil
            }
            if let key, completion(key) { return }
        }
        // Trigger only at a word boundary. Keep mail addresses, paste and IME input intact.
        if event.characters == "@", let open = editor?.onReference,
            event.modifierFlags.intersection([.command, .control]).isEmpty, atReferenceBoundary
        {
            if !event.isARepeat { open() }
            return
        }
        guard let editor, isReturn, !event.modifierFlags.contains(.control) else {
            super.keyDown(with: event)
            return
        }
        if !event.modifierFlags.intersection([.shift, .option]).isEmpty {
            insertText("\n", replacementRange: selectedRange())
        } else if !event.isARepeat {
            if event.modifierFlags.contains(.command), let queue = editor.onQueue {
                queue()
            } else {
                editor.onSend()
            }
            // Another keystroke can arrive before SwiftUI rebinds after a send.
            // The callback leaves the draft intact if it couldn't submit.
            if let current = self.editor { syncDraft(current.text) }
        }
    }

    private static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier),
        .init(UTType.heif.identifier), .init(UTType.webP.identifier), .tiff, .init(UTType.gif.identifier),
    ]
    private static let attachments: [NSPasteboard.PasteboardType] = [.fileURL] + imageTypes

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        Self.attachments + super.readablePasteboardTypes.filter { !Self.attachments.contains($0) }
    }

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        Self.attachments + super.acceptableDragTypes.filter { !Self.attachments.contains($0) }
    }

    override func paste(_ sender: Any?) {
        if !receiveAttachments(from: .general) { pasteText { super.paste(sender) } }
    }

    override func readSelection(from pboard: NSPasteboard) -> Bool {
        if receiveAttachments(from: pboard) { return true }
        return pasteText { super.readSelection(from: pboard) }
    }

    private func pasteText<Result>(_ insert: () -> Result) -> Result {
        // Keep the paste independent of typing on either side, including
        // mixed clipboard items whose text is inserted via insertText.
        if !hasMarkedText() { breakUndoCoalescing() }
        defer { breakUndoCoalescing() }
        return insert()
    }

    override func dragOperation(for dragInfo: NSDraggingInfo, type: NSPasteboard.PasteboardType) -> NSDragOperation {
        if dragInfo.draggingSourceOperationMask.contains(.copy),
            dragInfo.draggingPasteboard.availableType(from: Self.attachments) != nil
        {
            return .copy
        }
        return super.dragOperation(for: dragInfo, type: type)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        if receiveAttachments(from: sender.draggingPasteboard, dropAt: point) {
            window?.makeFirstResponder(self)
            cleanUpAfterDragOperation()
            return true
        }
        return super.performDragOperation(sender)
    }

    private func receiveAttachments(from board: NSPasteboard, dropAt point: NSPoint? = nil) -> Bool {
        guard let editor, board.availableType(from: Self.attachments) != nil else { return false }
        let items = board.pasteboardItems ?? []
        var files: [URL] = []
        var images: [Data] = []
        var folders: [URL] = []
        var textItems: [String] = []
        var accepted = false
        itemsLoop: for item in items {
            // A Finder item can also carry a preview. Prefer the file itself.
            if let raw = item.string(forType: .fileURL), let url = URL(string: raw), url.isFileURL {
                accepted = true
                if items.count > 1, Self.opensProject(url, in: editor.projectPath) {
                    folders.append(url)
                    continue
                }
                if !images.isEmpty {
                    editor.onImages(images)
                    images.removeAll(keepingCapacity: true)
                }
                files.append(url)
                continue
            }
            for type in Self.imageTypes where item.types.contains(type) {
                if let data = item.data(forType: type), !data.isEmpty {
                    accepted = true
                    if !files.isEmpty {
                        editor.onFiles(files)
                        files.removeAll(keepingCapacity: true)
                    }
                    images.append(data)
                    continue itemsLoop
                }
            }
            // A mixed paste can contain separate text items. Never paste the
            // filename or alternative text belonging to an attachment itself.
            if let text = item.string(forType: .string), !text.isEmpty { textItems.append(text) }
        }
        guard accepted else { return false }
        if !textItems.isEmpty {
            let range: NSRange
            if let point {
                let end = textStorage?.length ?? string.utf16.count
                range = NSRange(location: min(end, characterIndexForInsertion(at: point)), length: 0)
            } else {
                range = hasMarkedText() ? markedRange() : selectedRange()
            }
            pasteText { insertText(textItems.joined(separator: "\n"), replacementRange: range) }
        }
        if !files.isEmpty { editor.onFiles(files) }
        if !images.isEmpty { editor.onImages(images) }
        // Opening a project changes the selected session. Reserve every slot in
        // the original draft first, so a home draft can travel with its files.
        if !folders.isEmpty { editor.onFiles(folders) }
        return true
    }

    // Match Workspace.attach: in-project directories are references, and image
    // URLs are handled by the image importer before directory detection.
    private static func opensProject(_ input: URL, in project: String?) -> Bool {
        let url = input.resolvingSymlinksInPath()
        if let project, url.path.hasPrefix(project + "/") { return false }
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image), type != .svg {
            return false
        }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }
}

// Home and history have separate Composer trees. Keep only positions for the
// lifetime of their workspace, never a copy of a draft, its undo stack or view.
@MainActor
private final class PromptPositions {
    struct Mark {
        let signature: Int
        let selection: NSRange
        let width: CGFloat
        let top: CGFloat

        static func fits(_ range: NSRange, in length: Int) -> Bool {
            (0...length).contains(range.location) && (0...(length - range.location)).contains(range.length)
        }

        // NSTextView offsets refer to the exact representation. Equal Swift
        // strings can have different UTF-16 boundaries after normalization.
        static func signature(of text: String) -> Int {
            var value = text
            var hasher = Hasher()
            value.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
            return hasher.finalize()
        }
    }

    private static let stores = NSMapTable<AnyObject, PromptPositions>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    static func store(for workspace: AnyObject) -> PromptPositions {
        if let store = stores.object(forKey: workspace) { return store }
        let store = PromptPositions()
        stores.setObject(store, forKey: workspace)
        return store
    }

    weak var current: PromptTextView?
    var saved: [String?: Mark] = [:]
}

extension PromptTextView {
    fileprivate func leaveDraft() {
        guard let positions, positions.current === self, let editor else { return }
        positions.current = nil
        self.positions = nil
        awaitingFocus = false
        defer { restoring = nil }
        let id = editor.position?.session ?? editor.handoff?.id
        guard !lastText.isEmpty, Self.sameDraft(lastText, editor.text) else { return }
        let selection = selectedRange()
        guard PromptPositions.Mark.fits(selection, in: draftLength) else { return }
        let signature = draftSignature
        if let restoring, restoring.selection == selection, restoring.signature == signature {
            // Another switch arrived before the first layout finished.
            positions.saved[id] = restoring
        } else {
            positions.saved[id] = PromptPositions.Mark(
                signature: signature, selection: selection, width: bounds.width,
                top: enclosingScrollView?.contentView.bounds.minY ?? visibleRect.minY)
        }
    }

    fileprivate func enterDraft(_ workspace: AnyObject, session: String?) {
        let store = PromptPositions.store(for: workspace)
        // SwiftUI may create the replacement before dismantling its predecessor.
        store.current?.leaveDraft()
        store.current = self
        positions = store
        guard let mark = store.saved.removeValue(forKey: session),
            !lastText.isEmpty, PromptPositions.Mark.fits(mark.selection, in: draftLength),
            mark.signature == draftSignature
        else { return }
        setSelectedRange(mark.selection)
        restoring = mark
        // Apply scrolling after AppKit has focused and laid out the new view.
        // A reader may have scrolled away from the insertion point on purpose.
        DispatchQueue.main.async { [weak self] in
            guard let self, let mark = self.restoring else { return }
            self.restoring = nil
            guard self.positions?.current === self, !self.hasMarkedText(),
                self.selectedRange() == mark.selection,
                mark.signature == self.draftSignature,
                let scroll = self.enclosingScrollView
            else { return }
            if self.bounds.width == mark.width {
                let clip = scroll.contentView
                let top = min(mark.top, self.bounds.height - clip.bounds.height)
                clip.scroll(to: NSPoint(x: 0, y: max(0, top)))
                scroll.reflectScrolledClipView(clip)
            } else {
                self.scrollRangeToVisible(mark.selection)
            }
        }
    }
}

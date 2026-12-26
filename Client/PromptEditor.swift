import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// The parent owns the placeholder and attachments. Use .id(sessionID) to give
/// each draft its own editor even when two conversations contain identical text.
struct PromptEditor: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var focusID: Int
    var onSend: () -> Void
    var onImages: ([Data]) -> Void
    var onFiles: ([URL]) -> Void
    var onQueue: (() -> Void)?
    var onReference: (() -> Void)?

    func makeNSView(context: Context) -> NSScrollView {
        let view = PromptTextView.makeScrollView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        (view.documentView as? PromptTextView)?.bind(self)
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: ()) {
        (view.documentView as? PromptTextView)?.detach()
    }
}

@MainActor
final class PromptTextView: NSTextView {
    private var editor: PromptEditor?
    private let draftUndo = UndoManager()
    private var replacingDraft = false
    private var lastText = ""
    private var awaitingLayout = false
    private var awaitingFocus = false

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
        view.font = .systemFont(ofSize: 14)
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

    func bind(_ next: PromptEditor) {
        let firstBinding = editor == nil
        if firstBinding || (editor?.onQueue == nil) != (next.onQueue == nil) {
            let action = next.onQueue == nil ? "回车发送" : "回车引导当前任务，Command 加回车排队"
            setAccessibilityHelp(action + "，Shift 或 Option 加回车换行。可以粘贴截图或拖入文件。")
        }
        if editor?.focusID != next.focusID { awaitingFocus = true }
        editor = next

        // SwiftUI also refreshes while streaming. Replacing identical text would
        // discard the selection and interrupt marked text from the input method.
        if lastText != next.text {
            replacingDraft = true
            if hasMarkedText() { unmarkText() }
            breakUndoCoalescing()
            string = next.text
            lastText = next.text
            draftUndo.removeAllActions()
            setSelectedRange(NSRange(location: string.utf16.count, length: 0))
            scrollRangeToVisible(selectedRange())
            replacingDraft = false
            scheduleLayout()
        } else if firstBinding || awaitingFocus {
            scheduleLayout()
        }
    }

    func detach() {
        editor = nil
        awaitingFocus = false
        draftUndo.removeAllActions()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            registerForDraggedTypes(acceptableDragTypes)
            scheduleLayout()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldWidth = frame.width
        super.setFrameSize(newSize)
        if oldWidth != newSize.width { scheduleLayout() }
    }

    private func scheduleLayout() {
        guard !awaitingLayout else { return }
        awaitingLayout = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.awaitingLayout = false
            guard let editor = self.editor else { return }
            if self.awaitingFocus, let window = self.window {
                self.awaitingFocus = false
                if window.firstResponder !== self { window.makeFirstResponder(self) }
            }
            guard let manager = self.layoutManager, let container = self.textContainer,
                container.size.width > 0
            else { return }
            manager.ensureLayout(for: container)
            // The trailing newline occupies its own insertion-point line.
            let bottom = max(manager.usedRect(for: container).maxY, manager.extraLineFragmentRect.maxY)
            let height = min(184, max(44, ceil(bottom)))
            if editor.height != height { editor.height = height }
        }
    }

    override func didChangeText() {
        super.didChangeText()
        publishEdit()
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        publishEdit()
    }

    private func publishEdit() {
        guard !replacingDraft, let editor, lastText != string else { return }
        lastText = string
        editor.text = lastText
        scheduleLayout()
    }

    override func keyDown(with event: NSEvent) {
        // Trigger only at a word boundary. Keep mail addresses, paste and IME input intact.
        if event.characters == "@", !hasMarkedText(), let open = editor?.onReference,
            event.modifierFlags.intersection([.command, .control]).isEmpty {
            let start = selectedRange().location
            let prefix = start > 0 && start <= (string as NSString).length
                ? (string as NSString).substring(with: NSRange(location: start - 1, length: 1)) : ""
            if start == 0 || prefix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || "，。！？（【".contains(prefix) {
                open()
                return
            }
        }
        // Let AppKit process the whole event during IME composition. The same
        // Return that confirms a Chinese candidate must never submit a turn.
        guard let editor, !hasMarkedText(), event.keyCode == 36 || event.keyCode == 76,
            !event.modifierFlags.contains(.control)
        else {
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
        if !receiveAttachments(from: .general) { super.paste(sender) }
    }

    override func readSelection(from pboard: NSPasteboard) -> Bool {
        receiveAttachments(from: pboard) || super.readSelection(from: pboard)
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
        if receiveAttachments(from: sender.draggingPasteboard) {
            window?.makeFirstResponder(self)
            cleanUpAfterDragOperation()
            return true
        }
        return super.performDragOperation(sender)
    }

    private func receiveAttachments(from board: NSPasteboard) -> Bool {
        guard let editor, board.availableType(from: Self.attachments) != nil else { return false }
        var files: [URL] = []
        var images: [Data] = []
        for item in board.pasteboardItems ?? [] {
            // A Finder item can also carry a preview. Prefer the file itself.
            if let raw = item.string(forType: .fileURL), let url = URL(string: raw), url.isFileURL {
                files.append(url)
                continue
            }
            for type in Self.imageTypes where item.types.contains(type) {
                if let data = item.data(forType: type), !data.isEmpty {
                    images.append(data)
                    break
                }
            }
        }
        if !files.isEmpty { editor.onFiles(files) }
        if !images.isEmpty { editor.onImages(images) }
        return !files.isEmpty || !images.isEmpty
    }
}

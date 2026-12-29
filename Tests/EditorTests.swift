#if EDITOR_TESTS
// Standalone AppKit/ImageIO checks. Run the swiftc command in docs/Editor.md.
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ value: @autoclosure () -> Bool, _ label: String, line: UInt = #line) throws {
    if !value() { throw CheckFailure("Line \(line)  \(label)") }
}

@MainActor
private final class Draft: ObservableObject {
    @Published var text = ""
    @Published var height: CGFloat = 44
    @Published var focusID = 0
    @Published var sessionID = UUID()
    var sent: [String] = []
    var images: [Data] = []
    var files: [URL] = []
    var focusChanges: [Bool] = []

    var input: PromptEditor {
        PromptEditor(
            text: .init(get: { self.text }, set: { self.text = $0 }),
            height: .init(get: { self.height }, set: { self.height = $0 }),
            focusID: focusID,
            onSend: { self.sent.append(self.text) },
            onImages: { self.images += $0 },
            onFiles: { self.files += $0 },
            onFocusChange: { self.focusChanges.append($0) }
        )
    }
}

private struct MockComposer: View {
    @ObservedObject var draft: Draft
    var body: some View {
        VStack {
            Spacer()
            draft.input.id(draft.sessionID).frame(height: draft.height)
        }.frame(width: 440, height: 248)
    }
}

private final class Drag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    @MainActor init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard }
    let draggingDestinationWindow: NSWindow? = nil
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingLocation = NSPoint(x: 5, y: 10)
    let draggedImageLocation = NSPoint.zero
    let draggedImage: NSImage? = nil
    let draggingSource: Any? = nil
    let draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?,
                                classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

@main
private struct EditorTests {
    @MainActor
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            try testInput()
            try testRepresentable()
            try testDraftPositions()
            try testComposedDraftRoundTrip()
            try testImages()
            print("Editor tests passed")
        } catch {
            FileHandle.standardError.write(Data("Editor tests failed  \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    @MainActor
    static func testInput() throws {
        try longDraftInput()
        let draft = Draft()
        let scroll = PromptTextView.makeScrollView()
        guard let view = scroll.documentView as? PromptTextView else { throw CheckFailure("No editor") }
        let window = NSWindow(contentRect: scroll.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scroll
        defer { view.detach() }
        func tick() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025)) }
        func enter(_ flags: NSEvent.ModifierFlags = [], keypad: Bool = false, repeatKey: Bool = false) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: repeatKey, keyCode: keypad ? 76 : 36
            )!
            view.keyDown(with: event)
        }
        func replace(_ text: String) {
            draft.text = text
            view.bind(draft.input)
            tick()
        }
        view.bind(draft.input)
        tick()
        try require(window.firstResponder === view && draft.height == 44, "initial focus and height")
        try require(draft.focusChanges == [true], "report the initial first responder once")
        window.makeFirstResponder(nil)
        view.bind(draft.input)
        tick()
        try require(window.firstResponder !== view, "a streaming update must not steal focus")
        try require(draft.focusChanges == [true, false], "focus border follows AppKit on blur")
        draft.focusID += 1
        view.bind(draft.input)
        view.bind(draft.input, covered: true)
        tick()
        try require(
            window.firstResponder !== view && !view.acceptsFirstResponder, "a covered draft cannot steal focus")
        view.bind(draft.input)
        tick()
        try require(window.firstResponder === view, "focus request")
        try require(draft.focusChanges == [true, false, true], "report focus after an explicit request")

        view.insertText("原文", replacementRange: view.selectedRange())
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: view.selectedRange())
        view.bind(draft.input)
        try require(view.hasMarkedText() && draft.text == "原文ni", "IME text survives a refresh")
        enter()
        try require(draft.sent.isEmpty, "IME candidate confirmation must not submit")
        replace("测试😸")
        enter(.shift)
        enter(.option)
        tick()
        try require(draft.sent.isEmpty && draft.text == "测试😸\n\n", "modified Return inserts line feeds")
        try require(draft.height > 44 && draft.height < 184, "terminal empty line affects height")
        enter()
        enter(keypad: true)
        enter(repeatKey: true)
        try require(draft.sent == [draft.text, draft.text], "Return, keypad Enter and repeats")
        var interactive = draft.input
        var queued = 0
        interactive.onQueue = { queued += 1 }
        view.bind(interactive)
        enter(.command)
        enter(.command, repeatKey: true)
        enter()
        try require(queued == 1 && draft.sent.count == 3, "Command-Return queues, Return steers")
        view.bind(draft.input)
        view.setSelectedRange(NSRange(location: 2, length: 2))
        view.bind(draft.input)
        try require(view.selectedRange() == NSRange(location: 2, length: 2), "selection survives updates")
        enter()
        try require(view.string == "测试😸\n\n" && view.selectedRange() == NSRange(location: 2, length: 2),
                    "a rejected send preserves the text and selection")

        // Don't let SwiftUI refresh the editor between Return and the next keystroke.
        interactive.onSend = { draft.text = "" }
        interactive.onQueue = { draft.text = "" }
        view.bind(interactive)
        enter()
        view.insertText("下一条", replacementRange: view.selectedRange())
        try require(draft.text == "下一条", "typing immediately after sending starts a fresh draft")
        enter(.command)
        try require(view.string.isEmpty && view.undoManager?.canUndo == false, "queue clears text and undo immediately")
        view.insertText("继续", replacementRange: view.selectedRange())
        try require(draft.text == "继续", "typing immediately after queueing cannot revive the queued message")

        let home = PromptEditor.HomeHandoff()
        home.follow(created: "new", selected: "other", queued: "new", retainedDraft: false)
        home.follow(created: "new", selected: "new", queued: "other", retainedDraft: false)
        try require(home.id == nil, "a selection change or unrelated submission cannot claim the home editor")
        var first = "从首页发送"
        var next = ""
        view.bind(
            PromptEditor(
                text: .init(
                    get: { home.id == nil ? first : next },
                    set: { text in
                        if home.id == nil { first = text } else { next = text }
                    }),
                height: .constant(44), focusID: draft.focusID,
                onSend: {
                    first = ""
                    home.follow(created: "new", selected: "new", queued: "new", retainedDraft: false)
                },
                onImages: { _ in }, onFiles: { _ in }, handoff: home
            ))
        enter()
        view.insertText("第二条", replacementRange: view.selectedRange())
        try require(home.id == "new" && first.isEmpty && next == "第二条", "fast follow-up belongs to the new chat")
        home.follow(created: "elsewhere", selected: "elsewhere", queued: "elsewhere", retainedDraft: false)
        try require(home.id == "new", "a stale home editor never retargets a second time")
        let rejected = PromptEditor.HomeHandoff()
        rejected.follow(created: "new", selected: "new", queued: nil, retainedDraft: true)
        try require(rejected.id == "new", "a transferred draft remains editable after validation fails")

        let button = PromptEditor.HomeHandoff()
        var afterClick = ""
        view.bind(
            PromptEditor(
                text: .init(get: { button.id == nil ? "点击发送" : afterClick }, set: { afterClick = $0 }),
                height: .constant(44), focusID: draft.focusID, onSend: {},
                onImages: { _ in }, onFiles: { _ in }, handoff: button
            ))
        button.follow(created: "click", selected: "click", queued: "click", retainedDraft: false)
        try require(view.string.isEmpty, "mouse send clears the native buffer before SwiftUI rebinds")
        view.insertText("接着写", replacementRange: view.selectedRange())
        try require(afterClick == "接着写", "mouse send cannot prepend the previous message to a quick reply")

        replace("草稿")
        view.insertText("一", replacementRange: view.selectedRange())
        tick()
        view.undoManager?.undo()
        try require(draft.text == "草稿", "local edit undo")
        view.undoManager?.redo()
        try require(draft.text == "草稿一", "local edit redo")
        replace("另一段话")
        try require(view.undoManager?.canUndo == false && view.undoManager?.canRedo == false, "draft isolation")
        // A keyboard fill followed by an accessibility press can share one AppKit event group.
        // Undo must keep the review text when removing only the quoted history.
        let command = "/review 文件"
        let expanded = "检查文件。"
        let quoted = expanded + "\n\n> 最近的问答"
        replace(command)
        let completion = PromptEditor.CompletionTarget()
        var input = draft.input
        input.completionTarget = completion
        view.bind(input)
        try require(completion.insert(expanded, replacing: command), "fill a template")
        try require(completion.insert(quoted, replacing: expanded), "append quoted history")
        try require(!completion.insert("旧草稿", replacing: command), "a stale result must not change the draft")
        tick()
        view.undoManager?.undo()
        try require(draft.text == expanded && view.string == expanded, "undo just the quoted history")
        view.undoManager?.undo()
        try require(draft.text == command && view.string == command, "undo the template separately")
        view.undoManager?.redo()
        view.undoManager?.redo()
        try require(draft.text == quoted && view.string == quoted, "redo both insertions")
        replace(String(repeating: "可滚动的多行输入\n", count: 80))
        try require(draft.height == 184 && view.frame.height > 184, "height cap and scrollable content")
        let longText = draft.text
        window.setContentSize(NSSize(width: 300, height: draft.height))
        tick()
        let expandedHeight = scroll.contentSize.height
        let selection = NSRange(location: longText.utf16.count - 30, length: 3)
        view.setSelectedRange(selection)
        view.scrollRangeToVisible(selection)
        var compact = draft.input
        compact.compact = true
        view.bind(compact)
        window.setContentSize(NSSize(width: 300, height: 64))
        tick()
        try require(
            scroll.contentSize.height < expandedHeight && view.selectedRange() == selection
                && view.string == longText && draft.text == longText, "folding keeps the long draft and selection")
        view.bind(draft.input)
        window.setContentSize(NSSize(width: 300, height: draft.height))
        tick()
        try require(
            scroll.contentSize.height == expandedHeight && view.selectedRange() == selection
                && draft.height == 184 && view.string == longText && draft.text == longText,
            "unfolding restores the viewport without changing the selection or text")
        replace(String(repeating: "代码", count: 18))
        let wide = draft.height
        window.setContentSize(NSSize(width: 110, height: 44))
        tick()
        try require(draft.height > wide, "width changes reflow the editor")
        replace("")
        try require(draft.height == 44, "empty draft after a long input")

        // Private pasteboard, never read from or alter the user's clipboard.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let code = "let 你好 = \"--hello\"\nfoo()"
        board.setString(code, forType: .string)
        try require(view.readSelection(from: board) && draft.text == code, "plain code paste")
        let image = try fixture(.png, width: 12, height: 8)
        let item = NSPasteboardItem()
        item.setData(image, forType: .png)
        item.setData(Data([0xA0]), forType: .tiff)
        let url = URL(fileURLWithPath: "/tmp/文件 有 空格.swift")
        let file = NSPasteboardItem()
        file.setString(url.absoluteString, forType: .fileURL)
        file.setData(image, forType: .png)
        board.clearContents()
        try require(board.writeObjects([file, item]), "pasteboard setup")
        try require(view.readSelection(from: board), "attachment paste")
        try require(draft.images == [image] && draft.files == [url], "use one representation per item")
        try require(draft.text == code && view.string == code, "attachment paste preserves text")
        let drag = Drag(board)
        try require(view.registeredDraggedTypes.contains(.fileURL) && view.registeredDraggedTypes.contains(.png),
                    "attachment drag registration")
        try require(view.draggingEntered(drag) == .copy, "copy on drop")
        try require(view.prepareForDragOperation(drag), "accept preparation")
        try require(view.performDragOperation(drag), "drop accepted")
        try require(draft.images == [image, image] && draft.files == [url, url] && draft.text == code,
                    "drop delivered exactly once")
        try mixedAttachments(view, draft: draft, image: image)
        try checkCancelledDrop(view)
        print("Input, IME, focus, selection, undo, sizing, paste and drop passed")
    }

    @MainActor
    private static func longDraftInput() throws {
        let draft = Draft()
        let scroll = PromptTextView.makeScrollView()
        guard let view = scroll.documentView as? PromptTextView else { throw CheckFailure("No editor") }
        let window = NSWindow(contentRect: scroll.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scroll
        let board = NSPasteboard.withUniqueName()
        defer {
            view.detach()
            board.releaseGlobally()
        }
        func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04)) }
        var writes = 0
        var references = 0
        let input = PromptEditor(
            text: Binding(
                get: { draft.text },
                set: { value in
                    writes += 1
                    draft.text = value
                }),
            height: draft.input.$height, focusID: 0, onSend: {}, onImages: { _ in }, onFiles: { _ in },
            onReference: { references += 1 })
        draft.text = "\u{00E9}"
        view.bind(input)
        draft.text = "e\u{0301}"
        view.bind(input)
        try require(
            view.string.utf8.elementsEqual(draft.text.utf8) && view.selectedRange().location == 2,
            "canonical equality must not leave the editor using different UTF-16 offsets")
        view.insertText("\u{00E9}", replacementRange: NSRange(location: 0, length: 2))
        try require(draft.text.utf8.elementsEqual("\u{00E9}".utf8), "native changes preserve the exact buffer")
        draft.text = ""
        view.bind(input)
        settle()
        let pasted = String(repeating: "带中文、emoji 👩‍💻 和代码 foo(a, b)\n", count: 2_048)
        board.setString(pasted, forType: .string)
        try require(view.readSelection(from: board), "large plain-text paste")
        settle()
        try require(
            draft.height == 184 && draft.text == pasted && view.layoutManager?.allowsNonContiguousLayout == true,
            "measuring a large paste keeps its full text in a scrollable editor")
        let end = NSRange(location: pasted.utf16.count, length: 0)
        view.setSelectedRange(end)
        func typeAt(repeating: Bool = false) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .shift, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "@",
                charactersIgnoringModifiers: "2", isARepeat: repeating, keyCode: 19)!
            view.keyDown(with: event)
        }
        typeAt()
        try require(references == 1 && draft.text == pasted, "the final newline is an @ reference boundary")
        typeAt(repeating: true)
        try require(references == 1 && draft.text == pasted, "holding @ opens a single reference picker")
        writes = 0
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: end)
        for _ in 0..<40 { view.bind(input) }
        try require(
            view.hasMarkedText() && writes == 1 && view.markedRange().location == end.location,
            "a long draft publishes each marked edit once and survives streaming rebinds")
        view.insertText("你", replacementRange: view.markedRange())
        settle()
        try require(draft.text == pasted + "你" && !view.hasMarkedText(), "candidate replaces just the marked range")
        view.breakUndoCoalescing()
        view.insertText("短句", replacementRange: NSRange(location: 0, length: view.string.utf16.count))
        settle()
        try require(draft.height == 44 && draft.text == "短句", "replacing the whole draft shrinks the editor")
        view.undoManager?.undo()
        settle()
        try require(draft.height == 184 && draft.text == pasted + "你", "undo restores long text and height")
        view.undoManager?.redo()
        settle()
        try require(draft.height == 44 && draft.text == "短句", "redo restores the short draft")
        view.setSelectedRange(NSRange(location: 0, length: 1))
        typeAt()
        // The active input method controls replacement. Only the picker is under our control.
        try require(references == 1, "typing @ over a selection at the start must not open references")
    }

    @MainActor
    private static func mixedAttachments(_ view: PromptTextView, draft: Draft, image: Data) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        let inside = project.appendingPathComponent("inside", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: inside, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func item(_ url: URL? = nil) -> NSPasteboardItem {
            let value = NSPasteboardItem()
            if let url { value.setString(url.absoluteString, forType: .fileURL) }
            value.setData(image, forType: .png)
            value.setString("附件的替代文字", forType: .string)
            return value
        }
        func text(_ string: String) -> NSPasteboardItem {
            let value = NSPasteboardItem()
            value.setString(string, forType: .string)
            return value
        }
        var editor = draft.input
        editor.projectPath = project.resolvingSymlinksInPath().path
        var switched = false
        var events: [String] = []
        editor.onImages = { images in
            if !switched { events += images.map { _ in "image" } }
        }
        editor.onFiles = { files in
            for url in files where !switched {
                events.append(url.lastPathComponent)
                if url.lastPathComponent == "outside" { switched = true }
            }
        }
        draft.text = "前😸后"
        view.bind(editor)
        view.setSelectedRange(NSRange(location: 1, length: 2))
        try require(board.writeObjects([item(inside), text("第一段"), item(), text("第二段")]), "mixed text setup")
        try require(view.readSelection(from: board), "mixed text and attachment paste")
        try require(
            events == ["inside", "image"] && draft.text == "前第一段\n第二段后" && view.string == draft.text,
            "only independent text items replace the selected UTF-16 range, in pasteboard order")
        events.removeAll()
        board.clearContents()
        draft.text = ""
        view.bind(editor)
        try require(
            board.writeObjects([
                item(outside), item(), item(inside), text("拖入说明"), item(root.appendingPathComponent("note.txt")),
                item(),
            ]), "mixed pasteboard setup")
        try require(view.performDragOperation(Drag(board)), "mixed drop accepted")
        try require(draft.text == "拖入说明" && view.string == draft.text, "drop keeps independent text exactly once")
        try require(
            events == ["image", "inside", "note.txt", "image", "outside"],
            "keep pasteboard order and in-project references before switching projects")
    }

    @MainActor
    static func testRepresentable() throws {
        let draft = Draft()
        let host = NSHostingView(rootView: MockComposer(draft: draft))
        let frame = NSRect(x: 0, y: 0, width: 440, height: 248)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func find(_ node: NSView) -> PromptTextView? {
            if let text = node as? PromptTextView { return text }
            for child in node.subviews {
                if let text = find(child) { return text }
            }
            return nil
        }
        func settle() {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.075))
            host.layoutSubtreeIfNeeded()
        }
        settle()
        guard let original = find(host) else { throw CheckFailure("Missing SwiftUI document view") }
        draft.text = String(repeating: "多行输入\n", count: 25)
        settle()
        settle()
        try require(original.enclosingScrollView?.frame.height == 184 && original.string == draft.text,
                    "SwiftUI binds external text and resizes")
        draft.text = "同一份草稿"
        settle()
        original.insertText("！", replacementRange: original.selectedRange())
        settle()
        try require(draft.text == "同一份草稿！" && original.undoManager?.canUndo == true, "SwiftUI receives text")
        draft.sessionID = UUID()
        settle()
        guard let next = find(host) else { throw CheckFailure("Missing editor after SwiftUI session switch") }
        try require(next !== original && next.string == draft.text && next.undoManager?.canUndo == false,
                    "equal drafts in different sessions have separate undo stacks")
        print("SwiftUI binding, layout and session identity passed")
    }

    @MainActor
    private static func testDraftPositions() throws {
        let owner = Draft()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 184),
            styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
        func open(_ session: String?, _ text: String, workspace: Draft? = nil) throws -> PromptTextView {
            let draft = Draft()
            draft.text = text
            var input = draft.input
            input.position = (workspace ?? owner, session)
            let scroll = PromptTextView.makeScrollView()
            guard let view = scroll.documentView as? PromptTextView else { throw CheckFailure("Missing editor") }
            // SwiftUI can mount the replacement before calling dismantle on the outgoing view.
            view.bind(input)
            window.contentView = scroll
            return view
        }

        let text = "甲😺乙\n" + String(repeating: "同样的多行草稿\n", count: 100)
        let end = NSRange(location: text.utf16.count, length: 0)
        let selection = NSRange(location: 1, length: 2)
        let caret = NSRange(location: 3, length: 0)
        let first = try open("a", text)
        settle()
        first.setSelectedRange(selection)
        guard let scroll = first.enclosingScrollView else { throw CheckFailure("Missing draft scroll view") }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
        scroll.reflectScrolledClipView(scroll.contentView)
        let top = scroll.contentView.bounds.minY
        try require(top > 0, "the reader has scrolled away from the selection")
        let second = try open("b", text)
        try require(second.selectedRange() == end, "identical drafts do not share a cursor")
        second.setSelectedRange(caret)
        let quick = try open("a", text)
        try require(quick.selectedRange() == selection, "restore a selection before the next keystroke")
        let again = try open("b", text)
        try require(again.selectedRange() == caret, "preserve the second conversation's insertion point")
        first.detach()
        second.detach()
        quick.detach()
        let restored = try open("a", text)
        settle()
        guard let clip = restored.enclosingScrollView?.contentView else { throw CheckFailure("Missing restored clip") }
        try require(
            restored.selectedRange() == selection && abs(clip.bounds.minY - top) < 2,
            "rapid switches preserve an independently scrolled reading position")
        restored.detach()
        let other = try open("a", text, workspace: Draft())
        try require(other.selectedRange() == end, "workspace isolation for matching conversation IDs")
        other.detach()
        let changed = try open("a", "另" + String(text.dropFirst()))
        try require(changed.selectedRange() == end, "an external edit with the same length invalidates the selection")
        changed.detach()
        let home = try open(nil, "Café")
        home.setSelectedRange(caret)
        home.detach()
        let homeAgain = try open(nil, "Café")
        try require(homeAgain.selectedRange() == caret, "the home draft has its own position")
        homeAgain.detach()
        let normalized = try open(nil, "Cafe\u{301}")
        try require(
            normalized.selectedRange() == NSRange(location: 5, length: 0),
            "home drafts with different UTF-16 boundaries cannot reuse a range")
        normalized.detach()
    }

    private static func fixture(_ type: UTType, width: Int, height: Int, alpha: Bool = false,
                                noise: Bool = false, orientation: Int = 1) throws -> Data {
        let bitmap = alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast
        let flags = CGBitmapInfo.byteOrder32Big.rawValue | bitmap.rawValue
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: flags),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else {
            throw CheckFailure("Cannot build fixture")
        }
        var seed: UInt32 = 345
        for i in stride(from: 0, to: width * height * 4, by: 4) {
            if noise {
                seed ^= seed << 13
                seed ^= seed >> 17
                seed ^= seed << 5
            }
            let a: UInt8 = alpha && i < width * height ? 128 : 255
            for channel in 0..<3 {
                let raw = UInt8(truncatingIfNeeded: seed >> (8 * channel))
                pixels[i + channel] = UInt8(UInt16(raw) * UInt16(a) / 255)
            }
            pixels[i + 3] = a
        }
        let bytes = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil) else {
            throw CheckFailure("Could not create \(type.identifier)")
        }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CheckFailure("Cannot finish fixture") }
        return bytes as Data
    }

    private static func testImages() throws {
        func decoded(_ payload: (data: Data, ext: String)) throws -> CGImage {
            guard let source = CGImageSourceCreateWithData(payload.data as CFData, nil),
                  let identifier = CGImageSourceGetType(source),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw CheckFailure("Could not decode output")
            }
            let type = UTType(identifier as String)
            try require(payload.ext == "jpg" ? type == .jpeg : payload.ext == "png" && type == .png,
                        "extension matches MIME type")
            try require(max(image.width, image.height) <= 2_000 && payload.data.count <= 5_000_000,
                        "attachment dimensions and budget")
            return image
        }
        for type: UTType in [.png, .jpeg] {
            let input = try fixture(type, width: 160, height: 96, alpha: type == .png)
            let output = try ImagePayload.prepare(input)
            try require(output.data == input, "already compatible \(type.identifier) is lossless")
            _ = try decoded(output)
        }
        for type: UTType in [.tiff, .heic] {
            let input = try fixture(type, width: 2700, height: 1350)
            let image = try decoded(ImagePayload.prepare(input))
            try require(image.width == 2000 && image.height == 1000, "\(type.identifier) scaling")
        }
        let url = URL(fileURLWithPath: "/tmp/preview.jpg")
        let standard = AttachmentThumbnail.Request(url: url, small: true, scale: 1)
        let retina = AttachmentThumbnail.Request(url: url, small: true, scale: 2)
        let transcript = AttachmentThumbnail.Request(url: url, small: false, scale: 2)
        try require(
            standard != retina && standard.edge == 74 && retina.edge == 148 && transcript.edge == 580,
            "the same attachment resamples when changing display scale or presentation")
        let turned = try fixture(.jpeg, width: 192, height: 128, orientation: 6)
        guard let source = CGImageSourceCreateWithData(turned as CFData, nil),
            let preview = AttachmentThumbnail.sample(source, edge: 96)
        else {
            throw CheckFailure("Missing attachment preview")
        }
        try require(preview.width == 64 && preview.height == 96, "draft thumbnail downsampling and EXIF rotation")
        let upright = try decoded(ImagePayload.prepare(turned))
        try require(upright.width == 128 && upright.height == 192, "JPEG EXIF orientation")
        for transparent in [false, true] {
            try autoreleasepool {
                let input = try fixture(.png, width: 1610, height: 1300, alpha: transparent, noise: true)
                try require(input.count > 5_000_000, "oversized fixture")
                let output = try ImagePayload.prepare(input)
                let image = try decoded(output)
                if transparent {
                    try require(output.ext == "png" && [.last, .first, .premultipliedLast, .premultipliedFirst].contains(image.alphaInfo),
                                "large transparent images retain alpha")
                } else {
                    try require(output.ext == "jpg" && image.width == 1610, "opaque images keep the original dimensions")
                }
            }
        }
        for invalid in [Data(), Data("Not an image".utf8), turned.prefix(64)] {
            do {
                _ = try ImagePayload.prepare(invalid)
                throw CheckFailure("Invalid data was accepted")
            } catch is ImagePayload.Failure {}
        }
        print("PNG, JPEG, TIFF, HEIC, size, alpha, rotation and invalid input passed")
    }
}

private extension EditorTests {
    @MainActor
    static func testComposedDraftRoundTrip() throws {
        let workspace = Draft(), a = Draft(), b = Draft()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 90),
                              styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        var queued: [String] = []
        func input(_ draft: Draft) -> PromptEditor {
            var value = draft.input
            value.position = (workspace, draft.sessionID.uuidString)
            value.onQueue = { queued.append(draft.text) }
            return value
        }
        func open(_ draft: Draft) throws -> PromptTextView {
            let scroll = PromptTextView.makeScrollView()
            guard let view = scroll.documentView as? PromptTextView else { throw CheckFailure("Missing editor") }
            window.contentView = scroll
            view.bind(input(draft))
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            return view
        }
        @discardableResult
        func enter(_ view: PromptTextView, _ flags: NSEvent.ModifierFlags, keypad: Bool = false) -> NSEvent {
            let key = keypad ? "\u{3}" : "\r"
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: keypad ? 76 : 36)!
            view.keyDown(with: event)
            return event
        }

        let emoji = "👩🏽‍💻", prefix = "甲" + emoji, suffix = "🇨🇳尾"
        let converted = prefix + "里" + suffix
        a.text = prefix + "旧字" + suffix
        let original = try open(a)
        let target = NSRange(location: prefix.utf16.count, length: 2)
        original.setSelectedRange(target)
        // Same UTF-16 length throughout pre-edit. A length-only cache loses the second spelling.
        for spelling in ["ni", "li"] {
            original.setMarkedText(spelling, selectedRange: NSRange(location: 2, length: 0), replacementRange: target)
            original.bind(input(a))
            try require(original.hasMarkedText() && original.markedRange() == target
                && a.text == prefix + spelling + suffix && original.string == a.text,
                "streaming refresh keeps \(spelling) between composed emoji")
        }
        original.insertText("里", replacementRange: original.markedRange())
        try require(!original.hasMarkedText() && a.text == converted && original.string == converted,
                    "commit replaces the marked span only")
        let selection = NSRange(location: 1, length: emoji.utf16.count)
        original.setSelectedRange(selection)
        original.detach()

        b.text = converted
        let other = try open(b)
        let caret = NSRange(location: (prefix + "里🇨🇳").utf16.count, length: 0)
        other.setSelectedRange(caret)
        other.detach()
        let view = try open(a)
        try require(view.selectedRange() == selection, "restore the full skin-tone ZWJ sequence")
        guard let undo = view.undoManager else { throw CheckFailure("Missing draft undo manager") }
        func step(_ expected: String, _ operation: String) throws {
            // End each typing group and let AppKit close the event before the next user action.
            view.breakUndoCoalescing()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            view.bind(input(a))
            try require(view.string.utf16.elementsEqual(expected.utf16) && a.text.utf16.elementsEqual(expected.utf16)
                && b.text == converted && a.sent.isEmpty && queued.isEmpty, operation)
        }
        let one = "甲\n里" + suffix, two = "甲\n\n里" + suffix, short = "改👨‍👩‍👧‍👦"
        enter(view, .shift)
        try step(one, "Shift-Return replaces the selected emoji without splitting it")
        enter(view, [.option, .numericPad], keypad: true)
        try step(two, "Option-Enter adds exactly one newline")
        view.selectAll(nil)
        view.insertText(short, replacementRange: view.selectedRange())
        try step(short, "replace all with a family emoji")
        for expected in [two, one, converted] {
            undo.undo()
            try step(expected, "undo to \(expected.debugDescription)")
        }
        for expected in [one, two, short] {
            undo.redo()
            try step(expected, "redo to \(expected.debugDescription)")
        }
        view.detach()

        let returned = try open(b)
        defer { returned.detach() }
        try require(returned.selectedRange() == caret, "second tab restores its own caret after the flag")
        returned.insertText("续", replacementRange: returned.selectedRange())
        let continued = prefix + "里🇨🇳续尾"
        try require(b.text == continued && a.text == short, "typing after switching tabs edits only the restored draft")
        enter(returned, [.command, .numericPad], keypad: true)
        try require(queued == [continued], "unmarked Command-Enter reaches the queue")
        returned.setMarkedText("hao", selectedRange: NSRange(location: 3, length: 0),
                               replacementRange: returned.selectedRange())
        try require(returned.hasMarkedText(), "establish a new candidate before the queue shortcut")
        let confirming = enter(returned, [.command, .numericPad], keypad: true)
        try require(queued == [continued] && b.sent.isEmpty && a.text == short,
                    "the same shortcut during composition must neither queue nor send")
        if returned.hasMarkedText() { returned.unmarkText() }
        returned.keyDown(with: confirming)
        try require(queued == [continued] && b.sent.isEmpty, "redispatched IME confirmation cannot enqueue")
        let committed = b.text
        enter(returned, [.command, .numericPad], keypad: true)
        try require(queued == [continued, committed] && b.sent.isEmpty, "a distinct next shortcut must still work")

        // Let the implementation delimit typing and paste, without forcing breakUndoCoalescing in the test.
        b.text = "起"
        returned.bind(input(b))
        guard let undoB = returned.undoManager else { throw CheckFailure("Missing second undo manager") }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try require(board.setString("乙", forType: .string), "prepare isolated text paste")
        func settle(_ expected: String) throws {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
            try require(returned.string == expected && b.text == expected && a.text == short,
                        "separate typing and clipboard undo groups")
        }
        returned.insertText("甲", replacementRange: returned.selectedRange())
        try settle("起甲")
        try require(returned.readSelection(from: board), "paste into the second draft")
        try settle("起甲乙")
        returned.insertText("丙", replacementRange: returned.selectedRange())
        try settle("起甲乙丙")
        for expected in ["起甲乙", "起甲", "起"] {
            undoB.undo()
            try settle(expected)
        }
        for expected in ["起甲", "起甲乙", "起甲乙丙"] {
            undoB.redo()
            try settle(expected)
        }
    }
}

extension EditorTests {
    @MainActor
    private static func checkCancelledDrop(_ view: PromptTextView) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let draft = Draft()
        draft.text = "保留这段话"
        let first = try fixture(.png, width: 8, height: 6)
        let second = try fixture(.png, width: 6, height: 8)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("同名 \(UUID()).png")
        func item(_ data: Data, file: URL? = nil) -> NSPasteboardItem {
            let value = NSPasteboardItem()
            if let file { value.setString(file.absoluteString, forType: .fileURL) }
            value.setData(data, forType: .png)
            value.setData(Data([1]), forType: .tiff)
            value.setString("替代文字", forType: .string)
            return value
        }
        try require(board.writeObjects([item(first), item(second), item(first, file: url), item(second)]),
                    "multiple image representations")
        var editor = draft.input
        enum Delivery: Equatable {
            case file(URL)
            case image(Data)
        }
        var delivered: [Delivery] = []
        editor.onFiles = { delivered += $0.map(Delivery.file) }
        editor.onImages = { delivered += $0.map(Delivery.image) }
        view.bind(editor)
        let cancelled = Drag(board)
        try require(view.draggingEntered(cancelled) == .copy, "drag can be cancelled before delivery")
        view.draggingExited(cancelled)
        try require(delivered.isEmpty && draft.text == "保留这段话", "hovering cannot reserve attachment slots")
        let retry = Drag(board)
        try require(view.draggingEntered(retry) == .copy && view.prepareForDragOperation(retry), "retry drag")
        try require(view.performDragOperation(retry), "drop after cancellation")
        try require(delivered == [.image(first), .image(second), .file(url), .image(second)],
                    "preserve order, keep intentional repeats and ignore Finder previews")
        try require(draft.text == "保留这段话" && draft.sent.isEmpty, "drop does not send or insert alternative text")
    }
}
#endif

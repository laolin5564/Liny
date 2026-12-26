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

    var input: PromptEditor {
        PromptEditor(
            text: .init(get: { self.text }, set: { self.text = $0 }),
            height: .init(get: { self.height }, set: { self.height = $0 }),
            focusID: focusID,
            onSend: { self.sent.append(self.text) },
            onImages: { self.images += $0 },
            onFiles: { self.files += $0 }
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
            try testImages()
            print("Editor tests passed")
        } catch {
            FileHandle.standardError.write(Data("Editor tests failed  \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    @MainActor
    static func testInput() throws {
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
        window.makeFirstResponder(nil)
        view.bind(draft.input)
        tick()
        try require(window.firstResponder !== view, "a streaming update must not steal focus")
        draft.focusID += 1
        view.bind(draft.input)
        tick()
        try require(window.firstResponder === view, "focus request")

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

        replace("草稿")
        view.insertText("一", replacementRange: view.selectedRange())
        tick()
        view.undoManager?.undo()
        try require(draft.text == "草稿", "local edit undo")
        view.undoManager?.redo()
        try require(draft.text == "草稿一", "local edit redo")
        replace("另一段话")
        try require(view.undoManager?.canUndo == false && view.undoManager?.canRedo == false, "draft isolation")
        replace(String(repeating: "可滚动的多行输入\n", count: 80))
        try require(draft.height == 184 && view.frame.height > 184, "height cap and scrollable content")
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
        print("Input, IME, focus, selection, undo, sizing, paste and drop passed")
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
        let turned = try fixture(.jpeg, width: 192, height: 128, orientation: 6)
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
#endif

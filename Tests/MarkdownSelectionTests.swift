import AppKit
import SwiftUI

@main @MainActor
private enum MarkdownSelectionTests {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            do {
                try await run()
                print("Markdown selection tests passed")
                exit(EXIT_SUCCESS)
            } catch {
                print("Markdown selection failed  \(error)")
                exit(EXIT_FAILURE)
            }
        }
        app.run()
    }

    private struct Failure: Error { let message: String }

    private static func run() async throws {
        let wrapped = String(repeating: "文字自动折行", count: 8)
        let message = """
            ## 示例标题

            从这里**开始**，包含 `sample.txt`。
            同段第二行。

            - 第一项含 `code`
            - 第二项
            - \(wrapped)折行末尾

            > 引用中有换行<br>下一行🙂。

            | 名称 | 状态 |
            | --- | --- |
            | 样本 | 通过 |

            ```swift
            print(42)
            ```

            到这里结束。
            """
        func replies(_ text: String, streaming: Bool) -> some View {
            VStack(alignment: .leading) {
                MessageMarkdown(text: text, streaming: streaming)
                MessageMarkdown(text: "下一条回复")
            }.frame(width: 470)
        }
        let host = NSHostingView(rootView: replies(message, streaming: true))
        let frame = NSRect(x: 15, y: 15, width: 600, height: 630)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.alphaValue = 0.02
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
        let texts = views(host).compactMap { $0 as? NSTextView }
        // Aim just inside the leading edge of a Chinese glyph, irrespective of font or display scale.
        func point(_ needle: String) throws -> (NSTextView, NSPoint) {
            guard let view = texts.first(where: { $0.string.contains(needle) && !$0.isHiddenOrHasHiddenAncestor }),
                let layout = view.layoutManager, let container = view.textContainer
            else { throw Failure(message: "Missing text \(needle)") }
            let index = (view.string as NSString).range(of: needle).location
            let glyph = layout.glyphIndexForCharacter(at: index)
            let box = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            let origin = view.textContainerOrigin
            let local = NSPoint(x: origin.x + box.minX + 1, y: origin.y + box.midY)
            return (view, view.convert(local, to: nil))
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func copied(_ view: NSTextView) throws -> String {
            board.clearContents()
            guard view.writeSelection(to: board, types: view.writablePasteboardTypes),
                  let value = board.string(forType: .string)
            else { throw Failure(message: "No plain text on private pasteboard") }
            return value
        }
        func drag(_ from: String, _ to: String, startOffset: CGFloat = 0, endOffset: CGFloat = 0) throws -> String {
            let (view, origin) = try point(from)
            var start = origin
            var (_, end) = try point(to)
            start.x += startOffset
            end.x += endOffset
            func event(_ type: NSEvent.EventType, _ p: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: p, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            }
            // AppKit consumes these events synchronously inside mouseDown.
            NSApp.postEvent(event(.leftMouseUp, end), atStart: true)
            NSApp.postEvent(event(.leftMouseDragged, end), atStart: true)
            window.sendEvent(event(.leftMouseDown, start))
            let copyItem = NSMenuItem(title: "复制", action: #selector(NSTextView.copy(_:)), keyEquivalent: "c")
            guard window.firstResponder === view, view.validateMenuItem(copyItem) else {
                throw Failure(message: "Copy disabled after dragging from \(from)")
            }
            return try copied(view)
        }

        func checkCopy(_ actual: String, _ expected: String) throws {
            guard actual == expected else { throw Failure(message: "Expected \(expected), got \(actual)") }
        }
        try checkCopy(try drag("开始", "，包含"), "开始")
        let (_, firstLine) = try point("文字自动折行")
        let (_, lastLine) = try point("折行末尾")
        guard firstLine.y > lastLine.y else { throw Failure(message: "Fixture did not wrap") }
        try checkCopy(try drag("文字自动折行", "折行末尾"), wrapped)
        let forward = try drag("这里开始", "结束。")
        guard forward.hasPrefix("这里开始，包含 sample.txt。\n同段第二行。\n"),
            forward.hasSuffix("\n到这里"), forward.contains("第一项含 code\n"),
            forward.contains("第二项\n"), forward.contains("引用中有换行\n下一行🙂。"), forward.contains("print(42)"),
            forward.range(of: #"名称\s+状态\s+样本\s+通过"#, options: .regularExpression) != nil
        else { throw Failure(message: "Forward selection \(forward)") }
        let reverse = try drag("结束。", "这里开始")
        guard reverse == forward else { throw Failure(message: "Reverse selection \(reverse)") }
        let (view, _) = try point("结束。")
        host.rootView = replies(message + "追加内容", streaming: false)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        try checkCopy(try copied(view), reverse)
        guard window.firstResponder?.tryToPerform(#selector(NSTextView.selectAll(_:)), with: nil) == true
        else { throw Failure(message: "Select All unavailable") }
        let all = try copied(view)
        guard all.hasPrefix("示例标题\n"), all.contains("从" + forward + "结束。"),
            all.hasSuffix("结束。追加内容"), !all.contains("下一条回复")
        else { throw Failure(message: "Select all \(all)") }

        // Start at the end of a block. Only the *next* block contains selected characters.
        let (title, _) = try point("示例标题")
        let afterTitle = try drag("示例标题", "开始", startOffset: title.bounds.width - 2)
        try checkCopy(afterTitle, "从这里")
        try checkCopy(try drag("示例标题", "结束。", endOffset: 360), all)

    }
}

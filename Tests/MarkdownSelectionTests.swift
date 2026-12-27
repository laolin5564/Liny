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

    private static func checkStreamingParser() throws {
        let stream = MDParser.Stream()
        func check(_ text: String) throws {
            let expected = MDParser.parse(text)
            guard stream.update(text) == expected, stream.current(text) == expected else {
                throw Failure(message: "Streaming parse diverged at \(text.debugDescription)")
            }
        }
        // Deliver one scalar at a time, including a CR and LF in separate frames.
        let cases = [
            "中文  的尾部\t会继续🙂e\u{301}  \r\n第二行  内容\n\n结束",
            "前言\n\n标题|表头\n---|---\n一|二\n文字|另一列\n换行",
            "普通文字\n\n~~~swift\nprint(42)\n~~~\n紧随其后的**强调**和[链接](https://example.org)",
            "# 标题\r\n\r\n段落🙂e\u{301}\n\n- 项目\n\n  ~~~swift\n  a()\r\n\tb()\n  ~~~\n\n结束",
            "前文\n| A | B |\n|---|---:|\n| 一 | 二 |\n空行\n| a | b |\n|-|xx\n\n尾段",
            "> 引文\n> 1. A\n>    - B\n\n- [ ] 第一项\n  ~~~py\n  x = 1\n  ~~~\n- 下一项\n\n---",
            "说明\n~~~~md\n~~\n~~~\n~~~~文字\n~~\n~~~~\n\n    缩进\n    代码\n\n末行",
            "说明\n```swift\nlet s = \"👩‍💻\"\n```x\n```\n尾部",
        ]
        for item in cases {
            var prefix = ""
            try check(prefix)
            for scalar in item.unicodeScalars {
                prefix.unicodeScalars.append(scalar)
                try check(prefix)
            }
        }

        let history = String(repeating: "## 内容\n\n说明\n\n", count: 64)
        let body = history + "~~~swift\n" + String(repeating: "value()\n", count: 128)
        try check(body + "pri")
        guard stream.retainedByteCount == body.utf8.count else {
            throw Failure(message: "An open fence should only revisit its last line")
        }
        try check(body + "print(42)\n~~")
        let closed = body + "print(42)\n~~~\n"
        try check(closed + "第")
        guard stream.retainedByteCount == closed.utf8.count else {
            throw Failure(message: "A terminated fence should not be reparsed while the next line grows")
        }
        try check(body + "print(42)\n~~~\n\n结尾\n\n下一段")
        guard stream.retainedByteCount >= history.utf8.count else {
            throw Failure(message: "Streaming prose should reuse completed blocks")
        }
        try check("内容改写\n\n~~~\n\u{E9}")
        let decomposed = "内容改写\n\n~~~\ne\u{301}"
        guard stream.current(decomposed) == nil else {
            throw Failure(message: "An offset-changing correction reused the original bytes")
        }
        try check(decomposed)
        guard case .code(_, let exact) = stream.current(decomposed)?.last,
            exact.utf8.elementsEqual("e\u{301}".utf8),
            MDParser.parse(decomposed) != MDParser.parse("内容改写\n\n~~~\n\u{e9}"),
            MessageMarkdown(text: decomposed) != MessageMarkdown(text: "内容改写\n\n~~~\n\u{e9}")
        else { throw Failure(message: "A canonical-equivalent rewrite changed the code bytes") }
        stream.reset()
        guard stream.current(decomposed) == nil, stream.retainedByteCount == 0 else {
            throw Failure(message: "The completed reply retained the rolling prefix")
        }
    }

    private static func checkInlineLinks() throws {
        // Skip occupied runs without shifting later links past emoji or prose delimiters.
        let text = MDInline.parse(
            "🙂 (HTTPS://example.org/Foo_(bar)). `https://code.test` "
                + "[https://label.test](https://target.test) 👩‍💻 [http://[::1]]。"
        )
        let links = text.runs.compactMap { run -> String? in
            guard run.link != nil else { return nil }
            return String(text[run.range].characters)
        }
        guard links == ["HTTPS://example.org/Foo_(bar)", "https://label.test", "http://[::1]"],
            text.runs.contains(where: { $0.link?.host == "target.test" })
        else { throw Failure(message: "Link boundaries or explicit destination changed: \(links)") }
    }

    private static func run() async throws {
        try checkStreamingParser()
        try checkInlineLinks()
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
                MessageMarkdown(text: text, streaming: streaming).equatable()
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

        // Moving the caret must release peer ranges before a new local copy.
        guard
            let arrow = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.function],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\u{F703}",
                charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124
            )
        else { throw Failure(message: "Missing right arrow event") }
        view.keyDown(with: arrow)
        view.setSelectedRange((view.string as NSString).range(of: "结束"))
        try checkCopy(try copied(view), "结束")

        // Start at the end of a block. Only the *next* block contains selected characters.
        let (title, _) = try point("示例标题")
        let afterTitle = try drag("示例标题", "开始", startOffset: title.bounds.width - 2)
        try checkCopy(afterTitle, "从这里")
        try checkCopy(try drag("示例标题", "结束。", endOffset: 360), all)

        let table = MDTable(
            alignments: [.leading, .center, .trailing],
            rows: [["**名称**", "数量", "备注"], ["样本🙂", "", "甲<br>乙"], ["\"B\"", "12", ""]])
        let tabular = "名称\t数量\t备注\n样本🙂\t\t\"甲\n乙\"\n\"\"\"B\"\"\"\t12\t"
        guard MDClipboard.copy(table.tabSeparatedText, table: true, to: board),
            board.string(forType: .string) == tabular, board.string(forType: .tabularText) == tabular
        else { throw Failure(message: "Table copy lost formatting or shifted columns") }

        let code = "\tlet name = \"🙂\"\n\n" + String(repeating: "x", count: 140)
        guard MDClipboard.copy(code, to: board), board.string(forType: .string) == code,
            board.types?.contains(.tabularText) != true
        else { throw Failure(message: "Code copy changed the original text") }

        let prose = "保留这段选区😺"
        window.makeFirstResponder(nil)
        host.rootView = replies(prose, streaming: true)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        guard let paragraph = views(host).compactMap({ $0 as? NSTextView }).first(where: { $0.string == prose }),
            window.makeFirstResponder(paragraph)
        else { throw Failure(message: "Missing streaming paragraph") }
        paragraph.setSelectedRange(NSRange(location: 0, length: prose.utf16.count))
        host.rootView = replies(prose + "后续内容", streaming: true)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        try checkCopy(paragraph.string, prose + "后续内容")
        try checkCopy(try copied(paragraph), prose)
        host.rootView = replies("[保留这段选区😺后续内容](https://example.org)", streaming: true)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        guard paragraph.textStorage?.attribute(.link, at: 0, effectiveRange: nil) != nil else {
            throw Failure(message: "A link rewrite must replace plain-text attributes")
        }

        // Selecting up to the end of a streaming code block must not capture later tokens.
        window.makeFirstResponder(nil)
        let fence = "~~~swift\n"
        let prefix = "let emoji = \"🙂\""
        host.rootView = replies(fence + prefix, streaming: true)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        let codeViews = views(host).compactMap { $0 as? NSTextView }
        guard let snippet = codeViews.first(where: { $0.string == prefix && !$0.isHiddenOrHasHiddenAncestor }),
            window.makeFirstResponder(snippet)
        else { throw Failure(message: "Missing streaming code") }
        snippet.setSelectedRange((prefix as NSString).range(of: "\"🙂\""))
        let suffix = "\nprint(emoji)"
        host.rootView = replies(fence + prefix + suffix, streaming: true)
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        try checkCopy(snippet.string, prefix + suffix)
        try checkCopy(try copied(snippet), "\"🙂\"")
        // Inspect the full-block command without touching the user's general pasteboard.
        guard
            let click = NSEvent.mouseEvent(
                with: .rightMouseDown, location: snippet.convert(NSPoint.zero, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 2, clickCount: 1, pressure: 1
            ), let command = snippet.menu(for: click)?.item(withTitle: "复制整段代码"),
            command.target === snippet, snippet.validateMenuItem(command)
        else { throw Failure(message: "Full-block copy missing for streaming code") }

        // Swift String equality considers each pair equal. Include a pair with
        // equal byte counts but different combining-mark order as well.
        for literal in ["\u{e9}", "e\u{301}", "a\u{323}\u{301}", "a\u{301}\u{323}"] {
            let expected = "let label = \"\(literal)\""
            host.rootView = replies(fence + expected, streaming: true)
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
            let visible = views(host).compactMap { $0 as? NSTextView }
            let exact = visible.first {
                !$0.isHiddenOrHasHiddenAncestor && $0.string.utf8.elementsEqual(expected.utf8)
            }
            guard let current = exact else {
                let rendered = visible.filter { !$0.isHiddenOrHasHiddenAncestor }.map { Array($0.string.utf8) }
                throw Failure(message: "Expected code bytes \(Array(expected.utf8)), rendered \(rendered)")
            }
            guard window.makeFirstResponder(current) else {
                throw Failure(message: "Cannot focus the updated code block")
            }
            current.setSelectedRange(NSRange(location: 0, length: expected.utf16.count))
            guard try copied(current).utf8.elementsEqual(expected.utf8) else {
                throw Failure(message: "Selection copied old code bytes")
            }
        }
    }
}

import AppKit
import Foundation
import WebKit

/// A real WKWebView, synthetic HTML, and a private, disconnected library.
@main @MainActor enum WebPreviewTests {
    static func waitFor(_ label: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        fatalError("Timed out waiting for \(label)")
    }

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-preview-\(UUID())", isDirectory: true)
        let project = root.appendingPathComponent("示例项目", isDirectory: true)
        let file = project.appendingPathComponent("首页.html")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("Library").path, 1)
        _ = NSApplication.shared

        let html = """
            <!doctype html><html><head><meta charset="utf-8"><title>Test</title>
            <style>button{color:rgb(20, 70, 140);padding:12px;font-size:18px}</style></head>
            <body><div id="cart:1"><button>返回</button><button>提交订单</button></div>
            <a href="more.html">详情</a>
            <script>window.count = 0;document.addEventListener('click', () => window.count++, true);</script>
            </body></html>
            """
        try html.write(to: file, atomically: true, encoding: .utf8)
        try "<html><body>Second page</body></html>".write(
            to: project.appendingPathComponent("more.html"), atomically: true, encoding: .utf8)
        func resolve(_ s: String) -> URL? { PreviewAddress.resolve(s, project: project) }
        precondition(resolve("localhost:4321/search?q=foo")?.absoluteString == "http://localhost:4321/search?q=foo")
        precondition(resolve("127.0.0.1:8888")?.scheme == "http")
        precondition(resolve("[::1]:8080")?.port == 8080)
        precondition(resolve("example.org")?.scheme == "https")
        precondition(resolve("首页.html")?.path == file.path && resolve(file.absoluteString)?.path == file.path)
        precondition(resolve("  ") == nil && resolve("bad url") == nil && resolve("ftp://example.org") == nil)
        precondition(resolve("localhost:90000") == nil)
        precondition(
            PreviewAddress.label(URL(string: "https://a:b@example.org/a")!, project: nil) == "https://example.org/a")

        let ws = Workspace()
        precondition(Identity.root.path == root.appendingPathComponent("Library").path && !ws.booted)
        let pid = ws.register(project.path)
        let other = ws.register(root.path)
        ws.newConversation(pid)
        let sid = ws.current!.id
        let attachment = Attachment(kind: "file", name: "首页.html", path: file.path)
        ws.draft = Draft(text: "请保持移动端可用", attachments: [attachment])

        let browser = PreviewBrowser()
        let web = browser.view
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 300),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.display()
        defer { window.close() }
        browser.project = project
        browser.load(file)
        try await waitFor("local page") { browser.ready || browser.issue != nil }
        precondition(browser.ready, browser.issue ?? "load failed")
        let hidden = try await web.evaluateJavaScript("typeof window.linyPick") as? String
        precondition(hidden == "undefined")
        let click = "document.querySelectorAll('button')[1].click(); window.count"
        let count = try await web.evaluateJavaScript(click) as? Int
        precondition(count == 1, "ordinary page clicks must work")

        browser.pick(true)
        let pickedCount = try await web.evaluateJavaScript(click) as? Int
        try await waitFor("button selection") { browser.editing != nil || browser.issue != nil }
        guard var note = browser.editing else { fatalError(browser.issue ?? "button not selected") }
        precondition(pickedCount == 1, "picker click triggered page handling")
        precondition(note.page == "首页.html" && note.text == "提交订单")
        precondition(note.selector == "#cart\\:1 > button:nth-of-type(2)", note.selector)
        precondition(note.style.contains("18px") && note.style.contains("20, 70, 140"))
        let highlighted =
            try await web.evaluateJavaScript(
                "Array.from(document.documentElement.children).some(el => el.style.outlineStyle === 'solid')") as? Bool
        precondition(highlighted == true)
        let png = try await browser.snapshot()
        precondition(NSImage(data: png) != nil)
        ws.pasteImages([png])
        try await waitFor("screenshot attachment") { ws.processing == 0 }
        let attachments = ws.draft.attachments
        precondition(attachments.count == 2 && attachments.first == attachment && attachments.last?.isImage == true)
        note.message = "改为确认支付"
        ws.saveWebNote(note)
        note.message = "  改为确认订单  "
        ws.saveWebNote(note)
        precondition(ws.previewNotes.count == 1)
        browser.clear()
        browser.pick(true)
        _ = try await web.evaluateJavaScript("document.querySelector('a').click()")
        try await waitFor("link selection") { browser.editing != nil }
        var link = browser.editing!
        precondition(link.text == "详情" && browser.page == file)
        link.includeStyle = false
        link.message = "补充键盘提示"
        ws.saveWebNote(link)
        ws.previewNotes.removeAll { $0.id == note.id }
        precondition(ws.previewNotes == [link])
        ws.saveWebNote(note)
        let saved = try JSONEncoder().encode(ws.library)
        let restored = try JSONDecoder().decode(Library.self, from: saved)
        precondition(restored.webNotes?[pid] == ws.previewNotes)
        ws.newConversation(other)
        precondition(ws.previewNotes.isEmpty)
        ws.select(sid)

        browser.clear()
        _ = try await web.evaluateJavaScript("document.querySelector('a').click()")
        try await waitFor("navigation") { browser.page?.lastPathComponent == "more.html" && browser.ready }
        precondition(browser.canGoBack)
        web.goBack()
        try await waitFor("back") { browser.page == file && browser.ready }
        ws.appendWebNotes()
        let draft = ws.draft
        precondition(draft.text.hasPrefix("请保持移动端可用\n") && draft.attachments == attachments)
        precondition(draft.text.contains("确认订单") && draft.text.contains("补充键盘提示"))
        precondition(draft.text.contains("1. 页面　首页.html\n元素　" + link.selector))
        precondition(draft.text.contains("2. 页面　首页.html\n元素　#cart\\:1 > button:nth-of-type(2)"))
        precondition(draft.text.components(separatedBy: "当前样式").count == 2)
        precondition(ws.previewNotes.isEmpty && ws.library.pending.isEmpty && !ws.booted)
        ws.appendWebNotes()
        precondition(ws.draft == draft)
        print("WebPreviewTests OK · WebKit pick, screenshot, navigation, project notes, draft")
    }
}

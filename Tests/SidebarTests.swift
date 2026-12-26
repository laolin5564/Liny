// Run from the repository in zsh with a macOS window server.
// files=(Client/*.swift); out="$(mktemp -d)/SidebarTests"
// swiftc -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 -j 6 "${files[@]:#Client/LinyApp.swift}" Tests/SidebarTests.swift -o "$out" && "$out"
import AppKit
import SwiftUI

@main @MainActor
private enum SidebarTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Sidebar-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        precondition(setenv("MINICODE_HOME", root.path, 1) == 0)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            var status = EXIT_SUCCESS
            do {
                try await run()
                print("Sidebar tests passed")
            } catch {
                print("Sidebar tests failed  \(error)")
                status = EXIT_FAILURE
            }
            try? FileManager.default.removeItem(at: root)
            exit(status)
        }
        app.run()
    }

    private struct Failure: Error { let message: String }

    private static func checkLogos() {
        var item = Conversation(pid: "fixture")
        for (id, name) in [
            ("claude", "Claude"), ("codex", "Codex"), ("agy", "Gemini"), ("grok", "Grok"), ("deepseek", "DeepSeek"),
        ] {
            item.options = Options(model: "", provider: id)
            let logo = item.sidebarLogo(latest: nil)
            precondition(logo.name == name && logo.size == 14)
        }
        item.options = Options(model: "gemini-test", provider: "agy")
        precondition(item.sidebarLogo(latest: nil).name == "Gemini")
        item.imported = HistoryOrigin(source: "agy", native: "fixture", count: 1, partial: false, hasAssistant: true)
        precondition(item.sidebarLogo(latest: nil).name == "Antigravity")
        item.options.provider = "codex"
        precondition(item.sidebarLogo(latest: nil).name == "Codex")
    }

    private static func checkChooserLogos(_ ws: Workspace) throws {
        let saved = ws.library
        defer { ws.library = saved }
        ws.library.disabledAgents = []
        // Public builds use native symbols. Exercise the original resources too when present.
        let files = (try? FileManager.default.contentsOfDirectory(atPath: "Resources/QuotaLogos")) ?? []
        for id in AgentInfo.ids {
            let name = "Quota" + AgentLogo(id: id, size: 16).name
            var original: NSImage?
            if let file = files.first(where: { $0.hasPrefix(name + ".") }) {
                guard let image = NSImage(contentsOfFile: "Resources/QuotaLogos/" + file), image.setName(name)
                else { throw Failure(message: "Invalid logo \(name)") }
                original = image
            } else {
                precondition(NSImage(systemSymbolName: AgentGlyph(id: id).symbol, accessibilityDescription: nil) != nil)
            }
            let size = original?.size
            ws.options = Options(model: "", provider: id)
            let host = NSHostingView(rootView: AgentChooser().environmentObject(ws))
            let height = host.fittingSize.height
            guard height > 0, height <= 28, original?.size == size else {
                throw Failure(message: "\(name) menu height \(height), shared image size changed")
            }
        }
    }

    // Query only this process, on the main thread. SwiftUI actions execute synchronously.
    private static func visitElements(_ inspect: (AXUIElement, (String) -> Any?) -> Void) {
        func visit(_ el: AXUIElement) {
            func read(_ name: String) -> Any? {
                var value: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(el, name as CFString, &value)
                return value
            }
            inspect(el, read)
            for child in read(kAXChildrenAttribute) as? [AXUIElement] ?? [] { visit(child) }
        }
        visit(AXUIElementCreateApplication(getpid()))
    }

    private static func checkArchive(_ ws: Workspace) async throws {
        let host = NSHostingView(rootView: ArchiveBrowser().environmentObject(ws))
        let frame = NSRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.alphaValue = 0.02
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func measure(_ count: Int) async throws -> (top: CGFloat, body: NSRect) {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                var sheet = NSRect.zero, body = NSRect.null
                var labels = [String: NSRect]()
                visitElements { _, read in
                    var rect = NSRect.zero
                    guard let value = read("AXFrame"), CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID(),
                          AXValueGetValue(value as! AXValue, .cgRect, &rect) else { return }
                    if read(kAXRoleAttribute) as? String == kAXWindowRole { sheet = rect }
                    if let text = read(kAXValueAttribute) as? String {
                        labels[text] = rect
                        if text == "暂无已归档的对话" || text.hasPrefix("将鼠标移到侧栏") { body = body.union(rect) }
                    }
                }
                guard !sheet.isEmpty, labels["\(count) 条对话"] != nil, let title = labels["已归档"],
                      count > 0 || !body.isNull else { continue }
                return (title.midY - sheet.minY, body.offsetBy(dx: -sheet.minX, dy: -sheet.minY))
            }
            throw Failure(message: "Missing archive layout for \(count) conversations")
        }
        let empty = try await measure(0)
        ws.library.sessions.append(Conversation(pid: "fixture", label: "样本", archived: true))
        let filled = try await measure(1)
        guard (10...45).contains(filled.top), abs(filled.top - empty.top) < 2 else {
            throw Failure(message: "Archive header offset empty \(empty.top), filled \(filled.top)")
        }
        // The header spans twice its title's center offset. The remaining region starts below it.
        guard abs(empty.body.midY - (frame.midY + empty.top)) < 20, abs(empty.body.midX - frame.midX) < 10 else {
            throw Failure(message: "Archive empty state outside body center \(empty.body)")
        }
        var trash: AXUIElement?
        visitElements { element, read in
            if read(kAXRoleAttribute) as? String == kAXButtonRole,
               read(kAXDescriptionAttribute) as? String == "删除对话" { trash = element }
        }
        guard let trash, AXUIElementPerformAction(trash, kAXPressAction as CFString) == .success,
              ws.library.sessions.isEmpty else { throw Failure(message: "Archive delete did not remove the conversation") }
        _ = try await measure(0)
    }

    private static func checkShortcutCatalog() throws {
        let all = ShortcutCatalog.items(claudeEnabled: true)
        guard !all.isEmpty, Set(all.map(\.id)).count == all.count else {
            throw Failure(message: "Shortcut catalog ids must be non-empty and unique")
        }
        guard Set(all.map(\.category)) == Set(ShortcutCategory.allCases) else {
            throw Failure(message: "Shortcut catalog must cover every category")
        }
        guard all.contains(where: { $0.id == "settings.shortcuts" && $0.keys == ["⌘", "/"] }) else {
            throw Failure(message: "Missing ⌘/ shortcut entry")
        }
        guard all.contains(where: { $0.id == "chat.reconnect" && $0.title == "刷新模型连接" }),
              ShortcutCatalog.items(claudeEnabled: false).contains(where: {
                  $0.id == "chat.reconnect" && $0.title == "刷新智能体连接"
              })
        else { throw Failure(message: "Reconnect label did not adapt to Claude enabled state") }

        guard ShortcutCatalog.search(query: "").count == all.count else {
            throw Failure(message: "Empty shortcut query should return all items")
        }
        let workspaceOnly = ShortcutCatalog.search(query: "", category: .workspace)
        guard !workspaceOnly.isEmpty, workspaceOnly.allSatisfy({ $0.category == .workspace }) else {
            throw Failure(message: "Category filter returned unexpected items")
        }
        guard ShortcutCatalog.search(query: "侧栏").contains(where: { $0.id == "workspace.sidebar" }),
              ShortcutCatalog.search(query: "差异").contains(where: { $0.id == "workspace.diff" }),
              ShortcutCatalog.search(query: "引用").contains(where: { $0.id == "composer.reference" }),
              ShortcutCatalog.search(query: "cmd+k").contains(where: { $0.id == "chat.search" }),
              ShortcutCatalog.search(query: "shift+cmd+t").contains(where: { $0.id == "chat.team" }),
              ShortcutCatalog.search(query: "⇧⌘T").contains(where: { $0.id == "chat.team" }),
              ShortcutCatalog.search(query: "⌘/").contains(where: { $0.id == "settings.shortcuts" }),
              ShortcutCatalog.search(query: "项目 记忆").contains(where: { $0.id == "workspace.memory" }),
              ShortcutCatalog.search(query: "完全不存在的快捷键词条").isEmpty
        else { throw Failure(message: "Shortcut catalog search failed expected queries") }

        let grouped = ShortcutCatalog.grouped(query: "差异")
        let filteredGroup = ShortcutCatalog.grouped(query: "差异", category: .workspace)
        guard grouped.map(\.category) == [.workspace, .sheets],
              filteredGroup.map(\.category) == [.workspace]
        else { throw Failure(message: "Grouped search did not preserve category ordering and filtering") }
    }

    private static func checkShortcutSheet(_ ws: Workspace) async throws {
        let host = NSHostingView(rootView: ShortcutSheet().environmentObject(ws))
        let frame = NSRect(origin: .zero, size: NSSize(width: 680, height: 504))
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.alphaValue = 0.02
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        var lastIDs = Set<String>()
        var lastLabels = Set<String>()
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            var ids = Set<String>()
            var labels = Set<String>()
            visitElements { _, read in
                if let id = read(kAXIdentifierAttribute) as? String, !id.isEmpty { ids.insert(id) }
                if let title = read(kAXTitleAttribute) as? String, !title.isEmpty { labels.insert(title) }
                if let value = read(kAXValueAttribute) as? String, !value.isEmpty { labels.insert(value) }
                if let desc = read(kAXDescriptionAttribute) as? String, !desc.isEmpty { labels.insert(desc) }
            }
            lastIDs = ids
            lastLabels = labels
            if ids.contains("shortcutSheet.search") && ids.contains("shortcutSheet.close") {
                return
            }
            if labels.contains("快捷键速查") && labels.contains("完成") && labels.contains("输入与编辑") {
                return
            }
        }
        throw Failure(message: "ShortcutSheet missing controls; ids=\(lastIDs.sorted()) labels=\(lastLabels.sorted())")
    }

    private static func checkNarrowDarkComposer(_ ws: Workspace) async throws {
        let savedLibrary = ws.library
        let savedBranch = ws.branch
        let savedRoute = ws.routeHint
        let savedJournals = ws.journals
        defer {
            ws.library = savedLibrary
            ws.branch = savedBranch
            ws.routeHint = savedRoute
            ws.journals = savedJournals
        }

        let project = Project(
            path: Identity.root.appendingPathComponent("very-long-workspace-project-name-narrow").path)
        let session = Conversation(
            pid: project.id, label: "窄窗口深色验证",
            options: Options(mode: .ask, model: "", effort: "", auto: true, provider: "codex", codexAccess: .ask))
        let other = Conversation(pid: project.id, label: "来源对话")
        ws.library.disabledAgents = ["grok"]
        ws.library.projects = [project]
        ws.library.sessions = [session, other]
        ws.library.selected = session.id
        ws.branch = "feature/narrow-window-composer-layout-audit"
        ws.journals[session.id] = SessionJournal(summary: "已完成基线检查与样式对齐。", sources: [])
        ws.draft = Draft(
            text: "请大家协作检查输入框并一起优化",
            goalCommand: "swiftc -typecheck Client/*.swift",
            sessionRefs: [
                SessionReference(sid: other.id, kind: "session", title: "来源项目 / 很长的历史参考对话标题示例"),
                SessionReference(sid: "missing-session", kind: "reply", title: "已删除对话的失效引用"),
            ])
        ws.routeHint = RouteHint(
            sid: session.id,
            text: ws.draft.text,
            preview: RoutePreview(
                members: [
                    AgentMember(provider: "claude", model: "claude-opus-5-6", effort: "high", assignment: "检查架构"),
                    AgentMember(provider: "agy", model: "", effort: "", assignment: "检查窄窗口与深色样式"),
                    AgentMember(provider: "grok", model: "", effort: "", assignment: "", enabled: false),
                ],
                planning: true,
                choose: nil,
                lead: AgentMember(provider: "claude", model: "claude-fable-5-2", effort: "", assignment: "")))

        let frame = NSRect(x: 0, y: 0, width: 473, height: 520)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.alphaValue = 0.02
        let host = NSHostingView(
            rootView: Composer(start: false)
                .environmentObject(ws)
                .frame(width: 473)
                .padding(.vertical, 8)
                .background(Ink.canvas)
                .preferredColorScheme(.dark))
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func collectFrames() -> (windowRect: NSRect, rects: [String: NSRect]) {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            var win = NSRect.zero
            var rects = [String: NSRect]()
            visitElements { _, read in
                var rect = NSRect.zero
                guard let value = read("AXFrame"), CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID(),
                      AXValueGetValue(value as! AXValue, .cgRect, &rect) else { return }
                if read(kAXRoleAttribute) as? String == kAXWindowRole { win = rect }
                if let id = read(kAXIdentifierAttribute) as? String, !id.isEmpty, rect.width > 0, rect.height > 0 {
                    rects[id] = rect
                }
            }
            return (win, rects)
        }

        let required = [
            "routeAdopt", "routeSolo", "routeLead", "goalSwitchMode",
            "goalMode", "conversationProgress", "sendTask", "collaborationPicker", "referenceConversation",
        ]
        var measured: (windowRect: NSRect, rects: [String: NSRect])?
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(50))
            let sample = collectFrames()
            if !sample.windowRect.isEmpty && required.allSatisfy({ sample.rects[$0] != nil }) {
                measured = sample
                break
            }
        }
        guard let measured else {
            throw Failure(message: "Narrow dark composer missing controls; found \(collectFrames().rects.keys.sorted())")
        }
        for key in required {
            let rect = measured.rects[key]!
            guard rect.minX >= measured.windowRect.minX - 2, rect.maxX <= measured.windowRect.maxX + 2 else {
                throw Failure(message: "Control \(key) overflowed narrow composer: \(rect) vs \(measured.windowRect)")
            }
        }
        if measured.rects["routeAdopt"]!.intersects(measured.rects["routeSolo"]!) {
            throw Failure(message: "routeAdopt and routeSolo overlapped in narrow composer")
        }
        if measured.rects["conversationProgress"]!.intersects(measured.rects["goalMode"]!) {
            throw Failure(message: "conversationProgress and goalMode overlapped in narrow composer")
        }

        // Adopting the route switches to the editable member strip. Verify no overflow there either.
        ws.adoptRoute()
        var adopted = false
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(50))
            let sample = collectFrames()
            if let strip = sample.rects["invitedAgents"],
               strip.minX >= sample.windowRect.minX - 2, strip.maxX <= sample.windowRect.maxX + 2 {
                adopted = true
                break
            }
        }
        guard adopted else { throw Failure(message: "InvitedAgents strip missing or overflowed after adoptRoute") }
    }

    private static func run() async throws {
        checkLogos()
        try checkShortcutCatalog()
        let ws = Workspace() // Do not boot the engine.
        try checkChooserLogos(ws)
        try await checkShortcutSheet(ws)
        try await checkNarrowDarkComposer(ws)
        try await checkArchive(ws)
        let a = Project(path: Identity.root.appendingPathComponent("项目甲").path)
        let b = Project(path: Identity.root.appendingPathComponent("项目乙").path)
        func rows(_ project: Project, _ prefix: String, _ count: Int) -> [Conversation] {
            (1...count).map { Conversation(pid: project.id, label: "\(prefix)-\($0)", updated: Double(100 - $0)) }
        }
        let first = rows(a, "甲", 12)
        let second = rows(b, "乙", 5)
        let pins = [
            Conversation(pid: a.id, label: "甲新置顶", updated: 20, pinned: true),
            Conversation(pid: a.id, label: "甲旧置顶", updated: 10, pinned: true),
        ]
        let otherPin = Conversation(pid: b.id, label: "乙置顶", updated: 10, pinned: true)
        ws.library.projects = [a, b]
        ws.library.sessions = (first + second + pins + [otherPin]).reversed()
        ws.library.sessions.append(Conversation(pid: a.id, label: "已归档样本", archived: true))
        ws.library.sessions.append(Conversation(pid: a.id, label: "已归档置顶", pinned: true, archived: true))
        ws.library.pending = ws.library.sessions.map { row in
            ws.submission(sid: row.id, project: row.pid == a.id ? a : b, content: Draft(text: row.title), options: row.options)
        }
        ws.ready = true
        ws.library.notifications = false

        let frame = NSRect(x: 0, y: 0, width: 212, height: 1300)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.alphaValue = 0.02
        let host = NSHostingView(rootView: Sidebar().environmentObject(ws))
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)

        func buttons() -> [(String, AXUIElement)] {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            var result = [(String, AXUIElement)]()
            visitElements { el, read in
                if read(kAXRoleAttribute) as? String == kAXButtonRole,
                    let label = read(kAXDescriptionAttribute) as? String {
                    result.append((label, el))
                }
            }
            return result
        }

        let more = "显示更多", less = "收起"
        let firstPrompt = "测试分页"
        let relevant = Set(ws.library.sessions.map(\.title) + [more, less, "新建对话", firstPrompt])
        func expect(_ expected: [String], press target: String? = nil, line: Int = #line) async throws {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(50))
                let rows = buttons()
                guard rows.map(\.0).filter(relevant.contains) == expected else { continue }
                if let target {
                    guard let button = rows.first(where: { $0.0 == target })?.1,
                        AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
                    else { throw Failure(message: "Cannot press \(target) at line \(line)") }
                }
                return
            }
            throw Failure(message: "Line \(line) expected \(expected), got \(buttons().map(\.0))")
        }
        let pinned = pins.map(\.title)
        let other = [otherPin.title] + second.map(\.title)
        func check(_ count: Int, press target: String? = nil, line: Int = #line) async throws {
            var expected = count == 0 ? [] : pinned + first.prefix(count).map(\.title)
            if count > 0 && count < first.count { expected.append(more) }
            if count > 5 { expected.append(less) }
            try await expect(expected + other, press: target, line: line)
        }

        // Each new tab would displace a real row or add a second pager if it leaked into the list.
        for agent in ["agy", "deepseek", "codex"] {
            ws.newConversation(b.id, force: true)
            ws.options.provider = agent
            try await check(5)
        }
        ws.draft.text = firstPrompt
        try await check(5)
        guard ws.matches("新对话").isEmpty, ws.matches(b.name).count == other.count else {
            throw Failure(message: "Unsent conversations leaked into search")
        }
        ws.send()
        try await expect(pinned + first.prefix(5).map(\.title) + [more, otherPin.title, firstPrompt]
            + second.prefix(4).map(\.title) + [more])
        ws.deleteConversation(ws.library.selected!)
        try await check(5, press: more)
        try await check(10, press: more)
        try await check(12, press: less)
        try await check(5, press: more)
        try await check(10, press: a.name)
        try await check(0, press: a.name)
        try await check(5, press: more)
        try await check(10, press: less)
        try await check(5)

        let oldest = first[11]
        ws.query = oldest.title
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(50))
            if let hit = buttons().first(where: { $0.0.contains(oldest.title) }) {
                if AXUIElementPerformAction(hit.1, kAXPressAction as CFString) == .success { break }
            }
        }
        guard ws.library.selected == oldest.id && ws.query.isEmpty else {
            throw Failure(message: "Could not open hidden conversation from search")
        }
        try await check(5)

        ws.togglePin(first[1].id)
        let remaining = [first[0].title] + first[2...5].map(\.title)
        try await expect([first[1].title] + pinned + remaining + [more] + other)
        ws.togglePin(first[1].id)
        try await check(5)
        ws.archive(first[1].id)
        try await expect(pinned + remaining + [more] + other)
        ws.archive(pins[0].id)
        let visibleA = [pins[1].title] + remaining + [more]
        try await expect(visibleA + other)

        // Project B now has only pins, including a sixth one beyond the page size.
        for session in second { ws.togglePin(session.id) }
        let onlyPins = second.map(\.title) + [otherPin.title]
        try await expect(visibleA + onlyPins)
        ws.archive(pins[1].id)
        try await expect(remaining + [more] + onlyPins)
    }
}

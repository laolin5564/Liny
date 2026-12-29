// Run from the repository in zsh with a macOS window server.
// files=(Client/*.swift); out="$(mktemp -d)/SidebarTests"
// swiftc -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 -j 6 "${files[@]:#Client/LinyApp.swift}" Tests/SidebarTests.swift -o "$out" && "$out"
import AppKit
import Combine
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

    private static func checkPaneStudio(_ ws: Workspace) {
        let original = ws.library
        defer {
            ws.closeDetail()
            ws.library = original
            ws.refreshProject()
        }
        let first = Project(path: Identity.root.appendingPathComponent("项目甲").path)
        let second = Project(path: Identity.root.appendingPathComponent("项目乙").path)
        ws.library.projects = [first, second]
        let rows = [first, first, first, second].map { Conversation(pid: $0.id) }
        ws.library.sessions = rows
        ws.library.tabOrder = rows.map(\.id)
        ws.library.selected = rows[0].id
        let studio = PaneStudio()
        studio.sync(ws)
        for index in 0...2 {
            let row = rows[index]
            let name = "图" + String(index) + ".png"
            let image = Attachment(kind: "image", name: name, path: Identity.root.appendingPathComponent(name).path)
            ws.setDraft(Draft(text: "同文", attachments: [image]), for: row.id)
            if index > 0 { studio.open(.chat(row.id), ws: ws, edge: index == 1 ? .right : .bottom) }
        }
        precondition(studio.layout.groups.count == 3 && ws.library.selected == rows[2].id)
        let before = studio.layout
        studio.swap(rows[2].id, rows[0].id)
        studio.undo(ws)
        precondition(studio.layout == before)
        for row in rows.prefix(3) {
            studio.choose(.chat(row.id), ws: ws)
            precondition(ws.library.selected == row.id && ws.draft.text == "同文")
            precondition(ws.draft.attachments.first?.name == "图" + String(rows.firstIndex(of: row)!) + ".png")
        }
        let terminal = PaneTab.shell(first.path)
        studio.open(terminal, ws: ws, edge: .center)
        let saved = studio.layout
        ws.openWeb(URL(string: "https://example.invalid/preview"))
        studio.remember(PaneDetail(ws))
        ws.select(rows[3].id)
        studio.sync(ws, reveal: true)
        precondition(studio.layout.groups.count == 1 && !ws.webOpen)
        ws.select(rows[2].id)
        let reopened = PaneStudio()
        reopened.sync(ws)
        precondition(reopened.layout == saved && reopened.needsRestart(terminal))
        precondition(ws.webOpen && ws.previewURL?.lastPathComponent == "preview")
        precondition(ws.library.pending.isEmpty)
    }

    private static func checkWorkspaceSplit() {
        func layout(_ width: CGFloat, sidebar: Bool = true, changes: Bool = false, web: Bool = false)
            -> WorkspaceSplit
        {
            WorkspaceSplit(
                width: width, showSidebar: sidebar, showChanges: changes, web: web,
                sidebarWidth: 352, detailWidth: web ? 600 : 443
            )
        }
        let narrow = layout(760)
        precondition(narrow.sidebar == 230 && narrow.column == 530 && narrow.detail == 0)
        let review = layout(760, changes: true)
        precondition(review.overlay && review.sidebar == 0 && review.column == 760 && review.panelWidth == 520)
        let preview = layout(760, web: true)
        precondition(preview.overlay && preview.panelWidth == 670)
        for web in [true, false] {
            let minimum: CGFloat = web ? 430 : 334
            let threshold = 505 + minimum
            precondition(layout(threshold - 1, changes: !web, web: web).overlay)
            let pair = layout(threshold, changes: !web, web: web)
            precondition(!pair.overlay && !pair.canShowSidebar && pair.detail == minimum)
            precondition(!layout(threshold + 211, changes: !web, web: web).canShowSidebar)
            let triple = layout(threshold + 212, changes: !web, web: web)
            precondition(triple.sidebar == 212 && triple.column == 505 && triple.panelWidth == minimum)
            let wide = layout(1700, changes: !web, web: web)
            precondition(wide.sidebar == 352 && wide.detail == (web ? 600 : 443))
            let hidden = layout(1700, sidebar: false, changes: !web, web: web)
            precondition(hidden.sidebar == 0 && hidden.column == wide.column + 352)
        }
    }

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

    private static func checkConversationSwitcher() throws {
        let ids = ["left", "middle", "right"]
        func next(_ id: String?, _ step: Int, wrap: Bool = true) -> String? {
            ConversationScope.adjacent(ids, to: id, step: step, wrap: wrap)
        }
        guard next("right", 1) == "left", next("left", -1) == "right",
            next("right", 1, wrap: false) == nil, next("left", -1, wrap: false) == nil,
            next("middle", -1, wrap: false) == "left", next("middle", 1, wrap: false) == "right",
            next(nil, 1) == "left", next("closed", -1) == "right",
            ConversationScope.adjacent(["only"], to: nil, step: 1, wrap: true) == "only",
            ConversationScope.adjacent([String](), to: nil, step: -1, wrap: true) == nil
        else { throw Failure(message: "Tab navigation should wrap, but reordering must stop at the edges") }

        let home = Draft(text: "会前议题")
        guard ConversationScope.all.includesHome(home, terms: ["首页", "议题"]),
            ConversationScope.drafts.includesHome(home, terms: []),
            !ConversationScope.tabs.includesHome(home, terms: []),
            !ConversationScope.drafts.includesHome(Draft(), terms: []),
            !ConversationScope.all.includesHome(home, terms: ["无关"])
        else { throw Failure(message: "The home draft is searchable without pretending to be an open tab") }
        var item = Conversation(pid: "fixture", label: "草图")
        func accepts(_ scope: ConversationScope, open: Bool = false, listed: Bool = false, live: Bool = false) -> Bool
        {
            scope.accepts(item, open: open, listed: listed, live: live)
        }
        guard !accepts(.all), accepts(.tabs, open: true), accepts(.all, listed: true),
            !accepts(.drafts, open: true), !accepts(.running, listed: true), accepts(.running, live: true)
        else { throw Failure(message: "Empty, listed and active conversations should have distinct scopes") }
        item.draft.text = "  \n"
        guard !accepts(.drafts) else { throw Failure(message: "Whitespace alone is not a draft") }
        item.draft.goalCommand = "fixture"
        guard accepts(.drafts), accepts(.all), !accepts(.tabs) else {
            throw Failure(message: "Closing an unsent goal must leave it discoverable outside the open tabs")
        }
        item.draft = Draft(text: "更新\nSketch")
        let terms = ["sketch", "草图", "设计"]
        guard accepts(.all), accepts(.drafts), !accepts(.tabs), !accepts(.unread),
            ConversationScope.matches(terms, in: item, project: "设计样例"),
            !ConversationScope.matches(terms, in: item, project: "其他样例"),
            !ConversationScope.matches(terms + ["缺失"], in: item, project: "设计样例")
        else { throw Failure(message: "A closed draft should match all words across title, project and text") }
        item.unread = true
        guard accepts(.unread) else { throw Failure(message: "Unread drafts should also appear under unread") }
        item.archived = true
        guard ConversationScope.allCases.allSatisfy({ !accepts($0, open: true, listed: true, live: true) })
        else { throw Failure(message: "An archived conversation must stay out of every switcher scope") }

        let widths = [
            ConversationTabs.tabWidth(available: 760, count: 2),
            ConversationTabs.tabWidth(available: 639, count: 4),
            ConversationTabs.tabWidth(available: 388, count: 80),
        ]
        guard widths == [206, 156, 138] else { throw Failure(message: "Stable widths across tab counts") }
        var blank = Conversation(pid: "tabs", draft: Draft(text: "首行\n另一个段落"))
        let header = TabLabel(blank, project: "示例")
        blank.draft.text += String(repeating: "草稿", count: 1024)
        guard header.usesDraft, header.title == "首行", header == TabLabel(blank, project: "示例")
        else { throw Failure(message: "Editing later lines must not change the tab") }
        blank.draft = Draft(text: " \n")
        guard !TabLabel(blank, project: "示例").hasDraft else { throw Failure(message: "Whitespace-only tab") }
        blank.draft.goalCommand = "合成目标"
        guard TabLabel(blank, project: "示例").hasDraft else { throw Failure(message: "Goal-only tab") }

        let chords: [(String, ShortcutAction)] = [
            ("⌥⌘J", .lastViewedTab), ("cmd+option+j", .lastViewedTab),
            ("ctrl+tab", .nextTab), ("⌃Tab", .nextTab), ("shift control tab", .previousTab),
            ("⇧⌃⇥", .previousTab), ("⌥⌘K", .switchConversation), ("cmd+option+k", .switchConversation),
            ("⌥⌘L", .largeDraft), ("cmd+alt+l", .largeDraft), ("⌘K", .searchConversations),
        ]
        for (query, action) in chords {
            let rows = ShortcutCatalog.search(query: query)
            guard rows.count == 1, rows.first?.action == action else {
                throw Failure(message: "Shortcut \(query) should resolve to exactly one action")
            }
        }
        guard ShortcutCatalog.search(query: "⌘L", category: .composer).map(\.id) == ["composer.focus"] else {
            throw Failure(message: "⌘L should focus the composer without opening the expanded editor")
        }
    }

    private static func checkShortcutCatalog() throws {
        try checkConversationSwitcher()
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

        func ids(_ query: String) -> [String] { ShortcutCatalog.search(query: query).map(\.id) }
        guard ids("cmd+p") == ["workspace.quickOpen"], ids("⌘P") == ids("cmd+p"),
            ids("cmd+shift+p") == ["workspace.quickActions"],
            ids("⌘⇧P") == ids("⇧⌘P"), ids("shift cmd p") == ids("cmd+shift+p"),
            ids("cmd+p 操作").isEmpty, ids("cmd p 操作").isEmpty, ids("cmd + p 操作").isEmpty,
            ids("操作 shift+cmd+p") == ["workspace.quickActions"],
            ids("操作 shift cmd p") == ["workspace.quickActions"], ids("文件 cmd + p") == ["workspace.quickOpen"],
            ids("option+return") == ["composer.newline"],
            ids("cmd+4") == ["settings.claudeModels", "sheet.refFilter"],
            ids("cmd+5") == ["sheet.refFilter"], ids("cmd+8").isEmpty,
            ids("cmd+option+n") == ["sheet.newAction"],
            !ShortcutCatalog.items(claudeEnabled: false).contains(where: { $0.id == "settings.claudeModels" })
        else { throw Failure(message: "Key search must distinguish modifier sets and numeric ranges") }
        for (text, id) in [
            ("侧栏", "workspace.sidebar"), ("输入框", "composer.focus"),
            ("任务看板", "workspace.board"), ("快捷操作", "workspace.quickActions"),
        ] {
            let rows = ShortcutCatalog.search(query: text)
            guard ShortcutCatalog.preferred(in: rows, query: text)?.id == id else {
                throw Failure(message: "A description outranked the intended shortcut for \(text)")
            }
        }
        guard ShortcutCatalog.preferred(in: [], query: "侧栏") == nil else {
            throw Failure(message: "Empty results must not trigger a command")
        }

        let grouped = ShortcutCatalog.grouped(query: "差异")
        let filteredGroup = ShortcutCatalog.grouped(query: "差异", category: .workspace)
        guard grouped.map(\.category) == [.workspace, .sheets],
              filteredGroup.map(\.category) == [.workspace]
        else { throw Failure(message: "Grouped search did not preserve category ordering and filtering") }
    }

    private static func checkReviewRequests() throws {
        let ws = Workspace()
        ws.inspectorVisible = true
        var visits = 0
        let subscription = ws.reviewRequests.sink { _ in visits += 1 }
        defer { subscription.cancel() }
        ws.inspectID = "sample"
        ws.inspectPath = "Client.swift"
        ws.inspectPath = "Tests.swift"
        guard visits == 0 else { throw Failure(message: "Internal navigation must keep the review filter") }
        // Opening a file from the board/inbox sets visibility first, even for the same turn and path.
        ws.focusID += 1
        ws.revealTurnID = "sample"
        ws.inspectorVisible = true
        ws.inspectID = "sample"
        ws.inspectPath = "Tests.swift"
        precondition(ws.reviewOwnsNavigation)
        ws.revealTurnID = nil
        precondition(ws.reviewOwnsNavigation, "Consuming the turn jump must not close the file overlay")
        ws.focusID += 1
        precondition(!ws.reviewOwnsNavigation, "Command-L can still return to the input")
        ws.inspectorVisible = false
        guard visits == 1 else {
            throw Failure(message: "Same-turn jump must reveal the patch and reset filters once")
        }
    }

    private static func checkReviewFiles() throws {
        let files = [
            Change(path: "Client/Main.swift", kind: "modified", plus: 3, minus: 1, binary: false),
            Change(path: "参考/说明.md", kind: "added", plus: 1, minus: 0, binary: false),
            Change(path: "Tests/Main.swift", kind: "deleted", plus: 0, minus: 9, binary: false),
        ]
        func filtered(_ scope: ReviewFileIndex.Scope, _ query: String = "") -> ReviewFileIndex {
            ReviewFileIndex(
                files: files, conflicts: [files[2].path], written: [files[0].path],
                annotated: [files[1].path, files[1].path, files[2].path], query: query, scope: scope)
        }
        let cache = ReviewFileIndex.Cache()
        func cached(_ scope: ReviewFileIndex.Scope, _ query: String, annotated: [String]) -> [Change] {
            cache.resolve(
                .init(
                    files: files, conflicts: [], written: [], annotated: annotated,
                    query: query, scope: scope)
            ).rows
        }
        guard cached(.all, "", annotated: []) == files,
            cached(.annotated, "", annotated: []).isEmpty,
            cached(.annotated, "", annotated: [files[1].path]) == [files[1]],
            cached(.annotated, "Main", annotated: [files[1].path]).isEmpty,
            cached(.annotated, "Main", annotated: [files[1].path]).isEmpty,
            ReviewFileIndex.listHeight(available: 477, filtering: true, count: 50) == 41,
            ReviewFileIndex.listHeight(available: 850, filtering: false, count: 50) == 180,
            ReviewFileIndex.listHeight(available: 850, filtering: false, count: 1) == 41
        else { throw Failure(message: "Stale review index or missing space for the source") }

        let swift = filtered(.all, " MAIN  swift ")
        guard filtered(.all).rows == files, swift.rows == [files[0], files[2]],
            filtered(.added, "参考 说明").rows == [files[1]],
            filtered(.modified).rows == [files[0]], filtered(.deleted).rows == [files[2]],
            filtered(.conflicts).rows == [files[2]], filtered(.written).rows == [files[0]],
            filtered(.annotated).rows == [files[1], files[2]], filtered(.annotated, "swift").rows == [files[2]],
            filtered(.conflicts, "说明").neighbors(of: files[2].path).next == nil,
            swift.neighbors(of: files[1].path).previous == files[2].path,
            swift.neighbors(of: nil).next == files[0].path,
            swift.neighbors(of: files[0].path).previous == nil,
            swift.neighbors(of: files[0].path).next == files[2].path,
            swift.neighbors(of: files[2].path).next == nil
        else { throw Failure(message: "Review filters or navigation lost the displayed order") }
    }

    private static func checkSourceSelection() async throws {
        let source = SourceLines("起始🙂\r\n第二行\r\n第三行\n", firstLine: 2001, hasMore: true)
        let controls = SourcePreviewControls()
        var fragments: [SourceFragment] = []
        let host = NSHostingView(
            rootView: SourcePreview(source: source, filename: "Example.swift", line: 2002, controls: controls) {
                fragments = $0
            })
        let frame = NSRect(origin: .zero, size: NSSize(width: 410, height: 240))
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.alphaValue = 0.02
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        func editor(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.string == host.rootView.source.text { return text }
            for child in view.subviews {
                if let found = editor(in: child) { return found }
            }
            return nil
        }
        for _ in 0..<25 {
            host.layoutSubtreeIfNeeded()
            if controls.available && editor(in: host) != nil { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        guard let text = editor(in: host), controls.isPaged else {
            throw Failure(message: "Source actions were not connected to the current page")
        }
        controls.quote()
        guard fragments.count == 1, fragments[0].first == 2002, fragments[0].text == "第二行" else {
            throw Failure(message: "Quote did not use the initial absolute line")
        }
        let body = source.text as NSString
        text.selectedRanges = ["🙂", "第三"].map { NSValue(range: body.range(of: $0)) }
        // No wait for a new SwiftUI frame. The button must read the live selection.
        controls.quote()
        guard fragments.map(\.text) == ["🙂", "第三"], fragments.map(\.first) == [2001, 2003],
            fragments.map(\.last) == [2001, 2003]
        else { throw Failure(message: "Toolbar quote lost a selection or its absolute line number") }
        text.setSelectedRange(NSRange(location: body.length, length: 0))
        controls.quote()
        guard fragments.count == 1, fragments[0].first == 2004, fragments[0].text.isEmpty else {
            throw Failure(message: "Quote did not follow the caret to the empty final line")
        }
        try await checkLongSourceJump(host, controls: controls) { editor(in: host) }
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
        let savedReady = ws.ready
        let savedRouteAsked = ws.routeAsked
        let savedJournals = ws.journals
        defer {
            ws.library = savedLibrary
            ws.branch = savedBranch
            ws.routeHint = savedRoute
            ws.ready = savedReady
            ws.routeAsked = savedRouteAsked
            ws.journals = savedJournals
        }

        let project = Project(
            path: Identity.root.appendingPathComponent("very-long-workspace-project-name-narrow").path)
        let session = Conversation(
            pid: project.id, label: "窄窗口深色验证",
            options: Options(mode: .ask, model: "", effort: "", auto: true, provider: "codex", codexAccess: .ask))
        let other = Conversation(pid: project.id, label: "来源对话")
        // A supplied routing preview models a connected workspace. Otherwise
        // the composer's debounce clears it while AX inspects the toolbar.
        // The fixture never boots the engine.
        ws.ready = true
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
            "routeAdopt", "routeSolo", "routeLead", "goalSwitchMode", "codexFast",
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

        let before = ws.options
        for fast in [true, false] {
            var bolt: AXUIElement?
            visitElements { element, read in
                if read(kAXIdentifierAttribute) as? String == "codexFast" { bolt = element }
            }
            guard let bolt, AXUIElementPerformAction(bolt, kAXPressAction as CFString) == .success else {
                throw Failure(message: "Cannot press the speed button")
            }
            try await Task.sleep(for: .milliseconds(80))
            let job = ws.submission(sid: session.id, project: project, content: ws.draft, options: ws.options)
            guard job.codexFast == fast, ws.options.model == before.model, ws.options.effort == before.effort,
                ws.options.codexAccess == before.codexAccess
            else { throw Failure(message: "Speed, model, reasoning strength or access changed unexpectedly") }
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

    private static func checkSearchSelection(_ ws: Workspace, template: Turn) {
        let saved = ws.library
        defer { ws.library = saved }
        let term = "手机新增回复"
        var reply = template
        reply.phase = "run"
        reply.ended = 0
        ws.receive(Event(kind: "turn", turn: reply))
        precondition(ws.hasRunningTurn(in: reply.sid))

        // Capture snapshots synchronously and deliver them in completion order.
        func snapshot() -> (term: String, revision: UInt64, rows: [Conversation]) {
            (term, ws.searchRevision, ws.matches(term))
        }
        let old = snapshot()
        precondition(old.rows.isEmpty)
        reply.blocks[0].body = term
        ws.receive(Event(kind: "turn", turn: reply))
        var search = SidebarSearch()
        precondition(search.submit(term, in: ws) == nil)
        search.loaded = old
        precondition(search.takeSelection(in: ws) == nil && search.submitted != nil)

        let hit = snapshot()
        reply.blocks[0].body += "，仍在生成"
        ws.receive(Event(kind: "turn", turn: reply))
        search.loaded = hit
        precondition(search.takeSelection(in: ws) == reply.sid)
        precondition(search.takeSelection(in: ws) == nil)

        // A previous hit already on screen is too old for a new Return.
        precondition(search.submit(term, in: ws) == nil)
        reply.phase = "done"
        reply.ended = 3
        ws.receive(Event(kind: "turn", turn: reply))
        precondition(!ws.hasRunningTurn(in: reply.sid))
        let latest = snapshot()
        search.loaded = latest
        precondition(search.takeSelection(in: ws) == reply.sid)
        precondition(search.submit(term, in: ws) == reply.sid)

        search.loaded = nil
        precondition(search.submit(term, in: ws) == nil)
        ws.deleteConversation(reply.sid)
        search.loaded = latest
        precondition(search.takeSelection(in: ws) == nil)
    }

    private static func checkSidebarLocations() {
        let project = Project(id: "large-sidebar", path: "/sample/large")
        let pinCount = 839
        // Repeated timestamps occur in imported histories, including across the pin boundary.
        let rows = (0..<2048).map { index in
            let rank = index < pinCount ? index : index - pinCount
            return Conversation(
                id: "row-\(index)", pid: project.id, updated: Double(300 - rank / 9),
                pinned: index < pinCount)
        }
        let groups = [project.id: rows]
        precondition(SidebarLocation.pinnedCount(in: []) == 0)
        precondition(SidebarLocation.pinnedCount(in: Array(rows.prefix(pinCount))) == pinCount)
        precondition(SidebarLocation.pinnedCount(in: Array(rows.dropFirst(pinCount))) == 0)
        precondition(SidebarLocation.pinnedCount(in: rows) == pinCount)
        for slot in [937, 938, rows.count] {
            let location = SidebarLocation(rows[937], project: project, groups: groups, cachedIndex: slot)
            precondition(location?.index == 937)
        }
        for index in [0, 1, 7, 8, 9, 522, pinCount - 1, pinCount, pinCount + 1, 1207, 1530, 2047] {
            let location = SidebarLocation(rows[index], project: project, groups: groups)
            precondition(location?.index == index)
            let expected = min(rows.count - pinCount, 5 * (1 + max(0, index - pinCount) / 5))
            precondition(location?.limit(in: rows, pageSize: 5) == expected)
        }
        var missing = rows[937]
        missing.id = "unsent"
        precondition(SidebarLocation(missing, project: project, groups: groups) == nil)
        var hidden = project
        hidden.hidden = true
        precondition(SidebarLocation(rows[0], project: hidden, groups: groups) == nil)
    }

    private static func checkSidebarScrolling() {
        var scroll = SidebarScroll()
        scroll.follow("one")
        scroll.follow("two")
        precondition(!scroll.take(.row("one"), selected: "two", searching: false, folded: false))
        precondition(scroll.take(.row("two"), selected: "two", searching: false, folded: false))
        precondition(!scroll.take(.row("two"), selected: "two", searching: false, folded: false))
        scroll.clicked("visible")
        scroll.follow("visible")
        precondition(scroll.pending == nil)
        scroll.locate("old")
        scroll.follow("old")
        precondition(scroll.take(.center("old"), selected: "old", searching: false, folded: false))
        scroll.collapse("project", selection: "old")
        let header = SidebarScroll.Target.project("project", selection: "old")
        precondition(!scroll.take(header, selected: "other", searching: false, folded: false))
        scroll.follow("other")
        precondition(!scroll.take(.row("other"), selected: "other", searching: true, folded: false))
        scroll.follow("folded")
        precondition(!scroll.take(.row("folded"), selected: "folded", searching: false, folded: true))
    }

    private static func checkSidebarNavigation(_ ws: Workspace, template: Turn) {
        let previous = ws.library
        defer { ws.library = previous }
        let folder = Project(id: "sidebar-demo", path: "/sample/sidebar")
        let pins = [
            Conversation(pid: folder.id, updated: 2, pinned: true),
            Conversation(pid: folder.id, updated: 1, pinned: true),
        ]
        let recent = (1...12).map { Conversation(pid: folder.id, label: "草图 \($0)", updated: Double(100 - $0)) }
        let rows = pins + recent
        ws.library.sessions = rows
        let groups = [folder.id: rows]
        func page(_ row: Conversation) -> Int? {
            SidebarLocation(row, project: folder, groups: groups)?.limit(in: rows, pageSize: 5)
        }
        precondition(page(pins[1]) == 5 && page(recent[4]) == 5)
        precondition(page(recent[5]) == 10 && page(recent[11]) == 12)
        precondition(page(Conversation(pid: folder.id, draft: Draft(text: "尚未发送"))) == nil)

        var search = SidebarSearch()
        let term = "草图"
        var paging = SidebarSearch()
        paging.move(5, for: term)
        precondition(paging.navigation == nil)
        paging.loaded = (term, ws.searchRevision, recent)
        let target = paging.navigation
        precondition(target?.id == recent[5].id && paging.navigationIndex == 5)
        paging.loaded = (term, ws.searchRevision, [recent[11]] + Array(recent.dropLast()))
        precondition(paging.navigation == target && paging.navigationIndex == 6)
        paging.move(-5, for: term)
        precondition(paging.navigation != target && paging.highlightedID == recent[0].id)
        paging.move(-5, for: term)
        precondition(paging.navigationIndex == 0)
        paging.move(5, for: term)
        paging.move(5, for: term)
        paging.move(5, for: term)
        precondition(paging.navigationIndex == 11)
        let last = paging.navigation
        paging.move(1, for: term)
        precondition(paging.navigationIndex == 11 && paging.navigation != last)
        let outdated = ws.searchRevision
        // Return should follow the visible first result even without an arrow keystroke.
        var first = SidebarSearch()
        first.loaded = (term, outdated, [recent[0], recent[1]])
        precondition(first.navigation == nil && first.highlightedID == recent[0].id)
        ws.library.sessions[0].label = "已更新"
        precondition(first.submit(term, in: ws) == nil)
        var missing = first
        first.loaded = (term, ws.searchRevision, [recent[1], recent[0]])
        precondition(first.takeSelection(in: ws) == recent[0].id)
        precondition(first.takeSelection(in: ws) == nil)
        missing.loaded = (term, ws.searchRevision, [recent[1]])
        precondition(missing.takeSelection(in: ws) == nil && missing.submitted == nil)

        search.move(1, for: term)
        precondition(search.submit(term, in: ws) == nil)
        search.loaded = (term, outdated, [recent[0]])
        precondition(search.takeSelection(in: ws) == nil && search.highlightedID == nil)
        search.loaded = (term, outdated, [])
        precondition(search.takeSelection(in: ws) == nil && search.highlightedID == nil)
        search.loaded = (term, ws.searchRevision, recent)
        precondition(search.highlightedID == recent[1].id)
        precondition(search.takeSelection(in: ws) == recent[1].id)
        precondition(search.takeSelection(in: ws) == nil)
        // The same conversation must stay selected when a live result moves above it.
        search.loaded = (term, ws.searchRevision, Array(recent.reversed()))
        precondition(search.submit(term, in: ws) == recent[1].id)
        search.move(1, for: term)
        search.move(1, for: term)
        precondition(search.highlightedID == recent[0].id)
        search.move(-1, for: term)
        precondition(search.highlightedID == recent[1].id)
        ws.library.sessions.removeAll { $0.id == recent[1].id }
        precondition(search.submit(term, in: ws) == nil)
        search.loaded = (term, ws.searchRevision, [recent[3]])
        // Don't redirect Return to a different result.
        precondition(search.takeSelection(in: ws) == nil)
        search.changingTerm(to: "新词")
        search.move(1, for: "新词")
        precondition(search.submit("新词", in: ws) == nil)
        search.cancelSubmission()
        search.loaded = ("新词", ws.searchRevision, [recent[2], recent[3]])
        precondition(search.highlightedID == recent[3].id && search.takeSelection(in: ws) == nil)

        var turn = template
        precondition(SidebarActivity(latest: turn, running: false) == nil)
        precondition(SidebarActivity(latest: turn, running: true) == .active)
        turn.conflicts = ["Sources/Example.swift"]
        precondition(SidebarActivity(latest: turn, running: false) == .conflict)
        turn.questions = [ModelQuestion(id: "choice", question: "选择方案", options: ["甲", "乙"])]
        precondition(SidebarActivity(latest: turn, running: false) == .reply)
    }

    private static func run() async throws {
        checkWorkspaceSplit()
        checkLogos()
        var example = Turn(
            jid: "one", sid: "a", project: "/project", prompt: "保存阅读位置", model: "demo", effort: "",
            mode: .ask, auto: false, attachments: [], started: 1, accepted: 1, ended: 2, phase: "done", error: "",
            blocks: [Step(id: "answer", kind: "text", body: String(repeating: "🌟", count: 300) + "Café 手册", name: "", state: "", detail: "")],
            liveModel: "", native: "", files: [Change(path: "Docs/Guide.md", kind: "modified", plus: 1, minus: 0, binary: false)],
            conflicts: [], written: [], merge: "none", mergeError: "", branch: "", fileCount: 0, byteCount: 0,
            inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0, duration: 1, steps: 1)
        var followUp = example
        followUp.jid = "two"
        followUp.prompt = "Cafe"
        let hits = RoundMatch.find("  cafe ", turns: [example, followUp], pending: [])
        precondition(hits.map(\.id) == ["two", "one"] && hits.last?.matched == "Café")
        precondition(hits.last?.prefix.count == 33 && hits.last?.suffix == " 手册")
        precondition(RoundMatch.find("guide.MD", turns: [example], pending: []).first?.origin == "文件")
        checkRoundNavigation(example, followUp)
        example.blocks[0].kind = "steer"
        precondition(RoundMatch.find("手册", turns: [example], pending: []).first?.origin == "引导")
        precondition(RoundMatch.find("阅读", turns: [example], pending: [], cancelled: {true}).isEmpty)
        precondition(ShortcutCatalog.search(query: "cmd+f").contains { $0.id == "chat.find" })
        try checkShortcutCatalog()
        try checkReviewRequests()
        try checkReviewFiles()
        checkPatchReview(example)
        try await checkSourceSelection()
        let ws = Workspace() // Do not boot the engine.
        checkPaneStudio(ws)
        checkSearchSelection(ws, template: followUp)
        checkSidebarLocations()
        checkSidebarScrolling()
        checkSidebarNavigation(ws, template: followUp)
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
        let grouped = ws.conversationsByProject
        precondition(ws.listedProjectIndex(first[11].id) == 13 && grouped[a.id]?[13].id == first[11].id)
        precondition(ws.listedProjectIndex(second[0].id) == 1 && grouped[b.id]?[1].id == second[0].id)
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
        var relevant = Set(ws.library.sessions.map(\.title) + [more, less, "新建对话", firstPrompt])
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
        window.setContentSize(NSSize(width: 212, height: 460))
        guard let locate = buttons().first(where: { $0.0 == "定位当前对话" })?.1,
            AXUIElementPerformAction(locate, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Cannot locate a conversation beyond the first page") }
        var revealed = false
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(50))
            var viewport = CGRect.null
            var row = CGRect.null
            visitElements { _, read in
                guard let value = read("AXFrame"), CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else {
                    return
                }
                var bounds = CGRect.zero
                guard AXValueGetValue(value as! AXValue, .cgRect, &bounds) else { return }
                let role = read(kAXRoleAttribute) as? String
                if role == kAXScrollAreaRole, bounds.height > 120, bounds.height <= 460 { viewport = bounds }
                if role == kAXButtonRole, read(kAXDescriptionAttribute) as? String == oldest.title { row = bounds }
            }
            if !row.isEmpty, viewport.contains(CGPoint(x: row.midX, y: row.midY)) {
                revealed = true
                break
            }
        }
        guard revealed else { throw Failure(message: "Located row remained outside the sidebar viewport") }
        window.setContentSize(frame.size)
        try await check(12, press: less)
        try await check(5, press: a.name)
        try await check(0, press: "定位当前对话")
        try await check(12, press: less)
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

        try await checkQueuedSidebarRequests(ws, window: window, template: followUp)
        try await checkProjectTransitions(ws, window: window)

        // A reviewer can be selected from the team strip while the group is off the first page.
        let project = Project(path: Identity.root.appendingPathComponent("项目丙").path)
        let plain = rows(project, "普通", 5)
        let topic = "核对导出结果"
        let stages = ["执行", "复核", "复核", "复核", "汇总"]
        let members = stages.map { stage in
            Conversation(pid: project.id, label: stage + " · " + topic, updated: 10, titleSource: .automatic)
        }
        relevant.formUnion((plain + members).map(\.title) + [topic])
        ws.library = Library(projects: [project], sessions: plain + members, notifications: false)
        ws.library.pending = plain.map {
            ws.submission(sid: $0.id, project: project, content: Draft(text: $0.title), options: $0.options)
        }
        let group = Identity.new()
        let jobs = members.map { _ in Identity.new() }
        for (i, member) in members.enumerated() {
            var turn = followUp
            turn.jid = jobs[i]
            turn.sid = member.id
            turn.project = project.path
            turn.prompt = topic
            turn.groupID = group
            turn.teamFlow = .review
            turn.teamInputs = i == 0 ? [] : i == jobs.count - 1 ? Array(jobs.dropLast()) : [jobs[0]]
            turn.phase = i == 0 ? "run" : "waiting"
            turn.ended = 0
            turn.blocks = []
            turn.files = []
            ws.receive(Event(kind: "turn", turn: turn))
        }
        ws.select(members[2].id)
        try await expect(plain.map(\.title) + [more], press: "定位当前对话")
        let allRows = plain.map(\.title) + [topic, less]
        try await expect(allRows)
        var selected = false
        var details = ""
        visitElements { _, read in
            guard read(kAXRoleAttribute) as? String == kAXButtonRole,
                read(kAXDescriptionAttribute) as? String == topic else { return }
            selected = read(kAXSelectedAttribute) as? Bool == true
            details = read(kAXValueAttribute) as? String ?? ""
        }
        guard selected, details.contains("先做后评"), details.contains("5 位成员"), details.contains("执行中") else {
            throw Failure(message: "Expected the active team row to be selected, got \(selected) \(details)")
        }
        try await expect(allRows, press: topic)
        precondition(ws.library.selected == members[2].id)
        try await expect(allRows, press: plain[0].title)
        precondition(ws.library.selected == plain[0].id)
        try await expect(allRows, press: topic)
        precondition(ws.library.selected == members[0].id)

        // Two unread reviewers count as one project row. Start folded and off-page.
        ws.select(plain[0].id)
        for index in [1, 3] {
            ws.library.sessions[plain.count + index].unread = true
        }
        ws.toggleFold(project.id)
        func checkUnread(_ expected: [String], open: Bool, line: Int = #line) async throws {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(50))
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                var target: AXUIElement?
                var value = ""
                visitElements { element, read in
                    guard read(kAXIdentifierAttribute) as? String == "sidebar.unread." + project.id else { return }
                    target = element
                    value = read(kAXValueAttribute) as? String ?? ""
                }
                if open {
                    guard let target, value.contains("，1 个未读对话") else { continue }
                    guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success
                    else { throw Failure(message: "Cannot press team unread at line \(line)") }
                } else if target != nil { continue }
                let unread = ws.library.sessions.filter(\.unread).map(\.id)
                precondition(unread == expected)
                return
            }
            throw Failure(message: "Incorrect unread count at line \(line)")
        }
        try await checkUnread([members[3].id], open: true)
        precondition(ws.library.selected == members[1].id && ws.currentProject?.folded == false)
        try await expect(allRows)
        try await checkUnread([], open: true)
        precondition(ws.library.selected == members[3].id)
        try await checkUnread([], open: false)
        precondition(ws.openTabs.filter { item in members.contains { $0.id == item.id } }.count == 1)
    }

    private static func checkRoundNavigation(_ example: Turn, _ followUp: Turn) {
        var turn = followUp
        let member = Step(id: "member", kind: "subagent", body: "Cafe 分析", name: "", state: "ok", detail: "")
        let steer = Step(id: "guide", kind: "steer", body: "Cafe 引导", name: "", state: "sent", detail: "")
        turn.blocks.insert(member, at: 0)
        turn.blocks.append(steer)
        let turns = [example, turn]
        let all = RoundMatch.find("cafe", turns: turns, pending: [])
        let answers = RoundMatch.find("cafe", turns: turns, pending: [], scope: .answers)
        precondition(all.first?.textToCopy(turns: turns, pending: []) == followUp.prompt)
        precondition(answers.count == 2 && answers.first?.content == .step("answer"))
        precondition(answers.first?.textToCopy(turns: turns, pending: []) == example.blocks[0].body)
        let members = RoundMatch.find("", turns: turns, pending: [], scope: .members)
        precondition(members.count == 1 && members[0].textToCopy(turns: turns, pending: []) == member.body)
        var replyOnly = turn
        let reply = Step(id: "reply", kind: "subagent", body: "", name: "", state: "ok", detail: "成员的完整答复")
        replyOnly.blocks = [reply]
        let replies = RoundMatch.find("完整", turns: [replyOnly], pending: [], scope: .members)
        precondition(replies.first?.content == .memberReply(reply.id) && replies.first?.origin == "成员回复")
        precondition(replies.first?.textToCopy(turns: [replyOnly], pending: []) == reply.detail)
        precondition(RoundMatch.find("完整", turns: [replyOnly], pending: []).first == replies.first)
        let files = RoundMatch.find("guide", turns: turns, pending: [], scope: .files)
        precondition(files.first?.textToCopy(turns: turns, pending: []) == "Docs/Guide.md")
        turn.files.removeAll()
        precondition(files.first?.textToCopy(turns: [turn], pending: []) == nil)

        let pending = Submission(
            jid: steer.id, sid: turn.sid, project: turn.project, prompt: steer.body, mode: .ask,
            model: turn.model, effort: "", auto: false, attachments: [], steerTo: turn.id)
        precondition(RoundMatch.find("", turns: [], pending: [pending], scope: .prompts).isEmpty)
        let queued = RoundMatch.find("cafe", turns: [], pending: [pending], scope: .steering)
        precondition(queued.first?.textToCopy(turns: [], pending: [pending]) == steer.body)
        precondition(queued.first?.textToCopy(turns: turns, pending: []) == steer.body)

        typealias Request = RoundSearchSelection.Request
        let start = Request(session: turn.sid, term: "cafe", scope: .all, generation: 0)
        let scoped = Request(session: turn.sid, term: "cafe", scope: .answers, generation: 1)
        let refresh = Request(session: turn.sid, term: "cafe", scope: .answers, generation: 2)
        let other = Request(session: "other", term: "cafe", scope: .answers, generation: 2)
        let many = (0..<40).map { index -> Turn in
            var row = turn
            row.jid = "round-\(index)"
            return row
        }
        var prefixes: [[RoundMatch]] = []
        let hits = RoundMatch.find(
            "cafe", turns: many, pending: [], scope: .answers, cancelled: { false },
            preview: { prefixes.append($0) })
        precondition(hits.count == many.count && prefixes.map(\.count) == [1, 12])
        precondition(prefixes.allSatisfy { hits.starts(with: $0) })
        precondition(hits.first?.textToCopy(turns: Array(many.reversed()), pending: []) == example.blocks[0].body)
        var stop = false
        let cancelled = RoundMatch.find(
            "cafe", turns: many, pending: [], scope: .answers, cancelled: { stop }, preview: { _ in stop = true })
        precondition(stop && cancelled.isEmpty)
        var early = RoundSearchSelection()
        precondition(early.submit(scoped) == nil)
        precondition(early.replace(prefixes[0], for: scoped, complete: false) == hits.first)
        early.move(-1, for: scoped)
        precondition(early.submit(scoped) == nil && early.submit(scoped) == nil)
        precondition(early.replace(prefixes[1], for: scoped, complete: false) == nil)
        precondition(early.replace(hits, for: scoped) == hits.last && early.complete)
        precondition(early.submit(refresh) == nil)
        precondition(early.replace(prefixes[0], for: refresh, complete: false) == nil)
        precondition(early.replace(hits, for: refresh) == hits.last)
        var forward = RoundSearchSelection()
        forward.move(1, for: scoped)
        precondition(forward.submit(scoped) == nil)
        precondition(forward.replace(prefixes[0], for: scoped, complete: false) == nil)
        precondition(forward.replace(prefixes[1], for: scoped, complete: false) == hits[1])
        forward.move(-1, for: scoped)
        precondition(forward.replace(hits, for: scoped) == nil && forward.current == hits.first)
        var selection = RoundSearchSelection()
        selection.move(-1, for: start)
        precondition(selection.submit(start) == nil)
        precondition(selection.replace(all, for: start)?.id == example.id)
        precondition(selection.submit(scoped) == nil)
        precondition(selection.replace(answers, for: scoped)?.id == followUp.id)
        selection.move(1, for: scoped)
        precondition(selection.submit(refresh) == nil)
        precondition(selection.replace(Array(answers.reversed()), for: refresh)?.id == example.id)
        precondition(selection.selected == 0)
        selection.move(1, for: scoped)
        precondition(selection.submit(scoped) == nil)
        precondition(selection.replace(answers, for: other) == nil && selection.selected == 0)
        precondition(selection.submit(start) == nil)
        selection.cancel()
        precondition(selection.replace(all, for: start) == nil)
        precondition(selection.submit(scoped) == nil)
        precondition(selection.replace([], for: scoped) == nil && selection.current == nil)
    }
}

extension SidebarTests {
    static func checkProjectTransitions(_ ws: Workspace, window: NSWindow) async throws {
        let saved = ws.library
        defer {
            ws.query = ""
            ws.library = saved
            ws.refreshProject()
            ws.badge()
        }
        let a = Project(path: Identity.root.appendingPathComponent("导航甲").path)
        let b = Project(path: Identity.root.appendingPathComponent("导航乙").path)
        func row(_ id: String, _ project: Project, _ label: String, _ time: Double) -> Conversation {
            Conversation(
                id: id, pid: project.id, label: label, updated: time, unread: id != "a1",
                imported: HistoryOrigin(source: "codex", native: id, count: 1, partial: false, hasAssistant: true))
        }
        // Storage, tab, project and search orders are deliberately different.
        let tabs = ["b2", "a1", "a2", "b1"]
        ws.library = Library(
            projects: [a, b],
            sessions: [
                row("a2", a, "甲原名", 10), row("b1", b, "乙当前", 40),
                row("b2", b, "联调记录", 20), row("a1", a, "甲当前", 30),
            ],
            selected: "a1", notifications: false, tabOrder: tabs)
        ws.badge()

        func check(
            _ order: [String], selected: String, unread: [String] = [], pinned: [String] = [],
            search: Bool = false, press: String? = nil, line: Int = #line
        ) async throws {
            let prefix = search ? "sidebar.result." : "sidebar.session."
            var observed = ""
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(50))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                var ids = [String](), chosen = [String](), dots = [String](), pins = [String]()
                var titles = [String]()
                var button: AXUIElement?
                visitElements { element, read in
                    guard read(kAXRoleAttribute) as? String == kAXButtonRole else { return }
                    let title = read(kAXDescriptionAttribute) as? String ?? ""
                    if press == "清空搜索" && title == "清空搜索" { button = element }
                    guard let key = read(kAXIdentifierAttribute) as? String, key.hasPrefix(prefix) else { return }
                    let id = String(key.dropFirst(prefix.count))
                    ids.append(id)
                    titles.append(title)
                    if read(kAXSelectedAttribute) as? Bool == true { chosen.append(id) }
                    let details = read(kAXValueAttribute) as? String ?? ""
                    if details.contains("未读") { dots.append(id) }
                    if details.contains("置顶") { pins.append(id) }
                    if id == press { button = element }
                }
                observed = "rows \(ids) \(titles), selected \(chosen), unread \(dots), pinned \(pins)"
                guard ids == order, chosen == [selected], dots == unread, pins == pinned else { continue }
                if search {
                    precondition(ws.library.selected == "b1")
                } else {
                    guard ws.query.isEmpty, ws.selectedProjectRowID == selected,
                        titles == order.compactMap({ ws.conversation($0)?.title }) else { continue }
                    let groups = ws.conversationsByProject
                    let rows = ws.recentProjects.flatMap { groups[$0.id] ?? [] }
                    precondition(rows.map(\.id) == order && rows.filter(\.unread).map(\.id) == unread)
                    precondition(Set(ws.openTabs.filter(\.unread).map(\.id)) == Set(unread))
                    precondition(ws.library.sessions.filter { $0.unread && !$0.archived }.count == unread.count)
                }
                if let press {
                    guard let button, AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
                    else { throw Failure(message: "Cannot press \(press) at line \(line)") }
                }
                return
            }
            throw Failure(message: "Line \(line) expected \(order), got \(observed)")
        }

        let recent = ["a1", "a2", "b1", "b2"]
        let pinned = ["a2", "a1", "b1", "b2"]
        try await check(recent, selected: "a1", unread: ["a2", "b1", "b2"], press: "b1")
        try await check(recent, selected: "b1", unread: ["a2", "b2"])
        ws.toggleProjectPin("a2")
        try await check(pinned, selected: "b1", unread: ["a2", "b2"], pinned: ["a2"])
        precondition(ws.matches("甲原名").map(\.id) == ["a2"])
        ws.rename("a2", "  联调记录  ")
        precondition(ws.matches("甲原名").isEmpty && ws.conversation("a2")?.title == "联调记录")
        try await check(pinned, selected: "b1", unread: ["a2", "b2"], pinned: ["a2"])

        // Highlighting a search hit does not open it or mark it read.
        ws.query = "联调记录"
        try await check(["b2", "a2"], selected: "b2", search: true, press: "清空搜索")
        try await check(pinned, selected: "b1", unread: ["a2", "b2"], pinned: ["a2"])
        precondition(ws.openTabs.map(\.id) == tabs)
        ws.archiveProjectRow("a2")
        try await check(["a1", "b1", "b2"], selected: "b1", unread: ["b2"])
        precondition(ws.listedProjectIndex("a2") == nil && ws.openTabs.map(\.id) == ["b2", "a1", "b1"])

        // Reopen the archived, pinned hit by ID even though its title matches the other project.
        ws.query = "联调记录"
        try await check(["b2", "a2"], selected: "b2", search: true, press: "a2")
        try await check(pinned, selected: "a2", unread: ["b2"], pinned: ["a2"])
        precondition(ws.openTabs.map(\.id) == ["b2", "a1", "b1", "a2"])
        ws.toggleProjectPin("a2")
        try await check(recent, selected: "a2", unread: ["b2"])
        ws.archiveProjectRow("a2")
        try await check(["a1", "b1", "b2"], selected: "b1", unread: ["b2"])
        ws.moveSelection(1)
        try await check(["a1", "b1", "b2"], selected: "b2")
    }

    private static func checkLongSourceJump(
        _ host: NSHostingView<SourcePreview>, controls: SourcePreviewControls, editor: () -> NSTextView?
    ) async throws {
        // The middle line forces non-contiguous layout and spans many visual rows.
        let prefix = "开始🙂\r\n"
        let suffix = "所选尾部🙂e\u{301}"
        let long = String(repeating: "x", count: 200_001) + suffix
        let last = "最后一行 中文  "
        let page = SourceLines(prefix + long + "\r\n" + last, firstLine: 4001)
        let lastOffset = prefix.utf16.count + long.utf16.count + 2
        var fragments: [SourceFragment] = []
        var quotedPath = ""
        func jump(_ path: String, line: Int, offset: Int, expected: String) async throws -> NSTextView {
            host.rootView = SourcePreview(source: page, filename: path, line: line, controls: controls) {
                quotedPath = path
                fragments = $0
            }
            for _ in 0..<25 {
                host.layoutSubtreeIfNeeded()
                host.window?.displayIfNeeded()
                if let text = editor(), text.selectedRange() == NSRange(location: offset, length: 0),
                    let manager = text.layoutManager, let container = text.textContainer,
                    let scroll = text.enclosingScrollView
                {
                    let glyph = manager.glyphIndexForCharacter(at: offset)
                    let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                    let point = NSPoint(
                        x: rect.midX + text.textContainerOrigin.x, y: rect.midY + text.textContainerOrigin.y)
                    if !rect.isEmpty && scroll.documentVisibleRect.contains(point) {
                        fragments.removeAll()
                        controls.quote()
                        guard quotedPath == path, fragments.count == 1, fragments[0].first == line,
                            fragments[0].last == line, fragments[0].text.utf16.elementsEqual(expected.utf16)
                        else { throw Failure(message: "Wrong source quote after jumping to \(path):\(line)") }
                        return text
                    }
                }
                try await Task.sleep(for: .milliseconds(30))
            }
            throw Failure(message: "Source caret or requested glyph was not visible at \(path):\(line)")
        }

        let path = "甲 组/启动 页面.swift"
        _ = try await jump(path, line: 4003, offset: lastOffset, expected: last)
        let text = try await jump(path, line: 4002, offset: prefix.utf16.count, expected: long)
        let selection = suffix + "\r\n" + last
        text.setSelectedRange(NSRange(location: lastOffset - 2 - suffix.utf16.count, length: selection.utf16.count))
        controls.quote()
        guard fragments.count == 1, fragments[0].first == 4002, fragments[0].last == 4003,
            fragments[0].text.utf16.elementsEqual(selection.utf16)
        else { throw Failure(message: "Selection across a long line and EOF lost its text or absolute lines") }

        // Identical text, basename and line number do not make this the same file.
        _ = try await jump("乙 组/启动 页面.swift", line: 4002, offset: prefix.utf16.count, expected: long)
    }
}

extension SidebarTests {
    private static func checkPatchReview(_ template: Turn) {
        let patch = "@@ -9,3 +19,3 @@\n 左\n-旧🙂\n+新\u{2028}段\n 尾\n@@ -400,0 +411,2 @@\n+二\n+末\n"
        let rows = ReviewLine.parse(patch)
        let gutter = ReviewLine.Gutter(rows)
        let displayed = DiffText.format(patch, dark: false).string as NSString
        precondition(displayed.isEqual(to: DiffText.format(patch, dark: true).string))
        var layout = ReviewLayout()
        var offset = 0
        for (i, row) in rows.enumerated() {
            layout.append(row, at: offset, columns: gutter.columns)
            let code = NSMaxRange(layout.gutters[i])
            let count = row.text.utf16.count
            precondition(displayed.substring(with: NSRange(location: code, length: count)) == row.text)
            offset = code + count + 1
        }
        precondition(offset == displayed.length && layout.changes == [2, 6])
        let first = NSMaxRange(layout.gutters[2])
        let second = NSMaxRange(layout.gutters[6])
        precondition(layout.step(from: 0, forward: true) == 2)
        precondition(layout.step(from: first, forward: true) == 6)
        precondition(layout.step(from: first, forward: false) == 6)
        precondition(layout.step(from: second, forward: true) == 2)
        precondition(layout.step(from: second, forward: false) == 2)
        precondition(layout.row(at: displayed.range(of: "段").location) == 3)
        precondition(layout.row(at: second - 1) == 6 && layout.row(at: second) == 6)
        precondition(ReviewLayout().step(from: 0, forward: true) == nil)

        var turn = template
        turn.merge = "partial"
        turn.files = ["甲", "乙", "丙", "丁", "戊", "图"].map {
            Change(path: $0, kind: "modified", plus: 1, minus: 1, binary: $0 == "图")
        }
        turn.conflicts = ["乙", "丁", "图"]
        turn.written = ["甲"]
        let selected = turn.reviewConflict(at: "丁")
        precondition(selected?.conflictedFiles.map(\.path) == ["丁"])
        precondition(selected?.sid == turn.sid && selected?.id == turn.id && selected?.agent == turn.agent)
        precondition(turn.conflicts == ["乙", "丁", "图"])
        precondition(turn.reviewConflict(at: "图") == nil && turn.reviewConflict(at: "甲") == nil)
        let cache = ReviewFileIndex.Cache()
        var input = ReviewFileIndex.Input(
            files: turn.files, conflicts: turn.conflicts, written: turn.written, annotated: [],
            query: "", scope: .all, pending: ["乙", "丁", "戊", "图"], merge: turn.merge)
        let index = cache.resolve(input)
        precondition(index.writeback("甲") == .written && index.writeback("乙") == .conflict)
        precondition(index.writeback("丙") == .matched && index.writeback("戊") == .pending)
        input.pending = nil
        precondition(cache.resolve(input).writeback("丙") == .unreported)
        input.merge = "applied"
        precondition(cache.resolve(input).writeback("丙") == .matched)
        let undo = ReviewFileIndex(
            files: turn.files, conflicts: ["甲"], written: turn.written, annotated: [],
            query: "", scope: .written, merge: "undoConflict")
        precondition(undo.writeback("甲") == .undoConflict && undo.rows.map(\.path) == ["甲"])
        turn.merge = "undoConflict"
        precondition(turn.reviewConflict(at: "乙") == nil)
    }
}

private extension SidebarTests {
    static func checkQueuedSidebarRequests(_ ws: Workspace, window: NSWindow, template: Turn) async throws {
        let saved = ws.library
        let ready = ws.ready
        let project = Project(path: Identity.root.appendingPathComponent("排队测试").path)
        let solo = Conversation(pid: project.id, label: "单人排队")
        let peer = Conversation(pid: project.id, label: "小组排队")
        let member = Conversation(pid: project.id, label: "组员")
        let rows = [solo, peer, member]
        ws.ready = false
        ws.library = Library(projects: [project], sessions: rows, notifications: false)
        defer {
            ws.revealTurnID = nil
            ws.library.selected = nil
            for row in rows { ws.deleteConversation(row.id) }
            ws.library = saved
            ws.ready = ready
            ws.refreshProject()
            ws.badge()
        }
        let group = Identity.new()
        func frame(_ row: Conversation, _ phase: String) -> Turn {
            var item = template
            item.sid = row.id
            item.jid = Identity.new()
            item.project = project.path
            item.groupID = row.id == solo.id || phase == "queued" ? nil : group
            item.provider = "codex"
            item.phase = phase
            item.started = phase == "queued" ? 20 : 10
            item.ended = item.done ? 11 : 0
            item.files = []
            return item
        }
        func receive(_ item: Turn) { ws.receive(Event(kind: "turn", turn: item)) }
        func press(_ row: Conversation, status: String, target: Turn) async throws {
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(50))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                var button: AXUIElement?
                visitElements { element, read in
                    guard read(kAXRoleAttribute) as? String == kAXButtonRole,
                        read(kAXIdentifierAttribute) as? String == "sidebar.session." + row.id,
                        (read(kAXValueAttribute) as? String)?.contains(status) == true else { return }
                    button = element
                }
                guard let button else { continue }
                guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success,
                    ws.library.selected == target.sid && ws.revealTurnID == target.id
                else { throw Failure(message: "\(row.title) \(status) opened the wrong turn") }
                return
            }
            throw Failure(message: "\(row.title) did not show \(status) before its queued follow-up")
        }

        receive(frame(peer, "run"))
        for row in [solo, member] {
            let visible = row.id == solo.id ? solo : peer
            var item = frame(row, "done")
            item.questions = [ModelQuestion(id: "q", question: "选哪种？", options: ["甲", "乙"])]
            receive(item)
            receive(frame(row, "queued"))
            try await press(visible, status: "待回复", target: item)
            var approval = frame(row, "run")
            approval.codexApproval = CodexApproval(id: "a", title: "运行检查", detail: "", choices: [])
            receive(approval)
            try await press(visible, status: "待批准", target: approval)
            approval.codexApproval = nil
            receive(approval)
            try await press(visible, status: "待回复", target: item)
        }
    }
}

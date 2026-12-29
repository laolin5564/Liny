import AppKit
import SwiftUI

struct SidebarSearch {
    var loaded: (term: String, revision: UInt64, rows: [Conversation])? {
        didSet {
            // A late, shorter snapshot must not clamp arrow keys entered before Return.
            if let submitted, let loaded, submitted.term == loaded.term, loaded.revision < submitted.minimumRevision {
                self.loaded = oldValue
                return
            }
            guard let loaded, let cursor, cursor.term == loaded.term, !loaded.rows.isEmpty else {
                self.cursor = nil
                return
            }
            // Streaming can reorder results. Keep the chosen conversation, not its rank.
            let index: Int
            if let id = cursor.id, !loaded.rows.indices.contains(cursor.index) || loaded.rows[cursor.index].id != id {
                guard let found = Self.movedIndex(of: id, near: cursor.index, in: loaded.rows) else {
                    self.cursor = nil
                    return
                }
                index = found
            } else if cursor.fromEnd {
                index = max(0, loaded.rows.count - 1 - cursor.index)
            } else {
                index = min(cursor.index, loaded.rows.count - 1)
            }
            self.cursor = (loaded.term, index, loaded.rows[index].id, false)
        }
    }
    private var cursor: (term: String, index: Int, id: String?, fromEnd: Bool)?
    private var keySequence: UInt64 = 0
    private(set) var submitted: (term: String, minimumRevision: UInt64, id: String?)?

    struct Navigation: Equatable {
        let id: String
        let sequence: UInt64
    }

    var highlightedID: String? { cursor?.id ?? loaded?.rows.first?.id }
    var navigationIndex: Int? { cursor?.id == nil ? nil : cursor?.index }
    // Changes on a keystroke, including one received before the results arrive.
    // A streaming reorder may change the rank without asking to scroll.
    var navigation: Navigation? {
        guard let id = cursor?.id else { return nil }
        return Navigation(id: id, sequence: keySequence)
    }

    private static func movedIndex(of id: String, near index: Int, in rows: [Conversation]) -> Int? {
        // A single incoming update normally moves the chosen row to the top
        // or shifts it by one. Batched edits can change arbitrary ranks.
        if rows.first?.id == id { return 0 }
        if rows.indices.contains(index + 1), rows[index + 1].id == id { return index + 1 }
        if rows.indices.contains(index - 1), rows[index - 1].id == id { return index - 1 }
        return rows.firstIndex { $0.id == id }
    }

    mutating func moveToEdge(last: Bool, for term: String) {
        guard !term.isEmpty else { return }
        if let loaded, loaded.term == term {
            move(last ? loaded.rows.count : -loaded.rows.count, for: term)
            return
        }
        // An early End, Up, Return must open the penultimate result, not the first.
        submitted = nil
        keySequence &+= 1
        cursor = (term, 0, nil, last)
    }

    mutating func move(_ delta: Int, for term: String) {
        guard !term.isEmpty else { return }
        submitted = nil
        keySequence &+= 1
        let position = cursor?.term == term ? (cursor?.index ?? 0) : 0
        guard let loaded, loaded.term == term else {
            // Fast arrows can arrive before the background query finishes.
            let fromEnd = cursor?.term == term && cursor?.fromEnd == true
            cursor = (term, max(0, position + (fromEnd ? -delta : delta)), nil, fromEnd)
            return
        }
        guard !loaded.rows.isEmpty else { return }
        let index = min(max(0, position + delta), loaded.rows.count - 1)
        cursor = (term, index, loaded.rows[index].id, false)
    }

    mutating func cancelSubmission() { submitted = nil }

    mutating func changingTerm(to term: String) {
        if submitted?.term != term { submitted = nil }
        if cursor?.term != term { cursor = nil }
    }

    @MainActor mutating func submit(_ term: String, in ws: Workspace) -> String? {
        changingTerm(to: term)
        // The first row is visibly selected even without an arrow keystroke.
        // Keep Return attached to it while a newer snapshot is in flight.
        if cursor == nil, let loaded, loaded.term == term, let first = loaded.rows.first {
            cursor = (term, 0, first.id, false)
        }
        submitted = (term, ws.searchRevision, cursor?.id)
        return takeSelection(in: ws)
    }

    @MainActor mutating func takeSelection(in ws: Workspace) -> String? {
        // Wait for everything received before Return. Later streaming updates
        // must not keep moving the target or consume a second selection.
        guard let submitted, let loaded, loaded.term == submitted.term,
            loaded.revision >= submitted.minimumRevision
        else { return nil }
        self.submitted = nil
        if let id = submitted.id ?? cursor?.id {
            guard id == highlightedID, ws.conversation(id) != nil else { return nil }
            return id
        }
        return loaded.rows.first(where: { ws.conversation($0.id) != nil })?.id
    }
}

/// Locate the selected conversation only in its project. Unsent drafts don't
/// have a sidebar position, and pins don't consume a page of recent items.
struct SidebarLocation {
    let project: Project
    let row: Conversation
    let index: Int

    // The off-page shortcut must not reuse a real row's identity after collapse.
    var shortcutID: String { "sidebar.shortcut." + row.id }

    init?(_ row: Conversation?, project: Project?, groups: [String: [Conversation]], cachedIndex: Int? = nil) {
        guard let row, let project, row.pid == project.id, !row.archived, !project.hidden,
            let items = groups[project.id]
        else { return nil }
        self.project = project
        self.row = row
        if let cachedIndex, items.indices.contains(cachedIndex), items[cachedIndex].id == row.id {
            index = cachedIndex
        } else {
            guard let found = Self.index(of: row, in: items) else { return nil }
            index = found
        }
    }

    // Workspace orders each project by pin, then descending update time.
    // A journal import can give many conversations the same timestamp.
    private static func index(of row: Conversation, in items: [Conversation]) -> Int? {
        if items.first?.id == row.id { return 0 }
        var low = 0
        var high = items.count
        while low < high {
            let mid = low + (high - low) / 2
            let candidate = items[mid]
            if candidate.id == row.id { return mid }
            let precedes = candidate.pinned != row.pinned ? candidate.pinned : candidate.updated > row.updated
            if precedes {
                low = mid + 1
            } else {
                high = mid
            }
        }
        while low < items.count, items[low].pinned == row.pinned, items[low].updated == row.updated {
            if items[low].id == row.id { return low }
            low += 1
        }
        return nil
    }

    static func pinnedCount(in items: [Conversation]) -> Int {
        guard items.first?.pinned == true else { return 0 }
        guard items.last?.pinned == false else { return items.count }
        var low = 1
        var high = items.count - 1
        while low < high {
            let mid = low + (high - low) / 2
            if items[mid].pinned { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func limit(in items: [Conversation], pageSize: Int) -> Int {
        let pins = Self.pinnedCount(in: items)
        let page = max(0, index - pins) / pageSize + 1
        return min(items.count - pins, page * pageSize)
    }
}

/// Coalesce requests during layout. A row picked directly in the sidebar is
/// already visible. An explicit locate must survive unfolding that project.
struct SidebarScroll {
    enum Target: Equatable {
        case row(String)
        case center(String)
        case project(String, selection: String?)
    }

    private var shown: String?
    private(set) var pending: Target?

    mutating func follow(_ id: String?) {
        guard shown != id else { return }
        shown = id
        pending = id.map(Target.row)
    }

    mutating func clicked(_ id: String) {
        shown = id
        pending = nil
    }

    mutating func locate(_ id: String) {
        shown = id
        pending = .center(id)
    }

    mutating func collapse(_ pid: String, selection: String?) {
        pending = .project(pid, selection: selection)
    }

    mutating func take(_ request: Target, selected: String?, searching: Bool, folded: Bool) -> Bool {
        guard pending == request else { return false }
        pending = nil
        guard !searching else { return false }
        switch request {
        case .row(let id), .center(let id): return selected == id && !folded
        case .project(_, let previous): return selected == previous
        }
    }
}

// Use shared array storage only as a fast positive match. A different buffer
// always recomputes, without comparing drafts, attachments or pending prompts.
private func sidebarSharesStorage<T>(_ a: [T], _ b: [T]) -> Bool {
    guard a.count == b.count else { return false }
    return a.withUnsafeBufferPointer { left in
        b.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
    }
}

private final class SidebarIndex {
    struct Projects {
        let visible: [Project]
        let byID: [String: Project]
    }

    private var source = [Project]()
    private var projects = Projects(visible: [], byID: [:])

    func folders(_ rows: [Project]) -> Projects {
        if !sidebarSharesStorage(source, rows) {
            source = rows
            projects = Projects(
                visible: rows.filter { !$0.hidden },
                byID: Dictionary(rows.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
        }
        return projects
    }

    // A delta in one group must not rescan the outbox for every other
    // visible member. The focus also depends on earlier running turns.
    private struct Entry {
        let team: ConversationTeam
        let revisions: [UInt64?]
        let focus: ConversationTeam.Focus
    }
    private weak var owner: Workspace?
    private var pending = [Submission]()
    private var sessionCount = 0
    private var teams = [String: Entry]()

    // Drop a completed outbox even if the last team is now folded or gone.
    @MainActor func prepare(_ ws: Workspace) {
        guard !teams.isEmpty else { return }
        if owner !== ws || sessionCount != ws.library.sessions.count
            || !sidebarSharesStorage(pending, ws.library.pending)
        {
            teams = [:]
            pending = []
        }
    }

    @MainActor func focus(_ team: ConversationTeam, in ws: Workspace) -> ConversationTeam.Focus {
        if teams.isEmpty {
            owner = ws
            sessionCount = ws.library.sessions.count
            pending = ws.library.pending
        }
        if let entry = teams[team.primary], entry.team == team,
            team.members.indices.allSatisfy({ entry.revisions[$0] == ws.historyRevision(team.members[$0]) })
        {
            return entry.focus
        }
        let focus = team.focus(in: ws)
        teams[team.primary] = Entry(
            team: team, revisions: team.members.map { ws.historyRevision($0) }, focus: focus)
        return focus
    }
}

struct Sidebar: View {
    @EnvironmentObject private var ws: Workspace
    @FocusState private var searching: Bool
    private struct TreeTarget: Identifiable {
        let project: Project
        var initialSelection: String?
        var id: String { project.id }
    }
    @State private var tree: TreeTarget?
    @State private var recentLimits: [Project.ID: Int] = [:]
    private let pageSize = 5
    private struct SearchRequest: Equatable {
        let term: String
        let refresh: UInt64
    }
    private struct SearchProject {
        let name: String
        let path: String
    }
    @State private var refresh: UInt64 = 0
    @State private var search = SidebarSearch()
    @State private var loading = false
    @State private var scroll = SidebarScroll()
    @State private var index = SidebarIndex()
    @State private var searchProjects: [String: SearchProject] = [:]

    var body: some View {
        ScrollViewReader { reader in sidebar(reader) }
            .sheet(item: $tree) { target in
                ConversationTreeView(ws: ws, project: target.project, initialSelection: target.initialSelection)
            }
    }

    private func sidebar(_ reader: ScrollViewProxy) -> some View {
        let term = ws.query.trimmed
        index.prepare(ws)
        let groups = term.isEmpty ? ws.conversationsByProject : [:]
        let location = term.isEmpty ? currentLocation(in: groups) : nil
        return VStack(spacing: 0) {
            HStack(spacing: 5) {
                Spacer()
                if let location {
                    IconAction("scope", "定位当前对话", size: 13) {
                        locate(location.row.id)
                    }.accessibilityIdentifier("sidebar.locate")
                }
                IconAction("sidebar.left", "隐藏侧栏  ⌘B") { ws.sidebarVisible = false }
            }.padding(.trailing, 12).frame(height: 51).background(WindowDragArea())

            VStack(spacing: 2) {
                Button {
                    ws.newConversation()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "square.and.pencil").frame(width: 17)
                        Text("新对话").font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Text("⌘N").font(.system(size: 11)).foregroundStyle(Ink.hint)
                    }.padding(.horizontal, 10).frame(height: 34)
                }.buttonStyle(HoverStyle())
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").frame(width: 17).foregroundStyle(Ink.muted)
                    TextField("搜索对话", text: $ws.query, prompt: Text("搜索对话").foregroundStyle(Ink.muted))
                        .textFieldStyle(.plain).focused($searching)
                        .accessibilityIdentifier("sidebar.search")
                        .accessibilityHint("上下键选择，翻页键移动 \(pageSize) 条，Home 和 End 跳到首尾，回车打开，Esc 退出搜索")
                        .onKeyPress(keys: [.downArrow, .upArrow, .pageDown, .pageUp, .home, .end], action: moveResult)
                        .onSubmit {
                            let term = ws.query.trimmed
                            guard !term.isEmpty else { return }
                            if let id = search.submit(term, in: ws) {
                                ws.select(id)
                            } else if !loading, search.submitted != nil {
                                refresh = ws.searchRevision
                            }
                        }.onExitCommand { clearSearch(keepFocus: false) }
                    if !ws.query.isEmpty {
                        IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 20) {
                            clearSearch(keepFocus: true)
                        }
                    } else if !searching {
                        Text("⌘K").font(.system(size: 11)).foregroundStyle(Ink.hint)
                    }
                }.padding(.horizontal, 10).frame(height: 32)
                    .background(
                        searching || !term.isEmpty ? Ink.input : Color.clear, in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(searching ? Ink.accent : Ink.rim))
                    .contentShape(Rectangle()).onTapGesture { searching = true }
            }.padding(.horizontal, 12).padding(.bottom, 6)
            ScrollView {
                if term.isEmpty {
                    VStack(spacing: 1) { toolRows }.padding(.horizontal, 12)
                }
                LazyVStack(alignment: .leading, spacing: 2) {
                    if term.isEmpty {
                        projects(sessions: groups, location: location)
                    } else {
                        searchResults(term)
                    }
                }.padding(.horizontal, 12).padding(.top, term.isEmpty ? 15 : 4).padding(.bottom, 14)
            }
            .onChange(of: location?.row.id, initial: true) { _, id in scroll.follow(id) }
            .task(id: scroll.pending) {
                guard let request = scroll.pending else { return }
                await Task.yield()
                guard !Task.isCancelled,
                    scroll.take(
                        request, selected: ws.selectedProjectRowID, searching: !ws.query.trimmed.isEmpty,
                        folded: ws.currentProject?.folded == true)
                else { return }
                switch request {
                case .row(let id):
                    // A completed background turn may have just pushed the selected
                    // row onto another page while SwiftUI was laying out the list.
                    let groups = ws.conversationsByProject
                    if let location = currentLocation(in: groups), let items = groups[location.project.id],
                        location.index >= SidebarLocation.pinnedCount(in: items)
                            + (recentLimits[location.project.id] ?? pageSize)
                    {
                        reader.scrollTo(location.shortcutID)
                    } else {
                        reader.scrollTo(id)
                    }
                case .center(let id): reader.scrollTo(id, anchor: .center)
                case .project(let pid, _): reader.scrollTo(pid)
                }
            }
            .onChange(of: term.isEmpty ? [] : ws.library.projects, initial: true) { _, projects in
                searchProjects = Dictionary(
                    projects.lazy.map { ($0.id, SearchProject(name: $0.name, path: $0.path)) },
                    uniquingKeysWith: { first, _ in first })
            }
            .onChange(of: term) { _, value in
                if !value.isEmpty { reader.scrollTo("sidebar.search.top", anchor: .top) }
            }
            .task(id: search.navigation) {
                guard let navigation = search.navigation, search.loaded?.term == term else { return }
                // The first keystrokes can precede insertion of the lazy result rows.
                await Task.yield()
                guard !Task.isCancelled, navigation == search.navigation, ws.query.trimmed == term else { return }
                reader.scrollTo("sidebar.result." + navigation.id)
            }
            footer
        }
        .font(.system(size: 13))
        .task(id: SearchRequest(term: term, refresh: refresh)) {
            let term = ws.query.trimmed
            search.changingTerm(to: term)
            if term.isEmpty {
                loading = false
                search.loaded = nil
                return
            }
            loading = true
            // Let one search finish even while a model is streaming. A changing
            // term cancels it immediately, whereas new messages queue one refresh.
            repeat {
                let revision = ws.searchRevision
                guard let rows = await ws.searchInBackground(term), !Task.isCancelled, ws.query.trimmed == term else {
                    return
                }
                search.loaded = (term, revision, rows)
                if searching, let id = search.takeSelection(in: ws) {
                    loading = false
                    ws.select(id)
                    return
                }
                if revision == ws.searchRevision { break }
            } while !Task.isCancelled
            if !Task.isCancelled { loading = false }
        }
        .onChange(of: ws.searchRevision) { _, revision in
            if !loading && !ws.query.trimmed.isEmpty { refresh = revision }
        }
        .onChange(of: searching) { _, focused in if !focused { search.cancelSubmission() } }
        .onChange(of: ws.searchID) { _, _ in focusSearch() }
        .onAppear { if ws.searchRequested { focusSearch() } }
    }

    private func clearSearch(keepFocus: Bool) {
        search.changingTerm(to: "")
        ws.query = ""
        searching = keepFocus
        if !keepFocus { ws.focusID += 1 }
    }

    private func moveResult(_ key: KeyPress) -> KeyPress.Result {
        let term = ws.query.trimmed
        guard !term.isEmpty, key.modifiers.intersection([.shift, .command, .option, .control]).isEmpty,
            (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
        else { return .ignored }
        switch key.key {
        case .home, .end: search.moveToEdge(last: key.key == .end, for: term)
        case .pageDown: search.move(pageSize, for: term)
        case .pageUp: search.move(-pageSize, for: term)
        case .downArrow: search.move(1, for: term)
        case .upArrow: search.move(-1, for: term)
        default: return .ignored
        }
        return .handled
    }

    @ViewBuilder private var toolRows: some View {
        if ws.shows(.discovery) {
            navigation("bubble.left.and.text.bubble.right", "已有会话与项目", "⌥⌘O") { ws.showDiscovery() }
        }
        if ws.shows(.inbox) {
            let running = ws.runningCount
            Button {
                ws.tasksOpen = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "tray").frame(width: 17)
                    Text("任务收件箱")
                    Spacer()
                    if running > 0 {
                        Waiting(size: 10)
                        Text("\(running)").monospacedDigit().foregroundStyle(Ink.muted)
                    } else {
                        Text("⌘J").font(.system(size: 11)).foregroundStyle(Ink.hint)
                    }
                }.padding(.horizontal, 10).frame(height: 33)
            }.buttonStyle(HoverStyle())
        }
        if ws.shows(.board) { navigation("rectangle.split.3x1", "任务看板", "⇧⌘K") { ws.boardOpen = true } }
        if ws.shows(.routines) {
            let enabled = ws.routines.lazy.filter(\.enabled).count
            Button {
                ws.routinesOpen = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "clock.arrow.2.circlepath").frame(width: 17)
                    Text("定时任务")
                    Spacer()
                    if enabled > 0 {
                        Text(String(enabled)).monospacedDigit().foregroundStyle(
                            Ink.muted)
                    } else {
                        Text("⇧⌘J").font(.system(size: 11)).foregroundStyle(Ink.hint)
                    }
                }.padding(.horizontal, 10).frame(height: 33)
            }.buttonStyle(HoverStyle())
        }
        if ws.shows(.team) { navigation("person.2", "多人协作", "⇧⌘T") { ws.prepareTeam() } }
        if ws.shows(.bots) {
            navigation("person.crop.square", "我的 Bot", String(ws.bots.count)) { ws.settingsPage = .bots }
        }
        if ws.shows(.phone) { PhoneShortcut(phone: ws.phone) { ws.settingsPage = .phone } }
        if ws.shows(.tools) {
            navigation("desktopcomputer", "电脑与 MCP 工具", "⌥⌘M") { ws.settingsPage = .tools }
        }
        if ws.shows(.files) { navigation("doc.text.magnifyingglass", "快速打开文件", "⌘P") { ws.showProjectTool(.files) } }
        if ws.shows(.actions) { navigation("bolt", "快捷操作", "⇧⌘P") { ws.quickActionsOpen = true } }
        if ws.shows(.browser) { navigation("safari", "网页预览", "⇧⌘E") { ws.toggleWeb() } }
        if ws.shows(.trees) { navigation("arrow.triangle.branch", "Git 工作树", "⇧⌘G") { ws.showProjectTool(.trees) } }
        if ws.shows(.usage) { navigation("chart.bar", "用量统计", "⇧⌘U") { ws.usageOpen = true } }
    }

    private func navigation(_ symbol: String, _ title: String, _ detail: String, _ action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 17)
                Text(title).lineLimit(1).minimumScaleFactor(0.92).frame(maxWidth: .infinity, alignment: .leading)
                Text(detail).font(.system(size: 11)).foregroundStyle(Ink.hint).fixedSize()
            }.padding(.horizontal, 10).frame(height: 32)
        }.buttonStyle(HoverStyle())
    }
    private func focusSearch() {
        DispatchQueue.main.async {
            guard ws.searchRequested else { return }
            if searching, let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                editor.isFieldEditor, !editor.hasMarkedText(), editor.string == ws.query
            {
                editor.selectAll(nil)
            }
            searching = true
            ws.searchRequested = false
        }
    }

    private func currentLocation(in groups: [String: [Conversation]]) -> SidebarLocation? {
        // Reading the groups also builds project-local positions. Drafts have no slot.
        guard let sid = ws.selectedProjectRowID, let slot = ws.listedProjectIndex(sid),
            let pid = ws.current?.pid, let project = index.folders(ws.library.projects).byID[pid],
            let items = groups[pid], items.indices.contains(slot), items[slot].id == sid
        else { return nil }
        return SidebarLocation(items[slot], project: project, groups: groups, cachedIndex: slot)
    }

    private func openUnread(in pid: String) {
        // Group rows aggregate unread flags. Open a member that actually has
        // unread work, leaving other members and their unread flags alone.
        guard index.folders(ws.library.projects).byID[pid]?.hidden == false,
            let row = ws.conversationsByProject[pid]?.first(where: { $0.unread })
        else { return }
        let candidates = ws.conversationTeam(row.id)?.members ?? [row.id]
        guard let sid = candidates.first(where: { id in
            guard let item = ws.conversation(id) else { return false }
            return item.pid == pid && !item.archived && item.unread
        }) else { return }
        ws.selectSidebarConversation(sid)
        locate(row.id)
    }

    private func locate(_ id: String) {
        let groups = ws.conversationsByProject
        guard let location = currentLocation(in: groups), location.row.id == id else { return }
        let pid = location.project.id
        guard let items = groups[pid] else { return }
        if location.project.folded { ws.toggleFold(pid) }
        let limit = location.limit(in: items, pageSize: pageSize)
        if limit > (recentLimits[pid] ?? pageSize) { recentLimits[pid] = limit }
        scroll.locate(location.row.id)
    }

    private func projects(sessions: [String: [Conversation]], location: SidebarLocation?) -> some View {
        let projects = index.folders(ws.library.projects).visible
        let currentProject = ws.current?.pid
        return Group {
            HStack(spacing: 6) {
                Text("项目").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.muted)
                if projects.count > 1 {
                    Text("\(projects.count)").font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.muted)
                }
                Spacer()
                IconAction("square.and.arrow.down", "导入项目与会话  ⌥⌘O", size: 13, length: 24) { ws.showDiscovery() }
                IconAction("folder.badge.plus", "打开项目  ⌘O", size: 13, length: 24) { ws.chooseProject() }
            }.padding(.leading, 10).padding(.trailing, 5).padding(.bottom, 3)
            if projects.isEmpty {
                Button {
                    ws.chooseProject()
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "plus").font(.system(size: 13)).frame(width: 17)
                        Text("打开项目")
                        Spacer()
                        Text("⌘O").font(.system(size: 11))
                    }.foregroundStyle(Ink.muted).padding(.horizontal, 10).frame(height: 32)
                }.buttonStyle(HoverStyle())
            }
            ForEach(projects) { project in
                let items = sessions[project.id] ?? []
                // Only rows after the pins are paged.
                let pinnedCount = project.folded ? 0 : SidebarLocation.pinnedCount(in: items)
                let recentCount = items.count - pinnedCount
                let limit = recentLimits[project.id] ?? pageSize
                let visibleCount = pinnedCount + limit
                FolderHeader(
                    ws: ws, project: project, current: project.id == currentProject, items: items,
                    openUnread: { openUnread(in: project.id) }, openTree: { tree = TreeTarget(project: project) }
                ).equatable().id(project.id)
                    .onChange(of: project.folded ? 0 : recentCount, initial: true) { _, count in
                        if count < limit && limit > pageSize {
                            recentLimits[project.id] = count > pageSize ? count : nil
                        }
                    }
                if !project.folded {
                    ForEach(items.prefix(visibleCount)) { session in
                        SessionRow(ws: ws, item: SidebarLabel(session, in: ws, index: index), scroll: $scroll) {
                            let id = ws.selectedProjectRowID == session.id ? ws.library.selected : session.id
                            tree = TreeTarget(project: project, initialSelection: id)
                        }.equatable().id(session.id)
                    }
                    if let location, location.project.id == project.id, location.index >= visibleCount {
                        // Keep the normal page intact when a tab or search opens an older conversation.
                        Button {
                            locate(location.row.id)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "scope").font(.system(size: 12)).foregroundStyle(Ink.accent)
                                Text(verbatim: location.row.title).font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                Text("第 \(location.index + 1) 条").font(.system(size: 11)).monospacedDigit()
                                    .foregroundStyle(Ink.muted).fixedSize()
                            }.padding(.leading, 20).padding(.trailing, 10).frame(height: ws.library.compact ? 26 : 31)
                        }.buttonStyle(.plain)
                            .background(Ink.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                            .accessibilityLabel("展开到当前对话").accessibilityValue(location.row.title)
                            .accessibilityAddTraits(.isSelected)
                            .help("展开并定位到第 \(location.index + 1) 条「\(location.row.title)」").id(location.shortcutID)
                    }
                    if recentCount > pageSize {
                        HStack(spacing: 2) {
                            if recentCount > limit {
                                let remaining = recentCount - limit
                                pageButton("显示更多", "chevron.down", remaining: limit == pageSize ? remaining : nil) {
                                    recentLimits[project.id] = min(recentCount, limit + pageSize)
                                }
                                .help("还有 \(remaining) 个对话")
                            }
                            if limit > pageSize {
                                pageButton("收起", "chevron.up") {
                                    recentLimits[project.id] = nil
                                    scroll.collapse(project.id, selection: ws.selectedProjectRowID)
                                }
                            }
                        }
                    } else if items.isEmpty {
                        Button {
                            ws.newConversation(project.id)
                        } label: {
                            Text("新建对话").font(.system(size: 12)).foregroundStyle(Ink.muted)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 41).frame(
                                    height: 28)
                        }.buttonStyle(HoverStyle())
                    }
                }
                Spacer().frame(height: 9)
            }
        }
    }

    private func pageButton(_ title: String, _ symbol: String, remaining: Int? = nil, action: @escaping () -> Void)
        -> some View
    {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 10, weight: .medium)).frame(width: 14)
                Text(title).font(.system(size: 12)).fixedSize()
                if let remaining {
                    Spacer(minLength: 0)
                    Text("还有 \(remaining) 条").font(.system(size: 11)).monospacedDigit()
                        .lineLimit(1).padding(.trailing, 9)
                }
            }
            .foregroundStyle(Ink.muted)
            .padding(.leading, 20).frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: ws.library.compact ? 26 : 28)
        }
        .buttonStyle(HoverStyle())
        .accessibilityLabel(title)
    }

    private func searchResults(_ term: String) -> some View {
        let waiting = search.loaded?.term != term
        let matches = waiting ? [] : (search.loaded?.rows ?? [])
        let chosen = search.highlightedID
        let position = search.navigationIndex.map { "\($0 + 1) / \(matches.count)" }
        return Group {
            navigation("bubble.left.and.text.bubble.right", "已有会话与项目", "⌥⌘O") { ws.showDiscovery(term) }
                .help("用当前关键词搜索已有会话与项目")
                .id("sidebar.search.top")
            if waiting || !matches.isEmpty {
                HStack(spacing: 4) {
                    Text(waiting ? "正在搜索…" : (position ?? "搜索结果  \(matches.count)"))
                        .font(.system(size: 12, weight: .medium)).monospacedDigit().layoutPriority(1)
                    Spacer(minLength: 0)
                    if !matches.isEmpty {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.up.arrow.down")
                                Text("选择")
                                Image(systemName: "return").padding(.leading, 2)
                                Text("打开")
                            }
                            Label("打开", systemImage: "return")
                            Image(systemName: "return")
                        }.accessibilityHidden(true)
                    }
                }.font(.system(size: 11)).foregroundStyle(Ink.muted).lineLimit(1)
                    .padding(.horizontal, 9).padding(.top, 10).padding(.bottom, 5)
            }
            ForEach(matches) { item in
                let selected = item.id == chosen
                let project = searchProjects[item.pid]
                Button {
                    ws.select(item.id)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        SidebarHit(text: item.title, term: term).equatable()
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 5) {
                            SidebarHit(text: project?.name ?? "", term: term).equatable()
                                .lineLimit(1).truncationMode(.middle)
                            if item.archived { Text("已归档").fixedSize() }
                            Spacer(minLength: 0)
                            SidebarTime(updated: item.updated).equatable()
                        }.font(.system(size: 11)).foregroundStyle(Ink.muted)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 7)
                }.buttonStyle(HoverStyle(chosen: selected))
                    .id("sidebar.result." + item.id)
                    .accessibilityIdentifier("sidebar.result." + item.id)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityHint(item.archived ? "恢复并打开对话" : "打开对话")
                    .help(searchHelp(item, project: project))
                    .contextMenu {
                        if item.archived { Button("恢复并打开对话") { ws.select(item.id) } }
                        Button("复制对话编号") { ws.copy(item.id) }
                        Divider()
                        Button("删除对话", role: .destructive) { ws.deleteConversation(item.id) }
                    }
            }
            if !waiting && matches.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Text("没找到对话").font(.system(size: 13, weight: .medium))
                    Text("试试项目名、消息关键词或文件路径。").font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("清空搜索") { clearSearch(keepFocus: true) }.buttonStyle(.link)
                }.padding(.horizontal, 10).padding(.top, 12)
            }
        }
    }

    private func searchHelp(_ item: Conversation, project: SearchProject?) -> String {
        var lines = [item.title]
        if let project { lines.append(project.path) }
        if item.archived { lines.append("打开后将恢复到项目列表") }
        return lines.joined(separator: "\n")
    }

    private var footer: some View {
        let agents = ws.agents
        let connected = agents.lazy.filter(\.available).count
        let status = agents.isEmpty ? "未启用智能体" : "\(connected)/\(agents.count) 已连接"
        return VStack(spacing: 5) {
            UpdateNotice(updater: .shared) { ws.updateOpen = true }
            Button {
                ws.archivedOpen = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "archivebox").frame(width: 17)
                    Text("已归档")
                    Spacer()
                }.foregroundStyle(Ink.muted).padding(.horizontal, 10).frame(height: 31)
            }.buttonStyle(HoverStyle())
            DividerLine().padding(.horizontal, 7)
            HStack(spacing: 2) {
                Button {
                    ws.settingsPage = .general
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape").font(.system(size: 15)).frame(width: 17)
                        Text("设置")
                        Spacer(minLength: 0)
                    }.padding(.horizontal, 10).frame(height: 34)
                }.buttonStyle(HoverStyle()).help("设置  ⌘,")
                Button {
                    ws.settingsPage = .agents
                } label: {
                    HStack(spacing: 6) {
                        if agents.isEmpty {
                            StatusDot(color: Ink.hint)
                        } else if ws.checking || !ws.agentChecks.isEmpty {
                            Waiting(size: 10)
                        } else {
                            StatusDot(color: connected > 0 ? Ink.green : Ink.amber)
                        }
                        Text(status).font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                            .monospacedDigit().lineLimit(1)
                    }.padding(.horizontal, 9).frame(height: 34)
                }.buttonStyle(HoverStyle()).help("智能体连接状态  ⌥⌘A").accessibilityLabel("智能体连接状态")
                    .accessibilityValue(status)
            }
        }.padding(.horizontal, 12).padding(.bottom, 8)
    }
}

private struct SidebarHit: View, Equatable {
    let text: String
    let term: String

    var body: some View {
        var label = AttributedString(text)
        if let match = label.range(of: term, options: [.caseInsensitive]) {
            label[match].foregroundColor = Ink.text
            label[match].backgroundColor = Ink.amber.opacity(0.18)
        }
        return Text(label)
    }
}

private struct SidebarTime: View, Equatable {
    let updated: Double

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            Text(updated.relativeLabel).monospacedDigit().fixedSize()
        }
    }
}

private struct FolderHeader: View, Equatable {
    let ws: Workspace
    let project: Project
    let current: Bool
    let items: [Conversation]
    let openUnread: () -> Void
    let openTree: () -> Void
    @State private var hover = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.project == rhs.project && lhs.current == rhs.current
            && sidebarSharesStorage(lhs.items, rhs.items)
    }

    var body: some View {
        let count = items.count
        let unread = items.lazy.filter(\.unread).count
        HStack(spacing: 2) {
            Button {
                ws.toggleFold(project.id)
            } label: {
                HStack(spacing: 8) {
                    let disclosure = hover || project.folded
                    let chevron = project.folded ? "chevron.right" : "chevron.down"
                    Image(systemName: disclosure ? chevron : (current ? "folder.fill" : "folder"))
                        .font(.system(size: disclosure ? 11 : 14, weight: .medium)).frame(width: 17)
                        .foregroundStyle(current ? Ink.accent : Ink.muted)
                    Text(verbatim: project.name).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(current ? Ink.text : Ink.muted)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if project.folded, count > 0 {
                        Text("\(count)").font(.system(size: 11)).monospacedDigit().fixedSize()
                            .foregroundStyle(Ink.muted)
                    }
                }.padding(.leading, 10).frame(height: 31).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel(project.name)
                .accessibilityIdentifier("sidebar.project." + project.id)
                .accessibilityValue("\(project.folded ? "已收起" : "已展开")，\(count) 个对话")
                .accessibilityHint(project.folded ? "展开项目" : "收起项目")
            if unread > 0 {
                Button(action: openUnread) {
                    HStack(spacing: 3) {
                        Image(systemName: "envelope.badge").font(.system(size: 11))
                        Text("\(unread)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                    }.foregroundStyle(Ink.accent).fixedSize().padding(.horizontal, 4).frame(height: 24)
                }.buttonStyle(HoverStyle(radius: 6))
                    .accessibilityIdentifier("sidebar.unread." + project.id)
                    .accessibilityLabel("打开首个未读对话")
                    .accessibilityValue("\(project.name)，\(unread) 个未读对话")
                    .help("打开首个未读对话，共 \(unread) 个，小组按一个对话计")
            }
            IconAction("arrow.triangle.branch", "会话树", size: 13, length: 24, action: openTree)
                .accessibilityIdentifier("sidebar.tree." + project.id)
                .opacity(hover ? 1 : 0.82)
            IconAction("plus", "在此项目新建对话", size: 12, length: 24) { ws.newConversation(project.id) }
                .opacity(hover ? 1 : 0.82)
        }.padding(.trailing, 5)
            .background(
                hover ? Ink.hover : current && project.folded ? Ink.selection : .clear,
                in: RoundedRectangle(cornerRadius: 7)
            )
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .help(project.path)
            .contextMenu {
                Button("新对话") { ws.newConversation(project.id) }
                Button("会话树", action: openTree)
                Button("在 Cursor 中打开") { ws.openInCursor(project.url) }
                Button("在 Finder 中显示") { ws.reveal(project.url) }
                Button("复制项目路径") { ws.copy(project.path) }
                Divider()
                Button("隐藏项目并归档对话") { ws.hideProject(project.id) }
            }
    }
}

extension Conversation {
    func sidebarLogo(latest: Turn?) -> AgentLogo {
        let provider = AgentLogo(id: options.agent, size: 14)
        guard options.agent == "agy" else { return provider }
        let model: String
        if let latest, latest.agent == "agy" {
            model = latest.liveModel.isEmpty ? latest.model : latest.liveModel
        } else {
            // Imported history inherits a local preset that can't identify the original model.
            guard imported?.source != "agy" else { return provider }
            model = options.model
        }
        // Liny's Antigravity runner chooses a Gemini model when no model is specified.
        let gemini = model.isEmpty || model.lowercased().hasPrefix("gemini")
        return AgentLogo(id: options.agent, size: 14, gemini: gemini)
    }
}

// Keep drafts and streaming turn contents out of the row's equality check.
private struct SidebarLabel: Equatable {
    let id, title, agent: String
    let updated: Double
    let pinned, unread, selected, compact, gemini: Bool
    let activity: SidebarActivity?
    let team: ConversationTeam?
    let status: String?

    @MainActor init(_ session: Conversation, in ws: Workspace, index: SidebarIndex) {
        let latest = ws.turns[session.id]?.last
        let logo = session.sidebarLogo(latest: latest)
        id = session.id
        title = session.title
        updated = session.updated
        pinned = session.pinned
        unread = session.unread
        selected = ws.selectedProjectRowID == session.id
        compact = ws.library.compact
        agent = logo.id
        gemini = logo.gemini
        team = ws.conversationTeam(session.id)
        if let team {
            let focus = index.focus(team, in: ws)
            activity = focus.activity
            status = focus.status
        } else {
            activity = ws.sidebarRequest(in: session.id)?.activity
                ?? SidebarActivity(latest: latest, running: ws.hasRunningTurn(in: session.id))
            status = activity == .active ? nil : activity?.rawValue
        }
    }
}

private struct SessionRow: View, Equatable {
    let ws: Workspace
    let item: SidebarLabel
    @Binding var scroll: SidebarScroll
    let openTree: () -> Void
    @State private var over = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.item == rhs.item
    }

    var body: some View {
        let selected = item.selected
        let activity = item.activity
        let details = [item.team?.summary, item.status ?? activity?.rawValue, item.unread ? "未读" : nil, item.pinned ? "置顶" : nil]
            .compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 0) {
            Button {
                scroll.clicked(item.id)
                ws.selectProjectRow(item.id)
            } label: {
                HStack(spacing: 6) {
                    marker(activity).frame(width: 14)
                    Text(verbatim: item.title).lineLimit(1).truncationMode(.tail).font(
                        .system(size: 13, weight: item.unread || selected ? .semibold : .regular)
                    )
                    .foregroundStyle(selected || item.unread ? Ink.text : Ink.text.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }.padding(.leading, 20).padding(.trailing, 3).frame(height: item.compact ? 26 : 31)
                    .overlay(alignment: .leading) {
                        if item.unread {
                            StatusDot(color: Ink.accent, size: 6).padding(.leading, 8)
                        } else if selected {
                            Capsule().fill(Ink.accent).frame(width: 3, height: 14).padding(.leading, 9)
                        }
                    }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(details.isEmpty ? item.title : item.title + "\n" + details)
                .accessibilityLabel(item.title).accessibilityValue(details)
                .accessibilityIdentifier("sidebar.session." + item.id)
                .accessibilityAddTraits(selected ? .isSelected : [])
            // Keep the title's truncation point fixed when the actions appear.
            Group {
                if over {
                    hoverActions
                } else if let status = item.status {
                    Text(status).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(activity == .active ? Ink.accent : activity == .failed ? Ink.red : Ink.amber)
                        .fixedSize().padding(.trailing, 9).allowsHitTesting(false)
                } else {
                    SidebarTime(updated: item.updated).equatable()
                        .foregroundStyle(Ink.muted).font(.system(size: 11)).padding(.trailing, 9).allowsHitTesting(
                            false)
                }
            }.frame(width: 55, alignment: .trailing)
        }
        .background(
            selected ? Ink.accent.opacity(over ? 0.20 : 0.14) : over ? Ink.hover : .clear,
            in: RoundedRectangle(cornerRadius: 7)
        )
        .contentShape(Rectangle())
        .onHover { over = $0 }.contextMenu { actions }
    }

    private var hoverActions: some View {
        HStack(spacing: 2) {
            Button {
                ws.toggleProjectPin(item.id)
            } label: {
                Image(systemName: item.pinned ? "pin.fill" : "pin")
                    .rotationEffect(.degrees(40))
                    .foregroundStyle(item.pinned ? Ink.text : Ink.muted)
                    .frame(width: 24, height: 24)
            }
            .help(pinTitle).accessibilityLabel(pinTitle)
            Button {
                ws.archiveProjectRow(item.id)
            } label: {
                Image(systemName: "archivebox").foregroundStyle(Ink.muted)
                    .frame(width: 24, height: 24)
            }
            .help(archiveTitle).accessibilityLabel(archiveTitle)
        }
        .font(.system(size: 12))
        .buttonStyle(HoverStyle(radius: 6))
        .fixedSize().padding(.trailing, 5)
    }

    @ViewBuilder private func marker(_ activity: SidebarActivity?) -> some View {
        if item.team != nil {
            Image(systemName: "person.2.fill").font(.system(size: 12))
                .foregroundStyle(activity == .failed ? Ink.red : activity != nil || item.selected ? Ink.accent : Ink.muted)
        } else {
            singleMarker(activity)
        }
    }
    @ViewBuilder private func singleMarker(_ activity: SidebarActivity?) -> some View {
        switch activity {
        case .active: Waiting(size: 11)
        case .approval, .reply:
            Image(systemName: activity == .approval ? "hand.raised" : "questionmark.bubble")
                .font(.system(size: 12)).foregroundStyle(Ink.amber)
        case .failed, .conflict:
            Image(systemName: "exclamationmark.circle").font(.system(size: 12))
                .foregroundStyle(activity == .failed ? Ink.red : Ink.amber)
        case nil:
            if item.pinned {
                Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(Ink.muted)
            } else {
                AgentLogo(id: item.agent, size: 14, gemini: item.gemini)
            }
        }
    }
    private var pinTitle: String { item.pinned ? "取消置顶" : item.team == nil ? "置顶对话" : "置顶小组" }
    private var archiveTitle: String { item.team == nil ? "归档对话" : "归档整组" }
    @ViewBuilder private var actions: some View {
        if let team = item.team {
            Button(team.flow == .competition ? "竞赛结果" : "对照本组") {
                ws.focusedGroupSheet = ws.groupSelection(team.id, in: item.id)
            }
            if item.unread {
                Button("整组标为已读") { ws.markTeamRead(team) }
            }
        }
        Button("会话树", action: openTree)
        Button("重新命名") { ws.renameID = item.id }
        Button(pinTitle) { ws.toggleProjectPin(item.id) }
        if let team = item.team {
            Button("复制小组编号") { ws.copy(team.id) }
        } else {
            Button("复制对话编号") { ws.copy(item.id) }
        }
        Divider()
        Button(archiveTitle) { ws.archiveProjectRow(item.id) }
        if item.team == nil {
            Button("删除对话", role: .destructive) { ws.deleteConversation(item.id) }
        }
    }
}

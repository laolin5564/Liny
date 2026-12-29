import AppKit
import Combine
import Darwin
import simd
import SwiftUI
import UniformTypeIdentifiers

/// Negative filter for the two Foundation searches. Never returns a match or
/// an offset. Folding can expand a single scalar ("ß", "㋀"), elide a mark
/// or depend on locale. Reject only when both strings use a simple alphabet.
struct SearchProbe: Sendable {
    enum Mode: Equatable { case round, localized }
    private let sample: Sample?

    init(_ term: String, mode: Mode) {
        if mode == .localized {
            let locale = Locale.current
            let language = locale.language.languageCode?.identifier
            guard language == "zh" || language == "en",
                locale.collation == .standard || ["pinyin", "stroke"].contains(locale.collation.identifier)
            else { sample = nil; return }
        }
        // AppKit returns bridged UTF-16 strings from editable search fields.
        // Borrow the UTF-8 buffer when available, otherwise convert the query once.
        var query = term
        sample = query.withUTF8 { bytes in
            guard !bytes.isEmpty, Self.simple(bytes) else { return nil }
            return Sample(bytes)
        }
    }

    func mayMatch(_ text: String) -> Bool {
        guard let sample else { return true }
        var source = text
        return source.withUTF8 { bytes in
            sample.occurs(in: bytes) || !Self.simple(bytes)
        }
    }

    // In this alphabet a match preserves UTF-8 length and changes at most
    // the ASCII case bit. Sample four positions without allocating a folded
    // source. Ignoring that bit even in other bytes can only add candidates.
    private struct Sample: Sendable {
        let key: [UInt8]
        let literal: Bool
        let length: Int
        let first, middle, previous, last: UInt8

        init(_ bytes: UnsafeBufferPointer<UInt8>) {
            key = Array(bytes)
            literal = !bytes.contains { (97...122).contains($0 | 32) }
            length = bytes.count
            first = bytes[0] | 32
            middle = bytes[length / 2] | 32
            previous = bytes[max(0, length - 2)] | 32
            last = bytes[length - 1] | 32
        }

        func occurs(in bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            let limit = bytes.count - length
            guard limit >= 0 else { return false }
            if literal {
                return key.withUnsafeBufferPointer { needle in
                    memmem(bytes.baseAddress, bytes.count, needle.baseAddress, needle.count) != nil
                }
            }
            let raw = UnsafeRawBufferPointer(bytes)
            let mid = length / 2, penultimate = max(0, length - 2), end = length - 1
            func lanes(_ start: Int) -> SIMD16<UInt8> {
                raw.loadUnaligned(fromByteOffset: start, as: SIMD16<UInt8>.self) | 32
            }
            // Refine disjoint candidates. Dense, overlapping candidates
            // go to Foundation instead of repeatedly checking long prefixes.
            var checkedUntil = 0
            func candidate(_ start: Int) -> Bool {
                if start < checkedUntil { return true }
                checkedUntil = start + length
                for j in key.indices {
                    let b = bytes[start + j]
                    if b == key[j] { continue }
                    if b ^ 32 != key[j] || !(97...122).contains(b | 32) { return false }
                }
                return true
            }
            var i = 0
            // Each lane represents a possible start. Even the final lane's
            // end byte is in bounds. Overlapping occurrences are intentional.
            while i <= limit - 15 {
                // A zero lane matches all sampled bytes. simd_reduce_min lowers
                // to one vector reduction, without scalarizing 16 Swift Bool values.
                let edges = (lanes(i) ^ first) | (lanes(i + end) ^ last)
                if simd_reduce_min(edges) == 0 {
                    let hits = edges | (lanes(i + mid) ^ middle) | (lanes(i + penultimate) ^ previous)
                    if simd_reduce_min(hits) == 0 {
                        for j in 0..<16 where hits[j] == 0 {
                            if candidate(i + j) { return true }
                        }
                    }
                }
                i += 16
            }
            while i <= limit {
                if bytes[i] | 32 == first, bytes[i + end] | 32 == last,
                    bytes[i + mid] | 32 == middle, bytes[i + penultimate] | 32 == previous,
                    candidate(i) { return true }
                i += 1
            }
            return false
        }
    }

    // Contiguous Swift UTF-8 is well formed. Check every lead byte. ASCII,
    // continuation bytes and U+4000...U+9FFF need no further inspection.
    private static func simple(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let raw = UnsafeRawBufferPointer(bytes)
        var i = 0
        while i <= bytes.count - 16 {
            let lane = raw.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
            // For [lo, hi], wrapping subtraction moves every value outside
            // that interval above hi-lo. Keep zero for bytes in either range.
            let low = simd_max(lane &- 32, SIMD16(repeating: 159)) &- 159
            let han = simd_max(lane &- 0xE4, SIMD16(repeating: 5)) &- 5
            let extra = simd_min(low, han)
            if simd_reduce_max(extra) != 0 || simd_reduce_min(lane ^ 127) == 0 {
                for j in 0..<16 where extra[j] > 0 || lane[j] == 127 {
                    if !simpleByte(bytes, i + j) { return false }
                }
            }
            i += 16
        }
        while i < bytes.count {
            if !simpleByte(bytes, i) { return false }
            i += 1
        }
        return true
    }

    private static func simpleByte(_ bytes: UnsafeBufferPointer<UInt8>, _ i: Int) -> Bool {
        switch bytes[i] {
        case 9, 10, 13, 32...126, 0x80...0xBF, 0xE4...0xE9: return true
        case 0xE3:
            // U+3400...U+3FFF or the punctuation 、。
            return bytes[i + 1] >= 0x90
                || (bytes[i + 1] == 0x80 && (0x81...0x82).contains(bytes[i + 2]))
        case 0xEF:
            // Fullwidth punctuation only. In particular, avoid digits and
            // variation selectors, which can match different byte sequences.
            guard bytes[i + 1] == 0xBC else { return false }
            switch bytes[i + 2] {
            case 0x81, 0x88, 0x89, 0x8C, 0x9A, 0x9B, 0x9F: return true
            default: return false
            }
        case 0xF0:
            // U+1F300...U+1FAFF without skin tone modifiers. Joined emoji
            // and variation selectors already leave the simple alphabet.
            return bytes[i + 1] == 0x9F && (0x8C...0xAB).contains(bytes[i + 2])
                && !(bytes[i + 2] == 0x8F && bytes[i + 3] >= 0xBB)
        default: return false
        }
    }
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "通用"
    case sidebar = "侧栏"
    case agents = "模型与智能体"
    case bots = "我的 Bot"
    case phone = "手机控制"
    case tools = "电脑与 MCP 工具"

    var id: Self { self }
}

enum SidebarTool: String, CaseIterable {
    case inbox = "任务收件箱"
    case board = "任务看板"
    case routines = "定时任务"
    case team = "多人协作"
    case discovery = "已有会话与项目"
    case files = "快速打开文件"
    case actions = "快捷操作"
    case browser = "网页预览"
    case trees = "Git 工作树"
    case usage = "用量统计"
    case bots = "我的 Bot"
    case phone = "手机控制"
    case tools = "电脑与 MCP 工具"

    static let defaultHidden = allCases.filter { $0 != .inbox }.map(\.rawValue)
}

@MainActor
final class Workspace: ObservableObject {
    static let shared = Workspace()
    @Published var library = Library() {
        didSet {
            if lastSelection != library.selected {
                // Switching tabs focuses the new draft. Retire the previous
                // conversation's find overlay before that editor accepts keys.
                if findOpen { findOpen = false }
                if let previous = lastSelection {
                    recentTabIDs.removeAll { $0 == previous }
                    recentTabIDs.append(previous)
                }
                lastSelection = library.selected
            }
            invalidateConversationLists()
            deferSave()
        }
    }
    // Keep positions, never snapshots of editable records. Validate a slot on
    // every hit so imports, removal and reordering cannot redirect a write.
    private var sessionPositions = [String: Int]()
    private var lastSelection: String?
    private var recentTabIDs: [String] = []

    // Independent of tab order. Switching back twice returns to the same pair.
    var previousOpenTab: Conversation? {
        guard !recentTabIDs.isEmpty, !openTabs.isEmpty else { return nil }
        for id in recentTabIDs.reversed() where id != library.selected {
            if let slot = lists.tabSlots[id] { return lists.tabs?[slot] }
        }
        return nil
    }

    func returnToPreviousTab() {
        if let destination = previousOpenTab { select(destination.id) }
    }

    // A keystroke can change a tab's preview without changing membership or order.
    // Keep positions with their snapshots so we can replace just that conversation.
    private struct ConversationLists {
        var tabs: [Conversation]?
        var listed: [Conversation]?
        var teams: [String: ConversationTeam]?
        var groups: [String: [Conversation]]?
        var tabSlots = [String: Int]()
        var listedSlots = [String: Int]()
        var groupSlots = [String: Int]()

        func projectRow(_ item: Conversation) -> Conversation {
            guard let team = teams?[item.id], let listed, let slot = listedSlots[team.primary] else { return item }
            var row = listed[slot]
            row.label = team.title
            for id in team.members {
                guard let i = listedSlots[id] else { continue }
                row.pinned = row.pinned || listed[i].pinned
                row.unread = row.unread || listed[i].unread
                row.updated = max(row.updated, listed[i].updated)
            }
            return row
        }

        mutating func replace(_ item: Conversation) {
            if let i = tabSlots[item.id] {
                if tabSlots.count == tabs?.count {
                    tabs?[i] = item
                } else {
                    // Legacy data may have repeated tab IDs.
                    tabs = nil
                    tabSlots = [:]
                }
            }
            if let listed, listedSlots.count != listed.count {
                self.listed = nil
                listedSlots = [:]
                groups = nil
                groupSlots = [:]
                return
            }
            if let i = listedSlots[item.id] { listed?[i] = item }
            if let i = groupSlots[item.id] {
                let row = projectRow(item)
                groups?[item.pid]?[i] = row
            }
        }
    }

    private var lists = ConversationLists()
    private var transcriptOrders = [String: UInt64]()
    let transcriptIndex = TranscriptIndex()
    let transcriptReading = TranscriptReadingPositions()
    // One selection per conversation. It stays in memory and never enters the library.
    var transcriptSelections: [String: (row: TranscriptID, parts: [IndexPath: (range: NSRange, bytes: Data)])] = [:]
    private var headerCache = [String: ConversationHeader]()

    struct ConversationHeader {
        let session: String?
        let inspection: String?
        let native: String?
        let changes: (plus: Int, minus: Int)?
    }

    // Hold just the menu's values, not a reference to the full turn or its file list.
    var conversationHeader: ConversationHeader {
        if let sid = library.selected, let cached = headerCache[sid], cached.inspection == inspectID {
            return cached
        }
        let result = ConversationHeader(
            session: library.selected, inspection: inspectID,
            native: history.last(where: { !$0.native.isEmpty })?.native,
            changes: inspected.map { ($0.totalPlus, $0.totalMinus) }
        )
        if let sid = library.selected { headerCache[sid] = result }
        return result
    }
    private var runningBySession: [String: [Turn]] = [:]
    private(set) var runningCount = 0
    private(set) var latestGroupIDs = [String: String]()
    // Team strips, retries and phone summaries need the same attempts in
    // journal order. Build this sparse index only on demand. Never hold Turn
    // values or history arrays across a streaming write.
    private var groupedJobs = [String: [String: [String]]]()

    func groupJobIDs(_ group: String, in sid: String) -> [String] {
        guard !group.isEmpty, latestGroupIDs[sid] != nil else { return [] }
        if let jobs = groupedJobs[sid] { return jobs[group] ?? [] }
        var jobs = [String: [String]]()
        for row in turns[sid] ?? [] {
            if let key = row.groupID, !key.isEmpty { jobs[key, default: []].append(row.id) }
        }
        groupedJobs[sid] = jobs
        return jobs[group] ?? []
    }

    func latestGroupTurn(_ group: String, in sid: String) -> Turn? {
        guard !group.isEmpty, latestGroupIDs[sid] != nil else { return nil }
        if let tail = turns[sid]?.last, tail.groupID == group { return tail }
        guard let jid = groupJobIDs(group, in: sid).last else { return nil }
        return indexedTurn(jid, in: sid)
    }

    // One query, its sorted rows and versioned flags. Don't retain any turns
    // or history arrays. Library changes also invalidate the metadata matches.
    private struct HistoryHits: Sendable {
        let term: String
        struct Hit: Sendable {
            let revision: UInt64
            let prefix: Bool?
            // Set only after proving all other positions in the prefix missed.
            let solePrefixHit: Int?
            let found: Bool
        }
        var sessions: [String: Hit] = [:]
        var imported: [String: (origin: HistoryOrigin, found: Bool)] = [:]
        var results: [Conversation]?
        var dirty = Set<String>()

        mutating func store(_ rows: [Conversation]?) {
            results = rows
            dirty.removeAll()
        }
    }
    private struct PrefixRevision: Sendable {
        let changed: UInt64
        // On an ordered append the entire old history becomes the new prefix.
        let appendedAfter: UInt64?
        // A running job can be followed by queued turns. Repeated edits to its
        // slot leave all other positions before the tail unchanged since this revision.
        let edit: (index: Int, since: UInt64)?
    }
    private var historyHits = HistoryHits(term: "")
    private var prefixRevisions = [String: PrefixRevision]()
    private var searchListRevision: UInt64 = 0
    private(set) var referenceRevision: UInt64 = 0
    private(set) var searchRevision: UInt64 = 0

    private func invalidateConversationLists() {
        lists = ConversationLists()
        searchRevision &+= 1
        invalidateSearchList()
    }

    private func invalidateSearchList() {
        historyHits.store(nil)
        searchListRevision = searchRevision
    }

    // Apply only to edits that preserve project, sort keys, visibility and tab order.
    // A nested publication or a replacement of the entire library takes the normal invalidation path.
    private func preservingOrder(row: Int? = nil, _ change: (inout Library) -> Void) {
        var saved = lists
        let revision = searchRevision
        change(&library)
        guard searchRevision == revision &+ 1 else { return }
        if let row { saved.replace(library.sessions[row]) }
        lists = saved
    }

    func transcriptOrderRevision(_ sid: String) -> UInt64 { transcriptOrders[sid] ?? 0 }

    // Tab membership and order do not change the project's sorted conversation list.
    func editTabs(_ change: (inout Library) -> Void) {
        preservingOrder(change)
        lists.tabs = nil
        lists.tabSlots = [:]
    }

    func listedProjectIndex(_ sid: String) -> Int? { lists.groupSlots[sid] }

    func conversationTeam(_ sid: String) -> ConversationTeam? {
        if lists.teams == nil { lists.teams = ConversationTeam.index(in: self) }
        return lists.teams?[sid]
    }

    var selectedProjectRowID: String? {
        guard let sid = library.selected else { return nil }
        return conversationTeam(sid)?.primary ?? sid
    }

    func queuedCount(in sid: String) -> Int {
        runningBySession[sid]?.reduce(into: 0) { if $1.phase == "queued" { $0 += 1 } } ?? 0
    }

    private func position(_ id: String?, in sessions: [Conversation]? = nil) -> Int? {
        guard let id else { return nil }
        let rows = sessions ?? library.sessions
        if let i = sessionPositions[id], rows.indices.contains(i), rows[i].id == id { return i }
        // New sessions normally append. Don't rebuild the full table on every
        // journal replay when recovering a library from an empty index.
        if let last = rows.indices.last, rows[last].id == id, sessionPositions[id] == nil {
            sessionPositions[id] = last
            return last
        }
        if sessionPositions.count != rows.count || sessionPositions[id] != nil {
            sessionPositions = Dictionary(rows.indices.map { (rows[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            return sessionPositions[id]
        }
        if let i = rows.firstIndex(where: { $0.id == id }) {
            sessionPositions[id] = i
            return i
        }
        return nil
    }

    // A lookup and its slot check must use the same array. Borrow a single
    // published value per read, without keeping an editable row across frames.
    private func conversation(_ id: String?, in rows: [Conversation]) -> Conversation? {
        position(id, in: rows).map { rows[$0] }
    }

    func conversation(_ id: String?) -> Conversation? {
        conversation(id, in: library.sessions)
    }

    // Publish once per accepted change, without retaining a second reference to the
    // whole history during a subscript write. Readers holding a snapshot still get
    // normal Swift copy-on-write isolation (e.g. an off-main conversation search).
    private(set) var turns: [String: [Turn]] = [:]
    // Reuse Combine's own publisher, including for observers attached mid-replay.
    private lazy var turnWillChange: ObservableObjectPublisher = self.objectWillChange
    private struct TurnSlot {
        let index: Int
        let revision: UInt64
    }
    private var turnPositions = [String: [String: TurnSlot]]()
    private var sidebarRequests = [String: [SidebarRequest]]()
    private var historyRevisions = [String: UInt64]()
    private var reviewRevisions = [String: UInt64]()
    // Sparse negative lookup for queued frames. A positive hit is verified against
    // current history because a later snapshot can retract a steering step.
    private var seenSteering = [String: Set<String>]()

    func historyRevision(_ sid: String) -> UInt64? { historyRevisions[sid] }
    func reviewRevision(_ sid: String) -> UInt64? { reviewRevisions[sid] }

    func turnRevision(_ turn: Turn) -> UInt64? {
        turnPositions[turn.sid]?[turn.id]?.revision
    }

    func indexedTurn(_ jid: String, in sid: String) -> Turn? {
        guard let i = turnPositions[sid]?[jid]?.index else { return nil }
        return turns[sid]?[i]
    }

    func sidebarRequest(in sid: String) -> SidebarRequest? { sidebarRequests[sid]?.last }

    // Match the board: approvals first, then questions, newest within each kind.
    // Keep only unresolved IDs, never a Turn or history array. Updating one turn
    // preserves the relative order of all others, even on late journal inserts.
    private func updateSidebarRequest(_ turn: Turn, replacing previous: Turn?) {
        guard turn.codexApproval != nil || turn.questions != nil
            || previous?.codexApproval != nil || previous?.questions != nil else { return }
        let old = previous.flatMap(SidebarRequest.init)
        let new = SidebarRequest(turn)
        guard old != new || (new != nil && previous?.started != turn.started) else { return }
        let sid = turn.sid
        if old != nil {
            sidebarRequests[sid]?.removeAll { $0.jid == turn.id }
            if sidebarRequests[sid]?.isEmpty == true { sidebarRequests[sid] = nil }
        }
        guard let new, let slots = turnPositions[sid], let slot = slots[turn.id] else { return }
        let before = sidebarRequests[sid]?.lastIndex { item in
            if item.activity != new.activity { return new.activity == .approval }
            return (slots[item.jid]?.index ?? -1) < slot.index
        }
        sidebarRequests[sid, default: []].insert(new, at: (before ?? -1) + 1)
    }

    func steeringParent(_ jid: String, in sid: String) -> Turn? {
        guard seenSteering[sid]?.contains(jid) == true else { return nil }
        return turns[sid]?.first { row in
            row.blocks.contains { $0.kind == "steer" && $0.id == jid }
        }
    }

    // Opaque tags are process-local. They are invalidated before observers
    // can request a new view, including changes to earlier or reordered turns.
    private var phoneTags: [String: (pid: String, details: Bool, enabled: [String], tag: String, prefix: String?)] = [:]
    private var phoneProviderSnapshot: (
        agents: [AgentInfo], capabilities: [AgentCapabilities], custom: String, profiles: [CodexProfile], account: String?, tag: String
    )?

    func phoneProvidersTag(_ agents: [AgentInfo]) -> String {
        // Compare the inputs, not just the IDs. A login, service edit, or
        // capability refresh can change a menu without changing any ID.
        let capabilities = agents.map(\.capabilities)
        let custom = library.customModel.trimmed
        if let prior = phoneProviderSnapshot, prior.agents == agents, prior.capabilities == capabilities,
            prior.custom == custom, prior.profiles == activeProfiles, prior.account == library.defaultCodexAccount
        {
            return prior.tag
        }
        let tag = Identity.new()
        phoneProviderSnapshot = (agents, capabilities, custom, activeProfiles, library.defaultCodexAccount, tag)
        return tag
    }

    func phoneTurnsTags(_ sid: String, pid: String, details: Bool) -> (tag: String, prefix: String?) {
        let ids = enabledIDs
        if let cached = phoneTags[sid], cached.details == details, cached.pid == pid, cached.enabled == ids {
            if !cached.tag.isEmpty { return (cached.tag, cached.prefix) }
            let tag = Identity.new()
            phoneTags[sid]?.tag = tag
            return (tag, cached.prefix)
        }
        // Queued turns can acquire different steering actions when an earlier
        // job starts or stops. Only reuse a prefix composed of finished jobs.
        let rows = turns[sid] ?? []
        let prefix = rows.count > 1 && rows.dropLast().allSatisfy(\.done) ? Identity.new() : nil
        let tag = Identity.new()
        phoneTags[sid] = (pid, details, ids, tag, prefix)
        return (tag, prefix)
    }
    @Published var ready = false
    @Published var journals: [String: SessionJournal] = [:]
    @Published var device = DeviceStatus()
    @Published var checking = true
    @Published var localOps: [String: String] = [:]
    @Published var memorySheet: MemoryEditorRequest?
    // A single action can select the conversation, locate a turn, then open its file.
    // SwiftUI delivers those changes together. The last destination wins.
    private(set) var reviewOwnsNavigation = false
    @Published var focusID = 0 {
        didSet { reviewOwnsNavigation = false }
    }
    @Published var searchID = 0
    @Published var query = ""
    @Published var sidebarVisible = true
    @Published var inspectorVisible = false {
        didSet {
            reviewOwnsNavigation = inspectorVisible
            if inspectorVisible { webOpen = false }
        }
    }
    @Published var webOpen = false
    @Published var previewURL: URL?
    @Published var findOpen = false
    @Published var quickOpen = false
    @Published var quickActionsOpen = false
    @Published var usageOpen = false
    @Published var boardOpen = false
    @Published var worktreesOpen = false
    @Published var repoWorkspacesOpen = false
    @Published var discoveryOpen = false
    @Published var discovery = DiscoveryIndex()
    var discoveryQuery = ""
    @Published var historyImport: HistoryBatch?
    @Published var importReport: String?
    @Published var inspectID: String?
    @Published var inspectPath: String?
    @Published var diffText: String?
    @Published var settingsPage: SettingsPage?
    @Published var archivedOpen = false
    @Published var tasksOpen = false
    @Published var routinesOpen = false
    @Published var shortcutsOpen = false
    @Published var updateOpen = false
    var routineTimer: Timer?
    @Published var renameID: String?
    @Published var localAgents = [String: AgentInfo]()
    @Published var profileInfo = [String: AgentInfo]()
    @Published var profileQuota = [String: QuotaSnapshot]()
    @Published var profileStatus = [String: String]()
    @Published var agentChecks = Set<String>()
    @Published var hasDeepSeekKey = false
    @Published var deepSeekKeyError: String?
    @Published var migratingDeepSeekKey = false
    @Published var sourceErrors = [String: String]()
    @Published var modelDirectory: Event?
    @Published var modelSearch: ModelSearchRequest?
    // Keep only public choices. The same arrays feed the composer, team menu and phone polls.
    var sourceChoices: [String: (ids: [String], titles: [String: String]?, rows: [ModelChoice])] = [:]
    private var firstLaunch = false
    @Published var teamDraft: TeamDraft?
    let draftRouting = DraftRoutingCache()
    @Published var routeHint: RouteHint?
    var routeAsked: (ticket: String, sid: String?, text: String)?
    @Published var focusedGroupSheet: GroupSelection?
    let phone = PhoneLink()
    var pendingDiff = [Data: PendingPhoneDiff]()
    var pendingAnswers = [String: CheckedContinuation<Void, Error>]()

    @Published var toast: String?
    private var lease: LibraryLease?
    var searchRequested = false
    var processing: Int { draft.attachments.filter { $0.kind == "importing" }.count }
    @Published var branch = ""
    @Published var selectedProjectMissing = false
    private var projectRead: Task<Void, Never>?
    private var projectReadURL: URL?
    @Published var scrollID = 0
    @Published var revealTurnID: String? {
        didSet {
            revealContent = nil
            revealText = nil
            revealImported = nil
            // Clearing a consumed jump is not a new navigation request.
            if revealTurnID != nil { reviewOwnsNavigation = false }
        }
    }
    var revealContent: (turn: String, step: String?)?
    var revealText: String?
    var revealImported: [ImportedMessage]?

    let bridge = EngineConnection()
    let quotas = QuotaCenter()
    let tools = ToolManager()
    private var saving: DispatchWorkItem?
    private var pendingToast: DispatchWorkItem?
    private var readingToast = false
    private(set) var booted = false
    private var lastCheck = Date.distantPast
    private var consecutiveFailures = 0
    private(set) var closing = false
    private var bringingUp = false
    private var askedForAlert = false
    private var disabledSaves = false
    private var unread: Int { library.sessions.filter { $0.unread && !$0.archived }.count }

    init() {
        do {
            try FileManager.default.createDirectory(
                at: Identity.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(
                at: Identity.media, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            lease = try LibraryLease(directory: Identity.root)
            if FileManager.default.fileExists(atPath: Identity.libraryURL.path) {
                var saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
                if saved.defaults.agent == "claude", saved.defaults.model != saved.customModel.trimmed {
                    saved.defaults.model = Options.versioned(saved.defaults.model)
                }
                saved.startDraft.attachments.removeAll { $0.kind == "importing" }
                for i in saved.sessions.indices {
                    if saved.sessions[i].options.agent == "claude",
                        saved.sessions[i].options.model != saved.customModel.trimmed
                    {
                        saved.sessions[i].options.model = Options.versioned(saved.sessions[i].options.model)
                    }
                    saved.sessions[i].draft.attachments.removeAll { $0.kind == "importing" }
                }
                if saved.claudeTarget == nil {
                    saved.claudeTarget = ClaudeLocation.migrationTarget
                    if let host = saved.claudeTarget, !host.isEmpty { saved.legacyClaudeTarget = host }
                }
                library = saved
                lastSelection = saved.selected
                installSources()
                normalizeDefaultAgent()
            } else {
                firstLaunch = true
                library.claudeTarget = ClaudeLocation.configuredTarget ?? ""
                installSources()
            }
        } catch {
            if lease == nil {
                disabledSaves = true
                toast = "本地记录目录暂不可用。\(error.localizedDescription)"
                return
            }
            // Preserve the unreadable library; turn journals can still rebuild all conversations.
            if FileManager.default.fileExists(atPath: Identity.libraryURL.path) {
                do {
                    try FileManager.default.copyItem(
                        at: Identity.libraryURL,
                        to: Identity.root.appendingPathComponent("Library-recovery-\(Identity.new()).json"))
                } catch { disabledSaves = true }
            }
            toast = "无法读取项目索引，将从本地对话记录恢复。"
        }
    }

    func shows(_ tool: SidebarTool) -> Bool {
        !(library.hiddenTools ?? SidebarTool.defaultHidden).contains(tool.rawValue)
    }

    func setSidebarTool(_ tool: SidebarTool, visible: Bool) {
        var hidden = library.hiddenTools ?? SidebarTool.defaultHidden
        hidden.removeAll { $0 == tool.rawValue }
        if !visible { hidden.append(tool.rawValue) }
        library.hiddenTools = hidden
    }

    func boot() {
        guard !booted, lease != nil else { return }
        if firstLaunch {
            // Respect the installed CLI's default model and inspect all official clients once.
            library.disabledAgents = ["deepseek"]
        }
        booted = true
        quotas.setProviders(enabledIDs)
        tools.load()
        if let id = library.selected { trackTab(id) }
        bridge.onEvent = { [weak self] event in self?.receive(event) }
        bridge.onExit = { [weak self] reason in self?.stopped(reason) }
        Alerts.shared.prepare()
        Alerts.shared.openConversation = { [weak self] id in
            self?.select(id)
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
        }
        armRoutines()
        phone.start(workspace: self)
        connect()
        refreshProject()
        badge()
        DispatchQueue.main.async { self.focusID += 1 }
    }

    private func stopped(_ reason: String) {
        disconnectAnswers()
        quotas.stop()
        tools.stop()
        ready = false
        modelDirectory = nil
        discovery.stop()
        if historyImport != nil {
            historyImport = nil
            importReport = "连接已中断，已导入的会话会保留。可重新导入剩余会话。"
        }
        for read in pendingDiff.values { read.finish(nil) }
        pendingDiff.removeAll()
        localOps = [:]
        checking = false
        agentChecks.removeAll()
        bringingUp = false
        guard !closing else { return }
        tell(reason)
        device = DeviceStatus(message: reason)
        consecutiveFailures += 1
        let backoff = min(25.0, Double(consecutiveFailures) * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + backoff) { [weak self] in
            guard let self, !self.ready, !self.closing else { return }
            self.connect()
        }
    }

    func connect() {
        guard !bringingUp else { return }
        if ready {
            refreshAgents()
            checking = isEnabled("claude")
            lastCheck = Date()
            bridge.post(["op": "reconnect"])
            return
        }
        bringingUp = true
        checking = isEnabled("claude")
        do {
            try bridge.open()
            syncAgents()
        } catch { stopped("本地服务无法启动。\(error.localizedDescription)") }
    }

    func resume() {
        guard booted else { return }
        quotas.tick()
        if Date().timeIntervalSince(lastCheck) > 120 || (isEnabled("claude") && !device.ready)
            || active.contains(where: { $0.phase == "offline" })
        {
            connect()
        }
        refreshProject()
        if let id = library.selected { markRead(id) }
        if Date().timeIntervalSince(discovery.scanned) > 60 { scanHistory() }
        if phone.enabled && !phone.online && !phone.connecting { phone.resume() }
    }

    func close() {
        projectRead?.cancel()
        disconnectAnswers()
        closing = true
        quotas.stop()
        routineTimer?.invalidate()
        phone.stop()
        save()
        bridge.close()
    }

    /// Choose a working account only on an untouched, empty first launch.
    func preferSignedInClient() {
        guard booted, ready, firstLaunch, !checking else { return }
        guard library.sessions.isEmpty, library.pending.isEmpty, library.startDraft.isBlank,
              library.defaults == Options(model: "", effort: ""), library.agentPreferences == nil,
              !device.ready else { firstLaunch = false; return }
        if let candidate = firstSubscription {
            firstLaunch = false
            library.defaults = preset(candidate)
        } else if agentChecks.isEmpty {
            firstLaunch = false
        }
    }

    /// Preserve the catalog order. A slower lower-priority probe should not
    /// delay an already confirmed account or change it after the user types.
    var firstSubscription: String? {
        for id in enabledIDs {
            if agentChecks.contains(id) { return nil }
            let candidate = info(id)
            if candidate.available && candidate.authState == "official" { return id }
        }
        return nil
    }

    func receive(_ event: Event) {
        switch event.kind {
        case "answerReceipt", "controlReceipt": finishAnswer(event)
        case "journal":
            if let sid = event.sid, library.deletedSessions?.contains(sid) != true, position(sid) != nil {
                journals[sid] = event.journal
            }
        case "routing": acceptRoute(event)
        case "modelDirectory":
            modelDirectory = event
        case "capabilities":
            if let rows = event.capabilities { installSources(rows) }
        case "ready":
            if let catalog = event.capabilities {
                let before = enabledIDs
                installSources(catalog)
                if before != enabledIDs { syncAgents() }
                quotas.setProviders(enabledIDs)
            }
            restoreConversationTitles()
            consolidateTeamTabs()
            tools.request = { [weak self] key, ticket in
                self?.bridge.post(["op":"toolCheck","id":key,"ticket":ticket])
            }
            phone.hasReplayedHistory = true
            ready = true
            bringingUp = false
            consecutiveFailures = 0
            // Also cover deletes made between the startup handshake and the end of replay.
            for id in library.deletedSessions ?? [] {
                bridge.post(["op": "deleteSession", "sid": id])
            }
            if booted {
                quotas.start { [weak self] id in
                    self?.bridge.post(["op": "quota", "provider": id])
                }
            }
            for request in library.pending where request.rejection == nil {
                // The engine records a disabled team source as a failed attempt,
                // allowing the other branches to finish and report its absence.
                if request.teamFlow != nil || isEnabled(request.agent) {
                    bridge.post(request)
                } else if let index = library.pending.firstIndex(where: { $0.id == request.id }) {
                    library.pending[index].rejection = disabledMessage(request.agent)
                }
            }
            if library.selected == nil {
                if library.tabOrder == nil { library.selected = listedConversations.first?.id }
                if let id = library.selected { trackTab(id) }
                refreshProject()
            }
            if inspectorVisible, let path = inspectPath, let jid = inspectID { fetchDiff(jid, path) }
            connect()
            scanHistory()
        case "sessionDeleted":
            if let id = event.ticket, library.deletedSessions?.contains(id) == true {
                library.deletedSessions?.remove(id)
                if library.deletedSessions?.isEmpty == true { library.deletedSessions = nil }
            }
        case "importHistory":
            acceptHistory(event)
        case "discovery":
            if let source = event.source, isEnabled(source) { discovery.receive(event) }
        case "toolCheck":
            if let check = event.toolCheck { tools.receive(check, ticket: event.ticket) }
        case "quota":
            if let snapshot = event.quota, isEnabled(snapshot.provider) { quotas.receive(snapshot) }
        case "codexProfile":
            if let id = event.ticket, activeProfiles.contains(where: { $0.id == id }) {
                profileInfo[id] = event.providerInfo
                profileQuota[id] = event.quota
                profileStatus[id] = event.message ?? event.providerInfo?.loginLabel ?? "未确认"
            }
        case "provider":
            defer { preferSignedInClient() }
            if let agent = event.providerInfo, isEnabled(agent.id) {
                agentChecks.remove(agent.id)
                localAgents[agent.id] = agent
                if !agent.models.isEmpty {
                    var cache = library.agents ?? []
                    cache.removeAll { $0.id == agent.id }
                    cache.append(agent)
                    library.agents = cache.sorted { $0.id < $1.id }
                }
            }
        case "device":
            defer { preferSignedInClient() }
            if let info = event.device, isEnabled("claude") {
                device = info
                if info.auth, let rows = info.models,
                    rows.contains(where: { $0.alias != "default" && !$0.id.isEmpty }),
                    rows != library.cachedModels
                {
                    library.cachedModels = rows
                }
            }
            checking = false
        case "problem":
            if let jid = event.jid {
                localOps[jid] = nil
                if let i = library.pending.firstIndex(where: { $0.jid == jid }) {
                    library.pending[i].rejection = event.message ?? "任务未发出"
                    save()
                    return
                }
            }
            tell(event.message ?? "无法完成操作")
        case "local":
            if let jid = event.jid { localOps[jid] = event.action?.isEmpty == true ? nil : event.action }
        case "editorCopy":
            guard event.ticket == library.selected else { return }
            if let path = event.path {
                NotificationCenter.default.post(name: Notification.Name("LinyOpenEditor"), object: URL(fileURLWithPath: path))
            } else { tell(event.message ?? "无法打开候选副本。") }
        case "diff":
            if let id = event.jid, let path = event.path {
                pendingDiff.removeValue(forKey: PendingPhoneDiff.key(id, path))?.finish(event.text)
                if id == inspectID, let inspectPath, path.utf8.elementsEqual(inspectPath.utf8) {
                    diffText = event.text
                }
            }
        case "turn":
            if let t = event.turn { update(t) }
        default: break
        }
    }

    // Equality of Swift strings normalizes Unicode. A canonically equivalent
    // replacement may still change code copied back to a file or a terminal.
    private static func sameMessage(_ previous: Turn?, _ next: Turn) -> Bool {
        // Ordinary streaming frames grow at the tail. Avoid comparing the prompt,
        // file list and every completed tool before discovering the new bytes.
        guard let previous, previous.phase == next.phase, previous.steps == next.steps,
            previous.outputTokens == next.outputTokens, previous.blocks.count == next.blocks.count,
            previous.blocks.last?.body.utf8.count == next.blocks.last?.body.utf8.count,
            previous.blocks.last?.detail.utf8.count == next.blocks.last?.detail.utf8.count,
            previous == next, sameDraftText(previous.prompt, next.prompt)
        else { return false }
        return zip(previous.blocks, next.blocks).allSatisfy { old, new in
            sameDraftText(old.body, new.body) && sameDraftText(old.detail, new.detail)
        }
    }

    // The journal can deliver an earlier turn or amend its timestamp. Match a
    // stable sort: an item arriving from the left stays ahead of equal times.
    private static func relocate(_ turn: Turn, replacing old: Int?, in rows: inout [Turn]) -> ClosedRange<Int> {
        if let old, old == 0 || rows[old - 1].started <= turn.started,
            old + 1 == rows.count || rows[old + 1].started >= turn.started
        {
            rows[old] = turn
            return old...old
        }
        let source = old ?? rows.count
        let movingLater = old.map { rows[$0].started < turn.started } ?? false
        if let old { rows.remove(at: old) }
        var lower = 0, upper = rows.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            let time = rows[mid].started
            if time < turn.started || (!movingLater && time == turn.started) {
                lower = mid + 1
            } else {
                upper = mid
            }
        }
        rows.insert(turn, at: lower)
        return min(source, lower)...max(source, lower)
    }

    private func update(_ t: Turn) {
        let id = t.sid
        // Read the published library once per frame. An acknowledgement or a
        // synchronous observer may replace it before the session lookup below.
        let snapshot = library
        let snapshotRevision = searchListRevision
        guard snapshot.deletedSessions?.contains(id) != true else { return }
        // A steering message keeps its submission ID inside the original turn.
        // Reconcile before "ready" can replay the durable outbox on reconnect.
        var steered = Set<String>()
        for step in t.blocks where step.kind == "steer" { steered.insert(step.id) }
        func acknowledged(_ request: Submission) -> Bool {
            request.sid == id && (request.jid == t.jid || steered.contains(request.jid))
        }
        if snapshot.pending.contains(where: acknowledged) {
            library.pending.removeAll(where: acknowledged)
        }
        let oldCount = turns[id]?.count ?? 0
        // A delivered steering step remains in many subsequent frames. Only
        // compact the history if one of the actual queued rows is still present.
        let removing =
            !steered.isEmpty
            && runningBySession[id]?.contains {
                $0.phase == "queued" && steered.contains($0.jid)
            } == true
        var reconciled: [Turn]?
        if removing {
            reconciled = turns[id]?.filter { $0.phase != "queued" || !steered.contains($0.jid) }
        }
        if t.phase == "queued", seenSteering[id]?.contains(t.jid) == true,
            (reconciled ?? turns[id] ?? []).contains(where: { row in
                row.blocks.contains { $0.kind == "steer" && $0.id == t.jid }
            })
        {
            return
        }
        let old = removing ? reconciled?.firstIndex(where: { $0.id == t.id }) : turnPositions[id]?[t.id]?.index
        let previous = old.map { (reconciled ?? turns[id] ?? [])[$0] }
        let changed = removing || !Self.sameMessage(previous, t)
        let finished = t.done
        let wasFinished = previous?.done
        if changed {
            let reorder: Bool
            if let previous {
                reorder = previous.started != t.started
            } else {
                reorder = (reconciled ?? turns[id] ?? []).last.map { $0.started > t.started } ?? false
            }
            turnWillChange.send()
            if let reconciled { turns[id] = reconciled }
            var shifted: ClosedRange<Int>?
            if reorder {
                shifted = Self.relocate(t, replacing: old, in: &turns[id, default: []])
            } else if let old {
                turns[id, default: []][old] = t
            } else {
                turns[id, default: []].append(t)
            }
            let rows = turns[id] ?? []
            searchRevision &+= 1
            if old == nil || removing || reorder || old != oldCount - 1 {
                let appended = old == nil && !removing && !reorder
                var edit: (index: Int, since: UInt64)?
                if let old, !removing, !reorder, let prior = historyRevisions[id] {
                    if let existing = prefixRevisions[id]?.edit, existing.index == old {
                        edit = existing
                    } else {
                        edit = (old, prior)
                    }
                }
                prefixRevisions[id] = PrefixRevision(
                    changed: searchRevision, appendedAfter: appended ? historyRevisions[id] : nil, edit: edit)
            }
            historyRevisions[id] = searchRevision
            if finished || wasFinished == true { referenceRevision = searchRevision }
            // The review menu shows only file-bearing turns, in history order.
            if removing || reorder || (previous?.files.isEmpty ?? true) != t.files.isEmpty
                || (!t.files.isEmpty && previous?.prompt != t.prompt)
            {
                reviewRevisions[id] = searchRevision
            }
            if !steered.isEmpty { seenSteering[id, default: []].formUnion(steered) }
            if removing {
                // A steering frame may have removed queued rows from several positions.
                var positions = [String: TurnSlot](minimumCapacity: rows.count)
                for i in rows.indices {
                    let jid = rows[i].id
                    let oldRevision = turnPositions[id]?[jid]?.revision
                    let revision = jid == t.id ? searchRevision : (oldRevision ?? searchRevision)
                    positions[jid] = TurnSlot(index: i, revision: revision)
                }
                turnPositions[id] = positions
            } else if let shifted {
                // Moving a row changes its slot, not the contents of every other reply.
                for i in shifted {
                    let jid = rows[i].id
                    let prior = turnPositions[id]?[jid]?.revision ?? searchRevision
                    turnPositions[id, default: [:]][jid] = TurnSlot(
                        index: i, revision: jid == t.id ? searchRevision : prior)
                }
            } else {
                turnPositions[id, default: [:]][t.id] = TurnSlot(index: old ?? oldCount, revision: searchRevision)
            }
            updateSidebarRequest(t, replacing: previous)
            if old == nil || rows.count != oldCount || previous?.started != t.started {
                transcriptOrders[id, default: 0] &+= 1
            }
            if headerCache[id] != nil,
                old == nil || rows.count != oldCount || previous?.started != t.started
                    || previous?.native != t.native || previous?.files != t.files
            {
                headerCache[id] = nil
            }
            if oldCount == 0 || previous?.groupID != t.groupID || previous?.teamFlow != t.teamFlow
                || previous?.teamInputs != t.teamInputs || removing || reorder
            {
                lists.listed = nil
                lists.teams = nil
                lists.groups = nil
                lists.listedSlots = [:]
                lists.groupSlots = [:]
            }
            if oldCount == 0 {
                // The first turn can make a previously hidden draft searchable by title.
                invalidateSearchList()
            } else if historyHits.results != nil, historyHits.sessions[id] != nil {
                // Sessions matching by metadata alone remain hits regardless of the stream.
                historyHits.dirty.insert(id)
            }
            if removing || reorder || (previous != nil && previous?.groupID != t.groupID) {
                if latestGroupIDs[id] != nil || t.groupID?.isEmpty == false {
                    groupedJobs[id] = nil
                    latestGroupIDs[id] = rows.last { !($0.groupID ?? "").isEmpty }?.groupID
                }
            } else if previous == nil, let group = t.groupID, !group.isEmpty {
                latestGroupIDs[id] = group
                groupedJobs[id]?[group, default: []].append(t.id)
            }

            // In-order appends, updates and completions only touch the active jobs.
            // A recovered older job still needs its original position among ties.
            if removing || !finished || wasFinished == false {
                let priorCount = runningBySession[id]?.count ?? 0
                if removing || (!finished && (reorder || wasFinished == true)) {
                    let running = rows.filter { !$0.done }
                    runningBySession[id] = running.isEmpty ? nil : running
                } else if previous == nil {
                    runningBySession[id, default: []].append(t)
                } else if let i = runningBySession[id]?.firstIndex(where: { $0.id == t.id }) {
                    if !finished {
                        runningBySession[id]?[i] = t
                    } else if priorCount == 1 {
                        runningBySession[id] = nil
                    } else {
                        runningBySession[id]?.remove(at: i)
                    }
                }
                runningCount += (runningBySession[id]?.count ?? 0) - priorCount
            }
            if let cached = phoneTags[id] {
                if cached.prefix != nil, let old, old == oldCount - 1,
                    rows.count == oldCount, previous?.started == t.started
                {
                    phoneTags[id]?.tag = ""
                } else {
                    phoneTags[id] = nil
                }
            }
        }
        if position(id, in: searchListRevision == snapshotRevision ? snapshot.sessions : nil) == nil {
            let pid = register(t.project, makeVisible: false)
            let entry = Conversation(
                id: id, pid: pid, updated: t.started,
                options: Options(
                    mode: t.mode, model: t.model, effort: t.effort, auto: t.auto, provider: t.provider, botID: t.botID,
                    codexAccess: t.codexAccess, codexFast: t.codexFast, codexAccount: t.codexAccount)
            )
            library.sessions.append(entry)
            sessionPositions[id] = library.sessions.count - 1
        }
        if t.phase == "offline", t.agent == "claude", device.online {
            device = DeviceStatus(message: t.error)
        } else if t.phase == "run", !t.liveModel.isEmpty, t.agent == "claude", !device.ready {
            device = DeviceStatus(
                online: true, version: device.version, auth: true, message: "Claude Code 已连接。",
                plan: device.plan, models: device.models)
        }
        guard changed, ready else { return }
        if let previous, !steered.isEmpty {
            for step in previous.blocks {
                steered.remove(step.id)
                if steered.isEmpty { break }
            }
        }
        if previous == nil || !steered.isEmpty {
            updateConversationTitle(id, rows: turns[id] ?? [])
        }
        if finished, wasFinished != true, let i = position(id) {
            var providers = Set([t.agent])
            for step in t.blocks where step.kind == "consult" || step.kind == "subagent" {
                if let provider = step.provider, !provider.isEmpty { providers.insert(provider) }
                else if step.kind == "consult" { providers.insert("codex") }
            }
            for provider in providers where isEnabled(provider) { quotas.taskFinished(provider) }
            let current =
                NSApp.isActive && library.selected == id
                && NSApp.windows.contains(where: { $0.isVisible && $0.isMainWindow })
            // Publish the new time and unread state together. A subscriber
            // should never see a freshly completed background turn as read.
            let markUnread = !current && t.goal?.state != "retrying"
            var row = library.sessions[i]
            row.updated = t.ended
            if markUnread { row.unread = true }
            library.sessions[i] = row
            if markUnread {
                badge()
                if library.notifications && t.phase != "cancelled" {
                    Alerts.shared.show(
                        t, title: library.sessions[i].title, project: (t.project as NSString).lastPathComponent)
                }
            }
            if current, let goal = t.goal, ["blocked", "passed", "paused", "waiting"].contains(goal.state) {
                tell(goal.title + " · 第 \(goal.round) 轮")
            }
            if id == library.selected && inspectorVisible && inspectID == nil && !t.files.isEmpty { inspect(t) }
            save()
        } else if finished, wasFinished == true, t.merge != previous?.merge {
            if id == library.selected { tell(t.mergeTitle) }
        }
    }

    func deferSave() {
        guard !disabledSaves else { return }
        saving?.cancel()
        let job = DispatchWorkItem { [weak self] in self?.save() }
        saving = job
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: job)
    }

    @discardableResult
    func save() -> Bool {
        saving?.cancel()
        saving = nil
        guard !disabledSaves, lease != nil else {
            tell("本地记录目录暂不可写，草稿仅在本次运行中保留。")
            return false
        }
        do {
            let bytes = try JSONEncoder().encode(library)
            try bytes.write(to: Identity.libraryURL, options: .atomic)
            return true
        } catch {
            tell("本地记录未保存。\(error.localizedDescription)")
            return false
        }
    }

    func tell(_ message: String) {
        toast = message
        scheduleToastDismissal()
    }

    func holdToast(_ reading: Bool) {
        readingToast = reading
        // Startup diagnostics have no timer and stay until the user closes them.
        guard pendingToast != nil else { return }
        if reading {
            pendingToast?.cancel()
        } else {
            scheduleToastDismissal()
        }
    }

    func dismissToast() {
        pendingToast?.cancel()
        pendingToast = nil
        readingToast = false
        toast = nil
    }

    private func scheduleToastDismissal() {
        pendingToast?.cancel()
        let job = DispatchWorkItem { [weak self] in self?.dismissToast() }
        pendingToast = job
        if !readingToast { DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: job) }
    }

    func badge() {
        let count = unread
        NSApp.dockTile.badgeLabel = count == 0 ? nil : "\(count)"
    }
    func markRead(_ id: String) {
        if let i = position(id), library.sessions[i].unread {
            preservingOrder(row: i) { $0.sessions[i].unread = false }
            badge()
        }
    }
    func markTeamRead(_ team: ConversationTeam) {
        var rows = library.sessions
        for id in team.members {
            if let i = position(id) { rows[i].unread = false }
        }
        library.sessions = rows
        badge()
    }

    var catalog: ModelCatalog { ModelCatalog(library.cachedModels) }
    var activeEffort: String { effort(for: options) }
    var effortLabel: String { Options.strength(activeEffort) }
    var current: Conversation? {
        let snapshot = library
        return conversation(snapshot.selected, in: snapshot.sessions)
    }
    var currentProject: Project? {
        guard let id = current?.pid else { return nil }
        return project(id)
    }
    var history: [Turn] { turns[library.selected ?? ""] ?? [] }
    var active: [Turn] { runningBySession.values.flatMap { $0 }.sorted { $0.started < $1.started } }
    func hasRunningTurn(in id: String) -> Bool { runningBySession[id] != nil }
    func runningTurn(in id: String) -> Turn? {
        guard let rows = runningBySession[id] else { return nil }
        // Detached members do not occupy the conversation. They only come first to ask for approval.
        if let asking = rows.first(where: { $0.isDetached && $0.pendingApproval != nil }) { return asking }
        return rows.first { $0.phase != "queued" && !$0.isDetached } ?? rows.first { !$0.isDetached } ?? rows.first
    }
    /// A new message has to wait for the current one.
    func isQueueing(in id: String) -> Bool { runningBySession[id]?.contains { !$0.isDetached } ?? false }
    var queueing: Bool { library.selected.map { isQueueing(in: $0) } ?? false }
    var currentRunning: Turn? { library.selected.flatMap { runningTurn(in: $0) } }
    var steeringTarget: String? {
        guard let run = currentRunning, isEnabled(options.agent),
            run.codexAccount == options.accountID,
            run.acceptsSteering(from: options.agent, botID: options.botID, model: requestModel(options)),
            !invitesCollaboration
        else { return nil }
        return run.jid
    }
    var outbox: [Submission] {
        let snapshot = library
        return snapshot.pending.filter { $0.sid == snapshot.selected }
    }
    var ordered: [Conversation] {
        library.sessions.filter { !$0.archived }.sorted { a, b in
            a.pinned != b.pinned ? a.pinned : a.updated > b.updated
        }
    }
    // Drafts remain available to tabs, new-conversation reuse and the task board.
    var openTabs: [Conversation] {
        if let tabs = lists.tabs { return tabs }
        let snapshot = library
        let rows: [Conversation] = (snapshot.tabOrder ?? []).compactMap { id in
            guard let item = conversation(id, in: snapshot.sessions), !item.archived else { return nil }
            return item
        }
        lists.tabs = rows
        lists.tabSlots = Dictionary(rows.indices.map { (rows[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        return rows
    }
    var listedConversations: [Conversation] {
        if let listed = lists.listed { return listed }
        let pending = Set(library.pending.map(\.sid))
        let rows = ordered.filter { $0.imported != nil || turns[$0.id]?.isEmpty == false || pending.contains($0.id) }
        lists.listed = rows
        lists.listedSlots = Dictionary(rows.indices.map { (rows[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        return rows
    }
    var conversationsByProject: [String: [Conversation]] {
        if let groups = lists.groups { return groups }
        let listed = listedConversations
        if lists.teams == nil { lists.teams = ConversationTeam.index(in: self) }
        let rows: [Conversation]
        if let teams = lists.teams, !teams.isEmpty {
            rows = listed.compactMap { item -> Conversation? in
                guard let team = teams[item.id] else { return item }
                return item.id == team.primary ? lists.projectRow(item) : nil
            }.sorted { a, b in
                a.pinned != b.pinned ? a.pinned : a.updated > b.updated
            }
        } else {
            rows = listed
        }
        let groups = Dictionary(grouping: rows, by: \.pid)
        lists.groups = groups
        var slots = [String: Int](minimumCapacity: lists.listedSlots.count)
        for rows in groups.values {
            for i in rows.indices {
                let sid = rows[i].id
                slots[sid] = i
                if let team = lists.teams?[sid] {
                    for member in team.members { slots[member] = i }
                }
            }
        }
        lists.groupSlots = slots
        return groups
    }
    var changes: [Turn] { history.filter { !$0.files.isEmpty }.reversed() }
    var inspected: Turn? {
        guard let id = inspectID else { return history.last { !$0.files.isEmpty } }
        guard let sid = library.selected else { return nil }
        return indexedTurn(id, in: sid)
    }
    var recentProjects: [Project] { library.projects.filter { !$0.hidden } }
    func project(_ id: String) -> Project? { library.projects.first { $0.id == id } }
    var draft: Draft {
        get { current?.draft ?? library.startDraft }
        set { setDraft(newValue, for: library.selected) }
    }
    var options: Options {
        get { current?.options ?? library.defaults }
        set {
            if let i = position(library.selected) {
                preservingOrder(row: i) { $0.sessions[i].options = newValue }
            } else {
                preservingOrder { $0.defaults = newValue }
            }
        }
    }
    func setDraft(_ value: Draft, for id: String?) {
        if let i = position(id) {
            preservingOrder(row: i) { $0.sessions[i].draft = value }
        } else if id == nil {
            preservingOrder { $0.startDraft = value }
        }
    }
    // Canonically equivalent strings can have different UTF-16 selections and
    // different source bytes. Avoid walking the common prefix on ordinary appends.
    nonisolated static func sameDraftText(_ lhs: String, _ rhs: String) -> Bool {
        let match = lhs.utf8.withContiguousStorageIfAvailable { left in
            rhs.utf8.withContiguousStorageIfAvailable { right in
                left.count == right.count && (left.baseAddress == right.baseAddress || left.elementsEqual(right))
            }
        }
        if let match, let equal = match { return equal }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    func setText(_ text: String, for id: String?) {
        if let i = position(id) {
            if !Self.sameDraftText(library.sessions[i].draft.text, text) {
                preservingOrder(row: i) { $0.sessions[i].draft.text = text }
            }
        } else if id == nil && !Self.sameDraftText(library.startDraft.text, text) {
            preservingOrder { $0.startDraft.text = text }
        }
    }
    func adoptDefaults(_ old: Options, _ new: Options) {
        guard let i = position(library.selected),
            !routines.contains(where: { $0.sid == library.sessions[i].id }),
            history.isEmpty, outbox.isEmpty, library.sessions[i].options == old
        else { return }
        library.sessions[i].options = new
    }

    func retry(_ request: Submission, asTurn: Bool = false) {
        guard isEnabled(request.agent) else { tell(disabledMessage(request.agent)); return }
        guard let i = library.pending.firstIndex(where: { $0.id == request.id }) else { return }
        library.pending[i].rejection = nil
        if asTurn { library.pending[i].steerTo = nil }
        guard save() else {
            library.pending[i] = request
            return
        }
        if ready { bridge.post(library.pending[i]) } else { connect() }
    }

    func editRejected(_ request: Submission) {
        guard request.rejection != nil,
            let i = library.sessions.firstIndex(where: { $0.id == request.sid }),
            library.pending.contains(where: { $0.id == request.id })
        else { return }
        if library.sessions[i].draft.isBlank {
            select(request.sid)
        } else {
            newConversation(library.sessions[i].pid, force: true)
        }
        let members = request.members?.map {
            DraftMember(id: $0.memberID ?? Identity.new(),
                options: Options(mode: request.mode, model: $0.model, effort: $0.effort, auto: false,
                    provider: $0.provider, codexAccess: $0.codexAccess, codexFast: $0.codexFast, codexAccount: $0.codexAccount),
                assignment: $0.assignment,
                dependencies: $0.dependencies, writeScopes: $0.writeScopes, followUpJID: $0.followUpJID)
        }
        draft = Draft(text: promptWithAssignment(request.prompt, request.assignment), attachments: request.attachments,
                      members: members, solo: request.solo, goalCommand: request.goalCommand, sessionRefs: request.sessionRefs)
        options = Options(
            mode: request.mode, model: request.model, effort: request.effort, auto: request.auto,
            provider: request.provider, botID: request.botID,
            codexAccess: request.codexAccess ?? library.sessions[i].options.codexAccess,
            codexFast: request.codexFast ?? library.sessions[i].options.codexFast, codexAccount: request.codexAccount)
        library.pending.removeAll { $0.id == request.id }
        focusID += 1
        save()
    }

    func fill(_ text: String, mode: Mode? = nil) {
        draft.text = draft.text.isEmpty ? text : draft.text + "\n" + text
        if let mode { options.mode = mode }
        focusID += 1
    }

    @discardableResult
    func register(_ path: String, makeVisible: Bool = true) -> String {
        if let i = library.projects.firstIndex(where: { $0.path == path }) {
            if makeVisible {
                library.projects[i].hidden = false
                library.projects[i].folded = false
            }
            return library.projects[i].id
        }
        let item = Project(path: path)
        library.projects.insert(item, at: 0)
        return item.id
    }

    func chooseProject(submit: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = "打开项目"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = !submit
        panel.prompt = "打开项目"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { openProject(url) }
        if submit && currentProject != nil { send() }
    }

    func openProject(_ input: URL) {
        let url = input.resolvingSymlinksInPath().standardizedFileURL
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            tell("请选择项目文件夹。")
            return
        }
        let retained = library.selected == nil ? library.startDraft : Draft()
        let pid = register(url.path)
        if !retained.isBlank {
            newConversation(pid, force: true)
            draft = retained
            library.startDraft = Draft()
        } else if let existing = ordered.filter({ $0.pid == pid }).max(by: { $0.updated < $1.updated }) {
            select(existing.id)
        } else {
            newConversation(pid)
        }
    }

    func refreshProject() {
        if previewProject != current?.pid {
            previewProject = current?.pid
            if previewURL != nil { previewURL = nil }
            if webOpen { webOpen = false }
        }
        let folder = currentProject?.url
        if projectReadURL == folder, projectRead != nil { return }
        projectRead?.cancel()
        projectRead = nil
        if folder != projectReadURL {
            if !branch.isEmpty { branch = "" }
            if selectedProjectMissing { selectedProjectMissing = false }
            projectReadURL = folder
        }
        guard let folder else { return }
        // Avoid file-system calls on the input path, in particular on mounted volumes.
        projectRead = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let status = Workspace.readProject(at: folder)
            await self?.applyProject(status, to: folder)
        }
    }

    private func applyProject(_ status: (branch: String, missing: Bool), to folder: URL) {
        guard !Task.isCancelled, projectReadURL == folder else { return }
        projectRead = nil
        guard currentProject?.url == folder else { return }
        if branch != status.branch { branch = status.branch }
        if selectedProjectMissing != status.missing { selectedProjectMissing = status.missing }
    }

    nonisolated static func readProject(at folder: URL) -> (branch: String, missing: Bool) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return ("", true) }
        var folderOrParent = folder
        while folderOrParent.path != "/" && !Task.isCancelled {
            var path = folderOrParent.appendingPathComponent(".git")
            var dir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path.path, isDirectory: &dir) {
                if !dir.boolValue, let text = try? String(contentsOf: path, encoding: .utf8),
                    text.hasPrefix("gitdir: ")
                {
                    path = URL(fileURLWithPath: String(text.dropFirst(8)).trimmed, relativeTo: folderOrParent)
                }
                if let head = try? String(contentsOf: path.appendingPathComponent("HEAD"), encoding: .utf8) {
                    let branch =
                        head.hasPrefix("ref: refs/heads/")
                        ? String(head.dropFirst(16)).trimmed : String(head.prefix(8))
                    return (branch, false)
                }
                break
            }
            folderOrParent.deleteLastPathComponent()
        }
        return ("", false)
    }

    func newConversation(_ projectID: String? = nil, force: Bool = false) {
        guard let pid = projectID ?? current?.pid ?? recentProjects.first?.id else {
            chooseProject()
            return
        }
        if !force,
            let old = ordered.first(where: { item in
                item.pid == pid && item.imported == nil && !item.pinned && item.options == library.defaults && item.label.isEmpty
                    && item.draft.isBlank && (turns[item.id]?.isEmpty ?? true)
                    && !library.pending.contains(where: { $0.sid == item.id })
                    && !routines.contains(where: { $0.sid == item.id })
            })
        {
            select(old.id)
            return
        }
        var initial = library.defaults
        // Only transfer a home draft's speed into its own conversation.
        if initial.botID == nil {
            if library.selected != nil {
                initial.codexFast = nil
                initial.codexAccount = library.defaultCodexAccount
            } else if initial.codexFast != nil {
                library.defaults.codexFast = nil
            }
        }
        let thread = Conversation(pid: pid, options: initial)
        library.sessions.append(thread)
        select(thread.id)
    }

    func select(_ id: String) {
        guard let i = position(id) else { return }
        if revealTurnID != nil { revealTurnID = nil }
        let switching = library.selected != id
        if switching {
            if inspectID != nil { inspectID = nil }
            if inspectPath != nil { inspectPath = nil }
            if diffText != nil { diffText = nil }
            if inspectorVisible { inspectorVisible = false }
        }
        let item = library.sessions[i]
        let project = library.projects.firstIndex { $0.id == item.pid && ($0.folded || $0.hidden) }
        if item.archived { library.sessions[i].archived = false }
        if switching || item.unread || project != nil {
            preservingOrder(row: item.unread ? i : nil) { state in
                state.selected = id
                if item.unread { state.sessions[i].unread = false }
                if let project {
                    state.projects[project].folded = false
                    state.projects[project].hidden = false
                }
            }
        }
        trackTab(id)
        if item.unread { badge() }
        if !query.isEmpty { query = "" }
        if archivedOpen { archivedOpen = false }
        if tasksOpen { tasksOpen = false }
        refreshProject()
        focusID += 1
    }
    func rename(_ id: String, _ value: String) {
        if let i = position(id), !value.trimmed.isEmpty {
            library.sessions[i].label = value.trimmed
            library.sessions[i].titleSource = .manual
            save()
        }
        renameID = nil
    }
    func togglePin(_ id: String) {
        if let i = position(id) { library.sessions[i].pinned.toggle() }
    }
    func toggleProjectPin(_ id: String) {
        guard let team = conversationTeam(id) else { togglePin(id); return }
        var rows = library.sessions
        let positions = team.members.compactMap { position($0) }
        let pinned = positions.contains { rows[$0].pinned }
        for i in positions { rows[i].pinned = !pinned && rows[i].id == team.primary }
        library.sessions = rows
    }

    func archiveProjectRow(_ id: String) {
        guard let team = conversationTeam(id) else { archive(id); return }
        let members = Set(team.members)
        var saved = library
        for i in saved.sessions.indices where members.contains(saved.sessions[i].id) {
            saved.sessions[i].archived = true
        }
        saved.tabOrder?.removeAll { members.contains($0) }
        library = saved
        if let selected = saved.selected, members.contains(selected) {
            if let pid = current?.pid, let next = conversationsByProject[pid]?.first {
                selectProjectRow(next.id)
            } else {
                leaveSelection()
            }
        }
        badge()
    }

    func archive(_ id: String) {
        if let i = position(id) {
            library.sessions[i].archived = true
            library.tabOrder?.removeAll { $0 == id }
            if library.selected == id { leaveSelection() }
            badge()
        }
    }
    func deleteConversation(_ id: String) {
        guard let item = library.sessions.first(where: { $0.id == id }) else { return }
        let before = library
        let jobs = Set((turns[id] ?? []).map(\.id))
        library.sessions.removeAll { $0.id == id }
        library.tabOrder?.removeAll { $0 == id }
        library.closedTabs?.removeAll { $0 == id }
        library.pending.removeAll { $0.sid == id }
        for job in jobs { library.savedReviews?.removeAll(for: job) }
        // Keep the schedule editable so it can be assigned to another conversation.
        for i in routines.indices where routines[i].sid == id { library.schedules?[i].enabled = false }
        library.deletedSessions = (library.deletedSessions ?? []).union([id])
        if before.selected == id {
            let rows = listedConversations
            library.selected = openTabs.last?.id ?? rows.first(where: { $0.pid == item.pid })?.id ?? rows.first?.id
        }
        // The selection, outbox and deletion must survive a restart together.
        guard save() else {
            library = before
            tell("未能保存，已保留这条对话。")
            return
        }
        sessionPositions.removeAll(keepingCapacity: true)
        runningCount -= runningBySession.removeValue(forKey: id)?.count ?? 0
        latestGroupIDs[id] = nil
        groupedJobs[id] = nil
        transcriptOrders[id] = nil
        transcriptIndex.remove(id)
        headerCache[id] = nil
        transcriptReading.remove(id)
        transcriptSelections[id] = nil
        recentTabIDs.removeAll { $0 == id }
        phoneTags[id] = nil
        objectWillChange.send()
        turnPositions[id] = nil
        sidebarRequests[id] = nil
        historyRevisions[id] = nil
        historyHits.sessions[id] = nil
        historyHits.imported[id] = nil
        journals[id] = nil
        prefixRevisions[id] = nil
        reviewRevisions[id] = nil
        seenSteering[id] = nil
        turns[id] = nil
        for job in jobs { localOps[job] = nil }
        if renameID == id { renameID = nil }
        if before.selected == id {
            inspectID = nil
            inspectPath = nil
            diffText = nil
            inspectorVisible = false
            revealTurnID = nil
            if let next = library.selected { select(next) } else { refreshProject() }
        }
        badge()
        armRoutines()
        if ready { bridge.post(["op": "deleteSession", "sid": id]) }
    }
    func leaveSelection() {
        if let next = listedConversations.first {
            select(next.id)
        } else {
            library.selected = nil
            inspectorVisible = false
            refreshProject()
        }
    }
    func hideProject(_ pid: String) {
        if let p = library.projects.firstIndex(where: { $0.id == pid }) { library.projects[p].hidden = true }
        for i in library.sessions.indices where library.sessions[i].pid == pid { library.sessions[i].archived = true }
        if current?.pid == pid { leaveSelection() }
        badge()
    }
    func toggleFold(_ pid: String) {
        if let i = library.projects.firstIndex(where: { $0.id == pid }) { library.projects[i].folded.toggle() }
    }
    func moveSelection(_ step: Int) {
        let groups = conversationsByProject
        let rows = recentProjects.flatMap { groups[$0.id] ?? [] }
        guard !rows.isEmpty else { return }
        let selected = selectedProjectRowID
        let idx = rows.firstIndex(where: { $0.id == selected }) ?? (step > 0 ? -1 : 0)
        selectProjectRow(rows[(idx + step + rows.count) % rows.count].id)
    }
    func search() {
        searchRequested = true
        sidebarVisible = true
        searchID += 1
    }
    func matches(_ text: String) -> [Conversation] {
        let term = text.trimmed
        if historyHits.term != term { historyHits = HistoryHits(term: term) }
        if historyHits.dirty.isEmpty, let results = historyHits.results { return results }
        let rows = Self.search(
            term, library: library, turns: turns, revisions: historyRevisions,
            prefixes: prefixRevisions, hits: &historyHits)
        historyHits.store(rows)
        return rows
    }

    func searchInBackground(_ term: String) async -> [Conversation]? {
        guard !Task.isCancelled else { return nil }
        if historyHits.term == term, historyHits.dirty.isEmpty, let results = historyHits.results { return results }
        let revision = searchRevision
        let task = Task.detached(priority: .userInitiated) {
            [library, turns, historyRevisions, prefixRevisions, historyHits] in
            var hits = historyHits.term == term ? historyHits : HistoryHits(term: term)
            let rows = Self.search(
                term, library: library, turns: turns, revisions: historyRevisions,
                prefixes: prefixRevisions, hits: &hits, cancelled: { Task.isCancelled })
            return (rows, hits)
        }
        let (rows, hits) = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled else { return nil }
        historyHits = hits
        // A full search can overlap multiple frames. Recheck just those sessions
        // on the next pass, unless even the library metadata changed meanwhile.
        historyHits.store(searchListRevision <= revision ? rows : nil)
        if searchRevision != revision, historyHits.results != nil {
            for (id, version) in historyRevisions where version > revision && historyHits.sessions[id] != nil {
                historyHits.dirty.insert(id)
            }
        }
        return rows
    }

    private nonisolated static func search(
        _ term: String, library: Library, turns: [String: [Turn]], revisions: [String: UInt64],
        prefixes: [String: PrefixRevision], hits: inout HistoryHits, cancelled: () -> Bool = { false }
    ) -> [Conversation] {
        // The public answer joins text blocks with two line breaks. Only a
        // multiline query can match across the join. Keep tool output private.
        let multiline = term.utf8.contains(10)
        let probe = SearchProbe(term, mode: .localized)
        func matchesText(_ source: String) -> Bool {
            probe.mayMatch(source) && source.localizedCaseInsensitiveContains(term)
        }
        func contains(_ turn: Turn) -> Bool {
            if matchesText(turn.prompt)
                || turn.files.contains(where: { matchesText($0.path) })
            {
                return true
            }
            for step in turn.blocks where step.kind == "steer" || (!multiline && step.kind == "text") {
                if cancelled() { return false }
                if matchesText(step.body) { return true }
            }
            return multiline && matchesText(turn.answer)
        }
        func historyMatch(_ sid: String, _ history: [Turn]) -> Bool {
            guard let tail = history.last, let revision = revisions[sid] else { return false }
            let old = hits.sessions[sid]
            if let old, old.revision == revision { return old.found }
            var prefix: Bool?
            var sole: Int?
            if let old, let version = prefixes[sid] {
                if old.revision >= version.changed {
                    prefix = old.prefix
                    sole = old.solePrefixHit
                } else if old.revision == version.appendedAfter {
                    prefix = old.found
                    if old.prefix == false && old.found { sole = history.count - 2 }
                } else if let edit = version.edit, old.revision >= edit.since,
                    old.prefix == false || old.solePrefixHit == edit.index
                {
                    // Only this slot can now match. Recheck its complete public
                    // content even for an equal-length or canonical rewrite.
                    prefix = contains(history[edit.index])
                    if prefix == true { sole = edit.index }
                }
            }
            var found = prefix == true || contains(tail)
            if !found && prefix == nil {
                for i in history.indices.dropLast().reversed() {
                    if cancelled() { return false }
                    if contains(history[i]) {
                        found = true
                        // Scanning newest first proves uniqueness only at zero.
                        if i == 0 { sole = i }
                        break
                    }
                }
                prefix = found
            }
            hits.sessions[sid] = .init(revision: revision, prefix: prefix, solePrefixHit: sole, found: found)
            return found
        }

        // A streaming frame cannot change the sorting keys, titles, projects
        // or pending messages. As long as all history predicates stay equal,
        // the entire result (including the order of ties) is unchanged.
        if let previous = hits.results {
            var unchanged = true
            for sid in hits.dirty {
                if cancelled() { return [] }
                guard let old = hits.sessions[sid],
                    historyMatch(sid, turns[sid] ?? []) == old.found
                else {
                    unchanged = false
                    break
                }
            }
            if unchanged { return previous }
        }

        let projectIDs = Set(library.projects.lazy.filter { matchesText($0.name) }.map(\.id))
        var pending = Set<String>(), queuedHits = Set<String>()
        for request in library.pending {
            if cancelled() { return [] }
            pending.insert(request.sid)
            if matchesText(request.prompt) { queuedHits.insert(request.sid) }
        }
        var matches: [Conversation] = []
        for s in library.sessions {
            if cancelled() { return [] }
            let history = turns[s.id] ?? []
            guard s.imported != nil || !history.isEmpty || pending.contains(s.id) else { continue }
            if matchesText(s.title) || projectIDs.contains(s.pid)
                || s.importedLabel.map(matchesText) == true || queuedHits.contains(s.id) {
                matches.append(s)
                continue
            }
            // A source-only conversation has no local turn or turn revision. Preserve
            // per-query hits across streaming refreshes without retaining the transcript.
            if !term.isEmpty, let origin = s.imported {
                let found: Bool
                if let prior = hits.imported[s.id], prior.origin == origin {
                    found = prior.found
                } else if let rows = try? ImportedTranscript.read(root: Identity.root, sid: s.id, origin: origin) {
                    var match = false
                    for row in rows {
                        if cancelled() { return [] }
                        if matchesText(row.text) {
                            match = true
                            break
                        }
                    }
                    hits.imported[s.id] = (origin, match)
                    found = match
                } else {
                    found = false
                }
                if found {
                    matches.append(s)
                    continue
                }
            }
            if historyMatch(s.id, history) { matches.append(s) }
        }
        return matches.sorted { $0.updated > $1.updated }
    }

    func send(steerTo target: String? = nil) {
        guard draft.hasContent, processing == 0 else { return }
        guard isEnabled(options.agent) else { tell(disabledMessage(options.agent)); return }
        // AppKit may still have the previous Return action while the editor updates.
        let steerTo = target != nil && target == currentRunning?.jid && invitesCollaboration ? nil : target
        if let steerTo, steerTo != steeringTarget {
            tell("原任务已无法接收引导，消息已留在输入框。")
            return
        }
        if let id = options.botID, !bots.contains(where: { $0.id == id && $0.options.agent == options.agent }) {
            tell("Bot 配置已变更，请重新选择。")
            return
        }
        if currentProject == nil { openScratch(transfer: true) }
        guard let project = currentProject, let id = library.selected else { return }
        guard let idx = position(id) else { return }
        var cmd = submission(sid: id, project: project, content: draft, options: options)
        do {
            try validate(draft, for: options, project: project)
            try configureCollaboration(&cmd)
        } catch { tell(error.localizedDescription); return }
        if draft.solo == true && draftMembers.isEmpty { cmd.solo = true }
        if !draftMembers.isEmpty, let source = draft.proposalJID {
            if let prior = history.first(where: { $0.jid == source }), prior.teamProposal?.isOpen != true {
                if let target = prior.teamProposal?.startedJID {
                    revealTurnID = target
                    tell("这份分工已开始，未重复派发。调整内容仍在输入框里。")
                } else {
                    tell("这份分工已处理，调整内容仍在输入框里。可先恢复原建议再发送。")
                }
                return
            }
            cmd.proposalSource = source
            if history.first(where: { $0.jid == source })?.teamProposal?.isPool == true { cmd.swarm = true }
        }
        if library.autoTeam == true, draftMembers.isEmpty, draft.solo != true, steerTo == nil { cmd.autoTeam = true }
        cmd.steerTo = steerTo
        let before = library.sessions[idx]
        library.sessions[idx].suggestTitle(cmd.prompt, attachments: cmd.attachments)
        library.sessions[idx].updated = Date.now.timeIntervalSince1970
        library.pending.append(cmd)
        library.sessions[idx].draft = Draft()
        guard save() else {
            library.sessions[idx] = before
            library.pending.removeAll { $0.id == cmd.id }
            return
        }
        focusID += 1
        scrollID += 1
        routeHint = nil
        routeAsked = nil
        if ready { bridge.post(cmd) } else { connect() }
        if library.notifications && !askedForAlert {
            askedForAlert = true
            Alerts.shared.request()
        }
    }

    private func promptWithAssignment(_ prompt: String, _ assignment: String?) -> String {
        guard let assignment, !assignment.trimmed.isEmpty else { return prompt }
        return ["你本次负责的部分\n" + assignment, prompt].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func retryGemini(_ t: Turn) {
        guard t.agent == "agy", t.phase == "error", t.blocks.isEmpty, t.native.isEmpty,
            let session = library.sessions.first(where: { $0.id == t.sid })
        else { return }
        let previous = Options(mode: t.mode, model: t.model, effort: t.effort, auto: t.auto, provider: "agy", botID: t.botID)
        do {
            try dispatch(
                content: Draft(text: t.prompt, attachments: t.attachments), pid: session.pid, sid: t.sid,
                recipients: [Recipient(options: previous, assignment: t.assignment ?? "")])
            scrollID += 1
        } catch { tell(error.localizedDescription) }
    }

    func reuse(_ t: Turn, newThread: Bool = false, steering: Step? = nil) {
        if newThread, let pid = library.sessions.first(where: { $0.id == t.sid })?.pid {
            newConversation(pid, force: true)
        }
        // Append only the requested message. Keep this draft's own team and proposal together.
        var copy = draft
        if steering == nil, let refs = t.sessionRefs {
            copy.sessionRefs = ((copy.sessionRefs ?? []) + refs).uniqueSources
        }
        let message = steering?.body ?? promptWithAssignment(t.prompt, t.assignment)
        if !message.isEmpty {
            if copy.text.trimmed.isEmpty { copy.text = message } else { copy.text += "\n" + message }
        }
        let attachments = steering.map { $0.attachments ?? [] } ?? t.attachments
        for a in attachments where !copy.attachments.contains(a) { copy.attachments.append(a) }
        draft = copy
        focusID += 1
    }

    func control(_ request: WorkControl) async throws {
        guard ready else { throw DispatchFailure("本地服务正在连接，请稍后重试。") }
        try await withCheckedThrowingContinuation { continuation in
            pendingAnswers[request.ticket] = continuation
            bridge.post(request)
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                self?.expireAnswer(request.ticket)
            }
        }
    }

    func respondToCodex(jid: String, requestID: String, choice: String) {
        guard let turn = currentRunning, turn.jid == jid,
            turn.approvalReply(requestID: requestID, choice: choice) != nil
        else { return }
        guard ready else {
            connect()
            tell("正在恢复本地服务，请稍后重试。")
            return
        }
        Task {
            do {
                try await sendAnswer(
                    for: turn, id: requestID, choice: choice, answer: nil, dismiss: false, requestID: Identity.new())
            } catch { tell(error.localizedDescription) }
        }
    }

    func command(_ op: String, _ t: Turn, steerTo target: String? = nil) {
        if !ready {
            connect()
            tell("正在恢复本地服务，请稍后重试。")
            return
        }
        if op == "promote" {
            guard isEnabled(t.agent), let target, let item = history.first(where: { $0.jid == t.jid }),
                let request = item.promotion(to: currentRunning), request["steerTo"] == target
            else { return }
            bridge.post(request)
            return
        }
        if ["apply", "undo"].contains(op) { localOps[t.id] = op }
        bridge.post(["op": op, "jid": t.id])
    }
    private var previewProject: String?
    func openWeb(_ url: URL? = nil) {
        inspectorVisible = false
        previewProject = current?.pid
        if let url { previewURL = url }
        webOpen = true
    }
    func closeDetail() {
        inspectorVisible = false
        webOpen = false
    }
    func toggleWeb() {
        if webOpen { webOpen = false } else { openWeb() }
    }
    func toggleInspector() {
        if inspectorVisible {
            inspectorVisible = false
        } else if let item = inspected {
            inspect(item, path: inspectPath)
        } else {
            inspectorVisible = true
        }
    }
    func inspect(_ t: Turn, path: String? = nil) {
        inspectorVisible = true
        inspectID = t.id
        if let target = path ?? t.files.first?.path { fetchDiff(t.id, target) }
    }
    func fetchDiff(_ id: String, _ path: String) {
        inspectID = id
        inspectPath = path
        diffText = nil
        bridge.post(["op": "diff", "jid": id, "path": path])
    }

    func addFiles() {
        let destination = library.selected
        let panel = NSOpenPanel()
        panel.title = "添加图片或文件"
        panel.prompt = "添加"
        panel.directoryURL = currentProject?.url
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        guard panel.runModal() == .OK else { return }
        guard destination == library.selected else {
            tell("已切换对话，文件未添加。")
            return
        }
        attach(panel.urls)
    }

    func attach(_ urls: [URL]) {
        for u in urls {
            let url = u.resolvingSymlinksInPath()
            if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image), type != .svg {
                importAttachment(source: .file(url), image: true)
            } else if let project = currentProject, url.path.hasPrefix(project.path + "/") {
                draft.attachments.append(Attachment(kind: "reference", name: url.lastPathComponent, path: url.path))
            } else if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                openProject(url)
            } else {
                importAttachment(source: .file(url), image: false)
            }
        }
    }

    enum Source {
        case file(URL)
        case paste(Data)
    }
    func pasteImages(_ data: [Data]) { for item in data { importAttachment(source: .paste(item), image: true) } }
    private func importAttachment(source: Source, image: Bool) {
        // Reserve an ordered slot in the draft. It follows the draft into a newly chosen project.
        let slot = Attachment(kind: "importing", name: "正在添加", path: "")
        draft.attachments.append(slot)
        focusID += 1
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result<Attachment, Error> {
                let name: String
                let bytes: Data
                switch source {
                case .file(let url):
                    name = url.lastPathComponent
                    bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                case .paste(let data):
                    name = "截图"
                    bytes = data
                }
                let file: Data
                let ext: String
                if image {
                    (file, ext) = try ImagePayload.prepare(bytes)
                } else {
                    guard String(data: bytes, encoding: .utf8) != nil, !bytes.contains(0) else {
                        throw CocoaError(.fileReadInapplicableStringEncoding)
                    }
                    file = bytes
                    ext = "txt"
                }
                let dest = Identity.media.appendingPathComponent(Identity.new() + "." + ext)
                try file.write(to: dest, options: .atomic)
                return Attachment(id: slot.id, kind: image ? "image" : "file", name: name, path: dest.path)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.finishImport(slot.id, result: result)
            }
        }
    }

    private func finishImport(_ id: String, result: Result<Attachment, Error>) {
        let session = library.sessions.first { $0.draft.attachments.contains(where: { $0.id == id }) }
        var target = session?.draft ?? library.startDraft
        guard let index = target.attachments.firstIndex(where: { $0.id == id }) else {
            if let item = try? result.get() { try? FileManager.default.removeItem(at: item.url) }
            return
        }
        switch result {
        case .success(let item): target.attachments[index] = item
        case .failure(let err):
            target.attachments.remove(at: index)
            tell("无法添加这个附件。\(err.localizedDescription)")
        }
        setDraft(target, for: session?.id)
    }

    func removeAttachment(_ id: String) { draft.attachments.removeAll { $0.id == id } }
    func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        let copied = NSPasteboard.general.setString(value, forType: .string)
        tell(copied ? "已复制" : "无法写入剪贴板，请重试。")
    }
}

// Pending and accepted messages share a wire ID, but have different row state.
enum TranscriptID: Hashable {
    case turn(String)
    case header(String)
    case pending(String)
    case step(String, String)
    case commands(String)
    case summary(String)
    case footer(String)
    case imported(Int)
    case end
}

// A conversation's outer list depends only on the order of the turns.
// Each mounted turn is responsible for its own (possibly very long) step list.
struct TranscriptSection: Identifiable, Equatable {
    let id: TranscriptID
    let index: Int

    static func sections(_ turns: [Turn]) -> [Self] {
        turns.indices.map { Self(id: .turn(turns[$0].id), index: $0) }
    }

    func source(in turns: [Turn]) -> Turn? {
        guard turns.indices.contains(index), .turn(turns[index].id) == id else { return nil }
        return turns[index]
    }
}

// The transcript view is recreated on a tab change. Reuse recent section
// arrays without retaining the turns, their text or any mounted views.
@MainActor
final class TranscriptIndex {
    private weak var workspace: Workspace?
    private var cached: [(session: String, revision: UInt64, sections: [TranscriptSection])] = []

    func remove(_ session: String) { cached.removeAll { $0.session == session } }

    func sections(in ws: Workspace) -> [TranscriptSection] {
        guard let session = ws.library.selected else { return [] }
        if workspace !== ws {
            cached.removeAll()
            workspace = ws
        }
        let revision = ws.transcriptOrderRevision(session)
        if let i = cached.lastIndex(where: { $0.session == session }) {
            if cached[i].revision == revision {
                if i != cached.count - 1 {
                    let hit = cached.remove(at: i)
                    cached.append(hit)
                }
                return cached[cached.count - 1].sections
            }
            cached.remove(at: i)
        }
        let sections = TranscriptSection.sections(ws.history)
        if cached.count >= 8 { cached.removeFirst() }
        cached.append((session, revision, sections))
        return sections
    }
}

// Keep a row and its distance from the top, never the message or a window.
// Absence means to follow the latest reply, even if it grew while away.
struct TranscriptPosition: Equatable {
    let id: TranscriptID
    let top: CGFloat
}

@MainActor
final class TranscriptReadingPositions {
    private var saved: [String: TranscriptPosition] = [:]

    subscript(_ session: String?) -> TranscriptPosition? {
        get { session.flatMap { saved[$0] } }
        set { if let session { saved[session] = newValue } }
    }

    func remove(_ id: String) { saved[id] = nil }
}

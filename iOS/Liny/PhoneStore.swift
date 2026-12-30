import Combine
import CryptoKit
import Foundation

extension PhoneQuestion {
    // A provider may reuse ids. An old tap or receipt must never approve or hide
    // a different operation that happened to be given the same identifiers.
    var replyBasis: Data {
        let parts = [pid, sid, groupID ?? "", member, kind, title, detail, acceptsAnswer ? "1" : "0"]
            + options.flatMap { [$0.id, $0.label] }
        return Data(SHA256.hash(data: (try? JSONEncoder().encode(parts)) ?? Data()))
    }
}

struct ReplyOptions: Codable, Equatable {
    var target: Target
    var auto: Bool
}

enum PhoneRoute: Hashable {
    case project(String)
    case session(String)
    case questions(String?)
    case question(QuestionKey)

    var sessionID: String? {
        if case .session(let id) = self { return id }
        return nil
    }
}

@MainActor final class PhoneStore: ObservableObject {
    @Published private(set) var paired = false
    @Published private(set) var awaitingProtectedData = false
    @Published private(set) var pairing = false
    @Published private(set) var needsAddress = false
    @Published private(set) var address: String?
    private(set) var legacyAddress: String?
    @Published private(set) var sending = false
    @Published private(set) var catalog: Catalog?
    private var knownProviders: KnownProviders?
    private var listing = InboxListing()
    var projectIndex: ProjectIndex { listing.projects }
    @Published private(set) var ignoredReminders = Set<InboxDigest.IgnoreKey>()
    private static let ignoredKey = "liny.ignoredReminders.v1"
    @Published private(set) var pinnedProjects: Set<String> = []
    @Published private(set) var conversation: Conversation?
    private var knownTurns: KnownTurns?
    private(set) var turnsRevision = 0
    @Published private(set) var pending: Submission?
    @Published private(set) var checkingReceipt = false
    @Published private(set) var missingReceipt = false
    private var lookupID: UUID?
    private var nextLookup: ContinuousClock.Instant?
    private var recheckOnReturn = false
    private var lookupDelay = 5
    @Published private(set) var pendingIssue = ""
    @Published private(set) var recentReceipts: [AcceptedTask] = []
    @Published private(set) var deliveryNotice: AcceptedTask?
    @Published private(set) var receiptSaveIssue = ""
    @Published private(set) var deliveryUpdates: [String: String] = [:]
    @Published private(set) var issue = ""
    @Published private(set) var lastUpdate: Date?
    // The catalog can still be useful after a failed sync or route change.
    // Neither navigating away from a detail error nor saving an address
    // confirms a fresh catalog on the selected route.
    enum AddressSync: Equatable {
        case waiting, current, interrupted
    }
    @Published private(set) var addressSync: AddressSync = .waiting
    @Published var path: [PhoneRoute] = [] {
        didSet {
            if path != oldValue { navigationID += 1 }
            if currentSessionID != oldValue.last?.sessionID {
                refreshID += 1
                knownTurns = nil
                conversation = nil
                revealQuestionJob = nil
                issue = ""
            }
        }
    }
    @Published private(set) var draftIssue = ""
    @Published private(set) var newTaskDrafts: [String: NewTaskDraft] = [:]
    @Published private(set) var questionDraftSources: [QuestionKey: PhoneQuestion] = [:]
    @Published var replyDrafts: [String: String] = [:] {
        didSet { edited(oldValue, replyDrafts, at: PhoneDraftID.reply) }
    }
    @Published var replySelections: [String: NSRange] = [:] {
        didSet { edited(oldValue, replySelections, at: PhoneDraftID.reply, caretOnly: true) }
    }
    @Published var replyImages: [String: PhoneImageDraft] = [:] {
        didSet { edited(oldValue, replyImages, at: PhoneDraftID.reply) }
    }
    @Published private(set) var failedRetry: RejectedTask?
    @Published var replyMembers: [String: [Target]] = [:] {
        didSet { edited(oldValue, replyMembers, at: PhoneDraftID.reply) }
    }
    @Published var replyOptions: [String: ReplyOptions] = [:] {
        didSet { edited(oldValue, replyOptions, at: PhoneDraftID.reply) }
    }
    @Published var replyRefs: [String: [SessionReference]] = [:] {
        didSet { edited(oldValue, replyRefs, at: PhoneDraftID.reply) }
    }
    // A key with an empty command means the goal is on but still needs its check.
    @Published var replyGoals: [String: String] = [:] {
        didSet { edited(oldValue, replyGoals, at: PhoneDraftID.reply) }
    }
    @Published var crewDrafts: [String: String] = [:] {
        didSet { edited(oldValue, crewDrafts, at: PhoneDraftID.crew) }
    }
    @Published private var goalWatch = GoalWatch()
    private static let actionIDsKey = "liny.pendingActionIDs"
    private var actionRetries: [String: String] = [:] {
        didSet {
            if actionRetries.isEmpty {
                preferences.removeObject(forKey: Self.actionIDsKey)
            } else {
                preferences.set(actionRetries, forKey: Self.actionIDsKey)
            }
        }
    }
    private var activeActionIDs = Set<String>()
    @Published var questionDrafts: [QuestionKey: String] = [:] {
        didSet { edited(oldValue, questionDrafts, at: PhoneDraftID.question) }
    }
    @Published private(set) var answering = Set<QuestionKey>()
    @Published private(set) var answered = Set<QuestionKey>()
    @Published var revealQuestionJob: String?
    private var pendingAnswers: [QuestionReply] = []
    private var pendingQuestionBases: [String: Data] = [:]
    private var acknowledgedBases: [QuestionKey: Data] = [:]
    private var refreshID = 0
    private var explicitRefreshID: Int?
    private var routeRevision = 0
    private var navigationID = 0
    private var token: String?
    private var pendingTeamFlow: String?
    private var pendingDraftRevisions: [String: UUID] = [:]
    private var legacyPendingTaskID: String?
    private let draftRoot: URL
    private var archive: PhoneDraftArchive?
    private var drafts: [PhoneDraftID: PhoneDraft] = [:]
    private var pendingDraftWrites: Set<PhoneDraftID> = []
    private var storedImages: [PhoneDraftID: PhoneImageDraft] = [:]
    private var damagedDrafts = false
    private var applyingDrafts = false
    private(set) var draftSession = UUID()
    private let vault: DeviceVault
    private var api: PhoneAPI
    private let client: LinkClient?
    let preferences: UserDefaults
    static let inboxVisitKey = "liny.inboxVisit.v1"
    private static let pinsKey = "liny.pinnedProjectIDs"
    nonisolated static let patchReviewKey = "liny.patchReviews.v1"
    nonisolated static let readingKey = "liny.threadReading.v1"
    var readingDevice: String? {
        token.map { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() }
    }
    private var lastGroup: [String] = []
    var currentSessionID: String? { path.last?.sessionID }

    init(
        api: PhoneAPI = LinkClient(), vault: DeviceVault = KeychainVault(),
        preferences: UserDefaults = .standard, draftRoot: URL? = nil
    ) {
        let storage = vault is KeychainVault ? URL.applicationSupportDirectory : FileManager.default.temporaryDirectory
        self.draftRoot = draftRoot ?? storage.appendingPathComponent("LinyDrafts.v1", isDirectory: true)
        self.api = api
        self.client = api as? LinkClient
        self.vault = vault
        self.preferences = preferences
        restoreStoredPairing()
    }

    func retryLockedPairing() {
        guard awaitingProtectedData, token == nil, !pairing else { return }
        restoreStoredPairing()
    }

    private func restoreStoredPairing() {
        do {
            let record = try vault.load()
            awaitingProtectedData = false
            issue = ""
            guard let record else { return }
            token = record.token
            actionRetries = preferences.dictionary(forKey: Self.actionIDsKey) as? [String: String] ?? [:]
            pending = record.pending
            recentReceipts = record.recentReceipts ?? []
            failedRetry = record.rejectedTask
            pendingTeamFlow = record.pendingTeamFlow
            pendingAnswers = record.pendingAnswers ?? []
            pendingQuestionBases = record.pendingQuestionBases ?? [:]
            pendingDraftRevisions = record.pendingDraftRevisions ?? [:]
            if let pending, pendingDraftRevisions[pending.requestID] == nil {
                legacyPendingTaskID = pending.requestID
            }
            restoreDrafts(token: record.token)
            if let data = preferences.data(forKey: Self.ignoredKey),
                let saved = try? PropertyListDecoder().decode(Set<InboxDigest.IgnoreKey>.self, from: data)
            {
                ignoredReminders = saved
            }
            pinnedProjects = Set(preferences.stringArray(forKey: Self.pinsKey) ?? [])
            if let client {
                guard let raw = record.address,
                    let restored = try? client.bound(to: raw) else {
                    // A configured legacy relay is only a hint. Saving it before an
                    // authenticated read lets a wrong relay's first 401 erase the
                    // original device, its outbox and outstanding answers.
                    if record.address == nil,
                        let hint = client.origin?.absoluteString
                            ?? (Bundle.main.object(forInfoDictionaryKey: "LinyLegacyRelayURL") as? String),
                        let candidate = try? client.bound(to: hint)
                    {
                        legacyAddress = candidate.origin?.absoluteString
                    }
                    needsAddress = true
                    return
                }
                self.api = restored
                address = restored.origin?.absoluteString
            }
            paired = true
        } catch {
            awaitingProtectedData = error is DeviceVaultReadFailure
            issue = error.localizedDescription
        }
    }

    func pair(_ raw: String) async {
        guard !paired, !pairing else { return }
        awaitingProtectedData = false
        if needsAddress {
            await updateAddress(raw)
            return
        }
        pairing = true
        issue = ""
        defer { pairing = false }
        do {
            let selected = try client?.bound(to: raw)
            let endpoint: PhoneAPI = selected ?? api
            let key = try await endpoint.pair(raw)
            let origin = selected?.origin?.absoluteString
            do { try vault.save(DeviceRecord(token: key, pending: nil, address: origin)) } catch {
                Task { try? await endpoint.revoke(key) }
                throw error
            }
            api = endpoint
            knownTurns = nil
            knownProviders = nil
            address = origin
            token = key
            actionRetries.removeAll()
            draftSession = UUID()
            archive = PhoneDraftArchive(token: key, root: self.draftRoot)
            // A newly paired device starts with an empty workspace, even if a
            // development peer reissues the same synthetic token.
            try? archive?.removeAll()
            clearPins()
            paired = true
        } catch { issue = Self.message(error) }
    }

    enum AddressUpdate: Equatable {
        case saved, cancelled
        case failed(String)
    }

    /// Validate a new route with an authenticated, read-only state request.
    /// A typo or a different Mac must never erase pending requests or the old key.
    @discardableResult
    func updateAddress(_ raw: String, reportIssue: Bool = true) async -> AddressUpdate {
        guard let token, let client, !pairing, !Task.isCancelled else { return .cancelled }
        pairing = true
        refreshID += 1
        if reportIssue { issue = "" }
        defer { pairing = false }
        do {
            guard let target = try? client.bound(to: raw), let verifiedAddress = target.origin?.absoluteString else {
                throw LinkFailure.rejected("地址格式不正确。请粘贴电脑「手机控制」里的连接地址或完整配对链接。")
            }
            _ = try await target.state(token)
            try Task.checkCancellation()
            guard token == self.token else { return .cancelled }
            guard var record = try vault.load(), record.token == token else { throw LinkFailure.storage }
            record.address = verifiedAddress
            try vault.save(record)
            routeRevision += 1
            knownTurns = nil
            knownProviders = nil
            api = target
            addressSync = .waiting
            address = record.address
            legacyAddress = nil
            needsAddress = false
            issue = ""
            paired = true
            return .saved
        } catch {
            guard self.token == token, !Task.isCancelled, !(error is CancellationError) else { return .cancelled }
            let message = error as? LinkFailure == .expired
                ? "这个地址没有识别原配对。请核对原电脑「手机控制」里的地址。"
                : Self.message(error)
            if reportIssue { issue = message }
            return .failed(message)
        }
    }

    var inboxQuestions: [PhoneQuestion] {
        guard !ignoredReminders.isEmpty else { return questions }
        return questions.filter { !ignoredReminders.contains(.init(question: $0)) }
    }

    func reminders(for sid: String) -> [InboxDigest.Entry] {
        listing.reminders[sid] ?? []
    }

    func setIgnored(_ ignored: Bool, entry: InboxDigest.Entry, pairing: UUID) {
        guard paired, pairing == draftSession, let catalog, entry.kind != .completed else { return }
        let key = InboxDigest.IgnoreKey(entry: entry)
        guard reminders(for: entry.sid).contains(where: { InboxDigest.IgnoreKey(entry: $0) == key }) else { return }
        var keys = ignoredReminders
        if ignored { keys.insert(key) } else { keys.remove(key) }
        guard keys != ignoredReminders else { return }
        listing = InboxListing(catalog: catalog, acknowledged: acknowledgedBases, ignored: keys)
        saveIgnored(keys)
    }

    private func saveIgnored(_ keys: Set<InboxDigest.IgnoreKey>) {
        guard keys != ignoredReminders else { return }
        if keys.isEmpty {
            preferences.removeObject(forKey: Self.ignoredKey)
        } else if let data = try? PropertyListEncoder().encode(keys) {
            preferences.set(data, forKey: Self.ignoredKey)
        }
        ignoredReminders = keys
    }

    func togglePin(_ pid: String) {
        if !pinnedProjects.insert(pid).inserted { pinnedProjects.remove(pid) }
        preferences.set(pinnedProjects.sorted(), forKey: Self.pinsKey)
    }

    private func clearPins() {
        pinnedProjects.removeAll()
        preferences.removeObject(forKey: Self.pinsKey)
        ignoredReminders.removeAll()
        preferences.removeObject(forKey: Self.ignoredKey)
        preferences.removeObject(forKey: Self.inboxVisitKey)
        preferences.removeObject(forKey: Self.patchReviewKey)
        preferences.removeObject(forKey: Self.readingKey)
    }

    func enterComposer() {
        // An acknowledgement from the previous screen must not move the new draft.
        navigationID += 1
    }

    func leaveComposer() {
        // A dismissed sheet must not pull the reader into a late acknowledgement.
        navigationID += 1
    }

    // Route to the job shown on the card. Another attempt may reuse its
    // session and name, or change the recommendation while this sheet is open.
    @discardableResult
    func openTeamTurn(_ member: TeamOverview.Member, in team: TeamOverview, recommended: Bool = false) -> Bool {
        guard let live = currentTeam, live.id == team.id, live.flow == team.flow,
            team.members.contains(member), live.members.contains(member),
            !recommended || (team.recommendedID == member.id && live.recommendedID == member.id)
        else { return false }
        if currentSessionID != member.sid { switchPeer(to: member.sid) }
        guard currentSessionID == member.sid else { return false }
        revealQuestionJob = member.id
        return true
    }

    func switchPeer(to sid: String) {
        guard let currentSessionID else { return }
        if let team = currentTeam {
            guard team.members.contains(where: { $0.sid == sid }) else { return }
        } else if !peers(currentSessionID).contains(where: { $0.id == sid }) {
            return
        }
        path = Array(path.dropLast()) + [.session(sid)]
    }

    // The selected conversation can arrive before /state catches up with a new group.
    var currentTeam: TeamOverview? {
        guard let detail = conversation, currentSessionID == detail.session.id,
            let team = detail.team, !team.id.isEmpty, detail.session.groupID == team.id,
            team.members.contains(where: { $0.sid == detail.session.id })
        else { return nil }
        return team
    }

    // Older hosts used a generic 400 for an unknown receipt or a restarting
    // engine. Only their exact legacy messages are ambiguous. New hosts use 503.
    private static func legacyTemporary(_ reason: String) -> Bool {
        switch reason {
        case "尚未收到处理回执，请刷新后查看。", "暂未收到处理回执。刷新后可用原请求重试。",
            "连接已断开，重新连接后请刷新问题。", "Mac 正在恢复本地服务，请稍后重试。",
            "本地服务正在连接，请稍后重试。", "本地服务正在连接，恢复后请重试。":
            return true
        default: return false
        }
    }

    private static func message(_ error: Error) -> String {
        if error is URLError { return LinkFailure.offline.localizedDescription }
        return error.localizedDescription
    }

    private func authenticated<T>(_ token: String, _ operation: () async throws -> T) async throws -> T {
        let route = routeRevision
        do {
            let response = try await operation()
            guard self.token == token else { throw LinkFailure.expired }
            return response
        } catch LinkFailure.expired {
            // The old endpoint can reject a request during verification, or even
            // after switching away and back to the same address.
            if self.token == token && (pairing || routeRevision != route) { throw LinkFailure.offline }
            if self.token == token {
                try forget()
                issue = LinkFailure.expired.localizedDescription
            }
            throw LinkFailure.expired
        } catch is URLError {
            throw LinkFailure.offline
        }
    }

    func disconnect() async throws {
        guard let token else { return }
        let route = routeRevision
        do { try await api.revoke(token) } catch LinkFailure.expired {
            if self.token == token && (pairing || routeRevision != route) { throw LinkFailure.offline }
        }
        if token == self.token { try forget() }
    }

    func clearLegacyPairing() {
        guard needsAddress else { return }
        do { try forget() } catch { issue = Self.message(error) }
    }

    func forget() throws {
        try vault.save(nil)
        refreshID += 1
        routeRevision += 1
        resetDrafts()
        awaitingProtectedData = false
        token = nil
        sending = false
        resetLookup()
        if let client { api = client }
        address = nil
        legacyAddress = nil
        needsAddress = false
        pending = nil
        pendingTeamFlow = nil
        pendingIssue = ""
        recentReceipts = []
        deliveryNotice = nil
        receiptSaveIssue = ""
        deliveryUpdates.removeAll()
        listing = InboxListing()
        catalog = nil
        knownProviders = nil
        knownTurns = nil
        conversation = nil
        lastGroup = []
        lastUpdate = nil
        addressSync = .waiting
        failedRetry = nil
        goalWatch = GoalWatch()
        actionRetries.removeAll()
        activeActionIDs.removeAll()
        pendingAnswers.removeAll()
        answered.removeAll()
        acknowledgedBases.removeAll()
        pendingQuestionBases.removeAll()
        answering.removeAll()
        clearPins()
        path = []
        issue = ""
        paired = false
    }

    func poll() async {
        guard let device = token, !Task.isCancelled else { return }
        if recheckOnReturn {
            recheckOnReturn = false
            nextLookup = nil
        }
        var first = true
        while !Task.isCancelled, paired, device == token {
            // Pull-to-refresh and post-action reads must finish before a timer
            // tick can supersede their results. A new session has its own ID.
            if explicitRefreshID != refreshID, !pairing {
                if first {
                    knownTurns = nil
                    knownProviders = nil
                    first = false
                }
                await refresh(periodic: true)
            }
            guard !Task.isCancelled, paired, device == token else { return }
            let busy =
                conversation?.session.running == true
                || conversation?.team?.members.contains(where: \.running) == true
                || conversation?.team?.members.contains { $0.verification?.state == "running" } == true
                || (currentSessionID == nil && projectIndex.counts.active > 0)
                || conversation?.timeline.busy == true
            do { try await Task.sleep(for: .seconds(busy && issue.isEmpty ? 2 : 6)) } catch { return }
        }
    }

    func refresh() async {
        _ = await refresh(periodic: false)
    }

    private func readSession(_ token: String, id: String, refresh: Int) async throws -> (
        update: SessionUpdate, detail: Conversation, turnsChanged: Bool
    ) {
        // A restarted or older host may reject a hint outright. Retry only that read,
        // once and without hints, before treating the selected session as unavailable.
        var hint = knownTurns
        while true {
            do {
                let reply = try await api.pollSession(token, id: id, known: hint)
                guard refresh == refreshID, !Task.isCancelled else { throw CancellationError() }
                if reply.turnsUnchanged == true {
                    return (reply, try reply.resolved(id: id, known: hint), false)
                }
                // Build row IDs and metadata for a full reply, or compare only the
                // streamed tail. Neither operation belongs on the main actor.
                let previous = conversation?.session.pid == reply.session.pid ? conversation?.timeline : nil
                let next = try await Task.detached(priority: .userInitiated) { [hint] in
                    try reply.resolved(id: id, known: hint, reusing: previous)
                }.value
                return (reply, next, previous !== next.timeline)
            } catch let failure as LinkFailure {
                guard hint != nil, refresh == refreshID, !Task.isCancelled else { throw failure }
                switch failure {
                case .rejected(let reason) where Self.legacyTemporary(reason): throw failure
                case .invalidReply, .rejected:
                    knownTurns = nil
                    hint = nil
                default: throw failure
                }
            }
        }
    }

    @discardableResult private func refresh(periodic: Bool) async -> Bool {
        guard let token, !Task.isCancelled, !pairing else { return false }
        refreshID += 1
        let current = refreshID
        if !periodic { explicitRefreshID = current }
        defer {
            if explicitRefreshID == current { explicitRefreshID = nil }
        }
        let sid = currentSessionID
        do {
            // Read the selected session first so the next catalog reflects its unread flag.
            var detailError = ""
            if let sid {
                do {
                    let (update, next, turnsChanged) = try await readSession(token, id: sid, refresh: current)
                    guard current == refreshID, !Task.isCancelled else { return false }
                    let previous = conversation
                    if turnsChanged {
                        turnsRevision += 1
                        recordDeliveryUpdates(in: next)
                    }
                    if turnsChanged || previous?.session != next.session || previous?.team != next.team
                        || previous?.journal != next.journal
                    {
                        conversation = next
                    }
                    if update.turnsUnchanged != true, let conversation {
                        knownTurns = KnownTurns(conversation, tag: update.turnsTag, prefixTag: update.prefixTag)
                    }
                } catch LinkFailure.rejected(let message) where !Self.legacyTemporary(message) {
                    guard current == refreshID, !Task.isCancelled else { return false }
                    knownTurns = nil
                    conversation = nil
                    issue = message
                    detailError = message
                }
            }
            let next = try await api.pollState(token, known: knownProviders)
            guard current == refreshID, !Task.isCancelled else { return false }
            // The revision changes on every poll. Even a no-op comparison can walk
            // thousands of sessions and models, so compare beside the index builder.
            let previous = catalog
            let ignored = ignoredReminders
            let acknowledged = acknowledgedBases
            let (sessionsChanged, index) = await Task.detached(priority: .userInitiated) {
                let changed = previous?.sessions != next.sessions
                let rebuild =
                    changed || previous?.projects != next.projects
                    || previous?.providers != next.providers || previous?.bots != next.bots
                    || previous?.orchestration != next.orchestration
                    || previous?.questions != next.questions || !acknowledged.isEmpty
                return (changed, rebuild ? InboxListing(catalog: next, acknowledged: acknowledged, ignored: ignored) : nil)
            }.value
            guard current == refreshID, !Task.isCancelled else { return false }
            // A local swipe may have completed while the index was building.
            if ignored != ignoredReminders || acknowledged != acknowledgedBases {
                listing = InboxListing(catalog: next, acknowledged: acknowledgedBases, ignored: ignoredReminders)
            } else if let index {
                listing = index
            }
            // Only a successful state response can retire a local dismissal.
            if index != nil && !ignoredReminders.isEmpty {
                saveIgnored(ignoredReminders.filter { key in
                    reminders(for: key.event.sid).contains { InboxDigest.IgnoreKey(entry: $0) == key }
                })
            }
            knownProviders = KnownProviders(next)
            catalog = next
            if sessionsChanged || previous?.liny2 != next.liny2 { goalWatch.update(next) }
            if let questions = next.questions {
                let live = Set(questions.map(\.key))
                if !answered.isEmpty {
                    let lingering = Set(questions.compactMap { q in
                        answered.contains(q.key) && acknowledgedBases[q.key] == q.replyBasis ? q.key : nil
                    })
                    if answered != lingering {
                        answered = lingering
                        acknowledgedBases = acknowledgedBases.filter { lingering.contains($0.key) }
                    }
                }
                let waiting = pendingAnswers.filter { live.contains($0.key) || answering.contains($0.key) }
                if waiting != pendingAnswers { try? saveAnswers(waiting, token: token) }
            }
            if addressSync != .current {
                addressSync = .current
                // A successful reconnect can reveal a receipt missed on the old route.
                nextLookup = nil
            }
            // Publish catalog recovery before waiting for a separate receipt read.
            if issue != detailError { issue = detailError }
            lastUpdate = Date()
            if let pending, next.receiptLookup == true { await checkReceipt(pending, automatic: true) }
            guard current == refreshID, token == self.token, !Task.isCancelled else { return false }
            return true
        } catch {
            guard current == refreshID, !Task.isCancelled else { return false }
            knownTurns = nil
            knownProviders = nil
            if addressSync != .interrupted { addressSync = .interrupted }
            if error as? LinkFailure == .expired {
                do { try forget() } catch {
                    issue = error.localizedDescription
                    return false
                }
            }
            issue = Self.message(error)
            return false
        }
    }

    func send(_ request: Submission, fromOutbox: Bool = false, draftRevision: UUID? = nil) async throws {
        guard let token else { throw LinkFailure.expired }
        // Freeze speed with the original request. A retry can precede the first catalog refresh.
        let value = pending == nil ? request.withCodexSpeed(in: catalog) : request
        // A stale retry button must not turn into a fresh submission after a change of pairing.
        if fromOutbox, !paired || pending != value { return }
        guard !sending, pending == nil || pending == value else { throw LinkFailure.busy }
        if pending == nil, let known = recentReceipts.first(where: { $0.id == value.requestID }) {
            deliveryNotice = known
            return
        }
        // Recheck the live host and model only for a new request. An outbox retry
        // must use its original image route and snapshot even before /state returns.
        let checking = pending != nil
        let editor: PhoneDraftID = value.sid.isEmpty ? .task(value.pid) : .reply(value.sid)
        if !checking, let issue = value.imageProblem(in: catalog) {
            throw LinkFailure.rejected(issue)
        }
        if !checking, let draftRevision, drafts[editor]?.revision == draftRevision,
            let draft = drafts[editor]?.content.images,
            draft.pendingImport != nil || draft.attachments != value.images
        {
            throw LinkFailure.rejected("图片还没准备好，请返回草稿查看。")
        }
        guard value.hasContent, value.hasRecipients
        else { throw LinkFailure.rejected("请填写任务并选择智能体。") }
        // A retry keeps its route even if the catalog has not arrived yet.
        if value.usesWork, pending == nil, catalog?.supportsLiny2 != true {
            throw LinkFailure.rejected("当前电脑不支持目标、引用或成员依赖。请更新电脑上的 Liny，或清除这些设置。")
        }
        try Task.checkCancellation()
        resetLookup()
        sending = true
        defer { if self.token == token { sending = false } }
        let navigation = navigationID
        // Save before transmission. A lost response or process exit must be retried with the same receipt ID.
        let flow = pendingTeamFlow ?? catalog?.preset(matching: value.teamPreset)?.flow
        pendingIssue = ""
        let revision = draftRevision ?? matchingReplyRevision(value)
        let binding = pending == nil ? revision.map { (value.requestID, $0) } : nil
        try persist(token: token, task: value, flow: flow, answers: pendingAnswers, binding: binding)
        pendingTeamFlow = flow
        pending = value
        let receipt: Receipt
        do {
            do {
                receipt = try await authenticated(token) { try await api.send(token, value: value) }
            } catch LinkFailure.relayTooLarge where !checking {
                throw LinkFailure.rejected("内容过大，未发出。请分开发送。")
            }
        } catch {
            guard token == self.token else { throw LinkFailure.expired }
            guard pending == value else { return }
            if let local = error as? PhoneImageRequest.LocalFailure, !checking {
                finishPendingTask()
                throw LinkFailure.rejected(local.message)
            }
            if case LinkFailure.rejected(let message) = error, !Self.legacyTemporary(message) {
                try restoreRejectedLegacyTask(value)
                // Keep the rejected snapshot available even if the editor has moved on.
                if paired && (fromOutbox || (value.sid.isEmpty && navigationID != navigation)) {
                    failedRetry = RejectedTask(message: message, submission: value)
                }
                finishPendingTask()
            } else {
                pendingIssue = Self.deliveryIssue(error)
            }
            throw error
        }
        guard token == self.token else { throw LinkFailure.expired }
        try await accept(value, receipt: receipt, navigation: navigation, fromOutbox: fromOutbox)
    }

    // Don't wake an outstanding manual refresh while backgrounded. Only
    // the next foreground poll may bypass the old deadline, once.
    func prepareReceiptCheckOnReturn() {
        recheckOnReturn = pending != nil
    }

    private func resetLookup() {
        recheckOnReturn = false
        lookupID = nil
        checkingReceipt = false
        missingReceipt = false
        nextLookup = nil
        lookupDelay = 5
    }

    // Only the original computer can resolve an uncertain send. Never POST
    // as a side effect of waking, polling, navigating or stopping a job.
    func checkReceipt(_ value: Submission, automatic: Bool = false) async {
        guard paired, let token, pending == value, catalog?.receiptLookup == true,
            !sending, !checkingReceipt, !pairing else { return }
        if automatic, let nextLookup, ContinuousClock.now < nextLookup { return }
        let id = UUID()
        let route = routeRevision
        lookupID = id
        checkingReceipt = true
        nextLookup = ContinuousClock.now.advanced(by: .seconds(lookupDelay))
        lookupDelay = min(60, lookupDelay * 2)
        defer {
            if lookupID == id {
                lookupID = nil
                checkingReceipt = false
            }
        }
        do {
            let reply = try await authenticated(token) { try await api.lookup(token, requestID: value.requestID) }
            guard lookupID == id, routeRevision == route, token == self.token, pending == value,
                !Task.isCancelled else { return }
            guard let receipt = try reply.resolved(for: value) else {
                missingReceipt = true
                pendingIssue = "电脑暂未查到原回执"
                return
            }
            try await accept(value, receipt: receipt, navigation: navigationID, fromOutbox: true, lookup: true)
        } catch {
            guard lookupID == id, routeRevision == route, token == self.token, pending == value else { return }
            if Task.isCancelled { nextLookup = nil; return }
            pendingIssue = Self.deliveryIssue(error)
        }
    }

    private func accept(
        _ value: Submission, receipt: Receipt, navigation: Int, fromOutbox: Bool, lookup: Bool = false
    ) async throws {
        guard pending == value else { return }
        guard let accepted = AcceptedTask(submission: value, receipt: receipt, catalog: catalog, savedFlow: pendingTeamFlow)
        else {
            pendingIssue = Self.deliveryIssue(LinkFailure.invalidReply)
            throw LinkFailure.invalidReply
        }
        let sid = accepted.sid
        let editor: PhoneDraftID = value.sid.isEmpty ? .task(value.pid) : .reply(value.sid)
        let sentVersion = pendingDraftRevisions[value.requestID]
        recentReceipts = [accepted] + Array(recentReceipts.filter { $0.id != accepted.id }.prefix(11))
        deliveryUpdates = deliveryUpdates.filter { id, _ in recentReceipts.contains { $0.id == id } }
        if let conversation { recordDeliveryUpdates(in: conversation) }
        finishPendingTask()
        // A receipt acknowledges one revision, even across a process restart.
        // Deleting and retyping identical bytes creates a fresh revision.
        if let sentVersion, self.draftRevision(editor) == sentVersion {
            if value.sid.isEmpty { clearNewTaskDraft(value.pid) }
            else { clearReplyDraft(value.sid) }
        }
        if receipt.sids.count > 1 { lastGroup = receipt.sids }
        // Checking a previous request from another editor or project must not switch the reader.
        if navigationID != navigation || (fromOutbox && currentSessionID != sid) {
            deliveryNotice = accepted
            return
        }
        deliveryNotice = nil
        if currentSessionID == sid {
            if !lookup { await refresh() }
        } else {
            path = [.project(value.pid), .session(sid)]
        }
    }

    private static func deliveryIssue(_ error: Error) -> String {
        switch error as? LinkFailure {
        case .busy: return "电脑正忙"
        case .offline: return "连接中断"
        case .invalidReply: return "回执无法验证"
        case .relayTooLarge: return "中继无法转交，请换回直连核对"
        default: return "未收到有效回执"
        }
    }

    /// A definitive response supersedes the send button even if the keychain is temporarily unavailable.
    /// On disk the old request remains intact until a single replacement write succeeds.
    private func finishPendingTask() {
        clearPendingTask()
        saveDeliveryState()
    }

    private func clearPendingTask() {
        resetLookup()
        let previous = pending
        legacyPendingTaskID = nil
        pending = nil
        pendingTeamFlow = nil
        if let images = previous?.images, !images.isEmpty {
            var removed = PhoneImageDraft()
            removed.items = images
            releaseDraftImages(removed)
        }
        pendingIssue = ""
    }

    func discardPending() throws {
        guard let token, pending != nil else { return }
        guard !sending else { throw LinkFailure.busy }
        if let pending { try restoreRejectedLegacyTask(pending) }
        try persist(token: token, task: nil, flow: nil, answers: pendingAnswers)
        clearPendingTask()
    }

    func saveDeliveryState() {
        guard let token else { return }
        do { try persist(token: token, task: pending, flow: pendingTeamFlow, answers: pendingAnswers) }
        catch { receiptSaveIssue = "回执未能存到本机，重开后可能还需核对。" }
    }

    func dismissRejection(_ rejection: RejectedTask) {
        guard failedRetry == rejection else { return }
        failedRetry = nil
        saveDeliveryState()
    }

    func dismissDeliveryNotice(_ entry: AcceptedTask) {
        if deliveryNotice == entry { deliveryNotice = nil }
    }

    func openReceipt(_ entry: AcceptedTask) {
        guard paired, recentReceipts.contains(entry) else { return }
        dismissDeliveryNotice(entry)
        if currentSessionID != entry.sid {
            if path.isEmpty {
                path = [.project(entry.pid), .session(entry.sid)]
            } else {
                openSession(entry.sid)
            }
        }
        revealQuestionJob = entry.steerTo ?? entry.jid
    }

    // A session summary can describe another task. Only an exact match can update this receipt.
    private func recordDeliveryUpdates(in detail: Conversation) {
        let entries = recentReceipts.filter { $0.sid == detail.session.id && $0.pid == detail.session.pid }
        guard !entries.isEmpty else { return }
        var updates = deliveryUpdates
        for item in entries {
            if let turn = detail.timeline.turn(id: item.jid) {
                updates[item.id] = AcceptedTask.progress(for: turn)
            }
        }
        if deliveryUpdates != updates { deliveryUpdates = updates }
    }

    private func persist(
        token: String, task: Submission?, flow: String?, answers: [QuestionReply],
        binding: (requestID: String, revision: UUID)? = nil,
        question: (requestID: String, basis: Data)? = nil
    ) throws {
        let requests = Set(answers.map(\.requestID))
        var bases = pendingQuestionBases.filter { requests.contains($0.key) }
        if let question { bases[question.requestID] = question.basis }
        var versions = pendingDraftRevisions.filter { $0.key == task?.requestID || requests.contains($0.key) }
        if let binding { versions[binding.requestID] = binding.revision }
        try vault.save(
            DeviceRecord(
                token: token, pending: task, pendingTeamFlow: flow, pendingAnswers: answers.isEmpty ? nil : answers,
                address: address, recentReceipts: recentReceipts.isEmpty ? nil : recentReceipts,
                rejectedTask: failedRetry, pendingDraftRevisions: versions.isEmpty ? nil : versions,
                pendingQuestionBases: bases.isEmpty ? nil : bases))
        pendingQuestionBases = bases
        pendingDraftRevisions = versions
        if !receiptSaveIssue.isEmpty { receiptSaveIssue = "" }
    }

    private func saveAnswers(
        _ values: [QuestionReply], token: String, binding: (requestID: String, revision: UUID)? = nil,
        question: (requestID: String, basis: Data)? = nil
    ) throws {
        try persist(token: token, task: pending, flow: pendingTeamFlow, answers: values, binding: binding, question: question)
        pendingAnswers = values
    }

    var questions: [PhoneQuestion] {
        let entries = catalog?.questions ?? conversation?.timeline.questions ?? []
        var seen = Set<QuestionKey>()
        return entries.filter {
            (!answered.contains($0.key) || acknowledgedBases[$0.key] != $0.replyBasis) && seen.insert($0.key).inserted
        }
    }

    // Check the same live operation as /answer, not just its possibly reused key.
    func isCurrentQuestion(_ question: PhoneQuestion) -> Bool {
        guard paired, let current = questions.first(where: { $0.key == question.key }) else { return false }
        return current.replyBasis == question.replyBasis
    }

    @discardableResult
    func openQuestion(_ question: PhoneQuestion, recovered: Bool = false) -> Bool {
        guard paired, currentSessionID != question.sid else { return false }
        if let session = catalog?.sessions.first(where: { $0.id == question.sid }), session.pid != question.pid {
            return false
        }
        if recovered {
            // The retained draft deliberately links back to a resolved question.
            guard questionDrafts[question.key] != nil, !questions.contains(where: { $0.key == question.key }),
                questionDraftSources[question.key].map({ $0.replyBasis == question.replyBasis }) ?? true
            else { return false }
        } else if !isCurrentQuestion(question) { return false }
        path.append(.session(question.sid))
        revealQuestionJob = question.jid
        return true
    }

    func answer(_ question: PhoneQuestion, with response: QuestionResponse) async throws {
        guard let token else { throw LinkFailure.expired }
        let key = question.key
        guard let current = questions.first(where: { $0.key == key }) else {
            throw LinkFailure.rejected("这个问题已处理。")
        }
        let basis = current.replyBasis
        guard question.replyBasis == basis else { throw LinkFailure.rejected("问题已更新，请查看当前内容。") }
        let retry = pendingAnswers.first { pending in
            guard pending.key == key, pendingQuestionBases[pending.requestID].map({ $0 == basis }) ?? true else { return false }
            switch response {
            case .text(let text):
                return samePhoneText(pending.answer, text.trimmingCharacters(in: .whitespacesAndNewlines))
            case .choice(let choice): return samePhoneText(pending.choice, choice)
            case .dismiss: return pending.dismiss == true
            }
        }
        guard let value = QuestionReply(current, response, retry: retry) else {
            throw LinkFailure.rejected("请填写答复或选择当前选项。")
        }
        guard answering.insert(key).inserted else { throw LinkFailure.busy }
        defer { if self.token == token { answering.remove(key) } }
        // A quick text response can be submitted without mounting an editor.
        // Preserve that text on first submission, never resurrect an edited
        // or explicitly deleted draft on a retry.
        if retry == nil, let text = value.answer, questionDrafts[key] == nil {
            questionDrafts[key] = text
        }
        // The question outbox is independent of any pending task. Reuse the request ID
        // only for a retry of the same response to this exact question.
        let sentVersion = pendingDraftRevisions[value.requestID]
            ?? matchingAnswerRevision(value) ?? UUID()
        let durable = !pendingDraftWrites.contains(.question(key))
        try saveAnswers(
            pendingAnswers.filter { $0.key != key } + [value], token: token,
            binding: durable ? (value.requestID, sentVersion) : nil, question: (value.requestID, basis))
        do {
            try await authenticated(token) { try await api.answer(token, value: value) }
        } catch {
            guard self.token == token else { throw LinkFailure.expired }
            if case LinkFailure.rejected(let message) = error, !Self.legacyTemporary(message) {
                try? saveAnswers(pendingAnswers.filter { $0.key != key }, token: token)
            }
            let synchronized = await refresh(periodic: false)
            guard self.token == token else { throw LinkFailure.expired }
            // An older host can expose questions only inside the open conversation.
            // Navigating away while offline tells us nothing about this answer's receipt.
            if synchronized, catalog?.questions != nil || conversation?.session.id == current.sid,
                !questions.contains(where: { $0.key == key })
            {
                try? saveAnswers(pendingAnswers.filter { $0.key != key }, token: token)
                throw LinkFailure.rejected("这个问题已处理。")
            }
            throw error
        }
        guard token == self.token else { throw LinkFailure.expired }
        let replaced = questions.first(where: { $0.key == key }).map { $0.replyBasis != basis } ?? false
        if !replaced {
            acknowledgedBases[key] = basis
            answered.insert(key)
        }
        if !replaced, value.answer != nil, draftRevision(.question(key)) == sentVersion {
            questionDrafts[key] = nil
        }
        try? saveAnswers(pendingAnswers.filter { $0.key != key }, token: token)
        await refresh()
    }

    func peers(_ sid: String) -> [Session] {
        guard let sessions = catalog?.sessions, let own = sessions.first(where: { $0.id == sid }) else { return [] }
        if let group = own.groupID, !group.isEmpty {
            let peers = sessions.filter { $0.pid == own.pid && $0.groupID == group }
            if let team = currentTeam, team.id == group {
                return team.members.compactMap { member in peers.first { $0.id == member.sid } }
            }
            return peers
        }
        return lastGroup.contains(sid) ? sessions.filter { $0.pid == own.pid && lastGroup.contains($0.id) } : []
    }

    func act(_ action: TurnAction, id: String) async throws {
        guard let token else { throw LinkFailure.expired }
        do {
            try await authenticated(token) { try await api.act(token, action: action, id: id) }
        } catch {
            guard self.token == token else { throw LinkFailure.expired }
            if case LinkFailure.rejected = error { await refresh() }
            throw error
        }
        await refresh()
    }

    /// Bind retries to the exact outgoing action, including the job, member and text.
    /// Save only an opaque pairing-specific fingerprint and the request ID. The
    /// message, project details and pairing secret stay out of preferences.
    func act(id: String, _ make: (String) -> TurnAction) async throws {
        guard let token else { throw LinkFailure.expired }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(make("").payload(id: id))
        let key = SymmetricKey(data: Data(token.utf8))
        let intent = Data(HMAC<SHA256>.authenticationCode(for: bytes, using: key)).base64EncodedString()
        let requestID = actionRetries[intent] ?? newRequestID()
        guard activeActionIDs.insert(requestID).inserted else { throw LinkFailure.busy }
        defer { activeActionIDs.remove(requestID) }
        if actionRetries[intent] == nil { actionRetries[intent] = requestID }
        do {
            try await act(make(requestID), id: id)
        } catch {
            if case LinkFailure.rejected(let message) = error, !Self.legacyTemporary(message),
                actionRetries[intent] == requestID
            {
                actionRetries[intent] = nil
            }
            throw error
        }
        if actionRetries[intent] == requestID { actionRetries[intent] = nil }
    }

    func sources(_ sid: String) async throws -> Conversation {
        guard let token else { throw LinkFailure.expired }
        return try await authenticated(token) { try await api.sources(token, id: sid) }
    }

    var goalAlerts: [GoalAlert] { goalWatch.alerts }

    func dismissGoal(_ alert: GoalAlert) { goalWatch.dismiss(alert.id) }

    func openGoal(_ alert: GoalAlert) {
        guard paired, goalAlerts.contains(alert) else { return }
        goalWatch.dismiss(alert.id)
        openSession(alert.sid)
    }

    func openSession(_ sid: String) {
        if currentSessionID != sid { path.append(.session(sid)) }
    }

    /// Address one finished member again. The Mac restores its model, original task and reply.
    func followUp(_ step: ConversationStep, sid: String, text: String) throws -> Submission {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let catalog, let session = conversation?.session, session.id == sid, !prompt.isEmpty,
            let member = step.followUpMember, let provider = step.provider
        else { throw LinkFailure.rejected("找不到要追问的成员，请刷新后重试。") }
        let settings = optionsForReply(sid)
        let plan = ReplyPlan(
            session: session, selection: settings?.target ?? session.target, auto: settings?.auto ?? session.auto,
            catalog: catalog)
        var value = plan.submission(prompt: prompt)
        value.collaborators = [
            Target(
                provider: provider, mode: plan.recipient.mode, assignment: prompt, memberID: member,
                followUpJID: step.id)
        ]
        return value
    }

    func patchVersion(id: String, path: String, sid: String, pid: String) async throws -> String {
        guard let token, currentSessionID == sid, conversation?.session.id == sid,
            conversation?.session.pid == pid
        else { throw LinkFailure.invalidReply }
        return try await authenticated(token) {
            try await api.patchVersion(token, id: id, path: path, sid: sid, pid: pid)
        }
    }

    func diff(id: String, path: String, sourceID: String? = nil) async throws -> String {
        guard let token else { throw LinkFailure.expired }
        // The reference picker may be previewing another project's conversation.
        let sid = sourceID ?? conversation?.session.id
        let pid = sid == conversation?.session.id
            ? conversation?.session.pid : catalog?.sessions.first(where: { $0.id == sid })?.pid
        return try await authenticated(token) {
            try await api.diff(token, id: id, path: path, sid: sid, pid: pid)
        }
    }
}


private func identicalDraftText(_ a: String?, _ b: String?) -> Bool {
    guard let a, let b else { return a == nil && b == nil }
    // Unchanged, long strings in another conversation usually share their backing storage.
    let match = a.utf8.withContiguousStorageIfAvailable { lhs in
        b.utf8.withContiguousStorageIfAvailable { rhs in
            lhs.count == rhs.count && (lhs.baseAddress == rhs.baseAddress || lhs.elementsEqual(rhs))
        }
    }
    if let match, let equal = match { return equal }
    return a.utf8.elementsEqual(b.utf8)
}

extension PhoneStore {
    // A directory and its expansion belong to one presentation of one draft.
    // Sessions and even device tokens can be reused after navigating or pairing again.
    struct PromptDraft: Identifiable {
        let id = UUID()
        let pid, sid, text: String
        fileprivate let pairing: UUID
        fileprivate let revision: UUID?
        fileprivate let route, navigation: Int
        fileprivate var editor: PhoneDraftID { sid.isEmpty ? .task(pid) : .reply(sid) }
    }

    func promptDraft(pid: String, sid: String) -> PromptDraft {
        let text = sid.isEmpty ? newTaskDrafts[pid]?.prompt : replyDrafts[sid]
        return PromptDraft(
            pid: pid, sid: sid, text: text ?? "", pairing: draftSession,
            revision: draftRevision(sid.isEmpty ? .task(pid) : .reply(sid)),
            route: routeRevision, navigation: navigationID)
    }

    func isCurrent(_ draft: PromptDraft) -> Bool {
        guard paired, !pairing, catalog?.promptTemplates == true, draftSession == draft.pairing,
            routeRevision == draft.route, navigationID == draft.navigation,
            draftRevision(draft.editor) == draft.revision else { return false }
        if draft.sid.isEmpty {
            return draft.pid == "scratch" || catalog?.projects.contains { $0.id == draft.pid } == true
        }
        return currentSessionID == draft.sid && conversation?.session.id == draft.sid
            && conversation?.session.pid == draft.pid
    }

    private func promptRequest<T>(_ draft: PromptDraft, _ operation: (String) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard let token, isCurrent(draft) else { throw CancellationError() }
        let value = try await authenticated(token) { try await operation(token) }
        try Task.checkCancellation()
        guard isCurrent(draft) else { throw CancellationError() }
        return value
    }

    func prompts(for draft: PromptDraft) async throws -> [PhonePrompt] {
        try await promptRequest(draft) { try await api.prompts($0, pid: draft.pid, sid: draft.sid) }
    }

    func expandPrompt(_ item: PhonePrompt, args: String, for draft: PromptDraft) async throws -> String {
        try await promptRequest(draft) {
            try await api.expandPrompt($0, pid: draft.pid, sid: draft.sid, item: item, args: args)
        }
    }

    func draftRevision(_ id: PhoneDraftID) -> UUID? { drafts[id]?.revision }

    func awaitingDraftReceipt(_ id: PhoneDraftID) -> Bool {
        guard let pending, let version = draftRevision(id) else { return false }
        return pendingDraftRevisions[pending.requestID] == version
    }

    var hasLocalDrafts: Bool { !drafts.isEmpty }
    var localDrafts: [PhoneDraft] { drafts.values.sorted { $0.edited > $1.edited } }

    var newTaskProjects: [String] {
        newTaskDrafts.keys.sorted {
            (drafts[.task($0)]?.edited ?? .distantPast) > (drafts[.task($1)]?.edited ?? .distantPast)
        }
    }

    func saveNewTaskDraft(_ draft: NewTaskDraft, origin: PhoneDraft.Origin? = nil) {
        guard archive != nil else { return }
        if draft.isPristine {
            clearNewTaskDraft(draft.pid)
            return
        }
        let original = newTaskDrafts[draft.pid]
        var comparable = original
        comparable?.selection = draft.selection
        let onlyCaret = comparable == draft && identicalDraftText(original?.prompt, draft.prompt)
            && identicalDraftText(original?.goalCommand, draft.goalCommand)
        if onlyCaret && original?.selection == draft.selection { return }
        newTaskDrafts[draft.pid] = draft
        record(.task(draft.pid), .task(draft), caretOnly: onlyCaret, origin: origin)
    }

    // Retargeting a task carries the current text and manual choices. If both
    // projects already have drafts, switch editors without replacing either one.
    func moveNewTaskDraft(_ draft: NewTaskDraft, from previous: String) {
        guard draft.pid != previous, newTaskDrafts[draft.pid] == nil else { return }
        saveNewTaskDraft(draft)
        if !pendingDraftWrites.contains(.task(draft.pid)) { clearNewTaskDraft(previous) }
    }

    func clearNewTaskDraft(_ pid: String) {
        guard newTaskDrafts[pid] != nil else { return }
        newTaskDrafts[pid] = nil
        record(.task(pid), nil)
    }

    func clearReplyDraft(_ sid: String) {
        applyingDrafts = true
        replyDrafts[sid] = nil
        replyMembers[sid] = nil
        replyRefs[sid] = nil
        replyGoals[sid] = nil
        replyOptions[sid] = nil
        replySelections[sid] = nil
        replyImages[sid] = nil
        applyingDrafts = false
        record(.reply(sid), nil)
    }

    func optionsForReply(_ sid: String) -> ReplyOptions? {
        if let explicit = replyOptions[sid] { return explicit }
        if case .reply(_, let draft)? = drafts[.reply(sid)]?.content { return draft.defaults }
        return nil
    }

    private func matchingReplyRevision(_ value: Submission) -> UUID? {
        let sid = value.sid
        let options = optionsForReply(sid)
        let text = replyDrafts[sid] ?? ""
        guard !sid.isEmpty, draftRevision(.reply(sid)) != nil,
            text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(value.prompt.utf8),
            replyMembers[sid]?.map({ $0.withCodexSpeed(in: catalog) }) == value.collaborators,
            replyRefs[sid] == value.sessionRefs,
            identicalDraftText(replyGoals[sid].map(GoalCommand.clean), value.goalCommand),
            (replyImages[sid]?.items ?? []) == (value.images ?? []),
            options == nil
                || (options?.target.withCodexSpeed(in: catalog) == value.targets.first
                    && (options?.target.auto ?? options?.auto) == value.auto)
        else { return nil }
        return draftRevision(.reply(sid))
    }

    private func matchingAnswerRevision(_ value: QuestionReply) -> UUID? {
        guard let answer = value.answer, let text = questionDrafts[value.key],
            text.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(answer.utf8)
        else { return nil }
        return draftRevision(.question(value.key))
    }

    // Existing text, reference, goal and collaborator bindings all converge here.
    // Multiple fields belonging to a session share one durable revision.
    private func edited<K: Hashable, V: Equatable>(
        _ old: [K: V], _ new: [K: V], at key: (K) -> PhoneDraftID, caretOnly: Bool = false
    ) {
        guard !applyingDrafts, archive != nil else { return }
        for id in old.keys where new[id] == nil { updateDraft(key(id), caretOnly: caretOnly) }
        for (id, current) in new {
            if let before = old[id] {
                if let a = before as? String, let b = current as? String {
                    if identicalDraftText(a, b) { continue }
                } else if before == current {
                    continue
                }
            }
            updateDraft(key(id), caretOnly: caretOnly)
        }
    }

    enum OfflineReplyEdit {
        case text(String)
        case images(PhoneImageDraft)
    }

    // Deleting the last character removes a plain draft from disk. Retyping or
    // attaching a photo here must retain the original model and conversation.
    func editOfflineReply(
        _ edit: OfflineReplyEdit, sid: String, pairing: UUID, origin: PhoneDraft.Origin?, defaults: ReplyOptions?
    ) {
        guard pairing == draftSession else { return }
        switch edit {
        case .text(let value):
            let text: String? = value.isEmpty ? nil : value
            guard !identicalDraftText(replyDrafts[sid], text) else { return }
            applyingDrafts = true
            replyDrafts[sid] = text
        case .images(let value):
            let images: PhoneImageDraft? = value.isEmpty ? nil : value
            guard replyImages[sid] != images else { return }
            applyingDrafts = true
            replyImages[sid] = images
        }
        applyingDrafts = false
        updateDraft(.reply(sid), caretOnly: false, origin: origin, defaults: defaults)
    }

    private func updateDraft(
        _ id: PhoneDraftID, caretOnly: Bool, origin: PhoneDraft.Origin? = nil, defaults: ReplyOptions? = nil
    ) {
        switch id {
        case .reply(let sid):
            let session = conversation?.session.id == sid ? conversation?.session : nil
            let inherited = optionsForReply(sid) ?? defaults
                ?? session.map { ReplyOptions(target: $0.target, auto: $0.auto) }
            let draft = ReplyDraft(
                text: replyDrafts[sid], selection: replySelections[sid], options: replyOptions[sid],
                defaults: replyOptions[sid] == nil ? inherited : nil, members: replyMembers[sid],
                refs: replyRefs[sid], goal: replyGoals[sid], images: replyImages[sid])
            record(id, draft.isEmpty ? nil : .reply(sid, draft), caretOnly: caretOnly, origin: origin)
        case .question(let key):
            if let text = questionDrafts[key], !text.isEmpty {
                if questionDraftSources[key] == nil {
                    questionDraftSources[key] = questions.first { $0.key == key }
                }
                record(id, .question(key, text, questionDraftSources[key]))
            } else {
                questionDraftSources[key] = nil
                record(id, nil)
            }
        case .crew(let key):
            let text = crewDrafts[key] ?? ""
            record(id, text.isEmpty ? nil : .crew(key, text))
        case .task: break
        }
    }

    private func record(
        _ id: PhoneDraftID, _ content: PhoneDraft.Content?, caretOnly: Bool = false, origin: PhoneDraft.Origin? = nil
    ) {
        guard archive != nil else { return }
        if let content {
            let previous = caretOnly ? drafts[id] : nil
            let source = drafts[id]?.origin ?? origin
                ?? PhoneDraft.Origin(id: id, catalog: catalog, current: conversation?.session)
            drafts[id] = PhoneDraft(
                revision: previous?.revision ?? UUID(), edited: previous?.edited ?? Date(), content: content,
                origin: source)
        } else if drafts.removeValue(forKey: id) == nil {
            return
        }
        writeDraft(id)
    }

    private func writeDraft(_ id: PhoneDraftID) {
        guard let archive else { return }
        do {
            try archive.write(drafts[id], at: id)
            let previous = storedImages[id]
            storedImages[id] = drafts[id]?.content.images
            pendingDraftWrites.remove(id)
            if paired, case .question(let key) = id,
                let answer = pendingAnswers.first(where: { $0.key == key }),
                pendingDraftRevisions[answer.requestID] == nil, let token
            {
                // If initial migration failed, record the first durable edit
                // (including a deletion) before retiring the legacy fallback.
                try persist(
                    token: token, task: pending, flow: pendingTeamFlow, answers: pendingAnswers,
                    binding: (answer.requestID, matchingAnswerRevision(answer) ?? UUID()))
            }
            if let previous, previous != storedImages[id] { releaseDraftImages(previous) }
        } catch {
            pendingDraftWrites.insert(id)
        }
        updateDraftIssue()
    }

    private func releaseDraftImages(_ previous: PhoneImageDraft) {
        guard !previous.isEmpty else { return }
        let keeping = drafts.values.compactMap { $0.content.images } + Array(storedImages.values)
        PhoneImageFiles.release(previous, keeping: keeping, pending: pending)
    }

    func retryDraftStorage() {
        for id in pendingDraftWrites { writeDraft(id) }
        if damagedDrafts { loadDraftFiles() }
    }

    private func updateDraftIssue() {
        let message: String
        if !pendingDraftWrites.isEmpty {
            message = "草稿更改未能保存到本机，请检查存储空间后重试。"
        } else {
            message = damagedDrafts ? "部分本机草稿暂时无法读取，原文件已保留。" : ""
        }
        if draftIssue != message { draftIssue = message }
    }

    private func restoreDrafts(token: String) {
        archive = PhoneDraftArchive(token: token, root: draftRoot)
        loadDraftFiles()
        // Only the legacy outbox lacked a separate editor. Migrate its text once.
        // Never resurrect a user's explicit deletion from the pending request.
        for reply in pendingAnswers where pendingDraftRevisions[reply.requestID] == nil {
            guard let answer = reply.answer else { continue }
            if questionDrafts[reply.key] == nil { questionDrafts[reply.key] = answer }
            // Opening a pairing is read-only for the keychain. The next edit
            // (including deletion) or retry binds the migrated draft revision.
        }
    }

    private func restoreRejectedLegacyTask(_ value: Submission) throws {
        guard value.requestID == legacyPendingTaskID else { return }
        let id: PhoneDraftID = value.sid.isEmpty ? .task(value.pid) : .reply(value.sid)
        if drafts[id] == nil {
            if value.sid.isEmpty {
                saveNewTaskDraft(NewTaskDraft(recovering: value, flow: pendingTeamFlow, catalog: catalog))
            } else {
                let sid = value.sid
                applyingDrafts = true
                replyDrafts[sid] = value.prompt.isEmpty ? nil : value.prompt
                replyMembers[sid] = value.collaborators
                replyRefs[sid] = value.sessionRefs
                replyGoals[sid] = value.goalCommand
                if let host = value.targets.first { replyOptions[sid] = ReplyOptions(target: host, auto: value.auto) }
                if let images = value.images {
                    var restored = PhoneImageDraft()
                    restored.items = images
                    replyImages[sid] = restored
                }
                applyingDrafts = false
                updateDraft(.reply(sid), caretOnly: false)
            }
        }
        if pendingDraftWrites.contains(id) {
            throw LinkFailure.rejected("任务未获受理，草稿保存失败。原请求仍保留在手机上。")
        }
    }

    private func loadDraftFiles() {
        guard let archive else { return }
        applyingDrafts = true
        defer { applyingDrafts = false; updateDraftIssue() }
        do {
            let result = try archive.read()
            damagedDrafts = result.damaged
            for draft in result.values {
                let id = draft.content.id
                guard drafts[id] == nil, !pendingDraftWrites.contains(id) else { continue }
                drafts[id] = draft
                storedImages[id] = draft.content.images
                switch draft.content {
                case .task(let value):
                    newTaskDrafts[value.pid] = value
                case .reply(let sid, let value):
                    replyDrafts[sid] = value.text
                    replySelections[sid] = value.selection
                    replyOptions[sid] = value.options
                    replyMembers[sid] = value.members
                    replyRefs[sid] = value.refs
                    replyGoals[sid] = value.goal
                    replyImages[sid] = value.images
                case .question(let key, let text, let source):
                    questionDrafts[key] = text
                    questionDraftSources[key] = source
                case .crew(let key, let text):
                    crewDrafts[key] = text
                }
            }
        } catch { damagedDrafts = true }
    }

    private func resetDrafts() {
        draftSession = UUID()
        try? archive?.removeAll()
        archive = nil
        var images = drafts.values.compactMap { $0.content.images } + Array(storedImages.values)
        if let previous = pending?.images {
            var sent = PhoneImageDraft()
            sent.items = previous
            images.append(sent)
        }
        for value in images where !value.isEmpty { PhoneImageFiles.release(value, keeping: [], pending: nil) }
        drafts.removeAll()
        storedImages.removeAll()
        pendingDraftWrites.removeAll()
        pendingDraftRevisions.removeAll()
        legacyPendingTaskID = nil
        newTaskDrafts.removeAll()
        questionDraftSources.removeAll()
        questionDrafts.removeAll()
        replyDrafts.removeAll()
        replySelections.removeAll()
        replyMembers.removeAll()
        replyOptions.removeAll()
        replyRefs.removeAll()
        replyGoals.removeAll()
        replyImages.removeAll()
        crewDrafts.removeAll()
        draftIssue = ""
        damagedDrafts = false
    }
}

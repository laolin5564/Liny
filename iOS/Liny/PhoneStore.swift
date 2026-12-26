import Combine
import Foundation

struct ReplyOptions: Equatable {
    var target: Target
    var auto: Bool
}

enum PhoneRoute: Hashable {
    case project(String)
    case session(String)
    case questions(String?)

    var sessionID: String? {
        if case .session(let id) = self { return id }
        return nil
    }
}

@MainActor final class PhoneStore: ObservableObject {
    @Published private(set) var paired = false
    @Published private(set) var pairing = false
    @Published private(set) var needsAddress = false
    @Published private(set) var address: String?
    @Published private(set) var sending = false
    @Published private(set) var catalog: Catalog?
    private(set) var projectIndex = ProjectIndex()
    @Published private(set) var pinnedProjects: Set<String> = []
    @Published private(set) var conversation: Conversation?
    @Published private(set) var pending: Submission?
    @Published private(set) var issue = ""
    @Published private(set) var lastUpdate: Date?
    @Published var path: [PhoneRoute] = [] {
        didSet {
            if path != oldValue { navigationID += 1 }
            if currentSessionID != oldValue.last?.sessionID {
                refreshID += 1
                conversation = nil
                revealQuestionJob = nil
                issue = ""
            }
        }
    }
    @Published var replyDrafts: [String: String] = [:]
    @Published var replyMembers: [String: [Target]] = [:]
    @Published var replyOptions: [String: ReplyOptions] = [:]
    @Published var replyRefs: [String: [SessionReference]] = [:]
    // A key with an empty command means the goal is on but still needs its check.
    @Published var replyGoals: [String: String] = [:]
    @Published var crewDrafts: [String: String] = [:]
    @Published private var goalWatch = GoalWatch()
    private var actionRetries: [ActionRetry] = []
    @Published var questionDrafts: [QuestionKey: String] = [:]
    @Published private(set) var answering = Set<QuestionKey>()
    @Published private(set) var answered = Set<QuestionKey>()
    var revealQuestionJob: String?
    private var pendingAnswers: [QuestionReply] = []
    private var refreshID = 0
    private var navigationID = 0
    private var token: String?
    private var pendingTeamFlow: String?
    private let vault: DeviceVault
    private var api: PhoneAPI
    private let client: LinkClient?
    let preferences: UserDefaults
    private static let pinsKey = "liny.pinnedProjectIDs"
    private var lastGroup: [String] = []
    var currentSessionID: String? { path.last?.sessionID }

    init(api: PhoneAPI = LinkClient(), vault: DeviceVault = KeychainVault(), preferences: UserDefaults = .standard) {
        self.api = api
        self.client = api as? LinkClient
        self.vault = vault
        self.preferences = preferences
        do {
            guard let record = try vault.load() else { return }
            token = record.token
            pending = record.pending
            pendingTeamFlow = record.pendingTeamFlow
            pendingAnswers = record.pendingAnswers ?? []
            for reply in pendingAnswers { questionDrafts[reply.key] = reply.answer }
            pinnedProjects = Set(preferences.stringArray(forKey: Self.pinsKey) ?? [])
            if let client {
                let legacy = Bundle.main.object(forInfoDictionaryKey: "LinyLegacyRelayURL") as? String
                guard let raw = record.address ?? client.origin?.absoluteString ?? legacy,
                    let restored = try? client.bound(to: raw) else {
                    needsAddress = true
                    return
                }
                self.api = restored
                address = restored.origin?.absoluteString
                if record.address == nil {
                    var upgraded = record
                    upgraded.address = address
                    try vault.save(upgraded)
                }
            }
            paired = true
        } catch { issue = error.localizedDescription }
    }

    func pair(_ raw: String) async {
        guard !paired, !pairing else { return }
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
            address = origin
            token = key
            clearPins()
            paired = true
        } catch { issue = Self.message(error) }
    }

    /// Validate a new route with an authenticated, read-only state request.
    /// A typo or a different Mac must never erase pending requests or the old key.
    func updateAddress(_ raw: String) async {
        guard let token, let client, !pairing else { return }
        pairing = true
        refreshID += 1
        issue = ""
        defer { pairing = false }
        do {
            let target = try client.bound(to: raw)
            _ = try await target.state(token)
            try Task.checkCancellation()
            guard token == self.token, var record = try vault.load(), record.token == token else { return }
            record.address = target.origin?.absoluteString
            try vault.save(record)
            api = target
            address = record.address
            needsAddress = false
            paired = true
        } catch LinkFailure.expired {
            issue = "这个地址没有识别原配对。请核对电脑上的地址，或重新配对。"
        } catch { issue = Self.message(error) }
    }

    func togglePin(_ pid: String) {
        if !pinnedProjects.insert(pid).inserted { pinnedProjects.remove(pid) }
        preferences.set(pinnedProjects.sorted(), forKey: Self.pinsKey)
    }

    private func clearPins() {
        pinnedProjects.removeAll()
        preferences.removeObject(forKey: Self.pinsKey)
    }

    func leaveComposer() {
        // A dismissed sheet must not pull the reader into a late acknowledgement.
        navigationID += 1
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

    private static func message(_ error: Error) -> String {
        if error is URLError { return LinkFailure.offline.localizedDescription }
        return error.localizedDescription
    }

    private func authenticated<T>(_ token: String, _ operation: () async throws -> T) async throws -> T {
        let originalAddress = address
        do {
            let response = try await operation()
            guard self.token == token else { throw LinkFailure.expired }
            return response
        } catch LinkFailure.expired {
            // A reply from the previous route cannot revoke a newly verified address.
            if self.token == token && address != originalAddress { throw LinkFailure.offline }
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
        do { try await api.revoke(token) } catch LinkFailure.expired {}
        if token == self.token { try forget() }
    }

    func clearLegacyPairing() {
        guard needsAddress else { return }
        do { try forget() } catch { issue = Self.message(error) }
    }

    func forget() throws {
        try vault.save(nil)
        refreshID += 1
        token = nil
        if let client { api = client }
        address = nil
        needsAddress = false
        pending = nil
        pendingTeamFlow = nil
        projectIndex = ProjectIndex()
        catalog = nil
        conversation = nil
        lastGroup = []
        lastUpdate = nil
        replyDrafts.removeAll()
        replyMembers.removeAll()
        replyOptions.removeAll()
        replyRefs.removeAll()
        replyGoals.removeAll()
        crewDrafts.removeAll()
        goalWatch = GoalWatch()
        actionRetries.removeAll()
        pendingAnswers.removeAll()
        questionDrafts.removeAll()
        answered.removeAll()
        answering.removeAll()
        clearPins()
        path = []
        issue = ""
        paired = false
    }

    func poll() async {
        while !Task.isCancelled, paired {
            await refresh()
            let busy =
                conversation?.session.running == true
                || conversation?.team?.members.contains(where: \.running) == true
                || conversation?.team?.members.contains { $0.verification?.state == "running" } == true
                || conversation?.turns.contains {
                    !($0.localOp ?? "").isEmpty || $0.verification?.state == "running"
                } == true
                || conversation?.goalTurn?.goal?.isWorking == true
                || (currentSessionID == nil && projectIndex.counts.active > 0)
            do { try await Task.sleep(for: .seconds(busy && issue.isEmpty ? 2 : 6)) } catch { return }
        }
    }

    func refresh() async {
        guard let token, !Task.isCancelled, !pairing else { return }
        refreshID += 1
        let current = refreshID
        let sid = currentSessionID
        do {
            // Read the selected session first so the next catalog reflects its unread flag.
            var detailError = ""
            if let sid {
                do {
                    let next = try await api.session(token, id: sid)
                    guard current == refreshID, !Task.isCancelled else { return }
                    if next != conversation { conversation = next }
                } catch LinkFailure.rejected(let message) {
                    guard current == refreshID, !Task.isCancelled else { return }
                    conversation = nil
                    issue = message
                    detailError = message
                }
            }
            let next = try await api.state(token)
            guard current == refreshID, !Task.isCancelled else { return }
            // The revision changes on every poll. Rebuild searchable text only when the
            // source data changes and keep that work off the main thread.
            if catalog?.projects != next.projects || catalog?.sessions != next.sessions
                || catalog?.providers != next.providers || catalog?.bots != next.bots
                || catalog?.orchestration != next.orchestration
            {
                let index = await Task.detached(priority: .userInitiated) { ProjectIndex(catalog: next) }.value
                guard current == refreshID, !Task.isCancelled else { return }
                projectIndex = index
            }
            catalog = next
            goalWatch.update(next)
            if let questions = next.questions {
                let live = Set(questions.map(\.key))
                // Acknowledged questions stay hidden until the Mac drops them on its next poll.
                if !answered.isSubset(of: live) { answered.formIntersection(live) }
                let waiting = pendingAnswers.filter { live.contains($0.key) || answering.contains($0.key) }
                if waiting != pendingAnswers { try? saveAnswers(waiting, token: token) }
            }
            lastUpdate = Date()
            issue = detailError
        } catch {
            guard current == refreshID, !Task.isCancelled else { return }
            if error as? LinkFailure == .expired {
                do { try forget() } catch {
                    issue = error.localizedDescription
                    return
                }
            }
            issue = Self.message(error)
        }
    }

    func send(_ value: Submission) async throws {
        guard let token else { throw LinkFailure.expired }
        guard !sending, pending == nil || pending == value else { throw LinkFailure.busy }
        guard !value.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.hasRecipients
        else { throw LinkFailure.rejected("请填写任务并选择智能体。") }
        // A retry keeps its route even if the catalog has not arrived yet.
        if value.usesWork, pending == nil, catalog?.supportsLiny2 != true {
            throw LinkFailure.rejected("当前电脑不支持目标、引用或成员依赖。请更新电脑上的 Liny，或清除这些设置。")
        }
        sending = true
        defer { sending = false }
        let navigation = navigationID
        // Save before transmission. A lost response or process exit must be retried with the same receipt ID.
        let flow = pendingTeamFlow ?? catalog?.preset(matching: value.teamPreset)?.flow
        try persist(token: token, task: value, flow: flow, answers: pendingAnswers)
        pendingTeamFlow = flow
        pending = value
        let receipt: Receipt
        do {
            receipt = try await authenticated(token) { try await api.send(token, value: value) }
        } catch {
            guard token == self.token else { throw LinkFailure.expired }
            if case LinkFailure.rejected = error { try discardPending() }
            throw error
        }
        guard token == self.token else { throw LinkFailure.expired }
        guard let sid = receipt.initialSession(for: value, catalog: catalog, savedFlow: flow) else {
            throw LinkFailure.invalidReply
        }
        try discardPending()
        // A lost receipt may be retried while a different draft is being edited.
        // Text, participants and host settings belong to one draft.
        let options = replyOptions[value.sid]
        if !value.sid.isEmpty, replyDrafts[value.sid]?.trimmingCharacters(in: .whitespacesAndNewlines) == value.prompt,
            replyMembers[value.sid] == value.collaborators, replyRefs[value.sid] == value.sessionRefs,
            replyGoals[value.sid].map(GoalCommand.clean) == value.goalCommand,
            options == nil
                || (options?.target == value.targets.first && (options?.target.auto ?? options?.auto) == value.auto)
        {
            replyDrafts[value.sid] = nil
            replyMembers[value.sid] = nil
            replyRefs[value.sid] = nil
            replyGoals[value.sid] = nil
            replyOptions[value.sid] = nil
        }
        if receipt.sids.count > 1 { lastGroup = receipt.sids }
        guard navigationID == navigation else { return }
        if currentSessionID == sid {
            await refresh()
        } else {
            path = [.project(value.pid), .session(sid)]
        }
    }

    func discardPending() throws {
        guard let token else { return }
        try persist(token: token, task: nil, flow: nil, answers: pendingAnswers)
        pending = nil
        pendingTeamFlow = nil
    }

    private func persist(token: String, task: Submission?, flow: String?, answers: [QuestionReply]) throws {
        try vault.save(
            DeviceRecord(
                token: token, pending: task, pendingTeamFlow: flow, pendingAnswers: answers.isEmpty ? nil : answers,
                address: address))
    }

    private func saveAnswers(_ values: [QuestionReply], token: String) throws {
        try persist(token: token, task: pending, flow: pendingTeamFlow, answers: values)
        pendingAnswers = values
    }

    var questions: [PhoneQuestion] {
        let entries = catalog?.questions ?? conversation?.turns.flatMap { $0.questions ?? [] } ?? []
        var seen = Set<QuestionKey>()
        return entries.filter { !answered.contains($0.key) && seen.insert($0.key).inserted }
    }

    func openQuestion(_ question: PhoneQuestion) {
        path.append(.session(question.sid))
        revealQuestionJob = question.jid
    }

    func answer(_ question: PhoneQuestion, with response: QuestionResponse) async throws {
        guard let token else { throw LinkFailure.expired }
        let key = question.key
        guard let current = questions.first(where: { $0.key == key }) else {
            throw LinkFailure.rejected("这个问题已处理。")
        }
        let retry = pendingAnswers.first { $0.key == key }
        guard let value = QuestionReply(current, response, retry: retry) else {
            throw LinkFailure.rejected("请填写答复或选择当前选项。")
        }
        guard answering.insert(key).inserted else { throw LinkFailure.busy }
        defer { if self.token == token { answering.remove(key) } }
        // The question outbox is independent of any pending task. Reuse the request ID
        // only for a retry of the same response to this exact question.
        try saveAnswers(pendingAnswers.filter { $0.key != key } + [value], token: token)
        do {
            try await authenticated(token) { try await api.answer(token, value: value) }
        } catch {
            guard self.token == token else { throw LinkFailure.expired }
            if case LinkFailure.rejected = error {
                try? saveAnswers(pendingAnswers.filter { $0.key != key }, token: token)
            }
            await refresh()
            guard self.token == token else { throw LinkFailure.expired }
            if !questions.contains(where: { $0.key == key }) {
                try? saveAnswers(pendingAnswers.filter { $0.key != key }, token: token)
                throw LinkFailure.rejected("这个问题已处理。")
            }
            throw error
        }
        guard token == self.token else { throw LinkFailure.expired }
        answered.insert(key)
        if let text = value.answer, questionDrafts[key]?.trimmingCharacters(in: .whitespacesAndNewlines) == text {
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
            if case LinkFailure.rejected = error { await refresh() }
            throw error
        }
        await refresh()
    }

    private struct ActionRetry {
        let requestID, job: String
        let intent: TurnAction
    }

    /// A lost reply leaves the outcome unknown. Trying the same thing again must use the same ID,
    /// while changed text or a different member is a new request.
    func act(id: String, _ make: (String) -> TurnAction) async throws {
        let intent = make("")
        let requestID: String
        if let retry = actionRetries.first(where: { $0.job == id && $0.intent == intent }) {
            requestID = retry.requestID
        } else {
            requestID = newRequestID()
            actionRetries.append(ActionRetry(requestID: requestID, job: id, intent: intent))
        }
        do {
            try await act(make(requestID), id: id)
        } catch {
            if case LinkFailure.rejected = error { actionRetries.removeAll { $0.requestID == requestID } }
            throw error
        }
        actionRetries.removeAll { $0.requestID == requestID }
    }

    func sources(_ sid: String) async throws -> Conversation {
        guard let token else { throw LinkFailure.expired }
        return try await authenticated(token) { try await api.sources(token, id: sid) }
    }

    var goalAlerts: [GoalAlert] { goalWatch.alerts }

    func dismissGoal(_ alert: GoalAlert) { goalWatch.dismiss(alert.id) }

    func openGoal(_ alert: GoalAlert) {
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
        let settings = replyOptions[sid]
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

    func diff(id: String, path: String) async throws -> String {
        guard let token else { throw LinkFailure.expired }
        return try await authenticated(token) { try await api.diff(token, id: id, path: path) }
    }
}

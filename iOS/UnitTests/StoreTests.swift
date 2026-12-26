import XCTest

@testable import Liny

private final class MemoryVault: DeviceVault {
    // Only persist bytes, so reconstructing a PhoneStore also tests the Codable round trip.
    private var bytes: Data?
    var failWrites = false

    func load() throws -> DeviceRecord? {
        try bytes.map { try JSONDecoder().decode(DeviceRecord.self, from: $0) }
    }

    func save(_ record: DeviceRecord?) throws {
        if failWrites { throw LinkFailure.storage }
        bytes = try record.map { try JSONEncoder().encode($0) }
    }
}

@MainActor private final class ReplyGate {
    let entered = XCTestExpectation(description: "已发出请求，等待模拟回包")
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation {
            continuation = $0
            entered.fulfill()
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor private final class StorePeer: PhoneAPI {
    var sent: [Submission] = []
    var receipt: Receipt?
    var revoked: [String] = []
    var sendError: Error?
    var stateError: Error?
    var sessionError: Error?
    var revokeError: Error?
    var operationError: Error?
    var sendGate: ReplyGate?
    var sessionGate: ReplyGate?
    var stateGate: ReplyGate?
    var revision = 1
    var projects: [Project] = []
    var sessions: [Session] = []
    var bots: [Bot] = []
    var teamPresets: [TeamPreset]?
    var questions: [PhoneQuestion]?
    var replies: [QuestionReply] = []
    var answerError: Error?
    var answerGate: ReplyGate?
    var team: TeamOverview?
    var detailRequests: [String] = []
    var sourceRequests: [String] = []
    var liny2: Bool?
    var actions: [TurnAction] = []

    func pair(_ raw: String) async throws -> String { "test-" + raw }

    func state(_ token: String) async throws -> Catalog {
        let captured = revision
        let failure = stateError
        let gate = stateGate
        stateGate = nil
        await gate?.wait()
        if let failure { throw failure }
        return Catalog(
            projects: projects, sessions: sessions, providers: [], bots: bots, selected: "", revision: captured,
            teamPresets: teamPresets, questions: questions, liny2: liny2)
    }

    func session(_ token: String, id: String) async throws -> Conversation {
        detailRequests.append(id)
        if let sessionError { throw sessionError }
        let gate = sessionGate
        sessionGate = nil
        await gate?.wait()
        return conversation(id)
    }

    func sources(_ token: String, id: String) async throws -> Conversation {
        sourceRequests.append(id)
        if let operationError { throw operationError }
        return conversation(id)
    }

    private func conversation(_ id: String) -> Conversation {
        let session = Session(
            id: id, pid: "scratch", title: id, updated: 1, provider: "codex", model: "",
            effort: "", mode: "ask", auto: false, botID: "", status: "已完成",
            running: false, unread: false, groupID: team?.id
        )
        return Conversation(session: session, turns: [], team: team)
    }

    func send(_ token: String, value: Submission) async throws -> Receipt {
        sent.append(value)
        await sendGate?.wait()
        if let sendError { throw sendError }
        if let receipt { return receipt }
        return Receipt(sids: [value.sid.isEmpty ? "new" : value.sid], jids: ["job"])
    }

    func answer(_ token: String, value: QuestionReply) async throws {
        replies.append(value)
        await answerGate?.wait()
        if let answerError { throw answerError }
        questions?.removeAll { $0.key == value.key }
    }

    func revoke(_ token: String) async throws {
        revoked.append(token)
        if let revokeError { throw revokeError }
    }

    func act(_ token: String, action: TurnAction, id: String) async throws {
        actions.append(action)
        if let operationError { throw operationError }
    }

    func diff(_ token: String, id: String, path: String) async throws -> String {
        if let operationError { throw operationError }
        return "+ new"
    }
}

final class StoreTests: XCTestCase {
    @MainActor private func makeStore() async -> (PhoneStore, StorePeer, MemoryVault) {
        let peer = StorePeer()
        let vault = MemoryVault()
        let store = PhoneStore(api: peer, vault: vault, preferences: UserDefaults(suiteName: "liny.tests.store")!)
        await store.pair("device")
        return (store, peer, vault)
    }

    private func request(_ sid: String = "") -> Submission {
        Submission(
            pid: "scratch", sid: sid, prompt: "检查排版", auto: false,
            targets: [Target(provider: "codex", mode: "ask")])
    }

    private func question(_ job: String, approval: Bool = false) -> PhoneQuestion {
        PhoneQuestion(
            id: "item:1", jid: job, sid: "thread-" + job, pid: "scratch", title: "选择格式", detail: "导出",
            member: "示例", project: "自由对话", groupID: "", kind: approval ? "approval" : "clarification",
            choices: [Approval.Choice(id: "md", label: "Markdown")], acceptsText: !approval)
    }

    @MainActor func testQuestionDraftsSurvivePollingAndAnswersUseTheMatchingJob() async throws {
        let (store, peer, _) = await makeStore()
        let a = question("a")
        let b = question("b", approval: true)
        peer.questions = [a, b, a]
        await store.refresh()
        store.path = [.questions(nil)]
        store.questionDrafts[a.key] = " PDF "
        store.replyDrafts[a.sid] = "未发送的对话草稿"
        await store.refresh()
        XCTAssertEqual(store.questions, [a, b])
        XCTAssertEqual(store.questionDrafts[a.key], " PDF ")
        XCTAssertTrue(peer.detailRequests.isEmpty)
        try await store.answer(b, with: .choice("md"))
        XCTAssertEqual(peer.replies.first?.key, b.key)
        XCTAssertEqual(store.questions, [a])
        store.openQuestion(a)
        XCTAssertEqual(store.currentSessionID, a.sid)
        XCTAssertEqual(store.revealQuestionJob, a.jid)
        try await store.answer(a, with: .text(" PDF "))
        XCTAssertEqual(peer.replies.last?.answer, "PDF")
        XCTAssertEqual(peer.replies.last?.key, a.key)
        XCTAssertTrue(store.questions.isEmpty)
        XCTAssertNil(store.questionDrafts[a.key])
        XCTAssertEqual(store.replyDrafts[a.sid], "未发送的对话草稿")
        XCTAssertTrue(peer.sent.isEmpty)
    }

    @MainActor func testQuestionRetriesKeepTheSameIDAcrossLaunchAndPendingTaskChanges() async throws {
        let (store, peer, vault) = await makeStore()
        let item = question("job")
        peer.questions = [item]
        await store.refresh()
        let task = request()
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(task) }
        peer.answerError = LinkFailure.offline
        store.questionDrafts[item.key] = "PDF"
        await expect(.offline) { try await store.answer(item, with: .text("PDF")) }
        let pending = try XCTUnwrap(peer.replies.first)
        XCTAssertEqual(try vault.load()?.pending, task)
        XCTAssertEqual(try vault.load()?.pendingAnswers, [pending])
        try store.discardPending()
        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        await restored.refresh()
        XCTAssertNil(restored.pending)
        XCTAssertEqual(restored.questionDrafts[item.key], "PDF")
        peer.answerError = nil
        try await restored.answer(item, with: .text("PDF"))
        XCTAssertEqual(peer.replies, [pending, pending])
        XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-device", pending: nil))
    }

    @MainActor func testRejectedStaleQuestionRefreshesWithoutSubmittingAChatOrErasingText() async throws {
        let (store, peer, vault) = await makeStore()
        let item = question("a")
        peer.questions = [item]
        await store.refresh()
        store.questionDrafts[item.key] = "CSV"
        peer.answerError = LinkFailure.rejected("已在 Mac 回答")
        peer.questions = []
        await expect(.rejected("这个问题已处理。")) { try await store.answer(item, with: .text("CSV")) }
        XCTAssertTrue(store.questions.isEmpty)
        XCTAssertEqual(store.questionDrafts[item.key], "CSV")
        XCTAssertNil(try vault.load()?.pendingAnswers)
        await expect(.rejected("这个问题已处理。")) { try await store.answer(item, with: .dismiss) }
        XCTAssertEqual(peer.replies.count, 1)
        XCTAssertTrue(peer.sent.isEmpty)
        try store.forget()
        XCTAssertTrue(store.questionDrafts.isEmpty)
    }

    @MainActor func testOneQuestionInFlightAndLateReceiptKeepsNewText() async throws {
        let (store, peer, _) = await makeStore()
        let item = question("a")
        peer.questions = [item]
        await store.refresh()
        store.questionDrafts[item.key] = "PDF"
        let gate = ReplyGate()
        peer.answerGate = gate
        let sending = Task { try await store.answer(item, with: .text("PDF")) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await expect(.busy) { try await store.answer(item, with: .choice("md")) }
        store.questionDrafts[item.key] = "CSV"
        peer.stateError = LinkFailure.offline
        gate.release()
        try await sending.value
        XCTAssertTrue(store.questions.isEmpty)
        XCTAssertEqual(peer.replies.count, 1)
        XCTAssertEqual(store.questionDrafts[item.key], "CSV")
    }

    @MainActor func testAnswerDoesNotEscapeFailedStorageOrAChangedPairing() async throws {
        let (store, peer, vault) = await makeStore()
        let item = question("a")
        peer.questions = [item]
        await store.refresh()
        vault.failWrites = true
        await expect(.storage) { try await store.answer(item, with: .dismiss) }
        XCTAssertTrue(peer.replies.isEmpty)
        vault.failWrites = false
        let gate = ReplyGate()
        peer.answerGate = gate
        let sending = Task { try await store.answer(item, with: .dismiss) }
        await fulfillment(of: [gate.entered], timeout: 2)
        try store.forget()
        await store.pair("replacement")
        gate.release()
        await expect(.expired) { try await sending.value }
        XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-replacement", pending: nil))
        XCTAssertTrue(store.paired)
        XCTAssertTrue(store.answered.isEmpty)
    }

    @MainActor private func expect(
        _ expected: LinkFailure, file: StaticString = #filePath, line: UInt = #line,
        _ work: () async throws -> Void
    ) async {
        do {
            try await work()
            XCTFail("应返回 \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? LinkFailure, expected, file: file, line: line)
        }
    }

    @MainActor func testLostReceiptSurvivesRelaunchAndRetriesUnchangedFromHome() async throws {
        let (store, peer, vault) = await makeStore()
        let original = request("A")
        peer.sendError = URLError(.networkConnectionLost)
        await expect(.offline) { try await store.send(original) }
        XCTAssertFalse(store.sending)
        XCTAssertEqual(store.pending, original)
        XCTAssertEqual(try vault.load()?.pending, original)

        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        XCTAssertTrue(restored.paired)
        let retry = try XCTUnwrap(restored.pending)
        XCTAssertEqual(retry, original)
        peer.sendError = nil
        await expect(.busy) { try await restored.send(request("A")) }
        try await restored.send(retry)
        XCTAssertEqual(peer.sent.map(\.requestID), [original.requestID, original.requestID])
        XCTAssertEqual(restored.path, [.project("scratch"), .session("A")])
        XCTAssertNil(restored.pending)
        XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-device", pending: nil))
    }

    @MainActor func testPresetRetryKeepsOriginalRevisionAndRequestAfterRelaunch() async throws {
        let (store, peer, vault) = await makeStore()
        let original = Submission(
            pid: "sample", sid: "", prompt: "检查合成数据", auto: false, targets: [],
            teamPreset: TeamPresetReference(id: "summary", revision: "first"))
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(original) }
        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        let retry = try XCTUnwrap(restored.pending)
        XCTAssertEqual(retry, original)
        await restored.refresh()
        XCTAssertEqual(peer.sent, [original])
        var newer = retry
        newer.teamPreset = TeamPresetReference(id: "summary", revision: "second")
        await expect(.busy) { try await restored.send(newer) }
        peer.sendError = nil
        peer.receipt = Receipt(sids: ["A", "B"], jids: ["j1"])
        await expect(.invalidReply) { try await restored.send(retry) }
        XCTAssertEqual(try vault.load()?.pending, original)
        peer.receipt = Receipt(sids: ["A", "B", "C"], jids: ["j1", "j2", "j3"])
        try await restored.send(retry)
        XCTAssertEqual(peer.sent, [original, original, original])
        XCTAssertEqual(restored.path, [.project("sample"), .session("C")])
        XCTAssertNil(restored.pending)
        XCTAssertNil(try vault.load()?.pending)
    }

    @MainActor func testPresetIsExclusiveToNewTasksAndRejectionAllowsReselection() async throws {
        let (store, peer, vault) = await makeStore()
        let preset = TeamPresetReference(id: "relay", revision: "r1")
        for invalid in [
            Submission(pid: "a", sid: "s", prompt: "任务", auto: false, targets: [], teamPreset: preset),
            Submission(pid: "a", sid: "", prompt: "任务", auto: false, targets: request().targets, teamPreset: preset),
            Submission(pid: "a", sid: "", prompt: "任务", auto: true, targets: [], teamPreset: preset),
            Submission(pid: "a", sid: "", prompt: "任务", auto: false, targets: []),
        ] {
            await expect(.rejected("请填写任务并选择智能体。")) { try await store.send(invalid) }
        }
        XCTAssertTrue(peer.sent.isEmpty)
        let value = Submission(pid: "a", sid: "", prompt: "任务", auto: false, targets: [], teamPreset: preset)
        let rejected = LinkFailure.rejected("分工模板已更新，请刷新后重选。")
        peer.sendError = rejected
        await expect(rejected) { try await store.send(value) }
        XCTAssertNil(store.pending)
        XCTAssertNil(try vault.load()?.pending)
        XCTAssertTrue(store.paired)
        peer.sendError = nil
        try await store.send(request())
        XCTAssertEqual(store.currentSessionID, "new")
    }

    @MainActor func testTeamNavigationSurvivesOfflineRetryAfterMacChangesPreset() async throws {
        for flow in ["parallel", "relay", "review", "synthesis", "competition"] {
            let (store, peer, vault) = await makeStore()
            let team = TeamPreset(
                id: "sample", name: "分工", revision: "v1", flow: flow, summary: "测试分工", members: ["甲", "乙", "丙"])
            peer.teamPresets = [team]
            await store.refresh()
            let value = Submission(
                pid: "scratch", sid: "", prompt: "调查差异", auto: false, targets: [], teamPreset: team.reference)
            peer.sendError = LinkFailure.offline
            await expect(.offline) { try await store.send(value) }
            XCTAssertEqual(try vault.load()?.pendingTeamFlow, flow)
            let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
            peer.teamPresets = [
                TeamPreset(
                    id: team.id, name: team.name, revision: "v2", flow: flow == "parallel" ? "relay" : "parallel",
                    summary: "新分工", members: ["甲", "乙"])
            ]
            await restored.refresh()
            peer.sendError = nil
            peer.receipt = Receipt(sids: ["A", "B", "C"], jids: ["1", "2", "3"])
            try await restored.send(XCTUnwrap(restored.pending))
            XCTAssertEqual(peer.sent, [value, value])
            XCTAssertEqual(restored.currentSessionID, ["parallel", "competition"].contains(flow) ? "A" : "C", flow)
            XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-device", pending: nil))
        }
    }

    @MainActor func testExplicitRejectionClearsPendingButKeepsPairAndDraft() async throws {
        let (store, peer, vault) = await makeStore()
        let value = request("A")
        store.replyDrafts["A"] = value.prompt
        let rejection = LinkFailure.rejected("任务已归档")
        peer.sendError = rejection
        await expect(rejection) { try await store.send(value) }
        XCTAssertTrue(store.paired)
        XCTAssertNil(store.pending)
        XCTAssertNil(try vault.load()?.pending)
        XCTAssertEqual(store.replyDrafts["A"], value.prompt)
        peer.sendError = nil
        try await store.send(request())
        XCTAssertEqual(store.path, [.project("scratch"), .session("new")])
    }

    @MainActor func testFailedDurableWriteNeverDispatches() async {
        let (store, peer, vault) = await makeStore()
        vault.failWrites = true
        await expect(.storage) { try await store.send(request()) }
        XCTAssertTrue(peer.sent.isEmpty)
        XCTAssertFalse(store.sending)
        XCTAssertNil(store.pending)
    }

    @MainActor func testExpiredRefreshRemovesAllDeviceState() async throws {
        let (store, peer, vault) = await makeStore()
        store.path = [.session("A")]
        await store.refresh()
        XCTAssertNotNil(store.conversation)
        store.replyDrafts["A"] = "尚未发送"
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(request()) }
        peer.stateError = LinkFailure.expired
        await store.refresh()
        XCTAssertFalse(store.paired)
        XCTAssertNil(try vault.load())
        XCTAssertNil(store.pending)
        XCTAssertNil(store.conversation)
        XCTAssertNil(store.catalog)
        XCTAssertNil(store.lastUpdate)
        XCTAssertTrue(store.path.isEmpty)
        XCTAssertTrue(store.replyDrafts.isEmpty)
        XCTAssertFalse(store.issue.isEmpty)
    }

    @MainActor func testExpiredSendActionAndDiffRequireNoExtraRefresh() async throws {
        let (store, peer, vault) = await makeStore()
        peer.sendError = LinkFailure.expired
        await expect(.expired) { try await store.send(request()) }
        XCTAssertFalse(store.paired)
        XCTAssertNil(store.pending)
        XCTAssertNil(try vault.load())

        peer.operationError = LinkFailure.expired
        await store.pair("second")
        await expect(.expired) { try await store.act(.cancel, id: "job") }
        XCTAssertFalse(store.paired)
        await store.pair("third")
        await expect(.expired) { _ = try await store.diff(id: "job", path: "File.swift") }
        XCTAssertFalse(store.paired)
        XCTAssertNil(try vault.load())
    }

    @MainActor func testDisconnectRetriesOfflineAndTreatsAlreadyRevokedAsSuccess() async throws {
        let (store, peer, vault) = await makeStore()
        peer.revokeError = LinkFailure.offline
        await expect(.offline) { try await store.disconnect() }
        XCTAssertTrue(store.paired)
        XCTAssertNotNil(try vault.load())
        peer.revokeError = nil
        try await store.disconnect()
        XCTAssertFalse(store.paired)
        XCTAssertNil(try vault.load())
        await store.pair("again")
        peer.revokeError = LinkFailure.expired
        try await store.disconnect()
        XCTAssertEqual(peer.revoked, ["test-device", "test-device", "test-again"])
        XCTAssertNil(try vault.load())
    }

    @MainActor func testArchivedConversationClosesStaleEditorAndRefreshesCatalog() async {
        let (store, peer, _) = await makeStore()
        store.path = [.session("A")]
        await store.refresh()
        XCTAssertEqual(store.conversation?.session.id, "A")
        peer.sessionError = LinkFailure.rejected("已经归档")
        peer.revision = 3
        await store.refresh()
        XCTAssertNil(store.conversation)
        XCTAssertEqual(store.issue, "已经归档")
        XCTAssertEqual(store.catalog?.revision, 3)
        store.path = []
        XCTAssertTrue(store.issue.isEmpty)
    }

    @MainActor func testOldSessionCannotReplaceNewNavigation() async {
        let (store, peer, _) = await makeStore()
        let gate = ReplyGate()
        peer.sessionGate = gate
        store.path = [.session("A")]
        let previous = Task { await store.refresh() }
        await fulfillment(of: [gate.entered], timeout: 2)
        store.path = [.session("B")]
        await store.refresh()
        gate.release()
        await previous.value
        XCTAssertEqual(store.conversation?.session.id, "B")
        XCTAssertTrue(store.issue.isEmpty)
    }

    @MainActor func testOldCatalogErrorCannotForgetNewPairing() async throws {
        let (store, peer, vault) = await makeStore()
        let gate = ReplyGate()
        peer.stateGate = gate
        peer.stateError = LinkFailure.expired
        let previous = Task { await store.refresh() }
        await fulfillment(of: [gate.entered], timeout: 2)
        try store.forget()
        await store.pair("replacement")
        peer.stateError = nil
        peer.revision = 2
        await store.refresh()
        gate.release()
        await previous.value
        XCTAssertEqual(try vault.load()?.token, "test-replacement")
        XCTAssertEqual(store.catalog?.revision, 2)
        XCTAssertTrue(store.paired)
        XCTAssertTrue(store.issue.isEmpty)
    }

    @MainActor func testLateReceiptCannotMoveUserBackOrEraseNewDraft() async throws {
        let (store, peer, vault) = await makeStore()
        let value = request("A")
        store.path = [.session("A")]
        store.replyDrafts["A"] = value.prompt
        let gate = ReplyGate()
        peer.sendGate = gate
        let sending = Task { try await store.send(value) }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertEqual(try vault.load()?.pending, value)
        await expect(.busy) { try await store.send(value) }
        store.replyDrafts["A"] = "下一条问题"
        store.path = [.session("B")]
        await store.refresh()
        gate.release()
        try await sending.value
        XCTAssertEqual(peer.sent, [value])
        XCTAssertEqual(store.path, [.session("B")])
        XCTAssertEqual(store.conversation?.session.id, "B")
        XCTAssertEqual(store.replyDrafts["A"], "下一条问题")
        XCTAssertNil(store.pending)
    }

    @MainActor func testProjectRoutesDoNotReadConversationsOrClearUnread() async throws {
        let (store, peer, _) = await makeStore()
        peer.projects = [Project(id: "A", name: "手账")]
        peer.sessions = [
            Session(
                id: "A", pid: "A", title: "清单", updated: 1, provider: "codex", model: "", effort: "",
                mode: "ask", auto: true, botID: "", status: "已完成", running: false, unread: true, groupID: nil)
        ]
        await store.refresh()
        store.path = [.project("A")]
        await store.refresh()
        XCTAssertTrue(peer.detailRequests.isEmpty)
        XCTAssertEqual(store.projectIndex.counts.unread, 1)
        store.path.append(.session("A"))
        await store.refresh()
        XCTAssertEqual(peer.detailRequests, ["A"])
        store.path.removeLast()
        peer.projects = []
        peer.sessions = []
        await store.refresh()
        XCTAssertNil(store.conversation)
        XCTAssertEqual(store.projectIndex.groups.map(\.id), ["scratch"])
        XCTAssertEqual(store.projectIndex.counts.unread, 0)
        XCTAssertEqual(peer.detailRequests, ["A"])
        XCTAssertEqual(store.path, [.project("A")])
    }

    @MainActor func testParallelPeerSwitchPreservesOriginAndRejectsOtherProjects() async {
        let (store, peer, _) = await makeStore()
        peer.sessions = ["A", "B", "C"].map { id in
            Session(
                id: id, pid: id == "C" ? "other" : "p", title: id, updated: 1, provider: "codex",
                model: "", effort: "", mode: "agent", auto: true, botID: "", status: "已完成",
                running: false, unread: true, groupID: "same")
        }
        store.path = [.project("p"), .session("A")]
        await store.refresh()
        XCTAssertEqual(store.peers("A").map(\.id), ["A", "B"])
        store.switchPeer(to: "B")
        XCTAssertEqual(store.path, [.project("p"), .session("B")])
        store.switchPeer(to: "C")
        XCTAssertEqual(store.currentSessionID, "B")
        store.path = [.session("A")]
        store.switchPeer(to: "B")
        XCTAssertEqual(store.path, [.session("B")])
    }

    @MainActor func testRenamingBotUpdatesSearchWithoutOpeningAnyConversation() async throws {
        let (store, peer, _) = await makeStore()
        peer.projects = [Project(id: "a", name: "笔记")]
        peer.sessions = [
            Session(
                id: "t", pid: "a", title: "检查清单", updated: 3, provider: "codex", model: "", effort: "",
                mode: "ask", auto: false, botID: "b", status: "已完成", running: false, unread: true, groupID: nil)
        ]
        func count(_ text: String) -> Int {
            store.projectIndex.results(scope: .all, query: text, pinned: [], order: .recent).counts.total
        }
        for name in ["校对", "排版"] {
            peer.bots = [Bot(id: "b", name: name, provider: "codex", model: "", effort: "", mode: "ask", auto: false)]
            await store.refresh()
            XCTAssertEqual(count(name), 1)
        }
        XCTAssertEqual(count("校对"), 0)
        XCTAssertEqual(store.projectIndex.counts.unread, 1)
        XCTAssertTrue(peer.detailRequests.isEmpty)
        try store.forget()
        XCTAssertTrue(store.projectIndex.groups.isEmpty)
    }

    @MainActor func testNavigatingProjectsOrClosingComposerSuppressesLateNavigation() async throws {
        for leave in [false, true] {
            let (store, peer, _) = await makeStore()
            let gate = ReplyGate()
            peer.sendGate = gate
            store.path = [.project("scratch")]
            let value = request()
            let task = Task { try await store.send(value) }
            await fulfillment(of: [gate.entered], timeout: 2)
            if leave { store.leaveComposer() } else { store.path = [.project("elsewhere")] }
            gate.release()
            try await task.value
            XCTAssertEqual(store.path, [.project(leave ? "scratch" : "elsewhere")])
            XCTAssertNil(store.pending)
            XCTAssertEqual(peer.sent, [value])
        }
    }

    @MainActor func testPinsSurviveRelaunchAndClearWithPairing() async throws {
        let domain = "liny.tests." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        let peer = StorePeer()
        let vault = MemoryVault()
        func launch() -> PhoneStore { PhoneStore(api: peer, vault: vault, preferences: preferences) }
        let store = launch()
        await store.pair("sample")
        store.togglePin("p")
        store.togglePin("other")
        store.togglePin("other")
        let restored = launch()
        XCTAssertEqual(restored.pinnedProjects, ["p"])
        try restored.forget()
        XCTAssertTrue(restored.pinnedProjects.isEmpty)
        await restored.pair("replacement")
        XCTAssertTrue(launch().pinnedProjects.isEmpty)
    }

    @MainActor func testLateReceiptChecksTheWholeHostedDraft() async throws {
        for change in ["none", "text", "members", "host"] {
            let (store, peer, _) = await makeStore()
            var work = request("A")
            work.collaborators = [Target(provider: "claude", assignment: "复核")]
            store.replyDrafts["A"] = work.prompt
            store.replyMembers["A"] = work.collaborators
            store.replyOptions["A"] = ReplyOptions(target: work.targets[0], auto: work.auto)
            peer.sendError = URLError(.networkConnectionLost)
            await expect(.offline) { try await store.send(work) }
            peer.sendError = nil
            switch change {
            case "text": store.replyDrafts["A"] = "补充材料"
            case "members": store.replyMembers["A"] = [Target(provider: "agy")]
            case "host": store.replyOptions["A"]?.target.provider = "deepseek"
            default: break
            }
            let text = store.replyDrafts["A"]
            let members = store.replyMembers["A"]
            let host = store.replyOptions["A"]
            try await store.send(XCTUnwrap(store.pending))
            XCTAssertEqual(peer.sent, [work, work])
            XCTAssertEqual(store.replyDrafts["A"], change == "none" ? nil : text)
            XCTAssertEqual(store.replyMembers["A"], change == "none" ? nil : members)
            XCTAssertEqual(store.replyOptions["A"], change == "none" ? nil : host)
            try store.forget()
            XCTAssertTrue(store.replyOptions.isEmpty && store.replyMembers.isEmpty)
        }
    }

    @MainActor func testSwitchingPeersUsesCurrentTeamEvenIfCatalogIsLate() async throws {
        let (store, peer, _) = await makeStore()
        peer.team = try JSONDecoder().decode(
            TeamOverview.self,
            from: Data(
                """
                {"id":"group","flow":"relay","members":[
                  {"id":"one","sid":"a","name":"甲","stage":"第 1 步","status":"已完成","running":false,"delivered":true},
                  {"id":"two","sid":"b","name":"乙","stage":"第 2 步","status":"执行中","running":true,"delivered":false}]}
                """.utf8))
        store.path = [.session("a")]
        store.replyOptions["a"] = ReplyOptions(target: Target(provider: "agy"), auto: false)
        store.replyMembers["a"] = [Target(provider: "claude")]
        await store.refresh()
        store.switchPeer(to: "outside")
        XCTAssertEqual(store.currentSessionID, "a")
        store.switchPeer(to: "b")
        XCTAssertEqual(store.currentSessionID, "b")
        XCTAssertNil(store.replyMembers["b"])
        await store.refresh()
        store.switchPeer(to: "a")
        XCTAssertEqual(store.currentSessionID, "a")
        XCTAssertEqual(store.replyOptions["a"]?.target.provider, "agy")
        XCTAssertEqual(store.replyMembers["a"]?.first?.provider, "claude")
    }

    private func goalSession(_ id: String, _ state: String, round: Int = 1) -> Session {
        var session = Session(
            id: id, pid: "p", title: "目标 " + id, updated: 1, provider: "codex", model: "", effort: "",
            mode: "agent", auto: true, botID: "", status: "", running: false, unread: false, groupID: nil)
        session.goal = Goal(
            id: "goal-" + id, objective: "通过检查", command: "make check", state: state, detail: "", round: round)
        return session
    }

    @MainActor func testGoalAlertsSkipTheFirstSyncAndAppearOncePerEvent() async throws {
        let (store, peer, _) = await makeStore()
        peer.liny2 = true
        peer.sessions = [goalSession("old", "passed"), goalSession("a", "active")]
        await store.refresh()
        XCTAssertTrue(store.goalAlerts.isEmpty)
        peer.sessions = [goalSession("old", "passed"), goalSession("a", "blocked")]
        await store.refresh()
        await store.refresh()
        XCTAssertEqual(store.goalAlerts.map(\.sid), ["a"])
        let alert = try XCTUnwrap(store.goalAlerts.first)
        store.openGoal(alert)
        XCTAssertEqual(store.currentSessionID, "a")
        await store.refresh()
        XCTAssertTrue(store.goalAlerts.isEmpty)
        peer.sessions = [goalSession("a", "blocked", round: 2)]
        await store.refresh()
        XCTAssertEqual(store.goalAlerts.count, 1)
        // The user continued on the Mac, so the old request for help is obsolete.
        peer.sessions = [goalSession("a", "active", round: 3)]
        await store.refresh()
        XCTAssertTrue(store.goalAlerts.isEmpty)
        for state in ["pausing", "paused"] {
            peer.sessions = [goalSession("a", state, round: 3)]
            await store.refresh()
        }
        XCTAssertTrue(store.goalAlerts.isEmpty)
        peer.sessions = [goalSession("a", "passed", round: 4)]
        await store.refresh()
        XCTAssertEqual(store.goalAlerts.first?.goal.state, "passed")
        try store.forget()
        XCTAssertTrue(store.goalAlerts.isEmpty)
    }

    @MainActor func testActionRetriesReuseTheRequestUntilItIsAcknowledged() async throws {
        let (store, peer, _) = await makeStore()
        func message(_ text: String) async throws {
            try await store.act(id: "job") { .messageMember(requestID: $0, memberID: "m", text: text) }
        }
        peer.operationError = LinkFailure.offline
        await expect(.offline) { try await message("检查边界") }
        await expect(.offline) { try await message("检查颜色") }
        peer.operationError = nil
        try await message("检查边界")
        try await message("检查边界")
        let ids = peer.actions.compactMap { action -> String? in
            guard case .messageMember(let requestID, _, _) = action else { return nil }
            return requestID
        }
        XCTAssertEqual(ids.count, 4)
        XCTAssertEqual(ids[0], ids[2])
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertTrue(ids.allSatisfy { $0.count == 32 })
    }

    @MainActor func testGoalWithReferencesNeedsANewMacAndRetriesUnchanged() async throws {
        let (store, peer, vault) = await makeStore()
        var work = Submission(
            pid: "p", sid: "A", prompt: "修复导出", auto: true, targets: [Target(provider: "codex", mode: "agent")])
        work.goalCommand = "make check"
        work.sessionRefs = [SessionReference(sid: "B", kind: "reply", title: "参考", jid: "job")]
        await store.refresh()
        do {
            try await store.send(work)
            XCTFail("旧 Mac 不应收到新请求")
        } catch {}
        XCTAssertTrue(peer.sent.isEmpty)
        XCTAssertNil(store.pending)

        peer.liny2 = true
        await store.refresh()
        store.replyDrafts["A"] = work.prompt
        store.replyRefs["A"] = work.sessionRefs
        store.replyGoals["A"] = " make check "
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(work) }
        XCTAssertNotNil(store.replyRefs["A"])
        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        peer.sendError = nil
        // The catalog has not loaded after relaunch. The saved request still goes to the same route.
        try await restored.send(XCTUnwrap(restored.pending))
        XCTAssertEqual(peer.sent, [work, work])
        XCTAssertEqual(peer.sent.last?.route, "/work")
        try await store.send(work)
        XCTAssertNil(store.replyDrafts["A"])
        XCTAssertNil(store.replyRefs["A"])
        XCTAssertNil(store.replyGoals["A"])
    }

    @MainActor func testFollowUpAddressesTheOriginalCardAndSourcesStayUnread() async throws {
        let (store, peer, _) = await makeStore()
        peer.liny2 = true
        store.path = [.session("A")]
        await store.refresh()
        var step = ConversationStep(id: "card", kind: "subagent", body: "检查缓存")
        step.provider = "claude"
        step.state = "busy"
        XCTAssertThrowsError(try store.followUp(step, sid: "A", text: "为什么？"))
        step.state = "ok"
        step.memberID = "member"
        let request = try store.followUp(step, sid: "A", text: " 为什么？ ")
        XCTAssertEqual(request.route, "/work")
        XCTAssertTrue(request.hasRecipients)
        XCTAssertEqual(request.prompt, "为什么？")
        XCTAssertEqual(request.collaborators?.count, 1)
        XCTAssertEqual(request.collaborators?.first?.memberID, "member")
        XCTAssertEqual(request.collaborators?.first?.followUpJID, "card")
        XCTAssertEqual(request.collaborators?.first?.assignment, "为什么？")
        XCTAssertThrowsError(try store.followUp(step, sid: "B", text: "为什么？"))
        let reads = peer.detailRequests
        _ = try await store.sources("B")
        XCTAssertEqual(peer.sourceRequests, ["B"])
        XCTAssertEqual(peer.detailRequests, reads)
    }

    @MainActor func testUnconfirmedSteerRetainsParentAndIdentityAfterRelaunch() async throws {
        let (store, peer, vault) = await makeStore()
        var work = request("A")
        work.steerTo = "active"
        peer.sendError = URLError(.timedOut)
        await expect(.offline) { try await store.send(work) }
        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        let original = try XCTUnwrap(restored.pending)
        XCTAssertEqual(original.route, "/compose")
        XCTAssertEqual(original, work)
        peer.sendError = nil
        try await restored.send(original)
        XCTAssertEqual(peer.sent, [work, work])
        XCTAssertNil(restored.pending)
    }
}

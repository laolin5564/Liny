import Combine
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
    var supportsLookup: Bool?
    var lookups: [String] = []
    var lookupResult: ReceiptLookup?
    var lookupGate: ReplyGate?
    func lookup(_ token: String, requestID: String) async throws -> ReceiptLookup {
        lookups.append(requestID)
        await lookupGate?.wait()
        guard let lookupResult else { throw LinkFailure.offline }
        return lookupResult
    }
    var sendError: Error?
    var stateError: Error?
    var sessionError: Error?
    var revokeError: Error?
    var operationError: Error?
    var sendGate: ReplyGate?
    var actionGate: ReplyGate?
    var sessionGate: ReplyGate?
    var stateGate: ReplyGate?
    var revision = 1
    var projects: [Project] = []
    var sessions: [Session] = []
    var providers: [Provider] = []
    var bots: [Bot] = []
    var teamPresets: [TeamPreset]?
    var questions: [PhoneQuestion]?
    var replies: [QuestionReply] = []
    var answerError: Error?
    var answerGate: ReplyGate?
    var team: TeamOverview?
    var turns: [Turn] = []
    var turnsTag: String?
    var prefixTag: String?
    var invalidTail = false
    var polledTags: [String?] = []
    var providerTag: String?
    var polledProviders: [String?] = []
    var journal: Journal?
    var detailRequests: [String] = []
    var sourceRequests: [String] = []
    var liny2: Bool?
    var promptTemplates: Bool?
    var promptGate: ReplyGate?
    let prompt = PhonePrompt(
        id: "opaque", version: "v1", command: "/review", description: "检查", hint: "文件名",
        source: "项目 · .liny/prompts/review.md", kind: .prompt)
    var promptCalls = [[String]]()
    var actions: [TurnAction] = []
    private(set) var actionJobIDs: [String] = []

    func pair(_ raw: String) async throws -> String { "test-" + raw }

    func state(_ token: String) async throws -> Catalog {
        let captured = revision
        let failure = stateError
        let gate = stateGate
        stateGate = nil
        await gate?.wait()
        if let failure { throw failure }
        return Catalog(
            projects: projects, sessions: sessions, providers: providers, bots: bots, selected: "", revision: captured,
            teamPresets: teamPresets, questions: questions, liny2: liny2, receiptLookup: supportsLookup,
            promptTemplates: promptTemplates)
    }

    func pollState(_ token: String, known: KnownProviders?) async throws -> Catalog {
        polledProviders.append(known?.tag)
        var catalog = try await state(token)
        catalog.providersTag = providerTag
        return catalog
    }

    func session(_ token: String, id: String) async throws -> Conversation {
        detailRequests.append(id)
        if let sessionError { throw sessionError }
        let gate = sessionGate
        sessionGate = nil
        await gate?.wait()
        return conversation(id)
    }

    func pollSession(_ token: String, id: String, known: KnownTurns?) async throws -> SessionUpdate {
        polledTags.append(known?.tag)
        let detail = try await session(token, id: id)
        let unchanged = known?.id == id && known?.tag == turnsTag
        if !unchanged, let prefixTag, known?.prefixTag == prefixTag {
            return SessionUpdate(
                session: detail.session, turns: nil, team: detail.team, journal: detail.journal,
                turnsTag: turnsTag, prefixTag: prefixTag, turnCount: invalidTail ? 0 : detail.turns.count,
                lastTurn: detail.turns.last)
        }
        return SessionUpdate(
            session: detail.session, turns: unchanged ? nil : detail.turns, team: detail.team, journal: detail.journal,
            turnsTag: turnsTag, turnsUnchanged: unchanged ? true : nil, prefixTag: prefixTag)
    }

    func sources(_ token: String, id: String) async throws -> Conversation {
        sourceRequests.append(id)
        if let operationError { throw operationError }
        return conversation(id)
    }

    func prompts(_ token: String, pid: String, sid: String) async throws -> [PhonePrompt] {
        promptCalls.append([pid, sid])
        await promptGate?.wait()
        if let operationError { throw operationError }
        return [prompt]
    }

    func expandPrompt(_ token: String, pid: String, sid: String, item: PhonePrompt, args: String) async throws -> String {
        promptCalls.append([pid, sid, item.id, item.version, args])
        await promptGate?.wait()
        if let operationError { throw operationError }
        return "请检查 " + args
    }

    private func conversation(_ id: String) -> Conversation {
        let session = Session(
            id: id, pid: "scratch", title: id, updated: 1, provider: "codex", model: "",
            effort: "", mode: "ask", auto: false, botID: "", status: "已完成",
            running: false, unread: false, groupID: team?.id
        )
        return Conversation(session: session, turns: turns, team: team, journal: journal)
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
        let original = questions?.first { $0.key == value.key }
        await answerGate?.wait()
        if let answerError { throw answerError }
        // The synthetic peer answers the operation that reached it. A new
        // question with reused identifiers can arrive before the receipt.
        if let original { questions?.removeAll { $0 == original } }
    }

    func revoke(_ token: String) async throws {
        revoked.append(token)
        if let revokeError { throw revokeError }
    }

    func act(_ token: String, action: TurnAction, id: String) async throws {
        actions.append(action)
        actionJobIDs.append(id)
        let failure = operationError
        await actionGate?.wait()
        if let failure { throw failure }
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

    @MainActor func testProviderHintsResetAfterOfflineAndPairingChange() async throws {
        let (store, peer, _) = await makeStore()
        let tag = String(repeating: "a", count: 32)
        peer.providerTag = tag
        await store.refresh()
        await store.refresh()
        peer.stateError = LinkFailure.offline
        await store.refresh()
        peer.stateError = nil
        await store.refresh()
        try store.forget()
        await store.pair("replacement")
        await store.refresh()
        XCTAssertEqual(peer.polledProviders, [nil, tag, tag, nil, nil])
    }

    @MainActor func testPromptDirectoryAndExpansionPreserveDraftWithoutDispatch() async throws {
        let (store, peer, vault) = await makeStore()
        peer.projects = [Project(id: "A", name: "相册")]
        await store.refresh()
        XCTAssertFalse(store.isCurrent(store.promptDraft(pid: "A", sid: "")))
        peer.promptTemplates = true
        await store.refresh()
        var task = NewTaskDraft(catalog: try XCTUnwrap(store.catalog), projectID: "A")
        task.prompt = "保留原文 👩🏽‍💻"
        task.imageDraft.items = [PhoneImageItem(original: UUID(), rendered: UUID(), byteCount: 3)]
        task.collaborators = [Target(provider: "codex", assignment: "审查")]
        task.sessionRefs = [SessionReference(sid: "B", kind: "session", title: "参考")]
        task.goalCommand = "make check"
        store.saveNewTaskDraft(task)
        let context = store.promptDraft(pid: "A", sid: "")
        let items = try await store.prompts(for: context)
        XCTAssertEqual(items, [peer.prompt])
        let args = "\"A B\"  模块 👩🏼‍💻 "
        peer.operationError = LinkFailure.rejected("模板已更新")
        await expect(.rejected("模板已更新")) { _ = try await store.expandPrompt(peer.prompt, args: args, for: context) }
        XCTAssertEqual(store.newTaskDrafts["A"], task)
        peer.operationError = nil
        let expanded = try await store.expandPrompt(peer.prompt, args: args, for: context)
        XCTAssertEqual(expanded, "请检查 " + args)
        XCTAssertEqual(peer.promptCalls, [["A", ""], ["A", "", "opaque", "v1", args], ["A", "", "opaque", "v1", args]])
        XCTAssertEqual(store.newTaskDrafts["A"], task)
        XCTAssertNil(try vault.load()?.pending)
        XCTAssertTrue(peer.sent.isEmpty && peer.detailRequests.isEmpty)
    }

    @MainActor func testStalePromptResultsNeverReachAnotherEditor() async throws {
        for change in ["editing", "members", "switch", "reopen", "cancel", "pair", "downgrade"] {
            let (store, peer, _) = await makeStore()
            store.path = [.session("A")]
            peer.promptTemplates = true
            await store.refresh()
            store.replyDrafts["A"] = "/review 文本"
            let gate = ReplyGate()
            peer.promptGate = gate
            let draft = store.promptDraft(pid: "scratch", sid: "A")
            XCTAssertTrue(store.isCurrent(draft))
            let work = Task {
                _ = try await store.expandPrompt(peer.prompt, args: "文本", for: draft)
            }
            await fulfillment(of: [gate.entered], timeout: 2)
            switch change {
            case "editing":
                store.replyDrafts["A"] = "输入其他内容"
                store.replyDrafts["A"] = draft.text
            case "members": store.replyMembers["A"] = [Target(provider: "codex")]
            case "switch": store.path = [.session("B")]
            case "reopen":
                store.path = []
                store.path = [.session("A")]
                await store.refresh()
            case "cancel": work.cancel()
            case "pair":
                try store.forget()
                await store.pair("device")
                store.path = [.session("A")]
                await store.refresh()
                store.replyDrafts["A"] = "新设备"
            default:
                peer.promptTemplates = nil
                await store.refresh()
            }
            gate.release()
            do {
                try await work.value
                XCTFail("过期结果仍然可用 \(change)")
            } catch is CancellationError {}
            XCTAssertEqual(store.replyDrafts["A"], change == "pair" ? "新设备" : draft.text)
            XCTAssertEqual(peer.promptCalls, [["scratch", "A", "opaque", "v1", "文本"]])
            XCTAssertTrue(peer.sent.isEmpty)
        }
    }

    @MainActor func testPromptDirectoryCancelledOnClosingProject() async throws {
        let (store, peer, _) = await makeStore()
        peer.promptTemplates = true
        await store.refresh()
        let draft = store.promptDraft(pid: "scratch", sid: "")
        let gate = ReplyGate()
        peer.promptGate = gate
        let loading = Task { try await store.prompts(for: draft) }
        await fulfillment(of: [gate.entered], timeout: 2)
        store.leaveComposer()
        store.enterComposer()
        gate.release()
        do {
            _ = try await loading.value
            XCTFail("关闭后沿用了过期目录")
        } catch is CancellationError {}
        XCTAssertEqual(peer.promptCalls, [["scratch", ""]])
    }

    private func request(_ sid: String = "") -> Submission {
        Submission(
            pid: "scratch", sid: sid, prompt: "检查排版", auto: false,
            targets: [Target(provider: "codex", mode: "ask")])
    }

    private func question(_ job: String, approval: Bool = false, detail: String = "导出") -> PhoneQuestion {
        PhoneQuestion(
            id: "item:1", jid: job, sid: "thread-" + job, pid: "scratch", title: "选择格式", detail: detail,
            member: "示例", project: "自由对话", groupID: "", kind: approval ? "approval" : "clarification",
            choices: [Approval.Choice(id: "md", label: "Markdown")], acceptsText: !approval)
    }

    @MainActor func testReusedQuestionIDNeverReusesAnApprovalForAnotherOperation() async throws {
        let (store, peer, vault) = await makeStore()
        let first = question("reused", approval: true, detail: "新增 A.txt")
        let changed = question("reused", approval: true, detail: "移除 B.txt")
        peer.questions = [first]
        await store.refresh()
        peer.answerError = LinkFailure.offline
        await expect(.offline) { try await store.answer(first, with: .choice("md")) }
        let original = try XCTUnwrap(peer.replies.first?.requestID)
        peer.questions = [changed]
        peer.answerError = nil
        let reopened = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        await reopened.refresh()
        await expect(.rejected("问题已更新，请查看当前内容。")) { try await reopened.answer(first, with: .choice("md")) }
        XCTAssertEqual(peer.replies.count, 1)
        try await reopened.answer(changed, with: .choice("md"))
        XCTAssertNotEqual(original, peer.replies.last?.requestID)
        XCTAssertNil(try vault.load()?.pendingQuestionBases)
        peer.questions = [first]
        await reopened.refresh()
        XCTAssertEqual(reopened.questions, [first])
    }

    @MainActor func testDelayedReceiptDoesNotHideSameNumberReplacement() async throws {
        let (store, peer, _) = await makeStore()
        let previous = question("reused", detail: "第一版")
        let current = question("reused", detail: "第二版")
        peer.questions = [previous]
        await store.refresh()
        let gate = ReplyGate()
        peer.answerGate = gate
        let send = Task { try await store.answer(previous, with: .text("确认")) }
        await fulfillment(of: [gate.entered], timeout: 2)
        peer.questions = [current]
        await store.refresh()
        gate.release()
        try await send.value
        XCTAssertEqual(store.questions, [current])
        XCTAssertEqual(store.questionDrafts[current.key], "确认")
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
        restored.replyDrafts["A"] = original.prompt
        peer.sendError = nil
        await expect(.busy) { try await restored.send(request("A")) }
        try await restored.send(retry)
        XCTAssertEqual(restored.replyDrafts["A"], original.prompt)
        XCTAssertEqual(peer.sent.map(\.requestID), [original.requestID, original.requestID])
        XCTAssertEqual(restored.path, [.project("scratch"), .session("A")])
        XCTAssertNil(restored.pending)
        let accepted = try XCTUnwrap(restored.recentReceipts.first)
        XCTAssertEqual(accepted.requestID, original.requestID)
        XCTAssertEqual(accepted.sid, "A")
        XCTAssertEqual(accepted.jid, "job")
        XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-device", pending: nil, recentReceipts: [accepted]))
    }

    @MainActor func testOutboxRetryKeepsOfflineRequestAndRecoversOnlyRejectedText() async throws {
        let (store, peer, vault) = await makeStore()
        let value = request("A")
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(value) }
        await expect(.offline) { try await store.send(value, fromOutbox: true) }
        XCTAssertFalse(store.sending)
        XCTAssertEqual(store.pending, value)
        XCTAssertEqual(try vault.load()?.pending, value)
        XCTAssertNil(store.failedRetry)

        let rejection = LinkFailure.rejected("任务已归档")
        peer.sendError = rejection
        await expect(rejection) { try await store.send(value, fromOutbox: true) }
        XCTAssertTrue(store.paired)
        XCTAssertEqual(peer.sent, [value, value, value])
        XCTAssertNil(store.pending)
        XCTAssertNil(try vault.load()?.pending)
        XCTAssertEqual(store.failedRetry?.message, rejection.localizedDescription)
        XCTAssertEqual(store.failedRetry?.prompt, value.prompt)
    }

    @MainActor func testExpiredAndLateOutboxRetriesCannotRestoreTextOnANewPairing() async throws {
        for replaceBeforeReply in [false, true] {
            let (store, peer, vault) = await makeStore()
            let gate = ReplyGate(), value = request()
            peer.sendError = LinkFailure.offline
            await expect(.offline) { try await store.send(value) }
            peer.sendGate = gate
            peer.sendError = replaceBeforeReply ? LinkFailure.rejected("项目已移除") : LinkFailure.expired
            let retry = Task { try await store.send(value, fromOutbox: true) }
            await fulfillment(of: [gate.entered], timeout: 2)
            XCTAssertTrue(store.sending)
            XCTAssertEqual(store.pending, value)
            if replaceBeforeReply {
                try store.forget()
                await store.pair("replacement")
            }
            gate.release()
            await expect(.expired) { try await retry.value }
            if !replaceBeforeReply {
                XCTAssertFalse(store.paired)
                XCTAssertNil(try vault.load())
                await store.pair("replacement")
            }
            // A queued tap on the old bar must not dispatch its prompt again.
            try await store.send(value, fromOutbox: true)
            XCTAssertEqual(peer.sent, [value, value])
            XCTAssertNil(store.failedRetry)
            XCTAssertNil(store.pending)
            XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-replacement", pending: nil))
        }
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
            let accepted = try XCTUnwrap(restored.recentReceipts.first)
            XCTAssertEqual(accepted.sid, restored.currentSessionID)
            XCTAssertEqual(accepted.jid, accepted.sid == "A" ? "1" : "3")
            XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-device", pending: nil, recentReceipts: [accepted]))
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

    private func reply(_ text: String, id: String = "same") -> Turn {
        Turn(
            id: id, prompt: "示例", answer: text, provider: "codex", botName: "", model: "", status: "进行中",
            running: true, canCancel: true, canApply: false, canUndo: false, error: "", activity: "",
            files: [], phase: "running", localOp: nil, groupID: nil, assignment: nil)
    }

    @MainActor func testTimelineRefreshTracksSameIDEditsButIgnoresUnchangedTurnsAndJournalUpdates() async {
        let (store, peer, _) = await makeStore()
        store.path = [.session("A")]
        peer.turns = [reply("甲")]
        await store.refresh()
        let initial = store.turnsRevision
        peer.turns = [reply("甲")]
        await store.refresh()
        XCTAssertEqual(store.turnsRevision, initial)
        peer.journal = Journal(summary: "新进展", sources: ["same"])
        await store.refresh()
        XCTAssertEqual(store.conversation?.journal, peer.journal)
        XCTAssertEqual(store.turnsRevision, initial)
        peer.turns = [reply("乙")]
        await store.refresh()
        XCTAssertEqual(store.turnsRevision, initial + 1)
        XCTAssertEqual(store.conversation?.turns.first?.answer, "乙")
    }

    @MainActor func testTaggedPollReusesOnlyHistoryAndAcceptsFullRepliesFromOlderMacs() async throws {
        let (store, peer, _) = await makeStore()
        let first = String(repeating: "a", count: 32)
        let second = String(repeating: "b", count: 32)
        store.path = [.session("A")]
        peer.turnsTag = first
        peer.turns = [reply("甲")]
        await store.refresh()
        let initial = store.turnsRevision
        peer.turns = [reply("引用材料")]
        _ = try await store.sources("B")
        peer.team = TeamOverview(id: "team", flow: "relay", members: [])
        peer.journal = Journal(summary: "新进展", sources: ["same"])
        await store.refresh()
        XCTAssertEqual(store.conversation?.turns, [reply("甲")])
        XCTAssertEqual(store.conversation?.session.groupID, "team")
        XCTAssertEqual(store.conversation?.team, peer.team)
        XCTAssertEqual(store.conversation?.journal, peer.journal)
        XCTAssertEqual(store.turnsRevision, initial)
        peer.team = nil
        peer.journal = nil
        await store.refresh()
        XCTAssertNil(store.conversation?.team)
        XCTAssertNil(store.conversation?.journal)
        peer.turns = [reply("乙")]
        peer.turnsTag = second
        await store.refresh()
        XCTAssertEqual(store.turnsRevision, initial + 1)
        XCTAssertEqual(store.conversation?.turns, peer.turns)
        peer.turnsTag = nil
        await store.refresh()
        peer.turns = [reply("丙")]
        await store.refresh()
        XCTAssertEqual(store.conversation?.turns, peer.turns)
        XCTAssertEqual(store.turnsRevision, initial + 2)
        XCTAssertEqual(peer.polledTags, [nil, first, first, first, second, nil])
    }

    @MainActor func testLastTurnUpdateAndFullRecoveryPreserveAConsistentConversation() async throws {
        let (store, peer, _) = await makeStore()
        let first = String(repeating: "a", count: 32), second = String(repeating: "b", count: 32)
        let prefix = String(repeating: "f", count: 32)
        peer.prefixTag = prefix
        peer.turnsTag = first
        peer.turns = [reply("之前", id: "older"), reply("开头")]
        store.path = [.session("A")]
        await store.refresh()
        let detail = try XCTUnwrap(store.conversation)
        let known = try XCTUnwrap(KnownTurns(detail, tag: first, prefixTag: prefix))
        let path = try LinkClient.sessionPath(id: "A", known: known)
        XCTAssertEqual(path, "/session?id=A&details=1&knownTurns=" + first + "&knownPrefix=" + prefix)
        let initial = store.turnsRevision
        peer.turnsTag = second
        peer.turns[1] = reply("已更新")
        await store.refresh()
        XCTAssertEqual(store.conversation?.turns, peer.turns)
        XCTAssertEqual(store.turnsRevision, initial + 1)
        await store.refresh()
        XCTAssertEqual(store.turnsRevision, initial + 1)
        peer.invalidTail = true
        peer.turnsTag = String(repeating: "c", count: 32)
        peer.turns = [reply("完整恢复", id: "older"), reply("结束")]
        await store.refresh()
        XCTAssertEqual(peer.polledTags, [nil, first, second, second, nil])
        XCTAssertEqual(store.conversation?.turns, peer.turns)
        XCTAssertEqual(store.turnsRevision, initial + 2)
        let unrelated = SessionUpdate(session: detail.session, turns: nil, team: nil, journal: nil,
                                      turnsTag: second, prefixTag: prefix, turnCount: 2, lastTurn: reply("错", id: "other"))
        XCTAssertThrowsError(try unrelated.resolved(id: "A", known: known))
        let fresh = reply("新内容")
        let encoder = JSONEncoder()
        let sessionJSON = try JSONSerialization.jsonObject(with: encoder.encode(detail.session))
        let turnJSON = try JSONSerialization.jsonObject(with: encoder.encode(fresh))
        func decode(_ overrides: [String: Any] = [:]) throws -> SessionUpdate {
            var body: [String: Any] = ["session": sessionJSON, "turnsTag": second, "prefixTag": prefix,
                                       "turnCount": 2, "lastTurn": turnJSON]
            body.merge(overrides) { _, value in value }
            let data = try JSONSerialization.data(withJSONObject: ["status": 200, "body": body])
            return try LinkClient.decodeReply(SessionUpdate.self, from: data)
        }
        let decoded = try decode()
        XCTAssertEqual(try decoded.resolved(id: "A", known: known).turns, [detail.turns[0], fresh])
        XCTAssertThrowsError(try decoded.resolved(id: "A", known: nil))
        let malformed: [[String: Any]] = [
            ["prefixTag": second], ["turnCount": 1], ["turnsTag": first],
            ["lastTurn": NSNull()], ["turns": NSNull()], ["turns": []], ["turnsUnchanged": true]
        ]
        for fields in malformed {
            XCTAssertThrowsError(try decode(fields).resolved(id: "A", known: known)) {
                XCTAssertEqual($0 as? LinkFailure, .invalidReply)
            }
        }
    }

    @MainActor func testTaggedPollRestartsAfterOfflineNavigationOrPairingChanges() async throws {
        let (store, peer, _) = await makeStore()
        let tag = String(repeating: "f", count: 32)
        peer.turnsTag = tag
        store.path = [.session("A")]
        await store.refresh()
        peer.sessionError = LinkFailure.offline
        await store.refresh()
        peer.sessionError = nil
        await store.refresh()
        store.path = [.session("B")]
        await store.refresh()
        try store.forget()
        await store.pair("other")
        store.path = [.session("B")]
        peer.turns = [reply("另一台电脑")]
        await store.refresh()
        XCTAssertEqual(peer.polledTags, [nil, tag, nil, nil, nil])
        XCTAssertEqual(store.conversation?.turns, peer.turns)
    }

    @MainActor func testForegroundPollDoesNotSupersedeManualRefresh() async {
        let (store, peer, _) = await makeStore()
        let gate = ReplyGate()
        peer.stateGate = gate
        peer.revision = 7
        let manual = Task { await store.refresh() }
        await fulfillment(of: [gate.entered], timeout: 2)

        // Both tasks run on the main actor. Cancel the timer at its first suspension
        // so this checks the initial tick without waiting for a polling interval.
        peer.revision = 8
        let started = expectation(description: "进入前台轮询")
        let poll = Task { @MainActor in
            started.fulfill()
            await store.poll()
        }
        await fulfillment(of: [started], timeout: 2)
        poll.cancel()
        await poll.value
        gate.release()
        await manual.value
        XCTAssertEqual(peer.polledProviders.count, 1)
        XCTAssertEqual(store.catalog?.revision, 7)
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

    @MainActor func testLateReceiptCannotUnlockReplacementDeviceSend() async throws {
        let (store, peer, vault) = await makeStore()
        let oldGate = ReplyGate()
        let newGate = ReplyGate()
        defer {
            oldGate.release()
            newGate.release()
        }
        let oldValue = request("A")
        let newValue = request("B")
        peer.sendGate = oldGate
        let previous = Task { try await store.send(oldValue) }
        await fulfillment(of: [oldGate.entered], timeout: 2)
        try store.forget()
        XCTAssertFalse(store.sending)
        await store.pair("replacement")
        peer.sendGate = newGate
        let current = Task { try await store.send(newValue) }
        await fulfillment(of: [newGate.entered], timeout: 2)
        oldGate.release()
        await expect(.expired) { try await previous.value }
        XCTAssertTrue(store.sending)
        XCTAssertEqual(store.pending, newValue)
        XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-replacement", pending: newValue))
        XCTAssertTrue(store.path.isEmpty)
        newGate.release()
        try await current.value
        XCTAssertFalse(store.sending)
        XCTAssertNil(store.pending)
        XCTAssertEqual(store.currentSessionID, "B")
        XCTAssertEqual(peer.sent, [oldValue, newValue])
    }

    @MainActor func testLateActionRejectionDoesNotRefreshReplacementDevice() async throws {
        let (store, peer, vault) = await makeStore()
        let gate = ReplyGate()
        defer { gate.release() }
        peer.actionGate = gate
        peer.operationError = LinkFailure.rejected("旧任务已结束")
        let previous = Task { try await store.act(.cancel, id: "old") }
        await fulfillment(of: [gate.entered], timeout: 2)
        try store.forget()
        await store.pair("replacement")
        gate.release()
        await expect(.expired) { try await previous.value }
        XCTAssertTrue(peer.polledProviders.isEmpty)
        XCTAssertNil(store.catalog)
        XCTAssertTrue(store.issue.isEmpty)
        XCTAssertEqual(try vault.load()?.token, "test-replacement")
    }

    @MainActor func testCodeQuoteContinuesAfterThePromptWithoutReplacingThePreviousSelection() async throws {
        let (store, _, _) = await makeStore()
        store.replyDrafts["A"] = "已有意见 👩🏽‍💻"
        store.replySelections["A"] = NSRange(location: 0, length: 2)
        store.replySelections["B"] = NSRange(location: 4, length: 0)
        store.appendDraft("文件 SearchBar.swift\n我的意见：", sid: "A")
        let result = try XCTUnwrap(store.replyDrafts["A"])
        XCTAssertEqual(result, "已有意见 👩🏽‍💻\n\n文件 SearchBar.swift\n我的意见：")
        XCTAssertEqual(store.replySelections["A"], NSRange(location: result.utf16.count, length: 0))
        XCTAssertEqual(store.replySelections["B"], NSRange(location: 4, length: 0))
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

    @MainActor func testRejectedNewTaskCanBeRecoveredAfterClosingTheComposer() async throws {
        for closed in [false, true] {
            let (store, peer, _) = await makeStore()
            let gate = ReplyGate(), value = request()
            let rejection = LinkFailure.rejected("项目已移除")
            peer.sendGate = gate
            peer.sendError = rejection
            let task = Task { try await store.send(value) }
            await fulfillment(of: [gate.entered], timeout: 2)
            if closed { store.leaveComposer() }
            gate.release()
            await expect(rejection) { try await task.value }
            XCTAssertNil(store.pending)
            XCTAssertEqual(store.failedRetry?.prompt, closed ? value.prompt : nil)
            try store.forget()
            XCTAssertNil(store.failedRetry)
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
        for change in ["none", "text", "whitespace", "members", "host"] {
            let (store, peer, _) = await makeStore()
            var work = request("A")
            work.collaborators = [Target(provider: "claude", assignment: "复核")]
            store.replyDrafts["A"] = change == "none" ? " \(work.prompt)\n" : work.prompt
            store.replyMembers["A"] = work.collaborators
            store.replyOptions["A"] = ReplyOptions(target: work.targets[0], auto: work.auto)
            peer.sendError = URLError(.networkConnectionLost)
            await expect(.offline) { try await store.send(work) }
            peer.sendError = nil
            switch change {
            case "text": store.replyDrafts["A"] = "补充材料"
            case "whitespace": store.replyDrafts["A"] = work.prompt + "\n"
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

    @MainActor func testCodexSpeedSnapshotSurvivesRetryWithoutCatalog() async throws {
        let (store, peer, vault) = await makeStore()
        peer.providers = [
            Provider(
                id: "codex", title: "ChatGPT", available: true, message: "", version: "",
                models: [], defaultModel: nil, supportsCodexFast: true)
        ]
        await store.refresh()
        var work = request("A")
        work.collaborators = [Target(provider: "codex", assignment: "复核", codexFast: true)]
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(work) }
        let frozen = try XCTUnwrap(store.pending)
        XCTAssertEqual(frozen.targets[0].codexFast, false)
        XCTAssertEqual(frozen.collaborators?.first?.codexFast, true)
        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        peer.sendError = nil
        try await restored.send(XCTUnwrap(restored.pending), fromOutbox: true)
        XCTAssertEqual(peer.sent, [frozen, frozen])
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

extension StoreTests {
    @MainActor func testBackgroundCancellationAndMacRestartRestoreSelectedJobAndDrafts() async throws {
        let (store, peer, vault) = await makeStore()
        let item = question("original"), other = question("another-job")
        let route: [PhoneRoute] = [.project(item.pid), .session(item.sid)]
        store.path = route
        peer.revision = 81
        peer.questions = [item]
        peer.turnsTag = String(repeating: "a", count: 32)
        peer.providerTag = String(repeating: "b", count: 32)
        peer.turns = [reply("导出中", id: item.jid)]
        peer.sessions = [try await peer.session("test-device", id: item.sid).session]
        await store.refresh()
        store.questionDrafts[item.key] = "保留表格"
        store.replyDrafts[item.sid] = "下一轮检查分页"
        store.replyMembers[item.sid] = [Target(provider: "claude", assignment: "复核")]
        let members = store.replyMembers[item.sid]

        // LinyApp cancels poll() when the scene leaves the foreground. The old
        // request can still finish after cancellation, even with a stale 401.
        let gate = ReplyGate()
        peer.stateGate = gate
        peer.stateError = LinkFailure.expired
        let previous = Task { await store.poll() }
        await fulfillment(of: [gate.entered], timeout: 2)
        previous.cancel()
        gate.release()
        await previous.value
        XCTAssertEqual(store.catalog?.revision, 81)
        XCTAssertEqual(try vault.load()?.token, "test-device")
        XCTAssertTrue(store.paired)
        XCTAssertTrue(store.issue.isEmpty)

        peer.stateError = nil
        peer.sessionError = LinkFailure.offline
        await store.refresh()
        XCTAssertFalse(store.issue.isEmpty)
        XCTAssertEqual(store.conversation?.turns, peer.turns)
        XCTAssertEqual(store.questions, [item])

        // A restarted host can begin a new revision sequence. Wait for the
        // foreground tick itself, without pressing refresh or sleeping a poll interval.
        peer.sessionError = nil
        peer.revision = 1
        peer.turnsTag = String(repeating: "c", count: 32)
        peer.providerTag = String(repeating: "d", count: 32)
        peer.turns = [reply("已恢复，等待答复", id: item.jid)]
        peer.questions = [other, item, item]
        let synced = expectation(description: "前台恢复原任务")
        let observation = store.$catalog.filter { $0?.revision == 1 }.prefix(1).sink { _ in synced.fulfill() }
        let resumed = Task { await store.poll() }
        await fulfillment(of: [synced], timeout: 2)
        resumed.cancel()
        await resumed.value
        observation.cancel()
        XCTAssertEqual(Array(peer.polledTags.suffix(1)), [nil])
        XCTAssertEqual(Array(peer.polledProviders.suffix(1)), [nil])
        XCTAssertTrue(store.issue.isEmpty)
        XCTAssertEqual(store.path, route)
        XCTAssertEqual(store.conversation?.session.id, item.sid)
        XCTAssertEqual(store.conversation?.turns, peer.turns)
        XCTAssertEqual(store.questions, [other, item])
        XCTAssertEqual(store.questionDrafts, [item.key: "保留表格"])
        XCTAssertEqual(store.replyDrafts[item.sid], "下一轮检查分页")
        XCTAssertEqual(store.replyMembers[item.sid], members)
        XCTAssertTrue(peer.sent.isEmpty && peer.replies.isEmpty)
    }

    @MainActor func testReconnectedTaskAndAnswerRetriesIgnoreDuplicateTapsInEitherReceiptOrder() async throws {
        for answerFirst in [true, false] {
            let (store, peer, vault) = await makeStore()
            let item = question("original"), other = question("another-job")
            let work = request(item.sid)
            peer.questions = [item, other]
            await store.refresh()
            peer.sendError = URLError(.networkConnectionLost)
            peer.answerError = LinkFailure.offline
            peer.stateError = LinkFailure.offline
            await expect(.offline) { try await store.send(work) }
            await expect(.offline) { try await store.answer(item, with: .text("PDF")) }
            let response = try XCTUnwrap(peer.replies.first)
            XCTAssertEqual(peer.sent, [work])
            XCTAssertEqual(response.key, item.key)
            XCTAssertEqual(try vault.load()?.pending, work)
            XCTAssertEqual(try vault.load()?.pendingAnswers, [response])

            // Rebuild both peers. Only the encoded record carries the phone's
            // two unconfirmed requests across launch, and the Mac reordered cards.
            let mac = StorePeer()
            let phone = PhoneStore(api: mac, vault: vault, preferences: store.preferences)
            await phone.refresh()  // An older host can omit the entire questions field.
            XCTAssertEqual(try vault.load()?.pendingAnswers, [response])
            mac.questions = [other, item]
            await phone.refresh()
            let retry = try XCTUnwrap(phone.pending)
            let draft = try XCTUnwrap(phone.questionDrafts[item.key])
            XCTAssertEqual(retry, work)
            XCTAssertEqual(draft, "PDF")
            XCTAssertNil(phone.questionDrafts[other.key])
            XCTAssertTrue(mac.sent.isEmpty && mac.replies.isEmpty)

            let sendGate = ReplyGate(), answerGate = ReplyGate()
            defer {
                sendGate.release()
                answerGate.release()
            }
            mac.sendGate = sendGate
            mac.answerGate = answerGate
            let sending = Task { try await phone.send(retry, fromOutbox: true) }
            let answering = Task { try await phone.answer(item, with: .text(draft)) }
            await fulfillment(of: [sendGate.entered, answerGate.entered], timeout: 2)
            mac.sendGate = nil
            mac.answerGate = nil
            await expect(.busy) { try await phone.send(retry, fromOutbox: true) }
            await expect(.busy) { try await phone.answer(item, with: .text(draft)) }
            phone.questionDrafts[item.key] = "新答复"
            phone.questionDrafts[other.key] = "另一份答复"
            phone.replyDrafts[item.sid] = "接着检查分页"

            if answerFirst {
                answerGate.release()
                try await answering.value
                XCTAssertEqual(try vault.load()?.pending, work)
                XCTAssertNil(try vault.load()?.pendingAnswers)
                sendGate.release()
                try await sending.value
            } else {
                sendGate.release()
                try await sending.value
                XCTAssertNil(try vault.load()?.pending)
                XCTAssertEqual(try vault.load()?.pendingAnswers, [response])
                answerGate.release()
                try await answering.value
            }

            // A tap already queued on the old controls must not start new work.
            try await phone.send(retry, fromOutbox: true)
            await expect(.rejected("这个问题已处理。")) { try await phone.answer(item, with: .text(draft)) }
            XCTAssertEqual(mac.sent, [work])
            XCTAssertEqual(mac.replies, [response])
            XCTAssertNil(phone.pending)
            XCTAssertTrue(phone.answering.isEmpty && !phone.sending)
            let received = try XCTUnwrap(phone.deliveryNotice)
            XCTAssertEqual(received.requestID, work.requestID)
            XCTAssertEqual(try vault.load(), DeviceRecord(token: "test-device", pending: nil, recentReceipts: [received]))
            XCTAssertNil(phone.currentSessionID)
            phone.openReceipt(received)
            XCTAssertEqual(phone.currentSessionID, work.sid)
            XCTAssertEqual(phone.questions, [other])
            XCTAssertEqual(phone.questionDrafts, [item.key: "新答复", other.key: "另一份答复"])
            XCTAssertEqual(phone.replyDrafts[item.sid], "接着检查分页")
        }
    }
}
// Append to iOS/UnitTests/StoreTests.swift, alongside the private StorePeer test fixture.
extension StoreTests {
    @MainActor func testOfflineTurnQuestionRetainsReceiptAfterLeavingItsConversation() async throws {
        let (store, peer, vault) = await makeStore()
        let item = question("legacy")
        var turn = reply("请回答", id: item.jid)
        turn.questions = [item]
        peer.turns = [turn]
        store.path = [.session(item.sid)]
        await store.refresh()
        XCTAssertEqual(store.questions, [item])
        store.questionDrafts[item.key] = "PDF"
        let gate = ReplyGate()
        peer.answerGate = gate
        peer.answerError = LinkFailure.offline
        let sending = Task { try await store.answer(item, with: .text("PDF")) }
        await fulfillment(of: [gate.entered], timeout: 2)
        store.path = [.project("scratch")]
        peer.stateError = LinkFailure.offline
        gate.release()
        await expect(.offline) { try await sending.value }
        let original = try XCTUnwrap(peer.replies.first)
        XCTAssertEqual(try vault.load()?.pendingAnswers, [original])
        XCTAssertEqual(store.questionDrafts[item.key], "PDF")
        XCTAssertEqual(store.path, [.project("scratch")])

        peer.answerError = nil
        peer.stateError = nil
        store.path.append(.session(item.sid))
        await store.refresh()
        try await store.answer(item, with: .text("PDF"))
        XCTAssertEqual(peer.replies, [original, original])
        XCTAssertNil(try vault.load()?.pendingAnswers)
    }

    @MainActor func testEditedQuestionWhitespaceSurvivesLateReceipt() async throws {
        let (store, peer, _) = await makeStore()
        let item = question("editing")
        peer.questions = [item]
        await store.refresh()
        store.questionDrafts[item.key] = "PDF"
        let gate = ReplyGate()
        peer.answerGate = gate
        let sending = Task { try await store.answer(item, with: .text("PDF")) }
        await fulfillment(of: [gate.entered], timeout: 2)
        store.questionDrafts[item.key] = "PDF\n"
        gate.release()
        try await sending.value
        XCTAssertEqual(store.questionDrafts[item.key], "PDF\n")
        XCTAssertEqual(peer.replies.count, 1)
    }

    @MainActor func testTaggedSessionRejectionRetriesOnceAndStillClosesArchivedEditor() async throws {
        let (store, peer, _) = await makeStore()
        let tag = String(repeating: "d", count: 32)
        peer.turnsTag = tag
        store.path = [.session("archive")]
        await store.refresh()
        peer.sessionError = LinkFailure.rejected("已经归档")
        peer.revision = 5
        await store.refresh()
        XCTAssertEqual(peer.polledTags, [nil, tag, nil])
        XCTAssertNil(store.conversation)
        XCTAssertEqual(store.catalog?.revision, 5)
        XCTAssertEqual(store.issue, "已经归档")
    }
}

// Second pass. Exercises the real inner envelope decoder with a synthetic 503 response.
extension StoreTests {
    private func unavailableReceipt() throws -> LinkFailure {
        let packet = Data(#"{"status":503,"body":{"error":"正在恢复测试会话，请稍后重试。"}}"#.utf8)
        do {
            _ = try LinkClient.decodeReply([String: String].self, from: packet)
            XCTFail("恢复期间的响应不能是成功回执")
            return .invalidReply
        } catch let failure as LinkFailure {
            if case .rejected = failure { XCTFail("503 不能当作明确拒绝") }
            XCTAssertEqual(failure.localizedDescription, "正在恢复测试会话，请稍后重试。")
            return failure
        }
    }

    @MainActor func testCrewUnknownReceiptReusesIDAfterRelaunchAndStopsAfterAcknowledgement() async throws {
        let domain = "liny.tests." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { prefs.removePersistentDomain(forName: domain) }
        let peer = StorePeer()
        let vault = MemoryVault()
        func restore() -> PhoneStore { PhoneStore(api: peer, vault: vault, preferences: prefs) }
        let initial = restore()
        await initial.pair("synthetic")
        func send(_ store: PhoneStore, _ text: String) async throws {
            try await store.act(id: "job") { .messageMember(requestID: $0, memberID: "member", text: text) }
        }
        let message = "检查路径\u{e9}"
        let legacy = LinkFailure.rejected("尚未收到处理回执，请刷新后查看。")
        peer.operationError = legacy
        await expect(legacy) { try await send(initial, message) }
        let unavailable = try unavailableReceipt()
        peer.operationError = unavailable
        let restored = restore()
        await expect(unavailable) { try await send(restored, message) }
        let before = prefs.dictionary(forKey: "liny.pendingActionIDs")
        XCTAssertEqual(before?.count, 1)
        XCTAssertFalse(String(describing: before).contains("检查路径"))
        XCTAssertFalse(String(describing: before).contains("test-synthetic"))
        let again = restore()
        peer.operationError = nil
        try await send(again, "检查路径e\u{301}")
        try await send(again, message)
        XCTAssertNil(prefs.dictionary(forKey: "liny.pendingActionIDs"))
        try await send(again, message)
        let ids = peer.actions.compactMap { action -> String? in
            if case .messageMember(let request, _, _) = action { return request }
            return nil
        }
        guard ids.count == 5 else { return XCTFail("应有五次请求") }
        XCTAssertEqual(ids[0], ids[1])
        XCTAssertEqual(ids[0], ids[3])
        XCTAssertEqual(Set(ids).count, 3)
        XCTAssertNotEqual(ids[0], ids[2])
        XCTAssertNotEqual(ids[3], ids[4])
    }

    @MainActor func testSimultaneousActionAndExplicitRefusal() async throws {
        let (store, peer, _) = await makeStore()
        let gate = ReplyGate()
        peer.actionGate = gate
        let refusal = LinkFailure.rejected("任务状态已更新，请刷新后重试。")
        peer.operationError = refusal
        let first = Task { try await store.act(id: "job") { .pauseGoal(requestID: $0) } }
        await fulfillment(of: [gate.entered], timeout: 2)
        peer.actionGate = nil
        await expect(.busy) { try await store.act(id: "job") { .pauseGoal(requestID: $0) } }
        gate.release()
        await expect(refusal) { try await first.value }
        peer.operationError = nil
        try await store.act(id: "job") { .pauseGoal(requestID: $0) }
        XCTAssertEqual(peer.actions.count, 2)
        XCTAssertNotEqual(peer.actions.first, peer.actions.last)
        try store.forget()
        XCTAssertNil(store.preferences.dictionary(forKey: "liny.pendingActionIDs"))
    }

    @MainActor func testWarmupNeverRemovesUnconfirmedQuestionButReadyEmptyStateDoes() async throws {
        let (store, peer, vault) = await makeStore()
        let unavailable = try unavailableReceipt()
        let item = question("transient")
        peer.questions = [item]
        await store.refresh()
        store.questionDrafts[item.key] = "同一份答复"
        let legacy = LinkFailure.rejected("暂未收到处理回执。刷新后可用原请求重试。")
        peer.answerError = legacy
        await expect(legacy) { try await store.answer(item, with: .text("同一份答复")) }
        let saved = try XCTUnwrap(peer.replies.first)
        XCTAssertEqual(try vault.load()?.pendingAnswers, [saved])

        peer.questions = []
        peer.stateError = unavailable
        peer.answerError = unavailable
        await expect(unavailable) { try await store.answer(item, with: .text("同一份答复")) }
        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        await restored.refresh()
        XCTAssertNil(restored.catalog)
        XCTAssertEqual(restored.questionDrafts[item.key], "同一份答复")
        XCTAssertEqual(try vault.load()?.pendingAnswers, [saved])
        peer.stateError = nil
        peer.questions = [item]
        await restored.refresh()
        await expect(unavailable) { try await restored.answer(item, with: .text("同一份答复")) }
        XCTAssertEqual(peer.replies, [saved, saved, saved])
        peer.questions = []
        await restored.refresh()
        XCTAssertNil(try vault.load()?.pendingAnswers)
        XCTAssertTrue(restored.questions.isEmpty)
    }

    @MainActor func testWarmupDoesNotEraseVisibleHistoryOrItsSelection() async throws {
        let (store, peer, _) = await makeStore()
        let tag = String(repeating: "a", count: 32)
        peer.turnsTag = tag
        peer.turns = [reply("之前的回复")]
        store.path = [.project("scratch"), .session("A")]
        await store.refresh()
        store.replyDrafts["A"] = "正在输入"
        let before = store.turnsRevision
        peer.sessionError = try unavailableReceipt()
        peer.turns = []
        await store.refresh()
        XCTAssertEqual(store.path, [.project("scratch"), .session("A")])
        XCTAssertEqual(store.replyDrafts["A"], "正在输入")
        XCTAssertEqual(store.conversation?.turns.first?.answer, "之前的回复")
        XCTAssertEqual(store.turnsRevision, before)
        peer.sessionError = nil
        await store.refresh()
        XCTAssertEqual(peer.polledTags, [nil, tag, nil])
        XCTAssertEqual(store.conversation?.turns, [])
        XCTAssertEqual(store.turnsRevision, before + 1)
    }

    @MainActor func testCanonicalRawBytesAcrossFullLastAndUnchangedReplies() async throws {
        let before = "let x = \"\u{e9}\""
        let after = "let x = \"e\u{301}\""
        XCTAssertEqual(before, after)
        XCTAssertNotEqual(Array(before.utf8), Array(after.utf8))
        for partial in [false, true] {
            for steps in [false, true] {
                let (store, peer, _) = await makeStore()
                store.path = [.session("A")]
                func turn(_ source: String) -> Turn {
                    var item = reply(steps ? "" : source)
                    if steps { item.steps = [ConversationStep(id: "t", kind: "text", body: source)] }
                    return item
                }
                peer.prefixTag = partial ? String(repeating: "f", count: 32) : nil
                peer.turnsTag = String(repeating: "a", count: 32)
                peer.turns = [reply("之前", id: "earlier"), turn(before)]
                await store.refresh()
                let revision = store.turnsRevision
                peer.turns[1] = turn(after)
                peer.turnsTag = String(repeating: "b", count: 32)
                await store.refresh()
                await store.refresh()
                let actual = try XCTUnwrap(store.conversation?.turns.last)
                XCTAssertEqual(Array(actual.replyText.utf8), Array(after.utf8))
                XCTAssertEqual(store.turnsRevision, revision + 1)
                XCTAssertEqual(peer.polledTags.count, 3)
            }
        }
    }

    @MainActor func testLateReceiptPreservesCanonicallyEquivalentDraftAndChangedQuestionUsesNewID() async throws {
        let (store, peer, _) = await makeStore()
        let old = "\u{e9}"
        let new = "e\u{301}"
        let send = Submission(pid: "scratch", sid: "A", prompt: old, auto: false, targets: [Target(provider: "codex")])
        store.replyDrafts["A"] = old
        let gate = ReplyGate()
        peer.sendGate = gate
        let delivery = Task { try await store.send(send) }
        await fulfillment(of: [gate.entered], timeout: 2)
        store.replyDrafts["A"] = new
        gate.release()
        try await delivery.value
        XCTAssertEqual(Array(try XCTUnwrap(store.replyDrafts["A"]).utf8), Array(new.utf8))
        let item = question("edit")
        peer.questions = [item]
        await store.refresh()
        peer.answerError = LinkFailure.offline
        await expect(.offline) { try await store.answer(item, with: .text(old)) }
        store.questionDrafts[item.key] = new
        let answerGate = ReplyGate()
        peer.answerGate = answerGate
        peer.answerError = nil
        let answer = Task { try await store.answer(item, with: .text(new)) }
        await fulfillment(of: [answerGate.entered], timeout: 2)
        store.questionDrafts[item.key] = old
        answerGate.release()
        try await answer.value
        XCTAssertNotEqual(peer.replies.first?.requestID, peer.replies.last?.requestID)
        XCTAssertEqual(Array(try XCTUnwrap(store.questionDrafts[item.key]).utf8), Array(old.utf8))
    }
}


extension StoreTests {
    private func inboxSession(
        _ sid: String, _ pid: String, _ updated: Double, _ status: String, reason: String = "",
        job: String = "", running: Bool = false, unread: Bool = false
    ) -> Session {
        Session(
            id: sid, pid: pid, title: "核对样例", updated: updated, provider: "fixture", model: "stub",
            effort: "", mode: "ask", auto: false, botID: "", status: status, running: running, unread: unread,
            groupID: nil, attentionReason: reason, attentionID: job)
    }

    private func inboxProjectQuestion(_ sid: String, _ pid: String, id: String = "choice") -> PhoneQuestion {
        PhoneQuestion(
            id: id, jid: "job-" + sid, sid: sid, pid: pid, title: "保留哪种格式？", detail: "导出样例",
            member: "模拟成员", project: "图册", groupID: nil, kind: "clarification", choices: [], acceptsText: true)
    }

    @MainActor func testIgnoreOneReminderSurvivesRelaunchButNotNewWorkOrPairing() async throws {
        let domain = "liny.tests.ignore." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        let peer = StorePeer()
        let vault = MemoryVault()
        let store = PhoneStore(api: peer, vault: vault, preferences: preferences)
        await store.pair("fixture")
        var session = inboxSession("s", "p", 1, "未完成", reason: "待合并", job: "review", unread: true)
        session.lastTurnID = "failure"
        session.lastPhase = "error"
        peer.sessions = [session]
        await store.refresh()
        let items = store.reminders(for: "s")
        XCTAssertEqual(items.map(\.jid), ["failure", "review"])
        let failure = try XCTUnwrap(items.first)
        let review = try XCTUnwrap(items.last)
        let pairing = store.draftSession
        store.setIgnored(true, entry: failure, pairing: pairing)
        XCTAssertEqual(store.projectIndex.counts.attention, 1)
        let digest = InboxDigest(catalog: try XCTUnwrap(store.catalog), questions: [])
        XCTAssertEqual(digest.visible(excluding: store.ignoredReminders).map(\.jid), ["review"])
        store.setIgnored(true, entry: review, pairing: pairing)
        XCTAssertTrue(digest.visible(excluding: store.ignoredReminders).isEmpty)
        let host = ComputerDirectory.Host(id: "fixture", store: store)
        XCTAssertTrue(ComputerTask.rows(host).isEmpty)
        XCTAssertEqual(store.projectIndex.counts.attention, 0)
        XCTAssertEqual(store.projectIndex.counts.unread, 1)
        XCTAssertEqual(store.catalog?.sessions, [session])
        let search = store.projectIndex.results(scope: .attention, query: "核对", pinned: [], order: .recent)
        XCTAssertTrue(search.rows.isEmpty)
        XCTAssertEqual(search.counts.total, 1)
        XCTAssertEqual(search.counts.attention, 0)
        XCTAssertEqual(store.projectIndex.groups.first?.counts.attention, 0)
        XCTAssertTrue(peer.detailRequests.isEmpty && peer.actions.isEmpty && peer.replies.isEmpty)
        let restored = PhoneStore(api: peer, vault: vault, preferences: preferences)
        await restored.refresh()
        XCTAssertEqual(restored.projectIndex.counts.attention, 0)
        restored.setIgnored(false, entry: review, pairing: restored.draftSession)
        XCTAssertEqual(restored.projectIndex.counts.attention, 1)
        restored.setIgnored(true, entry: review, pairing: restored.draftSession)
        peer.stateError = LinkFailure.offline
        await restored.refresh()
        XCTAssertEqual(restored.ignoredReminders.count, 2)
        peer.stateError = nil
        peer.sessions[0].lastTurnID = "another"
        await restored.refresh()
        XCTAssertEqual(restored.projectIndex.counts.attention, 1)
        peer.sessions[0].lastPhase = "done"
        peer.sessions[0].attentionReason = "合并出错"
        await restored.refresh()
        XCTAssertEqual(restored.projectIndex.counts.attention, 1)
        restored.setIgnored(true, entry: review, pairing: restored.draftSession)
        XCTAssertEqual(restored.projectIndex.counts.attention, 1)
        try restored.forget()
        await restored.pair("another")
        await restored.refresh()
        XCTAssertTrue(restored.ignoredReminders.isEmpty)
        restored.setIgnored(true, entry: try XCTUnwrap(restored.reminders(for: "s").first), pairing: pairing)
        XCTAssertTrue(restored.ignoredReminders.isEmpty)
    }

    @MainActor func testIgnoredQuestionLeavesDraftAndRealQuestionIntactAndReusedIDVisible() async throws {
        let (store, peer, _) = await makeStore()
        let item = inboxProjectQuestion("s", "p")
        peer.sessions = [inboxSession("s", "p", 1, "等我回答", reason: "等我回答", job: item.jid, running: true)]
        peer.questions = [item]
        await store.refresh()
        store.questionDrafts[item.key] = "草稿"
        let entry = try XCTUnwrap(store.reminders(for: "s").first)
        store.setIgnored(true, entry: entry, pairing: store.draftSession)
        await store.refresh()
        XCTAssertTrue(store.inboxQuestions.isEmpty)
        XCTAssertEqual(store.projectIndex.counts.attention, 0)
        XCTAssertEqual(store.projectIndex.counts.active, 1)
        XCTAssertTrue(store.isCurrentQuestion(item))
        XCTAssertEqual(store.questionDrafts[item.key], "草稿")
        XCTAssertTrue(peer.replies.isEmpty && peer.actions.isEmpty)
        let changed = PhoneQuestion(
            id: item.id, jid: item.jid, sid: item.sid, pid: item.pid, title: "新的问题", detail: "",
            member: item.member, project: item.project, groupID: nil, kind: item.kind, choices: [], acceptsText: true)
        peer.questions = [changed]
        await store.refresh()
        XCTAssertEqual(store.inboxQuestions, [changed])
        XCTAssertEqual(store.projectIndex.counts.attention, 1)
        store.setIgnored(true, entry: entry, pairing: store.draftSession)
        XCTAssertEqual(store.inboxQuestions, [changed])
        let replacement = try XCTUnwrap(store.reminders(for: "s").first)
        store.setIgnored(true, entry: replacement, pairing: store.draftSession)
        peer.questions = []
        await store.refresh()
        XCTAssertTrue(store.ignoredReminders.isEmpty)
        peer.questions = [changed]
        await store.refresh()
        XCTAssertEqual(store.inboxQuestions, [changed])
        try store.forget()
    }

    @MainActor func testInboxFirstPairAndReturnAfterHalfHourWithDesktopResolutions() async throws {
        let domain = "liny.tests.inbox." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        let peer = StorePeer()
        let store = PhoneStore(api: peer, vault: MemoryVault(), preferences: preferences)
        XCTAssertFalse(store.paired)
        await store.pair("inbox-fixture")
        XCTAssertTrue(store.paired)

        // Failed first contact must not turn an empty screen into the comparison baseline.
        peer.stateError = LinkFailure.offline
        await store.refresh()
        XCTAssertNil(store.catalog)
        XCTAssertNil(store.lastUpdate)
        peer.stateError = nil

        // Model two /state snapshots 30 minutes apart without sleeping or changing the device clock.
        let departure: Double = 1_700_000_000
        let arrival = departure + 30 * 60
        let handled = inboxProjectQuestion("handled", "a")
        let waiting = inboxProjectQuestion("waiting", "b")
        let fresh = inboxProjectQuestion("fresh", "b")
        let untouched = inboxSession("history", "a", departure - 600, "已完成", unread: true)
        let stillWaiting = inboxSession(
            waiting.sid, waiting.pid, departure, "等我回答", reason: "等我回答", job: waiting.jid, running: true)
        peer.projects = [
            Project(id: "a", name: "图册"), Project(id: "b", name: "图册"), Project(id: "c", name: "校验"),
            Project(id: "d", name: "补丁"), Project(id: "e", name: "导出"),
        ]
        peer.questions = [handled, waiting, handled]
        peer.sessions = [
            untouched, stillWaiting,
            inboxSession(handled.sid, handled.pid, departure, "等我回答", reason: "等我回答", job: handled.jid, running: true),
            inboxSession("merged", "a", departure, "待合并", reason: "待合并", job: "old-review", unread: true),
            inboxSession("fresh", "b", departure, "进行中", running: true),
            inboxSession("failed", "c", departure, "进行中", running: true),
            inboxSession("review", "d", departure, "进行中", running: true),
            inboxSession("done", "e", departure, "进行中", running: true),
        ]
        await store.refresh()
        let firstCatalog = try XCTUnwrap(store.catalog)
        let lastSync = try XCTUnwrap(store.lastUpdate)
        let first = InboxDigest(catalog: firstCatalog, questions: store.questions)
        XCTAssertEqual(first.entries.map(\.sid).sorted(), ["handled", "history", "merged", "waiting"])
        XCTAssertFalse(first.entries.contains(where: \.isNew))
        XCTAssertEqual(store.projectIndex.counts.unread, 2)
        store.questionDrafts[handled.key] = "未提交的意见"

        // The computer answered one question and applied one patch. The latest turn of a
        // different conversation finished, but a previous turn still needs review.
        peer.revision += 1
        peer.questions = [waiting, fresh, fresh]
        peer.sessions = [
            inboxSession("done", "e", arrival, "已完成", unread: true),
            inboxSession("merged", "a", arrival, "已合并到 Mac"),
            inboxSession("handled", "a", arrival, "已完成"),
            inboxSession("review", "d", arrival - 1, "已完成", reason: "待合并", job: "earlier", unread: true),
            inboxSession("failed", "c", arrival - 2, "未完成", reason: "任务失败", job: "failed-step", unread: true),
            inboxSession("fresh", "b", arrival - 3, "等我回答", reason: "等我回答", job: fresh.jid, running: true, unread: true),
            stillWaiting, untouched,
        ]
        peer.stateError = LinkFailure.offline
        await store.refresh()
        XCTAssertFalse(store.issue.isEmpty)
        XCTAssertEqual(store.lastUpdate, lastSync)
        XCTAssertEqual(store.catalog, firstCatalog)
        XCTAssertEqual(store.projectIndex.counts.unread, 2)

        peer.stateError = nil
        await store.refresh()
        XCTAssertTrue(store.issue.isEmpty)
        let current = InboxDigest(
            catalog: try XCTUnwrap(store.catalog), questions: store.questions, previous: first.snapshot)
        XCTAssertEqual(current.entries.map(\.kind), [.question, .question, .failure, .review, .completed, .completed])
        XCTAssertEqual(Set(current.entries.compactMap { $0.question?.key }), [waiting.key, fresh.key])
        XCTAssertEqual(current.entries.first { $0.kind == .failure }?.jid, "failed-step")
        XCTAssertEqual(current.entries.first { $0.kind == .review }?.jid, "earlier")
        XCTAssertEqual(current.entries.filter(\.isNew).map(\.sid).sorted(), ["done", "failed", "fresh", "review"])
        XCTAssertEqual(current.entries.filter(\.unread).map(\.sid).sorted(), ["done", "failed", "fresh", "history", "review"])
        XCTAssertEqual(store.projectIndex.counts.attention, 4)
        XCTAssertEqual(store.projectIndex.counts.unread, 5)
        XCTAssertEqual(store.questionDrafts[handled.key], "未提交的意见")
        XCTAssertNil(store.questionDrafts[fresh.key])

        // A retained card must not send a reply to the new, identically titled question.
        do {
            try await store.answer(handled, with: .text("未提交的意见"))
            XCTFail("电脑已经答复的旧问题仍可提交")
        } catch LinkFailure.rejected {}
        peer.revision += 1
        peer.sessions.reverse()
        peer.questions = [fresh, waiting]
        await store.refresh()
        let repeatVisit = InboxDigest(
            catalog: try XCTUnwrap(store.catalog), questions: store.questions, previous: current.snapshot)
        XCTAssertEqual(repeatVisit.entries.map(\.sid).sorted(), current.entries.map(\.sid).sorted())
        XCTAssertFalse(repeatVisit.entries.contains(where: \.isNew))
        XCTAssertEqual(store.projectIndex.counts.unread, 5)
        XCTAssertTrue(store.path.isEmpty)
        XCTAssertTrue(peer.detailRequests.isEmpty)
        XCTAssertTrue(peer.sourceRequests.isEmpty)
        XCTAssertTrue(peer.replies.isEmpty && peer.sent.isEmpty && peer.actions.isEmpty)
        store.openQuestion(try XCTUnwrap(repeatVisit.entries.first { $0.sid == fresh.sid }?.question))
        XCTAssertEqual(store.currentSessionID, fresh.sid)
        XCTAssertEqual(store.revealQuestionJob, fresh.jid)
        await store.refresh()
        XCTAssertEqual(peer.detailRequests, [fresh.sid])
    }

    func testInboxQuestionAndReviewCanChangeWithoutANewTimestampOrTitle() throws {
        let old = inboxProjectQuestion("same", "b", id: "one")
        let next = inboxProjectQuestion("same", "b", id: "two")
        let thread = inboxSession("same", "b", 42, "等我回答", reason: "等我回答", job: old.jid, running: true)
        func catalog(_ job: String, _ question: PhoneQuestion) -> Catalog {
            let review = inboxSession("patch", "b", 42, "已完成", reason: "待合并", job: job, unread: true)
            return Catalog(
                projects: [Project(id: "b", name: "图册")], sessions: [thread, review], providers: [], bots: [],
                selected: "", revision: 1, questions: [question])
        }
        let before = InboxDigest(catalog: catalog("review-a", old), questions: [old])
        let after = InboxDigest(catalog: catalog("review-b", next), questions: [next, next], previous: before.snapshot)
        XCTAssertEqual(after.entries.map(\.kind), [.question, .review])
        XCTAssertEqual(after.entries.first?.question?.key, next.key)
        XCTAssertEqual(after.entries.last?.jid, "review-b")
        XCTAssertEqual(after.entries.filter(\.isNew).map(\.sid), ["same", "patch"])
    }
}


extension StoreTests {
    // One turn can ask several questions. A different member, or a later turn
    // in the same session, can reuse both the title and the provider's local ID.
    private func inboxQuestion(_ job: String, _ id: String, member: String = "甲") -> PhoneQuestion {
        PhoneQuestion(
            id: id, jid: job, sid: "thread-" + member, pid: "scratch", title: "选哪种格式？",
            detail: "导出样本", member: member, project: "自由对话", groupID: "batch", kind: "clarification",
            choices: [Approval.Choice(id: "0", label: "Markdown")], acceptsText: true)
    }

    @MainActor func testQuestionInboxSeparatesSiblingsAndSameTitleFromAnotherMember() async throws {
        let (store, peer, vault) = await makeStore()
        let first = inboxQuestion("alpha", "format:1")
        let second = inboxQuestion("alpha", "format:2")
        let other = inboxQuestion("beta", "format:1", member: "乙")
        store.path = [.questions(nil)]
        peer.questions = [first, second, other, second]
        await store.refresh()
        XCTAssertEqual(store.questions.count, 3)
        store.questionDrafts[first.key] = "第一份"
        store.questionDrafts[other.key] = "另一位的草稿"
        peer.questions = [other, second, first]
        await store.refresh()

        try await store.answer(second, with: .choice("0"))
        XCTAssertEqual(peer.replies.first?.key, second.key)
        XCTAssertEqual(peer.replies.first?.choice, "0")
        XCTAssertEqual(Set(store.questions.map(\.key)), [first.key, other.key])
        XCTAssertEqual(store.questionDrafts[first.key], "第一份")
        XCTAssertEqual(store.questionDrafts[other.key], "另一位的草稿")
        try await store.answer(first, with: .text("第一份"))
        XCTAssertEqual(store.questions, [other])
        XCTAssertEqual(store.questionDrafts[other.key], "另一位的草稿")
        try await store.answer(other, with: .text("另一位的草稿"))
        XCTAssertEqual(peer.replies.map(\.key), [second.key, first.key, other.key])
        XCTAssertEqual(peer.replies.compactMap(\.answer), ["第一份", "另一位的草稿"])
        XCTAssertEqual(Set(peer.replies.map(\.requestID)).count, 3)
        XCTAssertTrue(store.questions.isEmpty)
        XCTAssertTrue(store.answering.isEmpty)
        XCTAssertNil(try vault.load()?.pendingAnswers)
        XCTAssertTrue(peer.sent.isEmpty)
        XCTAssertTrue(peer.detailRequests.isEmpty)
    }

    @MainActor func testQuestionInboxMacAnswerWinsWhileThePhoneReplyIsInFlight() async throws {
        let (store, peer, vault) = await makeStore()
        let old = inboxQuestion("alpha", "format:1")
        let next = inboxQuestion("alpha-next", "format:1")
        let other = inboxQuestion("beta", "format:1", member: "乙")
        peer.questions = [old, other]
        await store.refresh()
        store.path = [.questions(nil)]
        store.questionDrafts[old.key] = "手机原稿"
        let gate = ReplyGate()
        peer.answerGate = gate
        let sending = Task { try await store.answer(old, with: .text("手机原稿")) }
        await fulfillment(of: [gate.entered], timeout: 2)

        // The next turn is visible before the refusal of our older request.
        peer.questions = [next, other]
        peer.answerError = LinkFailure.rejected("已在 Mac 回答")
        await store.refresh()
        XCTAssertNil(store.questionDrafts[next.key])
        store.questionDrafts[next.key] = "下一题刚写的字"
        gate.release()
        await expect(.rejected("这个问题已处理。")) { try await sending.value }
        XCTAssertEqual(store.questionDrafts[old.key], "手机原稿")
        XCTAssertEqual(store.questionDrafts[next.key], "下一题刚写的字")
        XCTAssertEqual(Set(store.questions.map(\.key)), [next.key, other.key])
        XCTAssertTrue(store.answering.isEmpty)
        XCTAssertNil(try vault.load()?.pendingAnswers)
        peer.answerError = nil
        await expect(.rejected("这个问题已处理。")) { try await store.answer(old, with: .choice("0")) }
        XCTAssertEqual(peer.replies.map(\.key), [old.key])
        try await store.answer(next, with: .text("下一题刚写的字"))
        XCTAssertEqual(peer.replies.map(\.key), [old.key, next.key])
        XCTAssertEqual(store.questions, [other])
        XCTAssertEqual(store.questionDrafts[old.key], "手机原稿")
        XCTAssertTrue(peer.sent.isEmpty)
    }

    @MainActor func testQuestionInboxLateSuccessCannotConsumeAnotherPendingAnswer() async throws {
        let (store, peer, vault) = await makeStore()
        let first = inboxQuestion("alpha", "format:1")
        let second = inboxQuestion("alpha", "format:2")
        peer.questions = [first, second]
        await store.refresh()
        let firstGate = ReplyGate()
        let secondGate = ReplyGate()
        defer {
            firstGate.release()
            secondGate.release()
        }
        peer.answerGate = firstGate
        store.questionDrafts[first.key] = "相同文字"
        let firstSend = Task { try await store.answer(first, with: .text("相同文字")) }
        await fulfillment(of: [firstGate.entered], timeout: 2)

        // A poll already reflects the first answer, but its receipt hasn't arrived.
        peer.questions = [second]
        await store.refresh()
        peer.answerGate = secondGate
        store.questionDrafts[second.key] = "相同文字"
        let secondSend = Task { try await store.answer(second, with: .text("相同文字")) }
        await fulfillment(of: [secondGate.entered], timeout: 2)
        XCTAssertEqual(peer.replies.map(\.key), [first.key, second.key])
        XCTAssertEqual(Set(peer.replies.map(\.requestID)).count, 2)
        firstGate.release()
        try await firstSend.value
        XCTAssertEqual(store.answering, [second.key])
        XCTAssertEqual(store.questionDrafts[second.key], "相同文字")
        let pending = try XCTUnwrap(peer.replies.last)
        XCTAssertEqual(try vault.load()?.pendingAnswers, [pending])
        secondGate.release()
        try await secondSend.value
        XCTAssertTrue(store.answering.isEmpty)
        XCTAssertTrue(store.questions.isEmpty)
        XCTAssertNil(try vault.load()?.pendingAnswers)
        XCTAssertTrue(peer.sent.isEmpty)
    }

    @MainActor func testQuestionInboxEmptyLiveListOverridesStaleTurnQuestions() async throws {
        let (store, peer, _) = await makeStore()
        let old = inboxQuestion("alpha", "format:1")
        var turn = reply("导出样本", id: old.jid)
        turn.questions = [old]
        peer.turns = [turn]
        peer.questions = nil
        store.path = [.session(old.sid)]
        await store.refresh()
        XCTAssertEqual(store.questions, [old], "兼容只在对话里提供问题的旧电脑")
        store.questionDrafts[old.key] = "保留这段"
        peer.questions = []
        await store.refresh()
        XCTAssertTrue(store.questions.isEmpty)
        await expect(.rejected("这个问题已处理。")) { try await store.answer(old, with: .text("保留这段")) }
        XCTAssertEqual(store.questionDrafts[old.key], "保留这段")
        XCTAssertTrue(peer.replies.isEmpty)
        XCTAssertTrue(peer.sent.isEmpty)
    }
}


extension StoreTests {
    @MainActor func testDeliveryLookupAfterLeavingAndRelaunchDoesNotReadOtherThreads() async throws {
        let (store, peer, vault) = await makeStore()
        let value = request("A"), gate = ReplyGate()
        peer.sendGate = gate
        let sending = Task { try await store.send(value) }
        await fulfillment(of: [gate.entered], timeout: 2)
        store.path = [.project("B")]
        gate.release()
        try await sending.value
        XCTAssertEqual(store.path, [.project("B")])
        let accepted = try XCTUnwrap(store.deliveryNotice)
        XCTAssertEqual(accepted.requestID, value.requestID)
        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        await restored.refresh()
        XCTAssertEqual(restored.recentReceipts, [accepted])
        XCTAssertNil(restored.pending)
        XCTAssertTrue(peer.detailRequests.isEmpty)
        restored.openReceipt(accepted)
        XCTAssertEqual(restored.path, [.project("scratch"), .session("A")])
        XCTAssertEqual(restored.revealQuestionJob, "job")
        peer.turns = [reply("另一个任务", id: "different")]
        await restored.refresh()
        XCTAssertNil(restored.deliveryUpdates[accepted.id])
        peer.turns = [reply("原任务", id: "job"), reply("另一个任务", id: "different")]
        await restored.refresh()
        XCTAssertEqual(restored.deliveryUpdates[accepted.id], "进行中")
        try restored.forget()
        await restored.pair("different")
        restored.openReceipt(accepted)
        XCTAssertTrue(restored.path.isEmpty)
        XCTAssertTrue(restored.recentReceipts.isEmpty)
        XCTAssertEqual(peer.sent, [value])
    }

    @MainActor func testDeliveryUncertainRetryCanRecoverOrReturnRejectedPromptWithoutNavigation() async throws {
        let (store, peer, vault) = await makeStore()
        let value = request("A")
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(value) }
        store.path = [.project("B")]
        peer.sendError = LinkFailure.relayTooLarge
        await expect(.relayTooLarge) { try await store.send(value, fromOutbox: true) }
        XCTAssertEqual(store.pending, value)
        XCTAssertFalse(store.pendingIssue.isEmpty)
        XCTAssertNil(store.failedRetry)
        peer.sendError = LinkFailure.rejected("项目不可用")
        await expect(.rejected("项目不可用")) { try await store.send(value, fromOutbox: true) }
        XCTAssertNil(store.pending)
        XCTAssertEqual(store.path, [.project("B")])
        let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
        let rejection = try XCTUnwrap(restored.failedRetry)
        XCTAssertEqual(rejection.submission, value)
        restored.dismissRejection(rejection)
        XCTAssertNil(try vault.load()?.rejectedTask)
        XCTAssertEqual(peer.sent, [value, value, value])
        XCTAssertTrue(peer.actions.isEmpty)
    }

    @MainActor func testDeliveryAcceptedStorageRecoveryDoesNotTransmitAgain() async throws {
        let (store, peer, vault) = await makeStore()
        let value = request(), gate = ReplyGate()
        peer.sendGate = gate
        let sending = Task { try await store.send(value) }
        await fulfillment(of: [gate.entered], timeout: 2)
        vault.failWrites = true
        gate.release()
        try await sending.value
        XCTAssertNil(store.pending)
        XCTAssertFalse(store.receiptSaveIssue.isEmpty)
        XCTAssertEqual(try vault.load()?.pending, value)
        let accepted = try XCTUnwrap(store.recentReceipts.first)
        vault.failWrites = false
        store.saveDeliveryState()
        XCTAssertTrue(store.receiptSaveIssue.isEmpty)
        XCTAssertNil(try vault.load()?.pending)
        XCTAssertEqual(try vault.load()?.recentReceipts, [accepted])
        try await store.send(value, fromOutbox: true)
        XCTAssertEqual(peer.sent, [value])
    }

    @MainActor func testDeliverySameTextTwoRequestsAndStaleTapRemainDistinct() async throws {
        let (store, peer, _) = await makeStore()
        let first = request(), second = request()
        XCTAssertNotEqual(first.requestID, second.requestID)
        XCTAssertEqual(first.prompt, second.prompt)
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(first) }
        store.path = [.project("B")]
        peer.sendError = nil
        try await store.send(first, fromOutbox: true)
        XCTAssertEqual(store.path, [.project("B")])
        XCTAssertEqual(store.deliveryNotice?.requestID, first.requestID)
        try await store.send(first, fromOutbox: true)
        try await store.send(first)
        peer.receipt = Receipt(sids: ["next"], jids: ["job2"])
        try await store.send(second)
        XCTAssertEqual(peer.sent, [first, first, second])
        XCTAssertEqual(store.recentReceipts.map(\.requestID), [second.requestID, first.requestID])
    }

    func testDeliveryUnverifiableReplyIsNotARejection() {
        for (json, expected) in [
            (#"{"status":503,"body":{"error":"暂不可用"}}"#, LinkFailure.temporary("暂不可用")),
            (#"{"status":408,"body":{"error":"超时"}}"#, .temporary("超时")),
            (#"{"status":400,"body":{"error":"   "}}"#, .invalidReply),
        ] {
            XCTAssertThrowsError(try LinkClient.decodeReply(Receipt.self, from: Data(json.utf8))) {
                XCTAssertEqual($0 as? LinkFailure, expected)
            }
        }
        XCTAssertNil(Receipt(sids: ["A"], jids: ["  "]).initialSession(for: request()))
        XCTAssertNil(Receipt(sids: [" "], jids: ["jid"]).initialSession(for: request()))
    }
}


#if targetEnvironment(simulator)
import SwiftUI
import UIKit

extension StoreTests {
    // Drive the mounted editor through public UITextInput APIs. These tests supply the
    // final dictation text and marked ranges, without a microphone or installed IME.
    @MainActor private func promptEditor(in view: UIView) -> (UIView & UITextInput)? {
        guard !view.isHidden, view.alpha > 0, view.isUserInteractionEnabled else { return nil }
        if let text = view as? UITextView, text.isEditable { return text }
        if let field = view as? UITextField, field.isEnabled { return field }
        for child in view.subviews {
            if let editor = promptEditor(in: child) { return editor }
        }
        return nil
    }

    @MainActor private func checkPromptComposition(reply: Bool) async throws {
        let domain = "liny.tests.composition." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        let peer = StorePeer()
        peer.liny2 = true
        peer.providers = [
            Provider(
                id: "codex", title: "测试模型", available: true, message: "", version: "",
                models: [], defaultModel: nil)
        ]
        let store = PhoneStore(api: peer, vault: MemoryVault(), preferences: preferences)
        await store.pair("synthetic-input")
        let sid = "input-thread"
        if reply { store.path = [.session(sid)] }
        await store.refresh()

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: NavigationStack {
            if reply { ConversationView(sid: sid) } else { NewTaskView() }
        }.environmentObject(store).defaultAppStorage(preferences))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
        }
        // Form creates cells lazily. Wait for layout without assuming a particular frame rate.
        for _ in 0..<100 {
            window.layoutIfNeeded()
            if promptEditor(in: controller.view) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let editor = try XCTUnwrap(promptEditor(in: controller.view))
        XCTAssertTrue(editor.becomeFirstResponder())
        // Allow UIKit to attach the input session before simulating dictation.
        // A stock UITextView may commit marked text during keyboard startup.
        try await Task.sleep(for: .milliseconds(400))
        let transcript = "请保留👩🏽‍💻上面的逻辑。"
        editor.insertText(transcript)
        let selection = (transcript as NSString).range(of: "上面")
        let start = try XCTUnwrap(editor.position(from: editor.beginningOfDocument, offset: selection.location))
        let end = try XCTUnwrap(editor.position(from: start, offset: selection.length))
        editor.selectedTextRange = try XCTUnwrap(editor.textRange(from: start, to: end))
        editor.setMarkedText("xia", selectedRange: NSRange(location: 3, length: 0))
        XCTAssertNotNil(editor.markedTextRange)
        try await Task.sleep(for: .milliseconds(80))
        let pinyin = "xiamian"
        editor.setMarkedText(pinyin, selectedRange: NSRange(location: pinyin.utf16.count, length: 0))
        XCTAssertEqual(editor.text(in: try XCTUnwrap(editor.markedTextRange)), pinyin)
        peer.revision += 1
        await store.refresh()
        await Task.yield()
        window.layoutIfNeeded()
        XCTAssertEqual(store.catalog?.revision, peer.revision)
        XCTAssertTrue(editor.isFirstResponder)
        let range = try XCTUnwrap(editor.markedTextRange)
        XCTAssertEqual(editor.text(in: range), pinyin)
        XCTAssertNil(store.pending)
        XCTAssertTrue(peer.sent.isEmpty)

        editor.insertText("下面")
        XCTAssertNil(editor.markedTextRange)
        let last = editor.endOfDocument
        editor.selectedTextRange = try XCTUnwrap(editor.textRange(from: last, to: last))
        editor.insertText("🇨🇳")
        editor.deleteBackward()
        editor.insertText("👍🏾")
        let corrected = "请保留👩🏽‍💻下面的逻辑。👍🏾"
        let all = try XCTUnwrap(editor.textRange(from: editor.beginningOfDocument, to: editor.endOfDocument))
        XCTAssertEqual(editor.text(in: all), corrected)
        XCTAssertTrue(editor.resignFirstResponder())
        await store.refresh()
        await Task.yield()
        window.layoutIfNeeded()
        let restored = try XCTUnwrap(promptEditor(in: controller.view))
        let final = try XCTUnwrap(restored.textRange(from: restored.beginningOfDocument, to: restored.endOfDocument))
        XCTAssertEqual(restored.text(in: final), corrected)
        if reply { XCTAssertEqual(store.replyDrafts[sid], corrected) }
        XCTAssertNil(store.pending)
        XCTAssertTrue(peer.sent.isEmpty)
    }

    @MainActor func testNewTaskDictationCorrectionAndMarkedTextDuringRefresh() async throws {
        try await checkPromptComposition(reply: false)
    }

    @MainActor func testReplyDictationCorrectionAndMarkedTextDuringRefresh() async throws {
        try await checkPromptComposition(reply: true)
    }
}
#endif


extension StoreTests {
    private func contender(
        _ sid: String, attempt: Int = 1, check: Int = 1, state: String = "passed",
        source: String = "initial", status: String = "待合并"
    ) -> TeamOverview.Member {
        let verification = CandidateVerification(
            id: "\(sid)-check-\(check)", state: state, source: "\(sid)-\(source)", output: state,
            host: "测试电脑", command: "make check", started: 1, ended: state == "running" ? 0 : 2,
            exitCode: state == "running" ? nil : (state == "passed" ? 0 : 1))
        return TeamOverview.Member(
            id: "\(sid)-job-\(attempt)", sid: sid, name: "测试成员", stage: "候选",
            status: state == "running" ? "正在验收候选方案" : status, running: false, delivered: true,
            model: "测试模型", assignment: nil, preview: nil, notice: nil, issue: nil, retry: nil, hint: nil,
            timing: nil, usage: nil, snapshot: "01234567", attempts: attempt, recoverable: nil,
            verification: verification)
    }

    private func competition(
        _ members: [TeamOverview.Member], recommended: TeamOverview.Member? = nil
    ) -> TeamOverview {
        var team = TeamOverview(id: "contest", flow: "competition", members: members)
        team.recommendedID = recommended?.id
        team.passed = members.filter { $0.verification?.state == "passed" }.count
        return team
    }

    private func candidateTurn(_ member: TeamOverview.Member, applied: Bool = false) -> Turn {
        var turn = Turn(
            id: member.id, prompt: "调整导出", answer: "候选回复", provider: "codex", botName: member.name,
            model: "测试模型", status: member.status, running: false, canCancel: false, canApply: !applied,
            canUndo: applied, error: "", activity: "", files: [FileChange(path: "Export.swift", plus: 1, minus: 1)],
            phase: "done", localOp: "", groupID: "contest", assignment: nil)
        turn.verification = member.verification
        return turn
    }

    @MainActor func testCompetitionRecheckReplacesRecommendationEvenWithUnchangedThread() async throws {
        let (store, peer, _) = await makeStore()
        let a = contender("a", state: "failed"), b = contender("b"), c = contender("c", state: "failed")
        peer.turnsTag = String(repeating: "a", count: 32)
        peer.turns = [candidateTurn(c)]
        peer.team = competition([a, b, c], recommended: b)
        store.path = [.project("scratch"), .session("c")]
        store.replyDrafts["c"] = "保留这段"
        await store.refresh()
        let opened = try XCTUnwrap(store.currentTeam)
        let revision = store.turnsRevision
        XCTAssertEqual(opened.recommendedID, b.id)

        // Only another member changed. The Mac omits our turns but still sends the current team.
        let running = contender("a", check: 2, state: "running")
        peer.team = competition([running, b, c])
        await store.refresh()
        XCTAssertNil(store.currentTeam?.recommendedID)
        XCTAssertEqual(store.currentTeam?.members.first?.verification?.state, "running")
        XCTAssertFalse(store.openTeamTurn(b, in: opened, recommended: true))

        let passed = contender("a", check: 2)
        peer.team = competition([passed, b, c], recommended: passed)
        await store.refresh()
        let latest = try XCTUnwrap(store.currentTeam)
        XCTAssertEqual(latest.recommendedID, passed.id)
        XCTAssertEqual(latest.passed, 2)
        XCTAssertEqual(store.turnsRevision, revision)
        XCTAssertFalse(store.openTeamTurn(b, in: opened, recommended: true))
        XCTAssertEqual(store.currentSessionID, "c")
        XCTAssertNil(store.revealQuestionJob)
        XCTAssertTrue(store.openTeamTurn(passed, in: latest, recommended: true))
        XCTAssertEqual(store.path, [.project("scratch"), .session("a")])
        XCTAssertEqual(store.revealQuestionJob, passed.id)
        XCTAssertEqual(store.replyDrafts["c"], "保留这段")
        XCTAssertEqual(peer.detailRequests, ["c", "c", "c"])
        XCTAssertTrue(peer.actions.isEmpty)
    }

    @MainActor func testCompetitionStaleCardCannotFollowReplacementInSameSession() async throws {
        let (store, peer, _) = await makeStore()
        let a = contender("a"), b = contender("b", state: "failed")
        peer.turns = [candidateTurn(b)]
        peer.team = competition([a, b], recommended: a)
        store.path = [.session("b")]
        await store.refresh()
        let opened = try XCTUnwrap(store.currentTeam)

        // Isolate each identity change. Matching the session or the task alone is insufficient.
        let replacement = contender("a", attempt: 2)
        for changed in [
            contender("a", check: 2), contender("a", source: "revised"),
            contender("a", state: "failed"), replacement,
        ] {
            peer.team = competition([changed, b], recommended: changed.verification?.state == "passed" ? changed : nil)
            await store.refresh()
            XCTAssertEqual(store.currentTeam?.members.first, changed)
            XCTAssertFalse(store.openTeamTurn(a, in: opened))
            XCTAssertEqual(store.currentSessionID, "b")
            XCTAssertNil(store.revealQuestionJob)
        }
        let latest = try XCTUnwrap(store.currentTeam)
        XCTAssertTrue(store.openTeamTurn(replacement, in: latest))
        XCTAssertEqual(store.currentSessionID, "a")
        XCTAssertEqual(store.revealQuestionJob, replacement.id)
        XCTAssertTrue(peer.actions.isEmpty)
    }

    @MainActor func testCompetitionManualSelectionCanOpenEarlierTurnOfCurrentSession() async throws {
        let (store, peer, _) = await makeStore()
        let a = contender("a"), b = contender("b")
        peer.team = competition([a, b], recommended: b)
        peer.turns = [candidateTurn(a), reply("后续任务", id: "follow-up")]
        store.path = [.project("scratch"), .session("a")]
        await store.refresh()
        let team = try XCTUnwrap(store.currentTeam)
        XCTAssertEqual(store.conversation?.earlierReview?.id, a.id)
        XCTAssertTrue(store.openTeamTurn(a, in: team))
        XCTAssertEqual(store.revealQuestionJob, a.id)
        XCTAssertEqual(store.path, [.project("scratch"), .session("a")])
        XCTAssertEqual(peer.detailRequests, ["a"])
        XCTAssertTrue(peer.actions.isEmpty)
    }

    @MainActor func testCompetitionDesktopMergedBeforePhoneApplyRefreshesExactOlderTurn() async throws {
        let (store, peer, _) = await makeStore()
        let a = contender("a"), b = contender("b", state: "failed")
        let later = reply("后续任务", id: "follow-up")
        peer.team = competition([a, b], recommended: a)
        peer.turns = [candidateTurn(a), later]
        peer.turnsTag = String(repeating: "a", count: 32)
        store.path = [.session("a")]
        store.replyDrafts["a"] = "保留后续意见"
        await store.refresh()
        let original = try XCTUnwrap(store.conversation?.turns.first)
        XCTAssertTrue(original.canApply)
        XCTAssertEqual(store.conversation?.earlierReview?.id, original.id)

        let gate = ReplyGate()
        defer { gate.release() }
        let stale = LinkFailure.rejected("任务状态已更新，请刷新后重试。")
        peer.operationError = stale
        peer.actionGate = gate
        let sending = Task { try await store.act(.apply, id: original.id) }
        await fulfillment(of: [gate.entered], timeout: 2)
        let merged = contender("a", status: "已合并到本机")
        peer.team = competition([merged, b], recommended: merged)
        peer.turns = [candidateTurn(merged, applied: true), later]
        peer.turnsTag = String(repeating: "b", count: 32)
        gate.release()
        await expect(stale) { try await sending.value }

        let updated = try XCTUnwrap(store.conversation)
        XCTAssertEqual(updated.turns, peer.turns)
        XCTAssertNil(updated.earlierReview)
        XCTAssertEqual(updated.turns.first?.canUndo, true)
        XCTAssertEqual(updated.turns.first?.canApply, false)
        XCTAssertEqual(store.replyDrafts["a"], "保留后续意见")
        XCTAssertEqual(peer.actions, [.apply])
        XCTAssertEqual(peer.actionJobIDs, [original.id])
        XCTAssertEqual(peer.detailRequests, ["a", "a"])
    }
}


// A new PhoneStore reads only the serialized vault and this test's private preferences.
// No view disappearance or background notification is delivered between the last edit and launch.
extension StoreTests {
    @MainActor func testDraftReplyRestoresExactTextAndOptionsBeforeSyncAndAfterDeletion() async throws {
        let domain = "liny.tests.drafts." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        let peer = StorePeer()
        let vault = MemoryVault()
        func launch() -> PhoneStore { PhoneStore(api: peer, vault: vault, preferences: preferences) }
        let store = launch()
        await store.pair(domain)
        let option = ReplyOptions(
            target: Target(provider: "codex", model: "small", effort: "high", mode: "edit"), auto: false)
        let members = [Target(provider: "claude", model: "large", assignment: "只复核")]
        let sources = [
            SessionReference(sid: "source", kind: "session", title: "同名", jid: "cutoff"),
            SessionReference(sid: "source", kind: "member", title: "同名", jid: "round", itemID: "helper"),
            SessionReference(sid: "source", kind: "change", title: "同名", jid: "round", path: "目录/文件.swift"),
        ]
        let text = "  保留前导空格\n👨‍👩‍👧‍👦 e\u{301}\n最后一个字  "
        store.replyDrafts["other"] = "保留另一会话"
        store.replyOptions["active"] = option
        store.replyMembers["active"] = members
        store.replyRefs["active"] = sources
        store.replyGoals["active"] = ""  // Goal enabled, command still being composed.
        store.replyDrafts["active"] = String(text.dropLast(3))
        store.replyDrafts["active"] = text

        let restored = launch()
        XCTAssertEqual(Array(try XCTUnwrap(restored.replyDrafts["active"]).utf8), Array(text.utf8))
        XCTAssertEqual(restored.replyDrafts["other"], "保留另一会话")
        XCTAssertEqual(restored.replyOptions["active"], option)
        XCTAssertEqual(restored.replyMembers["active"], members)
        XCTAssertEqual(restored.replyRefs["active"], sources)
        XCTAssertEqual(restored.replyGoals["active"], "")
        XCTAssertNil(restored.pending)

        restored.replyDrafts["active"] = nil
        restored.replyRefs["active"] = nil
        restored.replyGoals["active"] = nil
        restored.replyMembers["active"] = nil
        restored.replyOptions["active"] = nil
        let cleared = launch()
        XCTAssertEqual(cleared.replyDrafts, ["other": "保留另一会话"])
        XCTAssertTrue(cleared.replyRefs.isEmpty && cleared.replyGoals.isEmpty)
        XCTAssertTrue(cleared.replyMembers.isEmpty && cleared.replyOptions.isEmpty)
        XCTAssertTrue(peer.sent.isEmpty && peer.detailRequests.isEmpty)
        try cleared.forget()
    }

    @MainActor func testDraftChangingOnlyReferencedRoundSurvivesOldReceiptAcrossLaunches() async throws {
        let domain = "liny.tests.drafts." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        let peer = StorePeer()
        let vault = MemoryVault()
        func launch() -> PhoneStore { PhoneStore(api: peer, vault: vault, preferences: preferences) }
        let store = launch()
        await store.pair(domain)
        peer.liny2 = true
        await store.refresh()
        var sent = request("A")
        sent.sessionRefs = [SessionReference(sid: "B", kind: "reply", title: "原文", jid: "round-1")]
        store.replyDrafts["A"] = sent.prompt
        store.replyRefs["A"] = sent.sessionRefs
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(sent) }

        let revised = [SessionReference(sid: "B", kind: "reply", title: "原文", jid: "round-2")]
        store.replyRefs["A"] = revised
        let restored = launch()
        XCTAssertEqual(restored.pending, sent)
        XCTAssertEqual(restored.replyDrafts["A"], sent.prompt)
        XCTAssertEqual(restored.replyRefs["A"], revised)
        XCTAssertEqual(peer.sent, [sent])

        peer.sendError = nil
        try await restored.send(XCTUnwrap(restored.pending), fromOutbox: true)
        let confirmed = launch()
        XCTAssertNil(confirmed.pending)
        XCTAssertEqual(confirmed.replyDrafts["A"], sent.prompt)
        XCTAssertEqual(confirmed.replyRefs["A"], revised)
        XCTAssertEqual(peer.sent, [sent, sent])
        try confirmed.forget()
    }
}

extension StoreTests {
    @MainActor func testDraftSameProjectNamesRestoreIndependentlyAndNeverCrossPairings() async throws {
        let domain = "liny.tests.drafts." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { preferences.removePersistentDomain(forName: domain) }
        let peer = StorePeer()
        let vault = MemoryVault()
        func launch() -> PhoneStore { PhoneStore(api: peer, vault: vault, preferences: preferences) }
        let store = launch()
        await store.pair(domain)
        peer.projects = [Project(id: "left", name: "同名"), Project(id: "right", name: "同名")]
        peer.providers = ["codex", "claude"].map {
            Provider(
                id: $0, title: $0, available: true, message: "", version: "",
                models: [ModelOption(id: "small", title: "small", efforts: ["high"])], defaultModel: "small")
        }
        peer.liny2 = true
        await store.refresh()
        let catalog = try XCTUnwrap(store.catalog)
        var first = NewTaskDraft(catalog: catalog, projectID: "left")
        first.prompt = "  编辑中的任务\n"
        first.auto = false
        first.chooseTargets([Target(provider: "codex", model: "small", effort: "high", mode: "edit")])
        first.explicitModes.insert("agent:codex")
        first.collaborators = [Target(provider: "claude", assignment: "复核")]
        first.goalCommand = "  make check  "
        first.sessionRefs = [SessionReference(sid: "B", kind: "reply", title: "参考", jid: "job-2")]
        store.saveNewTaskDraft(first)
        var second = NewTaskDraft(catalog: catalog, projectID: "right")
        second.prompt = "另一项目"
        second.chooseTargets([Target(provider: "codex"), Target(provider: "claude")])
        second.flow = .relay
        store.saveNewTaskDraft(second)
        store.replyDrafts["A"] = "不同于新任务的续聊"
        store.replyRefs["A"] = first.sessionRefs

        let restored = launch()
        let left = try XCTUnwrap(restored.newTaskDrafts["left"])
        XCTAssertEqual(left.pid, "left")
        XCTAssertEqual(left.prompt, first.prompt)
        XCTAssertEqual(left.targets, first.targets)
        XCTAssertEqual(left.explicitModes, first.explicitModes)
        XCTAssertEqual(left.auto, first.auto)
        XCTAssertEqual(left.collaborators, first.collaborators)
        XCTAssertEqual(left.goalCommand, first.goalCommand)
        XCTAssertEqual(left.sessionRefs, first.sessionRefs)
        let right = try XCTUnwrap(restored.newTaskDrafts["right"])
        XCTAssertEqual(right.pid, "right")
        XCTAssertEqual(right.prompt, second.prompt)
        XCTAssertEqual(right.flow, .relay)
        XCTAssertEqual(right.targets, second.targets)
        XCTAssertEqual(restored.replyDrafts["A"], "不同于新任务的续聊")
        XCTAssertEqual(restored.replyRefs["A"], first.sessionRefs)
        XCTAssertNil(restored.pending)

        // Keep the same vault, preference domain and project/session IDs. Only the pairing changes.
        try restored.forget()
        await restored.pair(domain + "-replacement")
        await restored.refresh()
        XCTAssertTrue(restored.paired)
        XCTAssertTrue(restored.newTaskDrafts.isEmpty)
        XCTAssertTrue(restored.replyDrafts.isEmpty && restored.replyRefs.isEmpty)
        restored.replyDrafts["A"] = "另一台电脑"
        let replacement = launch()
        XCTAssertEqual(replacement.replyDrafts, ["A": "另一台电脑"])
        XCTAssertTrue(replacement.newTaskDrafts.isEmpty && replacement.replyRefs.isEmpty)

        // A process exit between removing the old credentials and cleaning up the local archive
        // can leave stale preferences behind. Loading a different credential must be sufficient.
        try vault.save(DeviceRecord(token: domain + "-third", pending: nil))
        let third = launch()
        XCTAssertTrue(third.paired)
        XCTAssertTrue(third.replyDrafts.isEmpty && third.newTaskDrafts.isEmpty)
        XCTAssertTrue(peer.sent.isEmpty && peer.detailRequests.isEmpty)
        try third.forget()
    }
}


extension StoreTests {
    // A regular file in place of the draft root deterministically simulates a
    // write failure, without filling the simulator disk or touching a real vault.
    @MainActor func testDraftAnswerMigrationRetriesFailedStorageAndHonorsLaterDeletion() async throws {
        for legacy in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try Data([0]).write(to: root)
            let peer = StorePeer()
            let vault = MemoryVault()
            let item = question("migration")
            peer.questions = [item]
            let domain = "liny.draft." + UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
            defer { preferences.removePersistentDomain(forName: domain) }
            func launch() -> PhoneStore {
                PhoneStore(api: peer, vault: vault, preferences: preferences, draftRoot: root)
            }
            if legacy {
                let reply = try XCTUnwrap(QuestionReply(item, .text("保留 A")))
                try vault.save(DeviceRecord(token: domain, pending: nil, pendingAnswers: [reply]))
            } else {
                let store = launch()
                await store.pair(domain)
                await store.refresh()
                store.questionDrafts[item.key] = "保留 A"
                peer.answerError = LinkFailure.offline
                await expect(.offline) { try await store.answer(item, with: .text("保留 A")) }
            }
            let first = launch()
            let identifier = try XCTUnwrap(vault.load()?.pendingAnswers?.first?.requestID)
            XCTAssertEqual(first.questionDrafts[item.key], "保留 A")
            XCTAssertFalse(first.draftIssue.isEmpty)
            XCTAssertNil(try vault.load()?.pendingDraftRevisions?[identifier])
            XCTAssertEqual(launch().questionDrafts[item.key], "保留 A")
            try FileManager.default.removeItem(at: root)
            first.retryDraftStorage()
            XCTAssertTrue(first.draftIssue.isEmpty)
            XCTAssertNotNil(try vault.load()?.pendingDraftRevisions?[identifier])
            first.questionDrafts[item.key] = nil
            XCTAssertNil(launch().questionDrafts[item.key])
            XCTAssertEqual(try vault.load()?.pendingAnswers?.first?.requestID, identifier)
            try first.forget()
        }
    }

    @MainActor func testDraftUnreadableFileRetainedBeforeReplacingOnlyThatEditor() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let archive = PhoneDraftArchive(token: UUID().uuidString, root: root)
        let id = PhoneDraftID.crew("a/b")
        let first = PhoneDraft(revision: UUID(), edited: Date(), content: .crew("a/b", "原稿"))
        try archive.write(first, at: id)
        let directory = try XCTUnwrap(files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        let unreadable = try XCTUnwrap(files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let damaged = Data([4, 5, 6])
        try damaged.write(to: unreadable)
        let other = PhoneDraft(revision: UUID(), edited: Date(), content: .crew("a:b", "其余草稿"))
        try archive.write(other, at: .crew("a:b"))
        let result = try archive.read()
        XCTAssertTrue(result.damaged)
        XCTAssertEqual(result.values.map(\.revision), [other.revision])
        let replacement = PhoneDraft(revision: UUID(), edited: Date(), content: .crew("a/b", "新稿"))
        try archive.write(replacement, at: id)
        let saved = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let backup = try XCTUnwrap(saved.first { $0.pathExtension == "damaged" })
        XCTAssertEqual(try Data(contentsOf: backup), damaged)
        let reloaded = try archive.read()
        XCTAssertFalse(reloaded.damaged)
        XCTAssertEqual(Set(reloaded.values.map(\.revision)), [other.revision, replacement.revision])
    }

    @MainActor func testDraftRejectingLegacyPendingSubmissionRestoresItsOptionsAcrossRelaunch() async throws {
        for sid in ["", "session"] {
            let peer = StorePeer()
            let vault = MemoryVault()
            let domain = "liny.legacy." + UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
            defer { preferences.removePersistentDomain(forName: domain) }
            func launch() -> PhoneStore { PhoneStore(api: peer, vault: vault, preferences: preferences) }
            let old = Submission(
                pid: "project", sid: sid, prompt: "写完这段", auto: false,
                targets: [Target(provider: "codex", model: "example", mode: "agent")],
                collaborators: [Target(provider: "helper", assignment: "检查")],
                goalCommand: "make check",
                sessionRefs: [SessionReference(sid: "other", kind: "reply", title: "示例", jid: "job")])
            try vault.save(DeviceRecord(token: domain, pending: old))
            let store = launch()
            let rejected = LinkFailure.rejected("该项目已归档")
            peer.sendError = rejected
            await expect(rejected) { try await store.send(old, fromOutbox: true) }
            let restored = launch()
            XCTAssertNil(restored.pending)
            if sid.isEmpty {
                let draft = try XCTUnwrap(restored.newTaskDrafts["project"])
                XCTAssertEqual(draft.prompt, old.prompt)
                XCTAssertEqual(draft.targets, old.targets)
                XCTAssertEqual(draft.collaborators, old.collaborators)
                XCTAssertEqual(draft.sessionRefs, old.sessionRefs)
                XCTAssertEqual(draft.goalCommand, old.goalCommand)
            } else {
                XCTAssertEqual(restored.replyDrafts[sid], old.prompt)
                XCTAssertEqual(restored.replyOptions[sid]?.target, old.targets.first)
                XCTAssertEqual(restored.replyMembers[sid], old.collaborators)
                XCTAssertEqual(restored.replyRefs[sid], old.sessionRefs)
                XCTAssertEqual(restored.replyGoals[sid], old.goalCommand)
            }
            try restored.forget()
        }
    }

    @MainActor func testDraftTaskReceiptRecognizesVersionAcrossRelaunchAndRetyping() async throws {
        for retyped in [false, true] {
            let (store, peer, vault) = await makeStore()
            peer.providers = [
                Provider(id: "example", title: "示例", available: true, message: "", version: "", models: [], defaultModel: nil)
            ]
            await store.refresh()
            var draft = NewTaskDraft(catalog: try XCTUnwrap(store.catalog))
            draft.prompt = "  重复同样内容 👩🏽‍💻\n"
            draft.selection = NSRange(location: 2, length: 2)
            store.saveNewTaskDraft(draft)
            let version = try XCTUnwrap(store.draftRevision(.task(draft.pid)))
            let intent = draft.submission()
            peer.sendError = LinkFailure.offline
            await expect(.offline) { try await store.send(intent, draftRevision: version) }
            let restored = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
            XCTAssertEqual(restored.newTaskDrafts[draft.pid], draft)
            if retyped {
                restored.clearNewTaskDraft(draft.pid)
                restored.saveNewTaskDraft(draft)
                XCTAssertNotEqual(restored.draftRevision(.task(draft.pid)), version)
            } else {
                draft.selection = NSRange(location: 0, length: 0)
                restored.saveNewTaskDraft(draft)
                XCTAssertEqual(restored.draftRevision(.task(draft.pid)), version)
            }
            peer.sendError = nil
            try await restored.send(intent, fromOutbox: true)
            let verified = PhoneStore(api: peer, vault: vault, preferences: store.preferences)
            XCTAssertEqual(verified.newTaskDrafts[draft.pid], retyped ? draft : nil)
            XCTAssertEqual(peer.sent.map(\.requestID), [intent.requestID, intent.requestID])
            try verified.forget()
        }
    }
}

extension StoreTests {
    @MainActor func testColdStartResolvesLostReceiptWithoutPostingOrStealingNavigation() async throws {
        let (phone, peer, vault) = await makeStore()
        let value = request("prior")
        peer.sendError = LinkFailure.offline
        phone.replyDrafts[value.sid] = value.prompt
        await expect(.offline) { try await phone.send(value) }
        phone.replyDrafts[value.sid] = "后续新稿"
        let restored = PhoneStore(api: peer, vault: vault, preferences: phone.preferences)
        restored.path = [.session("another")]
        peer.supportsLookup = true
        peer.lookupResult = ReceiptLookup(
            requestID: value.requestID, found: true, sids: ["prior"], jids: ["original"], hasImages: false)
        await restored.refresh()
        await restored.refresh()
        XCTAssertEqual(peer.sent, [value])
        XCTAssertEqual(peer.lookups, [value.requestID])
        XCTAssertEqual(restored.currentSessionID, "another")
        XCTAssertEqual(restored.replyDrafts[value.sid], "后续新稿")
        XCTAssertEqual(restored.deliveryNotice?.jid, "original")
        XCTAssertNil(restored.pending)
        XCTAssertNil(try vault.load()?.pending)
    }

    @MainActor func testMissingAndWrongReceiptLookupsNeverRetryOrEraseOriginal() async throws {
        let (phone, peer, _) = await makeStore()
        let value = request("job")
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await phone.send(value) }
        await phone.refresh()
        XCTAssertTrue(peer.lookups.isEmpty)
        peer.supportsLookup = true
        peer.lookupResult = ReceiptLookup(requestID: value.requestID, found: false)
        await phone.refresh()
        XCTAssertTrue(phone.missingReceipt)
        await phone.refresh()
        XCTAssertEqual(peer.lookups.count, 1)
        for result in [
            ReceiptLookup(requestID: "other", found: true, sids: ["job"], jids: ["job"], hasImages: false),
            ReceiptLookup(requestID: value.requestID, found: true, sids: ["job"], jids: ["job"], hasImages: true),
            ReceiptLookup(requestID: value.requestID, found: true, sids: ["other"], jids: ["job"], hasImages: false),
        ] {
            peer.lookupResult = result
            await phone.checkReceipt(value)
            XCTAssertEqual(phone.pending, value)
            XCTAssertTrue(phone.recentReceipts.isEmpty)
        }
        XCTAssertEqual(peer.sent, [value])
        peer.lookupResult = ReceiptLookup(
            requestID: value.requestID, found: true, sids: ["job"], jids: ["job"], hasImages: false)
        let gate = ReplyGate()
        peer.lookupGate = gate
        let read = Task { await phone.checkReceipt(value) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await phone.checkReceipt(value)
        try phone.discardPending()
        gate.release()
        await read.value
        XCTAssertTrue(phone.recentReceipts.isEmpty)
        XCTAssertEqual(peer.lookups.count, 5)
        XCTAssertEqual(peer.sent, [value])
        XCTAssertTrue(peer.actions.isEmpty)
    }
}

extension StoreTests {
    @MainActor func testFileActionAcknowledgementWaitsForOriginalWriteback() async throws {
        let (store, peer, _) = await makeStore()
        let requests = TurnFileRequests()
        let candidate = candidateTurn(contender("a"))
        let later = reply("后续对话", id: "later")
        peer.turns = [candidate, later]
        store.path = [.session("a")]
        await store.refresh()
        let gate = ReplyGate()
        defer { gate.release() }
        peer.actionGate = gate
        let device = store.draftSession
        let first = Task { await requests.submit(.apply, turn: candidate, sid: "a", device: device, store: store) }
        await fulfillment(of: [gate.entered], timeout: 2)
        await requests.submit(.apply, turn: candidate, sid: "a", device: device, store: store)
        gate.release()
        await first.value
        XCTAssertEqual(peer.actionJobIDs, [candidate.id])
        XCTAssertEqual(requests.notes[candidate.id]?.message, "电脑已受理，等待合并结果")
        XCTAssertNil(requests.notes[later.id])
        peer.turns = [candidateTurn(contender("a", status: "已合并到本机"), applied: true), later]
        await store.refresh()
        requests.reconcile(try XCTUnwrap(store.conversation).turns)
        XCTAssertTrue(requests.notes.isEmpty)
        XCTAssertEqual(peer.actions, [.apply])
    }

    @MainActor func testFileUndoLostReplyOnlyRefreshesAndOldCandidateNeverSubmits() async throws {
        let (store, peer, _) = await makeStore()
        let requests = TurnFileRequests()
        let original = candidateTurn(contender("a", status: "已合并到本机"), applied: true)
        let updated = candidateTurn(contender("a", check: 2, status: "已合并到本机"), applied: true)
        peer.turns = [updated]
        store.path = [.session("a")]
        await store.refresh()
        let device = store.draftSession
        await requests.submit(.undo, turn: original, sid: "a", device: device, store: store)
        XCTAssertTrue(peer.actions.isEmpty)
        peer.operationError = LinkFailure.offline
        await requests.submit(.undo, turn: updated, sid: "a", device: device, store: store)
        XCTAssertTrue(requests.notes[updated.id]?.message.contains("等待电脑确认") == true)
        peer.turns = [candidateTurn(contender("a", check: 2, status: "已撤回"))]
        await store.refresh()
        requests.reconcile(try XCTUnwrap(store.conversation).turns)
        XCTAssertNil(requests.notes[updated.id])
        XCTAssertEqual(peer.actions, [.undo])
        XCTAssertEqual(peer.actionJobIDs, [updated.id])
    }
}

private final class ShortcutVault: DeviceVault {
    var record: DeviceRecord?
    var locked = true
    private(set) var reads = 0

    func load() throws -> DeviceRecord? {
        reads += 1
        if locked { throw DeviceVaultReadFailure.protectedDataUnavailable }
        return record
    }

    func save(_ record: DeviceRecord?) throws { self.record = record }
}

extension StoreTests {
    @MainActor func testReminderTapRechecksResolvedAndReplacedQuestionsBeforeRouting() async throws {
        let (store, peer, _) = await makeStore()
        let old = question("same", approval: true, detail: "保留样例")
        let changed = question("same", approval: true, detail: "删除样例")
        let next = question("other", approval: true)
        peer.sessions = [old, next].map {
            inboxSession($0.sid, $0.pid, 3, "待批准", reason: "待批准", job: $0.jid, unread: true)
        }
        peer.questions = [old, next]
        await store.refresh()
        let snapshot = InboxDigest(catalog: try XCTUnwrap(store.catalog), questions: store.questions)
        let tap = try XCTUnwrap(snapshot.entries.first { $0.question == old })
        let pairing = store.draftSession

        // The same session still exists. Neither the next item nor a new
        // operation reusing both IDs may be opened by the old control.
        for items in [[next], [changed, next]] {
            peer.questions = items
            await store.refresh()
            store.openInboxChange(tap, pairing: pairing)
            XCTAssertFalse(store.openQuestion(old))
            XCTAssertTrue(store.path.isEmpty)
            XCTAssertNil(store.revealQuestionJob)
            XCTAssertTrue(peer.detailRequests.isEmpty)
        }

        let fresh = InboxDigest(catalog: try XCTUnwrap(store.catalog), questions: store.questions)
        let live = try XCTUnwrap(fresh.entries.first { $0.question == changed })
        store.openInboxChange(live, pairing: pairing)
        store.openInboxChange(live, pairing: pairing)
        XCTAssertEqual(store.path, [.question(changed.key)])
        XCTAssertTrue(store.openQuestion(changed))
        XCTAssertFalse(store.openQuestion(changed))
        XCTAssertEqual(store.path, [.question(changed.key), .session(changed.sid)])
        XCTAssertEqual(store.revealQuestionJob, changed.jid)
        await store.refresh()
        XCTAssertEqual(peer.detailRequests, [changed.sid])
        XCTAssertTrue(peer.replies.isEmpty && peer.actions.isEmpty && peer.sent.isEmpty)

        // A cloned workspace may have identical IDs and approval text.
        try store.forget()
        await store.pair("replacement-fixture")
        await store.refresh()
        store.openInboxChange(live, pairing: pairing)
        XCTAssertTrue(store.path.isEmpty)
        store.openInboxChange(live, pairing: store.draftSession)
        XCTAssertEqual(store.path, [.question(changed.key)])
        XCTAssertEqual(peer.detailRequests, [changed.sid])
    }

    @MainActor func testReminderResolvedDraftRetainsItsExplicitSourceButCannotFollowAReusedSession() async throws {
        let (store, peer, _) = await makeStore()
        let original = question("history")
        peer.sessions = [inboxSession(original.sid, original.pid, 1, "等你回答")]
        peer.questions = [original]
        await store.refresh()
        store.questionDrafts[original.key] = "保留本机原稿"
        peer.questions = []
        await store.refresh()
        XCTAssertFalse(store.openQuestion(original))
        XCTAssertTrue(store.openQuestion(original, recovered: true))
        XCTAssertEqual(store.revealQuestionJob, original.jid)

        store.path = []
        peer.sessions = [inboxSession(original.sid, "different-project", 2, "已完成")]
        await store.refresh()
        XCTAssertFalse(store.openQuestion(original, recovered: true))
        XCTAssertTrue(store.path.isEmpty)
        XCTAssertNil(store.revealQuestionJob)
        XCTAssertEqual(store.questionDrafts[original.key], "保留本机原稿")
        XCTAssertTrue(peer.detailRequests.isEmpty && peer.replies.isEmpty)
    }

    @MainActor func testReminderBackgroundCancellationDiscardsLatePollThenResumesOnce() async {
        let (store, peer, _) = await makeStore()
        let before = question("before")
        let after = question("after")
        peer.liny2 = true
        peer.sessions = [goalSession("demo", "active")]
        peer.questions = [before]
        await store.refresh()

        let gate = ReplyGate()
        peer.stateGate = gate
        peer.sessions = [goalSession("demo", "waiting")]
        peer.questions = [after, after]
        let poll = Task { @MainActor in await store.poll() }
        await fulfillment(of: [gate.entered], timeout: 2)
        poll.cancel() // LinyApp cancels the active poll when the scene deactivates.
        gate.release()
        await poll.value
        XCTAssertEqual(store.questions, [before])
        XCTAssertTrue(store.goalAlerts.isEmpty)

        await store.refresh()
        await store.refresh()
        XCTAssertEqual(store.questions, [after])
        XCTAssertEqual(store.goalAlerts.map(\.sid), ["demo"])
        XCTAssertTrue(store.path.isEmpty)
        XCTAssertTrue(peer.detailRequests.isEmpty && peer.sent.isEmpty && peer.replies.isEmpty)
    }

    @MainActor func testReminderGoalIdentityIncludesSessionAndRejectsStaleBannerCallbacks() async throws {
        let (store, peer, _) = await makeStore()
        peer.liny2 = true
        peer.sessions = [goalSession("A", "active"), goalSession("B", "active")]
        await store.refresh()
        let first = goalSession("A", "waiting")
        var second = goalSession("B", "waiting")
        second.goal = first.goal
        peer.sessions = [first, second]
        await store.refresh()
        await store.refresh()
        XCTAssertEqual(store.goalAlerts.map(\.sid), ["A", "B"])
        let a = try XCTUnwrap(store.goalAlerts.first)
        let b = try XCTUnwrap(store.goalAlerts.last)
        store.dismissGoal(a)
        store.openGoal(a)
        XCTAssertEqual(store.goalAlerts, [b])
        XCTAssertTrue(store.path.isEmpty)

        // An older desktop no longer reports goals. A delayed tap must not
        // move the reader or replay the old event when capability returns.
        peer.liny2 = nil
        await store.refresh()
        XCTAssertTrue(store.goalAlerts.isEmpty)
        store.openGoal(b)
        XCTAssertTrue(store.path.isEmpty)
        peer.liny2 = true
        await store.refresh()
        XCTAssertTrue(store.goalAlerts.isEmpty)
        peer.sessions = [goalSession("B", "blocked", round: 2)]
        await store.refresh()
        let current = try XCTUnwrap(store.goalAlerts.first)
        store.openGoal(current)
        XCTAssertEqual(store.path, [.session("B")])
        store.path = []
        store.openGoal(current)
        XCTAssertTrue(store.path.isEmpty)

        try store.forget()
        await store.pair("clone-fixture")
        peer.sessions = [goalSession("B", "active")]
        await store.refresh()
        peer.sessions = [goalSession("B", "blocked", round: 2)]
        await store.refresh()
        store.dismissGoal(current)
        store.openGoal(current)
        XCTAssertEqual(store.goalAlerts.map(\.sid), ["B"])
        XCTAssertTrue(store.path.isEmpty)
        XCTAssertTrue(peer.detailRequests.isEmpty && peer.actions.isEmpty)
    }

    @MainActor func testReminderColdShortcutWaitsForProtectedDataAndNeverReplaysAnOutbox() async throws {
        for hasRecord in [true, false] {
            let domain = "liny.tests.locked." + UUID().uuidString
            let preferences = try XCTUnwrap(UserDefaults(suiteName: domain))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
            defer {
                preferences.removePersistentDomain(forName: domain)
                try? FileManager.default.removeItem(at: root)
            }
            let peer = StorePeer()
            let vault = ShortcutVault()
            let original = request()
            if hasRecord { vault.record = DeviceRecord(token: domain, pending: original) }
            let router = HomeShortcutRouter()
            XCTAssertTrue(router.accept(HomeShortcut.questions.item))
            let store = PhoneStore(api: peer, vault: vault, preferences: preferences, draftRoot: root)
            XCTAssertTrue(store.awaitingProtectedData)
            XCTAssertFalse(store.paired)
            XCTAssertNil(HomeShortcut.menu(for: store))
            store.retryLockedPairing()
            XCTAssertTrue(store.awaitingProtectedData)
            XCTAssertNil(HomeShortcut.menu(for: store))
            XCTAssertEqual(router.pending, .questions)
            XCTAssertTrue(peer.polledProviders.isEmpty)

            vault.locked = false
            store.retryLockedPairing()
            store.retryLockedPairing()
            XCTAssertEqual(vault.reads, 3)
            XCTAssertFalse(store.awaitingProtectedData)
            XCTAssertTrue(store.issue.isEmpty)
            let menu = try XCTUnwrap(HomeShortcut.menu(for: store))
            router.setPaired(store.paired)
            if hasRecord {
                XCTAssertTrue(menu.contains(.questions))
                XCTAssertEqual(store.pending, original)
                XCTAssertNil(router.take(active: false, paired: true, hasSheet: false, visible: nil))
                XCTAssertEqual(router.take(active: true, paired: true, hasSheet: false, visible: nil), .questions)
                await store.refresh()
                XCTAssertEqual(vault.record?.pending, original)
            } else {
                XCTAssertTrue(menu.isEmpty)
                XCTAssertNil(router.pending)
                await store.pair(domain)
                router.setPaired(store.paired)
            }
            XCTAssertNil(router.take(active: true, paired: true, hasSheet: false, visible: nil))
            XCTAssertTrue(peer.detailRequests.isEmpty && peer.sent.isEmpty && peer.replies.isEmpty)
        }
    }

    @MainActor func testReminderShortcutIgnoresEmbeddedTargetsAndRepeatedDelivery() async {
        let (store, peer, _) = await makeStore()
        let router = HomeShortcutRouter()
        router.setPaired(store.paired)
        let item = UIApplicationShortcutItem(
            type: HomeShortcut.questions.rawValue, localizedTitle: "已处理的问题", localizedSubtitle: nil,
            icon: nil, userInfo: ["sid": "wrong-session" as NSString, "jid": "wrong-job" as NSString])
        XCTAssertTrue(router.accept(item))
        XCTAssertTrue(router.accept(item))
        XCTAssertNil(router.take(active: false, paired: true, hasSheet: false, visible: nil))
        XCTAssertEqual(router.take(active: true, paired: true, hasSheet: false, visible: nil), .questions)
        XCTAssertNil(router.take(active: true, paired: true, hasSheet: false, visible: nil))
        store.path = HomeShortcut.questionPath(from: store.path)
        store.path = HomeShortcut.questionPath(from: store.path)
        peer.questions = []
        await store.refresh()
        XCTAssertEqual(store.path, [.questions(nil)])
        XCTAssertTrue(store.questions.isEmpty)
        XCTAssertNil(store.revealQuestionJob)
        XCTAssertTrue(peer.detailRequests.isEmpty && peer.replies.isEmpty && peer.actions.isEmpty && peer.sent.isEmpty)
    }
}

extension StoreTests {
    @MainActor func testOfflineDraftColdEditAndWarmReconnectKeepOriginalReceiptAndLastSelection() async throws {
        for reply in [false, true] {
            let domain = "liny.tests.offline." + UUID().uuidString
            let prefs = try XCTUnwrap(UserDefaults(suiteName: domain))
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
            defer {
                prefs.removePersistentDomain(forName: domain)
                try? FileManager.default.removeItem(at: root)
            }
            let peer = StorePeer()
            let vault = MemoryVault()
            func launch() -> PhoneStore { PhoneStore(api: peer, vault: vault, preferences: prefs, draftRoot: root) }
            let left = "left-12345678", right = "right-12345678", sid = "thread"
            peer.projects = [Project(id: left, name: "样册"), Project(id: right, name: "样册")]
            peer.sessions = [inboxSession(sid, "scratch", 1, "已完成", unread: true)]
            peer.providers = [
                Provider(id: "codex", title: "合成模型", available: true, message: "", version: "",
                    models: [], defaultModel: nil)
            ]
            let initial = launch()
            await initial.pair(domain)
            if reply { initial.path = [.session(sid)] }
            await initial.refresh()
            let catalog = try XCTUnwrap(initial.catalog)
            let id: PhoneDraftID = reply ? .reply(sid) : .task(left)
            var task = NewTaskDraft(catalog: catalog, projectID: left)
            task.prompt = "最初版本"
            let intent = reply ? request(sid) : task.submission()
            let selection = NSRange(location: 1, length: 2)
            if reply {
                initial.replyDrafts[sid] = intent.prompt
                initial.replySelections[sid] = selection
            } else {
                task.selection = selection
                initial.saveNewTaskDraft(task)
            }
            let prior = try XCTUnwrap(initial.draftRevision(id))
            let target = initial.optionsForReply(sid)
            if reply { XCTAssertNotNil(target) }
            peer.sendError = LinkFailure.offline
            await expect(.offline) { try await initial.send(intent, draftRevision: prior) }
            let envelope = try XCTUnwrap(try vault.load())
            let reads = peer.detailRequests
            peer.stateError = LinkFailure.offline
            let cold = launch()
            XCTAssertNil(cold.catalog)
            let draft = try XCTUnwrap(cold.localDrafts.first)
            let route = OfflineDraftRoute(draft, pairing: cold.draftSession)
            XCTAssertEqual(route.id, id)
            XCTAssertEqual(route.origin?.project, catalog.projectLabel(reply ? "scratch" : left))
            XCTAssertEqual(route.origin?.thread, reply ? sid : nil)
            XCTAssertTrue(cold.awaitingDraftReceipt(id))
            await cold.refresh()
            XCTAssertFalse(cold.issue.isEmpty)
            XCTAssertNil(cold.lastUpdate)
            XCTAssertFalse(route.canResume(in: cold))
            let edited = "👩🏽‍💻保留这一段\n最后一字"
            let caret = (edited as NSString).range(of: "这一段")
            if reply {
                XCTAssertEqual(cold.replySelections[sid], selection)
                let defaults = cold.optionsForReply(sid)
                cold.editOfflineReply(.text(""), sid: sid, pairing: route.pairing, origin: route.origin, defaults: defaults)
                XCTAssertNil(cold.draftRevision(id))
                var images = PhoneImageDraft()
                images.pendingImport = UUID()
                cold.editOfflineReply(
                    .images(images), sid: sid, pairing: route.pairing, origin: route.origin, defaults: defaults)
                cold.editOfflineReply(
                    .text(edited), sid: sid, pairing: route.pairing, origin: route.origin, defaults: nil)
                cold.editOfflineReply(
                    .images(PhoneImageDraft()), sid: sid, pairing: route.pairing, origin: route.origin, defaults: nil)
                cold.replySelections[sid] = caret
            } else {
                var saved = try XCTUnwrap(cold.newTaskDrafts[left])
                XCTAssertEqual(saved.selection, selection)
                saved.prompt = ""
                cold.saveNewTaskDraft(saved, origin: route.origin)
                XCTAssertNil(cold.draftRevision(id))
                saved.prompt = edited
                saved.selection = caret
                cold.saveNewTaskDraft(saved, origin: route.origin)
            }
            let revised = try XCTUnwrap(cold.draftRevision(id))
            XCTAssertNotEqual(revised, prior)
            XCTAssertEqual(try vault.load(), envelope)
            XCTAssertEqual(cold.pending, intent)
            XCTAssertFalse(cold.awaitingDraftReceipt(id))
            XCTAssertEqual(peer.sent, [intent])
            XCTAssertTrue(peer.lookups.isEmpty)
            let restarted = launch()
            XCTAssertEqual(restarted.localDrafts.first?.origin, route.origin)
            XCTAssertEqual(restarted.draftRevision(id), revised)

            peer.stateError = nil
            peer.supportsLookup = true
            peer.lookupResult = ReceiptLookup(
                requestID: intent.requestID, found: true, sids: [sid], jids: ["job"], hasImages: false)
            await restarted.refresh()
            let live = OfflineDraftRoute(try XCTUnwrap(restarted.localDrafts.first), pairing: restarted.draftSession)
            XCTAssertTrue(live.canResume(in: restarted))
            let synced = try XCTUnwrap(restarted.lastUpdate)
            peer.stateError = LinkFailure.offline
            await restarted.refresh()
            XCTAssertFalse(live.canResume(in: restarted))
            XCTAssertEqual(restarted.lastUpdate, synced)
            peer.stateError = nil
            await restarted.refresh()
            XCTAssertTrue(live.canResume(in: restarted))
            XCTAssertEqual(restarted.draftRevision(id), revised)
            XCTAssertEqual(restarted.optionsForReply(sid), target)
            XCTAssertEqual(reply ? restarted.replyDrafts[sid] : restarted.newTaskDrafts[left]?.prompt, edited)
            XCTAssertEqual(reply ? restarted.replySelections[sid] : restarted.newTaskDrafts[left]?.selection, caret)
            XCTAssertNil(restarted.pending)
            XCTAssertEqual(peer.lookups, [intent.requestID])
            XCTAssertEqual(peer.sent, [intent])
            XCTAssertEqual(peer.detailRequests, reads)
            XCTAssertTrue(restarted.path.isEmpty)
            XCTAssertTrue(peer.actions.isEmpty && peer.replies.isEmpty)
        }
    }

    @MainActor func testOfflineDraftRouteRefusesReusedThreadAndPreviousPairingCallbacks() async throws {
        let (store, peer, _) = await makeStore()
        peer.projects = [Project(id: "a", name: "同名"), Project(id: "b", name: "同名")]
        peer.sessions = [inboxSession("same", "a", 1, "已完成")]
        await store.refresh()
        store.replyDrafts["same"] = "原项目内容"
        let route = OfflineDraftRoute(try XCTUnwrap(store.localDrafts.first), pairing: store.draftSession)
        XCTAssertEqual(route.origin?.thread, "核对样例")
        XCTAssertTrue(route.canResume(in: store))
        peer.sessions = [inboxSession("same", "b", 2, "已完成")]
        await store.refresh()
        XCTAssertFalse(route.canResume(in: store))
        peer.sessions = []
        await store.refresh()
        XCTAssertFalse(route.canResume(in: store))
        try store.forget()
        await store.pair("second-" + UUID().uuidString)
        peer.sessions = [inboxSession("same", "a", 3, "已完成")]
        await store.refresh()
        store.replyDrafts["same"] = "新电脑内容"
        store.editOfflineReply(
            .text("旧键盘回调"), sid: "same", pairing: route.pairing, origin: route.origin, defaults: nil)
        XCTAssertEqual(store.replyDrafts["same"], "新电脑内容")
        XCTAssertFalse(route.canResume(in: store))
        XCTAssertTrue(peer.sent.isEmpty && peer.detailRequests.isEmpty)
        try store.forget()
    }

    @MainActor func testOfflineDraftRepeatedPageChangesReleasePriorTimeline() async throws {
        let (store, peer, _) = await makeStore()
        peer.turnsTag = String(repeating: "c", count: 32)
        peer.turns = [reply("合成回复", id: "step")]
        let path = (0..<16).map { $0.isMultiple(of: 2) ? "left" : "right" }
        for sid in path {
            store.path = [.session(sid)]
            await store.refresh()
            store.replyDrafts[sid] = "续写 " + sid
            weak var previous = store.conversation?.timeline
            XCTAssertNotNil(previous)
            store.path = []
            XCTAssertNil(previous, "上一页的增量记录或草稿仍持有会话")
            XCTAssertNil(store.conversation)
        }
        XCTAssertEqual(peer.detailRequests, path)
        XCTAssertEqual(store.localDrafts.count, 2)
        XCTAssertTrue(peer.sent.isEmpty)
        try store.forget()
    }
}


extension StoreTests {
    @MainActor func testDiffDraftUsesEarlierTargetAndKeepsAnExplicitChoice() async throws {
        let (store, peer, _) = await makeStore()
        let sid = "mixed"
        let author = Target(provider: "claude", model: "test-author", effort: "high", mode: "edit")
        let turn = Turn(
            id: "earlier", prompt: "改动", answer: "", provider: author.provider, botName: "", model: "展示名",
            status: "待合并", running: false, canCancel: false, canApply: true, canUndo: false,
            error: "", activity: "", files: [FileChange(path: "乙/同名.swift", plus: 1, minus: 1)],
            phase: "done", localOp: nil, groupID: nil, assignment: nil, reviewTarget: author)
        peer.turns = [try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(turn)), reply("其他人", id: "later")]
        store.path = [.session(sid)]
        await store.refresh()
        let session = try XCTUnwrap(store.conversation?.session)
        XCTAssertNotEqual(author.provider, session.provider)
        let source = try XCTUnwrap(store.conversation?.turns.first?.reviewTarget)
        let patch = DiffQuote(patch: "@@ -9 +9 @@\n-旧\n+新  \n")
        let text = try XCTUnwrap(patch.draft(
            rows: [1, 2], projectID: session.pid, sessionID: sid, turnID: turn.id, path: turn.files[0].path))
        store.appendDraft(text, sid: sid, reviewTarget: source)
        XCTAssertEqual(store.replySelections[sid], NSRange(location: text.utf16.count, length: 0))
        XCTAssertTrue(peer.sent.isEmpty)
        await store.refresh()
        let settings = try XCTUnwrap(store.optionsForReply(sid))
        XCTAssertEqual(settings.target, author)
        let plan = ReplyPlan(session: session, selection: settings.target, auto: settings.auto,
                             catalog: try XCTUnwrap(store.catalog))
        store.replyDrafts[sid] = text + "保留"
        try await store.send(plan.submission(prompt: try XCTUnwrap(store.replyDrafts[sid])))
        XCTAssertEqual(peer.sent.map(\.targets), [[author]])
        XCTAssertEqual(peer.sent.first?.prompt, text + "保留")
        store.clearReplyDraft(sid)
        store.replyOptions[sid] = ReplyOptions(target: session.target, auto: session.auto)
        store.appendDraft(text, sid: sid, reviewTarget: source)
        XCTAssertEqual(store.optionsForReply(sid)?.target, session.target)
    }
}

extension StoreTests {
    @MainActor func testInboxLoadingFailureAndConfirmedEmptyListStayDistinct() async throws {
        let (store, peer, _) = await makeStore()
        let gate = ReplyGate()
        peer.stateGate = gate
        peer.stateError = LinkFailure.offline
        let request = Task { await store.refresh() }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertNil(store.catalog)
        XCTAssertTrue(store.issue.isEmpty)
        XCTAssertNil(store.lastUpdate)
        gate.release()
        await request.value

        XCTAssertTrue(store.paired)
        XCTAssertNil(store.catalog)
        XCTAssertFalse(store.issue.isEmpty)
        XCTAssertNil(store.lastUpdate)
        peer.stateError = nil
        peer.questions = []
        await store.refresh()
        let catalog = try XCTUnwrap(store.catalog)
        XCTAssertTrue(catalog.projects.isEmpty && catalog.sessions.isEmpty)
        XCTAssertEqual(catalog.questions, [])
        XCTAssertTrue(store.issue.isEmpty)
        let stamp = try XCTUnwrap(store.lastUpdate)

        peer.stateError = LinkFailure.offline
        await store.refresh()
        XCTAssertEqual(store.catalog, catalog)
        XCTAssertEqual(store.lastUpdate, stamp)
        XCTAssertFalse(store.issue.isEmpty)
        XCTAssertTrue(peer.sent.isEmpty && peer.replies.isEmpty && peer.detailRequests.isEmpty)
    }
}

extension StoreTests {
    @MainActor func testWarmReturnRechecksMissingReceiptOnceWithoutPostingOrOpeningAThread() async throws {
        let (store, peer, vault) = await makeStore()
        let intent = request("prior")
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(intent) }
        peer.supportsLookup = true
        peer.lookupResult = ReceiptLookup(requestID: intent.requestID, found: false)
        await store.refresh()
        await store.refresh()
        XCTAssertTrue(store.missingReceipt)
        XCTAssertEqual(peer.lookups, [intent.requestID])

        store.prepareReceiptCheckOnReturn()
        XCTAssertEqual(peer.lookups.count, 1)
        peer.lookupResult = ReceiptLookup(
            requestID: intent.requestID, found: true, sids: ["prior"], jids: ["original"], hasImages: false)
        let recovered = expectation(description: "回前台首次同步完成核对")
        let observation = store.$deliveryNotice.compactMap { $0 }.prefix(1).sink { _ in recovered.fulfill() }
        let poll = Task { await store.poll() }
        await fulfillment(of: [recovered], timeout: 2)
        poll.cancel()
        await poll.value
        observation.cancel()
        XCTAssertEqual(peer.lookups, [intent.requestID, intent.requestID])
        XCTAssertEqual(store.deliveryNotice?.jid, "original")
        XCTAssertNil(try vault.load()?.pending)
        XCTAssertEqual(peer.sent, [intent])
        XCTAssertTrue(store.path.isEmpty && peer.detailRequests.isEmpty)
    }

    @MainActor func testReconnectPublishesFreshInboxBeforeBlockedReceiptAndRespectsBackoff() async throws {
        let (store, peer, vault) = await makeStore()
        let intent = request("prior")
        peer.sendError = LinkFailure.offline
        await expect(.offline) { try await store.send(intent) }
        peer.supportsLookup = true
        peer.lookupResult = ReceiptLookup(requestID: intent.requestID, found: false)
        await store.refresh()
        let previous = store.lastUpdate
        peer.stateError = LinkFailure.offline
        await store.refresh()
        XCTAssertEqual(store.lastUpdate, previous)
        XCTAssertFalse(store.issue.isEmpty)
        XCTAssertEqual(peer.lookups, [intent.requestID])

        let gate = ReplyGate()
        peer.lookupGate = gate
        peer.stateError = nil
        let next = question("next")
        peer.questions = [next]
        let refresh = Task { await store.refresh() }
        await fulfillment(of: [gate.entered], timeout: 2)
        XCTAssertEqual(store.addressSync, .current)
        XCTAssertTrue(store.issue.isEmpty)
        XCTAssertEqual(store.questions, [next])
        XCTAssertTrue(store.checkingReceipt)
        store.questionDrafts[next.key] = "未发的新回复"
        gate.release()
        await refresh.value
        await store.refresh()
        XCTAssertEqual(peer.lookups, [intent.requestID, intent.requestID])
        XCTAssertEqual(peer.sent, [intent])
        XCTAssertEqual(try vault.load()?.pending, intent)
        XCTAssertEqual(store.questionDrafts[next.key], "未发的新回复")
        XCTAssertTrue(peer.replies.isEmpty && peer.detailRequests.isEmpty)
    }
}

extension StoreTests {
    @MainActor func testComputerDirectoryPreservesLegacyPairingAndRoutesRepeatedIDs() async throws {
        let domain = "liny.tests.fleet." + UUID().uuidString
        let settings = UserDefaults(suiteName: domain)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            try? FileManager.default.removeItem(at: root)
            settings.removePersistentDomain(forName: domain)
            settings.removePersistentDomain(forName: domain + ".second")
        }
        let a = StorePeer(), b = StorePeer()
        let first = MemoryVault(), second = MemoryVault()
        try first.save(DeviceRecord(token: "legacy", pending: nil))
        let create: (String) -> PhoneStore = { id in
            PhoneStore(api: id.isEmpty ? a : b, vault: id.isEmpty ? first : second,
                       preferences: id.isEmpty ? settings : UserDefaults(suiteName: domain + ".second")!, draftRoot: root)
        }
        let fleet = ComputerDirectory(settings: settings, create: create)
        let original = fleet.current
        XCTAssertTrue(original.store.paired)
        let added = fleet.slotForPairing()
        await added.store.pair("other")
        let shared = Session(id: "s", pid: "p", title: "同名任务", updated: 1, provider: "codex",
                             model: "", effort: "", mode: "ask", auto: false, botID: "",
                             status: "已完成", running: false, unread: true, groupID: nil)
        for peer in [a, b] {
            peer.projects = [Project(id: "p", name: "同名项目")]
            peer.sessions = [shared]
        }
        for (peer, account) in [(a, "a-default"), (b, "b-default")] {
            peer.providers = [
                Provider(accounts: [AccountChoice(id: account, title: "默认"),
                                    AccountChoice(id: "work", title: "工作")], defaultAccount: account,
                         id: "codex", title: "Codex", available: true, message: "", version: "", models: [], defaultModel: nil)
            ]
        }
        await original.store.refresh()
        await added.store.refresh()
        XCTAssertEqual(shared.target.withCodexSpeed(in: original.store.catalog).codexAccount, "a-default")
        XCTAssertEqual(shared.target.withCodexSpeed(in: added.store.catalog).codexAccount, "b-default")
        let combined = fleet.hosts.flatMap { ComputerTask.rows($0) }
        XCTAssertEqual(Set(combined.map(\.id)).count, 2)
        XCTAssertTrue(combined.allSatisfy { $0.session.unread })
        XCTAssertTrue(a.detailRequests.isEmpty && b.detailRequests.isEmpty)
        original.store.replyDrafts["s"] = "第一台"
        added.store.replyDrafts["s"] = "第二台"
        a.stateError = LinkFailure.offline
        await original.store.refresh()
        XCTAssertEqual(original.store.addressSync, .interrupted)
        fleet.select(added, session: shared)
        await fleet.current.store.refresh()
        XCTAssertEqual(b.detailRequests, ["s"])
        XCTAssertTrue(a.detailRequests.isEmpty)
        var sending = request("s")
        sending.targets[0].codexAccount = "work"
        b.sendError = LinkFailure.offline
        await expect(.offline) { try await fleet.current.store.send(sending) }
        XCTAssertTrue(a.sent.isEmpty)
        XCTAssertEqual(b.sent, [sending])
        fleet.rename(added, "第二台电脑")
        let restored = ComputerDirectory(settings: settings, create: create)
        XCTAssertEqual(restored.name(restored.current), "第二台电脑")
        XCTAssertEqual(restored.current.store.pending?.requestID, sending.requestID)
        XCTAssertEqual(restored.current.store.pending?.targets.first?.codexAccount, "work")
        restored.select(restored.hosts[0])
        XCTAssertNil(restored.current.store.pending)
        XCTAssertEqual(restored.current.store.replyDrafts["s"], "第一台")
        XCTAssertEqual(try first.load()?.token, "legacy")
    }
}

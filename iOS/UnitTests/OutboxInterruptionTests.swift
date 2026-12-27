import XCTest

@testable import Liny

// Stop at a specific durability boundary, without sleeping or starting a network service.
// A new PhoneStore gets only the encoded device record and the simulated Mac's own ledger.
private enum SendInterruption: Error, Equatable {
    case afterSave, afterAcceptance, beforeReceiptCommit, afterReceiptCommit
}

private final class InterruptionVault: DeviceVault {
    var interrupt: SendInterruption?
    private(set) var reached: SendInterruption?
    private var bytes: Data?

    func load() throws -> DeviceRecord? {
        try bytes.map { try JSONDecoder().decode(DeviceRecord.self, from: $0) }
    }

    func save(_ record: DeviceRecord?) throws {
        let previous = try load()
        let clearing = previous?.pending != nil && record?.pending == nil
        if clearing, interrupt == .beforeReceiptCommit {
            reached = .beforeReceiptCommit
            throw SendInterruption.beforeReceiptCommit
        }
        bytes = try record.map { try JSONEncoder().encode($0) }
        if record?.pending != nil, interrupt == .afterSave { throw SendInterruption.afterSave }
        if clearing, interrupt == .afterReceiptCommit {
            reached = .afterReceiptCommit
            throw SendInterruption.afterReceiptCommit
        }
    }
}

@MainActor private final class ReceiptLedgerPeer: PhoneAPI {
    let vault = InterruptionVault()
    private(set) var requests: [Submission] = []
    private(set) var jobs: [Submission] = []
    private(set) var replies: [Receipt] = []
    private var receipts: [String: Receipt] = [:]

    func pair(_ raw: String) async throws -> String { "test-device-" + raw }

    func state(_ token: String) async throws -> Catalog {
        Catalog(
            projects: [Project(id: "sample", name: "排版样例")], sessions: [], providers: [], bots: [],
            selected: "", revision: 1)
    }

    func send(_ token: String, value: Submission) async throws -> Receipt {
        requests.append(value)
        let saved = try XCTUnwrap(try vault.load())
        XCTAssertEqual(saved.token, token)
        XCTAssertEqual(saved.pending, value, "发出前必须已经保存同一编号、内容和目标")
        // Same lookup key as PhoneLink.phoneSend. Count network attempts and created jobs separately.
        let key = token + "/" + value.requestID
        if receipts[key] == nil {
            jobs.append(value)
            receipts[key] = Receipt(sids: ["thread-\(jobs.count)"], jids: ["job-\(jobs.count)"])
        }
        if vault.interrupt == .afterAcceptance { throw SendInterruption.afterAcceptance }
        let receipt = try XCTUnwrap(receipts[key])
        replies.append(receipt)
        return receipt
    }

    func session(_ token: String, id: String) async throws -> Conversation { throw LinkFailure.invalidReply }
    func sources(_ token: String, id: String) async throws -> Conversation { throw LinkFailure.invalidReply }
    func diff(_ token: String, id: String, path: String) async throws -> String { throw LinkFailure.invalidReply }
    func act(_ token: String, action: TurnAction, id: String) async throws { throw LinkFailure.invalidReply }
    func answer(_ token: String, value: QuestionReply) async throws { throw LinkFailure.invalidReply }
    func revoke(_ token: String) async throws { throw LinkFailure.invalidReply }
}

final class OutboxInterruptionTests: XCTestCase {
    @MainActor func testInterruptedAfterSaveBeforeTransmission() async throws {
        try await exercise(.afterSave)
    }

    @MainActor func testInterruptedAfterMacAcceptedBeforeReply() async throws {
        try await exercise(.afterAcceptance)
    }

    @MainActor func testInterruptedAfterReplyBeforeLocalCommit() async throws {
        try await exercise(.beforeReceiptCommit)
    }

    @MainActor func testInterruptedImmediatelyAfterLocalCommit() async throws {
        try await exercise(.afterReceiptCommit)
    }

    private func request() -> Submission {
        Submission(
            pid: "sample", sid: "", prompt: "复核第 3 行的中文换行 📐", auto: false,
            targets: [Target(provider: "fixture", model: "paper", mode: "ask")])
    }

    @MainActor private func exercise(_ point: SendInterruption) async throws {
        let suite = "liny.tests.outbox." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let peer = ReceiptLedgerPeer()
        let original = request()
        let receipt = Receipt(sids: ["thread-1"], jids: ["job-1"])
        do {
            let first = PhoneStore(api: peer, vault: peer.vault, preferences: preferences)
            await first.pair(suite)
            XCTAssertTrue(first.paired)
            peer.vault.interrupt = point
            do {
                try await first.send(original)
                // An accepted job survives a local commit failure in memory,
                // with an explicit save notice instead of an enabled send button.
                XCTAssertEqual(peer.vault.reached, point)
                XCTAssertNotNil(first.recentReceipts.first)
                XCTAssertFalse(first.receiptSaveIssue.isEmpty)
                XCTAssertNil(first.pending)
            } catch let interruption as SendInterruption {
                XCTAssertEqual(interruption, point)
            }
        }
        peer.vault.interrupt = nil
        let sent = point != .afterSave
        let received = point == .beforeReceiptCommit || point == .afterReceiptCommit
        let committed = point == .afterReceiptCommit
        XCTAssertEqual(peer.requests, sent ? [original] : [])
        XCTAssertEqual(peer.jobs, sent ? [original] : [])
        XCTAssertEqual(peer.replies, received ? [receipt] : [])
        XCTAssertEqual(try peer.vault.load()?.pending, committed ? nil : original)

        let reopened = PhoneStore(api: peer, vault: peer.vault, preferences: preferences)
        XCTAssertTrue(reopened.paired)
        XCTAssertFalse(reopened.sending)
        await reopened.refresh()
        XCTAssertEqual(peer.requests, sent ? [original] : [], "重开和刷新不能自动补发")
        XCTAssertEqual(reopened.pending, committed ? nil : original)
        if !committed {
            let retry = try XCTUnwrap(reopened.pending)
            try await reopened.send(retry, fromOutbox: true)
            XCTAssertNil(reopened.currentSessionID, "checking from home must not steal the reader")
            let accepted = try XCTUnwrap(reopened.deliveryNotice)
            XCTAssertEqual(accepted.requestID, original.requestID)
            reopened.openReceipt(accepted)
            XCTAssertEqual(reopened.currentSessionID, "thread-1")
            XCTAssertEqual(reopened.revealQuestionJob, "job-1")
        }
        XCTAssertNil(reopened.pending)
        XCTAssertNil(try peer.vault.load()?.pending)
        XCTAssertEqual(peer.jobs, [original])
        XCTAssertEqual(peer.replies, point == .beforeReceiptCommit ? [receipt, receipt] : [receipt])

        // A delayed tap on the old button cannot send again, even after a second restart.
        let clean = PhoneStore(api: peer, vault: peer.vault, preferences: preferences)
        XCTAssertNil(clean.pending)
        try await clean.send(original, fromOutbox: true)
        let attempts = sent && !committed ? [original, original] : [original]
        XCTAssertEqual(peer.requests, attempts)
        // A fresh tap from the composer with identical text must start a second job.
        let next = request()
        XCTAssertNotEqual(next.requestID, original.requestID)
        try await clean.send(next)
        XCTAssertEqual(peer.requests, attempts + [next])
        XCTAssertEqual(peer.jobs, [original, next])
        XCTAssertEqual(clean.currentSessionID, "thread-2")
        XCTAssertNil(try peer.vault.load()?.pending)
    }
}

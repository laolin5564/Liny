import CryptoKit
import Foundation
import XCTest

@testable import Liny

private final class RecoveryVault: DeviceVault {
    var record: DeviceRecord?
    var rejectWrites = false

    func load() throws -> DeviceRecord? { record }

    func save(_ record: DeviceRecord?) throws {
        if rejectWrites { throw LinkFailure.storage }
        self.record = record
    }
}

@MainActor private final class RecoveryGate {
    let entered = XCTestExpectation(description: "旧请求已发出")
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

// Exercise the shipping LinkClient and PhoneStore together. Only the HTTP exchange
// and the device vault are in memory. A request to /pair or any write is a failure.
@MainActor private final class RecoveryPeer {
    enum Route {
        case online, network(URLError.Code), http(Int), proxyLogin
    }

    private struct Call: Decodable { let method, path: String }
    private struct Reply<T: Encodable>: Encodable {
        let status = 200
        let body: T
    }
    private struct Detail: Encodable {
        let session: Session
        let turns: [Turn]?
        let turnsTag: String
        var turnsUnchanged: Bool?
    }

    let vault = RecoveryVault()
    let first = "https://first.example.test"
    let second = "https://second.example.test"
    private let bytes = Data(repeating: 17, count: 32)
    private let preferences: UserDefaults
    var route: Route = .online
    var revision = 9
    var staleHints = false
    var holdNext: RecoveryGate?
    private(set) var paths = [String]()
    private(set) var hosts = [String]()

    init(_ test: XCTestCase, direct: Bool = false) throws {
        let suite = "liny.tests.recovery." + UUID().uuidString
        preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        test.addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let question = PhoneQuestion(
            id: "format", jid: "job", sid: "thread", pid: "p", title: "格式", detail: "", member: "示例",
            project: "样例", groupID: nil, kind: "clarification", choices: nil, acceptsText: true)
        let task = Submission(
            pid: "p", sid: "thread", prompt: "检查示例", auto: false, targets: [Target(provider: "fake", mode: "ask")])
        vault.record = DeviceRecord(
            token: String(bytes.base64EncodedString().dropLast()), pending: task,
            pendingAnswers: [try XCTUnwrap(QuestionReply(question, .text("纯文本")))],
            address: direct ? "liny://studio.example.test:23123" : first)
    }

    func open(draftRoot: URL? = nil) -> PhoneStore {
        let client = LinkClient(exchange: { [self] request in try await exchange(request) })
        return PhoneStore(api: client, vault: vault, preferences: preferences, draftRoot: draftRoot)
    }

    private func exchange(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let gate = holdNext
        holdNext = nil
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.path, "/link/request")
        XCTAssertNil(url.fragment)
        let envelope = try JSONDecoder().decode(Envelope.self, from: XCTUnwrap(request.httpBody))
        let key = SymmetricKey(data: bytes)
        let packet = envelope.packet.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - packet.utf8.count % 4) % 4)
        let box = try AES.GCM.SealedBox(combined: XCTUnwrap(Data(base64Encoded: packet + padding)))
        let context = "\(envelope.channel)|\(envelope.id)"
        let data = try AES.GCM.open(box, using: key, authenticating: Data("minicode1|in|\(context)".utf8))
        let call = try JSONDecoder().decode(Call.self, from: data)
        XCTAssertEqual(call.method, "GET", "恢复连接时不可自动发送任务或答复")
        paths.append(call.path)
        hosts.append(try XCTUnwrap(url.host))

        // Snapshot the response before suspending so a newer request can finish first.
        let result = route
        let body = try response(for: call.path)
        await gate?.wait()
        let status: Int
        let payload: Data
        switch result {
        case .network(let error):
            throw URLError(error)
        case .http(let code):
            status = code
            payload = code == 401
                ? Data(#"{"error":"配对已失效，请在电脑上重新扫码。"}"#.utf8)
                : Data(#"{"error":"电脑未响应，正在重新连接。"}"#.utf8)
        case .proxyLogin:
            status = 401
            payload = Data("<html>Login required</html>".utf8)
        case .online:
            status = 200
            let output = try AES.GCM.seal(body, using: key, authenticating: Data("minicode1|out|\(context)".utf8))
            let encoded = try XCTUnwrap(output.combined).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            payload = try JSONEncoder().encode(Envelope(id: envelope.id, channel: envelope.channel, packet: encoded))
        }
        let headers = ["Content-Type": payload.first == 60 ? "text/html" : "application/json"]
        let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
        return (payload, try XCTUnwrap(http))
    }

    private func response(for path: String) throws -> Data {
        let tag = String(repeating: String(revision), count: 32)
        let session = Session(
            id: "thread", pid: "p", title: "样例", updated: Double(revision), provider: "fake", model: "",
            effort: "", mode: "ask", auto: false, botID: "", status: "已完成", running: false, unread: false,
            groupID: nil)
        if path.hasPrefix("/session?") {
            if staleHints && path.contains("knownTurns=") {
                let stale = Detail(session: session, turns: nil, turnsTag: tag, turnsUnchanged: true)
                return try JSONEncoder().encode(Reply(body: stale))
            }
            let turn = Turn(
                id: "same", prompt: "合成任务", answer: "回复\(revision)", provider: "fake", botName: "", model: "",
                status: "已完成", running: false, canCancel: false, canApply: false, canUndo: false, error: "",
                activity: "", files: [], phase: nil, localOp: nil, groupID: nil, assignment: nil)
            return try JSONEncoder().encode(Reply(body: Detail(session: session, turns: [turn], turnsTag: tag)))
        }
        let catalog = Catalog(
            projects: [Project(id: "p", name: "样例")], sessions: [session], providers: [], bots: [],
            selected: "thread", revision: revision, providersTag: tag,
            providersUnchanged: staleHints && path.contains("knownProviders=") ? true : nil)
        return try JSONEncoder().encode(Reply(body: catalog))
    }
}

final class LinkRecoveryTests: XCTestCase {
    @MainActor func testWiFiLossCellularGapThenReconnectPreservesReadingAndOutboxes() async throws {
        let peer = try RecoveryPeer(self)
        let original = try XCTUnwrap(peer.vault.record)
        let store = peer.open()
        store.path = [.project("p"), .session("thread")]
        await store.refresh()
        let lastSync = try XCTUnwrap(store.lastUpdate)
        XCTAssertEqual(store.conversation?.turns.last?.answer, "回复9")
        store.replyDrafts["thread"] = "电梯里继续写"

        for route in [RecoveryPeer.Route.network(.networkConnectionLost), .network(.notConnectedToInternet),
                      .network(.dataNotAllowed), .http(503), .http(504)] {
            peer.route = route
            await store.refresh()
            XCTAssertTrue(store.paired)
            XCTAssertFalse(store.issue.isEmpty)
            XCTAssertEqual(store.lastUpdate, lastSync)
            XCTAssertEqual(store.catalog?.revision, 9)
            XCTAssertEqual(store.conversation?.turns.last?.answer, "回复9")
            XCTAssertEqual(store.pending, original.pending)
            XCTAssertEqual(peer.vault.record, original)
        }

        peer.revision = 1
        peer.route = .online
        await store.refresh()
        XCTAssertEqual(Array(peer.paths.suffix(2)), ["/session?id=thread&details=1", "/state"])
        XCTAssertEqual(store.catalog?.revision, 1)
        XCTAssertEqual(store.conversation?.turns.last?.answer, "回复1")
        XCTAssertEqual(store.currentSessionID, "thread")
        XCTAssertEqual(store.replyDrafts["thread"], "电梯里继续写")
        XCTAssertTrue(store.issue.isEmpty)
        XCTAssertEqual(peer.vault.record, original)
    }

    @MainActor func testRestartedDesktopWithStaleHintsRecoversBothSnapshots() async throws {
        let peer = try RecoveryPeer(self)
        let store = peer.open()
        store.openSession("thread")
        await store.refresh()
        let baseline = peer.paths.count
        peer.revision = 1
        peer.staleHints = true
        await store.refresh()
        let tag = String(repeating: "9", count: 32)
        let session = "/session?id=thread&details=1"
        XCTAssertEqual(Array(peer.paths.dropFirst(baseline)), [
            session + "&knownTurns=" + tag, session, "/state?knownProviders=" + tag, "/state",
        ])
        XCTAssertEqual(store.conversation?.turns.last?.answer, "回复1")
        XCTAssertEqual(store.catalog?.revision, 1)
        XCTAssertTrue(store.paired)
        XCTAssertTrue(store.issue.isEmpty)
    }

    @MainActor func testFailedAddressProbeAndFailedSaveKeepTheWorkingRoute() async throws {
        let peer = try RecoveryPeer(self)
        let store = peer.open()
        let original = try XCTUnwrap(peer.vault.record)
        await store.refresh()
        let lastSync = try XCTUnwrap(store.lastUpdate)
        for route in [RecoveryPeer.Route.network(.timedOut), .http(401), .http(200), .online] {
            peer.route = route
            let probes = peer.paths.count
            if case .online = route { peer.vault.rejectWrites = true }
            _ = await store.updateAddress(peer.second)
            XCTAssertEqual(peer.paths.count, probes + 1)
            XCTAssertTrue(store.paired)
            XCTAssertFalse(store.pairing)
            XCTAssertFalse(store.issue.isEmpty)
            XCTAssertEqual(store.address, peer.first)
            XCTAssertEqual(store.lastUpdate, lastSync)
            XCTAssertEqual(peer.vault.record, original)
            XCTAssertEqual(store.pending, original.pending)
            XCTAssertEqual(peer.paths.last, "/state")
            XCTAssertEqual(peer.hosts.last, "second.example.test")
        }
        peer.vault.rejectWrites = false
        await store.refresh()
        XCTAssertEqual(peer.hosts.last, "first.example.test")
        XCTAssertTrue(store.issue.isEmpty)
        XCTAssertEqual(peer.open().address, peer.first)
    }

    @MainActor func testProxyLoginPageCannotRevokePairingDuringHandoff() async throws {
        let peer = try RecoveryPeer(self)
        let store = peer.open()
        let original = try XCTUnwrap(peer.vault.record)
        await store.refresh()
        let lastSync = try XCTUnwrap(store.lastUpdate)
        peer.route = .proxyLogin
        await store.refresh()
        XCTAssertTrue(store.paired)
        XCTAssertFalse(store.issue.isEmpty)
        XCTAssertEqual(store.lastUpdate, lastSync)
        XCTAssertEqual(store.catalog?.revision, 9)
        XCTAssertEqual(peer.vault.record, original)
        peer.revision = 1
        peer.route = .online
        await store.refresh()
        XCTAssertEqual(store.catalog?.revision, 1)
        XCTAssertTrue(store.issue.isEmpty)
    }

    @MainActor func testLegacyPairingCanRetryFailedMigrationWithoutReplacingToken() async throws {
        let peer = try RecoveryPeer(self)
        peer.vault.record?.address = nil
        var expected = try XCTUnwrap(peer.vault.record)
        let store = peer.open()
        XCTAssertTrue(store.needsAddress)
        XCTAssertFalse(store.paired)
        peer.route = .http(503)
        await store.pair(peer.first)
        XCTAssertTrue(store.needsAddress)
        XCTAssertEqual(peer.vault.record, expected)
        peer.route = .online
        await store.pair(peer.second)
        expected.address = peer.second
        XCTAssertTrue(store.paired)
        XCTAssertFalse(store.needsAddress)
        XCTAssertEqual(peer.vault.record, expected)
        XCTAssertEqual(peer.paths, ["/state", "/state"])
        XCTAssertEqual(peer.hosts, ["first.example.test", "second.example.test"])
    }

    @MainActor func testDirectToRelayVerifiesExistingPairingWithoutSendingPendingWork() async throws {
        let peer = try RecoveryPeer(self, direct: true)
        let store = peer.open()
        var expected = try XCTUnwrap(peer.vault.record)
        XCTAssertEqual(store.address, expected.address)
        let qrCode = String(Data(repeating: 11, count: 32).base64EncodedString().dropLast())
        _ = await store.updateAddress(peer.second + "/#pair=" + qrCode)
        expected.address = peer.second
        XCTAssertEqual(peer.vault.record, expected)
        XCTAssertEqual(peer.paths, ["/state"])
        XCTAssertEqual(peer.hosts, ["second.example.test"])
        let restored = peer.open()
        XCTAssertEqual(restored.address, peer.second)
        XCTAssertEqual(restored.pending, expected.pending)
        let reply = try XCTUnwrap(expected.pendingAnswers?.first)
        XCTAssertEqual(restored.questionDrafts[reply.key], reply.answer)
    }

    @MainActor func testOldSuccessfulRefreshCannotOverwriteNewerSyncAfterAddressChange() async throws {
        let peer = try RecoveryPeer(self)
        let store = peer.open()
        let gate = RecoveryGate()
        peer.holdNext = gate
        let old = Task { await store.refresh() }
        await fulfillment(of: [gate.entered], timeout: 2)
        peer.revision = 1
        _ = await store.updateAddress(peer.second)
        await store.refresh()
        let lastSync = store.lastUpdate
        gate.release()
        await old.value
        XCTAssertEqual(store.address, peer.second)
        XCTAssertEqual(store.catalog?.revision, 1)
        XCTAssertEqual(store.lastUpdate, lastSync)
        XCTAssertTrue(store.issue.isEmpty)
    }

    @MainActor func testLateRevocationFromFirstVisitCannotUnpairAfterRoundTrip() async throws {
        let peer = try RecoveryPeer(self)
        let store = peer.open()
        let original = try XCTUnwrap(peer.vault.record)
        let gate = RecoveryGate()
        peer.route = .http(401)
        peer.holdNext = gate
        let old = Task { try? await store.diff(id: "job", path: "sample.swift") }
        await fulfillment(of: [gate.entered], timeout: 2)
        peer.route = .online
        _ = await store.updateAddress(peer.second)
        _ = await store.updateAddress(peer.first)
        await store.refresh()
        gate.release()
        let staleDiff = await old.value
        XCTAssertNil(staleDiff)
        XCTAssertEqual(peer.hosts, [
            "first.example.test", "second.example.test", "first.example.test", "first.example.test",
        ])
        XCTAssertTrue(store.paired)
        XCTAssertEqual(store.address, peer.first)
        XCTAssertEqual(peer.vault.record, original)
        XCTAssertTrue(store.issue.isEmpty)
    }
}

extension LinkRecoveryTests {
    @MainActor func testAddressSaveIsSeparateFromSuccessfulSyncAndKeepsImageDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try RecoveryPeer(self)
        let store = peer.open(draftRoot: root)
        XCTAssertEqual(store.addressSync, .waiting)
        await store.refresh()
        let prior = try XCTUnwrap(store.lastUpdate)
        XCTAssertEqual(store.addressSync, .current)
        let device = store.draftSession
        let original = try XCTUnwrap(store.pending)
        let item = PhoneImageItem(original: UUID(), rendered: UUID(), byteCount: 12)
        var images = PhoneImageDraft()
        images.append([item])
        store.replyImages["thread"] = images
        store.replyDrafts["thread"] = "继续核对图片"
        XCTAssertTrue(store.draftIssue.isEmpty)

        peer.route = .http(401)
        let failed = await store.updateAddress(peer.second, reportIssue: false)
        guard case .failed = failed else { return XCTFail("未识别原配对的地址不可保存") }
        XCTAssertTrue(store.issue.isEmpty)
        XCTAssertEqual(store.address, peer.first)
        XCTAssertEqual(store.addressSync, .current)
        peer.route = .online
        let result = await store.updateAddress(peer.second, reportIssue: false)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(store.address, peer.second)
        XCTAssertEqual(store.addressSync, .waiting)
        XCTAssertEqual(store.lastUpdate, prior)
        XCTAssertEqual(store.draftSession, device)
        XCTAssertEqual(store.replyImages["thread"], images)
        XCTAssertEqual(peer.open(draftRoot: root).replyImages["thread"], images)
        XCTAssertEqual(store.pending, original)

        peer.route = .http(503)
        await store.refresh()
        XCTAssertEqual(store.addressSync, .interrupted)
        store.openSession("thread")
        XCTAssertEqual(store.addressSync, .interrupted)
        XCTAssertEqual(store.lastUpdate, prior)
        peer.route = .online
        await store.refresh()
        XCTAssertEqual(store.addressSync, .current)
        XCTAssertEqual(store.pending?.requestID, original.requestID)
        XCTAssertEqual(store.replyDrafts["thread"], "继续核对图片")
        XCTAssertEqual(store.replyImages["thread"], images)
        XCTAssertEqual(peer.hosts.last, "second.example.test")
    }

    @MainActor func testAnotherPairingAtTheSameAddressCannotRestoreImageDraftsOrOutbox() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try RecoveryPeer(self)
        let first = peer.open(draftRoot: root)
        let original = try XCTUnwrap(peer.vault.record)
        var images = PhoneImageDraft()
        images.append([PhoneImageItem(original: UUID(), rendered: UUID(), byteCount: 13)])
        first.replyDrafts["thread"] = "原电脑的图片说明"
        first.replyImages["thread"] = images
        XCTAssertTrue(first.draftIssue.isEmpty)

        let nextToken = String(Data(repeating: 22, count: 32).base64EncodedString().dropLast())
        peer.vault.record = DeviceRecord(token: nextToken, pending: nil, address: original.address)
        let second = peer.open(draftRoot: root)
        XCTAssertNil(second.replyDrafts["thread"])
        XCTAssertNil(second.replyImages["thread"])
        XCTAssertTrue(second.questionDrafts.isEmpty)
        XCTAssertNil(second.pending)
        XCTAssertTrue(peer.paths.isEmpty)

        peer.vault.record = original
        let restored = peer.open(draftRoot: root)
        XCTAssertEqual(restored.replyImages["thread"], images)
        XCTAssertEqual(restored.pending, original.pending)
    }

    @MainActor func testCancelledAddressChangeCannotSaveTheCandidateAfterUserReturns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = try RecoveryPeer(self)
        let store = peer.open(draftRoot: root)
        await store.refresh()
        let prior = try XCTUnwrap(peer.vault.record)
        let gate = RecoveryGate()
        peer.holdNext = gate
        let change = Task { await store.updateAddress(peer.second, reportIssue: false) }
        await fulfillment(of: [gate.entered], timeout: 2)
        change.cancel()
        gate.release()
        let result = await change.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(peer.vault.record, prior)
        XCTAssertEqual(store.address, peer.first)
        XCTAssertEqual(store.addressSync, .current)
        XCTAssertFalse(store.pairing)
    }
}

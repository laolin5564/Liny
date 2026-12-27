import UIKit
import XCTest

@testable import Liny

final class ThreadReadingTests: XCTestCase {
    private func row(_ id: String, offset: CGFloat, height: CGFloat, scale: CGFloat = 1) throws -> ThreadReadingAnchor
    {
        try XCTUnwrap(
            ThreadReadingAnchor(
                turnID: id, frame: CGRect(x: 0, y: -offset, width: 370, height: height), scale: scale))
    }

    @MainActor func testKeyboardRestoresOnlyAnOvershootAfterViewportGrowth() {
        let tracker = ThreadReadingTracker()
        let view = UIScrollView(frame: CGRect(x: 0, y: 0, width: 375, height: 569))
        view.contentSize = CGSize(width: 375, height: 9691)
        view.contentInset.bottom = 12
        tracker.scrollView = view
        view.contentOffset.y = 9394
        tracker.settleKeyboard()
        XCTAssertEqual(view.contentOffset.y, 9134)
        view.contentOffset.y = 245
        tracker.settleKeyboard()
        XCTAssertEqual(view.contentOffset.y, 245)
        tracker.setFollowing(false)
        view.contentOffset.y = 9394
        tracker.settleKeyboard()
        XCTAssertEqual(view.contentOffset.y, 9394)
    }

    func testGrowingSameTurnDoesNotScaleOffsetButLargerTypeDoes() throws {
        let saved = try row("earlier", offset: 120, height: 240)
        let extended = try row("earlier", offset: 0, height: 300)
        let enlarged = try row("earlier", offset: 0, height: 300, scale: 1.35)
        XCTAssertEqual(saved.targetOffset(in: extended), 120)
        XCTAssertEqual(saved.targetOffset(in: enlarged), 150)
        let shrunk = try row("earlier", offset: 0, height: 96)
        XCTAssertEqual(saved.targetOffset(in: shrunk), 95)
    }

    func testSavedOffsetIsScopedByPairingProjectAndSession() throws {
        let domain = "liny.reading.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        func history(device: String = "one", pid: String = "p", sid: String = "s") -> ThreadReadingHistory {
            ThreadReadingHistory(defaults: defaults, device: device, pid: pid, sid: sid)
        }
        let saved = try row("earlier", offset: 120, height: 240)
        history().save(saved)
        XCTAssertEqual(history().load(), saved)
        XCTAssertNil(history(pid: "other").load())
        XCTAssertNil(history(sid: "other").load())
        XCTAssertNil(history(device: "another").load())
        let other = try row("other", offset: 11, height: 400)
        history(sid: "other").save(other)
        history().save(nil)
        XCTAssertNil(history().load())
        XCTAssertEqual(history(sid: "other").load(), other)
    }

    private struct TestVault: DeviceVault {
        func load() throws -> DeviceRecord? {
            DeviceRecord(token: "reading-test-device", pending: nil, address: "https://example.invalid")
        }

        func save(_ record: DeviceRecord?) throws {}
    }

    @MainActor
    func testTransientInitialBottomDoesNotOverwriteRestoringAnchor() async throws {
        let domain = "liny.reading.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PhoneStore(vault: TestVault(), preferences: defaults, draftRoot: root)
        let session = Session(
            id: "s", pid: "p", title: "校对", updated: 1, provider: "sample", model: "mock", effort: "",
            mode: "ask", auto: false, botID: "", status: "", running: false, unread: false, groupID: nil)
        let turns = ["earlier", "latest"].map {
            Turn(
                id: $0, prompt: "检查", answer: "原句", provider: "sample", botName: "", model: "mock",
                status: "已完成", running: false, canCancel: false, canApply: false, canUndo: false,
                error: "", activity: "", files: [], phase: "done", localOp: nil, groupID: nil, assignment: nil)
        }
        let history = ThreadReadingHistory(
            defaults: defaults, device: try XCTUnwrap(store.readingDevice), pid: "p", sid: "s")
        let saved = try row("earlier", offset: 120, height: 240)
        history.save(saved)
        let tracker = ThreadReadingTracker()
        store.path = [.session("s")]
        let detail = Conversation(session: session, turns: turns)
        XCTAssertEqual(tracker.open(detail, store: store), saved)
        tracker.setFollowing(false)
        tracker.observe(try row("latest", offset: 0, height: 400))
        tracker.flush()
        XCTAssertEqual(history.load(), saved)
        XCTAssertNil(tracker.open(detail, store: store))
        tracker.setFollowing(true)
        XCTAssertNil(history.load())
    }
}

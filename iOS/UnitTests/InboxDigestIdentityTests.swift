import XCTest

@testable import Liny

final class InboxDigestIdentityTests: XCTestCase {
    private func sample(_ status: String = "已完成") -> Session {
        Session(
            id: "s", pid: "p", title: "示例任务", updated: 300, provider: "demo", model: "", effort: "",
            mode: "ask", auto: false, botID: "", status: status, running: false, unread: true, groupID: nil)
    }

    private func catalog(_ session: Session, _ questions: [PhoneQuestion] = []) -> Catalog {
        Catalog(
            projects: [Project(id: "p", name: "样例")], sessions: [session], providers: [], bots: [],
            selected: session.id, revision: 1, questions: questions)
    }

    func testCompletedTurnDoesNotBecomeNewWhenAnOlderReviewClears() throws {
        var session = sample()
        session.lastTurnID = "done"
        session.lastPhase = "done"
        session.attentionReason = "待合并"
        session.attentionID = "earlier"
        let first = InboxDigest(catalog: catalog(session), questions: [])
        XCTAssertEqual(first.entries.map(\.jid), ["earlier"])
        let encoded = try PropertyListEncoder().encode(first.snapshot)
        let prior = try PropertyListDecoder().decode(InboxDigest.Snapshot.self, from: encoded)
        session.attentionReason = ""
        let resolved = InboxDigest(catalog: catalog(session), questions: [], previous: prior)
        XCTAssertEqual(resolved.entries.map(\.jid), ["done"])
        XCTAssertEqual(resolved.entries.map(\.isNew), [false])
    }

    func testChangingProtocolAloneDoesNotCreateFreshEvents() {
        var session = sample()
        let legacy = InboxDigest(catalog: catalog(session), questions: [])
        session.lastTurnID = "j1"
        let updated = InboxDigest(catalog: catalog(session), questions: [], previous: legacy.snapshot)
        XCTAssertEqual(updated.entries.map(\.isNew), [false])
        session.lastTurnID = "j2"
        let next = InboxDigest(catalog: catalog(session), questions: [], previous: updated.snapshot)
        XCTAssertEqual(next.entries.map(\.isNew), [true])
    }

    func testStaleWaitingLabelCannotBringBackAnAcknowledgedQuestion() {
        var session = sample("等你回答")
        session.attentionReason = session.status
        session.attentionID = "approval"
        let question = PhoneQuestion(
            id: "q", jid: "approval", sid: session.id, pid: session.pid, title: "样例问题", detail: "",
            member: "示例成员", project: "样例", groupID: nil, kind: "clarification", choices: nil, acceptsText: true)
        let data = catalog(session, [question])
        XCTAssertEqual(InboxDigest(catalog: data, questions: [question]).entries.map(\.kind), [.question])
        XCTAssertTrue(InboxDigest(catalog: data, questions: []).entries.isEmpty)
    }
}

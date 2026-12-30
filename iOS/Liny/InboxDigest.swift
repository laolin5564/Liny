import CryptoKit
import Foundation

/// One projection of /state. Nothing here opens a conversation or changes a read flag.
struct InboxDigest {
    enum Kind: Int, Codable, Hashable {
        case question, failure, review, attention, completed
    }

    struct Event: Hashable, Codable {
        let kind: Kind
        let sid: String
        let jid: String?
        let questionID: String?

        var withoutTurn: Self { Self(kind: kind, sid: sid, jid: nil, questionID: questionID) }
    }

    /// Keep only identifiers, never prompts, answers, project names or summaries.
    struct Snapshot: Codable, Equatable {
        let events: Set<Event>
        let viewedAt: Date
    }

    // Distinguish changes to a reused question or review without saving any text.
    struct IgnoreKey: Hashable, Codable {
        let event: Event
        let pid: String
        let basis: Data
        let legacyUpdate: Double?

        init(question: PhoneQuestion) {
            event = Event(kind: .question, sid: question.sid, jid: question.jid, questionID: question.id)
            pid = question.pid
            basis = question.replyBasis
            legacyUpdate = nil
        }

        init(entry: Entry) {
            event = entry.id
            pid = entry.session.pid
            basis = entry.question?.replyBasis ?? Data(SHA256.hash(data: Data(entry.reason.utf8)))
            legacyUpdate = entry.jid == nil ? entry.session.updated : nil
        }
    }

    struct Entry: Identifiable {
        let id: Event
        let session: Session
        let question: PhoneQuestion?
        let reason: String
        let isNew: Bool

        var kind: Kind { id.kind }
        var sid: String { id.sid }
        var jid: String? { id.jid }
        var unread: Bool { session.unread }
    }

    let entries: [Entry]
    let snapshot: Snapshot

    func visible(excluding ignored: Set<IgnoreKey>) -> [Entry] {
        guard !ignored.isEmpty else { return entries }
        return entries.filter { $0.kind == .completed || !ignored.contains(IgnoreKey(entry: $0)) }
    }

    init(catalog: Catalog, questions: [PhoneQuestion], previous: Snapshot? = nil) {
        let sessions = Dictionary(catalog.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // A protocol upgrade can add a turn ID to an existing legacy summary.
        // Compare by conversation only when one side lacks this field.
        let oldSessions = Set(previous?.events.map(\.withoutTurn) ?? [])
        var seen = Set<Event>()
        var rows = [Entry]()
        var keys = Set<QuestionKey>()
        var asking = Set<String>()
        var jobs = [String: Set<String>]()
        // The acknowledged card may remain in /state for one more poll.
        for item in catalog.questions ?? questions where sessions[item.sid]?.pid == item.pid {
            jobs[item.sid, default: []].insert(item.jid)
        }
        func append(_ kind: Kind, _ session: Session, _ job: String?, _ reason: String, _ question: PhoneQuestion? = nil) {
            let event = Event(kind: kind, sid: session.id, jid: job, questionID: question?.id)
            guard seen.insert(event).inserted else { return }
            let fresh = previous.map { before in
                if event.jid == nil { return !oldSessions.contains(event) }
                return !before.events.contains(event) && !before.events.contains(event.withoutTurn)
            } ?? false
            rows.append(Entry(id: event, session: session, question: question, reason: reason, isNew: fresh))
        }

        for item in questions {
            guard let session = sessions[item.sid], session.pid == item.pid, keys.insert(item.key).inserted else { continue }
            asking.insert(item.sid)
            jobs[item.sid, default: []].insert(item.jid)
            append(.question, session, item.jid, item.title, item)
        }
        for session in sessions.values {
            let latest = session.lastTurnID.flatMap { $0.isEmpty ? nil : $0 }
            let reason = Self.reason(session)
            let job = session.attentionReason == nil ? nil : session.attentionID.flatMap { $0.isEmpty ? nil : $0 }
            let waiting = Self.waiting(reason)
            let answeredByCard = waiting && (job.map { jobs[session.id]?.contains($0) == true }
                ?? (jobs[session.id] != nil))
            if !reason.isEmpty && !answeredByCard {
                // A review may refer to a much older turn. Only legacy summaries of
                // the current turn can fall back to its ID.
                let active = session.activeID.flatMap { $0.isEmpty ? nil : $0 }
                let fallback = session.running ? active : latest
                let target = job ?? (session.attentionReason == nil ? fallback : nil)
                let label = catalog.supportsOrchestration ? reason : approvalHint(for: reason) ?? reason
                append(Self.kind(reason), session, target, label)
            }
            // A newer failure may coexist with a question or an earlier review.
            if let latest, ["error", "failed"].contains(session.lastPhase ?? ""),
                !reason.isEmpty, let job, job != latest
            {
                append(.failure, session, latest, "任务失败")
            }
            guard !session.running, Self.isCompleted(session) else { continue }
            if session.unread, reason.isEmpty, !asking.contains(session.id) {
                append(.completed, session, latest, session.status)
            } else if let latest {
                // Revealing an existing result by clearing a prior review or changing its
                // read flag does not mean that the latest turn finished just now.
                seen.insert(Event(kind: .completed, sid: session.id, jid: latest, questionID: nil))
            }
        }
        snapshot = Snapshot(events: seen, viewedAt: Date())
        entries = rows.sorted {
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            if $0.isNew != $1.isNew { return $0.isNew }
            if $0.session.updated != $1.session.updated { return $0.session.updated > $1.session.updated }
            if $0.sid != $1.sid { return $0.sid < $1.sid }
            if $0.jid != $1.jid { return ($0.jid ?? "") < ($1.jid ?? "") }
            return ($0.id.questionID ?? "") < ($1.id.questionID ?? "")
        }
    }

    private static func waiting(_ status: String) -> Bool {
        ["等我回答", "等你回答", "待批准"].contains(status) || approvalHint(for: status) != nil
    }

    private static func reason(_ session: Session) -> String {
        if let reason = session.attentionReason { return reason }
        if session.needsAttention || waiting(session.status) { return session.status }
        guard !session.running else { return "" }
        if ["任务失败", "部分合并", "合并出错", "目标需要处理"].contains(session.status)
            || session.status.hasPrefix("请求中断")
        { return session.status }
        return ["error", "failed"].contains(session.lastPhase ?? "") ? "任务失败" : ""
    }

    private static func kind(_ reason: String) -> Kind {
        if ["任务失败", "未完成", "未发出", "目标需要处理"].contains(reason) || reason.hasPrefix("请求中断") {
            return .failure
        }
        if ["待合并", "部分合并", "合并出错", "撤回未完成"].contains(reason)
            || reason.contains("冲突") || reason.contains("修改待处理")
        { return .review }
        return .attention
    }

    private static func isCompleted(_ session: Session) -> Bool {
        if let phase = session.lastPhase, !phase.isEmpty && phase != "done" { return false }
        return ["已完成", "已合并", "已合并到本机", "已合并到 Mac", "本机已有相同内容", "目标验收通过"]
            .contains(session.status) || session.status.hasPrefix("已汇总 · ")
    }
}

/// Only the project list gets projected statuses. The transcript, replies, and
/// desktop commands always use the original catalog.
struct InboxListing {
    var projects = ProjectIndex()
    var reminders: [String: [InboxDigest.Entry]] = [:]

    init() {}

    init(catalog: Catalog, acknowledged: [QuestionKey: Data], ignored: Set<InboxDigest.IgnoreKey>) {
        let questions = (catalog.questions ?? []).filter {
            acknowledged[$0.key] == nil || acknowledged[$0.key] != $0.replyBasis
        }
        let digest = InboxDigest(catalog: catalog, questions: questions)
        reminders = Dictionary(grouping: digest.entries.filter { $0.kind != .completed }, by: \.sid)
        let listed = catalog.sessions.map { session -> Session in
            let items = reminders[session.id] ?? []
            let first = items.first { ignored.isEmpty || !ignored.contains(.init(entry: $0)) }
            if let first, session.needsAttention, first.jid == session.attentionID { return session }
            if first == nil && !session.needsAttention { return session }
            var row = session
            row.attentionReason = first.map { $0.question == nil ? $0.reason : "等我回答" } ?? ""
            row.attentionID = first?.jid
            return row
        }
        projects = ProjectIndex(catalog: catalog, listedSessions: listed)
    }
}

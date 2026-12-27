import Foundation

// Swift String equality folds canonically equivalent spellings. The text copied
// from a transcript and the draft attached to a receipt must keep the exact bytes.
func samePhoneText(_ lhs: String?, _ rhs: String?) -> Bool {
    guard let lhs, let rhs else { return lhs == nil && rhs == nil }
    let match = lhs.utf8.withContiguousStorageIfAvailable { left in
        rhs.utf8.withContiguousStorageIfAvailable { right in
            left.count == right.count && (left.baseAddress == right.baseAddress || left.elementsEqual(right))
        }
    }
    if let match, let equal = match { return equal }
    return lhs.utf8.elementsEqual(rhs.utf8)
}

extension Turn {
    func matchesTranscript(_ other: Turn) -> Bool {
        guard self == other, samePhoneText(id, other.id), samePhoneText(prompt, other.prompt),
            samePhoneText(answer, other.answer),
            samePhoneText(assignment, other.assignment), samePhoneText(error, other.error)
        else { return false }
        if let steps, let next = other.steps {
            for (a, b) in zip(steps, next) {
                guard samePhoneText(a.body, b.body), samePhoneText(a.detail, b.detail),
                    samePhoneText(a.mergeDetail, b.mergeDetail)
                else { return false }
            }
        }
        for (a, b) in zip(files, other.files) where !samePhoneText(a.path, b.path) { return false }
        // File badges distinguish paths by original bytes even when Swift's
        // normal String equality considers both names equivalent.
        func samePaths(_ lhs: [String]?, _ rhs: [String]?) -> Bool {
            guard let lhs, let rhs else { return lhs == nil && rhs == nil }
            return lhs.elementsEqual(rhs, by: { samePhoneText($0, $1) })
        }
        return samePaths(written, other.written) && samePaths(pendingPaths, other.pendingPaths)
            && samePaths(conflicts, other.conflicts)
    }
}

/// The command runs against a candidate. Only the desktop reports the result
/// in the project. A successful HTTP response alone cannot confirm a write.
struct TurnWriteback: Equatable {
    enum Kind: Equatable { case active, pending, problem, applied, unchanged, reverted, unknown }
    let kind: Kind
    let text: String

    var needsReview: Bool { kind == .pending || kind == .problem }
}

extension Turn {
    var writeback: TurnWriteback? {
        switch localOp {
        case "apply": return .init(kind: .active, text: "正在合并")
        case "undo": return .init(kind: .active, text: "正在撤回")
        default: break
        }
        if phase == "merging" || phase == "merge" || status == "正在合并" || status == "正在撤回" {
            return .init(kind: .active, text: status.isEmpty ? "正在合并" : status)
        }
        let hasConflict = conflicts?.isEmpty == false
        let issue = !(mergeError ?? error).isEmpty
        if merge == "undoConflict" || status == "撤回未完成" || status.contains("撤回遇到冲突") {
            return .init(kind: .problem, text: hasConflict || status.contains("冲突") ? "撤回遇到冲突" : "撤回未完成")
        }
        if merge == "partial", let written, hasConflict || pendingPaths?.isEmpty != true || issue {
            let remaining = hasConflict ? "\(conflicts?.count ?? 0) 个冲突" : "仍有修改待处理"
            return .init(kind: .problem, text: "已写入 \(written.count) 个文件，" + remaining)
        }
        if hasConflict || merge == "conflict" || status.contains("冲突") || status.contains("待处理") {
            return .init(kind: .problem, text: status.contains("冲突") || status.contains("待处理") ? status : "合并有冲突")
        }
        if issue { return .init(kind: .problem, text: "请核对电脑上的文件状态") }
        if merge == "reverted" || status == "已撤回" { return .init(kind: .reverted, text: "已撤回") }
        if pendingPaths?.isEmpty == false { return .init(kind: .pending, text: "待合并") }
        if merge == "unchanged" || ["本机已有相同内容", "项目已一致"].contains(status)
            || (["preview", "partial"].contains(merge ?? "") && pendingPaths?.isEmpty == true)
        {
            if let written, !written.isEmpty {
                return .init(kind: .applied, text: "已写入 \(written.count) 个文件，项目已一致")
            }
            return .init(kind: .unchanged, text: "项目已一致")
        }
        if merge == "preview" || status == "待合并" { return .init(kind: .pending, text: "待合并") }
        if merge == "partial" { return .init(kind: .problem, text: "部分合并，仍有修改待处理") }
        if merge == "applied" || ["已合并", "已合并到本机", "已合并到 Mac"].contains(status) {
            if let written {
                guard !written.isEmpty else { return .init(kind: .unknown, text: "电脑未报告写入文件") }
                return .init(kind: .applied, text: "已写入 \(written.count) 个文件")
            }
            return .init(kind: .applied, text: status.hasPrefix("已合并") ? status : "已合并")
        }
        if running { return .init(kind: .active, text: status.isEmpty ? "进行中" : status) }
        return files.isEmpty ? nil : .init(kind: .unknown, text: "电脑未报告文件写入结果")
    }
}

/// One full response owns the storage and all indexes for the immutable prefix.
/// A validated /session patch replaces just the last element. It never points at a
/// previous patch, so keeping a result open does not retain every streamed version.
final class TurnTimeline: RandomAccessCollection, Codable, Equatable, Sendable {
    struct Row: Identifiable, Sendable {
        let id: String
        let index: Int
    }

    private final class Snapshot: Sendable {
        let id = UUID()
        let turns: [Turn]
        let rows: [Row]
        let positions: [String: Int]
        let active, queued, goal, crew, legacyReview: Int?
        let operationsActive: Bool
        let waiting, history: [Row]
        let questions: [PhoneQuestion]

        init(_ turns: [Turn]) {
            var rows: [Row] = []
            var positions: [String: Int] = [:]
            rows.reserveCapacity(turns.count)
            positions.reserveCapacity(turns.count)
            var active, queued, goal, crew, legacyReview: Int?
            var operationsActive = false
            var waiting: [Row] = [], history: [Row] = []
            var questions: [PhoneQuestion] = []
            for i in turns.indices {
                let turn = turns[i]
                let row = Row(id: turn.id, index: i)
                rows.append(row)
                positions[turn.id] = i
                // The last ID stays stable, but all its other fields may change.
                guard i < turns.count - 1 else { continue }
                if turn.running {
                    if turn.phase == "queued" {
                        if queued == nil { queued = i }
                    } else if active == nil {
                        active = i
                    }
                }
                if turn.goal != nil { goal = i }
                if turn.hasCrewMember { crew = i }
                if turn.hasActiveOperation { operationsActive = true }
                if turn.hasLegacyReview { legacyReview = i }
                if let items = turn.questions { questions.append(contentsOf: items) }
                guard !turn.files.isEmpty else { continue }
                if turn.awaitsFileReview { waiting.append(row) } else { history.append(row) }
            }
            self.turns = turns
            self.rows = rows
            self.positions = positions
            self.active = active
            self.queued = queued
            self.goal = goal
            self.crew = crew
            self.legacyReview = legacyReview
            self.operationsActive = operationsActive
            self.waiting = Array(waiting.reversed())
            self.history = Array(history.reversed())
            self.questions = questions
        }
    }

    private let snapshot: Snapshot
    private let replacement: Turn?

    init(_ turns: [Turn]) {
        snapshot = Snapshot(turns)
        replacement = nil
    }

    private init(_ snapshot: Snapshot, last: Turn) {
        self.snapshot = snapshot
        replacement = last
    }

    func replacingLast(with last: Turn) -> TurnTimeline? {
        guard let id = rows.last?.id, id.utf8.elementsEqual(last.id.utf8) else { return nil }
        if self.last?.matchesTranscript(last) == true { return self }
        return TurnTimeline(snapshot, last: last)
    }

    var startIndex: Int { 0 }
    var endIndex: Int { snapshot.turns.count }
    subscript(_ position: Int) -> Turn {
        if position == endIndex - 1, let replacement { return replacement }
        return snapshot.turns[position]
    }

    /// Local identity, never a wire hint. A changed full response with a
    /// recycled prefix tag gets fresh indexes and fresh search results.
    var snapshotID: UUID { snapshot.id }
    var rows: [Row] { snapshot.rows }
    func position(of id: String) -> Int? { snapshot.positions[id] }
    func turn(id: String) -> Turn? { position(of: id).map { self[$0] } }

    var active: Int? {
        if let active = snapshot.active { return active }
        if let last, last.running && last.phase != "queued" { return endIndex - 1 }
        return snapshot.queued ?? (last?.running == true ? endIndex - 1 : nil)
    }
    var goal: Int? { last?.goal != nil ? endIndex - 1 : snapshot.goal }
    var crew: Int? { last?.hasCrewMember == true ? endIndex - 1 : snapshot.crew }
    var busy: Bool {
        snapshot.operationsActive || last?.hasActiveOperation == true || goal.flatMap { self[$0].goal }?.isWorking == true
    }
    var legacyReview: Int? { snapshot.legacyReview }
    var earlierWaiting: [Row] { snapshot.waiting }
    var earlierHistory: [Row] { snapshot.history }
    var questions: [PhoneQuestion] {
        guard let items = last?.questions, !items.isEmpty else { return snapshot.questions }
        return snapshot.questions + items
    }

    /// Compatibility for callers that explicitly request a complete array.
    /// UI, navigation, search and polling use this collection directly.
    var array: [Turn] {
        var result = snapshot.turns
        if let replacement { result[result.count - 1] = replacement }
        return result
    }

    static func == (lhs: TurnTimeline, rhs: TurnTimeline) -> Bool {
        if lhs === rhs { return true }
        if lhs.snapshot === rhs.snapshot { return lhs.last == rhs.last }
        return lhs.elementsEqual(rhs)
    }

    convenience init(from decoder: Decoder) throws {
        self.init(try [Turn](from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.unkeyedContainer()
        for turn in self { try container.encode(turn) }
    }
}

extension Turn {
    var hasCrewMember: Bool {
        steps?.contains { $0.kind == "subagent" && !($0.memberID ?? "").isEmpty } == true
    }

    fileprivate var hasActiveOperation: Bool {
        !(localOp ?? "").isEmpty || verification?.state == "running"
    }

    var awaitsFileReview: Bool {
        !running && (localOp ?? "").isEmpty && writeback?.needsReview == true
    }
}

/// Keep a shared array and a separately changing last round. Search presents
/// the earlier hits first; the file sheet presents the newest entry first.
struct TurnSections<Element: Sendable>: RandomAccessCollection, Sendable {
    let leading: [Element]
    let trailing: [Element]
    var startIndex: Int { 0 }
    var endIndex: Int { leading.count + trailing.count }
    subscript(_ position: Int) -> Element {
        position < leading.count ? leading[position] : trailing[position - leading.count]
    }
}

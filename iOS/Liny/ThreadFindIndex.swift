import Foundation

enum ThreadFindSource: String, Sendable {
    case prompt = "提问"
    case answer = "回答"
    case steer = "引导"
    case assignment = "分工"
    case member = "原回复"
    case error = "错误"
}

/// Match the fields rendered by TurnView, including the original reply inside a
/// collapsed member card. Never search a tool trace or the aggregate answer twice.
struct ThreadFindPart: Sendable, Equatable {
    let source: ThreadFindSource
    let stepID: String?
    let title: String
    let text: String

    // The highlight uses offsets in the original UTF-16 text. Canonically
    // equivalent spellings can have different lengths and require a fresh view.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.stepID == rhs.stepID
            && samePhoneText(lhs.title, rhs.title) && samePhoneText(lhs.text, rhs.text)
    }

    static func parts(of turn: Turn) -> [Self] {
        var result: [Self] = []
        func append(_ source: ThreadFindSource, _ text: String?, step: String? = nil, name: String = "") {
            guard let text, !text.isEmpty else { return }
            let title = name.isEmpty ? source.rawValue : name + " · " + source.rawValue
            result.append(Self(source: source, stepID: step, title: title, text: text))
        }
        append(.prompt, turn.prompt)
        let host = turn.botName.isEmpty ? turn.provider : turn.botName
        if let steps = turn.steps {
            var member = 0
            for step in steps {
                switch step.kind {
                case "text": append(.answer, step.body, step: step.id, name: host)
                case "steer": append(.steer, step.body, step: step.id)
                case "subagent", "consult":
                    member += 1
                    let name = ["成员 \(member)", step.name ?? step.provider ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
                    append(.assignment, step.body, step: step.id, name: name)
                    append(.member, step.response, step: step.id, name: name)
                default: break
                }
            }
        } else {
            append(.answer, turn.answer, name: host)
        }
        append(.error, turn.error)
        return result
    }
}

/// Keep one immutable copy of a matched round's text, even for thousands of
/// occurrences. Its offsets and context always come from the same snapshot.
final class ThreadFindRound: Sendable {
    let turnID: String
    let ordinal: Int
    let parts: [ThreadFindPart]

    init(turnID: String, ordinal: Int, parts: [ThreadFindPart]) {
        self.turnID = turnID
        self.ordinal = ordinal
        self.parts = parts
    }
}

struct ThreadFindHit: Sendable, Equatable {
    let round: ThreadFindRound
    let part: Int
    let range: NSRange

    var turnID: String { round.turnID }
    var source: ThreadFindSource { round.parts[part].source }
    var stepID: String? { round.parts[part].stepID }
    var text: String { round.parts[part].text }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.range == rhs.range && lhs.turnID == rhs.turnID && lhs.source == rhs.source && lhs.stepID == rhs.stepID
    }
}

struct ThreadFindIndex: Sendable {
    let query: String
    private var snapshotID: UUID?
    private(set) var hits = TurnSections<ThreadFindHit>(leading: [], trailing: [])
    private(set) var selected = 0
    var current: ThreadFindHit? { hits.indices.contains(selected) ? hits[selected] : nil }

    init(query: String, turns: [Turn], preserving: ThreadFindHit? = nil) {
        self.init(query: query, timeline: TurnTimeline(turns), previous: nil)
        retain(preserving)
    }

    init(query: String, timeline: TurnTimeline, previous: Self?) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !self.query.isEmpty, let last = timeline.last else { return }
        var earlier: [ThreadFindHit] = []
        if let previous, timeline.snapshotID == previous.snapshotID, samePhoneText(self.query, previous.query) {
            // The validated prefix cannot have changed. Reuse even zero results.
            earlier = previous.hits.leading
        } else {
            for index in 0..<(timeline.count - 1) {
                guard !Task.isCancelled else { return }
                appendMatches(in: timeline[index], ordinal: index + 1, to: &earlier)
            }
        }
        var latest: [ThreadFindHit] = []
        appendMatches(in: last, ordinal: timeline.count, to: &latest)
        guard !Task.isCancelled else { return }
        hits = TurnSections(leading: earlier, trailing: latest)
        snapshotID = timeline.snapshotID
    }

    private func appendMatches(in turn: Turn, ordinal: Int, to matches: inout [ThreadFindHit]) {
        let parts = ThreadFindPart.parts(of: turn)
        var matched: ThreadFindRound?
        for (part, field) in parts.enumerated() {
            // Search original UTF-16, not lowercased text. Case folding and
            // full-width keyboards can otherwise shift the highlight.
            let text = field.text as NSString
            let end = text.length
            var start = 0
            while start < end {
                guard !Task.isCancelled else { return }
                let range = text.range(
                    of: query, options: [.caseInsensitive, .widthInsensitive],
                    range: NSRange(location: start, length: end - start))
                guard range.location != NSNotFound, range.length > 0 else { break }
                let whole = text.rangeOfComposedCharacterSequences(for: range)
                start = NSMaxRange(whole)
                let round = matched ?? ThreadFindRound(turnID: turn.id, ordinal: ordinal, parts: parts)
                matched = round
                matches.append(ThreadFindHit(round: round, part: part, range: whole))
            }
        }
    }

    mutating func retainSelection(from old: Self) {
        guard let hit = old.current else { return }
        if hits.indices.contains(old.selected), hits[old.selected] == hit {
            selected = old.selected
            return
        }
        if let snapshotID, snapshotID == old.snapshotID, old.selected >= hits.leading.count {
            // A rewritten last turn can lose a match. Avoid searching thousands
            // of earlier hits on the main thread for a hit in that final turn.
            if let index = hits.trailing.firstIndex(of: hit) {
                selected = hits.leading.count + index
            } else {
                selected = min(old.selected, max(0, hits.count - 1))
            }
        } else {
            retain(hit, at: old.selected)
        }
    }

    mutating func retain(_ old: ThreadFindHit?, at index: Int = 0) {
        guard let old else { return }
        if hits.indices.contains(index), hits[index] == old {
            selected = index
        } else if let retained = hits.firstIndex(of: old) {
            selected = retained
        } else {
            selected = min(index, max(0, hits.count - 1))
        }
    }

    mutating func move(_ delta: Int) {
        guard !hits.isEmpty else { return }
        selected = (selected + delta % hits.count + hits.count) % hits.count
    }

    @concurrent static func search(_ query: String, timeline: TurnTimeline, previous: Self) async -> Self {
        Self(query: query, timeline: timeline, previous: previous)
    }
}

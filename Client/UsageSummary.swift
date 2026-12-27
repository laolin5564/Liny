import Foundation

/// Calendar days ending today, in the user's local calendar.
enum UsageRange: String, CaseIterable, Identifiable {
    case today, week, month, all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .today: return "今天"
        case .week: return "最近 7 天"
        case .month: return "最近 30 天"
        case .all: return "全部"
        }
    }
    var days: Int? {
        switch self {
        case .today: return 1
        case .week: return 7
        case .month: return 30
        case .all: return nil
        }
    }
}

enum UsageMetric: String, CaseIterable, Identifiable {
    case output = "输出"
    case input = "输入"
    case read = "缓存读"
    case write = "缓存写"
    case tasks = "任务"

    var id: String { rawValue }
    var unit: String { self == .tasks ? "项" : "Token" }

    func value(_ totals: UsageTotals) -> Int {
        switch self {
        case .output: return totals.output
        case .input: return totals.input
        case .read: return totals.cacheRead
        case .write: return totals.cacheWrite
        case .tasks: return totals.tasks
        }
    }

    func description(_ totals: UsageTotals) -> String {
        if totals.tasks == 0 { return "无任务" }
        if value(totals) == 0 { return "没有记录到\(rawValue)用量" }
        return rawValue + " " + display(totals, compact: false) + " " + unit
    }

    /// The engine stores a missing counter as zero, even if other counters were reported.
    func display(_ totals: UsageTotals, compact: Bool = true) -> String {
        let count = value(totals)
        guard self == .tasks || count > 0 else { return "—" }
        let exceeded = totals.overflowed.contains(self)
        if compact { return UsageSummary.short(count, overflowed: exceeded) }
        return (exceeded ? "超过 " : "") + UsageSummary.exact(count)
    }
}

/// Keep the integer labels separate from the chart coordinates. Double(Int.max)
/// rounds up to 2^63 on the Mac and cannot be converted back to Int.
struct UsageAxis {
    let peak: Int
    let overflowed: Bool
    let levels: [Double]
    private let ticks: [Int]

    init(days: [UsageDay], metric: UsageMetric) {
        var maximum = 0
        var exceeded = false
        for day in days {
            maximum = max(maximum, metric.value(day.totals))
            if maximum == Int.max && day.totals.overflowed.contains(metric) { exceeded = true }
        }
        peak = maximum
        overflowed = exceeded
        let marks = maximum > 1 ? [0, maximum / 2, maximum] : (maximum == 1 ? [0, 1] : [0])
        ticks = marks
        levels = marks.map { Double($0) }
    }

    func label(at coordinate: Double) -> String? {
        guard let index = levels.firstIndex(of: coordinate) else { return nil }
        return UsageSummary.short(ticks[index], overflowed: overflowed && ticks[index] == peak)
    }
}

/// Input, output and cache stay separate. Claude reports input without cache reads while
/// Codex includes them, so a grand total across agents would be wrong.
struct UsageTotals: Equatable {
    var tasks = 0
    var succeeded = 0
    var failed = 0
    var stopped = 0
    var running = 0
    /// Tasks with at least one non-zero counter.
    var reported = 0
    /// Finished tasks whose counters are all zero. The engine stores missing usage as zero.
    var unreported = 0
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    /// A value exactly equal to Int.max remains exact until a positive addition exceeds it.
    private(set) var overflowed = Set<UsageMetric>()

    private mutating func sum(_ total: Int, _ increment: Int, for metric: UsageMetric) -> Int {
        let (value, overflow) = total.addingReportingOverflow(increment)
        guard overflow else { return value }
        overflowed.insert(metric)
        return .max
    }

    mutating func add(_ turn: Turn) {
        tasks += 1
        switch turn.phase {
        // The engine saves partial work from interrupted requests as a finished preview.
        case "done" where turn.interrupted == true: failed += 1
        case "done": succeeded += 1
        case "error": failed += 1
        case "cancelled": stopped += 1
        default: running += 1
        }
        let sent = max(0, turn.inputTokens)
        let received = max(0, turn.outputTokens)
        let read = max(0, turn.cachedTokens)
        let written = max(0, turn.writeTokens)
        if sent > 0 || received > 0 || read > 0 || written > 0 {
            reported += 1
        } else if turn.done {
            unreported += 1
        }
        input = sum(input, sent, for: .input)
        output = sum(output, received, for: .output)
        cacheRead = sum(cacheRead, read, for: .read)
        cacheWrite = sum(cacheWrite, written, for: .write)
    }
}

/// One group's registered tasks, as returned by Workspace.teamAttempts.
/// Keep token counters on their own provider. Only time and task counts span providers.
struct TeamUsageSummary {
    private(set) var retries = 0
    private(set) var replies = 0
    private var periods = [Period]()

    private struct Period {
        let start: TimeInterval
        let end: TimeInterval?

        init(_ turn: Turn) {
            start = turn.started.isFinite ? turn.started : 0
            end = turn.done || turn.ended != 0 ? turn.ended : nil
        }

        func finish(at now: TimeInterval) -> TimeInterval? {
            let value = end ?? now
            guard start > 0, value >= start, value - start < Double(Int.max) else { return nil }
            return value
        }
    }

    init(_ attempts: [Turn]) {
        var members = Set<String>()
        for turn in attempts {
            // A clarification continues its original task with a new jid and the same sid.
            if turn.questionSource?.isEmpty == false {
                replies += 1
            } else if !members.insert(turn.sid).inserted {
                retries += 1
            }
            periods.append(Period(turn))
        }
        periods.sort { $0.start < $1.start }
    }

    /// Include queue and handoff waits. Count overlaps once, excluding idle gaps before retries.
    /// A finished task without an end time must not keep accumulating time.
    func elapsed(at now: TimeInterval) -> TimeInterval? {
        guard !periods.isEmpty else { return nil }
        var latest: TimeInterval = 0
        var total: TimeInterval = 0
        for period in periods {
            guard let end = period.finish(at: now) else { return nil }
            if end > latest {
                total += end - max(latest, period.start)
                latest = end
            }
        }
        return total < Double(Int.max) ? total : nil
    }

    static func timing(_ turn: Turn, at now: TimeInterval) -> String {
        guard Period(turn).finish(at: now) != nil else { return "耗时未记录" }
        return turn.teamTiming(at: now)
    }
}

struct UsageModel: Identifiable, Equatable {
    let agent: String
    /// Exact recorded model, empty when neither the task nor the agent named one.
    let model: String
    let title: String
    let totals: UsageTotals
    var id: String { agent + "\n" + model }
}

struct UsageAgent: Identifiable, Equatable {
    let id: String
    let title: String
    let totals: UsageTotals
    let models: [UsageModel]
}

struct UsageDay: Identifiable, Equatable {
    let date: Date
    let totals: UsageTotals
    var id: Date { date }
}

struct UsageProject: Identifiable, Equatable {
    /// Project folder path.
    let id: String
    let name: String
}

/// A pure snapshot of locally recorded tasks. No prices, quotas or estimates.
struct UsageSummary {
    static let trendLimit = 90

    let totals: UsageTotals
    let agents: [UsageAgent]
    /// Consecutive days, oldest first, including days without tasks.
    let days: [UsageDay]
    /// Tasks counted in totals but not on the trend: undated, future dated or older than the limit.
    let outsideTrend: Int
    /// Every selectable project, independent of the current filters.
    let projects: [UsageProject]

    init(
        library: Library, turns: [String: [Turn]], range: UsageRange, project: String? = nil,
        now: Date = .now, calendar: Calendar = .current
    ) {
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int) -> Date {
            calendar.startOfDay(for: calendar.date(byAdding: .day, value: offset, to: today) ?? today)
        }
        // Precompute local midnights once. A day can span 23 or 25 hours.
        let count = range.days ?? Self.trendLimit
        let boundaries = ((1 - count)...1).map(day)
        let start = boundaries[0]
        let end = boundaries[count]
        var daily = Array(repeating: UsageTotals(), count: count)
        // “All” starts at the earliest task, but always includes the last seven days.
        var first = range == .all ? boundaries[count - 7] : start
        func offset(of date: Date) -> Int {
            var low = 0
            var high = count
            while high - low > 1 {
                let mid = (low + high) / 2
                if date < boundaries[mid] { high = mid } else { low = mid }
            }
            return low
        }

        let paths = Dictionary(library.projects.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
        let owners = Dictionary(
            library.sessions.compactMap { session in paths[session.pid].map { (session.id, $0) } },
            uniquingKeysWith: { first, _ in first })

        var known = Set(library.projects.filter { !$0.hidden }.map(\.path))
        var overall = UsageTotals()
        var byAgent = [String: UsageTotals]()
        var byModel = [String: [String: UsageTotals]]()
        var names = [String: String]()
        func trimmed(_ raw: String) -> String {
            if raw.isEmpty { return "" }
            if let known = names[raw] { return known }
            let result = raw.trimmed
            names[raw] = result
            return result
        }

        for (sid, history) in turns where !history.isEmpty {
            let owner = owners[sid]
            if let owner {
                known.insert(owner)
                if let project, project != owner { continue }
            }
            for turn in history {
                if owner == nil {
                    known.insert(turn.project)
                    if let project, project != turn.project { continue }
                }
                let date = Self.date(turn)
                if let date, date >= start, date < end {
                    first = min(first, date)
                    daily[offset(of: date)].add(turn)
                } else if range != .all {
                    continue
                } else if let date, date < start {
                    first = start
                }

                // The reported model wins; an old alias is kept as originally recorded.
                let agent = turn.agent
                let live = trimmed(turn.liveModel)
                let model = live.isEmpty ? trimmed(turn.model) : live
                overall.add(turn)
                byAgent[agent, default: UsageTotals()].add(turn)
                byModel[agent, default: [:]][model, default: UsageTotals()].add(turn)
            }
        }

        totals = overall
        agents = byAgent.map { agent, totals in
            UsageAgent(
                id: agent, title: AgentInfo.name(agent), totals: totals,
                models: Self.models(agent, byModel[agent] ?? [:]))
        }.sorted { a, b in
            let left = AgentInfo.ids.firstIndex(of: a.id) ?? AgentInfo.ids.count
            let right = AgentInfo.ids.firstIndex(of: b.id) ?? AgentInfo.ids.count
            return left != right ? left < right : a.id < b.id
        }

        days = (offset(of: first)..<count).map { UsageDay(date: boundaries[$0], totals: daily[$0]) }
        outsideTrend = overall.tasks - days.reduce(0) { $0 + $1.totals.tasks }
        projects = Self.projects(known)
    }

    /// Truncate instead of rounding up. Scientific notation keeps very large values legible in narrow columns.
    static func short(_ value: Int) -> String {
        short(value, overflowed: false)
    }

    static func short(_ value: Int, overflowed: Bool) -> String {
        if value < 10_000 { return exact(value) }
        let scale: (unit: Int, suffix: String)
        switch value {
        case ..<100_000_000: scale = (10_000, "万")
        case ..<1_000_000_000_000: scale = (100_000_000, "亿")
        case ..<1_000_000_000_000_000: scale = (1_000_000_000_000, "万亿")
        case ..<1_000_000_000_000_000_000: scale = (1_000_000_000_000_000, "×10¹⁵")
        default: scale = (1_000_000_000_000_000_000, "×10¹⁸")
        }
        let tenths = value / (scale.unit / 10)
        return (overflowed ? ">" : "") + "\(tenths / 10).\(tenths % 10)\(scale.suffix)"
    }

    static func exact(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "zh_CN")))
    }

    /// Old or partial records may lack a start time.
    private static func date(_ turn: Turn) -> Date? {
        if turn.started > 0, turn.started.isFinite { return Date(timeIntervalSince1970: turn.started) }
        if turn.accepted > 0, turn.accepted.isFinite { return Date(timeIntervalSince1970: turn.accepted) }
        return turn.ended > 0 && turn.ended.isFinite ? Date(timeIntervalSince1970: turn.ended) : nil
    }

    private static func models(_ agent: String, _ rows: [String: UsageTotals]) -> [UsageModel] {
        func title(_ model: String) -> String { model.isEmpty ? "默认模型（未记录型号）" : Options.display(model) }
        let repeated = Dictionary(grouping: rows.keys, by: title).filter { $0.value.count > 1 }
        return rows.map { model, totals in
            let name = title(model)
            return UsageModel(
                agent: agent, model: model, title: repeated[name] == nil || model.isEmpty ? name : model,
                totals: totals)
        }.sorted { a, b in
            a.totals.tasks != b.totals.tasks ? a.totals.tasks > b.totals.tasks : a.model < b.model
        }
    }

    private static func projects(_ paths: Set<String>) -> [UsageProject] {
        func name(_ path: String) -> String { path.isEmpty ? "未记录项目" : Project(id: path, path: path).name }
        let repeated = Dictionary(grouping: paths, by: name).filter { $0.value.count > 1 }
        return paths.map { path in
            let short = name(path)
            guard repeated[short] != nil else { return UsageProject(id: path, name: short) }
            let folder = (path as NSString).deletingLastPathComponent
            return UsageProject(id: path, name: short + " · " + (folder as NSString).abbreviatingWithTildeInPath)
        }.sorted { a, b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }
}

/// The sheet receives every workspace notification, including streamed steps.
/// Reuse the four time ranges for the selected project while usage inputs match.
final class UsageReports {
    private var projects = [Project]()
    private var sessions = [Conversation]()
    private var histories = [String: [Turn]]()
    private var catalog = [AgentCapabilities]()
    private var day: Date?
    private var calendar: Calendar?
    private var filter: String?
    private var reports = [UsageRange: UsageSummary]()

    func summary(
        library: Library, turns: [String: [Turn]], range: UsageRange, project: String?,
        now: Date = .now, calendar: Calendar = .current
    ) -> UsageSummary {
        let agents = AgentCapabilities.all
        let today = calendar.startOfDay(for: now)
        if filter != project || self.calendar != calendar || day != today
            || catalog != agents || projects != library.projects || sessions != library.sessions
            || !matches(turns)
        {
            reports.removeAll(keepingCapacity: true)
            filter = project
            projects = library.projects
            sessions = library.sessions
            catalog = agents
            self.calendar = calendar
            day = today
        }
        histories = turns
        if let existing = reports[range] { return existing }
        let result = UsageSummary(
            library: library, turns: turns, range: range, project: project, now: now, calendar: calendar)
        reports[range] = result
        return result
    }

    private func matches(_ turns: [String: [Turn]]) -> Bool {
        // Shared Swift dictionary and array storage makes unchanged histories cheap.
        if histories == turns { return true }
        guard histories.count == turns.count else { return false }
        for (sid, rows) in turns {
            guard let old = histories[sid], old.count == rows.count else { return false }
            if old == rows { continue }
            for i in rows.indices {
                let a = old[i]
                let b = rows[i]
                guard a.phase == b.phase, a.interrupted == b.interrupted, a.provider == b.provider,
                    a.model == b.model, a.liveModel == b.liveModel, a.project == b.project,
                    a.started == b.started, a.accepted == b.accepted, a.ended == b.ended,
                    a.inputTokens == b.inputTokens, a.outputTokens == b.outputTokens,
                    a.cachedTokens == b.cachedTokens, a.writeTokens == b.writeTokens
                else { return false }
            }
        }
        return true
    }
}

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

    mutating func add(_ turn: Turn) {
        tasks += 1
        switch turn.phase {
        case "done": succeeded += 1
        case "error": failed += 1
        case "cancelled": stopped += 1
        default: running += 1
        }
        let counts = [turn.inputTokens, turn.outputTokens, turn.cachedTokens, turn.writeTokens].map { max(0, $0) }
        if counts.contains(where: { $0 > 0 }) {
            reported += 1
        } else if turn.done {
            unreported += 1
        }
        input += counts[0]
        output += counts[1]
        cacheRead += counts[2]
        cacheWrite += counts[3]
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
        let start = range.days.map { day(1 - $0) }
        let end = day(1)

        let paths = Dictionary(library.projects.map { ($0.id, $0.path) }, uniquingKeysWith: { first, _ in first })
        let owners = Dictionary(
            library.sessions.compactMap { session in paths[session.pid].map { (session.id, $0) } },
            uniquingKeysWith: { first, _ in first })

        var known = Set(library.projects.filter { !$0.hidden }.map(\.path))
        var overall = UsageTotals()
        var byAgent = [String: UsageTotals]()
        var byModel = [String: [String: UsageTotals]]()
        var byDay = [Date: UsageTotals]()

        for (sid, history) in turns {
            let owner = owners[sid]
            for turn in history {
                let path = owner ?? turn.project
                known.insert(path)
                if let project, project != path { continue }
                let date = Self.date(turn)
                if let start {
                    guard let date, date >= start, date < end else { continue }
                }
                overall.add(turn)
                byAgent[turn.agent, default: UsageTotals()].add(turn)
                byModel[turn.agent, default: [:]][Self.model(turn), default: UsageTotals()].add(turn)
                if let date { byDay[calendar.startOfDay(for: date), default: UsageTotals()].add(turn) }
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

        // "All" starts at the first task, but shows at least a week.
        let first = start ?? min(byDay.keys.min() ?? today, day(-6))
        var trend = [UsageDay]()
        for offset in 0..<Self.trendLimit {
            let date = day(-offset)
            if date < first { break }
            trend.append(UsageDay(date: date, totals: byDay[date] ?? UsageTotals()))
        }
        days = trend.reversed()
        outsideTrend = overall.tasks - trend.reduce(0) { $0 + $1.totals.tasks }
        projects = Self.projects(known)
    }

    /// Whole numbers below ten thousand, then truncated 万 or 亿 so a rounded value never overstates.
    static func short(_ value: Int) -> String {
        if value < 10_000 { return exact(value) }
        let (unit, suffix) = value < 100_000_000 ? (10_000, "万") : (100_000_000, "亿")
        let tenths = value / (unit / 10)
        return "\(tenths / 10).\(tenths % 10)\(suffix)"
    }

    static func exact(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: "zh_CN")))
    }

    /// Old or partial records may lack a start time.
    private static func date(_ turn: Turn) -> Date? {
        [turn.started, turn.accepted, turn.ended].first { $0 > 0 }.map { Date(timeIntervalSince1970: $0) }
    }

    /// Prefer the model the agent actually reported. Old aliases are kept as recorded
    /// because the version they pointed to at the time is unknown.
    private static func model(_ turn: Turn) -> String {
        let live = turn.liveModel.trimmed
        return live.isEmpty ? turn.model.trimmed : live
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
        func name(_ path: String) -> String { path.isEmpty ? "未记录项目" : Project(path: path).name }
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

import Foundation

// Pure usage aggregation tests. In-memory values only; no files, network or UI.
@main
enum UsageTests {
    static func expect(_ condition: Bool, _ reason: String, line: Int = #line) {
        guard condition else { fatalError("UsageTests line \(line) \(reason)") }
    }

    static func calendar(_ zone: String = "Asia/Shanghai") -> Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: zone)!
        return value
    }

    static func date(
        _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0, year: Int = 2026, in calendar: Calendar
    ) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    static let local = calendar()
    static let now = date(12, 25, 15, in: local)
    static func at(_ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0, year: Int = 2026) -> Double {
        date(month, day, hour, minute, year: year, in: local).timeIntervalSince1970
    }

    static func turn(
        _ jid: String, _ sid: String = "s1", project: String = "/work/Alpha", at time: Double = at(12, 25),
        phase: String = "done", provider: String? = nil, model: String = "claude-opus-5-6", live: String = "",
        input: Int = 0, output: Int = 0, read: Int = 0, write: Int = 0, mergeError: String = ""
    ) -> Turn {
        Turn(
            jid: jid, sid: sid, project: project, prompt: "任务", model: model, effort: "high",
            mode: .agent, auto: true, attachments: [], started: time, accepted: 0, ended: 0,
            phase: phase, error: "", blocks: [], liveModel: live, native: "", files: [], conflicts: [], written: [],
            merge: "none", mergeError: mergeError, branch: "", fileCount: 0, byteCount: 0, inputTokens: input,
            outputTokens: output, cachedTokens: read, writeTokens: write, duration: 0, steps: 0, provider: provider)
    }

    static func library() -> Library {
        var value = Library()
        value.projects = [
            Project(id: "pa", path: "/work/Alpha"),
            Project(id: "pb", path: "/work/Beta"),
            Project(id: "ph", path: "/work/Hidden", hidden: true),
        ]
        value.sessions = [
            Conversation(id: "s1", pid: "pa"), Conversation(id: "s2", pid: "pb"),
            Conversation(id: "s3", pid: "pa", archived: true),
        ]
        return value
    }

    static func summary(
        _ turns: [Turn], _ range: UsageRange = .all, project: String? = nil, library: Library = library(),
        now: Date = now, calendar: Calendar = local
    ) -> UsageSummary {
        UsageSummary(
            library: library, turns: Dictionary(grouping: turns, by: \.sid), range: range, project: project,
            now: now, calendar: calendar)
    }

    static func main() throws {
        testEmpty()
        testTotals()
        try testOldRecords()
        testRanges()
        testProjects()
        testGroups()
        testTrend()
        testDaylightSaving()
        testNumbers()
        print("Usage tests passed")
    }

    static func testEmpty() {
        for range in UsageRange.allCases {
            let result = summary([], range, library: Library())
            expect(result.totals == UsageTotals(), "empty totals")
            expect(result.agents.isEmpty && result.projects.isEmpty && result.outsideTrend == 0, "empty groups")
            expect(result.days.count == range.days ?? 7, "empty trend still has its days")
        }
    }

    static func testTotals() {
        let totals = summary([
            turn("a", input: 100, output: 20, read: 300, write: 40),
            turn("b", output: 5, mergeError: "locked"),
            turn("c"),
            turn("d", phase: "error"),
            turn("e", phase: "error", input: 7),
            turn("f", phase: "cancelled"),
            turn("g", phase: "run"),
            turn("h", phase: "queued"),
            turn("i", input: -9),
        ]).totals
        expect(totals.tasks == 9, "tasks")
        expect(totals.succeeded == 4 && totals.failed == 2, "merge errors do not fail the agent's task")
        expect(totals.stopped == 1 && totals.running == 2, "stopped and running are neither success nor failure")
        expect(totals.reported == 3, "any counter means usage was reported")
        expect(totals.unreported == 4, "running tasks are not unreported yet")
        expect(totals.input == 107 && totals.output == 25, "input and output, negatives ignored")
        expect(totals.cacheRead == 300 && totals.cacheWrite == 40, "cache is separate from input")
        expect(summary([turn("x", read: 1)]).totals.reported == 1, "cache only counts as reported")
    }

    static func testOldRecords() throws {
        // Records written before other agents existed have no provider or bot keys.
        let data = try JSONEncoder().encode(turn("old", model: "opus", input: 3))
        let keys = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        expect(keys != nil && keys?["provider"] == nil && keys?["botID"] == nil, "legacy shape")
        let old = try JSONDecoder().decode(Turn.self, from: data)
        let result = summary([old, turn("blank", provider: "")])
        expect(result.agents.map(\.id) == ["claude"], "missing or blank provider is Claude")
        expect(result.agents[0].models.contains { $0.model == "opus" && $0.title == "opus" }, "alias is not guessed")

        let undated = turn("undated", at: 0, output: 2)
        expect(summary([undated], .month).totals.tasks == 0, "undated tasks are outside every dated range")
        let all = summary([undated])
        expect(all.totals.output == 2 && all.outsideTrend == 1, "undated tasks stay in all")
        var accepted = undated
        accepted.accepted = at(12, 25)
        expect(summary([accepted], .today).totals.tasks == 1, "fall back to accepted time")
        accepted.accepted = 0
        accepted.ended = at(12, 25)
        expect(summary([accepted], .today).totals.tasks == 1, "fall back to end time")
    }

    static func testRanges() {
        let turns = [
            turn("midnight", at: at(12, 25, 0)),
            turn("yesterday", at: at(12, 24, 23, 59)),
            turn("week", at: at(12, 19, 0)),
            turn("beforeWeek", at: at(12, 18, 23, 59)),
            turn("month", at: at(11, 26, 0)),
            turn("beforeMonth", at: at(11, 25, 23, 59)),
            turn("tomorrow", at: at(12, 26, 0)),
        ]
        expect(summary(turns, .today).totals.tasks == 1, "today starts at local midnight")
        expect(summary(turns, .week).totals.tasks == 3, "seven calendar days including today")
        expect(summary(turns, .month).totals.tasks == 5, "thirty calendar days including today")
        expect(summary(turns, .all).totals.tasks == 7, "all includes everything")
    }

    static func testProjects() {
        let turns = [
            turn("a", "s1", input: 1), turn("b", "s2", project: "/work/Beta", input: 10),
            turn("c", "s3", input: 100), turn("d", "gone", project: "/tmp/Orphan", input: 1000),
            // A conversation's current project wins over the path in the task.
            turn("e", "s2", project: "/old/Beta", input: 10000),
        ]
        expect(summary(turns).totals.input == 11111, "all projects")
        expect(summary(turns, project: "/work/Alpha").totals.input == 101, "archived conversations still count")
        expect(summary(turns, project: "/work/Beta").totals.input == 10010, "resolved through conversation")
        expect(summary(turns, project: "/tmp/Orphan").totals.input == 1000, "conversation missing from library")
        expect(summary(turns, project: "/missing").totals == UsageTotals(), "unknown project is empty")
        let mixed = turns + [turn("f", "s1", at: at(12, 1), input: 5)]
        expect(summary(mixed, .today, project: "/work/Alpha").totals.input == 101, "project and range combine")

        let choices = summary(turns, .today, project: "/work/Beta").projects
        expect(choices.map(\.name) == ["Alpha", "Beta", "Orphan"], "choices ignore filters, unused hidden omitted")
        let hidden = summary([turn("h", "gone", project: "/work/Hidden")]).projects
        expect(hidden.contains { $0.id == "/work/Hidden" }, "hidden project with history is selectable")
        let same = summary([turn("x", "gone", project: "/tmp/Alpha")]).projects.filter { $0.name.hasPrefix("Alpha") }
        expect(Set(same.map(\.name)) == ["Alpha · /work", "Alpha · /tmp"], "same names show their folders")
    }

    static func testGroups() {
        let result = summary([
            turn("a", provider: "grok", model: "grok-x"),
            turn("b", provider: "zeta", model: "z"),
            turn("c", provider: "codex", model: "", input: 5),
            turn("d", provider: "codex", model: "gpt-x", input: 1),
            turn("e", provider: "codex", model: "", live: "gpt-x", input: 2),
            turn("f", model: "opus", live: "claude-opus-5-6", output: 4),
            turn("g", provider: "claude", output: 6),
        ])
        expect(result.agents.map(\.id) == ["claude", "codex", "grok", "zeta"], "known agents first")
        let claude = result.agents[0]
        expect(claude.title == "Claude Code" && claude.totals.output == 10, "agent totals")
        expect(claude.models.map(\.title) == ["Opus 5.6"], "reported model wins over the requested alias")
        let codex = result.agents[1]
        expect(codex.models.map(\.model) == ["gpt-x", ""], "models by task count")
        expect(codex.models[0].totals.input == 3 && codex.models[1].totals.input == 5, "model totals")
        expect(codex.models[1].title == "默认模型（未记录型号）", "unknown model is labelled")
        expect(result.agents.reduce(0) { $0 + $1.totals.tasks } == result.totals.tasks, "groups add up")

        let dated = summary([turn("a"), turn("b", live: "claude-opus-5-6-20260101")])
        expect(
            Set(dated.agents[0].models.map(\.title)) == ["claude-opus-5-6", "claude-opus-5-6-20260101"],
            "models with the same short title show exact names")
    }

    static func testTrend() {
        let turns = [
            turn("a", at: at(12, 25, 1), output: 3), turn("b", at: at(12, 25, 14), output: 4),
            turn("c", at: at(12, 20)),
        ]
        let week = summary(turns, .week)
        expect(week.days.count == 7 && week.days.last?.date == local.startOfDay(for: now), "ends today")
        expect(week.days.map(\.totals.tasks) == [0, 1, 0, 0, 0, 0, 2], "daily tasks with empty days")
        expect(week.days.last?.totals.output == 7 && week.days[1].totals.unreported == 1, "daily usage")
        expect(week.outsideTrend == 0, "whole range is on the trend")
        expect(summary(turns, .today).days.count == 1 && summary(turns, .month).days.count == 30, "range lengths")

        expect(summary(turns).days.count == 7, "all shows at least a week")
        expect(summary(turns + [turn("d", at: at(12, 10))]).days.count == 16, "all starts with the first task")
        let long = summary(
            turns + [turn("old", at: at(1, 1, year: 2025), output: 9), turn("future", at: at(12, 28))])
        expect(long.days.count == UsageSummary.trendLimit, "long history is capped")
        expect(long.totals.output == 16 && long.outsideTrend == 2, "totals keep what the trend leaves out")
    }

    static func testDaylightSaving() {
        // US clocks moved forward on 8 March 2026, making that day 23 hours long.
        let zone = calendar("America/New_York")
        let result = summary(
            [
                turn("before", at: date(3, 4, 0, in: zone).timeIntervalSince1970),
                turn("outside", at: date(3, 3, 23, 59, in: zone).timeIntervalSince1970),
                turn("short", at: date(3, 8, 23, 30, in: zone).timeIntervalSince1970),
            ], .week, now: date(3, 10, 9, in: zone), calendar: zone)
        expect(result.days.map(\.totals.tasks) == [1, 0, 0, 0, 1, 0, 0], "calendar days across a clock change")
    }

    static func testNumbers() {
        let cases = [
            (0, "0"), (999, "999"), (9_999, "9,999"), (10_000, "1.0万"), (12_399, "1.2万"),
            (99_999_999, "9999.9万"), (100_000_000, "1.0亿"), (1_260_000_000, "12.6亿"),
        ]
        for (value, text) in cases { expect(UsageSummary.short(value) == text, "short \(value)") }
        expect(UsageSummary.exact(12_345_678) == "12,345,678", "exact")
    }
}

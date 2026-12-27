import XCTest

@testable import Liny

final class TeamOverviewTests: XCTestCase {
    func testProgressSeparatesFinishedFromDeliveredAndCountsRetries() throws {
        let data = Data(
            """
            {"id":"sample","flow":"review","members":[
              {"sid":"one","id":"a2","stage":"执行","name":"甲","status":"已完成","model":"甲",
               "running":false,"delivered":true,"snapshot":"aaaa","attempts":2,"preview":"候选变更"},
              {"sid":"two","id":"b","stage":"复核","name":"乙","status":"未完成","model":"标准",
               "running":false,"delivered":false,"snapshot":"bbbb","attempts":1,"retry":"重试此步"},
              {"sid":"three","id":"c","stage":"汇总","name":"甲","status":"等待复核",
               "running":true,"delivered":false}
            ]}
            """.utf8)
        let team = try JSONDecoder().decode(TeamOverview.self, from: data)
        XCTAssertEqual(team.title, "先做后评")
        XCTAssertEqual(team.finished, 2)
        XCTAssertEqual(team.delivered, 1)
        XCTAssertEqual(team.attempts, 3)
        XCTAssertTrue(team.differentSnapshots)
        XCTAssertEqual(team.members.map(\.label), ["执行 · 甲", "复核 · 乙 · 标准", "汇总 · 甲"])
        XCTAssertEqual(team.members[1].actionLabel, "重试此步")
        XCTAssertNil(team.members[2].actionLabel)
        XCTAssertEqual(try JSONDecoder().decode(TeamOverview.self, from: JSONEncoder().encode(team)), team)
    }

    func testRecoveryAndUnknownFlows() throws {
        let data = Data(
            """
            {"id":"sample","flow":"future","members":[
              {"sid":"one","id":"first","stage":"第 1 步","name":"甲","status":"未完成",
               "running":false,"delivered":false,"recoverable":true,"snapshot":"aaaa"},
              {"sid":"two","id":"second","stage":"第 2 步","name":"乙","status":"等待",
               "running":true,"delivered":false,"snapshot":""}
            ]}
            """.utf8)
        let team = try JSONDecoder().decode(TeamOverview.self, from: data)
        XCTAssertEqual(team.title, "团队任务")
        XCTAssertEqual(team.members[0].actionLabel, "继续收取原任务")
        XCTAssertFalse(team.differentSnapshots)
        XCTAssertEqual(team.attempts, 0)
        XCTAssertEqual(TeamOverview(id: "a", flow: "relay", members: []).title, "顺序接力")
        XCTAssertEqual(TeamOverview(id: "b", flow: "synthesis", members: []).title, "并行后汇总")
        XCTAssertEqual(TeamOverview(id: "c", flow: "parallel", members: []).title, "直接并行")
    }

    func testSameModelMembersUseRosterOrderAfterRetry() throws {
        let data = Data(
            """
            {"id":"sample","flow":"parallel","members":[
              {"sid":"z","id":"replacement","stage":"并行","name":"甲","status":"重跑中",
               "running":true,"delivered":false,"attempts":2},
              {"sid":"a","id":"original","stage":"并行","name":"甲","status":"已完成",
               "running":false,"delivered":true,"attempts":1}
            ]}
            """.utf8)
        let team = try JSONDecoder().decode(TeamOverview.self, from: data)
        XCTAssertEqual(team.members.map(team.label), ["并行 · 甲 1", "并行 · 甲 2"])
    }
}

extension TeamOverviewTests {
    func testAnEmptyLegacySummaryAndAnInternalMergeAreNotProjectSuccess() throws {
        let data = Data("""
            {"id":"sample","flow":"synthesis","members":[
              {"sid":"source","id":"second","stage":"并行","name":"甲","status":"已完成","running":false,"delivered":true},
              {"sid":"summary","id":"older","stage":"汇总","name":"乙","status":"已汇总 · 有 1 位成员未交付结果",
               "running":false,"delivered":false,"missingSIDs":["source"],"retry":"重试此步"}
            ]}
            """.utf8)
        let team = try JSONDecoder().decode(TeamOverview.self, from: data)
        XCTAssertEqual(team.delivered, 1)
        XCTAssertEqual(team.members[1].progressLabel, "已结束 · 未交付 · 有 1 位成员未交付结果")
        XCTAssertEqual(team.dependencyNote(for: team.members[1]), "本次缺少「并行 · 甲」的结果")
        var step = ConversationStep(id: "s", kind: "subagent", body: "完成样例")
        step.state = "ok"
        step.checkState = "failed"
        step.mergeState = "merged"
        step.changedPaths = ["sample.txt"]
        XCTAssertEqual(step.executionState, "ok")
        XCTAssertEqual(step.mergeLabel, "已并入主持人副本")
        step.mergeState = "unchanged"
        XCTAssertEqual(step.mergeLabel, "主持人副本中已包含相同内容")
        step.changedPaths = []
        XCTAssertEqual(step.mergeLabel, "没有改动")
    }
}

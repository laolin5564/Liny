import XCTest

@testable import Liny

final class TeamRecoveryTests: XCTestCase {
    private func group(_ rows: String, id: String = "test-team") throws -> TeamOverview {
        let data = Data("""
            {"id":"\(id)","flow":"review","members":[\(rows)]}
            """.utf8)
        return try JSONDecoder().decode(TeamOverview.self, from: data)
    }

    private let failed = """
        {"sid":"s1","id":"one","stage":"执行","name":"测试甲","status":"未完成","running":false,
         "delivered":false,"issue":"额度不足","retry":"重试此步"}
        """

    private let answer = """
        {"sid":"s2","id":"two","stage":"复核","name":"测试乙","status":"等我回答","running":false,
         "delivered":false,"retry":"重试此步"}
        """

    func testOldHostQuestionOutranksRetryWithoutReorderingRoster() throws {
        let team = try group(failed + "," + answer)
        XCTAssertEqual(team.focus()?.id, "two")
        XCTAssertNil(team.members[1].actionLabel)
        XCTAssertNil(team.recoveryAction(for: team.members[1], from: team))
        XCTAssertEqual(team.recoveryAction(for: team.members[0], from: team), .retryTeam)
        XCTAssertEqual(team.members.map(\.id), ["one", "two"])
        XCTAssertEqual(team.delivered, 0)
        let empty = try group(failed.replacingOccurrences(of: "未完成", with: "已完成"))
        XCTAssertEqual(empty.members[0].progressLabel, "已结束 · 未交付")
    }

    func testQuestionMustBelongToSameAttemptAndSession() throws {
        let team = try group(failed)
        let member = team.members[0]
        func question(_ sid: String, _ jid: String, _ groupID: String) -> PhoneQuestion {
            PhoneQuestion(
                id: "ask", jid: jid, sid: sid, pid: "test", title: "补充说明", detail: "", member: "测试甲",
                project: "测试", groupID: groupID, kind: "clarification", choices: nil, acceptsText: true)
        }
        let invalid = [
            question("s1", "past", team.id), question("s2", "one", team.id), question("s1", "one", "other"),
        ]
        XCTAssertEqual(team.recoveryAction(for: member, from: team, questions: invalid), .retryTeam)
        XCTAssertNil(team.recoveryAction(for: member, from: team, questions: [question("s1", "one", team.id)]))
    }

    func testOriginalJobAndDependencyNotesUseStablePeerIdentity() throws {
        let team = try group("""
            \(failed),
            {"sid":"s2","id":"two","stage":"复核","name":"测试乙","status":"已完成","running":false,"delivered":true},
            {"sid":"s3","id":"three","stage":"复核","name":"测试乙","status":"未完成","running":false,
             "delivered":false,"recoverable":true,"retry":"重试此步"},
            {"sid":"s4","id":"four","stage":"复核","name":"测试乙","status":"复核中","running":true,"delivered":false},
            {"sid":"s5","id":"last","stage":"汇总","name":"测试丁","status":"等待","running":true,
             "delivered":false,"phase":"waiting","inputSIDs":["s1","s2","s3","s4","hidden"]}
            """)
        let original = try XCTUnwrap(team.focus())
        XCTAssertEqual(original.sid, "s3")
        XCTAssertEqual(original.actionLabel, "继续收取原任务")
        XCTAssertEqual(team.recoveryAction(for: original, from: team), .recover)
        XCTAssertEqual(team.dependencyNote(for: team.members[4]), "等待「复核 · 测试乙 3」")
        var oldSummary = team.members[4]
        oldSummary.missingSIDs = ["hidden", "s3", "s5", "s3"]
        XCTAssertEqual(team.dependencyNote(for: oldSummary), "本次缺少「复核 · 测试乙 2」的结果")
        XCTAssertEqual(team.finished, 3)
        XCTAssertEqual(team.delivered, 1)
    }

    func testReplacedProducerInvalidatesEarlierSummaryActionEvenWhenSummaryIDIsStable() throws {
        let rows = """
            {"sid":"s1","id":"one","stage":"执行","name":"测试甲","status":"已完成","running":false,"delivered":true},
            {"sid":"s5","id":"last","stage":"汇总","name":"测试乙","status":"已汇总","running":false,
             "delivered":true,"retry":"重新汇总","inputSIDs":["s1"]}
            """
        let displayed = try group(rows)
        let summary = try XCTUnwrap(displayed.focus())
        XCTAssertEqual(summary.actionLabel, "重新汇总")
        XCTAssertEqual(displayed.recoveryAction(for: summary, from: displayed), .retryTeam)
        let changed = try group(rows.replacingOccurrences(of: "one", with: "replacement"))
        XCTAssertNil(changed.recoveryAction(for: summary, from: displayed))
        XCTAssertEqual(changed.recoveryAction(for: summary, from: changed), .retryTeam)
        let another = try group(rows, id: "another-team")
        XCTAssertNil(another.recoveryAction(for: summary, from: displayed))
    }

    func testNoImplicitRerunForBlockedRunningOrReplacedMember() throws {
        let team = try group(failed)
        let newAttempt = try group(failed.replacingOccurrences(of: "one", with: "new"))
        XCTAssertNil(newAttempt.recoveryAction(for: team.members[0], from: team))
        let blocked = try group("""
            {"sid":"s3","id":"c","stage":"复核","name":"测试乙","status":"未完成","running":false,
             "delivered":false,"hint":"请先补齐执行的结果。"},
            {"sid":"s4","id":"d","stage":"复核","name":"测试乙","status":"复核中","running":true,
             "delivered":false,"retry":"重试此步"},
            {"sid":"s5","id":"e","stage":"汇总","name":"测试丙","status":"确认中","running":false,
             "delivered":false,"needsReply":true,"retry":"重试此步"}
            """)
        XCTAssertTrue(blocked.members.allSatisfy { $0.recoveryAction == nil })
        XCTAssertEqual(blocked.focus()?.id, "e")
    }
}

extension TeamRecoveryTests {
    func testFivePersonReviewFocusDuringQuotaRetry() throws {
        // The first attempts are terminal. A retry replaces only the producer.
        let reviewers = (1...3).map { i in
            """
            {"sid":"r\(i)","id":"check\(i)","stage":"复核","name":"测试乙","status":"未完成",
             "phase":"error","running":false,"delivered":false,"inputSIDs":["s1"],"issue":"上一步未交付"}
            """
        }.joined(separator: ",")
        let summary = """
            {"sid":"lead","id":"summary","stage":"汇总","name":"测试甲","status":"未完成",
             "phase":"error","running":false,"delivered":false,"inputSIDs":["s1","r1","r2","r3"],
             "issue":"没有可用结果"}
            """
        let stopped = try group([failed, reviewers, summary].joined(separator: ","))
        XCTAssertEqual(stopped.focus()?.id, "one")
        XCTAssertEqual(stopped.members.compactMap(\.actionLabel), ["重试此步"])
        let newAttempt = """
            {"sid":"s1","id":"two","stage":"执行","name":"测试甲","status":"正在提交",
             "phase":"pending","running":true,"delivered":false}
            """
        let pending = try group([newAttempt, reviewers, summary].joined(separator: ","))
        XCTAssertEqual(pending.focus()?.id, "two")
        XCTAssertEqual(pending.finished, 4)
        XCTAssertEqual(pending.delivered, 0)
        XCTAssertTrue(pending.members.allSatisfy { $0.actionLabel == nil })
        XCTAssertNil(pending.recoveryAction(for: stopped.members[0], from: stopped))
        XCTAssertTrue(pending.dependencyNote(for: pending.members[1])?.contains("执行 · 测试甲") == true)
        XCTAssertNil(stopped.dependencyNote(for: stopped.members[1]))

        // An older host may omit input IDs. Do not infer a dependency from the
        // role name or from an unrelated running member of the same team.
        let legacy = try group([newAttempt, reviewers.replacingOccurrences(of: #""inputSIDs":["s1"],"#, with: ""),
                                summary].joined(separator: ","))
        XCTAssertEqual(legacy.focus()?.sid, "r1")
        XCTAssertNil(legacy.dependencyNote(for: legacy.members[1]))
    }
}

extension TeamRecoveryTests {
    func testRevisionBindsToTheDisplayedAttemptAndCheck() throws {
        let team = try group("""
            {"sid":"a","id":"ja","stage":"实现","name":"甲","status":"已完成","running":false,
             "delivered":true,"changedFiles":["A"],"planStage":1},
            {"sid":"b","id":"jb","stage":"复核","name":"乙","status":"已完成","running":false,
             "delivered":true,"changedFiles":["A","B"],"executionHost":"测试主机","revisionTargets":["codex"],"revisionNotes":["A"],
             "inputSIDs":["a"],"canRevise":true,"revisionCheckID":"latest","previousInputs":["甲"],
             "affectedBy":["丙"],"attempt":2,"planStage":2}
            """)
        let b = team.members[1]
        XCTAssertEqual(TurnAction.retestDelivery(checkID: "latest").payload(id: b.id),
                       ["id": .text("jb"), "action": .text("retestDelivery"), "checkID": .text("latest")])
        XCTAssertEqual(team.stages, [1, 2])
        XCTAssertEqual(team.overlappingFiles["A"]?.count, 2)
        XCTAssertNil(team.overlappingFiles["B"])
        XCTAssertEqual(team.executionDetails(b), ["测试主机 · 第 2 次", "前置成员 · 实现 · 甲", "沿用旧版结果 · 甲", "受影响 · 丙"])
        let action = try XCTUnwrap(team.revision(for: b, text: "修改", handoff: "codex", checkID: "prior", notes: ["A"]))("r")
        XCTAssertEqual(action.payload(id: b.id), ["id": .text("jb"), "action": .text("reviseDelivery"),
            "requestID": .text("r"), "handoff": .text("codex"), "checkID": .text("prior"), "text": .text("修改"), "notes": .notes(["A"])])
        XCTAssertNil(team.revision(for: b, text: "修改", handoff: "disabled", checkID: nil))
        let advanced = try group("""
            {"sid":"b","id":"next","stage":"复核","name":"乙","status":"已完成","running":false,
             "delivered":true,"canRevise":true}
            """)
        XCTAssertNil(advanced.revision(for: b, text: "修改", handoff: "", checkID: "latest"))
    }

    func testScopePlanWarnsOnlyOnIndependentWritesAndSendsUpdatedIndices() throws {
        let bytes = Data("""
            {"members":[{"provider":"a"},{"provider":"b"},{"provider":"c"},{"provider":"d"}],
             "scopePlan":[{"dependencies":[],"writeScopes":["./Src//UI"]},
                          {"dependencies":[],"writeScopes":["src/ui/A.swift","Src/UIkit"]},
                          {"dependencies":[],"writeScopes":["Src"],"readOnly":true},
                          {"dependencies":[],"writeScopes":[]}]}
            """.utf8)
        let proposal = try JSONDecoder().decode(PhoneTeamProposal.self, from: bytes)
        var rows = try XCTUnwrap(proposal.targets)
        XCTAssertEqual(Target.writeOverlaps(rows), [.init(first: 0, second: 1, paths: ["src/ui/A.swift"])])
        rows[1].assignment = "【只读】复核"
        XCTAssertTrue(Target.writeOverlaps(rows).isEmpty)
        rows[1].assignment = "修改"
        rows[1].dependencies = ["3"]
        rows[3].dependencies = ["0"]
        XCTAssertTrue(Target.writeOverlaps(rows).isEmpty)
        XCTAssertNil(Target.crewProblem(rows))
        let action = TurnAction.startTeam(requestID: "r", scopePlan: PhoneTeamProposal.plan(rows))
        let value = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(action.payload(id: "job"))) as? [String: Any])
        XCTAssertEqual(value["action"] as? String, "startTeam")
        let scopes = try XCTUnwrap(value["scopePlan"] as? [[String: Any]])
        XCTAssertEqual(scopes[1]["dependencies"] as? [Int], [3])
        XCTAssertEqual(scopes[3]["dependencies"] as? [Int], [0])
        XCTAssertEqual(scopes[0]["writeScopes"] as? [String], ["./Src//UI"])
        XCTAssertNil(TurnAction.startTeam(requestID: "r", scopePlan: nil).payload(id: "job")["scopePlan"])
    }
}

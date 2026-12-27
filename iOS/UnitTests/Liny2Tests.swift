import Foundation
import XCTest

@testable import Liny

final class Liny2Tests: XCTestCase {
    private func catalog(_ liny2: Bool? = true, modes: [String]? = nil) -> Catalog {
        var provider = Provider(
            id: "codex", title: "Codex", available: true, message: "", version: "", models: [], defaultModel: nil)
        provider.modes = modes
        let other = Provider(
            id: "claude", title: "Claude", available: true, message: "", version: "", models: [], defaultModel: nil)
        return Catalog(
            projects: [Project(id: "p", name: "示例")], sessions: [], providers: [provider, other], bots: [],
            selected: "", revision: 1, orchestration: true, liny2: liny2)
    }

    private func json<T: Encodable>(_ value: T) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    func testOldAndNewStateDecodeWithTheSameModels() throws {
        let old = """
            {"projects":[],"sessions":[],"providers":[{"id":"codex","title":"Codex","available":true,"message":"",
            "version":"","models":[]}],"bots":[],"selected":"","revision":1}
            """
        let before = try JSONDecoder().decode(Catalog.self, from: Data(old.utf8))
        XCTAssertFalse(before.supportsLiny2)
        XCTAssertTrue(before.providers[0].supports(mode: "agent"))
        XCTAssertTrue(before.providers[0].capabilities.isEmpty)
        let new = """
            {"liny2":true,"projects":[],"providers":[{"id":"grok","title":"Grok","available":true,"message":"",
            "version":"","models":[],"modes":["ask"],"images":false,"steering":true,"mcp":false,"quota":true,
            "resume":false}],"bots":[],"selected":"","revision":2,"sessions":[{"id":"s","pid":"p","title":"导入",
            "updated":1,"provider":"grok","model":"","effort":"","mode":"ask","auto":true,"botID":"","status":"",
            "running":false,"unread":false,"imported":true,"goal":{"id":"g","objective":"完成","command":"true",
            "state":"checking","detail":"","round":2}}]}
            """
        let after = try JSONDecoder().decode(Catalog.self, from: Data(new.utf8))
        XCTAssertTrue(after.supportsLiny2)
        XCTAssertEqual(after.providers[0].mode(preferring: "agent"), "ask")
        XCTAssertEqual(after.providers[0].capabilities, "问答、引导、额度")
        XCTAssertEqual(after.sessions[0].reference.kind, "import")
        XCTAssertEqual(after.sessions[0].goal?.canPause, true)
    }

    func testGoalDraftUsesWorkOnlyWhenItIsCompleteAndSupported() throws {
        let current = catalog()
        var draft = NewTaskDraft(catalog: current, projectID: "p")
        draft.prompt = "整理导出"
        XCTAssertEqual(draft.submission().route, "/send")
        draft.goalCommand = ""
        XCTAssertNotNil(draft.problem(in: current))
        XCTAssertFalse(draft.submission().hasRecipients)
        draft.goalCommand = " swift test —filter “Export” "
        XCTAssertNil(draft.problem(in: current))
        let value = draft.submission()
        XCTAssertEqual(value.route, "/work")
        XCTAssertEqual(value.goalCommand, "swift test --filter \"Export\"")
        XCTAssertTrue(value.hasRecipients)
        XCTAssertEqual(try JSONDecoder().decode(Submission.self, from: JSONEncoder().encode(value)), value)
        XCTAssertNotNil(draft.problem(in: catalog(nil)))
        draft.targets[0].mode = "ask"
        XCTAssertNotNil(draft.problem(in: current))
        draft.targets[0].mode = "edit"
        draft.chooseTargets(draft.targets + [Target(provider: "claude")])
        XCTAssertNotNil(draft.problem(in: current))
        draft.chooseTargets([draft.targets[0]])
        draft.chooseProject("scratch", in: current)
        XCTAssertNotNil(draft.problem(in: current))
        draft.clearWork()
        XCTAssertNil(draft.problem(in: catalog(nil)))
        XCTAssertEqual(draft.submission().route, "/send")
    }

    func testReferencesSendAddressesWithoutClientText() throws {
        let current = catalog()
        var draft = NewTaskDraft(catalog: current, projectID: "p")
        draft.prompt = "沿用结论"
        draft.sessionRefs = [
            SessionReference(sid: "s", kind: "change", title: "改动", jid: "j", path: "a b/文件.swift", excerpt: "正文")
        ]
        let body = try json(draft.submission())
        let reference = try XCTUnwrap((body["sessionRefs"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(reference.keys), ["sid", "kind", "title", "jid", "path"])
        XCTAssertNil(body["goalCommand"])
        XCTAssertEqual(draft.submission().route, "/work")
        draft.teamPreset = TeamPreset(id: "t", name: "", revision: "1", flow: "relay", summary: "", members: [])
        XCTAssertNotNil(draft.problem(in: current))
    }

    func testCrewKeepsIdentitiesOnlyWhenOrderOrScopeNeedsThem() throws {
        let first = Target(provider: "codex", slotID: "1", memberID: "a", writeScopes: ["", " "])
        var second = Target(provider: "codex", slotID: "2", memberID: "b")
        XCTAssertFalse(Target.crew([first, second], detailed: true).contains(where: \.usesCrewFields))
        second.dependencies = ["a"]
        let members = Target.crew([first, second], detailed: true)
        XCTAssertEqual(members.map(\.memberID), ["a", "b"])
        XCTAssertEqual(members[1].dependencies, ["a"])
        XCTAssertNil(members[0].writeScopes)
        XCTAssertNil(members[0].slotID)
        XCTAssertFalse(Target.crew([first, second], detailed: false).contains(where: \.usesCrewFields))
        XCTAssertNil(Target.crewProblem(members))
        var loop = members
        loop[0].dependencies = ["b"]
        XCTAssertNotNil(Target.crewProblem(loop))
        loop[0].dependencies = ["gone"]
        XCTAssertNotNil(Target.crewProblem(loop))
        for path in ["/tmp", "../other", "a/../../b"] {
            XCTAssertNotNil(Target.crewProblem([Target(provider: "codex", memberID: "a", writeScopes: [path])]))
        }
        XCTAssertNil(Target.crewProblem([Target(provider: "codex", memberID: "a", writeScopes: ["Sources/App"])]))

        var draft = NewTaskDraft(catalog: catalog(), projectID: "p")
        draft.prompt = "分工"
        draft.collaborators = members
        XCTAssertEqual(draft.submission().route, "/work")
        XCTAssertEqual(draft.submission().collaborators?.last?.dependencies, ["a"])
        XCTAssertNotNil(draft.problem(in: catalog(nil)))
        draft.clearWork()
        XCTAssertEqual(draft.submission().route, "/compose")
    }

    func testCrewAcceptsDeepDependenciesAndRejectsCyclesAfterProgress() {
        let start = Target(provider: "codex", memberID: "a")
        var left = Target(provider: "codex", memberID: "b", dependencies: ["a"])
        let right = Target(provider: "codex", memberID: "c", dependencies: ["a"])
        let join = Target(provider: "codex", memberID: "d", dependencies: ["b", "c"])
        let finish = Target(provider: "codex", memberID: "e", dependencies: ["d"])

        let review = Target(provider: "codex", memberID: "review", dependencies: ["b"])
        XCTAssertNil(Target.crewProblem([start, left, review]))
        XCTAssertNil(Target.crewProblem([start, left, right, join, finish]))
        XCTAssertNil(Target.crewProblem([finish, join, right, left, start]))

        left.dependencies = ["a", "e"]
        XCTAssertEqual(Target.crewProblem([start, left, right, join, finish]), "成员之间互相等待，请调整前置成员。")
    }

    func testActionBodiesMatchTheContract() throws {
        let pause = try json(TurnAction.pauseGoal(requestID: "r").payload(id: "j"))
        XCTAssertEqual(pause as? [String: String], ["id": "j", "action": "pauseGoal", "requestID": "r"])
        let resume = try json(TurnAction.resumeGoal(requestID: "r", text: "").payload(id: "j"))
        XCTAssertNil(resume["text"])
        let message = try json(TurnAction.messageMember(requestID: "r", memberID: "m", text: "继续").payload(id: "j"))
        XCTAssertEqual(
            message as? [String: String],
            ["id": "j", "action": "messageMember", "requestID": "r", "memberID": "m", "text": "继续"])
        let member = Target(provider: "claude", mode: "agent", assignment: "复核", memberID: "m")
        let add = try json(TurnAction.addMember(requestID: "r", member: member).payload(id: "j"))
        let row = try XCTUnwrap(add["member"] as? [String: Any])
        XCTAssertEqual(row["memberID"] as? String, "m")
        XCTAssertEqual(row["assignment"] as? String, "复核")
        XCTAssertEqual(try json(TurnAction.cancelMember("c").payload(id: "j"))["member"] as? String, "c")
    }

    func testExecutionAndMergeAreSeparateForOldAndNewCards() throws {
        var step = ConversationStep(id: "c", kind: "subagent", body: "检查")
        step.state = "error"
        step.detail = "检查完成。\n\n未并入主持人的副本。文件有冲突。"
        XCTAssertEqual(step.executionState, "ok")
        XCTAssertEqual(step.response, "检查完成。")
        XCTAssertEqual(step.mergeNote, "未并入主持人的副本。文件有冲突。")
        XCTAssertTrue(step.mergeNeedsAttention)
        step.detail = "没有回复"
        XCTAssertEqual(step.executionState, "error")
        XCTAssertNil(step.mergeLabel)
        step.state = "ok"
        step.mergeState = "conflict"
        step.mergeDetail = "a.txt"
        XCTAssertEqual(step.executionState, "ok")
        XCTAssertEqual(step.response, "没有回复")
        XCTAssertTrue(step.mergeNeedsAttention)
        step.mergeState = "以后新增"
        XCTAssertEqual(step.mergeLabel, "以后新增")
    }

    func testSourcesOfferOnlyFinishedVisibleMaterial() throws {
        let raw = """
            {"session":{"id":"s","pid":"p","title":"来源","updated":1,"provider":"codex","model":"","effort":"",
            "mode":"agent","auto":true,"botID":"","status":"","running":false,"unread":true},
            "journal":{"summary":"已确认格式","sources":["j"]},
            "turns":[{"id":"j","prompt":"导出","answer":"","provider":"codex","botName":"","model":"","status":"",
            "running":false,"canCancel":false,"canApply":false,"canUndo":false,"error":"","activity":"",
            "files":[{"path":"A.swift","plus":1,"minus":0}],"canResume":true,
            "goal":{"id":"g","objective":"导出","command":"true","state":"paused","detail":"","round":1},
            "crewMessages":[{"requestID":"r","memberID":"m","senderID":"","text":"继续","state":"sent","detail":"",
            "created":1.5}],
            "earlierVerifications":[{"id":"u","state":"failed","source":"","output":"retry","host":"","command":"false",
            "started":0,"ended":1,"exitCode":1}],
            "verification":{"id":"v","state":"passed","source":"","output":"ok","host":"","command":"true",
            "started":1,"ended":2,"exitCode":0},
            "steps":[{"id":"t","kind":"text","body":"可以导出"},
            {"id":"c1","kind":"subagent","body":"查","provider":"claude","state":"ok","detail":"已核对","memberID":"m"},
            {"id":"c2","kind":"subagent","body":"查","provider":"claude","state":"error","detail":"断开","memberID":"n"}]
            }]}
            """
        let source = try JSONDecoder().decode(Conversation.self, from: Data(raw.utf8))
        let turn = source.turns[0]
        let choices = turn.references(in: source.session, catalog: catalog())
        XCTAssertEqual(choices.map(\.reference.kind), ["reply", "member", "change", "check", "check"])
        XCTAssertEqual(choices.map(\.reference.itemID), [nil, "c1", nil, "v", "u"])
        XCTAssertEqual(choices[2].reference.path, "A.swift")
        XCTAssertTrue(choices.allSatisfy { $0.reference.jid == "j" && $0.reference.excerpt == nil })
        XCTAssertEqual(Set(choices.map(\.id)).count, 5)
        XCTAssertEqual(catalog().crewLabels(turn.crew), ["c1": "Claude 1", "c2": "Claude 2"])
        XCTAssertTrue(turn.canResumeGoal)
        XCTAssertFalse(turn.canPauseGoal)
        XCTAssertEqual(turn.crewMessages?.first?.status, "已送达")
        XCTAssertEqual(source.goalTurn?.id, "j")
        XCTAssertEqual(source.journal?.sources, ["j"])
    }

    func testMentionDoesNotInterruptAnAddress() {
        XCTAssertTrue(opensMention(from: "", to: "@"))
        XCTAssertTrue(opensMention(from: "参考", to: "参考@"))
        XCTAssertTrue(opensMention(from: "see ", to: "see @"))
        XCTAssertFalse(opensMention(from: "name", to: "name@"))
        XCTAssertFalse(opensMention(from: "@", to: ""))
    }

    func testReferencePickerOnlyConsumesItsOwnMention() {
        let automatic = ReferencePickerRequest(mentionPrompt: "参考@")
        XCTAssertTrue(automatic.shouldRemoveTrigger(from: "参考@", hasSelection: true))
        XCTAssertFalse(automatic.shouldRemoveTrigger(from: "参考@", hasSelection: false))
        XCTAssertFalse(automatic.shouldRemoveTrigger(from: "改写@", hasSelection: true))

        let reopened = ReferencePickerRequest()
        XCTAssertFalse(reopened.shouldRemoveTrigger(from: "参考@", hasSelection: true))
        XCTAssertFalse(reopened.shouldRemoveTrigger(from: "name@", hasSelection: true))
    }

    func testUnsupportedModeIsExplainedBeforeSending() {
        let current = catalog(modes: ["ask"])
        var draft = NewTaskDraft(catalog: current, projectID: "p")
        XCTAssertEqual(draft.targets.first?.mode, "ask")
        draft.targets[0].mode = "agent"
        XCTAssertNotNil(draft.problem(in: current))
    }
}

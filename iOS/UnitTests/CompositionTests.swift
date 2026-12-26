import Foundation
import XCTest

@testable import Liny

final class CompositionTests: XCTestCase {
    private func catalog() -> Catalog {
        Catalog(
            projects: [Project(id: "sample", name: "示例")], sessions: [],
            providers: ["codex", "claude", "agy"].map { provider in
                Provider(
                    id: provider, title: provider, available: true, message: "", version: "",
                    models: ["small", "large"].map { ModelOption(id: $0, title: $0, efforts: ["high"]) },
                    defaultModel: "small")
            },
            bots: [
                Bot(id: "bot", name: "校对", provider: "agy", model: "small", effort: "", mode: "ask", auto: false)
            ], selected: "", revision: 1, orchestration: true)
    }

    func testManualDispatchKeepsPlainParallelCompatibleAndSelectsTheRightDestination() {
        var old = catalog()
        old.orchestration = nil
        var draft = NewTaskDraft(catalog: old)
        draft.prompt = "起草"
        draft.chooseTargets([Target(provider: "codex"), Target(provider: "claude")])
        draft.targets[0].assignment = "   \n"
        XCTAssertNil(draft.problem(in: old))
        let ordinary = draft.submission()
        XCTAssertEqual(ordinary.route, "/send")
        XCTAssertNil(ordinary.teamFlow)
        XCTAssertNil(ordinary.targets[0].assignment)
        draft.targets[0].assignment = "  初稿  "
        XCTAssertNotNil(draft.problem(in: old))
        XCTAssertEqual(draft.submission().teamFlow, "parallel")
        draft.flow = .review
        XCTAssertNotNil(draft.problem(in: catalog()))
        draft.chooseTargets(draft.targets + [Target(provider: "agy")])
        let receipt = Receipt(sids: ["A", "B", "C"], jids: ["a", "b", "c"])
        for flow in ManualTaskFlow.allCases {
            draft.flow = flow
            let message = draft.submission()
            XCTAssertNil(draft.problem(in: catalog()))
            XCTAssertEqual(message.route, "/compose")
            XCTAssertEqual(message.teamFlow, flow.rawValue)
            XCTAssertEqual(message.targets.first?.assignment, "初稿")
            XCTAssertEqual(receipt.initialSession(for: message), flow == .parallel ? "A" : "C")
        }
        draft.clearOrchestration()
        XCTAssertNil(draft.problem(in: old))
        XCTAssertEqual(draft.submission().route, "/send")
    }

    func testMovingADuplicatePreservesTheOriginalSettingsWithoutSendingEditorIDs() throws {
        let current = catalog()
        var draft = NewTaskDraft(catalog: current)
        draft.prompt = "添加索引"
        draft.flow = .review
        let host = Target(provider: "codex", model: "large", mode: "edit", assignment: "编写")
        draft.chooseTargets([host, current.bots[0].target])
        draft.explicitModes.insert(host.id)
        draft.duplicate(host.id)
        let copy = draft.targets[1]
        XCTAssertNotEqual(copy.id, host.id)
        XCTAssertNil(copy.assignment)
        XCTAssertTrue(draft.explicitModes.contains(copy.id))
        draft.targets[1].model = "small"
        draft.targets[1].assignment = "汇总"
        draft.targets[2].assignment = "校对"
        draft.move(copy.id, by: 1)
        draft.chooseProject("sample", in: current)
        XCTAssertEqual(draft.targets.compactMap { draft.stage(for: $0) }, ["执行", "复核 1", "汇总"])
        XCTAssertNil(draft.problem(in: current))
        let value = draft.submission()
        XCTAssertEqual(value.targets.map(\.model), ["large", "small", "small"])
        XCTAssertEqual(current.compositionLabels(value.targets), ["codex 1 · large", "校对", "codex 2 · small"])
        XCTAssertEqual(value.targets.map(\.mode), ["edit", "ask", "edit"])
        XCTAssertEqual(value.targets.compactMap(\.assignment), ["编写", "校对", "汇总"])
        XCTAssertEqual(value.targets[1].configuration, current.bots[0].target)
        let bytes = try JSONEncoder().encode(value)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("slotID"))
        XCTAssertEqual(try JSONDecoder().decode(Submission.self, from: bytes), value)
        draft.targets[1].auto = true
        XCTAssertNotNil(draft.problem(in: current))
    }

    func testInvitationsBelongToOneHostAndNeverLeakIntoTeamOrTemplate() {
        var current = catalog()
        let team = TeamPreset(
            id: "quick", name: "复核", revision: "1", flow: "relay", summary: "", members: ["甲", "乙"])
        current.teamPresets = [team]
        var draft = NewTaskDraft(catalog: current)
        draft.prompt = "对照试算结果"
        draft.collaborators = [
            Target(provider: "claude", model: "small", assignment: " A "),
            Target(provider: "claude", model: "large", effort: "high", assignment: "B", slotID: "editor"),
        ]
        draft.chooseProject("sample", in: current)
        let invited = draft.submission()
        XCTAssertTrue(invited.hasRecipients)
        XCTAssertEqual(invited.targets.count, 1)
        XCTAssertEqual(invited.collaborators?.map(\.model), ["small", "large"])
        XCTAssertEqual(invited.collaborators?.compactMap(\.assignment), ["A", "B"])
        XCTAssertEqual(invited.collaborators?.last?.effort, "high")
        XCTAssertNil(invited.collaborators?.last?.slotID)
        XCTAssertNil(invited.teamFlow)
        XCTAssertNil(draft.problem(in: current))

        draft.chooseTargets(draft.targets + [current.bots[0].target])
        draft.flow = .relay
        draft.targets[0].assignment = "核对"
        XCTAssertNil(draft.submission().collaborators)
        XCTAssertEqual(draft.submission().teamFlow, "relay")
        draft.teamPreset = team
        let preset = draft.submission()
        XCTAssertNil(preset.teamFlow)
        XCTAssertNil(preset.collaborators)
        XCTAssertTrue(preset.targets.isEmpty)
        draft.teamPreset = nil
        draft.chooseTargets([draft.targets[0]])
        XCTAssertEqual(draft.submission().collaborators, invited.collaborators)
        XCTAssertNil(draft.submission().targets[0].assignment)
        XCTAssertNil(draft.submission().teamFlow)

        current.orchestration = false
        XCTAssertNotNil(draft.problem(in: current))
        draft.clearOrchestration()
        XCTAssertNil(draft.problem(in: current))
    }
}

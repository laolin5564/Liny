import AppKit
import Darwin
import Foundation

// No provider, real project or user data. The pipe is deliberately disconnected.
@main @MainActor
private enum SteeringTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-steer-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let project = root.appendingPathComponent("示例")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        precondition(setenv("MINICODE_HOME", root.appendingPathComponent("Store").path, 1) == 0)
        _ = NSApplication.shared
        let ws = Workspace()
        ws.ready = true
        ws.library.notifications = false
        ws.openProject(project)
        ws.draft.text = "第一轮"
        ws.send()
        let first = ws.outbox[0]
        let original = try JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as! [String: Any]
        precondition(original["steerTo"] == nil && first.op == "send")
        var active = Turn(
            jid: first.id, sid: first.sid, project: first.project, prompt: first.prompt, model: first.model,
            effort: first.effort, mode: first.mode, auto: first.auto, attachments: [], started: 1, accepted: 1,
            ended: 0, phase: "run", error: "", blocks: [], liveModel: "", native: "", files: [], conflicts: [],
            written: [], merge: "none", mergeError: "", branch: "", fileCount: 0, byteCount: 0, inputTokens: 0,
            outputTokens: 0, cachedTokens: 0, writeTokens: 0, duration: 0, steps: 0, botID: "", groupID: "")
        func receive(_ t: Turn) { ws.receive(Event(kind: "turn", turn: t)) }
        receive(active)
        precondition(ws.steeringTarget == nil, "Old jobs support ordinary queuing")
        active.canSteer = true
        receive(active)
        precondition(ws.steeringTarget == first.id)
        ws.chooseModel("claude-sonnet-5-6", for: "claude")
        precondition(ws.steeringTarget == nil, "A selected new model must receive its own turn")
        ws.chooseModel(first.model, for: "claude")
        precondition(ws.steeringTarget == first.id)
        ws.options.provider = "codex"
        precondition(ws.steeringTarget == nil)
        ws.options.provider = "claude"
        let bot = Identity.new()
        ws.options.botID = bot
        precondition(ws.steeringTarget == nil)
        ws.options.botID = nil

        let file = Attachment(kind: "file", name: "示例.txt", path: project.appendingPathComponent("示例.txt").path)
        ws.draft = Draft(text: "追加要求", attachments: [file])
        ws.send(steerTo: ws.steeringTarget)
        let message = ws.outbox[0]
        precondition(message.steerTo == first.id && message.id != first.id && message.op == "send" && ws.draft.isBlank)
        let disk = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(disk.pending == [message] && disk.pending[0].attachments == [file])
        ws.draft.text = "稍后再做"
        ws.send()
        let later = ws.outbox[1]
        precondition(later.steerTo == nil)
        var queued = active
        queued.jid = later.id
        queued.prompt = later.prompt
        queued.phase = "queued"
        queued.started = 2
        queued.canSteer = false
        queued.canPromote = true
        receive(queued)
        precondition(queued.promotion(to: active) == ["op": "promote", "jid": later.id, "steerTo": first.id])
        for change: (inout Turn) -> Void in [
            { $0.groupID = Identity.new() }, { $0.assignment = "独立分工" },
            { $0.recoverable = true }, { $0.canPromote = false },
            { $0.provider = "codex" }, { $0.model = "other" }, { $0.botID = bot }, { $0.sid = Identity.new() },
            { $0.phase = "run" },
        ] {
            var other = queued
            change(&other)
            precondition(other.promotion(to: active) == nil)
        }
        var step = Step(id: message.id, kind: "steer", body: message.prompt, name: "", state: "pending",
                        detail: "", attachments: message.attachments)
        active.blocks = [step]
        receive(active)
        precondition(ws.outbox.isEmpty && ws.history == [active, queued])
        step.state = "sent"
        let promoted = Step(id: later.id, kind: "steer", body: later.prompt, name: "", state: "sent", detail: "")
        active.blocks = [step, promoted]
        let decoded = try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(active))
        receive(decoded)
        receive(queued)  // Stale replay must not recreate the original queue item.
        precondition(ws.history == [active] && ws.currentRunning?.id == first.id && active.answer.isEmpty)
        precondition(ws.matches(later.prompt).first?.id == first.sid, "Promoted messages remain searchable")
        do {
            let writer = DraftMember(options: ws.options, assignment: "修改", writeScopes: ["Sources"])
            let reader = DraftMember(options: ws.options, assignment: "复核", dependencies: [writer.id],
                                     writeScopes: ["Tests"], followUpJID: Identity.new())
            let planned = Draft(text: "先看这里", members: [writer, reader], proposalJID: Identity.new())
            ws.draft = planned
            ws.reuse(active)
            var expected = planned
            expected.text += "\n" + active.prompt
            precondition(ws.draft == expected && ws.steeringTarget == nil && ws.outbox.isEmpty,
                         "reusing a question preserves the current draft's team, scope and proposal")
            ws.reuse(active, steering: step)
            expected.text += "\n" + step.body
            expected.attachments = [file]
            precondition(ws.draft == expected && ws.steeringTarget == nil && ws.outbox.isEmpty,
                         "reusing a follow-up preserves its files and the draft's recipients")
        }
        ws.draft = Draft(text: "新草稿")
        active.phase = "done"
        active.canSteer = false
        step.state = "error"
        step.detail = "未送达"
        active.blocks[0] = step
        receive(active)
        ws.send(steerTo: first.id)
        precondition(ws.outbox.isEmpty && ws.draft.text == "新草稿")
        ws.reuse(active, steering: step)
        precondition(ws.draft == Draft(text: "新草稿\n追加要求", attachments: [file]))
        var late = message
        late.jid = Identity.new()
        late.rejection = "原任务已结束"
        ws.library.pending.append(late)
        ws.retry(late, asTurn: true)
        precondition(ws.outbox.count == 1 && ws.outbox[0].steerTo == nil)
        precondition(ws.outbox[0].attachments == [file] && ws.outbox[0].rejection == nil)
        checkRecipients(ws, template: queued)
        checkCollaboration(ws, template: active)
        print("Steering tests passed")
    }

    static func checkCollaboration(_ ws: Workspace, template: Turn) {
        var run = template
        run.jid = Identity.new()
        run.sid = Identity.new()
        run.phase = "run"
        run.botID = nil
        run.provider = "deepseek"
        run.model = "deepseek-fixture"
        run.canSteer = true
        run.blocks = []
        ws.receive(Event(kind: "turn", turn: run))
        ws.library.selected = run.sid
        for text in [
            "不要问 GPT，继续原来的任务", "说明“问问 GPT”的含义", "补充第一点", "GPT 的 API 地址变了",
            "请问 GPT 是什么？", "所有模型都有哪些？", "解释一下怎么让 GPT 干活", "> 问问 GPT\n继续上面的工作",
        ] {
            ws.draft.text = text
            precondition(ws.steeringTarget == run.jid, text)
        }
        for text in [
            "问问 GPT", "让 Claude 和 Gemini 分别评审", "再追问它", "请所有智能体一起分析",
            "你来分工", "让其他几个模型同时去干活", "请所有启用的模型一起干活", "@Codex 看一下",
        ] {
            ws.draft.text = text
            precondition(ws.steeringTarget == nil, text)
        }
        ws.send(steerTo: Identity.new())
        precondition(ws.outbox.isEmpty && !ws.draft.isBlank, "Ignore a different session's stale Return action")
        ws.send(steerTo: run.jid)  // A Return event can still carry the previous action.
        precondition(ws.outbox.count == 1 && ws.outbox[0].steerTo == nil && ws.outbox[0].members == nil)
        ws.draft.text = "细看第一个方案"
        ws.invite("codex")
        precondition(ws.steeringTarget == nil)
        ws.send(steerTo: ws.steeringTarget)
        precondition(ws.outbox.count == 2 && ws.outbox[1].steerTo == nil && ws.outbox[1].members?.count == 1)
        precondition(ws.steeringTarget == run.jid)

        run.codexApproval = CodexApproval(
            id: "guest", title: "测试", detail: "", choices: [.init(id: "yes", label: "允许")])
        precondition(run.pendingApproval == nil)
        let guest = Step(id: "a", kind: "subagent", body: "", name: "", state: "busy", detail: "", provider: "codex")
        run.blocks = [guest]
        precondition(run.approvalReply(requestID: "guest", choice: "yes")?["jid"] == run.jid)
        run.blocks[0].provider = "agy"
        precondition(run.pendingApproval == nil)
        run.blocks[0] = guest
        run.blocks[0].state = "ok"
        precondition(run.pendingApproval == nil)
        run.blocks[0] = guest
        run.phase = "done"
        precondition(run.pendingApproval == nil)
    }

    static func checkRecipients(_ ws: Workspace, template: Turn) {
        ws.library.disabledAgents = []
        ws.localAgents["deepseek"] = AgentInfo(
            id: "deepseek", title: "DeepSeek", available: true, version: "", message: "",
            models: [], defaultModel: "deepseek-fixture")
        let group = Identity.new()
        for provider in AgentInfo.ids {
            let options = Options(model: "", effort: "", provider: provider)
            let bot = BotProfile(name: "示例成员", options: options)
            ws.bots = [bot]
            for recipient in [options, ws.botOptions(bot)] {
                var member = template
                member.jid = Identity.new()
                member.sid = Identity.new()
                member.phase = "run"
                member.provider = provider
                member.model = provider == "deepseek" ? "deepseek-fixture" : ""
                member.botID = recipient.botID ?? ""
                member.canSteer = true
                member.canPromote = false
                ws.receive(Event(kind: "turn", turn: member))
                ws.library.selected = member.sid
                ws.options = recipient
                precondition(ws.steeringTarget == member.jid)

                member.groupID = group
                member.assignment = "核对示例"
                ws.receive(Event(kind: "turn", turn: member))
                precondition(ws.steeringTarget == member.jid)
                ws.draft.text = "只补充给这位成员"
                ws.send(steerTo: ws.steeringTarget)
                let request = ws.outbox[0]
                precondition(request.steerTo == member.jid && request.agent == provider && request.botID == recipient.botID)
                precondition(request.groupID == nil && request.assignment == nil)

                var follow = template
                follow.sid = member.sid
                follow.provider = provider
                follow.model = member.model
                follow.botID = recipient.botID
                precondition(follow.promotion(to: member)?["steerTo"] == member.jid)
                follow.sid = Identity.new()
                precondition(follow.promotion(to: member) == nil)
                ws.options.botID = Identity.new()
                precondition(ws.steeringTarget == nil)
                ws.options = recipient
                ws.library.disabledAgents = [provider]
                precondition(ws.steeringTarget == nil)
                ws.library.disabledAgents = []
                if provider == "deepseek" && recipient.botID == nil {
                    ws.chooseModel("codex-fixture", for: "codex")
                    precondition(ws.steeringTarget == nil)
                    ws.draft.text = "接着这一轮继续"
                    ws.send(steerTo: ws.steeringTarget)
                    let next = ws.outbox.last!
                    precondition(next.steerTo == nil && next.agent == "codex" && next.sid == member.sid)
                    precondition(next.model == "codex-fixture" && ws.currentRunning?.jid == member.jid)
                }
            }
        }
    }
}

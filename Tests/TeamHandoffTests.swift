import AppKit
import Darwin
import Foundation

@MainActor @main
private enum TeamHandoffTests {
    static func main() throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("Liny-handoff-\(UUID())")
        defer { try? fm.removeItem(at: scratch) }
        let project = scratch.appendingPathComponent("示例")
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        precondition(setenv("MINICODE_HOME", scratch.appendingPathComponent("Store").path, 1) == 0)
        _ = NSApplication.shared
        let ws = Workspace()
        defer { ws.close() }
        ws.ready = true  // Keep the bridge disconnected.
        ws.library.notifications = false
        ws.openProject(project)
        let current = ws.current!
        let path = ws.currentProject!.path
        let saved = Draft(text: "原对话未完成的草稿")
        ws.draft = saved
        var bot = ws.bots[0]
        bot.memory = "不转交的长期备注"
        bot.instruction = "不转交的角色说明"
        ws.saveBot(bot)

        let original = Attachment(kind: "reference", name: "示例.txt", path: path + "/示例.txt")
        let correction = Attachment(kind: "image", name: "补图.png", path: path + "/补图.png")
        let samePath = Attachment(kind: correction.kind, name: correction.name, path: correction.path)
        let another = Attachment(kind: "image", name: "补图.png", path: path + "/其他/补图.png")
        let unsent = Attachment(kind: "image", name: "未发送.png", path: path + "/未发送.png")
        var first = turn(path)
        first.sid = current.id
        first.botID = bot.id
        first.botName = bot.name
        first.attachments = [original]
        first.assignment = "只检查布局"
        first.blocks = [
            step("text", "最初的判断"),
            step("tool", "工具指令", detail: "工具原始输出"),
            step("steer", "仍在等待", "pending", files: [unsent]),
            step("steer", "改为竖屏", "sent", files: [original, correction]),
            step("steer", "未送达的补充", "error", detail: "未送达原因", files: [unsent]),
            step("consult", "改为竖屏", "ok", name: "gpt-fixture", detail: "建议收起侧栏"),
            step("consult", "会诊失败提问", "error", detail: "会诊错误信息"),
            step("consult", "取消的提问", "stopped", detail: "未完成的会诊"),
            step("consult", "仍在会诊", "busy", detail: "流式片段"),
            Step(id: "co", kind: "subagent", body: "核对小屏", name: "test-model", state: "ok", detail: "小屏可滚动", provider: "agy"),
            Step(id: "failed", kind: "subagent", body: "失败任务", name: "test-model", state: "error", detail: "不能转发", provider: "agy"),
            step("text", "已经修改布局"),
            step("steer", "", "sent", files: [samePath, another]),
        ]
        let section = item(first).handoffSection
        var tail = section[...]
        for text in [
            first.prompt, first.assignment!, "最初的判断", "改为竖屏", "ChatGPT · gpt-fixture",
            "建议收起侧栏", "test-model", "小屏可滚动", "已经修改布局", "补充了附件",
        ] {
            guard let range = tail.range(of: text) else { preconditionFailure("Missing or misplaced: \(text)") }
            tail = tail[range.upperBound...]
        }
        precondition(section.components(separatedBy: "改为竖屏").count == 2)
        precondition(first.answer == "最初的判断\n\n已经修改布局")
        precondition(!section.contains("非最终结果") && !section.contains("不能转发"))

        let otherPath = scratch.appendingPathComponent("另一项目").path
        var other = turn(otherPath)
        let foreign = Attachment(kind: "reference", name: "其他.txt", path: otherPath + "/其他.txt")
        other.attachments = [foreign]
        other.blocks = [step("steer", "另一个项目的补充", "sent", files: [foreign])]
        var second = turn(path)
        second.attachments = [original, samePath]
        second.blocks = [step("consult", "请检查日期", detail: "日期正确")]
        let chosen = ws.preset("agy")
        ws.handoff([item(first), item(other), item(second)], to: chosen)
        precondition(ws.current?.id != current.id && ws.current?.pid == current.pid)
        precondition(ws.options.agent == chosen.agent)
        precondition(ws.draft.text.contains("> " + section.replacingOccurrences(of: "\n", with: "\n> ")))
        precondition(ws.draft.attachments == [original, correction, another])
        precondition(ws.draft.text.contains("请检查日期") && ws.draft.text.contains("日期正确"))
        for hidden in [
            bot.memory, bot.instruction, first.native, "工具指令", "工具原始输出", "仍在等待", "未送达的补充", "未送达原因",
            "会诊失败提问", "会诊错误信息", "取消的提问", "未完成的会诊", "仍在会诊", "流式片段", foreign.path,
        ] {
            precondition(!ws.draft.text.contains(hidden), "Unexpected content: \(hidden)")
        }
        let disk = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(disk.pending.isEmpty)
        precondition(disk.sessions.first { $0.id == current.id }?.draft == saved)
        precondition(disk.sessions.first { $0.id == ws.current?.id }?.draft == ws.draft)

        for (phase, reason) in [
            ("queued", "排队中"), ("run", "进行中"), ("offline", "等待重连"),
            ("stopping", "正在停止"), ("cancelled", "已停止"), ("error", "任务失败"),
        ] {
            var partial = turn(path)
            partial.phase = phase
            partial.blocks = [step("text", "执行片段")]
            if phase == "error" { partial.error = "模拟中断" }
            let text = item(partial).handoffSection
            precondition(text.contains(reason) && text.contains("非最终结果") && text.contains("阶段性回复"))
            precondition(text.contains("执行片段") && (phase != "error" || text.contains("模拟中断")))
        }

        // A conflicted merge goes back to its own conversation, with the patches of the blocked text files.
        var blocked = turn(path)
        blocked.sid = current.id
        blocked.provider = current.options.provider
        blocked.botID = current.options.botID
        blocked.mode = .agent
        blocked.merge = "partial"
        blocked.files = [
            Change(path: "Sources/甲.swift", kind: "modified", plus: 3, minus: 1, binary: false),
            Change(path: "图.png", kind: "modified", plus: 0, minus: 0, binary: true),
            Change(path: "Sources/乙.swift", kind: "added", plus: 2, minus: 0, binary: false),
        ]
        blocked.conflicts = ["Sources/甲.swift", "图.png"]
        blocked.written = ["Sources/乙.swift"]
        precondition(blocked.conflictedFiles.map(\.path) == ["Sources/甲.swift"] && ws.canResolveConflicts(blocked))
        for merge in ["undoConflict", "applied", "reverted"] {
            var settled = blocked
            settled.merge = merge
            precondition(settled.conflictedFiles.isEmpty && !ws.canResolveConflicts(settled))
        }
        let draftBefore = ws.draft
        ws.resolveConflicts(blocked)
        precondition(ws.library.pending.count == 1)
        let sent = ws.library.pending[0]
        precondition(sent.sid == current.id && sent.agent == blocked.agent && sent.mode == .agent)
        precondition(sent.prompt.contains("- Sources/甲.swift") && !sent.prompt.contains("图.png"))
        precondition(!sent.prompt.contains("乙.swift"))
        precondition(
            sent.sessionRefs
                == [
                    SessionReference(
                        sid: current.id, kind: "change", title: "Sources/甲.swift", jid: blocked.jid,
                        path: "Sources/甲.swift")
                ])
        precondition(ws.draft == draftBefore && ws.library.sessions.first { $0.id == current.id }?.draft == saved)
        // The first request is still on its way. A second click must not send another.
        precondition(!ws.canResolveConflicts(blocked))
        ws.resolveConflicts(blocked)
        precondition(ws.library.pending.count == 1)
        var many = blocked
        many.sid = ws.current!.id
        many.files = (1...15).map { Change(path: "f\($0).txt", kind: "modified", plus: 1, minus: 1, binary: false) }
        many.conflicts = many.files.map(\.path)
        ws.resolveConflicts(many)
        let bulk = ws.library.pending.last!
        precondition(bulk.sid == many.sid && bulk.sessionRefs?.count == Workspace.conflictPatchLimit)
        precondition(bulk.prompt.contains("- f15.txt") && bulk.prompt.contains("前 12 个文件"))
        print("Team handoff tests passed")
    }

    static func turn(_ project: String) -> Turn {
        Turn(
            jid: Identity.new(), sid: Identity.new(), project: project, prompt: "调整布局", model: "fixture",
            effort: "", mode: .ask, auto: false, attachments: [], started: 1, accepted: 1, ended: 2,
            phase: "done", error: "", blocks: [], liveModel: "", native: "private-session-fixture",
            files: [], conflicts: [], written: [], merge: "none", mergeError: "", branch: "",
            fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
            duration: 0, steps: 0, provider: "deepseek")
    }

    static func item(_ turn: Turn) -> InboxItem {
        InboxIndex(library: Library(), turns: [turn.sid: [turn]]).items[0]
    }

    static func step(
        _ kind: String, _ body: String, _ state: String = "ok", name: String = "", detail: String = "",
        files: [Attachment]? = nil
    ) -> Step {
        Step(id: Identity.new(), kind: kind, body: body, name: name, state: state, detail: detail, attachments: files)
    }
}

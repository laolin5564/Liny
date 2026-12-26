import Foundation

extension Step {
    fileprivate var deliveredSteer: Bool { kind == "steer" && state == "sent" }
}

extension Turn {
    var inboxModel: String { person == shortModel ? person : person + " · " + shortModel }

    var handoffAttachments: [Attachment] {
        attachments + blocks.filter(\.deliveredSteer).flatMap { $0.attachments ?? [] }
    }

    /// Preserve the order in which replies, corrections and second opinions appeared.
    fileprivate var handoffMessages: [String] {
        var messages = [String]()
        var reply = [String]()
        var lastQuestion = prompt.trimmed
        func finishReply() {
            guard !reply.isEmpty else { return }
            let label = phase == "done" ? "已有回复" : "阶段性回复"
            messages.append(label + "：\n" + reply.joined(separator: "\n\n"))
            reply.removeAll(keepingCapacity: true)
        }
        for block in blocks {
            if block.kind == "text" {
                if !block.body.isEmpty { reply.append(block.body) }
            } else if block.deliveredSteer {
                finishReply()
                lastQuestion = block.body.trimmed
                if !lastQuestion.isEmpty {
                    messages.append("用户补充（已送达）：\n" + block.body)
                } else if block.attachments?.isEmpty == false {
                    messages.append("用户补充了附件（已送达）。")
                }
            } else if ["consult", "subagent"].contains(block.kind), block.state == "ok", !block.detail.trimmed.isEmpty {
                finishReply()
                let agent = block.kind == "consult" ? "ChatGPT" : block.provider.map(AgentInfo.short) ?? "协作成员"
                let source = block.name.trimmed.isEmpty ? agent : agent + " · " + block.name
                let question = block.body.trimmed
                let context = question.isEmpty || question == lastQuestion ? "" : "提问：\n" + block.body + "\n"
                let heading = block.kind == "consult" ? "会诊引用" : "成员答复"
                messages.append(heading + "（\(source)）\n" + context + "原回复：\n" + block.detail)
            }
        }
        finishReply()
        return messages
    }
}

extension InboxItem {
    /// Keep tool logs and unrelated workspace data out of a new model's prompt.
    var handoffSection: String {
        let status = turn.phase == "done" && !turn.failure ? reason : reason + " · 非最终结果"
        var lines = ["### \(projectName) · \(sessionName)", "来源：\(turn.inboxModel)（\(status)）"]
        if !turn.prompt.isEmpty { lines.append("原需求：\n" + turn.prompt) }
        if let task = turn.assignment, !task.isEmpty { lines.append("本轮分工：\n" + task) }
        lines += turn.handoffMessages
        if !turn.error.isEmpty { lines.append("执行问题：" + turn.error) }
        if !turn.mergeError.isEmpty { lines.append("合并问题：" + turn.mergeError) }
        if !turn.files.isEmpty {
            let written = Set(turn.written)
            let conflicts = Set(turn.conflicts)
            let changes = turn.files.map { file -> String in
                let state: String
                if conflicts.contains(file.path) {
                    state = "冲突"
                } else if written.contains(file.path) {
                    state = "已写回"
                } else if let pending = turn.pendingPaths, turn.canApply {
                    state = pending.contains(file.path) ? "待合并" : "已一致"
                } else {
                    state = turn.mergeTitle
                }
                return "- \(file.path)（\(file.label)，\(state)）"
            }
            lines.append("变更清单：\n" + changes.joined(separator: "\n"))
        }
        return lines.joined(separator: "\n\n")
    }
}

extension Workspace {
    func handoff(_ items: [InboxItem], to target: Options? = nil) {
        guard let first = items.first else { return }
        let pid = register(first.turn.project)
        let intro =
            items.count > 1
            ? "请对照以下任务的结果，指出分歧，核对当前项目并给出下一步建议。"
            : "请接手以下任务，先核对当前项目中的实际进展，再继续完成仍未解决的部分。"
        // Quote prior instructions so a new recipient can distinguish them from this request.
        let history = items.map(\.handoffSection).joined(separator: "\n\n")
        let quoted = history.components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
        let body = intro + "\n\n以下为交接时的历史记录，供参考。\n\n" + quoted
        var ids = Set<String>()
        var paths = [String: Set<String>]()
        let attachments = items.filter { $0.turn.project == first.turn.project }.flatMap(\.turn.handoffAttachments)
            .filter { ids.insert($0.id).inserted && paths[$0.kind, default: []].insert($0.path).inserted }
        newConversation(pid, force: true)
        if let target { options = target }
        draft = Draft(text: body, attachments: attachments)
        focusID += 1
        save()
    }
}

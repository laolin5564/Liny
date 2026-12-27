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

extension Turn {
    /// Text files whose edits a conflict kept out of the project.
    var conflictedFiles: [Change] {
        guard phase == "done", ["partial", "conflict"].contains(merge) else { return [] }
        let blocked = Set(conflicts)
        return files.filter { blocked.contains($0.path) && !$0.binary }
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
    func forwardResults(_ results: [Turn], to target: Options, in group: GroupSelection? = nil) {
        // Handoff consumes the original turn, names and status, never inbox lanes
        // or file overlaps. Resolve live versions, retaining the user's order.
        let rows: [Turn]
        if let group {
            // A previously opened menu may still refer to a replaced attempt.
            let finished = groupMembers(group).compactMap(\.turn).filter(\.done)
            let bySession = Dictionary(finished.map { ($0.sid, $0) }, uniquingKeysWith: { first, _ in first })
            rows = results.compactMap { requested in
                guard let row = bySession[requested.sid], row.id == requested.id else { return nil }
                return row
            }
        } else {
            rows = results.compactMap { indexedTurn($0.id, in: $0.sid) }
        }
        guard !rows.isEmpty else { return }
        let sessions = Set(rows.map(\.sid)).compactMap { conversation($0) }
        let index = InboxIndex(
            library: Library(projects: library.projects, sessions: sessions),
            turns: Dictionary(grouping: rows, by: \.sid))
        let entries = rows.compactMap { index[$0.id] }
        focusedGroupSheet = nil
        createHandoff(entries, to: target, sourcePID: group?.pid)
    }

    func handoff(_ items: [InboxItem], to target: Options? = nil) {
        createHandoff(items, to: target, sourcePID: nil)
    }

    private func createHandoff(_ items: [InboxItem], to target: Options?, sourcePID: String?) {
        guard let first = items.first else { return }
        let pid = sourcePID ?? register(first.turn.project)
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
        // A scoped team already checked every path against the source project.
        // A manual inbox selection can intentionally span multiple projects.
        let sameProject = items.filter { sourcePID != nil || $0.turn.project == first.turn.project }
        let attachments = sameProject.flatMap(\.turn.handoffAttachments).filter {
            ids.insert($0.id).inserted && paths[$0.kind, default: []].insert($0.path).inserted
        }
        newConversation(pid, force: true)
        if let target { options = target }
        draft = Draft(text: body, attachments: attachments)
        focusID += 1
        save()
    }
}

extension Workspace {
    /// The engine divides one budget among a turn's citations. More patches would each be cut too short to use.
    static let conflictPatchLimit = 12

    func canResolveConflicts(_ turn: Turn) -> Bool {
        !turn.conflictedFiles.isEmpty && !hasRunningTurn(in: turn.sid)
            && !library.pending.contains { $0.sid == turn.sid }
    }

    /// The project already holds the other edit. Send one turn to the conversation that
    /// produced the conflict, so the model redoes its own edit on top, guided by its patches.
    func resolveConflicts(_ turn: Turn) {
        let files = turn.conflictedFiles
        guard !files.isEmpty, let session = library.sessions.first(where: { $0.id == turn.sid }) else { return }
        guard canResolveConflicts(turn) else {
            tell("这个对话还有任务未结束，完成后再试。")
            return
        }
        var options = session.options
        if options.agent != turn.agent || options.botID != turn.botID {
            options = Options(
                mode: turn.mode, model: turn.model, effort: turn.effort, auto: turn.auto, provider: turn.provider,
                botID: turn.botID)
        }
        if options.mode == .ask { options.mode = turn.mode }
        let cited = files.prefix(Self.conflictPatchLimit)
        var lines = ["之前一轮的修改里，下面 \(files.count) 个文件和本机同一位置的改动冲突，没有写入项目："]
        lines += files.map { "- " + $0.path }
        lines.append(
            "这些文件现在是本机版本。请对照引用里的补丁，在本机版本上重新完成那一轮对这些文件的修改，保留本机已有的改动。"
                + "本机已经包含的部分不要重复，其他文件不要改。")
        if cited.count < files.count { lines.append("补丁只引用了前 \(cited.count) 个文件，其余请按那一轮的记录重做。") }
        let refs = cited.map {
            SessionReference(
                sid: turn.sid, kind: SessionReferenceKind.change.rawValue, title: $0.path, jid: turn.jid, path: $0.path)
        }
        do {
            try dispatch(
                content: Draft(text: lines.joined(separator: "\n"), sessionRefs: refs), pid: session.pid, sid: turn.sid,
                recipients: [Recipient(options: options)])
            if library.selected == turn.sid { scrollID += 1 } else { tell("已发到原对话，由 \(turn.person) 处理。") }
        } catch { tell(error.localizedDescription) }
    }
}

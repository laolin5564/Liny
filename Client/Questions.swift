import Foundation

struct ModelQuestion: Codable, Equatable, Identifiable {
    var id, question: String
    var options: [String]
    var delivery: String?
    var allowFreeText: Bool?
    var answer: String?
    var dismissed: Bool?
    var pending: Bool { answer == nil && dismissed != true }
}

struct InboxQuestion: Equatable, Identifiable {
    var id, jid, sid, pid, title, detail, member, project, groupID, kind: String
    var choices: [CodexApproval.Choice]
    var acceptsText: Bool

    var phoneValue: [String: Any] {
        [
            "id": id, "jid": jid, "sid": sid, "pid": pid, "title": title, "detail": detail, "member": member,
            "project": project, "groupID": groupID, "kind": kind, "acceptsText": acceptsText,
            "choices": choices.map { ["id": $0.id, "label": $0.label] },
        ]
    }
}

extension Turn {
    var pendingQuestions: [ModelQuestion] {
        (questions ?? []).filter { $0.pending && ($0.delivery == "live" ? phase == "run" : phase == "done") }
    }
    var needsReply: Bool { !pendingQuestions.isEmpty }

    private var approvalMemberName: String {
        guard let approvalMemberJID,
            let member = blocks.first(where: {
                $0.id == approvalMemberJID && $0.kind == "subagent" && $0.provider == "codex"
            })
        else { return agent == "codex" ? person : "Codex · " + person }
        return memberTitle(member, name: "Codex") + " · 主持人 " + person
    }

    func inboxQuestions(pid: String) -> [InboxQuestion] {
        let name = (project as NSString).lastPathComponent
        if let card = pendingApproval, canCancel, !card.choices.isEmpty {
            return [
                InboxQuestion(
                    id: card.id, jid: id, sid: sid, pid: pid, title: card.title, detail: card.detail,
                    member: approvalMemberName, project: name, groupID: groupID ?? "",
                    kind: "approval", choices: card.choices, acceptsText: false)
            ]
        }
        return pendingQuestions.map { question in
            InboxQuestion(
                id: question.id, jid: id, sid: sid, pid: pid, title: question.question,
                detail: prompt.shortened, member: person, project: name, groupID: groupID ?? "",
                kind: "clarification",
                choices: question.options.enumerated().map { .init(id: String($0.offset), label: $0.element) },
                acceptsText: question.allowFreeText ?? true)
        }
    }
}

struct QuestionReply: Encodable {
    var op = "answerQuestion"
    var ticket = Identity.new()
    var jid, id, requestID: String
    var choice, answer: String?
    var dismiss: Bool
    var memoryRefs: [MemoryReference]
}

@MainActor extension Workspace {
    func answeredThread(_ turn: Turn) -> [Turn] {
        guard turn.questionSource != nil else { return [turn] }
        let history = turns[turn.sid] ?? []
        var chain = [turn]
        var seen: Set<String> = [turn.id]
        while let last = chain.last, let source = last.questionSource, seen.insert(source).inserted,
            let parent = history.first(where: {
                $0.id == source && $0.responseJID == last.id && $0.project == turn.project
            })
        {
            chain.append(parent)
        }
        return chain.reversed()
    }

    var inboxQuestions: [InboxQuestion] {
        let sessions = Dictionary(library.sessions.map { ($0.id, $0.pid) }, uniquingKeysWith: { first, _ in first })
        let rows = turns.values.flatMap { $0.filter { $0.pendingApproval != nil || $0.needsReply } }
        return rows.sorted {
            if ($0.pendingApproval != nil) != ($1.pendingApproval != nil) { return $0.pendingApproval != nil }
            return ($0.started, $0.id) < ($1.started, $1.id)
        }.flatMap { turn in turn.inboxQuestions(pid: sessions[turn.sid] ?? "") }
    }

    func reply(to item: InboxQuestion, choice: String? = nil, answer: String? = nil, dismiss: Bool = false)
        async throws
    {
        guard let source = turns[item.sid]?.first(where: { $0.id == item.jid }),
            source.inboxQuestions(pid: item.pid).contains(item)
        else {
            throw DispatchFailure("问题已处理或已更新。")
        }
        try await sendAnswer(
            for: source, id: item.id, choice: choice, answer: answer, dismiss: dismiss, requestID: Identity.new())
    }

    func sendAnswer(for turn: Turn, id: String, choice: String?, answer: String?, dismiss: Bool, requestID: String)
        async throws
    {
        guard ready else {
            connect()
            throw DispatchFailure("本地服务正在连接，恢复后请重试。")
        }
        guard [choice != nil, answer != nil, dismiss].filter({ $0 }).count == 1,
            !id.isEmpty, answer?.trimmed.isEmpty != true
        else { throw DispatchFailure("请选择一项或输入答复。") }
        let project = library.sessions.first(where: { $0.id == turn.sid }).flatMap { self.project($0.pid) }
        let pending = turn.questions ?? []
        let query =
            answeredThread(turn).map(\.prompt)
            + pending.flatMap { item -> [String] in
                if let text = item.answer { return [item.question, text] }
                guard item.id == id, !dismiss else { return [] }
                let label = choice.flatMap(Int.init).flatMap {
                    item.options.indices.contains($0) ? item.options[$0] : nil
                }
                return [item.question, answer ?? label ?? ""]
            }
        let refs =
            project.flatMap { project -> [MemoryReference]? in
                guard project.matchesFolder(turn.project) else { return nil }
                return memoryReferences(project: project, query: query.joined(separator: "\n"))
            } ?? []
        let reply = QuestionReply(
            jid: turn.id, id: id, requestID: requestID, choice: choice, answer: answer?.trimmed,
            dismiss: dismiss, memoryRefs: refs)
        try await withCheckedThrowingContinuation { continuation in
            pendingAnswers[reply.ticket] = continuation
            bridge.post(reply)
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                self?.expireAnswer(reply.ticket)
            }
        }
    }

    func expireAnswer(_ ticket: String) {
        pendingAnswers.removeValue(forKey: ticket)?.resume(throwing: PendingDispatch.receipt)
    }

    func finishAnswer(_ event: Event) {
        guard let ticket = event.ticket, let pending = pendingAnswers.removeValue(forKey: ticket) else { return }
        if let message = event.message, !message.isEmpty {
            pending.resume(throwing: DispatchFailure(message))
        } else {
            pending.resume()
        }
    }

    func disconnectAnswers() {
        let pending = pendingAnswers
        pendingAnswers.removeAll()
        for continuation in pending.values {
            continuation.resume(throwing: PendingDispatch.disconnected)
        }
    }
}

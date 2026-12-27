import AppKit
import Foundation

/// Exercise the real Mac workspace and phone routes with a disconnected bridge.
/// All records, project paths, commands and receipt identifiers are synthetic.
@main @MainActor
private enum Liny2Tests {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny2-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("Store").path, 1)
        _ = NSApplication.shared
        let fixture = try Fixture(root)
        defer { fixture.ws.close() }
        try await fixture.coldReplay()
        try fixture.restore()
        try await fixture.readFromPhone()
        try fixture.sendFromMac()
        try await fixture.sendFromPhone()
        try await fixture.checkOldRoutes()
        try await fixture.controls()
        try await fixture.missingReceipts()
        print("Liny 2.0 桌面与手机协议通过，覆盖目标、引用、协作、会话摘要及回执")
    }
}

@MainActor
private final class Fixture {
    typealias Row = [String: Any]

    let ws = Workspace()
    let project, other: Project
    let host = Identity.new(), source = Identity.new(), archived = Identity.new()
    let job = Identity.new(), sourceJob = Identity.new(), child = Identity.new()
    let writer = Identity.new(), reviewer = Identity.new(), device = Identity.new()
    let command = "fixture-check --all"
    let prompt = "对照旧答复实现修改，完成后执行验收"
    let options = Options(mode: .agent, model: "alpha", effort: "high", auto: false, provider: "codex", codexAccess: .ask)
    let guest = Options(mode: .edit, model: "gemini-sample", effort: "low", auto: false, provider: "agy")

    init(_ root: URL) throws {
        project = Project(path: root.appendingPathComponent("本次项目").path)
        other = Project(path: root.appendingPathComponent("另一项目").path)
        for p in [project, other] {
            try FileManager.default.createDirectory(at: p.url, withIntermediateDirectories: true)
        }
        ws.library.notifications = false
        ws.library.projects = [project, other]
        ws.library.sessions = [
            Conversation(id: host, pid: project.id, label: "主持", unread: true, options: options),
            Conversation(id: source, pid: other.id, label: "参考", unread: true),
            Conversation(id: archived, pid: other.id, label: "已归档", archived: true),
        ]
        ws.library.selected = host
        ws.library.disabledAgents = ["deepseek"]
        ws.library.defaults.codexAccess = .ask
        for o in [options, guest] {
            let model = ModelChoice(id: o.model, alias: "", title: o.model, efforts: [o.effort])
            ws.localAgents[o.agent] = AgentInfo(
                id: o.agent, title: AgentInfo.name(o.agent), available: true, version: "2.0.0",
                message: "就绪", models: [model], defaultModel: o.model)
        }
    }

    private func decode(_ body: Row) throws -> Event {
        try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: body))
    }

    private func turn(_ jid: String, _ sid: String, _ path: String) -> Row {
        [
            "jid": jid, "sid": sid, "project": path, "prompt": "合成问题", "model": "alpha", "effort": "high",
            "mode": "agent", "auto": false, "attachments": [], "started": 1, "accepted": 2, "ended": 3,
            "phase": "done", "error": "", "liveModel": "alpha", "native": "PRIVATE_SESSION", "files": [],
            "conflicts": [], "written": [], "merge": "none", "mergeError": "", "branch": "",
            "fileCount": 0, "byteCount": 0, "inputTokens": 1, "outputTokens": 1, "cachedTokens": 0,
            "writeTokens": 0, "duration": 900, "steps": 1,
            "blocks": [
                ["id": "text", "kind": "text", "body": "旧项目公开回答", "name": "", "state": "ok", "detail": ""],
            ],
        ]
    }

    private var reference: SessionReference {
        SessionReference(sid: source, kind: "reply", title: "参考回答", jid: sourceJob)
    }

    private var goal: Row {
        [
            "id": Identity.new(), "objective": prompt, "command": command, "round": 2,
            "state": "blocked", "detail": "验收未通过", "canResume": true, "previousJID": Identity.new(),
        ]
    }

    func restore() throws {
        let legacy = try decode(["kind": "turn", "turn": turn(sourceJob, source, other.path)])
        let old = legacy.turn!
        precondition(old.agent == "claude" && old.goal == nil && old.crewMessages == nil && old.sessionRefs == nil)
        ws.receive(legacy)
        let member: Row = [
            "id": child, "kind": "subagent", "body": "编写组件", "name": "gemini-sample", "provider": "agy",
            "state": "ok", "detail": "组件完成", "memberID": writer, "dependencies": [], "writeScopes": ["Sources"],
            "changedPaths": ["Sources/View.swift"], "mergeState": "conflict", "mergeDetail": "需要处理冲突",
            "crewStatus": "已完成", "scopeWarning": "范围重叠",
            "checkID": "check-b", "checkState": "excluded", "checkDetail": "未汇入本轮候选，未参与联合验收",
            "updates": [["id": "step", "kind": "tool", "body": "PRIVATE_COMMAND", "name": "Bash", "state": "ok", "detail": "PRIVATE_RESULT"]],
        ]
        let privateTool: Row = [
            "id": "tool", "kind": "tool", "body": "PRIVATE_COMMAND", "name": "Bash",
            "state": "ok", "detail": "PRIVATE_RESULT", "outputID": Identity.new(),
        ]
        let note: Row = [
            "requestID": Identity.new(), "memberID": writer, "senderID": "host", "text": "优先检查界面",
            "state": "sent", "detail": "已送达", "created": 2,
        ]
        let change: Row = ["path": "Sources/View.swift", "kind": "modified", "plus": 2, "minus": 1, "binary": false]
        var prior = turn(job, host, project.path)
        prior["provider"] = options.agent
        prior["files"] = [change, ["path": "图标.png", "kind": "modified", "plus": 0, "minus": 0, "binary": true]]
        prior["verifications"] = [
            ["id": "check-a", "state": "failed", "command": "one", "source": "a", "host": "Mac", "output": "error", "started": 1, "ended": 2, "exitCode": 1],
            ["id": "check-b", "state": "error", "command": "two", "source": "b", "host": "Mac", "output": "retry", "started": 2, "ended": 3],
        ]
        prior["merge"] = "preview"
        prior["goal"] = goal
        prior["crewMessages"] = [note]
        prior["sessionRefs"] = [
            ["kind": "reply", "sid": source, "jid": sourceJob, "title": "参考回答", "excerpt": "引擎冻结的旧回答"],
        ]
        prior["blocks"] = [member, privateTool]
        let event = try decode(["kind": "turn", "turn": prior])
        let decoded = event.turn!
        precondition(decoded.goal?.round == 2 && decoded.goal?.canResume == true && decoded.failure)
        precondition(decoded.title == "目标需要处理" && decoded.goal?.previousJID != nil)
        precondition(decoded.blocks[0].memberID == writer && decoded.blocks[0].referenceAnswer == "组件完成")
        precondition(decoded.crewMessages?.first?.memberID == writer && decoded.crewMessages?.first?.senderID == "host")
        precondition(decoded.sessionRefs?.first?.id == reference.id)
        var interrupted = prior
        interrupted["interrupted"] = true
        let partial = try decode(["kind": "turn", "turn": interrupted]).turn!
        precondition(partial.failure && partial.title.contains("中断"))
        precondition(ws.phoneTurnStatus(partial) == partial.title)
        var waiting = decoded
        waiting.phase = "run"
        waiting.teamwork = "members"
        waiting.blocks[0].state = "busy"
        waiting.blocks[0].crewStatus = "执行中"
        var peer = waiting.blocks[0]
        peer.id = Identity.new()
        peer.crewStatus = "等待前置任务"
        waiting.blocks.append(peer)
        peer.updates = nil
        precondition(peer.latestUpdate == nil && peer.updateAge(at: .now) == nil)
        precondition(!Draft(text: " \u{3000}\n\r\t").hasContent)
        precondition(Draft(text: "\u{3000}输入\n").hasContent)
        var live = member
        live["state"] = "busy"
        live["updatedAt"] = 1000
        live["updates"] = [
            [
                "id": "u1", "kind": "text", "body": "## 进度\n\n- 已核对 **入口**\n",
                "name": "", "state": "ok", "detail": "",
            ]
        ]
        var running = prior
        running["phase"] = "run"
        running["blocks"] = [live]
        var card = try decode(["kind": "turn", "turn": running]).turn!.blocks[0]
        precondition(card.latestUpdate == "已核对 入口")
        precondition(card.updateAge(at: Date(timeIntervalSince1970: 1003)) == "刚刚更新")
        precondition(card.updateAge(at: Date(timeIntervalSince1970: 1125)) == "2 分钟前更新")
        card.updates!.append(Step(id: "u2", kind: "tool", body: "Sources/View.swift\n其余", name: "Edit", state: "busy", detail: ""))
        precondition(card.latestUpdate == "编辑 Sources/View.swift")
        precondition(waiting.title == "1 人工作中，1 人等待前置任务")
        precondition(waiting.memberTitle(peer, name: "模型") == "模型 2")
        card.updates?[1].body = "\r\n  \r\n入口.swift\r\n" + String(repeating: "日志\n", count: 4096)
        precondition(card.latestUpdate == "编辑 入口.swift")
        _ = card.updates?.removeLast()
        card.updates?[0].body = String(repeating: "前文\n", count: 4096) + "**完成**\r\n```\r\n"
        precondition(card.latestUpdate == "完成")
        card.updates?[0].body = "  ```swift\n```\n  "
        precondition(card.latestUpdate == nil)
        card.updates?[0].body = "\r\n```swift"
        precondition(card.latestUpdate == nil)
        ws.receive(event)

        let journal: Row = ["summary": "保留旧界面，验收待处理。", "sources": [job]]
        ws.receive(try decode(["kind": "journal", "sid": host, "journal": journal]))
        precondition(ws.journals[host]?.sources == [job])
        let deleted = Identity.new()
        ws.library.deletedSessions = [deleted]
        ws.receive(try decode(["kind": "journal", "sid": deleted, "journal": journal]))
        precondition(ws.journals[deleted] == nil)
        ws.ready = true
        precondition(!ws.booted)
    }

    private func get(_ path: String) async throws -> Row {
        let result = try await ws.mobile(method: "GET", path: path, body: [:], device: device)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
        precondition(!text.contains("PRIVATE_") && !text.contains(project.path) && !text.contains(other.path))
        return result
    }

    func readFromPhone() async throws {
        let state = try await get("/state")
        precondition(state["liny2"] as? Bool == true && state["orchestration"] as? Bool == true)
        let providers = state["providers"] as! [Row]
        precondition(providers.compactMap { $0["id"] as? String } == ws.enabledIDs)
        for row in providers {
            let cap = AgentCapabilities.lookup(row["id"] as! String)
            precondition(row["modes"] as? [String] == cap.modes && row["images"] as? Bool == cap.images)
            precondition(row["mcp"] as? Bool == cap.mcp && row["resume"] as? Bool == cap.resume)
            precondition(row["steering"] as? Bool == cap.steering && row["quota"] as? Bool == cap.quota)
        }
        let sessions = state["sessions"] as! [Row]
        let summary = sessions.first { $0["id"] as? String == host }!
        precondition((summary["goal"] as? Row)?["state"] as? String == "blocked")
        precondition(summary["status"] as? String == "目标需要处理")
        let before = ws.library
        let preview = try await get("/sources?id=" + host)
        precondition(ws.library == before && ws.current?.unread == true && preview["team"] == nil)
        precondition((preview["journal"] as? Row)?["sources"] as? [String] == [job])
        let row = (preview["turns"] as! [Row])[0]
        let steps = row["steps"] as! [Row]
        precondition(steps.count == 1 && steps[0]["memberID"] as? String == writer)
        precondition(steps[0]["mergeState"] as? String == "conflict" && steps[0]["state"] as? String == "ok")
        precondition(steps[0]["changedPaths"] as? [String] == ["Sources/View.swift"])
        precondition(steps[0]["writeScopes"] as? [String] == ["Sources"])
        precondition(steps[0]["checkState"] as? String == "excluded" && steps[0]["checkID"] as? String == "check-b")
        precondition((row["files"] as? [Row])?.compactMap { $0["path"] as? String } == ["Sources/View.swift"])
        precondition((row["earlierVerifications"] as? [Row])?.first?["id"] as? String == "check-a")
        precondition((row["verification"] as? Row)?["id"] as? String == "check-b")
        precondition((row["crewMessages"] as? [Row])?.first?["text"] as? String == "优先检查界面")
        precondition((row["sessionRefs"] as? [Row])?.first?["excerpt"] as? String == "引擎冻结的旧回答")
        try await rejects("/sources?id=" + archived, [:], method: "GET")
        let basic = try await get("/session?id=" + host)
        precondition(ws.current?.unread == false && basic["journal"] == nil)
        let collapsed = (basic["turns"] as! [Row])[0]
        precondition(collapsed["sessionRefs"] == nil && collapsed["crewMessages"] == nil)
        let detail = try await get("/session?id=" + host + "&details=1")
        precondition((detail["journal"] as? Row)?["summary"] as? String == ws.journals[host]?.summary)
        precondition(ws.library.sessions.first { $0.id == source }?.unread == true)
    }

    private func checkSubmission(_ submitted: Submission) {
        precondition(submitted.sid == host && submitted.goalCommand == command && submitted.steerTo == nil)
        precondition(submitted.sessionRefs == [reference])
        let members = submitted.members!
        precondition(members.compactMap(\.memberID) == [writer, reviewer])
        precondition(members[0].provider == guest.agent && members[0].followUpJID == child)
        precondition(members[0].writeScopes == ["Sources"] && members[1].dependencies == [writer])
        precondition(members[1].codexAccess == .ask && members[1].writeScopes == ["Tests"])
    }

    func sendFromMac() throws {
        let previous = ws.history[0]
        ws.reuse(previous)
        precondition(ws.draft.sessionRefs?.first?.excerpt == "引擎冻结的旧回答")
        var forged = reference
        forged.excerpt = "来自客户端的伪造正文"
        let first = DraftMember(id: writer, options: guest, assignment: "完善组件", writeScopes: ["Sources"], followUpJID: child)
        let next = DraftMember(id: reviewer, options: options, assignment: "核对组件", dependencies: [writer], writeScopes: ["Tests"])
        ws.draft = Draft(text: prompt, members: [first, next], goalCommand: command, sessionRefs: [forged, reference])
        precondition(ws.draft.needsSeparateTurn && ws.invitesCollaboration)
        for invalid in [" ", "bad\u{0}command"] {
            do {
                try ws.validate(Draft(text: prompt, goalCommand: invalid), for: options, project: project)
                preconditionFailure("接受了无效的验收命令")
            } catch is DispatchFailure {}
        }
        var readOnly = options
        readOnly.mode = .ask
        for (choice, folder) in [(readOnly, project), (options, Project(path: Identity.chat.path))] {
            do {
                try ws.validate(ws.draft, for: choice, project: folder)
                preconditionFailure("持续目标缺少可编辑的项目")
            } catch is DispatchFailure {}
        }
        var active = previous
        active.jid = Identity.new()
        active.started = 4
        active.phase = "run"
        active.canSteer = true
        active.goal?.state = "active"
        active.goal?.canResume = false
        active.teamwork = "members"
        active.blocks[0].id = Identity.new()
        active.blocks[0].state = "busy"
        active.blocks[0].followUpJID = child
        ws.receive(Event(kind: "turn", turn: active))
        let complete = ws.draft
        ws.draft = Draft(text: "继续")
        precondition(ws.steeringTarget == active.id)
        ws.draft.sessionRefs = [reference]
        precondition(ws.steeringTarget == nil)
        ws.draft = Draft(text: "继续", goalCommand: command)
        precondition(ws.steeringTarget == nil)
        ws.draft = complete
        ws.send(steerTo: active.id)
        precondition(ws.draft.isBlank && ws.library.pending.count == 1)
        let submitted = ws.library.pending[0]
        checkSubmission(submitted)
        let saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(saved.pending == [submitted])
        var rejected = submitted
        rejected.rejection = "模拟未发出"
        ws.library.pending[0] = rejected
        ws.editRejected(rejected)
        precondition(ws.library.pending.isEmpty && ws.draft.goalCommand == command && ws.draft.sessionRefs == [reference])
        precondition(ws.draftMembers[0].followUpJID == child && ws.draftMembers[1].dependencies == [writer])
        ws.draftMembers.removeFirst()
        precondition(ws.draftMembers[0].dependencies == [])
        ws.library.selected = source
        ws.draft = Draft(text: "电脑未发的内容")
    }

    private var target: Row {
        ["provider": options.agent, "mode": "agent", "model": options.model, "effort": options.effort]
    }

    private var collaborator: Row {
        [
            "provider": guest.agent, "model": guest.model, "assignment": "完善组件",
            "memberID": writer, "followUpJID": child, "writeScopes": ["Sources"],
        ]
    }

    private var review: Row {
        ["provider": "codex", "assignment": "核对组件", "memberID": reviewer, "dependencies": [writer], "writeScopes": ["Tests"]]
    }

    private var basic: Row {
        ["requestID": Identity.new(), "pid": project.id, "sid": host, "prompt": prompt, "targets": [target], "auto": false]
    }

    private var work: Row {
        let ref = [
            "sid": source, "kind": "reply", "title": "参考回答", "jid": sourceJob, "excerpt": "来自客户端的伪造正文",
        ]
        var body = basic
        body["sessionRefs"] = [ref, ref]
        body["goalCommand"] = command
        body["collaborators"] = [collaborator, review]
        return body
    }

    private func post(_ path: String, _ body: Row, sender: String? = nil) async throws -> Row {
        try await ws.mobile(method: "POST", path: path, body: body, device: sender ?? device)
    }

    private func rejects(_ path: String, _ body: Row, method: String = "POST", line: Int = #line) async throws {
        let before = ws.library
        do {
            _ = try await ws.mobile(method: method, path: path, body: body, device: device)
            preconditionFailure("第 \(line) 行的无效请求被接受")
        } catch is DispatchFailure {
            precondition(before == ws.library && ws.pendingAnswers.isEmpty, "第 \(line) 行遗留了副作用")
        }
    }

    func sendFromPhone() async throws {
        let desktop = ws.current
        var request = work
        // A follow-up is bound to the original child even after its model disappears.
        var original = collaborator
        original["model"] = "retired-model"
        request["collaborators"] = [original, review]
        let reply = try await post("/work", request)
        precondition(ws.library.pending.count == 1 && ws.current == desktop)
        let sent = ws.library.pending[0]
        checkSubmission(sent)
        precondition(reply["sids"] as? [String] == [host] && reply["jids"] as? [String] == [sent.id])
        let saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        let key = device + "/" + (request["requestID"] as! String)
        precondition(saved.mobileReceipts?[key] == PhoneReceipt(sids: [host], jids: [sent.id]))
        precondition(saved.pending == [sent])
        let duplicate = try await post("/work", request)
        precondition(duplicate["jids"] as? [String] == [sent.id] && ws.library.pending == [sent])
        let another = try await post("/work", request, sender: Identity.new())
        precondition(another["jids"] as? [String] != [sent.id] && ws.library.pending.count == 2)
        var acknowledged = ws.turns[host]![0]
        acknowledged.jid = sent.id
        acknowledged.started = 8
        acknowledged.phase = "queued"
        acknowledged.blocks = []
        acknowledged.goal?.state = "active"
        ws.receive(Event(kind: "turn", turn: acknowledged))
        let before = ws.library
        let replay = try await post("/work", request)
        precondition(replay["jids"] as? [String] == [sent.id] && before == ws.library)
        precondition(!ws.library.pending.contains(sent) && ws.current == desktop)
    }

    func checkOldRoutes() async throws {
        _ = try await post("/send", basic)
        precondition(ws.library.pending.last?.goalCommand == nil && ws.library.pending.last?.sessionRefs == nil)
        let oldGuest: Row = ["provider": "agy", "assignment": "沿用旧版协作"]
        var compose = basic
        compose["collaborators"] = [oldGuest]
        _ = try await post("/compose", compose)
        precondition(ws.library.pending.last?.members?.first?.assignment == "沿用旧版协作")
        for key in ["goalCommand", "sessionRefs"] {
            var old = basic
            old[key] = work[key]
            try await rejects("/send", old)
            old["collaborators"] = [oldGuest]
            try await rejects("/compose", old)
        }
        for key in ["memberID", "followUpJID", "dependencies", "writeScopes"] {
            var unsupported = basic
            var guestRow = oldGuest
            guestRow[key] = key == "dependencies" ? review[key] : collaborator[key]
            unsupported["collaborators"] = [guestRow]
            try await rejects("/compose", unsupported)
            var hostRow = target
            hostRow[key] = guestRow[key]
            var invalidHost = basic
            invalidHost["targets"] = [hostRow]
            try await rejects("/send", invalidHost)
            try await rejects("/work", invalidHost)
        }
        var duplicate = work
        duplicate["collaborators"] = [collaborator, collaborator]
        try await rejects("/work", duplicate)
        var anotherConversation = work
        anotherConversation["pid"] = other.id
        anotherConversation["sid"] = source
        anotherConversation["sessionRefs"] = nil
        try await rejects("/work", anotherConversation)
        let badMetadata: [(String, Any)] = [
            ("memberID", "bad"), ("memberID", Identity.new()), ("provider", "codex"), ("followUpJID", 7),
            ("dependencies", ["bad"]), ("writeScopes", [2]),
        ]
        for (key, value) in badMetadata {
            var bad = work
            var item = collaborator
            item[key] = value
            bad["collaborators"] = [item]
            try await rejects("/work", bad)
        }
        var invalid = work
        invalid["steerTo"] = Identity.new()
        try await rejects("/work", invalid)
        invalid = work
        invalid["targets"] = [["provider": "codex", "mode": "ask"]]
        try await rejects("/work", invalid)
        invalid = work
        invalid["requestID"] = "not-an-id"
        try await rejects("/work", invalid)
        invalid = work
        invalid["sessionRefs"] = [["kind": "reply", "sid": archived, "jid": sourceJob, "title": "已归档"]]
        try await rejects("/work", invalid)
        ws.library.sessions[1].archived = true
        let archivedSource = try await get("/sources?id=" + host)
        let rows = archivedSource["turns"] as! [Row]
        precondition((rows[0]["sessionRefs"] as? [Row])?.first?["excerpt"] as? String == "引擎冻结的旧回答")
    }

    private func action(_ item: Row, error: String? = nil) async throws {
        let ws = self.ws
        let responder = Task { @MainActor in
            while ws.pendingAnswers.isEmpty && !Task.isCancelled { await Task.yield() }
            guard !Task.isCancelled, let ticket = ws.pendingAnswers.keys.first else { return false }
            ws.receive(Event(kind: "controlReceipt", ticket: Identity.new()))
            precondition(ws.pendingAnswers[ticket] != nil)
            ws.receive(Event(kind: "controlReceipt", message: error, ticket: ticket))
            return true
        }
        defer { responder.cancel() }
        do {
            let response = try await post("/action", item)
            precondition(error == nil && response["ok"] as? Bool == true)
        } catch let failure as DispatchFailure {
            precondition(error != nil && failure.errorDescription == error)
        }
        responder.cancel()
        let acknowledged = await responder.value
        precondition(acknowledged && ws.pendingAnswers.isEmpty)
    }

    func controls() async throws {
        let active = ws.phoneActiveTurn(host)!
        let request = WorkControl(op: "crew", jid: active.id, action: "message", memberID: writer, text: "检查边界")
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as! Row
        precondition(encoded["memberID"] as? String == writer && encoded["jid"] as? String == active.id)
        precondition(encoded["requestID"] as? String == request.requestID && encoded["ticket"] as? String == request.ticket)
        let message: Row = [
            "id": active.id, "action": "messageMember", "requestID": request.requestID,
            "memberID": writer, "text": "检查边界",
        ]
        // A lost engine connection after dispatch is not an explicit refusal.
        let disconnect = Task { @MainActor [ws] in
            while ws.pendingAnswers.isEmpty && !Task.isCancelled { await Task.yield() }
            if !Task.isCancelled { ws.disconnectAnswers() }
        }
        defer { disconnect.cancel() }
        do {
            _ = try await post("/action", message)
            preconditionFailure("引擎断开后不可把未确认请求视作成功")
        } catch PendingDispatch.disconnected {
            precondition(ws.pendingAnswers.isEmpty)
        }
        await disconnect.value
        try await action(message)
        try await action(["id": active.id, "action": "addMember", "requestID": Identity.new(), "member": review])
        try await action(["id": active.id, "action": "pauseGoal", "requestID": Identity.new()])
        try await action(["id": job, "action": "resumeGoal", "requestID": Identity.new(), "text": "继续"])
        var late = message
        late["requestID"] = Identity.new()
        try await action(late, error: "成员已完成")
        var bad = message
        bad["text"] = " "
        try await rejects("/action", bad)
        bad = message
        bad["memberID"] = "bad"
        try await rejects("/action", bad)
        try await rejects("/action", ["id": job, "action": "resumeGoal"])
        try await suggestedSplit()
    }

    private func suggestedSplit() async throws {
        let guest = ws.enabledIDs.first { $0 != options.agent }!
        let off = AgentInfo.ids.first { !ws.isEnabled($0) }
        func deliver(_ state: String, _ providers: [String], phase: String = "done") throws {
            let current = ws.turns[host]!.first { $0.jid == job }!
            var row = try JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as! Row
            row["phase"] = phase
            row["teamProposal"] = [
                "id": "p", "task": "拆开做", "host": "", "state": state,
                "members": providers.map {
                    ["memberID": Identity.new(), "provider": $0, "assignment": "PRIVATE_ASSIGNMENT", "writeScopes": [], "dependencies": []] as Row
                },
            ] as Row
            ws.receive(try decode(["kind": "turn", "turn": row]))
        }
        func shown() async throws -> [Row]? {
            let rows = try await get("/sources?id=" + host)["turns"] as! [Row]
            return (rows.first { $0["id"] as? String == job }!["teamProposal"] as? Row)?["members"] as? [Row]
        }
        let start: Row = ["id": job, "action": "startTeam", "requestID": Identity.new()]
        try deliver("open", [guest], phase: "run")
        let running = try await shown()
        precondition(running == nil)
        try await rejects("/action", start)
        try deliver("open", [])
        let empty = try await shown()
        precondition(empty == nil)
        try await rejects("/action", start)
        try deliver("open", [guest, guest])
        let members = try await shown()!
        precondition(members.count == 2 && members.allSatisfy { $0["provider"] as? String == guest && $0["enabled"] as? Bool == true })
        precondition(members.allSatisfy { $0.count == 2 })
        try await rejects("/action", ["id": job, "action": "startTeam"])
        try await action(start)
        try await action(start, error: "协作未开始")
        if let off {
            try deliver("open", [guest, off])
            let mixed = try await shown()!
            precondition(mixed.last?["enabled"] as? Bool == false)
            try await rejects("/action", start)
        }
        try deliver("started", [guest])
        let settled = try await shown()
        let repeated = try await post("/action", start)
        precondition(settled == nil && repeated["ok"] as? Bool == true && ws.pendingAnswers.isEmpty)
        try deliver("dismissed", [guest])
        let ignored = try await shown()
        precondition(ignored == nil)
        try await rejects("/action", start)
    }
}

private extension Fixture {
    func coldReplay() async throws {
        let before = ws.library
        defer { ws.library = before; ws.ready = false }
        precondition(!ws.ready && ws.turns.isEmpty && ws.conversation(host)?.unread == true)
        var steer = basic
        steer["steerTo"] = job
        var bot = basic
        bot["targets"] = [["botID": Identity.new()]]
        let follow = work
        for (route, request) in [("/compose", steer), ("/work", follow), ("/send", bot)] {
            do {
                _ = try await post(route, request)
                preconditionFailure("重放完成前无法校验原任务和团队配置")
            } catch PendingDispatch.restoring {
                precondition(ws.library == before)
            }
        }
        let key = device + "/" + (follow["requestID"] as! String)
        ws.library.mobileReceipts = [key: PhoneReceipt(sids: [host], jids: [job])]
        let accepted = try await post("/work", follow)
        precondition(accepted["jids"] as? [String] == [job] && ws.library.pending == before.pending)
        ws.library = before
        for (method, path) in [
            ("GET", "/state?knownProviders=" + Identity.new()),
            ("GET", "/session?id=" + host + "&details=1&knownTurns=" + Identity.new()),
            ("GET", "/sources?id=" + source), ("POST", "/answer"), ("POST", "/action"),
        ] {
            do {
                _ = try await ws.mobile(method: method, path: path, body: [:], device: device)
                preconditionFailure("回放完成前传出了不完整的对话")
            } catch {
                let reply = PhoneLink.failureReply(error, fallback: "失败")
                precondition(reply.status == 503 && reply.body["retryable"] as? Bool == true)
                precondition(reply.body["message"] is String && reply.body["error"] == nil)
                precondition(reply.body["questions"] == nil && reply.body["turns"] == nil)
                precondition(ws.library == before && ws.pendingAnswers.isEmpty)
            }
        }
        ws.ready = true
        let catalog = try await get("/state")
        let empty = try await get("/session?id=" + host)
        precondition((catalog["questions"] as? [Row])?.isEmpty == true)
        precondition((empty["turns"] as? [Row])?.isEmpty == true)
        precondition(ws.conversation(host)?.unread == false && ws.conversation(source)?.unread == true)
    }

    func missingReceipts() async throws {
        let ws = self.ws
        let question = Identity.new()
        var original = ws.indexedTurn(job, in: host)!
        original.questions = [ModelQuestion(id: question, question: "继续吗？", options: [])]
        ws.receive(Event(kind: "turn", turn: original))
        let answer: Row = ["jid": job, "id": question, "requestID": Identity.new(), "answer": "继续"]
        let message: Row = [
            "id": ws.phoneActiveTurn(host)!.id, "action": "messageMember",
            "memberID": writer, "requestID": Identity.new(), "text": "检查中文路径",
        ]
        enum Outcome: Equatable { case timeout, disconnected, rejected, accepted }
        func request(_ path: String, _ value: Row, _ outcome: Outcome) async throws {
            let kind = path == "/answer" ? "answerReceipt" : "controlReceipt"
            let responder = Task { @MainActor in
                while ws.pendingAnswers.isEmpty && !Task.isCancelled { await Task.yield() }
                guard !Task.isCancelled, let ticket = ws.pendingAnswers.keys.first else { return false }
                switch outcome {
                case .timeout: ws.expireAnswer(ticket)
                case .disconnected: ws.disconnectAnswers()
                case .rejected:
                    // Rejection with exactly the same text must not be mistaken for a timeout.
                    ws.receive(Event(kind: kind, message: PendingDispatch.receipt.localizedDescription, ticket: ticket))
                case .accepted: ws.receive(Event(kind: kind, ticket: ticket))
                }
                // Delayed receipt or timeout after resolution must be harmless.
                ws.receive(Event(kind: kind, ticket: ticket))
                ws.expireAnswer(ticket)
                return true
            }
            defer { responder.cancel() }
            do {
                let response = try await post(path, value)
                precondition(outcome == .accepted && response["ok"] as? Bool == true)
            } catch {
                let reply = PhoneLink.failureReply(error, fallback: "失败")
                switch outcome {
                case .timeout, .disconnected:
                    precondition(reply.status == 503 && reply.body["retryable"] as? Bool == true)
                case .rejected:
                    precondition(reply.status == 400 && reply.body["retryable"] == nil)
                case .accepted: throw error
                }
            }
            responder.cancel()
            let handled = await responder.value
            precondition(handled && ws.pendingAnswers.isEmpty)
        }
        for (path, body) in [("/answer", answer), ("/action", message)] {
            try await request(path, body, .timeout)
            try await request(path, body, .disconnected)
            try await request(path, body, .accepted)
            try await request(path, body, .rejected)
        }

        // Unlike first replay, a warm bridge outage retains the last complete snapshot.
        ws.receive(Event(kind: "ready"))
        ws.ready = false
        defer { ws.ready = true }
        let catalog = try await get("/state")
        let rows = catalog["questions"] as! [Row]
        precondition(rows.contains { $0["id"] as? String == question && $0["jid"] as? String == job })
    }
}

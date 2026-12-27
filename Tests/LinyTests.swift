import AppKit
import Foundation

@MainActor
@main
enum LinyTests {
    static func main() async throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("Liny-\(Identity.new())", isDirectory: true)
        let folder = scratch.appendingPathComponent("Project", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        setenv("MINICODE_HOME", scratch.appendingPathComponent("state").path, 1)
        _ = NSApplication.shared
        let ws = Workspace()
        ws.ready = true  // No boot, process or network. Test the exact durable outbox.
        ws.library.notifications = false
        ws.openProject(folder)
        let sid = ws.current!.id
        let pid = ws.current!.pid
        ws.draft.text = "我还没写完"
        var bot = ws.bots[1]
        bot.memory = "保留数据结构"
        ws.saveBot(bot)
        ws.options = ws.botOptions(bot)
        ws.options.auto = false
        let session = ws.current!
        let spec = Routine(sid: sid, name: "审查", prompt: "检查改动", schedule: .interval(minutes: 20))
        ws.saveRoutine(spec)
        let firstDate = ws.routines[0].next
        ws.newConversation(pid, force: true)
        ws.draft.text = "另一个项目草稿"
        let otherSID = ws.current!.id

        ws.runRoutines(at: firstDate.addingTimeInterval(-1))
        precondition(ws.library.pending.isEmpty)
        let late = firstDate.addingTimeInterval(3601)
        let alarm = ws.routines[0]
        ws.runRoutines(at: late)
        for _ in 0..<100 { ws.runRoutines(at: late) }
        precondition(ws.library.pending.count == 1)
        let request = ws.library.pending[0]
        precondition(request.jid == alarm.nextJobID && request.jid != ws.routines[0].nextJobID)
        // Replay the alarm after restoring the previous schedule over an existing outbox.
        ws.library.schedules = [alarm]
        ws.runRoutines(at: late)
        precondition(ws.library.pending == [request])
        // If the outbox was also rolled back, the engine still sees the original job id.
        ws.library.pending = []
        ws.library.schedules = [alarm]
        ws.runRoutines(at: late)
        precondition(ws.library.pending == [request])
        precondition(request.sid == sid && request.prompt == "检查改动")
        precondition(request.provider == "codex" && request.mode == .ask && !request.auto)
        precondition(request.botName == bot.name && request.instruction!.contains(bot.memory))
        precondition(ws.current?.id == otherSID && ws.draft.text == "另一个项目草稿")
        precondition(ws.routines[0].last == late && ws.routines[0].next == late.addingTimeInterval(1200))
        precondition(ws.library.sessions.first(where: { $0.id == sid })?.draft == session.draft)
        var disabled = ws.routines[0]
        disabled.enabled = false
        ws.saveRoutine(disabled)
        ws.runRoutines(at: late.addingTimeInterval(3600))
        precondition(ws.library.pending.count == 1)
        ws.runNow(disabled.id)
        precondition(ws.library.pending.last?.jid != request.jid && ws.routines[0].nextJobID == disabled.nextJobID)
        precondition(ws.library.pending.count == 2 && !ws.routines[0].enabled && ws.routines[0].next == disabled.next)
        let before = ws.library.pending
        let stored = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(stored.pending == before && stored.schedules == ws.routines)
        let moved = scratch.appendingPathComponent("library-save")
        try fm.moveItem(at: Identity.libraryURL, to: moved)
        try fm.createDirectory(at: Identity.libraryURL, withIntermediateDirectories: true)
        ws.runNow(disabled.id)
        precondition(ws.library.pending == before && ws.routines == stored.schedules)
        precondition(!ws.removeRoutine(disabled.id) && ws.routines == stored.schedules)
        precondition(!ws.saveRoutine(spec) && ws.routines == stored.schedules)
        try fm.removeItem(at: Identity.libraryURL)
        try fm.moveItem(at: moved, to: Identity.libraryURL)
        ws.removeRoutine(disabled.id)
        precondition(ws.routines.isEmpty)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let clock = ISO8601DateFormatter()
        let friday = clock.date(from: "2026-12-25T01:00:00Z")!
        let monday = clock.date(from: "2026-12-28T01:00:00Z")!
        let weekdays = RoutineSchedule.weekdays(hour: 9, minute: 0)
        precondition(weekdays.following(friday, calendar: calendar) == monday)
        precondition(weekdays.following(friday.addingTimeInterval(-1), calendar: calendar) == friday)
        precondition(
            RoutineSchedule.daily(hour: 9, minute: 0).following(friday, calendar: calendar)
                == friday.addingTimeInterval(86400))

        let review = ws.suggestedTeams.first { $0.id == "review" }!
        precondition(review.members.count == 3 && review.members.allSatisfy { $0.options.mode == .ask })
        let mine = [Recipient(options: session.options, assignment: "我的职责")]
        precondition(ws.saveTeamPreset(name: "  检查  ", members: review.members))
        precondition(ws.saveTeamPreset(name: "检查", members: mine))
        precondition(ws.teamPresets.count == 1 && ws.restoreMembers(ws.teamPresets[0])[0].assignment == "我的职责")
        let storedTeams = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(storedTeams.teams == ws.teamPresets)
        let receipt = try ws.dispatch(
            content: Draft(text: "找出问题"), pid: pid, sid: nil,
            recipients: [
                Recipient(options: session.options, assignment: "读代码"),
                Recipient(options: Options(), assignment: "检查边界"),
            ])
        let batch = Array(ws.library.pending.suffix(2))
        precondition(batch.map(\.sid) == receipt.sids && batch[0].sid != batch[1].sid)
        precondition(batch[0].groupID != nil && batch[0].groupID == batch[1].groupID)
        precondition(batch[0].instruction!.contains("读代码") && batch[1].instruction!.contains("检查边界"))
        precondition(batch[0].provider == "codex" && batch[1].provider == "claude")
        precondition(batch.map(\.assignment) == ["读代码", "检查边界"])
        let attachment = Attachment(kind: "image", name: "截图.png", path: folder.appendingPathComponent("截图.png").path)
        for (i, job) in batch.enumerated() {
            let t = Turn(
                jid: job.id, sid: job.sid, project: job.project, prompt: job.prompt, model: job.model,
                effort: job.effort, mode: job.mode, auto: job.auto, attachments: [attachment], started: Double(i + 1),
                accepted: 0, ended: Double(i + 2), phase: "done", error: "",
                blocks: [
                    Step(id: "a", kind: "text", body: "第\(i)份建议", name: "", state: "done", detail: ""),
                    Step(id: "b", kind: "tool", body: "tool-only", name: "Read", state: "ok", detail: ""),
                ],
                liveModel: job.model, native: "",
                files: [Change(path: "app.swift", kind: "modified", plus: 2, minus: 1, binary: false)],
                conflicts: [], written: [], merge: "preview", mergeError: "", branch: "",
                fileCount: 1, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
                duration: 0,
                steps: 2, provider: job.provider, botID: job.botID, botName: job.botName, groupID: job.groupID,
                assignment: job.assignment)
            ws.receive(Event(kind: "turn", turn: t))
        }
        let index = InboxIndex(library: ws.library, turns: ws.turns)
        precondition(index.items.allSatisfy { $0.overlaps == ["app.swift"] })
        precondition(index.matching(lane: .attention, query: "代码审查 app.swift").count == 1)
        ws.handoff(index.items, to: ws.preset("agy"))
        precondition(ws.current?.pid == pid && ws.current?.id != otherSID && ws.options.agent == "agy")
        precondition(ws.draft.text.contains("第0份建议") && ws.draft.text.contains("第1份建议"))
        precondition(ws.draft.text.contains("检查边界") && !ws.draft.text.contains(bot.memory))
        precondition(ws.draft.text.contains("app.swift") && !ws.draft.text.contains("tool-only"))
        precondition(ws.draft.attachments == [attachment] && ws.library.pending == before)
        precondition(ws.library.sessions.first(where: { $0.id == otherSID })?.draft.text == "另一个项目草稿")
        let lines = ReviewLine.parse("@@ -1 +1 @@\n-old\n+new")
        var note = ReviewNote(file: "app.swift", rows: lines, index: 2)!
        note.message = "保留旧值"
        ws.library.reviewNotes.set(note, for: batch[0].id)
        precondition(ws.save())
        let reloaded = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(reloaded.reviewNotes[batch[0].id] == [note])
        // A mobile send and a transport retry should leave the open handoff draft intact.
        let handoff = ws.draft
        let phone = Identity.new()
        let payload: [String: Any] = [
            "requestID": Identity.new(), "pid": pid, "prompt": "手机提交的评审", "auto": false,
            "targets": [["botID": bot.id], ["provider": "agy", "mode": "ask"]],
        ]
        let selected = ws.library.selected
        let total = ws.library.pending.count
        let send = try await ws.mobile(method: "POST", path: "/send", body: payload, device: phone)
        let retry = try await ws.mobile(method: "POST", path: "/send", body: payload, device: phone)
        precondition((send["jids"] as? [String]) == (retry["jids"] as? [String]))
        precondition(ws.library.pending.count == total + 2 && ws.draft == handoff && selected == ws.library.selected)
        let groups = Set(ws.library.pending.suffix(2).compactMap(\.groupID))
        precondition(groups.count == 1 && ws.library.pending.suffix(2).allSatisfy { !$0.auto })
        let overview = try await ws.mobile(method: "GET", path: "/state", body: [:], device: phone)
        let sessions = overview["sessions"] as! [[String: Any]]
        let synced = sessions.filter { $0["groupID"] as? String == groups.first }
        precondition(synced.count == 2)
        precondition(synced.contains { $0["botID"] as? String == bot.id })
        ws.library.defaults = ws.botOptions(bot)
        bot.options = Options(mode: .ask, model: "", effort: "", provider: "agy")
        ws.saveBot(bot)
        let resolved = try ws.routineOptions(session).get()
        precondition(resolved.agent == "agy" && ws.library.defaults.agent == "agy" && !resolved.auto)
        ws.newConversation(pid, force: true)
        let reserved = ws.current!.id
        var blank = Routine(sid: reserved, name: "工作日检查", prompt: "检查", schedule: weekdays)
        blank.enabled = false
        precondition(ws.saveRoutine(blank))
        ws.adoptDefaults(ws.options, Options())
        precondition(ws.options.agent == "agy")
        ws.newConversation(pid)
        precondition(ws.current!.id != reserved)
        let source = ws.current!.id
        let slot = Attachment(id: attachment.id, kind: "importing", name: attachment.name, path: "")
        ws.draft = Draft(text: "检查截图", attachments: [slot])
        ws.prepareTeam()
        var team = ws.teamDraft!
        team.members[0].assignment = "检查配色"
        ws.draft.attachments = [attachment]
        try ws.runTeam(team)
        precondition(ws.library.pending.suffix(2).allSatisfy { $0.attachments == [attachment] })
        precondition(ws.library.sessions.first { $0.id == source }!.draft.isBlank)
        let offset = ws.library.pending.count - 2
        ws.library.pending[offset].rejection = "测试退件"
        ws.editRejected(ws.library.pending[offset])
        precondition(ws.draft.text.contains("检查配色") && ws.draft.text.contains("检查截图"))
        precondition(!ws.draft.text.contains(bot.memory))
        let oldDraft = ws.draft
        let tabs = [source, reserved, ws.current!.id]
        precondition(Set(tabs).count == 3)
        ws.library.tabOrder = tabs
        ws.closeNeighbors(of: reserved, rightOnly: true)
        precondition(ws.openTabs.map(\.id) == Array(tabs.prefix(2)) && ws.current?.id == reserved)
        precondition(ws.lastClosedTab == tabs.last)
        // The default is sparse. Custom choices, including older layouts, round-trip unchanged.
        precondition(SidebarTool.allCases.filter(ws.shows) == [.inbox])
        ws.setSidebarTool(.board, visible: true)
        ws.setSidebarTool(.inbox, visible: false)
        ws.library = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(ws.library))
        precondition(SidebarTool.allCases.filter(ws.shows) == [.board])
        ws.library.hiddenTools = ["手机控制"]
        ws.library = try JSONDecoder().decode(Library.self, from: JSONEncoder().encode(ws.library))
        ws.reopenTab()
        precondition(ws.openTabs.map(\.id) == tabs && ws.draft == oldDraft && ws.library.hiddenTools == ["手机控制"])
        precondition(!ws.shows(.phone) && ws.shows(.bots) && ws.shows(.tools))
        ws.library.hiddenTools = nil
        precondition(SidebarTool.allCases.filter(ws.shows) == [.inbox])
        ws.closeNeighbors(of: source, rightOnly: false)
        precondition(ws.openTabs.map(\.id) == [source] && ws.lastClosedTab == tabs.last)
        ws.archive(tabs.last!)
        precondition(ws.lastClosedTab == reserved)
        ws.reopenTab()
        let page = URL(string: "http://localhost:1234")!
        ws.openWeb(page)
        ws.select(source)
        precondition(ws.previewURL == page && ws.webOpen)
        ws.toggleInspector()
        precondition(!ws.webOpen && ws.inspectorVisible)
        ws.toggleWeb()
        precondition(ws.previewURL == page && ws.webOpen && !ws.inspectorVisible)
        ws.openProject(scratch)
        precondition(!ws.webOpen && ws.previewURL == nil && !ws.inspectorVisible)
        ws.settingsPage = .bots
        ws.startBot(bot, new: true)
        precondition(ws.settingsPage == nil && ws.current?.options.botID == bot.id)
        let botSession = ws.current?.id
        ws.settingsPage = .bots
        ws.startBot(bot)
        precondition(ws.settingsPage == nil && ws.current?.id == botSession)
        try await checkDisabledAgents(ws, bot: bot)
        let completed = ws.turns[batch[0].sid]!.first!
        try await checkAnswerReceipts(ws, sample: completed)
        try checkWakeBatch(ws, completed: completed)
        ws.close()
        print(
            "Liny tests passed: schedules, durable queue, Bot roles, comparison, handoff, reviews, tabs, preview state"
        )
    }

    static func checkDisabledAgents(_ ws: Workspace, bot: BotProfile) async throws {
        let session = ws.current!
        let direct = Recipient(options: ws.preset("claude"), assignment: "确认结果")
        let member = Recipient(options: ws.botOptions(bot), assignment: "检查输入")
        let template = TeamPreset(name: "保留分工", members: [direct, member])
        precondition(ws.saveTeamPreset(name: template.name, members: template.members))
        let alarm = Routine(sid: session.id, name: "检查", prompt: "运行检查", schedule: .interval(minutes: 5))
        precondition(ws.saveRoutine(alarm))
        let first = ws.routines.first { $0.id == alarm.id }!
        let originallyEnabled = ws.enabledIDs
        ws.setEnabled(bot.options.agent, false)
        precondition(ws.restoreMembers(template) == [direct])
        precondition(!ws.suggestedTeams.contains { $0.id == "review" })
        precondition(ws.teamPresets.last?.members == template.members)
        guard case .failure(let error) = ws.routineOptions(session) else {
            preconditionFailure("disabled agent resolved for a routine")
        }
        precondition(error.localizedDescription.contains("已停用"))
        let pending = ws.library.pending
        precondition(!ws.runNow(alarm.id))
        precondition(!ws.runRoutines(at: first.next))
        let skipped = ws.routines.first { $0.id == alarm.id }!
        precondition(skipped.enabled && skipped.last == nil && skipped.next > first.next)
        precondition(skipped.nextJobID != first.nextJobID && ws.library.pending == pending)

        for id in ws.enabledIDs { ws.setEnabled(id, false) }
        let phone = Identity.new()
        let catalog = try await ws.mobile(method: "GET", path: "/state", body: [:], device: phone)
        precondition((catalog["providers"] as! [[String: Any]]).isEmpty)
        precondition((catalog["bots"] as! [[String: Any]]).isEmpty)
        precondition((catalog["sessions"] as! [[String: Any]]).contains { $0["id"] as? String == session.id })
        precondition(ws.suggestedTeams.isEmpty && ws.restoreMembers(template).isEmpty)
        for target in [["botID": bot.id], ["provider": "claude"]] {
            let payload: [String: Any] = [
                "requestID": Identity.new(), "pid": session.pid, "sid": session.id, "prompt": "继续", "targets": [target],
            ]
            do {
                _ = try await ws.mobile(method: "POST", path: "/send", body: payload, device: phone)
                preconditionFailure("disabled agent or Bot accepted a mobile request")
            } catch is DispatchFailure {}
        }
        precondition(ws.library.pending == pending && ws.current == session)
        for id in originallyEnabled { ws.setEnabled(id, true) }
        precondition(ws.restoreMembers(template) == template.members)
        precondition(!ws.runRoutines(at: first.next))
        precondition(ws.runRoutines(at: skipped.next))
        precondition(ws.library.pending.count == pending.count + 1)
        precondition(ws.library.pending.last?.jid == skipped.nextJobID && ws.library.pending.last?.botID == bot.id)
    }
}

private extension LinyTests {
    static func checkAnswerReceipts(_ ws: Workspace, sample: Turn) async throws {
        var turn = sample
        let qid = Identity.new()
        turn.questions = [ModelQuestion(id: qid, question: "封面用什么颜色？", options: [])]
        ws.receive(Event(kind: "turn", turn: turn))
        let question = ws.inboxQuestions.first { $0.id == qid }!
        let body = ["jid": turn.id, "id": qid, "answer": "雾蓝色", "requestID": Identity.new()]
        let device = Identity.new()
        // Observe registrations on the disconnected bridge before injecting out-of-order receipts.
        @MainActor func nextTicket(excluding previous: String? = nil) async -> String {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if let key = ws.pendingAnswers.keys.first(where: { $0 != previous }) { return key }
                await Task.yield()
            }
            preconditionFailure("答复未进入待回执队列")
        }

        let mac = Task { @MainActor in try await ws.reply(to: question, answer: "栗红色") }
        let macTicket = await nextTicket()
        let phone = Task { @MainActor in
            let result = try await ws.mobile(method: "POST", path: "/answer", body: body, device: device)
            return result["ok"] as? Bool == true
        }
        let phoneTicket = await nextTicket(excluding: macTicket)
        precondition(ws.pendingAnswers.count == 2)
        turn.questions?[0].answer = "雾蓝色"
        ws.receive(Event(kind: "turn", turn: turn))
        ws.receive(Event(kind: "answerReceipt", message: "", ticket: phoneTicket))
        ws.receive(Event(kind: "answerReceipt", message: "重复回执", ticket: phoneTicket))
        precondition(ws.pendingAnswers.count == 1 && ws.pendingAnswers[macTicket] != nil)
        let rejected = "问题已处理或状态已更新，请刷新。"
        ws.receive(Event(kind: "answerReceipt", message: rejected, ticket: macTicket))
        ws.receive(Event(kind: "answerReceipt", message: "", ticket: macTicket))
        let accepted = try await phone.value
        precondition(accepted && ws.pendingAnswers.isEmpty)
        do {
            try await mac.value
            preconditionFailure("Mac 抢答不应收到手机的成功回执")
        } catch let error as DispatchFailure {
            precondition(error.errorDescription == rejected)
        }
        precondition(!ws.inboxQuestions.contains { $0.id == qid })
        precondition(ws.turns[turn.sid]?.first { $0.id == turn.id }?.questions?.first?.answer == "雾蓝色")
    }

    static func checkWakeBatch(_ ws: Workspace, completed: Turn) throws {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = .current
        let wake = local.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 10))!
        let tomorrow = local.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 9))!
        var legacy = Routine(sid: completed.sid, name: "旧计划", prompt: "查状态", schedule: .interval(minutes: 20))
        legacy.next = wake.addingTimeInterval(-86400 * 4)
        var weekday = Routine(
            sid: ws.current!.id, name: "工作日", prompt: "对照结果", schedule: .weekdays(hour: 9, minute: 0))
        weekday.next = local.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 9))!
        weekday.nextJobID = Identity.new()
        var acknowledged = Routine(
            sid: completed.sid, name: "已收取", prompt: "不要重发", schedule: .daily(hour: 9, minute: 0))
        acknowledged.next = weekday.next
        acknowledged.nextJobID = completed.jid
        let pending = ws.library.pending
        let draft = ws.draft
        ws.library.schedules = [legacy, weekday, acknowledged]
        precondition(ws.runRoutines(at: wake))
        let added = Array(ws.library.pending.dropFirst(pending.count))
        precondition(added.map(\.jid) == [legacy.id, weekday.nextJobID!])
        precondition(added.map(\.sid) == [legacy.sid, weekday.sid])
        precondition(ws.routines.map(\.next) == [wake.addingTimeInterval(1200), tomorrow, tomorrow])
        precondition(ws.routines.prefix(2).allSatisfy { $0.last == wake && $0.nextJobID != nil })
        precondition(ws.routines[2].nextJobID != completed.jid)
        let disk = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(disk.pending == pending + added && disk.schedules == ws.routines)
        ws.library = disk
        precondition(!ws.runRoutines(at: wake.addingTimeInterval(1)))
        precondition(ws.library.pending == disk.pending && ws.routines == disk.schedules && ws.draft == draft)
        let next = ws.routines[0]
        precondition(ws.runRoutines(at: next.next))
        precondition(ws.library.pending.count == disk.pending.count + 1)
        precondition(ws.library.pending.last?.jid == next.nextJobID && next.nextJobID != legacy.id)

        // A calendar alarm stays at 09:00 across both changes in UTC offset.
        var eastern = Calendar(identifier: .gregorian)
        eastern.timeZone = TimeZone(identifier: "America/New_York")!
        let clock = ISO8601DateFormatter()
        for (start, end) in [
            ("2026-03-07T14:00:00Z", "2026-03-08T13:00:00Z"),
            ("2026-10-31T13:00:00Z", "2026-11-01T14:00:00Z"),
        ] {
            let nextDay = acknowledged.schedule.following(clock.date(from: start)!, calendar: eastern)
            precondition(nextDay == clock.date(from: end)!)
        }
    }
}

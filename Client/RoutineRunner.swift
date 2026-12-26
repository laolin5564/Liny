import Foundation

extension Workspace {
    var routines: [Routine] { library.schedules ?? [] }

    /// Keep per-conversation choices unless the Bot moved to a different provider.
    private func routineConfiguration(_ session: Conversation) -> Result<Options, DispatchFailure> {
        var config = session.options
        if config.botID != nil {
            guard let current = bot(config) else {
                return .failure(DispatchFailure("原 Bot 不存在，请重新绑定 Bot 或选择其他对话。"))
            }
            if current.options.agent != config.agent {
                config = botOptions(current)
                config.auto = session.options.auto
            }
        }
        guard AgentInfo.ids.contains(config.agent) else {
            return .failure(DispatchFailure("智能体配置已失效，请在对话中重新选择智能体。"))
        }
        return .success(config)
    }

    func routineOptions(_ session: Conversation) -> Result<Options, DispatchFailure> {
        routineConfiguration(session).flatMap { options in
            guard isEnabled(options.agent) else {
                return .failure(DispatchFailure("\(AgentInfo.short(options.agent)) 已停用，期间跳过定时任务。"))
            }
            return .success(options)
        }
    }

    @discardableResult
    func saveRoutine(_ input: Routine) -> Bool {
        var item = input
        item.prompt = item.prompt.trimmed
        item.name = item.name.trimmed
        if item.name.isEmpty { item.name = item.prompt.shortened }
        guard !item.prompt.isEmpty, let target = library.sessions.first(where: { $0.id == item.sid }) else {
            tell("请选择对话，并填写任务内容。")
            return false
        }
        if item.enabled, case .failure(let error) = routineConfiguration(target) {
            tell(error.localizedDescription)
            return false
        }
        var rows = routines
        if let i = rows.firstIndex(where: { $0.id == item.id }) {
            item.last = rows[i].last
            let rescheduled = rows[i].schedule != item.schedule || (!rows[i].enabled && item.enabled)
            item.next = rescheduled ? item.schedule.following(.now) : rows[i].next
            item.nextJobID = rescheduled ? Identity.new() : rows[i].nextJobID
            rows[i] = item
        } else {
            item.next = item.schedule.following(.now)
            item.nextJobID = Identity.new()
            rows.append(item)
        }
        return persistRoutines(rows)
    }

    @discardableResult
    func removeRoutine(_ id: String) -> Bool {
        persistRoutines(routines.filter { $0.id != id })
    }

    private func persistRoutines(_ rows: [Routine]) -> Bool {
        let previous = library.schedules
        library.schedules = rows
        guard save() else {
            library.schedules = previous
            return false
        }
        armRoutines()
        return true
    }

    @discardableResult
    func runNow(_ id: String) -> Bool {
        guard routines.contains(where: { $0.id == id }) else {
            tell("找不到这条定时任务。")
            return false
        }
        return runRoutines(at: .now, immediately: id)
    }

    /// The next trigger and the durable outbox entry are committed in one library write.
    /// A missed interval after sleep or app termination produces one turn, never a backlog.
    @discardableResult
    func runRoutines(at now: Date, immediately: String? = nil) -> Bool {
        let before = library
        var rows = routines
        var batch: [Submission] = []
        for i in rows.indices {
            let row = rows[i]
            let due = row.enabled && row.next <= now
            guard immediately.map({ $0 == row.id }) ?? due else { continue }
            guard let index = library.sessions.firstIndex(where: { $0.id == row.sid }),
                let project = project(library.sessions[index].pid)
            else {
                rows[i].enabled = false
                tell("找不到「\(row.name)」对应的项目或对话。")
                continue
            }
            let session = library.sessions[index]
            let config: Options
            switch routineConfiguration(session) {
            case .success(let resolved): config = resolved
            case .failure(let error):
                rows[i].enabled = false
                tell("「\(row.name)」未派发。\(error.localizedDescription)")
                continue
            }
            // Resume on the next scheduled alarm, without replaying skipped tasks or changing recipients.
            guard isEnabled(config.agent) else {
                if due {
                    rows[i].next = row.schedule.following(now)
                    rows[i].nextJobID = Identity.new()
                }
                if immediately != nil { tell("\(AgentInfo.short(config.agent)) 已停用，任务未派发。") }
                continue
            }
            var job = submission(sid: session.id, project: project, content: Draft(text: row.prompt), options: config)
            if due {
                // Older records have no nextJobID. The routine UUID is stable for their first alarm.
                job.jid = row.nextJobID ?? row.id
                rows[i].next = row.schedule.following(now)
                rows[i].nextJobID = Identity.new()
                if library.pending.contains(where: { $0.jid == job.jid })
                    || turns[row.sid]?.contains(where: { $0.jid == job.jid }) == true
                {
                    rows[i].last = now
                    continue
                }
            }
            if session.label.isEmpty {
                library.sessions[index].label = row.name
                library.sessions[index].titleSource = .manual
            }
            library.sessions[index].updated = now.timeIntervalSince1970
            batch.append(job)
            rows[i].last = now
        }
        if rows != (before.schedules ?? []) || !batch.isEmpty {
            library.schedules = rows
            library.pending.append(contentsOf: batch)
            guard save() else {
                library = before
                armRoutines(retry: true)
                return false
            }
            if ready { batch.forEach { bridge.post($0) } } else if !batch.isEmpty { connect() }
        }
        armRoutines()
        return !batch.isEmpty
    }

    func armRoutines(retry: Bool = false) {
        routineTimer?.invalidate()
        routineTimer = nil
        guard booted, !closing, let date = routines.filter(\.enabled).map(\.next).min() else { return }
        let delay = retry ? 30.0 : max(0.05, date.timeIntervalSinceNow)
        let alarm = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.runRoutines(at: .now) }
        }
        RunLoop.main.add(alarm, forMode: .common)
        routineTimer = alarm
    }
}

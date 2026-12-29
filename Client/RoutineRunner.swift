import AppKit
import Combine
import Foundation

// The active timer owns its observers, even while the last window is closed.
// Ignore a queued wake or timer callback after another callback has rearmed it.
@MainActor
private final class RoutineAlarm {
    private weak var workspace: Workspace?
    weak var timer: Timer?
    private var changes: AnyCancellable?

    init(_ workspace: Workspace) {
        self.workspace = workspace
        let center = NotificationCenter.default
        changes = center.publisher(for: .NSSystemTimeZoneDidChange)
            .merge(
                with: center.publisher(for: .NSSystemClockDidChange),
                NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.fire() }
    }

    func fire() {
        guard let workspace, !workspace.closing, let timer, workspace.routineTimer === timer else { return }
        workspace.runRoutines(at: .now)
    }
}

private extension Routine {
    // Keep overdue alarms for catch-up and intervals on absolute time. Only move
    // a future wall-clock alarm if it is no longer a valid local occurrence.
    // This also avoids replaying today's alarm when the clock is set back.
    func localTrigger(at now: Date, calendar: Calendar) -> Date {
        guard enabled, next > now else { return next }
        if case .interval = schedule { return next }
        if schedule.following(next.addingTimeInterval(-1), calendar: calendar) == next { return next }
        return schedule.following(now, calendar: calendar)
    }
}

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
            if (try? validateAccount(options)) == nil {
                return .failure(DispatchFailure("定时任务的 Codex 账号已停用。"))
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
    func runRoutines(at now: Date, immediately: String? = nil, calendar: Calendar = .current) -> Bool {
        guard !closing else { return false }
        let before = library
        var rows = routines
        var batch: [Submission] = []
        for i in rows.indices {
            let row = rows[i]
            let trigger = row.localTrigger(at: now, calendar: calendar)
            if trigger != row.next { rows[i].next = trigger }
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
                    rows[i].next = row.schedule.following(now, calendar: calendar)
                    rows[i].nextJobID = Identity.new()
                }
                if immediately != nil { tell("\(AgentInfo.short(config.agent)) 已停用，任务未派发。") }
                continue
            }
            var job = submission(sid: session.id, project: project, content: Draft(text: row.prompt), options: config)
            if due {
                // Older records have no nextJobID. The routine UUID is stable for their first alarm.
                job.jid = row.nextJobID ?? row.id
                rows[i].next = row.schedule.following(now, calendar: calendar)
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
        let firstAlarm = routineTimer == nil
        routineTimer?.invalidate()
        routineTimer = nil
        guard booted, !closing, let date = routines.lazy.filter(\.enabled).map(\.next).min() else { return }
        // A time zone change while Liny was quit has no notification to replay.
        let now = Date.now
        let checkClock = firstAlarm && date > now && routines.contains {
            $0.localTrigger(at: now, calendar: .current) != $0.next
        }
        let delay = retry ? 30.0 : max(0.05, checkClock ? 0 : date.timeIntervalSince(now))
        let source = RoutineAlarm(self)
        let alarm = Timer(timeInterval: delay, repeats: false) { _ in
            Task { @MainActor in source.fire() }
        }
        source.timer = alarm
        RunLoop.main.add(alarm, forMode: .common)
        routineTimer = alarm
    }
}

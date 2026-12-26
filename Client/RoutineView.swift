import SwiftUI

struct RoutineView: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var editing: Routine?
    @State private var problem: String?

    var body: some View {
        VStack(spacing: 0) {
            if let editing {
                RoutineEditor(editing) { self.editing = nil }
            } else {
                let sessions = ws.ordered
                let enabled = ws.routines.filter(\.enabled).count
                SheetTop(title: "定时任务", subtitle: "\(enabled) 项已开启", dismiss: { dismiss() })
                if ws.routines.isEmpty {
                    ContentUnavailableView(
                        "暂无定时任务", systemImage: "clock.arrow.2.circlepath",
                        description: Text(
                            sessions.isEmpty
                                ? "先创建一条对话，再来安排任务。"
                                : "例如，每个工作日早上让智能体检查项目，列出需要你处理的改动。")
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(ws.routines) { item in
                                row(item, target: ws.library.sessions.first { $0.id == item.sid })
                                DividerLine()
                            }
                        }.padding(.horizontal, 22)
                    }
                }
                DividerLine()
                HStack {
                    let hint = sessions.isEmpty ? "先创建一条对话，再添加任务。" : "Liny 运行时按计划执行。休眠期间错过多次，唤醒后只补一次。"
                    Text(problem ?? hint).font(.system(size: 12)).foregroundStyle(problem == nil ? Ink.muted : Ink.red)
                        .lineLimit(2).help(problem ?? hint)
                    Spacer()
                    Button {
                        guard let target = ws.current ?? sessions.first else { return }
                        editing = Routine(
                            sid: target.id, name: "", prompt: ws.draft.text,
                            schedule: .daily(hour: 9, minute: 0))
                    } label: {
                        Label("新建任务", systemImage: "plus")
                    }.buttonStyle(SolidStyle()).disabled(sessions.isEmpty).opacity(sessions.isEmpty ? 0.5 : 1)
                }.padding(.horizontal, 22).frame(height: 64)
            }
        }.frame(width: 670, height: 490).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
            .onChange(of: editing?.id) { _, _ in problem = nil }
    }

    private func row(_ item: Routine, target: Conversation?) -> some View {
        HStack(spacing: 12) {
            Toggle(
                item.name,
                isOn: Binding(
                    get: { item.enabled },
                    set: { enabled in
                        var updated = item
                        updated.enabled = enabled
                        problem = ws.saveRoutine(updated) ? nil : ws.toast ?? "未能保存任务，已保留原设置。"
                    })
            ).toggleStyle(.switch).controlSize(.small).labelsHidden()
                .disabled(target == nil && !item.enabled)
            Button {
                editing = item
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(item.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Text(item.schedule.label).font(.system(size: 12)).fixedSize()
                            .foregroundStyle(item.enabled ? Ink.accent : Ink.muted)
                    }
                    if let target, case .failure(let error) = ws.routineOptions(target) {
                        Text(error.localizedDescription).foregroundStyle(Ink.amber)
                    } else if let target {
                        Text(ws.routineTarget(target)).lineLimit(1)
                            .truncationMode(.middle).foregroundStyle(Ink.muted)
                    } else {
                        Text("原对话不可用，请编辑任务选择其他对话。").foregroundStyle(Ink.amber)
                    }
                    HStack(spacing: 12) {
                        Text(item.enabled ? "下次 \(shortDate(item.next))" : "已暂停")
                        if let last = item.last { Text("上次 \(shortDate(last))") }
                    }.lineLimit(1).monospacedDigit().foregroundStyle(Ink.muted)
                }.font(.system(size: 12)).padding(7).frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(HoverStyle()).help(item.prompt)
            Button("立即运行") {
                problem = ws.runNow(item.id) ? nil : ws.toast ?? "任务未派发，请检查目标对话。"
            }
            .buttonStyle(SoftStyle()).disabled(target == nil).opacity(target == nil ? 0.5 : 1)
            Menu {
                Button("编辑任务") { editing = item }
                Button("删除任务", role: .destructive) {
                    problem = ws.removeRoutine(item.id) ? nil : ws.toast ?? "未能删除任务，已保留原设置。"
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 24, height: 26)
            }.compactMenu().help("任务操作").accessibilityLabel("任务操作")
        }.padding(.vertical, 7)
    }

    private func shortDate(_ date: Date) -> String {
        date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day().hour().minute())
    }
}

@MainActor extension Workspace {
    fileprivate func routineTarget(_ session: Conversation) -> String {
        let projectName = project(session.pid)?.name ?? "无项目"
        guard case .success(let config) = routineOptions(session) else {
            return "\(projectName) · \(session.title) · 配置失效"
        }
        let agent = AgentInfo.short(config.agent)
        let role = bot(config).map { " · " + $0.name } ?? ""
        let prefix = session.archived ? "已归档 · " : ""
        return "\(prefix)\(projectName) · \(session.title) · \(agent)\(role)"
    }
}

private struct RoutineEditor: View {
    private enum Frequency { case interval, daily, weekdays }
    @EnvironmentObject private var ws: Workspace
    @State private var item: Routine
    @State private var problem: String?
    @State private var frequency: Frequency
    @State private var minutes = "60"
    @State private var time = Date(timeIntervalSinceReferenceDate: 9 * 3600)
    private let done: () -> Void
    // Keep the picker independent of daylight-saving transitions on the day it is opened.
    private let clock = TimeZone(secondsFromGMT: 0)!

    init(_ item: Routine, done: @escaping () -> Void) {
        _item = State(initialValue: item)
        self.done = done
        switch item.schedule {
        case .interval(let interval):
            _frequency = State(initialValue: .interval)
            _minutes = State(initialValue: String(interval))
        case .daily(let hour, let minute), .weekdays(let hour, let minute):
            _frequency = State(initialValue: item.schedule == .daily(hour: hour, minute: minute) ? .daily : .weekdays)
            _time = State(initialValue: Date(timeIntervalSinceReferenceDate: Double(hour * 3600 + minute * 60)))
        }
    }

    private var schedule: RoutineSchedule? {
        if frequency == .interval {
            guard let value = Int(minutes.trimmed), value > 0 else { return nil }
            return .interval(minutes: value)
        }
        let parts = Calendar.current.dateComponents(in: clock, from: time)
        guard let hour = parts.hour, let minute = parts.minute else { return nil }
        return frequency == .daily ? .daily(hour: hour, minute: minute) : .weekdays(hour: hour, minute: minute)
    }

    var body: some View {
        let sessions = ws.ordered + ws.library.sessions.filter { $0.archived && $0.id == item.sid }
        let hasTarget = sessions.contains { $0.id == item.sid }
        let existing = ws.routines.first { $0.id == item.id }
        let canSave = hasTarget && !item.prompt.trimmed.isEmpty && schedule != nil
        VStack(spacing: 0) {
            HStack {
                Text(existing == nil ? "新建定时任务" : "编辑定时任务").font(.system(size: 17, weight: .semibold))
                Spacer()
                Toggle("启用", isOn: $item.enabled).toggleStyle(.switch).controlSize(.small)
            }.padding(.horizontal, 22).frame(height: 58)
            DividerLine()
            VStack(alignment: .leading, spacing: 16) {
                field("任务名称") {
                    TextField("留空使用任务内容的开头", text: $item.name).textFieldStyle(.roundedBorder)
                }
                field("执行对话") {
                    VStack(alignment: .leading, spacing: 5) {
                        Picker("执行对话", selection: $item.sid) {
                            if !hasTarget { Text("选择一条对话").tag(item.sid) }
                            ForEach(sessions) { session in
                                Text(ws.routineTarget(session)).tag(session.id)
                            }
                        }.labelsHidden().frame(maxWidth: .infinity)
                        if let target = sessions.first(where: { $0.id == item.sid }) {
                            switch ws.routineOptions(target) {
                            case .success(let config):
                                let actor = ws.bot(config).map { " · " + $0.name } ?? ""
                                let merge = config.mode == .ask ? "只读问答" : config.auto ? "自动合并" : "手动合并"
                                Text("跟随对话 · " + AgentInfo.short(config.agent) + actor + " · " + merge)
                                    .font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(
                                        .middle)
                            case .failure(let error):
                                Text(error.localizedDescription).font(.system(size: 12)).foregroundStyle(Ink.amber)
                            }
                        }
                    }
                }
                field("重复方式") {
                    HStack(spacing: 16) {
                        Picker("重复方式", selection: $frequency) {
                            Text("每隔").tag(Frequency.interval)
                            Text("每天").tag(Frequency.daily)
                            Text("工作日").tag(Frequency.weekdays)
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 220)
                        if frequency == .interval {
                            TextField("分钟", text: $minutes).textFieldStyle(.roundedBorder).frame(width: 72)
                            Text(schedule == nil ? "请输入正整数分钟" : "分钟")
                                .foregroundStyle(schedule == nil ? Ink.amber : Ink.muted)
                        } else {
                            DatePicker("执行时间", selection: $time, displayedComponents: .hourAndMinute)
                                .labelsHidden().environment(\.timeZone, clock)
                        }
                    }
                }
                field("任务内容") {
                    TextEditor(text: $item.prompt).font(.system(size: 14)).scrollContentBackground(.hidden)
                        .padding(7).background(Ink.input, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Ink.rim))
                        .accessibilityLabel("任务内容")
                }
            }.padding(22)
            DividerLine()
            HStack(spacing: 12) {
                let hint = "Liny 运行时生效，唤醒后最多补一次。"
                Text(problem ?? hint).font(.system(size: 12)).foregroundStyle(problem == nil ? Ink.muted : Ink.red)
                    .lineLimit(2).help(problem ?? hint)
                Spacer()
                Button("取消", action: done).buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard canSave, let schedule else { return }
                    var updated = item
                    updated.schedule = schedule
                    if ws.saveRoutine(updated) {
                        done()
                    } else {
                        problem = ws.toast ?? "保存失败，已保留编辑内容。"
                    }
                }.buttonStyle(SolidStyle()).disabled(!canSave).opacity(canSave ? 1 : 0.5)
                    .keyboardShortcut("s")
            }.padding(.horizontal, 22).frame(height: 64)
        }.onChange(of: item.sid) { _, _ in problem = nil }
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(title).frame(width: 60, alignment: .leading).foregroundStyle(Ink.muted).padding(.top, 4)
            content()
        }
    }
}

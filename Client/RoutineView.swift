import SwiftUI

private struct RoutineDestination: Identifiable {
    let id: String
    let title: String
    let path: String
    let context: String
    let execution: String?
    let issue: String?
    let archived: Bool

    @MainActor init(_ session: Conversation, project: Project?, ws: Workspace) {
        id = session.id
        title = session.title
        path = project?.path ?? ""
        archived = session.archived
        let location = (archived ? "已归档 · " : "") + (project?.name ?? "无项目")
        switch ws.routineOptions(session) {
        case .success(let config):
            let bot = ws.bot(config).map { " · " + $0.name } ?? ""
            let actor = AgentInfo.short(config.agent) + bot
            let merge = config.mode == .ask ? "只读问答" : config.auto ? "自动合并" : "手动合并"
            context = location + " · " + actor
            execution = "跟随对话 · " + actor + " · " + merge
            issue = project == nil ? "找不到原项目，请选择其他对话。" : nil
        case .failure(let error):
            context = location + " · " + AgentInfo.short(session.options.agent)
            execution = nil
            issue = error.localizedDescription
        }
    }

    func matches(_ term: String) -> Bool {
        title.localizedStandardContains(term) || context.localizedStandardContains(term)
            || path.localizedStandardContains(term)
    }
}

private struct RoutineRow: Identifiable {
    let item: Routine
    let target: RoutineDestination?
    var id: String { item.id }
    var issue: String? {
        guard let target else { return "原对话不可用，请编辑任务选择其他对话。" }
        return target.issue
    }

    func matches(_ term: String) -> Bool {
        item.name.localizedStandardContains(term) || target?.matches(term) == true
            || item.schedule.label.localizedStandardContains(term) || item.prompt.localizedStandardContains(term)
    }
}

private enum RoutineFilter: String, CaseIterable {
    case all = "全部"
    case enabled = "已开启"
    case paused = "已暂停"
    case issue = "需处理"

    func includes(_ row: RoutineRow) -> Bool {
        switch self {
        case .all: return true
        case .enabled: return row.item.enabled
        case .paused: return !row.item.enabled
        case .issue: return row.issue != nil
        }
    }
}

struct RoutineView: View {
    private enum Notice {
        case success(String)
        case failure(String)
    }

    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var editing: Routine?
    @State private var notice: Notice?
    @State private var query = ""
    @State private var filter = RoutineFilter.all
    @State private var reveal: String?

    private var rows: [RoutineRow] {
        let projects = Dictionary(ws.library.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var targets: [String: RoutineDestination] = [:]
        return ws.routines.map { item in
            if targets[item.sid] == nil, let session = ws.conversation(item.sid) {
                targets[item.sid] = RoutineDestination(session, project: projects[session.pid], ws: ws)
            }
            return RoutineRow(item: item, target: targets[item.sid])
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let editing {
                RoutineEditor(editing) { saved in
                    self.editing = nil
                    guard saved else { return }
                    let latest = rows
                    if let row = latest.first(where: { $0.id == editing.id }) {
                        if !filter.includes(row) { filter = .all }
                        if !terms.allSatisfy(row.matches) { query = "" }
                        notice = .success("已保存「\(row.item.name)」")
                    }
                    reveal = editing.id
                }
            } else {
                let entries = rows
                let enabled = entries.filter { $0.item.enabled }.count
                let available = ws.library.sessions.contains { !$0.archived }
                SheetTop(title: "定时任务", subtitle: "\(enabled) 项已开启，共 \(entries.count) 项", dismiss: { dismiss() })
                if entries.isEmpty {
                    ContentUnavailableView(
                        "暂无定时任务", systemImage: "clock.arrow.2.circlepath",
                        description: Text(
                            available
                                ? "例如，每个工作日早上让智能体检查项目，列出需要你处理的改动。"
                                : "先创建一条对话，再来安排任务。")
                    ).frame(maxHeight: .infinity)
                } else {
                    browser(entries)
                }
                DividerLine()
                footer(available)
            }
        }.frame(width: 700, height: 510).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
            .onChange(of: editing?.id) { _, id in
                if id != nil { notice = nil }
            }
    }

    private var terms: [String] { query.split(whereSeparator: \.isWhitespace).map(String.init) }

    private func browser(_ entries: [RoutineRow]) -> some View {
        let words = terms
        let results = entries.filter { entry in
            filter.includes(entry) && words.allSatisfy(entry.matches)
        }
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                RoutineSearch(query: $query, placeholder: "任务、内容、项目或对话")
                Picker("任务状态", selection: $filter) {
                    ForEach(RoutineFilter.allCases, id: \.self) { value in
                        Text(value.rawValue).tag(value)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 250)
                Text("\(results.count) 项").font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.muted)
                    .fixedSize()
            }.padding(.horizontal, 20).frame(height: 52)
            if results.isEmpty {
                ContentUnavailableView {
                    Label("没有匹配的定时任务", systemImage: "magnifyingglass")
                } actions: {
                    Button("清除筛选") {
                        query = ""
                        filter = .all
                    }.buttonStyle(SoftStyle())
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(results) { entry in
                                row(entry).id(entry.id)
                                DividerLine()
                            }
                        }.padding(.horizontal, 20)
                    }
                    .onAppear {
                        if let reveal {
                            proxy.scrollTo(reveal)
                            self.reveal = nil
                        }
                    }
                    .onChange(of: words) { _, _ in
                        if let first = results.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                    .onChange(of: filter) { _, _ in
                        if let first = results.first { proxy.scrollTo(first.id, anchor: .top) }
                    }
                }
            }
        }
        .onChange(of: words) { _, _ in notice = nil }
        .onChange(of: filter) { _, _ in notice = nil }
    }

    private func footer(_ available: Bool) -> some View {
        let hint = available ? "Liny 运行时按计划执行。休眠期间错过多次，唤醒后只补一次。" : "先创建一条对话，再添加任务。"
        return HStack {
            Group {
                switch notice {
                case .success(let message):
                    Label(message, systemImage: "checkmark.circle").foregroundStyle(Ink.green).help(message)
                case .failure(let message):
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(Ink.red).help(message)
                case nil:
                    Text(hint).foregroundStyle(Ink.muted).help(hint)
                }
            }.font(.system(size: 12)).lineLimit(2)
            Spacer()
            Button {
                guard let target = ws.current ?? ws.ordered.first else { return }
                editing = Routine(
                    sid: target.id, name: "", prompt: ws.draft.text, schedule: .daily(hour: 9, minute: 0))
            } label: {
                Label("新建任务", systemImage: "plus")
            }.buttonStyle(SolidStyle()).disabled(!available).opacity(available ? 1 : 0.5)
        }.padding(.horizontal, 22).frame(height: 58)
    }

    private func row(_ row: RoutineRow) -> some View {
        let item = row.item
        let target = row.target
        return HStack(spacing: 10) {
            Toggle(
                item.name,
                isOn: Binding(
                    get: { item.enabled },
                    set: { enabled in
                        var updated = item
                        updated.enabled = enabled
                        let action = enabled ? "已开启" : "已暂停"
                        notice =
                            ws.saveRoutine(updated)
                            ? .success("\(action)「\(item.name)」") : .failure(ws.toast ?? "未能保存任务，已保留原设置。")
                    })
            ).toggleStyle(.switch).controlSize(.small).labelsHidden()
                .disabled(target == nil && !item.enabled)
            Button {
                reveal = item.id
                editing = item
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(item.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Text(item.schedule.label).font(.system(size: 12)).fixedSize()
                            .foregroundStyle(item.enabled ? Ink.accent : Ink.muted)
                    }
                    if let target {
                        Text(verbatim: target.title + " · " + target.context).lineLimit(1)
                            .truncationMode(.middle).foregroundStyle(Ink.muted)
                    }
                    if let issue = row.issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .lineLimit(2).foregroundStyle(Ink.amber).help(issue)
                    }
                    HStack(spacing: 12) {
                        Text(item.enabled ? "下次计划 \(shortDate(item.next))" : "已暂停")
                        if let last = item.last { Text("上次派发 \(shortDate(last))") }
                    }.lineLimit(1).monospacedDigit().foregroundStyle(Ink.muted)
                }.font(.system(size: 12)).padding(7).frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(HoverStyle()).help(item.prompt)
            Button("立即运行") {
                notice =
                    ws.runNow(item.id)
                    ? .success("已加入执行队列「\(item.name)」") : .failure(ws.toast ?? "任务未派发，请检查目标对话。")
            }
            .buttonStyle(SoftStyle()).disabled(target == nil).opacity(target == nil ? 0.5 : 1)
            .accessibilityLabel("立即运行「\(item.name)」")
            .help(item.enabled ? "立即运行一次" : "仅运行一次，任务仍保持暂停")
            Menu {
                Button("编辑任务") {
                    reveal = item.id
                    editing = item
                }
                if let target {
                    Button(target.archived ? "恢复并打开对话" : "打开执行对话") {
                        guard ws.conversation(item.sid) != nil else { return }
                        dismiss()
                        ws.select(item.sid)
                    }
                }
                Button("复制任务内容") { ws.copy(item.prompt) }
                Button("复制为新任务…") {
                    var copy = Routine(
                        sid: item.sid, name: item.name + " 副本", prompt: item.prompt, schedule: item.schedule)
                    copy.enabled = item.enabled
                    reveal = item.id
                    editing = copy
                }
                Divider()
                Button("删除任务", role: .destructive) {
                    notice =
                        ws.removeRoutine(item.id)
                        ? .success("已删除「\(item.name)」") : .failure(ws.toast ?? "未能删除任务，已保留原设置。")
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 24, height: 26)
            }.compactMenu().help("任务操作").accessibilityLabel("「\(item.name)」的任务操作")
        }.padding(.vertical, 7)
    }

    private func shortDate(_ date: Date) -> String {
        date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day().hour().minute())
    }
}

private struct RoutineSearch: View {
    @Binding var query: String
    let placeholder: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Button {
                focused = true
            } label: {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
            }.buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel("聚焦搜索框").help("搜索 ⌘F")
            TextField(placeholder, text: $query).textFieldStyle(.plain).focused($focused)
                .accessibilityLabel(placeholder)
            if !query.isEmpty {
                IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 18) {
                    query = ""
                    focused = true
                }
            } else if !focused {
                Text("⌘F").font(.system(size: 11)).foregroundStyle(Ink.hint).accessibilityHidden(true)
            }
        }.padding(.horizontal, 9).frame(height: 30)
            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(focused ? Ink.accent : Ink.rim))
    }
}

private struct RoutineTargets: View {
    @EnvironmentObject private var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @Binding var selected: String
    let original: String

    var body: some View {
        let projects = Dictionary(ws.library.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sessions =
            ws.ordered
            + ws.library.sessions.filter {
                $0.archived && ($0.id == selected || $0.id == original)
            }
        let destinations = sessions.map { RoutineDestination($0, project: projects[$0.pid], ws: ws) }
        return RoutineTargetList(
            rows: destinations, selected: selected,
            close: { dismiss() },
            choose: { id in
                selected = id
                dismiss()
            })
    }
}

private struct RoutineTargetList: View {
    let rows: [RoutineDestination]
    let selected: String
    let close: () -> Void
    let choose: (String) -> Void
    @State private var query = ""
    @State private var focused: String?
    @State private var focusRequest = 0

    private var matching: [RoutineDestination] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return words.isEmpty ? rows : rows.filter { row in words.allSatisfy(row.matches) }
    }

    private func current(_ matches: [RoutineDestination]) -> String? {
        let candidate = focused ?? (query.trimmed.isEmpty ? selected : nil)
        if let candidate, matches.contains(where: { $0.id == candidate }) { return candidate }
        return matches.first?.id
    }

    private func move(_ step: Int) {
        let results = matching
        guard let id = current(results), let index = results.firstIndex(where: { $0.id == id }) else { return }
        focused = results[min(results.count - 1, max(0, index + step))].id
    }

    private var search: some View {
        HStack(spacing: 8) {
            Button {
                focusRequest += 1
            } label: {
                Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
            }.buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel("聚焦搜索框").help("搜索 ⌘F")
            FileSearchField(
                text: Binding(
                    get: { query },
                    set: { value in
                        if value != query { focused = nil }
                        query = value
                    }),
                move: move, enter: { if let id = current(matching) { choose(id) } }, cancel: close,
                placeholder: "项目、对话、智能体或 Bot", label: "搜索执行对话", focusRequest: focusRequest
            ).frame(maxWidth: .infinity).frame(height: 22)
            if !query.isEmpty {
                IconAction("xmark.circle.fill", "清空搜索", size: 12, length: 18) {
                    query = ""
                    focused = nil
                    focusRequest += 1
                }
            }
            Text("↑↓ 选择   ↩ 确定").font(.system(size: 11)).foregroundStyle(Ink.muted).fixedSize()
        }.padding(.horizontal, 9).frame(height: 32).background(Ink.flat, in: RoundedRectangle(cornerRadius: 7))
    }

    var body: some View {
        let matches = matching
        let highlight = current(matches)
        VStack(spacing: 8) {
            search
            if matches.isEmpty {
                Text(rows.isEmpty ? "暂无可用的对话" : "没有匹配的对话").foregroundStyle(Ink.muted)
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(matches) { row in
                                Button {
                                    choose(row.id)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(verbatim: row.title).lineLimit(1).truncationMode(.middle)
                                            Text(verbatim: row.context).lineLimit(1).foregroundStyle(Ink.muted)
                                                .font(.system(size: 12))
                                            if let issue = row.issue {
                                                Text(issue).lineLimit(2).font(.system(size: 12))
                                                    .foregroundStyle(Ink.amber)
                                            }
                                        }
                                        Spacer()
                                        if row.id == selected {
                                            Image(systemName: "checkmark").foregroundStyle(Ink.accent)
                                        }
                                    }.padding(8)
                                }.buttonStyle(HoverStyle(chosen: row.id == highlight))
                                    .accessibilityAddTraits(row.id == selected ? .isSelected : [])
                                    .help(row.path).id(row.id)
                            }
                        }
                    }
                    .onChange(of: highlight, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
        }.padding(12).frame(width: 430, height: 315)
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
    @State private var choosing = false
    @FocusState private var editingPrompt: Bool
    private let original: String
    private let done: (Bool) -> Void
    // Keep the picker independent of daylight-saving transitions on the day it is opened.
    private let clock = TimeZone(secondsFromGMT: 0)!

    init(_ item: Routine, done: @escaping (Bool) -> Void) {
        _item = State(initialValue: item)
        original = item.sid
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
            let digits = minutes.trimmed.folding(options: .widthInsensitive, locale: nil)
            guard let value = Int(digits), value > 0 else { return nil }
            return .interval(minutes: value)
        }
        let parts = Calendar.current.dateComponents(in: clock, from: time)
        guard let hour = parts.hour, let minute = parts.minute else { return nil }
        return frequency == .daily ? .daily(hour: hour, minute: minute) : .weekdays(hour: hour, minute: minute)
    }

    var body: some View {
        let target = ws.conversation(item.sid)
        let project = target.flatMap { ws.project($0.pid) }
        let destination = target.map { RoutineDestination($0, project: project, ws: ws) }
        let existing = ws.routines.first { $0.id == item.id }
        let canSave = target != nil && !item.prompt.trimmed.isEmpty && schedule != nil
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
                        .accessibilityLabel("任务名称")
                }
                field("执行对话") {
                    VStack(alignment: .leading, spacing: 5) {
                        Button {
                            choosing = true
                        } label: {
                            HStack {
                                if let target {
                                    let name = project?.name ?? "无项目"
                                    Text(verbatim: (target.archived ? "已归档 · " : "") + name + " · " + target.title)
                                        .lineLimit(1).truncationMode(.middle)
                                } else {
                                    Text("选择一条对话")
                                }
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down").foregroundStyle(Ink.muted)
                            }
                        }.buttonStyle(SoftStyle()).accessibilityHint("搜索和选择执行对话")
                            .popover(isPresented: $choosing) {
                                RoutineTargets(selected: $item.sid, original: original)
                            }
                        if let issue = destination?.issue {
                            Label(issue, systemImage: "exclamationmark.triangle")
                                .font(.system(size: 12)).foregroundStyle(Ink.amber).lineLimit(2).help(issue)
                        } else if let details = destination?.execution {
                            Text(details).font(.system(size: 12)).foregroundStyle(Ink.muted)
                                .lineLimit(1).truncationMode(.middle).help(details)
                        }
                    }
                }
                field("重复方式") {
                    HStack(spacing: 16) {
                        Picker("重复方式", selection: $frequency) {
                            Text("每隔").tag(Frequency.interval)
                            Text("每天").tag(Frequency.daily)
                            Text("周一至周五").tag(Frequency.weekdays)
                        }.pickerStyle(.segmented).labelsHidden().frame(width: 260)
                        if frequency == .interval {
                            TextField("分钟", text: $minutes).textFieldStyle(.roundedBorder).frame(width: 72)
                                .accessibilityLabel("间隔分钟数")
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
                        .focused($editingPrompt)
                        .padding(7).background(Ink.input, in: RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(editingPrompt ? Ink.accent : Ink.rim))
                        .accessibilityLabel("任务内容")
                }
            }.padding(22)
            DividerLine()
            HStack(spacing: 12) {
                let hint = preview(existing: existing, destination: destination)
                Text(problem ?? hint).font(.system(size: 12)).foregroundStyle(problem == nil ? Ink.muted : Ink.red)
                    .lineLimit(2).help(problem ?? hint)
                Spacer()
                Button("取消") { done(false) }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard canSave, let schedule else { return }
                    var updated = item
                    updated.schedule = schedule
                    if ws.saveRoutine(updated) {
                        done(true)
                    } else {
                        problem = ws.toast ?? "保存失败，已保留编辑内容。"
                    }
                }.buttonStyle(SolidStyle()).disabled(!canSave).opacity(canSave ? 1 : 0.5)
                    .keyboardShortcut("s")
            }.padding(.horizontal, 22).frame(height: 64)
        }
        .onChange(of: item) { _, _ in problem = nil }
        .onChange(of: schedule) { _, _ in problem = nil }
    }

    private func preview(existing: Routine?, destination: RoutineDestination?) -> String {
        guard let destination else { return "请选择执行对话。" }
        guard let schedule else { return "请输入正整数分钟。" }
        guard !item.prompt.trimmed.isEmpty else { return "请填写要发送给智能体的任务内容。" }
        guard item.enabled else { return "保存后任务处于暂停状态。" }
        guard destination.issue == nil else { return "当前对话无法派发任务，可切换执行对话。" }
        let next: Date
        if let existing, existing.enabled, existing.schedule == schedule {
            next = existing.next
        } else if case .interval(let minutes) = schedule {
            return "保存后 \(minutes) 分钟首次执行，之后按间隔重复。"
        } else {
            next = schedule.following(.now)
        }
        let when = next.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).month().day().hour().minute())
        return "下次计划时间 \(when) · 本机时间"
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Text(title).frame(width: 60, alignment: .leading).foregroundStyle(Ink.muted).padding(.top, 4)
            content()
        }
    }
}

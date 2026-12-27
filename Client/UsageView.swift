import Charts
import SwiftUI

struct UsageView: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var range = UsageRange.week
    @State private var project: String?
    @State private var reports = UsageReports()
    @State private var selectedDay: Date?
    @State private var live = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                Text("用量统计").font(.system(size: 19, weight: .semibold))
                Picker("显示内容", selection: $live) {
                    Text("实时额度").tag(true)
                    Text("本机用量").tag(false)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 208)
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 20).frame(height: 58)
            DividerLine()
            if live {
                AccountQuotas(center: ws.quotas)
            } else {
                history
            }
        }
        .frame(width: 764, height: 568)
        .background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
        .onChange(of: range) { _, _ in selectedDay = nil }
        .onChange(of: project) { _, _ in selectedDay = nil }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in resetCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in resetCalendar() }
    }

    private func resetCalendar() {
        selectedDay = nil
        reports = UsageReports()
    }

    private var history: some View {
        let summary = reports.summary(library: ws.library, turns: ws.turns, range: range, project: project)
        let day = summary.canInspectDay ? selectedDay.flatMap { date in summary.days.first { $0.date == date } } : nil
        let selection = Binding<Date?>(get: { day?.date }, set: { selectedDay = $0 })
        return VStack(spacing: 0) {
            filters(summary.projects)
            if summary.totals.tasks == 0 {
                emptyHistory.frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if summary.canInspectDay {
                            UsageTrend(days: summary.days, outside: summary.outsideTrend, selected: selection)
                        } else if summary.outsideTrend > 0 {
                            Text("以下 \(summary.outsideTrend) 项任务都在最近 \(summary.days.count) 天之外，或未记录日期。")
                                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        }
                        UsageDetails(summary: summary, project: project, day: day, selected: selection)
                    }
                    .padding(.horizontal, 20).padding(.vertical, 14)
                }
                DividerLine()
                Text("按任务开始日统计。输入、输出和缓存以 Token 计，部分智能体的输入包含缓存。— 表示没有记录到用量，旧记录无法区分未提供与零。")
                    .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 10)
            }
        }
        .onChange(of: summary.canInspectDay) { _, available in
            if !available { selectedDay = nil }
        }
    }

    private var emptyHistory: some View {
        let hasHistory = ws.turns.values.contains { !$0.isEmpty }
        // Widen the time window first when the selected project has older records.
        let hasProjectHistory =
            project != nil && range != .all && hasHistory
            && reports.summary(library: ws.library, turns: ws.turns, range: .all, project: project).totals.tasks > 0
        let emptyProject = hasHistory && project != nil && !hasProjectHistory
        return ContentUnavailableView {
            if !hasHistory {
                Label("还没有任务记录", systemImage: "chart.bar")
            } else {
                Label(emptyProject ? "这个项目还没有任务" : "所选时段没有任务", systemImage: "chart.bar")
            }
        } description: {
            if !hasHistory {
                Text("运行任务后，这里会显示本机记录的任务和用量。")
            } else if emptyProject {
                Text("切换项目，或查看本机所有项目的任务和用量。")
            } else {
                Text(hasProjectHistory ? "这个项目在其他时段有任务记录。" : "其他时段有任务记录。")
            }
        } actions: {
            if hasHistory {
                Button(hasProjectHistory ? "查看本项目全部记录" : "查看全部记录") {
                    range = .all
                    if !hasProjectHistory { project = nil }
                }.buttonStyle(SoftStyle())
            }
        }
    }

    private func filters(_ projects: [UsageProject]) -> some View {
        HStack(spacing: 12) {
            Picker("时段", selection: $range) {
                ForEach(UsageRange.allCases) { Text($0.title).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 340)
            Spacer()
            Picker("项目", selection: $project) {
                Text("所有项目").tag(String?.none)
                ForEach(projects) { Text($0.name).tag(Optional($0.id)) }
                if let project, !projects.contains(where: { $0.id == project }) {
                    Text(project.isEmpty ? "未记录项目" : (project as NSString).lastPathComponent).tag(Optional(project))
                }
            }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 240, alignment: .trailing)
                .help(project.map { $0.isEmpty ? "未记录项目" : $0 } ?? "按项目筛选")
        }
        .font(.system(size: 13)).padding(.horizontal, 20).frame(height: 48)
        .background(Ink.flat)
    }
}

extension UsageSummary {
    fileprivate var canInspectDay: Bool { days.count > 1 && totals.tasks > outsideTrend }
}

extension UsageDay {
    // Categorical positions give each local day equal width, even across clock changes.
    fileprivate var plotKey: String { String(date.timeIntervalSinceReferenceDate) }

    fileprivate var axisLabel: String {
        let parts = Calendar.current.dateComponents([.month, .day], from: date)
        return "\(parts.month ?? 1)/\(parts.day ?? 1)"
    }

    fileprivate var fullLabel: String {
        date.formatted(.dateTime.locale(Locale(identifier: "zh_CN")).year().month().day())
    }
}

private struct UsageTrend: View {
    let days: [UsageDay]
    let outside: Int
    @Binding var selected: Date?
    @State private var choice: UsageMetric?
    @State private var hovered: Date?

    private var defaultMetric: UsageMetric {
        UsageMetric.allCases.first { metric in days.contains { metric.value($0.totals) > 0 } } ?? .tasks
    }

    var body: some View {
        let metric = choice ?? defaultMetric
        let axis = UsageAxis(days: days, metric: metric)
        let selection = selected
        let active = hovered.flatMap { date in days.contains { $0.date == date } ? date : nil } ?? selection
        let detail = readout(metric, axis: axis, active: active)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("每日趋势").font(.system(size: 14, weight: .semibold))
                Text(detail).font(.system(size: 12)).monospacedDigit().lineLimit(1)
                    .minimumScaleFactor(0.85).help(detail)
                    .foregroundStyle(active == nil ? Ink.muted : Ink.accent)
                Spacer(minLength: 4)
                Picker("趋势指标", selection: Binding(get: { metric }, set: { choice = $0 })) {
                    ForEach(UsageMetric.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 276)
            }
            if metric != .tasks && axis.peak == 0 {
                HStack(spacing: 10) {
                    Label("这段时间没有记录到\(metric.rawValue)用量。", systemImage: "chart.bar")
                    Button("查看任务趋势") { choice = .tasks }.buttonStyle(SoftStyle())
                }
                .font(.system(size: 13)).foregroundStyle(Ink.muted)
                .frame(maxWidth: .infinity).frame(height: 112)
            } else {
                chart(metric, axis: axis, selection: selection, active: active).frame(height: 112)
            }
            if outside > 0 {
                Text("趋势显示最近 \(days.count) 天。另有 \(outside) 项未绘入趋势，仍计入整个时段的明细。")
                    .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
            }
        }
    }

    private func readout(_ metric: UsageMetric, axis: UsageAxis, active: Date?) -> String {
        if let active, let day = days.first(where: { $0.date == active }) {
            return day.axisLabel + " · " + metric.description(day.totals)
        }
        guard axis.peak > 0 else { return "" }
        let prefix = axis.overflowed ? "单日最高超过 " : "单日最高 "
        return prefix + UsageSummary.exact(axis.peak) + " " + metric.unit
    }

    private func chart(_ metric: UsageMetric, axis: UsageAxis, selection: Date?, active: Date?) -> some View {
        let keys = days.map(\.plotKey)
        let labels = keys.count <= 7 ? keys : (0...6).map { keys[$0 * (keys.count - 1) / 6] }
        return Chart(days) { day in
            if day.date == selection {
                RuleMark(x: .value("日期", day.plotKey))
                    .foregroundStyle(Ink.accent)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    .accessibilityHidden(true)
            }
            if metric == .tasks || metric.value(day.totals) > 0 {
                BarMark(
                    x: .value("日期", day.plotKey),
                    y: .value(metric.unit, Double(metric.value(day.totals))),
                    width: .ratio(days.count > 10 ? 0.72 : 0.46)
                )
                .cornerRadius(days.count > 31 ? 1 : 3)
                .foregroundStyle(Ink.accent.opacity(active == nil || day.date == active ? 1 : 0.46))
                .accessibilityLabel(day.fullLabel)
                .accessibilityValue(metric.description(day.totals))
            }
        }
        .chartXScale(domain: keys)
        .chartYScale(domain: 0.0...Double(max(1, axis.peak)))
        .chartXAxis {
            AxisMarks(values: labels) { value in
                if let key = value.as(String.self), let i = keys.firstIndex(of: key) {
                    AxisValueLabel(anchor: axisAnchor(i)) {
                        Text(days[i].axisLabel).font(.system(size: 11)).monospacedDigit()
                            .foregroundStyle(days[i].date == active ? Ink.accent : Ink.muted)
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: axis.levels) { value in
                AxisGridLine().foregroundStyle(Ink.line)
                if let number = value.as(Double.self), let label = axis.label(at: number) {
                    AxisValueLabel {
                        Text(label).font(.system(size: 11)).monospacedDigit()
                            .foregroundStyle(Ink.muted)
                    }
                }
            }
        }
        .chartOverlay { proxy in interactions(proxy: proxy, keys: keys) }
    }

    private func interactions(proxy: ChartProxy, keys: [String]) -> some View {
        GeometryReader { geometry in
            if let anchor = proxy.plotFrame {
                let frame = geometry[anchor]
                Rectangle().fill(Color.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            let date = hit(point.x - frame.minX, proxy: proxy, keys: keys)
                            if hovered != date { hovered = date }
                        case .ended: hovered = nil
                        }
                    }
                    .onTapGesture { point in
                        if let date = hit(point.x - frame.minX, proxy: proxy, keys: keys) {
                            selected = selected == date ? nil : date
                        }
                    }
                    .help("点选日期查看当天明细，再点一次返回整个时段")
                    .accessibilityHidden(true)
            }
        }
    }

    private func axisAnchor(_ index: Int) -> UnitPoint {
        if days.count <= 7 { return .top }
        if index == 0 { return .topLeading }
        if index == days.count - 1 { return .topTrailing }
        return .top
    }

    private func hit(_ x: CGFloat, proxy: ChartProxy, keys: [String]) -> Date? {
        guard x >= 0, x < proxy.plotSize.width,
            let key = proxy.value(atX: x, as: String.self), let index = keys.firstIndex(of: key)
        else { return nil }
        return days[index].date
    }
}

private struct UsageDetails: View {
    @EnvironmentObject private var ws: Workspace
    let summary: UsageSummary
    let project: String?
    let day: UsageDay?
    @Binding var selected: Date?
    // Keep the period and the inspected day independent. Moving the pointer
    // previews a value, and only a date selection needs a second aggregation.
    @State private var dayReports = UsageReports()

    var body: some View {
        let report =
            day.map {
                dayReports.summary(library: ws.library, turns: ws.turns, range: .today, project: project, now: $0.date)
            } ?? summary
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("用量明细").font(.system(size: 14, weight: .semibold))
                if summary.canInspectDay {
                    Picker("明细日期", selection: $selected) {
                        Text("整个时段").tag(Date?.none)
                        ForEach(summary.days.reversed()) { row in
                            Text("\(row.fullLabel) · \(row.totals.tasks) 项").tag(Optional(row.date))
                        }
                    }
                    .labelsHidden().pickerStyle(.menu).controlSize(.small)
                    .accessibilityIdentifier("usage.detail.date")
                    if day != nil {
                        Button("查看整个时段") { selected = nil }.buttonStyle(.link)
                    }
                }
                Spacer(minLength: 4)
                Text(status(report.totals)).multilineTextAlignment(.trailing).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Ink.muted)
                    .help("请求中断且仅保留部分改动计为失败。任务完成后的合并冲突不计为失败。")
            }.font(.system(size: 12))
            if let day, report.totals.tasks == 0 {
                Text(day.fullLabel + " 没有任务。可选择其他日期或查看整个时段。")
                    .font(.system(size: 13)).foregroundStyle(Ink.muted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 16)
            } else {
                UsageTable(report: report)
            }
        }
        .onChange(of: day?.date) { _, date in
            if date == nil { dayReports = UsageReports() }
        }
    }

    private func status(_ totals: UsageTotals) -> String {
        guard totals.tasks > 0 else { return "" }
        var parts = [totals.reported == 0 ? "没有记录到 Token 用量" : "\(totals.reported) 项有用量记录"]
        if totals.running > 0 { parts.append("\(totals.running) 项进行中") }
        if totals.stopped > 0 { parts.append("\(totals.stopped) 项已停止") }
        return parts.joined(separator: " · ")
    }
}

private struct UsageTable: View {
    let report: UsageSummary
    @State private var folded = Set<String>()

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
            Section {
                UsageRow(title: "合计", totals: report.totals, isTotal: true)
                    .background(Ink.flat)
                ForEach(report.agents) { agent in
                    DividerLine()
                    if agent.models.count == 1, let model = agent.models.first {
                        UsageRow(title: agent.title, totals: agent.totals, agent: agent.id, model: model)
                    } else {
                        let collapsed = folded.contains(agent.id)
                        Button {
                            if collapsed { folded.remove(agent.id) } else { folded.insert(agent.id) }
                        } label: {
                            UsageRow(title: agent.title, totals: agent.totals, agent: agent.id, collapsed: collapsed)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(HoverStyle())
                        .help((collapsed ? "展开" : "收起") + " \(agent.models.count) 个模型")
                        .accessibilityValue(collapsed ? "已收起" : "已展开")
                        if !collapsed {
                            ForEach(agent.models) { row in
                                UsageRow(title: row.title, totals: row.totals, model: row)
                            }
                        }
                    }
                }
            } header: {
                HStack(spacing: 8) {
                    Text("智能体与模型").frame(maxWidth: .infinity, alignment: .leading)
                    Text("任务").frame(width: 44, alignment: .trailing)
                    Text("成功 / 失败").frame(width: 76, alignment: .trailing)
                    Text("输入").frame(width: 70, alignment: .trailing)
                    Text("输出").frame(width: 70, alignment: .trailing)
                    Text("缓存读").frame(width: 70, alignment: .trailing)
                    Text("缓存写").frame(width: 70, alignment: .trailing)
                    Text("无记录").frame(width: 48, alignment: .trailing)
                        .help("已结束且没有记录到任何 Token 用量的任务数")
                }
                .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                .padding(.horizontal, 8).frame(height: 28).background(Ink.canvas)
            }
        }
    }
}

private struct UsageRow: View {
    let title: String
    let totals: UsageTotals
    var isTotal = false
    var agent: String?
    var model: UsageModel?
    var collapsed: Bool?

    var body: some View {
        HStack(spacing: 8) {
            label.frame(maxWidth: .infinity, alignment: .leading)
            Text(UsageSummary.short(totals.tasks)).frame(width: 44, alignment: .trailing)
                .help("\(totals.tasks) 项任务")
                .accessibilityLabel("\(totals.tasks) 项任务")
            HStack(spacing: 3) {
                Text(UsageSummary.short(totals.succeeded))
                Text("/").foregroundStyle(Ink.muted)
                Text(UsageSummary.short(totals.failed)).foregroundStyle(totals.failed > 0 ? Ink.red : Ink.muted)
            }
            .frame(width: 76, alignment: .trailing)
            .help("成功 \(totals.succeeded) 项，失败 \(totals.failed) 项")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("成功 \(totals.succeeded) 项，失败 \(totals.failed) 项")
            tokens(.input)
            tokens(.output)
            tokens(.read)
            tokens(.write)
            Text(UsageSummary.short(totals.unreported)).foregroundStyle(totals.unreported > 0 ? Ink.amber : Ink.muted)
                .frame(width: 48, alignment: .trailing)
                .help("\(totals.unreported) 项已结束的任务没有记录到用量")
                .accessibilityLabel("\(totals.unreported) 项已结束的任务没有记录到用量")
        }
        .font(.system(size: 12.5, weight: isTotal ? .semibold : .regular)).monospacedDigit().lineLimit(1)
        .minimumScaleFactor(0.8).padding(.horizontal, 8).padding(.vertical, 7)
    }

    private var label: some View {
        HStack(spacing: 7) {
            if let agent { AgentLogo(id: agent, size: 17) }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).truncationMode(.middle)
                    .fontWeight(agent != nil || isTotal ? .semibold : .regular)
                    .help(agent == nil && model?.model.isEmpty == false ? model?.model ?? title : title)
                if agent != nil, let model {
                    Text(verbatim: model.title).truncationMode(.middle)
                        .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                        .help(model.model.isEmpty ? model.title : model.model)
                }
            }
            if let collapsed {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.muted)
                    .accessibilityHidden(true)
            }
        }.padding(.leading, agent == nil && !isTotal ? 24 : 0)
    }

    private func tokens(_ metric: UsageMetric) -> some View {
        let value = metric.value(totals)
        let known = value > 0
        let detail = metric.description(totals)
        return Text(known ? UsageSummary.short(value, overflowed: totals.overflowed.contains(metric)) : "—")
            .foregroundStyle(known ? Ink.text : Ink.muted)
            .frame(width: 70, alignment: .trailing)
            .help(detail)
            .accessibilityLabel(detail)
    }
}

private struct AccountQuotas: View {
    @ObservedObject var center: QuotaCenter

    var body: some View {
        QuotaPanel(providers: center.providers, snapshots: center.snapshots, refreshing: center.refreshing) {
            center.refresh()
        }.onAppear { center.tick() }
    }
}

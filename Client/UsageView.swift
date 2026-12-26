import SwiftUI

struct UsageView: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var range = UsageRange.week
    @State private var project: String?

    @State private var live = true
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                Text("用量统计").font(.system(size: 17, weight: .semibold))
                Picker("显示内容", selection: $live) {
                    Text("实时额度").tag(true)
                    Text("本机用量").tag(false)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 208)
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(SoftStyle()).keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 22).frame(height: 60)
            DividerLine()
            if live {
                AccountQuotas(center: ws.quotas)
            } else {
                history
            }
        }.frame(width: 710, height: 510).background(Ink.canvas).foregroundStyle(Ink.text).tint(Ink.accent)
    }

    private var history: some View {
        let summary = UsageSummary(library: ws.library, turns: ws.turns, range: range, project: project)
        return VStack(spacing: 0) {
            filters(summary.projects)
            if summary.totals.tasks == 0 {
                ContentUnavailableView(
                    "暂无任务记录", systemImage: "chart.bar",
                    description: Text(
                        range == .all && project == nil ? "完成任务后，这里会显示智能体上报的用量。" : "换个时段或项目试试。")
                )
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        UsageOverview(totals: summary.totals)
                        // One day has no trend to show.
                        if range != .today {
                            UsageTrend(days: summary.days, outside: summary.outsideTrend)
                        }
                        UsageTable(agents: summary.agents)
                    }.padding(.horizontal, 22).padding(.vertical, 14)
                }
            }
            DividerLine()
            Text("按任务开始日期统计。“未上报”表示没有收到用量数据，不等于零用量。各智能体的输入口径不同，部分已包含缓存，因此不合计总量。这里不含费用和订阅额度。")
                .font(.system(size: 11)).lineSpacing(2).foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.vertical, 10)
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
                // Keep the selection valid if its project disappears while the sheet is open.
                if let project, !projects.contains(where: { $0.id == project }) {
                    Text((project as NSString).lastPathComponent).tag(Optional(project))
                }
            }.labelsHidden().pickerStyle(.menu).frame(maxWidth: 230).help("按项目筛选")
        }.padding(.horizontal, 22).padding(.top, 12).padding(.bottom, 4)
    }
}

private struct UsageOverview: View {
    let totals: UsageTotals

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 0) {
                count("任务", totals.tasks, Ink.text)
                count("成功", totals.succeeded, Ink.green)
                count("失败", totals.failed, totals.failed > 0 ? Ink.red : Ink.text)
                tokens("输入", totals.input)
                tokens("输出", totals.output)
                tokens("缓存读取", totals.cacheRead)
                tokens("缓存写入", totals.cacheWrite)
            }
            .padding(.vertical, 12)
            .background(Ink.flat, in: RoundedRectangle(cornerRadius: 9))
            Text(note).font(.system(size: 12)).foregroundStyle(Ink.muted)
                .help("成功表示智能体完成了任务，合并文件时的冲突不计为失败。")
        }
    }

    private var note: String {
        var parts = ["\(totals.reported) 项已上报用量", "\(totals.unreported) 项未上报"]
        if totals.stopped > 0 { parts.append("\(totals.stopped) 项已停止") }
        if totals.running > 0 { parts.append("\(totals.running) 项进行中") }
        return parts.joined(separator: " · ")
    }

    private func count(_ label: String, _ value: Int, _ color: Color) -> some View {
        cell(label, UsageSummary.short(value), color, detail: "\(label) \(UsageSummary.exact(value)) 项")
    }

    private func tokens(_ label: String, _ value: Int) -> some View {
        let known = totals.reported > 0
        return cell(
            label, known ? UsageSummary.short(value) : "—", known ? Ink.text : Ink.muted,
            detail: known ? "\(label) \(UsageSummary.exact(value)) tokens" : "\(label)未上报")
    }

    private func cell(_ label: String, _ value: String, _ color: Color, detail: String) -> some View {
        VStack(spacing: 5) {
            Text(value).font(.system(size: 16, weight: .semibold)).monospacedDigit().foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.system(size: 11.5)).foregroundStyle(Ink.muted)
        }
        .frame(maxWidth: .infinity)
        .help(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail)
    }
}

private enum UsageMetric: String, CaseIterable, Identifiable {
    case output, input, tasks
    var id: String { rawValue }
    var title: String {
        switch self {
        case .output: return "输出"
        case .input: return "输入"
        case .tasks: return "任务"
        }
    }
    func value(_ totals: UsageTotals) -> Int {
        switch self {
        case .output: return totals.output
        case .input: return totals.input
        case .tasks: return totals.tasks
        }
    }
}

private struct UsageTrend: View {
    let days: [UsageDay]
    let outside: Int
    @State private var metric = UsageMetric.output

    var body: some View {
        let peak = days.map { metric.value($0.totals) }.max() ?? 0
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("每日趋势").font(.system(size: 13, weight: .semibold))
                Text("单日最高 \(UsageSummary.short(peak))\(metric == .tasks ? " 项" : " tokens")")
                    .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Ink.muted)
                Spacer()
                Picker("趋势指标", selection: $metric) {
                    ForEach(UsageMetric.allCases) { Text($0.title).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 156)
            }
            HStack(alignment: .bottom, spacing: days.count > 31 ? 2 : 4) {
                ForEach(days) { day in bar(day, peak: peak) }
            }.frame(height: 58)
            HStack {
                Text(days.first.map { label($0.date) } ?? "")
                Spacer()
                if outside > 0 { Text("另有 \(outside) 项日期缺失或超出图表范围") }
                Spacer()
                Text(days.last.map { label($0.date) } ?? "")
            }.font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.muted)
        }
    }

    private func bar(_ day: UsageDay, peak: Int) -> some View {
        let value = metric.value(day.totals)
        let height = value > 0 && peak > 0 ? max(4, 56 * CGFloat(value) / CGFloat(peak)) : 2
        let detail = describe(day)
        return ZStack(alignment: .bottom) {
            Color.clear
            RoundedRectangle(cornerRadius: 2)
                .fill(value > 0 ? Ink.accent : day.totals.tasks > 0 ? Ink.amber : Ink.line)
                .frame(maxWidth: 34).frame(height: height)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .help(detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail)
    }

    private func describe(_ day: UsageDay) -> String {
        let totals = day.totals
        guard totals.tasks > 0 else { return label(day.date) + "，无任务" }
        var parts = [label(day.date), "\(totals.tasks) 项任务"]
        if totals.reported > 0 {
            parts.append("输入 \(UsageSummary.exact(totals.input))")
            parts.append("输出 \(UsageSummary.exact(totals.output))")
        }
        if totals.unreported > 0 { parts.append("\(totals.unreported) 项未上报用量") }
        if totals.running > 0 { parts.append("\(totals.running) 项进行中") }
        return parts.joined(separator: "，")
    }

    private func label(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.month, .day], from: date)
        return "\(parts.month ?? 1)/\(parts.day ?? 1)"
    }
}

private struct UsageTable: View {
    let agents: [UsageAgent]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("智能体与模型").frame(maxWidth: .infinity, alignment: .leading)
                Text("任务").frame(width: 40, alignment: .trailing)
                Text("成功/失败").frame(width: 62, alignment: .trailing)
                Text("输入").frame(width: 66, alignment: .trailing)
                Text("输出").frame(width: 66, alignment: .trailing)
                Text("缓存读").frame(width: 66, alignment: .trailing)
                Text("缓存写").frame(width: 66, alignment: .trailing)
                Text("未上报").frame(width: 42, alignment: .trailing)
            }.font(.system(size: 11.5)).foregroundStyle(Ink.muted).padding(.bottom, 7)
            ForEach(agents) { agent in
                DividerLine()
                UsageRow(title: agent.title, detail: agent.title, totals: agent.totals, heading: true)
                ForEach(agent.models) { row in
                    UsageRow(
                        title: row.title, detail: row.model.isEmpty ? row.title : row.model, totals: row.totals,
                        heading: false)
                }
            }
        }
    }
}

private struct UsageRow: View {
    let title: String
    let detail: String
    let totals: UsageTotals
    let heading: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(title).lineLimit(1).truncationMode(.middle).help(detail)
                .padding(.leading, heading ? 0 : 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(UsageSummary.short(totals.tasks)).frame(width: 40, alignment: .trailing)
            HStack(spacing: 3) {
                Text("\(totals.succeeded)")
                Text("/").foregroundStyle(Ink.muted)
                Text("\(totals.failed)").foregroundStyle(totals.failed > 0 ? Ink.red : Ink.muted)
            }
            .frame(width: 62, alignment: .trailing)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("成功 \(totals.succeeded) 项，失败 \(totals.failed) 项")
            tokens("输入", totals.input)
            tokens("输出", totals.output)
            tokens("缓存读取", totals.cacheRead)
            tokens("缓存写入", totals.cacheWrite)
            Text("\(totals.unreported)").foregroundStyle(totals.unreported > 0 ? Ink.amber : Ink.muted)
                .frame(width: 42, alignment: .trailing)
                .accessibilityLabel("\(totals.unreported) 项未上报")
        }
        .font(.system(size: 12, weight: heading ? .semibold : .regular)).monospacedDigit().lineLimit(1)
        .padding(.vertical, 6)
    }

    private func tokens(_ label: String, _ value: Int) -> some View {
        let known = totals.reported > 0
        let detail = known ? "\(label) \(UsageSummary.exact(value)) tokens" : "\(label)未上报"
        return Text(known ? UsageSummary.short(value) : "—")
            .foregroundStyle(known ? Ink.text : Ink.muted)
            .frame(width: 66, alignment: .trailing)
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

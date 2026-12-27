import SwiftUI

struct QuotaBar: View {
    @ObservedObject var center: QuotaCenter
    let open: () -> Void

    @AppStorage("quotaBarCompact") private var compact = false

    var body: some View {
        if !center.providers.isEmpty {
            VStack(spacing: 0) {
                DividerLine()
                HStack(spacing: 4) {
                    TimelineView(.periodic(from: .now, by: 10)) { context in
                        ViewThatFits(in: .horizontal) {
                            providers(at: context.date)
                            ScrollView(.horizontal) { providers(at: context.date) }
                        }
                    }
                    DividerLine(vertical: true).frame(height: 16)
                    refresh
                    IconAction(
                        compact ? "chevron.up" : "chevron.down", compact ? "展开额度详情" : "将额度栏收为一行",
                        size: 11, length: 26
                    ) { compact.toggle() }
                }.padding(.horizontal, 8).frame(height: compact ? 32 : 46)
            }.background(Ink.side)
        }
    }

    private func providers(at now: Date) -> some View {
        // Only a day change, an expiry or a stale reading changes time-dependent text.
        let day = Calendar(identifier: .gregorian).startOfDay(for: now)
        return HStack(spacing: 3) {
            ForEach(center.providers, id: \.self) { id in
                let snapshot = center.snapshots[id]
                if id != center.providers.first { DividerLine(vertical: true).frame(height: compact ? 14 : 22) }
                Button(action: open) {
                    QuotaItem(
                        id: id, snapshot: snapshot, day: day,
                        active: snapshot?.windows.filter { !$0.expired(at: now) } ?? [],
                        stale: snapshot?.stale(at: now) == true,
                        busy: center.refreshing.contains(id), compact: compact
                    ).equatable()
                }
                .buttonStyle(HoverStyle())
                .frame(minWidth: 112, idealWidth: 112, maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private var refresh: some View {
        let pending = center.refreshing
        if center.providers.allSatisfy(pending.contains) {
            Waiting(size: 12).frame(width: 26, height: 26)
                .help("正在刷新全部额度").accessibilityLabel("正在刷新全部额度")
        } else {
            // The center already skips in-flight queries. One slow provider needn't block the rest.
            let title = pending.isEmpty ? "刷新所有额度" : "刷新其他额度，另有 \(pending.count) 项查询中"
            IconAction("arrow.clockwise", title, size: 12, length: 26) { center.refresh() }
        }
    }
}

private struct QuotaItem: View, Equatable {
    let id: String
    let snapshot: QuotaSnapshot?
    let day: Date
    let active: [QuotaWindow]
    let stale: Bool
    let busy: Bool
    let compact: Bool

    private struct Reading {
        let label: String
        let amount: String?
        let remaining: Double?
        let reset: String
    }

    // Format each active window once for both the bar and its detailed tooltip.
    private func reading(_ window: QuotaWindow) -> Reading {
        let percent = window.percent
        // The parent has already removed every window expired at the current tick.
        let amount = percent.map { "余 " + $0 } ?? window.balanceText(for: id, at: day)
        return Reading(
            label: window.label, amount: amount, remaining: percent == nil ? nil : window.remaining,
            reset: timestamp(window.resetsAt).map { $0 + " 重置" } ?? "重置时间未提供")
    }

    private var state: String {
        if busy { return "查询中" }
        switch snapshot?.status {
        case "login": return id == "deepseek" ? "检查密钥" : "待登录"
        case "limited": return "查询受限"
        case "missing": return id == "deepseek" ? "待配置" : "未安装"
        case "unsupported": return "暂不支持"
        case "ok": return snapshot?.windows.isEmpty == false ? "待刷新" : "未提供"
        case "unavailable": return "暂不可用"
        default: return "待查询"
        }
    }

    private func timestamp(_ value: Double?) -> String? {
        guard let value, value.isFinite, value > 0, value < 100_000_000_000 else { return nil }
        let date = Date(timeIntervalSince1970: value)
        let calendar = Calendar(identifier: .gregorian)
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        let prefix = calendar.isDate(date, inSameDayAs: day) ? "" : "\(parts.month ?? 0)/\(parts.day ?? 0) "
        return prefix + time
    }

    private func help(_ windows: [Reading], updated: String) -> String {
        var notes = [AgentInfo.name(id) + " · 查看所有额度  ⇧⌘U"]
        if busy || snapshot?.isLive != true || windows.isEmpty { notes.append(state) }
        if let text = snapshot?.message?.trimmed, !text.isEmpty { notes.append(text) }
        if !windows.isEmpty { notes.append(updated) }
        for row in windows {
            let value = row.amount ?? "未提供额度"
            notes.append(row.label + "  " + value + (id == "deepseek" ? "" : "  " + row.reset))
        }
        return notes.joined(separator: "\n")
    }

    private func detail(_ current: Reading?, windows: [Reading], updated: String) -> String {
        if busy { return "正在更新额度" }
        if let current {
            if stale {
                return snapshot?.isLive == true ? updated : state + " · " + updated
            }
            if id == "deepseek" {
                if let other = windows.first(where: { $0.label != current.label }), let amount = other.amount {
                    return other.label + " " + amount
                }
                return current.label + "余额"
            }
            let window = current.label.replacingOccurrences(of: "Gemini · ", with: "")
            return window + " · " + current.reset
        }
        switch snapshot?.status {
        case "login", "missing": return id == "deepseek" ? "检查 API Key" : "检查账号与 CLI"
        case "unsupported": return "平台未提供额度"
        case "ok": return snapshot?.windows.isEmpty == false ? "已过重置时间" : "查看额度详情"
        default: return "查看额度详情"
        }
    }

    private func color(_ current: Reading?) -> Color {
        guard !stale, let current else { return Ink.muted }
        guard let remaining = current.remaining else { return current.amount == nil ? Ink.muted : Ink.text }
        if remaining < 10 { return Ink.red }
        return remaining < 25 ? Ink.amber : Ink.green
    }

    var body: some View {
        let windows = active.map(reading)
        let current = windows.first { $0.amount != nil } ?? windows.first
        let updated = timestamp(snapshot?.checkedAt).map { (stale ? "上次数据 " : "更新于 ") + $0 } ?? "更新时间未提供"
        let amount = (current?.amount).map { (stale ? "上次 " : "") + $0 }
        let balance = amount ?? (current == nil || busy || snapshot?.isLive != true ? state : "未提供")
        let logo = AgentLogo(id: id, size: compact ? 15 : 17, gemini: current?.label.hasPrefix("Gemini · ") == true)
        let information = help(windows, updated: updated)
        let value = Text(balance).fontWeight(.semibold).foregroundStyle(color(current))
        let name = Text(logo.name).fontWeight(.medium)

        VStack(spacing: 2) {
            HStack(spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        logo
                        name
                        value
                    }
                    HStack(spacing: 4) {
                        name
                        value
                    }
                    HStack(spacing: 3) {
                        logo
                        value
                    }
                    HStack(spacing: 5) {
                        logo
                        Text("查看额度").foregroundStyle(Ink.muted)
                    }
                }
                if busy && amount != nil { Waiting(size: 10) }
            }
            if !compact {
                ViewThatFits(in: .horizontal) {
                    Text(detail(current, windows: windows, updated: updated))
                    if let current, !busy && !stale && id != "deepseek" {
                        Text(current.reset)
                    } else {
                        Text(stale ? updated : "查看额度详情")
                    }
                }
                .font(.system(size: 11)).foregroundStyle(Ink.muted)
            }
        }
        .font(.system(size: 12)).monospacedDigit().lineLimit(1)
        .padding(.horizontal, 3).frame(maxWidth: .infinity).frame(height: compact ? 28 : 42)
        .contentShape(Rectangle()).help(information)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: AgentInfo.name(id) + "，" + balance))
        .accessibilityHint(Text(verbatim: information))
    }
}

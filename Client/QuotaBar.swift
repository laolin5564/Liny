import SwiftUI

struct QuotaBar: View {
    @ObservedObject var center: QuotaCenter
    let open: () -> Void

    var body: some View {
        if !center.providers.isEmpty { bar }
    }

    private var bar: some View {
        VStack(spacing: 0) {
            DividerLine()
            HStack(spacing: 4) {
                TimelineView(.periodic(from: .now, by: 10)) { context in
                    HStack(spacing: 4) {
                        ForEach(center.providers, id: \.self) { id in
                            if id != center.providers.first { DividerLine(vertical: true).frame(height: 23) }
                            Button(action: open) {
                                QuotaItem(
                                    id: id, snapshot: center.snapshots[id], now: context.date,
                                    busy: center.refreshing.contains(id))
                            }.buttonStyle(HoverStyle())
                        }
                    }
                }
                if center.refreshing.isEmpty {
                    IconAction("arrow.clockwise", "刷新所有额度", size: 12, length: 25) { center.refresh() }
                } else {
                    Waiting(size: 12).frame(width: 25).help("正在刷新额度")
                }
            }.padding(.horizontal, 8).frame(height: 52)
        }.background(Ink.side)
    }
}

private struct QuotaItem: View {
    let id: String
    let snapshot: QuotaSnapshot?
    let now: Date
    let busy: Bool

    private var current: QuotaWindow? {
        snapshot?.windows.first { !$0.expired(at: now) && $0.remaining != nil }
            ?? snapshot?.windows.first { !$0.expired(at: now) }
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
    private func reset(_ window: QuotaWindow) -> String {
        guard let value = window.resetsAt else { return "未提供重置时间" }
        let date = Date(timeIntervalSince1970: value)
        let parts = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        let day = Calendar.current.isDate(date, inSameDayAs: now) ? "" : "\(parts.month ?? 0)/\(parts.day ?? 0) "
        return day + time + " 重置"
    }
    private var help: String {
        var notes = [AgentInfo.name(id) + " · 查看所有额度  ⇧⌘U"]
        if let text = snapshot?.message { notes.append(text) }
        if snapshot?.stale(at: now) == true, snapshot?.windows.isEmpty == false { notes.append("上次数据") }
        for row in snapshot?.windows ?? [] where !row.expired(at: now) {
            let value = row.percent.map { "余 " + $0 } ?? row.detail ?? "未提供"
            notes.append(row.label + "  " + value + (id == "deepseek" ? "" : "  " + reset(row)))
        }
        return notes.joined(separator: "\n")
    }
    private var balance: String {
        guard let current else { return state }
        if id == "deepseek", let amount = current.detail {
            return (snapshot?.stale(at: now) == true ? "上次 " : "") + amount
        }
        guard let percent = current.percent else {
            return current.detail?.hasPrefix("剩余 ") == true ? (current.detail ?? "") : "未提供"
        }
        return (snapshot?.stale(at: now) == true ? "上次 " : "余 ") + percent
    }
    private var detail: String {
        if let current {
            if id == "deepseek" {
                if let other = snapshot?.windows.dropFirst().first, let amount = other.detail {
                    return other.label + " " + amount
                }
                return current.label + "余额"
            }
            let window = current.label.replacingOccurrences(of: "Gemini · ", with: "")
            return window + " · " + reset(current)
        }
        switch snapshot?.status {
        case "login", "missing": return id == "deepseek" ? "检查 API Key" : "检查账号与 CLI"
        case "unsupported": return "检查 CLI 版本"
        case "ok": return "等待新额度"
        default: return busy ? "正在更新额度" : "查看额度详情"
        }
    }
    private var value: some View {
        Text(balance).monospacedDigit().fontWeight(.semibold)
            .foregroundStyle(
                snapshot?.stale(at: now) != false
                    ? Ink.muted : (current?.remaining ?? 100) <= 10 ? Ink.amber : Ink.green)
    }
    var body: some View {
        let logo = AgentLogo(id: id, size: 18, gemini: current?.label.hasPrefix("Gemini · ") == true)
        HStack(spacing: 7) {
            logo
            ViewThatFits(in: .horizontal) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(logo.name).fontWeight(.medium)
                        value
                    }
                    Text(detail).font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.muted)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(logo.name).fontWeight(.medium)
                    value
                }
            }.font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.86)
        }.frame(maxWidth: .infinity, alignment: .center).padding(.horizontal, 3).frame(height: 44)
            .contentShape(Rectangle()).help(help).accessibilityElement(children: .combine)
    }
}

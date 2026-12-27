import SwiftUI

/// Remaining allowance for every provider. The hosting sheet owns the title, close button and size.
struct QuotaPanel: View {
    let providers: [String]
    let snapshots: [String: QuotaSnapshot]
    let refreshing: Set<String>
    let refresh: () -> Void

    private var busy: Bool { providers.contains { refreshing.contains($0) } }
    private var allBusy: Bool { providers.allSatisfy { refreshing.contains($0) } }

    var body: some View {
        if providers.isEmpty {
            ContentUnavailableView(
                "暂无已启用的智能体", systemImage: "cpu",
                description: Text("在“设置”里的“智能体”中启用后，即可查看额度。")
            ).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            accounts
        }
    }

    private var accounts: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(providers.contains("deepseek") ? "DeepSeek 按币种显示账户余额，其他平台显示剩余额度。" : "百分比均为剩余额度，进度条越长，剩余越多。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                Spacer(minLength: 8)
                Button(action: refresh) {
                    HStack(spacing: 6) {
                        if allBusy {
                            Waiting(size: 10)
                        } else {
                            Image(systemName: "arrow.clockwise").accessibilityHidden(true)
                        }
                        Text(allBusy ? "正在刷新" : (busy ? "刷新其他额度" : "全部刷新"))
                    }
                }
                .buttonStyle(SoftStyle()).disabled(allBusy).opacity(allBusy ? 0.6 : 1)
                .fixedSize()
                .help(busy ? "正在刷新 \(refreshing.count) 项，查询中的额度不会重复请求" : "重新查询已启用智能体的剩余额度")
            }
            .padding(.horizontal, 22).padding(.vertical, 10)
            DividerLine()
            ScrollView {
                // One clock drives countdowns and hides values as soon as a reset passes.
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(providers, id: \.self) { id in
                            if id != providers.first { DividerLine() }
                            QuotaPanelProvider(
                                id: id, snapshot: snapshots[id], refreshing: refreshing.contains(id),
                                now: context.date
                            )
                            .padding(.vertical, 14)
                        }
                    }
                    .padding(.horizontal, 22).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(Ink.text).tint(Ink.accent)
    }
}

private struct QuotaPanelProvider: View {
    let id: String
    let snapshot: QuotaSnapshot?
    let refreshing: Bool
    let now: Date

    private var stale: Bool { snapshot?.stale(at: now) ?? false }

    private var showsValues: Bool {
        snapshot?.windows.contains {
            (!$0.expired(at: now) && $0.percent != nil) || $0.balanceText(for: id, at: now) != nil
        } == true
    }

    private var status: (title: String, color: Color) {
        guard let snapshot else { return ("未提供", Ink.hint) }
        switch snapshot.status {
        case "ok":
            if !snapshot.windows.isEmpty && snapshot.windows.allSatisfy({ $0.expired(at: now) }) {
                return ("待刷新", Ink.amber)
            }
            if !showsValues { return ("未提供额度", Ink.muted) }
            return stale ? ("数据较旧", Ink.amber) : ("已更新", Ink.green)
        case "login": return (id == "deepseek" ? "检查密钥" : "登录失效", Ink.red)
        case "missing": return ("未就绪", Ink.amber)
        case "unsupported": return ("暂不支持", Ink.hint)
        case "unavailable": return ("查询失败", Ink.red)
        case "limited": return ("查询受限", Ink.amber)
        default: return ("状态异常", Ink.amber)
        }
    }

    private var message: String? {
        guard let snapshot else { return refreshing ? nil : "尚未取得额度信息，可刷新重试。" }
        if let text = snapshot.message?.trimmed, !text.isEmpty { return text }
        switch snapshot.status {
        case "ok": return nil
        case "login": return id == "deepseek" ? "请在智能体设置中检查 API Key。" : "请在对应电脑上重新登录，然后刷新。"
        case "missing": return id == "deepseek" ? "请在智能体设置中填写 API Key。" : "没有找到可用的客户端或登录信息。"
        case "unsupported": return "这个平台暂未提供额度查询。"
        case "limited": return "平台限制了额度查询，请稍后刷新。"
        default: return "平台没有返回可用的额度信息，请稍后刷新。"
        }
    }

    private var origin: String? {
        guard let snapshot else { return nil }
        let source = snapshot.source?.trimmed ?? ""
        // On a failed refresh the center keeps the timestamp of the last valid data.
        let label = snapshot.isLive ? "更新于 " : (snapshot.windows.isEmpty ? "检查于 " : "上次更新于 ")
        let time =
            QuotaPanelTime.valid(snapshot.checkedAt)
            ? label + QuotaPanelTime.stamp(snapshot.checkedAt) : "更新时间未提供"
        return time + "  ·  " + (source.isEmpty ? "来源未提供" : "来源 " + source)
    }

    var body: some View {
        let status = self.status
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                AgentGlyph(id: id, size: 19)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Text(AgentInfo.name(id)).font(.system(size: 14, weight: .semibold))
                        if snapshot != nil || !refreshing {
                            StatusDot(color: status.color, size: 6)
                            Text(status.title).font(.system(size: 12)).foregroundStyle(status.color)
                        }
                        if refreshing {
                            Waiting(size: 10)
                            Text("正在刷新").font(.system(size: 12)).foregroundStyle(Ink.muted)
                        }
                    }
                    if let origin {
                        Text(origin).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Ink.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let message {
                Text(message).font(.system(size: 12)).lineSpacing(2)
                    .foregroundStyle(snapshot == nil || snapshot?.isLive == true ? Ink.muted : status.color)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if stale && showsValues {
                Label(
                    snapshot?.isLive == true ? "以下是上次数据，已超过 10 分钟未更新。" : "以下是上次数据，不代表当前余额。",
                    systemImage: "clock.arrow.circlepath"
                )
                .font(.system(size: 12)).foregroundStyle(Ink.amber)
            }
            if let snapshot, !snapshot.windows.isEmpty {
                VStack(alignment: .leading, spacing: 13) {
                    // Labels come from providers and are not guaranteed to be unique.
                    ForEach(Array(snapshot.windows.enumerated()), id: \.offset) { item in
                        if id == "deepseek" {
                            HStack {
                                Text(item.element.label + "余额").font(.system(size: 12.5, weight: .medium))
                                Spacer()
                                let fallback = item.element.expired(at: now) ? "待刷新" : "未提供"
                                Text(item.element.balanceText(for: id, at: now) ?? fallback).monospacedDigit()
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(stale ? Ink.muted : Ink.text)
                            }.accessibilityElement(children: .combine)
                        } else {
                            QuotaPanelRow(window: item.element, provider: id, stale: stale, now: now)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct QuotaPanelRow: View {
    let window: QuotaWindow
    let provider: String
    let stale: Bool
    let now: Date

    private var expired: Bool { window.expired(at: now) }
    private var percent: String? { expired ? nil : window.percent }
    private var remaining: Double? { percent == nil ? nil : window.remaining }

    private var color: Color {
        guard let remaining, !stale else { return Ink.hint }
        if remaining < 10 { return Ink.red }
        return remaining < 25 ? Ink.amber : Ink.green
    }

    private var title: String {
        let label = window.label.trimmed
        return label.isEmpty ? "未命名额度" : label
    }

    /// A provider's note may repeat the old balance, so it expires with the window.
    private var detail: String? {
        guard !expired, let text = window.detail?.trimmed, !text.isEmpty else { return nil }
        return text
    }

    private var resetsAt: Double? {
        guard let value = window.resetsAt, QuotaPanelTime.valid(value) else { return nil }
        return value
    }

    var body: some View {
        let count = percent == nil ? window.balanceText(for: provider, at: now) : nil
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                if count == nil, let detail {
                    Text(detail).font(.system(size: 11.5)).lineSpacing(2).foregroundStyle(Ink.muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if remaining != nil {
                QuotaPanelBar(remaining: remaining, color: color)
                    .frame(width: 140, height: 7).padding(.top, 5)
            }
            VStack(alignment: .trailing, spacing: 4) {
                if let amount = percent.map({ "剩余 " + $0 }) ?? count {
                    Text(amount).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(stale ? Ink.muted : (count == nil ? color : Ink.text))
                    if stale { Text("上次数据").font(.system(size: 11.5)).foregroundStyle(Ink.amber) }
                } else {
                    Text(expired ? "待刷新" : "剩余未提供").font(.system(size: 12.5)).foregroundStyle(Ink.muted)
                }
            }
            .lineLimit(1).fixedSize().frame(minWidth: 92, alignment: .trailing)
            reset.font(.system(size: 12)).monospacedDigit().lineLimit(1)
                .frame(width: 164, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    private var reset: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if let resetsAt {
                Text(QuotaPanelTime.stamp(resetsAt) + " 重置")
                Text(expired ? "已过重置时间" : "还有 " + QuotaPanelTime.countdown(to: resetsAt, now: now))
                    .foregroundStyle(expired ? Ink.amber : Ink.muted)
            } else {
                Text(expired ? "已过重置时间" : "重置时间未提供").foregroundStyle(Ink.muted)
            }
        }
    }
}

private struct QuotaPanelBar: View {
    let remaining: Double?
    let color: Color

    var body: some View {
        GeometryReader { area in
            ZStack(alignment: .leading) {
                Capsule().fill(Ink.selection)
                if let remaining, remaining > 0 {
                    Capsule().fill(color.opacity(0.7))
                        .frame(width: max(3, area.size.width * CGFloat(min(remaining, 100) / 100)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private enum QuotaPanelTime {
    /// Bounds keep malformed timestamps away from calendar and integer conversion.
    static func valid(_ value: Double) -> Bool { value.isFinite && value > 0 && value < 100_000_000_000 }

    static func stamp(_ value: Double) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents(
            [.month, .day, .hour, .minute], from: Date(timeIntervalSince1970: value))
        let clock = String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
        return "\(parts.month ?? 1)月\(parts.day ?? 1)日 " + clock
    }

    static func countdown(to value: Double, now: Date) -> String {
        let seconds = max(0, Int((value - now.timeIntervalSince1970).rounded(.up)))
        let days = seconds / 86_400
        let hours = seconds % 86_400 / 3_600
        let minutes = seconds % 3_600 / 60
        if days > 0 { return "\(days) 天 \(hours) 小时 \(minutes) 分" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        if minutes > 0 { return "\(minutes) 分 \(seconds % 60) 秒" }
        return "\(seconds) 秒"
    }
}

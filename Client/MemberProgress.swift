import SwiftUI

/// What one member is doing now. Collapsed cards show the newest step, an
/// expanded card lists the recent messages and tools until the reply arrives.
struct MemberProgress: View {
    let ws: Workspace
    let item: Step
    let expanded: Bool

    private var updates: [Step] { item.updates ?? [] }
    private var working: Bool { item.state == "busy" }

    private var age: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            Text(item.updateAge(at: context.date) ?? "").monospacedDigit().foregroundStyle(Ink.hint)
        }.fixedSize()
    }

    var body: some View {
        if expanded {
            if !updates.isEmpty {
                recent
            } else if working && !item.isWaitingForMember {
                Text("还没有新消息，成员开始输出后会显示在这里。")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 4)
            }
        } else if working, let latest = item.latestUpdate {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("最新").fontWeight(.medium).foregroundStyle(Ink.muted).fixedSize()
                Text(verbatim: latest).lineLimit(1).truncationMode(.tail).foregroundStyle(Ink.text)
                Spacer(minLength: 0)
                age
            }.font(.system(size: 12)).padding(.horizontal, 4)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("memberLatest-" + item.id)
        }
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 8) {
            DividerLine()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    progressTitle
                    earlier
                    Spacer(minLength: 0)
                    if working { age }
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        progressTitle
                        Spacer(minLength: 0)
                        if working { age }
                    }
                    earlier
                }
            }.font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(updates) { step in
                        if step.kind == "tool" {
                            ToolRow(ws: ws, item: step, jid: item.id, agent: item.provider ?? "").equatable()
                        } else {
                            MessageMarkdown(text: step.body, streaming: working && step.id == updates.last?.id)
                                .equatable().fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: 340).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("memberUpdates-" + item.id)
            DividerLine()
        }
    }

    private var progressTitle: some View {
        Text(working ? "最新进展" : (item.state == "error" ? "失败前的进展" : "停止前的进展"))
            .fontWeight(.medium).fixedSize()
    }

    @ViewBuilder private var earlier: some View {
        if let count = item.earlierUpdates, count > 0 {
            Text("更早的 \(count) 步未显示").fixedSize(horizontal: false, vertical: true)
        }
    }
}

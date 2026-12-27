import SwiftUI

struct PendingBar: View {
    let value: Submission
    var onAccepted: () -> Void = {}
    var onRejected: () -> Void = {}
    @EnvironmentObject private var store: PhoneStore
    @State private var error = ""
    private var lookup: Bool { store.catalog?.receiptLookup == true }
    private var queryFirst: Bool { lookup && !store.missingReceipt }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.sending ? "正在发送…" : store.checkingReceipt ? "正在核对回执…" : "等待电脑确认")
                        .font(.footnote.bold()).accessibilityIdentifier("delivery.state")
                    let project = store.catalog?.projectLabel(value.pid) ?? value.pid
                    Text(verbatim: project + " · " + value.deliveryPreview)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if store.sending || store.checkingReceipt {
                    ProgressView()
                } else {
                    Button(queryFirst ? "核对回执" : "按原编号重试") { check(readOnly: queryFirst) }
                        .font(.subheadline).frame(minHeight: 44)
                        .accessibilityIdentifier("delivery.check")
                        .accessibilityHint(queryFirst ? "只查原任务，不会补发" : "重新提交原请求，电脑未受理才会执行")
                    Menu {
                        if queryFirst { Button("按原编号重试") { check(readOnly: false) } }
                        if lookup && !queryFirst { Button("核对回执") { check(readOnly: true) } }
                        Button("复制内容") { UIPasteboard.general.string = value.prompt }
                        Button("复制请求编号") { UIPasteboard.general.string = value.requestID }
                        Button("放弃核对（不停止电脑任务）", role: .destructive) {
                            guard !store.sending, store.pending == value else { return }
                            do { try store.discardPending() } catch { self.error = error.localizedDescription }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("待确认任务操作")
                    .accessibilityIdentifier("delivery.actions")
                }
            }
            if !store.sending {
                let reason = error.isEmpty ? store.pendingIssue : error
                let info = store.checkingReceipt || queryFirst
                    ? "只查询原任务，不会补发。" : "点「按原编号重试」会重新提交原请求，电脑未受理才会执行。"
                Text((reason.isEmpty ? "" : reason + " · ") + info)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal).padding(.vertical, 6).background(.bar)
    }

    private func check(readOnly: Bool) {
        guard !store.sending, store.pending == value else { return }
        error = ""
        Task {
            do {
                if readOnly { await store.checkReceipt(value) }
                else { try await store.send(value, fromOutbox: true) }
                if store.recentReceipts.first?.requestID == value.requestID { onAccepted() }
            } catch LinkFailure.rejected where store.failedRetry?.submission == value {
                onRejected()
            } catch {
                guard store.pending == value, store.pendingIssue.isEmpty else { return }
                self.error = error.localizedDescription
            }
        }
    }
}

struct DeliveryBar: View {
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        VStack(spacing: 0) {
            if let pending = store.pending {
                PendingBar(value: pending).id(pending.requestID)
            } else if let failed = store.failedRetry {
                rejection(failed)
            } else if let accepted = store.deliveryNotice {
                HStack {
                    Button {
                        store.openReceipt(accepted)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("电脑已受理 · 查看任务").font(.footnote.bold())
                            Text(
                                verbatim: (store.catalog?.projectLabel(accepted.pid) ?? accepted.pid)
                                    + " · " + accepted.preview
                            )
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .accessibilityIdentifier("delivery.open")
                    Button {
                        store.dismissDeliveryNotice(accepted)
                    } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("关闭受理提示")
                }
                .padding(.horizontal).padding(.vertical, 4).background(.bar)
            }
            if !store.receiptSaveIssue.isEmpty {
                HStack {
                    Text(store.receiptSaveIssue).font(.footnote)
                    Spacer()
                    Button("重新保存") { store.saveDeliveryState() }
                        .frame(minHeight: 44).accessibilityIdentifier("delivery.save")
                }
                .padding(.horizontal).background(.bar)
            }
        }
    }

    private func rejection(_ failed: RejectedTask) -> some View {
        let request = failed.submission
        return VStack(alignment: .leading, spacing: 4) {
            Text("未受理 · " + failed.message).font(.footnote.bold())
            Text(verbatim: (store.catalog?.projectLabel(request.pid) ?? request.pid) + " · " + request.deliveryPreview)
                .lineLimit(2).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("复制原文") { UIPasteboard.general.string = failed.prompt }
                if !request.sid.isEmpty && store.currentSessionID != request.sid {
                    Button("回原对话") {
                        guard store.failedRetry == failed else { return }
                        store.openSession(request.sid)
                    }
                }
                Spacer()
                Button("关闭") { store.dismissRejection(failed) }
            }
            .frame(minHeight: 44)
        }
        .padding(.horizontal).padding(.top, 8).background(.bar)
    }
}

struct DeliveryHistory: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                ForEach(store.recentReceipts) { item in
                    Button {
                        store.openReceipt(item)
                        dismiss()
                    } label: {
                        row(item)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("打开对应任务，继续收取进度")
                    .accessibilityIdentifier("delivery.receipt." + item.id)
                    .contextMenu {
                        Button("复制请求编号") { UIPasteboard.general.string = item.requestID }
                        Button("复制任务编号") { UIPasteboard.general.string = item.jid }
                    }
                }
            } footer: {
                Text("保留最近 12 条已受理记录。进度来自上次查看的任务，轻点可继续收取。")
            }
        }
        .navigationTitle("发送记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
    }

    private func row(_ item: AcceptedTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(store.catalog?.projectLabel(item.pid) ?? item.pid).font(.subheadline.bold())
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            Text(verbatim: item.preview).lineLimit(2)
            Text(store.deliveryUpdates[item.id] ?? "电脑已受理")
                .font(.footnote.weight(.medium)).foregroundStyle(.tint)
            Text(item.receivedAt.formatted(date: .abbreviated, time: .shortened) + " · " + item.id.prefix(8))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
    }
}

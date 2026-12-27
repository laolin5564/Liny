import SwiftUI

extension TurnWriteback {
    var icon: String {
        switch kind {
        case .active: "clock"
        case .pending: "doc.badge.clock"
        case .problem: "exclamationmark.triangle"
        case .applied: "checkmark.circle"
        case .unchanged: "equal.circle"
        case .reverted: "arrow.uturn.backward"
        case .unknown: "questionmark.circle"
        }
    }

    var color: Color {
        switch kind {
        case .active, .pending: .accentColor
        case .problem: .orange
        case .applied: .green
        default: .secondary
        }
    }
}

/// Match the exact relative path, including Unicode spelling. Two files with
/// the same basename or canonically equivalent names can be distinct on Linux.
struct FileWritebackIndex {
    private var labels: [Data: String] = [:]

    init(_ turn: Turn) {
        guard (turn.localOp ?? "").isEmpty, turn.writeback?.kind != .active else { return }
        if turn.writeback?.kind != .reverted {
            for path in turn.pendingPaths ?? [] { labels[Data(path.utf8)] = "待合并" }
        }
        for path in turn.written ?? [] { labels[Data(path.utf8)] = "已写入" }
        for path in turn.conflicts ?? [] { labels[Data(path.utf8)] = "冲突" }
    }

    subscript(path: String) -> String? { labels.isEmpty ? nil : labels[Data(path.utf8)] }
}

/// Cached alongside the thread revision. No additional conversation is opened
/// and no prompt, answer, or patch is retained by this index.
struct TurnReviewIndex {
    typealias Entry = TurnTimeline.Row

    var primary: (id: String, reason: String, files: Bool)?
    let waiting: TurnSections<Entry>
    let history: TurnSections<Entry>
    var hasResults: Bool { !waiting.isEmpty || !history.isEmpty }

    init(_ detail: Conversation) {
        let turns = detail.timeline
        var currentWaiting: [Entry] = [], currentHistory: [Entry] = []
        if let turn = turns.last, !turn.files.isEmpty, let row = turns.rows.last {
            if turn.awaitsFileReview { currentWaiting.append(row) } else { currentHistory.append(row) }
        }
        waiting = TurnSections(leading: currentWaiting, trailing: turns.earlierWaiting)
        history = TurnSections(leading: currentHistory, trailing: turns.earlierHistory)
        if let older = detail.earlierReview, let turn = turns.turn(id: older.id) {
            if turn.files.isEmpty {
                primary = (older.id, older.reason, false)
            } else {
                // An older host may advertise a pending merge even after undo.
                let result = turn.writeback
                let fileReason = older.reason.contains("合并") || older.reason.contains("冲突")
                    || older.reason.contains("撤回") || older.reason.contains("待处理")
                if !fileReason || result?.needsReview == true || result?.kind == .unknown {
                    primary = (older.id, older.reason, fileReason)
                }
            }
        }
        // An explicitly empty reason remains authoritative. A later question
        // or failure must not mask a pending file from an earlier round.
        if primary == nil, detail.session.attentionReason != "",
            let earlier = turns.earlierWaiting.first, let result = turns[earlier.index].writeback
        {
            primary = (earlier.id, result.text, true)
        }
    }
}

struct TurnReviewHistory: View {
    let sid: String
    @EnvironmentObject private var store: PhoneStore
    @EnvironmentObject private var requests: TurnFileRequests
    @Environment(\.dismiss) private var dismiss
    @State private var changed = false

    var body: some View {
        Group {
            if let detail = store.conversation, detail.session.id == sid, store.currentSessionID == sid {
                let files = TurnReviewIndex(detail)
                List {
                    if changed { Text("原任务已更新，请查看最新记录。").foregroundStyle(.secondary) }
                    if !store.issue.isEmpty {
                        Label("显示上次同步的文件状态", systemImage: "wifi.exclamationmark")
                    }
                    if !files.waiting.isEmpty {
                        Section("待处理") { rows(files.waiting, in: detail) }
                    }
                    if !files.history.isEmpty {
                        Section("其他文件结果") { rows(files.history, in: detail) }
                    }
                    if !files.hasResults { Text("这段对话已没有文件改动。") }
                }
                .refreshable { await store.refresh() }
            } else {
                ContentUnavailableView("原对话已更新", systemImage: "doc.text")
            }
        }
        .navigationTitle("文件结果")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
        }
    }

    private func rows(_ entries: TurnSections<TurnReviewIndex.Entry>, in detail: Conversation) -> some View {
        ForEach(entries) { entry in
            let turn = detail.timeline[entry.index]
            Button {
                guard let current = store.conversation, current.session.id == sid, store.currentSessionID == sid,
                    current.session.pid == detail.session.pid,
                    current.timeline.turn(id: turn.id)?.files.isEmpty == false
                else {
                    changed = true
                    return
                }
                store.revealQuestionJob = turn.id
                dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text("第 \(entry.index + 1) 轮 · \(turn.files.count) 个文件").font(.subheadline.bold())
                    if !turn.prompt.isEmpty { Text(verbatim: turn.prompt).lineLimit(2) }
                    if let check = turn.verification { Text(check.title).foregroundStyle(.secondary) }
                    if let note = requests.notes[turn.id], note.previous == turn.writeback {
                        Label(note.message, systemImage: "info.circle")
                    } else if let result = turn.writeback {
                        Label(result.text, systemImage: result.icon)
                            .foregroundStyle(result.kind == .problem ? Color.orange : Color.primary)
                    }
                    if let path = turn.conflicts?.first ?? turn.files.first?.path {
                        Text(verbatim: path).lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                }
                .font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("回到原轮次查看文件和验收")
            .accessibilityIdentifier("thread.review." + turn.id)
        }
    }
}

/// A lazy row can disappear while /action is in flight. Keep its feedback
/// with the open thread, keyed by job; never infer success from the request.
@MainActor final class TurnFileRequests: ObservableObject {
    struct Notice {
        let previous: TurnWriteback?
        let message: String
    }

    @Published private(set) var notes: [String: Notice] = [:]
    @Published private(set) var active = Set<String>()

    func reconcile(_ turns: [Turn]) {
        reconcile { id in turns.first { $0.id == id } }
    }

    func reconcile(_ turns: TurnTimeline) {
        reconcile { turns.turn(id: $0) }
    }

    private func reconcile(_ lookup: (String) -> Turn?) {
        guard !notes.isEmpty else { return }
        for (id, note) in notes {
            guard let turn = lookup(id), turn.writeback == note.previous else {
                notes[id] = nil
                continue
            }
        }
    }

    func submit(_ op: TurnAction, turn: Turn, sid: String, device: UUID, store: PhoneStore) async {
        guard op == .apply || op == .undo, store.draftSession == device, store.currentSessionID == sid,
            let detail = store.conversation, detail.session.id == sid,
            let live = detail.timeline.turn(id: turn.id), !active.contains(turn.id)
        else { return }
        guard live.matchesTranscript(turn), (live.localOp ?? "").isEmpty,
            (op == .apply ? live.canApply : live.canUndo)
        else {
            notes[turn.id] = Notice(previous: live.writeback, message: "任务已更新，请核对本轮文件状态。")
            return
        }
        active.insert(turn.id)
        defer { active.remove(turn.id) }
        notes[turn.id] = nil
        let action = op == .apply ? "合并" : "撤回"
        let message: String
        do {
            try await store.act(op, id: turn.id)
            message = "电脑已受理，等待" + action + "结果"
        } catch LinkFailure.rejected(let reason) {
            message = action + "请求 · " + reason
        } catch {
            message = action + "请求等待电脑确认。请核对原任务。"
        }
        guard store.draftSession == device, store.currentSessionID == sid,
            let updated = store.conversation?.timeline.turn(id: turn.id),
            updated.writeback == turn.writeback
        else { return }
        notes[turn.id] = Notice(previous: turn.writeback, message: message)
    }
}

struct TurnFileNotice: View {
    let turn: Turn
    @EnvironmentObject private var requests: TurnFileRequests
    @EnvironmentObject private var store: PhoneStore
    @State private var checking = false

    var body: some View {
        if let note = requests.notes[turn.id], note.previous == turn.writeback {
            VStack(alignment: .leading, spacing: 0) {
                Label(note.message, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true)
                Button {
                    guard !checking else { return }
                    checking = true
                    let sid = store.currentSessionID
                    let device = store.draftSession
                    Task {
                        defer { checking = false }
                        guard sid == store.currentSessionID, device == store.draftSession else { return }
                        await store.refresh()
                    }
                } label: {
                    Label(checking ? "正在核对" : "核对文件结果", systemImage: "arrow.clockwise").frame(minHeight: 44)
                }
                .disabled(checking)
                .accessibilityHint("只刷新当前对话，不会重复提交")
                .accessibilityIdentifier("turn.writeback.refresh")
            }
            .font(.footnote)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("turn.writeback.notice")
        }
    }
}

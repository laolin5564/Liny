import SwiftUI

extension PhoneStore {
    var savedInboxVisit: InboxDigest.Snapshot? {
        guard let data = preferences.data(forKey: Self.inboxVisitKey) else { return nil }
        return try? PropertyListDecoder().decode(InboxDigest.Snapshot.self, from: data)
    }

    func openInboxChange(_ entry: InboxDigest.Entry, pairing: UUID) {
        guard paired, pairing == draftSession, path.isEmpty, catalog?.sessions.contains(where: {
            $0.id == entry.sid && $0.pid == entry.session.pid
        }) == true else { return }
        if let question = entry.question {
            // A stale tap must not fall through to the next card in the queue.
            guard isCurrentQuestion(question) else { return }
            path.append(.question(question.key))
        } else {
            path.append(.session(entry.sid))
            revealQuestionJob = entry.jid
        }
    }

    func rememberInbox(_ snapshot: InboxDigest.Snapshot) {
        guard paired, path.isEmpty, issue.isEmpty, lastUpdate != nil,
            let data = try? PropertyListEncoder().encode(snapshot)
        else { return }
        preferences.set(data, forKey: Self.inboxVisitKey)
    }
}

struct InboxChanges: View {
    let catalog: Catalog
    let previous: InboxDigest.Snapshot?
    @EnvironmentObject private var store: PhoneStore
    @Environment(QuestionReview.self) private var review: QuestionReview?
    @Environment(\.scenePhase) private var phase
    @State private var expanded = false
    @Environment(\.verticalSizeClass) private var vertical
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let digest = InboxDigest(catalog: catalog, questions: store.questions, previous: previous)
        let rows = ordered(digest.visible(excluding: store.ignoredReminders))
        let groups = Dictionary(grouping: rows, by: \.kind)
        let firsts = rows.filter { groups[$0.kind]?.first?.id == $0.id }
        let urgent = firsts.filter { $0.kind != .completed }
        let featured = urgent.isEmpty ? firsts : urgent
        // Compact tiles omit the task title and can clip a shared project's identifier.
        // Keep distinct actions stacked when a source needs that extra context.
        let compact = vertical == .compact && !typeSize.isAccessibilitySize && !featured.contains {
            let pid = $0.session.pid
            return catalog.projectLabel(pid) != catalog.projectName(pid)
        }
        let visible = expanded ? rows : featured
        let newCount = rows.lazy.filter(\.isNew).count
        let done = urgent.isEmpty ? 0 : groups[.completed]?.count ?? 0

        header(count: rows.count, newCount: newCount, done: done, more: rows.count > featured.count)
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
            .listRowSeparator(.hidden)
            .onChange(of: digest.snapshot.events, initial: true) { _, _ in
                if phase == .active { store.rememberInbox(digest.snapshot) }
            }
            .onChange(of: phase) { _, phase in
                if phase == .inactive { store.rememberInbox(digest.snapshot) }
            }
        if groups[.question] == nil {
            // The question inbox can still recover drafts after the Mac resolved a card.
            QuestionLink()
        }
        if compact, !expanded, !visible.isEmpty {
            HStack(spacing: 16) {
                ForEach(visible) { entry in
                    InboxChangeButton(entry: entry, catalog: catalog, first: true,
                        count: groups[entry.kind]?.count ?? 1, compact: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 4, trailing: 16))
        } else {
            ForEach(visible) { entry in
                let first = groups[entry.kind]?.first?.id == entry.id
                InboxChangeButton(
                    entry: entry, catalog: catalog, first: first,
                    count: expanded ? 1 : groups[entry.kind]?.count ?? 1)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            }
        }
    }

    private func ordered(_ entries: [InboxDigest.Entry]) -> [InboxDigest.Entry] {
        let later = Set(review?.later ?? [])
        guard !later.isEmpty else { return entries }
        let waiting = Array(entries.prefix { $0.kind == .question })
        let deferred = waiting.filter { row in row.question.map { later.contains($0.key) } == true }
        let next = waiting.filter { row in row.question.map { later.contains($0.key) } != true }
        return next + deferred + Array(entries.dropFirst(waiting.count))
    }

    private func header(count: Int, newCount: Int, done: Int, more: Bool) -> some View {
        let large = typeSize.isAccessibilitySize
        let layout = large
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            VStack(alignment: .leading, spacing: 3) {
                if let time = store.lastUpdate {
                    Text("上次同步 " + stamp(time) + (store.issue.isEmpty ? "" : " · 仅显示上次结果"))
                        .accessibilityIdentifier("inbox.syncTime")
                } else {
                    Text("等待电脑同步")
                }
                if let previous, newCount > 0 {
                    Text("上次查看首页 " + stamp(previous.viewedAt) + " · 新增 \(newCount) 项")
                        .foregroundStyle(Color.primary).accessibilityIdentifier("inbox.sinceVisit")
                }
            }
            .font(.footnote).foregroundStyle(.secondary)
            if !large { Spacer(minLength: 0) }
            if more {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 5) {
                        if !expanded && done > 0 {
                            Text("已完成 \(done)").font(.footnote).foregroundStyle(.secondary)
                        }
                        Text(expanded ? "收起" : "全部 \(count) 项")
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.bold())
                    }
                    .frame(minHeight: 44).font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderless).accessibilityIdentifier("inbox.changes.toggle")
            }
        }
        .padding(.vertical, 2)
    }

    private func stamp(_ time: Date) -> String {
        time.formatted(date: Calendar.current.isDateInToday(time) ? .omitted : .abbreviated, time: .shortened)
    }
}

private struct InboxChangeButton: View {
    let entry: InboxDigest.Entry
    let catalog: Catalog
    let first: Bool
    let count: Int
    var compact = false
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dynamicTypeSize) private var size

    private var badge: (title: String, symbol: String, tint: Color) {
        switch entry.kind {
        case .question: ("等我回答", "questionmark.bubble", .accentColor)
        case .failure: ("失败", "exclamationmark.circle", .red)
        case .review: ("待审", "doc.text.magnifyingglass", .accentColor)
        case .attention: ("待处理", "hand.raised", .accentColor)
        case .completed: ("已完成", "checkmark.circle", .green)
        }
    }

    private var member: String {
        if let question = entry.question { return question.member }
        if entry.session.groupID?.isEmpty == false {
            let peers = store.peers(entry.sid)
            if let label = catalog.peerLabels(peers)[entry.sid] { return label }
        }
        return catalog.name(entry.session.target)
    }

    private var identifier: String {
        if entry.kind == .question && first { return "questions.open" }
        if let question = entry.question { return "inbox.question." + question.jid + "." + question.id }
        return "inbox.\(entry.kind)." + entry.sid + "." + (entry.jid ?? "")
    }

    var body: some View {
        let title: String = entry.question?.title ?? entry.session.displayTitle
        let label: String = count > 1 ? "\(badge.title) \(count)" : badge.title
        let project: String = catalog.projectLabel(entry.session.pid)
        let redundant = ["已完成", "任务失败", "未完成", "待合并", "待审", "待处理"]
        let reason: String = (entry.question != nil || redundant.contains(entry.reason)) ? "" : entry.reason
        let detail = [member, reason].filter { !$0.isEmpty }.joined(separator: " · ")
        let metadata = detail.isEmpty ? project : project + " · " + detail
        let value: String = [entry.isNew ? "新增" : "", metadata, title, entry.unread ? "未读" : ""]
            .filter { !$0.isEmpty }.joined(separator: "，")
        let hint: String = entry.kind == .question ? "回答这个问题" : "打开原对话"
        let pairing = store.draftSession
        let open = Button(action: { store.openInboxChange(entry, pairing: pairing) }) {
            row(label: label, title: title, project: project, detail: detail, metadata: metadata)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: value))
        .accessibilityHint(Text(verbatim: hint))
        .accessibilityIdentifier(identifier)

        return HStack(spacing: 6) {
            open
            if entry.kind != .completed && !compact {
                Button {
                    store.setIgnored(true, entry: entry, pairing: pairing)
                } label: {
                    Text("忽略").font(.subheadline).fixedSize()
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .foregroundStyle(.secondary).buttonStyle(.borderless)
                .accessibilityHint("仅隐藏这条提醒，保留原对话")
                .accessibilityIdentifier("ignore." + identifier)
            }
        }
        .contextMenu {
            if entry.kind != .completed {
                Button("忽略这条提醒", systemImage: "eye.slash") {
                    store.setIgnored(true, entry: entry, pairing: pairing)
                }
            }
        }
    }

    private func row(label: String, title: String, project: String, detail: String, metadata: String) -> some View {
        let large = size.isAccessibilitySize
        let qualified = project != catalog.projectName(entry.session.pid)
        return HStack(spacing: 10) {
            Image(systemName: badge.symbol).font(.title3)
                .foregroundStyle(badge.tint).frame(minWidth: 24)
            VStack(alignment: .leading, spacing: 4) {
                heading(label: label, title: title, large: large, qualified: qualified)
                Group {
                    if qualified {
                        // Truncating the combined line in its middle can remove exactly
                        // the digits that distinguish two otherwise identical folders.
                        ViewThatFits(in: .horizontal) {
                            Text(verbatim: metadata).fixedSize()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: project).fixedSize(horizontal: false, vertical: true)
                                if !detail.isEmpty {
                                    Text(verbatim: detail).lineLimit(large ? nil : 2)
                                }
                            }
                        }
                    } else {
                        Text(verbatim: compact ? project : metadata)
                            .lineLimit(large ? nil : (compact ? 1 : 2)).truncationMode(.middle)
                    }
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if entry.unread { Circle().fill(Color.accentColor).frame(width: 7, height: 7) }
            if !compact && entry.kind == .completed {
                Image(systemName: "chevron.forward").font(.footnote.bold()).foregroundStyle(.tertiary)
            }
        }
        .frame(minHeight: 44).contentShape(Rectangle())
    }

    private func heading(label: String, title: String, large: Bool, qualified: Bool) -> some View {
        let layout = large
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 7))
        return layout {
            Text(verbatim: label).font(.subheadline.weight(.semibold)).layoutPriority(1)
                .foregroundStyle(entry.kind == .failure ? Color.red : Color.primary)
            if entry.isNew {
                Text("新").font(.caption.bold()).foregroundStyle(Color.accentColor).layoutPriority(1)
            }
            if !compact {
                Text(verbatim: title).font(.subheadline).lineLimit(large ? nil : (qualified ? 2 : 1))
            }
        }
    }
}

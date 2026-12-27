import SwiftUI

struct DraftStorageNotice: View {
    @EnvironmentObject private var store: PhoneStore

    var body: some View {
        if !store.draftIssue.isEmpty {
            HStack {
                Label(store.draftIssue, systemImage: "exclamationmark.circle")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("重试") { store.retryDraftStorage() }.fixedSize()
            }
            .font(.footnote).padding(.horizontal).padding(.vertical, 8).background(.bar)
            .accessibilityIdentifier("draft.storage")
        }
    }
}

// A cold launch without a catalog still has the local editors. Opening this
// sheet never reads a conversation, changes its unread flag or submits a task.
struct OfflineDraftList: View {
    let resume: (PhoneDraftID) -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                if !store.hasLocalDrafts {
                    ContentUnavailableView("暂无本机草稿", systemImage: "doc.text")
                        .accessibilityIdentifier("drafts.empty")
                }
                ForEach(store.localDrafts, id: \.content.id) { draft in
                    NavigationLink(value: OfflineDraftRoute(draft, pairing: store.draftSession)) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: draft.title).font(.headline).lineLimit(2)
                            if let thread = draft.origin?.thread {
                                Text(verbatim: thread).font(.subheadline).lineLimit(2)
                            }
                            Text(verbatim: draft.preview).lineLimit(2).foregroundStyle(.secondary)
                            Text(draft.edited, style: .relative).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                if store.hasLocalDrafts {
                    Text("新任务和续聊可以继续写、编辑图片。连上电脑后，可从草稿回到原处发送。")
                }
            }
        }
        .navigationDestination(for: OfflineDraftRoute.self) { route in
            OfflineDraftEditor(route: route, resume: resume)
        }
        .navigationTitle("本机草稿")
        .safeAreaInset(edge: .bottom) { DraftStorageNotice() }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("关闭") { dismiss() } }
        }
    }
}

private extension PhoneDraft {
    var title: String {
        switch content {
        case .task(let task):
            return "新任务 · " + (origin?.project ?? (task.pid == "scratch" ? "自由对话" : String(task.pid.suffix(8))))
        case .reply(let sid, _):
            let project = origin.map { $0.project + " · " } ?? ""
            return "续聊 · " + project + String(sid.suffix(8))
        case .question(let key, _, let source): return "答复 · " + (source?.title ?? String(key.jid.suffix(8)))
        case .crew(let key, _): return "成员与目标 · " + String(key.suffix(8))
        }
    }

    var preview: String {
        let text: String
        switch content {
        case .task(let value): text = value.prompt
        case .reply(_, let value): text = value.text ?? ""
        case .question(_, let value, _), .crew(_, let value): text = value
        }
        if let images = content.images, !images.items.isEmpty {
            return "\(images.items.count) 张图片" + (text.isEmpty ? "" : " · " + String(text.prefix(120)))
        }
        return text.isEmpty ? "已保存设置或附件" : String(text.prefix(120))
    }
}

// A route carries no draft body. Keep its original pairing even if a sheet
// or keyboard callback outlives the screen that opened it.
struct OfflineDraftRoute: Hashable {
    let id: PhoneDraftID
    let pairing: UUID
    let origin: PhoneDraft.Origin?
    let title: String

    init(_ draft: PhoneDraft, pairing: UUID) {
        id = draft.content.id
        self.pairing = pairing
        origin = draft.origin
        title = draft.title
    }

    @MainActor func canResume(in store: PhoneStore) -> Bool {
        guard store.paired, pairing == store.draftSession, !store.pairing, store.addressSync == .current,
            let catalog = store.catalog, store.draftRevision(id) != nil
        else { return false }
        switch id {
        case .task(let pid):
            // The normal form can retarget a removed project, without switching it silently.
            return store.newTaskDrafts[pid]?.pid == pid
        case .reply(let sid):
            guard let session = catalog.sessions.first(where: { $0.id == sid }) else { return false }
            return origin == nil || origin?.pid == session.pid
        default: return false
        }
    }
}

private struct OfflineDraftEditor: View {
    let route: OfflineDraftRoute
    let resume: (PhoneDraftID) -> Void
    private var id: PhoneDraftID { route.id }
    private var pairing: UUID { route.pairing }
    @EnvironmentObject private var store: PhoneStore
    @State private var focused = false
    @State private var selection: NSRange?
    @State private var emptiedTask: NewTaskDraft?
    @State private var clearedDefaults: ReplyOptions?
    @State private var missingThread = false
    @State private var imageInput = PhoneImageInput()

    // A matching receipt can clear the sent form while this sheet is open.
    // The next keystroke starts a clean task in that project, never a copy of the sent files.
    private func task(_ pid: String) -> NewTaskDraft? {
        store.newTaskDrafts[pid] ?? emptiedTask ?? store.catalog.map { NewTaskDraft(catalog: $0, projectID: pid) }
    }

    private func editReply(_ edit: PhoneStore.OfflineReplyEdit, sid: String) {
        guard store.draftSession == pairing else { return }
        let defaults = store.optionsForReply(sid) ?? clearedDefaults
        store.editOfflineReply(edit, sid: sid, pairing: pairing, origin: route.origin, defaults: defaults)
        if store.draftRevision(id) == nil { clearedDefaults = defaults }
        else if clearedDefaults != nil { clearedDefaults = nil }
    }

    private var images: Binding<PhoneImageDraft>? {
        switch id {
        case .task(let pid):
            return Binding(
                get: { store.newTaskDrafts[pid]?.imageDraft ?? PhoneImageDraft() },
                set: { updated in
                    guard store.draftSession == pairing, var draft = task(pid) else {
                        return
                    }
                    draft.imageDraft = updated
                    emptiedTask = draft.isPristine ? draft : nil
                    store.saveNewTaskDraft(draft, origin: route.origin)
                })
        case .reply(let sid):
            return Binding(
                get: { store.replyImages[sid] ?? PhoneImageDraft() },
                set: { editReply(.images($0), sid: sid) })
        default: return nil
        }
    }

    private var text: Binding<String> {
        Binding {
            switch id {
            case .task(let pid): return store.newTaskDrafts[pid]?.prompt ?? ""
            case .reply(let sid): return store.replyDrafts[sid] ?? ""
            case .question(let key): return store.questionDrafts[key] ?? ""
            case .crew(let key): return store.crewDrafts[key] ?? ""
            }
        } set: { value in
            guard store.draftSession == pairing else { return }
            switch id {
            case .task(let pid):
                guard var draft = task(pid) else { return }
                draft.prompt = value
                emptiedTask = draft.isPristine ? draft : nil
                store.saveNewTaskDraft(draft, origin: route.origin)
            case .reply(let sid): editReply(.text(value), sid: sid)
            case .question(let key): store.questionDrafts[key] = value.isEmpty ? nil : value
            case .crew(let key): store.crewDrafts[key] = value.isEmpty ? nil : value
            }
        }
    }

    private var caret: Binding<NSRange?> {
        Binding {
            switch id {
            case .task(let pid): return store.newTaskDrafts[pid]?.selection
            case .reply(let sid): return store.replySelections[sid]
            default: return selection
            }
        } set: { value in
            guard store.draftSession == pairing else { return }
            switch id {
            case .task(let pid):
                guard var draft = store.newTaskDrafts[pid] else { return }
                draft.selection = value
                store.saveNewTaskDraft(draft, origin: route.origin)
            case .reply(let sid): store.replySelections[sid] = value
            default: selection = value
            }
        }
    }

    private var resumeLabel: String? {
        switch id {
        case .task: "回到新任务"
        case .reply: "回到原对话"
        default: nil
        }
    }

    var body: some View {
        Form {
            if store.draftSession == pairing {
                Section {
                    TaskPromptEditor(
                        text: text, selection: caret, focused: $focused, placeholder: "继续写草稿",
                        identifier: "draft.offline.text", label: "草稿正文", lineLimit: 6...20)
                    if let images {
                        PhoneImageTray(draft: images, input: $imageInput, showActions: true)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: route.title).font(.subheadline.weight(.medium))
                        if let thread = route.origin?.thread { Text(verbatim: thread) }
                    }
                    .textCase(nil).accessibilityIdentifier("draft.offline.origin")
                } footer: {
                    if let pending = store.pending,
                        (pending.sid.isEmpty ? PhoneDraftID.task(pending.pid) : .reply(pending.sid)) == id
                    {
                        Text("原请求等待电脑确认。在这里编辑不会改动或重发原请求。")
                    }
                }
                if let label = resumeLabel, store.draftRevision(id) != nil {
                    if store.addressSync != .current || store.pairing {
                        Label("连上电脑后可回到原处发送", systemImage: "wifi.exclamationmark")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        Button(label) {
                            guard route.canResume(in: store) else { missingThread = true; return }
                            focused = false
                            resume(id)
                        }
                        .accessibilityIdentifier("draft.offline.resume")
                        if missingThread {
                            Text("电脑上未找到原对话，草稿仍可在这里编辑。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .onChange(of: store.lastUpdate) {
            if missingThread && route.canResume(in: store) { missingThread = false }
        }
        .navigationTitle("继续写草稿")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) { DraftStorageNotice() }
    }
}

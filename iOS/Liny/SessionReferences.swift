import SwiftUI

/// Selected sources in a form. The composer uses ReferenceChips for the same list.
struct ReferenceRows: View {
    @Binding var references: [SessionReference]
    let canAdd: Bool
    let add: () -> Void

    var body: some View {
        ForEach(references) { reference in
            HStack(spacing: 10) {
                Image(systemName: reference.icon).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: reference.title).font(.subheadline).lineLimit(2)
                    Text(reference.selectionLabel).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button {
                    references.removeAll { $0.id == reference.id }
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("移除引用 " + reference.title)
            }
        }
        if canAdd {
            Button(action: add) {
                Label(references.isEmpty ? "引用其他对话" : "调整引用", systemImage: "at")
            }
            .accessibilityIdentifier("reference.add")
        }
    }
}

extension SessionReference {
    fileprivate var selectionLabel: String {
        guard kind == "session" else { return kindLabel }
        return jid == nil ? "对话 · 以发送时为准" : "对话 · 已固定截止轮次"
    }
}

struct ReferenceChips: View {
    let references: [SessionReference]
    let remove: (SessionReference) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(references) { reference in
                    HStack(spacing: 6) {
                        Image(systemName: reference.icon).foregroundStyle(.tint)
                        Text(verbatim: reference.title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
                            .accessibilityValue(reference.selectionLabel)
                        Button {
                            remove(reference)
                        } label: {
                            Image(systemName: "xmark").font(.caption2.bold()).foregroundStyle(.secondary)
                                .frame(width: 32, height: 36).contentShape(Rectangle())
                        }
                        .accessibilityLabel("移除引用 " + reference.title)
                    }
                    .padding(.leading, 11)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                }
            }
            .padding(.horizontal)
        }
        .font(.footnote).buttonStyle(.plain)
        .accessibilityIdentifier("reply.references")
    }
}

struct SessionReferencePicker: View {
    let catalog: Catalog
    let excluded: String?
    let done: ([SessionReference]) -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [SessionReference]
    @State private var query = ""

    init(
        catalog: Catalog, selection: [SessionReference], excluding sid: String? = nil,
        done: @escaping ([SessionReference]) -> Void
    ) {
        self.catalog = catalog
        excluded = sid
        self.done = done
        _chosen = State(initialValue: selection.filter { $0.sid != sid }.map(\.selection))
    }

    var body: some View {
        let groups = store.projectIndex.results(
            scope: .all, query: query, pinned: store.pinnedProjects, order: .recent
        ).rows.compactMap { group -> ProjectResult? in
            let sessions = (group.matches ?? group.project.sessions).filter { $0.id != excluded }
            return sessions.isEmpty ? nil : ProjectResult(project: group.project, matches: sessions)
        }
        NavigationStack {
            List {
                ListSearch(query: $query, prompt: "搜索项目、对话或智能体").listRowSeparator(.hidden)
                if !chosen.isEmpty {
                    Section("已选 \(chosen.count) 项") {
                        ReferenceRows(references: $chosen, canAdd: false) {}
                    }
                }
                ForEach(groups) { group in
                    Section(group.project.name) {
                        ForEach(group.matches ?? []) { row($0) }
                    }
                }
                if groups.isEmpty {
                    if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView(
                            "暂无其他对话", systemImage: "bubble.left.and.bubble.right",
                            description: Text("有其他对话后，就能在这里引用回答、文件改动或验收记录。")
                        ).listRowSeparator(.hidden)
                    } else {
                        ContentUnavailableView {
                            Label("没有匹配的其他对话", systemImage: "magnifyingglass")
                        } actions: {
                            Button("清除搜索") { query = "" }
                        }.listRowSeparator(.hidden)
                    }
                }
            }
            .listStyle(.plain)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("引用其他对话")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { sid in
                ReferenceSourceView(sid: sid, catalog: catalog, chosen: $chosen).id(sid)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        done(chosen.filter { $0.sid != excluded })
                        dismiss()
                    }
                    .accessibilityIdentifier("reference.done")
                }
            }
        }
        .onChange(of: excluded) { _, _ in dismiss() }
    }

    private func row(_ session: Session) -> some View {
        let reference = session.reference
        let action = reference.kind == "import" ? "引用导入原文 " : "引用整段对话 "
        // The whole conversation has a fixed cutoff once it is selected from its contents.
        let selected = chosen.contains { $0.sid == session.id && $0.kind == reference.kind }
        let parts = chosen.filter { $0.sid == session.id && $0.kind != reference.kind }.count
        return HStack(spacing: 10) {
            Button {
                if selected {
                    chosen.removeAll { $0.sid == session.id && $0.kind == reference.kind }
                } else {
                    chosen.append(reference)
                }
            } label: {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel((selected ? "取消引用 " : action) + session.displayTitle)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("reference.session." + session.id)
            NavigationLink(value: session.id) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.displayTitle).lineLimit(2)
                    HStack(spacing: 6) {
                        AgentIcon(provider: session.provider, model: session.model, size: 14)
                        Text(catalog.name(session.target)).lineLimit(1)
                        if reference.kind == "import" { Text("导入原文") }
                        if parts > 0 { Text("已选 \(parts) 处内容").foregroundStyle(.tint) }
                        Spacer(minLength: 4)
                        UpdateTime(timestamp: session.updated)
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .accessibilityHint("选择具体回答、成员答复、文件或验收记录")
        }
    }
}

private struct ReferenceSourceView: View {
    let sid: String
    let catalog: Catalog
    @Binding var chosen: [SessionReference]
    @EnvironmentObject private var store: PhoneStore
    @State private var source: Conversation?
    @State private var failure = ""
    @State private var reload = 0
    @State private var preview: ReferenceChoice?

    var body: some View {
        Group {
            if let source {
                List {
                    Section { whole(source) }
                    ForEach(source.turns.reversed()) { turn in
                        let choices = turn.references(in: source.session, catalog: catalog)
                        if !choices.isEmpty {
                            Section {
                                ForEach(choices) { row($0) }
                            } header: {
                                Text(verbatim: turn.prompt.isEmpty ? "未写说明的任务" : turn.prompt)
                                    .lineLimit(2).textCase(nil)
                            }
                        }
                    }
                }
            } else if !failure.isEmpty {
                ContentUnavailableView {
                    Label("无法读取对话", systemImage: "exclamationmark.bubble")
                } description: {
                    Text(failure)
                } actions: {
                    Button("重试") { reload += 1 }
                }
            } else {
                ProgressView("正在读取对话…")
            }
        }
        .navigationTitle("选择内容")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: reload) {
            failure = ""
            do {
                let result = try await store.sources(sid)
                guard !Task.isCancelled else { return }
                source = result
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .sheet(item: $preview) { choice in
            NavigationStack { ReferencePreview(choice: choice) }
        }
    }

    @ViewBuilder private func whole(_ source: Conversation) -> some View {
        // Imported text and later rounds in Liny are separate snapshot sources.
        if source.session.imported == true {
            wholeButton(source.session.reference, detail: "仅引用导入的历史对话")
        }
        if let last = source.turns.last(where: {
            !$0.running && $0.phase != "rejected" && $0.phase != "pending"
                && ($0.phase == "done" || !$0.replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }) {
            let reference = SessionReference(
                sid: sid, kind: "session", title: source.session.displayTitle, jid: last.id)
            let prompt = last.prompt.isEmpty ? "图片或附件" : String(last.prompt.prefix(120))
            let scope = source.session.imported == true ? "引用导入后的问答" : "引用近期问答"
            wholeButton(reference, detail: "\(scope)，截至「\(prompt)」这一轮")
        } else if source.session.imported != true {
            Text("暂无可引用的完整问答").foregroundStyle(.secondary)
            Button("重新读取") {
                self.source = nil
                reload += 1
            }
        }
    }

    private func wholeButton(_ reference: SessionReference, detail: String) -> some View {
        let existing = chosen.first { $0.sid == sid && $0.kind == reference.kind }
        let selected = existing?.id == reference.id
        let replacing = existing != nil && !selected
        return Button {
            if let index = chosen.firstIndex(where: { $0.sid == sid && $0.kind == reference.kind }) {
                if chosen[index].id == reference.id { chosen.remove(at: index) } else { chosen[index] = reference }
            } else {
                chosen.append(reference)
            }
        } label: {
            mark(selected, title: replacing ? "更新截止轮次 · " + reference.title : reference.title, detail: detail)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(reference.kind == "import" ? "reference.import" : "reference.whole")
    }

    private func row(_ choice: ReferenceChoice) -> some View {
        let selected = chosen.contains { $0.id == choice.id }
        let source = choice.reference
        let key = source.itemID ?? source.path ?? source.jid ?? ""
        return HStack(spacing: 4) {
            Button {
                if selected {
                    chosen.removeAll { $0.id == choice.id }
                } else {
                    chosen.append(choice.reference)
                }
            } label: {
                mark(selected, title: choice.label, detail: String(choice.preview.prefix(240)))
            }
            .buttonStyle(.borderless)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("reference.\(source.kind).\(key)")
            Button {
                preview = choice
            } label: {
                Image(systemName: "eye").frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .accessibilityLabel("预览" + choice.label)
        }
    }

    private func mark(_ selected: Bool, title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).foregroundStyle(Color.primary).lineLimit(2).truncationMode(.middle)
                Text(verbatim: detail).font(.footnote).foregroundStyle(Color.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .multilineTextAlignment(.leading).frame(minHeight: 44).contentShape(Rectangle())
    }
}

private struct ReferencePreview: View {
    let choice: ReferenceChoice
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @State private var patch: String?
    @State private var failure = ""
    @State private var reload = 0

    private var isPatch: Bool { choice.reference.kind == "change" }

    var body: some View {
        Group {
            if !failure.isEmpty {
                ContentUnavailableView {
                    Label("无法预览改动", systemImage: "doc.text")
                } description: {
                    Text(failure)
                } actions: {
                    Button("重试") { reload += 1 }
                }
            } else {
                PlainDocument(text: isPatch ? patch : choice.preview, monospaced: isPatch)
            }
        }
        .navigationTitle(choice.reference.kindLabel)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        .task(id: reload) {
            guard isPatch, let job = choice.reference.jid, let path = choice.reference.path else { return }
            failure = ""
            do {
                let text = try await store.diff(id: job, path: path, sourceID: choice.reference.sid)
                if !Task.isCancelled { patch = text }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}

private struct PlainDocument: View {
    let text: String?
    let monospaced: Bool

    var body: some View {
        ScrollView {
            if let text {
                Text(verbatim: text.isEmpty ? "没有可显示的文字" : text)
                    .font(monospaced ? .footnote.monospaced() : .body).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            } else {
                ProgressView("正在读取…").padding(.top, 60)
            }
        }
    }
}

/// The text was frozen by the Mac when the message was sent. It outlives the original conversation.
struct SentReferences: View {
    let references: [SessionReference]
    @EnvironmentObject private var store: PhoneStore
    @State private var opened: SessionReference?

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(references) { reference in
                Button {
                    opened = reference
                } label: {
                    Label {
                        Text(verbatim: reference.title).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: reference.icon)
                    }
                    .font(.footnote).padding(.horizontal, 11).frame(minHeight: 36)
                    .background(Color(.secondarySystemBackground), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain).foregroundStyle(.tint)
                .accessibilityLabel("引用的\(reference.kindLabel)，\(reference.title)")
                .accessibilityIdentifier("reference.sent." + reference.kind)
            }
        }
        .padding(.leading, 25).frame(maxWidth: .infinity, alignment: .trailing)
        .sheet(item: $opened) { reference in
            NavigationStack {
                SentReference(reference: reference) {
                    opened = nil
                    store.openSession(reference.sid)
                    if let job = reference.jid { store.revealQuestionJob = job }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}

private struct SentReference: View {
    let reference: SessionReference
    let open: () -> Void
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: reference.title).font(.headline).padding([.horizontal, .top])
            Text("发送时保存的内容，不会随原对话变化。").font(.footnote).foregroundStyle(.secondary)
                .padding(.horizontal).padding(.top, 4)
            PlainDocument(
                text: reference.excerpt ?? "电脑尚未返回这份引用的正文。", monospaced: reference.kind == "change")
        }
        .navigationTitle(reference.kindLabel)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            if store.catalog?.sessions.contains(where: { $0.id == reference.sid }) == true {
                ToolbarItem(placement: .topBarLeading) {
                    Button("查看原对话", action: open).accessibilityIdentifier("reference.open")
                }
            }
        }
    }
}

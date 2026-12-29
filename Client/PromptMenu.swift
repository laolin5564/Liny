import SwiftUI

/// One menu per mounted composer. Session and project are part of the identity
/// even if two editors happen to contain exactly the same slash command.
@MainActor final class PromptMenu: ObservableObject {
    struct Scope: Equatable {
        let sid: String?
        let catalog: PromptCatalog

        @MainActor init(_ ws: Workspace) {
            sid = ws.library.selected
            catalog = HostPromptCatalog.catalog(project: ws.currentProject?.url)
        }
    }

    let target = PromptEditor.CompletionTarget()
    private var scope: Scope?
    private var insertion: Task<Void, Never>?
    @Published private var entries: [PromptChoice] = []
    @Published private var selection: (prefix: String, id: String)?
    @Published private var dismissed: String?

    func load(_ scope: Scope) async {
        reset()
        self.scope = scope
        let work = Task.detached(priority: .userInitiated) { scope.catalog.discover() }
        let found = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, self.scope == scope else { return }
        entries = found
    }

    func reset() {
        insertion?.cancel()
        scope = nil
        entries = []
        selection = nil
        dismissed = nil
    }

    func rows(for input: PromptInvocation, in scope: Scope) -> [PromptChoice] {
        guard self.scope == scope, dismissed != input.prefix else { return [] }
        return input.matches(entries)
    }

    func selected(in rows: [PromptChoice], for input: PromptInvocation) -> Int {
        guard let selection, selection.prefix == input.prefix else { return 0 }
        return rows.firstIndex { $0.id == selection.id } ?? 0
    }

    func handle(_ key: PromptEditor.CompletionKey, in ws: Workspace) -> Bool {
        let draft = ws.draft.text
        guard let input = PromptInvocation(draft), let scope, scope == Scope(ws) else { return false }
        let rows = rows(for: input, in: scope)
        guard !rows.isEmpty else { return false }
        let index = selected(in: rows, for: input)
        switch key {
        case .up, .down:
            let next = (index + (key == .up ? rows.count - 1 : 1)) % rows.count
            selection = (input.prefix, rows[next].id)
        case .dismiss:
            insertion?.cancel()
            dismissed = input.prefix
        case .fill:
            insert(rows[index], draft: draft, in: ws)
        }
        return true
    }

    func insert(_ choice: PromptChoice, draft: String, in ws: Workspace) {
        guard let scope, let input = PromptInvocation(draft), scope == Scope(ws),
            Workspace.sameDraftText(ws.draft.text, draft)
        else { return }
        insertion?.cancel()
        let revision = target.revision
        insertion = Task { [weak self, weak ws] in
            let result = await Task.detached(priority: .userInitiated) {
                try scope.catalog.expand(choice, arguments: input.arguments)
            }.result
            guard !Task.isCancelled, let self, let ws, self.scope == scope, scope == Scope(ws),
                target.revision == revision, Workspace.sameDraftText(ws.draft.text, draft)
            else { return }
            switch result {
            case .success(let text):
                if target.insert(text, replacing: draft) {
                    selection = nil
                    dismissed = input.prefix
                }
            case .failure(let error):
                ws.tell(error.localizedDescription)
            }
        }
    }
}

struct PromptMenuView: View {
    @EnvironmentObject private var ws: Workspace
    @ObservedObject var menu: PromptMenu
    let input: PromptInvocation
    let draft: String

    var body: some View {
        let scope = PromptMenu.Scope(ws)
        let items = menu.rows(for: input, in: scope)
        VStack(spacing: 0) {
            if !items.isEmpty {
                let index = menu.selected(in: items, for: input)
                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        Text("提示词与技能").fontWeight(.medium).lineLimit(1)
                        Spacer(minLength: 2)
                        ViewThatFits(in: .horizontal) {
                            Text("↑↓ 选择   Tab 填入   ↩ 原样发送   Esc 收起").fixedSize()
                            Text("Tab 填入   ↩ 原样发送").fixedSize()
                            Text("Tab 填入").fixedSize()
                        }
                    }
                    .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    .padding(.horizontal, 8).frame(height: 21)
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(items) { item in
                                    row(item, selected: item.id == items[index].id)
                                }
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(height: CGFloat(min(4, items.count)) * 36)
                        .onChange(of: items[index].id, initial: true) { _, id in reader.scrollTo(id) }
                    }
                    DividerLine().padding(.top, 3)
                }
                .padding(.horizontal, 9).padding(.top, 8)
                .accessibilityIdentifier("prompt.choices")
            }
        }
        .task(id: scope) { await menu.load(scope) }
        .onDisappear { menu.reset() }
    }

    private func row(_ choice: PromptChoice, selected: Bool) -> some View {
        Button {
            menu.insert(choice, draft: draft, in: ws)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: choice.isSkill ? "book.closed" : "text.alignleft")
                    .frame(width: 15).foregroundStyle(selected ? Ink.accent : Ink.muted)
                Text(verbatim: "/" + choice.name)
                    .font(.system(size: 13, weight: .medium)).layoutPriority(2)
                if !choice.hint.isEmpty {
                    Text(verbatim: choice.hint).foregroundStyle(Ink.muted).layoutPriority(1)
                }
                Text(verbatim: choice.description).foregroundStyle(Ink.muted)
                Spacer(minLength: 0)
                Text(verbatim: choice.source).truncationMode(.middle).font(.system(size: 11))
                    .foregroundStyle(Ink.hint).frame(maxWidth: 164, alignment: .trailing)
            }
            .font(.system(size: 12)).foregroundStyle(Ink.text).lineLimit(1)
            .padding(.horizontal, 8).frame(height: 36)
        }
        .buttonStyle(HoverStyle(chosen: selected)).focusable(false)
        .accessibilityIdentifier("prompt.choice." + choice.id)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("填入草稿 · " + choice.source + "\n" + choice.description)
    }
}

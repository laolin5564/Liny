import SwiftUI

func strength(_ id: String) -> String {
    [
        "": "自动", "none": "关闭", "minimal": "极低", "low": "低", "medium": "中等", "high": "高",
        "xhigh": "很高", "ultra": "极高", "max": "最高",
    ][id] ?? id
}

private func botSummary(_ target: Target, _ provider: Provider?) -> String {
    let model = provider?.models.first { !$0.id.isEmpty && $0.id == target.model }
    let mode = ["agent": "开发", "edit": "编辑", "ask": "问答"][target.mode] ?? target.mode
    let merge = target.mode == "ask" ? "" : target.auto == true ? "自动合并" : "手动合并"
    return [
        provider?.title ?? target.provider, model?.displayName ?? target.model,
        target.effort.isEmpty ? "" : strength(target.effort), mode, merge,
    ].filter { !$0.isEmpty }.joined(separator: " · ")
}

func connectionIssue(_ provider: Provider?) -> String? {
    guard let provider else { return "电脑上已找不到这位智能体。" }
    if provider.available { return nil }
    return provider.message.isEmpty ? "暂未连接，请检查电脑上的智能体。" : provider.message
}

/// Independent slots let a team use several models from one provider.
extension Target {
    var configuration: Target {
        var result = self
        result.slotID = nil
        result.assignment = nil
        result.memberID = nil
        result.dependencies = nil
        result.writeScopes = nil
        result.followUpJID = nil
        return result
    }

    var assigned: Target {
        var result = configuration
        if let role = assignment?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
            result.assignment = role
        }
        result.memberID = memberID
        result.followUpJID = followUpJID
        if let dependencies, !dependencies.isEmpty { result.dependencies = dependencies }
        let scopes = trimmedScopes
        if !scopes.isEmpty { result.writeScopes = scopes }
        return result
    }

    /// Editor rows always have identities. Send them only when an order or a scope needs them,
    /// so an ordinary invitation keeps using the older route.
    static func crew(_ rows: [Target], detailed: Bool) -> [Target] {
        let members = rows.map(\.assigned)
        if detailed, members.contains(where: { $0.dependencies != nil || $0.writeScopes != nil }) { return members }
        return members.map { member in
            var plain = member.configuration
            plain.assignment = member.assignment
            return plain
        }
    }

    func duplicate() -> Target {
        var copy = configuration
        copy.slotID = UUID().uuidString
        return copy
    }
}

extension Catalog {
    /// Distinguish two models from the same provider, even when both use the default.
    func compositionLabels(_ members: [Target]) -> [String] {
        let names = members.map(name)
        var labels = names
        let groups = Dictionary(grouping: names.indices, by: { names[$0] })
        for (name, indices) in groups where indices.count > 1 {
            for (number, index) in indices.enumerated() {
                let target = members[index]
                let agent = providers.first { $0.id == target.provider }
                let model = target.model.isEmpty ? agent?.defaultModel ?? "" : target.model
                let title = agent?.models.first { $0.id == model }?.displayName ?? model
                labels[index] = name + " \(number + 1)" + (title.isEmpty ? "" : " · " + title)
            }
        }
        return labels
    }
}

struct RecipientPicker: View {
    @Environment(\.dismiss) private var dismiss
    let catalog: Catalog
    @Binding var selection: [Target]
    let defaultMode: String

    private var unavailable: [Target] {
        selection.filter { target in
            if target.botID.isEmpty { return !catalog.providers.contains { $0.id == target.provider } }
            return !catalog.bots.contains { $0.id == target.botID }
        }
    }

    var body: some View {
        List {
            if !unavailable.isEmpty {
                Section("电脑上已移除") {
                    ForEach(unavailable) { target in
                        Button {
                            selection.removeAll { $0.id == target.id }
                        } label: {
                            Label("移除" + catalog.name(target), systemImage: "minus.circle")
                        }
                    }
                }
            }
            Section {
                ForEach(catalog.providers) { provider in
                    row(
                        Target(provider: provider.id, mode: provider.mode(preferring: defaultMode)),
                        title: provider.title,
                        detail: provider.host ?? "由电脑调用", provider: provider)
                }
            } header: {
                Text("智能体")
            } footer: {
                Text(catalog.supportsOrchestration ? "多选后可设置协作流程。每位成员都有独立对话。" : "可多选。每位成员会同时收到任务，在各自的对话里回复。")
            }
            Section("Bot") {
                if catalog.bots.isEmpty {
                    Text("在电脑上创建的 Bot 会显示在这里。").foregroundStyle(.secondary)
                }
                ForEach(catalog.bots) { bot in
                    let provider = catalog.providers.first { $0.id == bot.provider }
                    row(bot.target, title: bot.name, detail: botSummary(bot.target, provider), provider: provider)
                }
            }
            if catalog.supportsOrchestration, let first = selection.first {
                Section("同平台多模型") {
                    if selection.count == 1 {
                        Button {
                            selection.append(first.duplicate())
                        } label: {
                            Label("再添加一位 " + catalog.name(first), systemImage: "plus")
                        }
                        .accessibilityIdentifier("targets.duplicate")
                    } else {
                        Text("可在「顺序与分工」里复制成员，再分别选择模型。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("选择成员")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
                    .accessibilityIdentifier("targets.done")
            }
        }
    }

    private func row(_ target: Target, title: String, detail: String, provider: Provider?) -> some View {
        let matches = selection.filter { $0.configuration.id == target.id }
        let chosen = !matches.isEmpty
        return Button {
            if let last = matches.last {
                selection.removeAll { $0.id == last.id }
            } else {
                selection.append(target)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(chosen ? Color.accentColor : Color.secondary)
                AgentIcon(provider: target.provider, model: target.model, size: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                    if let issue = connectionIssue(provider) {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if matches.count > 1 {
                    Text("\(matches.count) 位").foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("target." + target.id)
    }
}

struct TargetOptions: View {
    let catalog: Catalog
    @Binding var target: Target
    var usesAssignment = false
    var stage: String? = nil
    var onModeChange: () -> Void = {}

    private var provider: Provider? { catalog.providers.first { $0.id == target.provider } }

    private func offers(_ mode: String) -> Bool { target.mode == mode || provider?.supports(mode: mode) != false }

    var body: some View {
        Section {
            if target.botID.isEmpty {
                ModelSettings(provider: provider, target: $target, identifier: target.id)
                Picker(
                    "工作模式",
                    selection: Binding(
                        get: { target.mode },
                        set: {
                            target.mode = $0
                            onModeChange()
                        }
                    )
                ) {
                    // Keep the current choice visible if this agent has stopped offering it.
                    if offers("agent") { Text("开发 · 编辑与运行").tag("agent") }
                    if offers("edit") { Text("编辑 · 仅修改文件").tag("edit") }
                    if offers("ask") { Text("问答 · 只读").tag("ask") }
                }
                .accessibilityIdentifier("mode." + target.id)
            } else if let bot = catalog.bots.first(where: { $0.id == target.botID }) {
                VStack(alignment: .leading, spacing: 5) {
                    Label(bot.name, systemImage: "person.crop.square")
                    Text(botSummary(target, provider))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if !usesAssignment && bot.target != target.configuration {
                    let next = catalog.providers.first { $0.id == bot.provider }
                    Text("电脑端新配置 · " + botSummary(bot.target, next))
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button("使用电脑上更新后的配置") {
                        var updated = target
                        updated.provider = bot.provider
                        updated.model = bot.model
                        updated.effort = bot.effort
                        updated.mode = bot.mode
                        updated.auto = bot.auto
                        target = updated
                    }
                }
            } else {
                Label("此 Bot 已移除，请重新选择成员。", systemImage: "exclamationmark.circle")
            }
        } header: {
            if let stage {
                Text(stage + " · " + catalog.name(target))
            } else if usesAssignment {
                Text("Bot · 沿用本次分工的配置")
            } else {
                Text(target.botID.isEmpty ? catalog.name(target) : "Bot · 使用已保存的配置")
            }
        } footer: {
            if let issue = connectionIssue(provider) {
                Label(issue, systemImage: "exclamationmark.circle")
            } else if target.botID.isEmpty, let issue = catalog.modeIssue(target) {
                Label(issue, systemImage: "exclamationmark.circle")
            }
        }
    }
}

extension Catalog {
    func modeIssue(_ target: Target) -> String? {
        guard target.botID.isEmpty, let provider = providers.first(where: { $0.id == target.provider }),
            !provider.supports(mode: target.mode)
        else { return nil }
        let mode = ["agent": "开发", "edit": "编辑", "ask": "问答"][target.mode] ?? target.mode
        return "\(provider.title) 不支持\(mode)模式，请更换工作模式。"
    }
}

extension ModelOption {
    fileprivate var displayName: String { title.isEmpty ? id : title }
}

struct ModelSettings: View {
    let provider: Provider?
    @Binding var target: Target
    let identifier: String

    private var preferred: ModelOption? {
        guard let id = provider?.defaultModel, !id.isEmpty else { return nil }
        return provider?.models.first { $0.id == id }
    }

    private func option(_ id: String) -> ModelOption? {
        provider?.models.first { $0.id == id } ?? (id.isEmpty ? preferred : nil)
    }

    private var modelSelection: Binding<String> {
        Binding(
            get: { target.model },
            set: { id in
                guard id != target.model else { return }
                var next = target
                next.model = id
                if provider?.offersFast(for: next) != true { next.codexFast = nil }
                if option(id)?.efforts.contains(next.effort) != true { next.effort = "" }
                target = next
            })
    }

    var body: some View {
        if let accounts = provider?.accounts, target.botID.isEmpty, target.followUpJID == nil {
            Picker("账号", selection: Binding(get: { target.codexAccount ?? provider?.defaultAccount ?? "default" },
                                          set: { target.codexAccount = $0 })) {
                ForEach(accounts) { account in Text(account.title).tag(account.id) }
            }.accessibilityIdentifier("codexAccount." + identifier)
        }
        modelPicker.accessibilityIdentifier("model." + identifier)
        effortPicker
        if provider?.offersFast(for: target) == true {
            Toggle(isOn: Binding(get: { target.codexFast == true }, set: { target.codexFast = $0 })) {
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("快速模式")
                        Text("回复更快，会消耗更多额度。").font(.footnote).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: target.codexFast == true ? "bolt.fill" : "bolt")
                        .foregroundStyle(target.codexFast == true ? Color.accentColor : Color.secondary)
                }
            }
            .accessibilityIdentifier("codexFast." + identifier)
        }
    }

    @ViewBuilder private var modelPicker: some View {
        let models = provider?.models ?? []
        let automatic = preferred.map { "默认 · " + $0.displayName } ?? "跟随智能体"
        let current = option(target.model)
        let title = target.model.isEmpty ? automatic : (current?.displayName ?? target.model)
        if needsDirectory(models) || title.count > 24 {
            NavigationLink {
                ModelDirectory(models: models, automatic: automatic, selection: modelSelection)
            } label: {
                LabeledContent("模型") {
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(verbatim: title).lineLimit(2)
                        if !target.model.isEmpty, title != target.model {
                            Text(verbatim: target.model).font(.footnote).lineLimit(1)
                        }
                    }.truncationMode(.middle).multilineTextAlignment(.trailing)
                }
            }
        } else {
            Picker("模型", selection: modelSelection) {
                Text(automatic).tag("")
                ForEach(models.filter { !$0.id.isEmpty }) { model in
                    Text(verbatim: model.displayName).tag(model.id)
                }
                if !target.model.isEmpty && current == nil {
                    Text(verbatim: target.model).tag(target.model)
                }
            }
        }
    }

    private func needsDirectory(_ models: [ModelOption]) -> Bool {
        if models.count > 12 { return true }
        var names = Set<String>()
        return models.contains { $0.displayName.count > 24 || !names.insert($0.displayName).inserted }
    }

    @ViewBuilder private var effortPicker: some View {
        let levels = option(target.model)?.efforts.filter { !$0.isEmpty } ?? []
        if !levels.isEmpty || !target.effort.isEmpty {
            Picker("思考强度", selection: $target.effort) {
                Text("自动").tag("")
                ForEach(levels, id: \.self) { level in Text(strength(level)).tag(level) }
                if !target.effort.isEmpty && !levels.contains(target.effort) {
                    Text(strength(target.effort)).tag(target.effort)
                }
            }
            .accessibilityIdentifier("effort." + identifier)
        }
    }
}

private struct ModelDirectory: View {
    @Environment(\.dismiss) private var dismiss
    let models: [ModelOption]
    let automatic: String
    @Binding var selection: String
    @State private var query = ""

    private func results(_ term: String) -> [ModelOption] {
        // Pin the current choice while browsing, or an exact ID when searching.
        let first = term.isEmpty ? selection : term
        let key = term.lowercased()
        var rows = models.filter { model in
            !model.id.isEmpty && model.id != first
                && (key.isEmpty || model.id.lowercased().contains(key) || model.title.lowercased().contains(key))
        }
        if !first.isEmpty, let exact = models.first(where: { $0.id == first }) {
            rows.insert(exact, at: 0)
        }
        return rows
    }

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = results(term)
        List {
            if term.isEmpty {
                row("", automatic)
                if !selection.isEmpty && rows.first?.id != selection {
                    row(selection, selection, detail: "当前选择未列入电脑端目录")
                }
            }
            ForEach(rows) { model in
                row(model.id, model.displayName, detail: model.displayName == model.id ? nil : model.id)
            }
        }
        .overlay {
            if rows.isEmpty && !term.isEmpty {
                ContentUnavailableView.search(text: term)
            }
        }
        .navigationTitle("选择模型")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "名称或模型 ID")
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
    }

    private func row(_ id: String, _ name: String, detail: String? = nil) -> some View {
        Button {
            selection = id
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: name)
                    if let detail { Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary) }
                }
                Spacer()
                if selection == id {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == id ? .isSelected : [])
    }
}

struct MergeOptions: View {
    @Binding var auto: Bool
    var includesBots = false

    var body: some View {
        Section {
            Toggle("自动合并无冲突的修改", isOn: $auto)
                .accessibilityIdentifier("options.auto")
        } footer: {
            Text("关闭后可先看差异，再手动合并。" + (includesBots ? "Bot 仍按各自的配置执行。" : ""))
        }
    }
}

struct ReplyOptionsView: View {
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    let catalog: Catalog
    let session: Session
    @Binding var target: Target
    @Binding var auto: Bool
    @State private var previous: [String: Target] = [:]

    private var choices: [Target] {
        catalog.providers.map { Target(provider: $0.id, mode: $0.mode(preferring: target.mode)) }
            + catalog.bots.map(\.target)
    }

    var body: some View {
        Form {
            Section {
                Picker(
                    "回复成员",
                    selection: Binding(
                        get: { target.id },
                        set: { id in
                            guard id != target.id, let choice = choices.first(where: { $0.id == id }) else { return }
                            if target.botID.isEmpty { previous[target.id] = target }
                            target = previous[id] ?? choice
                        }
                    )
                ) {
                    ForEach(choices) { choice in
                        let prefix = choice.botID.isEmpty ? "" : "Bot · "
                        Text(prefix + catalog.name(choice)).tag(choice.id)
                    }
                    if !choices.contains(where: { $0.id == target.id }) {
                        Text("已移除").tag(target.id)
                    }
                }
                .accessibilityIdentifier("reply.recipient")
            }
            TargetOptions(catalog: catalog, target: $target, usesAssignment: session.usesAssignment(for: target))
            if target.botID.isEmpty && target.mode != "ask" {
                MergeOptions(auto: $auto)
            }
            if store.draftRevision(.reply(session.id)) != nil {
                Section {
                    Button("清空本轮草稿", role: .destructive) {
                        store.clearReplyDraft(session.id)
                        dismiss()
                    }
                    .accessibilityIdentifier("reply.discard")
                }
            }
        }
        .navigationTitle("续聊设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
                    .accessibilityIdentifier("reply.done")
            }
        }
    }
}

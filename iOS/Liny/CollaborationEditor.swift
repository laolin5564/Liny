import SwiftUI

enum ManualTaskFlow: String, CaseIterable {
    case parallel, synthesis, relay, review

    var title: String {
        switch self {
        case .parallel: "直接并行"
        case .synthesis: "并行后汇总"
        case .relay: "顺序接力"
        case .review: "先做后评"
        }
    }

    var explanation: String {
        switch self {
        case .parallel: "成员同时开始，在各自的对话里回复。"
        case .synthesis: "前面的成员并行工作，最后一位汇总各方结果。"
        case .relay: "按顺序执行。每位成员都会收到前面所有人的结果。"
        case .review: "第一位执行，中间成员并行复核，最后一位汇总。"
        }
    }

    func stage(_ index: Int, count: Int) -> String {
        switch self {
        case .parallel: "成员 \(index + 1)"
        case .synthesis: index == count - 1 ? "汇总" : "并行 \(index + 1)"
        case .relay: "第 \(index + 1) 步"
        case .review: index == count - 1 ? "汇总" : index == 0 ? "执行" : "复核 \(index)"
        }
    }

    func preview(_ names: [String]) -> String {
        guard names.count >= 2, let first = names.first, let last = names.last else { return names.first ?? "" }
        switch self {
        case .parallel: return names.joined(separator: "、")
        case .synthesis: return names.dropLast().joined(separator: "、") + " → " + last
        case .relay: return names.joined(separator: " → ")
        case .review:
            let reviewers = names.dropFirst().dropLast()
            let middle = reviewers.isEmpty ? "待选复核人" : reviewers.joined(separator: "、")
            return first + " → " + middle + " → " + last
        }
    }
}

struct AssignmentField: View {
    @Binding var target: Target
    let identifier: String

    var body: some View {
        TextField(
            "分工（可选）",
            text: Binding(get: { target.assignment ?? "" }, set: { target.assignment = $0.isEmpty ? nil : $0 }),
            axis: .vertical
        )
        .lineLimit(1...5)
        .accessibilityIdentifier(identifier)
    }
}

struct RoleEditor: View {
    let catalog: Catalog
    @Binding var draft: NewTaskDraft
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                Text(draft.flow.explanation)
                    .font(.subheadline).foregroundStyle(.secondary)
            } header: {
                Text(draft.flow.title)
            }
            ForEach($draft.targets) { $target in
                let id = target.id
                Section {
                    HStack(spacing: 4) {
                        AgentIcon(provider: target.provider, model: target.model)
                        Text(catalog.name(target)).font(.headline)
                        Spacer(minLength: 0)
                        Button {
                            withAnimation { draft.move(id, by: -1) }
                        } label: {
                            Image(systemName: "arrow.up").frame(width: 40, height: 44)
                        }
                        .disabled(draft.targets.first?.id == id)
                        .accessibilityLabel("上移 " + catalog.name(target))
                        .accessibilityIdentifier("role.up." + id)
                        Button {
                            withAnimation { draft.move(id, by: 1) }
                        } label: {
                            Image(systemName: "arrow.down").frame(width: 40, height: 44)
                        }
                        .disabled(draft.targets.last?.id == id)
                        .accessibilityLabel("下移 " + catalog.name(target))
                        .accessibilityIdentifier("role.down." + id)
                        Menu {
                            Button {
                                withAnimation { draft.duplicate(id) }
                            } label: {
                                Label("复制成员", systemImage: "plus.square.on.square")
                            }
                            .accessibilityIdentifier("role.duplicate." + id)
                            Button(role: .destructive) {
                                draft.chooseTargets(draft.targets.filter { $0.id != id })
                                if draft.targets.count < 2 { dismiss() }
                            } label: {
                                Label("移除成员", systemImage: "minus.circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle").frame(width: 40, height: 44)
                        }
                        .accessibilityLabel(catalog.name(target) + " 的操作")
                        .accessibilityIdentifier("role.options." + id)
                    }
                    .buttonStyle(.borderless)
                    if target.botID.isEmpty {
                        let provider = catalog.providers.first { $0.id == target.provider }
                        ModelSettings(provider: provider, target: $target, identifier: "role." + id)
                    }
                    AssignmentField(target: $target, identifier: "role.assignment." + id)
                } header: {
                    Text(draft.stage(for: target) ?? "")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("顺序与分工")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }.accessibilityIdentifier("roles.done")
            }
        }
    }
}

/// Assistant rows are independent even if several use the very same provider and model.
struct CollaborationEditor: View {
    let catalog: Catalog
    let host: Target
    @Binding private var members: [Target]
    @State private var rows: [Target]
    @Environment(\.dismiss) private var dismiss

    init(catalog: Catalog, host: Target, members: Binding<[Target]>) {
        self.catalog = catalog
        self.host = host
        _members = members
        _rows = State(
            initialValue: members.wrappedValue.map { target in
                var row = target
                row.slotID = UUID().uuidString
                if catalog.supportsLiny2 && row.memberID == nil { row.memberID = newRequestID() }
                return row
            })
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    LabeledContent("主持人") {
                        HStack {
                            AgentIcon(provider: host.provider, model: host.model)
                            Text(catalog.name(host))
                        }
                    }
                    addMember
                } footer: {
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                    } else {
                        Text("助手并行工作，由主持人汇总回复。可重复添加同一平台，分别选择模型和分工。")
                    }
                }
                ForEach($rows) { $target in
                    let id = target.id
                    let index = rows.firstIndex { $0.id == id } ?? 0
                    let provider = catalog.providers.first { $0.id == target.provider }
                    Section {
                        HStack {
                            AgentIcon(provider: target.provider, model: target.model)
                            Text(catalog.name(target)).font(.headline)
                            Spacer()
                            Button(role: .destructive) {
                                remove(id)
                            } label: {
                                Label("移除", systemImage: "minus.circle").font(.subheadline)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("collaboration.remove.\(index)")
                        }
                        ModelSettings(provider: provider, target: $target, identifier: "collaboration.\(index)")
                        AssignmentField(target: $target, identifier: "collaboration.assignment.\(index)")
                        if catalog.supportsLiny2 {
                            CrewOptions(target: $target, peers: peers(except: id), identifier: "\(index)")
                        }
                    } header: {
                        Text("助手 \(index + 1)")
                    } footer: {
                        if let issue = connectionIssue(provider) {
                            Label(issue, systemImage: "exclamationmark.circle")
                        }
                    }
                    .id(id)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: rows.count) { before, after in
                if after > before, after > 1, let id = rows.last?.id {
                    withAnimation { proxy.scrollTo(id, anchor: .bottom) }
                }
            }
        }
        .navigationTitle("本轮协作")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    members = Target.crew(rows, detailed: catalog.supportsLiny2)
                    dismiss()
                }
                .disabled(problem != nil)
                .accessibilityIdentifier("collaboration.done")
            }
        }
    }

    private var problem: String? { catalog.supportsLiny2 ? Target.crewProblem(rows) : nil }

    private func peers(except id: String) -> [CrewPeer] {
        rows.enumerated().compactMap { index, row in
            guard row.id != id, let member = row.memberID else { return nil }
            return CrewPeer(id: member, name: "助手 \(index + 1) · " + catalog.name(row))
        }
    }

    private func remove(_ id: String) {
        let member = rows.first { $0.id == id }?.memberID
        rows.removeAll { $0.id == id }
        guard let member else { return }
        for index in rows.indices { rows[index].dependencies?.removeAll { $0 == member } }
    }

    private var addMember: some View {
        Menu {
            ForEach(catalog.providers) { provider in
                Button(provider.title) { invite(provider) }.accessibilityIdentifier("invite." + provider.id)
            }
            let others = catalog.providers.filter { provider in
                provider.id != host.provider && !rows.contains { $0.provider == provider.id }
            }
            if others.count > 1 {
                Divider()
                Button("邀请其他所有平台") { others.forEach(invite) }
                    .accessibilityIdentifier("invite.others")
            }
        } label: {
            HStack {
                Label("添加助手", systemImage: "plus.circle")
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.footnote)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("collaboration.add")
    }

    private func invite(_ provider: Provider) {
        rows.append(
            Target(
                provider: provider.id, mode: host.mode, slotID: UUID().uuidString,
                memberID: catalog.supportsLiny2 ? newRequestID() : nil))
    }
}

struct CrewPeer: Identifiable, Equatable {
    let id, name: String
}

/// Order and file scope for one member. Collapsed unless the user needs them.
struct CrewOptions: View {
    @Binding var target: Target
    let peers: [CrewPeer]
    let identifier: String
    @State private var expanded = false

    private var summary: String {
        let needs = target.dependencies?.count ?? 0
        let scopes = target.assigned.writeScopes?.count ?? 0
        return [needs > 0 ? "等待 \(needs) 位" : "", scopes > 0 ? "\(scopes) 处范围" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(peers) { peer in
                Toggle(isOn: waits(for: peer.id)) {
                    Text(peer.name).font(.subheadline)
                }
                .accessibilityHint("等这位成员完成后再开始")
            }
            TextField(
                "修改范围，每行一个相对路径",
                text: Binding(
                    get: { (target.writeScopes ?? []).joined(separator: "\n") },
                    set: { target.writeScopes = $0.isEmpty ? nil : $0.components(separatedBy: "\n") }),
                axis: .vertical
            )
            .lineLimit(1...5).font(.subheadline.monospaced())
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .accessibilityIdentifier("crew.scopes." + identifier)
            Text(peers.isEmpty ? "范围有重叠时会提醒，并在合并时检查冲突。" : "打开开关表示等该成员完成后再开始。范围有重叠时会提醒。")
                .font(.footnote).foregroundStyle(.secondary)
        } label: {
            HStack {
                Text("前置成员与修改范围")
                Spacer(minLength: 4)
                Text(summary).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("crew.options." + identifier)
    }

    private func waits(for id: String) -> Binding<Bool> {
        Binding(
            get: { target.dependencies?.contains(id) == true },
            set: { on in
                var values = (target.dependencies ?? []).filter { $0 != id }
                if on { values.append(id) }
                target.dependencies = values.isEmpty ? nil : values
            })
    }
}

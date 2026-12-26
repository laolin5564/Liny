import SwiftUI

struct TeamPresetMenu: View {
    @EnvironmentObject private var ws: Workspace
    @Binding var draft: TeamDraft
    @State private var name = ""
    @State private var saving = false

    var body: some View {
        let suggestions = ws.suggestedTeams
        HStack(spacing: 4) {
            Menu {
                if !suggestions.isEmpty {
                    Section("常用分工") {
                        ForEach(suggestions) { team in
                            Button(team.name) { draft.use(team, members: team.members) }
                        }
                    }
                }
                if !ws.teamPresets.isEmpty {
                    Section("我的分工") {
                        ForEach(ws.teamPresets) { team in
                            let available = ws.restoreMembers(team)
                            let missing = team.members.count - available.count
                            let incomplete = missing > 0 && team.strategy != .parallel
                            let hint = incomplete ? "（请替换不可用成员）" : missing == 0 ? "" : "（跳过 \(missing) 位不可用成员）"
                            Button(team.name + hint) {
                                draft.use(team, members: incomplete ? team.members : available)
                            }.disabled(available.isEmpty && !incomplete)
                        }
                    }
                    Menu("删除分工") {
                        ForEach(ws.teamPresets) { team in
                            Button(team.name, role: .destructive) {
                                ws.library.teams?.removeAll { $0.id == team.id }
                                ws.save()
                            }
                        }
                    }
                }
            } label: {
                Label("套用分工", systemImage: "person.2")
            }.fixedSize().controlSize(.small).disabled(suggestions.isEmpty && ws.teamPresets.isEmpty)
            IconAction("bookmark", draft.flow == .competition ? "保存模型和验收命令" : "保存流程、模型和分工", size: 12, length: 24) {
                name = ""
                saving = true
            }.disabled(
                draft.recipients.count < draft.flow.minimumCount
                    || (draft.flow == .competition && !TeamFlow.validCheckCommand(draft.verificationCommand))
            )
            .popover(isPresented: $saving) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(draft.flow == .competition ? "保存竞赛和验收命令" : "保存流程和分工").font(.headline)
                    TextField("分工名称", text: $name).textFieldStyle(.roundedBorder).onSubmit { store() }
                    HStack {
                        Text("不含本次需求和附件").font(.caption).foregroundStyle(Ink.muted)
                        Spacer()
                        Button(ws.teamPresets.contains(where: { $0.name == name.trimmed }) ? "更新同名分工" : "保存") {
                            store()
                        }.disabled(name.trimmed.isEmpty)
                    }
                }.frame(width: 242).padding(16)
            }
        }
    }

    private func store() {
        if ws.saveTeamPreset(
            name: name, members: draft.recipients, flow: draft.flow, verificationCommand: draft.verificationCommand
        ) {
            saving = false
        }
    }
}

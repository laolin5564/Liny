import Foundation

/// Reuse the assignments, never the previous task text, attachments or session identifiers.
struct TeamPreset: Identifiable, Equatable, Codable {
    var id = Identity.new()
    var name: String
    var members: [Recipient]
    var flow: TeamFlow?
    var verificationCommand: String? = nil
    var strategy: TeamFlow { flow ?? .parallel }
}

extension Workspace {
    var teamPresets: [TeamPreset] { library.teams ?? [] }

    func teamLead(for option: Options) -> Recipient {
        var o = option
        o.mode = .ask
        o.auto = false
        return Recipient(options: o, assignment: "核对原需求，列出一致意见、分歧和证据，给出最终建议。")
    }

    var suggestedTeams: [TeamPreset] {
        func member(_ agent: String, _ assignment: String, _ mode: Mode = .ask) -> Recipient {
            var option = preset(agent)
            option.mode = mode
            option.auto = options.auto
            return Recipient(options: option, assignment: assignment)
        }
        return [
            TeamPreset(
                id: "panel", name: "双人评审，Claude 汇总",
                members: [
                    member("codex", "核对实现、边界条件和回归风险，给出可复现的证据。"),
                    member("agy", "按用户操作顺序找出遗漏和歧义，标注影响和复现步骤。"),
                    teamLead(for: preset("claude")),
                ], flow: .synthesis),
            TeamPreset(
                id: "relay", name: "先出方案，再实现",
                members: [
                    member("claude", "核对需求、接口与现有实现，给出具体方案和验收用例。"),
                    member("codex", "核对方案后实施，执行回归测试，说明实际结果。", .agent),
                ], flow: .relay),
            TeamPreset(
                id: "verify", name: "开发、交叉复核、汇总",
                members: [
                    member("codex", "完成实现并测试，列出改动文件和仍未验证的部分。", .agent),
                    member("claude", "检查实现和差异是否符合要求，给出遗漏或反例。"),
                    member("agy", "检查实际使用流程、界面或边界场景，区分实测和推断。"),
                    teamLead(for: preset("codex")),
                ], flow: .review),
            TeamPreset(
                id: "competition", name: "双人方案竞赛",
                members: [
                    member("codex", "", .agent).candidate,
                    member("claude", "", .agent).candidate,
                ], flow: .competition),
            TeamPreset(
                id: "build", name: "开发和测试",
                members: [
                    member("claude", "负责实现功能，只改业务代码。测试文件由另一位成员负责。说明接口和验证结果。", .agent),
                    member("codex", "按需求独立设计回归用例，只改测试文件。记录当前结果和合并后应重跑的测试。", .agent),
                ]),
            TeamPreset(
                id: "review", name: "三方评审",
                members: [
                    member("claude", "从实现和可维护性出发，指出最值得解决的问题，给出具体文件和依据。"),
                    member("codex", "关注异常输入、状态和并发，给出可复现的失败路径与回归用例。"),
                    member("agy", "站在使用者角度，按完成任务的顺序检查交互、提示和可访问性。"),
                ]),
            TeamPreset(
                id: "options", name: "对照两种方案",
                members: [
                    member("codex", "给出改动最小的方案，列出涉及文件、成本、局限和验证步骤。"),
                    member("agy", "从长期维护出发提出另一种方案，列出涉及文件、成本、局限和验证步骤。"),
                ]),
        ].filter { $0.members.allSatisfy { isEnabled($0.options.agent) } }
    }

    @discardableResult
    func saveTeamPreset(
        name: String, members: [Recipient], flow: TeamFlow = .parallel, verificationCommand: String? = nil
    ) -> Bool {
        guard !name.trimmed.isEmpty, members.count >= flow.minimumCount else { return false }
        let command = flow == .competition ? verificationCommand : nil
        guard flow != .competition || TeamFlow.validCheckCommand(command) else { return false }
        let members = flow == .competition ? members.map(\.candidate) : members
        var saved = teamPresets
        if let i = saved.firstIndex(where: { $0.name == name.trimmed }) {
            saved[i].members = members
            saved[i].flow = flow
            saved[i].verificationCommand = command
        } else {
            saved.append(TeamPreset(name: name.trimmed, members: members, flow: flow, verificationCommand: command))
        }
        let previous = library.teams
        library.teams = saved
        guard save() else {
            library.teams = previous
            return false
        }
        return true
    }

    func teamMemberAvailable(_ member: Recipient) -> Bool {
        let option = member.options
        return isEnabled(option.agent) && (option.botID == nil || bot(option)?.options.agent == option.agent)
    }

    func restoreMembers(_ preset: TeamPreset) -> [Recipient] {
        preset.members.compactMap { saved -> Recipient? in
            guard saved.options.botID != nil else { return saved }
            guard let current = bot(saved.options) else { return nil }
            var member = saved
            if preset.strategy == .parallel {
                member.options = botOptions(current)
            } else if current.options.agent != saved.options.agent {
                return nil
            }
            return member
        }.filter { isEnabled($0.options.agent) }
    }
}

extension TeamDraft {
    mutating func use(_ template: TeamPreset, members available: [Recipient]) {
        flow = template.strategy
        verificationCommand = template.verificationCommand ?? ""
        members = available
        lead = flow.hasLead ? members.popLast() : nil
        // Old presets identified members by provider or Bot. Newly duplicated rows
        // need independent identity for bindings, ordering and removal.
        var used = Set<String>()
        for i in members.indices where !used.insert(members[i].id).inserted {
            members[i].slotID = Identity.new()
        }
    }

    mutating func move(_ id: String, by delta: Int) {
        guard let index = members.firstIndex(where: { $0.id == id }),
            members.indices.contains(index + delta)
        else { return }
        members.swapAt(index, index + delta)
    }
}

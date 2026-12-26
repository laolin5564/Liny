// Explicit live trial. The native client uses its real pairing and transport with an in-process relay.
import Foundation

private struct TrialFailure: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
    init(_ detail: String) { self.detail = detail }
}

public func exerciseQuestionPeer(
    link: String, project: String, other: String, old: String, updated: String,
    editMemory: @escaping @MainActor () throws -> Void,
    checkFile: @escaping @MainActor (Bool) throws -> Void,
    deliver: @escaping @MainActor (Data) async throws -> Data
) async throws {
    let client = try LinkClient { request in
        let value = try await deliver(request.httpBody!)
        return (value, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }.bound(to: link)
    let token = try await client.pair(link)
    let initial = try await client.state(token)
    let original = initial.selected
    func eventually(_ label: String, _ operation: () async throws -> Bool) async throws {
        for _ in 0..<700 {
            if try await operation() { return }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        throw TrialFailure(label + "超时")
    }
    var open = [PhoneQuestion]()
    if ProcessInfo.processInfo.environment["LINY_CONTEST_ONLY"] == nil {
        let prompt = """
            这是一个独立的明信片排版任务，无需联网、读文件、使用工具或委派。用户还没决定纸张，必须先问。
            如果还没有收到用户答复，请严格只输出一行 LINY_QUESTION {"question":"请选择纸张","options":["亮面","哑光"]}。
            如果已经收到用户答复，直接输出用户选择的纸张和本轮记忆中最新版的「印刷标记」值，以空格分隔，不要重复提问，也不要输出过期的标记。
            """
        let batch = Submission(
            pid: project, sid: "", prompt: prompt, auto: false,
            targets: [Target(provider: "codex", mode: "ask"), Target(provider: "claude", mode: "ask")])
        let receipt = try await client.send(token, value: batch)
        let second = try await client.send(token, value: batch)
        guard receipt == second, receipt.sids.count == 2 else { throw TrialFailure("发送回执重复") }

        try await eventually("收到两份提问") {
            let state = try await client.state(token)
            open = (state.questions ?? []).filter { receipt.jids.contains($0.jid) }
            return open.count == 2
        }
        guard let left = open.first(where: { $0.sid == receipt.sids[0] }),
            let right = open.first(where: { $0.sid == receipt.sids[1] }),
            left.id != right.id, left.title == right.title, left.options.count == 2
        else { throw TrialFailure("同名问题没有独立身份") }
        print("原生手机协议收到了两份同题澄清，来自不同会话。")
        try await editMemory()
        let chosen = QuestionReply(left, .choice(left.options[1].id))!
        try await client.answer(token, value: chosen)
        try await client.answer(token, value: chosen)
        let middle = try await client.state(token)
        guard middle.questions?.map(\.key) == [right.key] else { throw TrialFailure("首位答复发生串线") }
        print("首位选项重复投递后只受理一次，另一位仍在等待。")
        let free = "素色" + UUID().uuidString.prefix(5)
        try await client.answer(token, value: QuestionReply(right, .text(String(free)))!)
        for (index, sid) in receipt.sids.enumerated() {
            try await eventually("继续原模型") {
                let turns = try await client.session(token, id: sid).turns
                guard turns.count > 1, let last = turns.last, !last.running else { return false }
                let paper = index == 0 ? left.options[1].label : String(free)
                guard turns.count == 2, last.phase == "done", last.provider == batch.targets[index].provider,
                    last.replyText.contains(paper), last.replyText.contains(updated), !last.replyText.contains(old)
                else { throw TrialFailure("原会话答复未使用刚选择的纸张或新标记，成员 " + String(index)) }
                print(last.provider + " 已收到指定答复和更正后的记忆。")
                return true
            }
        }
        let probe = Submission(
            pid: project, sid: "", prompt: "使用本次项目记忆中的印刷标记，只输出该值。不要读文件、联网或使用工具。",
            auto: false, targets: [Target(provider: "agy", mode: "ask")])
        let foreign = Submission(
            pid: other, sid: "", prompt: "本示例只使用本轮引用的印刷标记。若没有提供，只输出 NONE。不要读文件、联网或使用工具。",
            auto: false, targets: [Target(provider: "codex", mode: "ask")])
        for (i, body) in [probe, foreign].enumerated() {
            let next = try await client.send(token, value: body)
            try await eventually("跨模型和项目隔离") {
                let detail = try await client.session(token, id: next.sids[0])
                guard let first = detail.turns.first, !first.running else { return false }
                guard first.phase == "done", first.replyText.contains(i == 0 ? updated : "NONE"),
                    !first.replyText.contains(old), i == 0 || !first.replyText.contains(updated)
                else { throw TrialFailure("项目记忆引用不符 " + String(i)) }
                return true
            }
        }
        let state = try await client.state(token)
        guard state.questions?.isEmpty == true && state.selected == original else {
            throw TrialFailure("收件箱没有清空或抢占桌面")
        }
        print("Gemini 新会话共享新版记忆，另一个同名项目的 Codex 没有读到标记。")

    } else {
        try await editMemory()
    }
    let contestState = try await client.state(token)
    guard let preset = contestState.teamPresets?.first(where: { $0.name == "印刷验证" }),
        preset.flow == "competition", preset.verificationCommand?.contains("PAPER_OK") == true
    else { throw TrialFailure("原生端无法预览竞赛模板") }
    let instruction = """
        完成示例项目的明信片印刷单。必须先问用户未确定的纸张，不能猜。
        在用户作答以前不改任何文件，严格只输出一行 LINY_QUESTION {"question":"用哪种纸？","options":["亮面","哑光"]}。
        收到用户答复后，必须使用文件编辑工具改写 postcard.txt，仅一行「用户所选纸张|本次记忆中的印刷标记值」。
        例如亮面|abcd，实际以你的用户选择和记忆为准。没有别的改动，不要运行命令、联网或委派。保存后简短回复。
        """
    let contest = Submission(
        pid: project, sid: "", prompt: instruction, auto: false, targets: [], teamPreset: preset.reference)
    let group = try await client.send(token, value: contest)
    guard group.sids.count == 2, group.initialSession(for: contest, catalog: contestState) == group.sids[0]
    else { throw TrialFailure("竞赛未打开第一位候选") }
    try await eventually("竞赛提问") {
        let overview = try await client.state(token)
        open = (overview.questions ?? []).filter { group.jids.contains($0.jid) }
        return open.count == 2
    }
    for (index, sid) in group.sids.enumerated() {
        let paper = index == 0 ? "哑光" : "亮面"
        guard let q = open.first(where: { $0.sid == sid }),
            let choice = q.options.first(where: { $0.label == paper })
        else { throw TrialFailure("未找到预期纸张选项") }
        try await client.answer(token, value: QuestionReply(q, .choice(choice.id))!)
    }
    print("竞赛正负对照已分别选择指定纸张与另一纸张。")
    var finalists = [Turn]()
    for (index, sid) in group.sids.enumerated() {
        try await eventually("竞赛自动验收") {
            let turns = try await client.session(token, id: sid).turns
            guard turns.count > 1, let last = turns.last, !last.running else { return false }
            let expected = index == 0 ? "passed" : "failed"
            guard turns.count == 2, last.canApply, last.verification?.state == expected,
                last.verification?.exitCode == (index == 0 ? 0 : 1), last.teamFlow == "competition",
                last.verification?.command == preset.verificationCommand
            else { throw TrialFailure("候选状态不符 " + (last.verification?.state ?? last.status)) }
            let patch = try await client.diff(token, id: last.id, path: "postcard.txt")
            guard patch.contains((index == 0 ? "哑光|" : "亮面|") + updated)
            else { throw TrialFailure("候选选项或记忆不符") }
            finalists.append(last)
            print("候选", last.provider, expected, "退出码", last.verification?.exitCode ?? -1, "可手动采纳")
            return true
        }
    }
    try await checkFile(false)
    let completed = try await client.session(token, id: group.sids[0])
    guard let team = completed.team else { throw TrialFailure("缺少团队视图") }
    print("团队", team.flow, team.members.count, team.passed ?? -1, team.explanation ?? "无结论")
    guard team.members.map(\.id) == finalists.map(\.id) else { throw TrialFailure("团队候选顺序不符") }
    guard !team.differentSnapshots, team.members.compactMap(\.snapshot).count == 2 else {
        throw TrialFailure("团队快照不一致")
    }
    guard team.members.map(\.verification) == finalists.map(\.verification) else {
        throw TrialFailure("团队验收字段与单人不符")
    }
    guard team.recommendedID == finalists[0].id, team.passed == 1 else {
        throw TrialFailure("团队视图没有指向实际通过的续答任务")
    }
    try await client.act(token, action: .apply, id: finalists[0].id)
    try await eventually("手机采纳") {
        try await client.session(token, id: group.sids[0]).turns.last?.canUndo == true
    }
    try await checkFile(true)
    try await client.act(token, action: .undo, id: finalists[0].id)
    try await eventually("手机撤回") {
        try await client.session(token, id: group.sids[0]).turns.last?.canApply == true
    }
    try await checkFile(false)
    let final = try await client.state(token)
    guard final.questions?.isEmpty == true, final.selected == original else { throw TrialFailure("桌面焦点或答复状态改变") }
    print("团队结论、两份差异、手机采纳和撤回均与 Mac 文件一致。")
}

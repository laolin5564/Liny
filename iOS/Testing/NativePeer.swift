import Foundation

private final class LocalVault: DeviceVault {
    private var bytes: Data?
    func load() throws -> DeviceRecord? {
        try bytes.map { try JSONDecoder().decode(DeviceRecord.self, from: $0) }
    }
    func save(_ record: DeviceRecord?) throws {
        bytes = try record.map { try JSONEncoder().encode($0) }
    }
}

/// Exercise the shipping phone client over a real NWConnection on loopback.
/// The in-memory vault avoids all user devices, accounts and signing identities.
@MainActor public func verifyDirectPeer(link: String, project: String) async throws {
    let suite = "liny.qa." + UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    defer { preferences.removePersistentDomain(forName: suite) }
    let vault = LocalVault()
    let first = PhoneStore(vault: vault, preferences: preferences)
    await first.pair(link)
    precondition(first.paired, first.issue)
    guard let record = try vault.load(), let origin = record.address else {
        preconditionFailure("Direct pairing was not saved")
    }
    precondition(origin.hasPrefix("liny://127.0.0.1:") && origin + "/#pair=" == String(link.dropLast(43)))
    let client = try LinkClient().bound(to: origin)
    let catalog = try await client.state(record.token)
    guard let api = catalog.providers.first(where: { $0.id == "test-lab" }) else {
        preconditionFailure("No custom provider in the phone catalog")
    }
    precondition(api.host == "自定义 API" && api.modes == ["ask"] && api.defaultModel == "research/chat:v3")
    let target = Target(provider: api.id, mode: api.mode(preferring: "agent"))
    // Exercise reads that span several Network.framework chunks.
    let task = Submission(pid: project, sid: "", prompt: String(repeating: "验证自定义模型", count: 4000),
                          auto: false, targets: [target])
    // This is the old shape. An unrecognized address must not replace the record.
    let legacy = DeviceRecord(token: record.token, pending: task)
    try vault.save(legacy)
    let recovering = PhoneStore(vault: vault, preferences: preferences)
    precondition(!recovering.paired && recovering.needsAddress && recovering.pending == task)
    await recovering.pair("not a URL")
    let unmodified = try vault.load()
    precondition(!recovering.paired && unmodified == legacy)
    await recovering.pair(link) // Already used as a pair code, still valid for locating the Mac.
    let upgraded = try vault.load()
    precondition(recovering.paired && upgraded?.token == record.token && upgraded?.address == origin)
    precondition(upgraded?.pending == task)
    let restored = PhoneStore(vault: vault, preferences: preferences)
    precondition(restored.paired && restored.address == origin)
    await restored.refresh()
    precondition(restored.catalog?.providers.contains(api) == true, restored.issue)
    try await restored.send(task)
    let completed = try vault.load()
    precondition(completed?.address == origin && completed?.pending == nil)
    let retry = try await client.send(record.token, value: task)
    precondition(restored.currentSessionID == retry.sids.first)
    try await restored.disconnect()
    let disconnected = try vault.load()
    precondition(!restored.paired && disconnected == nil)
}

// Compiled as a separate module together with the shipping iOS client.
public func verifyNativePeer(
    link: String, desktop: String, mobile: String, empty: String,
    simulate: @MainActor (String, String, String, String) async throws -> Void,
    settleReview: @MainActor (String, [String], ReviewOutcome) -> Void,
    deliver: @escaping @MainActor (Data) async throws -> Data
) async throws {
    let client = try LinkClient { request in
        precondition(request.url?.absoluteString == "https://relay.example.test:9843/link/request" && request.httpMethod == "POST")
        precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
        let response = try await deliver(request.httpBody!)
        return (response, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }.bound(to: link)
    let token = try await client.pair(link)
    let initial = try await client.state(token)
    precondition(initial.supportsOrchestration && !initial.bots.isEmpty && initial.projects.count == 3)
    precondition(Set(initial.projects.map(\.id)) == [desktop, mobile, empty])
    precondition(initial.projectName(mobile) == "Sample" && initial.projectName(desktop) == "Sample")
    precondition(initial.sessions.first { $0.id == initial.selected }?.pid == desktop)
    precondition(!initial.sessions.contains { $0.pid == empty })
    let index = ProjectIndex(catalog: initial)
    precondition(index.groups.count == 4 && index.counts.attention == 1)
    precondition(index.groups.first { $0.id == empty }?.sessions.isEmpty == true)
    precondition(index.groups.first { $0.id == mobile }?.counts.unread == 2)
    precondition(initial.projectLabel(desktop) != initial.projectLabel(mobile))

    func unreadIDs(_ catalog: Catalog) -> Set<String> {
        Set(catalog.sessions.filter(\.unread).map(\.id))
    }
    let unread = initial.sessions.filter(\.unread)
    precondition(unread.map(\.pid).sorted() == [mobile, mobile, desktop, "scratch"].sorted())
    let refreshed = try await client.state(token)
    precondition(unreadIDs(refreshed) == unreadIDs(initial))
    let picked = unread.first { $0.pid == mobile && $0.title == "检查排版" }!
    precondition(picked.status == "已完成" && picked.attentionReason == "待合并")
    precondition(initial.supportsLiny2 && initial.providers.allSatisfy { $0.modes?.isEmpty == false })
    try await verifyPromptCatalog(client, token: token, initial: initial, pid: mobile, sid: picked.id, other: desktop)
    let source = try await client.sources(token, id: picked.id)
    precondition(source.session.unread && source.turns.count == 2)
    precondition(source.journal?.sources == source.turns.map(\.id))
    let stillUnread = try await client.state(token)
    precondition(unreadIDs(stillUnread) == unreadIDs(initial))
    let opened = try await client.session(token, id: picked.id)
    precondition(opened.session.pid == mobile && opened.session.id == picked.id)
    precondition(!opened.session.unread && opened.turns.count == 2)
    precondition(picked.attentionID == opened.turns.first?.id)
    let afterRead = try await client.state(token)
    precondition(unreadIDs(afterRead) == unreadIDs(initial).subtracting([picked.id]))

    let batch = Submission(
        pid: mobile, sid: "", prompt: "检查样本", auto: false,
        targets: [initial.bots[0].target, Target(provider: "agy", mode: "ask")])
    let first = try await client.send(token, value: batch)
    let second = try await client.send(token, value: batch)
    precondition(first == second && Set(first.sids).count == 2)
    let updated = try await client.state(token)
    precondition(updated.selected == initial.selected)
    precondition(unreadIDs(updated) == unreadIDs(afterRead))
    let parallel = updated.sessions.filter { first.sids.contains($0.id) }
    precondition(parallel.count == 2 && parallel.allSatisfy { $0.pid == mobile && $0.running })
    precondition(updated.sessions.count == initial.sessions.count + 2)
    let detail = try await client.session(token, id: first.sids[0])
    precondition(detail.session.botID == initial.bots[0].id)
    precondition(detail.turns.count == 1 && detail.turns[0].prompt == batch.prompt)
    let other = try await client.session(token, id: first.sids[1])
    precondition(other.session.groupID == detail.session.groupID && !(other.session.groupID ?? "").isEmpty)
    let mismatched = Submission(
        pid: desktop, sid: other.session.id, prompt: "同名项目不能串用对话", auto: false, targets: [other.session.target])
    do {
        _ = try await client.send(token, value: mismatched)
        preconditionFailure("Mac accepted a conversation from a different project")
    } catch LinkFailure.rejected(let reason) {
        precondition(reason.contains("不在这个项目"))
    }
    let follow = Submission(
        pid: batch.pid, sid: first.sids[1], prompt: "补充说明", auto: false, targets: [other.session.target])
    let queued = try await client.send(token, value: follow)
    let final = try await client.session(token, id: other.session.id)
    precondition(final.session.pid == mobile)
    precondition(final.turns.map(\.prompt) == [batch.prompt, follow.prompt])
    let review = initial.teamPresets!.first { $0.flow == "review" }!
    let task = Submission(
        pid: mobile, sid: "", prompt: "按模板完成验证", auto: false, targets: [], teamPreset: review.reference)
    let receipt = try await client.send(token, value: task)
    let replayed = try await client.send(token, value: task)
    precondition(receipt.sids.count == review.members.count && receipt == replayed)
    precondition(receipt.initialSession(for: task, catalog: initial) == receipt.sids.last)
    let lead = try await client.session(token, id: receipt.sids.last!)
    precondition(lead.session.title.hasPrefix("汇总") && lead.session.pid == mobile)
    precondition(lead.team?.flow == "review" && lead.team?.members.map(\.sid) == receipt.sids)
    precondition(lead.team?.members.map(\.stage) == ["执行", "复核", "复核", "汇总"])
    let stale = Submission(
        pid: mobile, sid: "", prompt: "已过期模板", auto: false, targets: [],
        teamPreset: TeamPresetReference(id: review.id, revision: "old"))
    do {
        _ = try await client.send(token, value: stale)
        preconditionFailure("stale preset dispatched")
    } catch LinkFailure.rejected(let reason) {
        precondition(reason.contains("模板"))
    }
    try await verifyOrchestration(
        client, token: token, catalog: initial, session: other.session, active: first.jids[1],
        queued: queued.jids[0], simulate: simulate)
    let author = newRequestID()
    let job = Submission(
        pid: mobile, sid: "", prompt: "验证跨端目标", auto: false,
        targets: [Target(provider: "agy", mode: "edit")],
        collaborators: [
            Target(provider: "codex", mode: "edit", assignment: "实现", memberID: author, writeScopes: ["src"]),
            Target(provider: "codex", mode: "edit", assignment: "复核", memberID: newRequestID(), dependencies: [author]),
        ], goalCommand: "test -f Example.swift",
        sessionRefs: [SessionReference(sid: picked.id, kind: "change", title: picked.title,
                                        jid: source.turns[0].id, path: "Example.swift")])
    precondition(job.route == "/work" && job.workProblem(in: initial) == nil)
    let sent = try await client.send(token, value: job)
    let retry = try await client.send(token, value: job)
    precondition(sent.jids.count == 1 && sent == retry)
    try await verifyReviewRecovery(client, token: token, project: mobile, settle: settleReview)
    try await client.revoke(token)
}

private func verifyPromptCatalog(
    _ client: LinkClient, token: String, initial: Catalog, pid: String, sid: String, other: String
) async throws {
    precondition(initial.promptTemplates == true)
    let delta = try await client.pollState(token, known: KnownProviders(initial))
    precondition(delta.promptTemplates == true)
    let items = try await client.prompts(token, pid: pid, sid: "")
    guard let template = items.first(where: { $0.command == "/phone-review" }),
        let skill = items.first(where: { $0.command == "/skill:phone-triage" })
    else { preconditionFailure("Missing iPhone project resources") }
    precondition(template.kind == .prompt && template.description == "检查界面" && template.hint == "文件名")
    precondition(skill.kind == .skill && skill.description.isEmpty && !skill.source.contains("Phone/Sample"))
    let text = try await client.expandPrompt(token, pid: pid, sid: "", item: template, args: "\"A B\" C")
    precondition(text == "检查 A B 和 C")
    let inThread = try await client.prompts(token, pid: pid, sid: sid)
    precondition(inThread.contains(skill))
    let expanded = try await client.expandPrompt(token, pid: pid, sid: sid, item: skill, args: "样本 👩🏽‍💻")
    precondition(expanded.hasSuffix("先核对复现步骤。\n\n样本 👩🏽‍💻"))
    let elsewhere = try await client.prompts(token, pid: other, sid: "")
    precondition(!elsewhere.contains(skill))
    let stale = PhonePrompt(
        id: template.id, version: "old", command: template.command, description: "", hint: "", source: "", kind: .prompt)
    do {
        _ = try await client.expandPrompt(token, pid: pid, sid: sid, item: stale, args: "")
        preconditionFailure("Accepted a stale template")
    } catch LinkFailure.rejected(let reason) {
        precondition(reason.contains("变更") && reason.contains("重新选择"), "Expected an actionable stale selection error")
    }
    do {
        _ = try await client.prompts(token, pid: other, sid: sid)
        preconditionFailure("Cross-project prompt catalog")
    } catch LinkFailure.rejected(let reason) {
        precondition(!reason.isEmpty)
    }
}

private func verifyOrchestration(
    _ client: LinkClient, token: String, catalog: Catalog, session: Session, active: String, queued: String,
    simulate: @MainActor (String, String, String, String) async throws -> Void
) async throws {
    func rejects(_ block: () async throws -> Void, line: Int = #line) async throws {
        do {
            try await block()
            preconditionFailure("Unexpected success at line \(line)")
        } catch LinkFailure.rejected(let message) {
            precondition(!message.isEmpty)
        }
    }
    func sendTwice(_ request: Submission) async throws -> Receipt {
        precondition(request.route == "/compose")
        let receipt = try await client.send(token, value: request)
        let replay = try await client.send(token, value: request)
        precondition(receipt == replay)
        return receipt
    }

    let relay = Submission(
        pid: session.pid, sid: "", prompt: "按顺序验证", auto: false,
        targets: [
            Target(provider: "claude", mode: "ask", assignment: "分析"),
            Target(provider: "codex", mode: "ask", assignment: "复核"),
        ], teamFlow: "relay")
    let group = try await sendTwice(relay)
    precondition(group.sids.count == 2 && group.initialSession(for: relay) == group.sids.last)
    let last = try await client.session(token, id: group.sids[1])
    precondition(last.team?.members.map(\.stage) == ["第 1 步", "第 2 步"])
    precondition(last.team?.members.map(\.assignment) == ["分析", "复核"])
    let invitation = Submission(
        pid: session.pid, sid: "", prompt: "核对结果", auto: false, targets: [session.target],
        collaborators: [
            Target(provider: "claude", assignment: " 查资料 "),
            Target(provider: "codex", assignment: "验算"),
        ])
    let parent = try await sendTwice(invitation)
    precondition(parent.sids.count == 1)
    var mixed = relay
    mixed.requestID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    mixed.collaborators = invitation.collaborators
    try await rejects { _ = try await client.send(token, value: mixed) }
    try await simulate(active, queued, parent.jids[0], group.jids[0])

    let hosted = try await client.session(token, id: parent.sids[0])
    precondition(hosted.team == nil && hosted.turns.count == 1)
    let turn = hosted.turns[0]
    precondition(turn.id == parent.jids[0] && turn.replyText == "开始检查\n\n收到资料")
    let steps = turn.steps!
    precondition(steps.map(\.kind) == ["text", "steer", "consult", "subagent", "subagent", "text"])
    precondition(steps[1].state == "sent" && steps[1].body == "保留原色")
    precondition(steps[2].provider == "codex" && steps[2].detail == "咨询原答")
    precondition(steps[3].detail == "成员原答" && steps[3].canStop == false)
    precondition(steps[4].provider == "codex" && steps[4].canStop == true)
    let card = turn.approval!
    precondition(card.title == "本轮验算" && card.choices.map(\.id) == ["allow", "decline"])
    let approval = TurnAction.approve(requestID: card.id, choice: card.choices[0].id)
    let stop = TurnAction.cancelMember(steps[4].id)
    try await rejects {
        try await client.act(token, action: .approve(requestID: active, choice: "allow"), id: turn.id)
    }
    try await rejects {
        try await client.act(token, action: .approve(requestID: card.id, choice: "other"), id: turn.id)
    }
    try await rejects { try await client.act(token, action: approval, id: active) }
    try await rejects { try await client.act(token, action: stop, id: active) }
    try await rejects { try await client.act(token, action: .cancelMember(steps[3].id), id: turn.id) }
    try await rejects { try await client.act(token, action: .cancelMember(active), id: turn.id) }
    try await client.act(token, action: approval, id: turn.id)
    try await client.act(token, action: stop, id: turn.id)

    let running = try await client.session(token, id: session.id)
    precondition(running.turns.map(\.id) == [active, queued])
    precondition(running.turns.first?.steerTarget?.matches(session.target, in: catalog) == true)
    precondition(running.turns.last?.promoteTo == active)
    try await rejects { try await client.act(token, action: .promote(to: turn.id), id: queued) }
    try await client.act(token, action: .promote(to: active), id: queued)
    func steer(_ sid: String, to id: String, message: String = "只改间距") -> Submission {
        Submission(pid: session.pid, sid: sid, prompt: message, auto: false, targets: [session.target], steerTo: id)
    }
    for invalid in [
        steer(hosted.session.id, to: active), steer(session.id, to: queued),
        steer(session.id, to: turn.id), steer(session.id, to: active, message: "问问 GPT"),
    ] {
        try await rejects { _ = try await client.send(token, value: invalid) }
    }
    let steering = try await sendTwice(steer(session.id, to: active))
    precondition(steering.sids == [session.id] && steering.jids[0] != active)

    let failed = try await client.session(token, id: group.sids[1])
    precondition(failed.team?.members.first?.retry == "重试此步")
    let state = try await client.state(token)
    precondition(state.sessions.first { $0.id == group.sids[0] }?.unread == true)
    try await client.act(token, action: .retryTeam, id: group.jids[0])
    try await rejects { try await client.act(token, action: .retryTeam, id: group.jids[0]) }
    let refreshed = try await client.session(token, id: group.sids[1])
    precondition(refreshed.team?.members.first?.sid == group.sids[0])
    precondition(refreshed.team?.members.first?.id != group.jids[0])
}

public enum ReviewOutcome {
    case error(String)
    case lostDownload
    case reply(String, missing: [String] = [])
}

@MainActor private func verifyReviewRecovery(
    _ client: LinkClient, token: String, project: String, settle: @MainActor (String, [String], ReviewOutcome) -> Void
) async throws {
    let suite = "liny.review." + UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    defer {
        preferences.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    let vault = LocalVault()
    try vault.save(DeviceRecord(token: token, pending: nil, address: client.origin?.absoluteString))
    let store = PhoneStore(api: client, vault: vault, preferences: preferences, draftRoot: root)
    let roles = ["实现", "核对边界", "核对性能", "核对交互", "汇总"]
    let targets = roles.map { Target(provider: "codex", mode: "ask", assignment: $0) }
    try await store.send(Submission(pid: project, sid: "", prompt: "核对五人组", auto: false,
                                    targets: targets, teamFlow: "review"))
    await store.refresh()
    guard let initial = store.currentTeam, initial.flow == "review", initial.members.count == 5 else {
        preconditionFailure("Missing five-person team: " + store.issue)
    }
    let sids = initial.members.map(\.sid)
    let original = initial.members.map(\.id)
    precondition(store.currentSessionID == sids[4])
    precondition(initial.members.map(\.stage) == ["执行", "复核", "复核", "复核", "汇总"])
    precondition(Set(initial.members.map(initial.label)).count == 5)

    @MainActor func team() -> TeamOverview {
        guard let current = store.currentTeam, current.id == initial.id, store.issue.isEmpty else {
            preconditionFailure("Unexpected group change: " + store.issue)
        }
        precondition(current.members.map(\.sid) == sids)
        precondition(current.members.compactMap(\.assignment) == roles)
        return current
    }
    @MainActor func retry(_ slot: Int) async throws -> String {
        let displayed = team()
        let member = displayed.members[slot]
        let action = displayed.recoveryAction(for: member, from: displayed, questions: store.questions)
        precondition(action == .retryTeam)
        try await store.act(.retryTeam, id: member.id)
        let pending = team()
        precondition(pending.members[slot].running && pending.members[slot].id != member.id)
        precondition(pending.recoveryAction(for: member, from: displayed) == nil)
        for index in sids.indices where index != slot {
            precondition(pending.members[index].id == displayed.members[index].id)
        }
        return pending.members[slot].id
    }
    @MainActor func rejectRetry(_ job: String) async throws {
        let ids = team().members.map(\.id)
        do {
            try await store.act(.retryTeam, id: job)
            preconditionFailure("Mac accepted an obsolete or blocked retry")
        } catch LinkFailure.rejected(let reason) {
            precondition(!reason.isEmpty)
            precondition(team().members.map(\.id) == ids)
        }
    }

    settle(original[0], [], .error("额度不足"))
    for i in 1...3 { settle(original[i], [original[0]], .error("上一位成员没有交付可用结果，接力未继续。")) }
    settle(original[4], Array(original.prefix(4)), .error("成员均未交付可用结果，未调用汇总模型。"))
    await store.refresh()
    let failed = team()
    precondition(failed.finished == 5 && failed.delivered == 0 && failed.attempts == 5)
    precondition(failed.focus()?.issue == "额度不足")
    precondition(failed.members.compactMap(\.actionLabel) == ["重试此步"])
    try await rejectRetry(original[1])
    let producer = try await retry(0)
    precondition(team().focus()?.id == producer && team().members.allSatisfy { $0.actionLabel == nil })
    try await rejectRetry(original[0])
    settle(producer, [], .reply("已修正边界"))
    await store.refresh()
    precondition(team().members.filter { $0.actionLabel != nil }.map(\.sid) == Array(sids[1...3]))
    precondition(team().members[4].hint?.contains("复核") == true)
    try await rejectRetry(original[4])

    // Retry out of display order. One completed review is still on the remote host.
    var inputs = [producer] + Array(original[1...3])
    for i in [2, 1, 3] {
        precondition(team().members[4].actionLabel == nil)
        inputs[i] = try await retry(i)
        settle(inputs[i], [producer], i == 2 ? .lostDownload : .reply(roles[i]))
        await store.refresh()
    }
    let incomplete = team()
    precondition(incomplete.focus()?.id == inputs[2] && incomplete.focus()?.recoveryAction == .recover)
    precondition(incomplete.delivered == 3 && incomplete.members[4].actionLabel == "重试此步")
    try await rejectRetry(inputs[2])
    let partial = try await retry(4)
    settle(partial, inputs, .reply("仅收到两份复核", missing: [inputs[2]]))
    await store.refresh()
    let partialTeam = team()
    let lead = partialTeam.members[4]
    precondition(lead.missingSIDs == [sids[2]] && lead.actionLabel == nil)
    precondition(partialTeam.dependencyNote(for: lead)?.contains(partialTeam.label(for: partialTeam.members[2])) == true)
    precondition(partialTeam.delivered == 4 && partialTeam.attempts == 10)
    let oldHistory = store.conversation!.turns
    try await store.act(.recover, id: inputs[2])
    precondition(team().delivered == 4) // Receipt alone does not deliver a result.
    settle(inputs[2], [producer], .reply(roles[2]))
    await store.refresh()
    let recovered = team()
    precondition(recovered.members.map(\.id) == inputs + [partial])
    precondition(recovered.delivered == 5 && recovered.attempts == 10)
    precondition(recovered.members[4].missingSIDs == [sids[2]])
    precondition(recovered.focus()?.id == partial && recovered.focus()?.actionLabel == "重新汇总")
    precondition(store.conversation?.turns == oldHistory)
    let final = try await retry(4)
    settle(final, inputs, .reply("已核对三份复核"))
    await store.refresh()
    let complete = team()
    precondition(complete.focus() == nil && complete.members.allSatisfy { $0.actionLabel == nil })
    precondition(complete.members.map(\.id) == inputs + [final])
    precondition(complete.members.map(\.attempts) == [2, 2, 2, 2, 3])
    precondition(complete.members[4].missingSIDs == [] && complete.delivered == 5)
    precondition(complete.members.compactMap(\.preview) == ["已修正边界", roles[1], roles[2], roles[3], "已核对三份复核"])
    precondition(store.conversation?.turns.map(\.id) == [original[4], partial, final])
    precondition(Array(store.conversation!.turns.prefix(oldHistory.count)) == oldHistory)
    try await rejectRetry(partial)
    precondition(store.catalog?.sessions.filter { sids.prefix(4).contains($0.id) && $0.unread }.count == 4)
    print("Five-person review passed: quota, stale attempts, blocked inputs, recovery and new summary")
}

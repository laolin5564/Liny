import Foundation

// Use the shipping encoders and connection. Only the Keychain is substituted.
private final class InMemoryVault: DeviceVault {
    private var encoded: Data?

    func load() throws -> DeviceRecord? {
        try encoded.map { try JSONDecoder().decode(DeviceRecord.self, from: $0) }
    }

    func save(_ record: DeviceRecord?) throws {
        encoded = try record.map { try JSONEncoder().encode($0) }
    }
}

private struct Failure: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

private func expect(_ ok: Bool, _ message: String) throws {
    if !ok { throw Failure(message) }
}

private func signal(_ message: String) {
    FileHandle.standardOutput.write(Data((message + "\n").utf8))
}

private func receive() throws -> String {
    guard let value = readLine() else { throw Failure("合成桌面服务已退出。") }
    return value
}

private func pairingAddress(_ link: String) throws -> String {
    let parser = LinkClient()
    let code = try parser.pairingCode(link)
    let parsed = try parser.bound(to: link)
    guard let address = parsed.origin?.absoluteString, let endpoint = PhoneEndpoint(address),
        endpoint.direct, endpoint.host == "127.0.0.1", endpoint.port != nil,
        link == address + "/#pair=" + code
    else { throw Failure("二维码必须指向本次测试的本机 TCP 服务。") }
    return address
}

@MainActor
private func completed(_ store: PhoneStore, count: Int) async throws -> Conversation {
    let end = ContinuousClock.now.advanced(by: .seconds(12))
    repeat {
        await store.refresh()
        try expect(store.issue.isEmpty, "手机刷新失败。" + store.issue)
        if let conversation = store.conversation, conversation.turns.count >= count, !conversation.session.running {
            try expect(conversation.turns.count == count, "同一请求产生了重复消息。")
            for (i, turn) in conversation.turns.enumerated() {
                try expect(turn.phase == "done" && !turn.running && turn.error.isEmpty, "消息未成功完成。")
                try expect(turn.answer == "收到第 " + String(i + 1) + " 条消息。Liny 跨端连接成功。", "模型回复不一致。")
                // ConversationView renders only the steps when present, including an empty array.
                try expect(turn.replyText == turn.answer, "手机界面可见的回复与桌面正文不一致。请检查 steps 中的 text。")
            }
            return conversation
        }
        try await Task.sleep(for: .milliseconds(60))
    } while ContinuousClock.now < end
    throw Failure("未按期收到完整回复。")
}

@main
private struct IOSPeer {
    @MainActor
    static func main() async {
        do {
            try await check()
        } catch {
            FileHandle.standardError.write(Data(("iOS 对端验证失败。" + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    @MainActor
    private static func check() async throws {
        let suite = "liny.loopback." + UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { throw Failure("无法创建临时偏好设置。") }
        defer { preferences.removePersistentDomain(forName: suite) }
        let vault = InMemoryVault()
        let first = PhoneStore(vault: vault, preferences: preferences)
        let link = try receive()
        let address = try pairingAddress(link)
        await first.pair(link)
        guard first.paired, let record = try vault.load(), record.address == address else {
            throw Failure("手机配对未完成。" + first.issue)
        }
        let client = try LinkClient().bound(to: address)
        await first.refresh()
        guard let catalog = first.catalog, catalog.sessions.isEmpty,
            let project = catalog.projects.first(where: { $0.name == "示例项目" }),
            let api = catalog.providers.first(where: { $0.id == "demo-api" })
        else { throw Failure("未读到桌面项目和自定义模型服务。" + first.issue) }
        try expect(api.available && api.title == "本地示例" && api.host == "自定义 API", "模型服务信息不一致。")
        try expect(api.models.map(\.id) == ["demo-chat", "demo-code"] && api.defaultModel == "demo-chat", "模型列表不一致。")
        try expect(api.modes == ["ask"] && api.mode(preferring: "agent") == "ask", "手机未识别模型支持的模式。")

        // Both the submission and the conversation reply span several TCP reads.
        let prompt = String(repeating: "跨端消息测试。", count: 3400)
        let target = Target(provider: api.id, model: "demo-code", mode: "ask")
        let initial = Submission(pid: project.id, sid: "", prompt: prompt, auto: false, targets: [target])
        try await first.send(initial)
        guard let sid = first.currentSessionID else { throw Failure("未收到新会话。") }
        let receipt = try await client.send(record.token, value: initial)
        let one = try await completed(first, count: 1)
        try expect(receipt.sids == [sid] && receipt.jids == one.turns.map(\.id), "重试未复用原回执。")
        try expect(one.session.pid == project.id && one.turns[0].model == "demo-code" && one.turns[0].prompt == prompt,
                   "第一轮项目、模型或长消息有误。")
        try expect(try vault.load()?.pending == nil, "手机待发记录未清除。")
        // Simulate the persisted record a client would have if it quit after
        // the server accepted the message, before it could save the receipt.
        try vault.save(DeviceRecord(token: record.token, pending: initial, address: address))
        signal("first")

        // The fixture has stopped and rebound the TCP listener at the same address.
        try expect(try receive() == "restarted", "桌面监听器未重新启动。")
        let restored = PhoneStore(vault: vault, preferences: preferences)
        try expect(restored.paired && restored.address == address, "未能恢复原配对。")
        guard let pending = restored.pending, pending == initial else { throw Failure("原待发请求未恢复。") }
        try await restored.send(pending)
        try expect(restored.currentSessionID == sid && restored.pending == nil, "待发请求未恢复到原会话。")
        let prior = try await completed(restored, count: 1)
        try expect(prior.turns == one.turns, "重新连接后原消息发生变化。")
        let replay = try await client.send(record.token, value: initial)
        try expect(replay == receipt, "重新连接后重试没有复用原回执。")
        let next = Target(provider: api.id, model: "demo-chat", mode: "ask")
        let followup = Submission(pid: project.id, sid: sid, prompt: "接着上一轮回答。", auto: false, targets: [next])
        try await restored.send(followup)
        let two = try await completed(restored, count: 2)
        try expect(two.session.id == sid && two.turns[0] == one.turns[0] && two.turns[1].id != two.turns[0].id &&
                   two.turns[1].model == "demo-chat" && two.turns[1].prompt == followup.prompt, "续聊未保留原会话。")
        try await restored.disconnect()
        try expect(try vault.load() == nil && !restored.paired, "撤销配对未清除手机记录。")
        do {
            _ = try await client.state(record.token)
            throw Failure("已撤销的设备仍可读取目录。")
        } catch LinkFailure.offline {
            // A direct host closes the socket for an unrecognized device.
        } catch LinkFailure.expired {}
        signal("revoked")

        let nextLink = try receive()
        try expect(try pairingAddress(nextLink) == address && nextLink != link, "未获得新配对码。")
        await restored.pair(nextLink)
        guard let replacement = try vault.load(), replacement.address == address,
            replacement.token != record.token, restored.paired
        else { throw Failure("重新配对失败。" + restored.issue) }
        restored.path = [.project(project.id), .session(sid)]
        let verified = try await completed(restored, count: 2)
        try expect(verified.turns == two.turns, "重新配对后无法恢复两轮对话。")
        try await restored.disconnect()
        signal("done")
    }
}

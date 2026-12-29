import AppKit
import CryptoKit
import Foundation
import Network
import SystemConfiguration

/// Only the SHA-256 digest of the host credential is installed on the relay.
/// Pairing capabilities and phone keys belong to this Mac's private data folder.
struct PairedPhone: Identifiable, Equatable, Codable {
    var name: String
    var key: String
    var added: Double
    var id: String { PhoneBox.channel(key) }
}

struct RelayConfiguration: Codable {
    var address, secret: String
    var enabled: Bool
    var devices: [PairedPhone]
    // Keep both routes when switching between a direct iPhone link and a web relay.
    // Earlier Mac builds only persisted address, secret, enabled and devices.
    var relayAddress, directAddress: String?
}

enum PhoneBox {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ value: String) -> Data? {
        var base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base += String(repeating: "=", count: (4 - base.count % 4) % 4)
        return Data(base64Encoded: base)
    }
    static func random() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { encode(Data($0)) }
    }
    // The relay hashes the exact Bearer string. Device channels hash decoded bytes.
    static func hostDigest(_ secret: String) -> String {
        SHA256.hash(data: Data(secret.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func channel(_ secret: String) -> String {
        guard let data = decode(secret), data.count == 32 else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    static func auth(_ secret: String, id: String, direction: String) -> Data {
        Data(["minicode1", direction, channel(secret), id].joined(separator: "|").utf8)
    }
    static func open(_ value: String, secret: String, id: String, direction: String = "in") throws -> [String: Any] {
        guard let data = decode(value), let key = decode(secret), key.count == 32 else {
            throw DispatchFailure("消息不完整。")
        }
        let bytes = try AES.GCM.open(
            AES.GCM.SealedBox(combined: data), using: SymmetricKey(data: key),
            authenticating: auth(secret, id: id, direction: direction))
        guard let request = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
            throw DispatchFailure("请求格式错误。")
        }
        return request
    }
    static func seal(_ value: [String: Any], secret: String, id: String, direction: String = "out") throws -> String {
        let bytes = try JSONSerialization.data(withJSONObject: value)
        guard let key = decode(secret), key.count == 32,
            let data = try AES.GCM.seal(
                bytes, using: SymmetricKey(data: key), authenticating: auth(secret, id: id, direction: direction)
            ).combined
        else { throw DispatchFailure("无法发送回复。") }
        return encode(data)
    }
}

private final class RefuseRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// A missing receipt is not a rejection. A retry must keep its original
// request ID, even if the engine has already committed the operation.
enum PendingDispatch: LocalizedError {
    case restoring, receipt, disconnected

    var errorDescription: String? {
        switch self {
        case .restoring: return "Mac 正在恢复对话，请稍后重试。"
        case .receipt: return "暂未收到处理回执。刷新后可用原请求重试。"
        case .disconnected: return "连接已断开，重新连接后请刷新进度。"
        }
    }
}

@MainActor final class PhoneLink: ObservableObject {
    @Published private(set) var online = false
    @Published private(set) var connecting = false
    @Published private(set) var issue = ""
    @Published private(set) var pairCode = ""
    @Published private(set) var config: RelayConfiguration?
    @Published private(set) var lastSeen = [String: Date]()
    private let url: URL = {
        if let override = ProcessInfo.processInfo.environment["MINICODE_HOME"], !override.isEmpty {
            return Identity.root.appendingPathComponent("PhoneLink.json")
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LinyLink", isDirectory: true).appendingPathComponent("PhoneLink.json")
    }()
    private var loop: Task<Void, Never>?
    private var listener: NWListener?
    private var peers = [ObjectIdentifier: NWConnection]()
    private let http = URLSession(configuration: .ephemeral, delegate: RefuseRedirect(), delegateQueue: nil)
    private weak var workspace: Workspace?
    private var epoch = 0
    private var used = Set<String>()
    private var readIDs = [String]()
    fileprivate var historyIndexes = [String: PhoneHistoryIndex]()
    // Preserved across reconnects. Once replay has completed the Mac keeps a
    // readable snapshot even if the engine temporarily stops.
    var hasReplayedHistory = false
    var devices: [PairedPhone] { config?.devices ?? [] }
    var enabled: Bool { config?.enabled == true }
    static var suggestedDirect: String {
        let local = SCDynamicStoreCopyLocalHostName(nil) as String?
        let host = local.map { $0 + ".local" } ?? ProcessInfo.processInfo.hostName
        return "liny://\(host):19028"
    }
    var address: String { config?.address ?? "" }
    var direct: Bool { PhoneEndpoint(address)?.direct ?? true }
    var savedDirect: String { direct && config != nil ? address : config?.directAddress ?? Self.suggestedDirect }
    var savedRelay: String { direct ? config?.relayAddress ?? "" : address }
    var link: String { enabled && !pairCode.isEmpty ? address + "/#pair=" + pairCode : "" }
    private var channels: [String] { devices.map(\.id) + (pairCode.isEmpty ? [] : [PhoneBox.channel(pairCode)]) }
    var label: String {
        if !enabled { return config == nil ? "未配置" : "已关闭" }
        if online {
            if !devices.isEmpty { return "\(devices.count) 台已配对" }
            return pairCode.isEmpty ? "未配对" : "等待扫码"
        }
        return connecting ? "连接中" : direct ? "未连接" : "正在重连"
    }
    func start(workspace: Workspace) {
        self.workspace = workspace
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard let data = try? Data(contentsOf: url),
            var c = try? JSONDecoder().decode(RelayConfiguration.self, from: data),
            let endpoint = PhoneEndpoint(c.address), !PhoneBox.channel(c.secret).isEmpty,
            c.devices.allSatisfy({ !$0.id.isEmpty })
        else {
            issue = "无法读取手机连接配置，请检查 PhoneLink.json。"
            return
        }
        c.address = endpoint.address
        config = c
        if c.enabled { resume() }
    }
    @discardableResult func configure(address raw: String, secret newKey: String = "", enabled: Bool = true) -> Bool {
        guard let endpoint = PhoneEndpoint(raw) else {
            issue = "请填写 HTTPS 中继地址或局域网主机与端口，不含路径、账号和查询参数。"
            return false
        }
        let previous = endpoint.direct || endpoint.address == savedRelay ? config?.secret : nil
        let key = newKey.trimmed.isEmpty ? previous ?? PhoneBox.random() : newKey.trimmed
        guard let data = PhoneBox.decode(key), data.count == 32, PhoneBox.encode(data) == key else {
            issue = "请使用 32 字节的主机密钥（43 位 Base64URL），也可直接生成。"
            return false
        }
        let saved = RelayConfiguration(
            address: endpoint.address, secret: key, enabled: enabled, devices: devices,
            relayAddress: endpoint.direct ? savedRelay : endpoint.address,
            directAddress: endpoint.direct ? endpoint.address : savedDirect)
        guard persist(saved) else { return false }
        issue = ""
        pairCode = enabled && devices.isEmpty ? PhoneBox.random() : ""
        if enabled { resume() } else { stop() }
        return true
    }
    @discardableResult func setEnabled(_ value: Bool) -> Bool {
        guard var c = config else { return false }
        c.enabled = value
        guard persist(c) else { return false }
        if value {
            resume()
        } else {
            stop()
            pairCode = ""
            issue = ""
        }
        return true
    }
    func revoke(_ id: String) {
        guard var c = config else { return }
        c.devices.removeAll { $0.id == id }
        if persist(c) {
            lastSeen[id] = nil
            if enabled && !direct { resume() }
        }
    }
    private func persist(_ next: RelayConfiguration) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            config = next
            return true
        } catch {
            issue = "无法保存配对信息，请检查本机记录目录。"
            return false
        }
    }
    func issueCode() {
        guard enabled else { return }
        pairCode = PhoneBox.random()
        if !direct { resume() }
    }
    func cancelCode() {
        guard !pairCode.isEmpty else { return }
        pairCode = ""
        if enabled && !direct { resume() }
    }
    func stop() {
        epoch += 1
        loop?.cancel()
        loop = nil
        listener?.cancel()
        listener = nil
        for peer in peers.values { peer.cancel() }
        peers.removeAll()
        historyIndexes.removeAll()
        connecting = false
        online = false
    }
    func resume() {
        stop()
        guard enabled else { return }
        connecting = true
        issue = ""
        let generation = epoch
        if direct {
            listen(generation)
            return
        }
        loop = Task { [weak self] in
            var hello = true
            var attempts = 0
            while !Task.isCancelled, let self, generation == self.epoch {
                do {
                    let envelope = try await self.post("poll", ["channels": self.channels, "hello": hello])
                    guard !Task.isCancelled, generation == self.epoch else { return }
                    if !self.online || hello {
                        self.online = true
                        self.connecting = false
                        self.issue = ""
                    }
                    attempts = 0
                    hello = false
                    if envelope["id"] != nil {
                        if let reply = await self.process(envelope, separateDiff: true) {
                            guard !Task.isCancelled, generation == self.epoch else { return }
                            _ = try await self.post("reply", reply)
                        }
                    }
                } catch {
                    guard !Task.isCancelled, generation == self.epoch else { return }
                    self.connecting = false
                    self.online = false
                    self.issue = error is DispatchFailure ? error.localizedDescription : "暂时连不上中继，正在自动重试。"
                    hello = true
                    attempts += 1
                    try? await Task.sleep(nanoseconds: UInt64(min(12, attempts * 2)) * 1_000_000_000)
                }
            }
        }
    }
    private func listen(_ generation: Int) {
        guard let endpoint = PhoneEndpoint(address), let port = endpoint.port.flatMap(NWEndpoint.Port.init(rawValue:))
        else {
            connecting = false
            issue = "请填写局域网地址和端口。"
            return
        }
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            if endpoint.host == "127.0.0.1" || endpoint.host == "::1" {
                parameters.requiredInterfaceType = .loopback
            }
            let server = try NWListener(using: parameters, on: port)
            listener = server
            server.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.epoch == generation else { return }
                    switch state {
                    case .ready: self.online = true; self.connecting = false; self.issue = ""
                    case .waiting:
                        self.online = false
                        self.connecting = true
                        self.issue = "等待本机网络可用。"
                    case .failed:
                        self.stop()
                        self.issue = "无法监听端口 \(port.rawValue)，请检查本地网络权限或更换端口。"
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] peer in
                Task { @MainActor in
                    guard let self, self.epoch == generation else { peer.cancel(); return }
                    await self.respond(to: peer, generation: generation)
                }
            }
            server.start(queue: PhoneWire.queue)
        } catch {
            connecting = false
            issue = "无法启动局域网连接，请检查本地网络权限或更换端口。"
        }
    }

    private func respond(to peer: NWConnection, generation: Int) async {
        let id = ObjectIdentifier(peer)
        peers[id] = peer
        let timeout = PhoneWire.start(peer)
        defer { timeout.cancel(); peer.cancel(); peers[id] = nil }
        do {
            let bytes = try await PhoneWire.receive(over: peer, limit: PhoneWire.requestLimit)
            guard generation == epoch,
                let envelope = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                var reply = await process(envelope), generation == epoch
            else { return }
            // Only a relay needs the routing table. Never return other phone IDs to this peer.
            reply.removeValue(forKey: "channels")
            try await PhoneWire.send(JSONSerialization.data(withJSONObject: reply), over: peer)
        } catch {
            // A stale or disconnected peer has no bearing on other paired devices.
        }
    }

    private func post(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        guard let config, !direct, let destination = URL(string: config.address + "/link/" + path) else {
            throw DispatchFailure("中继地址错误。")
        }
        var request = URLRequest(url: destination, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 38)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer " + config.secret, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await http.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 401 { throw DispatchFailure("中继未识别这台 Mac，请检查主机密钥摘要。") }
        if status == 410 && path == "reply" { return [:] }
        guard status == 200, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DispatchFailure("中继未响应，正在重连。")
        }
        return object
    }
    static func failureReply(_ error: Error, fallback: String) -> (status: Int, body: [String: Any]) {
        if let pending = error as? PendingDispatch {
            // Earlier iPhones interpret any status >= 400 with a string "error"
            // as definitive, dropping retries. A separate notice retains their outbox.
            return (503, ["message": pending.localizedDescription, "retryable": true])
        }
        // These errors are authored for the picker. Never expose underlying file paths.
        if let issue = error as? PromptCatalog.Issue { return (400, ["error": issue.localizedDescription]) }
        return (400, ["error": (error as? DispatchFailure)?.localizedDescription ?? fallback])
    }

    /// Run only authenticated operations on known projects. The only fields
    /// the relay may provide outside the envelope are the channel and request id.
    func process(_ envelope: [String: Any], separateDiff: Bool = false) async -> [String: Any]? {
        guard enabled, let ws = workspace,
            let id = envelope["id"] as? String, isJobID(id),
            let channel = envelope["channel"] as? String,
            let packet = envelope["packet"] as? String, !used.contains(id)
        else { return nil }
        let pairing = !pairCode.isEmpty && PhoneBox.channel(pairCode) == channel
        guard let secret = pairing ? pairCode : devices.first(where: { $0.id == channel })?.key,
            let call = try? PhoneBox.open(packet, secret: secret, id: id),
            let method = call["method"] as? String, let path = call["path"] as? String,
            let body = call["body"] as? [String: Any]
        else { return nil }
        used.insert(id)
        if method == "GET" {
            readIDs.append(id)
            if readIDs.count > 1024 {
                used.subtract(readIDs.prefix(512))
                readIDs.removeFirst(512)
            }
        }
        // Read large diffs independently so other phones and stop actions do not
        // wait behind the engine. A stale reply must never alter live channels.
        if separateDiff, !pairing, method == "GET", URLComponents(string: path)?.path == "/diff" {
            let generation = epoch
            Task { [weak self] in
                guard let self, generation == self.epoch, self.devices.contains(where: { $0.id == channel }) else {
                    return
                }
                let message: [String: Any]
                do {
                    let value = try await ws.mobile(method: method, path: path, body: body, device: channel)
                    message = ["status": 200, "body": value]
                } catch {
                    let failure = Self.failureReply(error, fallback: "无法加载差异。")
                    message = ["status": failure.status, "body": failure.body]
                }
                guard generation == self.epoch, self.devices.contains(where: { $0.id == channel }),
                    let data = try? PhoneBox.seal(message, secret: secret, id: id)
                else { return }
                _ = try? await self.post("reply", ["id": id, "channel": channel, "packet": data])
            }
            return nil
        }
        var code = 200
        let result: [String: Any]
        do {
            if pairing {
                guard path == "/pair", method == "POST", body["code"] as? String == pairCode, var next = config else {
                    throw DispatchFailure("请扫描最新二维码。")
                }
                let name = String(((body["name"] as? String) ?? "手机").trimmed.prefix(64))
                let phone = PairedPhone(
                    name: name.isEmpty ? "手机" : name, key: PhoneBox.random(), added: Date.now.timeIntervalSince1970)
                next.devices.append(phone)
                guard persist(next) else { throw DispatchFailure(issue) }
                pairCode = ""
                lastSeen[phone.id] = Date()
                result = ["token": phone.key]
            } else if path == "/revoke", method == "POST", var next = config {
                next.devices.removeAll { $0.id == channel }
                guard persist(next) else { throw DispatchFailure(issue) }
                lastSeen[channel] = nil
                result = ["ok": true]
            } else {
                if Date().timeIntervalSince(lastSeen[channel] ?? .distantPast) > 15 { lastSeen[channel] = Date() }
                let generation = epoch
                result = try await ws.mobile(method: method, path: path, body: body, device: channel) {
                    self.epoch == generation && self.devices.contains { $0.id == channel }
                }
            }
        } catch {
            let failure = Self.failureReply(error, fallback: "无法执行这项请求。")
            code = failure.status
            result = failure.body
        }
        // The Mac can revoke a phone while a direct request awaits the engine.
        // Pairing and self-revocation intentionally retire their own channels.
        guard pairing || (method == "POST" && path == "/revoke") || devices.contains(where: { $0.id == channel }) else {
            return nil
        }
        guard let value = try? PhoneBox.seal(["status": code, "body": result], secret: secret, id: id) else {
            return nil
        }
        return ["id": id, "channel": channel, "packet": value, "channels": channels]
    }
}

@MainActor final class PendingPhoneDiff {
    // Swift String equality folds NFC/NFD. Git can track both spellings in one turn.
    static func key(_ jid: String, _ path: String) -> Data {
        Data((jid + "/" + path).utf8)
    }

    var readers: [CheckedContinuation<String?, Never>] = []
    func finish(_ text: String?) {
        let pending = readers
        readers.removeAll()
        for reader in pending { reader.resume(returning: text) }
    }
}

/// Both clients resolve the same project, personal resources and built-in defaults.
@MainActor enum HostPromptCatalog {
    private static let home = ProcessInfo.processInfo.environment["MINICODE_HOME"]?.isEmpty == false
        ? Identity.root : FileManager.default.homeDirectoryForCurrentUser
    private static let bundled = Bundle.main.url(forResource: "PromptDefaults", withExtension: nil)

    static func catalog(project: URL?) -> PromptCatalog {
        PromptCatalog(project: project?.path == Identity.chat.path ? nil : project, home: home,
                      quickActions: Identity.root.appendingPathComponent("QuickActions.json"), bundled: bundled)
    }
}

private func phoneValue<Value: Encodable>(_ value: Value?) -> Any? {
    guard let value, let data = try? JSONEncoder().encode(value) else { return nil }
    return try? JSONSerialization.jsonObject(with: data)
}

private func isJobID(_ s: String) -> Bool {
    s.utf8.count == 32 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

/// The inner JSON and the sealed envelope both use base64. Four MiB of
/// image bytes leave room for the prompt in the existing eight MiB envelope.
private enum PhoneImages {
    static let maxBytes = 4 * 1024 * 1024

    // Keep large JSON serialization, image processing and file writes off the UI actor.
    static func signature(_ body: [String: Any]) async throws -> String {
        guard JSONSerialization.isValidJSONObject(body),
            let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
        else { throw DispatchFailure("请检查图片和任务内容。") }
        return PhoneBox.encode(Data(SHA256.hash(data: data)))
    }

    static func discard(_ attachments: [Attachment]) {
        for image in attachments { try? FileManager.default.removeItem(at: image.url) }
    }

    static func stage(_ rows: [[String: Any]]) async throws -> [Attachment] {
        var attachments = [Attachment]()
        var remaining = maxBytes
        let tooLarge = DispatchFailure("图片合计超过 4 MiB，请压缩或分开发送。")
        do {
            for (index, row) in rows.enumerated() {
                let invalid = DispatchFailure("无法读取第 \(index + 1) 张图片，请重新选择 PNG 或 JPEG 图片。")
                guard let text = row["data"] as? String, !text.isEmpty else { throw invalid }
                guard text.utf8.count <= ((remaining + 2) / 3) * 4 else { throw tooLarge }
                guard let raw = Data(base64Encoded: text) ?? PhoneBox.decode(text) else { throw invalid }
                guard raw.count <= remaining else { throw tooLarge }
                remaining -= raw.count
                guard raw.starts(with: [0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10])
                    || raw.starts(with: [0xff, 0xd8, 0xff]),
                    let image = try? ImagePayload.prepare(raw)
                else { throw invalid }
                // Never use a phone-supplied path, ID or extension for storage.
                let label = ((row["name"] as? String ?? "") as NSString).lastPathComponent.trimmed
                let name = label.isEmpty ? "手机图片 \(index + 1)" : label
                let dest = Identity.media.appendingPathComponent(Identity.new() + "." + image.ext)
                do { try image.data.write(to: dest, options: .atomic) }
                catch { throw DispatchFailure("Mac 无法保存图片，请检查可用空间后重试。") }
                attachments.append(Attachment(kind: "image", name: name, path: dest.path))
            }
            return attachments
        } catch {
            discard(attachments)
            throw error
        }
    }
}

private extension Turn {
    var unconfirmedPhoneMerge: Bool {
        guard phase == "done", !files.isEmpty, ["applied", "reverted", "unchanged"].contains(merge)
        else { return false }
        if !mergeError.isEmpty || !conflicts.isEmpty { return true }
        return merge == "applied" ? written.isEmpty : !written.isEmpty
    }
}

extension CandidateCheck {
    var phoneValue: [String: Any] {
        var row: [String: Any] = [
            "id": id, "state": state, "command": command, "source": source, "host": host,
            "output": String(output.suffix(2800)), "started": started, "ended": ended,
        ]
        if let exitCode { row["exitCode"] = exitCode }
        row["workflowID"] = workflowID
        row["workflowName"] = workflowName
        return row
    }
}

// Keep row positions and the first group ID. Retaining [Turn] would copy a long conversation
// on every streaming write. Workspace invalidates the prefix even for an edit to
// an earlier turn that preserves the number, IDs and order of all rows.
fileprivate struct PhoneHistoryIndex {
    struct Slots {
        var approval, reply, review, goal: Int?
        var group: String?
        var questions = [Int]()

        mutating func include(_ turn: Turn, at slot: Int) {
            let needsReply = turn.needsReply
            let needsApproval = turn.pendingApproval != nil
            if needsApproval && approval == nil { approval = slot }
            if needsApproval || needsReply { questions.append(slot) }
            if needsReply && reply == nil { reply = slot }
            if InboxIndex.needsMergeAttention(turn) { review = slot }
            if turn.goal != nil { goal = slot }
            if group == nil, let id = turn.groupID, !id.isEmpty { group = id }
        }
    }

    let revision: UInt64
    let details: Bool?
    let prefix: String?
    let earlier, all: Slots
}

@MainActor extension Workspace {
    private func phoneSlots(_ id: String, pid: String, details: Bool? = nil) -> PhoneHistoryIndex.Slots {
        guard let rows = turns[id], !rows.isEmpty else { return .init() }
        let previous = phone.historyIndexes[id]
        let revision = historyRevision(id)
        if let previous, previous.revision == revision, details == nil || previous.details == details {
            return previous.all
        }
        // A list poll can arrive between two detail polls. Use the last detail
        // mode so the list never rotates the phone's cursor on its own.
        let mode: Bool? = details ?? previous?.details ?? (hasRunningTurn(in: id) ? true : nil)
        let prefix = rows.count > 1 ? mode.flatMap { phoneTurnsTags(id, pid: pid, details: $0).prefix } : nil
        var earlier = PhoneHistoryIndex.Slots()
        if let previous, previous.revision == revision || (prefix != nil && previous.prefix == prefix) {
            earlier = previous.earlier
        } else {
            for i in rows.indices.dropLast() { earlier.include(rows[i], at: i) }
        }
        var all = earlier
        all.include(rows[rows.count - 1], at: rows.count - 1)
        if let revision {
            phone.historyIndexes[id] = PhoneHistoryIndex(
                revision: revision, details: mode, prefix: prefix, earlier: earlier, all: all)
        }
        return all
    }

    func phoneTurnStatus(_ turn: Turn) -> String {
        if turn.pendingApproval != nil { return "等待你批准" }
        if turn.needsReply { return "等我回答" }
        if turn.interrupted == true || turn.goal != nil { return turn.title }
        if turn.runningCheck != nil { return "正在验收候选方案" }
        if turn.phase == "done", turn.groupID?.isEmpty == false, turn.files.isEmpty {
            if turn.responseJID?.isEmpty == false { return "已答复" }
            // A partial brief can lead to a question, an empty reply, or an
            // actual summary. Its missing input count alone proves none of them.
            let delivered = turn.teamHasResult
            if let notice = turn.teamNotice {
                return (delivered ? "已汇总" : "已结束 · 未交付") + " · 当时" + notice
            }
            if !delivered { return "已结束 · 未交付" }
        }
        switch localOps[turn.id] {
        case "apply": return "正在合并"
        case "undo": return "正在撤回"
        default: break
        }
        if turn.unconfirmedPhoneMerge { return "文件结果待核对" }
        if InboxIndex.reviewAlreadyMatched(turn) { return "本机已有相同内容" }
        return turn.phase == "done" && !turn.files.isEmpty ? turn.mergeTitle : turn.title
    }

    func phoneGroup(_ sid: String, requests: [Submission]) -> String {
        if latestGroupIDs[sid] != nil {
            if let index = phone.historyIndexes[sid], index.revision == historyRevision(sid),
               let group = index.all.group { return group }
            if let group = turns[sid]?.first(where: { !($0.groupID ?? "").isEmpty })?.groupID { return group }
        }
        return requests.first(where: { $0.sid == sid && !($0.groupID ?? "").isEmpty })?.groupID ?? ""
    }

    private func phoneProjectID(_ pid: String) -> String {
        project(pid)?.path == Identity.chat.path ? "scratch" : pid
    }

    private func phoneQuestion(_ question: InboxQuestion) -> [String: Any] {
        var item = question
        item.pid = phoneProjectID(item.pid)
        if item.pid == "scratch" { item.project = "自由对话" }
        return item.phoneValue
    }

    /// A new Mac branch may receive its first message from the phone. Carry only
    /// the registered anchor, never the rest of the Mac draft or an ordinary citation.
    private func phoneBranchAnchor(_ session: Conversation) -> SessionReference? {
        guard turns[session.id]?.isEmpty != false,
              let refs = session.draft.sessionRefs, !refs.isEmpty,
              !library.pending.contains(where: { $0.sid == session.id }) else { return nil }
        return refs.first { ref in
            guard ref.source == .session, let jid = ref.jid, ref.sid != session.id,
                  let parent = conversation(ref.sid), parent.pid == session.pid,
                  parent.branchSessionIDs?[jid]?.contains(session.id) == true else { return false }
            return true
        }
    }

    private func phoneSession(
        _ s: Conversation, pid: String, slots: PhoneHistoryIndex.Slots, requests: [Submission]
    ) -> [String: Any] {
        let items = turns[s.id] ?? []
        let submitted = requests.first { $0.rejection == nil }
        let rejected = requests.first { $0.rejection != nil }
        let approval = slots.approval.map { items[$0] }
        let busy = approval ?? runningTurn(in: s.id)
        let local = localOps.keys.contains { indexedTurn($0, in: s.id) != nil }
            ? items.last { localOps[$0.id] != nil } : nil
        let activeID = busy?.id ?? submitted?.id ?? local?.id
        let status: String
        if let busy { status = phoneTurnStatus(busy) }
        else if submitted != nil { status = "正在提交" }
        else if let local { status = phoneTurnStatus(local) }
        else if rejected != nil { status = "未发出" }
        else { status = items.last.map(phoneTurnStatus) ?? "新对话" }
        let attention: (id: String, reason: String)?
        if let approval { attention = (approval.id, status) }
        else if let rejected { attention = (rejected.id, "未发出") }
        else if local != nil {
            // A merge can hide the newest review and expose an earlier one.
            attention = InboxIndex.attention(in: items, localOps: localOps)
        } else {
            // Preserve inbox priority without rescanning a long history. Only
            // the actual latest turn can supply an error.
            var candidates = [Turn]()
            if let i = slots.reply { candidates.append(items[i]) }
            if let i = slots.review { candidates.append(items[i]) }
            if let last = items.last, last.phase == "error" { candidates.append(last) }
            attention = candidates.isEmpty ? nil : InboxIndex.attention(in: candidates, localOps: localOps)
        }
        let selected = s.options
        var result = phoneTarget(selected)
        result["id"] = s.id
        result["pid"] = pid
        if items.isEmpty, s.label.isEmpty, let anchor = phoneBranchAnchor(s) {
            result["title"] = "分支 · " + (conversation(anchor.sid)?.title ?? anchor.title)
        } else { result["title"] = s.title }
        result["updated"] = s.updated
        result["status"] = status
        result["activeID"] = activeID ?? ""
        // A pending review or an active local operation can belong to an older turn.
        // Expose the actual tail separately so polling the list never marks it read.
        if let last = items.last {
            result["lastTurnID"] = last.id
            result["lastPhase"] = last.phase
        }
        result["running"] = activeID != nil
        result["unread"] = s.unread
        result["attentionReason"] = attention?.reason ?? ""
        result["attentionID"] = attention?.id ?? ""
        result["groupID"] = slots.group ?? requests.first { !($0.groupID ?? "").isEmpty }?.groupID ?? ""
        result["imported"] = s.imported != nil
        result["goal"] = phoneValue(slots.goal.flatMap { items[$0].goal })
        return result
    }
    private func phoneTarget(_ o: Options) -> [String: Any] {
        var target: [String: Any] = [
            "provider": o.agent, "botID": o.botID ?? "", "model": o.model, "effort": o.effort, "mode": o.mode.rawValue,
            "auto": o.auto,
        ]
        if o.agent == "codex" {
            target["codexFast"] = o.codexFast ?? false
            if o.accountID != nil || activeProfiles.count > 1 { target["codexAccount"] = o.accountID ?? "default" }
        }
        return target
    }
    // The phone chooses a versioned preset. Keep roles, Bot memory and provider
    // settings on the Mac, and resolve the same member order again at dispatch.
    private func phoneTeams() -> [(team: TeamPreset, revision: String, item: [String: Any])] {
        struct Version: Encodable {
            let team: TeamPreset
            let jobs: [Submission]
            let resolvedModels: [String: String]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let project = Project(id: "", path: "")
        return (teamPresets + suggestedTeams).compactMap { saved in
            let members = restoreMembers(saved)
            let flow = saved.strategy
            if flow == .competition && (saved.verificationCommand ?? "").trimmed.isEmpty { return nil }
            guard members.count == saved.members.count, members.count >= flow.minimumCount else { return nil }
            var team = saved
            team.members = members
            // Use dispatch's own resolution of role, effort, access and consultation.
            // Omit generated identity but remember what aliases and defaults resolve to.
            var resolved = [String: String]()
            let jobs = members.map { member -> Submission in
                var job = submission(
                    sid: "", project: project, content: Draft(), options: member.options, assignment: member.assignment)
                job.jid = ""
                if job.agent == "claude" {
                    resolved["claude/" + job.model] = catalog.choice(job.model)?.id
                } else if job.model.isEmpty {
                    resolved[job.agent] = info(job.agent).defaultModel
                }
                if job.consultModel == "" { resolved["codex"] = info("codex").defaultModel }
                return job
            }
            let version = Version(team: team, jobs: jobs, resolvedModels: resolved)
            guard let data = try? encoder.encode(version) else { return nil }
            let revision = PhoneBox.encode(Data(SHA256.hash(data: data)))
            let names = members.map { bot($0.options)?.name ?? AgentInfo.short($0.options.agent) }
            let labels = members.enumerated().map { index, member -> String in
                let option = member.options
                var parts = [names[index], modelName(option), option.mode.title]
                if let stage = flow.stage(at: index, count: members.count) { parts.insert(stage, at: 0) }
                if option.mode != .ask { parts.append(option.auto ? "自动合并" : "手动合并") }
                if !member.assignment.trimmed.isEmpty { parts.append(member.assignment.trimmed) }
                return parts.joined(separator: " · ")
            }
            let line: String
            switch flow {
            case .competition: line = names.joined(separator: "、") + " · 同起点，独立验收"
            case .parallel: line = names.joined(separator: "、")
            case .relay: line = names.joined(separator: " → ")
            case .synthesis: line = names.dropLast().joined(separator: "、") + " → " + names[members.count - 1]
            case .review:
                line = names[0] + " → " + names.dropFirst().dropLast().joined(separator: "、")
                    + " → " + names[members.count - 1]
            }
            var item: [String: Any] = [
                "id": team.id, "name": team.name, "revision": revision,
                "flow": flow.rawValue, "summary": flow.title + " · " + line, "members": labels,
            ]
            if flow == .competition { item["verificationCommand"] = team.verificationCommand }
            return (team, revision, item)
        }
    }

    private func phoneStatus(knownProviders: String) -> [String: Any] {
        let chatPath = Identity.chat.path
        let projects = recentProjects.filter { $0.path != chatPath }.map { ["id": $0.id, "name": $0.name] }
        let pending = Dictionary(grouping: library.pending, by: \.sid)
        let conversations = ordered
        let scratch = Set(library.projects.lazy.filter { $0.path == chatPath }.map(\.id))
        var questions = [Turn]()
        var activeSessions = Set<String>()
        let sessions = conversations.map { row in
            let pid = scratch.contains(row.pid) ? "scratch" : row.pid
            let slots = phoneSlots(row.id, pid: pid)
            if activeSessions.insert(row.id).inserted, !slots.questions.isEmpty, let items = turns[row.id] {
                for i in slots.questions { questions.append(items[i]) }
            }
            return phoneSession(row, pid: pid, slots: slots, requests: pending[row.id] ?? [])
        }
        for id in phone.historyIndexes.keys where !activeSessions.contains(id) {
            phone.historyIndexes[id] = nil
        }
        // Match the desktop inbox's approval-first order, then time and ID.
        let cards = questions.sorted {
            if ($0.pendingApproval != nil) != ($1.pendingApproval != nil) { return $0.pendingApproval != nil }
            return ($0.started, $0.id) < ($1.started, $1.id)
        }.flatMap { turn in turn.inboxQuestions(pid: conversation(turn.sid)?.pid ?? "") }
        let roster = enabledBots.map { bot -> [String: Any] in
            var obj = phoneTarget(bot.options)
            obj["name"] = bot.name
            obj["id"] = bot.id
            return obj
        }
        let available = agents
        let tag = phoneProvidersTag(available)
        let providers: [[String: Any]] = knownProviders == tag ? [] : available.map { agent -> [String: Any] in
            let models = memberModels(for: agent).map { model -> [String: Any] in
                    var row: [String: Any] = ["id": model.id, "title": model.title, "efforts": model.efforts]
                    if agent.id == "codex" { row["supportsFast"] = model.supportsFast }
                    return row
            }
            let capabilities = AgentCapabilities.lookup(agent.id)
            // Diagnostics can contain a local path, SSH alias or API origin.
            // Publish only the labels needed for choosing a provider on the phone.
            let status = agent.available ? (capabilities.userAPI ? "发送时连接" : "已连接")
                : agent.message.contains("登录") ? "请在 Mac 检查登录状态。" : "请在 Mac 检查连接设置。"
            let version = agent.version.range(of: #"^[0-9]+(?:\.[0-9]+){0,3}$"#, options: .regularExpression) != nil
                ? agent.version : ""
                var row: [String: Any] = [
                "images": capabilities.images, "modes": capabilities.modes,
                "steering": capabilities.steering, "mcp": capabilities.mcp,
                "resume": capabilities.resume, "quota": capabilities.quota,
                "id": agent.id, "title": agent.title, "available": agent.available, "message": status,
                "host": agent.host == "本机" ? "Mac" : agent.host,
                "version": version, "models": models, "defaultModel": agent.defaultModel ?? "",
            ]
                if agent.id == "codex" {
                    row["supportsCodexFast"] = true
                    if activeProfiles.count > 1 {
                        row["accounts"] = activeProfiles.map { ["id": $0.id, "title": $0.title] }
                        row["defaultAccount"] = library.defaultCodexAccount ?? "default"
                    }
                }
                return row
        }
        return [
            "projects": projects, "sessions": sessions, "providers": providers, "bots": roster,
            "providersTag": tag, "providersUnchanged": knownProviders == tag, "promptTemplates": true,
            "imageSend": true, "imageMaxBytes": PhoneImages.maxBytes, "receiptLookup": true,
            "teamPresets": phoneTeams().map(\.item), "orchestration": true, "liny2": true,
            "questions": cards.map(phoneQuestion),
            "selected": library.selected ?? "",
            "revision": Int(Date().timeIntervalSince1970 * 1000),
        ]
    }
    private func phoneTurn(_ t: Turn, details: Bool, active: Turn?, preview: Bool = false) -> [String: Any] {
        let activity = t.blocks.last(where: { $0.kind == "tool" && $0.state == "busy" })
        let ordered = details && t.blocks.contains { ["steer", "subagent", "consult"].contains($0.kind) }
        // The common streaming case is one long text block. Reuse its backing
        // string instead of filtering, mapping and joining the same bytes.
        let answer: String
        if ordered { answer = "" }
        else if t.blocks.count == 1, let step = t.blocks.first { answer = step.kind == "text" ? step.body : "" }
        else { answer = t.answer }
        var data: [String: Any] = [
            "id": t.id, "prompt": t.prompt, "answer": answer, "provider": t.agent, "botName": t.botName ?? "",
            "model": t.shortModel, "status": phoneTurnStatus(t), "running": !t.done,
            "phase": t.phase, "localOp": localOps[t.id] ?? "",
            "canCancel": t.canCancel, "canApply": t.canApply && localOps[t.id] == nil,
            "canUndo": t.canUndo && localOps[t.id] == nil,
            "error": t.error.isEmpty ? t.mergeError : t.error, "activity": activity?.label ?? "",
            "groupID": t.groupID ?? "", "assignment": t.assignment ?? "",
        ]
        data["files"] = t.files.map { f -> [String: Any] in ["path": f.path, "plus": f.plus, "minus": f.minus] }
        if !preview, !t.files.isEmpty {
            // The session may have switched providers. shortModel is a display label, not a sendable ID.
            var target: [String: Any] = [
                "provider": t.agent, "model": t.model, "effort": t.effort,
                "mode": t.mode.rawValue, "botID": t.botID ?? "",
            ]
            if !(t.botID ?? "").isEmpty { target["auto"] = t.auto }
            else if t.agent == "codex" {
                target["codexFast"] = t.codexFast ?? false
                if let id = t.codexAccount { target["codexAccount"] = id }
            }
            data["reviewTarget"] = target
        }
        // Only the engine's settled batch journal knows which paths were written.
        // In particular a matched path did not become ours to undo.
        if !preview, !t.files.isEmpty, t.phase == "done", localOps[t.id] == nil {
            if !t.unconfirmedPhoneMerge {
                data["merge"] = t.merge
                data["written"] = t.written
            }
            data["conflicts"] = t.conflicts
            data["pendingPaths"] = t.pendingPaths
            data["mergeError"] = t.mergeError
        }
        let imageCount = t.attachments.filter(\.isImage).count
        if imageCount > 0 { data["imageCount"] = imageCount }
        data["verification"] = t.verifications?.last?.phoneValue
        data["teamFlow"] = t.teamFlow?.rawValue
        data["goal"] = phoneValue(t.goal)
        data["interrupted"] = t.interrupted
        data["teamwork"] = t.teamwork
        if let proposal = t.actionableProposal {
            data["teamProposal"] = [
                "writePlan": proposal.isPool ? "" : proposal.writePlan(repository: t.project, readOnly: t.mode == .ask),
                "scopePlan": proposal.members.map { member -> [String: Any] in
                    let ids = Set(member.dependencies ?? [])
                    return ["writeScopes": member.writeScopes ?? [],
                            "readOnly": member.readOnly || t.mode == .ask,
                            "dependencies": proposal.members.indices.filter { ids.contains(proposal.members[$0].id) }]
                },
                "members": proposal.members.map { ["provider": $0.provider, "enabled": isEnabled($0.provider)] as [String: Any] }
            ]
        }
        if t.needsReply || t.pendingApproval != nil {
            let pid = conversation(t.sid)?.pid ?? ""
            data["questions"] = t.inboxQuestions(pid: pid).map(phoneQuestion)
        }
        guard details else { return data }
        data["sessionRefs"] = phoneValue(t.sessionRefs)
        data["crewMessages"] = phoneValue(t.crewMessages)
        // Send the visible conversation in display order, without raw command
        // output, attachment paths, private instructions or reasoning blocks.
        if ordered {
            data["steps"] = t.blocks.compactMap { step -> [String: Any]? in
                guard ["text", "steer", "subagent", "consult"].contains(step.kind) else { return nil }
                var row: [String: Any] = ["id": step.id, "kind": step.kind, "body": step.body]
                if step.kind != "text" {
                    row["name"] = step.name
                    row["provider"] = step.kind == "consult" ? "codex" : step.provider
                    row["state"] = step.state
                    row["detail"] = step.detail
                    // The member is already in hand. Searching the full block
                    // list again for each member makes a large team quadratic.
                    row["canStop"] = step.kind == "subagent" && step.state == "busy" && t.phase == "run" && t.canCancel
                    if step.kind == "subagent" {
                        row["memberID"] = step.memberID ?? step.id
                        row["followUpJID"] = step.followUpJID
                        row["mergeState"] = step.mergeState
                        row["mergeDetail"] = step.mergeDetail
                        row["crewStatus"] = step.crewStatus
                        row["scopeWarning"] = step.scopeWarning
                        row["checkID"] = step.checkID
                        row["checkState"] = step.checkState
                        row["checkDetail"] = step.checkDetail
                        row["changedPaths"] = step.changedPaths
                        row["dependencies"] = step.dependencies
                        row["writeScopes"] = step.writeScopes
                    }
                }
                return row
            }
        }
        data["stage"] = t.teamStage
        data["recoverable"] = t.recoverable
        if isEnabled(t.agent) {
            data["promoteTo"] = t.promotion(to: active)?["steerTo"]
            if active?.id == t.id, t.acceptsSteering(from: t.agent, botID: t.botID, model: t.model) {
                data["steerTarget"] = ["provider": t.agent, "botID": t.botID ?? "", "model": t.model]
            }
        }
        if let card = t.pendingApproval, t.canCancel, !card.choices.isEmpty {
            data["approval"] = [
                "id": card.id, "title": card.title, "detail": card.detail,
                "choices": card.choices.map { ["id": $0.id, "label": $0.label] },
            ] as [String: Any]
        }
        return data
    }

    private func phoneRecipient(_ target: [String: Any], auto: Bool, continuing: Options?) throws -> Recipient {
        if let id = target["botID"] as? String, !id.isEmpty {
            guard let b = bots.first(where: { $0.id == id }) else { throw DispatchFailure("这个 Bot 已被移除。") }
            // A team can use the same Bot with a different model or a read-only role.
            let session = continuing.flatMap { $0.botID == id ? $0 : nil }
            var o = session ?? botOptions(b)
            // Older clients sent only botID or non-authoritative preset labels.
            // Current clients display a separate merge preference for each Bot.
            if let savedAuto = target["auto"] as? Bool {
                guard savedAuto == o.auto, target["provider"] as? String == o.agent,
                    target["model"] as? String == o.model, target["effort"] as? String == o.effort,
                    target["mode"] as? String == o.mode.rawValue
                else {
                    throw DispatchFailure("Bot 配置已变更，请刷新后再发送。")
                }
            } else if session == nil {
                o.auto = auto
            }
            return Recipient(options: o)
        }
        guard let key = target["provider"] as? String, AgentInfo.ids.contains(key),
            let mode = Mode(rawValue: target["mode"] as? String ?? "ask")
        else { throw DispatchFailure("请重新选择智能体。") }
        guard isEnabled(key) else { throw DispatchFailure(disabledMessage(key)) }
        let model = target["model"] as? String ?? ""
        if !model.isEmpty && !info(key).models.contains(where: { $0.id == model })
            && !(key == "claude" && model == library.customModel.trimmed)
        {
            throw DispatchFailure("此模型不在当前列表里，请重新选择。")
        }
        var o = Options(mode: mode, model: model, effort: target["effort"] as? String ?? "", auto: auto, provider: key)
        if key == "codex" {
            if let value = target["codexAccount"] {
                guard let id = value as? String, activeProfiles.contains(where: { $0.id == id })
                else { throw DispatchFailure("账号已停用，请刷新后重新选择。") }
                o.codexAccount = id == "default" ? nil : id
            } else {
                o.codexAccount = continuing == nil ? library.defaultCodexAccount : continuing?.codexAccount
            }
        }
        if key == "codex", let value = target["codexFast"] {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                throw DispatchFailure("请重新选择 ChatGPT 的响应速度。")
            }
            o.codexFast = flag.boolValue
        }
        return Recipient(options: o)
    }

    private func phoneMember(_ row: [String: Any], recipient: Recipient) throws -> Recipient {
        var member = recipient
        for key in ["memberID", "followUpJID"] where row[key] != nil {
            guard let value = row[key] as? String, isJobID(value) else {
                throw DispatchFailure("请检查协作成员编号。")
            }
            if key == "memberID" { member.slotID = value } else { member.followUpJID = value }
        }
        if let list = row["dependencies"] {
            guard let ids = list as? [String], ids.allSatisfy(isJobID) else {
                throw DispatchFailure("请检查成员依赖。")
            }
            member.dependencies = ids
        }
        if let list = row["writeScopes"] {
            guard let paths = list as? [String] else { throw DispatchFailure("请检查文件范围。") }
            member.writeScopes = paths
        }
        return member
    }

    private func phoneSend(
        _ body: [String: Any], device: String, advanced: Bool, work: Bool, withImages: Bool,
        isCurrent: () -> Bool
    ) async throws -> [String: Any] {
        guard let id = body["requestID"] as? String, isJobID(id),
            let pid = body["pid"] as? String, let prompt = body["prompt"] as? String,
            let targets = body["targets"] as? [[String: Any]]
        else { throw DispatchFailure("请检查项目和任务内容。") }
        let recordKey = device + "/" + id
        guard body["attachments"] == nil, withImages || body["images"] == nil else {
            throw DispatchFailure("图片需要通过图文发送，请更新手机端后重试。")
        }
        let signature = withImages ? try await PhoneImages.signature(body) : nil
        func previous() throws -> [String: Any]? {
            guard let receipt = library.mobileReceipts?[recordKey] else { return nil }
            guard receipt.imageSignature == signature else { throw DispatchFailure("原请求内容已变，请重新发送。") }
            return ["sids": receipt.sids, "jids": receipt.jids]
        }
        if let receipt = try previous() { return receipt }
        let sid = (body["sid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let invalid = DispatchFailure("请检查分工、协作成员和引导目标。")
        let hasRoles = targets.contains { $0["assignment"] != nil }
        func hasMemberMetadata(_ item: [String: Any]) -> Bool {
            ["memberID", "followUpJID", "dependencies", "writeScopes"].contains { item[$0] != nil }
        }
        let guests = body["collaborators"] as? [[String: Any]] ?? []
        // A retry may arrive before the phone's first catalog poll. Resolve saved
        // receipts above, and leave ordinary sends available during cold replay.
        if !ready && !phone.hasReplayedHistory, sid != nil,
           body["steerTo"] != nil || guests.contains(where: { $0["followUpJID"] != nil })
           || targets.contains(where: { !(($0["botID"] as? String) ?? "").isEmpty }) {
            throw PendingDispatch.restoring
        }
        guard !targets.contains(where: hasMemberMetadata),
            work || !guests.contains(where: hasMemberMetadata) else { throw invalid }
        let hasOptions = ["teamFlow", "collaborators", "steerTo"].filter { body[$0] != nil }
        var draft = Draft(text: prompt)
        var accepted = false
        defer { if !accepted { PhoneImages.discard(draft.attachments) } }
        if withImages {
            guard targets.count == 1, let target = targets.first, !hasRoles, hasOptions.isEmpty,
                body["teamPreset"] == nil, body["goalCommand"] == nil, body["sessionRefs"] == nil,
                body["sid"] is String, let provider = target["provider"] as? String, !provider.isEmpty
            else { throw DispatchFailure("图文请发给一位支持图片的智能体，使用普通发送或排队。") }
            guard AgentCapabilities.lookup(provider).images else {
                throw DispatchFailure("这个智能体不支持图片，请切换到支持图片的智能体。")
            }
            if let bot = target["botID"] as? String, !bot.isEmpty, !(target["auto"] is Bool) {
                throw DispatchFailure("请刷新 Bot 配置后再发送图片。")
            }
            guard let images = body["images"] as? [[String: Any]], !images.isEmpty else {
                throw DispatchFailure("没有收到图片，请重新选择后发送。")
            }
            draft.attachments = try await PhoneImages.stage(images)
            // A concurrent retry may have committed while ImageIO was running.
            // From this point through dispatch, resolve current targets synchronously.
            guard isCurrent(), !closing else { throw DispatchFailure("手机连接已变更，请重新连接。") }
            if let receipt = try previous() { return receipt }
        }
        if work {
            guard targets.count == 1, !hasRoles, body["teamPreset"] == nil,
                body["teamFlow"] == nil, body["steerTo"] == nil else { throw invalid }
            if let command = body["goalCommand"] {
                guard let value = command as? String, !value.trimmed.isEmpty else { throw invalid }
                draft.goalCommand = value
            }
            if let items = body["sessionRefs"] {
                guard JSONSerialization.isValidJSONObject(items),
                    let data = try? JSONSerialization.data(withJSONObject: items),
                    let refs = try? JSONDecoder().decode([SessionReference].self, from: data),
                    !refs.isEmpty, refs.allSatisfy({ ref in
                        ref.source != nil && library.sessions.contains { $0.id == ref.sid && !$0.archived }
                    })
                else { throw DispatchFailure("引用来源已不可用，请重新选择。") }
                draft.sessionRefs = refs
            }
        } else {
            guard body["goalCommand"] == nil, body["sessionRefs"] == nil,
                advanced == !hasOptions.isEmpty, hasOptions.count <= 1,
                !hasRoles || body["teamFlow"] != nil, !advanced || body["teamPreset"] == nil
            else { throw invalid }
        }
        let members: [Recipient]
        let flow: TeamFlow
        var verificationCommand: String?
        var collaborators = [Recipient]()
        var steerTo: String?
        if let requested = body["teamPreset"] {
            guard sid == nil, targets.isEmpty, body["auto"] as? Bool == false,
                let ref = requested as? [String: String], ref.count == 2,
                let match = phoneTeams().first(where: { $0.team.id == ref["id"] && $0.revision == ref["revision"] })
            else { throw DispatchFailure("分工模板已更改或不可用，请刷新后重新选择。") }
            members = match.team.members
            flow = match.team.strategy
            verificationCommand = match.team.verificationCommand
        } else {
            let continuing = sid.flatMap { id -> Options? in
                return library.sessions.first { $0.id == id }?.options
            }
            let auto = body["auto"] as? Bool ?? library.defaults.auto
            func recipient(_ row: [String: Any]) throws -> Recipient {
                let usesBot = !(row["botID"] as? String ?? "").isEmpty
                let useSession = !usesBot || sid.map { !phoneGroup($0, requests: library.pending).isEmpty } == true
                var member = try phoneRecipient(row, auto: auto, continuing: useSession ? continuing : nil)
                if let raw = row["assignment"] {
                    guard let text = raw as? String else { throw invalid }
                    member.assignment = text.trimmed
                }
                return member
            }
            if let raw = body["teamFlow"] {
                guard sid == nil, targets.count >= 2, let name = raw as? String,
                    let choice = TeamFlow(rawValue: name) else { throw invalid }
                flow = choice
            } else {
                flow = .parallel
            }
            if let raw = body["collaborators"] {
                guard targets.count == 1, let guests = raw as? [[String: Any]], !guests.isEmpty else { throw invalid }
                collaborators = try guests.map { item in
                    var choice = item
                    if work, let origin = item["followUpJID"] as? String {
                        guard let sid, let step = turns[sid]?.lazy.flatMap(\.blocks).first(where: {
                            $0.kind == "subagent" && $0.id == origin
                        }), step.provider == item["provider"] as? String,
                            item["memberID"] == nil || (step.memberID ?? step.id) == item["memberID"] as? String
                        else { throw invalid }
                        // The engine recovers the exact original model, even if the provider
                        // stopped advertising it between the first answer and this follow-up.
                        choice["model"] = ""
                    }
                    let guest = try recipient(choice)
                    return work ? try phoneMember(item, recipient: guest) : guest
                }
                let ids = collaborators.compactMap(\.slotID)
                guard Set(ids).count == ids.count else { throw invalid }
            }
            if let raw = body["steerTo"] {
                guard sid != nil, targets.count == 1, let target = raw as? String, isJobID(target) else { throw invalid }
                steerTo = target
            }
            members = try targets.map(recipient)
        }
        if let sid, let session = conversation(sid), let anchor = phoneBranchAnchor(session) {
            if !ready && !phone.hasReplayedHistory { throw PendingDispatch.restoring }
            draft.sessionRefs = ([anchor] + (draft.sessionRefs ?? [])).uniqueSources
        }
        let result = try dispatch(
            content: draft, pid: pid, sid: sid, recipients: members, requestID: recordKey, flow: flow,
            verificationCommand: verificationCommand, phone: true, collaborators: collaborators, steerTo: steerTo,
            imageSignature: signature)
        accepted = true
        return ["sids": result.sids, "jids": result.jids]
    }

    private func phoneCatalog(pid: String, sid: String) throws -> PromptCatalog {
        if !sid.isEmpty {
            guard let s = conversation(sid), !s.archived, phoneProjectID(s.pid) == pid else {
                throw DispatchFailure("对话已变更，请重新选择。")
            }
        }
        if pid == "scratch" { return HostPromptCatalog.catalog(project: nil) }
        guard let p = project(pid), !p.hidden, p.path != Identity.chat.path else {
            throw DispatchFailure("项目已变更，请重新选择。")
        }
        return HostPromptCatalog.catalog(project: p.url)
    }

    func mobile(
        method: String, path: String, body: [String: Any], device: String, isCurrent: () -> Bool = { true }
    ) async throws -> [String: Any] {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), let parts = URLComponents(string: path) else {
            throw DispatchFailure("操作地址无效。")
        }
        func query(_ name: String) -> String { parts.queryItems?.first(where: { $0.name == name })?.value ?? "" }
        func visible(_ id: String) -> Conversation? {
            guard let row = conversation(id), !row.archived else { return nil }
            return row
        }
        func knownTurn(_ id: String) throws -> Turn {
            guard let t = turns.values.lazy.compactMap({ $0.first(where: { $0.id == id }) }).first,
                visible(t.sid) != nil
            else { throw DispatchFailure("找不到这项任务。") }
            return t
        }
        // The listener starts before the engine replays its first journal.
        // Returning [] would erase pending answers and mark incomplete sessions
        // as read. Pairing, revocation and the durable send outbox stay available.
        if !ready && !phone.hasReplayedHistory {
            switch (method, parts.path) {
            case ("GET", "/state"), ("GET", "/session"), ("GET", "/sources"), ("GET", "/diff"),
                ("POST", "/action"), ("POST", "/prompts"), ("POST", "/prompt"):
                throw PendingDispatch.restoring
            default: break
            }
        }
        switch (method, parts.path) {
        case ("GET", "/state"): return phoneStatus(knownProviders: query("knownProviders"))
        case ("POST", "/prompts"), ("POST", "/prompt"):
            guard let pid = body["pid"] as? String, let sid = (body["sid"] ?? "") as? String else {
                throw DispatchFailure("请重新选择项目和对话。")
            }
            let catalog = try phoneCatalog(pid: pid, sid: sid)
            let reply: [String: Any]
            if parts.path == "/prompts" {
                let items = await Task.detached { catalog.phoneItems(pid: pid) }.value
                reply = ["items": items]
            } else {
                guard let id = body["id"] as? String, let version = body["version"] as? String,
                      let args = (body["args"] ?? "") as? String else {
                    throw DispatchFailure("请重新选择模板或技能。")
                }
                let text = try await Task.detached {
                    try catalog.phoneExpansion(pid: pid, id: id, version: version, arguments: args)
                }.value
                reply = ["text": text]
            }
            guard isCurrent(), !closing, try phoneCatalog(pid: pid, sid: sid) == catalog else {
                throw DispatchFailure("连接或项目已更改，请重新选择。")
            }
            return reply
        case ("GET", "/receipt"):
            // This route must never schedule work or mark the conversation as read.
            // A missing record can also mean the original send is still in flight.
            let request = query("id")
            guard isJobID(request) else { throw DispatchFailure("请检查原发送编号。") }
            guard let record = library.mobileReceipts?[device + "/" + request] else {
                return ["found": false, "requestID": request]
            }
            return [
                "found": true, "requestID": request, "sids": record.sids, "jids": record.jids,
                "hasImages": record.imageSignature != nil,
            ]
        case ("POST", "/answer"):
            guard ready else { throw PendingDispatch.restoring }
            guard let qid = body["id"] as? String, let stamp = body["requestID"] as? String, isJobID(stamp)
            else { throw DispatchFailure("缺少原问题或请求编号。") }
            let turn = try knownTurn(body["jid"] as? String ?? "")
            try await sendAnswer(
                for: turn, id: qid, choice: body["choice"] as? String, answer: body["answer"] as? String,
                dismiss: body["dismiss"] as? Bool == true, requestID: device + "/" + stamp)
            return ["ok": true]
        case ("GET", "/session"), ("GET", "/sources"):
            guard let s = visible(query("id")) else { throw DispatchFailure("这段对话已归档或不存在。") }
            let preview = parts.path == "/sources"
            let details = preview || query("details") == "1"
            let requests = library.pending.filter { $0.sid == s.id }
            // The session, team, journal and unread state can change separately
            // from the history. Pending sends and local actions always get a full reply.
            if !preview { markRead(s.id) }
            let current = visible(s.id) ?? s
            let pid = phoneProjectID(current.pid)
            let slots = phoneSlots(s.id, pid: pid, details: preview ? nil : details)
            var result: [String: Any] = ["session": phoneSession(current, pid: pid, slots: slots, requests: requests)]
            let local = localOps.keys.contains { indexedTurn($0, in: s.id) != nil }
            let tags = !preview && requests.isEmpty && !local
                ? phoneTurnsTags(s.id, pid: pid, details: details) : nil
            let known = query("knownTurns")
            if let tags { result["turnsTag"] = tags.tag }
            if let prefix = tags?.prefix { result["prefixTag"] = prefix }
            if let tags, known == tags.tag {
                result["turnsUnchanged"] = true
            } else if let prefix = tags?.prefix, query("knownPrefix") == prefix, isJobID(known),
                      let history = turns[s.id], let last = history.last {
                result["turnCount"] = history.count
                // A prefix can only be issued when every earlier turn is done.
                let active = !last.done && last.phase != "queued" ? last : nil
                result["lastTurn"] = phoneTurn(last, details: details, active: active)
            } else {
                let active = phoneActiveTurn(s.id)
                var rows = (turns[s.id] ?? []).map { turn in
                    var row = phoneTurn(turn, details: details, active: active, preview: preview)
                    // The source chooser can cite every check by ID. Keep the ordinary
                    // conversation poll and its latest result compatible with older phones.
                    if preview {
                        if let checks = turn.verifications, checks.count > 1 {
                            row["earlierVerifications"] = checks.dropLast().reversed().map(\.phoneValue)
                        }
                        row["files"] = turn.files.filter { !$0.binary }.map { file -> [String: Any] in
                            ["path": file.path, "plus": file.plus, "minus": file.minus]
                        }
                    }
                    return row
                }
                for item in requests {
                    var data: [String: Any] = [
                        "id": item.jid, "prompt": item.prompt, "answer": "", "provider": item.agent,
                        "botName": item.botName ?? "",
                        "phase": item.rejection == nil ? "pending" : "rejected", "localOp": "",
                        "status": item.rejection == nil ? "正在提交" : "未发出", "running": item.rejection == nil,
                        "error": item.rejection ?? "",
                        "files": [], "model": item.model, "canCancel": false, "canApply": false, "canUndo": false,
                        "activity": "", "groupID": item.groupID ?? "", "assignment": item.assignment ?? "",
                    ]
                    let imageCount = item.attachments.filter(\.isImage).count
                    if imageCount > 0 { data["imageCount"] = imageCount }
                    rows.append(data)
                }
                result["turns"] = rows
                if !preview { result["turnCount"] = rows.count }
            }
            if details {
                if !preview { result["team"] = phoneTeam(for: s) }
                result["journal"] = phoneValue(journals[s.id])
            }
            return result
        case ("GET", "/diff"):
            let t = try knownTurn(query("id"))
            let file = query("path")
            guard ready else { throw PendingDispatch.restoring }
            guard let source = visible(t.sid), t.files.contains(where: { $0.path.utf8.elementsEqual(file.utf8) })
            else { throw DispatchFailure("此文件不在本轮变更里。") }
            let pid = phoneProjectID(source.pid)
            let key = PendingPhoneDiff.key(t.id, file)
            let diff: String? = await withCheckedContinuation { continuation in
                if let waiting = pendingDiff[key] {
                    waiting.readers.append(continuation)
                    return
                }
                let pending = PendingPhoneDiff()
                pending.readers.append(continuation)
                pendingDiff[key] = pending
                bridge.post(["op": "diff", "jid": t.id, "path": file])
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self, weak pending] in
                    guard let self, let pending, self.pendingDiff[key] === pending else { return }
                    self.pendingDiff.removeValue(forKey: key)?.finish(nil)
                }
            }
            guard let diff else { throw DispatchFailure("差异正在加载，请重试。") }
            // Bind the exact displayed patch, including headers and line endings.
            // A large preview must not block the UI while computing its version.
            let revision = await Task.detached(priority: .userInitiated) {
                SHA256.hash(data: Data(diff.utf8)).map { String(format: "%02x", $0) }.joined()
            }.value
            // A phone checking a previously viewed file needs its current
            // version, not another transfer of the entire patch.
            if query("meta") == "1" {
                return ["pid": pid, "sid": t.sid, "jid": t.id, "path": file, "revision": revision]
            }
            return ["text": diff, "pid": pid, "sid": t.sid, "jid": t.id, "path": file, "revision": revision]
        case ("POST", "/send"), ("POST", "/compose"), ("POST", "/work"), ("POST", "/send-images"):
            return try await phoneSend(
                body, device: device, advanced: parts.path == "/compose", work: parts.path == "/work",
                withImages: parts.path == "/send-images", isCurrent: isCurrent)
        case ("POST", "/action"):
            let t = try knownTurn(body["id"] as? String ?? "")
            let op = body["action"] as? String ?? ""
            let stale = DispatchFailure("任务状态已更新，请刷新后重试。")
            guard localOps[t.id] == nil else { throw stale }
            if op == "retestDelivery" {
                guard ready else { throw PendingDispatch.restoring }
                guard t.canReviseDelivery, let check = t.verifications?.last,
                      check.id == body["checkID"] as? String,
                      let selection = groupSelection(t.groupID ?? "", in: t.sid),
                      groupMembers(selection).contains(where: { $0.id == t.id }),
                      let request = t.verifyRequest(command: check.command, repeating: check) else { throw stale }
                // Only rerun the previously selected script. The phone supplies its ID.
                sendCheckRequests([request])
                return ["ok": true]
            }
            if op == "reviseDelivery" {
                guard let request = body["requestID"] as? String, isJobID(request),
                      let text = body["text"] as? String else { throw stale }
                let receipt = "revise/" + device + "/" + request
                let selected = Set(body["notes"] as? [String] ?? [])
                let notes = library.reviewNotes[t.id].filter { selected.contains($0.revisionLabel) }
                guard selected.count == notes.count || library.mobileReceipts?[receipt] != nil else {
                    throw DispatchFailure("所选批注已更改，请刷新后重新选择。")
                }
                let result = try reviseDelivery(t, feedback: text, handoff: body["handoff"] as? String ?? "",
                                                checkID: body["checkID"] as? String, notes: notes, receipt: receipt)
                return ["ok": true, "jid": result, "requestID": request]
            }
            if op == "retryTeam" {
                try phoneRetryTeam(t)
                return ["ok": true]
            }
            guard ready else { throw PendingDispatch.restoring }
            switch op {
            case "cancel" where t.canCancel, "apply" where t.canApply, "undo" where t.canUndo,
                "recover" where t.phase == "error" && t.recoverable == true:
                command(op, t)
            case "pauseGoal", "resumeGoal", "messageMember", "addMember":
                guard let request = body["requestID"] as? String, isJobID(request) else { throw stale }
                var action = WorkControl(op: "goalControl", jid: t.id, action: op == "pauseGoal" ? "pause" : "resume",
                                         requestID: request, text: body["text"] as? String)
                if op == "messageMember" {
                    guard let memberID = body["memberID"] as? String, isJobID(memberID),
                        action.text?.trimmed.isEmpty == false else { throw stale }
                    action.op = "crew"
                    action.action = "message"
                    action.memberID = memberID
                } else if op == "addMember" {
                    guard let item = body["member"] as? [String: Any] else { throw stale }
                    let chosen = try phoneRecipient(item, auto: false, continuing: nil)
                    let recipient = try phoneMember(item, recipient: chosen)
                    let options = recipient.options
                    guard options.botID == nil else { throw stale }
                    action.op = "crew"
                    action.action = "add"
                    action.member = AgentMember(
                        provider: options.agent, model: requestModel(options), effort: effort(for: options),
                        assignment: (item["assignment"] as? String)?.trimmed ?? "",
                        codexAccess: options.agent == "codex" ? (t.codexAccess ?? library.defaults.codexAccess) : nil,
                        codexFast: codexSpeed(for: options), codexAccount: options.accountID, memberID: recipient.slotID,
                        followUpJID: recipient.followUpJID,
                        dependencies: recipient.dependencies, writeScopes: recipient.writeScopes)
                }
                try await control(action)
            case "startTeam":
                guard let request = body["requestID"] as? String, isJobID(request) else { throw stale }
                // A repeated tap after the round was queued has nothing left to do.
                if t.teamProposal?.state != "started" {
                    var changes: [ProposalScope]?
                    if let value = body["scopePlan"] {
                        let data = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
                        guard let rows = try? JSONDecoder().decode([ProposalScope].self, from: data),
                              rows.count == t.actionableProposal?.members.count else { throw stale }
                        changes = rows
                    }
                    try await startProposal(t, scopePlan: changes)
                }
            case "promote":
                guard isEnabled(t.agent), let target = body["steerTo"] as? String,
                    let request = t.promotion(to: phoneActiveTurn(t.sid)), request["steerTo"] == target
                else { throw stale }
                bridge.post(request)
            case "cancelMember":
                guard let member = body["member"] as? String,
                    let request = t.cancelMemberRequest(member) else { throw stale }
                bridge.post(request)
            case "codexApproval":
                guard t.canCancel, let card = body["requestId"] as? String, let choice = body["choice"] as? String,
                    t.approvalReply(requestID: card, choice: choice) != nil
                else { throw stale }
                try await sendAnswer(
                    for: t, id: card, choice: choice, answer: nil, dismiss: false,
                    requestID: device + "/" + Identity.new())
            default: throw stale
            }
            return ["ok": true]
        default: throw DispatchFailure("手机端暂不支持这项操作。")
        }
    }
}

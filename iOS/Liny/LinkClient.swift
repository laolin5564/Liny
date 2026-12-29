import CryptoKit
import Foundation
import Network

enum LinkFailure: LocalizedError, Equatable {
    case invalidCode, expired, invalidReply, offline, busy, storage, relayTooLarge, routeUnavailable, pendingReceipt
    case rejected(String)
    case temporary(String)

    var errorDescription: String? {
        switch self {
        case .invalidCode: "请使用电脑上「手机控制」里的二维码或完整配对链接。"
        case .expired: "配对已失效，请在电脑上打开「手机控制」重新扫码。"
        case .invalidReply: "无法验证电脑的回复，请重试。"
        case .offline: "暂时连不上电脑。请检查网络和连接地址，保持电脑唤醒并运行 Liny。"
        case .relayTooLarge: "请求超过中继可转发的大小，请改用直连。"
        case .pendingReceipt: "仍在等电脑确认，原请求编号已保留。"
        case .routeUnavailable: "中继未识别当前连接。请核对电脑的连接地址和「手机控制」里的配对状态。"
        case .busy: "正在处理上一条请求，请稍后重试。"
        case .storage: "无法读写本机钥匙串，请解锁 iPhone 后重试。"
        case .rejected(let reason), .temporary(let reason): reason
        }
    }
}

extension Data {
    fileprivate var web64: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    fileprivate init?(web64: String) {
        var text = web64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        text += String(repeating: "=", count: (4 - text.utf8.count % 4) % 4)
        self.init(base64Encoded: text)
    }
}

struct Envelope: Codable {
    let id, channel, packet: String
}

struct LinkKey {
    let channel: String
    private let key: SymmetricKey

    init(_ secret: String) throws {
        guard secret.utf8.count == 43, let bytes = Data(web64: secret), bytes.count == 32, bytes.web64 == secret
        else { throw LinkFailure.invalidCode }
        channel = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        key = SymmetricKey(data: bytes)
    }

    private func context(_ direction: String, id: String) -> Data {
        Data("minicode1|\(direction)|\(channel)|\(id)".utf8)
    }

    func request(_ bytes: Data) throws -> Envelope {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let box = try AES.GCM.seal(bytes, using: key, authenticating: context("in", id: id))
        guard let packet = box.combined else { throw LinkFailure.invalidReply }
        return Envelope(id: id, channel: channel, packet: packet.web64)
    }

    func open(_ reply: Envelope, for id: String) throws -> Data {
        guard reply.id == id, reply.channel == channel, let data = Data(web64: reply.packet),
            let box = try? AES.GCM.SealedBox(combined: data),
            let bytes = try? AES.GCM.open(box, using: key, authenticating: context("out", id: id))
        else { throw LinkFailure.invalidReply }
        return bytes
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// Use only opaque snapshot tags issued by the current desktop.
private func snapshotTag(_ value: String?) -> String? {
    guard let value, value.utf8.count == 32,
        value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { return nil }
    return value
}

struct KnownProviders {
    let tag: String
    let providers: [Provider]

    init?(_ catalog: Catalog) {
        guard let tag = snapshotTag(catalog.providersTag), catalog.providersUnchanged != true else { return nil }
        self.tag = tag
        providers = catalog.providers
    }
}

extension Catalog {
    func resolved(known: KnownProviders?) throws -> Catalog {
        guard providersUnchanged == true else { return self }
        guard let known, known.tag == providersTag, providers.isEmpty else { throw LinkFailure.invalidReply }
        var full = self
        full.providers = known.providers
        full.providersUnchanged = nil
        return full
    }
}

struct KnownTurns {
    let id, pid, tag: String
    let timeline: TurnTimeline
    let prefixTag: String?

    init?(_ detail: Conversation, tag: String?, prefixTag: String? = nil) {
        guard let tag = snapshotTag(tag) else { return nil }
        self.id = detail.session.id
        self.pid = detail.session.pid
        self.tag = tag
        self.timeline = detail.timeline
        self.prefixTag = detail.timeline.count > 1 ? snapshotTag(prefixTag) : nil
    }
}

struct SessionUpdate {
    let session: Session
    let turns: [Turn]?
    let team: TeamOverview?
    let journal: Journal?
    var turnsTag: String?
    var turnsUnchanged: Bool?
    var prefixTag: String?
    var turnCount: Int?
    var lastTurn: Turn?

    func resolved(id: String, known: KnownTurns?, reusing previous: TurnTimeline? = nil) throws -> Conversation {
        guard session.id == id else { throw LinkFailure.invalidReply }
        let timeline: TurnTimeline
        if let lastTurn {
            guard turns == nil, turnsUnchanged == nil, let known, known.id == id, known.pid == session.pid,
                let prefixTag, prefixTag == known.prefixTag, snapshotTag(turnsTag) != nil,
                turnsTag != known.tag, turnCount == known.timeline.count,
                let updated = known.timeline.replacingLast(with: lastTurn)
            else { throw LinkFailure.invalidReply }
            timeline = updated
        } else if let turns {
            guard turnsUnchanged != true, turnCount == nil || turnCount == turns.count
            else { throw LinkFailure.invalidReply }
            // Legacy hosts always return a full array. Keep the old index only
            // after comparing the complete payload, never by tag, count or IDs.
            if let previous, previous.count == turns.count,
                previous.elementsEqual(turns, by: { $0.matchesTranscript($1) })
            {
                timeline = previous
            } else {
                timeline = TurnTimeline(turns)
            }
        } else {
            guard turnsUnchanged == true, let known, known.id == id, known.pid == session.pid, known.tag == turnsTag,
                turnCount == nil || turnCount == known.timeline.count
            else { throw LinkFailure.invalidReply }
            timeline = known.timeline
        }
        return Conversation(session: session, timeline: timeline, team: team, journal: journal)
    }
}

extension SessionUpdate: Decodable {
    private enum CodingKeys: CodingKey {
        case session, turns, team, journal, turnsTag, turnsUnchanged, prefixTag, turnCount, lastTurn
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        session = try fields.decode(Session.self, forKey: .session)
        // Only an omitted key can reuse the tagged history. An explicit null is malformed.
        if fields.contains(.turns) {
            turns = try fields.decode([Turn].self, forKey: .turns)
        } else {
            turns = nil
        }
        team = try fields.decodeIfPresent(TeamOverview.self, forKey: .team)
        journal = try fields.decodeIfPresent(Journal.self, forKey: .journal)
        turnsTag = try fields.decodeIfPresent(String.self, forKey: .turnsTag)
        turnsUnchanged = try fields.decodeIfPresent(Bool.self, forKey: .turnsUnchanged)
        prefixTag = try fields.decodeIfPresent(String.self, forKey: .prefixTag)
        turnCount = fields.contains(.turnCount) ? try fields.decode(Int.self, forKey: .turnCount) : nil
        lastTurn = fields.contains(.lastTurn) ? try fields.decode(Turn.self, forKey: .lastTurn) : nil
    }
}

protocol PhoneAPI {
    func pair(_ raw: String) async throws -> String
    func state(_ token: String) async throws -> Catalog
    func pollState(_ token: String, known: KnownProviders?) async throws -> Catalog
    func session(_ token: String, id: String) async throws -> Conversation
    func pollSession(_ token: String, id: String, known: KnownTurns?) async throws -> SessionUpdate
    func sources(_ token: String, id: String) async throws -> Conversation
    func prompts(_ token: String, pid: String, sid: String) async throws -> [PhonePrompt]
    func expandPrompt(_ token: String, pid: String, sid: String, item: PhonePrompt, args: String) async throws -> String
    func diff(_ token: String, id: String, path: String) async throws -> String
    func diff(_ token: String, id: String, path: String, sid: String?, pid: String?) async throws -> String
    func patchVersion(_ token: String, id: String, path: String, sid: String, pid: String) async throws -> String
    func lookup(_ token: String, requestID: String) async throws -> ReceiptLookup
    func send(_ token: String, value: Submission) async throws -> Receipt
    func answer(_ token: String, value: QuestionReply) async throws
    func act(_ token: String, action: TurnAction, id: String) async throws
    func revoke(_ token: String) async throws
}

extension PhoneAPI {
    func prompts(_ token: String, pid: String, sid: String) async throws -> [PhonePrompt] {
        throw LinkFailure.invalidReply
    }

    func expandPrompt(_ token: String, pid: String, sid: String, item: PhonePrompt, args: String) async throws -> String {
        throw LinkFailure.invalidReply
    }

    func lookup(_ token: String, requestID: String) async throws -> ReceiptLookup {
        throw LinkFailure.invalidReply
    }

    func diff(_ token: String, id: String, path: String, sid: String?, pid: String?) async throws -> String {
        try await diff(token, id: id, path: path)
    }

    func patchVersion(_ token: String, id: String, path: String, sid: String, pid: String) async throws -> String {
        let text = try await diff(token, id: id, path: path, sid: sid, pid: pid)
        return LinkClient.Patch.digest(text)
    }

    func pollState(_ token: String, known: KnownProviders?) async throws -> Catalog {
        try await state(token)
    }

    func pollSession(_ token: String, id: String, known: KnownTurns?) async throws -> SessionUpdate {
        let detail = try await session(token, id: id)
        return SessionUpdate(session: detail.session, turns: detail.turns, team: detail.team, journal: detail.journal)
    }
}

struct LinkClient: PhoneAPI {
    private static let connection: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 34
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()
    let origin: URL?
    typealias Exchange = (URLRequest) async throws -> (Data, URLResponse)
    private let exchange: Exchange
    init(origin: URL? = nil, exchange: Exchange? = nil) {
        self.origin = origin
        self.exchange = exchange ?? { try await Self.connection.data(for: $0) }
    }

    /// Parse the origin and the optional one-time code together. PhoneEndpoint
    /// accepts a trailing slash on a bare address, but the QR separator already
    /// includes that slash. Don't normalize a malformed QR into a valid one.
    private func destination(_ raw: String) throws -> (url: URL, code: String?) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.components(separatedBy: "/#pair=")
        guard parts.count <= 2,
            parts.count == 1 || !(parts[0].hasSuffix("/") || parts[0].last?.isWhitespace == true),
            let endpoint = PhoneEndpoint(parts[0], loopback: origin),
            origin == nil || endpoint.url == origin else { throw LinkFailure.invalidCode }
        guard parts.count == 2 else { return (endpoint.url, nil) }
        _ = try LinkKey(parts[1])
        return (endpoint.url, parts[1])
    }

    /// Bind before pairing or restoring the keychain entry. An injected test
    /// origin must match the QR too; it never becomes a fallback for other Macs.
    func bound(to raw: String) throws -> LinkClient {
        LinkClient(origin: try destination(raw).url, exchange: exchange)
    }

    func pairingCode(_ raw: String) throws -> String {
        guard let code = try destination(raw).code else { throw LinkFailure.invalidCode }
        return code
    }

    private struct Call<Body: Encodable>: Encodable {
        let path, method: String
        let body: Body
    }
    private struct Empty: Codable {}
    private struct Reply<Value: Decodable>: Decodable {
        private enum CodingKeys: CodingKey { case status, body }
        let body: Value

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            switch try fields.decode(Int.self, forKey: .status) {
            case 200: body = try fields.decode(Value.self, forKey: .body)
            case 401:
                // Only the paired computer can authenticate a revocation.
                let failure = try fields.decode(Failure.self, forKey: .body)
                guard !failure.error.isEmpty else { throw LinkFailure.invalidReply }
                throw LinkFailure.expired
            case 504: throw LinkFailure.pendingReceipt
            case 408, 429, 500...599:
                // The Mac is replaying its history or still awaiting an engine receipt.
                // Preserve the original request ID until a definitive response arrives.
                if let notice = try? fields.decode(Notice.self, forKey: .body) {
                    throw LinkFailure.temporary(notice.message)
                }
                let failure = try fields.decode(Failure.self, forKey: .body)
                throw LinkFailure.temporary(failure.error)
            case 400...:
                let failure = try fields.decode(Failure.self, forKey: .body)
                guard !failure.error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw LinkFailure.invalidReply
                }
                throw LinkFailure.rejected(failure.error)
            default: throw LinkFailure.invalidReply
            }
        }
    }
    private struct Notice: Decodable { let message: String }
    private struct Failure: Decodable { let error: String }
    private struct Paired: Decodable { let token: String }
    struct Patch: Decodable {
        let text: String?
        let pid, sid, jid, path, revision: String?

        static func digest(_ text: String) -> String {
            SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        func version(id: String, file: String, sid: String, pid: String) throws -> String {
            // Older hosts ignore meta=1 and return the original patch.
            if text != nil {
                let raw = try resolved(id: id, file: file, sid: sid, pid: pid)
                return revision ?? Self.digest(raw)
            }
            guard self.pid == pid, self.sid == sid, jid == id,
                path?.utf8.elementsEqual(file.utf8) == true, let revision, revision.utf8.count == 64,
                revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw LinkFailure.invalidReply }
            return revision
        }

        func resolved(id: String, file: String, sid expectedSession: String?, pid expectedProject: String?) throws -> String {
            guard let text else { throw LinkFailure.invalidReply }
            // Legacy desktops send text only. Never relabel a reply for a different
            // project, conversation, turn, or byte-distinct relative path.
            if let pid, let expectedProject, pid != expectedProject { throw LinkFailure.invalidReply }
            if let sid, let expectedSession, sid != expectedSession { throw LinkFailure.invalidReply }
            if let jid, jid != id { throw LinkFailure.invalidReply }
            if let path, !path.utf8.elementsEqual(file.utf8) { throw LinkFailure.invalidReply }
            if let revision {
                let digest = Self.digest(text)
                guard revision == digest else { throw LinkFailure.invalidReply }
            }
            return text
        }
    }
    private struct OK: Decodable { let ok: Bool }

    private func transmit(_ packet: Data, to endpoint: PhoneEndpoint) async throws -> Data {
        if endpoint.direct { return try await PhoneWire.exchange(packet, at: endpoint) }
        var request = URLRequest(url: endpoint.url.appending(path: "link/request"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = packet
        let (data, response) = try await exchange(request)
        try Task.checkCancellation()
        // In particular, a 401 from a different address cannot revoke this pairing.
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw LinkFailure.offline }
        switch http.statusCode {
        case 200: return data
        case 401: throw LinkFailure.routeUnavailable
        case 409, 429: throw LinkFailure.busy
        case 413: throw LinkFailure.relayTooLarge
        default: throw LinkFailure.offline
        }
    }

    private static func canReconnect(_ error: Error, path: String) -> Bool {
        // Opening a session marks it read. Once delivery is uncertain, leave
        // the next such read to the poller that knows the current selection.
        let readOnly = !path.hasPrefix("/session?")
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost: return true
            case .networkConnectionLost: return readOnly
            default: return false
            }
        }
        if let error = error as? NWError, case .posix(let code) = error {
            switch code {
            case .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH: return true
            case .ENETDOWN, .ECONNRESET, .ECONNABORTED, .ENOTCONN, .EPIPE: return readOnly
            default: return false
            }
        }
        return false
    }

    private func request<Value: Decodable, Body: Encodable>(
        _ secret: String, _ path: String, _ method: String, _ body: Body
    ) async throws -> Value {
        try Task.checkCancellation()
        guard let origin, let endpoint = PhoneEndpoint(origin.absoluteString, loopback: origin)
        else { throw LinkFailure.invalidCode }
        let key = try LinkKey(secret)
        let call = Call(path: path, method: method, body: body)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var retry = method == "GET"
        while true {
            // The desktop deduplicates envelope IDs. A fresh attempt must have
            // its own ID, and only a reply bound to that ID can complete it.
            try Task.checkCancellation()
            let envelope = try key.request(encoder.encode(call))
            let packet = try encoder.encode(envelope)
            if path == "/send-images", packet.count > PhoneWire.requestLimit {
                throw PhoneImageRequest.LocalFailure(message: "图文超出连接允许的大小，请裁剪图片或分开发送。")
            }
            try Task.checkCancellation()
            let data: Data
            do {
                data = try await transmit(packet, to: endpoint)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Cancelling a pending NWConnection read can surface as a socket error.
                try Task.checkCancellation()
                if retry && Self.canReconnect(error, path: path) {
                    retry = false
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
                // Closing the socket alone cannot establish that pairing was revoked.
                if endpoint.direct { throw LinkFailure.offline }
                throw error
            }
            try Task.checkCancellation()
            do {
                let decoder = JSONDecoder()
                let response = try decoder.decode(Envelope.self, from: data)
                try Task.checkCancellation()
                let bytes = try key.open(response, for: envelope.id)
                try Task.checkCancellation()
                let result = try Self.decodeReply(Value.self, from: bytes, using: decoder)
                try Task.checkCancellation()
                return result
            } catch {
                try Task.checkCancellation()
                throw (error as? LinkFailure) ?? LinkFailure.invalidReply
            }
        }
    }

    static func decodeReply<Value: Decodable>(
        _: Value.Type, from bytes: Data, using decoder: JSONDecoder = JSONDecoder()
    ) throws -> Value {
        do { return try decoder.decode(Reply<Value>.self, from: bytes).body }
        catch let failure as LinkFailure { throw failure }
        catch { throw LinkFailure.invalidReply }
    }

    func pair(_ raw: String) async throws -> String {
        let code = try pairingCode(raw)
        let result: Paired = try await bound(to: raw).request(code, "/pair", "POST", ["code": code, "name": "Liny · iPhone"])
        guard (try? LinkKey(result.token)) != nil else { throw LinkFailure.invalidReply }
        return result.token
    }

    func state(_ token: String) async throws -> Catalog {
        let full: Catalog = try await request(token, "/state", "GET", Empty())
        return try full.resolved(known: nil)
    }

    func pollState(_ token: String, known: KnownProviders?) async throws -> Catalog {
        guard let known else { return try await state(token) }
        do {
            let update: Catalog = try await request(token, "/state?knownProviders=" + known.tag, "GET", Empty())
            return try update.resolved(known: known)
        } catch LinkFailure.invalidReply, LinkFailure.rejected(_) {
            // A restarted or older desktop might not recognize the hint.
            try Task.checkCancellation()
            return try await state(token)
        }
    }

    static func path(_ resource: String, id: String, file: String? = nil) throws -> String {
        var parts = URLComponents()
        parts.path = resource
        var query = [URLQueryItem(name: "id", value: id)]
        if let file { query.append(URLQueryItem(name: "path", value: file)) }
        parts.queryItems = query
        guard let path = parts.string else { throw LinkFailure.rejected("无法读取路径。") }
        // URLSearchParams on the Node desktop treats a raw plus as a space.
        return path.replacingOccurrences(of: "+", with: "%2B")
    }

    func session(_ token: String, id: String) async throws -> Conversation {
        let update = try await pollSession(token, id: id, known: nil)
        return try update.resolved(id: id, known: nil)
    }

    static func sessionPath(id: String, known: KnownTurns?) throws -> String {
        let path = try Self.path("/session", id: id) + "&details=1"
        guard let known, known.id == id else { return path }
        return path + "&knownTurns=" + known.tag + (known.prefixTag.map { "&knownPrefix=" + $0 } ?? "")
    }

    func pollSession(_ token: String, id: String, known: KnownTurns?) async throws -> SessionUpdate {
        try await request(token, Self.sessionPath(id: id, known: known), "GET", Empty())
    }

    // Browsing a conversation for a quote must leave its unread flag alone.
    func sources(_ token: String, id: String) async throws -> Conversation {
        let result: Conversation = try await request(token, Self.path("/sources", id: id), "GET", Empty())
        guard result.session.id == id else { throw LinkFailure.invalidReply }
        return result
    }

    func prompts(_ token: String, pid: String, sid: String) async throws -> [PhonePrompt] {
        struct Directory: Decodable { let items: [PhonePrompt] }
        let result: Directory = try await request(token, "/prompts", "POST", ["pid": pid, "sid": sid])
        var seen = Set<String>()
        for item in result.items {
            guard !item.id.isEmpty, seen.insert(item.id).inserted, !item.version.isEmpty,
                item.command.hasPrefix("/"), item.command.count > 1
            else { throw LinkFailure.invalidReply }
        }
        return result.items
    }

    func expandPrompt(_ token: String, pid: String, sid: String, item: PhonePrompt, args: String) async throws -> String {
        struct Expansion: Decodable { let text: String }
        let result: Expansion = try await request(token, "/prompt", "POST", [
            "pid": pid, "sid": sid, "id": item.id, "version": item.version, "args": args,
        ])
        guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LinkFailure.invalidReply
        }
        return result.text
    }

    func diff(_ token: String, id: String, path: String) async throws -> String {
        try await diff(token, id: id, path: path, sid: nil, pid: nil)
    }

    func diff(_ token: String, id: String, path: String, sid: String?, pid: String?) async throws -> String {
        let patch: Patch = try await request(token, Self.path("/diff", id: id, file: path), "GET", Empty())
        return try patch.resolved(id: id, file: path, sid: sid, pid: pid)
    }

    func patchVersion(_ token: String, id: String, path: String, sid: String, pid: String) async throws -> String {
        let url = try Self.path("/diff", id: id, file: path) + "&meta=1"
        let patch: Patch = try await request(token, url, "GET", Empty())
        return try patch.version(id: id, file: path, sid: sid, pid: pid)
    }

    func lookup(_ token: String, requestID: String) async throws -> ReceiptLookup {
        try await request(token, Self.path("/receipt", id: requestID), "GET", Empty())
    }

    func send(_ token: String, value: Submission) async throws -> Receipt {
        let receipt: Receipt
        if value.images != nil {
            // Only this encoder resolves immutable file references. Never downgrade
            // to a text route when an asset, connection or receipt is unavailable.
            let body = PhoneImageRequest(value: value, files: .shared)
            receipt = try await request(token, value.route, "POST", body)
        } else {
            receipt = try await request(token, value.route, "POST", value)
        }
        guard receipt.initialSession(for: value) != nil else { throw LinkFailure.invalidReply }
        return receipt
    }

    func act(_ token: String, action: TurnAction, id: String) async throws {
        let result: OK = try await request(token, "/action", "POST", action.payload(id: id))
        guard result.ok else { throw LinkFailure.invalidReply }
    }

    func answer(_ token: String, value: QuestionReply) async throws {
        let result: OK = try await request(token, "/answer", "POST", value)
        guard result.ok else { throw LinkFailure.invalidReply }
    }

    func revoke(_ token: String) async throws {
        let result: OK = try await request(token, "/revoke", "POST", Empty())
        guard result.ok else { throw LinkFailure.invalidReply }
    }
}

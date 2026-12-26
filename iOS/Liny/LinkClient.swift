import CryptoKit
import Foundation

enum LinkFailure: LocalizedError, Equatable {
    case invalidCode, expired, invalidReply, offline, busy, storage
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .invalidCode: "请使用电脑上「手机控制」里的二维码或完整配对链接。"
        case .expired: "配对已失效，请在电脑上打开「手机控制」重新扫码。"
        case .invalidReply: "无法验证电脑的回复，请重试。"
        case .offline: "暂时连不上电脑，请检查网络并保持 Liny 运行。"
        case .busy: "正在处理上一条请求，请稍后重试。"
        case .storage: "无法读写本机钥匙串，请解锁 iPhone 后重试。"
        case .rejected(let reason): reason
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

protocol PhoneAPI {
    func pair(_ raw: String) async throws -> String
    func state(_ token: String) async throws -> Catalog
    func session(_ token: String, id: String) async throws -> Conversation
    func sources(_ token: String, id: String) async throws -> Conversation
    func diff(_ token: String, id: String, path: String) async throws -> String
    func send(_ token: String, value: Submission) async throws -> Receipt
    func answer(_ token: String, value: QuestionReply) async throws
    func act(_ token: String, action: TurnAction, id: String) async throws
    func revoke(_ token: String) async throws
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

    /// Bind before pairing or restoring the keychain entry. An injected test
    /// origin must match the QR too; it never becomes a fallback for other Macs.
    func bound(to raw: String) throws -> LinkClient {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.components(separatedBy: "/#pair=")
        guard parts.count <= 2, let endpoint = PhoneEndpoint(parts[0], loopback: origin),
            origin == nil || endpoint.url == origin else { throw LinkFailure.invalidCode }
        if parts.count == 2 { _ = try LinkKey(parts[1]) }
        return LinkClient(origin: endpoint.url, exchange: exchange)
    }

    func pairingCode(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try bound(to: value)
        let parts = value.components(separatedBy: "/#pair=")
        guard parts.count == 2 else { throw LinkFailure.invalidCode }
        return parts[1]
    }

    private struct Call<Body: Encodable>: Encodable {
        let path, method: String
        let body: Body
    }
    private struct Empty: Codable {}
    private struct Reply<Value: Decodable>: Decodable {
        let status: Int
        let body: Value
    }
    private struct Failure: Decodable { let error: String }
    private struct Paired: Decodable { let token: String }
    private struct Patch: Decodable { let text: String }
    private struct OK: Decodable { let ok: Bool }

    private func request<Value: Decodable, Body: Encodable>(
        _ secret: String, _ path: String, _ method: String, _ body: Body
    ) async throws -> Value {
        guard let origin, let endpoint = PhoneEndpoint(origin.absoluteString, loopback: origin)
        else { throw LinkFailure.invalidCode }
        let key = try LinkKey(secret)
        let call = Call(path: path, method: method, body: body)
        let envelope = try key.request(JSONEncoder().encode(call))
        let packet = try JSONEncoder().encode(envelope)
        let data: Data
        if endpoint.direct {
            do { data = try await PhoneWire.exchange(packet, at: endpoint) }
            catch is CancellationError { throw CancellationError() }
            catch { throw LinkFailure.offline }
        } else {
            var request = URLRequest(url: origin.appending(path: "link/request"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = packet
            let result = try await exchange(request)
            try Task.checkCancellation()
            switch (result.1 as? HTTPURLResponse)?.statusCode {
            case 200: data = result.0
            case 401: throw LinkFailure.expired
            case 409, 429: throw LinkFailure.busy
            case 413: throw LinkFailure.rejected("内容过大，请分开发送。")
            default: throw LinkFailure.offline
            }
        }
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        guard let response = try? decoder.decode(Envelope.self, from: data) else { throw LinkFailure.invalidReply }
        let bytes = try key.open(response, for: envelope.id)
        if let failure = try? decoder.decode(Reply<Failure>.self, from: bytes), failure.status >= 400 {
            throw LinkFailure.rejected(failure.body.error)
        }
        guard let result = try? decoder.decode(Reply<Value>.self, from: bytes), result.status == 200
        else { throw LinkFailure.invalidReply }
        return result.body
    }

    func pair(_ raw: String) async throws -> String {
        let code = try pairingCode(raw)
        let result: Paired = try await bound(to: raw).request(code, "/pair", "POST", ["code": code, "name": "Liny · iPhone"])
        guard (try? LinkKey(result.token)) != nil else { throw LinkFailure.invalidReply }
        return result.token
    }

    func state(_ token: String) async throws -> Catalog {
        try await request(token, "/state", "GET", Empty())
    }

    static func path(_ resource: String, id: String, file: String? = nil) throws -> String {
        var parts = URLComponents()
        parts.path = resource
        var query = [URLQueryItem(name: "id", value: id)]
        if let file { query.append(URLQueryItem(name: "path", value: file)) }
        parts.queryItems = query
        guard let path = parts.string else { throw LinkFailure.rejected("无法读取路径。") }
        return path
    }

    func session(_ token: String, id: String) async throws -> Conversation {
        let path = try Self.path("/session", id: id) + "&details=1"
        let result: Conversation = try await request(token, path, "GET", Empty())
        guard result.session.id == id else { throw LinkFailure.invalidReply }
        return result
    }

    // Browsing a conversation for a quote must leave its unread flag alone.
    func sources(_ token: String, id: String) async throws -> Conversation {
        let result: Conversation = try await request(token, Self.path("/sources", id: id), "GET", Empty())
        guard result.session.id == id else { throw LinkFailure.invalidReply }
        return result
    }

    func diff(_ token: String, id: String, path: String) async throws -> String {
        let patch: Patch = try await request(token, Self.path("/diff", id: id, file: path), "GET", Empty())
        return patch.text
    }

    func send(_ token: String, value: Submission) async throws -> Receipt {
        let receipt: Receipt = try await request(token, value.route, "POST", value)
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

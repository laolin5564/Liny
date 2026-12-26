import Foundation
import Network

/// A phone link always carries a whole origin. Neither the pairing secret
/// nor an API path belongs to the persisted address. Both clients parse it here.
struct PhoneEndpoint: Equatable {
    let url: URL
    var address: String { url.absoluteString }
    var direct: Bool { url.scheme == "liny" }
    var host: String { (url.host ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }
    var port: UInt16? { url.port.flatMap(UInt16.init(exactly:)) }

    init?(_ raw: String, loopback: URL? = nil) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace || $0 == "\\" }),
            !text.contains("%"), var parts = URLComponents(string: text),
            let scheme = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            parts.path.isEmpty || parts.path == "/", !text.trimmingCharacters(in: CharacterSet(charactersIn: "/")).hasSuffix(":"),
            parts.port.map({ (1...65535).contains($0) }) ?? true
        else { return nil }
        parts.scheme = scheme
        parts.path = ""
        guard let url = parts.url else { return nil }
        // Only the simulator's explicitly injected test server uses plain HTTP.
        guard scheme == "https" || (scheme == "liny" && url.port != nil)
            || (scheme == "http" && host == "127.0.0.1" && url == loopback)
        else { return nil }
        self.url = url
    }
}

/// Direct iPhone connections exchange exactly one existing sealed JSON envelope
/// per TCP connection. A 4-byte network-order size precedes each envelope.
/// There is no HTTP host credential, service discovery or plaintext command here.
enum PhoneWire {
    static let queue = DispatchQueue(label: "liny.phone.transport", qos: .userInitiated)
    static let requestLimit = 8 * 1024 * 1024
    static let replyLimit = 64 * 1024 * 1024

    static func send(_ bytes: Data, over connection: NWConnection) async throws {
        guard let size = UInt32(exactly: bytes.count) else { throw URLError(.dataLengthExceedsMaximum) }
        var framed = withUnsafeBytes(of: size.bigEndian) { Data($0) }
        framed.append(bytes)
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    static func receive(over connection: NWConnection, limit: Int) async throws -> Data {
        func read(_ count: Int) async throws -> Data {
            var result = Data()
            while result.count < count {
                let remaining = min(count - result.count, 64 * 1024)
                let chunk: Data = try await withCheckedThrowingContinuation { done in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, _, error in
                        if let data, !data.isEmpty { done.resume(returning: data) }
                        else if let error { done.resume(throwing: error) }
                        else { done.resume(throwing: URLError(.networkConnectionLost)) }
                    }
                }
                result.append(chunk)
            }
            return result
        }
        let header = try await read(4)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...limit).contains(count) else { throw URLError(.dataLengthExceedsMaximum) }
        return try await read(count)
    }

    static func start(_ connection: NWConnection) -> Task<Void, Never> {
        connection.start(queue: queue)
        // Keep a stalled TCP peer from waiting longer than the HTTPS transport.
        return Task {
            do { try await Task.sleep(for: .seconds(38)) } catch { return }
            connection.cancel()
        }
    }

    static func exchange(_ bytes: Data, at endpoint: PhoneEndpoint) async throws -> Data {
        guard endpoint.direct, let port = endpoint.port.flatMap(NWEndpoint.Port.init(rawValue:))
        else { throw URLError(.badURL) }
        let connection = NWConnection(host: .init(endpoint.host), port: port, using: .tcp)
        let timeout = start(connection)
        defer { timeout.cancel(); connection.cancel() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await send(bytes, over: connection)
            return try await receive(over: connection, limit: replyLimit)
        } onCancel: { connection.cancel() }
    }
}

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
            parts.path.isEmpty || parts.path == "/", !text.hasSuffix(":"), !text.hasSuffix(":/"),
            // A port too large for Int also produces nil, but still occupies a range.
            parts.port.map({ (1...65535).contains($0) }) ?? (parts.rangeOfPort == nil)
        else { return nil }
        // URLComponents accepts arbitrary bracketed strings as hosts.
        if host.hasPrefix("[") {
            guard host.hasSuffix("]"), IPv6Address(String(host.dropFirst().dropLast())) != nil else { return nil }
        }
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

    // NWConnection finishes outstanding callbacks on cancel. Keep a single
    // continuation owner and report cancellation even if socket failure races it.
    private static func transfer<T: Sendable>(
        _ connection: NWConnection, _ submit: (CheckedContinuation<T, Error>) -> Void
    ) async throws -> T {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let value: T
            do { value = try await withCheckedThrowingContinuation(submit) }
            catch { try Task.checkCancellation(); throw error }
            try Task.checkCancellation()
            return value
        } onCancel: { connection.cancel() }
    }

    // Only the immutable NSData bridge created here is shared with Dispatch.
    // A mutable bridge would not provide a stable pointer for bytesNoCopy.
    private struct Payload: @unchecked Sendable {
        let storage: NSData
        init(_ bytes: Data) { storage = bytes as NSData }
    }

    static func send(_ bytes: Data, over connection: NWConnection) async throws {
        guard let size = UInt32(exactly: bytes.count) else { throw URLError(.dataLengthExceedsMaximum) }
        try await transfer(connection) { (done: CheckedContinuation<Void, Error>) in
            // Keep one send and one completion without copying the envelope into
            // a header buffer. NSData guarantees stable bytes for its lifetime.
            var framed = withUnsafeBytes(of: size.bigEndian) { DispatchData(bytes: $0) }
            if !bytes.isEmpty {
                let owner = Payload(bytes)
                let payload = UnsafeRawBufferPointer(start: owner.storage.bytes, count: owner.storage.length)
                framed.append(DispatchData(bytesNoCopy: payload, deallocator: .custom(nil) {
                    withExtendedLifetime(owner) {}
                }))
            }
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    static func receive(over connection: NWConnection, limit: Int) async throws -> Data {
        func read(_ count: Int) async throws -> Data {
            var result = Data()
            while result.count < count {
                let remaining = count - result.count
                let length = min(remaining, 256 * 1024)
                let chunk: DispatchData = try await transfer(connection) { done in
                    connection.receiveDiscontiguous(minimumIncompleteLength: length, maximumLength: length) {
                        data, _, complete, error in
                        if let data, !data.isEmpty, data.count == remaining || (!complete && error == nil) {
                            done.resume(returning: data)
                        } else if let error { done.resume(throwing: error) }
                        else { done.resume(throwing: URLError(.networkConnectionLost)) }
                    }
                }
                // Wait for actual content before reserving the declared size.
                // Copy the network segments directly into the final JSON buffer.
                if result.isEmpty { result.reserveCapacity(count) }
                chunk.enumerateBytes { buffer, _, _ in result.append(buffer) }
            }
            return result
        }
        let header = try await read(4)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard count > 0, count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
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
        try Task.checkCancellation()
        guard endpoint.direct, let port = endpoint.port.flatMap(NWEndpoint.Port.init(rawValue:))
        else { throw URLError(.badURL) }
        let connection = NWConnection(host: .init(endpoint.host), port: port, using: .tcp)
        let timeout = start(connection)
        defer { timeout.cancel(); connection.cancel() }
        try await send(bytes, over: connection)
        return try await receive(over: connection, limit: replyLimit)
    }
}

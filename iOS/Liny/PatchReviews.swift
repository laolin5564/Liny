import CryptoKit
import Foundation

/// Remember only a content version against an opaque identity. The same
/// conversation may receive another candidate for this path in a later turn.
struct PatchReviews {
    enum Result: Equatable {
        case same, changed, unknown

        var title: String {
            switch self {
            case .same: "未变化"
            case .changed: "已变化"
            case .unknown: "未能核对"
            }
        }
    }

    private let defaults: UserDefaults
    private let scope: String

    init(defaults: UserDefaults, device: String, pid: String, sid: String) {
        self.defaults = defaults
        let keys = (try? JSONEncoder().encode([device, pid, sid])) ?? Data()
        scope = Data(SHA256.hash(data: keys)).base64EncodedString()
    }

    @MainActor init?(store: PhoneStore) {
        guard let device = store.readingDevice, let session = store.conversation?.session,
            store.currentSessionID == session.id else { return nil }
        self.init(defaults: store.preferences, device: device, pid: session.pid, sid: session.id)
    }

    private func key(_ path: String) -> String {
        Data(SHA256.hash(data: Data(path.utf8))).base64EncodedString()
    }

    func record(path: String, version: String) {
        var all = defaults.dictionary(forKey: PhoneStore.patchReviewKey) ?? [:]
        var seen = all[scope] as? [String: String] ?? [:]
        let id = key(path)
        guard seen[id] != version else { return }
        seen[id] = version
        all[scope] = seen
        defaults.set(all, forKey: PhoneStore.patchReviewKey)
    }

    func previous(_ files: [FileChange]) -> [Data: String] {
        guard let seen = defaults.dictionary(forKey: PhoneStore.patchReviewKey)?[scope] as? [String: String]
        else { return [:] }
        var versions: [Data: String] = [:]
        for file in files {
            if let version = seen[key(file.path)] { versions[file.id] = version }
        }
        return versions
    }

    static func visible(_ files: [FileChange], checked: [Data: Result]?, conflicts: [String]) -> [FileChange] {
        guard let checked else { return files }
        let unresolved = Set(conflicts.map { Data($0.utf8) })
        return files.filter { checked[$0.id] != .same || unresolved.contains($0.id) }
    }
}

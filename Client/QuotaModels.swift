import Combine
import Foundation

/// The provider owns each reset schedule. Missing measurements are never converted to zero.
struct QuotaWindow: Codable, Equatable, Sendable {
    let label: String
    var remaining: Double?
    var resetsAt: Double?
    var detail: String?

    func expired(at now: Date) -> Bool {
        guard let resetsAt else { return false }
        return resetsAt <= now.timeIntervalSince1970
    }
    var percent: String? {
        guard let remaining, remaining.isFinite, (0...100).contains(remaining) else { return nil }
        if remaining > 0 && remaining < 0.1 { return "<0.1%" }
        if remaining > 99.9 && remaining < 100 { return ">99.9%" }
        return remaining.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }
}

extension QuotaWindow {
    // Grok may return only a request count. Other providers also use detail for explanatory notes.
    func balanceText(for provider: String, at now: Date) -> String? {
        guard !expired(at: now), let text = detail?.trimmed, !text.isEmpty else { return nil }
        return provider == "deepseek" || text.hasPrefix("剩余 ") ? text : nil
    }
}

struct QuotaSnapshot: Codable, Equatable, Sendable {
    let provider: String
    let status: String
    var message: String?
    var checkedAt: Double
    var windows: [QuotaWindow]
    var source: String?
    var isLive: Bool { status == "ok" }
    func stale(at now: Date) -> Bool { !isLive || now.timeIntervalSince1970 - checkedAt > 600 }
}

/// Ephemeral desktop readings. Do not save account state to the project library.
@MainActor
final class QuotaCenter: ObservableObject {
    @Published private(set) var providers = AgentInfo.quotaIDs
    @Published private(set) var snapshots: [String: QuotaSnapshot] = [:]
    @Published private(set) var refreshing: Set<String> = []
    private var query: ((String) -> Void)?
    private var timer: Timer?
    private var started: [String: Date] = [:]
    private var next: [String: Date] = [:]

    func setProviders(_ ids: [String], at now: Date = .now) {
        let enabled = AgentInfo.quotaIDs.filter(ids.contains)
        guard enabled != providers else { return }
        let added = enabled.filter { !providers.contains($0) }
        providers = enabled
        snapshots = snapshots.filter { enabled.contains($0.key) }
        refreshing.formIntersection(enabled)
        started = started.filter { enabled.contains($0.key) }
        next = next.filter { enabled.contains($0.key) }
        for id in added { request(id, now) }
    }

    /// The engine suppresses replies for old credentials. Start a new query without waiting for them.
    func reset(_ id: String, at now: Date = .now) {
        guard providers.contains(id) else { return }
        snapshots[id] = nil
        refreshing.remove(id)
        started[id] = nil
        next[id] = nil
        request(id, now)
    }

    func start(at now: Date = .now, query: @escaping (String) -> Void) {
        stop()
        self.query = query
        refresh(at: now)
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }
    func stop() {
        timer?.invalidate()
        timer = nil
        query = nil
        started.removeAll()
        refreshing.removeAll()
    }
    func refresh(at now: Date = .now) {
        for id in providers { request(id, now) }
    }
    private func request(_ id: String, _ now: Date) {
        guard let query, providers.contains(id), !refreshing.contains(id) else { return }
        next[id] = nil
        started[id] = now
        refreshing.insert(id)
        query(id)
    }
    func tick(at now: Date = .now) {
        guard query != nil else { return }
        for id in providers {
            if let start = started[id] {
                if now.timeIntervalSince(start) > 80 {
                    receive(
                        QuotaSnapshot(
                            provider: id, status: "unavailable", message: "本次查询超时，请稍后刷新。",
                            checkedAt: now.timeIntervalSince1970, windows: []), at: now)
                }
            } else if (next[id] ?? .distantPast) <= now {
                request(id, now)
            }
        }
    }
    func taskFinished(_ id: String, at now: Date = .now) {
        guard query != nil, providers.contains(id) else { return }
        let when = now.addingTimeInterval(5)
        next[id] = min(next[id] ?? when, when)
    }
    func receive(_ snapshot: QuotaSnapshot, at now: Date = .now) {
        let id = snapshot.provider
        guard providers.contains(id) else { return }
        let previous = snapshots[id]
        var result = snapshot
        if ["unavailable", "limited"].contains(snapshot.status), let previous, !previous.windows.isEmpty {
            result.windows = previous.windows
            result.source = previous.source
            result.checkedAt = previous.checkedAt
        }
        let begin = started.removeValue(forKey: id)
        refreshing.remove(id)
        snapshots[id] = result
        var scheduled = now.addingTimeInterval(snapshot.status == "limited" ? 600 : 180)
        if snapshot.isLive {
            for value in snapshot.windows.compactMap(\.resetsAt) {
                let seconds = value - now.timeIntervalSince1970
                if seconds > 0 {
                    scheduled = min(scheduled, now.addingTimeInterval(seconds + 1))
                } else {
                    scheduled = min(scheduled, now.addingTimeInterval(60))
                }
            }
        }
        if let begin, let due = next[id], due > begin, snapshot.isLive { scheduled = min(scheduled, due) }
        next[id] = scheduled
    }
}

import Foundation

@MainActor @main
enum QuotaTests {
    static func main() throws {
        let json =
            #"{"kind":"quota","quota":{"provider":"codex","status":"ok","checkedAt":1760000000,"windows":[{"label":"每周","remaining":87.4,"resetsAt":1760000030}]}}"#
        let event = try JSONDecoder().decode(Event.self, from: Data(json.utf8))
        let quota = event.quota!
        let now = Date(timeIntervalSince1970: quota.checkedAt)
        let item = quota.windows[0]
        precondition(!item.expired(at: now) && item.expired(at: now.addingTimeInterval(30)))
        precondition(!quota.stale(at: now) && quota.stale(at: now.addingTimeInterval(601)))
        precondition(QuotaWindow(label: "a", remaining: 0).percent == "0%")
        precondition(QuotaWindow(label: "b", remaining: 0.03).percent == "<0.1%")
        precondition(QuotaWindow(label: "c", remaining: 100).percent == "100%")
        precondition(QuotaWindow(label: "d", remaining: .nan).percent == nil)
        precondition(QuotaWindow(label: "e").percent == nil)
        precondition(QuotaWindow(label: "f", remaining: 130).percent == nil)
        var calls = [String]()
        let center = QuotaCenter()
        center.start(at: now) { calls.append($0) }
        defer { center.stop() }
        center.refresh(at: now)
        precondition(calls == AgentInfo.ids && center.refreshing == Set(AgentInfo.ids))
        center.receive(quota, at: now)
        precondition(center.snapshots["codex"]?.windows == [item])
        center.tick(at: now.addingTimeInterval(25))
        precondition(calls == AgentInfo.ids)
        center.tick(at: now.addingTimeInterval(32))
        precondition(calls == AgentInfo.ids + ["codex"])
        let error = QuotaSnapshot(
            provider: "codex", status: "unavailable", message: "未能刷新", checkedAt: 1_760_000_032, windows: [])
        center.receive(error, at: now.addingTimeInterval(32))
        let previous = center.snapshots["codex"]!
        precondition(!previous.isLive && previous.windows == [item] && previous.checkedAt == quota.checkedAt)
        let logout = QuotaSnapshot(provider: "codex", status: "login", checkedAt: 1_760_000_033, windows: [])
        center.receive(logout, at: now.addingTimeInterval(33))
        precondition(center.snapshots["codex"]?.windows.isEmpty == true)
        center.tick(at: now.addingTimeInterval(90))
        precondition(center.refreshing.isEmpty)
        center.taskFinished("codex", at: now.addingTimeInterval(91))
        center.tick(at: now.addingTimeInterval(97))
        precondition(calls == AgentInfo.ids + ["codex", "codex"])
        center.stop()
        center.tick(at: now.addingTimeInterval(300))
        precondition(center.refreshing.isEmpty && calls.count == AgentInfo.ids.count + 2)

        let raw =
            #"{"provider":"deepseek","status":"ok","checkedAt":1760000000,"windows":[{"label":"人民币","detail":"¥12.34"},{"label":"美元","detail":"$0.00"}]}"#
        let balance = try JSONDecoder().decode(QuotaSnapshot.self, from: Data(raw.utf8))
        precondition(balance.windows.allSatisfy { $0.percent == nil && $0.resetsAt == nil })
        let amounts = ["¥12.34", "$0.00"]
        precondition(balance.windows.compactMap(\.detail) == amounts)
        precondition(balance.windows.compactMap { $0.balanceText(for: balance.provider, at: now) } == amounts)
        precondition(QuotaWindow(label: "每周", detail: "仅供参考").balanceText(for: "codex", at: now) == nil)
        precondition(QuotaWindow(label: "人民币", detail: "  ").balanceText(for: "deepseek", at: now) == nil)

        calls.removeAll()
        center.setProviders(["codex", "codex", "unknown"], at: now)
        center.start(at: now) { calls.append($0) }
        precondition(calls == ["codex"] && center.providers == calls)
        center.setProviders(["codex", "deepseek"], at: now)
        center.receive(balance, at: now)
        center.setProviders(["deepseek"], at: now)
        center.receive(quota, at: now)
        center.taskFinished("codex", at: now)
        center.tick(at: now.addingTimeInterval(10))
        precondition(center.snapshots == ["deepseek": balance] && center.refreshing.isEmpty)
        precondition(calls == ["codex", "deepseek"])

        center.refresh(at: now)
        center.reset("deepseek", at: now)
        precondition(center.snapshots.isEmpty && center.refreshing == ["deepseek"])
        precondition(calls == ["codex", "deepseek", "deepseek", "deepseek"])
        center.setProviders([], at: now)
        center.receive(balance, at: now)
        center.reset("deepseek", at: now)
        center.refresh(at: now)
        center.tick(at: now.addingTimeInterval(900))
        precondition(center.snapshots.isEmpty && center.refreshing.isEmpty && calls.count == 4)
        center.setProviders(["grok"], at: now)
        precondition(calls.count == 5 && calls.last == "grok")

        // A count-only result must remain visible even when a different window resets.
        let countOnly = """
            {"provider":"grok","status":"ok","checkedAt":1760000000,"windows":[
                {"label":"每日","detail":"剩余 3 次","resetsAt":1760000030},
                {"label":"每周","detail":" 剩余 0 次 ","resetsAt":1760000090}]}
            """
        let grok = try JSONDecoder().decode(QuotaSnapshot.self, from: Data(countOnly.utf8))
        center.receive(grok, at: now)
        precondition(grok.windows.allSatisfy { $0.percent == nil })
        func counts(at date: Date) -> [String] {
            center.snapshots["grok"]?.windows.compactMap { $0.balanceText(for: "grok", at: date) } ?? []
        }
        precondition(counts(at: now) == ["剩余 3 次", "剩余 0 次"])
        precondition(counts(at: now.addingTimeInterval(30)) == ["剩余 0 次"])
        center.tick(at: now.addingTimeInterval(31))
        precondition(calls.count == 6 && center.refreshing == ["grok"])
        let failed = QuotaSnapshot(provider: "grok", status: "limited", checkedAt: 1_760_000_032, windows: [])
        center.receive(failed, at: now.addingTimeInterval(32))
        precondition(counts(at: now.addingTimeInterval(32)) == ["剩余 0 次"])
        precondition(counts(at: now.addingTimeInterval(90)).isEmpty)
        print("Quota checks passed: IPC, expiry, refresh, provider switches, key replacement, balances and counts")
    }
}

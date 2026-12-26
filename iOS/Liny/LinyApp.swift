import SwiftUI

@main
struct LinyApp: App {
    @StateObject private var store: PhoneStore
    @Environment(\.scenePhase) private var phase

    init() {
        #if DEBUG && targetEnvironment(simulator)
            // UI tests use the same client and Keychain logic with an isolated service and a loopback relay.
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-local-relay") {
                let domain = "cn.laolin.minicode.ios.testing"
                let vault = KeychainVault(service: domain)
                let preferences = UserDefaults(suiteName: domain)!
                if arguments.contains("-reset-test-device") {
                    try? vault.save(nil)
                    preferences.removePersistentDomain(forName: domain)
                }
                _store = StateObject(
                    wrappedValue: PhoneStore(
                        api: LinkClient(origin: URL(string: "http://127.0.0.1:18973")!), vault: vault,
                        preferences: preferences))
                return
            }
        #endif
        _store = StateObject(wrappedValue: PhoneStore())
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if store.paired {
                    InboxView()
                } else {
                    PairingView()
                }
            }
            .environmentObject(store)
            .defaultAppStorage(store.preferences)
            .task(id: PollKey(active: phase == .active && store.paired, sid: store.currentSessionID)) {
                if phase == .active, store.paired { await store.poll() }
            }
        }
    }
    private struct PollKey: Equatable {
        let active: Bool
        let sid: String?
    }
}

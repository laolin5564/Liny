import SwiftUI

@main
struct LinyApp: App {
    @UIApplicationDelegateAdaptor(HomeShortcutAppDelegate.self) private var shortcutDelegate
    @StateObject private var store: PhoneStore
    @Environment(\.scenePhase) private var phase

    init() {
        #if DEBUG && targetEnvironment(simulator)
            // UI tests use the same client and Keychain logic with an isolated service and a loopback relay.
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-local-relay") {
                // Simulate a cold SpringBoard delivery only for the isolated UI-test client.
                if let type = ProcessInfo.processInfo.environment["LINY_TEST_HOME_SHORTCUT"],
                    let route = HomeShortcut(rawValue: type)
                {
                    HomeShortcutRouter.shared.accept(route.item)
                }
                let domain = "cn.laolin.minicode.ios.testing"
                let vault = KeychainVault(service: domain)
                let preferences = UserDefaults(suiteName: domain)!
                if arguments.contains("-reset-test-device") {
                    try? vault.save(nil)
                    preferences.removePersistentDomain(forName: domain)
                }
                let origin = URL(string: "http://127.0.0.1:18973")!
                let client = arguments.contains("-offline-test-device")
                    ? LinkClient(origin: origin, exchange: { _ in throw URLError(.notConnectedToInternet) })
                    : LinkClient(origin: origin)
                _store = StateObject(
                    wrappedValue: PhoneStore(api: client, vault: vault, preferences: preferences))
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
            .onChange(of: phase, initial: true) { _, phase in
                if phase == .active { store.retryLockedPairing() }
                if phase == .background { store.prepareReceiptCheckOnReturn() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) {
                _ in store.retryLockedPairing()
            }
            .onChange(of: HomeShortcut.menu(for: store), initial: true) { _, items in
                guard let items else { return }
                HomeShortcutRouter.shared.setPaired(store.paired)
                UIApplication.shared.shortcutItems = items.map { $0.item }
            }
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

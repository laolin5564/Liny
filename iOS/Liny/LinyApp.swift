import SwiftUI

@main
struct LinyApp: App {
    @UIApplicationDelegateAdaptor(HomeShortcutAppDelegate.self) private var shortcutDelegate
    @StateObject private var directory: ComputerDirectory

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
                    ComputerDirectory.resetTestVault(service: domain, preferences: preferences)
                    try? vault.save(nil)
                    preferences.removePersistentDomain(forName: domain)
                }
                let origin = URL(string: "http://127.0.0.1:18973")!
                let client = arguments.contains("-offline-test-device")
                    ? LinkClient(origin: origin, exchange: { _ in throw URLError(.notConnectedToInternet) })
                    : LinkClient(origin: origin)
                _directory = StateObject(wrappedValue: ComputerDirectory(
                    service: domain, preferences: preferences, api: client))
                return
            }
        #endif
        _directory = StateObject(wrappedValue: ComputerDirectory())
    }

    var body: some Scene {
        WindowGroup {
            ComputerRoot(store: directory.current.store, directory: directory)
                .id(directory.current.id)
        }
    }
}

private struct ComputerRoot: View {
    @ObservedObject var store: PhoneStore
    @ObservedObject var directory: ComputerDirectory
    @Environment(\.scenePhase) private var phase

    var body: some View {
            Group {
                if store.paired {
                    InboxView(computers: directory)
                } else {
                    VStack {
                        if directory.hosts.contains(where: { $0.store.paired }) {
                            Button("返回已配对的电脑") { directory.returnToPaired() }
                                .padding(.top)
                        }
                        PairingView()
                    }
                }
            }
            .environmentObject(store)
            .defaultAppStorage(store.preferences)
            .onChange(of: phase, initial: true) { _, phase in
                if phase == .active { directory.retryLockedPairings() }
                if phase == .background { store.prepareReceiptCheckOnReturn() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) {
                _ in directory.retryLockedPairings()
            }
            .onChange(of: store.paired) { _, paired in
                if !paired { directory.returnToPaired() }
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
    private struct PollKey: Equatable {
        let active: Bool
        let sid: String?
    }
}

// Every pairing owns a store for its entire lifetime. A delayed reply retains
// that store even when the visible computer changes. Keep the original service
// and defaults for the first phone installation so upgrades need no token copy.
@MainActor final class ComputerDirectory: ObservableObject {
    struct Host: Identifiable {
        let id: String
        let store: PhoneStore
    }

    private static let idsKey = "liny.computers.v1"
    private static let currentKey = "liny.currentComputer.v1"
    private let settings: UserDefaults
    private let create: (String) -> PhoneStore
    @Published private(set) var hosts: [Host]
    @Published private(set) var current: Host
    @Published private(set) var names: [String: String]
    private static let namesKey = "liny.computerNames.v1"

    convenience init(service: String = KeychainVault().service, preferences: UserDefaults = .standard,
                     api: PhoneAPI = LinkClient()) {
        self.init(settings: preferences) { id in
            let domain = id.isEmpty ? service : service + "." + id
            return PhoneStore(api: api, vault: KeychainVault(service: domain),
                              preferences: id.isEmpty ? preferences : UserDefaults(suiteName: domain)!,
                              draftRoot: id.isEmpty ? nil : URL.applicationSupportDirectory
                                  .appendingPathComponent("LinyDrafts.v1." + id, isDirectory: true))
        }
    }

    init(settings: UserDefaults, create: @escaping (String) -> PhoneStore) {
        self.settings = settings
        self.create = create
        names = settings.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        let ids = settings.stringArray(forKey: Self.idsKey) ?? []
        var seen = Set<String>()
        let loaded = ([""] + ids.filter { UUID(uuidString: $0) != nil && seen.insert($0).inserted })
            .map { Host(id: $0, store: create($0)) }
        hosts = loaded
        let selected = settings.string(forKey: Self.currentKey) ?? ""
        current = loaded.first { $0.id == selected && ($0.store.paired || $0.store.needsAddress || $0.store.awaitingProtectedData) }
            ?? loaded.first { $0.store.paired || $0.store.needsAddress } ?? loaded[0]
    }

    func retryLockedPairings() {
        for host in hosts { host.store.retryLockedPairing() }
        if !current.store.paired && !current.store.needsAddress { returnToPaired() }
    }

    func returnToPaired() {
        if let host = hosts.first(where: { $0.store.paired }) { select(host) }
    }

    func name(_ host: Host) -> String {
        if let name = names[host.id], !name.isEmpty { return name }
        let n = (hosts.firstIndex { $0.id == host.id } ?? 0) + 1
        let address = host.store.address.flatMap { URL(string: $0)?.host }
        return "电脑 \(n)" + (address.map { " · " + $0 } ?? "")
    }

    func rename(_ host: Host, _ name: String) {
        names[host.id] = name.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.set(names, forKey: Self.namesKey)
    }

    func slotForPairing() -> Host {
        // Reuse abandoned scans but never an inaccessible or legacy pairing.
        if let empty = hosts.first(where: {
            !$0.store.paired && !$0.store.needsAddress && !$0.store.awaitingProtectedData &&
                !$0.store.pairing && $0.store.issue.isEmpty && $0.id != current.id
        }) {
            rename(empty, "")
            return empty
        }
        let id = UUID().uuidString
        let host = Host(id: id, store: create(id))
        hosts.append(host)
        settings.set(hosts.map(\.id).filter { !$0.isEmpty }, forKey: Self.idsKey)
        return host
    }

    func select(_ host: Host, session: Session? = nil) {
        guard host.store.paired, hosts.contains(where: { $0.store === host.store }) else { return }
        if let session {
            guard host.store.catalog?.sessions.contains(where: { $0.id == session.id && $0.pid == session.pid }) == true else { return }
        }
        if current.id != host.id { current.store.path = [] }
        host.store.path = session.map { [.session($0.id)] } ?? []
        settings.set(host.id, forKey: Self.currentKey)
        current = host
    }

    #if DEBUG && targetEnvironment(simulator)
    static func resetTestVault(service: String, preferences: UserDefaults) {
        for id in preferences.stringArray(forKey: idsKey) ?? [] where UUID(uuidString: id) != nil {
            let domain = service + "." + id
            try? KeychainVault(service: domain).save(nil)
            preferences.removePersistentDomain(forName: domain)
        }
    }
    #endif
}

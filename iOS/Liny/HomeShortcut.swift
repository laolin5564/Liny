import SwiftUI
import UIKit

// SpringBoard can keep these items after the process exits. They contain no
// project, question, draft or pairing data and never represent a send action.
enum HomeShortcut: String, CaseIterable {
    case questions = "cn.laolin.minicode.ios.questions"
    case compose = "cn.laolin.minicode.ios.compose"
    case drafts = "cn.laolin.minicode.ios.drafts"

    var title: String {
        switch self {
        case .questions: "等我回答"
        case .compose: "写新任务"
        case .drafts: "本机草稿"
        }
    }

    @MainActor var item: UIApplicationShortcutItem {
        let symbol = switch self {
        case .questions: "questionmark.bubble"
        case .compose: "square.and.pencil"
        case .drafts: "doc.text"
        }
        return UIApplicationShortcutItem(
            type: rawValue, localizedTitle: title, localizedSubtitle: nil,
            icon: UIApplicationShortcutIcon(systemImageName: symbol), userInfo: nil)
    }

    // An unreadable Keychain does not mean that the device is unpaired.
    @MainActor static func menu(for store: PhoneStore) -> [Self]? {
        guard !store.awaitingProtectedData else { return nil }
        return menu(paired: store.paired, hasDrafts: store.hasLocalDrafts)
    }

    static func menu(paired: Bool, hasDrafts: Bool) -> [Self] {
        guard paired else { return [] }
        return hasDrafts ? [.questions, .compose, .drafts] : [.questions, .compose]
    }

    // A per-question deep link already displays the full queue. Preserve
    // its selected card and avoid a growing stack on repeat invocations.
    static func questionPath(from path: [PhoneRoute]) -> [PhoneRoute] {
        if let index = path.lastIndex(where: {
            switch $0 {
            case .questions(nil), .question: true
            default: false
            }
        }) {
            return Array(path[...index])
        }
        return path + [.questions(nil)]
    }
}

@MainActor final class HomeShortcutRouter: ObservableObject {
    static let shared = HomeShortcutRouter()
    @Published private(set) var pending: HomeShortcut?
    // A cold launch may receive the item before SwiftUI reads the Keychain.
    private var paired: Bool?
    private weak var sourceScene: UIWindowScene?

    // A transcript can present its own file, image or team editor outside
    // InboxView's sheet binding. Leave that editor in place as well.
    var hasPresentation: Bool {
        sourceScene?.keyWindow?.rootViewController?.presentedViewController != nil
    }

    func setPaired(_ value: Bool) {
        paired = value
        if !value { clear() }
    }

    @discardableResult
    func accept(_ item: UIApplicationShortcutItem, in scene: UIWindowScene? = nil) -> Bool {
        guard paired != false, let shortcut = HomeShortcut(rawValue: item.type) else { return false }
        sourceScene = scene
        pending = shortcut
        return true
    }

    // Never replace a presented editor. A different destination waits for
    // dismissal, while tapping the same editor again just resumes it.
    func take(active: Bool, paired: Bool, hasSheet: Bool, visible: HomeShortcut?) -> HomeShortcut? {
        guard let pending else { return nil }
        if !paired || pending == visible {
            clear()
            return nil
        }
        guard active, !hasSheet else { return nil }
        clear()
        return pending
    }

    func clear() {
        sourceScene = nil
        if pending != nil { pending = nil }
    }
}

@MainActor final class HomeShortcutAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = HomeShortcutSceneDelegate.self
        return configuration
    }
}

@MainActor final class HomeShortcutSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(
        _ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions
    ) {
        if let item = connectionOptions.shortcutItem { HomeShortcutRouter.shared.accept(item) }
    }

    func windowScene(
        _ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(HomeShortcutRouter.shared.accept(shortcutItem, in: windowScene))
    }
}

struct HomeShortcutNotice: View {
    @ObservedObject var shortcuts: HomeShortcutRouter
    var visible: HomeShortcut?
    var resume: (() -> Void)?

    var body: some View {
        if let next = shortcuts.pending, next != visible {
            HStack {
                if let resume {
                    Button("打开「\(next.title)」", action: resume)
                } else {
                    Text("关闭后打开「\(next.title)」")
                }
                Spacer()
                Button("取消跳转") { shortcuts.clear() }
            }
            .font(.subheadline).frame(minHeight: 44).padding(.horizontal).background(.bar)
        }
    }
}

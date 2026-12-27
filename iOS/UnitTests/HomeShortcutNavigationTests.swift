import UIKit
import XCTest

@testable import Liny

final class HomeShortcutNavigationTests: XCTestCase {
    @MainActor func testMenuContainsOnlyAvailableRoutesAndNoPrivatePayloads() async {
        XCTAssertTrue(HomeShortcut.menu(paired: false, hasDrafts: true).isEmpty)
        XCTAssertEqual(HomeShortcut.menu(paired: true, hasDrafts: false), [.questions, .compose])
        let shortcuts = HomeShortcut.menu(paired: true, hasDrafts: true)
        XCTAssertEqual(shortcuts, [.questions, .compose, .drafts])
        XCTAssertEqual(shortcuts.map { $0.item.localizedTitle }, ["等我回答", "写新任务", "本机草稿"])
        for shortcut in shortcuts {
            XCTAssertEqual(shortcut.item.type, shortcut.rawValue)
            XCTAssertNil(shortcut.item.userInfo)
            XCTAssertNil(shortcut.item.localizedSubtitle)
        }
    }

    @MainActor func testColdLaunchWaitsForActivationAndConsumesOnlyOnce() async {
        let router = HomeShortcutRouter()
        XCTAssertTrue(router.accept(HomeShortcut.questions.item))
        router.setPaired(true)
        XCTAssertNil(router.take(active: false, paired: true, hasSheet: false, visible: nil))
        XCTAssertEqual(router.pending, .questions)
        XCTAssertEqual(router.take(active: true, paired: true, hasSheet: false, visible: nil), .questions)
        XCTAssertNil(router.take(active: true, paired: true, hasSheet: false, visible: nil))
    }

    @MainActor func testOldPairingAndUnknownSystemItemsCannotCarryIntoAnotherPairing() async {
        let router = HomeShortcutRouter()
        XCTAssertTrue(router.accept(HomeShortcut.compose.item))
        router.setPaired(false)
        XCTAssertNil(router.pending)
        XCTAssertFalse(router.accept(HomeShortcut.questions.item))
        router.setPaired(true)
        let unknown = UIApplicationShortcutItem(
            type: "unknown", localizedTitle: "写新任务", localizedSubtitle: nil, icon: nil, userInfo: nil)
        XCTAssertFalse(router.accept(unknown))
        XCTAssertNil(router.take(active: true, paired: true, hasSheet: false, visible: nil))
        XCTAssertTrue(router.accept(HomeShortcut.drafts.item))
        XCTAssertNil(router.take(active: true, paired: false, hasSheet: false, visible: nil))
        XCTAssertNil(router.pending)
    }

    @MainActor func testAnOpenComposerIsNeverReplacedOrReopened() async {
        let router = HomeShortcutRouter()
        router.setPaired(true)
        router.accept(HomeShortcut.compose.item)
        XCTAssertNil(router.take(active: true, paired: true, hasSheet: true, visible: .compose))
        XCTAssertNil(router.pending)
        router.accept(HomeShortcut.questions.item)
        XCTAssertNil(router.take(active: true, paired: true, hasSheet: true, visible: .compose))
        router.accept(HomeShortcut.drafts.item)
        XCTAssertNil(router.take(active: true, paired: true, hasSheet: true, visible: .compose))
        XCTAssertEqual(router.take(active: true, paired: true, hasSheet: false, visible: nil), .drafts)
        XCTAssertNil(router.pending)
        router.accept(HomeShortcut.questions.item)
        XCTAssertNil(router.take(active: true, paired: true, hasSheet: true, visible: nil))
        router.clear()
        XCTAssertNil(router.take(active: true, paired: true, hasSheet: false, visible: nil))
    }

    func testQuestionShortcutKeepsTheActiveCardAndNeverStacksQueues() {
        let card = PhoneRoute.question(QuestionKey(jid: "example-job", id: "example-question"))
        let project = PhoneRoute.project("example-project")
        let session = PhoneRoute.session("example-session")
        XCTAssertEqual(HomeShortcut.questionPath(from: []), [.questions(nil)])
        XCTAssertEqual(HomeShortcut.questionPath(from: [project, session]), [project, session, .questions(nil)])
        XCTAssertEqual(HomeShortcut.questionPath(from: [.questions(nil), session]), [.questions(nil)])
        XCTAssertEqual(HomeShortcut.questionPath(from: [project, card]), [project, card])
        XCTAssertEqual(HomeShortcut.questionPath(from: [card, session]), [card])
        let scoped = PhoneRoute.questions("example-project")
        XCTAssertEqual(HomeShortcut.questionPath(from: [project, scoped]), [project, scoped, .questions(nil)])
    }
}

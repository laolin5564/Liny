import UIKit
import XCTest

/// Run the same tests on a small and a large iPhone simulator. This dedicated
/// read-only pairing has two long, identical folder and task names.
@MainActor
final class InboxLayoutTests: XCTestCase {
    private let app = XCUIApplication()
    private let projectPrefix = String(repeating: "a", count: 9)
    private let failure = "inbox.failure." + String(repeating: "1", count: 32) + "." + String(repeating: "3", count: 32)
    private let review = "inbox.review." + String(repeating: "2", count: 32) + "." + String(repeating: "4", count: 32)

    private func launch(reset: Bool = false, large: Bool = false, offline: Bool = false, questions: Bool = false) {
        let size: UIContentSizeCategory = large ? .accessibilityExtraExtraExtraLarge : .large
        app.launchArguments = [
            "-local-relay", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-UIPreferredContentSizeCategoryName", size.rawValue,
        ]
        if reset { app.launchArguments.append("-reset-test-device") }
        if offline { app.launchArguments.append("-offline-test-device") }
        app.launchEnvironment["LINY_TEST_HOME_SHORTCUT"] = questions ? "cn.laolin.minicode.ios.questions" : nil
        app.launch()
    }

    private func pair() {
        continueAfterFailure = false
        if XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
        launch(reset: true)
        find("pair.manual").tap()
        let link = find("pair.link")
        link.tap()
        link.typeText("http://127.0.0.1:18973/#pair=bW1tbW1tbW1tbW1tbW1tbW1tbW1tbW1tbW1tbW1tbW0")
        find("pair.connect").tap()
        _ = find(failure)
    }

    private func find(_ id: String) -> XCUIElement {
        let item = app.descendants(matching: .any)[id].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10), "没有出现 \(id)")
        return item
    }

    // In a List, exists may be true for an element just outside the viewport.
    // A small drag avoids flinging past an entire row on the short display.
    private func reachable(_ id: String) -> XCUIElement {
        let item = app.descendants(matching: .any)[id].firstMatch
        for _ in 0..<12 {
            if item.exists && item.isHittable { break }
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.79))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.37))
            from.press(forDuration: 0.08, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTAssertTrue(item.exists && item.isHittable, "滑动后仍无法触及 \(id)")
        assertWithinWidth(item)
        return item
    }

    private func assertWithinWidth(_ item: XCUIElement) {
        let frame = item.frame
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertGreaterThanOrEqual(frame.minX, app.frame.minX - 1)
        XCTAssertLessThanOrEqual(frame.maxX, app.frame.maxX + 1)
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "\(name)-\(Int(app.frame.width))x\(Int(app.frame.height))"
        image.lifetime = .keepAlways
        add(image)
    }

    private func assertSource(_ row: XCUIElement, _ number: Int) {
        let source = row.value as? String ?? ""
        XCTAssertTrue(source.contains("旅行手记与离线照片归档 · " + projectPrefix + String(number)), source)
        XCTAssertFalse(source.contains(projectPrefix + String(3 - number)), source)
    }

    func testIgnoreReminderUpdatesCountsAndCanBeRestoredAfterRelaunch() {
        pair()
        let first = find(failure)
        let other = find(review)
        capture("忽略前")
        find("ignore." + failure).tap()
        XCTAssertTrue(first.waitForNonExistence(timeout: 4))
        XCTAssertTrue(other.exists)
        XCTAssertTrue(app.buttons["待处理 1"].waitForExistence(timeout: 4))
        launch()
        _ = find(review)
        XCTAssertFalse(first.exists)
        capture("忽略后")
        app.buttons["待处理 1"].tap()
        let second = find("session.open." + String(repeating: "2", count: 32))
        second.swipeLeft()
        app.buttons["忽略"].firstMatch.tap()
        _ = find("filter.reset")
        find("filter.reset").tap()
        let pid = projectPrefix + "1" + String(repeating: "0", count: 22)
        reachable("project.open." + pid).tap()
        find("session.open." + String(repeating: "1", count: 32)).press(forDuration: 0.8)
        find("恢复提醒").tap()
        XCTAssertTrue(app.buttons["待处理 1"].waitForExistence(timeout: 5))
    }

    func testCompactActionsKeepOriginAndOpenTheMatchingThread() {
        pair()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let first = find(failure)
        let second = find(review)
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(first.label.contains("失败"))
        XCTAssertTrue(second.label.contains("待审"))
        assertSource(first, 1)
        assertSource(second, 2)
        XCTAssertTrue((second.value as? String)?.contains("手写批注") == true)
        assertWithinWidth(first)
        assertWithinWidth(second)
        capture("同名项目横屏")
        XCTAssertLessThanOrEqual(first.frame.maxY, second.frame.minY + 1, "同名项目不能挤进省略任务标题的并排按钮")
        reachable(review).tap()
        XCTAssertTrue(find("thread.title").label.contains(projectPrefix + "2"))
    }

    func testLargeTitlesResumeAndEmptyProject() {
        pair()
        let normalHeight = find(failure).frame.height
        capture("同名项目标准字号")
        launch(large: true)
        let first = find(failure)
        assertSource(first, 1)
        assertWithinWidth(first)
        XCTAssertGreaterThan(first.frame.height, normalHeight)
        capture("同名项目最大字号")
        assertSource(reachable(review), 2)
        _ = reachable("filter.menu")
        for number in 1...2 {
            let pid = projectPrefix + String(number) + String(repeating: "0", count: 22)
            let resume = reachable("project.resume." + pid)
            assertSource(resume, number)
            XCTAssertTrue(resume.label.contains("续聊"))
            capture("最大字号续聊\(number)")
        }
        reachable("project.open." + String(repeating: "f", count: 32)).tap()
        _ = find("project.compose")
        let create = reachable("project.firstTask")
        capture("最大字号空项目")
        create.tap()
        XCTAssertTrue(find("newTask.project").label.contains("空白手记"))
    }

    func testOfflineColdStartAndEmptyQuestionsAreDistinct() {
        pair()
        launch(large: true, offline: true)
        let retry = find("inbox.retry")
        XCTAssertFalse(app.descendants(matching: .any)["questions.empty"].firstMatch.exists)
        XCTAssertFalse(app.buttons["inbox.compose"].firstMatch.isEnabled)
        _ = reachable("inbox.retry")
        capture("最大字号断线")
        retry.tap()
        XCTAssertTrue(retry.wait(for: \.isHittable, toEqual: true, timeout: 8))
        launch(large: true, questions: true)
        let empty = find("questions.empty")
        assertWithinWidth(empty)
        XCTAssertFalse(app.descendants(matching: .any)["inbox.retry"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["questions.loading"].firstMatch.exists)
        capture("最大字号已同步无待答")
    }
}

import UIKit
import XCTest

/// Run on an iPhone simulator with iOS/check.sh. This pairing has its own read-only
/// workspace. The progress label changes only after a new last-turn payload arrives.
@MainActor
final class ReadingPositionTests: XCTestCase {
    private let app = XCUIApplication()
    private var latest: XCUIElement { app.buttons["thread.latest"] }
    private var progress: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "校对进度 ")).firstMatch
    }

    private struct Anchor {
        let text: String
        let frame: CGRect
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func element(_ id: String) -> XCUIElement {
        let item = app.descendants(matching: .any)[id].firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10), "缺少 \(id)")
        return item
    }

    private func open(reset: Bool, size: UIContentSizeCategory = .large) {
        continueAfterFailure = false
        if reset, XCUIDevice.shared.orientation != .portrait {
            XCUIDevice.shared.orientation = .portrait
        }
        app.launchArguments = [
            "-local-relay", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-UIPreferredContentSizeCategoryName", size.rawValue,
        ]
        if reset { app.launchArguments.append("-reset-test-device") }
        app.launch()
        if reset {
            element("pair.manual").tap()
            let field = element("pair.link")
            field.tap()
            field.typeText("http://127.0.0.1:18973/#pair=PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0")
            element("pair.connect").tap()
        }
        let session = "session.open." + String(repeating: "7", count: 32)
        // Reopening the same paired app may already restore the project or conversation.
        if reset || !progress.waitForExistence(timeout: 2) {
            if !app.descendants(matching: .any)[session].firstMatch.exists {
                element("project.open." + String(repeating: "6", count: 32)).tap()
            }
            element(session).tap()
        }
        XCTAssertTrue(progress.waitForExistence(timeout: 15))
    }

    private func waitForNextParagraph(after old: String) {
        let changed = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@ AND label != %@", "校对进度 ", old)
        ).firstMatch
        XCTAssertTrue(changed.waitForExistence(timeout: 12), "尚未收到 \(old) 之后的末轮增长")
    }

    private func checkLatest() {
        let version = progress.label.dropFirst("校对进度 ".count)
        let end = app.staticTexts["新增段落 " + String(version)]
        XCTAssertTrue(end.waitForExistence(timeout: 8))
        XCTAssertTrue(end.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertLessThanOrEqual(end.frame.maxY, progress.frame.minY)
        XCTAssertTrue(latest.waitForNonExistence(timeout: 5))
    }

    private func readEarlier() throws -> Anchor {
        checkLatest()
        let top = app.navigationBars.firstMatch.frame.maxY
        let height = progress.frame.minY - top
        let origin = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
        let start = origin.withOffset(CGVector(dx: app.frame.midX, dy: top + height * 0.18))
        let finish = origin.withOffset(CGVector(dx: app.frame.midX, dy: top + height * 0.78))
        // A short controlled drag avoids the interactive keyboard and momentum.
        // Find an actual line near the top that will still fit above the keyboard.
        let lines = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "原句 499"))
        for _ in 0..<3 {
            start.press(forDuration: 0.05, thenDragTo: finish, withVelocity: .slow, thenHoldForDuration: 0.15)
            guard latest.waitForExistence(timeout: 3), latest.isHittable else { continue }
            for line in lines.allElementsBoundByIndex {
                let rect = line.frame
                if rect.minY >= top + 3, rect.maxY <= top + 125, line.isHittable {
                    let anchor = Anchor(text: line.label, frame: rect)
                    capture("上翻阅读 " + anchor.text)
                    return anchor
                }
            }
        }
        return try XCTUnwrap(nil as Anchor?, "上翻后找不到可见的旧段落")
    }

    private func checkReading(_ anchor: Anchor, stage: String, sameOffset: Bool = true) {
        let line = app.staticTexts[anchor.text]
        XCTAssertTrue(line.waitForExistence(timeout: 6), "\(stage) 丢失 \(anchor.text)")
        XCTAssertTrue(line.wait(for: \.isHittable, toEqual: true, timeout: 5), "\(stage) 原句已不可见")
        XCTAssertGreaterThanOrEqual(line.frame.minY, app.navigationBars.firstMatch.frame.maxY - 1, stage)
        XCTAssertLessThanOrEqual(line.frame.maxY, progress.frame.minY + 1, stage)
        if sameOffset {
            XCTAssertEqual(line.frame.minY, anchor.frame.minY, accuracy: anchor.frame.height / 2, stage)
        }
        XCTAssertTrue(latest.isHittable, "\(stage) 丢失回到最新入口")
        capture(stage + " " + anchor.text)
    }

    private func background() {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 4) || app.state == .runningBackgroundSuspended)
    }

    func testGrowthAndResumeDoNotPullReaderToLatest() throws {
        open(reset: true)
        let anchor = try readEarlier()
        waitForNextParagraph(after: progress.label)
        checkReading(anchor, stage: "上翻后末轮增长")
        let previous = progress.label
        background()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
        waitForNextParagraph(after: previous)
        checkReading(anchor, stage: "切回前台收到更新")
        latest.tap()
        checkLatest()
        waitForNextParagraph(after: progress.label)
        checkLatest()
        capture("主动回到最新后继续跟随")
    }

    func testKeyboardResizeDuringGrowthKeepsEarlierParagraph() throws {
        open(reset: true)
        let anchor = try readEarlier()
        let before = progress.frame.minY
        let input = element("reply.prompt")
        input.tap()
        let dismiss = element("reply.dismissKeyboard")
        let keyboard = app.keyboards.firstMatch
        try XCTSkipUnless(keyboard.waitForExistence(timeout: 4), "模拟器未显示软键盘，无法验证视口缩小")
        input.typeText("061")
        // With a virtual hardware keyboard attached on iOS 26 simulators, tapping
        // the text view leaves UIKeyboard minimized off-screen (exists == true,
        // isHittable == false) until typing raises it onto the screen.
        _ = keyboard.wait(for: \.isHittable, toEqual: true, timeout: 4)
        XCTAssertLessThan(progress.frame.minY, before - 80)
        waitForNextParagraph(after: progress.label)
        checkReading(anchor, stage: "键盘升起时末轮增长", sameOffset: false)
        dismiss.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        waitForNextParagraph(after: progress.label)
        XCTAssertEqual(progress.frame.minY, before, accuracy: 3)
        XCTAssertEqual(input.value as? String, "061")
        checkReading(anchor, stage: "键盘收起后末轮增长")
    }

    func testLargerDynamicTypeOnReopenAndExplicitLatestClearsAnchor() throws {
        open(reset: true)
        let anchor = try readEarlier()
        waitForNextParagraph(after: progress.label)
        background()
        app.terminate()
        open(reset: false, size: .extraExtraExtraLarge)
        waitForNextParagraph(after: progress.label)
        checkReading(anchor, stage: "大字号重开原会话", sameOffset: false)
        XCTAssertGreaterThan(app.staticTexts[anchor.text].frame.height, anchor.frame.height + 2, "动态字号未实际变大")
        latest.tap()
        checkLatest()
        waitForNextParagraph(after: progress.label)
        background()
        app.terminate()
        open(reset: false)
        waitForNextParagraph(after: progress.label)
        checkLatest()
    }
}

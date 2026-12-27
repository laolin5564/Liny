import XCTest

// A real SpringBoard relaunch drops "-local-relay". Inject only the system's
// route type so every launch uses the simulator fixture and the same test vault.
@MainActor
final class HomeShortcutFlowTests: XCTestCase {
    private let app = XCUIApplication()

    private func open(_ item: String? = nil, reset: Bool = false, offline: Bool = false) {
        app.launchArguments = ["-local-relay", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if reset { app.launchArguments.append("-reset-test-device") }
        if offline { app.launchArguments.append("-offline-test-device") }
        app.launchEnvironment["LINY_TEST_HOME_SHORTCUT"] = item.map { "cn.laolin.minicode.ios." + $0 }
        app.launch()
    }

    private func find(_ id: String) -> XCUIElement {
        let element = app.descendants(matching: .any)[id].firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 10), "缺少 \(id)")
        return element
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "HomeShortcut-" + name
        image.lifetime = .keepAlways
        add(image)
    }

    private func pair() {
        find("pair.manual").tap()
        let link = find("pair.link")
        link.tap()
        link.typeText("http://127.0.0.1:18973/#pair=ERERERERERERERERERERERERERERERERERERERERERE")
        find("pair.connect").tap()
        XCTAssertTrue(find("inbox.compose").wait(for: \.isEnabled, toEqual: true, timeout: 8))
    }

    func testUnpairedLaunchDropsTheRouteAndPairedLaunchRestoresTheRightEditor() {
        continueAfterFailure = false
        open("compose", reset: true)
        pair()
        XCTAssertFalse(app.descendants(matching: .any)["newTask.prompt"].firstMatch.exists)

        open("compose")
        let request = find("newTask.prompt")
        request.tap()
        request.typeText("Request clarification")
        capture("Compose")
        find("newTask.send").tap()
        XCTAssertTrue(find("question.title").exists)

        open("questions")
        XCTAssertTrue(find("question.title").label.contains("导出为什么格式"))
        XCTAssertTrue(app.navigationBars["等我回答"].exists)
        capture("Questions")
        let answer = find("question.text")
        answer.tap()
        answer.typeText("PDF")
        find("question.answer").tap()
        XCTAssertTrue(find("questions.empty").exists)

        open("compose")
        let editor = find("newTask.prompt")
        editor.tap()
        editor.typeText("Keep this note")
        find("newTask.close").tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 6))

        // No shortcut and no catalog. The isolated test client rejects every exchange.
        open(offline: true)
        find("inbox.offlineDrafts").tap()
        let initial = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Keep this note")).firstMatch
        XCTAssertTrue(initial.waitForExistence(timeout: 8))
        initial.tap()
        let offline = find("draft.offline.text")
        XCTAssertEqual(offline.value as? String, "Keep this note")
        XCTAssertFalse(app.descendants(matching: .any)["draft.offline.resume"].firstMatch.exists)
        capture("Offline")
        offline.tap()
        offline.typeText("777")
        let revised = offline.value as? String
        XCTAssertTrue(revised?.contains("777") == true)

        // Kill the process while still editing and return to the live form, without sending.
        open("drafts")
        XCTAssertTrue(app.navigationBars["本机草稿"].waitForExistence(timeout: 8))
        let draft = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "777")).firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 8))
        capture("Drafts")
        draft.tap()
        XCTAssertEqual(find("draft.offline.text").value as? String, revised)
        find("draft.offline.resume").tap()
        XCTAssertEqual(find("newTask.prompt").value as? String, revised)
        capture("ResumeTask")
    }

    func testColdOfflineReplyReturnsToTheSameThreadAfterReconnect() {
        continueAfterFailure = false
        open(reset: true)
        pair()
        let thread = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "调整搜索栏间距")).firstMatch
        XCTAssertTrue(thread.waitForExistence(timeout: 8))
        thread.tap()
        let title = find("thread.title").label
        let input = find("reply.prompt")
        input.tap()
        input.typeText("Review 234")

        open(offline: true)
        find("inbox.offlineDrafts").tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Review 234")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        let editor = find("draft.offline.text")
        XCTAssertEqual(editor.value as? String, "Review 234")
        capture("OfflineReply")
        editor.tap()
        editor.typeText("888")
        let edited = editor.value as? String
        XCTAssertTrue(edited?.contains("888") == true)

        open("drafts")
        let saved = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "888")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        saved.tap()
        find("draft.offline.resume").tap()
        XCTAssertEqual(find("thread.title").label, title)
        XCTAssertEqual(find("reply.prompt").value as? String, edited)
        capture("ResumeReply")
    }
}

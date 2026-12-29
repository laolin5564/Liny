import XCTest

@MainActor
final class FlowTests: XCTestCase {
    private let app = XCUIApplication()

    private func launch(reset: Bool) {
        continueAfterFailure = false
        // A failed orientation assertion can interrupt Swift's defer cleanup.
        // Every fresh fixture starts in its own known layout.
        if reset, XCUIDevice.shared.orientation != .portrait { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-local-relay", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if reset { app.launchArguments.append("-reset-test-device") }
        app.launch()
    }

    @discardableResult private func find(_ id: String, file: StaticString = #filePath, line: UInt = #line)
        -> XCUIElement
    {
        let item = app.descendants(matching: .any)[id].firstMatch
        XCTAssertTrue(
            item.exists || item.waitForExistence(timeout: 8), "缺少 \(id)\n\(app.debugDescription)", file: file,
            line: line)
        return item
    }

    // The iOS 26 toolbar wraps a Button in a second, always-enabled
    // accessibility group with the same identifier. Inspect the control.
    private var newTaskSend: XCUIElement {
        let button = app.buttons["newTask.send"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        return button
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func row(_ title: String) -> XCUIElement {
        let item = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(item.exists || item.waitForExistence(timeout: 8), "缺少 \(title)\n\(app.debugDescription)")
        return item
    }

    private func selectScope(_ title: String) {
        _ = find("list.search")
        let menu = app.descendants(matching: .any)["filter.menu"].firstMatch
        if menu.exists { menu.tap() }
        // The toolbar has a separate “全部电脑” button. Match the whole
        // segmented-control label, including the count when present.
        let choice = app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(choice.exists || choice.waitForExistence(timeout: 8), app.debugDescription)
        choice.tap()
    }

    private func pair(liny2: Bool = false) {
        launch(reset: true)
        find("pair.manual").tap()
        submitPairingLink(liny2: liny2)
    }

    private func submitPairingLink(liny2: Bool) {
        let input = find("pair.link")
        input.tap()
        let code = liny2 ? "EhISEhISEhISEhISEhISEhISEhISEhISEhISEhISEhI" : "ERERERERERERERERERERERERERERERERERERERERERE"
        input.typeText("http://127.0.0.1:18973/#pair=" + code)
        find("pair.connect").tap()
        _ = row("随手记")
    }

    private func disconnect() {
        find("inbox.connection").tap()
        // The connection screen scrolls when the user has increased text size.
        if !app.buttons["connection.revoke"].waitForExistence(timeout: 1) { app.swipeUp() }
        find("connection.revoke").tap()
    }

    func testCameraFallbackAndInvalidLink() {
        launch(reset: true)
        let scan = find("pair.scan")
        capture("Pairing")
        scan.tap()
        // The scanner's fallback message is only present when the camera is unavailable.
        let back = app.navigationBars.buttons["取消"]
        XCTAssertTrue(back.waitForExistence(timeout: 6))
        back.tap()
        find("pair.manual").tap()
        let input = find("pair.link")
        input.tap()
        input.typeText("bad-link")
        find("pair.connect").tap()
        let issue = find("pair.issue")
        XCTAssertTrue(issue.label.contains("完整配对链接"), issue.label)
        XCTAssertTrue(find("pair.connect").isEnabled)
        let rescan = app.buttons.matching(NSPredicate(format: "identifier == 'pair.scan' AND label == '改用扫码'"))
            .firstMatch
        XCTAssertTrue(rescan.waitForExistence(timeout: 6) && rescan.isEnabled)
        // Correct the failed input in the same sheet without reading the secure field.
        app.buttons["清空输入"].tap()
        XCTAssertTrue(issue.waitForNonExistence(timeout: 6))
        XCTAssertFalse(find("pair.connect").isEnabled)
        submitPairingLink(liny2: false)
    }

    func testComputerDirectoryKeepsBothPairingsAcrossLaunchAndTaskSelection() {
        pair()
        find("inbox.computers").tap()
        find("computers.add").tap()
        find("pair.manual").tap()
        submitPairingLink(liny2: true)
        app.terminate()
        launch(reset: false)
        find("inbox.computers").tap()
        find("computers.filter")
        func task(_ number: Int) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                             "电脑 \(number)", "调整搜索栏间距")).firstMatch
        }
        XCTAssertTrue(task(1).waitForExistence(timeout: 8))
        XCTAssertTrue(task(2).waitForExistence(timeout: 8))
        task(1).tap()
        find("file.diff.SearchBar.swift")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        find("inbox.computers").tap()
        XCTAssertTrue(task(2).waitForExistence(timeout: 8))
        task(2).tap()
        find("file.diff.SearchBar.swift")
    }

    func testReviewAndReconnect() {
        pair()
        capture("Inbox")
        app.terminate()
        launch(reset: false)
        row("随手记").tap()
        find("project.compose")
        _ = row("审查离线同步逻辑")
        capture("Project")
        row("调整搜索栏间距").tap()
        find("file.diff.SearchBar.swift")
        capture("Discussion")
        find("file.diff.SearchBar.swift").tap()
        find("diff.wrap")
        capture("Diff")
        find("diff.wrap").tap()
        find("diff.done").tap()
        find("turn.apply").tap()
        find("turn.undo").tap()
        find("turn.apply")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        find("project.compose")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        row("检查图片缓存").tap()
        find("turn.cancel").tap()
        XCTAssertTrue(app.staticTexts["已停止"].waitForExistence(timeout: 6))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        disconnect()
        find("pair.scan")
    }

    func testUpdateConnectionKeepsThePairedDevice() {
        pair()
        find("inbox.connection").tap()
        find("connection.changeAddress").tap()
        let address = find("connection.address")
        address.tap()
        address.typeText("http://127.0.0.1:18973")
        find("connection.saveAddress").tap()
        find("connection.changeAddress")
        app.terminate()
        launch(reset: false)
        _ = row("随手记")
        disconnect()
        find("pair.scan")
    }

    func testParallelTaskAndFollowUp() {
        pair()
        find("inbox.compose").tap()
        let prompt = find("newTask.prompt")
        XCTAssertFalse(app.buttons["newTask.prompts"].exists)
        prompt.tap()
        prompt.typeText("Review SearchBar")
        capture("Compose")
        // The full settings row can lie underneath the keyboard accessory.
        // Use the visible, thumb-reachable control and verify no premature send.
        let people = find("newTask.quickRecipients")
        XCTAssertTrue(people.isHittable)
        people.tap()
        XCTAssertFalse(app.descendants(matching: .any)["reply.prompt"].exists)
        find("target.agent:claude").tap()
        capture("Recipients")
        find("targets.done").tap()
        find("newTask.send").tap()
        find("thread.peers")
        // Manual dispatch still opens the first recipient before any follow-up.
        XCTAssertTrue(app.staticTexts["Codex"].waitForExistence(timeout: 6), app.debugDescription)
        let input = find("reply.prompt")
        XCTAssertFalse(app.buttons["reply.prompts"].exists)
        input.tap()
        input.typeText("Again")
        let send = find("reply.send")
        capture("Reply")
        XCTAssertTrue(send.isHittable, app.debugDescription)
        send.tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "已收到补充说明")).firstMatch.waitForExistence(
                timeout: 8), app.debugDescription)
        find("thread.peers").tap()
        row("Claude").tap()
        find("reply.options")
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "已收到任务")).firstMatch.waitForExistence(
                timeout: 6))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        find("project.compose")
        _ = row("Review SearchBar")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        disconnect()
        find("pair.manual")
    }

    func testTeamPresetPreviewManualSwitchAndSummary() {
        pair()
        row("光影相册").tap()
        find("project.compose").tap()
        let manual = find("newTask.recipients").label
        XCTAssertTrue(manual.contains("Claude"), manual)
        find("newTask.teamPreset").tap()
        find("preset.review-synthesis").tap()
        XCTAssertTrue(find("newTask.summary").label.contains("并行后汇总"))
        XCTAssertTrue(find("newTask.member.0").label.contains("Claude"))
        XCTAssertTrue(find("newTask.member.2").label.contains("汇总评审意见"))
        XCTAssertFalse(app.descendants(matching: .any)["newTask.recipients"].exists)
        capture("TeamPreset")

        let prompt = find("newTask.prompt")
        prompt.tap()
        prompt.typeText("Review Album")
        find("newTask.teamPreset").tap()
        find("preset.manual").tap()
        XCTAssertEqual(find("newTask.recipients").label, manual)
        XCTAssertEqual(find("newTask.prompt").value as? String, "Review Album")
        find("newTask.teamPreset").tap()
        find("preset.review-synthesis").tap()
        find("newTask.summary")
        XCTAssertEqual(find("newTask.prompt").value as? String, "Review Album")
        find("newTask.send").tap()

        // Only the final recipient has this response. Opening the first member would fail here.
        find("thread.peers")
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "已汇总两份评审意见"))
                .firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(find("thread.title").label.contains("光影相册"))
        capture("TeamSummary")
        find("thread.team").tap()
        find("team.progress")
        capture("TeamOverview")
        find("team.usage").tap()
        XCTAssertTrue(app.navigationBars["用量与耗时"].waitForExistence(timeout: 6))
        capture("TeamUsage")
        back()
        find("team.close").tap()
        find("thread.peers").tap()
        row("Claude").tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "缩略图可以复用"))
                .firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        back()
        find("project.compose")
        _ = row("Review Album")
    }

    private func matchingID(_ prefix: String) -> XCUIElement {
        let item = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
            .firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 8), app.debugDescription)
        return item
    }

    private func containsText(_ text: String) {
        let item = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testLongConversationOpensAndReturnsToLatest() {
        pair()
        row("随手记").tap()
        row("导出带标签的笔记").tap()

        let composer = find("reply.options")
        let end = app.staticTexts["最后一篇笔记已导出。"]
        let latest = app.buttons["thread.latest"]
        // A tall final turn can exist in the accessibility tree with its last line offscreen.
        func checkEnd(line: UInt = #line) {
            XCTAssertTrue(end.waitForExistence(timeout: 8), app.debugDescription, line: line)
            XCTAssertTrue(end.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription, line: line)
            XCTAssertLessThanOrEqual(end.frame.maxY, composer.frame.minY, line: line)
            XCTAssertFalse(latest.exists, line: line)
        }
        checkEnd()
        let originalY = end.frame.maxY
        app.swipeDown()
        XCTAssertTrue(latest.waitForExistence(timeout: 5), app.debugDescription)
        // Scroll far enough to unmount the latest turn completely.
        app.swipeDown()
        app.swipeDown()
        XCTAssertTrue(latest.isHittable)
        XCTAssertFalse(end.exists && end.isHittable)
        latest.tap()
        checkEnd()
        XCTAssertEqual(end.frame.maxY, originalY, accuracy: 2)

        // Grow the same reply without sending a message (which would force a separate jump).
        let wrap = find("answer.code.wrap")
        XCTAssertTrue(wrap.isHittable)
        wrap.tap()
        XCTAssertEqual(wrap.value as? String, "已开启")
        checkEnd()
        XCTAssertEqual(end.frame.maxY, originalY, accuracy: 2)

        find("reply.prompt").tap()
        find("reply.dismissKeyboard")
        checkEnd()
        find("reply.dismissKeyboard").tap()
        checkEnd()
        XCTAssertEqual(end.frame.maxY, originalY, accuracy: 2)
    }

    func testRichReplyTable() {
        pair()
        row("光影相册").tap()
        row("核对照片导出结果").tap()

        let header = find("answer.cell.0.0")
        let result = find("answer.cell.0.1")
        let last = find("answer.cell.6.1")
        XCTAssertEqual(header.label, "检查项")
        XCTAssertEqual(result.label, "结果")
        XCTAssertEqual(find("answer.cell.2.1").label, "120 张")
        XCTAssertEqual(last.label, "通过")
        XCTAssertLessThanOrEqual(header.frame.maxX, result.frame.minX)
        XCTAssertLessThan(result.frame.maxY, last.frame.minY)
        containsText("照片已保存到")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "|---|---|")).firstMatch.exists)
        capture("RichTable")

        // Rich presentation must not change the original Markdown used for selection and sharing.
        find("reply.more").tap()
        find("reply.select").tap()
        let source = find("selection.text").value as? String
        XCTAssertTrue(source?.contains("| 检查项 | 结果 |\n|---|---|") == true)
        XCTAssertTrue(source?.contains("| 已导出 | **120 张** |") == true)
        XCTAssertTrue(source?.contains("`Exports`") == true)
        find("selection.done").tap()
    }

    func testWideReplyTable() {
        pair()
        let weekly = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "按周汇总跑步里程")).firstMatch
        if !weekly.waitForExistence(timeout: 1) { app.swipeUp() }
        row("按周汇总跑步里程").tap()
        let start = find("answer.cell.1.0")
        XCTAssertEqual(start.label, "上周")
        containsText("比上周多")
        capture("WideTable")

        // Start inside the horizontal table, leaving the outer conversation at its current height.
        let y = start.frame.midY / app.frame.height
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: y))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: y))
        let end = app.descendants(matching: .any)["answer.cell.2.7"].firstMatch
        for _ in 0..<4 {
            if end.exists && end.isHittable { break }
            right.press(forDuration: 0.08, thenDragTo: left)
        }
        XCTAssertTrue(end.isHittable, app.debugDescription)
        XCTAssertEqual(end.label, "10.2 km")
        capture("WideTableEnd")
        let x = end.frame.minX
        find("answer.table.rows").tap()
        let first = find("answer.row.1.0")
        XCTAssertTrue(first.label.contains("周次") && first.label.contains("上周"), first.label)
        capture("WideTableRows")
        find("answer.table.done").tap()
        XCTAssertTrue(end.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(end.frame.minX, x, accuracy: 2)
    }

    func testSteeringQueueAndPromotion() {
        pair()
        row("检查图片缓存").tap()
        let input = find("reply.prompt")
        input.tap()
        input.typeText("Check decoded images")
        let steer = find("reply.steer")
        XCTAssertTrue(steer.isHittable, app.debugDescription)
        capture("SteerComposer")
        steer.tap()
        find("steer.sent")
        containsText("Check decoded images")
        input.tap()
        input.typeText("Keep the cache")
        find("reply.send").tap()
        let promote = find("turn.promote")
        capture("Queue")
        promote.tap()
        XCTAssertTrue(promote.waitForNonExistence(timeout: 6))
        containsText("Keep the cache")
        find("reply.steer")
    }

    func testGoalPauseResumeAndProgress() {
        pair(liny2: true)
        row("调整搜索栏间距").tap()
        find("reply.add").tap()
        find("reply.goal").tap()
        let command = find("goal.command")
        command.tap()
        command.typeText("make check")
        let toggle = find("goal.enabled")
        // On iOS 26 a form switch exposes the entire row to XCTest. Touch
        // the track, not the middle of the row that can only dismiss the keyboard.
        func changeGoal() {
            let x = max(0.5, 1 - 26 / max(toggle.frame.width, 1))
            toggle.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
        }
        changeGoal()
        XCTAssertTrue(command.waitForNonExistence(timeout: 6), app.debugDescription)
        changeGoal()
        XCTAssertEqual(find("goal.command").value as? String, "make check")
        find("goal.done").tap()
        let prompt = find("reply.prompt")
        prompt.tap()
        prompt.typeText("Check search spacing")
        find("reply.send").tap()

        find("goal.card.active")
        find("goal.pause").tap()
        find("goal.card.paused")
        find("goal.resume").tap()
        let note = find("crew.text")
        note.tap()
        note.typeText("Keep the spacing")
        find("crew.send").tap()

        find("goal.card.passed")
        containsText("Keep the spacing")
        find("verification.toggle").tap()
        XCTAssertEqual(find("verification.command").label, "make check")
        XCTAssertTrue(find("verification.output").label.contains("Checks passed"))
        find("verification.toggle").tap()
        find("thread.progress").tap()
        find("progress.done")
        containsText("make check")
        let journal = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "保留第一轮成果")).firstMatch
        // Progress opens at medium height. Expand it and reveal the source links.
        for _ in 0..<2 where !journal.exists || !journal.isHittable { app.swipeUp() }
        XCTAssertTrue(journal.waitForExistence(timeout: 6), app.debugDescription)
        capture("GoalProgress")
        find("progress.done").tap()
    }

    func testSkillsAndPromptsFillEditableNewTaskAndReply() {
        pair(liny2: true)
        find("inbox.compose").tap()
        let task = find("newTask.prompt")
        task.tap()
        task.typeText("Keep context")
        find("newTask.prompts").tap()
        let skill = find("prompts.item./skill:triage")
        find("prompts.item./review")
        capture("PromptDirectory")
        skill.tap()
        let args = find("prompts.args")
        args.tap()
        args.typeText("SearchBar")
        capture("SkillArguments")
        let insert = find("prompts.insert")
        insert.tap()
        XCTAssertTrue(insert.waitForNonExistence(timeout: 6))
        XCTAssertEqual(task.value as? String, "Keep context\n\n请排查 SearchBar")
        task.typeText("!")
        XCTAssertEqual(task.value as? String, "Keep context\n\n请排查 SearchBar!")
        capture("SkillDraft")
        find("newTask.close").tap()

        row("调整搜索栏间距").tap()
        let reply = find("reply.prompt")
        reply.tap()
        reply.typeText("/review SearchBar.swift")
        find("reply.prompts").tap()
        find("prompts.item./review").tap()
        XCTAssertEqual(find("prompts.args").value as? String, "SearchBar.swift")
        find("prompts.insert").tap()
        XCTAssertTrue(find("prompts.error").label.contains("模板已更新"))
        capture("PromptChanged")
        app.navigationBars["/review"].buttons.element(boundBy: 0).tap()
        find("prompts.cancel").tap()
        XCTAssertEqual(reply.value as? String, "/review SearchBar.swift")
        find("reply.prompts").tap()
        find("prompts.reload").tap()
        find("prompts.item./review").tap()
        find("prompts.insert").tap()
        XCTAssertTrue(insert.waitForNonExistence(timeout: 6))
        XCTAssertEqual(reply.value as? String, "请审查 SearchBar.swift")
        XCTAssertTrue(find("reply.send").isEnabled)
        capture("ReplyPromptDraft")
        find("reply.send").tap()
        containsText("已收到补充说明")
    }

    func testReferenceSnapshotAndSourceNavigation() {
        pair(liny2: true)
        row("调整搜索栏间距").tap()
        find("reply.add").tap()
        find("reply.mention").tap()
        row("引用整段对话 审查离线同步逻辑").tap()
        find("reference.done").tap()
        let prompt = find("reply.prompt")
        prompt.tap()
        prompt.typeText("Compare notes")
        find("reply.send").tap()
        containsText("已按发送时保存的引用继续处理")
        find("reference.sent.session").tap()
        containsText("发送时保存的内容")
        containsText("较晚同步的设备会覆盖另一端的修改")
        capture("ReferenceSnapshot")
        let open = find("reference.open")
        open.tap()
        XCTAssertTrue(open.waitForNonExistence(timeout: 8))
        let title = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'thread.title' AND label CONTAINS %@", "审查离线同步逻辑")
        ).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        containsText("检查断网后同时在两台设备编辑一条笔记")
    }

    func testHostedReplyAndSelection() {
        pair()
        row("调整搜索栏间距").tap()
        find("reply.collaboration").tap()
        find("collaboration.add").tap()
        row("Claude").tap()
        let role = find("collaboration.assignment.0")
        role.tap()
        role.typeText("Review cache")
        capture("Invite")
        find("collaboration.done").tap()
        let input = find("reply.prompt")
        input.tap()
        input.typeText("Check the cache")
        find("reply.send").tap()
        let guest = matchingID("guest.expand.")
        guest.tap()
        containsText("缩略图只需解码一次")
        capture("Guest")
        containsText("复用已解码的缩略图")
        let menus = app.buttons.matching(identifier: "reply.more").allElementsBoundByIndex
        guard let menu = menus.last else { return XCTFail("找不到回复操作") }
        menu.tap()
        find("reply.select").tap()
        find("selection.text")
        capture("Selection")
        find("selection.done").tap()
        menu.tap()
        find("reply.quote").tap()
        XCTAssertTrue((input.value as? String)?.contains("缓存检查") == true, app.debugDescription)
    }

    func testNewHostedTaskCanStopOneAssistant() {
        pair()
        find("inbox.compose").tap()
        find("newTask.collaboration").tap()
        find("collaboration.add").tap()
        row("Claude").tap()
        find("collaboration.add").tap()
        row("Antigravity").tap()
        find("collaboration.done").tap()
        let input = find("newTask.prompt")
        input.tap()
        input.typeText("Review thumbnail cache")
        find("newTask.send").tap()
        let stop = matchingID("guest.stop.")
        capture("Hosted")
        stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'guest.expand.'")).count, 2)
        containsText("复用已解码的缩略图")
    }

    func testManualFlowAndAssignments() {
        pair()
        find("inbox.compose").tap()
        find("newTask.recipients").tap()
        find("target.agent:claude").tap()
        find("target.agent:agy").tap()
        find("targets.done").tap()
        find("newTask.flow").tap()
        row("先做后评").tap()
        find("newTask.roles").tap()
        find("role.up.agent:claude").tap()
        let field = find("role.assignment.agent:claude")
        field.tap()
        field.typeText("Check cache")
        capture("Roles")
        find("roles.done").tap()
        let input = find("newTask.prompt")
        input.tap()
        input.typeText("Review cache")
        find("newTask.send").tap()
        let team = find("thread.team")
        XCTAssertTrue(team.label.contains("先做后评"), team.label)
        team.tap()
        find("team.progress")
        containsText("Check cache")
        capture("ReviewFlow")
    }

    func testPhoneApproval() {
        pair()
        find("inbox.compose").tap()
        let input = find("newTask.prompt")
        input.tap()
        input.typeText("Request approval")
        find("newTask.send").tap()
        let accept = find("approval.accept")
        containsText("运行项目测试")
        capture("Approval")
        accept.tap()
        XCTAssertTrue(accept.waitForNonExistence(timeout: 8))
        containsText("已批准")
    }

    func testQuestionInboxDraftAndReplyToOriginalJob() {
        pair()
        find("inbox.compose").tap()
        let prompt = find("newTask.prompt")
        prompt.tap()
        prompt.typeText("Request clarification")
        find("newTask.send").tap()
        find("question.title")
        find("question.choice.markdown")
        back()
        find("questions.open")
        back()
        find("questions.open").tap()
        find("question.open").tap()
        find("question.title")
        let input = find("question.text")
        input.tap()
        input.typeText("PDF")
        back()
        XCTAssertEqual(find("question.text").value as? String, "PDF")
        XCTAssertFalse(app.buttons["approval.accept"].exists)
        find("question.dismiss")
        capture("Questions")
        find("question.answer").tap()
        find("questions.empty")
        back()
        row("Request clarification").tap()
        containsText("已选导出格式 PDF")
        XCTAssertFalse(app.buttons["question.answer"].exists)
    }

    func testInboxApprovalOnlyOffersOriginalChoices() {
        pair()
        find("inbox.compose").tap()
        let input = find("newTask.prompt")
        input.tap()
        input.typeText("Request approval")
        find("newTask.send").tap()
        find("approval.accept")
        back()
        find("questions.open").tap()
        find("approval.accept")
        XCTAssertFalse(app.descendants(matching: .any)["question.text"].exists)
        XCTAssertFalse(app.buttons["question.dismiss"].exists)
        find("approval.decline").tap()
        find("questions.empty")
    }

    func testCompetitionPreviewAndCandidateVerification() {
        pair()
        find("inbox.compose").tap()
        find("newTask.teamPreset").tap()
        find("preset.search-competition").tap()
        XCTAssertTrue(find("newTask.verificationCommand").label.contains("SearchBarTests"))
        let prompt = find("newTask.prompt")
        prompt.tap()
        prompt.typeText("Compare layouts")
        find("newTask.send").tap()
        containsText("第一份方案")
        find("verification.toggle").tap()
        XCTAssertTrue(find("verification.command").label.contains("swift test"))
        XCTAssertTrue(find("verification.output").label.contains("SearchBarTests passed"))
        capture("CandidateVerification")
        find("thread.team").tap()
        let recommendation = find("team.recommended").label
        XCTAssertTrue(recommendation.hasPrefix("优先查看 方案 1"))
        XCTAssertTrue(recommendation.contains("Codex"))
        capture("CompetitionComparison")
        find("team.close").tap()
        find("thread.peers").tap()
        row("Claude").tap()
        containsText("第二份方案")
        find("verification.toggle").tap()
        XCTAssertTrue(find("verification.output").label.contains("SearchBarTests failed"))
        find("verification.toggle").tap()
        find("turn.apply").tap()
        find("turn.undo").tap()
        find("turn.apply")
    }

    private func back() {
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    func testProjectHomeScopesSearchAndQuickResume() {
        pair()
        let first = row("随手记")
        XCTAssertTrue(first.label.contains("3 个对话"), first.label)
        XCTAssertTrue(first.label.contains("1 待处理"), first.label)
        XCTAssertTrue(first.label.contains("2 未读"), first.label)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "审查离线同步逻辑")).firstMatch.exists)
        capture("Home")
        row("调整搜索栏间距").tap()
        find("file.diff.SearchBar.swift")
        find("thread.title")
        back()
        find("inbox.connection")
        XCTAssertTrue(row("随手记").label.contains("1 未读"))
        selectScope("待处理 1")
        _ = row("调整搜索栏间距")
        capture("Attention")
        selectScope("进行中 1")
        _ = row("检查图片缓存")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "调整搜索栏间距")).firstMatch.exists)
        selectScope("未读 3")
        _ = row("审查离线同步逻辑")
        XCTAssertTrue(row("随手记").label.contains("未读 1 · 共 3"))
        capture("Unread")
        selectScope("全部")
        let search = find("list.search")
        search.tap()
        search.typeText("Codex")
        _ = row("审查离线同步逻辑")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", "进行中 1")).firstMatch.exists)
        XCTAssertTrue(row("随手记").label.contains("匹配 2 · 共 3"))
        capture("Search")
        row("审查离线同步逻辑").tap()
        find("reply.prompt")
        back()
        _ = row("审查离线同步逻辑")
        row("随手记").tap()
        find("project.compose")
        _ = row("导出带标签的笔记")
    }

    func testProjectScopedCreationPinningAndEmptyProject() {
        pair()
        row("光影相册").tap()
        find("project.pin").tap()
        find("project.compose").tap()
        let picker = find("newTask.project")
        XCTAssertTrue(picker.label.contains("光影相册") || (picker.value as? String) == "光影相册", app.debugDescription)
        capture("ScopedTask")
        let prompt = find("newTask.prompt")
        prompt.tap()
        prompt.typeText("Check album")
        find("newTask.send").tap()
        find("reply.prompt")
        back()
        _ = row("Check album")
        _ = row("检查图片缓存")
        back()
        XCTAssertTrue(row("光影相册").label.contains("已置顶"))
        app.terminate()
        launch(reset: false)
        let pinned = row("光影相册")
        XCTAssertTrue(pinned.label.contains("已置顶"))
        XCTAssertLessThan(pinned.frame.minY, row("随手记").frame.minY)
        capture("Pinned")
        row("山野路线与离线地图").tap()
        find("project.firstTask")
        capture("Empty")
        find("project.firstTask").tap()
        let empty = find("newTask.project")
        XCTAssertTrue(
            empty.label.contains("山野路线与离线地图") || (empty.value as? String) == "山野路线与离线地图", app.debugDescription)
    }

    func testChangingProjectInComposerRetainsTextAndUpdatesMembers() {
        pair()
        find("inbox.compose").tap()
        let prompt = find("newTask.prompt")
        prompt.tap()
        prompt.typeText("Review this")
        find("newTask.project").tap()
        let album = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "choose.project.", "光影相册")
        ).firstMatch
        XCTAssertTrue(album.waitForExistence(timeout: 6), app.debugDescription)
        capture("ProjectPicker")
        album.tap()
        let project = find("newTask.project")
        XCTAssertTrue(project.label.contains("光影相册") || (project.value as? String) == "光影相册")
        XCTAssertEqual(find("newTask.prompt").value as? String, "Review this")
        XCTAssertTrue(find("newTask.recipients").label.contains("Claude"))
        find("newTask.project").tap()
        find("choose.project.scratch").tap()
        XCTAssertTrue(find("newTask.recipients").label.contains("Antigravity"))
        find("newTask.recipients").tap()
        find("target.agent:codex").tap()
        find("targets.done").tap()
        find("newTask.project").tap()
        album.tap()
        let members = find("newTask.recipients").label
        XCTAssertTrue(members.contains("Antigravity") && members.contains("Codex"), members)
        XCTAssertEqual(find("newTask.prompt").value as? String, "Review this")
    }

    func testProjectShortcutsAndOrder() {
        pair()
        find("inbox.sort").tap()
        row("项目名称").tap()
        XCTAssertLessThan(row("光影相册").frame.minY, row("随手记").frame.minY)
        find("inbox.sort").tap()
        row("最近更新").tap()
        XCTAssertLessThan(row("随手记").frame.minY, row("光影相册").frame.minY)
        row("慢跑周报").swipeRight()
        if app.buttons["置顶项目"].exists { app.buttons["置顶项目"].tap() }
        let pinned = row("慢跑周报")
        XCTAssertTrue(pinned.label.contains("已置顶"), pinned.label)
        XCTAssertLessThan(pinned.frame.minY, row("随手记").frame.minY)
        pinned.swipeLeft()
        if !app.descendants(matching: .any)["newTask.project"].waitForExistence(timeout: 1) {
            app.buttons.matching(identifier: "新任务").allElementsBoundByIndex.last?.tap()
        }
        let picker = find("newTask.project")
        XCTAssertTrue(picker.label.contains("慢跑周报") || (picker.value as? String) == "慢跑周报")
    }

    func testProjectSearchAndEarlierReview() {
        pair()
        row("随手记").tap()
        selectScope("待处理 1")
        let search = find("list.search")
        search.tap()
        search.typeText("Antigravity\n")
        // The only matching task is outside this scope. Widening the scope keeps the query.
        let reset = find("filter.reset")
        XCTAssertEqual(reset.label, "查看全部 1 个匹配对话")
        reset.tap()
        _ = row("导出带标签的笔记")
        XCTAssertEqual(search.value as? String, "Antigravity")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "调整搜索栏间距")).firstMatch.exists)
        find("list.clear").tap()
        row("调整搜索栏间距").tap()
        let reply = find("reply.prompt")
        reply.tap()
        reply.typeText("Explain")
        find("reply.send").tap()
        find("thread.review")
        back()
        selectScope("待处理 1")
        row("调整搜索栏间距").tap()
        find("thread.review").tap()
        find("turn.apply")
        capture("EarlierReview")
        find("turn.apply").tap()
        find("turn.undo")
        XCTAssertFalse(app.descendants(matching: .any)["thread.review"].firstMatch.exists)
        back()
        find("filter.reset").tap()
        _ = row("导出带标签的笔记")
    }
}

extension FlowTests {
    private func openNoteHistory() {
        row("随手记").tap()
        find("project.compose")
        let history = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "导出带标签的笔记")).firstMatch
        if !history.exists || !history.isHittable { app.swipeUp() }
        row("导出带标签的笔记").tap()
        find("reply.prompt")
    }

    @discardableResult private func visibleNoteEnd(line: UInt = #line) -> CGFloat {
        let end = app.staticTexts["最后一篇笔记已导出。"]
        XCTAssertTrue(end.waitForExistence(timeout: 8), line: line)
        XCTAssertTrue(end.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription, line: line)
        XCTAssertTrue(app.buttons["thread.latest"].waitForNonExistence(timeout: 3), line: line)
        let frame = end.frame
        XCTAssertLessThanOrEqual(frame.maxY, find("reply.options").frame.minY, line: line)
        XCTAssertGreaterThanOrEqual(frame.minX, app.frame.minX, line: line)
        XCTAssertLessThanOrEqual(frame.maxX, app.frame.maxX, line: line)
        return frame.maxY
    }

    private var noteCode: XCUIElement {
        let tags = (1...40).map { "tag-\($0)" }.joined(separator: ", ")
        // XCUI's identifier subscript is limited to 128 characters. Match the full label.
        return app.staticTexts.matching(NSPredicate(format: "label == %@", "tags: [\(tags)]")).firstMatch
    }

    func testAccessibleNoteReflowAcrossRotations() {
        let device = XCUIDevice.shared
        let previous = device.orientation
        defer { device.orientation = previous }
        device.orientation = .portrait
        pair()
        // Relaunch only the paired test app. Leave the simulator's text size unchanged.
        app.terminate()
        app.launchArguments.removeAll { $0 == "-reset-test-device" }
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityM"]
        app.launch()
        find("filter.menu")  // ListControls shows this menu only at accessibility sizes.
        openNoteHistory()
        let initialY = visibleNoteEnd()
        let code = noteCode
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        let singleLineHeight = code.frame.height
        let wrap = find("answer.code.wrap")
        XCTAssertEqual(wrap.value as? String, "已关闭")
        wrap.tap()
        XCTAssertEqual(visibleNoteEnd(), initialY, accuracy: 2)
        XCTAssertEqual(wrap.value as? String, "已开启")
        let portrait = code.frame
        XCTAssertGreaterThan(portrait.height, singleLineHeight)
        XCTAssertLessThanOrEqual(portrait.width, app.frame.width)

        device.orientation = .landscapeLeft
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        visibleNoteEnd()
        XCTAssertEqual(wrap.value as? String, "已开启")
        XCTAssertGreaterThan(code.frame.width, portrait.width)
        XCTAssertLessThan(code.frame.height, portrait.height)
        XCTAssertGreaterThan(code.frame.height, singleLineHeight)

        device.orientation = .portrait
        XCTAssertLessThan(app.frame.width, app.frame.height)
        XCTAssertEqual(visibleNoteEnd(), initialY, accuracy: 2)
        XCTAssertEqual(code.frame.height, portrait.height, accuracy: 2)
        XCTAssertEqual(wrap.value as? String, "已开启")
    }

    func testNoteDraftAndSoftwareKeyboardDismissalInLandscape() throws {
        let device = XCUIDevice.shared
        let previous = device.orientation
        defer { device.orientation = previous }
        device.orientation = .portrait
        // Check the simulator's keyboard on the pairing screen first. Losing focus
        // in the conversation itself must fail the test, even before rotation.
        launch(reset: true)
        find("pair.manual").tap()
        find("pair.link").tap()
        let keyboard = app.keyboards.firstMatch
        try XCTSkipUnless(keyboard.waitForExistence(timeout: 3), "配对时未显示软件键盘，无法测量遮挡与收起")
        submitPairingLink(liny2: false)
        openNoteHistory()
        let portraitY = visibleNoteEnd()
        let input = find("reply.prompt")
        input.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        let draft = "Draft 101"
        input.typeText(draft)
        visibleNoteEnd()

        device.orientation = .landscapeRight
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        XCTAssertTrue(keyboard.waitForExistence(timeout: 3))
        XCTAssertEqual(input.value as? String, draft)
        let send = find("reply.send")
        let dismiss = find("reply.dismissKeyboard")
        XCTAssertTrue(send.isEnabled && send.isHittable && dismiss.isHittable)
        XCTAssertLessThanOrEqual(send.frame.maxY, keyboard.frame.minY + 1)
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 5))
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, draft)
        visibleNoteEnd()

        device.orientation = .portrait
        XCTAssertLessThan(app.frame.width, app.frame.height)
        XCTAssertEqual(visibleNoteEnd(), portraitY, accuracy: 2)
        XCTAssertEqual(input.value as? String, draft)
        XCTAssertTrue(send.isEnabled && send.isHittable)
    }

    func testHorizontalCodeDragThenVerticalHistoryDrag() {
        pair()
        openNoteHistory()
        let initialY = visibleNoteEnd()
        // Run the same gestures on iOS 17 (DragGesture) and iOS 18+ (scroll phases).
        let code = noteCode
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        let original = code.frame
        let y = original.midY / app.frame.height
        let right = app.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: y))
        let left = app.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: y))
        right.press(forDuration: 0.08, thenDragTo: left)
        // Some OS versions clip the reported accessibility frame to the horizontal viewport.
        if original.width > app.frame.width { XCTAssertLessThan(code.frame.minX, original.minX) }
        XCTAssertEqual(visibleNoteEnd(), initialY, accuracy: 2)
        // Make a layout change after the horizontal gesture to expose a lost follow state.
        find("answer.code.wrap").tap()
        XCTAssertEqual(visibleNoteEnd(), initialY, accuracy: 2)

        app.swipeDown()
        let latest = find("thread.latest")
        XCTAssertTrue(latest.isHittable)
        let end = app.staticTexts["最后一篇笔记已导出。"]
        XCTAssertFalse(end.exists && end.isHittable)
        capture("HistoryDrag-" + ProcessInfo.processInfo.operatingSystemVersionString)
        latest.tap()
        XCTAssertEqual(visibleNoteEnd(), initialY, accuracy: 2)
    }

    func testBackgroundAndReturnKeepQuestionAndConversationDraftsSeparate() {
        pair()
        find("inbox.compose").tap()
        let prompt = find("newTask.prompt")
        prompt.tap()
        prompt.typeText("Request clarification")
        find("newTask.send").tap()
        find("question.title")
        let reply = find("reply.prompt")
        reply.tap()
        reply.typeText("Check margins")
        back()
        find("questions.open").tap()
        let answer = find("question.text")
        answer.tap()
        answer.typeText("PDF")

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertEqual(find("question.text").value as? String, "PDF")
        find("question.answer").tap()
        find("questions.empty")
        back()
        row("Request clarification").tap()
        containsText("已选导出格式 PDF")
        XCTAssertEqual(find("reply.prompt").value as? String, "Check margins")
        XCTAssertFalse(app.buttons["question.answer"].exists)
    }
}


extension FlowTests {
    func testThreadFindReturnsToTheSameOlderPrompt() throws {
        pair()
        row("随手记").tap()
        row("导出带标签的笔记").tap()
        let end = app.staticTexts["最后一篇笔记已导出。"]
        XCTAssertTrue(end.waitForExistence(timeout: 8))
        XCTAssertTrue(end.wait(for: \.isHittable, toEqual: true, timeout: 5))

        // Start away from the bottom. A close that simply jumps to latest must fail.
        let prompts = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "核对第 "))
        var anchor: XCUIElement?
        for _ in 0..<6 {
            app.swipeDown()
            anchor = prompts.allElementsBoundByIndex.first(where: { $0.isHittable })
            if anchor != nil { break }
        }
        let visible = try XCTUnwrap(anchor)
        let label = visible.label
        let y = visible.frame.midY
        XCTAssertTrue(find("thread.latest").isHittable)
        capture("ThreadFindBefore")

        find("thread.find").tap()
        let query = find("thread.find.query")
        query.tap()
        query.typeText("17")
        let count = find("thread.find.count")
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1/3", timeout: 5))
        let text = find("thread.find.text")
        let prompt = "核对第 17 批笔记。"
        // Reading a hit includes context. Copy still returns the exact field.
        let context = try XCTUnwrap(text.value as? String)
        XCTAssertTrue(context.contains(prompt))
        XCTAssertTrue(context.contains("笔记 1 的标签已保留。"))
        #if targetEnvironment(simulator)
        find("thread.find.copy").tap()
        find("thread.find.clear").tap()
        // Paste in Liny itself. A direct UIPasteboard read from the separate
        // test-runner process would block on iOS cross-app privacy settings.
        query.press(forDuration: 1)
        let paste = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR label == %@", "粘贴", "Paste")
        ).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 4))
        paste.tap()
        XCTAssertEqual(query.value as? String, prompt)
        find("thread.find.clear").tap()
        query.typeText("17")
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1/3", timeout: 5))
        #endif
        capture("ThreadFindOldPrompt")

        // The final reply has two occurrences, one in prose and one in the YAML.
        find("thread.find.next").tap()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "2/3", timeout: 5))
        XCTAssertTrue((text.value as? String)?.contains("笔记 17 的标签已保留。") == true)
        find("thread.find.next").tap()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "3/3", timeout: 5))
        XCTAssertTrue((text.value as? String)?.contains("tag-17,") == true)
        find("thread.find.previous").tap()
        XCTAssertTrue(count.wait(for: \.label, toEqual: "2/3", timeout: 5))

        query.tap()
        query.typeText("0000")
        find("thread.find.empty")
        XCTAssertFalse(text.exists)
        find("thread.find.done").tap()

        let restored = app.staticTexts[label]
        XCTAssertTrue(restored.waitForExistence(timeout: 5))
        XCTAssertTrue(restored.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(restored.frame.midY, y, accuracy: 4)
        XCTAssertTrue(find("thread.latest").isHittable)
        capture("ThreadFindRestored")
    }
}


extension FlowTests {
    func testAwayAnswerContinueAndReviewOriginalFile() {
        // The fixture gives each pairing its own workspace. Seed a question in a
        // thread that already has a file awaiting review, then cold-start paired.
        pair(liny2: true)
        let title = "调整搜索栏间距"
        row(title).tap()
        find("file.diff.SearchBar.swift")
        let seed = find("reply.prompt")
        seed.tap()
        seed.typeText("Request clarification")
        find("reply.send").tap()
        find("question.title")
        app.terminate()
        launch(reset: false)

        let inbox = find("questions.open")
        capture("AwayHome")
        inbox.tap()
        XCTAssertTrue(find("question.title").label.contains("笔记要导出为什么格式"))
        let answer = find("question.text")
        XCTAssertTrue(answer.isEnabled)
        answer.tap()
        answer.typeText("PDF")
        XCTAssertEqual(answer.value as? String, "PDF")
        capture("AwayAnswer")
        find("question.answer").tap()
        find("questions.empty")
        back()

        // A disappearing card alone does not prove the original thread received the answer.
        row(title).tap()
        let heading = find("thread.title").label
        XCTAssertTrue(heading.contains(title) && heading.contains("随手记"), heading)
        containsText("已选导出格式 PDF")
        XCTAssertFalse(app.buttons["question.answer"].exists)
        let input = find("reply.prompt")
        input.tap()
        input.typeText("Keep 16 pt")
        XCTAssertEqual(input.value as? String, "Keep 16 pt")
        find("reply.send").tap()
        containsText("已收到补充说明")
        containsText("Keep 16 pt")
        capture("AwayFollowUp")

        // Navigating to the older patch and refreshing its merge status must
        // leave the next unsent message in the composer.
        input.tap()
        input.typeText("Check dark mode")
        find("reply.dismissKeyboard").tap()
        let review = find("thread.review")
        XCTAssertTrue(review.label.contains("待合并"), review.label)
        review.tap()
        let file = find("file.diff.SearchBar.swift")
        XCTAssertTrue(file.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
        file.tap()
        let search = find("diff.find")
        XCTAssertTrue(search.wait(for: \.isEnabled, toEqual: true, timeout: 5), app.debugDescription)
        capture("AwayOriginalPatch")
        find("diff.done").tap()
        find("turn.apply").tap()
        find("turn.undo")
        containsText("已合并到 Mac")
        XCTAssertTrue(review.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(input.value as? String, "Check dark mode")
        XCTAssertTrue(find("reply.send").isEnabled)
        capture("AwayMerged")
    }
}


#if targetEnvironment(simulator)
import UIKit

extension FlowTests {
    func testHardwareReturnInsertsNewlineAndCommandReturnSends() {
        pair()
        find("inbox.compose").tap()
        let prompt = find("newTask.prompt")
        prompt.tap()
        prompt.typeText("First")
        // XCTest translates a literal line feed into HID Return (usage 40).
        // On these iOS simulators XCUIKeyboardKey.return sends no key event.
        prompt.typeKey("\n", modifierFlags: [])
        prompt.typeText("Second")
        XCTAssertEqual(prompt.value as? String, "First\nSecond")
        XCTAssertTrue(newTaskSend.isEnabled)
        prompt.typeKey("\n", modifierFlags: .command)
        let reply = find("reply.prompt")
        containsText("已收到任务")
        reply.tap()
        reply.typeText("Keep")
        reply.typeKey("\n", modifierFlags: [])
        reply.typeText("Both")
        XCTAssertEqual(reply.value as? String, "Keep\nBoth")
        XCTAssertTrue(find("reply.send").isHittable)
        reply.typeKey("\n", modifierFlags: .command)
        containsText("已收到补充说明")
    }

    func testNewTaskLongPasteIsEditableWithoutSending() {
        pair(liny2: true)
        find("inbox.compose").tap()
        let prompt = find("newTask.prompt")
        prompt.tap()
        // Simulator only. Never read the user's clipboard or publish to Universal Clipboard.
        let body = (1...256).map { "第\($0)行　👩🏽‍💻 核对 e\u{301} 与 #\($0)" }.joined(separator: "\n") + "\n保留@"
        UIPasteboard.general.setItems(
            [["public.utf8-plain-text": body]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
        prompt.press(forDuration: 1)
        let paste = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR label == %@", "粘贴", "Paste")
        ).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 4))
        paste.tap()
        let pasted = prompt.value as? String
        XCTAssertTrue(pasted?.utf8.elementsEqual(body.utf8) == true, "长文粘贴后内容不完整")
        XCTAssertFalse(app.buttons["reference.done"].exists, "粘贴尾部的 @ 不应打开引用列表")
        prompt.typeText(XCUIKeyboardKey.delete.rawValue)
        prompt.typeText("OK")
        let edited = String(body.dropLast()) + "OK"
        let value = prompt.value as? String
        XCTAssertTrue(value?.utf8.elementsEqual(edited.utf8) == true, "末尾改字后正文发生变化")
        XCTAssertTrue(newTaskSend.isEnabled)
        XCTAssertFalse(app.descendants(matching: .any)["reply.prompt"].exists)
    }

    func testNewTaskExpandedEditingKeepsTextAndProject() {
        pair()
        find("inbox.compose").tap()
        let prompt = find("newTask.prompt")
        prompt.tap()
        prompt.typeText("Keep")
        find("newTask.expand").tap()
        XCTAssertEqual(find("newTask.prompt").value as? String, "Keep")
        find("newTask.switchProject").tap()
        let album = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "choose.project.", "光影相册")
        ).firstMatch
        XCTAssertTrue(album.waitForExistence(timeout: 6))
        album.tap()
        let resumed = find("newTask.prompt")
        XCTAssertTrue(resumed.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(resumed.value as? String, "Keep")
        // A second tap would hide focus loss after dismissing the project chooser.
        resumed.typeText(" editing")
        XCTAssertEqual(resumed.value as? String, "Keep editing")
        let send = find("newTask.quickSend")
        XCTAssertTrue(send.isHittable)
        send.tap()
        XCTAssertTrue(find("thread.title").label.contains("光影相册"))
        containsText("Keep editing")
        containsText("已收到任务")
    }
}
#endif


extension FlowTests {
    private var draftReferenceRemoval: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label == %@", "移除引用 审查离线同步逻辑")).firstMatch
    }

    private func selectDraftReference() {
        row("引用整段对话 审查离线同步逻辑").tap()
        let done = find("reference.done")
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 6))
    }

    func testDraftProjectTaskSurvivesSwipeDownAndEditingTerminationButNotRePairing() {
        pair(liny2: true)
        row("光影相册").tap()
        find("project.compose").tap()
        find("reference.add").tap()
        selectDraftReference()
        let initial = "Review album"
        let input = find("newTask.prompt")
        input.tap()
        input.typeText(initial)

        // Drag the sheet itself, not the form's scroll view or the keyboard.
        let bar = app.navigationBars["新任务"]
        XCTAssertTrue(bar.waitForExistence(timeout: 6))
        bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
            forDuration: 0.08, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        XCTAssertTrue(input.waitForNonExistence(timeout: 6))
        find("project.compose").tap()
        let resumed = find("newTask.prompt")
        XCTAssertEqual(resumed.value as? String, initial)
        // The settings row may not be mounted on small screens.
        resumed.tap()
        XCTAssertTrue(find("newTask.quickRecipients").label.contains("Claude"))
        find("newTask.dismissKeyboard").tap()
        if !draftReferenceRemoval.exists { app.swipeUp() }
        XCTAssertTrue(draftReferenceRemoval.waitForExistence(timeout: 6), app.debugDescription)
        capture("DraftAfterSheetDismissal")
        if !resumed.isHittable { app.swipeDown() }

        // Type at the trailing edge and terminate in the foreground, without closing the form.
        resumed.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.1)).tap()
        resumed.typeText(" again")
        app.terminate()
        launch(reset: false)
        row("光影相册").tap()
        find("project.compose").tap()
        XCTAssertEqual(find("newTask.prompt").value as? String, initial + " again")
        XCTAssertTrue(draftReferenceRemoval.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(newTaskSend.isEnabled)
        find("newTask.close").tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 6))
        find("project.compose")
        back()
        disconnect()

        // Pair again in place. Calling pair() here would erase the test container and mask a leak.
        find("pair.manual").tap()
        submitPairingLink(liny2: true)
        row("光影相册").tap()
        find("project.compose").tap()
        let fresh = find("newTask.prompt").value as? String
        XCTAssertFalse(fresh?.contains(initial) == true)
        XCTAssertFalse(draftReferenceRemoval.exists)
        XCTAssertFalse(newTaskSend.isEnabled)
    }

    func testDraftReplyRestoresReferenceAfterEditingTerminationAndSendsOnlyOnTap() {
        pair(liny2: true)
        row("调整搜索栏间距").tap()
        find("reply.add").tap()
        find("reply.mention").tap()
        selectDraftReference()
        let input = find("reply.prompt")
        input.tap()
        let text = "Review offline notes"
        input.typeText(text)
        app.terminate()

        launch(reset: false)
        row("调整搜索栏间距").tap()
        XCTAssertEqual(find("reply.prompt").value as? String, text)
        XCTAssertTrue(draftReferenceRemoval.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any)["reference.sent.session"].firstMatch.exists)
        capture("DraftReplyAfterRelaunch")

        // The fixture resolves the original session ID, so restoring just a title cannot pass.
        find("reply.send").tap()
        containsText("已按发送时保存的引用继续处理")
        XCTAssertFalse(find("reply.send").isEnabled)
        XCTAssertFalse(draftReferenceRemoval.exists)
        find("reference.sent.session").tap()
        containsText("较晚同步的设备会覆盖另一端的修改")
    }
}

extension FlowTests {
    func testFileResultsReopenOriginalRoundAfterApplyAndUndo() {
        pair()
        row("随手记").tap()
        row("调整搜索栏间距").tap()
        find("turn.apply").tap()
        find("turn.undo")
        let input = find("reply.prompt")
        input.tap()
        input.typeText("Check spacing")
        find("reply.send").tap()
        containsText("已收到补充说明")
        XCTAssertFalse(app.buttons["thread.review"].exists)
        for status in ["已合并到 Mac", "已撤回"] {
            find("thread.reviews").tap()
            let original = app.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "thread.review.", status)
            ).firstMatch
            XCTAssertTrue(original.waitForExistence(timeout: 6), app.debugDescription)
            capture(status == "已撤回" ? "FileHistoryUndone" : "FileHistoryApplied")
            original.tap()
            let file = find("file.diff.SearchBar.swift")
            XCTAssertTrue(file.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
            if status == "已合并到 Mac" {
                find("turn.undo").tap()
                find("turn.apply")
                XCTAssertFalse(app.buttons["thread.review"].exists)
            }
        }
        XCTAssertTrue(find("turn.apply").isEnabled)
    }
}


extension FlowTests {
    func testNextQuestionAndMoveToLaterPreserveDraftAndApproval() {
        pair()
        for (request, marker) in [
            ("Request clarification", "question.title"), ("Request approval", "approval.accept")
        ] {
            find("inbox.compose").tap()
            let prompt = find("newTask.prompt")
            prompt.tap()
            prompt.typeText(request)
            find("newTask.send").tap()
            find(marker)
            back()
            find("questions.open")
            back()
        }

        find("questions.open").tap()
        // The home card opens the newest question (approval here). Choose
        // the clarification by its title before exercising Next and Later.
        if app.buttons["approval.accept"].exists {
            let other = find("question.select")
            XCTAssertTrue(other.label.contains("导出"))
            other.tap()
        }
        let input = find("question.text")
        input.tap()
        input.typeText("PDF")
        let answer = find("question.answer")
        let next = find("question.skip")
        let later = find("question.later")
        XCTAssertEqual(next.label, "下一条")
        XCTAssertEqual(later.label, "移到稍后")
        XCTAssertTrue(answer.wait(for: \.isHittable, toEqual: true, timeout: 4))
        XCTAssertLessThanOrEqual(input.frame.maxX, answer.frame.minX)
        XCTAssertLessThanOrEqual(later.frame.maxX, next.frame.minX)
        XCTAssertGreaterThanOrEqual(next.frame.height, 44)
        XCTAssertTrue(find("question.dismissKeyboard").isHittable)
        capture("QuestionWriting")
        next.tap()
        find("approval.accept")
        XCTAssertFalse(app.buttons["question.resume"].exists)
        find("question.back").tap()
        XCTAssertEqual(find("question.text").value as? String, "PDF")
        later.tap()
        find("approval.accept")
        XCTAssertFalse(next.exists)
        capture("QuestionMovedToLater")
        let decline = find("approval.decline")
        decline.tap()
        XCTAssertTrue(decline.waitForNonExistence(timeout: 8))
        let resume = find("question.resume")
        XCTAssertTrue(resume.label.contains("有草稿"))
        resume.tap()
        XCTAssertEqual(find("question.text").value as? String, "PDF")
        find("question.answer").tap()
        find("questions.empty")
    }
}

extension FlowTests {
    func testCompareViewedPatchAfterRelaunchWithoutApplyingIt() {
        pair(liny2: true)
        let review = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'inbox.review.'")).firstMatch
        XCTAssertTrue(review.waitForExistence(timeout: 6))
        review.tap()
        let file = find("file.diff.SearchBar.swift")
        file.tap()
        find("diff.text")
        find("diff.done").tap()
        find("files.changes")
        app.terminate()
        launch(reset: false)
        if !file.exists, review.waitForExistence(timeout: 4) { review.tap() }
        let filter = find("files.changes")
        XCTAssertEqual(filter.label, "只看变化")
        filter.tap()
        XCTAssertTrue(file.waitForNonExistence(timeout: 5))
        containsText("与上次查看的补丁相同")
        containsText("合并仍按整轮处理")
        capture("UnchangedPatch")
        XCTAssertTrue(find("turn.apply").exists)
        XCTAssertEqual(filter.label, "显示全部")
        filter.tap()
        XCTAssertTrue(file.waitForExistence(timeout: 3))
        file.tap()
        find("diff.text")
        find("diff.done").tap()
        XCTAssertTrue(find("turn.apply").exists)
    }
}

import XCTest

@MainActor
final class FlowTests: XCTestCase {
    private let app = XCUIApplication()

    private func launch(reset: Bool) {
        continueAfterFailure = false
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

    private func pair(liny2: Bool = false) {
        launch(reset: true)
        find("pair.manual").tap()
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
        let back = app.buttons["返回上一页"]
        XCTAssertTrue(back.waitForExistence(timeout: 6))
        back.tap()
        find("pair.manual").tap()
        let input = find("pair.link")
        input.tap()
        input.typeText("bad-link")
        find("pair.connect").tap()
        XCTAssertTrue(
            app.descendants(matching: .any).matching(
                NSPredicate(format: "label CONTAINS %@", "完整配对链接")
            ).firstMatch.waitForExistence(timeout: 6))
        XCTAssertTrue(find("pair.scan").isEnabled)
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
        prompt.tap()
        prompt.typeText("Review SearchBar")
        capture("Compose")
        find("newTask.recipients").tap()
        find("target.agent:claude").tap()
        capture("Recipients")
        find("targets.done").tap()
        find("newTask.send").tap()
        find("thread.peers")
        // Manual dispatch still opens the first recipient before any follow-up.
        XCTAssertTrue(app.staticTexts["Codex"].waitForExistence(timeout: 6), app.debugDescription)
        let input = find("reply.prompt")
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
        row("待处理 1").tap()
        _ = row("调整搜索栏间距")
        capture("Attention")
        row("进行中 1").tap()
        _ = row("检查图片缓存")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "调整搜索栏间距")).firstMatch.exists)
        row("未读 3").tap()
        _ = row("审查离线同步逻辑")
        XCTAssertTrue(row("随手记").label.contains("未读 1 · 共 3"))
        capture("Unread")
        row("全部").tap()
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
        let search = find("list.search")
        search.tap()
        search.typeText("Antigravity")
        _ = row("导出带标签的笔记")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "调整搜索栏间距")).firstMatch.exists)
        find("list.clear").tap()
        row("调整搜索栏间距").tap()
        let reply = find("reply.prompt")
        reply.tap()
        reply.typeText("Explain")
        find("reply.send").tap()
        find("thread.review")
        back()
        row("待处理 1").tap()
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

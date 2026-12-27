import XCTest

@testable import Liny

final class ProjectIndexTests: XCTestCase {
    private func session(
        _ id: String, _ pid: String, _ updated: Double, title: String = "核对排版", status: String = "已完成",
        running: Bool = false, unread: Bool = false, bot: String = "", group: String? = nil
    ) -> Session {
        Session(
            id: id, pid: pid, title: title, updated: updated, provider: "codex", model: "m1", effort: "",
            mode: "ask", auto: false, botID: bot, status: status, running: running, unread: unread, groupID: group)
    }

    private func catalog(_ projects: [Project], _ sessions: [Session]) -> Catalog {
        Catalog(
            projects: projects, sessions: sessions,
            providers: [
                Provider(
                    id: "codex", title: "开发助手", available: true, message: "", version: "",
                    models: [ModelOption(id: "m1", title: "简明模型", efforts: [])], defaultModel: nil)
            ],
            bots: [
                Bot(id: "reader", name: "代码审阅", provider: "codex", model: "m1", effort: "", mode: "ask", auto: false)
            ], selected: sessions.first?.id ?? "", revision: 1)
    }

    func testCrewLabelsNumberMatchingDisplayNamesInCardOrder() {
        let data = catalog([], [])
        let steps = [
            ConversationStep(id: "z", kind: "subagent", body: "", name: "旧称", provider: "codex"),
            ConversationStep(id: "b", kind: "subagent", body: ""),
            ConversationStep(id: "a", kind: "subagent", body: "", name: "开发助手", provider: "removed"),
            ConversationStep(id: "d", kind: "subagent", body: "", name: "校对"),
            ConversationStep(id: "c", kind: "subagent", body: "", provider: "codex"),
            ConversationStep(id: "e", kind: "subagent", body: "", provider: "removed"),
        ]
        let labels = data.crewLabels(steps)
        XCTAssertEqual(
            steps.compactMap { labels[$0.id] },
            ["开发助手 1", "成员 1", "开发助手 2", "校对", "开发助手 3", "成员 2"])
        XCTAssertTrue(data.crewLabels([]).isEmpty)
    }

    func testSameNamesStaySeparateAndParallelMembersRemainIndividuallyReachable() throws {
        let data = catalog(
            [Project(id: "a", name: "样例"), Project(id: "b", name: "样例")],
            [
                session("mac-pinned", "a", 1), session("sibling", "b", 10),
                session("right", "a", 9, group: "batch"),
                session("left", "a", 9, unread: true, group: "batch"),
            ])
        let index = ProjectIndex(catalog: data)
        let a = try XCTUnwrap(index.groups.first { $0.id == "a" })
        let b = try XCTUnwrap(index.groups.first { $0.id == "b" })
        XCTAssertNotEqual(a.name, b.name)
        XCTAssertEqual(a.sessions.map(\.id), ["left", "right", "mac-pinned"])
        XCTAssertEqual(a.latest?.id, "left")
        XCTAssertEqual(a.counts.total, 3)
        XCTAssertEqual(a.counts.unread, 1)
        XCTAssertEqual(b.sessions.map(\.id), ["sibling"])
        XCTAssertEqual(b.counts.unread, 0)
        XCTAssertEqual(index.counts.total, 4)
    }

    func testEmptyProjectsScratchAndMissingProjectDoNotLoseOrDuplicateRows() throws {
        let data = catalog(
            [Project(id: "empty", name: "空目录"), Project(id: "chat", name: "自由对话")],
            [session("free", "scratch", 3), session("past", "removed", 7, title: " \n ")])
        let index = ProjectIndex(catalog: data)
        XCTAssertEqual(index.groups.map(\.id).sorted(), ["chat", "empty", "removed", "scratch"])
        let empty = try XCTUnwrap(index.groups.first { $0.id == "empty" })
        XCTAssertTrue(empty.canCompose)
        XCTAssertNil(empty.latest)
        let scratch = try XCTUnwrap(index.groups.first(where: \.isScratch))
        XCTAssertTrue(scratch.canCompose)
        XCTAssertEqual(scratch.latest?.id, "free")
        XCTAssertNotEqual(scratch.name, index.groups.first { $0.id == "chat" }?.name)
        let orphan = try XCTUnwrap(index.groups.first { $0.id == "removed" })
        XCTAssertFalse(orphan.canCompose)
        XCTAssertEqual(orphan.latest?.displayTitle, "新对话")
        XCTAssertEqual(ProjectIndex(catalog: catalog([], [])).groups.map(\.id), ["scratch"])
    }

    func testAttentionUsesMacStatusesAndExcludesRunningStoppedAndRevertedSessions() {
        let pending = [
            "待合并", "未完成", "未发出", "撤回未完成", "需要处理冲突", "撤回遇到冲突",
            "已合并 2 个文件，1 个冲突", "已合并 2 个文件，仍有修改待处理",
        ]
        for status in pending {
            XCTAssertTrue(session("s", "a", 1, status: status).needsAttention, status)
        }
        for status in ["新对话", "已完成", "已撤回", "已停止", "已合并到 Mac", "本机已有相同内容"] {
            XCTAssertFalse(session("s", "a", 1, status: status, unread: true).needsAttention, status)
        }
        XCTAssertFalse(session("s", "a", 1, status: "待合并", running: true).needsAttention)
    }

    func testScopesOverlapAndRecentSortUsesOnlyTheMatchingConversations() {
        let data = catalog(
            [Project(id: "a", name: "图册"), Project(id: "b", name: "速记"), Project(id: "c", name: "空项目")],
            [
                session("new", "a", 90), session("review", "a", 10, status: "待合并", unread: true),
                session("run", "a", 40, status: "正在提交", running: true),
                session("stop", "b", 50, status: "已停止", unread: true),
            ])
        let index = ProjectIndex(catalog: data)
        XCTAssertEqual(index.counts[.all], 4)
        XCTAssertEqual(index.counts[.active], 1)
        XCTAssertEqual(index.counts[.unread], 2)
        XCTAssertEqual(index.counts[.attention], 1)
        func results(_ scope: ConversationScope) -> [ProjectResult] {
            index.results(scope: scope, query: "", pinned: [], order: .recent).rows
        }
        XCTAssertEqual(results(.all).first?.id, "a")
        XCTAssertEqual(results(.unread).map(\.id), ["b", "a"])
        XCTAssertEqual(results(.unread).flatMap { $0.matches ?? [] }.map(\.id), ["stop", "review"])
        XCTAssertEqual(results(.active).first?.matches?.map(\.id), ["run"])
        XCTAssertEqual(results(.attention).first?.matches?.map(\.id), ["review"])
        XCTAssertEqual(results(.attention).count, 1)
    }

    func testProjectQueriesStayCollapsedWhileMultiFieldSearchRequiresOneMatchingSession() throws {
        let data = catalog(
            [Project(id: "a", name: "共享图册"), Project(id: "b", name: "空目录")],
            [
                session("sync", "a", 5, title: "增量同步", status: "待合并", bot: "reader"),
                session("layout", "a", 8, title: "列表排版", unread: true),
            ])
        let index = ProjectIndex(catalog: data)
        func find(_ query: String, _ scope: ConversationScope = .all) -> [ProjectResult] {
            index.results(scope: scope, query: query, pinned: [], order: .recent).rows
        }
        XCTAssertEqual(find("空目录").map(\.id), ["b"])
        let nameOnly = try XCTUnwrap(find(" 共享  图册 ").first)
        XCTAssertNil(nameOnly.matches)
        let query = "图册\n同步  CoDeX 代码审阅  开发助手 简明模型 待合并"
        XCTAssertEqual(find(query).first?.matches?.map(\.id), ["sync"])
        XCTAssertEqual(find("图册", .unread).first?.matches?.map(\.id), ["layout"])
        XCTAssertTrue(find(query, .unread).isEmpty)
        XCTAssertTrue(find("排版 代码审阅").isEmpty)
    }

    func testPinnedProjectsPrecedeBothSortOrdersAndDoNotBypassFilters() {
        let data = catalog(
            [Project(id: "b", name: "B"), Project(id: "a", name: "A"), Project(id: "c", name: "C")],
            [session("one", "a", 20), session("two", "b", 40, unread: true), session("three", "scratch", 60)])
        let index = ProjectIndex(catalog: data)
        func ids(_ order: ProjectOrder, _ scope: ConversationScope = .all) -> [String] {
            index.results(scope: scope, query: "", pinned: ["c", "missing"], order: order).rows.map(\.id)
        }
        XCTAssertEqual(ids(.recent), ["c", "b", "a", "scratch"])
        XCTAssertEqual(ids(.name), ["c", "a", "b", "scratch"])
        XCTAssertEqual(ids(.recent, .unread), ["b"])
    }

    func testSearchCountsApplyTheQueryButRemainIndependentOfTheCurrentFilter() {
        let data = catalog(
            [Project(id: "a", name: "图册"), Project(id: "b", name: "速记")],
            [
                session("a1", "a", 1, title: "导出", status: "待合并", unread: true),
                session("a2", "a", 2, title: "导入", running: true),
                session("b1", "b", 3, title: "导出", running: true),
            ])
        let index = ProjectIndex(catalog: data)
        let result = index.results(scope: .active, query: "图册 导出", pinned: [], order: .recent)
        XCTAssertTrue(result.rows.isEmpty)
        XCTAssertEqual(result.counts.active, 0)
        XCTAssertEqual(result.counts.unread, 1)
        XCTAssertEqual(result.counts.attention, 1)
        let album = index.results(scope: .all, query: "图册", pinned: [], order: .recent)
        XCTAssertNil(album.rows.first?.matches)
        XCTAssertEqual(album.counts.total, 2)
        XCTAssertEqual(album.counts.active, 1)
    }

    func testMacAttentionIncludesEarlierReviewAndCanClearLegacyStatus() throws {
        var active = session("s1", "a", 3, status: "正在提交", running: true)
        active.attentionID = "first"
        active.attentionReason = "待合并"
        var matching = session("s2", "a", 2, status: "待合并")
        XCTAssertTrue(matching.needsAttention)
        matching.attentionReason = ""
        XCTAssertFalse(matching.needsAttention)
        let data = catalog([Project(id: "a", name: "样例")], [active, matching])
        let index = ProjectIndex(catalog: data)
        XCTAssertEqual(index.counts.active, 1)
        XCTAssertEqual(index.counts.attention, 1)
        let matches = index.results(scope: .attention, query: "待合并", pinned: [], order: .recent).rows
        XCTAssertEqual(matches.first?.matches?.map(\.id), ["s1"])
        let encoded = try JSONEncoder().encode(active)
        XCTAssertEqual(try JSONDecoder().decode(Session.self, from: encoded), active)
    }

    func testProjectLabelUsesEnoughOfTheIdentifierToDisambiguate() {
        let data = catalog(
            [Project(id: "0000000001", name: "样本"), Project(id: "0000000002", name: "样本")],
            [session("a", "ddeeff012", 2), session("b", "ddeeff123", 1)])
        XCTAssertNotEqual(data.projectLabel("0000000001"), data.projectLabel("0000000002"))
        XCTAssertNotEqual(data.projectLabel("ddeeff012"), data.projectLabel("ddeeff123"))
    }

    func testSearchMatchesWidthCaseAndAccentsWithoutJoiningUnrelatedFields() throws {
        let data = catalog([Project(id: "a", name: "图册")], [session("s", "a", 1, title: "Café 预览")])
        let index = ProjectIndex(catalog: data)
        let group = try XCTUnwrap(index.groups.first { $0.id == "a" })
        XCTAssertEqual(group.matching(query: "图册 CAFE Ｃｏｄｅｘ").map(\.id), ["s"])
        XCTAssertTrue(group.matching(query: "预览已完成").isEmpty)
    }

    func testWaitingForDesktopIsActiveAndNeedsAttentionWithoutDuplicatingLabels() {
        let legacy = session("wait1", "p", 1, status: "等待你批准", running: true)
        var current = session("wait2", "p", 2, status: "请在 Mac 上批准", running: true)
        current.attentionReason = current.status
        let moving = session("move", "p", 3, status: "正在撤回", running: true)
        let data = catalog([Project(id: "p", name: "样例")], [legacy, current, moving])
        let index = ProjectIndex(catalog: data)
        XCTAssertEqual(index.counts.active, 3)
        XCTAssertEqual(index.counts.attention, 2)
        for item in [legacy, current] {
            XCTAssertEqual(item.statusLabel(in: data), "请在 Mac 上批准")
        }
        XCTAssertEqual(moving.statusLabel(in: data), "正在撤回")
    }

    func testOlderMacCanLocateEarlierChangeInAnOpenedThread() {
        func turn(_ id: String, _ status: String, local: String = "") -> Turn {
            Turn(
                id: id, prompt: "", answer: "", provider: "codex", botName: "", model: "", status: status,
                running: false, canCancel: false, canApply: false, canUndo: false, error: "", activity: "",
                files: [], phase: "done", localOp: local, groupID: nil, assignment: nil)
        }
        var summary = session("s", "a", 20)
        let items = [
            turn("review", "待合并"), turn("applying", "待合并", local: "apply"),
            turn("reverted", "已撤回"), turn("latest", "已完成"),
        ]
        XCTAssertEqual(Conversation(session: summary, turns: items).earlierReview?.id, "review")
        XCTAssertNil(Conversation(session: summary, turns: [items[0]]).earlierReview)
        summary.attentionReason = ""
        XCTAssertNil(Conversation(session: summary, turns: items).earlierReview)
    }
}

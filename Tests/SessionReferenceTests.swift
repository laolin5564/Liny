import AppKit
import Foundation

/// Synthetic records in a temporary library. No engine, network, model or account.
@main @MainActor
private enum SessionReferenceTests {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-references-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("State").path, 1)
        precondition(Identity.root.path == root.appendingPathComponent("State").path)
        _ = NSApplication.shared
        try checkRecord()

        let ws = Workspace()
        defer { ws.close() }
        ws.library.notifications = false
        let a = Project(path: root.appendingPathComponent("A/Sample").path)
        let b = Project(path: root.appendingPathComponent("B/Sample").path)
        let here = Conversation(pid: a.id, label: "当前工作", updated: 50)
        let first = Conversation(id: "aaaaaa" + String(repeating: "0", count: 26), pid: a.id, label: "登录优化", updated: 40)
        let second = Conversation(id: "bbbbbb" + String(repeating: "0", count: 26), pid: a.id, label: "登录优化", updated: 30)
        let other = Conversation(pid: b.id, label: "登录优化", updated: 20)
        let origin = HistoryOrigin(source: "codex", native: "fixture", count: 2, partial: false, hasAssistant: true)
        let imported = Conversation(pid: b.id, label: "旧方案", updated: 10, imported: origin)
        ws.library.projects = [a, b]
        ws.library.sessions = [here, first, second, other, imported]
        ws.library.selected = here.id

        var full = turn(a, first.id, 1, "登录按钮怎么改？", "使用系统按钮。")
        full.blocks += [
            step("ok", "subagent", "ok", detail: "成员甲的结论"),
            step("old", "subagent", "error", detail: "成员乙的结论\n\n未并入主持人的副本。文件冲突，涉及 a.swift"),
            step("failed", "subagent", "error", detail: "连接失败"),
            step("tool", "tool", "ok", detail: "秘密工具输出"),
        ]
        full.files = [
            Change(path: "Sources/Login.swift", kind: "modified", plus: 3, minus: 1, binary: false),
            Change(path: "logo.png", kind: "added", plus: 0, minus: 0, binary: true),
        ]
        full.verifications = [
            CandidateCheck(
                id: "check", state: "passed", command: "make verify", source: "user", host: "local",
                output: "12 项通过", started: 1, ended: 2, exitCode: 0),
            CandidateCheck(
                id: "busy", state: "running", command: "make slow", source: "user", host: "local", output: "",
                started: 1, ended: 0),
        ]
        var stopped = turn(a, first.id, 3, "继续", "")
        stopped.phase = "cancelled"
        var running = turn(a, first.id, 4, "进行中的问题", "未完成的回答")
        running.phase = "run"
        let rows = [
            full, stopped, running, turn(a, second.id, 1, "第二个会话", "另一份回答"),
            turn(b, other.id, 1, "跨项目问题", "使用 PhotoCache。"), turn(a, here.id, 1, "眼前的问题", "眼前的回答"),
        ]
        for row in rows { ws.receive(Event(kind: "turn", turn: row)) }

        checkCandidates(ws, a: a, b: b, first: first, second: second, here: here, imported: imported, full: full)
        checkSearch(ws, b: b, other: other)
        checkBrowser(ws, project: b)
        let immediate = ws.sessionReferenceIndex()
        let prepared = await SessionReferenceIndex.prepare(library: ws.library, turns: ws.turns, current: here.id)
        precondition(prepared?.candidates.map(\.id) == immediate.candidates.map(\.id))
        precondition(prepared?.sourceIDs == Set(immediate.candidates.map(\.id)))
        precondition(prepared?.projects == immediate.projects)
        let interrupted = SessionReferenceIndex(
            library: ws.library, turns: ws.turns, current: here.id, cancelled: { true })
        precondition(interrupted.candidates.isEmpty && interrupted.projects.isEmpty && interrupted.sourceIDs.isEmpty)
        try await checkPreviews(ws, first: first, imported: imported, full: full)
        checkNavigation(ws, first: first, here: here, full: full)
        print("Session reference tests passed: records, six sources, duplicate names, search, previews and navigation")
    }

    private static func checkRecord() throws {
        let sent = try JSONDecoder().decode(
            SessionReference.self, from: Data(#"{"sid":"s","kind":"reply","title":"标题","jid":"j"}"#.utf8))
        precondition(sent.source == .reply && sent.jid == "j" && sent.itemID == nil && sent.excerpt == nil)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sent)) as! [String: Any]
        precondition(Set(object.keys) == ["sid", "kind", "title", "jid"])

        var frozen = sent
        frozen.title = "改名"
        frozen.excerpt = "原文"
        precondition(frozen.id == sent.id && frozen != sent)
        let restored = try JSONDecoder().decode(SessionReference.self, from: JSONEncoder().encode(frozen))
        precondition(restored == frozen)
        var later = sent
        later.jid = "k"
        precondition([sent, frozen, later].uniqueSources == [sent, later])
        var selected = [sent]
        selected.toggleSource(later)
        precondition(selected == [sent, later])
        selected.toggleSource(frozen)
        precondition(selected == [later])
        precondition(Set(SessionReferenceKind.allCases.map(\.rawValue)) == ["session", "reply", "member", "change", "check", "import"])
    }

    private static func checkCandidates(
        _ ws: Workspace, a: Project, b: Project, first: Conversation, second: Conversation, here: Conversation,
        imported: Conversation, full: Turn
    ) {
        let index = ws.sessionReferenceIndex()
        let all = index.candidates
        precondition(Set(all.map(\.id)).count == all.count && all.allSatisfy { $0.reference.excerpt == nil })
        precondition(Set(all.map(\.kind)) == Set(SessionReferenceKind.allCases))
        precondition(Set(index.projects.map(\.name)) == ["Sample（A）", "Sample（B）"])

        let sessions = all.filter { $0.kind == .session }
        precondition(sessions.count == 3 && !sessions.contains { $0.reference.sid == here.id })
        precondition(Set(sessions.map(\.reference.title)).count == 3)
        precondition(sessions[0].session == "登录优化 #aaaaaa" && sessions[1].session == "登录优化 #bbbbbb")
        precondition(sessions[2].session == "登录优化" && sessions[2].projectID == b.id)
        precondition(all.contains { $0.kind == .reply && $0.reference.sid == here.id })

        let mine = all.filter { $0.reference.sid == first.id }
        precondition(mine.filter { $0.kind == .reply }.map(\.reference.jid) == [full.jid])
        precondition(mine.filter { $0.kind == .member }.map(\.reference.itemID) == ["ok", "old"])
        precondition(mine.filter { $0.kind == .member }.map(\.detail) == ["成员甲的结论", "成员乙的结论"])
        precondition(mine.filter { $0.kind == .change }.map(\.reference.path) == ["Sources/Login.swift"])
        precondition(mine.filter { $0.kind == .check }.map(\.reference.itemID) == ["check"])
        precondition(all.filter { $0.kind == .imported }.map(\.reference.sid) == [imported.id])
    }

    private static func checkSearch(_ ws: Workspace, b: Project, other: Conversation) {
        let index = ws.sessionReferenceIndex()
        precondition(index.matches("").count == index.candidates.count)
        precondition(index.matches("photocache", kind: .reply).map(\.reference.sid) == [other.id])
        precondition(index.matches("ＰＨＯＴＯＣＡＣＨＥ", kind: .session).map(\.reference.sid) == [other.id])
        precondition(index.matches("登录优化", kind: .session).count == 3)
        precondition(index.matches("登录优化", kind: .session, projectID: b.id).map(\.reference.sid) == [other.id])
        precondition(index.matches("登录优化 make").map(\.kind) == [.check])
        precondition(index.matches("login.swift").first?.kind == .change)
        precondition(index.matches("秘密工具输出").isEmpty && index.matches("未完成的回答").isEmpty)
    }

    private static func checkBrowser(_ ws: Workspace, project: Project) {
        let index = ws.sessionReferenceIndex()
        let sessions = index.matches("登录", kind: .session)
        precondition(sessions.count == 3)
        let request = SessionReferenceBrowser.Request(text: "登录", kind: .session, version: 1)
        let local = SessionReferenceBrowser.Request(text: "登录", kind: .session, project: project.id, version: 1)
        let replies = SessionReferenceBrowser.Request(text: "登录", kind: .reply, version: 1)
        var browser = SessionReferenceBrowser([])

        // Before results arrive, the top boundary and each individual toggle matter.
        browser.press(.up, for: request)
        browser.press(.down, for: request)
        browser.press(.toggle, for: request)
        browser.press(.down, for: request)
        browser.press(.toggle, for: request)
        precondition(!browser.canFinish(for: request))
        precondition(browser.replace(sessions, for: request))
        precondition(browser.current?.id == sessions[2].id)
        precondition(browser.chosen == [sessions[1].reference, sessions[2].reference])
        browser.press(.toggle, for: request)
        precondition(browser.chosen == [sessions[1].reference])
        precondition(browser.reveal(sessions[1].id))
        precondition(!browser.reveal("missing") && browser.current?.id == sessions[1].id)

        // Refresh by identity rather than by the previous position.
        var refresh = request
        refresh.version += 1
        browser.replace([sessions[1], sessions[2], sessions[0]], for: refresh)
        precondition(browser.position == 0 && browser.current?.id == sessions[1].id)
        browser.press(.down, for: refresh)
        precondition(browser.current?.id == sessions[2].id)

        // A Return belonging to a different project or category must never select an unrelated result.
        browser.press(.toggle, for: local)
        browser.replace(index.matches("登录", kind: .reply), for: replies)
        precondition(browser.chosen == [sessions[1].reference])
        browser.press(.toggle, for: request)
        browser.replace([sessions[2]], for: local)
        precondition(browser.chosen == [sessions[1].reference])
        browser.press(.toggle, for: request)
        precondition(!browser.canFinish(for: request))
        browser.clearPending()  // Escape during a deferred ⌘↩.
        precondition(!browser.replace(sessions, for: request))
        precondition(browser.chosen == [sessions[1].reference])

        // Initial index creation may bump the snapshot version while a key is queued.
        var first = SessionReferenceBrowser([])
        first.press(.down, for: .init())
        first.press(.toggle, for: .init())
        first.replace(sessions, for: .init(version: 1))
        precondition(first.chosen == [sessions[1].reference])
        let empty = SessionReferenceBrowser.Request(text: "无结果")
        first.press(.toggle, for: empty)
        precondition(!first.canFinish(for: empty))
        precondition(!first.replace([], for: empty))
        precondition(first.current == nil && first.chosen == [sessions[1].reference])
        precondition(first.canFinish(for: empty))
    }

    private static func checkPreviews(
        _ ws: Workspace, first: Conversation, imported: Conversation, full: Turn
    ) async throws {
        let mine = ws.sessionReferenceIndex().candidates.filter { $0.reference.sid == first.id }
        func reference(_ kind: SessionReferenceKind) -> SessionReference {
            mine.first { $0.kind == kind }!.reference
        }
        precondition(ws.referenceText(reference(.reply)) == "使用系统按钮。")
        precondition(ws.referenceText(reference(.member)) == "成员甲的结论")
        precondition(ws.referenceText(reference(.check))?.contains("12 项通过") == true)
        var session = reference(.session)
        precondition(ws.referenceText(session)?.contains("使用系统按钮。") == true)
        precondition(ws.referenceText(session)?.contains("未完成的回答") == false)
        session.jid = full.jid
        precondition(ws.hasReferenceSource(session))
        session.jid = "missing"
        precondition(!ws.hasReferenceSource(session))

        let folder = Identity.root.appendingPathComponent("Imported")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let transcript: [String: Any] = [
            "source": "codex", "native": "fixture",
            "messages": [["role": "user", "text": "旧问题"], ["role": "assistant", "text": "旧回答"]],
        ]
        try JSONSerialization.data(withJSONObject: transcript)
            .write(to: folder.appendingPathComponent(imported.id + ".json"))
        let history = ws.sessionReferenceIndex().candidates.first { $0.kind == .imported }!.reference
        let text = await ws.referencePreview(history)
        precondition(text?.contains("旧问题") == true && text?.contains("旧回答") == true)

        let change = reference(.change)
        let offline = await ws.referencePreview(change)
        precondition(offline == nil && ws.pendingDiff.isEmpty)
        ws.ready = true
        let request = Task { await ws.referencePreview(change) }
        for _ in 0..<200 where ws.pendingDiff.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        precondition(ws.pendingDiff.count == 1)
        ws.receive(Event(kind: "diff", jid: full.jid, path: change.path, text: "@@\n-旧\n+新"))
        let patch = await request.value
        precondition(patch == "@@\n-旧\n+新" && ws.pendingDiff.isEmpty && ws.inspectID == nil)
        ws.ready = false
    }

    private static func checkNavigation(_ ws: Workspace, first: Conversation, here: Conversation, full: Turn) {
        let mine = ws.sessionReferenceIndex().candidates.filter { $0.reference.sid == first.id }
        var reply = mine.first { $0.kind == .reply }!.reference
        let change = mine.first { $0.kind == .change }!.reference
        precondition(ws.showSessionReference(reply) && ws.library.selected == first.id && ws.revealTurnID == full.jid)
        ws.select(here.id)
        precondition(ws.showSessionReference(change) && ws.inspectorVisible)
        precondition(ws.inspectID == full.jid && ws.inspectPath == change.path)

        let revision = ws.sessionReferenceRevision
        reply.excerpt = "已保存的原文"
        ws.select(here.id)
        ws.deleteConversation(first.id)
        precondition(ws.sessionReferenceRevision != revision && !ws.hasReferenceSource(reply))
        precondition(!ws.showSessionReference(reply) && ws.library.selected == here.id)
        precondition(reply.excerpt == "已保存的原文")
        // The remaining conversation no longer needs a suffix.
        precondition(ws.sessionReferenceIndex().candidates.allSatisfy { !$0.session.contains("#") })
    }

    private static func step(_ id: String, _ kind: String, _ state: String, body: String = "", detail: String = "")
        -> Step
    {
        Step(id: id, kind: kind, body: body, name: "", state: state, detail: detail, provider: "codex")
    }

    private static func turn(_ project: Project, _ sid: String, _ time: Double, _ prompt: String, _ answer: String)
        -> Turn
    {
        Turn(
            jid: Identity.new(), sid: sid, project: project.path, prompt: prompt, model: "fixture", effort: "",
            mode: .ask, auto: false, attachments: [], started: time, accepted: time, ended: time + 1, phase: "done",
            error: "", blocks: answer.isEmpty ? [] : [step("answer", "text", "ok", body: answer)],
            liveModel: "", native: "", files: [], conflicts: [], written: [], merge: "none", mergeError: "",
            branch: "", fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
            duration: 0, steps: 0, provider: "codex")
    }
}

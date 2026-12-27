import AppKit
import Foundation

/// Temporary local library only. No engine, model, account, or real project data.
@main @MainActor
private enum ProjectMemoryTests {
    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-memory-\(UUID())")
        let a = root.appendingPathComponent("A/Sample")
        let b = root.appendingPathComponent("B/Sample")
        try fm.createDirectory(at: a, withIntermediateDirectories: true)
        try fm.createDirectory(at: b, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("State").path, 1)
        precondition(Identity.root.path == root.appendingPathComponent("State").path)
        _ = NSApplication.shared
        let ws = Workspace()
        defer { ws.close() }
        ws.library.notifications = false
        let legacy = try JSONEncoder().encode(ws.library)
        precondition(!String(decoding: legacy, as: UTF8.self).contains("projectMemories"))
        let old = try JSONDecoder().decode(Library.self, from: legacy)
        precondition(old.projectMemories == nil)
        ws.openProject(a)
        let first = ws.currentProject!
        let session = ws.current!.id
        ws.openProject(b)
        let second = ws.currentProject!
        precondition(first.name == second.name && first.id != second.id)
        try checkSourceAndHistory(ws, project: first, sid: session, other: second)
        try checkRestoreOwnership(ws, first, second)
        try checkArchivedDraft(ws, first, second)
        try checkScopeAndSearch(ws, project: first, other: second)
        await checkIndex(project: first, other: second)
        await checkBrowser(first)
        try checkWriteFailure(ws)
        print(
            "Project memory tests passed: sources, corrections, history, isolation, personal scope and local retrieval"
        )
    }

    private static func checkSourceAndHistory(_ ws: Workspace, project: Project, sid: String, other: Project) throws {
        let source = turn(project, sid: sid, prompt: "列表怎么排序？", answer: "相册列表按标题排序。")
        ws.receive(Event(kind: "turn", turn: source))
        ws.remember(source)
        let initial = ws.memorySheet!.draft!
        precondition(ws.currentProject?.id == other.id && ws.memorySheet?.project.id == project.id)
        precondition(initial.body == source.answer && initial.scope == .project && initial.policy == .relevant)
        precondition(ws.saveProjectMemory(initial))
        precondition(ws.saveProjectMemory(initial))
        precondition(ws.memories(in: project).count == 1 && ws.memories(in: other).isEmpty)
        let refs = ws.memoryReferences(project: project, query: "读取相册列表")
        precondition(refs == [initial.reference])
        precondition(refs[0].displayHeading == nil && refs[0].body == "相册列表按标题排序。")
        var named = initial
        named.title = "排序规则"
        precondition(named.reference.displayHeading == "排序规则")
        precondition(named.editable.title == named.title && initial.editable.title.isEmpty)
        precondition(ws.memoryReferences(project: other, query: "读取相册列表").isEmpty)
        precondition(ws.memorySource(refs[0]) == source)
        ws.showMemorySource(refs[0])
        precondition(ws.memorySheet == nil && ws.current?.id == sid && ws.revealTurnID == source.id)
        var wrong = refs[0]
        wrong.sourceSID = Identity.new()
        precondition(ws.memorySource(wrong) == nil)

        var past = turn(project, sid: sid, prompt: "显示相册", answer: "好的")
        past.memoryRefs = refs
        ws.receive(Event(kind: "turn", turn: past))
        var queued = Submission(
            sid: sid, project: project.path, prompt: "显示相册", mode: .ask, model: "fixture",
            effort: "", auto: false, attachments: [])
        queued.memoryRefs = refs
        ws.library.pending.append(queued)
        let fix = turn(project, sid: sid, prompt: "相册列表改为按拍摄时间排序。", answer: "收到")
        ws.receive(Event(kind: "turn", turn: fix))
        ws.remember(fix, text: fix.prompt)
        let correction = initial.corrected(by: ws.memorySheet!.draft!)
        precondition(correction.id == initial.id && correction.body == fix.prompt)
        precondition(ws.saveProjectMemory(correction))
        let saved = try read()
        precondition(saved.projectMemories?.count == 1)
        let updated = saved.projectMemories!.first!
        precondition(updated.revision == 2 && updated.history.map(\.reference) == refs)
        precondition(updated.title == fix.prompt.shortened)
        precondition(updated.sourceJID == fix.id && ws.memorySource(updated.reference) == fix)
        precondition(ws.memoryReferences(project: project, query: "相册") == [updated.reference])
        precondition(saved.pending.last == queued && ws.history.first { $0.id == past.id }?.memoryRefs == refs)
        let encoded = try JSONEncoder().encode(updated.reference)
        let payload = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        precondition(Set(payload.keys) == ["id", "title", "body", "revision", "sourceJID", "sourceSID"])
        precondition(payload["body"] as? String == fix.prompt && payload["revision"] as? Int == 2)

        let rollback = updated.restoring(updated.history[0])
        precondition(rollback.revision == 2 && rollback.id == updated.id && rollback.history == updated.history)
        precondition(rollback.body == initial.body && ws.memorySource(rollback.reference) == source)
        precondition(ws.memoryReferences(project: project, query: "相册") == [updated.reference])
        precondition(ws.saveProjectMemory(rollback))
        let restored = try read().projectMemories!.first!
        precondition(restored.revision == 3 && restored.history.map(\.reference) == [refs[0], updated.reference])
        precondition(restored.title == initial.title && restored.sourceJID == initial.sourceJID)
        precondition(ws.memoryReferences(project: project, query: "相册") == [restored.reference])
        precondition(ws.deleteProjectMemory(restored))
        let deleted = try read()
        precondition(deleted.projectMemories == nil && deleted.pending.last == queued)
        precondition(ws.history.first { $0.id == past.id }?.memoryRefs == refs)
        precondition(ws.memoryReferences(project: project, query: "相册").isEmpty)
        let pastCopy = try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(past))
        precondition(pastCopy.memoryRefs == refs && ws.memorySource(refs[0]) == source)
    }

    private static func checkRestoreOwnership(_ ws: Workspace, _ first: Project, _ second: Project) throws {
        let original = ProjectMemory(pid: first.id, title: "规则", body: "采用 A")
        precondition(ws.saveProjectMemory(original))
        var personal = original
        personal.body = "规则"
        personal.scope = .personal
        personal.pid = second.id
        precondition(ws.saveProjectMemory(personal))
        let current = try read().projectMemories!.first!
        var edited = current
        edited.setScope(projectID: first.id, originalID: current.pid)
        precondition(edited.scope == .project && edited.pid == first.id)
        edited.setScope(projectID: nil, originalID: current.pid)
        precondition(edited == current)
        let draft = current.restoring(current.history[0]).editable
        precondition(draft.pid == first.id && draft.scope == .project)
        precondition(ws.saveProjectMemory(draft))
        let saved = try read().projectMemories!.first!
        precondition(saved.revision == 3 && saved.title == "规则" && saved.body == "采用 A")
        precondition(saved.applies(to: first) && !saved.applies(to: second))
        var legacy = original.version
        legacy.pid = nil
        let old = try JSONDecoder().decode(MemoryRevision.self, from: JSONEncoder().encode(legacy))
        precondition(current.restoring(old).pid == current.pid)
        precondition(ws.deleteProjectMemory(saved))
    }

    private static func checkScopeAndSearch(_ ws: Workspace, project: Project, other: Project) throws {
        let local = ProjectMemory(pid: project.id, title: "登录策略", body: "用系统账户登录。", policy: .always)
        let image = ProjectMemory(pid: project.id, title: "缩略图缓存", body: "这个项目的 PhotoCache 存在设备端。")
        let storage = ProjectMemory(pid: project.id, title: "持久化", body: "SQLite 存储缩略图索引。")
        let alternate = ProjectMemory(pid: other.id, title: "缩略图", body: "另一个项目的规则。", policy: .always)
        var personal = ProjectMemory(pid: project.id, title: "回复语言", body: "使用中文", policy: .always, scope: .personal)
        var disabled = ProjectMemory(pid: project.id, title: "SQLite", body: "已停用的内容", policy: .disabled)
        for entry in [local, image, storage, alternate, personal, disabled] {
            precondition(ws.saveProjectMemory(entry))
        }
        func matches(_ text: String) -> [MemoryReference] { ws.memoryReferences(project: project, query: text) }
        let common = Set([personal.id, local.id])
        precondition(Set(matches("").map(\.id)) == common)
        precondition(Set(matches("What is this project?").map(\.id)) == common)
        precondition(Set(matches("查看账单").map(\.id)) == common)
        precondition(Set(matches("请检查一下这个项目的账单").map(\.id)) == common)
        precondition(matches("缩略图").suffix(2).map(\.id) == [image.id, storage.id])
        precondition(matches("SQLITE").last == storage.reference)
        precondition(matches("ｓｑｌｉｔｅ").last == storage.reference)
        precondition(matches("cache").last == image.reference)
        precondition(matches("photocache").last == image.reference)
        precondition(Set(ws.memoryReferences(project: other, query: "缩略图").map(\.id)) == [alternate.id, personal.id])
        personal.scope = .project
        precondition(ws.saveProjectMemory(personal))
        precondition(ws.memoryReferences(project: other, query: "缩略图") == [alternate.reference])
        disabled.policy = .relevant
        precondition(ws.saveProjectMemory(disabled))
        precondition(matches("sqlite").suffix(2).map(\.id) == [disabled.id, storage.id])
        let latest = try read()
        let restored = MemoryIndex(project: project, memories: latest.projectMemories!)
        precondition(restored.references(query: "sqlite") == matches("sqlite"))
        precondition(!ws.saveProjectMemory(ProjectMemory(pid: project.id, title: "空", body: "\n ")))
        ws.openProjectMemory(other)
        precondition(ws.memorySheet?.project == other && ws.memorySheet?.draft == nil)
    }

    private static func checkIndex(project: Project, other: Project) async {
        let title = ProjectMemory(id: "02", pid: project.id, title: "ClientCache", body: "相册", updated: 1)
        let both = ProjectMemory(id: "01", pid: project.id, title: "相册", body: "相册", updated: 0)
        let body = ProjectMemory(id: "03", pid: project.id, title: "收藏夹", body: "相册 相册 相册", updated: 1)
        let pinned = ProjectMemory(
            id: "04", pid: project.id, title: "个人", body: "Always", policy: .always, scope: .personal, updated: 0)
        var rows = [body, title, both, pinned]
        let preview = await MemoryIndex.prepare(project: project, memories: rows)!
        let expected = [pinned.reference, both.reference, title.reference, body.reference]
        precondition(preview.references(query: "相册 相册") == expected)
        precondition(MemoryIndex.lookup(project: project, memories: rows).references(query: "相册") == expected)
        precondition(MemoryIndex.lookup(project: other, memories: rows).references(query: "相册") == [pinned.reference])
        let local = await MemoryFilter(query: "  cache  相册 ", scope: .project).matching(rows)
        let personal = await MemoryFilter(scope: .personal).matching(rows)
        let unchanged = await MemoryFilter(query: "  ").matching(rows)
        precondition(local == [title] && personal == [pinned] && unchanged == rows)
        var localVersion = pinned
        localVersion.scope = .project
        localVersion.policy = .relevant
        let reverted = pinned.restoring(localVersion.version)
        precondition(reverted.scope == .project && reverted.policy == .relevant && reverted.id == pinned.id)

        // Changing content without changing the row count or IDs must invalidate the snapshot.
        rows[0].body = "导出照片"
        let changed = MemoryIndex.lookup(project: project, memories: rows)
        precondition(changed.references(query: "导出") == [pinned.reference, rows[0].reference])
        rows[0].policy = .disabled
        let disabled = MemoryIndex.lookup(project: project, memories: rows)
        precondition(disabled.references(query: "导出") == [pinned.reference])
        precondition(!changed.matches(project: project, memories: rows))
        precondition(preview.references(query: "相册") == expected)
    }

    private static func checkBrowser(_ project: Project) async {
        let longText = String(repeating: "👩‍💻", count: 400) + "\n同步 CameraCache\t" + String(repeating: "尾", count: 500)
        let a = ProjectMemory(id: "a", pid: project.id, title: "相册", body: longText)
        let b = ProjectMemory(id: "b", pid: project.id, title: "相册", body: "其他规则")
        let c = ProjectMemory(id: "c", pid: project.id, title: "偏好", body: "简体中文", scope: .personal)
        let filter = MemoryFilter(query: "相册 cache", scope: .project)
        let matches = await filter.matching([a, b, c])
        precondition(matches == [a] && filter.includes(a) && !filter.includes(b))
        let snippet = filter.snippet(in: longText)
        precondition(snippet.hasPrefix("…") && snippet.hasSuffix("…") && snippet.contains("CameraCache"))
        precondition(snippet.count <= 98 && !snippet.contains("\n") && !snippet.contains("\t"))
        precondition(MemoryFilter().snippet(in: "短文") == "短文")
        precondition(MemoryFilter(query: "短文").snippet(in: "短文") == "短文")
        precondition(MemoryFilter().snippet(in: "").isEmpty)

        var rows = MemoryResults()
        rows.replace([a, b, c], reset: true)
        precondition(rows.current?.id == a.id)
        rows.select(1)
        rows.replace([c, a, b], reset: false)
        precondition(rows.current?.id == b.id && rows.selected == 2)
        rows.replace([c, a], reset: false)
        precondition(rows.current?.id == a.id)
        rows.replace([a, b, c], reset: true, prefer: b.id)
        precondition(rows.current?.id == b.id)
        rows.replace([a, c], reset: false)
        precondition(rows.current?.id == c.id)
        rows.replace([a, c], reset: true)
        precondition(rows.current?.id == a.id)
        rows.select(-1)
        precondition(rows.selected == 0)
        rows.select(20)
        precondition(rows.current?.id == c.id)
        rows.replace([], reset: false)
        precondition(rows.current == nil && rows.selected == 0)
    }

    private static func checkWriteFailure(_ ws: Workspace) throws {
        let original = ws.library.projectMemories!
        let fm = FileManager.default
        let path = Identity.libraryURL
        let backup = path.appendingPathExtension("previous")
        try fm.moveItem(at: path, to: backup)
        try fm.createDirectory(at: path, withIntermediateDirectories: false)
        try Data().write(to: path.appendingPathComponent("fixture"))
        var edit = original[0]
        edit.body = "未能写入的更正"
        precondition(!ws.saveProjectMemory(edit) && ws.library.projectMemories == original)
        precondition(!ws.deleteProjectMemory(edit) && ws.library.projectMemories == original)
        try fm.removeItem(at: path)
        try fm.moveItem(at: backup, to: path)
        let restored = try read()
        precondition(restored.projectMemories == original)
    }

    private static func read() throws -> Library {
        try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
    }

    private static func turn(_ project: Project, sid: String, prompt: String, answer: String) -> Turn {
        Turn(
            jid: Identity.new(), sid: sid, project: project.path, prompt: prompt, model: "fixture", effort: "",
            mode: .ask, auto: false, attachments: [], started: 1, accepted: 1, ended: 2, phase: "done", error: "",
            blocks: [Step(id: "answer", kind: "text", body: answer, name: "", state: "ok", detail: "")],
            liveModel: "", native: "", files: [], conflicts: [], written: [], merge: "none", mergeError: "",
            branch: "", fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
            duration: 0, steps: 0, provider: "codex")
    }
}

extension ProjectMemoryTests {
    static func checkArchivedDraft(_ ws: Workspace, _ a: Project, _ b: Project) throws {
        ws.newConversation(a.id, force: true)
        let left = turn(a, sid: ws.current!.id, prompt: "缓存规则", answer: "缓存保留一天。甲专用。")
        ws.newConversation(b.id, force: true)
        let right = turn(b, sid: ws.current!.id, prompt: "缓存规则", answer: "缓存保留两天。乙专用。")
        for row in [left, right] {
            ws.receive(Event(kind: "turn", turn: row))
            ws.rename(row.sid, "缓存方案")
            ws.remember(row)
            precondition(ws.saveProjectMemory(ws.memorySheet!.draft!))
        }
        let original = ws.memories(in: a).first!
        let sibling = ws.memories(in: b).first!
        let index = ws.sessionReferenceIndex()
        let refs = index.matches("缓存方案", kind: .reply, projectID: a.id).map(\.reference)
        precondition(refs.map(\.jid) == [left.jid])
        precondition(index.matches("缓存方案", kind: .reply, projectID: b.id).map(\.reference.jid) == [right.jid])

        // Decode an old draft without any citation fields. The other project explicitly cites this reply.
        let path = a.url.appendingPathComponent("旧 附件.txt").path
        try Data("合成附件".utf8).write(to: URL(fileURLWithPath: path))
        let fixture: [String: Any] = [
            "text": "甲草稿\n继续核对缓存",
            "attachments": [["id": "old", "kind": "file", "name": "旧 附件.txt", "path": path]],
        ]
        let legacy = try JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: fixture))
        precondition(legacy.sessionRefs == nil && legacy.attachments.first?.path == path)
        ws.setDraft(legacy, for: left.sid)
        let citing = Draft(text: "乙草稿，比较缓存", sessionRefs: refs)
        ws.setDraft(citing, for: right.sid)
        let revision = ws.sessionReferenceRevision
        ws.rename(left.sid, "甲改名")
        ws.archive(left.sid)
        precondition(ws.sessionReferenceRevision != revision)
        var edit = original
        edit.title = "新约定"
        edit.body = "缓存改为七天。"
        precondition(ws.saveProjectMemory(edit))
        ws.library = try read()
        precondition(ws.conversation(left.sid)?.archived == true && ws.conversation(left.sid)?.draft == legacy)
        precondition(ws.current?.id == right.sid && ws.draft == citing)
        let renamed = ws.sessionReferenceIndex().matches("甲改名", kind: .reply)
        precondition(renamed.map(\.id) == refs.map(\.id) && renamed.first?.projectID == a.id)
        precondition(ws.referenceText(refs[0]) == left.answer)
        let request = ws.submission(sid: right.sid, project: b, content: ws.draft, options: ws.options)
        precondition(request.sessionRefs == refs && request.memoryRefs == [sibling.reference])

        let current = ws.memories(in: a).first!
        precondition(current.reference.displayHeading == "新约定" && current.revision == 2)
        precondition(current.history.map(\.reference) == [original.reference])
        let previous = current.history[0]
        precondition(previous.pid == a.id && previous.reference.displayHeading == nil)
        precondition(ws.memorySource(previous.reference) == left)
        let restore = current.restoring(previous).editable
        precondition(ws.memoryReferences(project: a, query: "缓存") == [current.reference])
        ws.showMemorySource(previous.reference)
        precondition(ws.current?.id == left.sid && ws.current?.archived == false && ws.revealTurnID == left.jid)
        precondition(ws.draft == legacy && ws.draft.text == "甲草稿\n继续核对缓存")
        precondition(ws.saveProjectMemory(restore))
        let saved = ws.memories(in: a).first!
        precondition(saved.revision == 3 && saved.body == left.answer && saved.reference.displayHeading == nil)
        precondition(saved.history.map(\.reference) == [original.reference, current.reference])
        ws.select(right.sid)
        precondition(ws.draft == citing && ws.memoryReferences(project: b, query: "缓存") == [sibling.reference])
        precondition(ws.deleteProjectMemory(saved) && ws.deleteProjectMemory(sibling))
    }
}

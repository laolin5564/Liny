import AppKit
import Foundation

/// Temporary local library only. No engine, model, account, or real project data.
@main @MainActor
private enum ProjectMemoryTests {
    static func main() throws {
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
        try checkScopeAndSearch(ws, project: first, other: second)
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

        precondition(ws.deleteProjectMemory(updated))
        let deleted = try read()
        precondition(deleted.projectMemories == nil && deleted.pending.last == queued)
        precondition(ws.history.first { $0.id == past.id }?.memoryRefs == refs)
        precondition(ws.memoryReferences(project: project, query: "相册").isEmpty)
        let pastCopy = try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(past))
        precondition(pastCopy.memoryRefs == refs && ws.memorySource(refs[0]) == source)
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

import AppKit
import Foundation

/// The mobile caller, Mac outbox, Python engine, shell in a real working copy,
/// public turn decoder and tree all share one synthetic project.
@main @MainActor
private enum ProjectExtensionTests {
    typealias Row = [String: Any]

    static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-suite-\(UUID())")
        let folder = root.appendingPathComponent("Sample")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("State").path, 1)
        _ = NSApplication.shared
        let ws = Workspace()
        defer { ws.close() }
        ws.ready = true
        ws.library.notifications = false
        ws.library.disabledAgents = []
        let project = Project(path: folder.path)
        let options = Options(mode: .edit, model: "", effort: "", auto: false, provider: "claude")
        let origin = Conversation(pid: project.id, label: "第一版", options: options)
        ws.library.projects = [project]
        ws.library.sessions = [origin]
        ws.library.selected = origin.id
        try "before\n".write(to: folder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        let source = ws.submission(sid: origin.id, project: project, content: Draft(text: "先读 note.txt"), options: options)
        let turn = Turn(
            jid: source.id, sid: source.sid, project: source.project, prompt: source.prompt, model: "", effort: "",
            mode: .edit, auto: false, attachments: [], started: 1, accepted: 1, ended: 2, phase: "done", error: "",
            blocks: [Step(id: "a", kind: "text", body: "来源结论 · 第一版", name: "", state: "done", detail: "")],
            liveModel: "", native: "", files: [], conflicts: [], written: [], merge: "none", mergeError: "", branch: "",
            fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
            duration: 0, steps: 0, provider: "claude")
        ws.receive(Event(kind: "turn", turn: turn))
        ws.branchConversation(from: turn)
        let sid = ws.current!.id
        ws.draft.text = "仅保留在电脑里的笔记"
        let draft = ws.draft
        let flow = try workflows(ws, project: project)
        precondition(flow.request(for: turn) == nil)
        let device = Identity.new()
        let expanded = try await mobile(ws, project: project, sid: sid, device: device)
        precondition(ws.draft == draft && ws.library.pending.isEmpty)
        let body: Row = [
            "requestID": Identity.new(), "pid": project.id, "sid": sid, "prompt": expanded,
            "targets": [["provider": "claude", "mode": "edit"]], "auto": false,
        ]
        for _ in 0..<2 {
            _ = try await ws.mobile(method: "POST", path: "/send", body: body, device: device)
        }
        precondition(ws.draft == draft && ws.library.pending.count == 1)
        let job = ws.library.pending[0]
        precondition(job.sid == sid && job.prompt == expanded && job.sessionRefs?.first?.jid == source.jid)
        precondition(job.projectWorkflows == [flow.invocation] && !job.prompt.contains(flow.command))
        let tree = ConversationTree(projectID: project.id, library: ws.library, turns: ws.turns)
        precondition(tree.nodes[sid]?.parent?.id == source.id)
        try ws.setWorkflow(flow, projectID: project.id, enabled: false)
        precondition(ws.project(project.id)?.workflowSnapshot() == nil)
        let saved = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(saved.pending == [job])
        try replay(ws, project: project, root: root, source: source, branch: job, flow: flow)
        print("Project extension tests passed · 手机技能 → 分支首发 → 工作流副本 → 会话树")
    }

    private static func workflows(_ ws: Workspace, project: Project) throws -> ProjectWorkflow {
        let catalog = project.workflows
        let auto = ProjectWorkflow(id: "verify", name: "核对内容", trigger: .afterChanges,
                                   command: "grep -qx after note.txt && echo verified")
        try catalog.save(auto)
        try catalog.save(ProjectWorkflow(id: "manual", command: "echo ok"))
        do { try catalog.save(auto); preconditionFailure("overwritten") } catch {}
        do { try catalog.save(ProjectWorkflow(id: "../other", command: "pwd")); preconditionFailure() } catch {}
        let dir = try catalog.folder()
        for (name, data) in [
            ("bad", "{"),
            ("old", #"{"version":true,"trigger":"manual","command":"pwd"}"#),
            ("new", #"{"version":2,"trigger":"manual","command":"pwd"}"#),
            ("other", #"{"version":1,"trigger":"manual","command":"pwd","requires":["browser"]}"#),
        ] {
            try data.write(to: dir.appendingPathComponent(name + ".json"), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link.json"),
                                                  withDestinationURL: dir.appendingPathComponent("verify.json"))
        let list = catalog.list()
        precondition(list.items.map(\.id) == ["manual", "verify"] && list.issues.count == 5)
        precondition(list.items[0].name == "manual" && project.workflowSnapshot() == nil)
        let old = list.items[1]
        try ws.setWorkflow(old, projectID: project.id, enabled: true)
        precondition(ws.project(project.id)?.workflowSnapshot() == [auto.invocation])
        var copy = old
        copy.command = "echo changed"
        try catalog.save(copy)
        precondition(ws.project(project.id)?.workflowSnapshot() == nil)
        do { try catalog.save(old); preconditionFailure("overwrote an edit") } catch {}
        do { try ws.setWorkflow(old, projectID: project.id, enabled: true); preconditionFailure() } catch {}
        var current = try catalog.load(old.id)
        current.command = auto.command
        try catalog.save(current)
        let item = try catalog.load(old.id)
        try ws.setWorkflow(item, projectID: project.id, enabled: true)
        let restored = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(restored.projects.first?.workflowSnapshot() == [item.invocation])
        let chat = ws.submission(sid: ws.current!.id, project: project, content: Draft(text: "hi"), options: Options(mode: .ask))
        precondition(chat.projectWorkflows == nil)
        return item
    }

    private static func mobile(_ ws: Workspace, project: Project, sid: String, device: String) async throws -> String {
        let url = project.url.appendingPathComponent(".liny/skills/triage/SKILL.md")
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let template = project.url.appendingPathComponent(".pi/prompts/review.md")
        try fm.createDirectory(at: template.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "私有提示 $1".write(to: template, atomically: true, encoding: .utf8)
        let skill = "---\ndescription: 处理问题\nargument-hint: 文件\n---\nLINY_MOBILE_SKILL"
        try skill.write(to: url, atomically: true, encoding: .utf8)
        let route = ["pid": project.id, "sid": sid]
        let state = try await ws.mobile(method: "GET", path: "/state", body: [:], device: device)
        let sessions = state["sessions"] as! [Row]
        precondition(state["promptTemplates"] as? Bool == true)
        precondition(sessions.first { $0["id"] as? String == sid }?["title"] as? String == "分支 · 第一版")
        func list(_ route: Row) async throws -> [[String: String]] {
            let result = try await ws.mobile(method: "POST", path: "/prompts", body: route, device: device)
            return result["items"] as! [[String: String]]
        }
        let before = ws.library
        let items = try await list(route)
        let serialized = String(decoding: try JSONEncoder().encode(items), as: UTF8.self)
        for secret in ["LINY_MOBILE_SKILL", "私有提示", "git status", "查看最近提交"] {
            precondition(!serialized.contains(secret))
        }
        precondition(!items.contains(where: { $0["source"]?.contains(project.path) == true }))
        let item = items.first { $0["command"] == "/skill:triage" }!
        precondition(item["description"] == "处理问题" && item["hint"] == "文件" && item["kind"] == "skill")
        let params = route.merging(["id": item["id"]!, "version": item["version"]!, "args": "note.txt"]) { _, b in b }
        func rejected(_ args: Row, live: Bool = true) async {
            do {
                _ = try await ws.mobile(method: "POST", path: "/prompt", body: args, device: device) { live }
                preconditionFailure("accepted stale skill")
            } catch {}
        }
        let response = try await ws.mobile(method: "POST", path: "/prompt", body: params, device: device)
        let text = response["text"] as! String
        precondition(text == "技能：triage（项目目录 .liny/skills/triage）\n\nLINY_MOBILE_SKILL\n\nnote.txt")
        await rejected(params, live: false)
        await rejected(params.merging(["pid": "scratch"]) { _, b in b })
        await rejected(params.merging(["pid": "scratch", "sid": ""]) { _, b in b })
        await rejected(params.merging(["id": "../triage"]) { _, b in b })
        try (skill + " changed").write(to: url, atomically: true, encoding: .utf8)
        await rejected(params)
        try fm.removeItem(at: url)
        await rejected(params)
        precondition(ws.library == before)
        try skill.write(to: url, atomically: true, encoding: .utf8)
        return text
    }

    private static func replay(_ ws: Workspace, project: Project, root: URL, source: Submission,
                               branch: Submission, flow: ProjectWorkflow) throws {
        try JSONEncoder().encode(["source": source, "branch": branch]).write(to: root.appendingPathComponent("input.json"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [ProcessInfo.processInfo.environment["LINY_CHECK_PYTHON"] ?? "python3.14",
                             "-B", "Tests/project_extension_peer.py", root.path]
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0)
        let results = try JSONDecoder().decode([String: Turn].self, from: Data(contentsOf: root.appendingPathComponent("output.json")))
        for key in ["source", "branch"] { ws.receive(Event(kind: "turn", turn: results[key]!)) }
        let candidate = results["branch"]!
        let tree = ConversationTree(projectID: project.id, library: ws.library, turns: ws.turns)
        let node = tree.nodes[branch.sid]!
        precondition(node.parent?.id == source.id && node.files.map(\.path) == ["note.txt"])
        let check = node.checks.first!
        precondition(check.workflowName == flow.name && check.passedCheck && check.output.contains("verified"))
        precondition(candidate.sessionRefs?.first?.excerpt?.contains("来源结论 · 第一版") == true)
        let manual = flow.request(for: candidate)!
        precondition(manual["workflowID"] == flow.id && manual["workflowName"] == flow.name)
        let repeatRequest = candidate.verifyRequest(command: check.command, repeating: check)!
        precondition(repeatRequest["workflowID"] == flow.id && repeatRequest["requestID"] != check.requestID)
        precondition(candidate.verifyRequest(command: "another", repeating: check)?["workflowID"] == nil)
    }
}

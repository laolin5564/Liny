import AppKit
import Foundation

/// Replay synthetic turns through the desktop client without booting the engine or the relay.
@main @MainActor
private enum ConversationTitleTests {
    static func completed(_ job: Submission, at time: Double) -> Turn {
        Turn(
            jid: job.id, sid: job.sid, project: job.project, prompt: job.prompt, model: job.model,
            effort: job.effort, mode: job.mode, auto: job.auto, attachments: job.attachments,
            started: time, accepted: time, ended: time + 1, phase: "done", error: "", blocks: [],
            liveModel: "", native: "", files: [], conflicts: [], written: [], merge: "none",
            mergeError: "", branch: "", fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0,
            cachedTokens: 0, writeTokens: 0, duration: 0, steps: 0, provider: job.provider, groupID: job.groupID,
            teamFlow: job.teamFlow, teamInputs: job.teamInputs)
    }

    static func checkTopic(_ title: String, excluding id: String, line: Int = #line) {
        precondition(title.contains("导出") && title.contains("失败"), "Missing topic at \(line): \(title)")
        precondition(
            !title.contains(id.prefix(8)) && !title.contains("怎么回事") && !title.contains("\n"),
            "Untrimmed title at \(line): \(title)")
    }

    static func wording() {
        func title(_ prompt: String) -> String {
            ConversationTitle.topic(prompt, attachments: []).text
        }
        let uuid = UUID().uuidString
        precondition(title("\(uuid)\n\n这个同步任务卡住的原因是什么？") == "排查同步任务卡住原因")
        precondition(title("\(Identity.new())  \n这个导出任务一直各种失败是怎么回事？") == "排查导出任务反复失败原因")
        precondition(title("您好，请帮我优化一下报表列表的滚动。") == "优化报表列表的滚动")
        precondition(title("像桌面版一样优化下这个工具栏。") == "优化工具栏")
        precondition(title("根据最近的更新，全面的完善一下手机的APP。") == "完善手机端功能")
        precondition(title("介绍一下这个项目。") == "项目概览")
        precondition(title("修复下拉菜单错位") == "修复下拉菜单错位")
        precondition(title("请求失败是什么原因？") == "排查请求失败原因")
        precondition(title("编号：\(uuid)\n请修复筛选框焦点丢失") == "修复筛选框焦点丢失")
        precondition(title("> 引用内容\n# My request:\n请优化 SwiftUI 布局") == "优化 SwiftUI 布局")
        precondition(title("Please fix the export button.") == "fix the export button")
        precondition(title("修复" + String(repeating: "长标题", count: 4000)).count <= 18)
        var entry = Conversation(pid: "sample")
        entry.suggestTitle(uuid, stage: "复核")
        precondition(!entry.title.contains(uuid.prefix(8)))
        entry.suggestTitle("请检查导出结果")
        precondition(entry.title == "复核 · 检查导出结果")
        var image = Conversation(pid: "sample")
        image.suggestTitle("", attachments: [Attachment(kind: "image", name: uuid + ".png", path: "image")])
        precondition(!image.title.contains(uuid.prefix(8)))
        image.suggestTitle("调整图片亮度")
        precondition(image.title == "调整图片亮度")
    }

    static func imported(_ ws: Workspace, project: Project) async throws {
        let root = Identity.root.appendingPathComponent("Imported")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let native = UUID().uuidString
        let reference = UUID().uuidString
        let opening = reference + "  \n请分析一下构建速度"
        precondition(ConversationTitle.isSourceLabel(reference, native: native, first: opening))
        precondition(ConversationTitle.isSourceLabel(reference + " 请分析一下构建速度", native: native, first: opening))
        precondition(!ConversationTitle.isSourceLabel(UUID().uuidString, native: native, first: opening))
        let origin = HistoryOrigin(source: "codex", native: native, count: 3, partial: false, hasAssistant: true)
        let messages = [
            ["role": "user", "text": "你好"], ["role": "assistant", "text": "请查看本周汇总"],
            ["role": "user", "text": "请分析一下构建速度"],
        ]
        let bytes = try JSONSerialization.data(withJSONObject: [
            "source": "codex", "native": native, "messages": messages,
        ])
        let entries = [native, "未命名会话", "自定义名称", "你好"].map {
            Conversation(pid: project.id, label: $0, updated: 10, imported: origin)
        }
        for item in entries {
            try bytes.write(to: root.appendingPathComponent(item.id + ".json"))
        }
        ws.library.sessions += entries
        let work = ws.refineImportedTitles(entries)
        ws.rename(entries[3].id, "你好")
        await work?.value
        precondition(ws.library.sessions.suffix(4).map(\.title) == ["分析构建速度", "分析构建速度", "自定义名称", "你好"])
        precondition(ws.library.sessions.suffix(4).allSatisfy { $0.updated == 10 })
        precondition(ws.matches(native).first?.id == entries[0].id)
        precondition(ws.refineImportedTitles(ws.library.sessions) == nil)
    }

    static func main() async throws {
        wording()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-titles-\(UUID())")
        let directory = root.appendingPathComponent("样例")
        let store = root.appendingPathComponent("State")
        for folder in [directory, store] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }
        guard setenv("MINICODE_HOME", store.path, 1) == 0, Identity.root.path == store.path else {
            fatalError("Could not isolate the test library")
        }
        _ = NSApplication.shared
        let project = Project(path: directory.path)
        let hex = Identity.new()
        let uuid = UUID().uuidString.lowercased()
        let question = "这个导出任务一直失败是怎么回事？"
        let prompt = "\(hex)\n\n\(question)"

        // Old libraries stored the first 46 characters, flattening line breaks.
        let oldLabel = String(prompt.replacingOccurrences(of: "\n", with: " ").prefix(46))
        let automatic = Conversation(pid: project.id, label: oldLabel, updated: 123, pinned: true)
        let custom = Conversation(pid: project.id, label: "季度报表备忘录", archived: true)
        let library = Library(
            projects: [project], sessions: [automatic, custom], selected: automatic.id,
            notifications: false)
        try JSONEncoder().encode(library).write(to: Identity.libraryURL)
        let ws = Workspace()
        defer { ws.close() }
        func session(_ id: String) -> Conversation { ws.library.sessions.first { $0.id == id }! }
        for item in [automatic, custom] {
            let job = ws.submission(
                sid: item.id, project: project, content: Draft(text: prompt), options: item.options)
            ws.receive(Event(kind: "turn", turn: completed(job, at: 1)))
        }
        ws.receive(Event(kind: "ready"))
        checkTopic(session(automatic.id).title, excluding: hex)
        precondition(session(automatic.id).updated == automatic.updated && session(automatic.id).pinned)
        precondition(session(custom.id).title == custom.title && session(custom.id).archived)
        precondition(ws.matches(hex).contains { $0.id == automatic.id })

        func send(_ text: String, at time: Double) {
            ws.draft = Draft(text: text)
            ws.send()
            let job = ws.outbox.last!
            precondition(job.prompt == text)
            ws.receive(Event(kind: "turn", turn: completed(job, at: time)))
        }
        ws.newConversation(project.id, force: true)
        send("\(uuid)\n\(question)", at: 10)
        let topic = ws.current!.title
        checkTopic(topic, excluding: uuid)
        precondition(ws.matches(uuid).first?.id == ws.current!.id)
        send("再设计一个日历组件", at: 20)
        precondition(ws.current!.title == topic)

        ws.newConversation(project.id, force: true)
        send("你好", at: 30)
        send("请帮我修复报表分页错误", at: 40)
        precondition(ws.current!.title.contains("分页") && !ws.current!.title.contains("你好"))
        // An explicit rename can intentionally look like a low-information opening.
        let renamed = ws.current!.id
        ws.rename(renamed, "你好")
        precondition(ws.save())
        ws.library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        send("优化图表配色", at: 50)
        precondition(session(renamed).title == "你好")

        let members = [Recipient(options: Options()), Recipient(options: Options(model: "", provider: "codex"))]
        let team = try ws.dispatch(
            content: Draft(text: prompt), pid: project.id, sid: nil, recipients: members, flow: .relay, phone: true)
        for (index, id) in team.sids.enumerated() {
            let job = ws.library.pending.first { $0.sid == id }!
            let title = session(id).title
            checkTopic(title, excluding: hex)
            precondition(title.hasPrefix("第 \(index + 1) 步 · "))
            ws.receive(Event(kind: "turn", turn: completed(job, at: 60 + Double(index))))
            precondition(session(id).title == title)
        }
        let state = try await ws.mobile(method: "GET", path: "/state", body: [:], device: Identity.new())
        let rows = state["sessions"] as! [[String: Any]]
        for id in team.sids + [renamed, automatic.id] {
            let row = rows.first { $0["id"] as? String == id }
            precondition(row?["title"] as? String == session(id).title)
        }
        try await imported(ws, project: project)
        print(
            "Conversation title tests passed · extraction, recovery, search, follow-ups, renames, teams, phone and imports"
        )
    }
}

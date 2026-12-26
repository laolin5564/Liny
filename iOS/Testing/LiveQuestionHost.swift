import AppKit
import Foundation
import LivePeer

@main @MainActor
enum QuestionTest {
    static func main() async {
        do { try await run() } catch {
            print("未通过", error.localizedDescription)
            exit(1)
        }
    }

    static func run() async throws {
        setbuf(stdout, nil)
        let contestOnly = ProcessInfo.processInfo.environment["LINY_CONTEST_ONLY"] != nil
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Liny-live-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("Store").path, 1)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        signal(SIGPIPE, SIG_IGN)
        let ws = Workspace()
        defer { ws.close() }
        ws.library.notifications = false
        let ids = try ["First", "Second"].map { parent in
            let folder = root.appendingPathComponent(parent + "/Sample")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            return ws.register(folder.resolvingSymlinksInPath().path)
        }
        ws.newConversation(ids[1], force: true)
        ws.draft = Draft(text: "保留我的草稿")
        let old = String(Identity.new().prefix(10))
        let updated = String(Identity.new().prefix(10))
        var item = ProjectMemory(pid: ids[0], title: "印刷标记", body: old, policy: .always)
        let file = root.appendingPathComponent("First/Sample/postcard.txt")
        let initial = "待填\n"
        try initial.write(to: file, atomically: true, encoding: .utf8)
        // This deliberately has a positive and a negative control. It does not
        // compare model quality. Both models must follow the user's own choice.
        let command = "grep -Fxq '哑光|\(updated)' postcard.txt && echo PAPER_OK"
        let candidates = [
            Recipient(options: Options(mode: .edit, model: "", auto: false, provider: "codex")),
            Recipient(options: Options(mode: .edit, model: "claude-sonnet-5-6", auto: false, provider: "claude")),
        ]
        guard ws.saveTeamPreset(name: "印刷验证", members: candidates, flow: .competition, verificationCommand: command)
        else { throw DispatchFailure("模板未保存") }
        guard ws.saveProjectMemory(item) else { throw DispatchFailure("记忆写入失败") }
        ws.bridge.onEvent = { [weak ws] event in
            guard let ws else { return }
            if event.kind == "ready" {
                ws.ready = true
                return
            }
            if event.kind == "problem" { print("引擎事件", event.message ?? "未知") }
            if let t = event.turn, t.done {
                print(
                    "实测", t.liveModel, t.phase, "第", t.memoryRefs?.first?.revision ?? 0, "版",
                    t.error.isEmpty ? "" : "模型报告错误")
            }
            ws.receive(event)
        }
        struct Setup: Encodable {
            var op = "configureAgents"
            var enabled = ["claude", "codex", "agy"]
            var deepseekKey = ""
        }
        try ws.bridge.open()
        ws.bridge.post(Setup())
        for _ in 0..<150 where !ws.ready { try await Task.sleep(nanoseconds: 100_000_000) }
        guard ws.ready else { throw DispatchFailure("无法连接隔离测试引擎") }
        let config = RelayConfiguration(
            address: "https://relay.example.test:9843", secret: PhoneBox.random(), enabled: true, devices: [])
        try JSONEncoder().encode(config).write(to: Identity.root.appendingPathComponent("PhoneLink.json"))
        ws.phone.start(workspace: ws)
        ws.phone.issueCode()
        ws.phone.stop()
        try await exerciseQuestionPeer(
            link: ws.phone.link, project: ids[0], other: ids[1], old: old, updated: updated,
            editMemory: {
                guard ws.inboxQuestions.count == (contestOnly ? 0 : 2) else { throw DispatchFailure("桌面收件箱问题数不符") }
                item.body = updated
                guard ws.saveProjectMemory(item) else { throw DispatchFailure("记忆更正未保存") }
            },
            checkFile: { applied in
                guard
                    try String(contentsOf: file, encoding: .utf8).trimmed
                        == (applied ? "哑光|" + updated : initial.trimmed)
                else { throw DispatchFailure("试验文件与采纳/撤回进度不符") }
            },
            deliver: { bytes in
                let request = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
                guard let reply = await ws.phone.process(request) else { throw DispatchFailure("未识别原生请求") }
                return try JSONSerialization.data(withJSONObject: reply)
            })
        let values = ws.turns.values.flatMap { $0 }
        let refs = values.compactMap { $0.memoryRefs?.first }
        guard values.count == (contestOnly ? 4 : 10), ws.inboxQuestions.isEmpty, ws.draft.text == "保留我的草稿",
            refs.filter({ $0.body == old && $0.revision == 1 }).count == (contestOnly ? 0 : 2),
            refs.filter({ $0.body == updated && $0.revision == 2 }).count == (contestOnly ? 4 : 7),
            values.filter({ $0.questionSource != nil }).count == (contestOnly ? 2 : 4)
        else { throw DispatchFailure("跨端实测保留的来源或草稿不符") }
        if contestOnly {
            print("竞赛对照通过。")
            return
        }
        print("通过。原生客户端配对、真实模型、跨端答复、重送去重、版本证据、项目隔离、正负对照、采纳和撤回。")
    }
}

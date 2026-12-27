import AppKit
import Foundation

@MainActor @main enum HistoryImportTests {
    static func main() throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("history-" + Identity.new())
        defer { try? fm.removeItem(at: temp) }
        let root = temp.appendingPathComponent("store")
        let p = temp.appendingPathComponent("示例")
        let other = temp.appendingPathComponent("副本")
        for folder in [p, other] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        setenv("MINICODE_HOME", root.path, 1)
        precondition(Identity.root.path == root.path)
        let ws = Workspace()
        ws.ready = true
        ws.library.startDraft.text = "未发送的首页消息"
        let uuid = UUID().uuidString.lowercased()
        func row(_ source: String, _ native: String) -> DiscoveredSession {
            DiscoveredSession(
                source: source, origin: "CLI", native: native, title: "演示导入", paths: ["/remote/示例"],
                folders: [], updated: 2345, linked: nil)
        }
        let a = row("codex", uuid)
        let b = row("agy", uuid)
        let c = row("claude", UUID().uuidString.lowercased())
        let origin = HistoryOrigin(source: a.source, native: a.native, count: 2, partial: false, hasAssistant: true)
        let old = HistoryOrigin(source: b.source, native: b.native, count: 1, partial: true, hasAssistant: false)
        ws.showDiscovery()
        ws.beginHistory([a, a, c, b], into: p)
        precondition(ws.historyImport?.queue.count == 3 && ws.library.sessions.isEmpty)
        let sid = ws.historyImport!.ticket
        precondition(sid != a.native.replacingOccurrences(of: "-", with: ""))
        ws.beginHistory([c], into: other)
        ws.receive(Event(kind: "importHistory", ticket: "unexpected", imported: origin))
        precondition(ws.historyImport?.ticket == sid && ws.library.projects.isEmpty)
        let encoded = """
            {"kind":"importHistory","ticket":"\(sid)","imported":{"source":"codex","native":"\(uuid)","count":2,"partial":false,"hasAssistant":true}}
            """
        ws.receive(try JSONDecoder().decode(Event.self, from: Data(encoded.utf8)))
        precondition(ws.library.sessions.count == 1 && ws.historyImport!.active.source == "claude")
        ws.receive(Event(kind: "importHistory", ticket: sid, imported: origin))
        precondition(ws.library.sessions.count == 1 && ws.historyImport!.active.source == "claude")
        ws.receive(Event(kind: "importHistory", message: "源记录已删除", ticket: ws.historyImport!.ticket))
        ws.receive(Event(kind: "importHistory", ticket: ws.historyImport!.ticket, imported: old))
        precondition(ws.historyImport == nil && !ws.discoveryOpen && ws.importReport!.contains("跳过 1"))
        precondition(ws.current?.id == sid && ws.current?.imported == origin && ws.options.agent == "codex")
        precondition(ws.library.sessions.count == 2 && ws.currentProject?.path == p.path && ws.turns.isEmpty)
        precondition(ws.library.pending.isEmpty && ws.library.startDraft.text == "未发送的首页消息")
        precondition(ws.library.sessions.last?.options.agent == "agy")
        let request = ws.submission(
            sid: sid, project: ws.currentProject!, content: Draft(text: "继续"), options: ws.options)
        precondition(request.importSource == "codex" && request.instruction == nil && request.prompt == "继续")
        let dir = root.appendingPathComponent("Imported")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(sid + ".json")
        let transcript = """
            {"source":"codex","native":"\(uuid)","messages":[{"role":"user","text":"之前的问题"},{"role":"assistant","text":"旧答案"}]}
            """
        try Data(transcript.utf8).write(to: file)
        let loaded = try ImportedTranscript.read(root: root, sid: sid, origin: origin)
        precondition(loaded.count == 2 && loaded.last?.role == .assistant && loaded.last?.text == "旧答案")
        precondition((try? ImportedTranscript.read(root: root, sid: sid, origin: old)) == nil)
        precondition((try? ImportedTranscript.read(root: root, sid: "../unsafe", origin: origin)) == nil)
        ws.draft.text = "新草稿"
        ws.showDiscovery()
        ws.beginHistory([a], into: p)
        precondition(ws.historyImport == nil && ws.current?.id == sid && ws.draft.text == "新草稿")
        ws.showDiscovery()
        ws.beginHistory([a, b], into: other)
        ws.historyImport?.stopping = true
        ws.receive(Event(kind: "importHistory", ticket: ws.historyImport!.ticket, imported: origin))
        precondition(ws.historyImport == nil && ws.discoveryOpen && ws.library.sessions.count == 3)
        precondition(ws.current?.id == sid && ws.draft.text == "新草稿")
        precondition(ws.historyCopy(a, in: other.path) != sid)
        ws.findOpen = true
        ws.beginHistory([c], into: nil)
        let third = HistoryOrigin(source: "claude", native: c.native, count: 1, partial: false, hasAssistant: false)
        ws.receive(Event(kind: "importHistory", ticket: ws.historyImport!.ticket, imported: third))
        precondition(ws.current?.imported == third && ws.currentProject?.path == Identity.chat.path)
        precondition(!ws.findOpen, "The old find panel must not cover the newly selected draft")
        precondition(ws.options.mode == .ask && ws.options.agent == "claude")
        precondition(ws.save())
        let saved = try Data(contentsOf: Identity.libraryURL)
        let library = try JSONDecoder().decode(Library.self, from: saved)
        precondition(!String(decoding: saved, as: UTF8.self).contains("旧答案"))
        precondition(library.sessions.first?.imported == origin && library.sessions.first?.draft.text == "新草稿")
        precondition(library.pending.isEmpty && ws.turns.isEmpty)
        let legacy = try JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(Conversation(pid: "demo")))
        precondition(legacy.imported == nil)
        try checkPartialHistory(root: root)
        print(
            "History import passed · project choice, partial failures, deduplication, transcript, draft, resume source and recovery"
        )
    }
}

extension HistoryImportTests {
    // partial describes the model's context. All public rows must reach the transcript.
    private static func checkPartialHistory(root: URL) throws {
        let answer = String(repeating: "甲", count: 32768) + "中段蓝鲸🦋" + String(repeating: "乙", count: 32768)
        let expected = [
            ImportedMessage(role: .user, text: "早期问题🌙"), ImportedMessage(role: .assistant, text: answer),
            ImportedMessage(role: .user, text: "再来"), ImportedMessage(role: .user, text: "再来"),
            ImportedMessage(role: .assistant, text: "最新答复"),
        ]
        for source in ["claude", "codex", "agy"] {
            let sid = Identity.new()
            let origin = HistoryOrigin(
                source: source, native: UUID().uuidString.lowercased(), count: expected.count,
                partial: true, hasAssistant: true)
            let snapshot: [String: Any] = [
                "source": source, "native": origin.native,
                "messages": expected.map { ["role": $0.role.rawValue, "text": $0.text] },
            ]
            let data = try JSONSerialization.data(withJSONObject: snapshot)
            try data.write(to: root.appendingPathComponent("Imported").appendingPathComponent(sid + ".json"))
            let loaded = try ImportedTranscript.read(root: root, sid: sid, origin: origin)
            precondition(loaded == expected, "导入的历史消息不完整或顺序不符")
        }
    }
}

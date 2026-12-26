import AppKit
import Foundation

@main
@MainActor
enum DiscoveryTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("discovery-" + Identity.new())
        let folder = root.appendingPathComponent("示例")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.appendingPathComponent("state").path, 1)
        _ = NSApplication.shared
        let ws = Workspace()
        precondition(!ws.booted && Identity.root.path == root.appendingPathComponent("state").path)
        ws.openProject(folder)
        ws.draft.text = "保留已有草稿"
        let original = ws.library
        let saved = ws.current!.id
        let fid = UUID().uuidString.lowercased()
        let local = DiscoveredFolder(path: folder.path, name: "示例", remote: false, available: true)
        let remote = DiscoveredFolder(path: folder.path, name: "示例", remote: true, available: false)
        let empty = DiscoveredFolder(path: "/unavailable/Example", name: "独立项目", remote: false, available: false)
        let raw = """
            {"kind":"discovery","source":"codex","records":[{"source":"codex","origin":"桌面","native":"\(fid)",
            "title":"整理报表","paths":["\(folder.path)"],"folders":[{"path":"\(folder.path)","name":"示例",
            "remote":false,"available":true}],"updated":30,"linked":null}]}
            """
        ws.discovery.begin()
        let event = try JSONDecoder().decode(Event.self, from: Data(raw.utf8))
        ws.receive(event)
        ws.receive(event)
        let first = event.records!.first!
        precondition(ws.discovery.count == 1 && ws.discovery.loading == ["agy", "claude"])
        precondition(
            first.codexURL?.absoluteString == "codex://threads/" + fid && first.resumeCommand == "codex resume " + fid)
        let agy = DiscoveredSession(
            source: "agy", origin: "CLI", native: fid, title: "测试报表",
            paths: [local.path], folders: [local, local], updated: 42, linked: nil)
        let chat = DiscoveredSession(
            source: "agy", origin: "桌面", native: UUID().uuidString, title: "随手记",
            paths: [], folders: [], updated: 13, linked: nil)
        let project = DiscoveredSession(
            source: "agy", origin: "IDE", native: "", title: empty.name,
            paths: [empty.path], folders: [empty], updated: 1, linked: nil)
        let mini = DiscoveredSession(
            source: "claude", origin: "Mac mini", native: fid, title: "开发",
            paths: [remote.path], folders: [remote], updated: 51, linked: nil)
        let copy = DiscoveredSession(
            source: "claude", origin: "Liny 副本", native: UUID().uuidString, title: "会议",
            paths: [], folders: [local], updated: 53, linked: saved)
        precondition(agy.resumeCommand == "agy --conversation " + fid && chat.resumeCommand == nil)
        precondition(
            mini.codexURL == nil && mini.resumeCommand == "claude --resume " + fid && copy.resumeCommand == nil)
        ws.receive(Event(kind: "discovery", source: "agy", records: [agy, agy, chat, first, project]))
        ws.receive(Event(kind: "discovery", source: "claude", records: [mini, copy]))
        let all = ws.discovery.results(source: "", query: "", folder: nil)
        precondition(ws.discovery.loading.isEmpty && ws.discovery.count == 5 && all.total == 5)
        precondition(all.folders.count == 3 && all.counts[remote.id] == 1 && all.counts[local.id] == 3)
        precondition(all.sessions.map(\.id) == [copy.id, mini.id, agy.id, first.id, chat.id])
        precondition(all.unassigned == 1 && all.folders.contains(empty))
        func match(_ term: String, _ source: String = "", _ folder: String? = nil) -> [String] {
            ws.discovery.results(source: source, query: term, folder: folder).sessions.map(\.id)
        }
        precondition(match("示例 报表") == [agy.id, first.id])
        precondition(match("cOdex 报表") == [first.id])
        precondition(match(fid, "claude") == [mini.id])
        precondition(match("", "", remote.id) == [mini.id])
        precondition(match("", "", DiscoveryIndex.unassigned) == [chat.id])
        precondition(match("报表", "agy", local.id) == [agy.id])
        ws.discovery.begin()
        ws.receive(Event(kind: "discovery", message: "连接已中断", source: "claude"))
        precondition(ws.discovery.issues["claude"] != nil && ws.discovery.count == 5)
        ws.receive(Event(kind: "discovery", source: "claude", records: []))
        precondition(ws.discovery.issues["claude"] == nil && ws.discovery.count == 3)
        ws.discovery.stop()
        precondition(ws.discovery.loading.isEmpty)
        ws.openFoundProject(remote)
        ws.openFoundProject(empty)
        ws.openLinkedSession(mini)
        precondition(ws.library == original && ws.turns.isEmpty)
        ws.newConversation(force: true)
        ws.draft.text = "另一条草稿"
        ws.showDiscovery("报表")
        precondition(ws.discoveryOpen && ws.discoveryQuery == "报表")
        ws.openLinkedSession(copy)
        precondition(!ws.discoveryOpen && ws.current?.id == saved && ws.draft.text == "保留已有草稿")
        ws.openFoundProject(local)
        precondition(ws.library.projects.count == 1 && ws.library.sessions.count == 2 && ws.library.pending.isEmpty)
        precondition(ws.save())
        let persisted = try String(contentsOf: Identity.libraryURL, encoding: .utf8)
        precondition(!persisted.contains(fid) && !persisted.contains("整理报表"))
        print("Discovery tests passed")
    }
}

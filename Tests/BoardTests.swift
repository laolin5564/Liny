import Foundation

@MainActor
@main
enum BoardTests {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("liny-board-" + Identity.new(), isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        setenv("MINICODE_HOME", root.path, 1)
        precondition(Identity.root.path == root.path)
        let ws = Workspace()  // No boot, agent, network or real project.
        let alpha = Project(path: root.appendingPathComponent("Alpha").path)
        let beta = Project(path: root.appendingPathComponent("Beta").path)
        for folder in [alpha, beta] { try fm.createDirectory(at: folder.url, withIntermediateDirectories: true) }
        ws.library.projects = [alpha, beta]
        try drafts(ws, alpha, beta)
        transitions(ws, alpha)
        try failedSave(ws, root)
        print("Board tests passed: draft isolation, persistence, filters, outbox, turns and historical diffs")
    }

    static func drafts(_ ws: Workspace, _ alpha: Project, _ beta: Project) throws {
        let attachment = Attachment(kind: "text", name: "note", path: "note")
        let current = Conversation(pid: alpha.id, draft: Draft(text: "留在原处", attachments: [attachment]))
        let hidden = Project(path: "Hidden", hidden: true)
        ws.library.projects.append(hidden)
        ws.library.sessions = [
            current,
            Conversation(pid: alpha.id, label: "空对话"),
            Conversation(pid: alpha.id, archived: true, draft: Draft(text: "归档")),
            Conversation(pid: hidden.id, draft: Draft(text: "隐藏")),
        ]
        ws.library.selected = current.id
        ws.library.tabOrder = [current.id]
        ws.library.startDraft = Draft(text: "首页草稿")
        ws.library.defaults = Options(mode: .edit, auto: false)
        let previous = ws.library
        precondition(BoardIndex(library: previous, turns: [:]).cards.map(\.id) == [current.id])
        let text = "保留空格   \n第二行"
        let first = try ws.addBoardDraft(text, projectID: beta.id)
        let second = try ws.addBoardDraft(text, projectID: beta.id)
        let chat = try ws.addBoardDraft("自由待办", projectID: nil)
        precondition(first.id != second.id && first.pid == beta.id)
        precondition(first.draft == Draft(text: text) && first.options == previous.defaults)
        precondition(ws.project(chat.pid)?.path == Identity.chat.path && chat.options.mode == .ask)
        precondition(ws.library.sessions.starts(with: previous.sessions))
        precondition(ws.current == current && ws.library.startDraft == previous.startDraft)
        precondition(ws.library.pending.isEmpty && ws.library.tabOrder == previous.tabOrder)
        precondition(ws.turns.isEmpty && !ws.booted)
        let stored = try JSONDecoder().decode(Library.self, from: Data(contentsOf: Identity.libraryURL))
        precondition(stored == ws.library)
        let board = BoardIndex(library: stored, turns: [:], project: beta.id)
        precondition(Set(board.cards.map(\.id)) == [first.id, second.id])
        precondition(board.cards.allSatisfy { $0.lane == .planned && $0.revealID == nil })
        for (value, pid) in [("  \n", alpha.id), ("不应转为自由对话", "missing"), ("隐藏项目", hidden.id)] {
            do {
                try ws.addBoardDraft(value, projectID: pid)
                fatalError("invalid draft accepted")
            } catch is DispatchFailure {}
        }
        precondition(ws.library == stored)
        ws.library.selected = nil
        let extra = try ws.addBoardDraft("另一条", projectID: nil)
        precondition(
            ws.library.selected == nil && extra.pid == chat.pid && ws.library.startDraft == previous.startDraft)
    }

    static func transitions(_ ws: Workspace, _ folder: Project) {
        let session = Conversation(
            pid: folder.id, draft: Draft(attachments: [Attachment(kind: "image", name: "x", path: "x")]))
        ws.library.sessions = [session]
        func rows() -> [BoardCard] { BoardIndex(library: ws.library, turns: ws.turns).cards }
        func card(_ lane: BoardLane) -> BoardCard {
            let cards = rows()
            precondition(cards.count == 1 && cards[0].id == session.id && cards[0].lane == lane)
            return cards[0]
        }
        precondition(card(.planned).hasDraft)
        ws.library.sessions[0].draft = Draft()
        precondition(rows().isEmpty)
        let pending = ws.submission(sid: session.id, project: folder, content: Draft(text: "草稿"), options: Options())
        ws.library.pending = [pending]
        precondition(card(.running).revealID == pending.jid)
        ws.receive(Event(kind: "problem", jid: pending.jid, message: "发送失败"))
        precondition(card(.attention).revealID == pending.jid)

        var first = Turn(
            jid: pending.jid, sid: session.id, project: folder.path, prompt: "第一轮", model: "m", effort: "",
            mode: .agent, auto: false, attachments: [], started: 10, accepted: 10, ended: 0,
            phase: "queued", error: "", blocks: [], liveModel: "", native: "", files: [],
            conflicts: [], written: [], merge: "none", mergeError: "", branch: "",
            fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
            duration: 0, steps: 0)
        func push(_ turn: Turn) { ws.receive(Event(kind: "turn", turn: turn)) }
        push(first)
        precondition(ws.library.pending.isEmpty && card(.running).status == "排队中")
        first.phase = "run"
        push(first)
        precondition(card(.running).status == first.title)
        var second = first
        second.jid = "second"
        second.started = 20
        second.prompt = "第二轮"
        second.phase = "queued"
        push(second)
        precondition(card(.running).revealID == first.jid)
        first.phase = "done"
        first.merge = "partial"
        first.files = ["same", "saved", "pending"].map {
            Change(path: $0, kind: "modified", plus: 1, minus: 0, binary: false)
        }
        first.written = ["saved"]
        first.pendingPaths = ["pending"]
        push(first)
        precondition(card(.running).reviews.map(\.id) == [first.jid])
        precondition(BoardIndex.reviewPath(first) == "pending")
        second.phase = "done"
        push(second)
        precondition(card(.attention).revealID == first.jid)
        second.merge = "conflict"
        second.files = first.files
        second.conflicts = ["saved"]
        push(second)
        precondition(card(.attention).reviews.map(\.id) == [second.jid, first.jid])
        precondition(BoardIndex.reviewPath(second) == "saved")
        first.pendingPaths = []
        push(first)
        precondition(card(.attention).reviews.map(\.id) == [second.jid])
        second.merge = "applied"
        second.conflicts = []
        push(second)
        precondition(card(.done).status == "已合并")
        ws.library.sessions[0].draft.text = "继续"
        precondition(card(.planned).title == "继续")
        ws.library.sessions[0].draft = Draft()
        second.phase = "error"
        push(second)
        precondition(card(.attention).status == "任务失败")
        second.phase = "cancelled"
        push(second)
        precondition(card(.attention).status == "已停止")
        var latest = second
        latest.jid = "latest"
        latest.phase = "done"
        latest.merge = "none"
        latest.started = 30
        push(latest)
        precondition(card(.done).revealID == latest.jid)
        ws.library.sessions[0].archived = true
        precondition(rows().isEmpty)
        latest.phase = "run"
        push(latest)
        precondition(rows().isEmpty)
    }

    static func failedSave(_ ws: Workspace, _ root: URL) throws {
        let fm = FileManager.default
        let backup = root.appendingPathComponent("saved.json")
        try fm.moveItem(at: Identity.libraryURL, to: backup)
        try fm.createDirectory(at: Identity.libraryURL, withIntermediateDirectories: false)
        let before = ws.library
        do {
            try ws.addBoardDraft("未落盘", projectID: nil)
            fatalError("save should fail")
        } catch is DispatchFailure {}
        precondition(ws.library == before)
    }
}

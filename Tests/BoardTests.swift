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
        openRequests()
        searchAndNavigation()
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
        let active = BoardIndex(library: ws.library, turns: ws.turns)
        precondition(active.matching("排队中 部分合并 pending").map(\.id) == [session.id])
        let historical = active.matching("第一轮 排队中").first
        precondition(historical?.revealID == second.jid && historical?.matchedReview?.id == first.jid)
        precondition(historical?.matchedReview?.matchedPath == nil)
        precondition(active.matching("Alpha PENDING").first?.matchedReview?.matchedPath == "pending")
        let onlyQueued = active.matching("排队中")
        precondition(onlyQueued.map(\.id) == [session.id] && onlyQueued.first?.matchedReview == nil)
        precondition(active.matching("same").isEmpty && active.matching("SAVED").isEmpty)
        var review = first
        review.pendingPaths = ["same", "pending"]
        precondition(BoardIndex.reviewPath(review, query: "Alpha PENDING") == "pending")
        review.pendingPaths = nil
        review.merge = "undoConflict"
        precondition(BoardIndex.reviewPath(review, query: "pending") == "saved")
        second.phase = "done"
        push(second)
        precondition(card(.attention).revealID == first.jid)
        second.merge = "conflict"
        second.files = first.files
        second.conflicts = ["saved"]
        push(second)
        precondition(card(.attention).reviews.map(\.id) == [second.jid, first.jid])
        precondition(BoardIndex.reviewPath(second) == "saved")
        let board = BoardIndex(library: ws.library, turns: ws.turns)
        precondition(board.matching("Alpha 待处理 SAVED").map(\.id) == [session.id])
        precondition(board.matching("第二轮 冲突").map(\.id) == [session.id])
        precondition(board.matching("第一轮 部分合并").first?.matchedReview?.id == first.jid)
        precondition(board.matching("部分合并 SAVED").count == 1)
        precondition(board.matching("部分合并 SAVED").first?.matchedReview == nil)
        precondition(board.matching("Beta 冲突").isEmpty)
        precondition(board.matching(" \n").count == 1)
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

    /// Unanswered questions and approvals outrank other turns queued in the same conversation.
    static func openRequests() {
        let folder = Project(id: "p", path: "/work/Alpha")
        var library = Library()
        library.projects = [folder]
        library.sessions = [Conversation(id: "s", pid: folder.id)]
        func turn(_ jid: String, at time: Double, phase: String) -> Turn {
            Turn(
                jid: jid, sid: "s", project: folder.path, prompt: jid, model: "m", effort: "",
                mode: .agent, auto: false, attachments: [], started: time, accepted: time, ended: 0,
                phase: phase, error: "", blocks: [], liveModel: "", native: "", files: [],
                conflicts: [], written: [], merge: "none", mergeError: "", branch: "",
                fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
                duration: 0, steps: 0)
        }
        func expect(_ turns: [Turn], _ lane: BoardLane, _ target: String, _ status: String) {
            // The result must not depend on the order in which turns are stored.
            for history in [turns, Array(turns.reversed())] {
                let cards = BoardIndex(library: library, turns: ["s": history]).cards
                precondition(cards.count == 1 && cards[0].id == "s")
                precondition(cards[0].lane == lane, "\(target) lane is \(cards[0].lane)")
                precondition(cards[0].revealID == target, "\(target) reveals \(cards[0].revealID ?? "nil")")
                precondition(cards[0].status == status, "\(target) status is \(cards[0].status)")
            }
        }
        let queued = turn("queued", at: 20, phase: "queued")

        // The engine ends a turn with phase "done" while its questions await a reply.
        var asking = turn("asking", at: 10, phase: "done")
        let open = ModelQuestion(id: "q", question: "选哪个方案？", options: ["甲", "乙"])
        asking.questions = [open]
        precondition(asking.needsReply)
        expect([asking], .attention, asking.jid, "等我回答")
        precondition(BoardIndex(library: library, turns: ["s": [asking]]).cards[0].reviews.isEmpty)
        expect([asking, queued], .attention, asking.jid, "等我回答")
        var answered = open
        answered.answer = "甲"
        var dismissed = open
        dismissed.dismissed = true
        for settled in [answered, dismissed] {
            asking.questions = [settled]
            precondition(!asking.needsReply)
            expect([asking, queued], .running, queued.jid, "排队中")
        }

        var approving = turn("approving", at: 10, phase: "run")
        approving.provider = "codex"
        approving.codexApproval = CodexApproval(
            id: "a", title: "执行命令", detail: "ls", choices: [.init(id: "yes", label: "批准")])
        precondition(approving.pendingApproval != nil)
        expect([approving], .attention, approving.jid, "等待你批准")
        expect([approving, queued], .attention, approving.jid, "等待你批准")
        approving.codexApproval = nil
        expect([approving, queued], .running, approving.jid, approving.title)

        var interrupted = turn("interrupted", at: 24, phase: "done")
        interrupted.interrupted = true
        interrupted.files = [Change(path: "part.swift", kind: "modified", plus: 1, minus: 0, binary: false)]
        interrupted.merge = "preview"
        interrupted.pendingPaths = ["part.swift"]
        func index(_ rows: [Turn]) -> BoardIndex {
            BoardIndex(library: library, turns: ["s": rows])
        }
        let partial = index([interrupted])
        precondition(partial.cards[0].status == interrupted.title && partial.cards[0].lane == .attention)
        let match = partial.matching("待合并 part.swift").first?.matchedReview
        precondition(match?.id == interrupted.id && match?.turn.interrupted == true)
        precondition(match?.reason == "待合并" && match?.matchedPath == "part.swift")
        interrupted.pendingPaths = []
        let settled = index([interrupted])
        precondition(settled.cards[0].reviews.isEmpty && settled.cards[0].status == interrupted.title)
        precondition(settled.matching("待合并").isEmpty && settled.matching("part.swift").isEmpty)

        var blocked = turn("blocked", at: 25, phase: "done")
        blocked.goal = GoalRound(id: "g", objective: "核验", command: "", state: "blocked", detail: "", round: 1)
        let attention = index([blocked]).cards[0]
        precondition(attention.lane == .attention && attention.revealID == blocked.id && attention.reviews.isEmpty)

        var failed = turn("failed", at: 32, phase: "error")
        failed.groupID = "group123"
        failed.teamFlow = .review
        failed.teamInputs = ["implement"]
        failed.botName = "小吴"
        failed.assignment = "核对收据"
        interrupted.pendingPaths = ["part.swift"]
        let retry = index([failed, interrupted])
        let member = retry.matching("GROUP123 先做后评 复核 小吴 任务失败 收据").first
        precondition(member?.id == "s" && member?.revealID == failed.id && member?.matchedReview == nil)
        precondition(member?.reviews.map(\.id) == [interrupted.id])
        precondition(retry.matching("待合并 part.swift").first?.matchedReview?.id == interrupted.id)
        let followUp = turn("ordinary", at: 33, phase: "done")
        precondition(index([failed, followUp]).matching("group123").isEmpty)

        var identical = library
        identical.sessions[0].updated = 10
        identical.sessions.append(Conversation(id: "s2", pid: folder.id, updated: 12))
        var peer = failed
        peer.sid = "s2"
        peer.jid = "peer"
        peer.started += 1
        peer.assignment = "第二项"
        let roles = BoardIndex(library: identical, turns: ["s": [failed], "s2": [peer]])
        precondition(roles.cards.map { $0.id } == ["s2", "s"])
        precondition(roles.cards[0].title.hasPrefix("复核 · 小吴 2 · "))
        precondition(roles.cards[1].title.hasPrefix("复核 · 小吴 1 · "))
        let second = roles.matching("第二项")
        precondition(second.count == 1 && second[0].title.hasPrefix("复核 · 小吴 2 · "))
        precondition(second[0].revealID == peer.jid)
    }

    static func searchAndNavigation() {
        let project = Project(id: "p", path: "/work/Alpha")
        var library = Library()
        library.projects = [project]
        let prompt = String(repeating: "待办", count: 32) + "\n在长文本里查找最后一行"
        library.sessions = [
            Conversation(id: "draft-123", pid: project.id, draft: Draft(text: prompt)),
            Conversation(id: "review-123", pid: project.id),
            Conversation(id: "queue-123", pid: project.id),
        ]
        let paths = ["Sources/First.swift", "Sources/Target.swift", "Sources/Saved.swift"]
        let files = paths.map { Change(path: $0, kind: "modified", plus: 1, minus: 0, binary: false) }
        var review = Turn(
            jid: "round-555", sid: "review-123", project: project.path, prompt: "检查 Target.swift", model: "m",
            effort: "",
            mode: .agent, auto: false, attachments: [], started: 10, accepted: 10, ended: 11,
            phase: "done", error: "", blocks: [], liveModel: "", native: "", files: files,
            conflicts: [], written: [paths[2]], merge: "partial", mergeError: "", branch: "",
            fileCount: 3, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
            duration: 0, steps: 0)
        review.pendingPaths = [paths[0], paths[1]]
        var queued = review
        queued.jid = "queue-777"
        queued.sid = "queue-123"
        queued.phase = "queued"
        queued.prompt = "尚未开始"
        queued.ended = 0
        queued.merge = "none"
        queued.files = []
        queued.written = []
        queued.pendingPaths = nil
        let board = BoardIndex(library: library, turns: [review.sid: [review], queued.sid: [queued]])
        func lane(_ query: String) -> BoardLane {
            BoardLane.initialLane(in: Dictionary(grouping: board.matching(query), by: \.lane))
        }
        precondition(lane("") == .attention && lane("排队中") == .running)
        precondition(board.matching("待开始").map(\.id) == ["draft-123"])
        precondition(lane("待开始") == .planned && BoardLane.initialLane(in: [:]) == .planned)
        let draft = board.matching("alpha 最后一行").first
        precondition(draft?.id == "draft-123" && draft?.title.contains("最后一行") == true)
        precondition(board.matching("DRAFT-123").first?.title == prompt.shortened)
        precondition(board.matching("ROUND-555").first?.id == review.sid)
        precondition(board.matching("123").isEmpty)
        let pathQuery = "Alpha Sources TARGET"
        precondition(BoardIndex.reviewPath(review, query: pathQuery) == paths[1])
        precondition(board.matching(pathQuery).first?.matchedReview?.matchedPath == paths[1])
        precondition(board.matching("Target.swift").first?.matchedReview?.matchedPath == paths[1])
        precondition(board.matching("Sources Saved").isEmpty)
        library.sessions[2].draft.text = "补齐单据"
        let queuedDraft = BoardIndex(library: library, turns: [queued.sid: [queued]])
        let exactDraft = queuedDraft.matching("草稿 排队中 单据").first
        precondition(exactDraft?.lane == .running && exactDraft?.draftMatch == "补齐单据")
        precondition(exactDraft?.revealID == queued.id && exactDraft?.title == queued.prompt)
        precondition(BoardIndex.reviewPath(review, query: "Sources") == paths[0])
        var mention = review
        mention.jid = "mention"
        mention.started = 15
        mention.pendingPaths = [paths[0]]
        let many = BoardIndex(library: library, turns: [review.sid: [mention, review]])
        for search in ["Target.swift", "部分合并 Target.swift", "Sources Target.swift"] {
            let hit = many.matching(search).first?.matchedReview
            precondition(hit?.id == review.jid && hit?.matchedPath == paths[1])
        }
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

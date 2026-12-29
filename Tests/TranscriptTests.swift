// Run from the repository in zsh with a macOS window server.
// files=(Client/*.swift); out="$(mktemp -d)/TranscriptTests"
// swiftc -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 -j 6 "${files[@]:#Client/LinyApp.swift}" Tests/TranscriptTests.swift -o "$out" && "$out"
import AppKit
import SwiftUI

@main @MainActor
private enum TranscriptTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Transcript-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        precondition(setenv("MINICODE_HOME", root.path, 1) == 0)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            var status = EXIT_SUCCESS
            do {
                try await checkTranscript()
                print("Transcript tests passed")
            } catch {
                print("Transcript tests failed  \(error)")
                status = EXIT_FAILURE
            }
            try? FileManager.default.removeItem(at: root)
            exit(status)
        }
        app.run()
    }

    private struct Failure: Error { let message: String }
    private static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure(message: message) }
    }

    private static func sample(_ row: Int, sid: String, running: Bool) -> Turn {
        let start = 1_750_000_000.0 + Double(row) * 100
        let markdown = """
            ## 合成记录 \(row)

            | 项目 | 结果 |
            | --- | --- |
            | 读取 | \(row) |
            | 核验 | **完成** |

            ```swift
            print(\(row))
            ```
            """
        var blocks = [Step(id: "a-\(row)", kind: "text", body: markdown, name: "", state: "done", detail: "")]
        for i in 0..<8 {
            blocks.append(Step(id: "tool-\(row)-\(i)", kind: "tool", body: "示例 \(row) / \(i)", name: "Read",
                               state: running && i > 5 ? "busy" : "done", detail: "示例输出"))
        }
        blocks.append(Step(id: "b-\(row)", kind: "text", body: "第 \(row) 轮的回复末段。", name: "",
                           state: running ? "busy" : "done", detail: ""))
        return Turn(
            jid: Identity.new(), sid: sid, project: Identity.root.path, prompt: "请核对第 \(row) 轮。",
            model: "test", effort: "", mode: .ask, auto: false, attachments: [], started: start, accepted: start,
            ended: running ? 0 : start + 20, phase: running ? "run" : "done", error: "", blocks: blocks,
            liveModel: "test", native: "", files: [], conflicts: [], written: [], merge: "", mergeError: "", branch: "",
            fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0,
            duration: 0, steps: 0)
    }

    private static func checkStreamingHistory() throws {
        let ws = Workspace()
        let sid = Identity.new()
        let other = Identity.new()
        ws.library.selected = sid
        func publish(_ turn: Turn) { ws.receive(Event(kind: "turn", turn: turn)) }
        let rowIndex = TranscriptRowIndex()
        func rows(_ turn: Turn, index: Int, tools: Bool) -> [TranscriptRow] {
            rowIndex.rows(turn, index: index, revision: ws.turnRevision(turn), showTools: tools)
        }

        for number in 0..<256 { publish(sample(number, sid: sid, running: number == 255)) }
        let snapshot = ws.history
        // Exercise all SIMD alignments and a final short lane, with a bridged term.
        do {
            let mixed = "早期中文_Atlas07"
            let needle = (mixed as NSString).lowercased
            let source = snapshot.enumerated().map { index, item -> Turn in
                var turn = item
                turn.prompt = String(repeating: "x", count: index % 33) + mixed + "尾端"
                return turn
            }
            let request = RoundSearchSelection.Request(session: sid, term: needle, scope: .prompts, generation: 1)
            var navigation = RoundSearchSelection()
            navigation.move(-1, for: request)
            try check(navigation.submit(request) == nil, "Wait for all hits before wrapping")
            var previewSizes = [Int]()
            var premature = false
            let hits = RoundMatch.find(needle, turns: source, pending: [], scope: .prompts,
                                       cancelled: { false }, preview: { batch in
                previewSizes.append(batch.count)
                if navigation.replace(batch, for: request, complete: false) != nil { premature = true }
            })
            try check(!premature && previewSizes == [1, 12] && hits.map(\.id) == source.reversed().map(\.id),
                      "All prompts must match once and stay in reverse order")
            let earliest = navigation.replace(hits, for: request)
            try check(earliest?.ordinal == 1 && earliest?.id == source[0].id &&
                      earliest?.textToCopy(turns: source, pending: [])?.utf8.elementsEqual(source[0].prompt.utf8) == true,
                      "Up + Return while searching must wrap to the oldest hit")
            let absent = needle + "缺失"
            let miss = RoundSearchSelection.Request(session: sid, term: absent, scope: .prompts, generation: 2)
            try check(navigation.submit(miss) == nil, "Do not open a previous hit under a new term")
            var emptyPreview = false
            let empty = RoundMatch.find(absent, turns: source, pending: [], scope: .prompts,
                                        cancelled: { false }, preview: { _ in emptyPreview = true })
            try check(!emptyPreview && empty.isEmpty && navigation.replace(empty, for: miss) == nil &&
                      navigation.current == nil && navigation.complete, "A miss must not revive the previous target")
        }
        let first = snapshot[0]
        var tail = snapshot[255]
        let firstRevision = ws.turnRevision(first)
        let oldRevision = ws.turnRevision(tail)
        try check(firstRevision != nil && oldRevision != nil, "An accepted turn must have a version")
        let complete = rows(first, index: 0, tools: true)
        try check(complete == TranscriptRow.rows(first, index: 0, showTools: true), "Cached rows")
        try check(rows(first, index: 0, tools: false).count < complete.count, "Tool visibility invalidates rows")
        try check(rows(first, index: 1, tools: false).allSatisfy { $0.turn == 1 }, "Recycled position")

        let streamingRows = rows(tail, index: 255, tools: false)
        for number in 0..<48 {
            tail.blocks[tail.blocks.count - 1].body.append("增量\(number)")
            publish(tail)
        }
        let latestRows = rows(tail, index: 255, tools: false)
        let sameBuffer = streamingRows.withUnsafeBufferPointer { old in
            latestRows.withUnsafeBufferPointer { old.baseAddress == $0.baseAddress }
        }
        try check(sameBuffer, "Streamed text reuses the existing row list")
        try check(snapshot[255] != tail && ws.history.last == tail, "Preserve the original search snapshot")
        try check(ws.history.count == snapshot.count, "Updating a reply never appends a duplicate turn")
        try check(
            ws.turnRevision(first) == firstRevision && ws.turnRevision(tail) != oldRevision, "Local invalidation")
        let latest = ws.turnRevision(tail)
        let historyRevision = ws.historyRevision(sid)
        publish(tail)
        var otherTail = tail
        otherTail.sid = other
        otherTail.prompt = "另一条会话"
        publish(otherTail)
        try check(ws.turnRevision(tail) == latest && ws.history.last == tail, "Replay and cross-session isolation")
        try check(ws.historyRevision(sid) == historyRevision, "No false invalidation from another conversation")
        try check(ws.turns[other]?.last == otherTail, "The same wire ID can occur in separate sessions")

        var earlier = snapshot[40]
        earlier.started = tail.started + 1
        publish(earlier)
        try check(ws.historyRevision(sid) != historyRevision, "Earlier turns invalidate the search snapshot")
        try check(ws.history.last == earlier, "A changed start time reorders the visible history")
        earlier.prompt = "乱序后更新"
        publish(earlier)
        tail.prompt = "非末轮更新"
        publish(tail)
        try check(ws.history.last == earlier && ws.history[254] == tail, "Refresh both positions after reordering")

        var queued = sample(400, sid: sid, running: true)
        queued.phase = "queued"
        queued.prompt = "追加说明"
        publish(queued)
        try check(rows(queued, index: 256, tools: false).count == 1, "Queued turn has only a header")
        let query = "追加"
        let before = RoundSearchSelection.Request(session: sid, term: query, scope: .all, generation: 0)
        let refresh = RoundSearchSelection.Request(session: sid, term: query, scope: .all, generation: 1)
        var selection = RoundSearchSelection()
        _ = selection.replace(RoundMatch.find(query, turns: ws.history, pending: []), for: before)
        guard let selected = selection.current, selected.id == queued.id, selected.ordinal != nil else {
            throw Failure(message: "Find the numbered queued turn before delivery")
        }
        let guide = Step(id: queued.id, kind: "steer", body: queued.prompt, name: "", state: "sent", detail: "")
        tail.blocks.append(guide)
        publish(tail)
        publish(queued)
        try check(ws.history.count == 256 && ws.turnRevision(queued) == nil, "Remove a delivered queued turn once")
        try check(ws.currentRunning?.id == tail.id, "The delivery must not leave a phantom running turn")
        try check(selected.textToCopy(turns: ws.history, pending: []) == guide.body, "Copy after steering promotion")
        var newer = pendingMessage(for: queued)
        newer.prompt = "追加另一个要求"
        let results = RoundMatch.find(query, turns: ws.history, pending: [newer])
        try check(selection.submit(refresh) == nil, "Wait for refreshed search results")
        try check(
            selection.replace(Array(results.prefix(1)), for: refresh, complete: false) == nil,
            "A new first result must not steal Return")
        let target = selection.replace(results, for: refresh)
        try check(
            target?.reveal(in: ws) == true && ws.transcriptRevealTarget == .step(tail.id, queued.id),
            "Return still targets the delivered steering step after a refresh")
        ws.revealTurnID = nil
        let priorRows = rows(tail, index: 254, tools: false)
        tail.blocks.removeLast()
        tail.phase = "done"
        publish(tail)
        let updated = rows(tail, index: 254, tools: false)
        try check(priorRows != updated && updated.last?.id == .footer(tail.id), "Refresh rows after completion")

        publish(queued)
        try check(ws.history.last == queued, "A retracted steering step must not mask a real queued turn")
        tail.blocks[0].body = "\u{e9}"
        publish(tail)
        tail.blocks[0].body = "e\u{301}"
        publish(tail)
        try check(ws.history[254].blocks[0].body.utf16.count == 2, "Do not normalize source text during replay")

        for session in [sid, nil] {
            ws.setText("\u{e9}", for: session)
            ws.setText("e\u{301}", for: session)
            let draft = session == nil ? ws.library.startDraft : ws.conversation(session)?.draft
            try check(draft?.text.utf16.count == 2, "Do not lose byte-level draft edits")
        }

        let composed = TranscriptToolText(input: "\u{e9}", output: "输出")
        let decomposed = TranscriptToolText(input: "e\u{301}", output: "输出")
        try check(composed != decomposed, "Tool content must preserve source bytes")
        let short = TranscriptToolText(input: "读取", output: "完成")
        try check(!short.usesViewport && short.joined == "读取\n\n完成", "Keep short tool output compact")
        let log = String(repeating: "输出\r\n", count: 16)
        let long = TranscriptToolText(input: "", output: log)
        try check(long.usesViewport && long.joined == log, "Preserve multiline tool output and its line endings")
        let line = String(repeating: "x", count: 2048)
        try check(TranscriptToolText(input: line, output: "").usesViewport, "A single long line also uses a viewport")
        try checkStreamingFindAndCopy(in: ws)
    }

    private static func pendingMessage(for turn: Turn) -> Submission {
        Submission(
            sid: turn.sid, project: turn.project, prompt: turn.prompt, mode: .ask,
            model: turn.model, effort: "", auto: false, attachments: [])
    }

    private static func checkReplyMetadata() throws {
        var turn = sample(88, sid: Identity.new(), running: false)
        let blank = Step(id: "newline", kind: "text", body: "\r\n  \t　", name: "", state: "done", detail: "")
        turn.blocks.append(blank)
        try check(turn.transcriptLastReply == "b-88", "A trailing newline is not the final reply")
        turn.blocks = [
            Step(id: "guest", kind: "subagent", body: "复核", name: "", state: "ok", detail: "完成"),
            blank,
        ]
        try check(turn.transcriptLastReply == nil, "No host shortcut for blank text")
        let rows = TranscriptRow.rows(turn, index: 0, showTools: true)
        try check(!rows.contains { $0.id == .summary(turn.id) }, "Blank text is not a host summary")
        turn.blocks[1].body += "结果"
        try check(turn.transcriptLastReply == blank.id, "A streamed blank block can acquire an answer")
        let summary = TranscriptRow.rows(turn, index: 0, showTools: true, reusing: rows)
        let expected: [TranscriptID] = [
            .header(turn.id), .step(turn.id, "guest"), .summary(turn.id), .step(turn.id, blank.id), .footer(turn.id),
        ]
        try check(summary.map(\.id) == expected, "Insert the host marker in place")
        turn.blocks[0].state = "busy"
        let waiting = TranscriptRow.rows(turn, index: 0, showTools: true, reusing: summary)
        try check(waiting == rows, "A reopened guest removes the host marker without leaving a duplicate footer")
        turn.blocks[0].state = "ok"

        let start = turn.started
        turn.accepted = start + 1
        try check(
            turn.transcriptTimestamp?.date == Date(timeIntervalSince1970: start)
                && turn.transcriptElapsed == "20 秒", "Prefer a recorded start")
        turn.started = 0
        try check(
            turn.transcriptTimestamp?.date == Date(timeIntervalSince1970: turn.accepted)
                && turn.transcriptTimestamp?.label == "送达于" && turn.transcriptElapsed == nil,
            "A delivery timestamp is not an invented start time")
        turn.accepted = 0
        try check(
            turn.transcriptTimestamp?.date == Date(timeIntervalSince1970: turn.ended)
                && turn.transcriptTimestamp?.label == "结束于", "Use end time if it is the only known date")
        turn.ended = 0
        try check(turn.transcriptTimestamp == nil && turn.transcriptElapsed == nil, "No epoch date or duration")
    }

    private static func checkFind(_ ws: Workspace) throws {
        var turn = sample(90, sid: Identity.new(), running: false)
        let steer = Step(id: "guide", kind: "steer", body: "补充要求", name: "", state: "sent", detail: "")
        turn.blocks.insert(Step(id: "guest", kind: "subagent", body: "成员分工和补充要求", name: "", state: "ok", detail: ""), at: 0)
        turn.blocks.append(steer)
        turn.files = [Change(path: "Docs/Notes.md", kind: "added", plus: 1, minus: 0, binary: false)]
        ws.library.selected = turn.sid
        ws.receive(Event(kind: "turn", turn: turn))
        try check(turn.transcriptLastReply == "b-90", "Reply shortcut skips steering and tools")
        var conflict = turn
        conflict.blocks.append(
            Step(
                id: "conflict", kind: "subagent", body: "复核", name: "", state: "error",
                detail: "已完成复核。\n未并入主持人的副本。文件有冲突。"))
        conflict.blocks.append(
            Step(
                id: "failed", kind: "subagent", body: "", name: "", state: "error",
                detail: "未并入主持人的副本。没有成员回复。"))
        let members = conflict.transcriptMembers
        try check(members.total == 3 && members.replied == 2, "Count a delivered reply even if its merge failed")
        try check(conflict.transcriptLastReply == "b-90", "A member reply is not the host's last reply")
        func match(_ query: String) throws -> RoundMatch {
            let hits = RoundMatch.find(query, turns: [turn], pending: [])
            guard hits.count == 1, let hit = hits.first, hit.id == turn.id else {
                throw Failure(message: "Expected one match per round for \(query)")
            }
            return hit
        }
        let answer = try match("回复末段")
        let file = try match("Notes.md")
        let guide = try match(steer.body)
        try check(guide.reveal(in: ws) && ws.transcriptRevealTarget == .step(turn.id, steer.id), "Prefer visible steering")
        var pending = pendingMessage(for: turn)
        pending.jid = steer.id
        pending.prompt = steer.body
        let queued = RoundMatch.find(steer.body, turns: [], pending: [pending]).first
        try check(queued?.reveal(in: ws) == true && ws.transcriptRevealTarget == .step(turn.id, steer.id), "Delivered steering")
        let phrase = String(repeating: "说明", count: 52)
        pending.prompt = "前文" + phrase + "后文"
        pending.rejection = "测试失败"
        let clipped = RoundMatch.find(phrase, turns: [], pending: [pending]).first
        try check(clipped?.origin == "发送失败" && clipped?.suffix == "…", "Do not splice text across a clipped match")
        try check(
            clipped?.textToCopy(turns: [], pending: [pending]) == pending.prompt, "Copy the full failed submission")
        try check(match("第 90 轮").reveal(in: ws) && ws.transcriptRevealTarget == .turn(turn.id), "Prompt wins")
        try check(match("成员分工").reveal(in: ws) && ws.transcriptRevealTarget == .turn(turn.id), "Collapsed member")
        try check(file.reveal(in: ws) && ws.transcriptRevealTarget == .footer(turn.id), "Find file summary")
        ws.revealTurnID = turn.id
        try check(ws.transcriptRevealTarget == .turn(turn.id), "Ordinary links clear a previous search target")
        turn.phase = "queued"
        ws.receive(Event(kind: "turn", turn: turn))
        try check(turn.transcriptLastReply == nil, "Queued turns do not expose hidden reply targets")
        try check(guide.reveal(in: ws) && ws.transcriptRevealTarget == .turn(turn.id), "Queued rows are hidden")
        turn.phase = "done"
        turn.blocks.removeAll { $0.id == "b-90" }
        try check(turn.transcriptLastReply == "a-90", "Use the last surviving reply before tool output")
        turn.files[0].path = "Docs/Other.md"
        ws.receive(Event(kind: "turn", turn: turn))
        try check(answer.reveal(in: ws) && ws.transcriptRevealTarget == .turn(turn.id), "Missing answer")
        try check(file.reveal(in: ws) && ws.transcriptRevealTarget == .turn(turn.id), "Replaced file")
        ws.revealTurnID = nil

        var moves = [Int]()
        var opened = false
        let field = FileSearchField(text: .constant(""), move: { moves.append($0) }, enter: { opened = true }, cancel: {})
        let coordinator = field.makeCoordinator()
        let control = NSTextField()
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        func command(_ selector: Selector) -> Bool {
            coordinator.control(control, textView: editor, doCommandBy: selector)
        }
        let down = #selector(NSResponder.moveDown(_:))
        let up = #selector(NSResponder.moveUp(_:))
        let enter = #selector(NSResponder.insertNewline(_:))
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: editor.selectedRange())
        try check(!command(down) && !command(up) && !command(enter) && moves.isEmpty && !opened, "IME owns candidate keys")
        editor.unmarkText()
        try check(command(down) && command(up) && command(enter) && moves == [1, -1] && opened, "Find navigation keys")
    }

    private static func checkTranscriptIndex(_ index: TranscriptIndex, sid: String) throws {
        let ws = Workspace()
        var first = sample(20, sid: sid, running: false)
        let second = sample(21, sid: sid, running: false)
        ws.receive(Event(kind: "turn", turn: first))
        ws.library.selected = sid
        try check(index.sections(in: ws).map(\.id) == [.turn(first.id)], "Initial transcript index")
        ws.receive(Event(kind: "turn", turn: second))
        ws.draft.text = "保留草稿"
        let current = index.sections(in: ws)
        try check(current.map(\.id) == [.turn(first.id), .turn(second.id)], "Append and edit draft")
        let revision = ws.transcriptOrderRevision(sid)
        first.blocks[0].body += "更新正文"
        ws.receive(Event(kind: "turn", turn: first))
        ws.receive(Event(kind: "turn", turn: sample(22, sid: Identity.new(), running: true)))
        let cached = index.sections(in: ws)
        let reused = current.withUnsafeBufferPointer { original in
            cached.withUnsafeBufferPointer { original.baseAddress == $0.baseAddress }
        }
        try check(ws.transcriptOrderRevision(sid) == revision && reused, "Reuse the order through unrelated streams")
        let alternate = Identity.new()
        ws.library.selected = alternate
        ws.receive(Event(kind: "turn", turn: sample(24, sid: alternate, running: false)))
        try check(index.sections(in: ws).count == 1, "Each tab has its own section index")
        ws.library.selected = sid
        let reopened = index.sections(in: ws)
        let stillCached = current.withUnsafeBufferPointer { original in
            reopened.withUnsafeBufferPointer { original.baseAddress == $0.baseAddress }
        }
        try check(stillCached, "Reopening a recent tab reuses its section array")
        try check(cached.first?.source(in: ws.history)?.blocks[0].body == first.blocks[0].body, "Read the live body")
        first.started = second.started + 1
        ws.receive(Event(kind: "turn", turn: first))
        let reordered = index.sections(in: ws)
        try check(reordered.first?.source(in: ws.history)?.id == second.id, "Reordered without a count change")
        ws.library.selected = nil
        try check(index.sections(in: ws).isEmpty, "Changing conversations clears the visible index")
        ws.library.selected = sid
        try check(index.sections(in: ws) == reordered, "Reopening resolves the current order")
    }

    private static func checkCommandRows() throws {
        let ws = Workspace()
        let sid = Identity.new()
        var turn = sample(24, sid: sid, running: true)
        let reply = turn.blocks[0]
        let job = turn.id
        turn.blocks = [
            Step(id: "a", kind: "tool", body: "echo a", name: "Bash", state: "error", detail: "示例失败"),
            reply,
            Step(id: "b", kind: "tool", body: "echo b", name: "mcp__liny__macbook_exec", state: "busy", detail: ""),
        ]
        ws.library.selected = sid
        ws.receive(Event(kind: "turn", turn: turn))
        let index = TranscriptRowIndex()
        let collapsed: [TranscriptID] = [.header(job), .commands(job), .step(job, reply.id)]
        for showTools in [false, true] {
            func ids(_ expanded: Bool) -> [TranscriptID] {
                index.rows(turn, index: 0, revision: ws.turnRevision(turn), showTools: showTools,
                           commandsExpanded: expanded).map(\.id)
            }
            try check(ids(false) == collapsed, "Even failed and busy commands share one disclosure")
            try check(ids(true) == [.header(job), .commands(job), .step(job, "a"), .step(job, reply.id),
                                    .step(job, "b")], "Expand in chronological order without a new stream event")
            try check(ids(false) == collapsed, "Reclosing clears only the command rows")
        }
        ws.transcriptReading[sid] = TranscriptPosition(id: .step(job, "a"), top: -20)
        let group = TranscriptPosition(id: .commands(job), top: 0)
        try check(ws.transcriptOpening(initialized: false, importedCount: nil) == .restore(group),
                  "Reopening an expanded command targets the collapsed group")
        ws.transcriptReading[sid] = group
        for phase in ["done", "cancelled", "error"] {
            turn.phase = phase
            let rows = TranscriptRow.rows(turn, index: 0, showTools: true, commandsExpanded: true)
            try check(rows.map(\.id) == [.header(job), .step(job, reply.id), .footer(job)],
                      "No stale commands on a terminal turn: \(phase)")
        }
        ws.receive(Event(kind: "turn", turn: turn))
        try check(ws.transcriptOpening(initialized: false, importedCount: nil) ==
                  .restore(TranscriptPosition(id: .header(job), top: 0)), "A finished group cannot be a scroll target")
    }

    private static func checkReadingPositions() throws {
        let ws = Workspace()
        let sid = Identity.new()
        var turn = sample(23, sid: sid, running: true)
        ws.receive(Event(kind: "turn", turn: turn))
        ws.library.selected = sid
        func opening(_ count: Int? = nil) -> TranscriptOpening {
            ws.transcriptOpening(initialized: false, importedCount: count)
        }
        try check(opening() == .latest, "New conversations follow the tail")
        let saved = TranscriptPosition(id: .step(turn.id, turn.blocks[0].id), top: -321)
        ws.transcriptReading[sid] = saved
        try check(opening() == .restore(saved), "A long reply preserves its local offset")
        try check(ws.transcriptOpening(initialized: true, importedCount: nil) == .finished, "Restore only on entry")
        ws.revealTurnID = turn.id
        try check(opening() == .reveal(.turn(turn.id)), "A search result takes priority over reading history")
        ws.revealTurnID = nil
        turn.blocks.removeFirst()
        ws.receive(Event(kind: "turn", turn: turn))
        let prompt = TranscriptPosition(id: .header(turn.id), top: 0)
        try check(opening() == .restore(prompt), "A removed reply falls back to its own prompt")
        ws.library.showTools = false
        ws.transcriptReading[sid] = TranscriptPosition(id: .step(turn.id, turn.blocks[0].id), top: -8)
        try check(opening() == .restore(prompt), "An invisible tool is not a scroll target")
        ws.transcriptReading[sid] = TranscriptPosition(id: .pending(turn.id), top: 0)
        try check(opening() == .restore(prompt), "Resolve a pending request that became a turn")
        let promoted = Step(id: Identity.new(), kind: "steer", body: "追加说明", name: "", state: "sent", detail: "")
        turn.blocks.append(promoted)
        ws.receive(Event(kind: "turn", turn: turn))
        ws.transcriptReading[sid] = TranscriptPosition(id: .header(promoted.id), top: -15)
        ws.revealTurnID = "stale-result"
        let instruction = TranscriptPosition(id: .step(turn.id, promoted.id), top: -15)
        try check(opening() == .restore(instruction), "A queued header can become an inline instruction")
        ws.revealTurnID = nil
        let other = Identity.new()
        ws.library.selected = other
        try check(opening() == .latest, "Do not reuse another conversation's position")
        ws.library.selected = sid
        guard let slot = ws.library.sessions.firstIndex(where: { $0.id == sid }) else {
            throw Failure(message: "Missing sample conversation")
        }
        ws.library.sessions[slot].imported = HistoryOrigin(
            source: "codex", native: "sample", count: 4, partial: false, hasAssistant: true)
        let imported = TranscriptPosition(id: .imported(3), top: -10)
        ws.transcriptReading[sid] = imported
        try check(opening() == .waiting && opening(4) == .restore(imported), "Wait for the imported rows")
        try check(opening(0) == .latest, "A missing snapshot cannot leave a pending restoration")
        ws.revealTurnID = promoted.id
        let jump = TranscriptOpening.reveal(.step(turn.id, promoted.id))
        try check(
            opening() == .waiting && ws.transcriptOpening(initialized: true, importedCount: nil) == .waiting,
            "A deep link waits for imported rows even in an initialized conversation")
        try check(
            opening(4) == jump && opening(0) == jump, "Resolve the link before the bookmark even on import failure")
        ws.revealTurnID = nil
        try check(
            ws.transcriptOpening(initialized: true, importedCount: 4) == .finished,
            "Consuming a jump must not reapply the bookmark")
        ws.transcriptReading.remove(sid)
        try check(opening() == .latest, "Returning to the end discards the reading position")
    }

    // Match the conversation pane's identity boundary, including destruction of the previous scroll view.
    private struct MountedTranscript: View {
        @ObservedObject var workspace: Workspace
        let column: CGFloat
        var body: some View {
            Transcript(column: column).id(workspace.library.selected).environmentObject(workspace)
        }
    }

    // SwiftUI exposes buttons through AXTitle as well as AXDescription.
    private static func element(_ text: String, occurrence: Int = 1) -> AXUIElement? {
        var seen = Set<AXUIElement>()
        var matches = 0
        func find(_ el: AXUIElement) -> AXUIElement? {
            guard seen.insert(el).inserted else { return nil }
            func read(_ name: String) -> Any? {
                var value: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(el, name as CFString, &value)
                return value
            }
            if (read(kAXIdentifierAttribute) as? String) == text ||
                (read(kAXTitleAttribute) as? String)?.contains(text) == true ||
                (read(kAXDescriptionAttribute) as? String)?.contains(text) == true ||
                (read(kAXValueAttribute) as? String)?.contains(text) == true {
                matches += 1
                if matches == occurrence { return el }
            }
            for child in read(kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if let match = find(child) { return match }
            }
            return nil
        }
        return find(AXUIElementCreateApplication(getpid()))
    }

    private static func checkTranscript() async throws {
        // A Workspace leases MINICODE_HOME exclusively. End each fixture's
        // lifetime before opening the next, keeping only the index and its key.
        let index = TranscriptIndex()
        let indexedSession = Identity.new()
        try checkTranscriptIndex(index, sid: indexedSession)
        try checkCommandRows()
        try checkReadingPositions()
        try checkReplyMetadata()
        try checkStreamingHistory()
        let legacy = try seedLegacyImport()
        let ws = Workspace()  // Never boot the engine or connect to a provider.
        try await checkLegacySearch(legacy, in: ws)
        ws.library.selected = indexedSession
        try check(index.sections(in: ws).isEmpty, "No rows leak to a different workspace")
        try checkMemberProgress(ws)
        try await checkReopenToUndo(ws)
        try checkFind(ws)
        let sid = Identity.new()
        for row in 0..<48 {
            ws.receive(Event(kind: "turn", turn: sample(row, sid: sid, running: row == 47)))
        }
        ws.library.selected = sid
        var last = ws.history.last!
        let tail = last.blocks.last!.body
        let frame = NSRect(x: 15, y: 15, width: 860, height: 740)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.alphaValue = 0.02
        var host = NSHostingView(rootView: MountedTranscript(workspace: ws, column: 780))
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle(_ ms: Int = 350) async throws {
            try await Task.sleep(for: .milliseconds(ms))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        try await settle(800)
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func currentScroll() -> NSScrollView? {
            views(host).compactMap { $0 as? NSScrollView }.max {
                ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
            }
        }
        guard currentScroll()?.documentView != nil else { throw Failure(message: "Missing transcript scroll view") }

        // LazyVStack revises its height estimates during layout. Measure actual selectable text in screen points.
        func textFrame(_ text: String) -> NSRect? {
            guard let document = currentScroll()?.documentView else { return nil }
            var seen: [ObjectIdentifier: AnyObject] = [:]
            func search(_ node: Any) -> NSRect? {
                guard let el = node as? NSAccessibilityProtocol else { return nil }
                let key = ObjectIdentifier(el as AnyObject)
                guard seen[key] == nil else { return nil }
                seen[key] = el as AnyObject
                if (el.accessibilityValue() as? String)?.contains(text) == true
                    || el.accessibilityLabel()?.contains(text) == true { return el.accessibilityFrame() }
                for child in el.accessibilityChildren() ?? [] {
                    if let match = search(child) { return match }
                }
                return nil
            }
            return search(document)
        }
        func paintedText(_ text: String) -> NSRect? {
            guard let document = currentScroll()?.documentView else { return nil }
            // A reused Markdown view may have painted its new string before AX publishes it.
            for case let view as NSTextView in views(document) where view.window === window && view.string.contains(text) {
                let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
                if rect.intersects(window.frame) { return rect }
            }
            return nil
        }
        func position(_ text: String, line: Int = #line) throws -> NSRect {
            // SwiftUI can publish a recycled AX frame for a row that has moved.
            // Use the rendered text when available, including after a jump.
            guard let rect = paintedText(text) ?? textFrame(text) else { throw Failure(message: "Missing text at line \(line)  \(text)") }
            return rect
        }
        func append(_ chunk: String, wait: Int = 350) async throws {
            last.blocks[last.blocks.count - 1].body += chunk
            ws.receive(Event(kind: "turn", turn: last))
            try await settle(wait)
        }
        func up(_ amount: CGFloat) {
            guard let scroll = currentScroll() else { return }
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - amount))
            scroll.reflectScrolledClipView(clip)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }

        // A tall answer between a short history and the end marker used to
        // recycle both ends as the lazy stack corrected its height estimate.
        let shortID = Identity.new()
        var finished = sample(2, sid: shortID, running: false)
        for i in 0..<3 {
            var entry = sample(i, sid: shortID, running: i == 2)
            entry.blocks = [entry.blocks[0]]
            if i == 2 {
                var reply = entry.blocks[0]
                reply.body = String(repeating: reply.body + "\n\n", count: 8)
                finished.jid = entry.jid
                finished.blocks = [reply]
                finished.questions = [ModelQuestion(id: "choice", question: "如何继续？", options: ["继续", "暂停"])]
            }
            ws.receive(Event(kind: "turn", turn: entry))
        }
        ws.library.selected = shortID
        try await settle(500)
        ws.receive(Event(kind: "turn", turn: finished))
        try await settle(650)
        up(1100)
        try await settle()
        guard let shortScroll = currentScroll(), let document = shortScroll.documentView else {
            throw Failure(message: "Missing short transcript")
        }
        let origin = shortScroll.contentView.bounds.minY
        let measuredHeight = document.bounds.height
        try check(origin > 0 && origin + shortScroll.bounds.height < measuredHeight - 100, "Read mid-table")
        try check(views(document).compactMap { $0 as? NSTextView }.contains { $0.string.contains("合成记录 0") },
                  "Short history keeps its first reply mounted while reading a tall answer")
        try await settle()
        try check(abs(document.bounds.height - measuredHeight) < 1 &&
                  abs(shortScroll.contentView.bounds.minY - origin) < 1, "Table and question layout converges")
        ws.library.selected = sid
        try await settle(800)

        // AppKit may publish the accessibility children one cycle after the first layout.
        for _ in 0..<10 {
            if textFrame(tail) != nil { break }
            try await settle(60)
        }
        let initial = try position(tail)
        let bottom = initial.minY
        try check((-2...48).contains(bottom - window.frame.minY), "Initial position")
        // Simulate the vertical space taken by a longer draft or an attachment
        // while leaving the transcript width and the turn history untouched.
        let inset = bottom - window.frame.minY
        let shorter = NSSize(width: frame.width, height: frame.height - 112)
        window.setContentSize(shorter)
        try await settle(500)
        try check(abs(position(tail).minY - window.frame.minY - inset) < 3, "Follow when only the viewport shrinks")
        window.setContentSize(frame.size)
        try await settle(500)
        try check(abs(position(tail).minY - bottom) < 3, "Follow after restoring the viewport")
        let large = String(repeating: "模拟增量用于检验长回复末尾发生高度突变时，视口是否仍能跟随新的输出。", count: 32)
        try await append(large, wait: 520)
        let grown = try position(tail)
        try check(grown.height > initial.height + 100 && abs(grown.minY - bottom) < 3, "Large update")
        for i in 1...24 {
            try await append(" 第\(i)次增量，检查是否继续滚动。", wait: 70)
            try check(abs(position(tail).minY - bottom) < 3, "Streaming update \(i)")
        }
        try await settle()
        try check(position(tail).height > grown.height + 30, "Streaming updates were rendered")
        up(22)
        if try abs(position(tail).minY - bottom) < 1 { up(22) }
        try await settle()
        let near = try position(tail)
        try check(abs(near.minY - bottom + 22) < 3, "Scroll up 22 points")
        for chunk in [" 保留阅读位置。", large] {
            try await append(chunk)
            try check(abs(position(tail).maxY - near.maxY) < 3, "Keep the top of the growing paragraph fixed")
        }

        up(5800)
        try await settle(500)
        let landmarks = ws.history.dropLast().map(\.prompt)
        guard let anchor = landmarks.first(where: { textFrame($0)?.intersects(window.frame) == true }) else {
            throw Failure(message: "No visible earlier message after scrolling up")
        }
        // Place the visible landmark inside the viewport, away from the inter-row gap.
        let raw = try position(anchor)
        up(raw.maxY - (window.frame.maxY - 32))
        try await settle()
        let far = try position(anchor)
        try await append(large)
        try check(abs(position(anchor).maxY - far.maxY) < 3, "Keep earlier prompt fixed")
        let alternate = sample(82, sid: Identity.new(), running: false)
        ws.receive(Event(kind: "turn", turn: alternate))
        ws.library.selected = alternate.sid
        try await settle()
        try check(ws.transcriptReading[sid] != nil, "Leaving history records the visible row")
        try await append(large)
        ws.library.selected = sid
        try await settle(650)
        let restored = try position(anchor)
        try check(abs(restored.maxY - far.maxY) < 6,
                  "Restore after switching away during a stream, expected \(far.maxY), got \(restored.maxY)")
        ws.scrollID += 1
        try await settle(560)
        let returned = try position(tail)
        try check(abs(returned.minY - bottom) < 3, "Return to latest, expected \(bottom), got \(returned.minY)")
        ws.library.selected = alternate.sid
        try await settle()
        try check(ws.transcriptReading[sid] == nil, "Do not pin a conversation that was following the latest reply")
        try await append(large)
        ws.library.selected = sid
        try await settle(650)
        try check(abs(position(tail).minY - bottom) < 3, "Follow the new end after returning")

        let target = ws.history[6]
        ws.revealTurnID = target.id
        try await settle(600)
        let revealed = try position(target.prompt)
        try check(ws.revealTurnID == nil && abs(window.frame.maxY - revealed.maxY) < 48, "Reveal turn 6")
        let readingInset = window.frame.maxY - revealed.maxY
        window.setContentSize(shorter)
        try await settle(500)
        try check(
            abs(window.frame.maxY - position(target.prompt).maxY - readingInset) < 3,
            "Shrinking the viewport must not pull a reader back to the end")
        window.setContentSize(frame.size)
        try await settle(500)
        try await append(large)
        try check(abs(position(target.prompt).maxY - revealed.maxY) < 3, "Keep revealed turn fixed")

        // A steering message can be a deep link into an offscreen turn.
        var earlier = ws.history[35]
        let steering = Step(id: Identity.new(), kind: "steer", body: "只核对这一轮的附件。", name: "", state: "sent", detail: "")
        earlier.blocks.insert(steering, at: 7)
        ws.receive(Event(kind: "turn", turn: earlier))
        ws.revealTurnID = steering.id
        try await settle(600)
        let linked = try position(steering.body)
        try check(ws.revealTurnID == nil && abs(window.frame.maxY - linked.maxY) < 48, "Reveal offscreen steering")
        try await append("再补一个字。")
        try check(abs(position(steering.body).maxY - linked.maxY) < 3, "Keep the steering anchor during a stream")

        // Search a different long round, then navigate away and repeat the same jump.
        var deep = ws.history[12]
        let longStart = "定位长段落的起点。"
        deep.blocks[0].body = longStart + String(repeating: large, count: 5)
        let answer = deep.blocks.last!.body
        deep.files = [Change(path: "Docs/Example.md", kind: "added", plus: 1, minus: 0, binary: false)]
        ws.receive(Event(kind: "turn", turn: deep))
        func jump(_ query: String, visible: String) async throws {
            let hits = RoundMatch.find(query, turns: ws.history, pending: [])
            try check(hits.count == 1 && hits.first?.reveal(in: ws) == true, "Open match for \(query)")
            // The target is inserted in this same update. Wait for both the
            // navigation task and the reflow of the newly mounted long text.
            for _ in 0..<20 {
                try await settle(50)
                if ws.revealTurnID == nil, ws.revealContent == nil,
                    let rect = try? position(visible), abs(window.frame.maxY - rect.maxY) < 48 { break }
            }
            try await settle(100)
            let rect = try position(visible)
            try check(ws.revealTurnID == nil && ws.revealContent == nil && abs(window.frame.maxY - rect.maxY) < 48,
                      "Reveal and consume match for \(query), offset \(window.frame.maxY - rect.maxY)")
        }
        try await jump(longStart, visible: longStart)
        up(-164)
        try await settle()
        let beforeSwitch = try position(longStart).maxY
        try check(beforeSwitch > window.frame.maxY + 100, "Read inside the long reply")
        ws.library.selected = alternate.sid
        try await settle()
        try check(
            ws.transcriptReading[sid]?.id == .step(deep.id, deep.blocks[0].id),
            "Record the visible answer instead of the turn header")
        ws.library.selected = sid
        try await settle(650)
        try check(abs(position(longStart).maxY - beforeSwitch) < 6, "Restore the offset inside a long reply")
        try await jump(answer, visible: answer)
        try await jump(steering.body, visible: steering.body)
        ws.library.selected = alternate.sid
        try await settle()
        ws.library.selected = sid
        try await jump(answer, visible: answer)
        func controlFrame(_ text: String) throws -> CGRect {
            var raw: CFTypeRef?
            var rect = CGRect.zero
            guard let control = element(text),
                AXUIElementCopyAttributeValue(control, "AXFrame" as CFString, &raw) == .success,
                let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
                AXValueGetValue(raw as! AXValue, .cgRect, &rect), !rect.isEmpty
            else { throw Failure(message: "Missing control frame for " + text) }
            return rect
        }

        // SwiftUI's AXFrame for a recycled button can still be in the old
        // document's coordinates. Match its turn and measure the actual row
        // in the scroll view's coordinate space when leaving this pane.
        let files = RoundMatch.find("example.MD", turns: ws.history, pending: [])
        try check(
            files.count == 1 && files.first?.reveal(in: ws) == true && ws.transcriptRevealTarget == .footer(deep.id),
            "Open the matching turn's file summary")
        try await settle(600)
        try check(ws.revealTurnID == nil && ws.revealContent == nil, "Consume the matching file request")
        ws.library.selected = alternate.sid
        try await settle()
        guard let filePosition = ws.transcriptReading[sid] else { throw Failure(message: "Missing file position") }
        try check(
            filePosition.id == .footer(deep.id) && abs(filePosition.top) < 48,
            "Matching file summary at the top, got \(filePosition)")
        ws.library.selected = sid
        try await settle(650)
        try check(element("turn.files." + deep.id) != nil, "Restore the matching file button")

        // Measure the previews inside the horizontal scroll view, not the width of the strip.
        let photoURL = Identity.media.appendingPathComponent("square.png")
        let square = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: 20,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        try square.representation(using: .png, properties: [:])!.write(to: photoURL)
        for count in [1, 2] {
            var request = sample(count, sid: Identity.new(), running: false)
            request.blocks = []
            request.attachments = (1...count).map {
                Attachment(kind: "image", name: "样本\($0).png", path: photoURL.path)
            }
            ws.receive(Event(kind: "turn", turn: request))
            ws.library.selected = request.sid
            let key = "attachment.preview." + request.attachments.last!.id
            for _ in 0..<30 {
                try await settle(50)
                if let rect = try? controlFrame(key), abs(rect.width - 160) < 2 { break }
            }
            let preview = try controlFrame(key)
            let right = window.frame.midX + 780 / 2
            try check(abs(preview.maxX - right) < 2 && abs(preview.width - 160) < 2,
                "Right-align \(count) sent images against the message column at \(right), got \(preview)")
        }

        // Use an existing attachment-only prompt in a separate conversation.
        // Expose both actions without mouse hover or a real Quick Look request.
        window.contentView = nil
        let attachmentSession = Identity.new()
        var fileOnly = sample(15, sid: attachmentSession, running: false)
        fileOnly.prompt = ""
        fileOnly.attachments = [
            Attachment(
                kind: "reference", name: "样例.swift", path: Identity.root.appendingPathComponent("样例.swift").path)
        ]
        // Leave enough content below the reply's start to align it with
        // the viewport even when there is no subsequent turn.
        let replyStart = fileOnly.blocks.last!.body
        fileOnly.blocks[fileOnly.blocks.count - 1].body += String(repeating: large, count: 3)
        ws.receive(Event(kind: "turn", turn: fileOnly))
        ws.library.selected = attachmentSession
        ws.revealTurnID = fileOnly.id
        host = NSHostingView(rootView: MountedTranscript(workspace: ws, column: 780))
        host.frame = frame
        window.contentView = host
        try await settle(600)
        // AppKit publishes the SwiftUI button and its nested preview on
        // separate layout passes. Resolve both before issuing a single press.
        var replyAction: AXUIElement?
        for _ in 0..<25 {
            if element("预览附件 样例.swift") != nil,
                let action = element("turn.reply." + fileOnly.id) {
                replyAction = action
                break
            }
            try await settle(50)
        }
        guard let shortcut = replyAction else {
            throw Failure(message: "An attachment-only prompt has independent preview and reply actions")
        }
        try check(AXUIElementPerformAction(shortcut, kAXPressAction as CFString) == .success,
                  "Activate the attachment-only prompt’s reply action")
        try await settle(600)
        let answerFrame = try position(replyStart)
        try check(
            ws.revealTurnID == nil && abs(window.frame.maxY - answerFrame.maxY) < 48,
            "Jump from an attachment-only prompt to its reply")

        // Commands on either side of a reply share a disclosure. Finish the
        // round while the first command's output is still open.
        ws.library.showTools = true
        var executing = sample(48, sid: Identity.new(), running: true)
        let shell = Step(id: "shell", kind: "tool", body: "printf demo-shell", name: "Bash",
                         state: "ok", detail: "第一条命令的示例输出")
        let local = Step(id: "local", kind: "tool", body: "printf demo-local", name: "mcp__liny__macbook_exec",
                         state: "busy", detail: "")
        let note = Step(id: "note", kind: "text", body: "已核对两份示例。", name: "", state: "done", detail: "")
        executing.blocks = [shell, note, local]
        let commands = "turn.commands." + executing.id
        ws.receive(Event(kind: "turn", turn: executing))
        ws.library.selected = executing.sid
        try await settle()
        guard let group = element(commands), element(commands, occurrence: 2) == nil,
              element(shell.body) == nil, element(local.body) == nil, element(shell.detail) == nil,
              element(note.body) != nil
        else { throw Failure(message: "A running turn starts with one collapsed command group and visible replies") }
        try check(AXUIElementPerformAction(group, kAXPressAction as CFString) == .success, "Expand the command group")
        try await settle()
        guard let command = element(shell.body), element(local.body) != nil, element(shell.detail) == nil,
              AXUIElementPerformAction(command, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Expanding the group exposes both command captions with output folded") }
        try await settle()
        try check(element(shell.detail) != nil && element("复制输出") != nil, "Inspect one command's output")
        executing.blocks[2].state = "ok"
        executing.phase = "done"
        executing.ended = executing.started + 20
        ws.receive(Event(kind: "turn", turn: executing))
        try await settle()
        try check(element(commands) == nil && element(shell.body) == nil && element(local.body) == nil &&
                  element(shell.detail) == nil && element(note.body) != nil,
                  "Finishing removes the disclosure and its open output while retaining the reply")
        var next = sample(49, sid: executing.sid, running: true)
        next.blocks = [local]
        ws.receive(Event(kind: "turn", turn: next))
        try await settle()
        try check(element("turn.commands." + next.id) != nil && element(local.body) == nil && element(commands) == nil,
                  "A new turn in the same session starts folded")

        // A ChatGPT consultation is visible even with completed tool output hidden.
        ws.library.showTools = false
        var turn = sample(50, sid: Identity.new(), running: true)
        turn.provider = "deepseek"
        let question = "请复核这个日期格式。"
        turn.blocks = [
            Step(id: "tool", kind: "tool", body: "隐藏普通工具", name: "Read", state: "ok", detail: "示例读取结果"),
            Step(id: "consult", kind: "consult", body: question, name: "", state: "busy", detail: ""),
        ]
        ws.receive(Event(kind: "turn", turn: turn))
        ws.library.selected = turn.sid
        try await settle()
        try check(element("隐藏普通工具") == nil, "Hide completed tools")
        try check(element("正在询问 ChatGPT") != nil && element(question) != nil, "Show consultation in progress")
        try check(turn.cancelMemberRequest("consult") == nil && element("停止 ChatGPT 的子任务") == nil,
                  "Legacy consultations are not independently cancellable")
        ws.library.showTools = true
        try await settle()
        guard let tool = element("隐藏普通工具"), element("示例读取结果") == nil,
              AXUIElementPerformAction(tool, kAXPressAction as CFString) == .success
        else { throw Failure(message: "A cached tool caption must expose a labeled disclosure button") }
        try await settle()
        try check(element("示例读取结果") != nil && element("复制输出") != nil,
                  "Opening a tool still exposes its selectable output and copy action")
        ws.library.showTools = false
        turn.blocks[1].state = "ok"
        turn.blocks[1].name = "gpt-fixture"
        turn.blocks[1].detail = "**复核结果**\n\n建议使用四位年份。"
        turn.blocks.append(Step(id: "reply", kind: "text", body: "主回复", name: "", state: "done", detail: ""))
        ws.receive(Event(kind: "turn", turn: turn))
        try await settle()
        try check(ws.history.last?.answer == "主回复", "Consultation stays separate from the main answer")
        try check(element("gpt-fixture") != nil && element("复核结果") == nil, "Show actual consultant model")
        guard let reply = element("ChatGPT 已回复"),
              AXUIElementPerformAction(reply, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Expand original reply") }
        try await settle()
        try check(element("复核结果") != nil && element("建议使用四位年份") != nil && element("复制原回复") != nil,
                  "Show the original Markdown response and its own copy action")
        for (state, label) in [("error", "询问 ChatGPT 失败"), ("stopped", "已停止询问 ChatGPT")] {
            turn.blocks[1].state = state
            turn.blocks[1].detail = "状态详情 " + state
            ws.receive(Event(kind: "turn", turn: turn))
            try await settle()
            try check(element(label) != nil && element(turn.blocks[1].detail) != nil && element("复制原回复") == nil,
                      "Show consultation state: \(state)")
        }

        // The host owns a single turn. Each guest keeps its own disclosure state as peers finish.
        var hostTurn = sample(51, sid: Identity.new(), running: true)
        hostTurn.provider = "claude"
        hostTurn.liveModel = ""
        hostTurn.prompt = "请三位一起评审搜索功能，最后给一份改进方案。"
        hostTurn.blocks = [
            Step(id: Identity.new(), kind: "subagent", body: "梳理搜索结果的键盘操作。", name: "",
                 state: "busy", detail: "", provider: "codex"),
            Step(id: Identity.new(), kind: "subagent", body: "检查快速输入时的检索性能。", name: "",
                 state: "busy", detail: "", provider: "deepseek"),
            Step(id: Identity.new(), kind: "subagent", body: "设计无结果时的提示和下一步操作。", name: "",
                 state: "busy", detail: "", provider: "agy"),
        ]
        ws.receive(Event(kind: "turn", turn: hostTurn))
        ws.library.selected = hostTurn.sid
        try await settle()
        try check(element("主持") != nil && element("已回复 0/3") != nil && element("正在汇总") == nil,
                  "No summary while guests are working")
        for guest in hostTurn.blocks {
            let name = AgentInfo.short(guest.provider!)
            try check(element(name + " 正在处理") != nil && element(guest.body) != nil, "Guest assignment \(name)")
            try check(element("停止 \(name) 的子任务") != nil &&
                      hostTurn.cancelMemberRequest(guest.id) == ["op": "cancelMember", "jid": hostTurn.jid, "member": guest.id],
                      "Target only the selected guest \(name)")
        }
        try check(hostTurn.cancelMemberRequest(Identity.new()) == nil && hostTurn.canCancel,
                  "Unknown guests are ignored and the entire turn can still be stopped")
        // A working member shows its newest step, then its recent messages when expanded.
        hostTurn.blocks[0].updates = [
            Step(id: "m1", kind: "text", body: "先读一遍**搜索入口**。", name: "", state: "ok", detail: ""),
            Step(id: "m2", kind: "tool", body: "Client/SampleSearch.swift", name: "Read", state: "busy", detail: ""),
        ]
        hostTurn.blocks[0].updatedAt = Date.now.timeIntervalSince1970
        hostTurn.blocks[0].earlierUpdates = 3
        ws.receive(Event(kind: "turn", turn: hostTurn))
        try await settle()
        try check(element("读取 Client/SampleSearch.swift") != nil && element("先读一遍") == nil &&
                  element("查看进展") != nil, "Collapsed member shows only the newest step")
        try check(element("复制 ChatGPT 的最新进展") != nil, "Copy action identifies its owner")
        hostTurn.blocks[0].updates!.append(local)
        ws.receive(Event(kind: "turn", turn: hostTurn))
        try await settle()
        try check(element("正在执行命令") != nil && element(local.body) == nil,
                  "A member's collapsed progress only reports the command status")
        guard let working = element("ChatGPT 正在处理"),
              AXUIElementPerformAction(working, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Expand a working member") }
        try await settle()
        try check(element("最新进展") != nil && element("先读一遍") != nil && element("更早的 3 步未显示") != nil &&
                  element(local.body) != nil,
                  "Expanded member lists its recent messages")
        hostTurn.blocks[0].updates!.append(
            Step(id: "m3", kind: "text", body: "已找到焦点丢失的位置。", name: "", state: "ok", detail: ""))
        ws.receive(Event(kind: "turn", turn: hostTurn))
        try await settle()
        try check(element("已找到焦点丢失的位置") != nil, "New member messages appear in the open card")
        guard let opened = element("ChatGPT 正在处理"),
              AXUIElementPerformAction(opened, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Collapse a working member") }
        try await settle()
        hostTurn.blocks[0].updates = nil
        hostTurn.blocks[0].state = "ok"
        hostTurn.blocks[0].name = "gpt-fixture"
        hostTurn.blocks[0].detail = "**保留键盘焦点**\n\n用方向键选择结果，回车打开，Esc 返回搜索框。"
        hostTurn.blocks[1].detail = "等待重新连接"
        ws.receive(Event(kind: "turn", turn: hostTurn))
        try await settle()
        try check(element("已回复 1/3") != nil && element("gpt-fixture") != nil &&
                  element("等待重新连接") != nil && element("正在汇总") == nil, "Track partial progress")
        try check(hostTurn.cancelMemberRequest(hostTurn.blocks[0].id) == nil && element("停止 ChatGPT 的子任务") == nil &&
                  element("停止 DeepSeek 的子任务") != nil, "Only active guests have a stop action")
        guard let guest = element("ChatGPT 已回复"),
              AXUIElementPerformAction(guest, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Expand a guest reply") }
        try await settle()
        try check(element("保留键盘焦点") != nil && element("复制原回复") != nil, "Guest Markdown")
        hostTurn.blocks[2].state = "stopped"
        ws.receive(Event(kind: "turn", turn: hostTurn))
        try await settle()
        try check(element("停止 Antigravity 的子任务") == nil && element("停止 DeepSeek 的子任务") != nil &&
                  element("正在汇总") == nil && element("保留键盘焦点") != nil && hostTurn.canCancel,
                  "Stopping one guest keeps peers running and the expanded reply visible")
        hostTurn.blocks[1].state = "error"
        hostTurn.blocks[1].detail = "合并时发现冲突。"
        ws.receive(Event(kind: "turn", turn: hostTurn))
        try await settle()
        try check(element("DeepSeek 执行失败") != nil && element("合并时发现冲突") != nil &&
                  element("Antigravity 已停止") != nil && element("保留键盘焦点") != nil, "Keep peer replies open")
        try check(element("Claude 正在汇总") != nil, "Return control to the host")
        let summary = "先补齐键盘操作，再复查检索性能。"
        hostTurn.blocks.append(Step(id: Identity.new(), kind: "text", body: summary, name: "", state: "done", detail: ""))
        hostTurn.phase = "done"
        ws.receive(Event(kind: "turn", turn: hostTurn))
        try await settle()
        try check(element("Claude 汇总") != nil && element(summary) != nil && ws.history.last?.answer == summary,
                  "Copying the host answer excludes the delegated replies")

        // Render the proposal and the actual disclosure at a narrow width in dark appearance.
        let narrow = NSRect(x: 15, y: 15, width: 394, height: 740)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(narrow.size)
        host.rootView = MountedTranscript(workspace: ws, column: 358)
        let sid2 = Identity.new()
        var source = sample(52, sid: sid2, running: false)
        source.provider = "claude"
        source.prompt = "按模块分工"
        source.blocks = []
        let members = ["codex", "agy", "deepseek"].map {
            TeamProposal.Member(memberID: Identity.new(), provider: $0, assignment: "只读：核对界面")
        }
        source.teamProposal = TeamProposal(id: Identity.new(), members: members, state: "open")
        ws.library.disabledAgents = ["agy"]
        ws.receive(Event(kind: "turn", turn: source))
        ws.library.selected = sid2
        try await settle()
        try check(element("开始协作") != nil && element("调整") != nil && element("忽略") != nil &&
                  element("已停用") != nil, "Narrow proposal shows all actions and the disabled member")
        let firstChip = try controlFrame("proposal.member." + members[0].id)
        let lastChip = try controlFrame("proposal.member." + members[2].id)
        try check(lastChip.midY > firstChip.midY + 12 && lastChip.maxX <= window.frame.maxX,
                  "Long invitation lists wrap without hiding the last member")
        var follow = sample(53, sid: sid2, running: true)
        follow.provider = "claude"
        follow.teamwork = "members"
        follow.prompt = "按调整后的分工来"
        follow.blocks = [
            Step(id: Identity.new(), kind: "subagent", body: "检查交互。", name: "test",
                 state: "busy", detail: "", provider: "codex")
        ]
        follow.blocks[0].updates = [Step(id: "u1", kind: "text", body: "已定位入口。", name: "", state: "ok", detail: "")]
        follow.blocks[0].updatedAt = Date.now.timeIntervalSince1970 - 1234
        follow.blocks[0].earlierUpdates = 1234
        source.teamProposal?.state = "started"
        source.teamProposal?.startedJID = follow.id
        ws.receive(Event(kind: "turn", turn: source))
        ws.receive(Event(kind: "turn", turn: follow))
        try await settle()
        try check(element("1 位成员正在工作") != nil && element("查看协作") != nil && element("开始协作") == nil,
                  "The started card links to the actual round")
        guard let disclosure = element("ChatGPT 正在处理"),
              AXUIElementPerformAction(disclosure, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Expand narrow member") }
        try await settle()
        try check(element("最新进展") != nil && element("已定位入口") != nil && element("步未显示") != nil,
                  "Narrow card renders progress, earlier count and member text")
        follow.phase = "error"
        follow.error = "主持人连接中断"
        follow.blocks[0].state = "error"
        ws.receive(Event(kind: "turn", turn: follow))
        try await settle()
        try check(element("协作未完成") != nil && element("失败前的进展") != nil, "Failed round keeps its progress")
        try await checkReadingSelection(ws, window: window, host: host, settle: settle, up: up, views: views)
        try await checkLongPlainMatches(ws, window: window, settle: settle, views: views, scroll: currentScroll)
        try await checkWideSelection(ws, window: window, host: host, settle: settle, views: views)
        try await checkFormerTail(ws, window: window, host: host, settle: settle, views: views, element: element)
        window.orderOut(nil)
        window.contentView = nil
        try await checkPaneCopy(ws)
    }
}

extension TranscriptTests {
    private static func checkReadingSelection(
        _ ws: Workspace, window: NSWindow, host: NSHostingView<MountedTranscript>,
        settle: @MainActor (Int) async throws -> Void,
        up: @MainActor (CGFloat) -> Void, views: @MainActor (NSView) -> [NSView]
    ) async throws {
        let sid = Identity.new()
        let selected = "选中🙂这一段"
        let prose = String(repeating: "窗口变宽后这段文字必须重新折行。", count: 16)
        func turn(_ number: Int, running: Bool = false) -> Turn {
            var item = sample(number, sid: sid, running: running)
            item.blocks = [Step(id: "answer-\(number)", kind: "text",
                                body: "第\(number)轮🚲，\(selected)。\(prose)", name: "",
                                state: running ? "busy" : "done", detail: "")]
            return item
        }
        func publish(_ item: Turn) { ws.receive(Event(kind: "turn", turn: item)) }
        func resize(_ width: CGFloat) {
            window.setContentSize(NSSize(width: width, height: 740))
            host.rootView = MountedTranscript(workspace: ws, column: width - 64)
        }
        func frame(_ view: NSTextView) -> NSRect {
            window.convertToScreen(view.convert(view.bounds, to: nil))
        }
        // Always resolve the currently mounted view. Holding the old view across a
        // switch would allow a detached text storage to pass the selection check.
        func visible(_ body: String) -> NSTextView? {
            views(host).compactMap { $0 as? NSTextView }.first {
                $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.string == body
                    && frame($0).intersects(window.frame)
            }
        }
        func offset(_ view: NSTextView) -> CGFloat { window.frame.maxY - frame(view).maxY }
        for number in 1...14 { publish(turn(number)) }
        var tail = turn(15, running: true)
        publish(tail)
        ws.library.selected = sid
        resize(520)
        try await settle(550)
        try check(visible(tail.blocks[0].body) != nil, "Start at the live reply before scrolling up")
        up(1800)
        try await settle(350)
        guard visible(tail.blocks[0].body) == nil,
            let target = ws.history.dropLast().first(where: { item in
                guard let view = visible(item.blocks[0].body) else { return false }
                return (0...550).contains(offset(view))
            })
        else { throw Failure(message: "No completed reply after scrolling up") }
        let step = target.blocks[0]
        let range = (step.body as NSString).range(of: selected)
        let top: CGFloat
        let narrowHeight: CGFloat
        do {
            guard let view = visible(step.body) else { throw Failure(message: "Missing reading target") }
            up(4 - offset(view)) // Keep the first line visible and inside the 12pt gap above this row.
        }
        try await settle(350)
        do {
            guard let view = visible(step.body), window.makeFirstResponder(view) else {
                throw Failure(message: "Cannot select earlier reply")
            }
            view.setSelectedRange(range)
            top = offset(view)
            narrowHeight = frame(view).height
            try check((-2...16).contains(top) && view.selectedRange() == range, "Anchor the first line, got \(top)")
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func copy(_ view: NSTextView) -> String? {
            board.clearContents()
            guard view.writeSelection(to: board, types: view.writablePasteboardTypes) else { return nil }
            return board.string(forType: .string)
        }
        var issues = [String]()
        func verify(_ stage: String, tolerance: CGFloat = 3) {
            guard let view = visible(step.body) else {
                issues.append("\(stage) lost the visible reply")
                return
            }
            let delta = offset(view) - top
            if abs(delta) >= tolerance { issues.append("\(stage) moved the first line by \(delta) pt") }
            // A restored selection may use a peer highlight while the composer owns focus.
            // This string occurs once in the reply, so its copied bytes identify the exact range.
            if copy(view)?.utf8.elementsEqual(selected.utf8) != true {
                issues.append("\(stage) lost the selection at \(range), native range \(view.selectedRange())")
            }
        }
        verify("Initial selection")
        tail.blocks[0].body += String(repeating: prose, count: 6)
        publish(tail)
        try await settle(300)
        verify("Tail growth")
        resize(880)
        try await settle(400)
        verify("Wider window")
        if let view = visible(step.body), frame(view).height >= narrowHeight - 20 {
            issues.append("Wider window did not reflow the paragraph")
        }
        let older = turn(0)
        publish(older)
        try await settle(400)
        try check(ws.history.first?.id == older.id && ws.history.last == tail, "Prepend rather than append history")
        verify("Earlier history")

        // The same text and step ID in another session must not inherit this selection.
        var other = sample(20, sid: Identity.new(), running: false)
        let marker = Step(id: "other", kind: "text", body: "这是独立会话的正文。", name: "", state: "done", detail: "")
        other.blocks = [marker, step]
        publish(other)
        ws.library.selected = other.sid
        try await settle(400)
        if ws.transcriptReading[sid]?.id != .step(target.id, step.id) {
            issues.append("Saved a different row after the prepend")
        }
        if visible(marker.body) != nil, let view = visible(step.body) {
            if copy(view)?.isEmpty == false { issues.append("Selection leaked into the other conversation") }
        } else { issues.append("The other conversation did not render") }
        tail.blocks[0].body += prose
        publish(tail)
        publish(turn(-1))
        ws.library.selected = sid
        try await settle(650)
        try check(ws.history.count == 17 && ws.history[1].id == older.id && ws.history.last == tail,
                  "Preserve both out-of-order rows and the background stream")
        try check(visible(marker.body) == nil, "The other conversation must be gone before checking restoration")
        verify("Return to the original conversation", tolerance: 6)
        try check(issues.isEmpty, issues.joined(separator: " / "))
    }
}

private extension TranscriptTests {
    static func checkStreamingFindAndCopy(in ws: Workspace) throws {
        let sid = Identity.new()
        ws.library.selected = sid
        var old = sample(1, sid: sid, running: false)
        old.blocks = [Step(id: "past", kind: "text", body: "更早的 Café中文和 print(1)", name: "", state: "done", detail: "")]
        ws.receive(Event(kind: "turn", turn: old))
        var live = sample(2, sid: sid, running: true)
        live.blocks = [Step(id: "live", kind: "text", body: "", name: "", state: "busy", detail: "")]
        let stream = MDParser.Stream()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var source = ""
        var frame = 0
        func verify() throws {
            frame += 1
            let context = "Stream frame \(frame), \(source.utf8.count) bytes"
            live.blocks[0].body = source
            ws.receive(Event(kind: "turn", turn: live))
            let history = ws.history
            guard history.count == 2, let body = history.last?.blocks.first?.body,
                body.utf8.elementsEqual(source.utf8)
            else { throw Failure(message: "\(context) stored stale text") }

            let full = MDParser.parse(source)
            let rendered = stream.update(body)
            try check(rendered == full && stream.current(body) == full, "\(context) incremental parse")
            for (block, reference) in zip(rendered, full) {
                guard case .code(_, let code) = block, case .code(_, let expected) = reference,
                    !expected.isEmpty else { continue }
                try check(
                    MDClipboard.copy(code, to: board)
                        && board.string(forType: .string)?.utf8.elementsEqual(expected.utf8) == true,
                    "\(context) copied code bytes")
            }

            // Scan the original inputs independently. A clipped search result must still
            // resolve to the entire, byte-exact Markdown message, including the fences.
            let inputs = [old, live]
            for query in ["旧稿", "新稿", "cafe中", "PRINT(", "中文mix", "👩‍💻", "从未出现"] {
                let hits = RoundMatch.find(query, turns: history, pending: [], scope: .answers)
                var count = 0
                for index in inputs.indices.reversed() {
                    let turn = inputs[index]
                    let step = turn.blocks[0]
                    guard let range = step.body.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
                    else { continue }
                    guard hits.indices.contains(count) else { throw Failure(message: "\(context) missing \(query)") }
                    let hit = hits[count]
                    try check(
                        hit.id == turn.id && hit.ordinal == index + 1 && hit.content == .step(step.id)
                            && hit.matched.utf8.elementsEqual(step.body[range].utf8)
                            && hit.textToCopy(turns: history, pending: [])?.utf8.elementsEqual(step.body.utf8) == true,
                        "\(context) wrong match or message bytes for \(query)")
                    count += 1
                }
                try check(hits.count == count, "\(context) extra match for \(query)")
            }
        }

        func append(_ delta: String) throws {
            for scalar in delta.unicodeScalars {
                source.unicodeScalars.append(scalar)
                try verify()
            }
        }
        try verify()
        try append("旧稿 Cafe\u{301}中文\r\n\r\n| 名称 | Value |\n| --- | ---: |\n| 甲 | 1 |\n\n- 日志 Log\n\n```swift\r\n")
        let code = "\tprint(\"中文Mix 👩‍💻 a\u{323}\u{301}\")"
        try append(code)
        guard case .code("swift", let open) = stream.current(source)?.last, open.utf8.elementsEqual(code.utf8)
        else { throw Failure(message: "Missing unterminated code") }
        source = source.replacingOccurrences(of: "旧稿", with: "新稿")
        try verify()
        // Same byte count and rendered grapheme, different scalar order.
        let previous = source
        source = source.replacingOccurrences(of: "a\u{323}\u{301}", with: "a\u{301}\u{323}", options: .literal)
        try check(
            previous == source && previous.utf8.count == source.utf8.count && !previous.utf8.elementsEqual(source.utf8),
            "Correction fixture must change only the combining-mark order")
        try verify()
        let corrected = source
        try append("\r\n```x\n```\n\n收尾")
        source = corrected
        try verify()
        try append("\nprint(2)\n```\n结束")
        source = ""
        try verify()
    }
}

private extension TranscriptTests {
    // Same messages as test_legacy_markers_survive_capture_and_reopen_without_the_source.
    // Only the private snapshot contains the terms. Never seed a synthetic local turn.
    static var legacyMarkers: [(Int, String)] { [(0, "卷首A17"), (129, "卷中B38"), (257, "卷尾C59")] }

    static func seedLegacyImport() throws -> (String, DiscoveredSession) {
        let ws = Workspace()
        ws.ready = true
        let row = DiscoveredSession(
            source: "codex", origin: "CLI", native: UUID().uuidString.lowercased(), title: "旧版合成资料",
            paths: [], folders: [], updated: 1234, linked: nil)
        ws.beginHistory([row, row], into: nil)
        guard let batch = ws.historyImport else { throw Failure(message: "Start legacy import") }
        let sid = batch.ticket
        let markers = Dictionary(uniqueKeysWithValues: legacyMarkers)
        let body = String(repeating: "旧资料段", count: 132)
        let messages: [[String: String]] = (0..<258).map { i in
            ["role": i.isMultiple(of: 2) ? "user" : "assistant",
             "text": "第\(i)条 " + body + (markers[i] ?? "")]
        }
        let snapshot: [String: Any] = [
            "source": row.source, "native": row.native, "project": batch.path, "messages": messages,
        ]
        let folder = Identity.root.appendingPathComponent("Imported")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: snapshot).write(to: folder.appendingPathComponent(sid + ".json"))
        let origin = HistoryOrigin(
            source: row.source, native: row.native, count: messages.count, partial: true, hasAssistant: true)
        let receipt = Event(kind: "importHistory", ticket: sid, imported: origin)
        ws.receive(receipt)
        ws.receive(receipt)
        try check(ws.historyImport == nil && ws.conversation(sid)?.imported == origin && ws.save(), "Save legacy import")
        return (sid, row) // Release the library lease before re-opening from disk.
    }

    static func checkLegacySearch(_ fixture: (String, DiscoveredSession), in ws: Workspace) async throws {
        let (sid, row) = fixture
        guard let origin = ws.conversation(sid)?.imported else { throw Failure(message: "Reload imported metadata") }
        ws.ready = true
        ws.beginHistory([row], into: nil)
        ws.ready = false
        try check(ws.historyImport == nil && ws.library.sessions.filter { $0.imported?.key == row.id }.map(\.id) == [sid],
                  "A repeated import after restart must reuse its snapshot")
        let rows = try ImportedTranscript.read(root: Identity.root, sid: sid, origin: origin)
        try check(rows.count == 258 && origin.partial, "Model context compaction must leave all local rows readable")
        for (index, term) in legacyMarkers {
            let offsets = rows.indices.filter { rows[$0].text.contains(term) }
            try check(offsets == [index] && rows[index].text.components(separatedBy: term).count == 2,
                      "Expected one occurrence of \(term) in imported row \(index)")
            ws.library.selected = nil
            let revision = ws.searchRevision
            guard let hits = await ws.searchInBackground(term), hits.map(\.id) == [sid] else {
                throw Failure(message: "Missing or duplicate imported search result for \(term)")
            }
            var search = SidebarSearch()
            search.loaded = (term, revision, hits)
            try check(search.submit(term, in: ws) == sid, "Return selects the matching legacy conversation")
            ws.select(sid)
            try await submitLegacyFind(term, expected: .imported(index), in: ws)
            try check(ws.transcriptOpening(initialized: false, importedCount: nil) == .waiting &&
                      ws.transcriptOpening(initialized: false, importedCount: rows.count) == .reveal(.imported(index)),
                      "Jump to the matching imported row for \(term)")
        }
        ws.revealTurnID = nil
        let file = Identity.root.appendingPathComponent("Imported").appendingPathComponent(sid + ".json")
        let saved = try Data(contentsOf: file)
        try Data("{}".utf8).write(to: file, options: .atomic)
        try await submitLegacyFind("卷首A17", expected: nil, in: ws)
        try saved.write(to: file, options: .atomic)
        try await submitLegacyFind("卷首A17", expected: .imported(0), in: ws)
        try check(ws.revealImported?.first?.text == rows.first?.text, "Restored search must supply the recovered rows")
        ws.revealTurnID = nil
        try check(ws.revealImported == nil, "A finished reveal must release the snapshot")
        let misses = await ws.searchInBackground("卷外D80")
        try check(misses?.isEmpty == true, "Do not reuse a stale match for an absent term")
    }

    // Mount only the find sheet so the real transcript cannot consume the jump before we inspect it.
    static func submitLegacyFind(_ term: String, expected: TranscriptID?, in ws: Workspace) async throws {
        let frame = NSRect(x: 15, y: 15, width: 610, height: 466)
        let panel = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ConversationFind().environmentObject(ws))
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0.02
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        func input(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.delegate is FileSearchField.Coordinator { return field }
            for child in view.subviews {
                if let field = input(in: child) { return field }
            }
            return nil
        }
        for _ in 0..<50 {
            host.layoutSubtreeIfNeeded()
            if input(in: host) != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let field = input(in: host), let delegate = field.delegate as? FileSearchField.Coordinator else {
            throw Failure(message: "Mount the conversation search field")
        }
        field.stringValue = term
        delegate.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        delegate.control.enter()
        for _ in 0..<100 {
            if expected == nil {
                if element("find.importUnavailable") != nil && ws.transcriptRevealTarget == nil { return }
            } else if ws.transcriptRevealTarget == expected {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(message: "Wrong target for imported text \(term): \(String(describing: ws.transcriptRevealTarget))")
    }
}

private extension TranscriptTests {
    static func checkMemberProgress(_ ws: Workspace) throws {
        var turn = sample(61, sid: Identity.new(), running: true)
        let first = Step(id: "job1", kind: "subagent", body: "", name: "", state: "ok", detail: "已回复",
                         memberID: "a", provider: "codex")
        var second = Step(id: "job2", kind: "subagent", body: "", name: "", state: "busy", detail: "",
                          memberID: "b", crewStatus: "等待重连", provider: "codex")
        let reviewer = Step(id: "job3", kind: "subagent", body: "", name: "", state: "busy", detail: "",
                            memberID: "c", crewStatus: "waiting", dependencies: ["a", "b"], provider: "deepseek")
        turn.blocks = [first, second, reviewer]
        try check(turn.memberWaitNote(for: reviewer) == "尚未就绪 · ChatGPT 2（等待重连）",
                  "Skip the replied peer, keep the second member's display name and offline status")
        turn.blocks[1].state = "ok"
        try check(turn.memberWaitNote(for: reviewer) == "前置成员均已回复，等待派发", "No false blocker")
        turn.blocks.remove(at: 1)
        try check(turn.memberWaitNote(for: reviewer)?.contains("状态不明") == true, "Missing input is not ready")
        turn.phase = "error"
        try check(turn.memberWaitNote(for: reviewer) == nil, "Finished cards do not promise dispatch")

        func view(_ item: Step, expanded: Bool) -> MemberProgress {
            MemberProgress(ws: ws, item: item, expanded: expanded, turnDone: false)
        }
        second.updates = [
            Step(id: "first", kind: "text", body: "初步", name: "", state: "ok", detail: ""),
            Step(id: "last", kind: "text", body: "é", name: "", state: "busy", detail: ""),
        ]
        var revised = second
        revised.updates![0].body = "已改"
        try check(view(revised, expanded: false) == view(second, expanded: false) &&
                  view(revised, expanded: true) != view(second, expanded: true), "Only the open card sees an earlier edit")
        revised.updates![1].body = "e\u{301}"
        try check(view(revised, expanded: false) != view(second, expanded: false), "Copy keeps exact source bytes")
        let stamp: TimeInterval = 1_750_000_000
        let schedule = MemberAgeSchedule(stamp: stamp)
        let times = schedule.entries(from: Date(timeIntervalSince1970: stamp), mode: .normal)
            .prefix(72).map { $0.timeIntervalSince1970 - stamp }
        try check(times.count == 72 && times[0] == 0 && times[1] == 10 && times[11] == 60 &&
                  times[12] == 120 && times[70] == 3600 && times[71] == 7200, "Follow the displayed unit")
    }
}

private extension TranscriptTests {
    // One library, two projects and one job from the earlier reply to the on-disk undo.
    // Replay engine events and skip phone polls instead of opening a real provider or relay.
    static func checkReopenToUndo(_ ws: Workspace) async throws {
        typealias Row = [String: Any]
        let fm = FileManager.default
        let root = Identity.root.appendingPathComponent("旧会话接续")
        let project = root.appendingPathComponent("甲 项目")
        let other = root.appendingPathComponent("乙 项目")
        let target = project.appendingPathComponent("说明.txt")
        let original = Data("修改前\n".utf8)
        for folder in [project, other] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try original.write(to: target)
        ws.newConversation(ws.register(other.path), force: true)
        guard let second = ws.current?.id else { throw Failure(message: "Missing second project") }
        let sid = Identity.new(), device = Identity.new()
        let marker = "旧记录 Needle-四月"
        let code = "print(\"\(marker)\")"
        let archived = root.appendingPathComponent("旧记录.json")
        var first = sample(0, sid: sid, running: false)
        first.project = project.path
        first.blocks[0].body = code
        try JSONEncoder().encode(first).write(to: archived)
        first = try JSONDecoder().decode(Turn.self, from: Data(contentsOf: archived))
        func replay(_ t: Turn) { ws.receive(Event(kind: "turn", turn: t)) }
        var live = sample(1, sid: sid, running: true)
        live.project = project.path
        live.mode = .edit
        live.teamwork = "members"
        live.blocks = (1...5).map { n in
            Step(id: Identity.new(), kind: "subagent", body: "检查第 \(n) 项", name: "成员 \(n)",
                 state: "busy", detail: "", provider: "codex")
        }
        replay(live)
        replay(first)
        replay(first)
        let matches = await ws.searchInBackground(marker)
        guard let matches, matches.map(\.id) == [sid], let selected = matches.first else {
            throw Failure(message: "Find only the old conversation during team output")
        }
        ws.select(selected.id)
        let hits = RoundMatch.find(marker, turns: ws.history, pending: ws.outbox)
        // Advance all five members between the search snapshot and opening the result.
        for i in live.blocks.indices {
            live.blocks[i].updates = [
                Step(id: Identity.new(), kind: "text", body: "检查中 \(i + 1)", name: "", state: "busy", detail: "")
            ]
            replay(live)
        }
        let position = TranscriptPosition(id: .step(first.id, first.blocks[0].id), top: -18)
        guard hits.count == 1, let hit = hits.first, hit.ordinal == 1,
              hit.reveal(in: ws), ws.transcriptRevealTarget == position.id,
              hit.textToCopy(turns: ws.history, pending: ws.outbox) == code
        else { throw Failure(message: "Find and copy the first complete reply exactly once") }
        ws.revealTurnID = nil
        ws.transcriptReading[sid] = position
        let draft = Draft(text: "留给甲", attachments: [Attachment(kind: "file", name: "旧记录.json", path: archived.path)])
        ws.draft = draft
        func phone(_ suffix: String = "") async throws -> Row {
            try await ws.mobile(method: "GET", path: "/session?id=\(sid)&details=1" + suffix, body: [:], device: device)
        }
        ws.phone.hasReplayedHistory = true
        let initial = try await phone()
        guard var cached = initial["turns"] as? [Row], cached.count == 2,
              let tag = initial["turnsTag"] as? String, let prefix = initial["prefixTag"] as? String
        else { throw Failure(message: "Missing phone history or checkpoint") }
        let checkpoint = "&knownTurns=\(tag)&knownPrefix=\(prefix)"
        ws.select(second)
        ws.setText("乙的中文草稿", for: second)
        for i in live.blocks.indices {
            live.blocks[i].detail = "已检查 \(i + 1)"
            live.blocks[i].state = "ok"
            replay(live)
        }
        let delta = try await phone(checkpoint)
        guard let last = delta["lastTurn"] as? Row, last["id"] as? String == live.id,
              delta["turnCount"] as? Int == cached.count, let steps = last["steps"] as? [Row]
        else { throw Failure(message: "One tail update must recover all missed member frames") }
        try check(steps.compactMap { $0["detail"] as? String } == live.blocks.map(\.detail),
                  "Every member reply survives reconnect in order")
        cached[cached.count - 1] = last
        let fresh = try await phone()
        let rebuilt = try JSONSerialization.data(withJSONObject: cached, options: .sortedKeys)
        let full = try JSONSerialization.data(withJSONObject: fresh["turns"] as? [Row] ?? [], options: .sortedKeys)
        try check(rebuilt == full, "Recovered phone transcript matches a fresh connection")
        first.blocks[0].body = "// 补回旧记录\n" + code
        replay(first)
        let repaired = try await phone(checkpoint)
        let rows = repaired["turns"] as? [Row]
        try check(rows?.compactMap { $0["id"] as? String } == [first.id, live.id]
                  && rows?.first?["answer"] as? String == first.answer, "Stale prefix forces complete ordered history")
        try check(ws.current?.id == second && ws.draft.text == "乙的中文草稿", "Phone reconnect preserves desktop focus")
        ws.returnToPreviousTab()
        try check(ws.current?.id == sid && ws.draft == draft
                  && ws.transcriptOpening(initialized: false, importedCount: nil) == .restore(position)
                  && hit.textToCopy(turns: ws.history, pending: ws.outbox) == first.blocks[0].body,
                  "Restore original anchor, attachment, draft and current copy source")

        live.phase = "done"
        live.ended = live.started + 20
        let stage = root.appendingPathComponent(live.id)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        try JSONEncoder().encode(live).write(to: stage.appendingPathComponent("turn.json"))
        let preview = try localWorkflow(stage, "preview")
        replay(preview)
        let before = try Data(contentsOf: target)
        try check(preview.canApply && !preview.canUndo && before == original,
                  "Preview does not change the project")
        let note = project.appendingPathComponent("旁注.txt")
        let independent = Data("用户另写的内容\n".utf8)
        try independent.write(to: note)
        for operation in ["apply", "undo"] {
            // The bridge is deliberately unopened. Route the actual queued operation to a local workflow.
            ws.ready = true
            let action = ["id": live.id, "action": operation]
            _ = try await ws.mobile(method: "POST", path: "/action", body: action, device: device)
            do {
                _ = try await ws.mobile(method: "POST", path: "/action", body: action, device: device)
                throw Failure(message: "Duplicate action accepted while the first is pending")
            } catch is DispatchFailure {}
            ws.ready = false
            guard let pending = ws.localOps[live.id], pending == operation else {
                throw Failure(message: "Phone action targeted the wrong job")
            }
            let result = try localWorkflow(stage, pending)
            replay(result)
            ws.receive(Event(kind: "local", action: "", jid: live.id))
            let applied = operation == "apply"
            let response = try await phone()
            let tail = (response["turns"] as? [Row])?.last
            try check(result.merge == (applied ? "applied" : "reverted")
                      && result.written == (applied ? ["说明.txt"] : [])
                      && ws.history == [first, result] && ws.draft == draft
                      && tail?["id"] as? String == live.id && tail?["canUndo"] as? Bool == applied
                      && tail?["canApply"] as? Bool == !applied, "Mac and phone agree after \(operation)")
            let actual = try Data(contentsOf: target)
            let preserved = try Data(contentsOf: note)
            try check(actual == (applied ? Data("已修改\n".utf8) : original) && preserved == independent,
                      "Verify project bytes and independent local edits after \(operation)")
        }
    }

    // Re-open the same job journal for each operation so undo cannot rely on in-memory test state.
    static func localWorkflow(_ stage: URL, _ operation: String) throws -> Turn {
        let fm = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        let python = environment["LINY_PYTHON"] ?? [
            "/opt/homebrew/opt/python@3.14/bin/python3.14", ".build/pack-env/bin/python"
        ].first(where: { fm.isExecutableFile(atPath: $0) }) ?? "python3.14"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.environment = ["HOME": stage.path, "PATH": environment["PATH"] ?? "/usr/bin:/bin"]
        process.arguments = [python, "-IB", "-c", #"""
        import json, sys, shutil
        from pathlib import Path
        sys.path.insert(0, str(Path("Backend").resolve()))
        import changes, workflow
        stage, op = Path(sys.argv[1]), sys.argv[2]
        record = stage / "turn.json"
        turn = json.loads(record.read_bytes())
        def save():
            record.write_text(json.dumps(turn), encoding="utf-8")
        if op == "preview":
            turn["branch"] = changes.capture(Path(turn["project"]), stage / "base")["branch"]
            shutil.copytree(stage / "base", stage / "result")
            (stage / "result" / "说明.txt").write_text("已修改\n", encoding="utf-8")
            turn.update(files=changes.summary(stage), merge="preview")
            changes.compact(stage)
            save()
        else:
            assert op in ("apply", "undo")
            workflow.apply_changes(stage, turn, save, undo=op == "undo")
        """#, stage.path, operation]
        try process.run()
        process.waitUntilExit()
        try check(process.terminationStatus == 0, "Offline workflow failed at \(operation)")
        return try JSONDecoder().decode(Turn.self, from: Data(contentsOf: stage.appendingPathComponent("turn.json")))
    }
}

private extension TranscriptTests {
    private static func checkWideSelection(
        _ ws: Workspace, window: NSWindow, host: NSHostingView<MountedTranscript>,
        settle: @MainActor (Int) async throws -> Void, views: @MainActor (NSView) -> [NSView]
    ) async throws {
        let sid = Identity.new(), other = Identity.new()
        let term = "唯一命中A008"
        let line = "甲乙丙丁0123456789👩‍💻\n"
        let code = String(repeating: line, count: 96)
            + String(repeating: "0123456789", count: 32) + term + "\n"
            + String(repeating: line, count: 64)
        var turn = sample(0, sid: sid, running: false)
        turn.blocks = [Step(id: "code", kind: "text", body: "~~~swift\n" + code + "~~~",
                            name: "", state: "done", detail: "")]
        var tail = sample(1, sid: sid, running: true)
        for item in [turn, tail, sample(3, sid: other, running: false)] {
            ws.receive(Event(kind: "turn", turn: item))
        }
        ws.select(sid)
        try await settle(550)
        let hits = RoundMatch.find(term, turns: ws.history, pending: [])
        try check(hits.count == 1 && hits[0].reveal(in: ws), "Search for a deep and wide code token")
        try await settle(650)
        let range = (code as NSString).range(of: term)
        func painted(_ stage: String) throws -> NSTextView {
            // Do not call matchFrame, scrollRangeToVisible, or makeFirstResponder here.
            // They could bring a hidden selection back on screen during verification.
            guard let view = views(host).compactMap({ $0 as? NSTextView }).first(where: {
                $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.string.contains(term)
                    && !$0.visibleRect.isEmpty
            }), let lm = view.layoutManager, let container = view.textContainer else {
                throw Failure(message: "\(stage) lost the mounted code view")
            }
            let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let origin = view.textContainerOrigin
            let rect = lm.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: origin.x, dy: origin.y)
            try check(glyphs.length > 0 && view.visibleRect.contains(NSPoint(x: rect.midX, y: rect.midY)),
                      "\(stage) token \(rect) outside visible code \(view.visibleRect)")
            return view
        }
        do {
            let view = try painted("Initial jump")
            try check(window.makeFirstResponder(view), "Cannot focus the code")
            view.setSelectedRange(range)
        }
        ws.select(other)
        try await settle(350)
        tail.blocks[tail.blocks.count - 1].body += "后台追加"
        ws.receive(Event(kind: "turn", turn: tail))
        ws.select(sid)
        try await settle(650)
        let restored = try painted("After tab switch")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try check(restored.writeSelection(to: board, types: restored.writablePasteboardTypes)
                  && board.string(forType: .string)?.utf8.elementsEqual(term.utf8) == true,
                  "Selection bytes did not survive the switch")
    }
}

private extension TranscriptTests {
    static func checkLongPlainMatches(
        _ ws: Workspace, window: NSWindow, settle: @MainActor (Int) async throws -> Void,
        views: @MainActor (NSView) -> [NSView], scroll: @MainActor () -> NSScrollView?
    ) async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var issues = [String]()
        for term in ["提问甲零五", "引导乙零五", "导入丙零五", "窄窗丁零五"] {
            // Both ends are multiple screens away. Landing on the row's first line
            // or following the latest reply cannot expose this unique match.
            var original = "# 保留标题\n**原样** 与 `inline`\n~~~swift\n\tprint(\"🌿\")\n~~~\n"
                + String(repeating: "- 原文 e\u{301} 🙂 和 [链接](#片段)\n", count: 96)
                + "这里是 \(term) 的正文。\n"
                + String(repeating: "> 末尾仍是纯文字，不能删掉标记。\n", count: 60) + "结束。"
            let sid = Identity.new()
            var turn = sample(61, sid: sid, running: false)
            let expected: TranscriptID
            var imported = [ImportedMessage]()
            if term == "窄窗丁零五" {
                // At 1,024 characters there is no folding. Wrapping in this pane
                // can still push the last line below the visible region.
                original = Array(repeating: String(repeating: "汉", count: 59), count: 17)
                    .joined(separator: "\n") + term
            }
            if term == "提问甲零五" || term == "窄窗丁零五" {
                turn.prompt = original
                expected = .turn(turn.id)
            } else if term == "引导乙零五" {
                let guide = Step(id: Identity.new(), kind: "steer", body: original, name: "", state: "sent", detail: "")
                turn.blocks.insert(guide, at: 1)
                expected = .step(turn.id, guide.id)
            } else {
                expected = .imported(1)
            }
            ws.receive(Event(kind: "turn", turn: turn))
            if case .imported = expected {
                guard let i = ws.library.sessions.firstIndex(where: { $0.id == sid }) else {
                    throw Failure(message: "Missing conversation for the imported prompt")
                }
                let messages = [["role": "assistant", "text": "历史开头"], ["role": "user", "text": original],
                                ["role": "assistant", "text": "历史结尾"]]
                let origin = HistoryOrigin(source: "codex", native: Identity.new(), count: messages.count,
                                           partial: false, hasAssistant: true)
                let snapshot: [String: Any] = ["source": origin.source, "native": origin.native, "messages": messages]
                let folder = Identity.root.appendingPathComponent("Imported")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: snapshot).write(to: folder.appendingPathComponent(sid + ".json"))
                ws.library.sessions[i].imported = origin
                imported = try ImportedTranscript.read(root: Identity.root, sid: sid, origin: origin)
            }
            ws.select(sid)
            try check(ws.current?.id == sid, "Open the selected conversation for \(term)")
            let hits = RoundMatch.find(
                term, turns: ws.history, pending: ws.outbox, scope: .all, cancelled: { false },
                imported: { imported.isEmpty ? nil : (sid, imported) }, preview: { _ in })
            guard hits.count == 1, let hit = hits.first,
                hit.textToCopy(turns: ws.history, pending: ws.outbox, imported: imported)?.utf8
                    .elementsEqual(original.utf8) == true,
                hit.reveal(in: ws, term: term), ws.transcriptRevealTarget == expected
            else { throw Failure(message: "Wrong row or incomplete search copy for \(term)") }

            for _ in 0..<36 where ws.revealTurnID != nil { try await settle(30) }
            try await settle(100)
            guard ws.revealTurnID == nil, let clip = scroll()?.contentView,
                let view = views(clip).compactMap({ $0 as? NSTextView }).first(where: {
                    $0.window === window && !$0.isHiddenOrHasHiddenAncestor && $0.string.utf8.elementsEqual(original.utf8)
                }), let layout = view.layoutManager, let container = view.textContainer
            else {
                issues.append("\(term) did not mount the complete literal text or finish navigation")
                continue
            }
            // Measure before selecting or focusing. AppKit can scroll a new
            // selection into view, hiding a jump that only reached the row.
            let range = (original as NSString).range(of: term)
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let origin = view.textContainerOrigin
            let box = layout.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y)
            let rect = view.convert(box, to: clip)
            if glyphs.length == 0 || box.isEmpty || !view.visibleRect.contains(box) || !clip.bounds.contains(rect)
                || !window.frame.contains(window.convertToScreen(view.convert(box, to: nil)))
            {
                issues.append("\(term) glyphs \(rect) not visible in \(clip.bounds)")
            }
            guard view.isSelectable, window.makeFirstResponder(view) else {
                issues.append("\(term) cannot take a text selection")
                continue
            }
            for selection in [range, NSRange(location: 0, length: original.utf16.count)] {
                board.clearContents()
                view.setSelectedRange(selection)
                let expectedCopy = (original as NSString).substring(with: selection)
                if view.selectedRange() != selection || !view.writeSelection(to: board, types: [.string])
                    || board.string(forType: .string)?.utf8.elementsEqual(expectedCopy.utf8) != true
                {
                    issues.append("\(term) copied different bytes at \(selection)")
                }
            }
        }
        try check(issues.isEmpty, issues.joined(separator: " / "))
    }
}

private extension TranscriptTests {
    private struct MountedPane: View {
        @ObservedObject var workspace: Workspace
        var body: some View {
            ConversationPane().environmentObject(workspace).conversationFindPanel(workspace)
        }
    }

    // A command issued after tab switching is routed to the actual first responder.
    // Use a private board so these window tests never touch anyone's clipboard.
    private static func checkPaneCopy(_ ws: Workspace) async throws {
        let sid = Identity.new(), other = Identity.new()
        let proof = "let proof = \"可复制🙂e\u{301}\""
        var main = sample(840, sid: sid, running: false)
        main.blocks = [Step(id: "only", kind: "text", body: "~~~swift\n" + proof + "\n~~~", name: "", state: "done", detail: "")]
        ws.receive(Event(kind: "turn", turn: main))
        ws.receive(Event(kind: "turn", turn: sample(841, sid: other, running: false)))
        ws.select(sid)
        ws.draft.text = "中文草稿"
        let frame = NSRect(x: 13, y: 15, width: 572, height: 635)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: MountedPane(workspace: ws))
        window.ignoresMouseEvents = true
        window.alphaValue = 0.02
        window.hasShadow = false
        window.contentView = host
        window.orderBack(nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); window.orderOut(nil); window.contentView = nil }
        func settle(_ ms: Int = 400) async throws {
            try await Task.sleep(for: .milliseconds(ms))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
        func copy(_ view: NSTextView) -> String? {
            let copy = NSMenuItem(title: "复制", action: #selector(NSTextView.copy(_:)), keyEquivalent: "c")
            board.clearContents()
            // AppKit's editable text views advertise NSStringPboardType. Let each
            // responder choose its native spelling of the string pasteboard type.
            let source = (view as? PromptTextView)?.copyTarget ?? view
            guard window.firstResponder === view, view.validateMenuItem(copy),
                source.writeSelection(to: board, types: source.writablePasteboardTypes) else { return nil }
            return board.string(forType: .string)
        }
        try await settle(550)
        do {
            guard let view = views(host).compactMap({ $0 as? NSTextView }).first(where: {
                $0.string.utf8.elementsEqual(proof.utf8) && !$0.visibleRect.isEmpty && !$0.isHiddenOrHasHiddenAncestor
            }), window.makeFirstResponder(view) else { throw Failure(message: "Cannot select code in ConversationPane") }
            // A full selection would hide a stale highlight after Escape.
            let partial = "可复制🙂e\u{301}"
            let pick = (proof as NSString).range(of: partial)
            view.setSelectedRange(pick)
            try check(copy(view)?.utf8.elementsEqual(partial.utf8) == true, "Body selection before opening Find")
            ws.findOpen = true
            try await settle(250)
            guard let field = views(host).compactMap({ $0 as? NSTextField }).first(where: {
                $0.delegate is FileSearchField.Coordinator && !$0.visibleRect.isEmpty
            }), let editor = field.currentEditor() as? NSTextView,
                let coordinator = field.delegate as? FileSearchField.Coordinator
            else { throw Failure(message: "Find did not acquire its editor in the narrow pane") }
            try check(coordinator.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))),
                      "Escape should close Find")
            try await settle(250)
            try check(!ws.findOpen && copy(view)?.utf8.elementsEqual(partial.utf8) == true,
                      "Escape did not restore the selected code and responder")
            view.selectAll(nil)
            try check(view.selectedRange() == NSRange(location: 0, length: proof.utf16.count)
                      && copy(view)?.utf8.elementsEqual(proof.utf8) == true,
                      "Select All must supersede the saved partial selection after Escape")
        }
        ws.findOpen = true
        try await settle(220)
        ws.select(other)
        try await settle()
        try check(!ws.findOpen && window.firstResponder is PromptTextView,
                  "Switching tabs must dismiss the old Find field and focus the new draft")
        ws.draft.text = "另一份草稿"
        try await settle(180)
        if let editor = window.firstResponder as? PromptTextView {
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            try check(copy(editor) != proof, "Copy must stay in the selected conversation")
        }
        ws.select(sid)
        try await settle(550)
        guard let editor = window.firstResponder as? PromptTextView,
            editor.string == "中文草稿", ws.draft.text == editor.string
        else { throw Failure(message: "Tab switch must restore the active draft editor") }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        try check(copy(editor)?.utf8.elementsEqual(proof.utf8) == true, "Copy command missed restored body selection")
        editor.setSelectedRange(NSRange(location: 0, length: 2))
        try check(copy(editor) == "中文", "An active draft selection must take priority")

        // Use an isolated project and the real composer. A slash completion changes
        // the current draft with an undoable editor operation and never submits it.
        let directory = Identity.root.appendingPathComponent(".liny/prompts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("review.md")
        try "---\ndescription: 检查指定范围的改动\nargument-hint: [范围]\n---\n请检查 $1 的改动。"
            .write(to: file, atomically: true, encoding: .utf8)
        try "核对 $1 的测试。".write(to: directory.appendingPathComponent("review-tests.md"),
                                        atomically: true, encoding: .utf8)
        let command = "/review \"文件 A\""
        let before = ws.library.pending
        func press(_ code: UInt16, _ key: String) {
            editor.keyDown(with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
        }
        ws.draft.text = command
        try await settle(350)
        try check(window.firstResponder === editor && editor.string == command, "Menu did not preserve focus")
        if let folder = ProcessInfo.processInfo.environment["LINY_TEST_SCREENSHOTS"],
           let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("mac-prompts.png"))
        }
        press(125, "\u{f701}")
        press(48, "\t")
        try await settle(300)
        try check(ws.draft.text == "核对 文件 A 的测试。" && editor.string == ws.draft.text,
                  "Arrow and Tab must fill the selected template")
        editor.undoManager?.undo()
        try await settle(300)
        try check(editor.string == command && ws.draft.text == command, "Undo restores the original slash command")
        try "新版 $1".write(to: file, atomically: true, encoding: .utf8)
        press(48, "\t")
        try await settle(300)
        try check(ws.draft.text == "新版 文件 A" && editor.string == ws.draft.text,
                  "Filling must read the current template (\(editor.selectedRange()), \(editor.string.debugDescription))")
        ws.draft.text = command
        try await settle(300)
        try FileManager.default.removeItem(at: file)
        press(48, "\t")
        try await settle(220)
        try check(editor.string == command && ws.draft.text == command && ws.library.pending == before,
                  "Missing template must leave draft intact and never send")
        ws.draft.text = "/review-tests 本轮"
        try await settle(160)
        press(48, "\t")
        ws.select(other)
        try await settle(250)
        try check(ws.draft.text == "另一份草稿" && ws.conversation(sid)?.draft.text == "/review-tests 本轮",
                  "Switching tabs must discard a pending completion")
    }
}

private extension TranscriptTests {
    // A newly delivered turn can move the previous tail across lazy stacks
    // without changing its ID, ordinal, text or the reader's navigation intent.
    static func checkFormerTail(
        _ ws: Workspace, window: NSWindow, host: NSView,
        settle: @MainActor (Int) async throws -> Void, views: @MainActor (NSView) -> [NSView],
        element: @MainActor (String, Int) -> AXUIElement?
    ) async throws {
        var issues = [String]()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func publish(_ item: Turn) { ws.receive(Event(kind: "turn", turn: item)) }
        func selectedBytes(_ view: NSTextView, _ term: String) -> Bool {
            board.clearContents()
            return view.writeSelection(to: board, types: view.writablePasteboardTypes)
                && board.string(forType: .string)?.utf8.elementsEqual(term.utf8) == true
        }
        for count in [0, 9] {
            let sid = Identity.new()
            for i in 0..<count { publish(sample(i, sid: sid, running: false)) }
            let term = "原末轮\(count)🙂选区"
            let lines = String(repeating: "旧答复开头，这些文字会折行。", count: 190)
            var previous = sample(count, sid: sid, running: false)
            previous.blocks = [Step(id: "old", kind: "text", body: lines + term + lines,
                                    name: "", state: "done", detail: "")]
            publish(previous)
            ws.select(sid)
            try await settle(450)
            let hits = RoundMatch.find(term, turns: ws.history, pending: [])
            try check(hits.count == 1 && hits[0].reveal(in: ws), "Jump into the last long reply")
            try await settle(500)
            // Look up the current view each time. A detached old text storage
            // could still report the original selection even after it disappears.
            func mounted() -> (view: NSTextView, range: NSRange, offset: CGFloat)? {
                for case let view as NSTextView in views(host) where view.window === window
                    && !view.isHiddenOrHasHiddenAncestor && view.string.contains(term)
                {
                    guard let layout = view.layoutManager, let container = view.textContainer else { continue }
                    let range = (view.string as NSString).range(of: term)
                    let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                    let origin = view.textContainerOrigin
                    let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                        .offsetBy(dx: origin.x, dy: origin.y)
                    guard !rect.isEmpty, view.visibleRect.contains(rect) else { continue }
                    return (view, range, window.frame.maxY - window.convertToScreen(view.convert(rect, to: nil)).maxY)
                }
                return nil
            }
            let before: CGFloat
            do {
                guard let point = mounted(), window.makeFirstResponder(point.view) else {
                    issues.append("\(term) was not initially visible")
                    continue
                }
                point.view.setSelectedRange(point.range)
                try check(selectedBytes(point.view, term), "Select the original reply before appending")
                before = point.offset
            }
            let next = sample(count + 1, sid: sid, running: true)
            let scroll = ws.scrollID
            publish(next)
            try await settle(500)
            try check(ws.history.count == count + 2 && ws.history[count] == previous
                      && ws.history.last == next && ws.scrollID == scroll, "Append one turn without sending or jumping")
            guard let point = mounted() else {
                issues.append("\(term) was scrolled offscreen by the new turn")
                continue
            }
            if abs(point.offset - before) >= 3 { issues.append("\(term) moved from \(before) to \(point.offset)") }
            if !selectedBytes(point.view, term) { issues.append("\(term) lost its copyable selection") }
        }

        // Keep the old turn running. Completed turns intentionally remove
        // command rows, while a queued successor should leave them untouched.
        let sid = Identity.new()
        let originalTools = ws.library.showTools
        ws.library.showTools = true
        defer { ws.library.showTools = originalTools }
        var live = sample(10, sid: sid, running: true)
        live.prompt = "请保留收起状态" + String(repeating: "iii ", count: 260)
        let read = Step(id: "read", kind: "tool", body: "尾轮合成说明.txt", name: "Read",
                        state: "ok", detail: "尾轮合成输出未丢失")
        let command = Step(id: "shell", kind: "tool", body: "printf synthetic-tail", name: "Bash",
                           state: "busy", detail: "")
        live.blocks = [read, command]
        publish(live)
        ws.select(sid)
        try await settle(500)
        func press(_ name: String) async throws {
            guard let button = element(name, 1), AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
            else { throw Failure(message: "Cannot press \(name) before append. \(issues)") }
            try await settle(240)
        }
        try await press("收起长消息")
        try await press("turn.commands." + live.id)
        try await press(read.body)
        func missingStates() -> [String] {
            var missing = [String]()
            if element("展开完整消息", 1) == nil { missing.append("folded prompt") }
            if element(command.body, 1) == nil { missing.append("expanded commands") }
            if element(read.detail, 1) == nil { missing.append("open tool output") }
            return missing
        }
        let initial = missingStates()
        try check(initial.isEmpty, "Missing before append: \(initial). \(issues)")
        var queued = sample(11, sid: sid, running: true)
        queued.phase = "queued"
        queued.blocks = []
        publish(queued)
        try await settle(500)
        try check(ws.history == [live, queued], "Keep the running turn unchanged while queueing")
        issues += missingStates().map { "Queued successor lost \($0)" }
        try check(issues.isEmpty, issues.joined(separator: " / "))
    }
}

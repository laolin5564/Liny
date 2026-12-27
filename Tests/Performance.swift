import AppKit
import Darwin
import Foundation

// Local model/index timings. The window benchmark covers rendering and selection.
@main @MainActor
enum Performance {
    static var total = 0
    static let sessions = 1_000, rounds = 10, samples = 20
    static let longID = "s-998", other = "s-999"
    static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    static func report(_ label: String, _ times: [UInt64]) {
        let sorted = times.sorted()
        let n = sorted.count
        let median = (Double(sorted[(n - 1) / 2]) + Double(sorted[n / 2])) / 2_000
        var line = "\(label) median_us=\(String(format: "%.3f", median))"
        if n >= 20 {
            let p95 = Double(sorted[(n * 95 + 99) / 100 - 1]) / 1_000
            line += " p95_us=\(String(format: "%.3f", p95))"
        }
        print("\(line) samples=\(n)")
        // Preserve the original order, including the first call in this process.
        print("raw_ns", label, times.map { String($0) }.joined(separator: ","))
        fflush(stdout)
    }

    @inline(never) static func measure<Value>(
        _ label: String, count: Int, _ operation: (Int) -> Value, check: (Int, Value) -> Int
    ) {
        var times: [UInt64] = []
        times.reserveCapacity(count)
        for i in 0..<count {
            let start = now
            let value = operation(i)
            times.append(now - start)
            total &+= check(i, value)
        }
        report(label, times)
    }

    static func measure(_ label: String, count: Int, _ operation: (Int) -> Int) {
        measure(label, count: count, operation, check: { _, value in value })
    }

    static func turn(_ i: Int, _ sid: String, _ phase: String) -> Turn {
        Turn(jid: "j-\(i)", sid: sid, project: "/example", prompt: "实现预览与测试 \(i)", model: "example",
             effort: "", mode: .ask, auto: false, attachments: [], started: Double(i), accepted: 1, ended: 2,
             phase: phase, error: "", blocks: [], liveModel: "", native: "", files: [], conflicts: [], written: [],
             merge: "none", mergeError: "", branch: "", fileCount: 0, byteCount: 0, inputTokens: 0, outputTokens: 0,
             cachedTokens: 0, writeTokens: 0, duration: 0, steps: 0)
    }

    static func replay(_ initial: Library) -> Workspace {
        let expected = initial.sessions.sorted { $0.updated > $1.updated }.map(\.id)
        var times: [UInt64] = []
        var result: Workspace?
        for pass in 0..<samples {
            // Release the previous library lease before constructing the next workspace.
            weak var previous: Workspace?
            autoreleasepool {
                let w = Workspace()
                previous = w
                w.library = initial
                let start = now
                for i in 0..<(sessions * rounds) {
                    let t = turn(i, "s-\(i % sessions)", i == sessions * rounds - 1 ? "run" : "done")
                    w.receive(Event(kind: "turn", turn: t))
                }
                times.append(now - start)
                precondition(w.turns.count == sessions && w.active.map(\.id) == ["j-9999"])
                precondition(w.openTabs.map(\.id) == initial.tabOrder && w.listedConversations.map(\.id) == expected)
                for s in 0..<sessions {
                    let rows = w.turns["s-\(s)"]!
                    precondition(rows.count == rounds)
                    for (r, row) in rows.enumerated() {
                        let id = r * sessions + s
                        precondition(row.id == "j-\(id)" && row.sid == "s-\(s)" && row.prompt == "实现预览与测试 \(id)")
                    }
                }
                total &+= w.turns.count
                if pass == samples - 1 { result = w }
            }
            precondition(previous == nil || result != nil, "A replay retained the workspace and its library lease")
        }
        report("replay_10000_turns", times)
        return result!
    }

    // A cold term has never been issued to this workspace. Time the identical
    // repeat immediately, with no intervening mutation. Neither is an app launch.
    static func queries(_ label: String, _ w: Workspace, terms: [String], expected: [String], tail: inout Turn) {
        var cold: [UInt64] = [], warm: [UInt64] = []
        for term in terms {
            tail.blocks[0].body.append("续")
            w.receive(Event(kind: "turn", turn: tail))
            let start = now
            let first = w.matches(term)
            let end = now
            let repeated = w.matches(term)
            let done = now
            cold.append(end - start)
            warm.append(done - end)
            precondition(first.map(\.id) == expected && repeated == first)
            total &+= first.count + repeated.count
        }
        report("\(label)_cold", cold)
        report("\(label)_warm", warm)
    }

    #if LINY_BENCH_ROUND_FIND
    // Compare measured capacities at fixed time budgets without extrapolating.
    // Every slice includes the live tail. Array construction and the new token
    // precede timing, and the identical query is repeated without a mutation.
    static func misses(_ w: Workspace, tail: inout Turn) {
        for size in [32, 64, 128, 256, 512, 1024, 2048, 5000] {
            var durations: [[UInt64]] = [[], []]
            for i in 0..<samples {
                tail.blocks[0].body.append("续")
                w.receive(Event(kind: "turn", turn: tail))
                let slice = Array(w.history.suffix(size))
                let term = "没有记录-Atlas-\(size)-\(i)-配对"
                precondition(slice.count == size && slice.last == tail)
                for pass in 0...1 {
                    var presented = false
                    let start = now
                    let matches = RoundMatch.find(
                        term, turns: slice, pending: [], scope: .all, cancelled: { false },
                        preview: { _ in presented = true })
                    durations[pass].append(now - start)
                    precondition(matches.isEmpty && !presented)
                    total &+= slice.count
                }
            }
            report("round_no_hit_\(size)_cold", durations[0])
            report("round_no_hit_\(size)_repeat", durations[1])
        }
    }

    // Capture first preview and completion in the same production scan.
    // Resolve the actual jump and full copy after the scan, outside the timer.
    static func find(
        _ label: String, _ w: Workspace, terms: [String], targets: [Turn], tail: inout Turn, alsoInTail: Bool
    ) {
        var first: [[UInt64]] = [[], []], complete: [[UInt64]] = [[], []]
        for i in terms.indices {
            tail.blocks[0].body.append("续")
            w.receive(Event(kind: "turn", turn: tail))
            let history = w.history, term = terms[i], target = targets[i]
            let step = target.blocks.last!
            for pass in 0...1 {
                var preview: RoundMatch?
                var firstTime: UInt64?
                let start = now
                let rows = RoundMatch.find(
                    term, turns: history, pending: [], scope: .all, cancelled: { false },
                    preview: { batch in
                        if firstTime == nil {
                            firstTime = now
                            preview = batch.first
                        }
                    })
                let end = now
                guard let hit = rows.last, let firstTime else { preconditionFailure("Missing preview for \(term)") }
                first[pass].append(firstTime - start)
                complete[pass].append(end - start)
                let expected = alsoInTail ? [tail.id, target.id] : [target.id]
                precondition(rows.map(\.id) == expected && preview == rows.first && hit.ordinal == i + 1)
                if alsoInTail {
                    precondition(preview?.content == .step("tail") && preview?.matched.lowercased() == term)
                    precondition(preview?.textToCopy(turns: history, pending: []) == tail.blocks[0].body)
                }
                precondition(hit.content == .step(step.id) && hit.matched.lowercased() == term)
                precondition(hit.textToCopy(turns: history, pending: [])?.utf8.elementsEqual(step.body.utf8) == true)
                precondition(hit.reveal(in: w) && w.revealTurnID == target.id)
                precondition(w.revealContent?.turn == target.id && w.revealContent?.step == step.id)
                total &+= hit.ordinal!
            }
        }
        for (pass, state) in ["cold", "repeat"].enumerated() {
            report("\(label)_\(state)_first", first[pass])
            report("\(label)_\(state)_complete", complete[pass])
        }
    }
    #endif

    // Alternate same-length replacements, querying the same term after each
    // update. A stale positive or negative result must fail the benchmark.
    static func rewrite(_ label: String, _ w: Workspace, at index: Int, from key: String, to replacement: String) {
        let section = w.transcriptIndex.sections(in: w)[index]
        var row = w.history[index]
        let block = row.blocks.count - 1
        let original = row.blocks[block].body
        let changed = original.replacingOccurrences(of: key, with: replacement)
        precondition(original != changed && original.utf8.count == changed.utf8.count)
        precondition(w.matches(key).map(\.id) == [longID])
        measure(label, count: samples) { i in
            row.blocks[block].body = i.isMultiple(of: 2) ? changed : original
            w.receive(Event(kind: "turn", turn: row))
            return w.matches(key)
        } check: { i, hits in
            precondition(hits.map(\.id) == (i.isMultiple(of: 2) ? [] : [longID]))
            precondition(w.history.count == rounds + 5_001 && section.source(in: w.history) == row)
            return hits.count
        }
    }

    static func richHistory(_ w: Workspace, tail: inout Turn, paragraph: String) throws {
        w.library.selected = longID
        precondition(w.history.count == rounds + 5_001 && w.history.last == tail)
        for (position, row) in w.history.enumerated() {
            let id = position < rounds ? 998 + position * sessions : 10_000 + position - rounds
            precondition(row.id == "j-\(id)" && row.sid == longID && row.prompt == "实现预览与测试 \(id)")
            if (10_000..<15_000).contains(id) { precondition(row.blocks.first?.body == paragraph) }
        }
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 180, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0)!
        memset(image.bitmapData!, 0xff, image.bytesPerRow * image.pixelsHigh)
        let png = image.representation(using: .png, properties: [:])!
        let file = Identity.media.appendingPathComponent("样图.png")
        try png.write(to: file)
        let attachment = Attachment(id: "photo", kind: "image", name: file.lastPathComponent, path: file.path)
        measure("image_prepare_png", count: samples) { _ in
            try? ImagePayload.prepare(png)
        } check: { _, prepared in
            precondition(prepared?.ext == "png" && prepared?.data == png)
            return image.pixelsWide * image.pixelsHigh
        }

        let terms = (0..<samples).map { "早期-liny-\(100 + $0)-中文" }
        let anchors = (0..<samples).map { "定位-swift-\(100 + $0)-混排" }
        let shared = (0..<samples).map { "双命中-\(100 + $0)-图文" }
        var targets: [Turn] = []
        for i in terms.indices {
            var item = w.history[i]
            let text = "图文混排 \(terms[i].uppercased()) 🤖 \(anchors[i].uppercased()) \(shared[i])\n\(paragraph)"
            item.attachments = [attachment]
            item.blocks = [
                Step(id: "intro", kind: "text", body: "图片上文", name: "", state: "done", detail: ""),
                Step(id: "cmd", kind: "tool", body: "echo 合成命令", name: "Bash", state: "ok",
                     detail: "隐藏工具输出\n" + paragraph),
                Step(id: "answer-\(i)", kind: "text", body: text, name: "", state: "done", detail: "")
            ]
            targets.append(item)
            w.receive(Event(kind: "turn", turn: item))
        }
        precondition(w.matches("图片上文\n\n图文混排").map(\.id) == [longID])
        precondition(w.matches("隐藏工具输出").isEmpty && w.matches("合成命令").isEmpty)
        precondition(w.matches("实现预览与测试").map(\.id) == w.library.sessions.sorted { $0.updated > $1.updated }.map(\.id))
        queries("early_unique_mixed", w, terms: terms, expected: [longID], tail: &tail)
        queries("no_hit", w, terms: terms.map { $0 + "不在正文" }, expected: [], tail: &tail)
        let sections = w.transcriptIndex.sections(in: w)
        for (index, target) in targets.enumerated() {
            precondition(sections[index].id == .turn(target.id) && sections[index].source(in: w.history) == target)
            precondition(w.indexedTurn(target.id, in: longID) == target)
        }
        #if LINY_BENCH_ROUND_FIND
        find("round_early_unique", w, terms: anchors, targets: targets, tail: &tail, alsoInTail: false)
        tail.blocks[0].body = shared.joined(separator: " ") + "\n" + tail.blocks[0].body
        find("round_two_hits", w, terms: shared, targets: targets, tail: &tail, alsoInTail: true)
        misses(w, tail: &tail)
        let results = RoundMatch.find("图文混排", turns: w.history, pending: [])
        precondition(results.map(\.id) == targets.reversed().map(\.id))
        precondition(results.last?.reveal(in: w) == true && w.revealTurnID == targets.first?.id)
        precondition(RoundMatch.find("隐藏工具输出", turns: w.history, pending: []).isEmpty)
        #else
        print("skipped round_find (requires ConversationFind.swift and -D LINY_BENCH_ROUND_FIND)")
        #endif

        rewrite("prefix_rewrite_and_search", w, at: 0, from: terms[0].uppercased(), to: "改写-LINY-100-中文")
        tail.blocks[0].body = "实时旧前缀 " + tail.blocks[0].body
        w.receive(Event(kind: "turn", turn: tail))
        rewrite("stream_prefix_rewrite_and_search", w, at: w.history.count - 1, from: "实时旧前缀", to: "实时新前缀")
        precondition(w.history.first == targets.first && w.history.last == tail)
    }

    static func main() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("LinyPerf-\(UUID())")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        precondition(setenv("MINICODE_HOME", directory.path, 1) == 0)
        _ = NSApplication.shared
        precondition(Identity.root.path == directory.path)
        var initial = Library()
        initial.notifications = false
        initial.projects = [Project(id: "p", path: directory.path)]
        initial.sessions = (0..<sessions).map { Conversation(id: "s-\($0)", pid: "p", label: "笔记 \($0)", updated: Double(($0 * 419) % sessions)) }
        initial.selected = initial.sessions.last!.id
        initial.tabOrder = initial.sessions.suffix(30).map(\.id)
        let w = replay(initial)
        measure("activity_badge", count: 100) { _ in w.active.count }
        measure("current_session", count: 200) { _ in w.current?.label.count ?? 0 }
        measure("open_tabs", count: 64) { _ in w.openTabs.count }
        measure("sidebar_order", count: 100) { _ in w.listedConversations.count }
        measure("new_search", count: 12) { i in
            w.matches("预览与测试 \(9800 + i)")
        } check: { i, hits in
            precondition(hits.map(\.id) == ["s-\(800 + i)"])
            return hits.count
        }
        measure("repeat_search", count: 12) { _ in
            w.matches("预览与测试 9811")
        } check: { _, hits in
            precondition(hits.map(\.id) == ["s-811"])
            return hits.count
        }
        measure("stream_sidebar", count: 80) { i in
            var last = turn(sessions * rounds - 1, other, "run")
            last.steps = i + 1
            w.receive(Event(kind: "turn", turn: last))
            return w.currentRunning!.steps + w.active.count + w.listedConversations.count + w.openTabs.count
        }
        let paragraph = String(repeating: "一段含中文和标点的合成文字。", count: 24)
        for i in 10_000..<15_000 {
            var item = turn(i, longID, "done")
            item.blocks = [Step(id: "text", kind: "text", body: paragraph, name: "", state: "done", detail: "")]
            w.receive(Event(kind: "turn", turn: item))
        }
        var tail = turn(15_000, longID, "run")
        tail.blocks = [
            Step(
                id: "tail", kind: "text", body: String(repeating: paragraph, count: 120),
                name: "", state: "busy", detail: "")
        ]
        w.receive(Event(kind: "turn", turn: tail))
        precondition(w.matches("missing-long-history-query").isEmpty)
        measure("stream_5000_turns_and_search", count: 64) { _ in
            tail.blocks[0].body.append("续")
            w.receive(Event(kind: "turn", turn: tail))
            return (w.matches("missing-long-history-query"), w.runningCount)
        } check: { _, value in
            precondition(value.0.isEmpty && value.1 == 2)
            return value.0.count + value.1
        }
        measure("switch_long_tabs_and_index", count: 100) { i in
            w.library.selected = i.isMultiple(of: 2) ? longID : other
            return (w.transcriptIndex.sections(in: w), w.currentGroup?.count ?? 0)
        } check: { i, value in
            let expected = rounds + (i.isMultiple(of: 2) ? 5_001 : 0)
            precondition(value.0.count == expected && value.1 == 0)
            if i < 2 { precondition(value.0 == TranscriptSection.sections(w.history)) }
            return value.0.count + value.1
        }
        try richHistory(w, tail: &tail, paragraph: paragraph)
        // A queued request may occupy the last slot while the preceding
        // job is streaming. Match the whole history, including both slots.
        let queued = turn(15_001, longID, "queued")
        w.receive(Event(kind: "turn", turn: queued))
        let missing = "队列后持续输出-NoHit-71"
        precondition(w.history.last == queued && w.matches(missing).isEmpty)
        measure("queued_stream_and_search", count: samples) { _ in
            tail.blocks[0].body.append("续")
            w.receive(Event(kind: "turn", turn: tail))
            return w.matches(missing)
        } check: { _, hits in
            precondition(hits.isEmpty && w.history.last == queued && w.history.dropLast().last == tail)
            return hits.count + 1
        }
        tail.blocks[0].body.append(missing)
        w.receive(Event(kind: "turn", turn: tail))
        precondition(w.matches(missing).map(\.id) == [longID])
        print("checksum", total)
    }
}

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

    private static func checkTranscript() async throws {
        let ws = Workspace()  // Never boot the engine or connect to a provider.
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
        let host = NSHostingView(rootView: Transcript(column: 780).environmentObject(ws))
        host.frame = frame
        window.contentView = host
        window.orderBack(nil)
        func settle(_ ms: Int = 350) async throws {
            try await Task.sleep(for: .milliseconds(ms))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        try await settle(800)
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let scrolls = views(host).compactMap { $0 as? NSScrollView }
        guard let scroll = scrolls.max(by: {
            ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0)
        }),
            let document = scroll.documentView
        else { throw Failure(message: "Missing transcript scroll view") }

        // LazyVStack revises its height estimates during layout. Measure actual selectable text in screen points.
        func textFrame(_ text: String) -> NSRect? {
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
        func position(_ text: String, line: Int = #line) throws -> NSRect {
            guard let rect = textFrame(text) else { throw Failure(message: "Missing text at line \(line)  \(text)") }
            return rect
        }
        func append(_ chunk: String, wait: Int = 350) async throws {
            last.blocks[last.blocks.count - 1].body += chunk
            ws.receive(Event(kind: "turn", turn: last))
            try await settle(wait)
        }
        func up(_ amount: CGFloat) {
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - amount))
            scroll.reflectScrolledClipView(clip)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }

        // AppKit may publish the accessibility children one cycle after the first layout.
        for _ in 0..<10 {
            if textFrame(tail) != nil { break }
            try await settle(60)
        }
        let initial = try position(tail)
        let bottom = initial.minY
        try check((-2...48).contains(bottom - window.frame.minY), "Initial position")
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
        let landmarks = ws.history.dropLast().flatMap { [$0.prompt, $0.blocks.last!.body] }
        guard let anchor = landmarks.first(where: { textFrame($0)?.intersects(window.frame) == true }) else {
            throw Failure(message: "No visible earlier message after scrolling up")
        }
        let far = try position(anchor)
        try await append(large)
        try check(abs(position(anchor).maxY - far.maxY) < 3, "Keep earlier prompt fixed")
        ws.scrollID += 1
        try await settle(560)
        try check(abs(position(tail).minY - bottom) < 3, "Return to latest")

        let target = ws.history[6]
        ws.revealTurnID = target.id
        try await settle(600)
        let revealed = try position(target.prompt)
        try check(ws.revealTurnID == nil && abs(window.frame.maxY - revealed.maxY) < 48, "Reveal turn 6")
        try await append(large)
        try check(abs(position(target.prompt).maxY - revealed.maxY) < 3, "Keep revealed turn fixed")

        // A ChatGPT consultation is visible even with completed tool output hidden.
        func element(_ text: String) -> AXUIElement? {
            func find(_ el: AXUIElement) -> AXUIElement? {
                func read(_ name: String) -> Any? {
                    var value: CFTypeRef?
                    _ = AXUIElementCopyAttributeValue(el, name as CFString, &value)
                    return value
                }
                if (read(kAXIdentifierAttribute) as? String) == text ||
                    (read(kAXDescriptionAttribute) as? String)?.contains(text) == true ||
                    (read(kAXValueAttribute) as? String)?.contains(text) == true { return el }
                for child in read(kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                    if let match = find(child) { return match }
                }
                return nil
            }
            return find(AXUIElementCreateApplication(getpid()))
        }
        ws.library.showTools = false
        var turn = sample(50, sid: Identity.new(), running: true)
        turn.provider = "deepseek"
        let question = "请复核这个日期格式。"
        turn.blocks = [
            Step(id: "tool", kind: "tool", body: "隐藏普通工具", name: "Read", state: "ok", detail: ""),
            Step(id: "consult", kind: "consult", body: question, name: "", state: "busy", detail: ""),
        ]
        ws.receive(Event(kind: "turn", turn: turn))
        ws.library.selected = turn.sid
        try await settle()
        try check(element("隐藏普通工具") == nil, "Hide completed tools")
        try check(element("正在询问 ChatGPT") != nil && element(question) != nil, "Show consultation in progress")
        try check(turn.cancelMemberRequest("consult") == nil && element("停止 ChatGPT 的子任务") == nil,
                  "Legacy consultations are not independently cancellable")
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
        guard let working = element("ChatGPT 正在处理"),
              AXUIElementPerformAction(working, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Expand a working member") }
        try await settle()
        try check(element("最新进展") != nil && element("先读一遍") != nil && element("更早的 3 步未显示") != nil,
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
        host.rootView = Transcript(column: 358).environmentObject(ws)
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
        func chipFrame(_ member: TeamProposal.Member) throws -> CGRect {
            var raw: CFTypeRef?
            var rect = CGRect.zero
            guard let chip = element("proposal.member." + member.id),
                  AXUIElementCopyAttributeValue(chip, "AXFrame" as CFString, &raw) == .success,
                  let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
                  AXValueGetValue(raw as! AXValue, .cgRect, &rect)
            else { throw Failure(message: "Missing member chip " + member.provider) }
            return rect
        }
        let firstChip = try chipFrame(members[0]), lastChip = try chipFrame(members[2])
        try check(lastChip.midY > firstChip.midY + 12 && lastChip.maxX <= window.frame.maxX,
                  "Long invitation lists wrap without hiding the last member")
        var follow = sample(53, sid: sid2, running: true)
        follow.provider = "claude"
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
        try check(element("协作进行中") != nil && element("查看协作") != nil && element("开始协作") == nil,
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
    }
}

// A narrow, dark AppKit window with synthetic members. Never boot the engine.
import AppKit
import SwiftUI

@main @MainActor
private enum ProposalDirectoryTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ProposalDirectory-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        precondition(setenv("MINICODE_HOME", root.path, 1) == 0)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            var status = EXIT_SUCCESS
            do {
                try await checkLargeProposal(Workspace())
                print("Proposal directory tests passed")
            } catch {
                print("Proposal directory tests failed  \(error)")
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

    private static func element(_ text: String) -> AXUIElement? {
        func find(_ el: AXUIElement) -> AXUIElement? {
            func read(_ name: String) -> Any? {
                var value: CFTypeRef?
                _ = AXUIElementCopyAttributeValue(el, name as CFString, &value)
                return value
            }
            if (read(kAXIdentifierAttribute) as? String) == text ||
                (read(kAXTitleAttribute) as? String)?.contains(text) == true ||
                (read(kAXDescriptionAttribute) as? String)?.contains(text) == true ||
                (read(kAXValueAttribute) as? String)?.contains(text) == true { return el }
            for child in read(kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if let match = find(child) { return match }
            }
            return nil
        }
        return find(AXUIElementCreateApplication(getpid()))
    }

    private static func checkLargeProposal(_ ws: Workspace) async throws {
        let source = Turn(
            jid: Identity.new(), sid: Identity.new(), project: Identity.root.path, prompt: "核对分工",
            model: "sample", effort: "", mode: .edit, auto: false, attachments: [], started: 1, accepted: 1,
            ended: 2, phase: "done", error: "", blocks: [], liveModel: "sample", native: "", files: [],
            conflicts: [], written: [], merge: "", mergeError: "", branch: "", fileCount: 0, byteCount: 0,
            inputTokens: 0, outputTokens: 0, cachedTokens: 0, writeTokens: 0, duration: 0, steps: 0)
        ws.library.disabledAgents = ["agy"]
        let directory = (1...128).map { number in
            TeamProposal.Member(memberID: Identity.new(), provider: number == 128 ? "agy" : "codex",
                                assignment: "核对第 \(number) 项", writeScopes: ["Modules/Item-\(number).swift"])
        }
        let proposal = TeamProposal(id: Identity.new(), members: directory, state: "open")
        let frame = NSRect(x: 15, y: 15, width: 336, height: 490)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.ignoresMouseEvents = true
        window.alphaValue = 0.02
        window.appearance = NSAppearance(named: .darkAqua)
        let host = NSHostingView(rootView: TeamProposalCard(turn: source, proposal: proposal)
            .environmentObject(ws).padding(12).frame(width: frame.width, height: frame.height, alignment: .top))
        window.contentView = host
        window.orderBack(nil)
        defer {
            window.makeFirstResponder(nil)
            window.orderOut(nil)
        }
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        try await settle()
        guard let filter = element("proposal.disabledOnly"),
              AXUIElementPerformAction(filter, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Filter a large proposal by disabled providers") }
        try await settle()
        try check(element("proposal.member." + directory[127].id) != nil &&
                  element("proposal.member." + directory[0].id) == nil, "Filtering preserves the final member")
        // Setting AXValue alone changes the accessibility proxy, not the SwiftUI
        // binding. Insert through the window's own field editor, without sending keys.
        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        guard element("proposal.search") != nil, let search = field(in: host),
              window.makeFirstResponder(search), let editor = search.currentEditor() as? NSTextView
        else { throw Failure(message: "Focus the proposal search field") }
        editor.insertText("no-such-item", replacementRange: editor.selectedRange())
        try await settle()
        try check(element("没有匹配的分工") != nil && element("开始协作") != nil,
                  "An empty search result does not hide the action")
        guard let clear = element("清空搜索"),
              AXUIElementPerformAction(clear, kAXPressAction as CFString) == .success
        else { throw Failure(message: "Clear the directory search") }
        try await settle()
        try check(element("proposal.member." + directory[127].id) != nil, "Clear restores the filtered result")
        guard AXUIElementPerformAction(filter, kAXPressAction as CFString) == .success else {
            throw Failure(message: "Show all members")
        }
        try await settle()
        guard window.makeFirstResponder(search), let current = search.currentEditor() as? NSTextView else {
            throw Failure(message: "Focus search after clearing")
        }
        current.insertText("Item-127.swift", replacementRange: current.selectedRange())
        try await settle()
        try check(element("proposal.member." + directory[126].id) != nil &&
                  element("proposal.member." + directory[127].id) == nil, "Search preserves the original file owner")
        try check(element("proposal.start." + proposal.id) != nil && element("proposal.adjust." + proposal.id) != nil,
                  "Filtering keeps the original proposal actions")
    }
}

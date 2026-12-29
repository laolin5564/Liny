import AppKit
import SwiftUI

@main
@MainActor
struct WorkspaceEditorTests {
    @MainActor final class Inbox {
        var texts: [String] = []
    }

    static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("liny-editor-\(UUID().uuidString)", isDirectory: true)

    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let suite = "liny-editor-tests-\(UUID().uuidString)"
        WorkspaceDocument.defaults = UserDefaults(suiteName: suite)!
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            WorkspaceDocument.defaults.removePersistentDomain(forName: suite)
        }
        try testBytesSurviveEditing()
        try testLineEndingInput()
        try testIndentation()
        try testUndo()
        let original = try file("恢复.swift", "初稿\r\n")
        let drafts = folder.appendingPathComponent("Drafts")
        let editor = WorkspaceDocument(url: original, recoveryDirectory: drafts)
        enter("编辑中", at: 0, in: editor)
        try editor.preserveDraft()
        try "外部改动".write(to: original, atomically: true, encoding: .utf8)
        let restored = WorkspaceDocument(url: original, recoveryDirectory: drafts)
        expect(restored, "编辑中初稿\r\n")
        precondition(restored.isDirty && restored.conflict != nil && !restored.save())
        try expect(original, "外部改动")
        restored.loadDiskVersion()
        precondition(!restored.isDirty)
        expect(WorkspaceDocument(url: original, recoveryDirectory: drafts), "外部改动")
        try testCleanReload()
        try testConflicts()
        try testDeletedFile()
        try testRefusedFiles()
        try testFileIdentity()
        try testAutoSave()
        try testNavigationAndQuote()
        try testComparison()
        try testView()
        print("Workspace editor tests passed")
    }

    static func file(_ name: String, _ data: Data) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    static func file(_ name: String, _ text: String) throws -> URL { try file(name, Data(text.utf8)) }

    static func enter(_ text: String, at location: Int, in document: WorkspaceDocument) {
        document.textView.setSelectedRange(NSRange(location: location, length: 0))
        document.textView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    /// Byte comparison: Swift strings treat NFC and NFD as equal.
    static func expect(_ url: URL, _ text: String, bom: Bool = false, line: UInt = #line) throws {
        let mark: [UInt8] = bom ? [0xEF, 0xBB, 0xBF] : []
        let expected = Data(mark + Array(text.utf8))
        let actual = try Data(contentsOf: url)
        precondition(actual == expected, "第 \(line) 行：\(String(decoding: actual, as: UTF8.self).debugDescription)")
    }

    static func expect(_ document: WorkspaceDocument, _ text: String, line: UInt = #line) {
        let actual = document.textView.string
        precondition(Data(actual.utf8) == Data(text.utf8), "第 \(line) 行：\(actual.debugDescription)")
    }

    static func expectNoLeftovers() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(!names.contains { $0.hasPrefix(".liny-") }, "留下了临时文件")
    }

    static func testBytesSurviveEditing() throws {
        // Mixed endings, trailing spaces, both Unicode forms, a second BOM and no final newline.
        let tail = "二\u{E9}\n三e\u{301}  \r\n\u{FEFF}四\r五🧪\r\n末行"
        let url = try file("mixed.swift", Data([0xEF, 0xBB, 0xBF]) + Data(("一\r\n" + tail).utf8))
        let document = WorkspaceDocument(url: url)
        precondition(!document.isDirty && document.loadError == nil && document.lineEnding == "\r\n")
        precondition(document.save())
        try expect(url, "一\r\n" + tail, bom: true)

        enter("甲", at: 1, in: document)
        precondition(document.isDirty)
        try expect(url, "一\r\n" + tail, bom: true)
        precondition(document.save() && !document.isDirty)
        try expect(url, "一甲\r\n" + tail, bom: true)
        try expectNoLeftovers()

        let empty = try file("empty.txt", "")
        let blank = WorkspaceDocument(url: empty)
        enter("新", at: 0, in: blank)
        precondition(blank.save())
        try expect(empty, "新")

        // Canonically equal text with other bytes is a real modification.
        let accent = try file("accent.txt", "e\u{301}")
        let other = WorkspaceDocument(url: accent)
        other.textView.insertText("\u{E9}", replacementRange: NSRange(location: 0, length: 2))
        precondition(other.isDirty && other.save())
        try expect(accent, "\u{E9}")
    }

    static func testLineEndingInput() throws {
        let url = try file("crlf.txt", "a\r\n  b\r\nc\n")
        let document = WorkspaceDocument(url: url)
        let view = document.textView
        view.setSelectedRange(NSRange(location: 6, length: 0))
        view.insertNewline(nil)
        expect(document, "a\r\n  b\r\n  \r\nc\n")
        document.undo()
        expect(document, "a\r\n  b\r\nc\n")

        let board = NSPasteboard(name: NSPasteboard.Name("liny-editor-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("x\ny\r\nz\r", forType: .string)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        precondition(view.readSelection(from: board, type: .string))
        expect(document, "x\r\ny\r\nz\r\na\r\n  b\r\nc\n")

        // The caret never lands inside CRLF, and one key press removes both units.
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.setSelectedRange(NSRange(location: 2, length: 0))
        precondition(view.selectedRange().location == 3)
        view.deleteBackward(nil)
        expect(document, "xy\r\nz\r\na\r\n  b\r\nc\n")
        view.setSelectedRange(NSRange(location: 2, length: 0))
        view.deleteForward(nil)
        expect(document, "xyz\r\na\r\n  b\r\nc\n")
        view.setSelectedRange(NSRange(location: 1, length: 3))
        precondition(view.selectedRange() == NSRange(location: 1, length: 4))
        precondition(document.save())
        try expect(url, "xyz\r\na\r\n  b\r\nc\n")
    }

    static func testIndentation() throws {
        let document = WorkspaceDocument(url: try file("indent.txt", "a\r\n\r\nb\nc"))
        let view = document.textView
        view.setSelectedRange(NSRange(location: 0, length: 6))
        view.insertTab(nil)
        expect(document, "    a\r\n\r\n    b\nc")
        view.insertBacktab(nil)
        expect(document, "a\r\n\r\nb\nc")
        precondition(!document.isDirty)

        let tabs = WorkspaceDocument(url: try file("Makefile", "all:\n\ttrue\n"))
        tabs.textView.setSelectedRange(NSRange(location: 0, length: 0))
        tabs.textView.insertTab(nil)
        expect(tabs, "\tall:\n\ttrue\n")
    }

    static func testUndo() throws {
        let url = try file("undo.txt", "abc")
        let document = WorkspaceDocument(url: url)
        document.undo()
        document.redo()
        enter("新", at: 3, in: document)
        precondition(document.isDirty)
        document.undo()
        expect(document, "abc")
        precondition(!document.isDirty)
        document.redo()
        expect(document, "abc新")
        precondition(document.save())
        document.undo()
        expect(document, "abc")
        precondition(document.isDirty)
        try expect(url, "abc新")
    }

    static func testCleanReload() throws {
        let url = try file("reload.txt", "一\n二\n三\n")
        let document = WorkspaceDocument(url: url)
        try Data("一\n外部🧪\n三\n".utf8).write(to: url, options: .atomic)
        document.checkDisk()
        expect(document, "一\n外部🧪\n三\n")
        precondition(!document.isDirty && document.conflict == nil)
        // Emoji sharing a high surrogate must not be cut in half.
        try Data("一\n外部🧫\n三\n".utf8).write(to: url)
        document.checkDisk()
        expect(document, "一\n外部🧫\n三\n")
        document.undo()
        precondition(document.isDirty)
        try expect(url, "一\n外部🧫\n三\n")
    }

    static func testConflicts() throws {
        let url = try file("conflict.txt", "原文\n")
        let document = WorkspaceDocument(url: url)
        enter("我的", at: 0, in: document)
        try Data("外部\n".utf8).write(to: url)
        // Saving notices the change without waiting for the periodic check.
        precondition(!document.save() && document.isDirty)
        guard case .changed(let snapshot) = document.conflict else { preconditionFailure("没有发现冲突") }
        precondition(snapshot.text == "外部\n")
        try expect(url, "外部\n")
        expect(document, "我的原文\n")

        // A second external change after the comparison is not overwritten either.
        try Data("外部再改\n".utf8).write(to: url)
        precondition(!document.overwriteDiskVersion())
        try expect(url, "外部再改\n")
        guard case .changed(let latest) = document.conflict else { preconditionFailure("没有更新冲突") }
        precondition(latest.text == "外部再改\n")
        precondition(document.overwriteDiskVersion() && !document.isDirty && document.conflict == nil)
        try expect(url, "我的原文\n")

        let second = try file("conflict-load.txt", "abc")
        let other = WorkspaceDocument(url: second)
        enter("X", at: 0, in: other)
        try Data("abcY".utf8).write(to: second)
        other.checkDisk()
        other.loadDiskVersion()
        expect(other, "abcY")
        precondition(!other.isDirty && other.conflict == nil)

        // Both sides arriving at the same bytes is not a conflict.
        enter("Z", at: 4, in: other)
        try Data("abcYZ".utf8).write(to: second)
        other.checkDisk()
        precondition(!other.isDirty && other.conflict == nil)
        try expectNoLeftovers()
    }

    static func testDeletedFile() throws {
        let url = try file("deleted.txt", "保留")
        let document = WorkspaceDocument(url: url)
        try FileManager.default.removeItem(at: url)
        document.checkDisk()
        guard case .missing = document.conflict else { preconditionFailure("没有发现文件被删除") }
        precondition(document.isDirty && !document.save())
        precondition(!FileManager.default.fileExists(atPath: url.path))
        // A file that appears before the click must win.
        try Data("别人新建".utf8).write(to: url)
        precondition(!document.overwriteDiskVersion())
        try expect(url, "别人新建")
        guard case .changed = document.conflict else { preconditionFailure("没有发现新建的文件") }
        try FileManager.default.removeItem(at: url)
        document.checkDisk()
        // Recreating was already confirmed, so a plain save is enough now.
        precondition(document.conflict == nil && document.isDirty && document.save())
        try expect(url, "保留")
        precondition(!document.isDirty)
    }

    static func testRefusedFiles() throws {
        for (name, data) in [("latin.txt", Data([0x61, 0xE9, 0x62])), ("binary.dat", Data([0x61, 0, 0x62]))] {
            let url = try file(name, data)
            let document = WorkspaceDocument(url: url)
            precondition(document.loadError != nil && !document.textView.isEditable)
            precondition(!document.save() && !document.isDirty && document.quotation == nil)
            let after = try Data(contentsOf: url)
            precondition(after == data)
        }
        precondition(WorkspaceDocument(url: folder).loadError != nil)

        let later = folder.appendingPathComponent("later.txt")
        let document = WorkspaceDocument(url: later)
        document.goTo(line: 2)
        precondition(document.loadError != nil)
        try Data("a\nb".utf8).write(to: later)
        document.checkDisk()
        precondition(document.loadError == nil && document.textView.selectedRange().location == 2)
    }

    static func testFileIdentity() throws {
        let url = try file("script.sh", "echo 1\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: url.path)
        let link = folder.appendingPathComponent("link.sh")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        let document = WorkspaceDocument(url: link)
        enter("2", at: 6, in: document)
        precondition(document.save())
        try expect(url, "echo 12\n")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        precondition(mode?.intValue == 0o750)
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        precondition(target.hasSuffix("script.sh"))

        if getuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o440], ofItemAtPath: url.path)
            enter("3", at: 7, in: document)
            precondition(!document.save() && document.saveError != nil && document.isDirty)
            try expect(url, "echo 12\n")
        }
        try expectNoLeftovers()
    }

    static func testAutoSave() throws {
        let url = try file("auto.txt", "a")
        let document = WorkspaceDocument(url: url)
        enter("b", at: 1, in: document)
        let later = Date().addingTimeInterval(60)
        document.autoSaveIfNeeded(now: later)
        try expect(url, "a")
        document.autoSave = true
        defer { document.autoSave = false }
        document.autoSaveIfNeeded(now: Date().addingTimeInterval(-60))
        try expect(url, "a")
        document.autoSaveIfNeeded(now: later)
        try expect(url, "ab")
        precondition(!document.isDirty)

        enter("c", at: 2, in: document)
        try Data("外部".utf8).write(to: url)
        document.autoSaveIfNeeded(now: later)
        document.autoSaveIfNeeded(now: later)
        try expect(url, "外部")
        guard case .changed = document.conflict else { preconditionFailure("自动保存没有报告冲突") }
    }

    static func testNavigationAndQuote() throws {
        let url = try file("quote.md", "一\r\n二 ``` 码\n三\r四")
        let document = WorkspaceDocument(url: url)
        for (line, location) in [(1, 0), (2, 3), (3, 11), (4, 13), (99, 13), (-5, 0)] {
            document.goTo(line: line)
            precondition(document.textView.selectedRange() == NSRange(location: location, length: 0), "行 \(line)")
        }
        let inbox = Inbox()
        let token = NotificationCenter.default.addObserver(
            forName: Notification.Name("LinyEditorQuote"), object: nil, queue: nil
        ) { note in
            let text = note.object as? String
            MainActor.assumeIsolated { inbox.texts.append(text ?? "") }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        document.textView.setSelectedRange(NSRange(location: 3, length: 9))
        document.quote()
        document.goTo(line: 4)
        document.quote()
        let received = inbox.texts
        precondition(received.count == 2)
        precondition(received[0] == "\(url.path) 第 2–3 行\n````\n二 ``` 码\n三\n````\n", received[0])
        precondition(received[1] == "\(url.path) 第 4 行\n```\n四\n```\n", received[1])
        precondition(!document.isDirty)
    }

    static func testComparison() throws {
        func rows(_ disk: String, _ mine: String) -> [WorkspaceDocument.Row] {
            WorkspaceDocument.compare(disk: NSString(string: disk), mine: NSString(string: mine))
        }
        precondition(rows("a\nb", "a\nb").isEmpty)
        let ending = rows("a\r\nb", "a\nb").filter { !$0.same }
        precondition(ending.count == 1 && ending[0].old == "a ␍␊" && ending[0].new == "a")
        precondition(rows("e\u{301}", "\u{E9}").contains { !$0.same })

        let base = (1...20).map { "行\($0)" }
        var mine = base
        mine[9] = "改"
        mine.insert("增", at: 11)
        let result = rows(base.joined(separator: "\n"), mine.joined(separator: "\n"))
        let changed = result.filter { !$0.same }
        precondition(changed.count == 2)
        precondition(changed[0].oldNumber == 10 && changed[0].newNumber == 10 && changed[0].new == "改")
        precondition(changed[1].old == nil && changed[1].newNumber == 12 && changed[1].new == "增")
        precondition(result.filter(\.isGap).count == 2 && result.map(\.id) == Array(result.indices))
        let large = rows(
            (0..<3_000).map { "a\($0)" }.joined(separator: "\n"), (0..<2_000).map { "b\($0)" }.joined(separator: "\n"))
        precondition(large.count == 3_000)
    }

    static func testView() throws {
        let source = "let value = 1 // 注释\n" + String(repeating: "/* 多行\n说明 */ func a() {}\n", count: 400)
        let document = WorkspaceDocument(url: try file("view.swift", source))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        func show(_ document: WorkspaceDocument) {
            window.contentView = NSHostingView(rootView: WorkspaceEditorView(document: document))
            for _ in 0..<5 {
                window.contentView?.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        func coloured(_ index: Int) -> Bool {
            document.textView.layoutManager?.temporaryAttribute(
                .foregroundColor, atCharacterIndex: index, effectiveRange: nil) != nil
        }
        show(document)
        precondition(document.textView.window === window)
        precondition(coloured(0) && !coloured(4) && coloured(14))
        enter("x", at: 0, in: document)
        precondition(!coloured(0), "修改后没有更新高亮")
        document.undo()
        precondition(coloured(0))

        document.goTo(line: 700)
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(document.textView.visibleRect.minY > 5_000, "没有滚动到指定行")
        let bitmap = window.contentView!.bitmapImageRepForCachingDisplay(in: window.contentView!.bounds)!
        window.contentView!.cacheDisplay(in: window.contentView!.bounds, to: bitmap)

        // Another tab replaces the view; this document keeps its unsaved text and history.
        enter("保留", at: 0, in: document)
        show(WorkspaceDocument(url: try file("other.txt", "其他")))
        precondition(document.textView.window == nil && document.isDirty)
        show(document)
        precondition(document.textView.window === window && document.textView.string.hasPrefix("保留let"))
        document.undo()
        precondition(!document.isDirty)
        window.contentView = nil
        window.close()
    }
}

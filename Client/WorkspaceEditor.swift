import AppKit
import Darwin
import CryptoKit
import SwiftUI

/// One open file. The document owns its text view, so text, selection, scroll position
/// and undo history survive when the tab that shows it is closed and opened again.
///
/// The text is kept exactly as decoded. Line endings are never normalised, and a save
/// only replaces the file after checking that its bytes are the ones last seen here.
@MainActor
final class WorkspaceDocument: ObservableObject {
    struct Snapshot {
        static let mark = Data([0xEF, 0xBB, 0xBF])
        let data: Data
        let text: NSString
        let bom: Bool

        /// Nil unless the bytes are UTF-8 text that can be written back unchanged.
        init?(_ data: Data) {
            bom = data.starts(with: Self.mark)
            let body = bom ? Data(data.dropFirst(3)) : data
            guard !body.contains(0) else { return nil }
            let value = String(decoding: body, as: UTF8.self)
            guard Data(value.utf8) == body else { return nil }
            self.data = data
            text = NSString(string: value)
        }
    }

    enum Conflict {
        case changed(Snapshot)
        case missing
        case unreadable(String)
    }

    /// Where the auto-save preference is stored. Tests use their own suite.
    static var defaults = UserDefaults.standard
    private static let autoSaveKey = "LinyEditorAutoSave"
    private static let autoSaveDelay: TimeInterval = 1

    let url: URL
    let networkVolume: Bool
    @Published private(set) var isDirty = false
    @Published private(set) var conflict: Conflict?
    @Published private(set) var loadError: String?
    @Published private(set) var saveError: String?
    @Published private(set) var format = ""

    fileprivate let surface: WorkspaceEditorSurface
    fileprivate let undoManager = UndoManager()
    /// Dominant line ending, used only for newly inserted line breaks.
    private(set) var lineEnding = "\n"
    private var loaded = false
    /// The disk content this text is based on. Nil after accepting that the file was deleted.
    private var baseline: Snapshot?
    private var bom = false
    private var signature: WorkspaceEditorFile.Signature?
    private var stale = true
    private var requestedLine: Int?
    private var lastEdit = Date.distantPast
    private var autoSaveFailed = false

    private struct Recovery: Codable {
        var original: Data?
        var edited: Data
        var selection: NSRange
    }
    private let recovery: URL?
    private var hasRecovery = false

    func preserveDraft() throws {
        guard let recovery, isDirty else { return }
        let copy = Recovery(original: baseline?.data, edited: contents, selection: textView.selectedRange())
        try FileManager.default.createDirectory(at: recovery.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(copy).write(to: recovery, options: .atomic)
        hasRecovery = true
    }

    init(url: URL, recoveryDirectory: URL? = nil) {
        let hash = SHA256.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        recovery = recoveryDirectory?.appendingPathComponent(hash + ".json")
        self.url = url
        networkVolume = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false
        surface = WorkspaceEditorSurface(filename: url.lastPathComponent)
        surface.document = self
        if let recovery, let data = try? Data(contentsOf: recovery),
           let copy = try? JSONDecoder().decode(Recovery.self, from: data), let edited = Snapshot(copy.edited) {
            hasRecovery = true
            loaded = true
            adopt(edited)
            baseline = copy.original.flatMap(Snapshot.init)
            surface.load(edited.text as String)
            if NSMaxRange(copy.selection) <= edited.text.length { textView.setSelectedRange(copy.selection) }
            updateDirty()
        }
        checkDisk()
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                self.checkDisk()
                self.autoSaveIfNeeded()
            }
        }
    }

    var textView: NSTextView { surface.textView }

    var autoSave: Bool {
        get { Self.defaults.bool(forKey: Self.autoSaveKey) }
        set {
            objectWillChange.send()
            Self.defaults.set(newValue, forKey: Self.autoSaveKey)
        }
    }

    /// One-based. Out-of-range lines go to the nearest existing one.
    func goTo(line: Int) {
        if loaded { surface.goTo(line: line) } else { requestedLine = line }
    }

    func undo() { if undoManager.canUndo { undoManager.undo() } }
    func redo() { if undoManager.canRedo { undoManager.redo() } }
    func find() { surface.find(.showReplaceInterface) }

    // MARK: Disk

    private var path: String { url.resolvingSymlinksInPath().path }

    private var contents: Data {
        let body = Data((textView.textStorage?.string ?? "").utf8)
        return bom ? Snapshot.mark + body : body
    }

    private var differsFromBaseline: Bool {
        guard loaded else { return false }
        guard let baseline, let text = textView.textStorage?.mutableString else { return true }
        return bom != baseline.bom || text.length != baseline.text.length || !text.isEqual(to: baseline.text as String)
    }

    private func updateDirty() {
        var next = differsFromBaseline
        // The only remaining copy is in this editor.
        if case .missing = conflict { next = true }
        if isDirty != next { isDirty = next }
        if !next && hasRecovery, let recovery {
            try? FileManager.default.removeItem(at: recovery)
            hasRecovery = false
        }
    }

    private func adopt(_ snapshot: Snapshot) {
        baseline = snapshot
        bom = snapshot.bom
        lineEnding = Self.dominantEnding(snapshot.text)
        let name = ["\r\n": "CRLF", "\r": "CR"][lineEnding] ?? "LF"
        format = (bom ? "UTF-8 BOM" : "UTF-8") + " · " + name
    }

    /// Cheap unless the file's identity, size or times changed since the last look.
    func checkDisk() {
        guard !textView.hasMarkedText() else { return }
        let path = self.path
        let current = WorkspaceEditorFile.Signature(path)
        guard stale || current != signature else { return }
        signature = current
        stale = false
        let disk = WorkspaceEditorFile.read(path)
        guard loaded else {
            switch disk {
            case .text(let snapshot):
                adopt(snapshot)
                loaded = true
                loadError = nil
                surface.load(snapshot.text as String)
                if let requestedLine { surface.goTo(line: requestedLine) }
                requestedLine = nil
            case .missing: loadError = "文件不存在或已被移走。"
            case .unreadable(let reason): loadError = reason
            }
            return
        }
        switch disk {
        case .text(let snapshot):
            if snapshot.data == baseline?.data {
                conflict = nil
            } else if snapshot.data == contents {
                adopt(snapshot)
                conflict = nil
            } else if differsFromBaseline {
                conflict = .changed(snapshot)
            } else {
                reload(snapshot)
            }
        case .missing: conflict = baseline == nil ? nil : .missing
        case .unreadable(let reason): conflict = .unreadable(reason)
        }
        updateDirty()
    }

    /// Goes through the undo history, so the replaced text can be brought back with undo.
    private func reload(_ snapshot: Snapshot) {
        adopt(snapshot)
        conflict = nil
        saveError = nil
        surface.replaceText(with: snapshot.text)
        updateDirty()
    }

    func loadDiskVersion() {
        if case .changed(let snapshot) = conflict { reload(snapshot) }
    }

    /// Accepts the conflicting state as seen and saves over it. A newer change conflicts again.
    @discardableResult
    func overwriteDiskVersion() -> Bool {
        switch conflict {
        case .changed(let snapshot): baseline = snapshot
        case .missing: baseline = nil
        case .unreadable, nil: return false
        }
        conflict = nil
        updateDirty()
        return save()
    }

    @discardableResult
    func save() -> Bool {
        guard loaded else { return false }
        guard !textView.hasMarkedText() else {
            saveError = "请先完成输入法选字，再保存。"
            return false
        }
        checkDisk()
        guard conflict == nil else { return false }
        guard isDirty else {
            saveError = nil
            return true
        }
        let data = contents
        do {
            try WorkspaceEditorFile.write(data, to: path, expecting: baseline?.data)
        } catch WorkspaceEditorFile.Failure.changed {
            stale = true
            checkDisk()
            return false
        } catch WorkspaceEditorFile.Failure.message(let message) {
            saveError = message
            return false
        } catch {
            saveError = "保存失败：" + error.localizedDescription
            return false
        }
        if let snapshot = Snapshot(data) { adopt(snapshot) }
        stale = true  // Read once more: another program may have written right after us.
        saveError = nil
        textView.breakUndoCoalescing()
        updateDirty()
        return true
    }

    func autoSaveIfNeeded(now: Date = Date()) {
        guard autoSave, isDirty, conflict == nil, !autoSaveFailed, !textView.hasMarkedText(),
            now.timeIntervalSince(lastEdit) >= Self.autoSaveDelay
        else { return }
        // Do not retry a failing save every second. The next edit or ⌘S tries again.
        if !save(), conflict == nil { autoSaveFailed = true }
    }

    fileprivate func textChanged() {
        lastEdit = Date()
        autoSaveFailed = false
        updateDirty()
    }

    // MARK: Quoting

    /// Nil when the file could not be loaded. Without a selection this quotes the current line.
    var quotation: String? {
        guard loaded else { return nil }
        return surface.quotedRanges().map { first, last, text in
            let lines = first == last ? "第 \(first) 行" : "第 \(first)–\(last) 行"
            let ticks = text.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
            let fence = String(repeating: "`", count: max(3, ticks + 1))
            let newline = text.utf8.last == 10 || text.utf8.last == 13 ? "" : "\n"
            return "\(url.path) \(lines)\n\(fence)\n\(text)\(newline)\(fence)\n"
        }.joined(separator: "\n")
    }

    func quote() {
        guard let quotation else { return }
        NotificationCenter.default.post(name: Notification.Name("LinyEditorQuote"), object: quotation)
    }

    // MARK: Line endings and comparison

    private static func dominantEnding(_ text: NSString) -> String {
        let units = WorkspaceEditorFile.units(text)
        var lf = 0
        var crlf = 0
        var cr = 0
        for (index, unit) in units.enumerated() {
            if unit == 10 {
                if index > 0, units[index - 1] == 13 { crlf += 1 } else { lf += 1 }
            } else if unit == 13, index + 1 == units.count || units[index + 1] != 10 {
                cr += 1
            }
        }
        if crlf > lf, crlf >= cr { return "\r\n" }
        return cr > lf ? "\r" : "\n"
    }

    struct Row: Identifiable {
        let id: Int
        let oldNumber: Int?
        let newNumber: Int?
        let old: String?
        let new: String?
        let same: Bool
        var isGap: Bool { oldNumber == nil && newNumber == nil }
    }

    /// Side-by-side rows with three lines of context. Lines are compared unit by unit, because
    /// Swift strings treat different Unicode encodings of the same character as equal.
    static func compare(disk: NSString, mine: NSString) -> [Row] {
        func lines(_ text: NSString) -> [[UInt16]] {
            let units = WorkspaceEditorFile.units(text)
            let starts = WorkspaceEditorFile.lineStarts(units)
            return starts.indices.map { index in
                Array(units[starts[index]..<(index + 1 < starts.count ? starts[index + 1] : units.count)])
            }
        }
        func shown(_ line: [UInt16]) -> String {
            var body = line
            var ending = ""
            if body.last == 10 {
                body.removeLast()
                if body.last == 13 {
                    body.removeLast()
                    ending = " ␍␊"
                }
            } else if body.last == 13 {
                body.removeLast()
                ending = " ␍"
            }
            return String(decoding: body.prefix(2_000), as: UTF16.self) + (body.count > 2_000 ? "…" : "") + ending
        }
        let a = lines(disk)
        let b = lines(mine)
        let shorter = min(a.count, b.count)
        var head = 0
        while head < shorter, a[head] == b[head] { head += 1 }
        if head == a.count, head == b.count { return [] }
        var tail = 0
        while tail < shorter - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }

        let middleA = Array(a[head..<(a.count - tail)])
        let middleB = Array(b[head..<(b.count - tail)])
        var removed = Set(middleA.indices)
        var inserted = Set(middleB.indices)
        // Very large rewrites are shown as one block instead of a costly minimal diff.
        if max(middleA.count, middleB.count) <= 1_200 {
            removed = []
            inserted = []
            for change in middleB.difference(from: middleA) {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
        }

        var rows: [Row] = []
        func add(_ i: Int?, _ j: Int?, same: Bool) {
            rows.append(
                Row(
                    id: rows.count, oldNumber: i.map { $0 + 1 }, newNumber: j.map { $0 + 1 },
                    old: i.map { shown(a[$0]) }, new: j.map { shown(b[$0]) }, same: same))
        }
        if head > 3 { add(nil, nil, same: true) }
        for index in max(0, head - 3)..<head { add(index, index, same: true) }
        var i = 0
        var j = 0
        while i < middleA.count || j < middleB.count {
            let firstA = i
            let firstB = j
            while i < middleA.count, removed.contains(i) { i += 1 }
            while j < middleB.count, inserted.contains(j) { j += 1 }
            for offset in 0..<max(i - firstA, j - firstB) {
                add(
                    firstA + offset < i ? head + firstA + offset : nil,
                    firstB + offset < j ? head + firstB + offset : nil, same: false)
            }
            if i < middleA.count, j < middleB.count {
                add(head + i, head + j, same: true)
                i += 1
                j += 1
            }
        }
        for offset in 0..<min(3, tail) { add(a.count - tail + offset, b.count - tail + offset, same: true) }
        if tail > 3 { add(nil, nil, same: true) }
        return rows
    }
}

// MARK: - Files

private enum WorkspaceEditorFile {
    static let limit = 5_000_000

    enum Content {
        case text(WorkspaceDocument.Snapshot)
        case missing
        case unreadable(String)
    }

    enum Failure: Error {
        case changed
        case message(String)
    }

    struct Signature: Equatable {
        let device, inode, size, modified, modifiedNano, changed, changedNano: Int64

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            device = Int64(info.st_dev)
            inode = Int64(truncatingIfNeeded: info.st_ino)
            size = Int64(info.st_size)
            modified = Int64(info.st_mtimespec.tv_sec)
            modifiedNano = Int64(info.st_mtimespec.tv_nsec)
            changed = Int64(info.st_ctimespec.tv_sec)
            changedNano = Int64(info.st_ctimespec.tv_nsec)
        }
    }

    static func units(_ text: NSString) -> [UInt16] {
        let count = text.length
        return [UInt16](unsafeUninitializedCapacity: count) { buffer, used in
            if let base = buffer.baseAddress, count > 0 {
                text.getCharacters(base, range: NSRange(location: 0, length: count))
            }
            used = count
        }
    }

    /// UTF-16 offsets of lines ended by LF, CRLF or CR. Always has at least one entry.
    static func lineStarts(_ units: [UInt16]) -> [Int] {
        var starts = [0]
        for index in units.indices {
            let unit = units[index]
            guard unit <= 13 else { continue }
            if unit == 10 || (unit == 13 && (index + 1 == units.count || units[index + 1] != 10)) {
                starts.append(index + 1)
            }
        }
        return starts
    }

    private static func reason(_ code: Int32) -> String { String(cString: strerror(code)) }

    static func read(_ path: String) -> Content {
        var info = stat()
        guard stat(path, &info) == 0 else {
            let code = errno
            return code == ENOENT || code == ENOTDIR ? .missing : .unreadable("无法读取文件：" + reason(code))
        }
        // Opening a pipe or device could block.
        guard info.st_mode & S_IFMT == S_IFREG else { return .unreadable("这不是普通文件，无法编辑。") }
        guard info.st_size <= limit else { return .unreadable("文件超过 5 MB，请使用其他编辑器打开。") }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            return access(path, F_OK) == 0 ? .unreadable("无法读取文件：" + error.localizedDescription) : .missing
        }
        guard let snapshot = WorkspaceDocument.Snapshot(data) else {
            return .unreadable("文件不是有效的 UTF-8 文本，为避免损坏内容，不能在这里编辑。")
        }
        return .text(snapshot)
    }

    private static func bytes(_ path: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: path)) }

    /// Replaces the file atomically, or throws `.changed` when it does not contain `expected`.
    /// A nil `expected` creates the file and never replaces an existing one.
    static func write(_ data: Data, to path: String, expecting expected: Data?) throws {
        let folder = (path as NSString).deletingLastPathComponent
        let temporary = (folder as NSString).appendingPathComponent(".liny-\(UUID().uuidString).tmp")
        var info = stat()
        if let expected {
            guard stat(path, &info) == 0 else {
                if errno == ENOENT { throw Failure.changed }
                throw Failure.message("保存失败：" + reason(errno))
            }
            // A rename would succeed even for a read-only file.
            guard access(path, W_OK) == 0 else { throw Failure.message("保存失败，文件不可写：" + reason(errno)) }
            guard bytes(path) == expected else { throw Failure.changed }
        }

        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, expected == nil ? 0o644 : 0o600)
        guard descriptor >= 0 else { throw Failure.message("保存失败，无法写入所在文件夹：" + reason(errno)) }
        var keepTemporary = false
        defer { if !keepTemporary { unlink(temporary) } }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            throw Failure.message("保存失败：" + error.localizedDescription)
        }

        guard let expected else {
            if renamex_np(temporary, path, UInt32(RENAME_EXCL)) == 0 { return }
            let code = errno
            if code == EEXIST { throw Failure.changed }
            guard code == ENOTSUP || code == EINVAL else { throw Failure.message("保存失败：" + reason(code)) }
            var existing = stat()
            guard lstat(path, &existing) != 0 else { throw Failure.changed }
            guard rename(temporary, path) == 0 else { throw Failure.message("保存失败：" + reason(errno)) }
            return
        }

        // Best effort: some volumes do not support these attributes.
        _ = copyfile(path, temporary, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR))
        _ = chown(temporary, info.st_uid, info.st_gid)
        guard chmod(temporary, info.st_mode & 0o7777) == 0 else {
            throw Failure.message("保存失败，无法保留文件权限：" + reason(errno))
        }

        // Swapping keeps whatever was at the path at that instant, so a change made
        // after the check above is noticed and put back instead of being lost.
        if renamex_np(temporary, path, UInt32(RENAME_SWAP)) == 0 {
            if bytes(temporary) == expected { return }
            guard renamex_np(temporary, path, UInt32(RENAME_SWAP)) == 0 else {
                keepTemporary = true
                throw Failure.message("保存时文件被其他程序修改，对方的版本保留在：" + temporary)
            }
            // Something else may have been written between the two swaps.
            if bytes(temporary) != data {
                keepTemporary = true
                throw Failure.message("保存时文件被其他程序连续修改，另一份内容保留在：" + temporary)
            }
            throw Failure.changed
        }
        let code = errno
        if code == ENOENT { throw Failure.changed }
        guard code == ENOTSUP || code == EINVAL else { throw Failure.message("保存失败：" + reason(code)) }
        guard bytes(path) == expected else { throw Failure.changed }
        guard rename(temporary, path) == 0 else { throw Failure.message("保存失败：" + reason(errno)) }
    }
}

// MARK: - SwiftUI

struct WorkspaceEditorView: View {
    @ObservedObject var document: WorkspaceDocument
    @State private var comparing = false

    init(document: WorkspaceDocument) { _document = ObservedObject(wrappedValue: document) }

    var body: some View {
        VStack(spacing: 0) {
            if let reason = document.loadError {
                VStack(spacing: 10) {
                    Image(systemName: "doc.questionmark").font(.system(size: 28)).foregroundStyle(.secondary)
                    Text("无法打开「\(document.url.lastPathComponent)」").font(.headline)
                    Text(reason).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                toolbar
                Divider()
                notices
                WorkspaceEditorHost(document: document).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheet(isPresented: $comparing) {
            WorkspaceEditorComparison(document: document) { comparing = false }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(document.url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(document.url.path)
            if document.isDirty {
                Text("未保存").font(.caption).foregroundStyle(.orange).fixedSize()
            }
            Text(document.format).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 8)
            icon("arrow.uturn.backward", "撤销 ⌘Z") { document.undo() }
            icon("arrow.uturn.forward", "重做 ⇧⌘Z") { document.redo() }
            icon("magnifyingglass", "查找替换 ⌥⌘F") { document.find() }
            icon("text.quote", "引用选段到对话") { document.quote() }
            Toggle("自动保存", isOn: Binding(get: { document.autoSave }, set: { document.autoSave = $0 }))
                .toggleStyle(.checkbox).fixedSize().help("停止输入约 1 秒后自动保存")
            Button("保存") { document.save() }.disabled(!document.isDirty).help("保存 ⌘S").fixedSize()
        }
        .font(.system(size: 12)).controlSize(.small).padding(.horizontal, 12).frame(height: 36)
    }

    private func icon(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 18, height: 18) }
            .buttonStyle(.borderless).help(title).accessibilityLabel(Text(title))
    }

    @ViewBuilder private var notices: some View {
        switch document.conflict {
        case .changed:
            notice("文件已被其他程序修改，你的修改尚未保存。") {
                Button("载入磁盘版本") { document.loadDiskVersion() }.help("载入后可用撤销找回你的修改")
                Button("对比并处理…") { comparing = true }
            }
        case .missing:
            notice("文件已从磁盘删除或移走，当前内容仍保留在这里。") {
                Button("重新创建文件") { document.overwriteDiskVersion() }
            }
        case .unreadable(let reason):
            notice("磁盘上的文件已变化，暂时不能保存。" + reason) { EmptyView() }
        case nil:
            EmptyView()
        }
        if let error = document.saveError { notice(error) { EmptyView() } }
    }

    private func notice<Actions: View>(_ text: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 8)
            actions()
        }
        .font(.system(size: 12)).controlSize(.small).padding(.horizontal, 12).padding(.vertical, 7)
        .background(Color.orange.opacity(0.12))
    }
}

private struct WorkspaceEditorComparison: View {
    @ObservedObject var document: WorkspaceDocument
    let close: () -> Void
    @State private var rows: [WorkspaceDocument.Row]?

    private var disk: WorkspaceDocument.Snapshot? {
        if case .changed(let snapshot) = document.conflict { return snapshot }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("对比「\(document.url.lastPathComponent)」").font(.headline)
            HStack(spacing: 12) {
                Text("磁盘版本").frame(maxWidth: .infinity, alignment: .leading)
                Text("我的版本").frame(maxWidth: .infinity, alignment: .leading)
            }.font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            ScrollView {
                if disk == nil {
                    Text("冲突已不存在，可以关闭此窗口。").foregroundStyle(.secondary).padding(20)
                } else if let rows, rows.isEmpty {
                    Text("文字内容相同，只有 UTF-8 BOM 标记不同。").foregroundStyle(.secondary).padding(20)
                } else if let rows {
                    LazyVStack(spacing: 0) { ForEach(rows) { row($0) } }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            HStack {
                Button("稍后处理", action: close).keyboardShortcut(.cancelAction)
                Spacer()
                Button("载入磁盘版本") {
                    document.loadDiskVersion()
                    close()
                }.disabled(disk == nil).help("载入后可用撤销找回你的修改")
                Button("用我的版本覆盖", role: .destructive) {
                    document.overwriteDiskVersion()
                    close()
                }.disabled(disk == nil).help("磁盘上的其他修改会被替换")
            }
        }
        .padding(20).frame(minWidth: 760, idealWidth: 900, minHeight: 440, idealHeight: 600)
        .task(id: disk?.data) {
            rows = disk.map {
                WorkspaceDocument.compare(disk: $0.text, mine: NSString(string: document.textView.string))
            }
        }
    }

    @ViewBuilder private func row(_ row: WorkspaceDocument.Row) -> some View {
        if row.isGap {
            Text("⋯").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 3)
        } else {
            HStack(alignment: .top, spacing: 1) {
                side(row.oldNumber, row.old, row.same ? .clear : .red)
                side(row.newNumber, row.new, row.same ? .clear : .green)
            }
        }
    }

    private func side(_ number: Int?, _ text: String?, _ color: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number.map { String($0) } ?? "").foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
            Text(verbatim: text ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12, design: .monospaced)).padding(.vertical, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(text == nil ? Color.gray.opacity(0.08) : color.opacity(0.14))
    }
}

private struct WorkspaceEditorHost: NSViewRepresentable {
    let document: WorkspaceDocument
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> NSView { WorkspaceEditorContainer(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        let surface = document.surface
        let name: NSAppearance.Name = scheme == .dark ? .darkAqua : .aqua
        if surface.appearance?.name != name { surface.appearance = NSAppearance(named: name) }
        guard surface.superview !== view else { return }
        for old in view.subviews { old.removeFromSuperview() }
        surface.frame = view.bounds
        view.addSubview(surface)
    }
}

private final class WorkspaceEditorContainer: NSView {
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        for view in subviews { view.frame = bounds }
    }
}

// MARK: - AppKit

private enum WorkspaceEditorStyle {
    static let lineHeight: CGFloat = 20
    static let font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
    static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let text = tone(0x2D2E2B, 0xEAE8E6)
    static let faded = tone(0x71726D, 0x9E9FA6)
    static let rule = tone(0xE5E5E2, 0x353638)
    static let string = tone(0x2B6E4C, 0x9BD3AE)
    static let keyword = tone(0x98386C, 0xF09AC0)
    static let number = tone(0x2C5F9E, 0x9CC4F5)
    static let base: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.tabStops = []
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.defaultTabInterval = ("0" as NSString).size(withAttributes: [.font: font]).width * 4
        return [.font: font, .foregroundColor: text, .paragraphStyle: paragraph]
    }()

    private static func tone(_ light: Int, _ dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
        }
    }
}

private final class WorkspaceEditorSurface: NSView, NSTextViewDelegate {
    weak var document: WorkspaceDocument?
    let scroller = NSScrollView()
    let textView: WorkspaceEditorTextView
    private let storage = NSTextStorage()
    private let manager = NSLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 100_000, height: CGFloat.greatestFiniteMagnitude))
    private let gutter = WorkspaceEditorGutter()
    private let syntax: WorkspaceEditorSyntax?
    private var units: [UInt16] = []
    private var starts = [0]
    private static let chunk = 128
    /// Lexer state entering each block of lines. Later blocks are added when they become visible.
    private var blockStates: [WorkspaceEditorSyntax.State] = [.code]
    private var painted = Set<Int>()
    private var pendingLine: Int?
    private var viewportLocked = false

    init(filename: String) {
        syntax = WorkspaceEditorSyntax.named(filename)
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        textView = WorkspaceEditorTextView(frame: .zero, textContainer: container)
        super.init(frame: .zero)
        clipsToBounds = true
        textView.owner = self
        textView.delegate = self
        textView.isEditable = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        // Code must be stored exactly as typed.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.drawsBackground = false
        textView.insertionPointColor = WorkspaceEditorStyle.text
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = []
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.typingAttributes = WorkspaceEditorStyle.base
        textView.setAccessibilityLabel("代码编辑器")
        scroller.drawsBackground = false
        scroller.hasVerticalScroller = true
        scroller.hasHorizontalScroller = true
        scroller.autohidesScrollers = true
        scroller.automaticallyAdjustsContentInsets = false
        scroller.documentView = textView
        gutter.owner = self
        gutter.clipsToBounds = true
        addSubview(scroller)
        addSubview(gutter)
        for view in [scroller.contentView, textView] as [NSView] {
            view.postsFrameChangedNotifications = true
            view.postsBoundsChangedNotifications = true
            for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(viewportChanged), name: name, object: view)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    var lineEnding: String { document?.lineEnding ?? "\n" }

    /// Follows the file: tabs when some line already starts with one.
    var indentation: String {
        starts.contains { $0 < units.count && units[$0] == 9 } ? "\t" : "    "
    }

    // MARK: Content

    func load(_ text: String) {
        viewportLocked = true
        textView.isEditable = true
        textView.string = text
        storage.setAttributes(WorkspaceEditorStyle.base, range: NSRange(location: 0, length: storage.length))
        textView.typingAttributes = WorkspaceEditorStyle.base
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        viewportLocked = false
        reindex()
        textView.sizeToFit()
    }

    /// Replaces only the part that differs, so the caret and scroll position stay in place.
    func replaceText(with text: NSString) {
        let next = WorkspaceEditorFile.units(text)
        let shorter = min(units.count, next.count)
        var head = 0
        while head < shorter, units[head] == next[head] { head += 1 }
        if head == units.count, head == next.count { return }
        // Never cut through a surrogate pair or CRLF.
        if head > 0, units[head - 1] == 13 || (0xD800..<0xDC00).contains(units[head - 1]) { head -= 1 }
        var tail = 0
        while tail < shorter - head, units[units.count - 1 - tail] == next[next.count - 1 - tail] { tail += 1 }
        if tail > 0 {
            let first = next[next.count - tail]
            if first == 10 || (0xDC00..<0xE000).contains(first) { tail -= 1 }
        }
        let replacement = text.substring(with: NSRange(location: head, length: next.count - tail - head))
        textView.breakUndoCoalescing()
        textView.edit(NSRange(location: head, length: units.count - tail - head), replacement)
        textView.breakUndoCoalescing()
    }

    func textDidChange(_ notification: Notification) {
        reindex()
        document?.textChanged()
    }

    func undoManager(for view: NSTextView) -> UndoManager? { document?.undoManager }

    func textViewDidChangeSelection(_ notification: Notification) { gutter.needsDisplay = true }

    /// Colours above the first changed line stay valid.
    private func reindex() {
        let next = WorkspaceEditorFile.units(storage.mutableString)
        let shorter = min(units.count, next.count)
        var same = 0
        while same < shorter, units[same] == next[same] { same += 1 }
        let block = lineIndex(at: max(0, same - 1)) / Self.chunk
        let lineCount = starts.count
        units = next
        starts = WorkspaceEditorFile.lineStarts(next)
        if blockStates.count > block + 1 { blockStates.removeSubrange((block + 1)...) }
        painted = painted.filter { $0 < block }
        manager.allowsNonContiguousLayout = units.count > 200_000
        if starts.count != lineCount { needsLayout = true }
        viewportChanged()
    }

    /// Zero-based index of the line containing a UTF-16 offset.
    private func lineIndex(at offset: Int) -> Int {
        var low = 0
        var high = starts.count
        while high - low > 1 {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle } else { high = middle }
        }
        return low
    }

    // MARK: Layout and scrolling

    func goTo(line: Int) {
        let index = min(max(1, line), starts.count) - 1
        textView.setSelectedRange(NSRange(location: starts[index], length: 0))
        pendingLine = index
        needsLayout = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        viewportLocked = true
        defer {
            viewportLocked = false
            viewportChanged()
        }
        super.layout()
        let digits = CGFloat(max(3, String(starts.count).count))
        let digit = ("0" as NSString).size(withAttributes: [.font: WorkspaceEditorStyle.numberFont]).width
        let width = ceil(digits * digit) + 22
        gutter.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
        scroller.frame = NSRect(x: width, y: 0, width: max(0, bounds.width - width), height: bounds.height)
        let content = scroller.contentSize
        if textView.minSize != content {
            textView.minSize = content
            textView.sizeToFit()
        }
        guard let target = pendingLine, content.width > 0, content.height > 0 else { return }
        pendingLine = nil
        reveal(target)
        // Non-contiguous layout starts from estimated positions; settle once they are refined.
        if manager.allowsNonContiguousLayout {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingLine == nil else { return }
                self.reveal(target)
            }
        }
    }

    private func reveal(_ target: Int) {
        let index = min(target, starts.count - 1)
        textView.scrollRangeToVisible(NSRange(location: min(starts[index], storage.length), length: 0))
        guard let y = baseline(ofLine: index) else { return }
        let clip = scroller.contentView
        let origin = NSPoint(x: 0, y: index == 0 ? 0 : y - clip.bounds.height / 3)
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        scroller.reflectScrolledClipView(clip)
    }

    /// Baseline of a line in text view coordinates.
    func baseline(ofLine index: Int) -> CGFloat? {
        let top = textView.textContainerOrigin.y
        if starts[index] < storage.length {
            let glyph = manager.glyphIndexForCharacter(at: starts[index])
            let fragment = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            return top + fragment.minY + manager.location(forGlyphAt: glyph).y
        }
        if storage.length > 0 {
            manager.ensureLayout(forCharacterRange: NSRange(location: storage.length - 1, length: 1))
        }
        let extra = manager.extraLineFragmentRect
        guard extra.height > 0 || storage.length == 0 else { return nil }
        return top + extra.minY + WorkspaceEditorStyle.lineHeight + WorkspaceEditorStyle.font.descender
    }

    func visibleLines() -> ClosedRange<Int> {
        guard storage.length > 0 else { return 0...0 }
        let visible = scroller.documentVisibleRect
        let top = textView.textContainerOrigin.y
        func lineAt(_ y: CGFloat) -> Int {
            let glyph = manager.glyphIndex(for: NSPoint(x: 0, y: max(0, y - top)), in: container)
            return lineIndex(at: manager.characterIndexForGlyph(at: glyph))
        }
        let first = lineAt(visible.minY)
        var last = max(first, lineAt(visible.maxY))
        // The empty line after a final newline owns no glyph.
        if last == starts.count - 2, starts[last + 1] == storage.length { last += 1 }
        return first...last
    }

    @objc private func viewportChanged() {
        gutter.needsDisplay = true
        // AppKit can resize the view in the middle of an edit, before the line index is rebuilt.
        guard !viewportLocked, pendingLine == nil, let syntax, units.count == storage.length,
            scroller.contentSize.height > 0
        else { return }
        viewportLocked = true
        defer { viewportLocked = false }
        let lines = visibleLines()
        let chunk = Self.chunk
        for block in (lines.lowerBound / chunk)...(lines.upperBound / chunk) where painted.insert(block).inserted {
            while blockStates.count <= block { advance(blockStates.count - 1, syntax, colour: false) }
            advance(block, syntax, colour: true)
        }
    }

    private func advance(_ block: Int, _ syntax: WorkspaceEditorSyntax, colour: Bool) {
        let first = block * Self.chunk
        let limit = min(first + Self.chunk, starts.count)
        let end = limit < starts.count ? starts[limit] : units.count
        var state = blockStates[block]
        let manager = self.manager
        if colour {
            manager.removeTemporaryAttribute(
                .foregroundColor, forCharacterRange: NSRange(location: starts[first], length: end - starts[first]))
        }
        let apply: (Int, Int, NSColor) -> Void = { from, to, color in
            manager.addTemporaryAttribute(
                .foregroundColor, value: color, forCharacterRange: NSRange(location: from, length: to - from))
        }
        for index in first..<limit {
            let range = starts[index]..<(index + 1 < starts.count ? starts[index + 1] : units.count)
            // Minified lines stay plain.
            syntax.scan(units, range, &state, emit: colour && range.count <= 10_000 ? apply : nil)
        }
        if blockStates.count == block + 1 { blockStates.append(state) }
    }

    // MARK: Actions

    var selectedLines: ClosedRange<Int> {
        let range = textView.selectedRange()
        return lineIndex(at: range.location)...lineIndex(at: max(range.location, NSMaxRange(range) - 1))
    }

    func quotedRanges() -> [(first: Int, last: Int, text: String)] {
        var ranges = textView.selectedRanges.map { $0.rangeValue }.filter { $0.length > 0 }
        if ranges.isEmpty {
            let line = lineIndex(at: textView.selectedRange().location)
            let end = line + 1 < starts.count ? starts[line + 1] : storage.length
            ranges = [NSRange(location: starts[line], length: end - starts[line])]
        }
        return ranges.map { range in
            (
                lineIndex(at: range.location) + 1,
                lineIndex(at: max(range.location, NSMaxRange(range) - 1)) + 1,
                storage.mutableString.substring(with: range)
            )
        }
    }

    func selectLine(at point: NSPoint) {
        guard storage.length > 0 else { return }
        let y = max(0, point.y - textView.textContainerOrigin.y)
        var index = starts.count - 1
        if !manager.extraLineFragmentRect.contains(NSPoint(x: 0, y: y)) {
            let glyph = manager.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
            index = lineIndex(at: manager.characterIndexForGlyph(at: glyph))
        }
        let end = index + 1 < starts.count ? starts[index + 1] : storage.length
        window?.makeFirstResponder(textView)
        textView.setSelectedRange(NSRange(location: starts[index], length: end - starts[index]))
    }

    func find(_ action: NSTextFinder.Action) {
        if action == .showFindInterface || action == .showReplaceInterface { window?.makeFirstResponder(textView) }
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        textView.performTextFinderAction(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        // The find bar is inside this view as well, but keeps its own undo.
        if let document, let focus = window?.firstResponder as? NSView, focus.isDescendant(of: self) {
            switch (key, flags) {
            case ("s", [.command]):
                document.save()
                return true
            case ("f", [.command]):
                find(.showFindInterface)
                return true
            case ("f", [.command, .option]):
                find(.showReplaceInterface)
                return true
            case ("g", [.command]):
                find(.nextMatch)
                return true
            case ("g", [.command, .shift]):
                find(.previousMatch)
                return true
            case ("z", [.command]) where focus === textView && !textView.hasMarkedText():
                document.undo()
                return true
            case ("z", [.command, .shift]) where focus === textView && !textView.hasMarkedText():
                document.redo()
                return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class WorkspaceEditorTextView: NSTextView {
    weak var owner: WorkspaceEditorSurface?

    // MARK: Editing

    /// An undoable programmatic change.
    func edit(_ range: NSRange, _ text: String) {
        guard let textStorage, shouldChangeText(in: range, replacementString: text) else { return }
        textStorage.replaceCharacters(
            in: range, with: NSAttributedString(string: text, attributes: WorkspaceEditorStyle.base))
        didChangeText()
    }

    /// Typing, paste, drop and services all end here. Only the inserted text gets the file's
    /// line ending; everything already in the file keeps its own.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        guard text.utf16.contains(where: { $0 == 10 || $0 == 13 }) else {
            return super.insertText(string, replacementRange: replacementRange)
        }
        let plain = text.replacingOccurrences(of: "\r\n", with: "\n", options: .literal)
            .replacingOccurrences(of: "\r", with: "\n", options: .literal)
        let ending = owner?.lineEnding ?? "\n"
        super.insertText(
            ending == "\n" ? plain : plain.replacingOccurrences(of: "\n", with: ending, options: .literal),
            replacementRange: replacementRange)
    }

    private func insert(_ text: String) {
        insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard isEditable, let text = pboard.string(forType: .string) else { return false }
        breakUndoCoalescing()
        insert(text)
        breakUndoCoalescing()
        return true
    }

    override func insertNewline(_ sender: Any?) {
        guard let text = textStorage?.mutableString else { return }
        let caret = selectedRange().location
        let start = text.lineRange(for: NSRange(location: caret, length: 0)).location
        var end = start
        while end < caret, [9, 32].contains(text.character(at: end)) { end += 1 }
        insert("\n" + text.substring(with: NSRange(location: start, length: end - start)))
    }

    // The defaults could insert U+2028 or a bare LF.
    override func insertLineBreak(_ sender: Any?) { insertNewline(sender) }
    override func insertParagraphSeparator(_ sender: Any?) { insertNewline(sender) }
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) { insertNewline(sender) }

    override func insertTab(_ sender: Any?) {
        let range = selectedRange()
        let text = textStorage?.mutableString.substring(with: range) ?? ""
        if text.utf16.contains(where: { $0 == 10 || $0 == 13 }) {
            shiftLines(outdent: false)
        } else {
            insert(owner?.indentation ?? "    ")
        }
    }

    override func insertBacktab(_ sender: Any?) { shiftLines(outdent: true) }

    private func shiftLines(outdent: Bool) {
        guard isEditable, let text = textStorage?.mutableString else { return }
        let range = text.lineRange(for: selectedRange())
        let unit = owner?.indentation ?? "    "
        let original = text.substring(with: range)
        var result = ""
        var location = range.location
        while location < NSMaxRange(range) {
            let line = text.lineRange(for: NSRange(location: location, length: 0))
            location = NSMaxRange(line)
            let first = text.character(at: line.location)
            var content = line
            if outdent {
                var count = 0
                if first == 9 {
                    count = 1
                } else {
                    while count < min(4, line.length), text.character(at: line.location + count) == 32 { count += 1 }
                }
                content = NSRange(location: line.location + count, length: line.length - count)
            } else if first != 10, first != 13 {
                result += unit
            }
            result += text.substring(with: content)
        }
        guard result.utf16.count != original.utf16.count else { return }
        let caretOnly = selectedRange().length == 0
        let caret = max(range.location, selectedRange().location + result.utf16.count - range.length)
        breakUndoCoalescing()
        edit(range, result)
        breakUndoCoalescing()
        setSelectedRange(
            caretOnly
                ? NSRange(location: caret, length: 0)
                : NSRange(location: range.location, length: result.utf16.count))
    }

    // MARK: CRLF stays one unit

    private func splitsLineEnding(_ location: Int) -> Bool {
        guard let text = textStorage?.mutableString, location > 0, location < text.length else { return false }
        return text.character(at: location) == 10 && text.character(at: location - 1) == 13
    }

    override func setSelectedRanges(
        _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting stillSelectingFlag: Bool
    ) {
        let previous = selectedRange().location
        let whole = ranges.map { value -> NSValue in
            let range = value.rangeValue
            var start = range.location
            var end = NSMaxRange(range)
            if range.length == 0 {
                if splitsLineEnding(start) { start += previous < start ? 1 : -1 }
                end = start
            } else {
                if splitsLineEnding(start) { start -= 1 }
                if splitsLineEnding(end) { end += 1 }
            }
            return NSValue(range: NSRange(location: start, length: end - start))
        }
        super.setSelectedRanges(whole, affinity: affinity, stillSelecting: stillSelectingFlag)
    }

    override func deleteBackward(_ sender: Any?) {
        let range = selectedRange()
        guard isEditable, range.length == 0, !hasMarkedText(), splitsLineEnding(range.location - 1) else {
            return super.deleteBackward(sender)
        }
        edit(NSRange(location: range.location - 2, length: 2), "")
        setSelectedRange(NSRange(location: range.location - 2, length: 0))
    }

    override func deleteForward(_ sender: Any?) {
        let range = selectedRange()
        guard isEditable, range.length == 0, !hasMarkedText(), splitsLineEnding(range.location + 1) else {
            return super.deleteForward(sender)
        }
        edit(NSRange(location: range.location, length: 2), "")
        setSelectedRange(range)
    }

    // MARK: Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = super.menu(for: event)?.copy() as? NSMenu else { return nil }
        let item = NSMenuItem(title: "引用选段到对话", action: #selector(quoteSelection), keyEquivalent: "")
        item.target = self
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    @objc private func quoteSelection() { owner?.document?.quote() }
}

private final class WorkspaceEditorGutter: NSView {
    weak var owner: WorkspaceEditorSurface?
    override var isFlipped: Bool { true }

    override func scrollWheel(with event: NSEvent) { owner?.scroller.scrollWheel(with: event) }

    override func mouseDown(with event: NSEvent) {
        guard let owner else { return }
        owner.selectLine(at: owner.textView.convert(event.locationInWindow, from: nil))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let owner else { return }
        WorkspaceEditorStyle.rule.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
        // The find bar shrinks the clip view; keep numbers out of that strip.
        let clip = owner.scroller.contentView
        let area = convert(clip.bounds, from: clip)
        NSBezierPath(rect: NSRect(x: 0, y: area.minY, width: bounds.width, height: area.height)).addClip()
        let current = owner.selectedLines
        let font = WorkspaceEditorStyle.numberFont
        for index in owner.visibleLines() {
            guard let baseline = owner.baseline(ofLine: index) else { continue }
            let label = String(index + 1) as NSString
            let color = current.contains(index) ? WorkspaceEditorStyle.text : WorkspaceEditorStyle.faded
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let y = convert(NSPoint(x: 0, y: baseline), from: owner.textView).y - font.ascender
            let x = bounds.maxX - 11 - label.size(withAttributes: attributes).width
            label.draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
        }
    }
}

// MARK: - Highlighting

/// Small line-oriented lexer. Unknown file types stay plain; regex literals and interpolation are not parsed.
private struct WorkspaceEditorSyntax {
    enum State {
        case code
        case comment(depth: Int)
        case string(quote: UInt16, count: Int)
    }

    var keywords: Set<String>
    var hash = false  // "#" comments instead of "//" and "/* */"
    var lineComments = true
    var nested = false
    var triple = false
    var backtick = false
    var apostrophe = true

    init(_ words: String) { keywords = Set(words.split(separator: " ").map(String.init)) }

    static func named(_ filename: String) -> WorkspaceEditorSyntax? {
        let name = filename.lowercased()
        let suffix = (name as NSString).pathExtension
        var result: WorkspaceEditorSyntax
        switch suffix.isEmpty ? name : suffix {
        case "swift":
            result = Self(
                "actor any as async await break case catch class continue default defer deinit do else enum extension "
                    + "false fileprivate final for func guard if import in init inout internal is lazy let mutating "
                    + "nil override private protocol public repeat return self Self some static struct subscript "
                    + "super switch throw throws true try typealias unowned var weak where while")
            result.nested = true
            result.triple = true
            result.apostrophe = false
        case "py", "pyi":
            result = Self(
                "False None True and as assert async await break class continue def del elif else except finally for "
                    + "from global if import in is lambda nonlocal not or pass raise return try while with yield")
            result.hash = true
            result.triple = true
        case "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts":
            result = Self(
                "abstract any as async await boolean break case catch class const continue default delete do else enum "
                    + "export extends false finally for from function if implements import in instanceof interface let "
                    + "new null number of private protected public readonly return static string super switch this "
                    + "throw true try type typeof undefined var void while yield")
            result.backtick = true
        case "json", "jsonc", "jsonl":
            result = Self("true false null")
        case "css":
            result = Self("important inherit initial none auto")
            result.lineComments = false
        case "c", "h", "m", "mm", "cc", "cpp", "hpp", "cs", "java", "kt", "go", "rs", "php":
            result = Self(
                "as async auto await bool boolean break byte case catch char class const continue default defer do "
                    + "double else enum extends extern false final finally float fn for func fun function go if impl "
                    + "implements import in int interface let long loop match mod mut namespace new nil null nullptr "
                    + "override package private protected pub public range return self static string struct super "
                    + "switch template this throw trait true try type typedef unsafe unsigned use using val var void "
                    + "while")
            result.backtick = suffix == "go"
            result.apostrophe = suffix != "rs"
        case "sh", "bash", "zsh", "rb", "pl", "pm", "yaml", "yml", "toml", "makefile", "dockerfile":
            result = Self(
                "begin case class def do done elif else elsif end esac exit export false fi for function if in local "
                    + "module my nil null return self set sub then true unless until while")
            result.hash = true
        default:
            return nil
        }
        return result
    }

    /// Scans one line, carrying multi-line comments and strings over in `state`.
    func scan(_ units: [UInt16], _ range: Range<Int>, _ state: inout State, emit: ((Int, Int, NSColor) -> Void)?) {
        let end = range.upperBound
        var i = range.lowerBound
        func pair(_ a: UInt16, _ b: UInt16) -> Bool { i + 1 < end && units[i] == a && units[i + 1] == b }
        func run(_ unit: UInt16, _ count: Int, _ at: Int) -> Bool {
            at + count <= end && (at..<(at + count)).allSatisfy { units[$0] == unit }
        }
        func closing(_ quote: UInt16, _ count: Int, from start: Int) -> Int? {
            var at = start
            while at < end {
                if units[at] == quote && (count == 1 || run(quote, count, at)) { return at + count }
                at += units[at] == 92 ? 2 : 1
            }
            return nil
        }
        func isWord(_ unit: UInt16) -> Bool {
            (48...57).contains(unit) || (65...90).contains(unit) || (97...122).contains(unit) || unit == 95
                || unit == 36 || unit >= 128
        }
        while i < end {
            let start = i
            switch state {
            case .comment(var depth):
                while i < end, depth > 0 {
                    if pair(42, 47) {
                        depth -= 1
                        i += 2
                    } else if nested, pair(47, 42) {
                        depth += 1
                        i += 2
                    } else {
                        i += 1
                    }
                }
                state = depth > 0 ? .comment(depth: depth) : .code
                emit?(start, i, WorkspaceEditorStyle.faded)
            case .string(let quote, let count):
                let close = closing(quote, count, from: i)
                if close != nil { state = .code }
                i = close ?? end
                emit?(start, i, WorkspaceEditorStyle.string)
            case .code:
                let unit = units[i]
                let previous: UInt16 = i > range.lowerBound ? units[i - 1] : 32
                // In shell, `$#`, `${#x}` and `a#b` are not comments.
                if hash ? unit == 35 && !isWord(previous) && previous != 123 : lineComments && pair(47, 47) {
                    emit?(i, end, WorkspaceEditorStyle.faded)
                    return
                } else if !hash, pair(47, 42) {
                    i += 2
                    state = .comment(depth: 1)
                    emit?(start, i, WorkspaceEditorStyle.faded)
                } else if unit == 34 || (apostrophe && unit == 39) || (backtick && unit == 96) {
                    let count = triple && run(unit, 3, i) ? 3 : 1
                    if count == 3 || unit == 96 {
                        i += count
                        state = .string(quote: unit, count: count)
                        emit?(start, i, WorkspaceEditorStyle.string)
                    } else if let close = closing(unit, 1, from: i + 1) {
                        i = close
                        emit?(start, i, WorkspaceEditorStyle.string)
                    } else {
                        i += 1  // Unclosed, probably an apostrophe.
                    }
                } else if isWord(unit) {
                    while i < end, isWord(units[i]) { i += 1 }
                    guard let emit else { continue }
                    if (48...57).contains(unit) {
                        emit(start, i, WorkspaceEditorStyle.number)
                    } else if previous != 46, i - start <= 15,
                        keywords.contains(String(decoding: units[start..<i], as: UTF16.self))
                    {
                        emit(start, i, WorkspaceEditorStyle.keyword)
                    }
                } else {
                    i += 1
                }
            }
        }
    }
}

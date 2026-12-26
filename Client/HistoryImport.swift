import AppKit
import Foundation

/// The library retains only the source key. Transcript text belongs to the local snapshot.
struct HistoryOrigin: Codable, Equatable, Sendable {
    let source, native: String
    let count: Int
    let partial: Bool
    let hasAssistant: Bool
    var key: String { source + "/" + native }
    var label: String { source == "codex" ? "Codex" : AgentInfo.name(source) }
}

struct ImportedMessage: Decodable, Sendable, Equatable {
    enum Role: String, Decodable, Sendable { case user, assistant }
    let role: Role
    let text: String
}

struct ImportedTranscript: Decodable, Sendable {
    let source, native: String
    let messages: [ImportedMessage]

    static func read(root: URL, sid: String, origin: HistoryOrigin) throws -> [ImportedMessage] {
        guard sid.utf8.count == 32, sid.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw CocoaError(.fileReadInvalidFileName) }
        let file = root.appendingPathComponent("Imported").appendingPathComponent(sid + ".json")
        let transcript = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file, options: .mappedIfSafe))
        guard transcript.source == origin.source, transcript.native == origin.native,
            transcript.messages.count == origin.count
        else { throw CocoaError(.fileReadCorruptFile) }
        return transcript.messages
    }
}

struct HistoryBatch {
    let path: String
    let queue: [DiscoveredSession]
    var ticket = Identity.new()
    var processed = 0
    var opened: String?
    var added = 0
    var reused = 0
    var failures = 0
    var lastIssue: String?
    var stopping = false
    var active: DiscoveredSession { queue[processed] }
}

extension Workspace {
    func historyCopy(_ row: DiscoveredSession, in path: String) -> String? {
        guard let pid = library.projects.first(where: { $0.path == path })?.id else { return nil }
        return library.sessions.first(where: { $0.pid == pid && $0.imported?.key == row.id })?.id
    }

    func chooseHistoryFolder(_ rows: [DiscoveredSession]) {
        let panel = NSOpenPanel()
        panel.title = "选择导入会话所属的本机项目"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "导入到此项目"
        if panel.runModal() == .OK, let folder = panel.url { beginHistory(rows, into: folder) }
    }

    /// One project per batch. An unavailable remote directory never resolves
    /// against a similarly named folder on this Mac.
    func beginHistory(_ rows: [DiscoveredSession], into target: URL?) {
        guard historyImport == nil else { return }
        var ids = Set<String>()
        let unique = rows.filter { isEnabled($0.source) && !$0.isProject && ids.insert($0.id).inserted }
        guard !unique.isEmpty else { return }
        let url = (target ?? Identity.chat).resolvingSymlinksInPath().standardizedFileURL
        do {
            if target == nil {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700])
            }
            let root = Identity.root.resolvingSymlinksInPath().standardizedFileURL.path
            guard url.isFileURL, try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
                url.path != "/", url.path != root, !root.hasPrefix(url.path + "/"),
                !url.path.hasPrefix(root + "/") || url.path == Identity.chat.resolvingSymlinksInPath().path
            else { throw CocoaError(.fileReadInvalidFileName) }
        } catch {
            importReport = "这个目录无法作为项目。可选择其他本机文件夹，或导入自由对话。"
            return
        }
        guard ready else {
            importReport = "本地服务正在连接，请稍后重试。"
            return
        }
        importReport = nil
        advanceHistory(HistoryBatch(path: url.path, queue: unique))
    }

    private func advanceHistory(_ initial: HistoryBatch) {
        var batch = initial
        while batch.processed < batch.queue.count && !batch.stopping {
            let row = batch.active
            if let sid = historyCopy(row, in: batch.path) {
                batch.opened = batch.opened ?? sid
                batch.reused += 1
                batch.processed += 1
                continue
            }
            batch.ticket = Identity.new()
            historyImport = batch
            bridge.post([
                "op": "importHistory", "source": row.source, "native": row.native,
                "sid": batch.ticket, "project": batch.path,
            ])
            return
        }
        historyImport = nil
        var parts = [String]()
        if batch.added > 0 { parts.append("已导入 \(batch.added) 条会话") }
        if batch.reused > 0 { parts.append("已有 \(batch.reused) 条") }
        if batch.failures > 0 { parts.append("跳过 \(batch.failures) 条") }
        if batch.stopping { parts.append("已停止") }
        if let issue = batch.lastIssue { parts.append(issue) }
        let report = parts.joined(separator: " · ")
        importReport = report
        if discoveryOpen, !batch.stopping, let sid = batch.opened {
            discoveryOpen = false
            select(sid)
        }
        if !discoveryOpen && (batch.queue.count > 1 || batch.failures > 0) { tell(report) }
    }

    func acceptHistory(_ event: Event) {
        guard var batch = historyImport, event.ticket == batch.ticket else { return }
        let row = batch.active
        if let origin = event.imported, origin.count > 0, origin.key == row.id {
            let previous = library
            let pid = register(batch.path)
            var options = preset(row.source)
            if batch.path == Identity.chat.path { options.mode = .ask }
            let thread = Conversation(
                id: batch.ticket, pid: pid, label: row.title,
                updated: row.updated > 0 ? row.updated : Date.now.timeIntervalSince1970,
                options: options, imported: origin)
            library.sessions.append(thread)
            if save() {
                refineImportedTitles([thread])
                batch.opened = batch.opened ?? thread.id
                batch.added += 1
            } else {
                library = previous
                batch.stopping = true
                batch.failures += 1
                batch.lastIssue = "未能保存项目。"
            }
        } else {
            batch.failures += 1
            batch.lastIssue = event.message ?? "未能读取原会话。"
        }
        batch.processed += 1
        advanceHistory(batch)
    }
}

extension Workspace {
    /// Most imports already have a title from their source. Only read the local transcript for
    /// placeholders and ID-like labels, off the main thread and one at a time.
    @discardableResult
    func refineImportedTitles(_ sessions: [Conversation]) -> Task<Void, Never>? {
        let candidates = sessions.filter {
            $0.imported != nil && $0.titleSource == nil && ConversationTitle.needsTopic($0.label)
        }
        guard !candidates.isEmpty else { return nil }
        let root = Identity.root
        return Task { [weak self] in
            let suggestions = await Task.detached(priority: .utility) {
                candidates.compactMap { item -> Conversation? in
                    guard let origin = item.imported,
                        let messages = try? ImportedTranscript.read(root: root, sid: item.id, origin: origin)
                    else { return nil }
                    let prompts = messages.lazy.filter { $0.role == .user }.map(\.text)
                    guard ConversationTitle.isSourceLabel(item.label, native: origin.native, first: prompts.first)
                    else { return nil }
                    var result = item
                    result.importedLabel = item.label
                    result.label = ""
                    for prompt in prompts {
                        result.suggestTitle(prompt)
                        if result.titleSource == .automatic { break }
                    }
                    if result.label.isEmpty {
                        result.label = origin.label + " 导入对话"
                        result.titleSource = .provisional
                    }
                    return result
                }
            }.value
            guard let self, !self.closing, !suggestions.isEmpty else { return }
            var current = self.library.sessions
            let indices = Dictionary(current.indices.map { (current[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            var changed = false
            for var item in suggestions {
                guard let i = indices[item.id], current[i].titleSource == nil,
                    current[i].imported == item.imported, current[i].label == item.importedLabel
                else { continue }
                item.restoreTitle(from: self.turns[item.id] ?? [], pending: self.library.pending.filter { $0.sid == item.id })
                current[i].importedLabel = item.importedLabel
                current[i].label = item.label
                current[i].titleSource = item.titleSource
                changed = true
            }
            if changed { self.library.sessions = current }
        }
    }
}

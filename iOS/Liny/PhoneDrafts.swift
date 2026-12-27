import CryptoKit
import Foundation

enum ManualTaskFlow: String, CaseIterable, Codable {
    case parallel, synthesis, relay, review
}

// Persist the editor, including unfinished fields and inactive choices. A wire
// Submission intentionally strips these and cannot reconstruct the form.
struct NewTaskDraft: Codable, Equatable {
    private(set) var pid: String
    var prompt = ""
    var selection: NSRange?
    var imageDraft = PhoneImageDraft()
    // Keep the preview and its revision together while the Mac refreshes the catalog.
    var teamPreset: TeamPreset?
    var targets: [Target]
    var flow = ManualTaskFlow.parallel
    var collaborators: [Target] = []
    // nil means an ordinary task. An empty command is an unfinished goal, never a silent downgrade.
    var goalCommand: String?
    var sessionRefs: [SessionReference] = []
    var auto: Bool
    var explicitModes: Set<String> = []
    // Once edited, a value stays manual even if another project's defaults happen to match.
    private struct Defaults: Codable, Equatable {
        var targets: [Target]?
        var auto: Bool?
        var explicitModes: Set<String>
    }
    private var inherited: Defaults

    var isPristine: Bool {
        prompt.isEmpty && imageDraft.isEmpty && teamPreset == nil && flow == .parallel
            && collaborators.isEmpty && goalCommand == nil && sessionRefs.isEmpty
            && auto == inherited.auto && targets == inherited.targets && explicitModes == inherited.explicitModes
    }

    init(catalog: Catalog, projectID: String? = nil) {
        let current = catalog.sessions.first { $0.id == catalog.selected }
        let project = projectID ?? catalog.projects.first { $0.id == current?.pid }?.id ?? "scratch"
        let selected: Session?
        if let projectID, current?.pid != projectID {
            // Mac may put an older pinned conversation first.
            selected = catalog.sessions.lazy.filter { $0.pid == projectID }.max { $0.updated < $1.updated }
        } else {
            selected = current?.pid == project ? current : nil
        }
        pid = project
        auto = selected?.auto ?? true
        if let session = selected, session.botID.isEmpty,
            catalog.providers.contains(where: { $0.id == session.provider })
        {
            targets = [session.target]
            // Fast applies only to the conversation in which it was selected.
            targets[0].codexFast = nil
            explicitModes.insert(session.target.id)
        } else if let bot = catalog.bots.first(where: { $0.id == selected?.botID }) {
            targets = [bot.target]
        } else if let first = catalog.providers.first(where: \.available) ?? catalog.providers.first {
            targets = [Target(provider: first.id, mode: first.mode(preferring: project == "scratch" ? "ask" : "agent"))]
        } else {
            targets = []
        }
        inherited = Defaults(targets: targets, auto: auto, explicitModes: explicitModes)
    }

    // An old outbox has the submitted settings but no separate editor. Use the
    // saved revision of a template, even when the catalog advertises a new one.
    init(recovering request: Submission, flow: String?, catalog: Catalog?) {
        pid = request.pid
        prompt = request.prompt
        auto = request.auto
        targets = request.targets
        collaborators = request.collaborators ?? []
        goalCommand = request.goalCommand
        sessionRefs = request.sessionRefs ?? []
        imageDraft.items = request.images ?? []
        self.flow = ManualTaskFlow(rawValue: request.teamFlow ?? "") ?? .parallel
        inherited = Defaults(targets: nil, auto: nil, explicitModes: [])
        if let reference = request.teamPreset {
            teamPreset = catalog?.preset(matching: reference)
                ?? TeamPreset(
                    id: reference.id, name: "原分工模板", revision: reference.revision,
                    flow: flow ?? "", summary: "原模板预览未保存，可在分工模板中重新查看。", members: [])
        }
        var slots = Set<String>()
        for index in targets.indices {
            if !slots.insert(targets[index].id).inserted { targets[index].slotID = UUID().uuidString }
        }
        explicitModes = Set(targets.map(\.id))
    }

    mutating func chooseProject(_ id: String, in catalog: Catalog) {
        guard id != pid else { return }
        let next = NewTaskDraft(catalog: catalog, projectID: id)
        // Replace defaults from the previous project, preserving the user's edits and parallel team.
        if auto == inherited.auto {
            auto = next.auto
            inherited.auto = next.auto
        } else {
            inherited.auto = nil
        }
        if targets == inherited.targets && collaborators.isEmpty {
            targets = next.targets
            explicitModes = next.explicitModes
            inherited.targets = next.targets
            inherited.explicitModes = next.explicitModes
        } else {
            inherited.targets = nil
            let preferred = id == "scratch" ? "ask" : "agent"
            for index in targets.indices
            where targets[index].botID.isEmpty && !explicitModes.contains(targets[index].id) {
                let provider = catalog.providers.first { $0.id == targets[index].provider }
                targets[index].mode = provider?.mode(preferring: preferred) ?? preferred
            }
        }
        pid = id
    }
}

enum PhoneDraftID: Hashable, Codable {
    case task(String)
    case reply(String)
    case question(QuestionKey)
    case crew(String)
}

struct ReplyDraft: Codable {
    var text: String?
    var selection: NSRange?
    var options: ReplyOptions?
    var defaults: ReplyOptions?
    var members: [Target]?
    var refs: [SessionReference]?
    var goal: String?
    var images: PhoneImageDraft?

    var isEmpty: Bool {
        (text ?? "").isEmpty && options == nil && members?.isEmpty != false && refs?.isEmpty != false
            && goal == nil && images?.isEmpty != false
    }
}

struct PhoneDraft: Codable {
    enum Content: Codable {
        case task(NewTaskDraft)
        case reply(String, ReplyDraft)
        case question(QuestionKey, String, PhoneQuestion?)
        case crew(String, String)

        var id: PhoneDraftID {
            switch self {
            case .task(let value): .task(value.pid)
            case .reply(let sid, _): .reply(sid)
            case .question(let key, _, _): .question(key)
            case .crew(let key, _): .crew(key)
            }
        }

        var images: PhoneImageDraft? {
            switch self {
            case .task(let value): value.imageDraft
            case .reply(_, let value): value.images
            default: nil
            }
        }
    }

    let revision: UUID
    let edited: Date
    let content: Content
    // Optional for drafts written before offline titles were available.
    var origin: Origin?

    // A label for this editor only. Never archive a Catalog, Session or transcript.
    struct Origin: Codable, Hashable {
        let pid: String
        let project: String
        let thread: String?

        init?(id: PhoneDraftID, catalog: Catalog?, current: Session?) {
            guard let catalog else { return nil }
            switch id {
            case .task(let pid):
                self.pid = pid
                thread = nil
            case .reply(let sid):
                guard let session = current?.id == sid ? current : catalog.sessions.first(where: { $0.id == sid })
                else { return nil }
                pid = session.pid
                thread = String(session.displayTitle.prefix(100))
            default: return nil
            }
            project = catalog.projectLabel(pid)
        }
    }
}

// One atomic file per editor. A keystroke in one conversation never serializes
// the other drafts, the entire catalog, image bytes or the Keychain outbox.
// The scope follows the paired device across relay/LAN address changes.
final class PhoneDraftArchive {
    private var unreadableFiles = Set<String>()
    private var listingFailed = false
    private var writableFiles = Set<String>()
    private let directory: URL
    private let key: SymmetricKey

    init(token: String, root: URL) {
        let secret = SymmetricKey(data: Data(token.utf8))
        key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: secret, info: Data("Liny local drafts v1".utf8), outputByteCount: 32)
        let scope = Self.name(Data("paired device".utf8), key: key)
        directory = root.appendingPathComponent(scope, isDirectory: true)
    }

    private static func name(_ data: Data, key: SymmetricKey) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key)).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
    }

    private func file(_ id: PhoneDraftID) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return directory.appendingPathComponent(Self.name(try encoder.encode(id), key: key))
            .appendingPathExtension("draft")
    }

    func read() throws -> (values: [PhoneDraft], damaged: Bool) {
        let manager = FileManager.default
        let files: [URL]
        do {
            files = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            listingFailed = false
            return ([], false)
        } catch {
            listingFailed = true
            throw error
        }
        listingFailed = false
        unreadableFiles.removeAll()
        var drafts: [PhoneDraft] = []
        for url in files where url.pathExtension == "draft" {
            do {
                let box = try AES.GCM.SealedBox(combined: Data(contentsOf: url))
                let bytes = try AES.GCM.open(box, using: key)
                let draft = try PropertyListDecoder().decode(PhoneDraft.self, from: bytes)
                guard try file(draft.content.id).lastPathComponent == url.lastPathComponent else {
                    unreadableFiles.insert(url.lastPathComponent)
                    continue
                }
                drafts.append(draft)
            } catch {
                // Retain the unreadable file and load the other sessions independently.
                unreadableFiles.insert(url.lastPathComponent)
            }
        }
        return (drafts, !unreadableFiles.isEmpty)
    }

    func write(_ draft: PhoneDraft?, at id: PhoneDraftID) throws {
        let url = try file(id)
        let manager = FileManager.default
        let name = url.lastPathComponent
        if unreadableFiles.contains(name) || (listingFailed && !writableFiles.contains(name)) {
            // Never replace bytes that this launch could not decode. If renaming
            // fails, leave the new edit in memory and expose the retry notice.
            let backup = url.appendingPathExtension(UUID().uuidString).appendingPathExtension("damaged")
            do { try manager.moveItem(at: url, to: backup) }
            catch CocoaError.fileNoSuchFile { /* No previous version. */ }
            catch CocoaError.fileReadNoSuchFile { /* No previous version. */ }
            unreadableFiles.remove(name)
            writableFiles.insert(name)
        }
        guard let draft else {
            do { try manager.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { return }
            catch CocoaError.fileReadNoSuchFile { return }
            return
        }
        if !manager.fileExists(atPath: directory.path) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            var folder = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
        }
        let bytes = try PropertyListEncoder().encode(draft)
        guard let packet = try AES.GCM.seal(bytes, using: key).combined else { throw LinkFailure.storage }
        #if os(iOS)
            try packet.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
            try packet.write(to: url, options: .atomic)
        #endif
    }

    func removeAll() throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: directory.path) { try manager.removeItem(at: directory) }
    }
}

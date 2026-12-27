import CoreGraphics
import Foundation

// Coordinates are relative to the visible image at this step, after orientation
// and all preceding crops. Reopening the editor never depends on the screen size.
enum PhoneImageEdit: Codable, Equatable {
    case circle(CGRect)
    case crop(CGRect)
}

struct PhoneImageItem: Identifiable, Codable, Equatable {
    let original, rendered: UUID
    let byteCount: Int
    var edits: [PhoneImageEdit] = []
    var id: UUID { original }
}

struct PhoneImageDraft: Codable, Equatable {
    private struct Removed: Codable, Equatable {
        let index: Int
        let item: PhoneImageItem
    }

    init() {}

    var items: [PhoneImageItem] = []
    // A persisted marker survives a picker download interrupted by a process exit.
    // No Photos identifier or clipboard contents are needed to resume editing.
    var pendingImport: UUID?
    private var removed: [Removed] = []
    var canRestore: Bool { !removed.isEmpty }
    var isEmpty: Bool { items.isEmpty && removed.isEmpty && pendingImport == nil }
    var attachments: [PhoneImageItem]? { items.isEmpty ? nil : items }

    static func takeSelection<T>(_ selection: inout [T]) -> [T] {
        // Reset before loading, so choosing the same asset after a failure fires again.
        defer { selection = [] }
        return selection
    }

    mutating func append(_ images: [PhoneImageItem]) {
        for image in images where !items.contains(where: { $0.id == image.id }) {
            items.append(image)
        }
    }

    mutating func remove(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        removed.append(Removed(index: index, item: item))
    }

    mutating func restore() {
        guard let previous = removed.popLast(), !items.contains(where: { $0.id == previous.item.id }) else { return }
        items.insert(previous.item, at: min(previous.index, items.count))
    }

    mutating func move(_ id: UUID, by offset: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }), offset >= -index, offset < items.count - index
        else { return }
        let item = items.remove(at: index)
        items.insert(item, at: index + offset)
    }

    fileprivate var files: Set<UUID> {
        Set((items + removed.map(\.item)).flatMap { [$0.original, $0.rendered] })
    }
}

// Keep only opaque references in the draft and Keychain outbox. A saved edit
// gets a fresh file, so retrying a request always reads the exact same bytes.
struct PhoneImageFiles {
    let root: URL
    static let shared = PhoneImageFiles(
        root: URL.applicationSupportDirectory.appending(path: "PhoneImages", directoryHint: .isDirectory))

    private func url(_ id: UUID) -> URL { root.appending(path: id.uuidString) }

    func store(_ data: Data) throws -> UUID {
        let id = UUID()
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            #if os(iOS)
                try data.write(to: url(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
                try data.write(to: url(id), options: .atomic)
            #endif
        } catch {
            throw LinkFailure.rejected("无法保存图片，请检查手机剩余空间后重试。")
        }
        return id
    }

    func read(_ id: UUID) throws -> Data {
        guard let data = try? Data(contentsOf: url(id)), !data.isEmpty else {
            throw LinkFailure.rejected("手机上的图片暂时无法读取，请重新选择。")
        }
        return data
    }

    // Called only after saving updated draft metadata. Keep images shared with
    // another draft, an in-flight request, or the undo stack.
    func release(_ previous: PhoneImageDraft, keeping: [PhoneImageDraft], pending: Submission?) {
        var unused = previous.files
        for draft in keeping { unused.subtract(draft.files) }
        for item in pending?.images ?? [] {
            unused.remove(item.original)
            unused.remove(item.rendered)
        }
        for id in unused { try? FileManager.default.removeItem(at: url(id)) }
    }

    static func release(_ previous: PhoneImageDraft, keeping: [PhoneImageDraft], pending: Submission?) {
        shared.release(previous, keeping: keeping, pending: pending)
    }
}

extension Submission {
    var hasContent: Bool {
        images?.isEmpty == false || !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var hasImageRecipient: Bool {
        guard targets.count == 1, let target = targets.first else { return false }
        return teamPreset == nil && teamFlow == nil && collaborators == nil
            && steerTo == nil && !usesWork && target.assignment == nil
            && !target.provider.isEmpty && (target.botID.isEmpty || target.auto != nil)
            && target.memberID == nil && target.dependencies == nil && target.writeScopes == nil
            && target.followUpJID == nil
    }

    func imageProblem(in catalog: Catalog?) -> String? {
        guard let images else { return nil }
        guard !images.isEmpty else { return "没有可发送的图片，请重新添加。" }
        guard let catalog, catalog.imageSend == true else {
            return "电脑还不支持手机发图。请更新电脑上的 Liny，或移除图片后发文字。"
        }
        if let target = targets.first, !target.botID.isEmpty && target.auto == nil {
            return "请先更新 Bot 配置，再发送图片。"
        }
        guard hasImageRecipient, let target = targets.first else {
            return "图片需要单独发给一位成员。请取消协作、分工、目标和引用，或移除图片。"
        }
        guard catalog.providers.contains(where: { $0.id == target.provider && $0.images == true }) else {
            let alternatives = catalog.providers.filter { $0.available && $0.images == true }.map(\.title)
            let next = alternatives.isEmpty ? "请在电脑上启用可接收图片的模型，或移除图片。" :
                "可改选" + alternatives.joined(separator: "、") + "，或移除图片。"
            return "当前模型不支持图片。" + next
        }
        var remaining = catalog.imageMaxBytes ?? 4_194_304
        for image in images {
            guard image.byteCount > 0 else { return "图片无法读取，请重新选择。" }
            guard image.byteCount <= remaining else { return "图片合计超出电脑接收大小。请裁剪图片或分开发送。" }
            remaining -= image.byteCount
        }
        return nil
    }
}

// Only the dedicated route gets this projection. Never transmit a local file
// identifier, the uncropped image, or the edit history.
struct PhoneImageRequest: Encodable {
    let value: Submission
    let files: PhoneImageFiles

    // A local encoding failure says nothing about a *previous* attempt.
    // Keep its request ID in the outbox when this is a retry.
    struct LocalFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private enum CodingKeys: String, CodingKey { case images }
    private struct Payload: Encodable { let data: Data }

    func encode(to encoder: Encoder) throws {
        guard let images = value.images, !images.isEmpty, value.hasImageRecipient else {
            throw LinkFailure.rejected("请重新选择图片和接收成员。")
        }
        var message = value
        message.images = nil
        try message.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        var attachments = fields.nestedUnkeyedContainer(forKey: .images)
        for item in images {
            let bytes: Data
            do { bytes = try files.read(item.rendered) }
            catch { throw LocalFailure(message: error.localizedDescription) }
            guard bytes.count == item.byteCount else {
                throw LocalFailure(message: "手机上的图片不完整，请重新选择。")
            }
            try attachments.encode(Payload(data: bytes))
        }
    }
}

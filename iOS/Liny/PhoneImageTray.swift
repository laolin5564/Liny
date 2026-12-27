import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhoneImageInput {
    fileprivate struct Batch: Identifiable {
        let id = UUID()
        var photos: [PhotosPickerItem] = []
        var paste: [NSItemProvider] = []
    }

    init() {}

    fileprivate var picking = false
    fileprivate var selection: [PhotosPickerItem] = []
    fileprivate var batch: Batch?
    fileprivate var failure = ""
    fileprivate var editing: PhoneImageItem?

    // Don't turn a slow iCloud download or unreadable paste into a text-only send.
    var unfinished: Bool { picking || !selection.isEmpty || batch != nil || !failure.isEmpty || editing != nil }
}

struct PhoneImageActions: View {
    @Binding var input: PhoneImageInput

    var body: some View {
        Button("从相册选择", systemImage: "photo.on.rectangle") {
            input.picking = true
        }
        .accessibilityIdentifier("images.choose")
        .disabled(input.batch != nil)
        Button("粘贴图片", systemImage: "doc.on.clipboard") {
            // Read the pasteboard only on explicit request.
            let sources = UIPasteboard.general.itemProviders.filter {
                $0.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            }
            if sources.isEmpty {
                input.failure = "剪贴板里没有可读取的图片。"
            } else {
                input.failure = ""
                input.batch = .init(paste: sources)
            }
        }
        .accessibilityIdentifier("images.paste")
        .disabled(input.batch != nil)
    }
}

struct PhoneImageTray: View {
    @Binding var draft: PhoneImageDraft
    @Binding var input: PhoneImageInput
    var showActions = false
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if showActions {
                HStack(spacing: 20) {
                    PhoneImageActions(input: $input)
                }
                .buttonStyle(.borderless).font(.subheadline)
            }
            if input.batch != nil {
                HStack {
                    ProgressView()
                    Text("正在读取图片…")
                    Spacer()
                    Button("取消") {
                        input.batch = nil
                        draft.pendingImport = nil
                    }
                    .accessibilityIdentifier("images.cancelImport")
                }
                .font(.footnote)
            }
            if input.batch == nil, !input.failure.isEmpty || draft.pendingImport != nil {
                HStack {
                    Text(input.failure.isEmpty ? "上次图片导入未完成，请重新选择。" : input.failure)
                        .font(.footnote).foregroundStyle(.secondary)
                    Spacer()
                    Button("取消导入") {
                        input.failure = ""
                        draft.pendingImport = nil
                    }
                    .fixedSize().accessibilityIdentifier("images.dismissFailure")
                }
            }
            if !draft.items.isEmpty || draft.canRestore {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if draft.canRestore {
                            Button("恢复删除", systemImage: "arrow.uturn.backward") { draft.restore() }
                                .font(.footnote).frame(minHeight: 44)
                                .accessibilityIdentifier("images.restore")
                        }
                        ForEach(Array(draft.items.enumerated()), id: \.element.id) { index, item in
                            tile(item, at: index)
                        }
                    }
                }
            }
        }
        .buttonStyle(.borderless)
        .photosPicker(
            isPresented: $input.picking, selection: $input.selection, maxSelectionCount: nil,
            selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current)
        .onChange(of: input.selection) {
            guard !input.selection.isEmpty else { return }
            let picks = PhoneImageDraft.takeSelection(&input.selection)
            input.failure = ""
            input.batch = .init(photos: picks)
        }
        .task(id: input.batch?.id) {
            if let batch = input.batch { await load(batch) }
        }
        .fullScreenCover(item: $input.editing) { item in
            PhoneImageEditor(item: item) { result in
                // A late receipt may already have cleared this draft.
                guard let index = draft.items.firstIndex(of: item) else { return false }
                draft.items[index] = result
                return true
            }
        }
    }

    private func tile(_ item: PhoneImageItem, at index: Int) -> some View {
        ZStack(alignment: .topTrailing) {
            Button { input.editing = item } label: {
                PhoneImageThumbnail(item: item)
                    .frame(width: 98, height: compact ? 44 : 72)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(alignment: .bottomLeading) {
                        Text("\(index + 1)").font(.caption2.bold())
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.thinMaterial, in: Capsule()).padding(3)
                    }
            }
            .accessibilityLabel("预览和标注第 \(index + 1) 张图片")
            .accessibilityIdentifier("images.preview.\(index)")
            .contextMenu {
                Button("向前移", systemImage: "arrow.left") { draft.move(item.id, by: -1) }
                    .disabled(index == 0)
                Button("向后移", systemImage: "arrow.right") { draft.move(item.id, by: 1) }
                    .disabled(index + 1 == draft.items.count)
            }
            Button { draft.remove(item.id) } label: {
                Image(systemName: "xmark.circle.fill").font(.title3)
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.72))
                    .padding(4).frame(width: 44, height: 44, alignment: .topTrailing)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("移除第 \(index + 1) 张图片")
            .accessibilityIdentifier("images.remove.\(index)")
        }
        .buttonStyle(.plain)
    }

    @MainActor private func load(_ batch: PhoneImageInput.Batch) async {
        // Build a complete ordered batch. A bad second item never silently
        // commits only the first one. Clean up abandoned copies on cancellation.
        guard !Task.isCancelled, input.batch?.id == batch.id else { return }
        draft.pendingImport = batch.id
        var staged = PhoneImageDraft()
        defer {
            if !staged.isEmpty { PhoneImageFiles.release(staged, keeping: [], pending: nil) }
        }
        do {
            for photo in batch.photos {
                try Task.checkCancellation()
                let data = try await photo.loadTransferable(type: Data.self)
                staged.append([try await prepare(data)])
            }
            for provider in batch.paste {
                try Task.checkCancellation()
                let type = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
                let data: Data? = await withCheckedContinuation { completion in
                    provider.loadDataRepresentation(forTypeIdentifier: type ?? UTType.image.identifier) { data, _ in
                        completion.resume(returning: data)
                    }
                }
                staged.append([try await prepare(data)])
            }
            guard !Task.isCancelled, input.batch?.id == batch.id else { return }
            guard draft.pendingImport == batch.id else {
                input.batch = nil
                return
            }
            var completed = draft
            completed.pendingImport = nil
            completed.append(staged.items)
            draft = completed
            staged = PhoneImageDraft()
            input.batch = nil
        } catch {
            guard !Task.isCancelled, input.batch?.id == batch.id else { return }
            input.failure = (error as? LinkFailure)?.localizedDescription ?? "未能读取本次图片，请检查网络或重新选择。"
            input.batch = nil
        }
    }

    private func prepare(_ data: Data?) async throws -> PhoneImageItem {
        guard let data else { throw LinkFailure.rejected("图片读取失败，请重新选择。") }
        try Task.checkCancellation()
        return try await Task.detached(priority: .userInitiated) {
            let bytes = try PhoneImageRaster.prepare(data)
            let id = try PhoneImageFiles.shared.store(bytes)
            return PhoneImageItem(original: id, rendered: id, byteCount: bytes.count)
        }.value
    }
}

private struct PhoneImageThumbnail: View {
    let item: PhoneImageItem
    @State private var preview: UIImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let preview {
                Image(uiImage: preview).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "exclamationmark.triangle")
            } else {
                ProgressView()
            }
        }
        .task(id: item.rendered) {
            let id = item.rendered
            let result = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let data = try? PhoneImageFiles.shared.read(id),
                    let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 300,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }.value
            guard !Task.isCancelled else { return }
            preview = result.map { UIImage(cgImage: $0) }
            failed = result == nil
        }
    }
}

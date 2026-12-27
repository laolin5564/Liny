import SwiftUI

struct PhoneImageEditor: View {
    let item: PhoneImageItem
    let save: (PhoneImageItem) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var edits: [PhoneImageEdit]
    @State private var undone: [PhoneImageEdit] = []
    @State private var cropping = false
    @State private var preview: UIImage?
    @State private var rendered: Data?
    @State private var renderedEdits: [PhoneImageEdit]?
    @State private var failure = ""
    @State private var saving = false
    @GestureState private var box: CGRect?

    init(item: PhoneImageItem, save: @escaping (PhoneImageItem) -> Bool) {
        self.item = item
        self.save = save
        _edits = State(initialValue: item.edits)
    }

    private var ready: Bool { renderedEdits == edits && !saving }

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                ZStack {
                    if let preview {
                        Image(uiImage: preview)
                            .resizable().scaledToFit()
                            .overlay { selection }
                            .accessibilityLabel("图片预览")
                    }
                    if renderedEdits != edits && failure.isEmpty {
                        ProgressView().padding().background(.regularMaterial, in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.secondarySystemBackground))
                if !failure.isEmpty {
                    Text(failure).font(.footnote).foregroundStyle(.red)
                } else {
                    Text(cropping ? "拖动选出要保留的区域" : "在图片上拖动圈出问题，可多次圈选")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    Picker("标注工具", selection: $cropping) {
                        Text("圈选").tag(false)
                        Text("裁剪").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("images.tool")
                    Button {
                        if let last = edits.popLast() { undone.append(last) }
                    } label: {
                        Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44)
                    }
                    .disabled(edits.isEmpty)
                    .accessibilityLabel("撤销上一步")
                    .accessibilityIdentifier("images.undo")
                    Button {
                        if let next = undone.popLast() { edits.append(next) }
                    } label: {
                        Image(systemName: "arrow.uturn.forward").frame(width: 44, height: 44)
                    }
                    .disabled(undone.isEmpty)
                    .accessibilityLabel("重做上一步")
                    .accessibilityIdentifier("images.redo")
                }
                .padding(.horizontal).disabled(saving)
            }
            .navigationTitle("预览与标注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", action: commit).disabled(!ready)
                        .accessibilityIdentifier("images.done")
                }
            }
            .task(id: edits) { await render(edits) }
        }
    }

    private var selection: some View {
        GeometryReader { geometry in
            ZStack(alignment: .topLeading) {
                Color.clear
                if let box {
                    if cropping {
                        Rectangle().strokeBorder(.white, style: StrokeStyle(lineWidth: 2, dash: [6, 3]))
                            .background(.blue.opacity(0.15))
                            .frame(width: box.width, height: box.height)
                            .offset(x: box.minX, y: box.minY)
                    } else {
                        Ellipse().stroke(.red, lineWidth: 3)
                            .frame(width: box.width, height: box.height)
                            .offset(x: box.minX, y: box.minY)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .updating($box) { value, current, _ in
                        current = area(value, in: geometry.size)
                    }
                    .onEnded { value in
                        let size = geometry.size
                        guard ready, size.width > 0, size.height > 0,
                            let rect = area(value, in: size) else { return }
                        let fraction = rect.applying(CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height))
                        edits.append(cropping ? .crop(fraction) : .circle(fraction))
                        undone = []
                    })
        }
        .clipped()
    }

    private func area(_ value: DragGesture.Value, in size: CGSize) -> CGRect? {
        let rect = CGRect(
            x: value.startLocation.x, y: value.startLocation.y,
            width: value.translation.width, height: value.translation.height
        ).standardized.intersection(CGRect(origin: .zero, size: size))
        return rect.isEmpty || rect.isNull ? nil : rect
    }

    @MainActor private func render(_ requested: [PhoneImageEdit]) async {
        failure = ""
        guard renderedEdits != requested else { return }
        let original = item.original
        let saved = item
        do {
            let bytes = try await Task.detached(priority: .userInitiated) {
                if requested == saved.edits { return try PhoneImageFiles.shared.read(saved.rendered) }
                let source = try PhoneImageFiles.shared.read(original)
                return requested.isEmpty ? source : try PhoneImageRaster.render(source, edits: requested)
            }.value
            guard !Task.isCancelled, edits == requested else { return }
            guard let image = UIImage(data: bytes) else { throw LinkFailure.rejected("图片无法预览，请重新选择。") }
            preview = image
            rendered = bytes
            renderedEdits = requested
        } catch {
            guard !Task.isCancelled, edits == requested else { return }
            failure = error.localizedDescription
        }
    }

    private func commit() {
        guard ready, let rendered else { return }
        if edits == item.edits { dismiss(); return }
        saving = true
        let snapshot = edits
        Task {
            defer { saving = false }
            do {
                let id: UUID
                if snapshot.isEmpty {
                    id = item.original
                } else {
                    id = try await Task.detached(priority: .userInitiated) {
                        try PhoneImageFiles.shared.store(rendered)
                    }.value
                }
                let changed = PhoneImageItem(
                    original: item.original, rendered: id, byteCount: rendered.count, edits: snapshot)
                guard save(changed) else {
                    var orphan = PhoneImageDraft()
                    orphan.append([changed])
                    var original = PhoneImageDraft()
                    original.append([item])
                    PhoneImageFiles.release(orphan, keeping: [original], pending: nil)
                    failure = "原草稿已变化，请返回查看。"
                    return
                }
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

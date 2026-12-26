import SwiftUI

struct ChangedFiles: View {
    let turn: Turn
    @State private var selected: FileChange?
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            if turn.files.count > 3 {
                Button {
                    expanded.toggle()
                } label: {
                    HStack {
                        Label("\(turn.files.count) 个文件", systemImage: "doc.on.doc")
                        Spacer()
                        ChangeCount(
                            plus: turn.files.reduce(0) { $0 + $1.plus },
                            minus: turn.files.reduce(0) { $0 + $1.minus })
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    }.frame(minHeight: 44)
                }
            }
            if expanded || turn.files.count <= 3 {
                ForEach(turn.files) { file in
                    if file.id != turn.files.first?.id || turn.files.count > 3 { Divider() }
                    Button {
                        selected = file
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text").foregroundStyle(.secondary)
                            Text(verbatim: file.path).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            ChangeCount(plus: file.plus, minus: file.minus)
                            Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("查看文件差异")
                    .accessibilityIdentifier("file.diff.\(file.path)")
                }
            }
        }
        .padding(.horizontal, 12).font(.footnote)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .sheet(item: $selected) { file in
            NavigationStack { DiffView(id: turn.id, file: file) }
        }
    }
}

private struct ChangeCount: View {
    let plus, minus: Int

    var body: some View {
        HStack(spacing: 6) {
            Text("+\(plus)").foregroundStyle(.green)
            Text("−\(minus)").foregroundStyle(.red)
        }.font(.footnote.monospacedDigit()).fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("新增 \(plus) 行，删除 \(minus) 行")
    }
}

private struct DiffView: View {
    let id: String
    let file: FileChange
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @State private var patch: String?
    @Environment(\.colorScheme) private var appearance
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var document: NSAttributedString?
    @State private var failure = ""
    @State private var reload = 0
    @State private var wrap = true

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: file.path).font(.caption.monospaced())
                .foregroundStyle(.secondary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
            if let patch {
                HStack(spacing: 16) {
                    ChangeCount(plus: file.plus, minus: file.minus)
                    Spacer()
                    Button(wrap ? "取消换行" : "自动换行", systemImage: "return") { wrap.toggle() }
                        .font(.footnote)
                        .accessibilityIdentifier("diff.wrap")
                    CopyButton(value: patch, title: "复制补丁")
                }
                .padding(.horizontal).frame(minHeight: 44)
                Divider()
                if let document, document.length == 0 {
                    ContentUnavailableView("没有文本差异", systemImage: "doc.text")
                } else if let document {
                    DiffText(document: document, wrap: wrap)
                } else {
                    ProgressView("正在排版…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if !failure.isEmpty {
                ContentUnavailableView {
                    Label("无法读取差异", systemImage: "doc.questionmark")
                } description: {
                    Text(failure)
                } actions: {
                    Button("重试") { reload += 1 }
                }
            } else {
                ProgressView("正在读取差异…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("文件差异")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }.accessibilityIdentifier("diff.done")
            }
        }
        .task(id: reload) {
            failure = ""
            do {
                let text = try await store.diff(id: id, path: file.path)
                try Task.checkCancellation()
                patch = text
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .task(id: Style(loaded: patch != nil, dark: appearance == .dark, size: textSize)) {
            guard let patch else { return }
            let size = UIFont.preferredFont(forTextStyle: .footnote).pointSize
            let dark = appearance == .dark
            let result = await PatchFormatter.format(patch, size: size, dark: dark)
            if !Task.isCancelled { document = result }
        }
    }

    private struct Style: Equatable {
        let loaded: Bool
        let dark: Bool
        let size: DynamicTypeSize
    }
}

/// Use one selectable text container so long-press selection can cross lines and hunks.
private struct DiffText: UIViewRepresentable {
    let document: NSAttributedString
    let wrap: Bool

    final class Cache {
        var document: NSAttributedString?
        var wrap: Bool?
    }

    func makeCoordinator() -> Cache { Cache() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.layoutManager.allowsNonContiguousLayout = true
        view.isEditable = false
        view.isSelectable = true
        view.isFindInteractionEnabled = true
        view.textContainerInset = UIEdgeInsets(top: 10, left: 10, bottom: 20, right: 12)
        view.textContainer.lineFragmentPadding = 0
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let cache = context.coordinator
        if cache.wrap != wrap {
            cache.wrap = wrap
            view.textContainer.widthTracksTextView = wrap
            view.textContainer.size = CGSize(
                width: wrap ? max(1, view.bounds.width - 22) : .greatestFiniteMagnitude,
                height: .greatestFiniteMagnitude)
            view.showsHorizontalScrollIndicator = !wrap
            if wrap { view.contentOffset.x = 0 }
        }
        if cache.document !== document {
            cache.document = document
            view.attributedText = document
        }
    }
}

private enum PatchFormatter {
    @concurrent static func format(_ patch: String, size: CGFloat, dark: Bool) async -> sending NSAttributedString {
        let lines = ReviewLine.parse(patch)
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let gutter = UIFont.monospacedSystemFont(ofSize: size * 0.85, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = size * 1.5
        style.defaultTabInterval = size * 2.4
        style.tabStops = []
        let largest = lines.reduce(0) { max($0, $1.location?.old ?? 0, $1.location?.new ?? 0) }
        let digits = max(2, String(largest).count)
        func number(_ value: Int?) -> String {
            let text = value.map(String.init) ?? ""
            return String(repeating: " ", count: digits - text.count) + text
        }
        style.headIndent = ("0" as NSString).size(withAttributes: [.font: gutter]).width * CGFloat(digits * 2 + 3)
        let result = NSMutableAttributedString()
        let added =
            dark
            ? UIColor(red: 0.59, green: 0.88, blue: 0.66, alpha: 1)
            : UIColor(red: 0.08, green: 0.41, blue: 0.20, alpha: 1)
        let removed =
            dark
            ? UIColor(red: 1, green: 0.7, blue: 0.66, alpha: 1) : UIColor(red: 0.65, green: 0.14, blue: 0.16, alpha: 1)
        for line in lines {
            if Task.isCancelled { break }
            var ink: UIColor = .secondaryLabel
            var paper: UIColor = .clear
            if let location = line.location {
                if location.old == nil {
                    ink = added
                    paper = .systemGreen.withAlphaComponent(0.12)
                } else if location.new == nil {
                    ink = removed
                    paper = .systemRed.withAlphaComponent(0.10)
                } else {
                    ink = .label
                }
                let prefix = number(location.old) + " " + number(location.new) + "  "
                result.append(
                    NSAttributedString(
                        string: prefix,
                        attributes: [
                            .font: gutter, .foregroundColor: UIColor.secondaryLabel,
                            .backgroundColor: paper, .paragraphStyle: style,
                        ]))
            } else if line.isHunk {
                ink = .systemBlue
                paper = .systemBlue.withAlphaComponent(0.1)
            }
            result.append(
                NSAttributedString(
                    string: line.text + "\n",
                    attributes: [
                        .font: font, .foregroundColor: ink, .backgroundColor: paper, .paragraphStyle: style,
                    ]))
        }
        return result
    }
}

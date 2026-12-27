import SwiftUI

/// Render the same document as the Mac. Selection, copying and sharing still use the source.
struct AnswerText: View, Equatable {
    let text: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    var body: some View {
        AnswerBlocks(blocks: MDParser.parse(text))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AnswerBlocks: View, Equatable {
    let blocks: [MDBlock]
    var spacing: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            // Preserve completed blocks and their horizontal scroll position as the reply grows.
            ForEach(blocks.indices, id: \.self) { index in
                AnswerBlockView(block: blocks[index]).equatable()
            }
        }
    }
}

private struct AnswerBlockView: View, Equatable {
    let block: MDBlock

    var body: some View {
        switch block {
        case .paragraph(let text):
            AnswerInline(text: text).font(.body)
        case .heading(let level, let text):
            AnswerInline(text: text)
                .font(level == 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        case .list(let list):
            VStack(alignment: .leading, spacing: list.loose ? 10 : 6) {
                ForEach(list.items.indices, id: \.self) { index in
                    let item = list.items[index]
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        if let checked = item.checked {
                            Image(systemName: checked ? "checkmark.square.fill" : "square")
                                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                                .accessibilityLabel(checked ? "已完成" : "未完成")
                        } else {
                            Text(verbatim: list.ordered ? "\(list.start + index)." : "•")
                                .monospacedDigit().foregroundStyle(.secondary).fixedSize()
                                .accessibilityHidden(!list.ordered)
                        }
                        // Updating the final list item should not rebuild all preceding subtrees.
                        AnswerBlocks(blocks: item.blocks, spacing: list.loose ? 9 : 6).equatable()
                    }
                }
            }
        case .quote(let blocks):
            AnswerBlocks(blocks: blocks, spacing: 7)
                .padding(.leading, 12).padding(.vertical, 2)
                .overlay(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.4)).frame(width: 3)
                }
        case .rule:
            Divider().padding(.vertical, 5).accessibilityHidden(true)
        case .table(let table):
            AnswerTable(table: table)
        case .code(let language, let text):
            AnswerCode(language: language, text: text)
        }
    }
}

private struct AnswerCode: View {
    let language: String
    let text: String
    @State private var wraps = false
    private var wrapIcon: String { wraps ? "arrow.left.and.right" : "arrow.turn.down.left" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(verbatim: language.isEmpty ? "代码" : language)
                    .font(.caption).lineLimit(1).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    wraps.toggle()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label(wraps ? "取消换行" : "自动换行", systemImage: wrapIcon).fixedSize()
                        Image(systemName: wrapIcon)
                    }
                    .foregroundStyle(wraps ? Color.accentColor : Color.secondary)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("代码自动换行")
                .accessibilityValue(wraps ? "已开启" : "已关闭")
                .accessibilityIdentifier("answer.code.wrap")
                CopyButton(value: text, title: "复制代码")
                    .disabled(text.isEmpty)
                    .accessibilityIdentifier("answer.code.copy")
            }
            .font(.footnote)
            if wraps {
                code
            } else {
                ScrollView(.horizontal) {
                    code
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
        .padding(.horizontal, 12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    // Wrapping is a display setting. Selection and copying keep the original line breaks.
    private var code: some View {
        Text(verbatim: text).font(.footnote.monospaced()).lineSpacing(3)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: !wraps, vertical: true)
            .textSelection(.enabled)
            .padding(.bottom, 12)
    }
}

private struct AnswerInline: View, Equatable {
    let text: String
    var lineSpacing: CGFloat = 4

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.lineSpacing == rhs.lineSpacing && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }

    var body: some View {
        Text(attributed).lineSpacing(lineSpacing).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var attributed: AttributedString {
        let parsed = MDInline.parse(text)
        var result = parsed
        for run in parsed.runs where run.inlinePresentationIntent?.contains(.code) == true {
            result[run.range].backgroundColor = Color(.tertiarySystemFill)
        }
        return result
    }
}

private struct AnswerTable: View {
    let table: MDTable
    @ScaledMetric(relativeTo: .subheadline) private var columnWidth: CGFloat = 208

    var body: some View {
        let columns = table.alignments.count
        let cellCount = table.rows.count * columns
        let border = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let line = Color(uiColor: .separator).opacity(0.55)
        AnswerTableViewport(table: table) {
            // The layout measures each column once and wraps long cells to the widest row height.
            MDTableLayout(alignments: table.alignments, rowCount: table.rows.count,
                          maxCellWidth: min(columnWidth, 278)) {
                Rectangle().fill(Color(uiColor: .secondarySystemBackground))
                    .accessibilityHidden(true)
                ForEach(0..<cellCount, id: \.self) { index in
                    let row = index / columns
                    let column = index % columns
                    AnswerInline(text: table.rows[row][column], lineSpacing: 2).equatable()
                        .font(row == 0 ? .subheadline.weight(.semibold) : .subheadline)
                        .monospacedDigit()
                        .multilineTextAlignment(alignment(table.alignments[column]))
                        .accessibilityAddTraits(row == 0 ? .isHeader : [])
                        .accessibilityIdentifier("answer.cell.\(row).\(column)")
                }
                ForEach(0..<max(0, table.rows.count - 1), id: \.self) { _ in
                    Rectangle().fill(line).accessibilityHidden(true)
                }
            }
            .clipShape(border)
            .overlay { border.strokeBorder(line, lineWidth: 1).allowsHitTesting(false) }
        }
    }

    private func alignment(_ value: MDColumnAlignment) -> TextAlignment {
        switch value {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}


/// Offer a one-handed reading mode only when the columns actually overflow.
/// Keep the horizontal grid mounted behind the sheet, including its offset.
private struct AnswerTableViewport<Content: View>: View {
    let table: MDTable
    @ViewBuilder var content: Content
    @State private var snapshot: TableSnapshot?

    private struct TableSnapshot: Identifiable {
        let id = UUID()
        let table: MDTable
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            content.fixedSize()
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("\(table.alignments.count) 列 · 左右滑动")
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button {
                        snapshot = TableSnapshot(table: table)
                    } label: {
                        Text("按行查看").frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("answer.table.rows")
                }
                .font(.footnote)
                ScrollView(.horizontal) { content }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $snapshot) { item in
            AnswerTableRows(table: item.table)
        }
    }
}

private struct AnswerTableRows: View {
    let table: MDTable
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    // A streaming table can have a header before any data rows.
                    let first = table.rows.count > 1 ? 1 : 0
                    ForEach(table.rows.indices.dropFirst(first), id: \.self) { row in
                        VStack(alignment: .leading, spacing: 12) {
                            Text(row == 0 ? "表头" : "第 \(row) 行").font(.headline).accessibilityAddTraits(.isHeader)
                            ForEach(table.alignments.indices, id: \.self) { column in
                                let title = row == 0 ? "" : table.rows[0][column]
                                let value = table.rows[row][column]
                                VStack(alignment: .leading, spacing: 3) {
                                    AnswerInline(text: title.isEmpty ? "第 \(column + 1) 列" : title)
                                        .font(.footnote).foregroundStyle(.secondary)
                                    if value.isEmpty {
                                        Text("空白").font(.callout).foregroundStyle(.secondary)
                                    } else {
                                        AnswerInline(text: value).monospacedDigit()
                                    }
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("answer.row.\(row).\(column)")
                            }
                            Divider()
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("按行查看")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("answer.table.done")
                }
            }
        }
    }
}

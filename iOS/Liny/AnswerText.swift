import SwiftUI

/// Render the same document as the Mac. Selection, copying and sharing still use the source.
struct AnswerText: View, Equatable {
    let text: String

    var body: some View {
        AnswerBlocks(blocks: MDParser.parse(text))
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AnswerBlocks: View {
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
                        AnswerBlocks(blocks: item.blocks, spacing: list.loose ? 9 : 6)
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
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(verbatim: language.isEmpty ? "代码" : language).font(.caption).lineLimit(1)
                    Spacer(minLength: 8)
                    CopyButton(value: text, title: "复制代码").font(.footnote)
                        .disabled(text.isEmpty)
                }
                .foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    Text(verbatim: text).font(.footnote.monospaced()).lineSpacing(3)
                        .textSelection(.enabled)
                        .padding(.bottom, 12)
                }
            }
            .padding(.horizontal, 12)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct AnswerInline: View, Equatable {
    let text: String
    var lineSpacing: CGFloat = 4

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
        let cells = table.rows.flatMap { $0 }
        let border = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let line = Color(uiColor: .separator).opacity(0.55)
        MDOverflow {
            // The layout measures each column once and wraps long cells to the widest row height.
            MDTableLayout(alignments: table.alignments, rowCount: table.rows.count,
                          maxCellWidth: min(columnWidth, 278)) {
                Rectangle().fill(Color(uiColor: .secondarySystemBackground))
                    .accessibilityHidden(true)
                ForEach(cells.indices, id: \.self) { index in
                    let row = index / columns
                    let column = index % columns
                    AnswerInline(text: cells[index], lineSpacing: 2).equatable()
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

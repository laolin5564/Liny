import SwiftUI

/// The original lazy stack stays mounted. Traversing results, including a long
/// member reply, never expands a card or sends a scroll request to that stack.
struct ThreadFindSheet: View {
    let sid: String
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var input = ""
    @State private var results = ThreadFindIndex(query: "", turns: [])
    @State private var indexedRevision: Int?

    private struct Request: Equatable {
        let query: String
        let revision: Int
    }

    var body: some View {
        if let detail = store.conversation, detail.session.id == sid, store.currentSessionID == sid {
            let request = Request(query: input.trimmingCharacters(in: .whitespacesAndNewlines), revision: store.turnsRevision)
            VStack(spacing: 0) {
                searchBar
                Divider()
                if request.query.isEmpty {
                    message(
                        "查找本机已加载的正文",
                        "可以查找提问、回答、引导、成员分工、原回复和错误信息。关闭查找后回到原处。")
                } else if request.query != results.query || (results.hits.isEmpty && indexedRevision != request.revision) {
                    ProgressView("正在查找…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let hit = results.current {
                    let project = store.catalog?.projectLabel(detail.session.pid) ?? ""
                    Text(verbatim: "\(project) · \(detail.session.displayTitle) · 第 \(hit.round.ordinal) 轮")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .padding(.horizontal).padding(.top, 8)
                        .accessibilityIdentifier("thread.find.round")
                    ThreadFindText(hit: hit)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    navigation(hit)
                } else {
                    message("已加载的正文中没有匹配结果", "试试更短的关键词，或检查电脑上的完整历史。")
                        .accessibilityIdentifier("thread.find.empty")
                }
            }
            .onAppear { focused = true }
            .task(id: request) {
                if request.query.isEmpty {
                    results = ThreadFindIndex(query: "", turns: [])
                    indexedRevision = nil
                    return
                }
                if request.query != results.query && detail.timeline.count > 32 {
                    do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
                }
                var next = await ThreadFindIndex.search(request.query, timeline: detail.timeline, previous: results)
                guard !Task.isCancelled, store.currentSessionID == sid, store.turnsRevision == request.revision else { return }
                // Keep even a navigation tap that arrived during a streaming refresh.
                if request.query == results.query { next.retainSelection(from: results) }
                results = next
                indexedRevision = request.revision
            }
        } else {
            Color.clear.onAppear { dismiss() }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("查找正文", text: $input)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused).submitLabel(.search)
                    .onSubmit { focused = false }
                    .accessibilityIdentifier("thread.find.query")
                if !input.isEmpty {
                    Button {
                        input = ""
                        focused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("清空关键词")
                    .accessibilityIdentifier("thread.find.clear")
                }
            }
            .padding(.leading, 12).frame(minHeight: 44)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            Button("完成") { dismiss() }
                .frame(minWidth: 44, minHeight: 44).fixedSize()
                .keyboardShortcut(.cancelAction)
                .accessibilityHint("关闭查找，回到原来的阅读位置")
                .accessibilityIdentifier("thread.find.done")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func message(_ title: String, _ detail: String) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }.multilineTextAlignment(.center).padding()
        }
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
    }

    private func navigation(_ hit: ThreadFindHit) -> some View {
        HStack(spacing: 4) {
            Button { results.move(-1) } label: {
                Image(systemName: "chevron.up").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("上一处").accessibilityIdentifier("thread.find.previous")
            .keyboardShortcut("g", modifiers: [.command, .shift])
            Text(verbatim: "\(results.selected + 1)/\(results.hits.count)")
                .font(.subheadline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                .accessibilityIdentifier("thread.find.count")
            Button { results.move(1) } label: {
                Image(systemName: "chevron.down").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("下一处").accessibilityIdentifier("thread.find.next")
            .keyboardShortcut("g")
            Spacer(minLength: 0)
            if focused {
                Button { focused = false } label: {
                    Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 44)
                }
                .accessibilityLabel("收起键盘")
            }
            CopyButton(value: hit.text, title: "复制命中的\(hit.source.rawValue)")
                .accessibilityIdentifier("thread.find.copy")
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
    }
}

private struct ThreadFindText: UIViewRepresentable {
    let hit: ThreadFindHit
    @Environment(\.dynamicTypeSize) private var textSize

    final class Reader: UITextView {
        var round: ThreadFindRound?
        var size: DynamicTypeSize?
        var offsets: [Int] = []
        var highlight: NSRange?
        var reveal = false
        private var lastSize: CGSize = .zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let highlight, !bounds.isEmpty, reveal || lastSize != bounds.size else { return }
            lastSize = bounds.size
            reveal = false
            scrollRangeToVisible(highlight)
        }
    }

    func makeUIView(context: Context) -> Reader {
        let view = Reader(usingTextLayoutManager: false)
        view.layoutManager.allowsNonContiguousLayout = true
        view.isEditable = false
        view.isSelectable = true
        view.keyboardDismissMode = .interactive
        view.textContainerInset = .init(top: 16, left: 12, bottom: 20, right: 12)
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "thread.find.text"
        return view
    }

    func updateUIView(_ view: Reader, context: Context) {
        let round = hit.round
        let sameRound = view.round?.turnID == round.turnID
        let sameText = view.round === round || (sameRound && view.round?.parts == round.parts)
        let changed = !sameText || view.size != textSize
        if changed {
            let text = NSMutableAttributedString()
            var offsets: [Int] = []
            for part in round.parts {
                let title = (offsets.isEmpty ? "" : "\n\n") + part.title + "\n"
                text.append(NSAttributedString(string: title, attributes: [
                    .font: UIFont.preferredFont(forTextStyle: .headline), .foregroundColor: UIColor.secondaryLabel,
                ]))
                offsets.append(text.length)
                text.append(NSAttributedString(string: part.text, attributes: [
                    .font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label,
                ]))
            }
            let selection = view.selectedRange
            view.attributedText = text
            if sameRound, selection.length > 0, NSMaxRange(selection) <= text.length {
                view.selectedRange = selection
            }
            view.offsets = offsets
            view.size = textSize
        }
        view.round = round
        let range = NSRange(location: view.offsets[hit.part] + hit.range.location, length: hit.range.length)
        guard changed || range != view.highlight else { return }
        if !changed, let old = view.highlight {
            view.textStorage.removeAttribute(.backgroundColor, range: old)
            view.textStorage.addAttribute(.foregroundColor, value: UIColor.label, range: old)
        }
        view.textStorage.addAttributes([.backgroundColor: UIColor.systemYellow, .foregroundColor: UIColor.black], range: range)
        // Don't pull a reader or selection back to the hit on every appended token.
        if !sameRound || view.highlight != range || view.size == nil { view.reveal = true }
        view.highlight = range
        view.setNeedsLayout()
    }
}

import SwiftUI

private struct QuotedReplyFocusKey: EnvironmentKey {
    static let defaultValue: (String) -> Void = { _ in }
}

extension EnvironmentValues {
    var focusQuotedReply: (String) -> Void {
        get { self[QuotedReplyFocusKey.self] }
        set { self[QuotedReplyFocusKey.self] = newValue }
    }
}

struct ChangedFiles: View {
    let turn: Turn
    @EnvironmentObject private var store: PhoneStore
    @State private var seen: [Data: String] = [:]
    @State private var compare: UUID?
    @State private var checked: [Data: PatchReviews.Result]?
    @EnvironmentObject private var requests: TurnFileRequests
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var selected: FileChange?
    @Environment(\.focusQuotedReply) private var focusQuotedReply
    @State private var quotedSID: String?
    @State private var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            if let receipt = turn.writeback {
                let awaiting = requests.active.contains(turn.id) || requests.notes[turn.id]?.previous == receipt
                Label {
                    Text(verbatim: (awaiting ? "上次同步 · " : "本轮 · ") + receipt.text)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: receipt.icon).foregroundStyle(awaiting ? Color.secondary : receipt.color)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
                .accessibilityIdentifier("diff.result." + turn.id)
                if let issue = turn.mergeError, !issue.isEmpty, issue != turn.error {
                    Text(verbatim: issue).foregroundStyle(.red).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 8)
                }
                Divider()
            }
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
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityValue(expanded ? "已展开" : "已折叠")
            }
            if expanded || turn.files.count <= 3 {
                let labels = FileWritebackIndex(turn)
                let files = PatchReviews.visible(turn.files, checked: checked, conflicts: turn.conflicts ?? [])
                if !seen.isEmpty {
                    reviewFilter(showing: files.count)
                    if checked != nil, files.count < turn.files.count, turn.canApply || turn.canUndo {
                        let action = turn.canApply && turn.canUndo ? "合并、撤回" : turn.canUndo ? "撤回" : "合并"
                        Text("筛选只影响显示，\(action)仍按整轮处理。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 8)
                    }
                }
                ForEach(files) { file in
                    let writeback = labels[file.path]
                    if file.id != files.first?.id || turn.files.count > 3 || !seen.isEmpty { Divider() }
                    Button {
                        selected = file
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.text").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                let path = file.path as NSString
                                Text(verbatim: path.lastPathComponent).fontWeight(.medium)
                                if !path.deletingLastPathComponent.isEmpty {
                                    Text(verbatim: path.deletingLastPathComponent)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if let checked {
                                    Text(checked[file.id]?.title ?? "未查看")
                                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                }
                                if let writeback {
                                    Text(writeback).font(.caption.weight(.medium))
                                        .foregroundStyle(writeback == "冲突" ? Color.orange : Color.secondary)
                                }
                                if textSize.isAccessibilitySize {
                                    ChangeCount(plus: file.plus, minus: file.minus)
                                }
                            }
                            .lineLimit(textSize.isAccessibilitySize ? 2 : 1)
                            .truncationMode(.middle).padding(.vertical, 5)
                            Spacer(minLength: 0)
                            if !textSize.isAccessibilitySize {
                                ChangeCount(plus: file.plus, minus: file.minus)
                            }
                            Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: file.path))
                    .accessibilityValue(Text(reviewLabel(file, writeback: writeback)))
                    .accessibilityHint("查看文件差异")
                    .accessibilityIdentifier("file.diff.\(file.path)")
                    .contextMenu { CopyPath(path: file.path) }
                }
            }
        }
        .padding(.horizontal, 12).font(.footnote)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: turn.files, initial: true) { _, _ in reloadHistory() }
        .task(id: compare) {
            if let request = compare { await checkVersions(request) }
        }
        .sheet(item: $selected, onDismiss: {
            reloadHistory()
            if let sid = quotedSID {
                quotedSID = nil
                focusQuotedReply(sid)
            }
        }) { file in
            NavigationStack { DiffView(id: turn.id, file: file, quotedSID: $quotedSID).id(file.id) }
        }
    }

    private func reloadHistory() {
        compare = nil
        checked = nil
        seen = PatchReviews(store: store)?.previous(turn.files) ?? [:]
    }

    private func reviewLabel(_ file: FileChange, writeback: String?) -> String {
        let change = checked.map { $0[file.id]?.title ?? "未查看" }
        return [change, writeback, "新增 \(file.plus) 行，删除 \(file.minus) 行"]
            .compactMap { $0 }.joined(separator: "，")
    }

    private func reviewFilter(showing: Int) -> some View {
        HStack {
            if checked != nil {
                Text(showing == 0 ? "与上次查看的补丁相同" : "已隐藏 \(turn.files.count - showing) 个未变化文件")
            } else if compare != nil {
                ProgressView().controlSize(.small)
                Text("核对 \(seen.count) 个文件…")
            } else {
                Text("看过 \(seen.count) 个文件")
            }
            Spacer()
            Button {
                checked = nil
                compare = compare == nil ? UUID() : nil
            } label: {
                Text(compare == nil ? "只看变化" : "显示全部")
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .foregroundStyle(.tint)
            .layoutPriority(1)
            .accessibilityIdentifier("files.changes")
        }
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    // Compare only on request. Keep the list stationary until the reads
    // finish and retain anything that could not be verified.
    private func checkVersions(_ request: UUID) async {
        guard checked == nil, let session = store.conversation?.session else { return }
        let pairing = store.draftSession
        var results: [Data: PatchReviews.Result] = [:]
        for file in turn.files {
            guard let previous = seen[file.id] else { continue }
            guard !Task.isCancelled, compare == request, store.draftSession == pairing,
                store.currentSessionID == session.id else { return }
            do {
                let version = try await store.patchVersion(
                    id: turn.id, path: file.path, sid: session.id, pid: session.pid)
                results[file.id] = version == previous ? .same : .changed
            } catch {
                results[file.id] = .unknown
            }
        }
        guard !Task.isCancelled, compare == request, store.draftSession == pairing,
            store.currentSessionID == session.id,
            store.conversation?.timeline.turn(id: turn.id)?.files == turn.files
        else { return }
        checked = results
    }
}

private struct CopyPath: View {
    let path: String
    var body: some View {
        Button("复制文件路径", systemImage: "doc.on.doc") { UIPasteboard.general.string = path }
    }
}

private struct ChangeCount: View {
    let plus, minus: Int

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { counts }.fixedSize()
            VStack(alignment: .trailing, spacing: 0) { counts }
        }
        .font(.footnote.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("新增 \(plus) 行，删除 \(minus) 行")
    }

    @ViewBuilder private var counts: some View {
        Text("+\(plus)").foregroundStyle(.green)
        Text("−\(minus)").foregroundStyle(.red)
    }
}

private struct DiffView: View {
    let id: String
    let file: FileChange
    @Binding var quotedSID: String?
    @EnvironmentObject private var store: PhoneStore
    @Environment(\.dismiss) private var dismiss
    @State private var patch: String?
    @Environment(\.colorScheme) private var appearance
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var document: PatchDocument?
    @State private var failure = ""
    @State private var reload = 0
    @State private var wrap = true
    @State private var findRequest = 0
    @State private var jumpRequest = 0
    @State private var origin: Origin?
    @State private var selection = DiffSelection()
    @State private var quoted = false

    private struct Origin {
        let pid, sid, jid, path, projectName, agent: String
        let reviewTarget: Target?
        let pairing: UUID
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal) {
                Text(verbatim: file.path).font(.caption.monospaced())
                    .foregroundStyle(.secondary).fixedSize().padding(.vertical, 4)
                    .contextMenu { CopyPath(path: file.path) }
            }
            .defaultScrollAnchor(.trailing)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal)
            if let patch {
                HStack(spacing: 8) {
                    ChangeCount(plus: file.plus, minus: file.minus)
                    Spacer(minLength: 0)
                    Button {
                        wrap.toggle()
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            Label(wrap ? "取消换行" : "自动换行", systemImage: "return").fixedSize()
                            Image(systemName: "return")
                        }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .font(.footnote)
                    .accessibilityLabel(wrap ? "取消换行" : "自动换行")
                    .accessibilityIdentifier("diff.wrap")
                    .disabled(patch.isEmpty)
                    CopyButton(value: patch, title: "复制补丁")
                        .disabled(patch.isEmpty)
                }
                .padding(.horizontal).frame(minHeight: 44)
                Divider()
                if let document, document.text.length == 0 {
                    ContentUnavailableView("没有文本差异", systemImage: "doc.text")
                } else if let document {
                    DiffText(
                        document: document, wrap: wrap, findRequest: findRequest, jumpRequest: jumpRequest,
                        selection: $selection, onQuote: { append(document.quote, rows: $0) }
                    )
                    .accessibilityIdentifier("diff.text")
                    if !document.quote.numbered.isEmpty {
                        Divider()
                        quoteBar(document.quote)
                    }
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
            ToolbarItemGroup(placement: .topBarLeading) {
                Button("查找补丁", systemImage: "magnifyingglass") { findRequest += 1 }
                    .labelStyle(.iconOnly)
                    .disabled((document?.text.length ?? 0) == 0)
                    .accessibilityIdentifier("diff.find")
                if let document, document.hunks.count > 1 {
                    Button("上一处改动", systemImage: "chevron.up") { jumpRequest -= 1 }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("diff.previous")
                    Button("下一处改动", systemImage: "chevron.down") { jumpRequest += 1 }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("diff.next")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }.accessibilityIdentifier("diff.done")
            }
        }
        .task(id: reload) {
            guard patch == nil else { return }
            guard let detail = store.conversation, detail.session.id == store.currentSessionID,
                let turn = detail.timeline.turn(id: id),
                turn.files.contains(where: { $0.path.utf8.elementsEqual(file.path.utf8) })
            else {
                failure = "本轮文件已变化，请回原会话查看。"
                return
            }
            // Keep the session, task and exact path from the tap. Catalog updates must not rebind this sheet.
            let agent = [turn.botName, turn.provider, turn.model].filter { !$0.isEmpty }.joined(separator: " · ")
            origin = Origin(
                pid: detail.session.pid, sid: detail.session.id, jid: turn.id, path: file.path,
                projectName: store.catalog?.projectLabel(detail.session.pid) ?? "", agent: agent,
                reviewTarget: turn.reviewTarget?.provider == turn.provider ? turn.reviewTarget : nil,
                pairing: store.draftSession)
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
            if !Task.isCancelled {
                document = result
                if let result, !result.quote.numbered.isEmpty, isOriginalSession {
                    PatchReviews(store: store)?.record(path: file.path, version: result.quote.revision)
                }
            }
        }
    }

    private var isOriginalSession: Bool {
        guard let origin, let session = store.conversation?.session else { return false }
        return store.paired && store.draftSession == origin.pairing && store.currentSessionID == origin.sid
            && session.id == origin.sid && session.pid == origin.pid
    }

    private func append(_ quote: DiffQuote, rows: IndexSet) {
        guard !quoted, isOriginalSession, let origin, document?.quote.revision == quote.revision,
            let text = quote.draft(
                rows: rows, projectID: origin.pid, sessionID: origin.sid, turnID: origin.jid, path: origin.path,
                projectName: origin.projectName, agent: origin.agent)
        else { return }
        quoted = true
        store.appendDraft(text, sid: origin.sid, reviewTarget: origin.reviewTarget)
        quotedSID = origin.sid
        dismiss()
    }

    private func quoteBar(_ quote: DiffQuote) -> some View {
        HStack(spacing: 8) {
            if !isOriginalSession {
                Text("已切换会话，请回原会话追问。")
            } else if selection.rows.isEmpty {
                Label("点行号或长按选字追问", systemImage: "text.quote").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if !textSize.isAccessibilitySize {
                    Text(verbatim: String(quote.revision.prefix(8))).font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("补丁版本 \(String(quote.revision.prefix(8)))")
                }
            } else {
                Button("清空选行", systemImage: "xmark.circle") { selection = DiffSelection() }
                    .labelStyle(.iconOnly).font(.title3).frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("diff.clear")
                if !textSize.isAccessibilitySize {
                    Text("放入原会话草稿").foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Button("追问 \(selection.rows.count) 行") { append(quote, rows: selection.rows) }
                    .buttonStyle(.borderedProminent).layoutPriority(1)
                    .accessibilityHint("保留原稿，追加选中行和文件信息，返回输入框编辑")
                    .accessibilityIdentifier("diff.quote")
            }
        }
        .font(.footnote)
        .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 48)
        .background(.bar)
    }

    private struct Style: Equatable {
        let loaded: Bool
        let dark: Bool
        let size: DynamicTypeSize
    }
}

private struct DiffSelection: Equatable {
    var rows = IndexSet()
    var native = false
}

private struct PatchDocument {
    let quote: DiffQuote
    let text: NSAttributedString
    let hunks: [Int]  // UTF-16 offsets in the displayed text, including both line-number columns.
}

/// Use one selectable text container so long-press selection can cross lines and hunks.
private struct DiffText: UIViewRepresentable {
    let document: PatchDocument
    let wrap: Bool
    let findRequest: Int
    let jumpRequest: Int

    @Binding var selection: DiffSelection
    let onQuote: (IndexSet) -> Void

    @MainActor final class Cache: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: DiffText
        var updating = false
        var wasNative = false
        var marked = IndexSet()
        var document: NSAttributedString?
        var wrap: Bool?
        var findRequest = 0
        var jumpRequest = 0
        var lastJump: (offset: Int, origin: CGPoint)?

        init(_ parent: DiffText) { self.parent = parent }

        func textViewDidChangeSelection(_ view: UITextView) {
            guard !updating else { return }
            if view.selectedRange.length > 0 {
                let rows = parent.document.quote.rows(in: view.selectedRange)
                let next = DiffSelection(rows: rows, native: true)
                if parent.selection != next { parent.selection = next }
            } else if parent.selection.native {
                parent.selection = DiffSelection()
            }
        }

        func textView(
            _ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            let rows = parent.document.quote.rows(in: range)
            guard !rows.isEmpty else { return nil }
            let action = UIAction(title: "追问 \(rows.count) 行", image: UIImage(systemName: "text.quote")) {
                [onQuote = self.parent.onQuote] _ in onQuote(rows)
            }
            return UIMenu(children: [action] + suggestedActions)
        }

        // Only a tap on an actual number column opts into independent, non-contiguous line marks.
        private func gutterRow(_ gesture: UIGestureRecognizer) -> Int? {
            guard let view = gesture.view as? UITextView else { return nil }
            let point = gesture.location(in: view)
            let position = CGPoint(x: point.x - view.textContainerInset.left, y: point.y - view.textContainerInset.top)
            guard position.x >= 0, position.y >= 0 else { return nil }
            let layout = view.layoutManager
            let offset = layout.characterIndex(
                for: position, in: view.textContainer, fractionOfDistanceBetweenInsertionPoints: nil)
            guard let index = parent.document.quote.gutterRow(at: offset) else { return nil }
            let glyph = layout.glyphIndexForCharacter(at: offset)
            guard layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(position) else {
                return nil
            }
            return index
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            gutterRow(gestureRecognizer) != nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            other is UITapGestureRecognizer
        }

        @objc func selectRow(_ gesture: UITapGestureRecognizer) {
            guard let index = gutterRow(gesture) else { return }
            var rows = parent.selection.native ? IndexSet() : parent.selection.rows
            if rows.contains(index) {
                rows.remove(index)
            } else {
                rows.insert(index)
            }
            parent.selection = DiffSelection(rows: rows)
        }

        func updateMarks(in view: UITextView) {
            let quote = parent.document.quote
            let next = parent.selection.native ? IndexSet() : parent.selection.rows
            guard marked != next else { return }
            let storage = view.textStorage
            storage.beginEditing()
            for index in marked.symmetricDifference(next) {
                let start = quote.range(for: index).location
                let range = NSRange(location: start, length: quote.columns)
                var attributes = parent.document.text.attributes(at: start, effectiveRange: nil)
                if next.contains(index) {
                    attributes[.backgroundColor] = UIColor.systemYellow
                    attributes[.foregroundColor] = UIColor.black
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                storage.setAttributes(attributes, range: range)
            }
            storage.endEditing()
            marked = next
        }
    }

    func makeCoordinator() -> Cache { Cache(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.layoutManager.allowsNonContiguousLayout = true
        view.isEditable = false
        view.isSelectable = true
        view.isFindInteractionEnabled = true
        view.textContainerInset = UIEdgeInsets(top: 10, left: 10, bottom: 20, right: 12)
        view.textContainer.lineFragmentPadding = 0
        view.backgroundColor = .clear
        view.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Cache.selectRow(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let cache = context.coordinator
        cache.parent = self
        cache.updating = true
        defer {
            cache.updateMarks(in: view)
            cache.updating = false
        }
        if cache.wasNative && !self.selection.native && view.selectedRange.length > 0 {
            view.selectedTextRange = nil
        }
        cache.wasNative = self.selection.native
        if cache.findRequest != findRequest {
            cache.findRequest = findRequest
            cache.lastJump = nil
            view.findInteraction?.presentFindNavigator(showingReplace: false)
        }
        if cache.jumpRequest != jumpRequest {
            let forward = jumpRequest > cache.jumpRequest
            cache.jumpRequest = jumpRequest
            jump(in: view, cache: cache, forward: forward)
        }
        guard cache.wrap != wrap || cache.document !== document.text else { return }
        cache.lastJump = nil
        // A wrapped line may span many screens. Anchor the visible character, not the old pixel offset.
        let anchor = cache.document == nil ? nil : ReadingPosition(view)
        let selection = view.selectedRange
        if cache.wrap != wrap {
            cache.wrap = wrap
            view.textContainer.widthTracksTextView = wrap
            view.textContainer.size = CGSize(
                width: wrap ? max(1, view.bounds.width - 22) : .greatestFiniteMagnitude,
                height: .greatestFiniteMagnitude)
            view.showsHorizontalScrollIndicator = !wrap
        }
        if cache.document !== document.text {
            cache.document = document.text
            cache.marked = []
            view.attributedText = document.text
            if selection.location != NSNotFound, NSMaxRange(selection) <= document.text.length {
                view.selectedRange = selection
            }
        }
        anchor?.restore(in: view, wrap: wrap)
    }

    private func jump(in view: UITextView, cache: Cache, forward: Bool) {
        let hunks = document.hunks
        guard !hunks.isEmpty else { return }
        // Several hunks can share the same final screen. Keep navigating from the last
        // target until the reader scrolls, without replacing their text selection.
        let current: Int
        if let jump = cache.lastJump, jump.origin == view.contentOffset {
            current = jump.offset
        } else {
            current = ReadingPosition(view)?.offset ?? 0
        }
        // Find the first heading strictly below the reader, or the last strictly above.
        var low = 0
        var high = hunks.count
        while low < high {
            let mid = (low + high) / 2
            if hunks[mid] < current || (forward && hunks[mid] == current) {
                low = mid + 1
            } else {
                high = mid
            }
        }
        let index = forward ? low % hunks.count : (low == 0 ? hunks.count - 1 : low - 1)
        let target = hunks[index]
        let inset = CGPoint(x: view.textContainerInset.left, y: view.textContainerInset.top)
        guard let caret = ReadingPosition(offset: target, inset: inset).restore(in: view, wrap: wrap) else { return }
        cache.lastJump = (target, view.contentOffset)
        let marker = UIView(frame: CGRect(x: 0, y: caret.minY, width: view.bounds.width, height: caret.height))
        marker.isUserInteractionEnabled = false
        marker.backgroundColor = .systemBlue.withAlphaComponent(0.2)
        view.addSubview(marker)
        UIView.animate(withDuration: 0.6) {
            marker.alpha = 0
        } completion: { _ in
            marker.removeFromSuperview()
        }
        UIAccessibility.post(notification: .announcement, argument: "第 \(index + 1) 处改动，共 \(hunks.count) 处")
    }

    private struct ReadingPosition {
        let offset: Int
        let inset: CGPoint

        init(offset: Int, inset: CGPoint) {
            self.offset = offset
            self.inset = inset
        }

        @MainActor init?(_ view: UITextView) {
            let point = CGPoint(
                x: view.bounds.minX + view.textContainerInset.left,
                y: view.bounds.minY + view.textContainerInset.top)
            guard let position = view.closestPosition(to: point) else { return nil }
            offset = view.offset(from: view.beginningOfDocument, to: position)
            let caret = view.caretRect(for: position)
            inset = CGPoint(x: caret.minX - view.bounds.minX, y: caret.minY - view.bounds.minY)
        }

        @discardableResult @MainActor func restore(in view: UITextView, wrap: Bool) -> CGRect? {
            guard let position = view.position(from: view.beginningOfDocument, offset: offset) else { return nil }
            let caret = view.caretRect(for: position)
            view.layoutIfNeeded()
            let limit = view.adjustedContentInset
            let maxX = view.contentSize.width - view.bounds.width + limit.right
            let maxY = view.contentSize.height - view.bounds.height + limit.bottom
            view.contentOffset = CGPoint(
                x: wrap ? -limit.left : max(-limit.left, min(maxX, caret.minX - inset.x)),
                y: max(-limit.top, min(maxY, caret.minY - inset.y)))
            return caret
        }
    }
}

private enum PatchFormatter {
    @concurrent static func format(_ patch: String, size: CGFloat, dark: Bool) async -> sending PatchDocument? {
        let quote = DiffQuote(patch: patch)
        let lines = quote.lines
        let columns = quote.columns

        // Build a single backing string. Assign runs below without allocating and
        // appending two temporary attributed strings for every numbered line.
        var text = ""
        text.reserveCapacity(patch.utf8.count + lines.count * columns)
        for line in lines {
            if Task.isCancelled { return nil }
            quote.appendPrefix(for: line, to: &text)
            text += line.text
            text += "\n"
        }
        let font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let gutter = UIFont.monospacedSystemFont(ofSize: size * 0.85, weight: .regular)
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = size * 1.5
        style.defaultTabInterval = size * 2.4
        style.tabStops = []
        let width = ("0" as NSString).size(withAttributes: [.font: gutter]).width * CGFloat(columns)
        // A large font or a six-digit diff can otherwise leave almost no width for continuations.
        style.headIndent = width <= 84 ? width : size
        let added =
            dark
            ? UIColor(red: 0.59, green: 0.88, blue: 0.66, alpha: 1)
            : UIColor(red: 0.08, green: 0.41, blue: 0.20, alpha: 1)
        let removed =
            dark
            ? UIColor(red: 1, green: 0.7, blue: 0.66, alpha: 1) : UIColor(red: 0.65, green: 0.14, blue: 0.16, alpha: 1)
        typealias Attributes = [NSAttributedString.Key: Any]
        func attributes(_ font: UIFont, _ ink: UIColor, _ paper: UIColor) -> Attributes {
            [.font: font, .foregroundColor: ink, .backgroundColor: paper, .paragraphStyle: style]
        }
        func pair(_ ink: UIColor, _ paper: UIColor) -> (gutter: Attributes, code: Attributes) {
            (attributes(gutter, .secondaryLabel, paper), attributes(font, ink, paper))
        }
        let addition = pair(added, .systemGreen.withAlphaComponent(0.12))
        let deletion = pair(removed, .systemRed.withAlphaComponent(0.10))
        let context = pair(.label, .clear)
        let hunk = attributes(font, .systemBlue, .systemBlue.withAlphaComponent(0.1))
        let metadata = attributes(font, .secondaryLabel, .clear)

        let result = NSMutableAttributedString(string: text)
        var hunks = [Int]()
        result.beginEditing()
        for (index, line) in lines.enumerated() {
            if Task.isCancelled { break }
            let range = quote.range(for: index)
            var start = range.location
            let code: Attributes
            if let location = line.location {
                let paint = location.old == nil ? addition : location.new == nil ? deletion : context
                result.setAttributes(paint.gutter, range: NSRange(location: start, length: columns))
                start += columns
                code = paint.code
            } else if line.isHunk {
                hunks.append(start)
                code = hunk
            } else {
                code = metadata
            }
            result.setAttributes(code, range: NSRange(location: start, length: NSMaxRange(range) - start))
        }
        result.endEditing()
        if Task.isCancelled { return nil }
        return PatchDocument(quote: quote, text: result, hunks: hunks)
    }
}

import AppKit
import Combine
import QuickLook
import SwiftUI

extension Step {
    // A stream can finish with a separate newline block. Check the first
    // non-whitespace character without trimming or copying a long answer.
    fileprivate var hasTranscriptReply: Bool { kind == "text" && body.contains { !$0.isWhitespace } }

    var isTranscriptCommand: Bool { kind == "tool" && isCommand }

    fileprivate func isTranscriptRow(showTools: Bool) -> Bool {
        kind != "tool" || (!isCommand && (showTools || state == "busy" || state == "error"))
    }
}

// Keep indices into the immutable turns snapshot instead of copying each turn
// into every row. A long run can contain hundreds of separate tool calls.
struct TranscriptRow: Identifiable, Equatable {
    let id: TranscriptID
    let turn: Int
    var step: Int?

    static func rows(
        _ t: Turn, index i: Int, showTools: Bool, commandsExpanded: Bool = false, reusing prior: [Self] = []
    ) -> [Self] {
        let header = Self(id: .header(t.id), turn: i)
        guard t.phase != "queued" else { return [header] }
        // Keep the exact same buffer while only the streamed body changes. Start
        // copying at the first actual difference in identity, position or visibility.
        var result = prior
        var count = 0
        func emit(_ row: Self) {
            if count == result.count {
                result.append(row)
            } else if result[count] != row {
                result[count] = row
            }
            count += 1
        }
        emit(header)
        var lastGuest: Int?
        var waiting = false
        var hasCommands = false
        let done = t.done
        for j in t.blocks.indices {
            let step = t.blocks[j]
            if step.isTranscriptCommand {
                // One disclosure for the entire live turn. Keep individual commands
                // in chronological order when expanded, interleaved with replies.
                if done { continue }
                if !hasCommands {
                    emit(Self(id: .commands(t.id), turn: i))
                    hasCommands = true
                }
                if !commandsExpanded { continue }
            } else if !step.isTranscriptRow(showTools: showTools) { continue }
            emit(Self(id: .step(t.id, step.id), turn: i, step: j))
            guard step.kind == "subagent" else { continue }
            // Emit in display order. Inserting a summary later would shift the
            // answer on every frame, even when the guests have long since finished.
            if lastGuest == nil { lastGuest = t.blocks.lastIndex { $0.kind == "subagent" } }
            waiting = waiting || step.state == "busy"
            guard j == lastGuest, !waiting else { continue }
            if ["prepare", "upload", "run"].contains(t.phase)
                || t.blocks[(j + 1)...].contains(where: \.hasTranscriptReply)
            {
                emit(Self(id: .summary(t.id), turn: i))
            }
        }
        if done || !t.files.isEmpty { emit(Self(id: .footer(t.id), turn: i)) }
        if count < result.count { result.removeLast(result.count - count) }
        return result
    }
}

// A mounted turn only needs a new row list when that turn actually changes.
// Keep row descriptors, not old messages. In particular an edit in the composer
// must not walk the tool calls of every visible turn.
final class TranscriptRowIndex {
    private struct Key: Equatable {
        let session, turn: String
        let revision: UInt64
        let index: Int
        let showTools, commandsExpanded: Bool
    }

    private var cached: (key: Key, rows: [TranscriptRow])?

    func rows(
        _ turn: Turn, index: Int, revision: UInt64?, showTools: Bool, commandsExpanded: Bool = false
    ) -> [TranscriptRow] {
        guard let revision else {
            return TranscriptRow.rows(turn, index: index, showTools: showTools, commandsExpanded: commandsExpanded)
        }
        let key = Key(session: turn.sid, turn: turn.id, revision: revision, index: index,
                      showTools: showTools, commandsExpanded: commandsExpanded)
        if let cached, cached.key == key { return cached.rows }
        let rows = TranscriptRow.rows(turn, index: index, showTools: showTools,
                                      commandsExpanded: commandsExpanded, reusing: cached?.rows ?? [])
        cached = (key, rows)
        return rows
    }
}

extension Submission {
    fileprivate var transcriptID: TranscriptID { .pending(id) }
}

extension TranscriptID {
    fileprivate var parent: String? {
        switch self {
        case .header(let id), .step(let id, _), .commands(let id), .summary(let id), .footer(let id): return id
        default: return nil
        }
    }
}

enum TranscriptOpening: Equatable {
    case latest, waiting, finished
    case restore(TranscriptPosition)
    case reveal(TranscriptID)

    var position: TranscriptPosition? {
        switch self {
        case .restore(let saved): return saved
        case .reveal(.turn(let id)): return TranscriptPosition(id: .header(id), top: 0)
        case .reveal(let id): return TranscriptPosition(id: id, top: 0)
        default: return nil
        }
    }
}

extension Workspace {
    func transcriptOpening(initialized: Bool, importedCount: Int?) -> TranscriptOpening {
        if let target = transcriptRevealTarget {
            // An imported prefix can arrive after a deep link has been consumed.
            // Keep the live request until its destination is laid out below that prefix.
            if current?.imported != nil && importedCount == nil { return .waiting }
            return .reveal(target)
        }
        guard !initialized else { return .finished }
        guard let sid = library.selected, let saved = transcriptReading[sid] else { return .latest }
        // Loading a snapshot prepends rows. Do not scroll to an estimate above missing messages.
        if current?.imported != nil && importedCount == nil { return .waiting }
        switch saved.id {
        case .imported(let i):
            return (0..<(importedCount ?? 0)).contains(i) ? .restore(saved) : .latest
        case .pending(let id), .header(let id):
            if case .pending = saved.id, outbox.contains(where: { $0.id == id }) { return .restore(saved) }
            // The same request might have become an ordinary turn or an inline instruction.
            if indexedTurn(id, in: sid) != nil {
                return .restore(TranscriptPosition(id: .header(id), top: saved.top))
            }
            if let parent = steeringParent(id, in: sid) {
                let target: TranscriptID = parent.phase == "queued" ? .header(parent.id) : .step(parent.id, id)
                return .restore(TranscriptPosition(id: target, top: saved.top))
            }
            return .latest
        default:
            guard let id = saved.id.parent, let turn = indexedTurn(id, in: sid) else { return .latest }
            // A hidden tool, removed answer or replaced footer falls back to its own prompt.
            if turn.phase != "queued" {
                switch saved.id {
                case .step(_, let step):
                    if let block = turn.blocks.first(where: { $0.id == step }) {
                        if block.isTranscriptCommand && !turn.done {
                            return .restore(TranscriptPosition(id: .commands(id), top: 0))
                        }
                        if block.isTranscriptRow(showTools: library.showTools) { return .restore(saved) }
                    }
                case .footer:
                    if turn.done || !turn.files.isEmpty { return .restore(saved) }
                case .commands, .summary:
                    let rows = TranscriptRow.rows(turn, index: 0, showTools: library.showTools)
                    if rows.contains(where: { $0.id == saved.id }) { return .restore(saved) }
                default: break
                }
            }
            return .restore(TranscriptPosition(id: .header(id), top: 0))
        }
    }

    // Resolve against the live rows. The turn may have changed since the search
    // snapshot, and an outbox item may already be a turn or a steering step.
    var transcriptRevealTarget: TranscriptID? {
        guard let id = revealTurnID, let sid = library.selected else { return nil }
        if id.hasPrefix("imported/"), let origin = current?.imported,
            let index = ImportedMessageLink.index(id, session: sid, count: origin.count)
        {
            return .imported(index)
        }
        if let turn = indexedTurn(id, in: sid) {
            guard let content = revealContent, content.turn == id, turn.phase != "queued" else { return .turn(id) }
            guard let step = content.step else { return turn.files.isEmpty ? .turn(id) : .footer(id) }
            guard !step.isEmpty, turn.blocks.contains(where: {
                $0.id == step && ($0.kind == "text" || $0.kind == "steer") && !$0.body.isEmpty
            }) else { return .turn(id) }
            return .step(id, step)
        }
        if let parent = steeringParent(id, in: sid) {
            return parent.phase == "queued" ? .turn(parent.id) : .step(parent.id, id)
        }
        return outbox.contains { $0.id == id } ? .pending(id) : nil
    }
}

private struct EndPosition: Equatable {
    let contentHeight: CGFloat
    let viewportHeight: CGFloat
    let nearEnd: Bool
}

private struct TranscriptLocation: Equatable {
    let position: TranscriptPosition
    let turn: Int?
}

private struct TranscriptLayout: Equatable {
    let column: CGFloat
    let order: UInt64
    let importedCount: Int?

    // A turn appended below the reader does not move their bookmark. An
    // insertion before it changes its slot even when the total is unchanged.
    func moves(_ row: TranscriptLocation, from prior: Self, sections: [TranscriptSection]) -> Bool {
        if column != prior.column { return true }
        if case .imported = row.position.id { return false }
        if importedCount != prior.importedCount { return true }
        guard let index = row.turn, let id = row.position.id.parent else { return true }
        return !sections.indices.contains(index) || sections[index].id != .turn(id)
    }
}

// Only the marker backgrounds observe a search jump. Passing its target
// through TranscriptStack would invalidate the entire list on both edges.
@MainActor
private final class TranscriptTarget: ObservableObject {
    @Published var id: TranscriptID?
}

// Only the row at the top reports movement. Keep it outside SwiftUI state so
// reading a long paragraph never invalidates the stack for each scrolled point.
@MainActor
private final class TranscriptViewport: Equatable {
    nonisolated static func == (lhs: TranscriptViewport, rhs: TranscriptViewport) -> Bool { lhs === rhs }
    var location: TranscriptLocation?
    var visible: TranscriptPosition? { location?.position }
    let target = TranscriptTarget()
    private var measured: TranscriptPosition?
    private var waitingForMarker: Task<Void, Never>?
    // SwiftUI can deliver the incoming session's layout to the retiring view.
    var session: String?
    weak var workspace: Workspace?
    var userScrolling = false
    var markerID: TranscriptID?
    weak var marker: NSView?
    // A new turn must not reparent its predecessor. Keep the split at
    // the first mounted live section, even as more turns are appended.
    // A prepend can change the index without changing the section's ID.
    private var tailStart: TranscriptSection?

    func tailIndex(in sections: [TranscriptSection]) -> Int {
        guard let last = sections.last else { tailStart = nil; return 0 }
        if let start = tailStart {
            if sections.indices.contains(start.index), sections[start.index].id == start.id { return start.index }
            if let moved = sections.first(where: { $0.id == start.id }) {
                tailStart = moved
                return moved.index
            }
        }
        tailStart = last
        return last.index
    }

    var lastPosition: EndPosition?
    weak var tail: NSView?

    // After a long programmatic jump SwiftUI can retain the previous stack
    // estimate even while the end spacer is visible. Read the mounted marker.
    var atLatest: Bool {
        if let tail, tail.window != nil, let clip = tail.enclosingScrollView?.contentView, tail.bounds.height > 0 {
            let frame = tail.convert(tail.bounds, to: clip)
            if frame.intersects(clip.bounds) {
                return clip.isFlipped ? frame.maxY <= clip.bounds.maxY + 4 : frame.minY >= clip.bounds.minY - 4
            }
        }
        return lastPosition?.nearEnd == true
    }
    var returningToEnd: Task<Void, Never>?
    var mounted = true
    private var pendingFollow: (() -> Void)?

    // Several subviews can grow during the same layout pass. Only the latest
    // request should be allowed to move the clip view when layout has settled.
    func follow(_ scroll: @escaping () -> Void) {
        if pendingFollow == nil {
            DispatchQueue.main.async { [weak self] in
                guard let self, let action = self.pendingFollow else { return }
                self.pendingFollow = nil
                if self.mounted && self.lastPosition?.nearEnd != true { action() }
            }
        }
        pendingFollow = scroll
    }

    func cancelFollow() { pendingFollow = nil }

    func measure(_ id: TranscriptID?) {
        guard target.id != id else { return }
        waitingForMarker?.cancel()
        waitingForMarker = nil
        measured = nil
        marker = nil
        markerID = nil
        target.id = id
    }

    func report(_ position: TranscriptPosition) {
        guard target.id == position.id, measured != position else { return }
        measured = position
        waitingForMarker?.cancel()
        waitingForMarker = nil
    }

    // Once the hit has reported its real frame, let AppKit finish this
    // layout and check again on the next main-queue turn. Recycled/missing
    // rows still wait for a geometry notification or the fallback timer.
    func waitForLayout(revealing: Bool) async {
        if revealing, measured != nil, marker?.window != nil {
            await withCheckedContinuation { next in
                DispatchQueue.main.async { next.resume() }
            }
            if !Task.isCancelled { marker?.window?.contentView?.layoutSubtreeIfNeeded() }
            return
        }
        let waiter = Task<Void, Never> { try? await Task.sleep(for: .milliseconds(20)) }
        waitingForMarker = waiter
        await withTaskCancellationHandler {
            await waiter.value
        } onCancel: {
            waiter.cancel()
        }
    }

    // ScrollViewReader mounts the row. Correct only its local offset, independent
    // of LazyVStack's estimates for other rows and any messages inserted above.
    func align(_ position: TranscriptPosition, matching term: String?) -> (settled: Bool, atEnd: Bool)? {
        guard let measured, measured.id == position.id,
            markerID == position.id, let marker, marker.window != nil,
            let scroll = marker.enclosingScrollView, marker.bounds.height > 0
        else { return nil }
        let clip = scroll.contentView
        let row = marker.convert(marker.bounds, to: clip)
        guard measured.top < clip.bounds.height, measured.top + row.height > 0 else { return nil }
        var bounds = clip.bounds
        var top = max(position.top, min(0, 12 - row.height))
        if let term, let match = MessageMarkdown.matchFrame(term, row: position.id, in: scroll) {
            let relative = clip.isFlipped ? match.minY - row.minY : row.maxY - match.maxY
            // Keep the block header when the hit fits on the opening screen.
            // Deep matches need their own offset and a few lines of context.
            if relative + match.height > clip.bounds.height - 12 {
                top = max(12 - row.height, min(0, clip.bounds.height * 0.22 - relative))
            }
        }
        // A lazy stack can retain a recycled AppKit marker at an estimated
        // location. Only SwiftUI knows the row's current offset in this pane.
        let delta = measured.top - top
        bounds.origin.y += clip.isFlipped ? delta : -delta
        let destination = clip.constrainBoundsRect(bounds).origin
        let settled = abs(destination.y - clip.bounds.minY) < 1
        if !settled {
            clip.scroll(to: destination)
            scroll.reflectScrolledClipView(clip)
        }
        // A shorter replacement or larger window can bring a former bookmark back to the tail.
        let atEnd = clip.isFlipped
            ? clip.bounds.maxY >= clip.documentRect.maxY - 4
            : clip.bounds.minY <= clip.documentRect.minY + 4
        return (settled, atEnd)
    }
}

// Only the current jump or bookmark needs a native measurement.
private struct TranscriptMarker: NSViewRepresentable {
    let viewport: TranscriptViewport
    let id: TranscriptID
    func makeNSView(context: Context) -> NSView {
        NSView()
    }
    func updateNSView(_ view: NSView, context: Context) {
        guard viewport.target.id == id else { return }
        viewport.markerID = id
        viewport.marker = view
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

private struct TranscriptEndMarker: NSViewRepresentable {
    let viewport: TranscriptViewport
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { viewport.tail = view }
}

private struct TranscriptTracking: Equatable {
    let viewport: TranscriptViewport
    let session: String?
}

private struct TranscriptMarkerSlot: View {
    let viewport: TranscriptViewport
    let id: TranscriptID
    @ObservedObject var target: TranscriptTarget

    var body: some View {
        if target.id == id {
            TranscriptMarker(viewport: viewport, id: id)
                // A short last row cannot reach the top. Its actual offset
                // still lets align() recognize the clamped end immediately.
                .onGeometryChange(for: CGFloat.self) {
                    $0.frame(in: .named("thread")).minY
                } action: { top in
                    viewport.report(TranscriptPosition(id: id, top: top))
                }
        }
    }
}

extension View {
    fileprivate func transcriptAnchor(_ id: TranscriptID, _ tracking: TranscriptTracking, turn: Int? = nil)
        -> some View
    {
        background {
            TranscriptMarkerSlot(viewport: tracking.viewport, id: id, target: tracking.viewport.target)
        }
        .onGeometryChange(for: TranscriptLocation?.self) { geometry in
            let frame = geometry.frame(in: .named("thread"))
            // Include the 12pt inter-row gap and the first row's 18pt inset.
            guard frame.minY <= 18, frame.maxY > 6 else { return nil }
            return TranscriptLocation(position: TranscriptPosition(id: id, top: frame.minY), turn: turn)
        } action: { location in
            // The outgoing stack can be laid out at the incoming clip origin
            // before onDisappear. That is no longer the reader's position.
            let viewport = tracking.viewport
            guard let location, viewport.mounted, viewport.session == tracking.session,
                viewport.workspace?.library.selected == tracking.session
            else { return }
            viewport.location = location
        }
    }

    @ViewBuilder fileprivate func observeTranscriptScrolling(_ viewport: TranscriptViewport) -> some View
    {
        if #available(macOS 15.0, *) {
            // The explicit end/reading anchor task owns initial positioning.
            // A second initialOffset anchor can swallow the first wheel event
            // when a previous transcript has just left a resized window.
            self.onScrollPhaseChange { _, phase in
                // A wheel gesture and a new streamed line can land in the same
                // layout pass. Don't mistake that gesture for a resize alone.
                viewport.userScrolling = phase == .interacting || phase == .decelerating
            }
        } else {
            self
        }
    }
}

struct Transcript: View {
    @EnvironmentObject var ws: Workspace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let column: CGFloat
    @State private var viewport = TranscriptViewport()
    @State private var autoFollow = true
    @State private var initialized = false
    @State private var stagedFooter: TranscriptID?
    @State private var reflow: TranscriptPosition?
    @State private var iconOver = false
    @State private var imported: [ImportedMessage]?
    @State private var importError = false
    var body: some View {
        GeometryReader { box in
            let height = box.size.height
            let selected = ws.library.selected
            let origin = ws.current?.imported
            let sections = ws.transcriptIndex.sections(in: ws)
            let opening = ws.transcriptOpening(
                initialized: initialized, importedCount: importError ? 0 : imported?.count)
            let target = opening == .finished ? reflow : destination(for: opening, in: selected)
            let layout = TranscriptLayout(
                column: column, order: selected.map { ws.transcriptOrderRevision($0) } ?? 0,
                importedCount: imported?.count)
            // Capture the old coordinates before new rows or wrapping can
            // publish another top row during this layout pass.
            let bookmark = viewport.location
            ScrollViewReader { reader in
                ScrollView {
                    TranscriptStack(
                        sections: sections, column: column, outbox: ws.outbox, origin: origin,
                        sameAgent: origin.map { ws.options.agent == $0.source } ?? false,
                        imported: imported, importError: importError,
                        tracking: TranscriptTracking(viewport: viewport, session: selected)
                    ).equatable()
                        .padding(.top, 18).frame(width: column)
                        .frame(maxWidth: .infinity)
                        // Read the whole stack, even when its last row has been recycled.
                        // Moving within history doesn't publish a new coordinate for
                        // every pixel. Content growth counts separately from scrolling.
                        .onGeometryChange(for: EndPosition.self) { geo in
                            let frame = geo.frame(in: .named("thread"))
                            return EndPosition(
                                contentHeight: frame.height, viewportHeight: height,
                                nearEnd: frame.maxY <= height + 4)
                        } action: { position in
                            guard viewport.session == selected, ws.library.selected == selected else { return }
                            // A taller draft or a new attachment can move the bottom
                            // out of view without changing the transcript itself.
                            let changedViewport = position.viewportHeight != viewport.lastPosition?.viewportHeight
                            let resized = changedViewport || position.contentHeight != viewport.lastPosition?.contentHeight
                            viewport.lastPosition = position
                            guard viewport.returningToEnd == nil, opening != .waiting,
                                target == nil, ws.transcriptRevealTarget == nil
                            else {
                                return
                            }
                            if changedViewport && initialized && autoFollow && !viewport.userScrolling {
                                // AppKit can briefly report the old end while its clip is resizing.
                                // Keep following until two layout passes agree on the new bounds.
                                returnToEnd(reader, session: selected)
                            } else if position.nearEnd {
                                viewport.cancelFollow()
                                if !autoFollow { autoFollow = true }
                            } else if initialized && autoFollow {
                                if resized && !viewport.userScrolling {
                                    // A streamed paragraph can grow by more than a screen.
                                    // Recheck the intent after the new rows have been laid out.
                                    viewport.follow {
                                        guard ws.library.selected == selected, autoFollow,
                                            ws.transcriptRevealTarget == nil
                                        else { return }
                                        if viewport.userScrolling {
                                            if !viewport.atLatest { autoFollow = false }
                                            return
                                        }
                                        reader.scrollTo(TranscriptID.end, anchor: .bottom)
                                    }
                                } else {
                                    viewport.cancelFollow()
                                    autoFollow = false
                                }
                            }
                        }
                }
                .observeTranscriptScrolling(viewport)
                .coordinateSpace(name: "thread")
                .onAppear {
                    viewport.session = selected
                    viewport.workspace = ws
                    viewport.mounted = true
                }
                .onDisappear {
                    viewport.mounted = false
                    viewport.returningToEnd?.cancel()
                    viewport.returningToEnd = nil
                    viewport.cancelFollow()
                    guard initialized, let selected = viewport.session, ws.conversation(selected) != nil else { return }
                    // A quick second switch can happen before the restored row reports
                    // its geometry. Don't erase the last known bookmark in that gap.
                    if autoFollow {
                        ws.transcriptReading.remove(selected)
                    } else if let visible = reflow ?? viewport.visible {
                        ws.transcriptReading[selected] = visible
                    }
                }
                .onChange(of: layout) { prior, current in
                    guard let selected, viewport.session == selected, ws.library.selected == selected,
                        initialized, !autoFollow, !viewport.userScrolling, viewport.returningToEnd == nil,
                        opening == .finished, reflow == nil, let bookmark,
                        current.moves(bookmark, from: prior, sections: sections)
                    else { return }
                    if let id = bookmark.position.id.parent, ws.indexedTurn(id, in: selected) == nil { return }
                    if case .pending(let id) = bookmark.position.id, !ws.outbox.contains(where: { $0.id == id }) {
                        return
                    }
                    reflow = bookmark.position
                }
                .task(id: ws.library.selected) {
                    guard let session = ws.current, let origin = session.imported else { return }
                    let root = Identity.root
                    let rows = await Task.detached(priority: .userInitiated) {
                        try? ImportedTranscript.read(root: root, sid: session.id, origin: origin)
                    }.value
                    guard !Task.isCancelled, viewport.mounted, ws.library.selected == session.id else { return }
                    importError = rows == nil
                    imported = rows
                    guard opening != .waiting else { return }
                    viewport.follow {
                        guard ws.library.selected == selected, autoFollow, !viewport.userScrolling,
                            ws.transcriptRevealTarget == nil
                        else { return }
                        reader.scrollTo(TranscriptID.end, anchor: .bottom)
                    }
                }
                .onChange(of: ws.scrollID) { _, _ in
                    guard viewport.session == selected, ws.library.selected == selected else { return }
                    returnToEnd(reader, session: selected)
                }
                .task(id: Navigation(intent: opening, target: target, text: ws.revealText)) {
                    guard !Task.isCancelled, viewport.session == selected, ws.library.selected == selected,
                        opening != .finished || target == reflow,
                        ws.transcriptOpening(
                            initialized: initialized, importedCount: importError ? 0 : imported?.count) == opening
                    else { return }
                    viewport.measure(target?.id)
                    if opening != .finished, reflow != nil { reflow = nil }
                    if let position = target {
                        await navigate(to: position, intent: opening, session: selected, reader: reader)
                        if !Task.isCancelled, opening == .finished { reflow = nil }
                    } else if opening == .latest {
                        autoFollow = true
                        await Task.yield()
                        guard !Task.isCancelled, viewport.mounted, ws.library.selected == selected,
                            ws.transcriptRevealTarget == nil, !initialized
                        else { return }
                        // The lazy list can first land far from the true end while
                        // heights are estimated. Use the same measured alignment
                        // as an explicit jump, respecting any intervening gesture.
                        returnToEnd(reader, session: selected)
                    }
                }
                .overlay(alignment: .bottom) {
                    if initialized && !autoFollow {
                        Button {
                            returnToEnd(reader, session: selected, animate: !reduceMotion)
                        } label: {
                            Image(systemName: "arrow.down").font(.system(size: 14, weight: .medium))
                                .frame(width: 32, height: 32).background(iconOver ? Ink.flat : Ink.input, in: Circle())
                                .overlay(Circle().stroke(Ink.line))
                                .contentShape(Circle())
                        }.buttonStyle(.plain).onHover { iconOver = $0 }
                            .shadow(color: .black.opacity(0.07), radius: 5, x: 0, y: 2)
                            .padding(.bottom, 4).accessibilityLabel("回到最新消息")
                            .help("回到最新消息并跟随回复")
                    }
                }
            }
        }
    }

    private func returnToEnd(_ reader: ScrollViewProxy, session: String?, animate: Bool = false) {
        guard viewport.mounted, viewport.session == session, ws.library.selected == session else { return }
        // A click on “回到最新消息” or a send supersedes a pending search jump.
        if ws.revealTurnID != nil { ws.revealTurnID = nil }
        viewport.cancelFollow()
        reflow = nil
        initialized = true
        autoFollow = true
        viewport.returningToEnd?.cancel()
        viewport.returningToEnd = Task { @MainActor in
            defer {
                if !Task.isCancelled {
                    viewport.returningToEnd = nil
                    if !viewport.atLatest { autoFollow = false }
                }
            }
            // Scrolling over unmeasured turns can change the document height again.
            var stable = 0
            for pass in 0..<12 {
                guard !Task.isCancelled, viewport.mounted, ws.library.selected == session,
                    ws.transcriptRevealTarget == nil
                else { return }
                if viewport.userScrolling {
                    autoFollow = viewport.atLatest
                    return
                }
                let animated = animate && pass == 0
                if pass > 0 && viewport.atLatest && viewport.tail?.window != nil {
                    stable += 1
                    if stable == 2 { return }
                } else {
                    stable = 0
                    withAnimation(animated ? .easeOut(duration: 0.15) : nil) {
                        // Seek a real section first. An isolated end spacer can be
                        // mounted while the lazy stack still has no visible turn.
                        if pass == 3, viewport.tail?.window == nil, let first = ws.history.first {
                            // LazyVStack can leave only the estimated bottom mounted.
                            // Rebase on a known turn once before asking for the end.
                            reader.scrollTo(TranscriptID.turn(first.id), anchor: .top)
                        } else if pass == 4, ws.outbox.isEmpty, let last = ws.history.last {
                            reader.scrollTo(TranscriptID.turn(last.id), anchor: .bottom)
                        } else {
                            reader.scrollTo(TranscriptID.end, anchor: .bottom)
                        }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(animated ? 160 : 25)) } catch { return }
            }
        }
    }

    private struct Navigation: Equatable {
        let intent: TranscriptOpening
        let target: TranscriptPosition?
        let text: String?
    }

    // When entering a turn with a long answer, the file summary is the last
    // child of a second lazy list. Mount its preceding reply before seeking it.
    private func destination(for opening: TranscriptOpening, in session: String?) -> TranscriptPosition? {
        guard !initialized, let session, let saved = opening.position, case .footer(let jid) = saved.id,
            stagedFooter != saved.id, let reply = ws.indexedTurn(jid, in: session)?.transcriptLastReply
        else { return opening.position }
        return TranscriptPosition(id: .step(jid, reply), top: 0)
    }

    // The outer turn and its lazy rows can be laid out on different frames.
    // Wait for a measured row, then verify the offset after the next layout.
    // Changing the selection or the search result cancels this view task.
    private func navigate(
        to saved: TranscriptPosition, intent: TranscriptOpening, session: String?, reader: ScrollViewProxy
    ) async {
        viewport.cancelFollow()
        viewport.returningToEnd?.cancel()
        viewport.returningToEnd = nil
        autoFollow = false
        // Find may have re-read a restored file while this pane still showed
        // its load error. Mount the snapshot that supplied the actual result.
        if case .imported(let index) = saved.id, let rows = ws.revealImported, rows.indices.contains(index) {
            imported = rows
            importError = false
        }
        let send = ws.scrollID
        let revealing: Bool
        if case .reveal = intent { revealing = true } else { revealing = false }
        var stable = 0
        var atEnd = false
        for pass in 0..<16 {
            // A reflow usually leaves the target mounted. Measure in place
            // before scrolling, so a paragraph read midway never flashes its top.
            if pass > 0 || intent == .finished { await viewport.waitForLayout(revealing: revealing) }
            guard !Task.isCancelled, viewport.mounted, ws.library.selected == session, ws.scrollID == send,
                ws.transcriptOpening(initialized: initialized, importedCount: importError ? 0 : imported?.count) == intent
            else { return }
            if viewport.userScrolling { break }
            let parent = saved.id.parent
            let inTurn = parent != nil && viewport.visible?.id.parent == parent
            let mounted = viewport.markerID == saved.id && viewport.marker?.window != nil
            if pass == 5 && !inTurn && !mounted, let parent, let first = ws.history.first, parent != first.id
            {
                // A stale estimate can keep skipping the target. Rebase once on
                // the first known turn before asking the lazy list to seek again.
                reader.scrollTo(TranscriptID.turn(first.id), anchor: .top)
                continue
            }
            if let result = viewport.align(saved, matching: ws.revealText) {
                atEnd = result.atEnd
                stable = result.settled ? stable + 1 : 0
                if stable >= 2 { break }
            } else {
                stable = 0
                if let parent, !inTurn && !mounted, pass.isMultiple(of: 2) {
                    reader.scrollTo(TranscriptID.turn(parent), anchor: .top)
                } else {
                    reader.scrollTo(saved.id, anchor: .top)
                }
            }
        }
        if intent.position != nil, saved != intent.position && !viewport.userScrolling {
            stagedFooter = intent.position?.id
            return
        }
        if case .restore = intent, !viewport.userScrolling, let session,
            let selection = ws.transcriptSelections[session], let window = viewport.marker?.window
        {
            MessageMarkdown.revealSelection(in: window, row: selection.row)
        }
        autoFollow = atEnd && !viewport.userScrolling
        initialized = true
        if revealing { ws.revealTurnID = nil }
    }
}

private struct OutboxItem: View {
    @EnvironmentObject var ws: Workspace
    let request: Submission
    let column: CGFloat
    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if !request.attachments.isEmpty { AttachmentStrip(items: request.attachments) }
            if !request.prompt.isEmpty {
                let row = request.transcriptID
                TranscriptLiteral(request.prompt, spacing: 4, bookmark: ws.selectionBookmark(request.sid, row),
                                  row: row).equatable()
                    .padding(13)
                    .background(Ink.flat, in: RoundedRectangle(cornerRadius: 17))
                    .frame(maxWidth: column * 0.79, alignment: .trailing)
            }
            if let message = request.rejection {
                Text(message).foregroundStyle(Ink.amber).textSelection(.enabled)
                HStack {
                    Text("\(AgentInfo.short(request.agent)) · \(request.mode.title)").foregroundStyle(Ink.muted)
                    Button("重新编辑") { ws.editRejected(request) }.buttonStyle(SoftStyle())
                    if request.steerTo != nil {
                        Button(ws.currentRunning == nil ? "单独发送" : "改为排队") {
                            ws.retry(request, asTurn: true)
                        }.buttonStyle(SoftStyle())
                    } else {
                        Button("重试") { ws.retry(request) }.buttonStyle(SoftStyle())
                    }
                }
            } else {
                HStack(spacing: 7) {
                    Waiting(size: 11)
                    Text(ws.ready ? (request.steerTo == nil ? "正在提交" : "正在提交引导") : "已保存在本机，连接恢复后自动发送")
                    if !ws.ready { Button("重新连接") { ws.connect() }.buttonStyle(.plain).foregroundStyle(Ink.accent) }
                }.foregroundStyle(Ink.muted)
            }
        }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .trailing)
    }
}

// Keep SwiftUI's lazy row list intact across streamed tokens. Only mounted
// rows look up the latest contents, including changes to queue eligibility.
private struct TranscriptStack: View, Equatable {
    let sections: [TranscriptSection]
    let column: CGFloat
    let outbox: [Submission]
    let origin: HistoryOrigin?
    let sameAgent: Bool
    let imported: [ImportedMessage]?
    let importError: Bool
    let tracking: TranscriptTracking

    @ViewBuilder private var history: some View {
        if let origin {
            if let imported {
                ForEach(imported.indices, id: \.self) { index in
                    ImportedBubble(message: imported[index], origin: origin, column: column, sid: tracking.session, index: index)
                        .padding(.bottom, 16)
                        .transcriptAnchor(.imported(index), tracking)
                        .id(TranscriptID.imported(index))
                }
                HistoryBoundary(origin: origin, sameAgent: sameAgent)
                    .padding(.bottom, 16)
            } else if importError {
                Label("无法读取导入的聊天记录，请检查本机资料库。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Ink.amber)
            } else {
                HStack { Waiting(); Text("正在读取历史消息…") }.foregroundStyle(Ink.muted)
            }
        }
    }

    private func turns(_ group: ArraySlice<TranscriptSection>) -> some View {
        ForEach(group) { section in
            TranscriptTurn(section: section, column: column, tracking: tracking)
        }
    }

    var body: some View {
        let split = tracking.viewport.tailIndex(in: sections)
        // A very tall reply followed by a 17pt spacer can make LazyVStack
        // repeatedly correct its estimate backwards from the bottom anchor.
        // Measure the opening turn and end marker directly. Keep their parents
        // stable as turns arrive, without eagerly mounting an unbounded history.
        let tail = sections[split...]
        let direct = 4
        VStack(alignment: .leading, spacing: 12) {
            if origin != nil || split > direct {
                LazyVStack(alignment: .leading, spacing: 12) {
                    history
                    turns(sections[..<split])
                }
            } else {
                turns(sections[..<split])
            }
            turns(tail.prefix(direct))
            if tail.count > direct {
                LazyVStack(alignment: .leading, spacing: 12) {
                    turns(tail.dropFirst(direct))
                }
            }
            ForEach(outbox, id: \.transcriptID) { request in
                OutboxItem(request: request, column: column).padding(.top, 16)
                    .transcriptAnchor(request.transcriptID, tracking)
            }
            Color.clear.frame(height: 17)
                .background { TranscriptEndMarker(viewport: tracking.viewport) }
                .id(TranscriptID.end)
        }
    }
}

private struct TranscriptTurn: View {
    @EnvironmentObject var ws: Workspace
    let section: TranscriptSection
    let column: CGFloat
    let tracking: TranscriptTracking

    var body: some View {
        let turn = section.source(in: ws.history)
        let related = turn?.tracksRelatedTurns == true
        // Keep one lazy child per section, even while an old section is retiring.
        TranscriptRows(
            ws: ws, turn: turn, revision: turn.flatMap { ws.turnRevision($0) },
            relatedRevision: related ? ws.searchRevision : nil, index: section.index, column: column,
            tracking: tracking, showTools: ws.library.showTools, showUsage: ws.library.showUsage,
            steerTo: turn?.phase == "queued" ? turn?.promotion(to: active)?["steerTo"] : nil
        ).equatable()
    }

    private var active: Turn? { ws.currentRunning.flatMap { ws.isEnabled($0.agent) ? $0 : nil } }
}

// A keystroke or a different session's stream should not reconstruct the inner
// lazy stack. Keep external dependencies live for team retries and interactive cards.
private struct TranscriptRows: View, Equatable {
    let ws: Workspace
    let turn: Turn?
    let revision: UInt64?
    let relatedRevision: UInt64?
    let index: Int
    let column: CGFloat
    let tracking: TranscriptTracking
    let showTools, showUsage: Bool
    let steerTo: String?
    @State private var rowIndex = TranscriptRowIndex()
    @State private var commandsExpanded = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.revision == rhs.revision && lhs.relatedRevision == rhs.relatedRevision
            && lhs.turn?.id == rhs.turn?.id && lhs.turn?.sid == rhs.turn?.sid
            && lhs.index == rhs.index && lhs.column == rhs.column && lhs.tracking == rhs.tracking
            && lhs.showTools == rhs.showTools && lhs.showUsage == rhs.showUsage && lhs.steerTo == rhs.steerTo
            && (lhs.revision != nil || lhs.turn == rhs.turn)
    }

    var body: some View {
        // Always expose one section per turn to the outer lazy stack.
        VStack(alignment: .leading, spacing: 12) {
            if let turn {
                let rows = rowIndex.rows(turn, index: index, revision: revision, showTools: showTools,
                                         commandsExpanded: commandsExpanded)
                // A second lazy stack estimates the height of each turn independently.
                // For short turns this can leave a blank viewport after a jump.
                if rows.count <= 16 {
                    items(rows, turn: turn)
                } else {
                    LazyVStack(alignment: .leading, spacing: 12) { items(rows, turn: turn) }
                }
            }
        }
    }

    private func items(_ rows: [TranscriptRow], turn: Turn) -> some View {
        ForEach(rows) { row in
            TranscriptItem(
                ws: ws, turn: turn, row: row, column: column, showUsage: showUsage, steerTo: steerTo,
                commandsExpanded: $commandsExpanded
            ).transcriptAnchor(row.id, tracking, turn: row.turn).id(row.id)
        }
    }
}

// One lazy child per header, response step or footer. These rows use the
// workspace for commands only. Values that affect rendering are explicit.
@MainActor
private extension Workspace {
    func selectionBookmark(_ sid: String, _ row: TranscriptID) -> Binding<MessageMarkdown.SavedRanges> {
        Binding(get: { [weak self] in
            guard let saved = self?.transcriptSelections[sid], saved.row == row else { return [:] }
            return saved.parts
        }, set: { [weak self] parts in
            guard let self, self.library.deletedSessions?.contains(sid) != true else { return }
            if !parts.isEmpty {
                self.transcriptSelections[sid] = (row, parts)
            } else if self.transcriptSelections[sid]?.row == row {
                self.transcriptSelections[sid] = nil
            }
        })
    }
}

private struct TranscriptItem: View {
    let ws: Workspace
    let turn: Turn
    let row: TranscriptRow
    let column: CGFloat
    let showUsage: Bool
    let steerTo: String?
    @Binding var commandsExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let index = row.step {
                let step = turn.blocks[index]
                if step.kind == "text" {
                    MessageMarkdown(
                        text: step.body, streaming: !turn.done && index == turn.blocks.count - 1,
                        bookmark: ws.selectionBookmark(turn.sid, row.id), row: row.id
                    ).equatable().fixedSize(horizontal: false, vertical: true)
                } else if step.kind == "tool" {
                    ToolRow(ws: ws, item: step, jid: turn.id, agent: turn.agent).equatable()
                } else if step.kind == "consult" || step.kind == "subagent" {
                    GuestReply(ws: ws, turn: turn, item: step, stopRequest: turn.cancelMemberRequest(step.id))
                } else if step.kind == "steer" {
                    UserMessage(ws: ws, t: turn, column: column, steering: step).padding(.vertical, 4)
                } else {
                    Text(step.body).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            } else if case .commands = row.id {
                CommandDisclosure(turn: turn, expanded: $commandsExpanded)
            } else if case .summary = row.id {
                HStack(spacing: 7) {
                    AgentLogo(id: turn.agent, size: 16)
                    Text(turn.done ? "\(turn.person) 汇总" : "\(turn.person) 正在汇总")
                        .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                    DividerLine()
                }.padding(.top, 4)
            } else if case .footer = row.id {
                TurnFooter(ws: ws, t: turn, showUsage: showUsage)
            } else {
                TurnHeader(ws: ws, t: turn, column: column, steerTo: steerTo)
                    .padding(.top, row.turn > 0 ? 16 : 0)
            }
        }
    }
}

extension Turn {
    // Only team retry eligibility and question routing here read another
    // record. Goals, references and crew controls observe their own inputs.
    fileprivate var tracksRelatedTurns: Bool {
        if needsReply { return true }
        guard let groupID, !groupID.isEmpty else { return false }
        return phase == "error" || interrupted == true || (phase == "done" && teamInputs?.isEmpty == false)
    }

    // A member can have delivered its answer before a later merge failed.
    // Use the same interpretation here and in the member's disclosure.
    var transcriptMembers: (replied: Int, total: Int) {
        var total = 0
        var replied = 0
        for step in blocks where step.kind == "subagent" {
            total += 1
            if step.state == "ok" || step.referenceAnswer != nil { replied += 1 }
        }
        return (replied, total)
    }

    var transcriptLastReply: String? {
        guard phase != "queued" else { return nil }
        return blocks.last { !$0.id.isEmpty && $0.hasTranscriptReply }?.id
    }

    // Old records can omit the start time. Keep the source of the fallback
    // date explicit in the details instead of claiming the job began then.
    var transcriptTimestamp: (label: String, date: Date)? {
        if started.isFinite && started > 0 { return ("开始于", Date(timeIntervalSince1970: started)) }
        if accepted.isFinite && accepted > 0 { return ("送达于", Date(timeIntervalSince1970: accepted)) }
        if ended.isFinite && ended > 0 { return ("结束于", Date(timeIntervalSince1970: ended)) }
        return nil
    }

    var transcriptElapsed: String? {
        guard started > 0, ended >= started, ended - started < Double(Int.max) else { return nil }
        return elapsed
    }
}

private struct TurnHeader: View {
    let ws: Workspace
    let t: Turn
    let column: CGFloat
    let steerTo: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            UserMessage(ws: ws, t: t, column: column)
            if let refs = t.sessionRefs, !refs.isEmpty {
                SessionReferenceList(ws: ws, references: refs)
            }
            if let goal = t.goal { GoalBanner(ws: ws, turn: t, goal: goal) }
            if let stage = t.teamStage, let group = t.groupID, let inputs = t.teamInputs, !inputs.isEmpty {
                Button { ws.focusedGroupSheet = ws.groupSelection(group, in: t.sid) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: t.isTeamSummary ? "text.justify.left" : "arrow.triangle.branch")
                        Text(stage + " · " + (t.phase == "waiting" ? t.title : "前序任务 \(inputs.count) 项"))
                        if let notice = t.teamNotice { Text(notice).foregroundStyle(Ink.amber) }
                        if t.phase == "done", let action = ws.teamRetryLabel(t) {
                            Text("可" + action).foregroundStyle(Ink.accent)
                        }
                        Image(systemName: "chevron.right").font(.system(size: 10))
                    }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                }.buttonStyle(.plain).help("查看本组的成员和交付记录")
            }
            if t.phase == "queued" {
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                    Text("排队中")
                    if let steerTo {
                        Button("立即引导") { ws.command("promote", t, steerTo: steerTo) }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent)
                            .accessibilityIdentifier("promoteTask")
                            .help("将这条消息交给当前任务处理，并从队列移除")
                    }
                    Button("取消排队") { ws.command("cancel", t) }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                    if canInvite { CrewAddButton(ws: ws, turn: t) }
                }.font(.system(size: 12)).foregroundStyle(Ink.muted).frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                header
            }
        }
    }

    private var canInvite: Bool { t.teamwork == "members" && !t.done }

    private var header: some View {
        let members = t.transcriptMembers
        let hosting = members.total > 0
        let wrapCount = hosting && canInvite && column < 390
        let replyCount = Text("已回复 \(members.replied)/\(members.total)")
            .monospacedDigit().foregroundStyle(Ink.muted).fixedSize()
        let waiting = !t.done && (t.phase == "offline" || t.pendingApproval != nil)
        let starting = !t.done && t.blocks.isEmpty && !waiting
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                if hosting {
                    AgentLogo(id: t.agent, size: 18)
                } else {
                    AgentGlyph(id: t.agent, size: 18)
                }
                Text(t.person).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    .truncationMode(.middle).layoutPriority(1).help(t.person)
                if hosting { Text("主持").foregroundStyle(Ink.muted).fixedSize() }
                if t.agent == "codex", t.codexAccount != nil || ws.activeProfiles.count > 1 {
                    Text(ws.accountTitle(t.codexAccount)).lineLimit(1).foregroundStyle(Ink.muted)
                }
                if t.agent == "codex", t.codexFast == true {
                    Image(systemName: "bolt.fill").foregroundStyle(Ink.fast)
                        .help("本轮已请求快速模式").accessibilityLabel("快速模式")
                }
                if !t.liveModel.isEmpty {
                    Text(t.shortModel).lineLimit(1).truncationMode(.middle).foregroundStyle(Ink.muted).help(
                        t.liveModel)
                }
                if !hosting && !t.done && !waiting { Waiting(size: 10) }
                Spacer(minLength: 0)
                if hosting && !wrapCount {
                    replyCount
                } else if starting && !canInvite {
                    Text(t.title).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                }
                if canInvite { CrewAddButton(ws: ws, turn: t).fixedSize() }
            }
            if waiting || wrapCount || (canInvite && starting) {
                HStack {
                    if waiting {
                        Label(t.title, systemImage: t.phase == "offline" ? "wifi.slash" : "hand.raised")
                            .foregroundStyle(Ink.amber)
                    } else if starting {
                        Text(t.title).foregroundStyle(Ink.muted)
                    }
                    Spacer(minLength: 0)
                    if wrapCount { replyCount }
                }
            }
        }.font(.system(size: 12))
    }
}

private struct ConversationBranchActions: View {
    let ws: Workspace
    let turn: Turn

    var body: some View {
        if turn.canBranchConversation {
            Button("从这轮分支") { ws.branchConversation(from: turn) }
                .help("另开对话，发送时引用截至这轮的快照。文件以项目当前内容为准。")
                .accessibilityIdentifier("turn.branch." + turn.id)
            let children = ws.conversationBranches(from: turn)
            if !children.isEmpty {
                Menu("已有分支（\(children.count)）") {
                    ForEach(Array(children.enumerated()), id: \.element.id) { index, child in
                        let draft = String(child.draft.text.prefix(120)).trimmed
                        let title = child.label.isEmpty ? (draft.isEmpty ? "未发送的草稿" : "草稿 · " + draft.shortened) : child.title
                        Button("\(index + 1) · \(title)") {
                            guard ws.library.selected == turn.sid,
                                ws.conversationBranches(from: turn).contains(where: { $0.id == child.id })
                            else { return }
                            ws.select(child.id)
                        }
                    }
                }
            }
        }
    }
}

private struct TurnFooter: View {
    let ws: Workspace
    let t: Turn
    let showUsage: Bool
    @State private var showStats = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if t.phase == "error" || t.interrupted == true {
                issue
            } else if t.phase == "cancelled" {
                HStack(spacing: 8) {
                    Image(systemName: "stop.circle")
                    Text("本轮已停止")
                    Button("放回输入框") { ws.reuse(t) }.buttonStyle(.plain).foregroundStyle(Ink.accent)
                }.foregroundStyle(Ink.muted).font(.system(size: 12))
            }
            if !t.files.isEmpty { ChangeSummary(turn: t) }
            if let notice = t.controlNotice, !notice.isEmpty {
                Text(notice).font(.caption).foregroundStyle(Ink.muted)
            }
            if t.needsReply && t.pendingApproval == nil {
                ForEach(t.inboxQuestions(pid: ws.current?.pid ?? ""), id: \.questionCardKey) { question in
                    QuestionCard(item: question)
                }
            }
            if t.phase == "done", let proposal = t.teamProposal, !proposal.members.isEmpty {
                TeamProposalCard(turn: t, proposal: proposal).id(proposal.id + proposal.state)
            }
            if t.runningCheck != nil || t.done && (!t.files.isEmpty || t.verifications?.isEmpty == false) {
                VerificationButton(turn: t)
            }
            if t.done { actions }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    private var issue: some View {
        let hasError = !t.error.trimmed.isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "exclamationmark.circle")
                Text(verbatim: hasError ? t.error : t.title)
                    .lineSpacing(3).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if hasError {
                    IconAction("doc.on.doc", "复制错误信息", size: 12, length: 24) { ws.copy(t.error) }
                }
            }.foregroundStyle(Ink.red).font(.system(size: 14))
            if let hint = ws.teamRetryHint(t) {
                Text(hint).font(.callout).foregroundStyle(Ink.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack { recoveryActions }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { recoveryActions }
            }
        }
    }
    @ViewBuilder private var recoveryActions: some View {
        if t.recoverable == true {
            Button("继续收取原任务") { ws.command("recover", t) }.buttonStyle(SoftStyle())
        }
        if let retry = ws.teamRetryLabel(t) {
            Button(retry) { ws.retryTeam(t) }.buttonStyle(SoftStyle())
        } else if t.agent == "agy", t.blocks.isEmpty, t.native.isEmpty, (t.groupID ?? "").isEmpty {
            Button("用反重力重试") { ws.retryGemini(t) }.buttonStyle(SoftStyle())
        }
        HStack {
            Button("放回输入框") { ws.reuse(t) }.buttonStyle(SoftStyle())
            Button("以这条消息新建对话") { ws.reuse(t, newThread: true) }.buttonStyle(SoftStyle())
        }
    }

    private var actions: some View {
        let hasAnswer = t.blocks.contains(where: \.hasTranscriptReply)
        let elapsed = t.transcriptElapsed ?? "用时未记录"
        let timestamp = t.transcriptTimestamp
        return HStack(spacing: 5) {
            if hasAnswer {
                IconAction("doc.on.doc", "复制完整回复", size: 13, length: 26) { ws.copy(t.answer) }
                    .accessibilityIdentifier("turn.copy." + t.id)
                    .contextMenu {
                        Button("复制完整回复") { ws.copy(t.answer) }
                        if !t.prompt.isEmpty {
                            Button("复制本轮提问和回复") { ws.copy(t.prompt + "\n\n" + t.answer) }
                        }
                    }
            }
            TransferMenu(turn: t)
            IconAction("bookmark", hasAnswer ? "把这条回复记入项目" : "把这条需求记入项目", size: 13, length: 26) {
                ws.remember(t)
            }
            Button {
                showStats.toggle()
            } label: {
                ViewThatFits(in: .horizontal) {
                    if showUsage {
                        HStack(spacing: 5) {
                            Text(elapsed)
                            Text("·  \(t.outputTokens) 输出 tokens")
                            Image(systemName: "info.circle")
                        }.fixedSize()
                    }
                    HStack(spacing: 5) {
                        Text(elapsed)
                        Image(systemName: "info.circle")
                    }.fixedSize()
                    Image(systemName: "info.circle").frame(width: 20)
                }.font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.muted)
                    .padding(.horizontal, 4).frame(minHeight: 26)
            }.buttonStyle(HoverStyle()).popover(isPresented: $showStats, arrowEdge: .bottom) {
                Stats(t: t).environmentObject(ws)
            }.help("查看任务详情").accessibilityLabel("查看任务详情")
                .accessibilityValue(showUsage ? "\(elapsed)，\(t.outputTokens) 输出 tokens" : elapsed)
            Spacer(minLength: 0)
            Button {
                guard ws.library.selected == t.sid else { return }
                ws.revealTurnID = t.id
            } label: {
                HStack(spacing: 5) {
                    if let date = timestamp?.date {
                        if !Calendar.current.isDateInToday(date) {
                            Text(date, format: .dateTime.month().day())
                        }
                        Text(date, format: .dateTime.hour().minute())
                    }
                    Image(systemName: "arrow.up.to.line")
                }.font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Ink.muted)
                    .fixedSize().padding(.horizontal, 5).frame(minHeight: 26)
            }.buttonStyle(HoverStyle()).help("回到本轮需求").accessibilityLabel("回到本轮需求")
                .accessibilityValue(
                    timestamp.map { $0.label + $0.date.formatted(date: .abbreviated, time: .shortened) }
                        ?? "未记录日期"
                )
                .accessibilityIdentifier("turn.prompt." + t.id)
                .contextMenu {
                    if !t.prompt.isEmpty { Button("复制本轮提问") { ws.copy(t.prompt) } }
                    Button("放回输入框") { if ws.library.selected == t.sid { ws.reuse(t) } }
                    Button("以这条消息新建对话") {
                        if ws.library.selected == t.sid { ws.reuse(t, newThread: true) }
                    }
                    ConversationBranchActions(ws: ws, turn: t)
                }
        }
    }
}

/// A streaming host or a peer's heartbeat does not change the original request.
/// Isolate its selectable text from those updates and from hover-only redraws.
private struct PromptBody: View, Equatable {
    let ws: Workspace
    let sid: String
    let turn: String
    let steer: String?
    let text: String
    @State private var folded = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.sid == rhs.sid && lhs.turn == rhs.turn && lhs.steer == rhs.steer
            && Workspace.sameDraftText(lhs.text, rhs.text)
    }

    static func isLong(_ text: String) -> Bool {
        if text.utf8.count > 4_096 { return true }
        var breaks = 0
        for (offset, character) in text.enumerated() {
            if character.isNewline { breaks += 1 }
            if offset >= 1_024 || breaks >= 18 { return true }
        }
        return false
    }

    private var toggle: some View {
        Button {
            folded.toggle()
        } label: {
            Label(folded ? "展开完整消息" : "收起长消息", systemImage: folded ? "chevron.down" : "chevron.up")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.accent)
                .padding(.horizontal, 4).frame(height: 23)
        }.buttonStyle(HoverStyle())
    }

    // Even a prompt below the folding threshold can wrap across several
    // screens. Use its glyphs for find and selection at every window width.
    private var literal: some View {
        let row = steer.map { TranscriptID.step(turn, $0) } ?? .header(turn)
        return TranscriptLiteral(text, spacing: 5, bookmark: ws.selectionBookmark(sid, row), row: row).equatable()
    }

    var body: some View {
        if Self.isLong(text) {
            VStack(alignment: .leading, spacing: 6) {
                // Keep the disclosure under the pointer when the text changes height.
                toggle
                // Start with the full text so search can land on an unmounted lazy row.
                // A later reveal also reopens a row the reader explicitly collapsed.
                if folded {
                    Text(verbatim: String(text.prefix(280)))
                        .font(.system(size: 14.5)).lineSpacing(5).textSelection(.enabled)
                        .lineLimit(4).truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
                        .onReceive(ws.$revealTurnID) { id in
                            guard let id, id == turn || id == steer else { return }
                            // Publishers send before the caller sets revealContent. Let it
                            // resolve the target first, then expand only the matching prompt.
                            DispatchQueue.main.async {
                                guard ws.revealTurnID == id else { return }
                                let target: TranscriptID = steer.map { .step(turn, $0) } ?? .turn(turn)
                                if ws.transcriptRevealTarget == target { folded = false }
                            }
                        }
                } else {
                    literal
                }
            }
        } else {
            literal
        }
    }
}

// Keep hover updates local so attachments and reply lookup stay untouched.
private struct PromptBubble<Content: View, Controls: View>: View {
    @ViewBuilder var content: Content
    @ViewBuilder let controls: () -> Controls
    @State private var hover = false

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            // Reserve three 24 pt buttons and two gaps even before a reply arrives.
            Color.clear.frame(width: 76, height: 24).overlay(alignment: .trailing) {
                if hover { HStack(spacing: 2) { controls() } }
            }.padding(.top, 8)
            content
        }
        .onHover { hover = $0 }
    }
}

private struct UserMessage: View {
    let ws: Workspace
    let t: Turn
    let column: CGFloat
    var steering: Step?

    private func jumpToReply(_ step: String) {
        guard ws.library.selected == t.sid else { return }
        ws.revealTurnID = t.id
        ws.revealContent = (t.id, step)
    }

    private func replyButton(_ step: String) -> some View {
        IconAction("arrow.down.to.line", "跳到本轮最后一段回复", size: 12, length: 24) {
            jumpToReply(step)
        }.accessibilityIdentifier("turn.reply." + t.id)
    }

    private func reuse(newThread: Bool = false) {
        guard ws.library.selected == t.sid else { return }
        ws.reuse(t, newThread: newThread, steering: steering)
    }

    @ViewBuilder private func actions(_ prompt: String, reply: String?) -> some View {
        if !prompt.isEmpty {
            Button("复制") { ws.copy(prompt) }
            Button("记入项目记忆") { ws.remember(t, text: prompt) }
        }
        Button("放回输入框") { reuse() }
        Button("以这条消息新建对话") { reuse(newThread: true) }
        if steering == nil { ConversationBranchActions(ws: ws, turn: t) }
        if let reply {
            Button("跳到本轮最后一段回复") { jumpToReply(reply) }
        }
    }

    var body: some View {
        let prompt = steering?.body ?? t.prompt
        let files = steering.map { $0.attachments ?? [] } ?? t.attachments
        let reply = steering == nil ? t.transcriptLastReply : nil
        let hasPrompt = prompt.contains { !$0.isWhitespace }
        VStack(alignment: .trailing, spacing: 8) {
            if steering == nil || steering?.state == "sent",
                let refs = steering == nil ? t.memoryRefs : steering?.memoryRefs, !refs.isEmpty
            {
                MemoryCitations(sid: t.sid, references: refs)
            }
            if steering == nil, let role = t.assignment, !role.isEmpty {
                Label(role, systemImage: "person.2").font(.callout).foregroundStyle(Ink.muted)
                    .frame(maxWidth: column * 0.79, alignment: .trailing).textSelection(.enabled)
            }
            if !files.isEmpty {
                HStack(spacing: 6) {
                    if !hasPrompt {
                        if let reply { replyButton(reply) }
                        IconAction("square.and.pencil", "放回输入框", size: 13, length: 26) { reuse() }
                    }
                    AttachmentStrip(items: files).frame(maxWidth: column * 0.80, alignment: .trailing)
                        .contextMenu { actions(prompt, reply: reply) }
                }
            }
            if hasPrompt {
                PromptBubble {
                    PromptBody(ws: ws, sid: t.sid, turn: t.id, steer: steering?.id, text: prompt).equatable()
                        .padding(.vertical, 11).padding(.horizontal, 15)
                        .background(Ink.flat, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                        .contextMenu { actions(prompt, reply: reply) }
                        .accessibilityActions { actions(prompt, reply: reply) }
                } controls: {
                    if let reply { replyButton(reply) }
                    IconAction("doc.on.doc", "复制需求", size: 12, length: 24) { ws.copy(prompt) }
                    IconAction("square.and.pencil", "放回输入框", size: 12, length: 24) { reuse() }
                }.frame(maxWidth: min(column, column * 0.79 + 80), alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if let steering {
                HStack(spacing: 6) {
                    switch steering.state {
                    case "sent":
                        Label("已引导", systemImage: "checkmark")
                    case "error":
                        Label(
                            steering.detail.isEmpty ? "未能送达引导" : steering.detail,
                            systemImage: "exclamationmark.circle"
                        ).foregroundStyle(Ink.amber).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("放回输入框") { reuse() }
                            .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                    default:
                        Waiting(size: 10)
                        Text("正在引导")
                    }
                }.font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
        }.frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct GuestReply: View {
    let ws: Workspace
    let turn: Turn
    let item: Step
    let stopRequest: [String: String]?
    @State private var expanded = false

    private var legacy: Bool { item.kind == "consult" }
    private var provider: String { legacy ? "codex" : item.provider ?? "" }
    private var guestName: String {
        let name = provider.isEmpty ? "受邀智能体" : AgentInfo.short(provider)
        return legacy ? name : turn.memberTitle(item, name: name)
    }
    private func status(_ guest: String, conflict: Bool) -> String {
        if item.isUnclaimed { return "任务待领取" }
        if item.movedTo != nil { return "\(guest) 继续执行，结果稍后交回" }
        if item.isWaitingForMember { return "\(guest) 等待前置任务" }
        if conflict { return "\(guest) 已回复 · 合并有冲突" }
        return switch item.state {
        case "busy": legacy ? "正在询问 ChatGPT" : "\(guest) 正在处理"
        case "ok": "\(guest) 已回复"
        case "error": legacy ? "询问 ChatGPT 失败" : "\(guest) 执行失败"
        case "stopped": legacy ? "已停止询问 ChatGPT" : "\(guest) 已停止"
        default: guest
        }
    }
    private func action(hasReply: Bool) -> String {
        if expanded { return "收起" }
        if hasReply { return "查看原回复" }
        if item.state == "busy" && item.updates?.isEmpty == false { return "查看进展" }
        if !legacy && !item.detail.isEmpty { return "查看详情" }
        if item.updates?.isEmpty == false { return "查看进展" }
        return legacy ? "查看提问" : "查看分工"
    }

    private func disclosure(status: String, action: String) -> some View {
        Button {
            // Let the accessibility press finish before inserting native text
            // views into the same row and rebuilding its accessibility tree.
            DispatchQueue.main.async { expanded.toggle() }
        } label: {
            HStack(spacing: 7) {
                AgentLogo(id: provider, size: 16)
                Text(status).font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(item.state == "error" ? Ink.amber : Ink.text)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).layoutPriority(1)
                if item.isWaitingForMember || item.isUnclaimed || item.movedTo != nil {
                    Image(systemName: "clock").foregroundStyle(Ink.muted)
                } else if item.state == "busy" {
                    Waiting(size: 10)
                } else if item.state == "ok" {
                    Image(systemName: "checkmark.circle").foregroundStyle(Ink.green)
                } else if item.state == "error" {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Ink.amber)
                }
                if !item.name.isEmpty {
                    Text(item.name).font(.system(size: 11.5)).foregroundStyle(Ink.muted).truncationMode(.middle)
                        .lineLimit(1).help(item.name)
                }
                Spacer(minLength: 0)
                Text(action).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize()
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10)).foregroundStyle(Ink.hint).frame(width: 12, height: 12)
            }.padding(.horizontal, 4).frame(minHeight: 26)
        }.buttonStyle(HoverStyle()).accessibilityIdentifier(legacy ? "chatGPTConsultation" : "subagent-" + item.id)
    }

    var body: some View {
        // Resolving a repeated member name scans the turn. Do it once per row.
        // A successful reply can stay untouched until expansion or an explicit copy.
        let guest = guestName
        let conflictReply = item.state == "error" ? item.referenceAnswer : nil
        let hasReply = conflictReply != nil || (item.state == "ok" && !item.detail.isEmpty)
        VStack(alignment: .leading, spacing: 7) {
            DividerLine()
            HStack(spacing: 5) {
                disclosure(status: status(guest, conflict: conflictReply != nil), action: action(hasReply: hasReply))
                    .contextMenu {
                        if !item.body.isEmpty {
                            Button(legacy ? "复制提问" : "复制分工") { ws.copy(item.body) }
                        }
                        if hasReply {
                            Button("复制原回复") { ws.copy(conflictReply ?? item.referenceAnswer ?? item.detail) }
                        } else if !item.detail.isEmpty {
                            Button("复制详情") { ws.copy(item.detail) }
                        }
                    }
                if let stopRequest {
                    let title = "停止 \(guest) 的子任务" + (item.name.isEmpty ? "" : " · " + item.name)
                    IconAction("stop.circle", title, size: 15, length: 24) {
                        guard ws.ready else {
                            ws.connect()
                            ws.tell("正在恢复本地服务，请稍后重试。")
                            return
                        }
                        ws.bridge.post(stopRequest)
                    }.foregroundStyle(Ink.muted).accessibilityIdentifier("stopMember-" + item.id)
                }
            }
            if !item.body.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(legacy ? "提问" : "分工").font(.system(size: 12, weight: .medium)).fixedSize()
                    Text(verbatim: expanded ? item.body : String(item.body.prefix(360)))
                        .font(.system(size: 14)).lineSpacing(3).lineLimit(expanded ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }.foregroundStyle(Ink.muted).padding(.leading, 27)
            }
            if !legacy && !hasReply {
                MemberProgress(
                    ws: ws, item: item, expanded: expanded, turnDone: turn.done,
                    owner: guest, waiting: turn.memberWaitNote(for: item)
                ).equatable()
                    .padding(.leading, expanded ? 0 : 23)
            }
            if !legacy {
                CrewCardActions(ws: ws, turn: turn, step: item, expanded: expanded).padding(.leading, 23)
            }
            if conflictReply != nil, item.mergeDetail?.trimmed.isEmpty != false,
                let boundary = item.detail.range(of: "未并入主持人的副本。", options: .backwards)
            {
                // Legacy records append the merge reason to the answer. Keep it
                // visible without including it in the copied or rendered reply.
                let reason = item.detail[boundary.lowerBound...]
                Text(verbatim: String(expanded ? reason : reason.prefix(480)))
                    .foregroundStyle(Ink.amber).lineLimit(expanded ? nil : 3)
                    .textSelection(.enabled).padding(.leading, 27)
            }
            if expanded && hasReply {
                let answer = conflictReply ?? item.referenceAnswer ?? item.detail
                DividerLine()
                HStack {
                    Text("\(guest) 原回复").foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("复制原回复") { ws.copy(answer) }
                        .buttonStyle(.plain).foregroundStyle(Ink.accent).fixedSize()
                }.font(.system(size: 12))
                MessageMarkdown(text: answer).equatable().fixedSize(horizontal: false, vertical: true)
            } else if !hasReply && !item.detail.isEmpty {
                // A conflict can append its explanation to a long reply. Keep the reason visible.
                Text(verbatim: expanded || legacy ? item.detail : String(item.detail.suffix(480)))
                    .lineLimit(expanded || legacy ? nil : 3).truncationMode(.head)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(item.state == "error" ? Ink.amber : Ink.muted).padding(.leading, 27)
            }
        }.font(.system(size: 13)).padding(.bottom, 3)
    }
}

/// Keep the command and output separate until the user expands this step.
/// A short command stays at its intrinsic height. Large logs get one bounded
/// TextKit viewport rather than measuring a SwiftUI Text spanning the whole file.
struct TranscriptToolText: Equatable {
    let input, output: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        Workspace.sameDraftText(lhs.input, rhs.input) && Workspace.sameDraftText(lhs.output, rhs.output)
    }

    var usesViewport: Bool {
        if input.utf8.count + output.utf8.count > 1_024 { return true }
        var lines = input.isEmpty || output.isEmpty ? 1 : 3
        for value in [input, output] {
            for character in value where character.isNewline {
                lines += 1
                if lines > 10 { return true }
            }
        }
        return false
    }

    var joined: String {
        if input.isEmpty { return output }
        if output.isEmpty { return input }
        return input + "\n\n" + output
    }
}

private struct ToolOutputReader: View {
    let content: TranscriptToolText
    @State private var controls = ToolOutputPane.Controls()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    controls.find()
                } label: {
                    Label("查找", systemImage: "magnifyingglass")
                        .padding(.horizontal, 6).frame(height: 24)
                }.buttonStyle(HoverStyle()).help("在当前工具输入和输出中查找")
                Spacer(minLength: 4)
                IconAction("arrow.up.to.line", "跳到工具输入开头", size: 11, length: 24) {
                    controls.move(toEnd: false)
                }
                IconAction("arrow.down.to.line", "跳到输出末尾", size: 11, length: 24) {
                    controls.move(toEnd: true)
                }
            }.font(.system(size: 12)).foregroundStyle(Ink.muted)
                .padding(.horizontal, 6).padding(.vertical, 4)
            DividerLine()
            ToolOutputPane(content: content, controls: controls)
                .frame(maxWidth: .infinity).frame(height: 206)
        }
    }
}

private struct ToolOutputPane: NSViewRepresentable {
    let content: TranscriptToolText
    let controls: Controls

    @MainActor final class Controls {
        weak var text: NSTextView?

        func find() {
            guard let text else { return }
            text.window?.makeFirstResponder(text)
            let sender = NSMenuItem()
            sender.tag = NSTextFinder.Action.showFindInterface.rawValue
            text.performTextFinderAction(sender)
        }

        func move(toEnd: Bool) {
            guard let text else { return }
            let offset = toEnd ? text.textStorage?.length ?? 0 : 0
            text.scrollRangeToVisible(NSRange(location: offset, length: 0))
        }
    }

    final class Coordinator {
        var displayed: TranscriptToolText?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 206))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let text = NSTextView(usingTextLayoutManager: false)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.allowsUndo = false
        text.usesFindBar = true
        text.drawsBackground = false
        text.layoutManager?.allowsNonContiguousLayout = true
        text.isHorizontallyResizable = false
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainerInset = NSSize(width: 12, height: 9)
        text.textContainer?.lineFragmentPadding = 0
        text.textContainer?.size = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.setFrameSize(scroll.contentSize)
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textColor = .labelColor
        text.setAccessibilityLabel("工具输入与输出")
        scroll.documentView = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        controls.text = text
        let previous = context.coordinator.displayed
        guard previous != content else { return }
        context.coordinator.displayed = content
        if let previous, !previous.output.isEmpty, Workspace.sameDraftText(previous.input, content.input),
            content.output.utf8.starts(with: previous.output.utf8), let storage = text.textStorage
        {
            // Preserve selections and scroll position when a preview is an exact prefix.
            let suffix = (content.output as NSString).substring(from: previous.output.utf16.count)
            storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: suffix)
        } else {
            text.string = content.joined
            text.setSelectedRange(NSRange(location: 0, length: 0))
        }
    }
}

private struct CommandDisclosure: View {
    let turn: Turn
    @Binding var expanded: Bool

    var body: some View {
        let commands = turn.blocks.reduce(into: (count: 0, busy: false, failures: 0)) { summary, step in
            guard step.isTranscriptCommand else { return }
            summary.count += 1
            if step.state == "busy" { summary.busy = true }
            if step.state == "error" { summary.failures += 1 }
        }
        let title = commands.busy ? "正在执行命令 · 共 \(commands.count) 条" : "已执行 \(commands.count) 条命令"
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 7) {
                if commands.busy {
                    Waiting(size: 10).frame(width: 17)
                } else {
                    Image(systemName: "terminal").frame(width: 17)
                }
                Text(title)
                if commands.failures > 0 { Text("\(commands.failures) 条失败").foregroundStyle(Ink.red) }
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 10))
            }
            .font(.system(size: 12.5)).foregroundStyle(Ink.muted).lineLimit(1)
            .padding(.horizontal, 4).frame(height: 24)
        }.buttonStyle(HoverStyle())
            .accessibilityIdentifier("turn.commands." + turn.id)
            .accessibilityValue(expanded ? "已展开" : "已收起")
            .help(expanded ? "收起本轮命令" : "展开本轮命令")
    }
}

// A screenful of collapsed tools otherwise repeats text layout, middle
// truncation and symbol drawing on every scroll. Cache just the static label.
// Buttons, progress, hover, menus and selectable output stay live.
private struct ToolCaption: View {
    let title: String
    let command: String
    let icon: String
    let expanded, hasDetail, error, busy: Bool
    @Environment(\.displayScale) private var scale
    @Environment(\.colorScheme) private var scheme

    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    @ViewBuilder var body: some View {
        if busy {
            label
        } else {
            GeometryReader { proxy in
                if let rendered = image(width: proxy.size.width) {
                    Image(nsImage: rendered)
                } else {
                    label
                }
            }.frame(height: 24)
        }
    }

    private var label: some View {
        HStack(spacing: 7) {
            if busy {
                Waiting(size: 10).frame(width: 17)
            } else {
                Image(systemName: icon).frame(width: 17).foregroundStyle(error ? Ink.red : Ink.hint)
            }
            Text(title).lineLimit(1).layoutPriority(1).foregroundStyle(error ? Ink.red : Ink.muted)
            if !command.isEmpty {
                Text(verbatim: command).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
            }
            Spacer(minLength: 0)
            if error { Text("失败").foregroundStyle(Ink.red).fixedSize() }
            if hasDetail {
                Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 10))
                    .foregroundStyle(Ink.hint)
            }
        }.font(.system(size: 12.5)).padding(.horizontal, 4).frame(height: 24)
    }

    private func image(width: CGFloat) -> NSImage? {
        guard width.isFinite, width > 0 else { return nil }
        let key = "\(width) \(scale) \(scheme) \(icon) \(expanded) \(hasDetail) \(error) \(title)\n\(command)" as NSString
        if let cached = Self.cache.object(forKey: key) { return cached }
        let renderer = ImageRenderer(content: label.frame(width: width).environment(\.colorScheme, scheme))
        renderer.scale = scale
        guard let image = renderer.nsImage else { return nil }
        Self.cache.setObject(image, forKey: key, cost: Int(width * 24 * scale * scale * 4))
        return image
    }
}

struct ToolRow: View, Equatable {
    let ws: Workspace
    let item: Step
    let jid: String
    let agent: String

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.ws === rhs.ws && lhs.jid == rhs.jid && lhs.agent == rhs.agent && lhs.item == rhs.item
            && Workspace.sameDraftText(lhs.item.body, rhs.item.body)
            && Workspace.sameDraftText(lhs.item.detail, rhs.item.detail)
    }

    @State private var expanded = false
    @State private var loaded: (url: URL, text: String?)?
    @State private var preview: URL?
    private var outputURL: URL? { item.fullOutputURL(job: jid) }
    private var hasDetail: Bool { !item.detail.isEmpty || !item.body.isEmpty || outputURL != nil }
    // A streamed replacement can change the output ID before the next task starts.
    private var fullText: String? { loaded?.url == outputURL ? loaded?.text : nil }
    private var failed: Bool { loaded != nil && loaded?.url == outputURL && loaded?.text == nil }
    private var summary: String {
        let directory = item.commandDirectory.flatMap { $0 == "." || $0.isEmpty ? nil : $0 + "  ›  " } ?? ""
        if item.body.index(item.body.startIndex, offsetBy: 280, limitedBy: item.body.endIndex) == nil {
            return directory + item.body
        }
        return directory + String(item.body.prefix(178)) + "…" + String(item.body.suffix(68))
    }
    @ViewBuilder private var copyActions: some View {
        if !item.body.isEmpty {
            Button(item.isCommand ? "复制命令" : "复制输入") { ws.copy(item.body) }
        }
        if let output = fullText ?? (item.detail.isEmpty ? nil : item.detail) {
            Button(outputURL != nil && fullText == nil ? "复制预览" : "复制输出") { ws.copy(output) }
        }
    }

    @ViewBuilder private var outputState: some View {
        if let url = outputURL {
            if failed {
                Label(item.detail.isEmpty ? "未找到完整输出" : "未找到完整输出，已显示预览", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
            } else if fullText == nil {
                HStack(spacing: 6) {
                    Waiting(size: 10)
                    Text("读取完整输出")
                }
            } else {
                Button("快速查看") { preview = url }.foregroundStyle(Ink.accent)
            }
        }
    }

    var body: some View {
        let caption = summary
        let error = item.state == "error"
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if hasDetail { expanded.toggle() }
            } label: {
                ToolCaption(
                    title: item.label(for: agent),
                    command: item.body.isEmpty ? "" : caption.replacingOccurrences(of: "\n", with: " "),
                    icon: error ? "exclamationmark.circle" : item.icon,
                    expanded: expanded, hasDetail: hasDetail, error: error, busy: item.state == "busy")
                    .accessibilityLabel(Text(verbatim: item.label(for: agent) + " " + caption + (error ? " 失败" : "")))
            }.buttonStyle(HoverStyle()).help(item.body.isEmpty ? item.label(for: agent) : caption)
                .contextMenu { copyActions }
            if expanded && hasDetail {
                VStack(spacing: 0) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            outputState
                            Spacer(minLength: 0)
                            copyActions
                        }
                        VStack(alignment: .leading, spacing: 7) {
                            outputState
                            HStack(spacing: 12) {
                                Spacer(minLength: 0)
                                copyActions
                            }
                        }
                    }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .padding(.horizontal, 12).padding(.top, 9)
                    let content = TranscriptToolText(input: item.body, output: fullText ?? item.detail)
                    if content.usesViewport {
                        ToolOutputReader(content: content)
                    } else {
                        ScrollView {
                            Text(verbatim: content.joined).font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled).lineSpacing(3)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        }.frame(maxHeight: 237).fixedSize(horizontal: false, vertical: true)
                    }
                }.background(Ink.flat, in: RoundedRectangle(cornerRadius: 10))
                    .quickLookPreview($preview)
                    .task(id: outputURL) {
                        loaded = nil
                        guard let url = outputURL else { return }
                        let text = await Task.detached(priority: .userInitiated) {
                            try? String(contentsOf: url, encoding: .utf8)
                        }.value
                        if !Task.isCancelled { loaded = (url, text) }
                    }
                    .onDisappear { loaded = nil }
            }
        }
    }
}

private struct Stats: View {
    @EnvironmentObject var ws: Workspace
    var t: Turn
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("任务详情").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("复制编号") { ws.copy(t.id) }.buttonStyle(.plain).foregroundStyle(Ink.accent)
            }
            Grid(alignment: .leading, horizontalSpacing: 15, verticalSpacing: 8) {
                row("智能体", AgentInfo.name(t.agent) + " · " + t.location)
                row("模型", t.liveModel.isEmpty ? t.shortModel : t.liveModel)
                row("模式", t.mode.title + " · " + Options.strength(t.effort))
                if t.agent == "codex", let fast = t.codexFast {
                    row("请求速度", fast ? "快速" : "标准")
                }
                if let timestamp = t.transcriptTimestamp {
                    row(timestamp.label, timestamp.date.formatted(date: .abbreviated, time: .standard))
                } else {
                    row("日期", "未记录")
                }
                row("用时", t.transcriptElapsed ?? "未记录")
                if !t.branch.isEmpty { row("分支", t.branch) }
                row(
                    "项目快照",
                    "\(t.fileCount) 个文件 · "
                        + ByteCountFormatter.string(fromByteCount: Int64(t.byteCount), countStyle: .file))
                row("模型调用", "\(t.steps) 轮")
                row("输入 / 输出", "\(t.inputTokens) / \(t.outputTokens) tokens")
                row("缓存读 / 写", "\(t.cachedTokens) / \(t.writeTokens) tokens")
                if !t.native.isEmpty { row("原生会话", t.native) }
                row("任务编号", t.jid)
            }.font(.system(size: 12)).textSelection(.enabled)
        }.padding(18).frame(width: 338)
    }
    func row(_ name: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(Ink.muted).fixedSize()
            Text(verbatim: value).lineLimit(3).truncationMode(.middle).help(value)
                .contextMenu { Button("复制" + name) { ws.copy(value) } }
        }
    }
}

struct ChangeSummary: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                ws.inspect(turn)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.doc")
                        .foregroundStyle(Ink.muted)
                    Text("\(turn.files.count) 个文件").fontWeight(.medium)
                    ChangeCount(plus: turn.totalPlus, minus: turn.totalMinus)
                    Spacer(minLength: 3)
                    Text("查看差异").foregroundStyle(Ink.muted)
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(Ink.muted)
                }.frame(height: 25).padding(.horizontal, 4)
            }.buttonStyle(HoverStyle())
                .accessibilityLabel("查看 \(turn.files.count) 个文件的差异，增加 \(turn.totalPlus) 行，删除 \(turn.totalMinus) 行")
                .accessibilityIdentifier("turn.files." + turn.id)
            DividerLine()
            MergeActions(turn: turn)
        }
        .padding(11).overlay(RoundedRectangle(cornerRadius: 12).stroke(Ink.line))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("changeSummary")
    }
}

struct MergeActions: View {
    @EnvironmentObject private var ws: Workspace
    let turn: Turn
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                let conflict = !turn.conflicts.isEmpty || !turn.mergeError.isEmpty
                let applied = turn.merge == "applied" || turn.merge == "unchanged"
                if ws.localOps[turn.id] != nil {
                    Waiting()
                } else {
                    Image(
                        systemName: conflict
                            ? "exclamationmark.triangle" : applied ? "checkmark.circle" : "arrow.triangle.merge"
                    )
                    .foregroundStyle(conflict ? Ink.amber : applied ? Ink.green : Ink.muted)
                }
                Text(ws.localOps[turn.id].map { $0 == "undo" ? "正在撤回" : "正在合并" } ?? turn.mergeTitle)
                    .foregroundStyle(conflict ? Ink.amber : Ink.muted).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if turn.canUndo {
                    Button {
                        ws.command("undo", turn)
                    } label: {
                        Label("撤回", systemImage: "arrow.uturn.backward").fixedSize()
                    }.buttonStyle(SoftStyle()).accessibilityIdentifier("undoMerge")
                }
                if !turn.conflictedFiles.isEmpty {
                    Button {
                        ws.resolveConflicts(turn)
                    } label: {
                        Label("交给 \(turn.person) 处理", systemImage: "wand.and.stars").fixedSize()
                    }
                    .buttonStyle(SoftStyle()).disabled(!ws.canResolveConflicts(turn))
                    .help("在原对话里发一轮，让它在本机版本上重做冲突文件的修改")
                    .accessibilityIdentifier("resolveConflicts")
                }
                if turn.canApply {
                    Button {
                        ws.command("apply", turn)
                    } label: {
                        Text(turn.merge == "preview" ? "合并" : "重新合并").fixedSize()
                    }.buttonStyle(SolidStyle()).accessibilityIdentifier("applyMerge")
                }
            }.disabled(ws.localOps[turn.id] != nil)
            if !turn.mergeError.isEmpty {
                Text(turn.mergeError).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }.font(.system(size: 12))
    }
}

private struct ImportedBubble: View {
    @EnvironmentObject private var ws: Workspace
    let message: ImportedMessage
    let origin: HistoryOrigin
    let column: CGFloat
    let sid: String?
    let index: Int

    var body: some View {
        Group {
            switch message.role {
            case .user:
                let row = TranscriptID.imported(index)
                TranscriptLiteral(message.text, spacing: 4, bookmark: sid.map { ws.selectionBookmark($0, row) },
                                  row: row).equatable()
                    .padding(.vertical, 11).padding(.horizontal, 15)
                    .background(Ink.flat, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                    .frame(maxWidth: column * 0.79, alignment: .trailing)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .fixedSize(horizontal: false, vertical: true)
            case .assistant:
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 7) {
                        AgentGlyph(id: origin.source, size: 18)
                        Text(origin.label).font(.system(size: 14, weight: .semibold))
                        Text("历史回复").font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                    }
                    MessageMarkdown(
                        text: message.text, bookmark: sid.map { ws.selectionBookmark($0, .imported(index)) },
                        row: TranscriptID.imported(index)
                    ).equatable().fixedSize(horizontal: false, vertical: true)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct HistoryBoundary: View {
    let origin: HistoryOrigin
    let sameAgent: Bool

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 12) {
                DividerLine()
                Label("从 \(origin.label) 导入 \(origin.count) 条消息", systemImage: "square.and.arrow.down")
                    .fixedSize()
                DividerLine()
            }
            Text("从这里开始在 Liny 独立续聊，原会话不变。")
            if !origin.hasAssistant {
                Text("原记录只读到了用户消息，没有可显示的回复。").foregroundStyle(Ink.amber)
            } else if origin.source == "agy" {
                Text("反重力仅提供搜索索引已收录的文字。")
            }
            if !sameAgent {
                Text("上方导入的原文只发给 \(origin.label)。其他智能体可以接着下方的对话聊。")
            } else if origin.partial {
                Text("这段记录较长。首轮会带上开头的问题和最近的消息，上方仍可翻阅全部已导入文字。")
            }
        }.multilineTextAlignment(.center).font(.system(size: 12)).foregroundStyle(Ink.muted)
            .frame(maxWidth: .infinity)
    }
}

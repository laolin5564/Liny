import CryptoKit
import SwiftUI
import UIKit

/// Keep an offset within a stable turn, never a row number or a percentage of
/// the entire transcript. Appending more output must not move the saved line.
struct ThreadReadingAnchor: Codable, Equatable {
    let turnID: String
    let offset, height, width, scale: CGFloat

    init?(turnID: String, frame: CGRect, scale: CGFloat) {
        // Up to 24 pt of space separates turns. Only the turn crossing the top
        // (or the first after this gap) reports changes as the user scrolls.
        guard frame.minY <= 24, frame.maxY > 0, frame.width > 0, frame.height > 0 else { return nil }
        self.turnID = turnID
        offset = -frame.minY.rounded()
        height = frame.height
        width = frame.width
        self.scale = scale
    }

    func targetOffset(in row: Self) -> CGFloat {
        let reflow = abs(width - row.width) > 1 || abs(scale - row.scale) > 0.01
        let y = reflow && height > 0 && offset > 0 ? offset * row.height / height : offset
        return min(max(y, -24), max(0, row.height - 1))
    }
}

/// Only an opaque turn ID and its geometry are saved. Neither conversation
/// contents nor the pairing credential enter preferences.
struct ThreadReadingHistory {
    let defaults: UserDefaults
    let key: String

    init(defaults: UserDefaults, device: String, pid: String, sid: String) {
        self.defaults = defaults
        let bytes = (try? JSONEncoder().encode([device, pid, sid])) ?? Data()
        key = Data(SHA256.hash(data: bytes)).base64EncodedString()
    }

    func load() -> ThreadReadingAnchor? {
        guard let data = defaults.dictionary(forKey: PhoneStore.readingKey)?[key] as? Data else { return nil }
        return try? JSONDecoder().decode(ThreadReadingAnchor.self, from: data)
    }

    func save(_ anchor: ThreadReadingAnchor?) {
        var records = defaults.dictionary(forKey: PhoneStore.readingKey) ?? [:]
        // Inactive, background and disappearance can flush the same sample.
        // Stable key order makes the byte guard effective across all three.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let bytes = anchor.flatMap { try? encoder.encode($0) }
        guard records[key] as? Data != bytes else { return }
        records[key] = bytes
        defaults.set(records, forKey: PhoneStore.readingKey)
    }
}

/// Deliberately not observable. Scrolling a 5,000-turn transcript must not
/// invalidate ThreadView, publish to PhoneStore, or write to disk every frame.
@MainActor final class ThreadReadingTracker {
    weak var scrollView: UIScrollView?
    private weak var owner: PhoneStore?
    private var device: String?
    private var history: ThreadReadingHistory?
    private var visible: ThreadReadingAnchor?
    private var readingHistory = false
    private var saveTask: Task<Void, Never>?
    private var revision = 0
    private(set) var restoring: ThreadReadingAnchor?

    var moving: Bool {
        guard let scrollView else { return false }
        return scrollView.isDragging || scrollView.isDecelerating
    }

    // A keyboard animation can reapply its old offset after SwiftUI already
    // reported "at end". Repair only an actual overshoot, never scroll history.
    func settleKeyboard() {
        guard let view = scrollView, view.bounds.height > 0, !view.isTracking, !moving,
            !readingHistory, restoring == nil else { return }
        let minimum = -view.adjustedContentInset.top
        let bottom = max(minimum, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
        if view.contentOffset.y > bottom + 1 {
            view.setContentOffset(CGPoint(x: view.contentOffset.x, y: bottom), animated: false)
        }
    }

    func open(_ detail: Conversation, store: PhoneStore) -> ThreadReadingAnchor? {
        guard history == nil, !detail.timeline.isEmpty, let device = store.readingDevice else { return nil }
        self.device = device
        owner = store
        let history = ThreadReadingHistory(
            defaults: store.preferences, device: device, pid: detail.session.pid, sid: detail.session.id)
        self.history = history
        guard store.revealQuestionJob == nil, let saved = history.load() else { return nil }
        guard detail.timeline.position(of: saved.turnID) != nil else {
            history.save(nil)
            return nil
        }
        restoring = saved
        return saved
    }

    func observe(_ sample: ThreadReadingAnchor) {
        visible = sample
        if readingHistory && restoring == nil { queueSave() }
    }

    func setFollowing(_ following: Bool) {
        readingHistory = !following
        if following {
            restoring = nil
            flush()
        } else if restoring == nil {
            queueSave()
        }
    }

    // Keyboard changes and the search sheet temporarily resize the transcript.
    // Preserve the earlier reading position while the viewport settles.
    func holdPosition() -> ThreadReadingAnchor? {
        guard readingHistory, let anchor = restoring ?? visible else { return nil }
        flush()
        restoring = anchor
        return anchor
    }

    func resumeAfterSearch(_ anchor: ThreadReadingAnchor) {
        readingHistory = true
        restoring = anchor
    }

    func interrupt() {
        restoring = nil
        if readingHistory { queueSave() }
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard let history, restoring == nil, owner?.readingDevice == device else { return }
        if readingHistory {
            if let visible { history.save(visible) }
        } else {
            history.save(nil)
        }
    }

    private func queueSave() {
        revision &+= 1
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            while let version = self?.revision {
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                if self?.revision == version {
                    self?.flush()
                    return
                }
            }
        }
    }

    // A distant lazy row may not be mounted on the first layout. First ask
    // SwiftUI for the ID, then correct only the residual within this turn.
    func restore(_ anchor: ThreadReadingAnchor, proxy: ScrollViewProxy, sid: String, viewport: CGFloat) async {
        // SwiftUI may replace this task during first layout. A cancelled
        // instance must leave the same anchor available to its successor.
        defer {
            if !Task.isCancelled, restoring == anchor { restoring = nil }
        }
        await Task.yield()
        for wait in [16, 32, 64, 128, 256] {
            guard !Task.isCancelled, restoring == anchor, owner?.currentSessionID == sid, !moving else { return }
            if let row = visible, row.turnID == anchor.turnID {
                let target = anchor.targetOffset(in: row)
                let remaining = target - row.offset
                if abs(remaining) <= 1 { break }
                if let scrollView {
                    let minimum = -scrollView.adjustedContentInset.top
                    let maximum = scrollView.contentSize.height - scrollView.bounds.height
                        + scrollView.adjustedContentInset.bottom
                    let y = max(minimum, min(maximum, scrollView.contentOffset.y + remaining))
                    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: y), animated: false)
                } else {
                    // SwiftUI-only fallback if the scroll host is unavailable.
                    let ratio = max(0, min(1, target / max(1, row.height - viewport)))
                    proxy.scrollTo(anchor.turnID, anchor: UnitPoint(x: 0.5, y: ratio))
                }
            } else {
                proxy.scrollTo(anchor.turnID, anchor: .top)
            }
            do { try await Task.sleep(for: .milliseconds(wait)) } catch { return }
        }
        guard !Task.isCancelled, restoring == anchor else { return }
        restoring = nil
        if visible?.turnID == anchor.turnID { queueSave() }
    }
}

private struct ThreadReadingKey: EnvironmentKey {
    static let defaultValue: ThreadReadingTracker? = nil
}

extension EnvironmentValues {
    var threadReader: ThreadReadingTracker? {
        get { self[ThreadReadingKey.self] }
        set { self[ThreadReadingKey.self] = newValue }
    }
}

struct ThreadReadingRow: ViewModifier {
    let id: String
    @ScaledMetric private var scale: CGFloat = 1
    @Environment(\.threadReader) private var reader

    func body(content: Content) -> some View {
        let factor = scale
        let turnID = id
        return content.onGeometryChange(for: ThreadReadingAnchor?.self) { geometry in
            ThreadReadingAnchor(turnID: turnID, frame: geometry.frame(in: .scrollView), scale: factor)
        } action: { sample in
            if let sample { reader?.observe(sample) }
        }
    }
}

/// Attach only to the non-lazy footer. The nested horizontal code and table
/// scroll views are never touched, and SwiftUI retains its own delegate.
struct ThreadScrollHost: UIViewRepresentable {
    let reader: ThreadReadingTracker

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isUserInteractionEnabled = false
        probe.reader = reader
        return probe
    }

    func updateUIView(_ uiView: Probe, context: Context) {}

    final class Probe: UIView {
        weak var reader: ThreadReadingTracker?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            var node = superview
            while let parent = node {
                if let scroll = parent as? UIScrollView {
                    reader?.scrollView = scroll
                    return
                }
                node = parent.superview
            }
        }
    }
}

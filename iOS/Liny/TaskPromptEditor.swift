import SwiftUI
import UIKit

// UIKit reports both the selection and the Chinese input method's marked range on iOS 17.
// Resizing this same text view preserves dictation, the undo stack and the insertion point.
struct TaskPromptEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange?
    let focused: Binding<Bool>
    let placeholder: String
    let identifier: String
    let label: String
    let composing: Binding<Bool>
    let lineLimit: ClosedRange<Int>
    let expandedHeight: CGFloat?
    let codeInput: Bool
    @Environment(\.isEnabled) private var enabled

    init(
        text: Binding<String>, selection: Binding<NSRange?>, focused: Binding<Bool>,
        placeholder: String, identifier: String, label: String, composing: Binding<Bool> = .constant(false),
        lineLimit: ClosedRange<Int> = 5...10, expandedHeight: CGFloat? = nil, codeInput: Bool = false
    ) {
        _text = text
        _selection = selection
        self.focused = focused
        self.placeholder = placeholder
        self.identifier = identifier
        self.label = label
        self.composing = composing
        self.lineLimit = lineLimit
        self.expandedHeight = expandedHeight
        self.codeInput = codeInput
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PromptView {
        let view = PromptView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 1, left: 0, bottom: 1, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.keyboardDismissMode = .interactive
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if codeInput {
            view.autocorrectionType = .no
            view.autocapitalizationType = .none
            view.smartDashesType = .no
            view.smartQuotesType = .no
        }
        view.hint.font = view.font
        view.hint.adjustsFontForContentSizeCategory = true
        view.hint.textColor = .placeholderText
        view.hint.numberOfLines = 0
        view.hint.isAccessibilityElement = false
        view.hint.isUserInteractionEnabled = false
        view.addSubview(view.hint)
        return view
    }

    func updateUIView(_ view: PromptView, context: Context) {
        let coordinator = context.coordinator
        coordinator.owner = self
        coordinator.updating = true
        defer { coordinator.updating = false }
        view.accessibilityIdentifier = identifier
        view.accessibilityLabel = label
        view.hint.text = placeholder
        if view.isEditable != enabled { view.isEditable = enabled }
        // Never replace the IME's transient text or its selection during a catalog refresh.
        if view.markedTextRange == nil {
            let replaced = !(view.text ?? "").utf8.elementsEqual(text.utf8)
            if replaced { view.text = text }
            if replaced || (selection != nil && selection != view.selectedRange) {
                view.selectedRange = Self.validSelection(selection, in: text)
                view.revealSelection = true
                view.setNeedsLayout()
            }
        }
        view.hint.isHidden = view.hasText
        let wantsFocus = enabled && focused.wrappedValue
        if wantsFocus != view.isFirstResponder {
            // Wait for a newly mounted Form row or a closing sheet to reach its window.
            DispatchQueue.main.async { [weak view, weak coordinator] in
                guard let view, let coordinator, view.delegate === coordinator,
                    (coordinator.owner.focused.wrappedValue && view.isEditable) == wantsFocus
                else { return }
                if wantsFocus {
                    view.becomeFirstResponder()
                } else {
                    view.resignFirstResponder()
                }
            }
        }
    }

    static func dismantleUIView(_ view: PromptView, coordinator: Coordinator) {
        view.delegate = nil
    }

    // Locations in a restored draft are UTF-16 offsets. A stale range can also point
    // inside an emoji or a combining sequence after a reference trigger was removed.
    nonisolated static func validSelection(_ range: NSRange?, in text: String) -> NSRange {
        let end = text.utf16.count
        guard let range, range.location >= 0, range.location <= end, range.length >= 0,
            range.length <= end - range.location, Range(range, in: text) != nil
        else { return NSRange(location: end, length: 0) }
        return range
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PromptView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0, let font = uiView.font else { return nil }
        let line = font.lineHeight
        let padding = uiView.textContainerInset.top + uiView.textContainerInset.bottom
        if let expandedHeight {
            return CGSize(width: width, height: max(ceil(line + padding), expandedHeight))
        }
        let minimum = ceil(line * CGFloat(lineLimit.lowerBound) + padding)
        let maximum = ceil(line * CGFloat(lineLimit.upperBound) + padding)
        let fit = uiView.sizeThatFits(CGSize(width: width, height: maximum))
        return CGSize(width: width, height: min(maximum, max(minimum, ceil(fit.height))))
    }

    final class PromptView: UITextView {
        let hint = UILabel()
        var revealSelection = false
        private var previousSize = CGSize.zero

        override func layoutSubviews() {
            super.layoutSubviews()
            let height = hint.sizeThatFits(CGSize(width: bounds.width, height: .greatestFiniteMagnitude)).height
            hint.frame = CGRect(x: 0, y: textContainerInset.top, width: bounds.width, height: height)
            let resized = bounds.size != previousSize
            previousSize = bounds.size
            if bounds.width > 0, bounds.height > 0, markedTextRange == nil,
                revealSelection || (resized && isFirstResponder)
            {
                revealSelection = false
                scrollRangeToVisible(selectedRange)
            }
        }

        // Confirming an unchanged candidate can end marking without a text change.
        override func unmarkText() {
            super.unmarkText()
            (delegate as? Coordinator)?.recordSelection(self)
        }
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var owner: TaskPromptEditor
        var updating = false

        init(_ owner: TaskPromptEditor) { self.owner = owner }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !updating { owner.focused.wrappedValue = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            guard !updating else { return }
            owner.focused.wrappedValue = false
            owner.composing.wrappedValue = false
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !updating else { return }
            (textView as? PromptView)?.hint.isHidden = textView.hasText
            owner.text = textView.text ?? ""
            recordSelection(textView)
            textView.invalidateIntrinsicContentSize()
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            recordSelection(textView)
        }

        func recordSelection(_ textView: UITextView) {
            guard !updating else { return }
            let marked = textView.markedTextRange != nil
            if owner.composing.wrappedValue != marked { owner.composing.wrappedValue = marked }
            let range = textView.selectedRange
            if range.location != NSNotFound && owner.selection != range { owner.selection = range }
        }
    }
}

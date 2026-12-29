import SwiftUI
import UIKit

/// Cursor-aware, auto-growing multi-line text input backed by `UITextView`.
/// Strictly avoids unconditional async binding writes inside `updateUIView` to prevent
/// keyboard animation stalls and SwiftUI layout feedback loops.
struct ADGrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var selectedRange: NSRange
    @Binding var isFocused: Bool
    @Binding var measuredHeight: CGFloat

    var placeholder: String
    var font: UIFont = .systemFont(ofSize: 15, weight: .regular)
    var maxLines: Int = 4
    var isEditable: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = font
        view.textColor = .label
        view.tintColor = UIColor(red: 0.925, green: 0.286, blue: 0.286, alpha: 1.0)
        view.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.autocapitalizationType = .none
        view.autocorrectionType = .default
        view.keyboardDismissMode = .interactive
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let placeholderLabel = UILabel()
        placeholderLabel.text = placeholder
        placeholderLabel.font = UIFont.systemFont(ofSize: 14, weight: .regular)
        placeholderLabel.textColor = .secondaryLabel
        placeholderLabel.numberOfLines = 1
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.isUserInteractionEnabled = false
        placeholderLabel.tag = 9901
        view.addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor),
            placeholderLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 6.5),
        ])

        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let coord = context.coordinator
        coord.parent = self

        if uiView.isEditable != isEditable {
            uiView.isEditable = isEditable
            uiView.isSelectable = isEditable
        }

        if let label = uiView.viewWithTag(9901) as? UILabel {
            if label.text != placeholder {
                label.text = placeholder
            }
            let shouldHide = !text.isEmpty
            if label.isHidden != shouldHide {
                label.isHidden = shouldHide
            }
        }

        var textChangedExternally = false
        if uiView.text != text && uiView.markedTextRange == nil {
            uiView.text = text
            textChangedExternally = true
        }

        let nsLen = (uiView.text as NSString).length
        let safeLoc = min(max(0, selectedRange.location), nsLen)
        let safeLen = min(max(0, selectedRange.length), nsLen - safeLoc)
        let safeRange = NSRange(location: safeLoc, length: safeLen)
        if uiView.selectedRange != safeRange && uiView.markedTextRange == nil {
            uiView.selectedRange = safeRange
        }

        // Only trigger responder transitions when the desired focus state changed.
        if coord.lastDesiredFocus != isFocused {
            coord.lastDesiredFocus = isFocused
            if isFocused && isEditable && !uiView.isFirstResponder {
                DispatchQueue.main.async {
                    if coord.lastDesiredFocus == true && !uiView.isFirstResponder {
                        uiView.becomeFirstResponder()
                    }
                }
            } else if !isFocused && uiView.isFirstResponder {
                DispatchQueue.main.async {
                    if coord.lastDesiredFocus == false && uiView.isFirstResponder {
                        uiView.resignFirstResponder()
                    }
                }
            }
        }

        // Only measure height when text or laid-out width genuinely changed.
        let width = uiView.bounds.width
        if textChangedExternally || coord.lastMeasuredText != uiView.text || (width > 0 && abs(width - coord.lastMeasuredWidth) > 1.0) {
            coord.recalculateHeightIfNeeded(for: uiView)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ADGrowingTextView
        var lastHeight: CGFloat = 0
        var lastMeasuredText: String = ""
        var lastMeasuredWidth: CGFloat = 0
        var lastDesiredFocus: Bool?
        private var heightUpdateScheduled = false

        init(_ parent: ADGrowingTextView) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            lastDesiredFocus = true
            if !parent.isFocused {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    if !self.parent.isFocused {
                        self.parent.isFocused = true
                    }
                }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            lastDesiredFocus = false
            if parent.isFocused {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    if self.parent.isFocused {
                        self.parent.isFocused = false
                    }
                }
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            let newText = textView.text ?? ""
            if let label = textView.viewWithTag(9901) as? UILabel {
                label.isHidden = !newText.isEmpty
            }
            parent.text = newText
            parent.selectedRange = textView.selectedRange
            recalculateHeightIfNeeded(for: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard textView.markedTextRange == nil else { return }
            let range = textView.selectedRange
            if parent.selectedRange != range {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    if self.parent.selectedRange != range {
                        self.parent.selectedRange = range
                    }
                }
            }
        }

        func recalculateHeightIfNeeded(for textView: UITextView) {
            let width = textView.bounds.width
            guard width > 10 else { return }
            let currentText = textView.text ?? ""
            let lineHeight = (textView.font ?? parent.font).lineHeight
            let verticalInset = textView.textContainerInset.top + textView.textContainerInset.bottom
            let minH = ceil(lineHeight + verticalInset)
            let maxH = ceil(lineHeight * CGFloat(parent.maxLines) + verticalInset)

            let fitting = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            let clamped = min(max(ceil(fitting), minH), maxH)
            let needsScroll = fitting > maxH + 1

            lastMeasuredText = currentText
            lastMeasuredWidth = width

            if textView.isScrollEnabled != needsScroll {
                textView.isScrollEnabled = needsScroll
            }
            if abs(clamped - lastHeight) > 1.0 && abs(clamped - parent.measuredHeight) > 1.0 {
                lastHeight = clamped
                guard !heightUpdateScheduled else { return }
                heightUpdateScheduled = true
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.heightUpdateScheduled = false
                    if abs(self.parent.measuredHeight - clamped) > 1.0 {
                        self.parent.measuredHeight = clamped
                    }
                }
            }
        }
    }
}

import SwiftUI
import UIKit

/// Cursor-aware, auto-growing multi-line text input backed by `UITextView`.
/// Strictly iOS 15.0+ compatible (avoids iOS 16+ `TextField(..., axis: .vertical)`).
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
        context.coordinator.parent = self

        uiView.isEditable = isEditable
        uiView.isSelectable = isEditable

        if let label = uiView.viewWithTag(9901) as? UILabel {
            if label.text != placeholder {
                label.text = placeholder
            }
            label.isHidden = !text.isEmpty
        }

        if uiView.text != text && uiView.markedTextRange == nil {
            uiView.text = text
        }

        let safeLoc = min(max(0, selectedRange.location), (uiView.text as NSString).length)
        let safeLen = min(max(0, selectedRange.length), (uiView.text as NSString).length - safeLoc)
        let safeRange = NSRange(location: safeLoc, length: safeLen)
        if uiView.selectedRange != safeRange && uiView.markedTextRange == nil {
            uiView.selectedRange = safeRange
        }

        if isFocused && !uiView.isFirstResponder && isEditable {
            DispatchQueue.main.async {
                uiView.becomeFirstResponder()
            }
        } else if !isFocused && uiView.isFirstResponder {
            DispatchQueue.main.async {
                uiView.resignFirstResponder()
            }
        }

        context.coordinator.recalculateHeight(for: uiView)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ADGrowingTextView
        private var lastHeight: CGFloat = 0

        init(_ parent: ADGrowingTextView) {
            self.parent = parent
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            DispatchQueue.main.async {
                if !self.parent.isFocused {
                    self.parent.isFocused = true
                }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            DispatchQueue.main.async {
                if self.parent.isFocused {
                    self.parent.isFocused = false
                }
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            let newText = textView.text ?? ""
            if let label = textView.viewWithTag(9901) as? UILabel {
                label.isHidden = !newText.isEmpty
            }
            DispatchQueue.main.async {
                self.parent.text = newText
                self.parent.selectedRange = textView.selectedRange
            }
            recalculateHeight(for: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard textView.markedTextRange == nil else { return }
            let range = textView.selectedRange
            DispatchQueue.main.async {
                if self.parent.selectedRange != range {
                    self.parent.selectedRange = range
                }
            }
        }

        func recalculateHeight(for textView: UITextView) {
            let width = textView.bounds.width
            guard width > 0 else { return }
            let lineHeight = (textView.font ?? parent.font).lineHeight
            let verticalInset = textView.textContainerInset.top + textView.textContainerInset.bottom
            let minH = ceil(lineHeight + verticalInset)
            let maxH = ceil(lineHeight * CGFloat(parent.maxLines) + verticalInset)

            let fitting = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            let clamped = min(max(ceil(fitting), minH), maxH)
            let needsScroll = fitting > maxH + 1

            if textView.isScrollEnabled != needsScroll {
                textView.isScrollEnabled = needsScroll
            }
            if abs(clamped - lastHeight) > 0.5 {
                lastHeight = clamped
                DispatchQueue.main.async {
                    self.parent.measuredHeight = clamped
                }
            }
        }
    }
}

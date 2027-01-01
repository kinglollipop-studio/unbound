import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
struct OCJSONEditor {
    @Binding var text: String
    @Environment(\.duetPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    #if os(iOS)
    @ScaledMetric(relativeTo: .callout) private var fontSize = 16.0
    #endif

    private static let identifier = "native-setting.json"

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor
    final class Coordinator: NSObject {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func edited(_ value: String) {
            if !text.wrappedValue.utf16.elementsEqual(value.utf16) { text.wrappedValue = value }
        }
    }

    private static func clamped(_ range: NSRange, to count: Int) -> NSRange {
        let start = min(range.location, count)
        return NSRange(location: start, length: min(range.length, count - start))
    }
}

#if os(iOS)
extension OCJSONEditor: UIViewRepresentable {
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        view.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.inlinePredictionType = .no
        view.accessibilityIdentifier = Self.identifier
        view.accessibilityLabel = String(localized: "JSON value")
        view.text = text
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.text = $text
        if view.isEditable != isEnabled { view.isEditable = isEnabled }
        guard view.markedTextRange == nil else { return }
        // Keep the native edit transaction, selection and undo stack while typing.
        if !view.text.utf16.elementsEqual(text.utf16) {
            let selection = view.selectedRange
            view.text = text
            view.selectedRange = Self.clamped(selection, to: text.utf16.count)
        }
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        if view.font != font { view.font = font }
        let color = UIColor(palette.ink)
        if view.textColor != color { view.textColor = color }
    }
}

extension OCJSONEditor.Coordinator: UITextViewDelegate {
    func textViewDidChange(_ textView: UITextView) { edited(textView.text) }
}
#elseif os(macOS)
extension OCJSONEditor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.textContainerInset = NSSize(width: 0, height: 8)
        view.setAccessibilityIdentifier(Self.identifier)
        view.setAccessibilityLabel(String(localized: "JSON value"))
        view.string = text
        view.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        if view.isEditable != isEnabled { view.isEditable = isEnabled }
        guard !view.hasMarkedText() else { return }
        if !view.string.utf16.elementsEqual(text.utf16) {
            let selections = view.selectedRanges
            view.string = text
            view.selectedRanges = selections.map { NSValue(range: Self.clamped($0.rangeValue, to: text.utf16.count)) }
        }
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        if view.font != font { view.font = font }
        let color = NSColor(palette.ink)
        if view.textColor != color { view.textColor = color }
    }
}

extension OCJSONEditor.Coordinator: NSTextViewDelegate {
    func textDidChange(_ notification: Notification) {
        if let view = notification.object as? NSTextView { edited(view.string) }
    }
}
#endif

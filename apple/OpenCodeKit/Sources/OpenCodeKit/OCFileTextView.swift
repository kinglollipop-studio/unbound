import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

@MainActor
final class OCFileTextFinder {
    #if os(iOS)
    weak var view: UITextView?

    func show() {
        guard let view, view.window != nil else { return }
        view.findInteraction?.presentFindNavigator(showingReplace: false)
    }
    #elseif os(macOS)
    weak var view: NSTextView?

    func show() {
        guard let view, let window = view.window else { return }
        let sender = NSMenuItem()
        sender.tag = NSTextFinder.Action.showFindInterface.rawValue
        window.makeFirstResponder(view)
        view.performTextFinderAction(sender)
    }
    #endif
}

#if os(iOS)
struct OCFileTextView: UIViewRepresentable {
    let text: String
    let finder: OCFileTextFinder
    let typeface: CodeTypeface
    let size: CGFloat
    let wraps: Bool

    @ScaledMetric(relativeTo: .body) private var scale = 1.0
    @Environment(\.duetPalette) private var palette

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: false)
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.isFindInteractionEnabled = true
        view.dataDetectorTypes = []
        view.textContainerInset = UIEdgeInsets(top: 12, left: 13, bottom: 18, right: 13)
        view.text = text
        view.accessibilityIdentifier = "files.preview.text"
        finder.view = view
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let pointSize = size * scale
        let font = typeface.postScriptName.flatMap { UIFont(name: $0, size: pointSize) }
            ?? UIFont.monospacedSystemFont(ofSize: pointSize, weight: .regular)
        if view.font != font { view.font = font }
        view.textColor = UIColor(palette.ink)
        if view.textContainer.widthTracksTextView != wraps {
            view.textContainer.widthTracksTextView = wraps
            let inset = view.textContainerInset
            let width = wraps ? max(1, view.bounds.width - inset.left - inset.right) : 1_000_000
            view.textContainer.size = CGSize(width: width, height: .greatestFiniteMagnitude)
            view.setNeedsLayout()
        }
        view.alwaysBounceHorizontal = false
        view.showsHorizontalScrollIndicator = !wraps
    }
}
#elseif os(macOS)
struct OCFileTextView: NSViewRepresentable {
    let text: String
    let finder: OCFileTextFinder
    let typeface: CodeTypeface
    let size: CGFloat
    let wraps: Bool

    @Environment(\.duetPalette) private var palette

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.isAutomaticLinkDetectionEnabled = false
        view.usesFindBar = true
        view.textContainerInset = NSSize(width: 13, height: 12)
        view.string = text
        view.setAccessibilityIdentifier("files.preview.text")
        finder.view = view
        return scroll
    }

    static func containerWidth(contentWidth: CGFloat, insetWidth: CGFloat, wraps: Bool) -> CGFloat? {
        guard wraps else { return 1_000_000 }
        guard contentWidth > 0 else { return nil }
        return max(1, contentWidth - insetWidth * 2)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, let container = view.textContainer else { return }
        let font = typeface.postScriptName.flatMap { NSFont(name: $0, size: size) }
            ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        if view.font != font { view.font = font }
        view.textColor = NSColor(palette.ink)
        scroll.hasHorizontalScroller = !wraps
        view.isHorizontallyResizable = !wraps
        view.autoresizingMask = wraps ? [.width] : []
        container.widthTracksTextView = wraps
        let currentWidth = scroll.contentSize.width
        if wraps, currentWidth > 0, view.frame.width != currentWidth {
            view.setFrameSize(NSSize(width: currentWidth, height: view.frame.height))
        }
        if let width = Self.containerWidth(contentWidth: currentWidth, insetWidth: view.textContainerInset.width, wraps: wraps) {
            container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
    }
}
#endif

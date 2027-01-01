import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Source stays in one native selection buffer. TextKit 2 lays out the
/// paragraphs near the viewport, rather than sizing a SwiftUI Text to its full height.
struct OCArtifactSourceReader: OCArtifactRepresentable {
    let text: String
    let truncated: Bool
    let place: OCPagePlace
    @Environment(\.duetPalette) private var palette
    #if os(iOS)
    @ScaledMetric(relativeTo: .callout) private var pointSize: CGFloat = 16
    @ScaledMetric(relativeTo: .caption) private var captionSize: CGFloat = 12
    #endif

    fileprivate static var notice: String { String(localized: "Showing the first 512 KiB") }

    #if os(macOS)
    func makeReader() -> OCArtifactSourceScrollView {
        let scroll = OCArtifactSourceScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let view = OCArtifactSourceTextView(usingTextLayoutManager: true)
        view.drawsBackground = false
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.containerSize = NSSize(width: OCArtifactSourcePosition.columnWidth, height: .greatestFiniteMagnitude)
        view.string = text
        view.font = .monospacedSystemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
        view.setAccessibilityIdentifier("artifacts.preview.source")
        if truncated {
            let label = NSTextField(labelWithString: Self.notice)
            label.font = .preferredFont(forTextStyle: .caption1)
            label.sizeToFit()
            view.addSubview(label)
            scroll.notice = label
        }
        scroll.documentView = view
        scroll.position = OCArtifactSourcePosition(place: place)
        return scroll
    }

    func makeNSView(context: Context) -> OCArtifactSourceScrollView { makeReader() }

    static func dismantleNSView(_ scroll: OCArtifactSourceScrollView, coordinator: ()) {
        scroll.position = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: OCArtifactSourceScrollView, context: Context) -> CGSize? {
        viewportSize(proposal)
    }

    func updateNSView(_ scroll: OCArtifactSourceScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let ink = NSColor(palette.ink)
        if view.textColor != ink { view.textColor = ink }
        scroll.notice?.textColor = NSColor(palette.muted)
    }
    #else
    func makeReader() -> OCArtifactSourceScrollView {
        let view = OCArtifactSourceScrollView(usingTextLayoutManager: true)
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.dataDetectorTypes = []
        view.contentInsetAdjustmentBehavior = .never
        view.showsHorizontalScrollIndicator = false
        view.textContainer.widthTracksTextView = true
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.size = CGSize(width: OCArtifactSourcePosition.columnWidth, height: .greatestFiniteMagnitude)
        view.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
        view.text = text
        view.accessibilityIdentifier = "artifacts.preview.source"
        if truncated {
            let label = UILabel()
            label.text = Self.notice
            label.font = .systemFont(ofSize: 12)
            label.numberOfLines = 0
            label.isAccessibilityElement = false
            view.accessibilityHint = Self.notice
            view.addSubview(label)
            view.notice = label
        }
        view.delegate = view
        view.position = OCArtifactSourcePosition(place: place)
        return view
    }

    func makeUIView(context: Context) -> OCArtifactSourceScrollView { makeReader() }

    static func dismantleUIView(_ view: OCArtifactSourceScrollView, coordinator: ()) {
        view.position = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: OCArtifactSourceScrollView, context: Context) -> CGSize? {
        viewportSize(proposal)
    }

    func updateUIView(_ view: OCArtifactSourceScrollView, context: Context) {
        let font = UIFont.monospacedSystemFont(ofSize: pointSize, weight: .regular)
        if view.font != font { view.font = font }
        let ink = UIColor(palette.ink)
        if view.textColor != ink { view.textColor = ink }
        if let notice = view.notice {
            let font = UIFont.systemFont(ofSize: captionSize)
            if notice.font != font { notice.font = font; view.setNeedsLayout() }
            notice.textColor = UIColor(palette.muted)
        }
    }
    #endif

    /// Use the panel's viewport size rather than asking for the text's intrinsic height.
    private func viewportSize(_ proposal: ProposedViewSize) -> CGSize? {
        guard let width = proposal.width, width.isFinite, let height = proposal.height, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }
}

@MainActor
private final class OCArtifactSourcePosition {
    static let columnWidth: CGFloat = 660
    static let margin: CGFloat = 24
    static let noticeGap: CGFloat = 12

    static func sideInset(_ width: CGFloat) -> CGFloat {
        max(0, min(max(margin, (width - columnWidth) / 2), (width - 1) / 2))
    }

    private let place: OCPagePlace
    private let id = UUID()
    private var pending: CGFloat?
    private var restoring = false

    init(place: OCPagePlace) {
        self.place = place
        if let saved = place.sourceScroll, saved.isFinite, saved > 0 { pending = CGFloat(saved) }
        place.activeSourceReader = id
    }

    func restore(_ apply: (CGFloat) -> CGFloat) {
        guard place.activeSourceReader == id, let pending else { return }
        self.pending = nil
        restoring = true
        let offset = apply(pending)
        restoring = false
        record(offset)
    }

    func record(_ offset: CGFloat) {
        guard place.activeSourceReader == id, pending == nil, !restoring, offset.isFinite else { return }
        place.sourceScroll = Double(max(0, offset).rounded())
    }
}

#if os(macOS)
private final class OCArtifactSourceTextView: NSTextView {
    private var sourceSelection: [NSRange] {
        selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
    }

    // The source is plain text. AppKit's TextKit 2 reader can have a selection
    // without advertising a string representation for it.
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
        sourceSelection.isEmpty ? [] : [.string]
    }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        // AppKit declares types before calling the per-type writer. Do not let
        // an empty selection clear the caller's pasteboard.
        guard types.contains(.string), !sourceSelection.isEmpty else { return false }
        return super.writeSelection(to: pboard, types: [.string])
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let ranges = sourceSelection
        guard type == .string, !ranges.isEmpty else { return false }
        let source = string as NSString
        guard ranges.allSatisfy({ $0.location >= 0 && $0.location <= source.length
            && $0.length <= source.length - $0.location }) else { return false }
        // Keep each UTF-16 slice intact, separating only disjoint selections.
        let text = ranges.map { source.substring(with: $0) }.joined(separator: "\n")
        return pboard.setString(text, forType: .string)
    }
}

final class OCArtifactSourceScrollView: NSScrollView {
    fileprivate var position: OCArtifactSourcePosition?
    fileprivate var notice: NSTextField?

    override func layout() {
        super.layout()
        guard let view = documentView as? NSTextView, contentSize.width > 1, contentSize.height > 0 else { return }
        let side = OCArtifactSourcePosition.sideInset(contentSize.width)
        let margin = OCArtifactSourcePosition.margin
        var top = margin
        if let notice {
            notice.frame.origin = NSPoint(x: side, y: margin)
            top += notice.frame.height + OCArtifactSourcePosition.noticeGap
        }
        let inset = NSSize(width: side, height: top)
        if view.frame.width != contentSize.width {
            view.setFrameSize(NSSize(width: contentSize.width, height: view.frame.height))
        }
        if view.textContainerInset != inset { view.textContainerInset = inset }
        position?.restore { offset in
            // Establish the native viewport before applying the saved pixel offset.
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            let remaining = max(0, view.frame.height - contentView.bounds.height)
            contentView.scroll(to: NSPoint(x: 0, y: min(offset, remaining)))
            reflectScrolledClipView(contentView)
            return documentVisibleRect.minY
        }
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        if clip === contentView, clip.bounds.height > 0 { position?.record(documentVisibleRect.minY) }
    }
}
#else
final class OCArtifactSourceScrollView: UITextView, UITextViewDelegate {
    fileprivate var position: OCArtifactSourcePosition?
    fileprivate var notice: UILabel?

    override func layoutSubviews() {
        let margin = OCArtifactSourcePosition.margin
        let side = OCArtifactSourcePosition.sideInset(bounds.width)
        var top = margin
        if let notice {
            let width = max(1, bounds.width - 2 * side)
            let height = ceil(notice.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
            notice.frame = CGRect(x: side, y: margin, width: width, height: height)
            top += height + OCArtifactSourcePosition.noticeGap
        }
        let inset = UIEdgeInsets(top: top, left: side, bottom: margin, right: side)
        if textContainerInset != inset { textContainerInset = inset }
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 0 else { return }
        position?.restore { offset in
            textLayoutManager?.textViewportLayoutController.layoutViewport()
            let remaining = max(0, contentSize.height - bounds.height)
            setContentOffset(CGPoint(x: 0, y: min(offset, remaining)), animated: false)
            return contentOffset.y
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if bounds.height > 0 { position?.record(contentOffset.y) }
    }
}
#endif

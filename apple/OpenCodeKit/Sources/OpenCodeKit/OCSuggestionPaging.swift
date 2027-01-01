import SwiftUI

/// Selection follows a suggestion, not its position in a refreshed list.
struct OCSuggestionSelection {
    private var key: String?
    private var fallback = 0

    func index(in keys: [String]) -> Int {
        key.flatMap { keys.firstIndex(of: $0) } ?? min(fallback, max(0, keys.count - 1))
    }

    mutating func select(_ index: Int, in keys: [String]) {
        guard keys.indices.contains(index) else { return }
        fallback = index
        key = keys[index]
    }
}

struct OCSuggestionPaging {
    let index: Int
    let count: Int
    let width: CGFloat

    static func begins(x: CGFloat, y: CGFloat, startX: CGFloat) -> Bool {
        abs(x) >= 10 && OCChatSwipeDirection.intended(x: x, y: y, startX: startX) != nil
    }

    func travel(_ x: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        let end = x < 0 ? index == count - 1 : index == 0
        if end { return x * 0.3 / (1 + abs(x) / width) }
        return min(width, max(-width, x))
    }

    func destination(x: CGFloat, velocity: CGFloat) -> Int {
        guard width > 0, abs(x) >= 10 else { return index }
        let direction: CGFloat = x < 0 ? -1 : 1
        let distance = abs(x)
        let speed = velocity * direction
        let projected = distance + speed * 0.15
        if distance >= width / 3 || (speed >= 350 && projected >= min(width / 3, 105)) {
            return min(max(0, index + (x < 0 ? 1 : -1)), count - 1)
        }
        return index
    }

    static func height(_ heights: [CGFloat], selected: Int?) -> CGFloat {
        if let selected, heights.indices.contains(selected) { return heights[selected] }
        return heights.max() ?? 0
    }

    static func minimumContentHeight(top: CGFloat, viewport: CGFloat) -> CGFloat {
        top > 0 ? top + viewport : 0
    }

    /// Escape can remove the material below the top edge without a visible header to keep.
    static func visibleFallback(top: CGFloat, content: CGFloat, viewport: CGFloat) -> CGFloat? {
        guard top > 0, top >= content - 12 else { return nil }
        return max(0, content - viewport)
    }
}

/// The cards share a top edge. Compact cards reserve the tallest compact height;
/// when open, neighbors are only previews and must not size the editor.
struct OCSuggestionPages: Layout {
    let expanded: Int?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let available = ProposedViewSize(width: proposal.width, height: nil)
        let sizes = subviews.map { $0.sizeThatFits(available) }
        return .init(width: proposal.width ?? sizes.map(\.width).max() ?? 0,
                     height: OCSuggestionPaging.height(sizes.map(\.height), selected: expanded))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for page in subviews {
            page.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: bounds.width, height: bounds.height))
        }
    }
}

enum OCSuggestionDrag {
    case moved(CGFloat), ended(CGFloat, velocity: CGFloat), cancelled
}

#if os(iOS)
typealias OCSuggestionSwipeArea = OCDecisionPreviewArea
typealias OCSuggestionSwipeMarker = OCDecisionPreviewMarker
#else
import AppKit

@MainActor
final class OCSuggestionSwipeArea {
    weak var view: NSView?

    func contains(_ point: CGPoint, in window: NSWindow?) -> Bool {
        guard let view, let window, view.window === window else { return false }
        return view.bounds.contains(view.convert(point, from: nil))
    }
}

struct OCSuggestionSwipeMarker: NSViewRepresentable {
    let area: OCSuggestionSwipeArea

    func makeNSView(context: Context) -> NSView {
        let view = Marker()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { area.view = view }

    private final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct OCMacSuggestionSwipe: NSGestureRecognizerRepresentable {
    let enabled: Bool
    let within: OCSuggestionSwipeArea?
    let track: (OCSuggestionDrag) -> Void

    final class Pan: NSPanGestureRecognizer {
        var start = CGPoint.zero

        override func mouseDown(with event: NSEvent) {
            start = event.locationInWindow
            super.mouseDown(with: event)
        }

        var movement: CGPoint {
            let point = location(in: nil)
            return CGPoint(x: point.x - start.x, y: point.y - start.y)
        }
    }

    final class Coordinator: NSObject, NSGestureRecognizerDelegate {
        var within: OCSuggestionSwipeArea?

        func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? Pan, within?.contains(pan.start, in: pan.view?.window) != false else {
                return false
            }
            return OCSuggestionPaging.begins(x: pan.movement.x, y: pan.movement.y, startX: .infinity)
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeNSGestureRecognizer(context: Context) -> Pan {
        let pan = Pan()
        pan.delegate = context.coordinator
        pan.delaysPrimaryMouseButtonEvents = true
        updateNSGestureRecognizer(pan, context: context)
        return pan
    }

    func updateNSGestureRecognizer(_ pan: Pan, context: Context) {
        context.coordinator.within = within
        if pan.isEnabled != enabled { pan.isEnabled = enabled }
    }

    func handleNSGestureRecognizerAction(_ pan: Pan, context: Context) {
        switch pan.state {
        case .began, .changed: track(.moved(pan.movement.x))
        case .ended: track(.ended(pan.movement.x, velocity: pan.velocity(in: nil).x))
        case .cancelled, .failed: track(.cancelled)
        default: break
        }
    }
}
#endif

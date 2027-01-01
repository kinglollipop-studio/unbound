#if os(iOS)
import SwiftUI
import UIKit
import WebKit

extension EnvironmentValues {
    @Entry fileprivate var ocChatSwipeScope: OCChatSwipeScope?
}

@Observable @MainActor
private final class OCChatSwipePresentation {
    var pull: OCChatSwipePull?
    var y: CGFloat = 0
}

@MainActor
private final class OCChatSwipeScope {
    weak var viewport: UIView?
    let replies = NSHashTable<OCChatSwipeFrame.Marker>.weakObjects()
    let guards = NSHashTable<OCChatSwipeFrame.Marker>.weakObjects()
    let tasks = OCChatSwipePresentation()
}

/// These views don't receive touches or observe scroll geometry. We ask UIKit where they are
/// once a pan is clearly horizontal, not on every keystroke, scroll frame, or touch down.
private struct OCChatSwipeFrame: UIViewRepresentable {
    enum Role {
        case viewport
        case reply(OCChatSwipePresentation, () -> Bool)
        case guardSwipe((OCChatSwipeDirection) -> Bool)
    }

    let scope: OCChatSwipeScope
    let role: Role

    final class Marker: UIView {
        weak var scope: OCChatSwipeScope?
        var role: Role?

        func contains(_ point: CGPoint, in window: UIWindow) -> Bool {
            self.window === window && bounds.contains(convert(point, from: window))
        }
    }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.accessibilityElementsHidden = true
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {
        if marker.scope !== scope {
            marker.scope?.replies.remove(marker)
            marker.scope?.guards.remove(marker)
            switch role {
            case .viewport: scope.viewport = marker
            case .reply: scope.replies.add(marker)
            case .guardSwipe: scope.guards.add(marker)
            }
            marker.scope = scope
        }
        marker.role = role
    }
}

/// The only recognizer for the chat. During a slide only one bubble or the edge glyph observes
/// presentation; neither the composer nor the state that lays out the transcript observes it.
struct OCChatSwipes: ViewModifier {
    let enabled: Bool
    let canOpenTasks: Bool
    let openTasks: () -> Void
    let focusReply: () -> Void

    @State private var scope = OCChatSwipeScope()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var speaks

    func body(content: Content) -> some View {
        content
            .environment(\.ocChatSwipeScope, scope)
            .background { OCChatSwipeFrame(scope: scope, role: .viewport) }
            .overlay { OCChatTasksSwipeGlyph(presentation: scope.tasks) }
            .gesture(OCChatSwipePan(scope: scope, enabled: enabled && !speaks, canOpenTasks: canOpenTasks,
                                    openTasks: openTasks, focusReply: focusReply, reduceMotion: reduceMotion))
    }
}

struct OCReplySwipeBubble: ViewModifier {
    let reply: (() -> Bool)?

    @Environment(\.ocChatSwipeScope) private var scope
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var presentation = OCChatSwipePresentation()

    func body(content: Content) -> some View {
        let distance = reduceMotion ? 0 : presentation.pull?.travel ?? 0
        content
            .background {
                if let scope, let reply { OCChatSwipeFrame(scope: scope, role: .reply(presentation, reply)) }
            }
            .offset(x: distance)
            .overlay {
                if let pull = presentation.pull {
                    GeometryReader { geometry in
                        OCChatSwipeGlyph(pull: pull)
                            .position(x: reduceMotion ? 22 : distance - 19,
                                      y: min(max(22, presentation.y), max(22, geometry.size.height - 22)))
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
    }
}

extension View {
    /// Use for SwiftUI controls with their own horizontal drag (UIKit scroll views are handled by the pan).
    func ocYieldsChatSwipe(while takesSwipe: @escaping (OCChatSwipeDirection) -> Bool) -> some View {
        modifier(OCChatSwipeGuard(takesSwipe: takesSwipe))
    }
}

private struct OCChatSwipeGuard: ViewModifier {
    let takesSwipe: (OCChatSwipeDirection) -> Bool
    @Environment(\.ocChatSwipeScope) private var scope

    func body(content: Content) -> some View {
        content.background {
            if let scope { OCChatSwipeFrame(scope: scope, role: .guardSwipe(takesSwipe)) }
        }
    }
}

private struct OCChatTasksSwipeGlyph: View {
    let presentation: OCChatSwipePresentation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let pull = presentation.pull {
            GeometryReader { geometry in
                OCChatSwipeGlyph(pull: pull)
                    .position(x: geometry.size.width - (reduceMotion ? 22 : max(0, pull.travel - 19)),
                              y: min(max(22, presentation.y), max(22, geometry.size.height - 22)))
            }
            .transition(.opacity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct OCChatSwipeGlyph: View {
    let pull: OCChatSwipePull
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color = palette.primaryButtonForeground
        let name = pull.direction == .reply ? "arrowshape.turn.up.left.fill" : "checklist"
        Circle()
            .fill(palette.surface)
            .overlay {
                Circle().trim(from: 0, to: pull.progress)
                    .stroke(palette.accent, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(1)
            }
            .overlay {
                Circle().fill(palette.primaryButtonBackground).opacity(pull.commits ? 1 : 0)
            }
            .overlay {
                Image(systemName: name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(pull.commits ? color : palette.ink)
            }
            .frame(width: 34, height: 34)
            .scaleEffect(reduceMotion ? 1 : 0.74 + 0.26 * pull.presence)
            .opacity(pull.presence)
            .environment(\.layoutDirection, .leftToRight)
    }
}

private struct OCChatSwipePan: UIGestureRecognizerRepresentable {
    let scope: OCChatSwipeScope
    let enabled: Bool
    let canOpenTasks: Bool
    let openTasks: () -> Void
    let focusReply: () -> Void
    let reduceMotion: Bool

    private final class Pan: OCWindowPan {
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool {
            // A scroll view can recognize before we know the axis. The delegate below
            // already gives a movable sideways scroll priority in the direction of the drag.
            if let scroll = other.view as? UIScrollView, other === scroll.panGestureRecognizer { return false }
            return super.canBePrevented(by: other)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var configuration: OCChatSwipePan
        private weak var replyTarget: OCChatSwipeFrame.Marker?
        private var presentation: OCChatSwipePresentation?
        private var pull: OCChatSwipePull?
        private var y: CGFloat = 0

        init(_ configuration: OCChatSwipePan) { self.configuration = configuration }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            replyTarget = nil
            guard let pan = recognizer as? Pan, let window = pan.view?.window,
                  let viewport = configuration.scope.viewport else { return false }
            let delta = pan.displacement, start = pan.origin
            guard let direction = OCChatSwipeDirection.intended(x: delta.x, y: delta.y, startX: start.x),
                  (direction != .tasks || configuration.canOpenTasks),
                  viewport.window === window, viewport.bounds.contains(viewport.convert(start, from: window)),
                  !nestedControlTakes(direction, from: pan.touchedView) else { return false }

            for marker in configuration.scope.guards.allObjects {
                if case .guardSwipe(let takes)? = marker.role, marker.contains(start, in: window), takes(direction) { return false }
            }
            if direction == .reply {
                guard let marker = configuration.scope.replies.allObjects.first(where: { $0.contains(start, in: window) }),
                      case .reply(let visual, _)? = marker.role else { return false }
                replyTarget = marker
                presentation = visual
                y = marker.convert(start, from: window).y
            } else {
                presentation = configuration.scope.tasks
                y = viewport.convert(start, from: window).y
            }
            pull = OCChatSwipePull(direction: direction)
            return true
        }

        private func nestedControlTakes(_ direction: OCChatSwipeDirection, from touched: UIView?) -> Bool {
            var view = touched
            while let hit = view {
                // Leave cursor movement, native selection, web canvases, and zoom to their owners.
                if hit is UITextField || hit is UITextView || hit is WKWebView { return true }
                if let scroll = hit as? UIScrollView, scroll.isScrollEnabled {
                    if scroll.isZooming || scroll.isZoomBouncing || scroll.zoomScale > scroll.minimumZoomScale { return true }
                    let inset = scroll.adjustedContentInset
                    let minX = -inset.left
                    let maxX = max(minX, scroll.contentSize.width - scroll.bounds.width + inset.right)
                    if direction.yields(to: minX...maxX, at: scroll.contentOffset.x) { return true }
                }
                view = hit.superview
            }
            return false
        }

        func handle(_ pan: UIPanGestureRecognizer) {
            guard let pan = pan as? Pan else { return }
            switch pan.state {
            case .began, .changed, .ended:
                guard var pull, let presentation else { return }
                switch pull.move(to: pan.displacement.x) {
                case .ready: OCTap.light()
                case .back: UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                case nil: break
                }
                self.pull = pull
                if pan.state == .ended {
                    let target = replyTarget
                    finish()
                    guard pull.commits, configuration.enabled else { return }
                    switch pull.direction {
                    case .tasks: if configuration.canOpenTasks { configuration.openTasks() }
                    case .reply:
                        if target?.window != nil, case .reply(_, let reply)? = target?.role, reply() {
                            configuration.focusReply()
                        }
                    }
                } else {
                    if presentation.pull == nil { presentation.y = y }
                    if presentation.pull != pull { presentation.pull = pull }
                }
            case .cancelled, .failed:
                finish()
            default: break
            }
        }

        private func finish() {
            withAnimation(configuration.reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.18)) {
                presentation?.pull = nil
            }
            presentation = nil
            pull = nil
            replyTarget = nil
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator(self) }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = Pan()
        pan.maximumNumberOfTouches = 1
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.delegate = context.coordinator
        pan.isEnabled = enabled
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.configuration = self
        if pan.isEnabled != enabled { pan.isEnabled = enabled }
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        context.coordinator.handle(pan)
    }
}
#endif

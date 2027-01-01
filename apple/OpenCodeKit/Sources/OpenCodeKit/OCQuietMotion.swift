import QuartzCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
import UIKit.UIGestureRecognizerSubclass
#endif

/// An event, not a state to replay when someone finds the row later.
@MainActor final class OCQuietMark {
    let id = UUID()
    private let at: ContinuousClock.Instant
    private var fresh = true

    init(at: ContinuousClock.Instant = .now) { self.at = at }

    func take(at now: ContinuousClock.Instant = .now, allowed: Bool) -> Bool {
        defer { fresh = false }
        return fresh && allowed && recent(at: now)
    }

    func recent(at now: ContinuousClock.Instant = .now) -> Bool { at.duration(to: now) < .milliseconds(100) }
}

/// A page's scrolling doesn't invalidate any view. It only silences an icon in motion.
@MainActor final class OCQuietPage {
    private(set) var scrolling = false
    var stop: (() -> Void)?

    func scrolled(_ phase: ScrollPhase) {
        scrolling = phase != .idle
        if scrolling { stop?() }
    }
}

extension EnvironmentValues {
    @Entry var ocQuietPage: OCQuietPage?
}

extension View {
    /// The artwork uses a 32-point square. Only Core Animation draws its frames.
    func ocQuietIcon(_ mark: OCQuietMark?, allowed: Bool = true, replace: Bool = true,
                     draw: @escaping (CALayer, EnvironmentValues) -> Void) -> some View {
        modifier(OCQuietIcon(mark: mark, allowed: allowed, replace: replace, draw: draw))
    }
}

private struct OCQuietIcon: ViewModifier {
    let mark: OCQuietMark?
    let allowed: Bool
    let replace: Bool
    let draw: (CALayer, EnvironmentValues) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.ocWindowCovered) private var covered
    @Environment(\.ocQuietPage) private var page
    @State private var armed: UUID?
    @State private var playing = false
    @State private var playback = Playback()

    @MainActor private final class Playback {
        var stop: (() -> Void)?
    }

    private var canPlay: Bool { allowed && !reduceMotion && phase == .active && !covered }

    func body(content: Content) -> some View {
        content.opacity(replace && playing ? 0 : 1)
            .overlay {
                if let armed {
                    OCQuietSurface(draw: draw, start: { stop in
                        guard self.armed == armed, mark?.id == armed, mark?.recent() == true,
                              canPlay, page?.scrolling != true else { return false }
                        page?.stop?()
                        page?.stop = { end(armed) }
                        playback.stop = stop
                        playing = true
                        return true
                    }, finish: { end(armed) })
                    .id(armed)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { old, new in
                        if !old.isEmpty, old != new { end(armed) }
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .onChange(of: mark?.id, initial: true) { _, id in
                if let armed { end(armed) }
                guard mark?.take(allowed: canPlay && page?.scrolling != true) == true else { return }
                armed = id
            }
            .onChange(of: canPlay) { _, allowed in if !allowed, let armed { end(armed) } }
            .onDisappear { if let armed { end(armed) } }
    }

    private func end(_ id: UUID) {
        guard armed == id else { return }
        if playing { page?.stop = nil }
        playback.stop?()
        playback.stop = nil
        playing = false
        armed = nil
    }
}

private struct OCQuietSurface: OCArtifactRepresentable {
    let draw: (CALayer, EnvironmentValues) -> Void
    let start: (@escaping () -> Void) -> Bool
    let finish: () -> Void

    #if os(macOS)
    func makeNSView(context: Context) -> Surface { make(context.environment) }
    func updateNSView(_ view: Surface, context: Context) { view.start = start }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.removeInputWatch() }
    #else
    func makeUIView(context: Context) -> Surface { make(context.environment) }
    func updateUIView(_ view: Surface, context: Context) { view.start = start }
    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.removeInputWatch() }
    #endif

    private func make(_ environment: EnvironmentValues) -> Surface {
        Surface(draw: { draw($0, environment) }, start: start, finish: finish)
    }

    final class Surface: OCArcBase {
        private let draw: (CALayer) -> Void
        var start: (@escaping () -> Void) -> Bool
        private let finish: () -> Void
        private var used = false
        private let artwork = CALayer()
        #if os(macOS)
        private var monitor: Any?
        #else
        private var input: Input?
        #endif

        init(draw: @escaping (CALayer) -> Void, start: @escaping (@escaping () -> Void) -> Bool, finish: @escaping () -> Void) {
            self.draw = draw
            self.start = start
            self.finish = finish
            super.init(frame: .zero)
            #if os(macOS)
            wantsLayer = true
            #else
            isUserInteractionEnabled = false
            #endif
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        #if os(macOS)
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attached() }
        #else
        override func didMoveToWindow() { super.didMoveToWindow(); attached() }
        #endif

        private func attached() {
            guard window != nil else { removeInputWatch(); return }
            // Let the view receive its first layout. Never wait for it to become visible.
            Task { @MainActor [weak self] in self?.play() }
        }

        private var visible: Bool {
            guard let window, !bounds.isEmpty else { return false }
            #if os(macOS)
            return window.isKeyWindow && visibleRect.contains(bounds) && !isHiddenOrHasHiddenAncestor
            #else
            guard window.isKeyWindow, window.bounds.contains(convert(bounds, to: window)) else { return false }
            var ancestor: UIView? = self
            while let view = ancestor {
                if view.isHidden || view.alpha == 0 { return false }
                if let scroll = view as? UIScrollView, scroll.isTracking || scroll.isDragging || scroll.isDecelerating { return false }
                if view.clipsToBounds, !view.bounds.contains(convert(bounds, to: view)) { return false }
                ancestor = view.superview
            }
            return true
            #endif
        }

        private func play() {
            guard !used else { return }
            used = true
            guard visible, start({ [weak self] in self?.freeze() }) else { finish(); return }
            #if os(macOS)
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown,
                                                                .otherMouseDown, .scrollWheel, .gesture]) { [weak self] event in
                self?.end()
                return event
            }
            #else
            let input = Input { [weak self] in self?.end() }
            self.input = input
            window?.addGestureRecognizer(input)
            #endif
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in self?.end() }
            }
            artwork.bounds = CGRect(x: 0, y: 0, width: 32, height: 32)
            artwork.position = CGPoint(x: bounds.midX, y: bounds.midY)
            let scale = min(bounds.width, bounds.height) / 32
            artwork.setAffineTransform(CGAffineTransform(scaleX: scale, y: scale))
            #if os(macOS)
            artwork.isGeometryFlipped = true
            layer?.addSublayer(artwork)
            #else
            layer.addSublayer(artwork)
            #endif
            draw(artwork)
            CATransaction.commit()
        }

        private func end() {
            freeze()
            finish()
        }

        private func freeze() {
            removeInputWatch()
            // Stop immediately. SwiftUI removes the short-lived surface and reveals
            // the ordinary glyph together, so there's no empty frame at interruption.
            func settle(_ layer: CALayer) {
                layer.removeAllAnimations()
                layer.sublayers?.forEach(settle)
            }
            settle(artwork)
        }

        func removeInputWatch() {
            #if os(macOS)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            #else
            if let input { input.view?.removeGestureRecognizer(input) }
            input = nil
            #endif
        }

        #if os(iOS)
        private final class Input: UIGestureRecognizer {
            private let stop: () -> Void
            init(stop: @escaping () -> Void) {
                self.stop = stop
                super.init(target: nil, action: nil)
                cancelsTouchesInView = false
                delaysTouchesEnded = false
            }
            override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed; stop() }
            override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) { state = .failed; stop() }
        }
        #endif
    }
}

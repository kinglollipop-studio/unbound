import SwiftUI

/// Where the rows of a list are, asked only when one is tapped or its page closes.
/// Nothing is written while the list scrolls, so scrolling never updates a view.
@MainActor final class OCRowFrames {
    // Each frame keeps its view, because a moved row can appear again before its old view goes.
    private struct Row {
        let owner: UUID
        let frame: () -> CGRect
        let setMonitor: (((CGRect) -> Void)?) -> Void
    }
    private var rows: [String: Row] = [:]
    private var page: (() -> CGRect)?
    private var motionViewport: (owner: UUID, frame: () -> CGRect)?

    func rememberPage(_ frame: @escaping () -> CGRect) { page = frame }

    func forgetPage() {
        page = nil
        #if os(macOS)
        invalidateWatch()
        #endif
    }

    func rememberRow(_ id: String, owner: UUID, frame: @escaping () -> CGRect,
                     setMonitor: @escaping (((CGRect) -> Void)?) -> Void) {
        #if os(macOS)
        if let watched = watch?.rows[id], watched.owner != owner { invalidateWatch() }
        #endif
        rows[id] = Row(owner: owner, frame: frame, setMonitor: setMonitor)
    }

    func forgetRow(_ id: String, owner: UUID) {
        guard rows[id]?.owner == owner else { return }
        rows[id] = nil
        #if os(macOS)
        if watch?.rows[id]?.owner == owner { invalidateWatch() }
        #endif
    }

    /// Where the page starts from or goes back to: the row, or the trailing edge when the row isn't fully on screen.
    func place(of id: String) -> OCGrowTransition.Place {
        rows[id].flatMap { .init(row: $0.frame(), page: page?() ?? .zero) } ?? edge
    }

    var edge: OCGrowTransition.Place { .edge(of: page?().size ?? .zero) }

    func rememberMotionViewport(_ owner: UUID, frame: @escaping () -> CGRect) {
        motionViewport = (owner, frame)
    }

    func forgetMotionViewport(_ owner: UUID) {
        if motionViewport?.owner == owner { motionViewport = nil }
    }

    /// Consult existing row geometry only at a real reorder, never as the viewport scrolls.
    func canGlide(_ id: String) -> Bool {
        guard let row = rows[id]?.frame(), !row.isEmpty, let viewport = motionViewport?.frame() else { return false }
        return viewport.contains(row)
    }

    #if os(macOS)
    private struct Watch {
        let generation: UUID
        let rows: [String: Row]
        let cancel: () -> Void
    }
    private var watch: Watch?
    private var viewport: (owner: UUID?, frame: () -> CGRect)?

    func rememberViewport(owner: UUID? = nil, _ frame: @escaping () -> CGRect) {
        viewport = (owner, frame)
    }

    func forgetViewport(owner: UUID) {
        guard viewport?.owner == owner else { return }
        viewport = nil
        invalidateWatch()
    }

    func visibleFrame(of id: String) -> CGRect? {
        guard let row = rows[id]?.frame(), let panel = page?(), let visible = viewport?.frame(),
              !row.isEmpty, panel.contains(row), visible.contains(row) else { return nil }
        return row
    }

    /// Arms only the endpoints of the current stroke. Other rows keep their pull-only frames.
    func watchRows(_ pinned: [String: CGRect], cancel: @escaping () -> Void) -> Bool {
        stopWatchingRows()
        guard !pinned.isEmpty else { return false }
        var watched: [String: Row] = [:]
        for (id, frame) in pinned {
            guard let row = rows[id], visibleFrame(of: id) == frame else { return false }
            watched[id] = row
        }
        let generation = UUID()
        watch = Watch(generation: generation, rows: watched, cancel: cancel)
        for (id, row) in watched {
            guard let expected = pinned[id] else { continue }
            row.setMonitor { [weak self] frame in
                guard let self, watch?.generation == generation, frame != expected else { return }
                invalidateWatch()
            }
        }
        return true
    }

    func stopWatchingRows() {
        guard let watch else { return }
        self.watch = nil
        for row in watch.rows.values { row.setMonitor(nil) }
    }

    private func invalidateWatch() {
        let cancel = watch?.cancel
        stopWatchingRows()
        cancel?()
    }
    #endif
}

extension View {
    /// Marks a row that a page can grow from.
    func ocGrows(_ id: String, in frames: OCRowFrames) -> some View {
        background {
            OCFrameNote {
                frames.rememberRow(id, owner: $0, frame: $1, setMonitor: $2)
            } forget: {
                frames.forgetRow(id, owner: $0)
            }
        }
    }

    /// Marks the area the page covers when it is open.
    func ocGrowArea(_ frames: OCRowFrames) -> some View {
        background { OCFrameNote { _, frame, _ in frames.rememberPage(frame) } forget: { _ in frames.forgetPage() } }
    }

    func ocTaskMotionViewport(_ frames: OCRowFrames) -> some View {
        background {
            OCFrameNote { owner, frame, _ in frames.rememberMotionViewport(owner, frame: frame) }
                forget: { frames.forgetMotionViewport($0) }
        }
    }
}

extension OCArtifactItem {
    /// The same publication can be shown more than once in a conversation.
    var growSourceID: String {
        let reader = OCOpened.artifact(self).id
        guard let delivery else { return reader }
        return reader + "." + delivery.session + "." + delivery.message
    }
}

extension View {
    @ViewBuilder func ocArtifactGrowSource(_ id: String, visible: Bool = true) -> some View {
        #if os(iOS)
        modifier(OCArtifactGrowSource(id: id, visible: visible))
        #else
        self
        #endif
    }
}

#if os(iOS)
extension EnvironmentValues {
    @Entry var ocArtifactGrowFrames: OCRowFrames?
}

private struct OCArtifactGrowSource: ViewModifier {
    let id: String
    let visible: Bool
    @Environment(\.ocArtifactGrowFrames) private var frames

    func body(content: Content) -> some View {
        content.background {
            // Take a frame only at presentation, not on every scroll tick.
            if visible, let frames {
                Color.clear.ocGrows(id, in: frames).id(id)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
#endif

private struct OCFrameNote: View {
    let keep: (UUID, @escaping () -> CGRect, @escaping (((CGRect) -> Void)?) -> Void) -> Void
    let forget: (UUID) -> Void
    @State private var id = UUID()
    #if os(macOS)
    @State private var reportMovement: ((CGRect) -> Void)?
    #endif

    var body: some View {
        // The frame is read inside the closure only. Reading it here would follow every scroll.
        GeometryReader { proxy in
            Color.clear
                #if os(macOS)
                .background {
                    if let reportMovement {
                        Color.clear
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { reportMovement($0) }
                            .onAppear { reportMovement(proxy.frame(in: .global)) }
                    }
                }
                #endif
                .onAppear {
                    #if os(macOS)
                    let reporting = $reportMovement
                    keep(id, { proxy.frame(in: .global) }) { reporting.wrappedValue = $0 }
                    #else
                    keep(id, { proxy.frame(in: .global) }) { _ in }
                    #endif
                }
                .onDisappear { forget(id) }
        }
        .accessibilityHidden(true)
    }
}

/// Grows a page out of the row that was tapped, and shrinks it back.
/// Set `place` before the change that closes the page: a view leaves with the transition it last had.
struct OCGrowTransition: Transition {
    struct Place: Equatable {
        let scale: CGFloat
        let offset: CGSize
        /// How much of the page shows while it is as small as the row, before scaling.
        let height: CGFloat
        let page: CGSize
        var fades = true

        /// Slides in from the trailing edge at full size, as pages did before.
        static func edge(of page: CGSize) -> Self {
            .init(scale: 1, offset: .init(width: page.width, height: 0), height: page.height, page: page, fades: false)
        }

        static func stationary(in page: CGSize) -> Self {
            .init(scale: 1, offset: .zero, height: page.height, page: page, fades: false)
        }
    }

    let place: Place
    var radius: CGFloat = 20
    var extendsSlideIntoSafeArea = false

    // One path for every case. A branch here would build the open page again whenever `place` changes.
    func body(content: Content, phase: TransitionPhase) -> some View {
        let open = phase.isIdentity
        content
            .clipShape(Window(height: open ? place.page.height : place.height,
                              radius: open || !place.fades ? 0 : radius / place.scale,
                              whole: open || (extendsSlideIntoSafeArea && !place.fades)))
            .scaleEffect(open ? 1 : place.scale, anchor: .topLeading)
            .offset(open ? .zero : place.offset)
            .opacity(open || !place.fades ? 1 : 0)
    }

    private struct Window: Shape {
        var height: CGFloat
        var radius: CGFloat
        /// Fully open, the page may reach past its own edges into the safe areas.
        let whole: Bool

        var animatableData: AnimatablePair<CGFloat, CGFloat> {
            get { .init(height, radius) }
            set { (height, radius) = (newValue.first, newValue.second) }
        }

        func path(in rect: CGRect) -> Path {
            if whole, radius < 0.5 { return Path(rect.insetBy(dx: -200, dy: -200)) }
            return Path(roundedRect: .init(x: rect.minX, y: rect.minY, width: rect.width, height: min(rect.height, height)),
                        cornerRadius: radius, style: .continuous)
        }
    }
}

extension OCGrowTransition.Place {
    /// Nil when the row isn't fully inside the page's area.
    init?(row: CGRect, page: CGRect) {
        guard !page.isEmpty, !row.isEmpty, page.contains(row) else { return nil }
        let scale = row.width / page.width
        self.init(scale: scale, offset: .init(width: row.minX - page.minX, height: row.minY - page.minY),
                  height: min(page.height, row.height / scale), page: page.size)
    }
}

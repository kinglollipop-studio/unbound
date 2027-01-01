import SwiftUI
#if os(macOS)
import AppKit
#endif

extension EnvironmentValues {
    /// Nothing of the window can be seen, so nothing in it needs to move. Always false on iPhone and iPad.
    @Entry var ocWindowCovered = false
}

/// A Mac window behind others can still count as active, so ask macOS whether any of it shows.
struct OCNoticesCoveredWindow: ViewModifier {
    #if os(macOS)
    @State private var covered = false

    func body(content: Content) -> some View {
        content
            .environment(\.ocWindowCovered, covered)
            .background { OCCoveredWindowReader { covered = $0 }.accessibilityHidden(true) }
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}

#if os(macOS)
private struct OCCoveredWindowReader: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> OCCoveredWindowView {
        let view = OCCoveredWindowView()
        view.changed = changed
        return view
    }

    func updateNSView(_ view: OCCoveredWindowView, context: Context) { view.changed = changed }
}

private final class OCCoveredWindowView: NSView {
    var changed: ((Bool) -> Void)?
    private var last = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(look),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @objc private func look() {
        guard let window else { return }
        let covered = !window.occlusionState.contains(.visible)
        guard covered != last else { return }
        last = covered
        changed?(covered)
    }
}
#endif

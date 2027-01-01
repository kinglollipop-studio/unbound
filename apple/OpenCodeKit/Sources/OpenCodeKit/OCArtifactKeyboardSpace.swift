import SwiftUI

enum OCArtifactKeyboardGeometry {
    static func coversSafeContent(_ guide: CGRect, in window: CGRect, bottomInset: CGFloat) -> Bool {
        guide.width > 0 && guide.minY < window.maxY - bottomInset - 1
    }
}

#if os(iOS)
import UIKit

/// A tablet NavigationStack can retain the old pairing keyboard inset even
/// after rotation. Use the current window's docked keyboard, including when a
/// text field inside WebKit (not a SwiftUI field) owns it.
struct OCArtifactKeyboardSpace: ViewModifier {
    @State private var keyboardCoversContent = false

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            content
                .ignoresSafeArea(keyboardCoversContent ? [] : .keyboard, edges: .bottom)
                .background(alignment: .topLeading) {
                    KeyboardProbe { keyboardCoversContent = $0 }
                        .frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

private struct KeyboardProbe: UIViewRepresentable {
    let changed: (Bool) -> Void

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.changed = changed }

    final class Probe: UIView {
        var changed: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []
        private var reported: Bool?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            removeObservers()
            reported = nil
            guard window != nil else { return }
            let names: [Notification.Name] = [
                UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
                UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
                UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification
            ]
            observers = names.map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
                    self?.report(screenFrame: frame)
                }
            }
            report(screenFrame: nil)
        }

        deinit {
            removeObservers()
        }

        private func removeObservers() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }

        private func report(screenFrame: CGRect?) {
            Task { @MainActor [weak self] in
                guard let self, let window else { return }
                let frame: CGRect
                if let screenFrame {
                    let converted = window.screen.coordinateSpace.convert(screenFrame, to: window)
                    let docked = converted.width > 0
                        && converted.maxY >= window.bounds.maxY - window.safeAreaInsets.bottom - 1
                    frame = docked ? converted : window.keyboardLayoutGuide.layoutFrame
                } else {
                    frame = window.keyboardLayoutGuide.layoutFrame
                }
                let covers = OCArtifactKeyboardGeometry.coversSafeContent(frame, in: window.bounds,
                    bottomInset: window.safeAreaInsets.bottom)
                guard covers != reported else { return }
                reported = covers
                changed?(covers)
            }
        }
    }
}
#endif

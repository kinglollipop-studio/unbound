#if os(iOS)
import SwiftUI
import UIKit

extension View {
    /// Keeps the navigation stack's own back gesture working while its bar is hidden.
    func ocSystemBackGesture() -> some View {
        background(alignment: .topLeading) {
            OCNavigationPopGesture()
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// UIKit stops its interactive pop gesture when the navigation bar is hidden.
/// Handing the gesture back to the navigation controller's own recognizer restores
/// the system transition and keeps scroll views in charge of their own pans.
private struct OCNavigationPopGesture: UIViewControllerRepresentable {
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        weak var navigation: UINavigationController?
        var previous: (any UIGestureRecognizerDelegate)?
        weak var installed: UIGestureRecognizer?

        func attach(to controller: UIViewController) {
            guard let navigation = controller.navigationController,
                  let gesture = navigation.interactivePopGestureRecognizer else { return }
            self.navigation = navigation
            if gesture.delegate !== self {
                previous = gesture.delegate
                installed = gesture
                gesture.delegate = self
            }
            gesture.isEnabled = true
        }

        func restore() {
            guard let installed, installed.delegate === self else { return }
            installed.delegate = previous
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let navigation else { return false }
            return navigation.viewControllers.count > 1 && navigation.transitionCoordinator == nil
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            !(other is UIScreenEdgePanGestureRecognizer)
        }
    }

    final class Holder: UIViewController {
        var moved: ((UIViewController) -> Void)?
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            moved?(self)
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            moved?(self)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> Holder {
        let holder = Holder()
        holder.view.backgroundColor = .clear
        holder.view.isUserInteractionEnabled = false
        holder.moved = { [weak coordinator = context.coordinator] in coordinator?.attach(to: $0) }
        return holder
    }

    func updateUIViewController(_ holder: Holder, context: Context) {
        context.coordinator.attach(to: holder)
    }

    static func dismantleUIViewController(_ holder: Holder, coordinator: Coordinator) {
        coordinator.restore()
    }
}
#endif

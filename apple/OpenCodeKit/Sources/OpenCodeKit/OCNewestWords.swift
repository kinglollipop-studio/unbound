import SwiftUI
#if os(iOS)
import UIKit
#endif

extension View {
    /// Keeps the newest dictated words of a text field in view.
    /// A field without the keyboard otherwise stays at its first lines once it is full.
    @ViewBuilder func ocShowsNewestWords(of dictation: OCDictation?) -> some View {
        #if os(iOS)
        background(OCNewestWords(arrivals: dictation?.arrivals ?? 0).accessibilityHidden(true))
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct OCNewestWords: UIViewRepresentable {
    let arrivals: Int

    func makeUIView(context: Context) -> Follower {
        let follower = Follower()
        follower.isUserInteractionEnabled = false
        return follower
    }

    func updateUIView(_ follower: Follower, context: Context) { follower.arrivals = arrivals }

    final class Follower: UIView {
        private var shownEnd: CGFloat = 0
        var arrivals = 0 {
            didSet {
                guard arrivals != oldValue else { return }
                // A new dictation starts at the end, wherever the last one was left.
                if arrivals < oldValue { shownEnd = 0 }
                // The field gets its new text and height in the same update as this view.
                Task { [weak self] in self?.showEnd() }
            }
        }

        private func showEnd() {
            guard arrivals > 0, let field = ocTextViewInFront(), !field.isTracking, !field.isDecelerating else { return }
            field.layoutIfNeeded()
            let end = max(0, field.contentSize.height - field.bounds.height)
            // Someone who scrolled up to read stays there until they are back at the end.
            guard field.contentOffset.y >= min(shownEnd, end) - 10 else { return }
            field.contentOffset.y = end
            shownEnd = end
        }
    }
}
#endif
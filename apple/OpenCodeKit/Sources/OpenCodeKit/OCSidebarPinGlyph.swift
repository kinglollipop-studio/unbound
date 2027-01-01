import SwiftUI

/// A pinned row already changes position when the server confirms the write.
/// Keep the extra visual change inside that one row, and only on its own tap.
struct OCSidebarPinArrival<Content: View>: View {
    @State private var landing = 0
    @ViewBuilder let content: (Int, @escaping () -> Void) -> Content

    var body: some View { content(landing) { landing &+= 1 } }
}

struct OCSidebarPinGlyph: View {
    let pinned: Bool
    let landing: Int?
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let approach = UnitPoint(x: 0.30, y: 0.77)

    private var glyph: some View {
        Image(systemName: "pin").font(.caption).rotationEffect(.degrees(38)).foregroundStyle(palette.faint)
    }

    var body: some View {
        Group {
            if let landing, !reduceMotion {
                // Keep the glyph in place (at zero size until pinned) so the
                // save receipt can animate it even when it also inserts the pin.
                glyph.keyframeAnimator(initialValue: Pose(), trigger: landing) { content, pose in
                    content.scaleEffect(pose.scale, anchor: approach)
                        .rotationEffect(.degrees(pose.angle), anchor: approach)
                        .offset(x: pose.x, y: pose.y).opacity(pose.opacity)
                } keyframes: { _ in
                    KeyframeTrack(\.x) {
                        MoveKeyframe(2.7)
                        CubicKeyframe(0, duration: 0.23)
                    }
                    KeyframeTrack(\.y) {
                        MoveKeyframe(-11.7)
                        CubicKeyframe(1, duration: 0.23)
                        CubicKeyframe(0, duration: 0.14)
                    }
                    KeyframeTrack(\.angle) {
                        MoveKeyframe(-24)
                        CubicKeyframe(6, duration: 0.23)
                        CubicKeyframe(0, duration: 0.14)
                    }
                    KeyframeTrack(\.scale) {
                        MoveKeyframe(1.25)
                        CubicKeyframe(0.98, duration: 0.23)
                        CubicKeyframe(1, duration: 0.14)
                    }
                    KeyframeTrack(\.opacity) {
                        MoveKeyframe(0)
                        LinearKeyframe(1, duration: 0.13)
                    }
                }
            } else {
                glyph
            }
        }
        .frame(width: pinned ? nil : 0, height: pinned ? nil : 0)
        .opacity(pinned ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct Pose {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var angle = 0.0
        var scale: CGFloat = 1
        var opacity = 1.0
    }
}

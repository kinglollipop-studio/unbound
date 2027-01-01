import SwiftUI

/// Unbound's own watercolors for places with little else in them. Each has a day and a night
/// version on a clear background, and never sits behind text. `scripts/paint_scenes.py` paints them.
enum OCPaintedScene: String, CaseIterable {
    case morning, quiet, start, offline

    var image: Image { Image("scene-" + rawValue, bundle: .module) }
}

/// The wide scene across the top of the daily brief.
struct OCPaintedBanner: View {
    let scene: OCPaintedScene
    var height: CGFloat = 150
    /// A card wider than the picture grows instead of cutting off the sky.
    var whole = false

    var body: some View {
        // The overlay takes the width it is given, so the picture can't widen the card.
        room
            .overlay(alignment: .bottom) { scene.image.resizable().scaledToFill() }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var room: some View {
        if whole {
            Color.clear.aspectRatio(39 / 14, contentMode: .fit).frame(maxWidth: .infinity, minHeight: height)
        } else {
            Color.clear.frame(maxWidth: .infinity).frame(height: height)
        }
    }
}

/// An empty place: a small scene that fades into the page, with the words under it.
struct OCPaintedEmpty: View {
    let scene: OCPaintedScene
    let title: String
    let detail: String
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        VStack(spacing: 6) {
            scene.image.resizable().scaledToFit()
                .frame(maxWidth: size.isAccessibilitySize ? 200 : 300)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(verbatim: title)
                    .font(.system(.title3, design: .serif, weight: .semibold))
                    .foregroundStyle(palette.ink)
                Text(verbatim: detail)
                    .font(.subheadline)
                    .foregroundStyle(palette.muted)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }
}

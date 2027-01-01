import SwiftUI

/// The room on the right of the conversation, where an artifact or a task opens. Without that room it takes the whole window.
enum OCSidePane {
    /// The least width of the pane, and of what stays on its left.
    static let least: CGFloat = 340

    /// `sideStatus` is an open iPhone Duo, whose status column is outside `width`.
    static func isWide(_ width: CGFloat, sideStatus: Bool, largeText: Bool) -> Bool {
        width >= (largeText ? 930 : sideStatus ? 700 : 740)
    }

    /// A phone held sideways is wide, but too low for two columns.
    static func hasRoom(_ width: CGFloat, sideStatus: Bool, isLow: Bool, largeText: Bool) -> Bool {
        isWide(width, sideStatus: sideStatus, largeText: largeText) && (sideStatus || !isLow)
    }

    static func usual(in window: CGFloat) -> CGFloat { min(760, max(420, (window * 0.42).rounded())) }

    /// The width the owner dragged the pane to, as far as this window allows. Zero means they never did.
    static func width(_ chosen: Double, in window: CGFloat) -> CGFloat {
        fitted(chosen > 0 ? CGFloat(chosen) : usual(in: window), in: window)
    }

    /// The default reader proportions exclude the unfolded phone's system rail.
    static func readerWidth(_ chosen: Double, in window: CGFloat, sideStatus: Bool, tablet: Bool) -> CGFloat {
        if chosen > 0 { return width(chosen, in: window) }
        if sideStatus { return fitted((window * 0.468).rounded(), in: window) }
        if tablet { return fitted((window * 0.57).rounded(), in: window) }
        return width(0, in: window)
    }

    private static func fitted(_ preferred: CGFloat, in window: CGFloat) -> CGFloat {
        max(least, min(preferred, window - least))
    }
}

/// Gives an open artifact its width. One view for every width, so its page keeps its place and what was typed in it.
struct OCArtifactPanel: ViewModifier {
    let width: CGFloat
    let window: CGFloat
    /// It has the whole window, by choice or because there is no room beside it.
    let fills: Bool
    @Binding var chosen: Double
    @Environment(\.duetPalette) private var palette
    /// The conversation takes its new width once the finger lets go.
    @GestureState private var dragged: CGFloat?

    #if os(macOS)
    private static let grip: CGFloat = 10
    #else
    private static let grip: CGFloat = 24
    #endif

    func body(content: Content) -> some View {
        content
            .frame(width: fills ? window : dragged ?? width)
            .background(palette.background.ignoresSafeArea())
            .overlay(alignment: .leading) {
                if !fills {
                    Rectangle().fill(palette.border.opacity(0.8)).frame(width: 0.65).ignoresSafeArea()
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay(alignment: .leading) { if !fills { resizeGrip } }
    }

    private func moved(_ drag: DragGesture.Value) -> CGFloat {
        OCSidePane.width(Double(width - drag.translation.width), in: window)
    }

    private var resizeGrip: some View {
        // The seam can be shared with Watch, but a full-height target on
        // the artifact side covers toolbar actions and leading page content.
        Capsule().fill(dragged == nil ? palette.border : palette.muted)
        .frame(width: 5, height: 40)
        .frame(width: Self.grip, height: 56)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($dragged) { drag, width, _ in width = moved(drag) }
            .onEnded { chosen = Double(moved($0)) })
        #if os(macOS)
        .pointerStyle(.columnResize)
        #endif
        .accessibilityElement()
        .accessibilityLabel("Artifact width")
        .accessibilityValue(Text(Double(width / window), format: .percent.precision(.fractionLength(0))))
        .accessibilityAdjustableAction { direction in
            let step: CGFloat = direction == .increment ? 40 : -40
            chosen = Double(OCSidePane.width(Double(width + step), in: window))
        }
        .accessibilityIdentifier("artifact.divider")
    }
}

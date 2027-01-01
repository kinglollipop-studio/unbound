import SwiftUI

/// A docked Watch moves in its own lane. Crossing the chat changes edges;
/// a short inward pull on a manually tucked tab restores the picture.
struct OCWatchDockTab: View {
    let room: CGSize
    let edge: OCWatchEdge
    let heightFraction: Double
    let name: String
    let count: Int
    let waiting: Bool
    let restore: () -> Void
    let move: (OCWatchEdge, Double) -> Void
    var length: CGFloat = OCWatchDockGeometry.tabHeight
    var canPullOut = false
    var queued = false
    var queuedForDecision = false

    @Environment(\.duetPalette) private var palette
    @GestureState private var draggedY: CGFloat = 0

    private var geometry: OCWatchDockGeometry { OCWatchDockGeometry(room: room, length: length) }
    private var origin: CGFloat { geometry.travel * heightFraction }

    var body: some View {
        Button(action: restore) {
            VStack(spacing: 5) {
                if count > 1, length >= 64 { Text("\(count)").font(.subheadline.weight(.semibold)).monospacedDigit() }
                Image(systemName: queued ? "clock" : edge.right ? "chevron.left" : "chevron.right")
                    .font(.subheadline.weight(.semibold))
                if waiting, length >= 76 { OCWatchAttentionMark() }
            }
            .foregroundStyle(palette.ink)
            .frame(width: OCWatchMotionGeometry.strip, height: length)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border, lineWidth: 1) }
            .overlay(alignment: .topTrailing) {
                if waiting, length < 76 { OCWatchAttentionMark().padding(4).accessibilityHidden(true) }
            }
            .frame(width: OCWatchMotionGeometry.target, alignment: edge.right ? .trailing : .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(Press())
        .accessibilityLabel("Show window, \(name)")
        .accessibilityValue("At the \(edge.right ? "right" : "left") edge, \(Int(heightFraction * 100)) percent down"
                            + (count > 1 ? ", \(count) screens open" : "")
                            + (waiting ? ", a conversation needs you" : "")
                            + queueDescription)
        .accessibilityHint("Adjust to move the tucked window")
        .accessibilityIdentifier("watch.show")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: place(edge, at: origin - 44)
            case .decrement: place(edge, at: origin + 44)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Move to the other edge") {
            place(edge.right ? .left : .right, at: origin)
        }
        .highPriorityGesture(
            DragGesture(minimumDistance: OCWatchMotionGeometry.dragThreshold, coordinateSpace: .global)
                .updating($draggedY) { stroke, y, _ in y = stroke.translation.height }
                .onEnded { stroke in
                    let landing = geometry.place(from: edge, heightFraction: heightFraction, by: stroke.translation)
                    let inward = -stroke.translation.width * edge.rawValue
                    if canPullOut, landing.edge == edge, inward >= 28,
                       inward <= min(100, room.width / 3), abs(stroke.translation.height) <= 12 {
                        restore()
                    } else {
                        move(landing.edge, landing.height)
                    }
                }
        )
        .offset(y: geometry.inset + geometry.bounded(origin + draggedY))
        .frame(width: OCWatchMotionGeometry.target, height: room.height, alignment: .top)
    }

    private var queueDescription: String {
        guard queued else { return "" }
        return queuedForDecision ? ", opens after you answer" : ", opens when there’s room"
    }

    private func place(_ edge: OCWatchEdge, at y: CGFloat) {
        let travel = geometry.travel
        move(edge, travel > 0 ? Double(geometry.bounded(y) / travel) : heightFraction)
    }

    private struct Press: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.72 : 1)
        }
    }
}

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
    var faceOpacity = 1.0
    var pullChanged: (OCWatchEdgePull?) -> Void = { _ in }
    var pullReleased: (OCWatchEdgePull, Bool) -> Void = { _, _ in }

    @GestureState private var draggedY: CGFloat = 0
    @GestureState private var dragging = false
    @State private var stroke: OCWatchStroke?

    private var geometry: OCWatchDockGeometry { OCWatchDockGeometry(room: room, length: length) }
    private var origin: CGFloat { geometry.travel * heightFraction }

    var body: some View {
        Button(action: restore) {
            OCWatchDockFace(edge: edge, count: count, waiting: waiting, queued: queued)
                .opacity(faceOpacity)
                .frame(width: OCWatchMotionGeometry.strip, height: length)
                .frame(width: OCWatchMotionGeometry.target, height: length, alignment: edge.right ? .trailing : .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(Press())
        .accessibilityLabel("Show window, \(name)")
        .accessibilityValue("At the \(edge.right ? "right" : "left") edge, \(Int(heightFraction * 100)) percent down"
                            + (count > 1 ? ", \(count) screens open" : "")
                            + (waiting ? ", a conversation needs you" : "")
                            + queueDescription)
        .accessibilityHint("Adjust to move the tucked window")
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
        .accessibilityIdentifier("watch.show")
        .highPriorityGesture(
            DragGesture(minimumDistance: OCWatchMotionGeometry.dragThreshold, coordinateSpace: .global)
                .updating($draggedY) { stroke, y, _ in y = stroke.translation.height }
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { gesture in
                    let pull = sample(gesture)
                    pullChanged(canPullOut && geometry.pull(from: edge, by: pull.translation) != nil ? pull : nil)
                }
                .onEnded { gesture in
                    let pull = sample(gesture)
                    stroke = nil
                    let restores = canPullOut && geometry.restorePull(from: edge, by: pull.translation)
                    pullReleased(pull, restores)
                    if restores {
                        restore()
                    } else {
                        let landing = geometry.place(from: edge, heightFraction: heightFraction, by: pull.translation)
                        move(landing.edge, landing.height)
                    }
                }
        )
        .onChange(of: dragging) { _, active in
            if !active, stroke != nil {
                stroke = nil
                pullChanged(nil)
            }
        }
        .offset(y: geometry.inset + geometry.bounded(origin + draggedY))
        .frame(width: OCWatchMotionGeometry.target, height: room.height, alignment: .top)
    }

    private func sample(_ gesture: DragGesture.Value) -> OCWatchEdgePull {
        let time = gesture.time.timeIntervalSinceReferenceDate
        let start = OCWatchStroke.Sample(point: gesture.startLocation, time: time)
        var current = stroke ?? OCWatchStroke(origin: .zero, start: start)
        current.append(.init(point: gesture.location, time: time), from: gesture.startLocation)
        stroke = current
        return OCWatchEdgePull(translation: gesture.translation, velocity: current.velocity)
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

/// The same silhouette and symbol finish both the moving picture and the resting tab.
struct OCWatchDockFace: View {
    let edge: OCWatchEdge
    var count = 0
    var waiting = false
    var queued = false
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let inner = OCWatchMotionGeometry.tabCorner
        let shape = UnevenRoundedRectangle(topLeadingRadius: edge.right ? inner : 0,
                                           bottomLeadingRadius: edge.right ? inner : 0,
                                           bottomTrailingRadius: edge.right ? 0 : inner,
                                           topTrailingRadius: edge.right ? 0 : inner, style: .continuous)
        ZStack {
            Image(systemName: queued ? "clock" : edge.right ? "chevron.left" : "chevron.right")
                .font(.system(size: 14, weight: .heavy))
                .scaleEffect(x: 1, y: queued ? 1 : 1.22)
            if count > 1 {
                Text("\(count)").font(.caption2.weight(.semibold)).monospacedDigit()
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 5)
            }
            if waiting {
                OCWatchAttentionMark().scaleEffect(0.7)
                    .frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 4)
            }
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Give the glass a visible silhouette even over a flat, matching
        // backdrop. No stroke is needed at either the inner or outer edge.
        .background(.primary.opacity(contrast == .increased ? 0.42 : 0.20), in: shape)
        .glassEffect(.regular, in: shape)
        .clipShape(shape)
    }
}

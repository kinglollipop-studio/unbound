import SwiftUI

/// Decides when finished work gets its one small moment: only for work that ended while it was
/// on screen, and never while the checklist still has an open step.
struct OCFinishMoment: Equatable {
    private var wasWorking = false
    /// Goes up once for each finish. Use it as the trigger of the tap and the animation.
    private(set) var count = 0

    /// `live` is false while the state on screen is only the last known one. Whatever ends then ended unseen.
    /// `running` is what the server says of the task itself. A task that has ended also shows as
    /// working while its last steps load, and that alone must not count.
    mutating func see(_ status: OCTaskStatus, running: Bool, openSteps: Bool, live: Bool) {
        guard live else { wasWorking = false; return }
        switch status {
        case .working: if running { wasWorking = true }
        case .done:
            // The last step can be ticked a moment after the task ends, so keep waiting for it.
            guard wasWorking, !openSteps else { return }
            wasWorking = false
            count += 1
        default: wasWorking = false
        }
    }
}

/// A check in a filled circle. It draws itself once each time `moment` goes up.
/// For work that had already ended, and with Reduce Motion, it is simply there.
struct OCDrawnCheck: View {
    let moment: Int
    var size: CGFloat = 20
    let tint: Color
    @State private var drawn = true
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().fill(tint)
                .scaleEffect(drawn ? 1 : 0.6).opacity(drawn ? 1 : 0)
                .animation(drawn ? .smooth(duration: 0.25) : nil, value: drawn)
            Tick().trim(from: 0, to: drawn ? 1 : 0)
                .stroke(palette.surface, style: .init(lineWidth: size * 0.11, lineCap: .round, lineJoin: .round))
                .animation(drawn ? .easeOut(duration: 0.3).delay(0.15) : nil, value: drawn)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onChange(of: moment, initial: true) { _, moment in
            guard moment > 0, !reduceMotion else { return }
            drawn = false
            Task { drawn = true }
        }
    }

    private struct Tick: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: .init(x: rect.minX + rect.width * 0.29, y: rect.minY + rect.height * 0.52))
                path.addLine(to: .init(x: rect.minX + rect.width * 0.44, y: rect.minY + rect.height * 0.67))
                path.addLine(to: .init(x: rect.minX + rect.width * 0.72, y: rect.minY + rect.height * 0.36))
            }
        }
    }
}

extension View {
    /// Lifts the result a little and lets it settle, once each time `moment` goes up.
    func ocSettles(_ moment: Int) -> some View { modifier(OCSettle(moment: moment)) }
}

private struct OCSettle: ViewModifier {
    let moment: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.phaseAnimator([false, true], trigger: moment) { view, lifted in
            view.offset(y: lifted && !reduceMotion ? -6 : 0)
        } animation: { lifted in
            lifted ? .easeOut(duration: 0.18) : .spring(duration: 0.45, bounce: 0.25)
        }
    }
}

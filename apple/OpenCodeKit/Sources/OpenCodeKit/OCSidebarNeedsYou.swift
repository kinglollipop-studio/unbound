import SwiftUI

struct OCSidebarAttention {
    let count: Int
    let unread: Bool

    var showsDiamond: Bool { count > 0 }

    func accessibilityValue(working: Bool) -> String {
        var states: [String] = []
        if showsDiamond { states.append(OCNeed.count(count)) }
        if unread { states.append(String(localized: "Unread work")) }
        if states.isEmpty, working { states.append(String(localized: "Working")) }
        return states.joined(separator: ", ")
    }
}

struct OCSidebarAttentionPulse {
    private var seen: Set<String>?

    mutating func arrive(_ requests: Set<String>, visible: Bool, reduceMotion: Bool) -> Bool {
        defer { seen = (seen ?? []).union(requests) }
        guard let seen, visible, !reduceMotion else { return false }
        return !requests.isSubset(of: seen)
    }
}

/// The row announces the count. The diamond is not a separate VoiceOver stop.
struct OCSidebarNeedsYou: View {
    let shown: Bool
    let arrivals: Set<String>
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase
    @State private var pulse = OCSidebarAttentionPulse()
    @State private var arrival = 0

    private var gold: Color { scheme == .dark ? Self.rgb(255, 196, 86) : Self.rgb(255, 182, 43) }
    private var rim: Color { scheme == .dark ? Self.rgb(255, 209, 120) : Self.rgb(164, 98, 0) }
    private var ink: Color { Self.rgb(50, 30, 0) }

    private static func rgb(_ red: Double, _ green: Double, _ blue: Double) -> Color {
        Color(red: red / 255, green: green / 255, blue: blue / 255)
    }

    var body: some View {
        Color.clear
            .frame(width: shown ? 20 : 0, height: shown ? 20 : 0)
            .overlay {
                OCSidebarDiamond().fill(gold)
                    .overlay { OCSidebarDiamond().strokeBorder(rim, lineWidth: 0.85) }
                    .overlay {
                        VStack(spacing: 2.2) {
                            Capsule().frame(width: 2.3, height: 6.4)
                            Circle().frame(width: 2.54, height: 2.54)
                        }
                        .foregroundStyle(ink)
                    }
                    .background {
                        if !reduceMotion {
                            OCSidebarDiamond().strokeBorder(gold, lineWidth: 3)
                                .keyframeAnimator(initialValue: Halo(), trigger: arrival) { content, halo in
                                    content.scaleEffect(halo.scale).opacity(halo.opacity)
                                } keyframes: { _ in
                                    KeyframeTrack(\.scale) {
                                        LinearKeyframe(1.15, duration: 0.21)
                                        LinearKeyframe(1.8, duration: 0.74)
                                    }
                                    KeyframeTrack(\.opacity) {
                                        LinearKeyframe(0.65, duration: 0.21)
                                        LinearKeyframe(0, duration: 0.74)
                                    }
                                }
                        }
                    }
                    .frame(width: 20, height: 20)
                    .opacity(shown ? 1 : 0)
            }
            .layoutPriority(1)
            .allowsHitTesting(false).accessibilityHidden(true)
            .onChange(of: arrivals, initial: true) { _, requests in
                if pulse.arrive(requests, visible: shown && phase == .active, reduceMotion: reduceMotion) { arrival &+= 1 }
            }
    }

    private struct Halo {
        var scale: CGFloat = 1
        var opacity = 0.0
    }
}

private struct OCSidebarDiamond: InsettableShape {
    var insetAmount: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let box = rect.insetBy(dx: insetAmount, dy: insetAmount)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: box.minX + box.width * x / 20, y: box.minY + box.height * y / 20)
        }
        return Path { path in
            path.move(to: point(8.25, 1.45))
            path.addQuadCurve(to: point(11.75, 1.45), control: point(10, -0.3))
            path.addLine(to: point(18.55, 8.25))
            path.addQuadCurve(to: point(18.55, 11.75), control: point(20.3, 10))
            path.addLine(to: point(11.75, 18.55))
            path.addQuadCurve(to: point(8.25, 18.55), control: point(10, 20.3))
            path.addLine(to: point(1.45, 11.75))
            path.addQuadCurve(to: point(1.45, 8.25), control: point(-0.3, 10))
            path.closeSubpath()
        }
    }

    func inset(by amount: CGFloat) -> Self { Self(insetAmount: insetAmount + amount) }
}

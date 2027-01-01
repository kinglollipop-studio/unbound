import SwiftUI

/// Read the controls of the active conversation without contributing to its
/// layout, including when a task and the original chat are both mounted.
struct OCWatchChatBounds: PreferenceKey {
    enum Part: Hashable {
        case chat, header, working, composer, latest, pendingDecision, decisionCard
    }

    typealias Parts = [Part: [Anchor<CGRect>]]
    static var defaultValue: [String: Parts] { [:] }

    static func reduce(value: inout [String: Parts], nextValue: () -> [String: Parts]) {
        for (chat, parts) in nextValue() {
            for (part, bounds) in parts {
                value[chat, default: [:]][part, default: []].append(contentsOf: bounds)
            }
        }
    }
}

extension View {
    func ocWatchBounds(_ part: OCWatchChatBounds.Part, in chat: String, when visible: Bool = true,
                       decisionPending: Bool = false) -> some View {
        background {
            if visible {
                Color.clear.anchorPreference(key: OCWatchChatBounds.self, value: .bounds) {
                    [chat: decisionPending ? [part: [$0], .pendingDecision: [$0]] : [part: [$0]]]
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

struct OCWatchOverlayRoom {
    let messageArea: CGRect
    let pictureArea: CGRect
    let hasDecision: Bool
    let cards: [CGRect]

    init(in viewport: CGRect, parts: OCWatchChatBounds.Parts, geometry: GeometryProxy) {
        func frames(_ part: OCWatchChatBounds.Part) -> [CGRect] {
            (parts[part] ?? []).map { geometry[$0] }
        }
        let intersection = (frames(.chat).first ?? viewport).intersection(viewport)
        let area = intersection.isNull ? CGRect.zero : intersection
        let y = min(area.maxY, (frames(.header) + frames(.working)).map(\.maxY).max() ?? (area.minY + 56))
        let bottom = max(y, min(area.maxY, frames(.composer).map(\.minY).min() ?? (area.maxY - 44)))
        messageArea = CGRect(x: area.minX, y: y, width: area.width, height: bottom - y)
        // Leave a readable final line, and take the down arrow's actual hit area
        // out of the picture's range whenever the transcript shows it.
        let decisions = frames(.decisionCard)
        let requestTop = decisions.filter { $0.maxY > y && $0.minY < bottom }.map(\.minY).min() ?? bottom
        let pictureBottom = min(bottom - 28, frames(.latest).map(\.minY).min() ?? bottom, requestTop)
        pictureArea = CGRect(x: area.minX, y: y, width: area.width, height: max(0, pictureBottom - y))
        hasDecision = parts[.pendingDecision] != nil
        cards = decisions + frames(.latest)
    }

    func fits(_ picture: CGSize) -> Bool {
        pictureArea.width >= picture.width + 2 * OCWatchSpot.margin
            && pictureArea.height >= picture.height + 2 * OCWatchSpot.margin
    }

    /// A tab may use a shorter segment of the edge, but not a question's
    /// buttons, composer, or down arrow. Keep its target at least 44 points.
    func tabLane(on edge: OCWatchEdge) -> CGRect? {
        let target = OCWatchMotionGeometry.target
        guard messageArea.width >= target, messageArea.height >= target else { return nil }
        let x = edge.right ? messageArea.maxX - target : messageArea.minX
        let strip = CGRect(x: x, y: messageArea.minY, width: target, height: messageArea.height)
        var gaps = [strip]
        for card in cards where strip.intersects(card) {
            gaps = gaps.flatMap { gap in
                guard gap.intersects(card) else { return [gap] }
                return [
                    CGRect(x: x, y: gap.minY, width: target, height: max(0, card.minY - gap.minY)),
                    CGRect(x: x, y: max(gap.minY, card.maxY), width: target, height: max(0, gap.maxY - card.maxY)),
                ].filter { $0.height >= target }
            }
        }
        return gaps.max { $0.height < $1.height }
    }
}

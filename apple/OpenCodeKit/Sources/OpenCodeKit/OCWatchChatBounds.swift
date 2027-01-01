import SwiftUI

/// Read the controls of the active conversation without contributing to its
/// layout, including when a task and the original chat are both mounted.
struct OCWatchChatBounds: PreferenceKey {
    enum Part: Hashable {
        case chat, header, working, composer, latest, pendingDecision, decisionCard, notificationOffer
        /// The actual buttons of a dock, in the chat or in a side status column.
        case rail, dock
        /// A camera or other hardware occlusion the tab must stay clear of.
        case occlusion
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
    typealias Part = OCWatchChatBounds.Part
    let messageArea: CGRect
    let pictureArea: CGRect
    let hasDecision: Bool
    let cards: [CGRect]
    /// The chat edge next to a pane, or the physical edge on a free side.
    let tabBounds: CGRect
    private let blockers: [CGRect]

    init(in viewport: CGRect, parts: OCWatchChatBounds.Parts, geometry: GeometryProxy,
         edgeInsets: EdgeInsets = .init(), chatDockEdges: HorizontalEdge.Set = []) {
        var frames: [Part: [CGRect]] = [:]
        for (part, anchors) in parts {
            frames[part] = anchors.map { geometry[$0] }
        }
        self.init(in: viewport, frames: frames, edgeInsets: edgeInsets, chatDockEdges: chatDockEdges)
    }

    /// Resolves the same geometry from already measured frames, for tests and
    /// for callers that have no GeometryProxy.
    init(in viewport: CGRect, frames: [Part: [CGRect]], edgeInsets: EdgeInsets = .init(),
         chatDockEdges: HorizontalEdge.Set = []) {
        func boxes(_ part: Part) -> [CGRect] { frames[part] ?? [] }
        let intersection = (boxes(.chat).first ?? viewport).intersection(viewport)
        let area = intersection.isNull ? CGRect.zero : intersection
        let y = min(area.maxY, (boxes(.header) + boxes(.working)).map(\.maxY).max() ?? (area.minY + 56))
        let bottom = max(y, min(area.maxY, boxes(.composer).map(\.minY).min() ?? (area.maxY - 44)))
        messageArea = CGRect(x: area.minX, y: y, width: area.width, height: bottom - y)
        // Leave a readable final line, and take the down arrow's actual hit area
        // out of the picture's range whenever the transcript shows it.
        let decisions = boxes(.decisionCard) + boxes(.notificationOffer)
        let requestTop = decisions.filter { $0.maxY > y && $0.minY < bottom }.map(\.minY).min() ?? bottom
        let pictureBottom = min(bottom - 28, boxes(.latest).map(\.minY).min() ?? bottom, requestTop)
        pictureArea = CGRect(x: area.minX, y: y, width: area.width, height: max(0, pictureBottom - y))
        hasDecision = frames[.pendingDecision] != nil
        cards = decisions + boxes(.latest)
        let leading = max(0, edgeInsets.leading)
        let trailing = max(0, edgeInsets.trailing)
        let left = chatDockEdges.contains(.leading) ? area.minX : viewport.minX - leading
        let right = chatDockEdges.contains(.trailing) ? area.maxX : viewport.maxX + trailing
        tabBounds = CGRect(x: left, y: viewport.minY, width: right - left, height: viewport.height)
        let measuredOcclusions = boxes(.occlusion)
        #if os(iOS)
        // Older iOS versions don't publish the occlusion region. A narrow
        // landscape inset is not a free status column: avoid the central cutout.
        let cameraHeight = min(150, viewport.height / 2)
        let cameraY = viewport.midY - cameraHeight / 2
        let possibleCamera = [(viewport.minX - leading, leading), (viewport.maxX, trailing)]
            .filter { $0.1 > 0 && $0.1 < 64 }
            .map { CGRect(x: $0.0, y: cameraY, width: $0.1, height: cameraHeight) }
            .filter { approximate in !measuredOcclusions.contains { $0.intersects(approximate) } }
        #else
        let possibleCamera: [CGRect] = []
        #endif
        // Keep the edge strip clear of every real control, including the dock
        // buttons that share the free side strip and any camera occlusion.
        let protectedParts: [Part] = [.header, .working, .composer, .rail, .dock, .occlusion]
        blockers = protectedParts.flatMap(boxes) + possibleCamera + cards
    }

    func fits(_ picture: CGSize) -> Bool {
        pictureArea.width >= picture.width + 2 * OCWatchSpot.margin
            && pictureArea.height >= picture.height + 2 * OCWatchSpot.margin
    }

    /// The entire hit target stays on the chat side of any adjacent pane.
    func tabLane(on edge: OCWatchEdge) -> CGRect? {
        let target = OCWatchMotionGeometry.target
        guard tabBounds.width >= target, messageArea.height >= target else { return nil }
        let x = edge.right ? tabBounds.maxX - target : tabBounds.minX
        let strip = CGRect(x: x, y: messageArea.minY, width: target, height: messageArea.height)
        return largestLane(in: strip)
    }

    private func largestLane(in strip: CGRect) -> CGRect? {
        let target = OCWatchMotionGeometry.target
        guard strip.height >= target else { return nil }
        var free = [(top: strip.minY, bottom: strip.maxY)]
        for rect in blockers {
            guard rect.maxX > strip.minX, rect.minX < strip.maxX,
                  rect.maxY > strip.minY, rect.minY < strip.maxY else { continue }
            let cutTop = max(strip.minY, rect.minY)
            let cutBottom = min(strip.maxY, rect.maxY)
            guard cutBottom > cutTop else { continue }
            free = free.flatMap { gap -> [(top: CGFloat, bottom: CGFloat)] in
                guard gap.top < cutBottom, gap.bottom > cutTop else { return [gap] }
                var pieces: [(top: CGFloat, bottom: CGFloat)] = []
                if cutTop > gap.top { pieces.append((gap.top, cutTop)) }
                if cutBottom < gap.bottom { pieces.append((cutBottom, gap.bottom)) }
                return pieces
            }
        }
        var best: (top: CGFloat, bottom: CGFloat)?
        for gap in free where gap.bottom - gap.top >= target {
            if let current = best {
                if gap.bottom - gap.top > current.bottom - current.top { best = gap }
            } else {
                best = gap
            }
        }
        guard let best else { return nil }
        return CGRect(x: strip.minX, y: best.top, width: strip.width, height: best.bottom - best.top)
    }
}

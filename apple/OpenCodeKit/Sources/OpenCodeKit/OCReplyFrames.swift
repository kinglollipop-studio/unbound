import SwiftUI

/// A block reads only its own display state, not the reply's reveal clock.
@MainActor @Observable
final class OCReplyFrameState {
    enum Display: Equatable {
        case hidden
        case moving(OCReplyReveal)
        case whole

        var reveal: OCReplyReveal? {
            if case .moving(let frame) = self { return frame }
            return nil
        }
    }

    private(set) var display = Display.whole

    fileprivate func set(_ next: Display) {
        if display != next { display = next }
    }
}

/// Owned by one reply. A new source may reparse every block; advancing the
/// same source updates just the blocks crossing the reveal edge.
@MainActor
final class OCReplyFrames {
    struct Drawing {
        let revision: UInt64
        let layout: OCReplyLayout
        let slots: [OCReplyFrameState]
    }

    private var pieces: [OCReplyLayout.Piece] = []
    private var slots: [OCReplyFrameState] = []
    private var firstUnsettled = 0
    private var revision: UInt64 = 0
    private var count = 0
    private var lastLiveFrame: ContinuousClock.Instant?
    private(set) var reveal: OCReplyReveal?

    func place(_ layout: OCReplyLayout, reveal: OCReplyReveal?) -> Drawing {
        revision &+= 1
        if self.reveal?.finished(count) != false { lastLiveFrame = nil }
        count = layout.count
        pieces = layout.pieces
        while slots.count < pieces.count { slots.append(OCReplyFrameState()) }
        if slots.count > pieces.count { slots.removeLast(slots.count - pieces.count) }
        if let reveal { reset(to: reveal) } else {
            firstUnsettled = 0
            showAll()
        }
        return Drawing(revision: revision, layout: layout, slots: slots)
    }

    func suspend(_ layout: OCReplyLayout) -> Drawing {
        lastLiveFrame = nil
        var shown = OCReplyReveal(existing: 0)
        shown.finish(layout.count)
        return place(layout, reveal: shown)
    }

    func isCurrent(_ drawing: Drawing) -> Bool { revision == drawing.revision }

    // The deadline belongs to the reply, not to the task for one revision.
    func nextLiveFrame(after interval: Duration, now: ContinuousClock.Instant) -> ContinuousClock.Instant {
        if let lastLiveFrame { return lastLiveFrame + interval }
        lastLiveFrame = now
        return now + interval
    }

    func advanceLive(at now: ContinuousClock.Instant, in drawing: Drawing) {
        guard isCurrent(drawing), let lastLiveFrame, var next = reveal else { return }
        next.advance(lastLiveFrame.duration(to: now) / .seconds(1), count: drawing.layout.count)
        self.lastLiveFrame = now
        advance(next, in: drawing)
    }

    func advance(_ next: OCReplyReveal, in drawing: Drawing) {
        guard isCurrent(drawing) else { return }
        guard let reveal, reveal.edge <= next.edge else {
            reset(to: next)
            return
        }
        self.reveal = next
        var index = firstUnsettled
        while index < pieces.count {
            let piece = pieces[index]
            if next.isSettled(piece.count, from: piece.start) {
                slots[index].set(.whole)
                firstUnsettled += 1
            } else if next.visible(of: piece.count, from: piece.start) > 0 {
                slots[index].set(.moving(next))
            } else if piece.count > 0 {
                // All later nonempty blocks start no earlier than this one.
                break
            }
            index += 1
        }
    }

    func showAll() {
        lastLiveFrame = nil
        reveal = nil
        for slot in slots[firstUnsettled...] { slot.set(.whole) }
        firstUnsettled = pieces.count
    }

    func discard() {
        revision &+= 1
        showAll()
        pieces = []
        slots = []
        firstUnsettled = 0
    }

    private func reset(to frame: OCReplyReveal) {
        reveal = frame
        firstUnsettled = pieces.firstIndex { !frame.isSettled($0.count, from: $0.start) } ?? pieces.count
        for (index, piece) in pieces.enumerated() {
            if index < firstUnsettled {
                slots[index].set(.whole)
            } else if frame.visible(of: piece.count, from: piece.start) > 0 {
                slots[index].set(.moving(frame))
            } else {
                slots[index].set(.hidden)
            }
        }
    }
}

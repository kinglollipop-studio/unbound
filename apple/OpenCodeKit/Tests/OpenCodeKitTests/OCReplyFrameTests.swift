import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCReplyFrameTests {
    @MainActor private final class Changes {
        var count = 0
        func watch(_ slot: OCReplyFrameState) {
            withObservationTracking { _ = slot.display } onChange: {
                MainActor.assumeIsolated { self.count += 1 }
            }
        }
    }

    @Test func onlyBlocksAtTheRevealEdgeObserveTheNextFrame() throws {
        let layout = OCReplyLayout("### A finished heading\n\n### " + String(repeating: "new words ", count: 16)
                                   + "\n\n### Later heading")
        let next = try #require(layout.pieces.dropFirst().first)
        #expect(layout.pieces.count == 3)
        var frame = OCReplyReveal(existing: 0)
        frame.finish(next.start)
        let controller = OCReplyFrames()
        let drawing = controller.place(layout, reveal: frame)
        #expect(drawing.slots[0].display == .whole)
        #expect(drawing.slots[1].display == .moving(frame))
        #expect(drawing.slots[2].display == .hidden)
        let settled = Changes(), moving = Changes(), future = Changes()
        settled.watch(drawing.slots[0])
        moving.watch(drawing.slots[1])
        future.watch(drawing.slots[2])

        frame.advance(0.015, count: layout.count)
        controller.advance(frame, in: drawing)
        #expect(settled.count == 0)
        #expect(moving.count == 1)
        #expect(future.count == 0)

        let later = try #require(layout.pieces.last)
        frame.finish(later.start)
        controller.advance(frame, in: drawing)
        #expect(future.count == 1)
        #expect(drawing.slots[2].display == .moving(frame))
        controller.showAll()
        #expect(drawing.slots.allSatisfy { $0.display == .whole })
    }

    @Test func replacingTheMarkdownResetsTheEdgeWithoutReplacingTheBlockViews() throws {
        let before = OCReplyLayout("### Before\n\n### " + String(repeating: "next ", count: 20) + "\n\n### Last")
        let controller = OCReplyFrames()
        let old = controller.place(before, reveal: nil)
        let changed = OCReplyLayout("### Before\n\n### Changed\n\n### Last")
        let last = try #require(changed.pieces.last)
        var frame = OCReplyReveal(existing: 0)
        frame.advance(0.02, count: last.start)
        let current = controller.place(changed, reveal: frame)
        #expect(current.slots[2] === old.slots[2])
        #expect(current.slots[2].display == .hidden)
        controller.showAll()
        #expect(current.slots.allSatisfy { $0.display == .whole })
    }

    @Test func resumingMotionKeepsAShortAlreadyVisibleReplyOnScreen() throws {
        let layout = OCReplyLayout("Already on screen.")
        let controller = OCReplyFrames()
        let paused = controller.suspend(layout)
        #expect(paused.slots.allSatisfy { $0.display == .whole })
        let resumed = controller.place(layout, reveal: controller.reveal)
        let reveal = try #require(controller.reveal)
        #expect(reveal.finished(layout.count))
        #expect(resumed.slots.allSatisfy { $0.display == .whole })
    }

    @Test func anOldTaskCannotFinishTheNewNativeText() throws {
        let prefix = "The reply starts here."
        let live = OCReplyLayout(prefix)
        let final = OCReplyLayout(prefix + "\n\n### " + String(repeating: "more words ", count: 16))
        let controller = OCReplyFrames()
        let old = controller.suspend(live)
        let reveal = try #require(controller.reveal)
        let current = controller.place(final, reveal: reveal)
        let slot = try #require(current.slots.last)
        #expect(slot.display == .moving(reveal))
        controller.advance(reveal.finishing(final.count, after: 0.3), in: old)
        #expect(controller.reveal == reveal)
        #expect(slot.display == .moving(reveal))
    }

    @Test func fasterNativeChunksDoNotPostponeTheTypingFrame() {
        let frames = OCReplyFrames()
        let start = ContinuousClock.now
        let frame = OCReplyReveal(existing: 0)
        let first = OCReplyLayout("First words.")
        _ = frames.place(first, reveal: frame)
        let deadline = frames.nextLiveFrame(after: .milliseconds(32), now: start)
        #expect(deadline == start + .milliseconds(32))

        let next = OCReplyLayout("First words. More words.")
        let current = frames.place(next, reveal: frame)
        #expect(frames.nextLiveFrame(after: .milliseconds(32), now: start + .milliseconds(25)) == deadline)
        frames.advanceLive(at: deadline, in: current)
        #expect((frames.reveal?.edge ?? 0) > 0)
        #expect(frames.nextLiveFrame(after: .milliseconds(32), now: deadline) == deadline + .milliseconds(32))

        let resumed = start + .seconds(1)
        _ = frames.suspend(next)
        _ = frames.place(OCReplyLayout("First words. More words. And new text."), reveal: frames.reveal)
        #expect(frames.nextLiveFrame(after: .milliseconds(32), now: resumed) == resumed + .milliseconds(32))
    }
}

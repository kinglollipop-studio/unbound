import Foundation
import Observation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite struct OCTaskBoardReplayTests {
    @Test func directoryProjectionMovesAWaitingTaskAndKeepsTheOtherRecord() async throws {
        let channel = try session("Release")
        let first = try session("First", in: channel.id, updated: 20)
        let second = try session("Second", in: channel.id, updated: 10)
        let sessions = [channel, first, second]
        let prior = OCTaskDirectory(sessions: sessions, active: [])
        let base = await OCTaskDirectory.prepare(sessions)
        let request = try #require(OCTaskDecision(sessionID: second.id, kind: .form,
                                                   raw: ["id": "form_1", "sessionID": .string(second.id)]))
        let current = await base.project(active: [], decisions: [second.id: [request]], work: [:],
                                         decisionsUnavailable: false, reusing: prior)
        #expect(current.tasks.map(\.id) == [second.id, first.id])
        #expect(current.tasks.last == prior.tasks.first)
        #expect(current.waiting(under: channel.id).map(\.decision) == [request])
    }

    @Test func liveTaskUpdatesKeepTheExistingOrderAndReviewBuckets() throws {
        let project = try session("Launch")
        let catalog = try session("Check catalog", in: project.id, updated: 40)
        let proofs = try session("Compare proofs", in: project.id, updated: 50)
        let notes = try session("Read release notes", in: project.id, updated: 10, done: true)
        let artwork = try session("Check artwork", in: project.id, updated: 5, done: true, viewed: true)
        let copy = "Check launch copy"
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let calendar = Calendar(identifier: .gregorian)

        func board(_ time: Int, done: Bool = false, viewed: Bool = false,
                   latestCatalog: OCSession = catalog) throws -> [OCTaskSection] {
            let changed = try session(copy, in: project.id, updated: time, done: done, viewed: viewed)
            let directory = OCTaskDirectory(sessions: [project, changed, latestCatalog, proofs, notes, artwork],
                                            active: done ? [catalog.id, proofs.id] : [copy, catalog.id, proofs.id])
            return OCTaskSection.groups(directory.visibleRows(channelID: project.id, all: true, query: "",
                                                              now: now, calendar: calendar),
                                        mode: .status, byChannel: false, now: now, calendar: calendar)
        }

        let newerCatalog = try session(catalog.id, in: project.id, updated: 80)
        let replay = try [
            board(30),
            board(70),
            board(70, latestCatalog: newerCatalog),
            board(90, done: true, latestCatalog: newerCatalog),
            board(95, latestCatalog: newerCatalog),
            board(105, done: true, latestCatalog: newerCatalog),
            board(105, done: true, viewed: true, latestCatalog: newerCatalog),
        ]
        let actual = replay.map { sections in sections.map { [$0.id] + $0.rows.map(\.id) } }
        #expect(actual == [
            [["review", notes.id], ["working", proofs.id, catalog.id, copy], ["resolved", artwork.id]],
            [["review", notes.id], ["working", copy, proofs.id, catalog.id], ["resolved", artwork.id]],
            [["review", notes.id], ["working", catalog.id, copy, proofs.id], ["resolved", artwork.id]],
            [["review", copy, notes.id], ["working", catalog.id, proofs.id], ["resolved", artwork.id]],
            [["review", notes.id], ["working", copy, catalog.id, proofs.id], ["resolved", artwork.id]],
            [["review", copy, notes.id], ["working", catalog.id, proofs.id], ["resolved", artwork.id]],
            [["review", notes.id], ["working", catalog.id, proofs.id], ["resolved", copy, artwork.id]],
        ])
    }

    @Test func identifiesTheTaskThatMovedRatherThanTheRowsMakingRoom() throws {
        let before = [
            try section("working", [("A", 5), ("B", 4), ("C", 3)]),
            try section("review", [("D", 2)]),
        ]
        let within = [
            try section("working", [("C", 6), ("A", 5), ("B", 4)]),
            before[1],
        ]
        #expect(OCTaskBoardMoves.between(before, within) == ["C"])
        let across = [
            try section("working", [("A", 5), ("B", 4)]),
            try section("review", [("C", 7), ("D", 2)]),
        ]
        #expect(OCTaskBoardMoves.between(within, across) == ["C"])
        #expect(OCTaskBoardMoves.between(across, within) == ["C"])
    }

    @Test func noCueForUnchangedPositionsNewRowsOrAPassiveShift() throws {
        let original = [try section("working", [("A", 5), ("B", 4), ("C", 3)])]
        #expect(OCTaskBoardMoves.between(original, [try section("working", [("A", 6), ("B", 4), ("C", 3)])]).isEmpty)
        let added = [try section("working", [("D", 7), ("A", 6), ("B", 4), ("C", 3)])]
        #expect(OCTaskBoardMoves.between(original, added).isEmpty)
        let removed = [try section("working", [("B", 6), ("C", 3)])]
        #expect(OCTaskBoardMoves.between(original, removed).isEmpty)
        #expect(OCTaskBoardMoves.between([], original).isEmpty)
    }

    @Test func aBurstThatReturnsToTheSameOrderHasNoNetVisualMove() throws {
        let start = [try section("working", [("A", 5), ("B", 4)])]
        let jumped = [try section("working", [("B", 6), ("A", 5)])]
        let returned = [try section("working", [("A", 7), ("B", 6)])]
        #expect(OCTaskBoardMoves.between(start, jumped) == ["B"])
        #expect(OCTaskBoardMoves.between(jumped, returned) == ["A"])
        #expect(OCTaskBoardMoves.between(start, returned).isEmpty)
    }

    @Test func channelReorderCuesOnlyTheTaskWhoseUpdateMovedItsGroup() throws {
        let one = try section("channel.1", [("A", 5), ("B", 4)])
        let two = try section("channel.2", [("C", 3), ("D", 2)])
        let newerTwo = try section("channel.2", [("C", 6), ("D", 2)])
        #expect(OCTaskBoardMoves.between([one, two], [newerTwo, one]) == ["C"])
    }

    @Test @MainActor func realUpdatesSettleAsOneMoveFromTheLastDisplayedOrder() async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope()
        let start = [try section("working", [("A", 6), ("B", 5), ("C", 4)])]
        let interim = [try section("working", [("C", 7), ("A", 6), ("B", 5)])]
        let final = [try section("working", [("B", 8), ("C", 7), ("A", 6)])]
        let initial = OCTaskBoardMotion.Update(scope: scope, sections: start)
        let latest = OCTaskBoardMotion.Update(scope: scope, sections: final)
        var frameLookups: Set<String> = []
        func visible(_ id: String) -> Bool {
            frameLookups.insert(id)
            return true
        }
        motion.update(initial, visible: visible)
        #expect(motion.tinted.isEmpty)
        motion.update(.init(scope: scope, sections: interim), visible: visible)
        motion.update(latest, visible: visible)
        #expect(frameLookups.isEmpty)
        let redrawn = Mutex(false)
        let held = withObservationTracking {
            motion.sections(for: latest)
        } onChange: { redrawn.withLock { $0 = true } }
        #expect(held == start)
        await motion.settlement?.value
        #expect(redrawn.withLock { $0 })
        #expect(frameLookups == ["A", "B", "C"])
        #expect(motion.sections(for: latest) == final)
        #expect(motion.raised == ["B", "C"])
        #expect(motion.tinted == ["B", "C"])
    }

    @Test(arguments: [true, false])
    @MainActor func reducedMotionOrAnOffscreenSourceOnlyTints(reduced: Bool) async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope(reduced: reduced)
        let start = [try section("working", [("A", 5), ("B", 4)])]
        let final = [try section("working", [("B", 6), ("A", 5)])]
        let latest = OCTaskBoardMotion.Update(scope: scope, sections: final)
        motion.update(.init(scope: scope, sections: start), visible: { _ in true })
        motion.update(latest, visible: { $0 == "A" || reduced })
        await motion.settlement?.value
        #expect(motion.sections(for: latest) == final)
        #expect(motion.tinted == ["B"])
        #expect(motion.raised.isEmpty)
    }

    @Test @MainActor func collapsedDestinationDoesNotOpenOrCarryAnOldCueIntoAnotherProject() async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let current = scope()
        let next = scope(thread: "Research")
        let working = try section("working", [("A", 4), ("B", 3)])
        let resolved = [try section("working", [("B", 3)]), try section("resolved", [("A", 7)])]
        motion.update(.init(scope: current, sections: [working]), visible: { _ in true })
        let done = OCTaskBoardMotion.Update(scope: current, sections: resolved)
        motion.update(done, visible: { _ in true })
        let published = Mutex(false)
        let held = withObservationTracking {
            motion.sections(for: done)
        } onChange: { published.withLock { $0 = true } }
        #expect(held == [working])
        await motion.settlement?.value
        #expect(published.withLock { $0 })
        #expect(motion.sections(for: done) == resolved)
        #expect(motion.tinted.isEmpty)
        motion.update(.init(scope: current, sections: [working]), visible: { _ in true })
        let switched = OCTaskBoardMotion.Update(scope: next, sections: [try section("working", [("C", 3)])])
        #expect(motion.sections(for: switched) == switched.sections)
        motion.update(switched, visible: { _ in true })
        await motion.settlement?.value
        #expect(motion.sections(for: switched) == switched.sections)
        #expect(motion.raised.isEmpty)
        #expect(motion.tinted.isEmpty)
    }

    @Test @MainActor func aMixedVisibleAndOffscreenBatchDoesNotAnimateTheWholeList() async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope(collapsed: [])
        let start = [try section("working", [("A", 5), ("B", 4), ("C", 3), ("D", 2)]),
                     try section("resolved", [("E", 1)])]
        let final = [try section("working", [("C", 6), ("A", 5), ("B", 4)]),
                     try section("resolved", [("D", 7), ("E", 1)])]
        func visible(_ id: String) -> Bool { id != "E" }
        motion.update(.init(scope: scope, sections: start), visible: visible)
        let latest = OCTaskBoardMotion.Update(scope: scope, sections: final)
        motion.update(latest, visible: visible)
        await motion.settlement?.value
        #expect(motion.sections(for: latest) == final)
        #expect(motion.tinted == ["C", "D"])
        #expect(motion.raised.isEmpty)
        motion.scrollPhaseChanged(isScrolling: true)
        #expect(motion.raised.isEmpty)
        #expect(motion.tinted == ["C", "D"])
    }

    @Test @MainActor func aMovingChannelDoesNotUseItsOwnOldFrameAsTheDestination() async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope()
        let before = [try section("channel.1", [("A", 5)]),
                      try section("channel.2", [("B", 4)])]
        let after = [try section("channel.2", [("B", 6)]), before[0]]
        motion.update(.init(scope: scope, sections: before), visible: { $0 == "B" })
        motion.update(.init(scope: scope, sections: after), visible: { $0 == "B" })
        await motion.settlement?.value
        #expect(motion.tinted == ["B"])
        #expect(motion.raised.isEmpty)
    }

    @Test @MainActor func aChannelCanMoveEvenWhenItsIndexDoesNotChange() async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope()
        let one = try section("channel.1", [("A1", 6), ("A2", 5), ("A3", 4)])
        let two = try section("channel.2", [("B1", 4), ("B2", 3)])
        let three = try section("channel.3", [("C", 1)])
        let nextTwo = try section("channel.2", [("B2", 7), ("B1", 4)])
        let nextThree = try section("channel.3", [("C", 8)])
        motion.update(.init(scope: scope, sections: [one, two, three]), visible: { $0.hasPrefix("B") })
        motion.update(.init(scope: scope, sections: [nextThree, nextTwo, one]), visible: { $0.hasPrefix("B") })
        await motion.settlement?.value
        #expect(motion.tinted == ["B2", "C"])
        #expect(motion.raised.isEmpty)
    }

    @Test @MainActor func aNewGroupAboveTheDestinationInvalidatesItsOldFrame() async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope()
        let start = [try section("working", [("A", 5), ("B", 4)])]
        let final = [
            try section("input", [("New 1", 9), ("New 2", 8), ("New 3", 7)]),
            try section("working", [("B", 6), ("A", 5)]),
        ]
        let latest = OCTaskBoardMotion.Update(scope: scope, sections: final)
        motion.update(.init(scope: scope, sections: start), visible: { ["A", "B"].contains($0) })
        motion.update(latest, visible: { ["A", "B"].contains($0) })
        await motion.settlement?.value
        #expect(motion.sections(for: latest) == final)
        #expect(motion.tinted.isEmpty)
        #expect(motion.raised.isEmpty)
    }

    @Test func detailScrollWaitsForTheRenderedSectionIdentity() throws {
        let before = [try section("working", [("A", 5), ("B", 4)])]
        let latest = [try section("review", [("A", 6)]), try section("working", [("B", 4)])]
        #expect(OCTaskBoardMoves.scrollTarget(for: "A", latest: latest, rendered: before) == nil)
        #expect(OCTaskBoardMoves.scrollTarget(for: "A", latest: latest, rendered: latest) ==
                OCTaskSection.Entry.ID(section: "review", session: "A"))
        #expect(OCTaskBoardMoves.scrollTarget(for: "B", latest: latest, rendered: before) ==
                OCTaskSection.Entry.ID(section: "working", session: "B"))
    }

    @Test @MainActor func newContentAtTheSamePositionRendersWithoutAVisualHold() throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope()
        let start = [try section("working", [("A", 5), ("B", 3)])]
        let updated = [try section("working", [("A", 5), ("B", 4)])]
        motion.update(.init(scope: scope, sections: start), visible: { _ in true })
        let latest = OCTaskBoardMotion.Update(scope: scope, sections: updated)
        #expect(motion.sections(for: latest) == updated)
        motion.update(latest, visible: { _ in true })
        #expect(motion.settlement == nil)
        #expect(motion.tinted.isEmpty)

        let moving = OCTaskBoardMotion.Update(scope: scope, sections: [try section("working", [("B", 6), ("A", 5)])])
        #expect(motion.sections(for: moving) == updated)
        motion.update(moving, visible: { _ in true })
        let returned = OCTaskBoardMotion.Update(scope: scope, sections: [try section("working", [("A", 7), ("B", 6)])])
        #expect(motion.sections(for: returned) == returned.sections)
        motion.update(returned, visible: { _ in true })
        let movedAgain = OCTaskBoardMotion.Update(scope: scope, sections: [try section("working", [("B", 8), ("A", 7)])])
        #expect(motion.sections(for: movedAgain) == returned.sections)
    }

    @Test @MainActor func firstLayoutAndPassiveInsertsDoNotPublishMotionState() throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope()
        let initial = OCTaskBoardMotion.Update(scope: scope, sections: [try section("working", [("A", 5), ("B", 3)])])
        let inserted = OCTaskBoardMotion.Update(scope: scope, sections: [try section("working", [("C", 6), ("A", 5), ("B", 3)])])
        let redraws = Mutex(false)
        withObservationTracking { _ = motion.sections(for: initial) } onChange: { redraws.withLock { $0 = true } }
        motion.update(initial, visible: { _ in Issue.record("First layout should not ask for frames"); return false })
        #expect(!redraws.withLock { $0 })
        let passiveRedraws = Mutex(false)
        let displayed = withObservationTracking {
            motion.sections(for: inserted)
        } onChange: { passiveRedraws.withLock { $0 = true } }
        #expect(displayed == inserted.sections)
        motion.update(inserted, visible: { _ in Issue.record("Passive inserts should not ask for frames"); return false })
        #expect(motion.settlement == nil)
        #expect(!passiveRedraws.withLock { $0 })
    }

    @Test @MainActor func onlyTheFirstSixtyActiveTasksCanEnterTheMotionPath() throws {
        let groups = [
            try section("input", (0..<20).map { ("Input \($0)", $0) }),
            try section("review", (0..<20).map { ("Review \($0)", $0) }),
            try section("working", (0..<20).map { ("Working \($0)", $0) }),
        ]
        let done = try section("resolved", (0..<140).map { ("Done \($0)", $0) })
        let extra = try section("working", (0...20).map { ("Working \($0)", $0) })
        #expect(OCTaskBoardMotion.activeSections(in: groups + [done]) == groups)
        #expect(OCTaskBoardMotion.activeSections(in: Array(groups.prefix(2)) + [extra, done]) == nil)
        #expect(OCTaskBoardMotion.activeSections(in: [done]) == nil)
    }

    @Test @MainActor func aTaskLeavingForDoneCannotRemainInTheHeldActiveBlock() async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope()
        let start = [try section("working", [("A", 6), ("B", 5), ("Leaving", 4)])]
        let after = [try section("working", [("B", 7), ("A", 6)])]
        let next = OCTaskBoardMotion.Update(scope: scope, sections: after)
        motion.update(.init(scope: scope, sections: start), visible: { _ in true })
        #expect(motion.sections(for: next) == after)
        motion.update(next, visible: { _ in true })
        #expect(motion.settlement == nil)
        await motion.settlement?.value
        #expect(motion.tinted.isEmpty)
    }

    @Test @MainActor func twoHundredActiveRowsUseTheLivePlacementWithoutMotion() async throws {
        let motion = OCTaskBoardMotion()
        defer { motion.reset() }
        let scope = scope()
        let tasks = (0..<200).map { ("Task \($0)", 200 - $0) }
        let start = [try section("working", tasks)]
        let moved = [try section("working", [("Task 199", 201)] + tasks.dropLast())]
        let latest = OCTaskBoardMotion.Update(scope: scope, sections: moved)
        motion.update(.init(scope: scope, sections: start), visible: { _ in true })
        #expect(motion.sections(for: latest) == moved)
        motion.update(latest, visible: { _ in true })
        #expect(motion.settlement == nil)
        await motion.settlement?.value
        #expect(motion.tinted.isEmpty)
    }

    private func scope(thread: String = "Launch", reduced: Bool = false,
                       collapsed: Set<String> = ["resolved"]) -> OCTaskBoardMotion.Scope {
        .init(profile: "fixture", thread: thread, channel: thread, filters: .init(requests: 1), collapsed: collapsed,
              day: Date(timeIntervalSince1970: 1_800_000_000), available: true, reduceMotion: reduced)
    }

    private func section(_ id: String, _ entries: [(String, Int)]) throws -> OCTaskSection {
        let project = try session("Launch")
        let rows = try entries.map { name, updated in
            try OCTaskRecord(session: session(name, in: project.id, updated: updated), channel: project,
                             status: .working, decision: nil)
        }
        return OCTaskSection(id: id, title: id, rows: rows)
    }

    private func session(_ name: String, in parent: String? = nil, updated: Int = 0,
                         done: Bool = false, viewed: Bool = false) throws -> OCSession {
        let base = 1_800_000_000_000
        var time: [String: OCValue] = ["created": .number(Decimal(base)), "updated": .number(Decimal(base + updated))]
        if done { time["idle"] = .number(Decimal(base + updated)) }
        if viewed { time["viewed"] = time["idle"] }
        var record: OCValue = ["id": .string(name), "title": .string(name), "time": .object(time)]
        if let parent { record["parentID"] = .string(parent) }
        if done { record["outcome"] = "succeeded" }
        return try OCSession(raw: record)
    }
}

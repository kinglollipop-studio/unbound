import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

struct OCScheduleTimingTests {
    @Test(arguments: [
        ("0 9 * * 1-5", OCScheduleTiming.days([1, 2, 3, 4, 5], hour: 9, minute: 0)),
        ("30 18 * * 7", .days([0], hour: 18, minute: 30)),
        ("5 0 * * *", .days([0, 1, 2, 3, 4, 5, 6], hour: 0, minute: 5)),
        ("0 9 * * 1,3", .days([1, 3], hour: 9, minute: 0)),
        ("*/5 * * * *", .cron("*/5 * * * *")),
        ("0 9 1 * *", .cron("0 9 1 * *")),
        ("0 9 * * 5-1", .cron("0 9 * * 5-1")),
        ("0 25 * * *", .cron("0 25 * * *"))
    ])
    func readsOnlyTheCronLinesTheEditorCanShow(line: String, timing: OCScheduleTiming) {
        #expect(OCScheduleTiming(cron: line) == timing)
    }

    @Test(arguments: [("*/15 * * * *", "Every 15 minutes"), ("0 * * * *", "Every hour"), ("5 * * * *", "Every hour, 5 minutes past"),
                      ("*/7 * * * *", "Custom timing"), ("0 9 1 1 *", "Custom timing"), ("0 9 31-1 * *", "Custom timing")])
    func saysCommonCronLinesInWords(line: String, words: String) {
        #expect(OCScheduleTiming(cron: line).summary == words)
        #expect(OCScheduleTiming(cron: "0 9 1 * *").summary.hasPrefix("Monthly on day 1 at "))
    }

    @Test func writesBackTheSameTiming() {
        for line in ["0 9 * * 1-5", "5 0 * * *", "0 9 * * 1,3"] { #expect(OCScheduleTiming(cron: line).stored == line) }
        #expect(OCScheduleTiming(every: "2 hours") == .every(2, .hour))
        #expect(OCScheduleTiming(every: "1 day")?.stored == "1 day")
        #expect(OCScheduleTiming(every: "a while") == nil)
    }

    @Test func savesOnlyWhatChanged() throws {
        let item = try schedule(["type": "cron", "cron": "0 9 * * 1-5", "tz": "America/New_York"])
        var draft = OCScheduleDraft(item)
        #expect(draft.frequency == .weekdays)
        #expect(draft.timeZone == "America/New_York")
        #expect(try draft.changes(from: item) == [:])
        draft.name = "Early summary"
        #expect(try draft.changes(from: item) == ["name": "Early summary"])
        draft.hour = 8
        let body = try draft.changes(from: item)
        #expect(body["trigger"] == ["type": "cron", "cron": "0 8 * * 1-5", "tz": "America/New_York"])
        #expect(body["action"] == .null)
        draft.prompt = "What needs me?"
        // Everything else about the action, such as where it goes, stays.
        #expect(try draft.changes(from: item)["action"]
                == ["type": "prompt", "prompt": "What needs me?", "to": ["session": "ses_one"]])
    }

    @Test func keepsAnIntervalTheEditorCannotShow() throws {
        let item = try schedule(["type": "every", "every": "1 hour 30 minutes"])
        var draft = OCScheduleDraft(item)
        draft.name = "Renamed"
        #expect(try draft.changes(from: item) == ["name": "Renamed"])
    }

    @Test func weeklyIntervalUsesTheGeneralIntervalLabel() throws {
        let item = try schedule(["type": "every", "every": "1 week"])
        let draft = OCScheduleDraft(item)
        #expect(draft.frequency.rawValue == "At intervals")
        #expect(draft.timing == .every(1, .week))
    }

    @Test func oneTimeSummaryUsesTheSendPickersTimeZone() throws {
        let item = try schedule(["type": "at", "at": "2026-12-20T17:00:00Z", "tz": "America/Los_Angeles"])
        var draft = OCScheduleDraft(item)
        let clock = DateFormatter()
        clock.timeStyle = .short
        let pacific: TimeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        clock.timeZone = pacific
        let losAngeles = draft.summary(comparedTo: nil)
        #expect(losAngeles.contains(clock.string(from: draft.date)))
        #expect(losAngeles.hasSuffix(", Los Angeles."))

        draft.timeZone = "America/New_York"
        let eastern: TimeZone = try #require(TimeZone(identifier: "America/New_York"))
        clock.timeZone = eastern
        let newYork = draft.summary(comparedTo: nil)
        #expect(newYork.contains(clock.string(from: draft.date)))
        #expect(newYork.hasSuffix(", New York."))
    }

    @Test func saysHowTheLastRunWent() throws {
        let never = try schedule(["type": "every", "every": "1 day"])
        #expect(never.activity == "Has not run yet.")
        var raw = never.raw
        raw["lastRunAt"] = 1_790_000_000_000
        raw["lastOutcome"] = "fired"
        #expect(try OCScheduleItem(raw).activity.hasPrefix("Last sent"))
        raw["lastOutcome"] = "failed"
        #expect(try OCScheduleItem(raw).activity.hasPrefix("The last run failed"))
    }

    @Test func renamingOneTimeScheduleWithoutNextDueDoesNotOverwriteTrigger() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let t1 = t0.addingTimeInterval(7200)

        let stored = try schedule(["type": "at", "at": "2026-12-20T09:00:00Z", "tz": "America/New_York"], status: "paused")
        var storedDraft = OCScheduleDraft(stored, now: t0)
        let storedOriginal = OCScheduleDraft(stored, now: t1)
        #expect(!storedDraft.differs(from: storedOriginal))
        storedDraft.name = "Renamed"
        #expect(try storedDraft.changes(from: stored, now: t1) == ["name": "Renamed"])
        storedDraft.date = t1.addingTimeInterval(600)
        #expect(storedDraft.differs(from: storedOriginal))
        let moved = try storedDraft.changes(from: stored, now: t1)
        #expect(moved["trigger"]["type"] == "at")
        #expect(moved["trigger"]["at"] == .string(storedDraft.date.ISO8601Format()))

        let fallback = try schedule(["type": "at", "tz": "America/New_York"], status: "done")
        var fallbackDraft = OCScheduleDraft(fallback, now: t0)
        let fallbackOriginal = OCScheduleDraft(fallback, now: t1)
        #expect(!fallbackDraft.differs(from: fallbackOriginal))
        fallbackDraft.name = "Renamed"
        #expect(try fallbackDraft.changes(from: fallback, now: t1) == ["name": "Renamed"])
        fallbackDraft.date = t1.addingTimeInterval(600)
        #expect(fallbackDraft.differs(from: fallbackOriginal))
        #expect(try fallbackDraft.changes(from: fallback, now: t1)["trigger"]["type"] == "at")
    }

    @Test func emptyCronSummaryRequiresExpressionUnlessKeepingCurrentTiming() throws {
        var fresh = OCScheduleDraft()
        fresh.frequency = .cron
        fresh.cron = "   "
        #expect(fresh.summary(comparedTo: nil) == "Enter a cron expression.")

        let regular = try schedule(["type": "cron", "cron": "0 9 * * 1-5", "tz": "America/New_York"])
        let regularOriginal = OCScheduleDraft(regular)
        var cleared = regularOriginal
        cleared.frequency = .cron
        cleared.cron = ""
        #expect(cleared.summary(comparedTo: regularOriginal) == "Enter a cron expression.")

        let unshown = try schedule(["type": "every", "every": "1 hour 30 minutes", "tz": "America/New_York"])
        let unshownOriginal = OCScheduleDraft(unshown)
        #expect(unshownOriginal.summary(comparedTo: unshownOriginal) == "Keeps its current timing.")
        var movedZone = unshownOriginal
        movedZone.timeZone = "UTC"
        #expect(movedZone.summary(comparedTo: unshownOriginal) == "Enter a cron expression.")
        var custom = unshownOriginal
        custom.cron = "*/7 * * * *"
        #expect(custom.summary(comparedTo: unshownOriginal) == "Uses the cron expression under Advanced.")
    }

    @MainActor @Test func cachesTimeZoneEntriesByLocale() throws {
        let us = Locale(identifier: "en_US")
        let first = OCTimeZoneList.entries(for: us)
        let second = OCTimeZoneList.entries(for: us)
        #expect(first == second)
        #expect(first.count == TimeZone.knownTimeZoneIdentifiers.count)
        let ny = try #require(first.first { $0.id == "America/New_York" })
        #expect(ny.title.hasPrefix("New York"))
        let current = OCTimeZoneList.entries()
        #expect(current.first { $0.id == "America/New_York" }?.title == OCTimeZoneList.title("America/New_York"))
        #expect(OCTimeZoneList.title("Not/A_Zone") == "Not/A_Zone")
    }

    @MainActor @Test func pauseActionReturnsUpdatedSchedule() async throws {
        let api = try scheduleAPI("schedules.invalid")
        defer { api.transport.retire() }
        let item = try schedule(["type": "every", "every": "1 day"])
        let updated = try await OCScheduleAction.pause.perform(on: item, api: api, sessionID: "ses_one")
        #expect(updated?.id == item.id)
        #expect(updated?.status == "paused")
    }

    @MainActor @Test func aRowUpdateKeepsTheDraftsOriginalSchedule() {
        let problem = OCScheduleSave.Problem(message: OCScheduleSave.unchanged)
        #expect(!OCSchedules.canRefreshEditor(hasUnsaved: true, saveProblem: nil))
        #expect(!OCSchedules.canRefreshEditor(hasUnsaved: false, saveProblem: problem))
        #expect(OCSchedules.canRefreshEditor(hasUnsaved: false, saveProblem: nil))
    }

    @MainActor @Test func aNewScheduleWhoseAnswerIsLostIsFoundOnTheServer() async throws {
        let wire = try ScheduleSaveWire(landed: true)
        defer { wire.close() }
        #expect(await wire.save(newDraft()).create(after: nil) == .saved)
        #expect(wire.server.writes == ["POST"])
    }

    /// The same name and prompt can already be there for another schedule.
    @MainActor @Test func aLostNewScheduleKeepsItsDraftAndLooksAgainBeforeTheNextSave() async throws {
        let wire = try ScheduleSaveWire(rows: [Self.row("aut_old")])
        defer { wire.close() }
        let first = await wire.save(newDraft()).create(after: nil)
        guard case .failed(let problem) = first else { Issue.record("Expected the save to stay open."); return }
        #expect(problem.message == OCScheduleSave.unchanged)
        let attempt = try #require(problem.attempt)
        #expect(attempt.known == ["aut_old"])

        // It arrives late. Saving again must not make a second one.
        var late = attempt.body
        late["id"] = "aut_new"
        late["status"] = "active"
        late["tz"] = late["trigger"]["tz"]
        late["trigger"] = ["type": "cron", "cron": "0 9 * * 1,2,3,4,5"]
        wire.change { $0.rows.append(late) }
        #expect(await wire.save(newDraft()).create(after: attempt) == .saved)
        #expect(wire.server.writes == ["POST"])

        var edited = newDraft()
        edited.name = "Evening summary"
        wire.change { $0.writesAnswer = true }
        #expect(await wire.save(edited).create(after: attempt) == .saved)
        #expect(wire.server.writes == ["POST", "PATCH"])
        #expect(wire.server.rows.map { $0["name"].string } == ["Morning summary", "Evening summary"])
    }

    @MainActor @Test func aNewScheduleStaysOpenWhenTheCheckFails() async throws {
        let wire = try ScheduleSaveWire(dropReadsAfterWriteCount: 1)
        defer { wire.close() }
        let draft = newDraft()
        let problem = try #require(await wire.save(draft).submit(nil, after: nil))
        let body = try draft.payload(sessionID: "ses_one")
        #expect(problem.message == OCScheduleSave.unreachable)
        #expect(problem.attempt == .init(draft: draft, body: body, known: []))
    }

    @MainActor @Test(arguments: ["timing", "zone", "destination", "expiry", "multiple matches"])
    func anUnconfirmedCreateDoesNotAdoptAnUncertainRow(difference: String) async throws {
        let wire = try ScheduleSaveWire()
        defer { wire.close() }
        var draft = newDraft()
        let pending = try #require(await wire.save(draft).submit(nil, after: nil))
        var row = try #require(pending.attempt).body
        row["id"] = "aut_other"
        row["status"] = "active"
        switch difference {
        case "timing": row["trigger"]["cron"] = "0 10 * * 1-5"
        case "zone": row["trigger"]["tz"] = "Pacific/Honolulu"
        case "destination": row["action"]["to"] = ["session": "ses_other"]
        case "expiry": row["expires"] = 1_900_000_000_000
        default: break
        }
        wire.change {
            $0.rows.append(row)
            if difference == "multiple matches" {
                row["id"] = "aut_third"
                $0.rows.append(row)
            }
            $0.writesAnswer = true
        }

        let uncertain = try #require(await wire.save(draft).submit(nil, after: pending))
        #expect(uncertain.message == OCScheduleSave.review)
        draft.name = "Evening summary"
        #expect(await wire.save(draft).submit(nil, after: uncertain)?.message == OCScheduleSave.review)
        #expect(wire.server.writes == ["POST"])
    }

    @MainActor @Test(arguments: [false, true])
    func aLostRecoveryRenameIsCheckedByIDWithoutCreatingAgain(revertsName: Bool) async throws {
        let wire = try ScheduleSaveWire(landed: true, dropReadsAfterWriteCount: 1)
        defer { wire.close() }
        var draft = newDraft()
        let pending = try #require(await wire.save(draft).submit(nil, after: nil))

        draft.name = "Evening summary"
        wire.change { $0.dropReadsAfterWriteCount = 2 }
        let renamed = try #require(await wire.save(draft).submit(nil, after: pending))
        #expect(renamed.attempt?.recovered?.id == "aut_new")

        wire.change { $0.dropReadsAfterWriteCount = nil }
        if revertsName { draft.name = "Morning summary" }
        let retry = await wire.save(draft).submit(nil, after: renamed)
        #expect(retry?.message == (revertsName ? OCScheduleSave.review : nil))
        #expect(wire.server.writes == ["POST", "PATCH"])
        #expect(wire.server.rows.map { $0["name"].string } == ["Evening summary"])
    }

    @MainActor @Test func retryingARecoveredRenamePreservesTheNewerTiming() async throws {
        let wire = try ScheduleSaveWire(landed: true, dropReadsAfterWriteCount: 1)
        defer { wire.close() }
        var draft = newDraft()
        draft.frequency = .cron
        let pending = try #require(await wire.save(draft).submit(nil, after: nil))

        draft.name = "Evening summary"
        wire.change {
            $0.dropReadsAfterWriteCount = nil
            $0.landed = false
        }
        let rename = try #require(await wire.save(draft).submit(nil, after: pending))
        wire.change {
            $0.rows[0]["trigger"]["cron"] = "0 11 1 * *"
            $0.writesAnswer = true
        }
        let conflict = try #require(await wire.save(draft).submit(nil, after: rename))
        #expect(conflict.newer?.raw["trigger"]["cron"] == "0 11 1 * *")
        #expect(await wire.save(draft).submit(nil, after: conflict) == nil)
        #expect(wire.server.writes == ["POST", "PATCH", "PATCH"])
        #expect(wire.server.rows[0]["trigger"]["cron"] == "0 11 1 * *")
        #expect(wire.server.rows[0]["name"] == "Evening summary")
    }

    @MainActor @Test func anEditWhoseAnswerIsLostIsCompared() async throws {
        let item = try schedule(["type": "cron", "cron": "0 9 * * 1-5"])
        var draft = OCScheduleDraft(item)
        draft.name = "Evening summary"

        let landed = try ScheduleSaveWire(rows: [Self.row("aut_one")], landed: true)
        defer { landed.close() }
        #expect(await landed.save(draft).update(item, seen: nil) == .saved)

        let lost = try ScheduleSaveWire(rows: [Self.row("aut_one")])
        defer { lost.close() }
        #expect(await lost.save(draft).update(item, seen: nil) == .failed(.init(message: OCScheduleSave.unchanged)))
        // The first save arrives before the second one.
        lost.change { $0.rows[0]["name"] = "Evening summary" }
        #expect(await lost.save(draft).update(item, seen: nil) == .saved)
        #expect(lost.server.writes == ["PATCH"])

        let other = try ScheduleSaveWire(rows: [Self.row("aut_one")])
        defer { other.close() }
        other.change { $0.rows[0]["action"]["prompt"] = "What is new?" }
        let current = try OCScheduleItem(other.server.rows[0], sessionID: "ses_one")
        #expect(await other.save(draft).update(item, seen: nil) == .changed(current))
        #expect(other.server.writes.isEmpty)
        other.change { $0.writesAnswer = true }
        #expect(await other.save(draft).update(item, seen: current) == .saved)
        #expect(other.server.rows[0]["action"]["prompt"] == "What is new?")
    }

    @MainActor @Test func aScheduleRevisionCanBeReadAfterAWriteSettles() throws {
        let catalogs = OCCatalogChanges()
        func trigger(writing: Bool) -> OCCatalogRead<String>? {
            OCCatalogChanges.scheduleRead(in: "/fixture", catalogs: catalogs, active: true, writing: writing)
        }
        let before = try #require(trigger(writing: false))
        #expect(catalogs.enqueue("config.updated", directory: "/fixture"))
        catalogs.publish()
        #expect(trigger(writing: true) == nil)
        let after = try #require(trigger(writing: false))
        #expect(after.revision != before.revision)
        #expect(after.scope == before.scope)
    }

    @MainActor @Test func savingAgainKeepsTheNewerTimeZoneEvenIfTheReplyIsLost() async throws {
        let item = try schedule(["type": "cron", "cron": "0 9 * * 1-5", "tz": "America/New_York"])
        var draft = OCScheduleDraft(item)
        draft.hour = 10
        var raw = item.raw
        raw["trigger"]["tz"] = "America/Los_Angeles"
        let newer = try OCScheduleItem(raw)
        let wire = try ScheduleSaveWire(rows: [raw], landed: true)
        defer { wire.close() }

        #expect(await wire.save(draft).update(item, seen: nil) == .changed(newer))
        #expect(await wire.save(draft).update(item, seen: newer) == .saved)
        #expect(wire.server.writes == ["PATCH"])
        #expect(wire.server.rows[0]["trigger"] == ["type": "cron", "cron": "0 10 * * 1-5", "tz": "America/Los_Angeles"])
    }

    @MainActor @Test(arguments: [false, true])
    func savingAgainKeepsNewerCronDaysAndMinutes(hourAlreadyChanged: Bool) async throws {
        let item = try schedule(["type": "cron", "cron": "0 9 * * 1-5"])
        var draft = OCScheduleDraft(item)
        draft.hour = 10
        var raw = item.raw
        raw["trigger"]["cron"] = hourAlreadyChanged ? "30 10 * * 6,0" : "30 9 * * 0,6"
        raw["tz"] = "America/New_York"
        let wire = try ScheduleSaveWire(rows: [raw], landed: true)
        defer { wire.close() }

        let conflict = try #require(await wire.save(draft).submit(item, after: nil))
        #expect(conflict.newer?.raw == raw)
        #expect(await wire.save(draft).submit(item, after: conflict) == nil)
        #expect(wire.server.writes == (hourAlreadyChanged ? [] : ["PATCH"]))
        #expect(wire.server.rows[0]["trigger"]["cron"].string == (hourAlreadyChanged ? "30 10 * * 6,0" : "30 10 * * 0,6"))
    }

    @MainActor @Test func savingAgainLeavesAnIncompatibleCronChangeForReview() async throws {
        let item = try schedule(["type": "cron", "cron": "0 9 * * 1-5"])
        var draft = OCScheduleDraft(item)
        draft.hour = 10
        var raw = item.raw
        raw["trigger"]["cron"] = "0 9 1 * *"
        let wire = try ScheduleSaveWire(rows: [raw], landed: true)
        defer { wire.close() }

        let conflict = try #require(await wire.save(draft).submit(item, after: nil))
        let review = try #require(await wire.save(draft).submit(item, after: conflict))
        #expect(wire.server.writes.isEmpty)

        draft.frequency = .cron
        draft.cron = "15 10 1 * *"
        #expect(await wire.save(draft).submit(item, after: review) == nil)
        #expect(wire.server.writes == ["PATCH"])
        #expect(wire.server.rows[0]["trigger"]["cron"] == "15 10 1 * *")
    }

    @MainActor @Test func aLocalPauseLetsTheOpenDraftSaveWithoutAConflict() async throws {
        let api = try scheduleAPI("schedule-local-pause.invalid")
        defer { api.transport.retire() }
        let item = try schedule(["type": "every", "every": "1 day"])
        let paused = try #require(await OCScheduleAction.pause.perform(on: item, api: api, sessionID: "ses_one"))
        var draft = OCScheduleDraft(item)
        draft.name = "Evening summary"
        let wire = try ScheduleSaveWire(rows: [paused.raw], landed: true)
        defer { wire.close() }

        let baseline = try #require(item.afterStatusChange(.pause, from: item, to: paused))
        #expect(await wire.save(draft).submit(baseline, after: nil) == nil)
        #expect(wire.server.writes == ["PATCH"])
        #expect(wire.server.rows[0]["status"] == "paused")

        var raw = paused.raw
        raw["status"] = "done"
        let finished = try OCScheduleItem(raw)
        #expect(item.afterStatusChange(.pause, from: item, to: finished) == nil)

        raw["status"] = "paused"
        raw["trigger"]["every"] = "2 days"
        let edited = try OCScheduleItem(raw)
        #expect(item.afterStatusChange(.pause, from: item, to: edited) == nil)
    }

    @MainActor @Test func managingAnUnsavedScheduleUsesTheLocalPause() throws {
        let api = try scheduleAPI("schedule-editor-pause.invalid")
        defer { api.transport.retire() }
        let session = try OCSession(raw: ["id": "ses_one"])
        let trigger: OCValue = ["type": "every", "every": "1 day"]
        let item = try schedule(trigger)
        let paused = try schedule(trigger, status: "paused")
        let baseline = try #require(item.afterStatusChange(.pause, from: item, to: paused))
        var draft = OCScheduleDraft(item)
        draft.name = "Evening summary"
        let editor = OCScheduleEditor(api: api, session: session, item: item, statusBaseline: baseline,
                                      unsaved: .constant(draft), writing: .constant(false), problem: .constant(nil),
                                      cancel: {}, finish: { _ in })
        #expect(editor.currentItem == paused)
    }

    @MainActor @Test func aTimingEditChecksForAChangedTopLevelTimeZone() async throws {
        var raw = Self.row("aut_one")
        raw["tz"] = "America/New_York"
        let item = try OCScheduleItem(raw)
        var draft = OCScheduleDraft(item)
        draft.hour = 10
        raw["tz"] = "America/Los_Angeles"
        let newer = try OCScheduleItem(raw)
        let wire = try ScheduleSaveWire(rows: [raw])
        defer { wire.close() }
        wire.change { $0.writesAnswer = true }

        let problem = try #require(await wire.save(draft).submit(item, after: nil))
        #expect(problem.newer == newer)
        #expect(wire.server.writes.isEmpty)

        #expect(await wire.save(draft).submit(item, after: problem) == nil)
        #expect(wire.server.writes == ["PATCH"])
        #expect(wire.server.rows[0]["trigger"] == ["type": "cron", "cron": "0 10 * * 1-5", "tz": "America/Los_Angeles"])
    }

    @MainActor @Test func savingAgainKeepsTheNewerPromptDestination() async throws {
        let item = try schedule(["type": "every", "every": "1 day"])
        var draft = OCScheduleDraft(item)
        draft.prompt = "What needs me?"
        var raw = item.raw
        raw["action"]["to"] = ["session": "ses_one", "agent": "plan"]
        let newer = try OCScheduleItem(raw)
        let wire = try ScheduleSaveWire(rows: [raw])
        defer { wire.close() }

        #expect(await wire.save(draft).update(item, seen: nil) == .changed(newer))
        wire.change { $0.writesAnswer = true }
        #expect(await wire.save(draft).update(item, seen: newer) == .saved)
        #expect(wire.server.rows[0]["action"] == ["type": "prompt", "prompt": "What needs me?", "to": raw["action"]["to"]])
    }

    @MainActor @Test func aReplacementEditorCanRetryFromTheSharedSaveProblem() async throws {
        let item = try schedule(["type": "every", "every": "1 day"])
        var draft = OCScheduleDraft(item)
        draft.name = "Evening summary"
        var raw = item.raw
        raw["status"] = "paused"
        let wire = try ScheduleSaveWire(rows: [raw])
        defer { wire.close() }

        let problem = try #require(await wire.save(draft).submit(item, after: nil))
        #expect(problem.newer?.raw == raw)
        #expect(wire.server.writes.isEmpty)

        let unconfirmed = try #require(await wire.save(draft).submit(item, after: problem))
        #expect(unconfirmed.message == OCScheduleSave.unchanged)
        #expect(unconfirmed.newer == problem.newer)

        wire.change { $0.writesAnswer = true }
        #expect(await wire.save(draft).submit(item, after: unconfirmed) == nil)
        #expect(wire.server.writes == ["PATCH", "PATCH"])
        #expect(wire.server.rows[0]["status"] == "paused")
    }

    @MainActor @Test func aCronEditEnteredInAdvancedIsRecognizedAfterALostReply() async throws {
        let item = try schedule(["type": "cron", "cron": "0 9 * * 1-5", "tz": "America/New_York"])
        var draft = OCScheduleDraft(item)
        draft.frequency = .cron
        draft.cron = "0 10 * * 1-5"
        let wire = try ScheduleSaveWire(rows: [item.raw], landed: true)
        defer { wire.close() }

        #expect(await wire.save(draft).update(item, seen: nil) == .saved)
        #expect(wire.server.writes == ["PATCH"])
        #expect(wire.server.rows[0]["trigger"]["cron"] == "0 10 * * 1-5")
    }

    private func newDraft() -> OCScheduleDraft {
        var draft = OCScheduleDraft()
        draft.name = "Morning summary"
        draft.prompt = "What changed?"
        draft.timeZone = "America/New_York"
        return draft
    }

    private static func row(_ id: String) -> OCValue {
        ["id": .string(id), "sessionID": "ses_one", "name": "Morning summary", "status": "active",
         "trigger": ["type": "cron", "cron": "0 9 * * 1-5"],
         "action": ["type": "prompt", "prompt": "What changed?", "to": ["session": "ses_one"]]]
    }

    private func scheduleAPI(_ host: String) throws -> OCAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScheduleActionProtocol.self]
        let address = try #require(URL(string: "https://\(host)"))
        return try OCAPI(baseURL: address, token: "fixture-token", transport: URLSession(configuration: configuration))
    }

    private func schedule(_ trigger: OCValue, status: String = "active") throws -> OCScheduleItem {
        try OCScheduleItem(["id": "aut_one", "sessionID": "ses_one", "name": "Morning summary", "status": .string(status),
                            "trigger": trigger,
                            "action": ["type": "prompt", "prompt": "What changed?", "to": ["session": "ses_one"]]])
    }
}

private final class ScheduleActionProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let body: String
        switch (method, url.path) {
        case ("GET", "/api/experimental/automation/aut_one"):
            body = """
            {"data":{"id":"aut_one","sessionID":"ses_one","name":"Morning summary","status":"active",
              "trigger":{"type":"every","every":"1 day"},
              "action":{"type":"prompt","prompt":"What changed?","to":{"session":"ses_one"}}}}
            """
        case ("POST", "/api/experimental/automation/aut_one/pause"):
            body = """
            {"data":{"id":"aut_one","sessionID":"ses_one","name":"Morning summary","status":"paused",
              "trigger":{"type":"every","every":"1 day"},
              "action":{"type":"prompt","prompt":"What changed?","to":{"session":"ses_one"}}}}
            """
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// A server that loses the answer to a write, whether or not the write arrived.
@MainActor
private final class ScheduleSaveWire {
    struct Server: Sendable {
        var rows: [OCValue]
        var landed: Bool
        var dropReadsAfterWriteCount: Int?
        var writesAnswer = false
        var writes: [String] = []
    }

    private let host: String
    private let api: OCAPI

    var server: Server { ScheduleSaveProtocol.servers.withLock { $0[host]! } }

    init(rows: [OCValue] = [], landed: Bool = false, dropReadsAfterWriteCount: Int? = nil) throws {
        let host = "schedule-save-\(UUID().uuidString.lowercased()).invalid"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScheduleSaveProtocol.self]
        self.host = host
        api = try OCAPI(baseURL: #require(URL(string: "https://\(host)")), token: "fixture-token",
                        transport: URLSession(configuration: configuration))
        let server = Server(rows: rows, landed: landed, dropReadsAfterWriteCount: dropReadsAfterWriteCount)
        ScheduleSaveProtocol.servers.withLock { $0[host] = server }
    }

    func save(_ draft: OCScheduleDraft) -> OCScheduleSave {
        OCScheduleSave(draft: draft, api: api, sessionID: "ses_one")
    }

    func change(_ body: (inout Server) -> Void) {
        var server = self.server
        body(&server)
        ScheduleSaveProtocol.servers.withLock { [server] in $0[host] = server }
    }

    func close() {
        api.transport.retire()
        ScheduleSaveProtocol.servers.withLock { $0[host] = nil }
    }
}

private final class ScheduleSaveProtocol: URLProtocol {
    static let servers = Mutex<[String: ScheduleSaveWire.Server]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, let method = request.httpMethod else { return }
        let sent = body()
        let id = url.lastPathComponent
        let answer: OCValue? = Self.servers.withLock { servers in
            guard var server = servers[host] else { return nil }
            defer { servers[host] = server }
            if method == "GET" {
                if let count = server.dropReadsAfterWriteCount, server.writes.count >= count { return nil }
                if id == "automation" { return ["data": .array(server.rows)] }
                return server.rows.first { $0["id"].string == id }.map { ["data": $0] }
            }
            server.writes.append(method)
            guard server.landed || server.writesAnswer else { return nil }
            var row: OCValue = ["id": "aut_new", "status": "active"]
            let index = server.rows.firstIndex { $0["id"].string == id }
            if let index { row = server.rows[index] }
            for (key, value) in sent.object { row[key] = value }
            if let index { server.rows[index] = row } else { server.rows.append(row) }
            return server.writesAnswer ? ["data": row] : nil
        }
        guard let answer, let data = try? JSONEncoder().encode(answer),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> OCValue {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        }
        return (try? JSONDecoder().decode(OCValue.self, from: data)) ?? .null
    }
}

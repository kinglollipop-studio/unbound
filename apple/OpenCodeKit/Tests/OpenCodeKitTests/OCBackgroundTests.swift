import Foundation
import Observation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite("Morning brief and check-ins", .serialized)
struct OCBackgroundTests {
    @Test func readsTheServersSettings() throws {
        let state = try OCBackground(BackgroundWire.reply(BackgroundWire.stored, revision: 4))
        #expect(state.revision == 4)
        #expect(state.settings.briefTime == 480)
        #expect(state.settings.checkTimes == [630, 750, 930])
        #expect(state.settings.model == OCModelReference(providerID: "openai", modelID: "gpt-6.3-astra"))
        #expect(state.lastBrief == Date(timeIntervalSince1970: 1_790_000_000))
        #expect(state.lastCheck == nil)
        var broken = BackgroundWire.stored
        broken["checkTimes"] = ["10:30", "25:00"]
        #expect(throws: OCError.self) { try OCBackground(BackgroundWire.reply(broken, revision: 4)) }
    }

    @Test func sendsOnlyWhatChanged() throws {
        let old = try #require(OCBackground.Settings(BackgroundWire.stored))
        #expect(old.changes(from: old) == [:])
        var new = old
        new.briefTime = 7 * 60 + 5
        new.toggleCheck(at: 9)
        #expect(new.changes(from: old) == ["briefTime": "07:05", "checkTimes": ["09:30", "10:30", "12:30", "15:30"]])
        new = old
        new.model = nil
        #expect(new.changes(from: old) == ["model": .null])
        #expect(old.fallback == nil && old.textsOn == nil, "An older plugin has neither")
        var wire = BackgroundWire.stored
        wire["fallback"] = .null
        let newer = try #require(OCBackground.Settings(wire))
        #expect(newer.fallback == .off)
        new = newer
        new.fallback = .model(OCModelReference(providerID: "openai", modelID: "gpt-6.3-astra"))
        #expect(new.changes(from: newer) == ["fallback": "openai/gpt-6.3-astra"])
        #expect(newer.changes(from: new) == ["fallback": .null])
    }

    /// Background work never spends money, so accounts billed for each use aren't offered.
    @Test func knowsWhichProvidersChargeForEachUse() {
        func account(_ id: String, _ connection: OCValue) -> OCValue {
            ["id": .string(id), "name": .string(id), "methods": [], "connections": [connection]]
        }
        let found = OCProviderEntry.payPerUse(integrations: [
            account("openai", ["type": "credential", "id": "cred_1", "method": "oauth", "label": "Plan"]),
            account("anthropic", ["type": "credential", "id": "cred_2", "method": "key", "label": "Key"]),
            account("google", ["type": "env", "name": "GOOGLE_API_KEY"])
        ], providers: [["id": "openai"], ["id": "anthropic"], ["id": "gemini", "integrationID": "google"], ["id": "omlx"]])
        #expect(found == ["anthropic", "gemini"])
    }

    @Test @MainActor func hidesUnverifiedModelsAndRetriesBillingWithoutLosingTheSelection() async throws {
        BackgroundWire.state.withLock { $0 = .init(offersModels: true, billingUnavailable: true) }
        let editor = try BackgroundWire.editor()
        await editor.load()

        let chosen = try #require(editor.draft?.model)
        #expect(chosen.key == "openai/gpt-6.3-astra")
        #expect(editor.catalog?.displayName(chosen) == "Astra")
        #expect(editor.models.isEmpty)
        #expect(editor.issue != nil)

        BackgroundWire.state.withLock { $0.billingUnavailable = false }
        await editor.load()

        #expect(editor.models.map(\.id) == [chosen.key])
        #expect(editor.draft?.model == chosen)
        #expect(editor.issue == nil)
    }

    @Test func keepsCheckInTimesTheServerAccepts() throws {
        var settings = try #require(OCBackground.Settings(BackgroundWire.stored))
        settings.checkMinute = 15
        #expect(settings.checkTimes == [615, 735, 915])
        #expect(settings.checkHours == Array(8...22))
        settings.checkTimes = [390]
        #expect(settings.checkHours == [6] + Array(8...22))
        settings.toggleCheck(at: 6)
        #expect(settings.checkTimes == [390], "One time always stays")
        settings.checkTimes = (8..<20).map { $0 * 60 }
        #expect(!settings.canToggleCheck(at: 20))
        #expect(settings.canToggleCheck(at: 8))
    }

    @Test func quietHoursCanCrossMidnight() throws {
        var settings = try #require(OCBackground.Settings(BackgroundWire.stored))
        #expect(settings.isQuiet(23 * 60) && settings.isQuiet(0) && !settings.isQuiet(8 * 60))
        settings.quietStart = 12 * 60
        settings.quietEnd = 13 * 60
        #expect(settings.isQuiet(12 * 60) && !settings.isQuiet(13 * 60) && !settings.isQuiet(0))
        settings.quietOn = false
        #expect(!settings.isQuiet(12 * 60))
    }

    @Test func proactivePickerUsesTheServersWallClock() throws {
        var settings = try #require(OCBackground.Settings(BackgroundWire.stored))
        settings.timeZone = "America/New_York"
        let server = settings.scheduleCalendar
        let time = OCScheduleTiming.date(settings.briefTime / 60, settings.briefTime % 60, calendar: server)
        #expect(OCScheduleTiming.minutes(from: time, calendar: server) == 8 * 60)

        settings.timeZone = "America/Los_Angeles"
        let west = settings.scheduleCalendar
        #expect(OCScheduleTiming.minutes(from: time, calendar: west) == 5 * 60)
        let choice = try #require(west.date(byAdding: .minute, value: 25, to: time))
        #expect(OCScheduleTiming.minutes(from: choice, calendar: server) == 8 * 60 + 25)
        #expect(OCScheduleTiming.date(8, 0, calendar: west).timeIntervalSince(time) == 3 * 60 * 60)
    }

    @Test func quietHourExceptionsStayUnavailableOnOlderServers() throws {
        let old = try #require(OCBackground.Settings(BackgroundWire.stored))
        #expect(old.quietAllowQuestions == nil)
        #expect(old.quietAllowApprovals == nil)
        #expect(old.changes(from: old) == [:])

        var wire = BackgroundWire.stored
        wire["quietAllowQuestions"] = false
        let questionsOnly = try #require(OCBackground.Settings(wire))
        #expect(questionsOnly.quietAllowQuestions == false)
        #expect(questionsOnly.quietAllowApprovals == nil)
    }

    @Test func quietHourExceptionsSendOnlyTheirOwnChange() throws {
        var wire = BackgroundWire.stored
        wire["quietAllowQuestions"] = false
        wire["quietAllowApprovals"] = false
        let original = try #require(OCBackground.Settings(wire))
        var changed = original
        changed.quietAllowQuestions = true
        #expect(changed.changes(from: original) == ["quietAllowQuestions": true])
        #expect(original.changes(from: changed) == ["quietAllowQuestions": false])
        changed = original
        changed.quietAllowApprovals = true
        #expect(changed.changes(from: original) == ["quietAllowApprovals": true])
        #expect(original.changes(from: changed) == ["quietAllowApprovals": false])
        changed = original
        changed.quietOn = false
        #expect(changed.changes(from: original) == ["quietOn": false])
    }

    @Test func keepsQuietHoursOnWhenCatchUpIsUnavailable() throws {
        var wire = BackgroundWire.reply(BackgroundWire.stored, revision: 4)
        #expect(try OCBackground(wire).quietAlertsReady == nil)
        wire["quietAlertsReady"] = false
        let unavailable = try OCBackground(wire)
        #expect(unavailable.settings.quietOn)
        #expect(unavailable.quietAlertsReady == false)
        #expect(!unavailable.legacyQuietAlertsDisabled)

        var stored = BackgroundWire.stored
        stored["quietAlertsOn"] = false
        let legacy = try OCBackground(BackgroundWire.reply(stored, revision: 4))
        #expect(legacy.legacyQuietAlertsDisabled)
    }

    @Test func saysWhatHappensNext() throws {
        var settings = try #require(OCBackground.Settings(BackgroundWire.stored))
        func status(skip: (kind: OCBackground.Kind, problem: String)? = nil, schedulePaused: Bool = false) -> OCBriefStatus {
            OCBriefStatus(settings, next: .now, lastBrief: nil, lastCheck: nil, skip: skip, schedulePaused: schedulePaused)
        }
        #expect(status().title.hasPrefix("Next: "))
        #expect(status(skip: (.check, "Your plan is almost used up.")).title == "Last check-in skipped")
        #expect(status(skip: (.check, "Your plan is almost used up.")).warns)
        #expect(status(schedulePaused: true).action == .resume)
        settings.briefOn = false
        settings.checksOn = false
        #expect(status().title == "Nothing scheduled")
        settings.textsOn = false
        settings.watchOn = false
        #expect(status().title == "Nothing scheduled")
        settings.textsOn = true
        #expect(status().title == "On")
        #expect(status().detail == "Watching new texts.")
        settings.textsOn = false
        settings.watchOn = true
        #expect(status().title == "On")
        #expect(status().detail == "Watching stuck work.")
        settings.textsOn = true
        #expect(status().title == "On")
        #expect(status().detail == "Watching new texts and stuck work.")
        settings.paused = true
        #expect(status().action == .resume)
        settings.enabled = false
        settings.model = nil
        #expect(status().action == .turnOn)
        #expect(status().detail == "Choose a model below, then choose Turn on.")
    }

    @Test func explainsEveryServerReason() {
        #expect(OCBackground.problem("plan_limit") == "Your plan is almost used up.")
        #expect(OCBackground.problem("plan_usage_unknown:503") == "Your ChatGPT plan’s usage couldn’t be checked.")
        #expect(OCBackground.problem("model_pay_per_use:openai")?.contains("billed for each use") == true)
        #expect(OCBackground.problem("quiet_hours") == nil)
        #expect(OCBackground.explain("resume_in_scheduled_first:Check-in").hasPrefix("Check-in is paused."))
        #expect(OCBackground.explain("choose_a_local_model").contains("newer Proactive"))
        #expect(!OCBackground.explain("TypeError: x is undefined").contains("undefined"))
    }

    @Test func findsTheSchedulesTheSettingsManage() throws {
        let brief = try BackgroundWire.schedule("brief", state: .null)
        #expect(brief.background == .brief)
        #expect(brief.skipped == nil)
        let check = try BackgroundWire.schedule("check", state: ["kind": "check", "at": "2026-12-23T15:30:01.250Z", "skipped": "plan_limit"])
        #expect(check.background == .check)
        #expect(check.skipped?.at != nil)
        #expect(check.backgroundActivity(paused: false).hasSuffix("Your plan is almost used up."))
        #expect(check.backgroundActivity(paused: true) == "Paused.")
        var raw = brief.raw
        raw["action"] = ["type": "prompt", "prompt": "unbound_proactive_due \"brief\""]
        #expect(try OCScheduleItem(raw).background == nil)
        let texts = try OCScheduleItem(["id": "aut_texts", "sessionID": "ses_home", "name": "New texts", "status": "active",
                                        "trigger": ["type": "cron", "cron": "*/5 * * * *", "tz": "America/New_York"],
                                        "state": ["skipped": "plan_limit"],
                                        "action": ["type": "code", "code": "return await tools.unbound_proactive_texts({ step: \"start\" })"]])
        #expect(texts.background == .texts)
        #expect(texts.skipped == nil)
        var textsPrompt = texts.raw
        textsPrompt["action"] = ["type": "prompt", "prompt": "unbound_proactive_texts"]
        #expect(try OCScheduleItem(textsPrompt).background == nil)
    }

    @Test func nextRunRequiresKnownUnpausedSettings() throws {
        let stored = try BackgroundWire.schedule("brief", state: .null)
        var raw = stored.raw
        raw["nextDueAt"] = 1_790_000_600_000
        raw["lastRunAt"] = 1_790_000_000_000
        let brief = try OCScheduleItem(raw)
        #expect(brief.backgroundActivity(paused: false).hasPrefix("Next "))
        #expect(brief.backgroundActivity(paused: true) == "Paused.")
        let unknown = brief.backgroundActivity(paused: nil)
        #expect(unknown.hasPrefix("Last ran "))
        #expect(!unknown.contains("Next "))
    }

    @Test(arguments: [false, true])
    @MainActor func doneWaitsForTheDebouncedSave(refused: Bool) async throws {
        let reason = "settings_conflict"
        BackgroundWire.state.withLock { $0 = .init(refusal: refused ? reason : nil) }
        let editor = try BackgroundWire.editor()
        await editor.load()
        #expect(editor.canClose)
        editor.edit { $0.paused = true }
        #expect(!editor.canClose)
        #expect(BackgroundWire.state.withLock { $0.sent.isEmpty })
        try await finish(editor)
        #expect(editor.canClose)
        #expect(BackgroundWire.state.withLock { $0.settings["paused"].bool } == !refused)
        #expect(editor.issue == (refused ? OCBackground.explain(reason) : nil))
    }

    @Test @MainActor func managesPausedNewTextsWithoutShadowingBriefOrCheckIn() async throws {
        let earlier = 1_790_000_000_000
        let later = 1_790_000_600_000
        let pausedTexts: OCValue = [
            "id": "aut_texts", "sessionID": "ses_home", "name": "New texts", "status": "paused",
            "trigger": ["type": "cron", "cron": "*/5 * * * *", "tz": "America/New_York"],
            "nextDueAt": .number(Decimal(earlier)),
            "lastRunAt": .number(Decimal(later)),
            "state": .null,
            "action": ["type": "code", "code": "return await tools.unbound_proactive_texts({ step: \"start\" })"],
        ]
        let skippedBrief: OCValue = [
            "id": "aut_brief", "sessionID": "ses_home", "name": "Morning brief", "status": "active",
            "trigger": ["type": "cron", "cron": "0 8 * * *", "tz": "America/New_York"],
            "nextDueAt": .number(Decimal(later)),
            "lastRunAt": .number(Decimal(earlier)),
            "state": ["kind": "brief", "at": "2026-12-23T13:00:00.000Z", "skipped": "plan_limit"],
            "action": ["type": "code", "code": "return await tools.unbound_proactive_due({ kind: \"brief\" })"],
        ]
        BackgroundWire.state.withLock {
            $0 = .init(blockedModels: ["openai/gpt-6.3-astra": "plan_limit"], schedules: [pausedTexts, skippedBrief])
        }
        let editor = try BackgroundWire.editor()
        await editor.load()

        #expect(editor.pausedSchedules.map(\.id) == ["aut_texts"])
        #expect(editor.next == Date(timeIntervalSince1970: Double(later) / 1000))
        #expect(editor.skip?.kind == .brief)

        await editor.resume()
        #expect(editor.pausedSchedules.isEmpty)
        #expect(editor.next == Date(timeIntervalSince1970: Double(later) / 1000))
        #expect(editor.skip?.kind == .brief)
    }

    @Test func listsTimesInOneLine() {
        let words = OCScheduleTiming(cron: "30 10,12,15,17,20 * * *").summary
        #expect(words == OCScheduleTiming.clocks([630, 750, 930, 1050, 1230]))
        #expect(words != "Custom timing")
        #expect(words.contains(OCScheduleTiming.clock(20, 30)))
        #expect(OCScheduleTiming(cron: "30 10,99 * * *").summary == "Custom timing")
    }

    @Test @MainActor func savesTheLastOfSeveralQuickChanges() async throws {
        BackgroundWire.state.withLock { $0 = .init() }
        let editor = try BackgroundWire.editor()
        await editor.load()
        #expect(editor.draft?.briefTime == 480)
        editor.edit { $0.briefTime = 500 }
        editor.edit { $0.briefTime = 510 }
        try await finish(editor)
        let sent = BackgroundWire.state.withLock { $0.sent }
        #expect(sent == [["settings": ["briefTime": "08:30"], "expectedRevision": 4]])
        #expect(editor.state?.revision == 5)
        #expect(editor.state?.lastBrief != nil)
        #expect(editor.issue == nil)
    }

    @Test @MainActor func returnsToTheServersCopyWhenAChangeIsRefused() async throws {
        BackgroundWire.state.withLock { $0 = .init(refusal: "settings_conflict:6!=4") }
        let editor = try BackgroundWire.editor()
        await editor.load()
        editor.edit { $0.quietOn = false }
        try await finish(editor)
        #expect(editor.draft?.quietOn == true)
        #expect(editor.issue == OCBackground.explain("settings_conflict"))
    }

    @Test func aNewerChangeIsKeptOnTopOfTheServersCopy() throws {
        let server = try #require(OCBackground.Settings(BackgroundWire.stored))
        var wanted = server
        wanted.quietOn.toggle()
        #expect(server.applying(wanted, since: wanted) == server)
        var newer = wanted
        newer.briefTime = 510
        var expected = server
        expected.briefTime = 510
        #expect(server.applying(newer, since: wanted) == expected)
    }

    @Test @MainActor func clearsStaleModelAndFallbackProblemsWhenDraftIsReplaced() async throws {
        var initial = BackgroundWire.stored
        initial["fallback"] = .null
        let blocked = OCModelReference(providerID: "omlx", modelID: "qwen-unloaded")
        BackgroundWire.state.withLock {
            $0 = .init(settings: initial, blockedModels: [blocked.key: "model_not_loaded"], clearSameFallback: true)
        }
        let editor = try BackgroundWire.editor()
        await editor.load()

        // Selecting a blocked fallback records a fallback warning.
        editor.edit { $0.fallback = .model(blocked) }
        try await finish(editor)
        try await waitFor { editor.fallbackProblem != nil }
        #expect(editor.fallbackProblem == OCBackground.problem("model_not_loaded"))

        // Picking that same model as primary causes the server to clear fallback to None, clearing fallbackProblem.
        editor.edit { $0.model = blocked }
        try await finish(editor)
        #expect(editor.draft?.fallback == .off)
        #expect(editor.fallbackProblem == nil)

        // When a save picking a blocked model is refused, recover() reverts draft and clears the stale modelProblem.
        var fresh = BackgroundWire.stored
        fresh["fallback"] = .null
        BackgroundWire.state.withLock {
            $0 = .init(settings: fresh, refusal: "settings_conflict:6!=4", blockedModels: [blocked.key: "model_not_loaded"])
        }
        let recovering = try BackgroundWire.editor()
        await recovering.load()
        recovering.edit { $0.model = blocked }
        try await finish(recovering)
        #expect(recovering.draft?.model == OCModelReference(providerID: "openai", modelID: "gpt-6.3-astra"))
        #expect(recovering.modelProblem == nil)
    }

    @Test @MainActor func resumeClearsStaleIssueAndIgnoresConcurrentDoubleTap() async throws {
        let pausedCheck: OCValue = [
            "id": "aut_check", "sessionID": "ses_home", "name": "Check-in", "status": "paused",
            "trigger": ["type": "cron", "cron": "30 10,12 * * *", "tz": "America/New_York"],
            "state": .null,
            "action": ["type": "code", "code": "return await tools.unbound_proactive_due({ kind: \"check\" })"],
        ]
        BackgroundWire.state.withLock {
            $0 = .init(refusal: "resume_in_scheduled_first:Check-in", schedules: [pausedCheck])
        }
        let editor = try BackgroundWire.editor()
        await editor.load()
        #expect(editor.pausedSchedules.count == 1)

        // Trigger the stale banner while settings.paused is already false.
        editor.edit { $0.briefTime = 500 }
        try await finish(editor)
        #expect(editor.issue == OCBackground.explain("resume_in_scheduled_first:Check-in"))

        // Concurrent double-tap on Resume only executes once and clears the stale banner.
        async let first: Void = editor.resume()
        async let second: Void = editor.resume()
        _ = await (first, second)
        #expect(editor.issue == nil)
        #expect(editor.pausedSchedules.isEmpty)
        #expect(BackgroundWire.state.withLock { $0.resumeCalls } == 1)
    }

    @Test @MainActor func lateLoadDoesNotOverwriteNewerSavedRevision() async throws {
        BackgroundWire.state.withLock { $0 = .init() }
        let editor = try BackgroundWire.editor()
        await editor.load()
        #expect(editor.state?.revision == 4 && editor.draft?.quietOn == true)

        // Start a slow refresh returning revision 4 while an edit saves revision 5.
        BackgroundWire.state.withLock { $0.holdNextReply = "getBackground" }
        let reload = Task { await editor.load() }
        defer { BackgroundWire.releaseReply() }
        try await waitFor { BackgroundWire.state.withLock { $0.heldReply != nil } }
        editor.edit { $0.quietOn = false }
        try await finish(editor)
        BackgroundWire.releaseReply()
        await reload.value

        #expect(editor.state?.revision == 5)
        #expect(editor.draft?.quietOn == false)
    }

    @Test @MainActor func anEditDuringTheQueuedRefreshUsesTheRefreshedRevision() async throws {
        BackgroundWire.state.withLock { $0 = .init(timeZoneAfterWrite: "America/Los_Angeles") }
        let editor = try BackgroundWire.editor()
        await editor.load()
        #expect(editor.draft?.timeZone == "America/New_York")

        let catalogs = OCCatalogChanges()
        let directory = try #require(editor.session.directory)
        let before = OCCatalogChanges.scheduleRead(in: directory, catalogs: catalogs, active: true)
        BackgroundWire.state.withLock { $0.holdNextReply = "updateBackground" }
        defer { BackgroundWire.releaseReply() }
        editor.edit { $0.briefTime = 510 }
        try await waitFor { BackgroundWire.state.withLock { $0.heldReply != nil } }
        #expect(editor.saving)
        #expect(catalogs.enqueue("rpc.unbound.proactive.updated", directory: nil, data: ["reason": "background_settings"]))
        catalogs.publish()
        #expect(OCCatalogChanges.scheduleRead(in: directory, catalogs: catalogs, active: true) != before)
        await editor.load()
        BackgroundWire.releaseReply()
        BackgroundWire.state.withLock { $0.holdNextReply = "getBackground" }

        try await waitFor { BackgroundWire.state.withLock { $0.heldReply != nil } }
        #expect(editor.state?.revision == 5)
        #expect(!editor.canClose)
        editor.edit { $0.briefTime = 525 }
        BackgroundWire.releaseReply()
        try await finish(editor)

        #expect(BackgroundWire.state.withLock { $0.sent } == [
            ["settings": ["briefTime": "08:30"], "expectedRevision": 4],
            ["settings": ["briefTime": "08:45"], "expectedRevision": 6],
        ])
        #expect(editor.state?.revision == 7)
        #expect(editor.draft?.scheduleCalendar.timeZone.identifier == "America/Los_Angeles")
        #expect(editor.draft?.briefTime == 525)
        #expect(editor.issue == nil)
    }

    @Test @MainActor func queuedRefreshKeepsTheServersBriefTimeAndSettlesAMatchingRetry() async throws {
        BackgroundWire.state.withLock { $0 = .init() }
        let editor = try BackgroundWire.editor(pause: .zero)
        await editor.load()

        editor.edit { $0.briefTime = 510 }
        BackgroundWire.state.withLock {
            $0.settings["briefTime"] = "09:00"
            $0.revision = 5
        }
        await editor.load()
        await settleSave(editor)

        #expect(BackgroundWire.state.withLock { $0.sent.isEmpty })
        #expect(editor.state?.revision == 5)
        #expect(editor.draft?.briefTime == 540)
        #expect(editor.issue == OCBackground.explain("settings_conflict"))

        editor.edit { $0.briefTime = 510 }
        BackgroundWire.state.withLock {
            $0.settings["briefTime"] = "08:30"
            $0.revision = 6
        }
        await editor.load()
        await settleSave(editor)

        #expect(BackgroundWire.state.withLock { $0.sent.isEmpty })
        #expect(editor.state?.revision == 6 && editor.draft?.briefTime == 510)
        #expect(editor.issue == nil)
    }

    @Test @MainActor func queuedRefreshKeepsPauseDespiteAConflictingBriefTime() async throws {
        BackgroundWire.state.withLock { $0 = .init() }
        let editor = try BackgroundWire.editor(pause: .zero)
        await editor.load()
        editor.edit {
            $0.briefTime = 510
            $0.paused = true
        }
        BackgroundWire.state.withLock {
            $0.settings["briefTime"] = "09:00"
            $0.revision = 5
        }
        await editor.load()
        await settleSave(editor)

        #expect(BackgroundWire.state.withLock { $0.sent } == [["settings": ["paused": true], "expectedRevision": 5]])
        #expect(editor.draft?.briefTime == 540 && editor.draft?.paused == true)
        #expect(editor.issue == OCBackground.explain("settings_conflict"))
    }

    @Test func quietExceptionEditsSurviveASaveOnlyWhileSupported() throws {
        let older = try #require(OCBackground.Settings(BackgroundWire.stored))
        var before = older
        before.quietAllowQuestions = false
        before.quietAllowApprovals = false
        var edited = before
        edited.quietAllowQuestions = true
        edited.quietAllowApprovals = true
        #expect(before.applying(edited, since: before) == edited)
        #expect(older.applying(edited, since: before) == older)
    }

    @Test(arguments: [30, 15])
    @MainActor func queuedRefreshCombinesIndependentCheckInEdits(serverMinute: Int) async throws {
        BackgroundWire.state.withLock { $0 = .init() }
        let editor = try BackgroundWire.editor(pause: .zero)
        await editor.load()

        editor.edit {
            $0.toggleCheck(at: 10)
            $0.toggleCheck(at: 9)
        }
        let serverTimes = [10, 12, 17].map { $0 * 60 + serverMinute }
        BackgroundWire.state.withLock {
            $0.settings["checkTimes"] = BackgroundWire.times(serverTimes)
            $0.revision = 5
        }
        await editor.load()
        await settleSave(editor)

        let combined = [9, 12, 17].map { $0 * 60 + serverMinute }
        let expected: OCValue = ["settings": ["checkTimes": BackgroundWire.times(combined)], "expectedRevision": 5]
        #expect(BackgroundWire.state.withLock { $0.sent } == [expected])
        #expect(editor.draft?.checkTimes == combined)
        #expect(editor.issue == nil)
    }

    struct CheckInEdit: Sendable {
        let initial: OCValue
        let remote: OCValue
        let hour: Int
        var minute: Int? = nil
    }

    @Test(arguments: [
        CheckInEdit(initial: ["10:30", "12:30"], remote: ["10:15", "12:15"], hour: 15, minute: 45),
        .init(initial: ["10:30", "12:30"], remote: ["10:30"], hour: 10),
        .init(initial: BackgroundWire.times((8..<19).map { $0 * 60 }),
              remote: BackgroundWire.times((8..<20).map { $0 * 60 }), hour: 20),
        .init(initial: ["10:30", "12:30"], remote: ["10:30", "12:30", "12:30"], hour: 10),
    ])
    @MainActor func queuedRefreshRejectsIncompatibleCheckInHours(_ edit: CheckInEdit) async throws {
        BackgroundWire.state.withLock {
            $0 = .init()
            $0.settings["checkTimes"] = edit.initial
        }
        let editor = try BackgroundWire.editor(pause: .zero)
        await editor.load()

        editor.edit {
            $0.toggleCheck(at: edit.hour)
            if let minute = edit.minute { $0.checkMinute = minute }
        }
        BackgroundWire.state.withLock {
            $0.settings["checkTimes"] = edit.remote
            $0.revision = 5
        }
        await editor.load()
        await settleSave(editor)

        #expect(BackgroundWire.state.withLock { $0.sent.isEmpty })
        #expect(editor.state?.revision == 5 && editor.draft == editor.state?.settings)
        #expect(editor.issue == OCBackground.explain("settings_conflict"))
    }

    @Test @MainActor func queuedRefreshReadsSchedulesOnce() async throws {
        let schedule = try BackgroundWire.schedule("brief", state: .null)
        for settingsUnavailable in [false, true] {
            BackgroundWire.state.withLock { $0 = .init() }
            let editor = try BackgroundWire.editor(pause: .zero)
            await editor.load()
            try #require(editor.draft?.briefTime == 480)

            // Start the save loop with no write left to send.
            editor.edit { $0.briefTime = 510 }
            editor.edit { $0.briefTime = 480 }
            BackgroundWire.state.withLock {
                $0.settingsUnavailable = settingsUnavailable
                $0.schedules = [schedule.raw]
            }
            await editor.load()
            await settleSave(editor)

            #expect(BackgroundWire.state.withLock { $0.scheduleReads } == 2, "One initial read and one refresh")
            #expect(BackgroundWire.state.withLock { $0.sent.isEmpty })
            #expect(editor.schedules.map(\.id) == [schedule.id])
            #expect(editor.unavailable == settingsUnavailable)
            #expect(editor.canClose)
        }
    }

    @Test @MainActor func lateScheduleRefreshDoesNotBringBackAPauseAfterResume() async throws {
        var paused = try BackgroundWire.schedule("check", state: .null).raw
        paused["status"] = "paused"
        BackgroundWire.state.withLock { $0 = .init(schedules: [paused]) }
        let editor = try BackgroundWire.editor()
        await editor.load()
        #expect(editor.draft?.paused == false)
        #expect(editor.pausedSchedules.map(\.id) == ["aut_check"])

        BackgroundWire.state.withLock { $0.holdNextReply = "automation" }
        let refresh = Task { await editor.load() }
        defer { BackgroundWire.releaseReply() }
        try await waitFor { BackgroundWire.state.withLock { $0.heldReply != nil } }
        await editor.resume()
        #expect(editor.schedules.map(\.status) == ["active"])

        BackgroundWire.releaseReply()
        await refresh.value
        #expect(editor.schedules.map(\.status) == ["active"])
    }

    @MainActor private func settleSave(_ editor: OCBackgroundEditor) async {
        await withCheckedContinuation { (settled: CheckedContinuation<Void, Never>) in
            guard editor.saving else {
                settled.resume()
                return
            }
            withObservationTracking { _ = editor.saving } onChange: { settled.resume() }
        }
    }

    @MainActor private func finish(_ editor: OCBackgroundEditor) async throws {
        for _ in 0..<500 where editor.saving { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!editor.saving)
    }

    @MainActor private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }
}

private final class BackgroundWire: URLProtocol {
    static let stored: OCValue = [
        "enabled": true, "paused": false, "model": "openai/gpt-6.3-astra", "timeZone": "America/New_York",
        "briefOn": true, "briefTime": "08:00", "checksOn": true, "checkTimes": ["10:30", "12:30", "15:30"],
        "quietOn": true, "quietStart": "23:00", "quietEnd": "08:00",
    ]

    struct State: Sendable {
        var settings = BackgroundWire.stored
        var revision = 4
        var refusal: String?
        var sent: [OCValue] = []
        var blockedModels: [String: String] = [:]
        var clearSameFallback = false
        var schedules: [OCValue] = []
        var scheduleReads = 0
        var resumeCalls = 0
        var holdNextReply: String?
        var heldReply: HeldReply?
        var settingsUnavailable = false
        var offersModels = false
        var billingUnavailable = false
        var timeZoneAfterWrite: String?
    }
    static let state = Mutex(State())

    struct HeldReply: @unchecked Sendable {
        let source: BackgroundWire
        let result: OCValue?

        func release() { source.respond(result) }
    }

    static func releaseReply() {
        let held = state.withLock { state in
            defer {
                state.holdNextReply = nil
                state.heldReply = nil
            }
            return state.heldReply
        }
        held?.release()
    }

    static func reply(_ settings: OCValue, revision: Int) -> OCValue {
        ["revision": .number(Decimal(revision)), "settings": settings, "lastRun": ["brief": 1_790_000_000_000], "quietNow": false]
    }

    static func times(_ minutes: [Int]) -> OCValue {
        .array(minutes.map { .string(OCBackground.Settings.stored($0)) })
    }

    static func schedule(_ kind: String, state: OCValue) throws -> OCScheduleItem {
        try OCScheduleItem(["id": .string("aut_" + kind), "sessionID": "ses_home", "name": "Check-in", "status": "active",
                            "trigger": ["type": "cron", "cron": "30 10,12 * * *", "tz": "America/New_York"], "state": state,
                            "action": ["type": "code", "code": .string("return await tools.unbound_proactive_due({ kind: \"\(kind)\" })")]])
    }

    @MainActor static func editor(pause: Duration = .milliseconds(20)) throws -> OCBackgroundEditor {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BackgroundWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://background.invalid")), token: "fixture",
                            transport: URLSession(configuration: configuration))
        let session = try OCSession(raw: ["id": "ses_home", "title": "Everything", "location": ["directory": "/fixture"]])
        return OCBackgroundEditor(api: api, session: session, pause: pause)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let input = (body().flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) } ?? .null)["input"]
        let reply: OCValue? = Self.state.withLock { state in
            if state.offersModels {
                let location: OCValue = ["directory": "/fixture"]
                switch url.path {
                case "/api/model": return ["location": location, "data": [
                    ["providerID": "openai", "id": "gpt-6.3-astra", "name": "Astra", "enabled": true],
                    ["providerID": "anthropic", "id": "claude", "enabled": true]
                ]]
                case "/api/agent": return ["location": location, "data": []]
                case "/api/model/default": return ["location": location, "data": .null]
                case "/api/provider": return ["data": [["id": "openai"], ["id": "anthropic"]]]
                case "/api/integration":
                    guard !state.billingUnavailable else { return nil }
                    return ["data": [["id": "anthropic", "name": "Anthropic", "methods": [], "connections": [
                        ["type": "credential", "id": "cred_1", "method": "key", "label": "Key"]
                    ]]]]
                default: break
                }
            }
            if url.path == OCScheduleItem.path {
                state.scheduleReads += 1
                return ["data": .array(state.schedules)]
            }
            if url.path.hasPrefix(OCScheduleItem.path + "/") {
                let parts = url.path.dropFirst((OCScheduleItem.path + "/").count).split(separator: "/").map(String.init)
                if parts.count == 1, let row = state.schedules.first(where: { $0["id"].string == parts[0] }) {
                    return ["data": row]
                }
                if parts.count == 2, parts[1] == "resume",
                   let index = state.schedules.firstIndex(where: { $0["id"].string == parts[0] }) {
                    state.resumeCalls += 1
                    state.schedules[index]["status"] = "active"
                    return ["data": state.schedules[index]]
                }
            }
            switch url.lastPathComponent {
            case "getBackground":
                guard !state.settingsUnavailable else { return nil }
                return ["output": Self.reply(state.settings, revision: state.revision)]
            case "checkBackgroundModel":
                let key = input["model"].string ?? ""
                if let reason = state.blockedModels[key] { return ["output": ["blocked": .string(reason)]] }
                return ["output": [:]]
            case "updateBackground":
                state.sent.append(input)
                if let refusal = state.refusal { return ["output": ["ok": false, "error": .string(refusal)]] }
                guard input["expectedRevision"].int == state.revision else {
                    return ["output": ["ok": false, "error": "settings_conflict"]]
                }
                for (key, value) in input["settings"].object { state.settings[key] = value }
                if state.clearSameFallback, state.settings["fallback"] == state.settings["model"] {
                    state.settings["fallback"] = .null
                }
                state.revision += 1
                let saved: OCValue = ["ok": true, "revision": .number(Decimal(state.revision)), "settings": state.settings]
                if let zone = state.timeZoneAfterWrite {
                    state.settings["timeZone"] = .string(zone)
                    state.revision += 1
                    state.timeZoneAfterWrite = nil
                }
                return ["output": saved]
            case "automation": return ["data": .array(state.schedules)]
            default: return nil
            }
        }
        let held = Self.state.withLock { state in
            guard state.holdNextReply == url.lastPathComponent else { return false }
            state.holdNextReply = nil
            state.heldReply = HeldReply(source: self, result: reply)
            return true
        }
        if !held { respond(reply) }
    }

    private func respond(_ reply: OCValue?) {
        guard let url = request.url, let bytes = try? JSONEncoder().encode(reply ?? [:]),
              let response = HTTPURLResponse(url: url, statusCode: reply == nil ? 404 : 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data? {
        guard let stream = request.httpBodyStream else { return request.httpBody }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return count < 0 ? nil : data }
            data.append(buffer, count: count)
        }
    }
}

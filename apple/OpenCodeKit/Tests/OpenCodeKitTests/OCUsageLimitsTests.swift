import Foundation
import Testing
@testable import OpenCodeKit

private func plan(_ extra: [String: OCValue] = [:]) throws -> OCPlanUsage {
    try #require(OCPlanUsage(.object(["provider": "openai", "name": "ChatGPT", "readable": true].merging(extra) { $1 })))
}

private func window(_ values: [String: OCValue]) throws -> OCPlanUsage.Window {
    try #require(OCPlanUsage.Window(.object(["id": "week", "label": "Weekly"].merging(values) { $1 })))
}

@Test func settingsShowsTheClosestKnownAllowanceAsRemaining() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let unknown: OCValue = ["provider": "unknown", "name": "Unknown", "windows": [
        ["id": "missing", "percent": .null], ["id": "expired", "percent": 100, "resetAt": 1_798_054_189_000],
    ]]
    let metered: OCValue = ["provider": "openai", "name": "ChatGPT", "windows": [
        ["id": "week", "percent": 39], ["id": "day", "percent": .number(99.6)],
    ]]
    let reached: OCValue = ["provider": "other", "name": "Other", "windows": [["id": "day", "reached": true]]]
    let empty = try #require(OCUsageLimits(["providers": .array([unknown])]))
    let available = try #require(OCUsageLimits(["providers": .array([unknown, metered])]))
    let exhausted = try #require(OCUsageLimits(["providers": .array([metered, reached])]))
    #expect(empty.summary(now: now, remaining: true) == nil)
    #expect(available.summary(now: now, remaining: true) == "ChatGPT · 1% left")
    #expect(available.summary(now: now) == "ChatGPT · 99% used")
    #expect(exhausted.summary(now: now, remaining: true) == "Other · 0% left")
}

@Test func usageIsReadFromThePlugin() throws {
    let limits = try #require(OCUsageLimits(["alerts": false, "providers": [
        ["provider": "openai", "name": "ChatGPT", "readable": true, "usedBy": ["Astra", "Sol"],
         "windows": [["id": "week", "label": "Weekly", "percent": 83, "reached": false, "resetAt": 1_798_322_345_000]],
         "credits": ["has": true, "left": .number(2247.61)], "checkedAt": 1_798_054_190_000],
    ]]))
    let plan = try #require(limits.plans.first)
    #expect(!limits.alerts && plan.usedBy == "Used by Astra and Sol")
    #expect(plan.windows.first?.amount == "83% used" && plan.windows.first?.level == .normal)
    #expect(plan.note == "2,248 purchased credits left")
    #expect(limits.checkedAt == Date(timeIntervalSince1970: 1_798_054_190))
    #expect(OCUsageLimits(["error": "no"]) == nil)
}

@Test func trustedClaudeAccountsKeepTheirOwnWindowsAndReadingTimes() throws {
    let limits = try #require(OCUsageLimits(["providers": [
        ["provider": "claude-agent", "name": "Claude", "readable": true, "accounts": [
            ["id": "claude-1", "ordinal": 1, "state": "reached", "checkedAt": 1_798_054_190_000,
             "windows": [["id": "5h", "percent": .null, "reached": true, "resetAt": 1_798_322_345_000]]],
            ["id": "claude-2", "ordinal": 2, "state": "stale", "checkedAt": .null,
             "windows": [["id": "week", "percent": 38]]],
        ], "windows": [["id": "5h", "percent": 100, "reached": true]]],
        ["provider": "openai", "name": "ChatGPT", "windows": [["id": "week", "percent": 21]]],
    ]]))
    let claude = try #require(limits.plans.first)
    let accounts = try #require(claude.accounts)
    #expect(accounts.map(\.id) == ["claude-1", "claude-2"])
    #expect(accounts.map(\.ordinal) == [1, 2])
    #expect(accounts.map(\.state) == [.reached, .stale])
    #expect(accounts.first?.checkedAt == Date(timeIntervalSince1970: 1_798_054_190))
    #expect(accounts.last?.checkedAt == nil)
    #expect(accounts.first?.windows.first?.amount == "Used up")
    #expect(accounts.first?.windows.first?.resetsAt == Date(timeIntervalSince1970: 1_798_322_345))
    #expect(accounts.last?.windows.first?.percent == 38)
    #expect(claude.windows.isEmpty)
    #expect(limits.claudeAccounts.map(\.id) == ["claude-1", "claude-2"])
    #expect(claude.note == nil)
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    #expect(limits.summary(now: now) == "Claude · Account 1 · Used up")
    #expect(limits.summary(now: now, remaining: true) == "Account 1 · 0% left")
    #expect(limits.checkedAt == now)
    #expect(limits.summary(now: now.addingTimeInterval(7_201)) == "ChatGPT · 21% used")
    #expect(limits.summary(now: now.addingTimeInterval(7_201), remaining: true) == "ChatGPT · 79% left")
}

@Test func legacyClaudeAndOtherProvidersKeepPlanWindows() throws {
    let windows: OCValue = [["id": "week", "percent": 25]]
    let limits = try #require(OCUsageLimits(["providers": [
        ["provider": "claude-agent", "name": "Claude", "windows": windows],
        ["provider": "openai", "name": "ChatGPT", "windows": windows, "accounts": []],
    ]]))
    #expect(limits.plans.allSatisfy { $0.accounts == nil })
    #expect(limits.claudeAccounts.isEmpty)
    #expect(limits.plans.map { $0.windows.first?.amount } == ["25% used", "25% used"])
}

@Test func claudeProjectAttributionHonorsChatChoiceAndOmitsUnconfirmedFolders() throws {
    func project(_ id: String, folder: String = "/known", model: OCValue = .null,
                 agent: OCValue = .null, extras: [String: OCValue] = [:]) throws -> OCSession {
        try OCSession(raw: .object(["id": .string(id), "title": .string(id), "model": model, "agent": agent,
            "location": ["directory": .string(folder)], "metadata": ["unbound.sidebar": ["project": true]]]
            .merging(extras) { _, extra in extra }))
    }
    let first: OCValue = ["providerID": "claude-agent", "id": "primary"]
    let second: OCValue = ["providerID": "claude-agent", "id": "secondary"]
    let rotation: OCValue = ["providerID": "claude-agent", "id": "rotating"]
    let paid: OCValue = ["providerID": "claude-agent", "id": "paid"]
    let unpinned: OCValue = ["providerID": "claude-agent", "id": "unpinned"]
    let variantDefault: OCValue = ["providerID": "claude-agent", "id": "default-effort"]
    func enabled(_ model: OCValue, _ settings: OCValue, _ extra: [String: OCValue] = [:]) -> OCValue {
        .object(model.object.merging(["enabled": true, "settings": settings, "package": "aisdk:@opencode/claude-agent"]) { _, new in new }
            .merging(extra) { _, new in new })
    }
    let rows = [enabled(first, ["configDir": "~/.claude"], ["variants": [
        ["id": "high", "settings": ["configDir": "~/.claude-1"]],
        ["id": "other", "settings": ["apiKey": "fixture-placeholder"]],
    ]]), enabled(second, ["configDir": "~/.claude-1"]), enabled(rotation, ["configDir": ["~/.claude", "~/.claude-1"]]),
        enabled(paid, ["configDir": "~/.claude", "baseURL": "https://fixture.invalid"]), enabled(unpinned, [:]),
        enabled(variantDefault, ["configDir": "~/.claude"], ["experimental": ["defaultVariant": "high"],
            "variants": [["id": "high", "settings": ["configDir": "~/.claude-1"]]]])]
    let known = OCModelCatalog(models: rows.compactMap(OCModelOption.init(native:)), agents: [
        try #require(OCModelAgent(native: ["id": "coordinator", "mode": "primary", "model": first])),
    ], nativeDefault: nil)
    let sessions = try [project("Assigned", model: second, agent: "coordinator"),
                        project("Inherited", agent: "coordinator"),
                        project("Cold", folder: "/cold", model: second),
                        project("Paid", model: paid),
                        project("Unpinned", model: unpinned),
                        project("Effort", model: ["providerID": "claude-agent", "id": "primary", "variant": "high"]),
                        project("Other effort", model: ["providerID": "claude-agent", "id": "primary", "variant": "other"]),
                        project("Default effort", model: variantDefault),
                        project("Rotating", model: rotation, agent: "coordinator"),
                        project("Other", model: ["providerID": "other", "id": "main"], agent: "coordinator"),
                        project("Task", model: second, extras: ["parentID": "Assigned"])]
    #expect(OCClaudeProjectUsage.projects(sessions, projectIDs: [], catalogs: ["/known": known]) == [
        "claude-1": ["Default effort", "Inherited"], "claude-2": ["Assigned", "Effort"],
    ])
}

@Test @MainActor func aModelChangeInvalidatesClaudeProjectEvidenceAndRejectsAnOldRead() {
    let changes = OCCatalogChanges()
    let catalog = OCModelCatalog(models: [], agents: [], nativeDefault: nil)
    let revision = changes.claudeModelRevision
    changes.rememberClaudeModels(catalog, credential: "cred_fixture", in: "/project", readAt: revision)
    #expect(changes.claudeProjectModels["/project"]?.catalog == catalog)
    #expect(changes.enqueue("config.updated", directory: "/config"))
    changes.rememberClaudeModels(catalog, credential: "cred_fixture", in: "/project", readAt: revision)
    #expect(changes.claudeProjectModels.isEmpty)
    changes.publish()

    let fresh = changes.claudeModelRevision
    changes.rememberClaudeModels(catalog, credential: "cred_fixture", in: "/project", readAt: fresh)
    changes.rememberClaudeModels(catalog, credential: "cred_fixture", in: "/other", readAt: fresh)
    changes.forgetClaudeModels(in: "/project")
    changes.rememberClaudeModels(catalog, credential: "cred_fixture", in: "/project", readAt: fresh)
    #expect(Set(changes.claudeProjectModels.keys) == ["/other"])
}

@Test func combinedClaudeReadingExpiresWithoutInventingAnAccount() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let legacy = try plan(["provider": "claude-agent", "checkedAt": 1_798_054_190_000,
                           "windows": [["id": "week", "label": "Weekly", "percent": 34]]])
    #expect(legacy.claudeCombinedWindows(now: now).map(\.amount) == ["34% used"])
    #expect(legacy.claudeCombinedWindows(now: now.addingTimeInterval(7_201)).isEmpty)
    #expect(legacy.accounts == nil)
}

@Test func failedFirstClaudeUsageReadCanRecoverWithoutASetupState() throws {
    let request = OCClaudeAccountReads.Request(access: .init(server: UUID(), directory: "/fixture", credential: "cred_fixture",
                                                            revision: 0), update: 0, retry: 0)
    var reads = OCClaudeAccountReads()
    #expect(reads.visible(for: request.access) == nil)
    reads.finish(nil, requested: request, current: request)
    #expect(reads.visible(for: request.access)?.failed == true)
    let account = try #require(OCPlanUsage.Account(["id": "claude-1", "ordinal": 1]))
    reads.finish([account], requested: request, current: request)
    #expect(reads.visible(for: request.access)?.failed == false)
    #expect(reads.visible(for: request.access)?.accounts == [account])
}

@Test func aSingleReportedClaudeAccountUsesItsSavedNameAndNeverTheAggregate() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let names = OCClaudeAccountNames(["providers": ["claude-agent": ["settings": ["unboundAccountNames": [
        "claude-1": "Personal", "claude-2": "Studio",
    ]]]]])
    let limits = try #require(OCUsageLimits(["providers": [["provider": "claude-agent", "name": "Claude",
        "windows": [["id": "5h", "percent": 100, "reached": true]],
        "accounts": [["id": "claude-2", "ordinal": 2, "state": "ok", "checkedAt": 1_798_054_190_000,
                      "windows": [["id": "5h", "percent": 34]]]],
    ]]]))
    #expect(limits.claudeAccounts.map(\.id) == ["claude-2"])
    #expect(limits.summary(now: now) == "Claude · Account 2 · 34% used")
    #expect(limits.summary(accountNames: names, now: now) == "Claude · Studio · 34% used")
}

@Test func theSummaryCountsEachClaudeAccountAtALimitOnce() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let full: OCValue = [["id": "5h", "reached": true], ["id": "week", "percent": 100, "reached": true]]
    let limits = try #require(OCUsageLimits(["providers": [["provider": "claude-agent", "name": "Claude",
        "accounts": [
            ["id": "claude-2", "ordinal": 2, "state": "reached", "checkedAt": 1_798_054_190_000, "windows": full],
            ["id": "claude-1", "ordinal": 1, "state": "reached", "checkedAt": 1_798_054_190_000, "windows": full],
        ],
    ]]]))
    #expect(limits.claudeAccounts.map(\.id) == ["claude-1", "claude-2"])
    #expect(limits.summary(now: now) == "Plans at a limit: 2")
}

@Test func accountMetersIgnoreExpiredUnverifiedAndStaleWindows() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let account = try #require(OCPlanUsage.Account(["id": "claude-1", "ordinal": 1, "state": "reached",
        "checkedAt": 1_798_054_190_000,
        "windows": [["id": "5h", "percent": 100, "reached": true, "resetAt": 1_798_054_190_000],
                    ["id": "week", "percent": 35], ["id": "missing", "percent": .null]],
    ]))
    #expect(account.displayWindows(now: now.addingTimeInterval(-1)).map(\.id) == ["5h", "week"])
    #expect(account.displayWindows(now: now).map(\.id) == ["week"])
    #expect(account.displayWindows(now: now.addingTimeInterval(7_200)).map(\.id) == ["week"])
    #expect(account.isStale(now: now.addingTimeInterval(7_201)))
    #expect(account.displayWindows(now: now.addingTimeInterval(7_201)).isEmpty)
    for state in ["ok", "unknown"] {
        let unread = try #require(OCPlanUsage.Account(["id": "claude-2", "ordinal": 2, "state": .string(state),
            "windows": [["id": "week", "percent": 35]],
        ]))
        #expect(unread.displayWindows(now: now).isEmpty)
    }
    let stale = try #require(OCPlanUsage.Account(["id": "claude-2", "ordinal": 2, "state": "stale",
        "checkedAt": 1_798_054_190_000, "windows": [["id": "week", "percent": 35]],
    ]))
    #expect(stale.displayWindows(now: now).isEmpty)
}

@Test func anUnknownAccountSummaryDoesNotHideTheCurrentSonnetWindow() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let account = try #require(OCPlanUsage.Account(["id": "claude-1", "ordinal": 1, "state": "unknown",
        "checkedAt": 1_798_054_190_000,
        "windows": [["id": "week", "percent": 100, "reached": true, "resetAt": 1_798_054_190_000],
                    ["id": "week:sonnet", "percent": 0, "resetAt": 1_798_057_790_000],
                    ["id": "unknown", "percent": .null]],
    ]))
    #expect(account.displayWindows(now: now).map(\.id) == ["week:sonnet"])
    #expect(account.displayWindows(now: now).first?.amount == "0% used")
}

@Test func claudeMetersRequireTheActiveHostConnectionAndAnAvailableProvider() throws {
    let offered: OCValue = ["type": "external", "id": "claude-login"]
    let host: OCValue = ["type": "credential", "id": "cred_host", "method": "external"]
    let key: OCValue = ["type": "credential", "id": "cred_key", "method": "key"]
    let needsSignIn: OCValue = [
        "type": "credential", "id": "cred_signed_out", "method": "external", "status": ["status": "needs_auth"],
    ]
    func meterCredential(_ connections: [OCValue], available: Bool = true) throws -> String? {
        let integration = try #require(OCIntegration([
            "id": "claude-agent", "methods": [offered], "connections": .array(connections),
        ]))
        return OCProviderEntry(id: integration.id, name: integration.name, integration: integration,
                               available: available).claudeMeterCredentialID
    }
    #expect(try meterCredential([]) == nil)
    #expect(try meterCredential([key, host]) == nil)
    #expect(try meterCredential([needsSignIn, host]) == nil)
    #expect(try meterCredential([host], available: false) == nil)
    #expect(try meterCredential([host]) == "cred_host")
}

@Test @MainActor func claudeMeterEventsOnlyInvalidateUsageReads() {
    let catalogs = OCCatalogChanges()
    let directory = "/fixture"
    let first = catalogs.revision(.limits, in: directory)
    #expect(!catalogs.enqueue("rpc.unbound.limits.updated", directory: directory, data: ["provider": "openai"]))
    #expect(catalogs.enqueue("rpc.unbound.limits.updated", directory: directory, data: ["provider": "claude-agent"]))
    catalogs.publish()
    #expect(catalogs.revision(.limits, in: directory) > first)
    #expect(catalogs.revision(.models, in: directory) == first)
    #expect(catalogs.revision(.connections, in: directory) == first)
}

@Test(arguments: ["provider.updated", "integration.updated", "credential.updated", "credential.switched"])
@MainActor func openClaudeMetersRejectOldReadsAfterAccessChanges(_ event: String) async throws {
    let catalogs = OCCatalogChanges()
    let directory = "/fixture"
    let server = UUID()
    func request(credential: String, revision: UInt64? = nil) -> OCClaudeAccountReads.Request {
        OCClaudeAccountReads.Request(
            access: .init(server: server, directory: directory, credential: credential,
                          revision: catalogs.revision(.limitsAccess, in: directory)),
            update: revision, retry: 0
        )
    }
    let account = try #require(OCPlanUsage.Account(["id": "claude-1", "ordinal": 1, "state": "ok"]))
    var reads = OCClaudeAccountReads()
    let first = request(credential: "cred_host")
    reads.finish([account], requested: first, current: first)
    let inFlight = request(credential: "cred_host", revision: 1)
    #expect(reads.visible(for: first.access)?.accounts == [account])
    var current: OCClaudeAccountReads.Request? = inFlight
    let (started, began) = AsyncStream<Void>.makeStream()
    let (responses, deliver) = AsyncStream<[OCPlanUsage.Account]>.makeStream()
    let oldRead = Task { @MainActor in
        began.yield(())
        for await accounts in responses {
            reads.finish(accounts, requested: inFlight, current: current)
        }
    }
    defer { deliver.finish(); oldRead.cancel() }
    var startedIterator = started.makeAsyncIterator()
    _ = await startedIterator.next()

    let eventData: OCValue = event.hasPrefix("credential.") ? ["integrationID": "claude-agent"] : [:]
    #expect(catalogs.enqueue(event, directory: "/another-directory", data: eventData))
    catalogs.publish()
    let verifying = request(credential: "cred_host", revision: 1)
    current = verifying
    #expect(reads.visible(for: verifying.access) == nil)
    let legacy = try #require(OCUsageLimits(["alerts": false, "providers": [
        ["provider": "claude-agent", "name": "Claude", "windows": [["id": "week", "percent": 25]]],
    ]]))
    reads.finish(legacy.claudeAccounts, requested: verifying, current: verifying)
    deliver.yield([account])
    deliver.finish()
    await oldRead.value
    #expect(reads.visible(for: verifying.access)?.accounts.isEmpty == true)
    #expect(legacy.plans.first?.windows.first?.amount == "25% used")
    #expect(!legacy.alerts)
    reads.finish([account], requested: inFlight, current: nil)
    #expect(reads.visible(for: verifying.access)?.accounts.isEmpty == true)

    let latest = request(credential: "cred_host", revision: 2)
    reads.finish([account], requested: verifying, current: latest)
    #expect(reads.visible(for: latest.access)?.accounts.isEmpty == true)
}

@Test @MainActor func unrelatedCredentialChangesDoNotClearOpenClaudeMeters() {
    let catalogs = OCCatalogChanges()
    let directory = "/fixture"
    #expect(catalogs.enqueue("credential.updated", directory: directory, data: ["integrationID": "openai"]))
    catalogs.publish()
    #expect(catalogs.revision(.limitsAccess, in: directory) == 0)
    #expect(catalogs.revision(.connections, in: directory) > 0)
}

@Test func invalidClaudeAccountRowsCannotBorrowPlanWindows() throws {
    let claude = try plan(["provider": "claude-agent", "accounts": [
        ["id": "", "ordinal": 1, "state": "ok"],
        ["id": "claude-0", "ordinal": 0, "state": "ok"],
        ["id": "claude-2", "ordinal": 2, "state": "unexpected"],
        ["id": "claude-2", "ordinal": 3, "state": "ok"],
    ], "windows": [["id": "week", "percent": 25]]])
    #expect(claude.accounts?.map(\.state) == [.unknown])
    #expect(claude.accounts?.map(\.ordinal) == [2])
    #expect(claude.windows.isEmpty)
}

@Test func aLimitLooksUsedUpOnlyWhenItIs() throws {
    #expect(try window(["percent": .number(99.6), "reached": false]).amount == "99% used")
    #expect(try window(["percent": 95, "reached": false]).level == .near)
    #expect(try window(["percent": 99, "reached": true]).amount == "100% used")
    let refused = try window(["percent": .null, "reached": true])
    #expect(refused.amount == "Used up" && refused.level == .reached)
    #expect(try window(["percent": 101, "reached": false]).amount == "Usage unknown")
}

@Test func resetTimesNameTheDay() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    func reset(after seconds: Int) throws -> String? {
        try window(["resetAt": .number(Decimal((1_798_054_190 + seconds) * 1000))])
            .reset(now: now, calendar: calendar, locale: Locale(identifier: "en_US"))?
            .replacingOccurrences(of: "\u{202F}", with: " ")
    }
    #expect(try reset(after: 3600) == "Resets today at 3:29 PM")
    #expect(try reset(after: 3 * 86_400) == "Resets Saturday at 2:29 PM")
    #expect(try reset(after: 9 * 86_400) == "Resets January 1 at 2:29 PM")
    #expect(try window(["resetAt": .null]).reset() == nil)
}

@Test func windowsWithoutPaceShowNoPaceLine() throws {
    let now = Date(timeIntervalSince1970: 1_767_268_800)
    let plain = try window(["percent": 20, "resetAt": .number(Decimal(1_767_448_800_000))])
    #expect(plain.pace == nil)
    #expect(plain.paceLine(now: now) == nil)
    let malformed = try window(["percent": 20, "pace": ["average": ["status": "runs-out"]]])
    #expect(malformed.pace == nil)
    #expect(malformed.paceLine(now: now) == nil)
}

@Test func paceDecodesTheAverageForecastAndIgnoresRecent() throws {
    let now = Date(timeIntervalSince1970: 1_767_268_800)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let line = try #require(try window([
        "percent": 57, "resetAt": .number(Decimal(1_767_448_800_000)),
        "pace": ["observedAt": .number(Decimal(1_767_268_800_000)),
                 "average": ["status": "runs-out", "at": .number(Decimal(1_767_340_800_000))],
                 "recent": ["status": "used-up"]],
    ]).paceLine(now: now, calendar: calendar, locale: Locale(identifier: "en_US")))
    #expect(line.early?.replacingOccurrences(of: "\u{202F}", with: " ") == "Runs out Friday at 8 AM,")
    #expect(line.rest == "about 30 hours before the reset")
    #expect(line.text.replacingOccurrences(of: "\u{202F}", with: " ") == "Runs out Friday at 8 AM, about 30 hours before the reset")
}

@Test func paceStatesNameTheForecastInMutedText() throws {
    let now = Date(timeIntervalSince1970: 1_767_268_800)
    for (status, text) in [("lasts-to-reset", "Lasts until the reset"), ("unknown", "Too early to tell"), ("used-up", "Used up")] {
        let line = try #require(try window([
            "percent": 20, "resetAt": .number(Decimal(1_767_448_800_000)),
            "pace": ["observedAt": .number(Decimal(1_767_268_800_000)),
                     "average": ["status": .string(status)],
                     "recent": ["status": "runs-out", "at": .number(Decimal(1_767_340_800_000))]],
        ]).paceLine(now: now, locale: Locale(identifier: "en_US")))
        #expect(line.text == text)
        #expect(line.early == nil && line.rest == text)
    }
}

@Test func stalePaceHidesTheLine() throws {
    let now = Date(timeIntervalSince1970: 1_767_268_800)
    func line(age: Int) throws -> String? {
        try window(["percent": 20, "resetAt": .number(Decimal(1_767_448_800_000)),
            "pace": ["observedAt": .number(Decimal((1_767_268_800 - age) * 1_000)),
                     "average": ["status": "lasts-to-reset"], "recent": ["status": "unknown"]]])
            .paceLine(now: now)?.text
    }
    #expect(try line(age: 0) == "Lasts until the reset")
    #expect(try line(age: 7_200) == "Lasts until the reset")
    #expect(try line(age: 7_201) == nil)
}

@Test func paceTimesUseTheDeviceTimeZoneAndHourSetting() throws {
    let now = Date(timeIntervalSince1970: 1_767_139_200)
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = try #require(TimeZone(identifier: "UTC"))
    var newYork = Calendar(identifier: .gregorian)
    newYork.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    let enUS = Locale(identifier: "en_US"), enGB = Locale(identifier: "en_GB")
    func runOutWindow(at runsOut: Int, observedAt: Date? = nil) throws -> OCPlanUsage.Window {
        let observed = (observedAt ?? now).timeIntervalSince1970
        return try window(["percent": 57, "resetAt": .number(Decimal(1_767_448_800_000)),
            "pace": ["observedAt": .number(Decimal(Int(observed) * 1_000)),
                     "average": ["status": "runs-out", "at": .number(Decimal(runsOut * 1_000))],
                     "recent": ["status": "unknown"]]])
    }
    func plain(_ text: String?) -> String? {
        text?.replacingOccurrences(of: "\u{202F}", with: " ")
    }
    let early = try runOutWindow(at: 1_767_315_600)
    #expect(plain(early.paceLine(now: now, calendar: utc, locale: enUS)?.text) == "Runs out Friday at 1 AM, about 37 hours before the reset")
    #expect(plain(early.paceLine(now: now, calendar: newYork, locale: enUS)?.text) == "Runs out Thursday at 8 PM, about 37 hours before the reset")
    let quarter = try runOutWindow(at: 1_767_384_900)
    #expect(plain(quarter.paceLine(now: now, calendar: utc, locale: enUS)?.text) == "Runs out Friday at 8:15 PM, about 18 hours before the reset")
    #expect(plain(quarter.paceLine(now: now, calendar: utc, locale: enGB)?.text) == "Runs out Friday at 20:15, about 18 hours before the reset")
    let later = Date(timeIntervalSince1970: 1_767_268_800)
    let today = try runOutWindow(at: 1_767_297_600, observedAt: later)
    #expect(plain(today.paceLine(now: later, calendar: utc, locale: enUS)?.text) == "Runs out today at 8 PM, about 42 hours before the reset")
}

@Test func planDisplayCopyKeepsThePaceForecast() throws {
    let limits = try #require(OCUsageLimits(["alerts": true, "providers": [
        ["provider": "openai", "name": "ChatGPT", "windows": [["id": "week", "percent": 57,
            "resetAt": .number(Decimal(1_767_448_800_000)),
            "pace": ["observedAt": .number(Decimal(1_767_268_800_000)),
                     "average": ["status": "runs-out", "at": .number(Decimal(1_767_340_800_000))],
                     "recent": ["status": "unknown"]]]]],
    ]]))
    let bytes = try JSONEncoder().encode(OCUsageDisplayCopy(limits))
    let shown = try #require(JSONDecoder().decode(OCUsageDisplayCopy.self, from: bytes).limits)
    #expect(shown.plans.first?.windows.first?.pace == limits.plans.first?.windows.first?.pace)
}

@Test func aPlanWithoutNumbersSaysWhy() throws {
    #expect(try plan(["readable": false]).note == "Shown when it runs out")
    #expect(try plan().note == "Usage couldn’t be read right now")
    #expect(try plan(["windows": [["id": "week", "percent": 1]]]).note == nil)
}

@Test func theSummaryNamesThePlanThatIsUsedUp() throws {
    let limits = try #require(OCUsageLimits(["providers": [
        ["provider": "claude-agent", "name": "Claude", "windows": [["id": "week", "percent": 30]]],
        ["provider": "xai", "name": "Grok", "windows": [["id": "week", "percent": 100, "reached": true]]],
        ["provider": "openai", "name": "ChatGPT", "windows": [["id": "week", "percent": 60]]],
    ]]))
    #expect(limits.summary() == "Grok · 100% used")
}

@MainActor @Test func theSettingsAllowanceUsesTheClosestPlanAndKeepsUnknownStatesDistinct() throws {
    let limits = try #require(OCUsageLimits(["providers": [
        ["provider": "claude-agent", "name": "Orchard", "windows": [["id": "week", "percent": 28]]],
        ["provider": "openai", "name": "Studio", "windows": [["id": "week", "percent": 72]]],
    ]]))
    let server = UUID()
    let snapshot = OCSettingsFacts.Usage(server: server, directory: "/orchard", limits: limits)
    let rings = OCSettingsFacts.Usage.rings(snapshot, online: true, expected: nil)
    #expect(rings == .accounts(limits.gauges()))
    #expect(OCSettingsFacts.Usage.rings(snapshot, online: false, expected: .waiting(4)) == nil)
    #expect(OCSettingsFacts.Usage.rings(nil, online: true, expected: .waiting(4)) == .waiting(4))
    #expect(OCSettingsFacts.Usage.label(snapshot, online: false) == "Offline")
    #expect(OCSettingsFacts.Usage.label(nil, online: true) == "Checking…")
    let notSetUp = OCSettingsFacts.Usage(server: server, directory: "/orchard")
    #expect(OCSettingsFacts.Usage.label(notSetUp, online: true) == "Not set up")
    let failed = OCSettingsFacts.Usage(server: server, directory: "/orchard", failed: true)
    #expect(OCSettingsFacts.Usage.label(failed, online: true) == "Unavailable")
    #expect([notSetUp, failed].allSatisfy { OCSettingsFacts.Usage.rings($0, online: true, expected: .waiting(4)) == nil })
    let none = OCSettingsFacts.Usage(server: server, directory: "/orchard",
                                     limits: OCUsageLimits(["providers": []]))
    #expect(OCSettingsFacts.Usage.rings(none, online: true, expected: .waiting(4)) == nil)
    #expect(OCSettingsFacts.Usage.label(none, online: true) == "No subscriptions")
}

@MainActor @Test func mainModelSummaryRefreshesForGlobalChangesButNotAnotherProject() {
    let catalogs = OCCatalogChanges()
    let server = UUID()
    func reads() -> [OCCatalogRead<UUID>] {
        OCSettingsFacts.Model.reads(server: server, directory: "/global", catalogs: catalogs)
    }
    let begin = reads()
    _ = catalogs.enqueue("model.updated", directory: "/project")
    catalogs.publish()
    #expect(reads() == begin)
    _ = catalogs.enqueue("model.updated", directory: "/global")
    catalogs.publish()
    let edited = reads()
    #expect(edited != begin)
    _ = catalogs.enqueue("provider.updated", directory: "/global")
    catalogs.publish()
    #expect(reads() != edited)
}

@Test func theSummaryUsesTheActualAccountRowAndNeverRoundsUp() throws {
    let limits = try #require(OCUsageLimits(["providers": [
        ["provider": "claude-agent", "name": "Claude Personal", "windows": [["id": "week", "percent": 52]]],
        ["provider": "claude-agent", "name": "Claude Work", "windows": [["id": "week", "percent": .number(99.6)]]],
        ["provider": "xai", "name": "Grok", "windows": [["id": "week", "percent": .number(99.6)]]],
    ]]))
    #expect(limits.summary() == "Claude Work · 99% used")
}

@Test func theSummaryCountsExhaustedPlansNotExhaustedWindows() throws {
    let claude: OCValue = ["provider": "claude-agent", "name": "Claude", "windows": [
        ["id": "5h", "percent": .null, "reached": true],
        ["id": "week", "percent": .null, "reached": true],
    ]]
    let single = try #require(OCUsageLimits(["providers": [claude]]))
    #expect(single.summary() == "Claude · Used up")

    let limits = try #require(OCUsageLimits(["providers": [
        claude,
        ["provider": "claude-agent", "name": "Claude Work", "windows": [["id": "week", "percent": 100, "reached": true]]],
        ["provider": "openai", "name": "ChatGPT", "windows": [["id": "week", "percent": 25]]],
    ]]))
    #expect(limits.summary() == "Plans at a limit: 2")
}

@Test func theSummaryNeverMakesUpMissingOrResetUsage() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let unread: OCValue = ["provider": "claude-agent", "name": "Claude", "readable": true, "windows": []]
    let unknown: OCValue = ["provider": "openai", "name": "ChatGPT", "windows": [["id": "week", "percent": .null]]]
    let expired: OCValue = ["provider": "xai", "name": "Grok", "windows": [
        ["id": "week", "percent": 100, "reached": true, "resetAt": 1_798_054_190_000],
    ]]
    let limits = try #require(OCUsageLimits(["providers": [unread, unknown, expired]]))
    #expect(limits.summary(now: now) == nil)
    #expect(limits.summary(now: now.addingTimeInterval(-1)) == "Grok · 100% used")

    let zero = try #require(OCUsageLimits(["providers": [
        unread, unknown, expired,
        ["provider": "opencode-go", "name": "OpenCode Go", "windows": [["id": "week", "percent": 0]]],
    ]]))
    #expect(zero.summary(now: now) == "OpenCode Go · 0% used")
}

@Test @MainActor func cachedLimitsCannotOverwriteARefresh() throws {
    var reads = OCUsagePage.Reads()
    let cachedRead = reads.begin(fresh: false)
    let cached = try #require(cachedRead)
    let freshRead = reads.begin(fresh: true)
    let fresh = try #require(freshRead)
    #expect(reads.canPublish(fresh))
    #expect(!reads.canPublish(cached))
    reads.finish(cached)
    let lateOpeningRefresh = reads.begin(fresh: true, after: cached)
    #expect(lateOpeningRefresh == nil && reads.canPublish(fresh))
    let overlap = reads.begin(fresh: false)
    #expect(overlap == nil)

    reads.finish(fresh)
    #expect(!reads.canPublish(cached))
    let skippedAfterPullFinished = reads.begin(fresh: true, after: cached)
    #expect(skippedAfterPullFinished == nil)
    let nextRead = reads.begin(fresh: false)
    let next = try #require(nextRead)
    #expect(reads.canPublish(next))
    reads.finish(next)
    let openingRefresh = reads.begin(fresh: true, after: next)
    #expect(openingRefresh != nil)
}

@Test func aLimitsReadKeepsTheLastResultUntilTheServerConfirmsAbsence() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [UsageLimitsWire.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://usage-limits.invalid")),
                        token: "fixture-only", transport: URLSession(configuration: config))
    let client = OCUsageLimitsClient(api: api)
    let initial = try await client.limits(directory: "/ready", fresh: false)
    let known = try #require(initial)
    #expect(known.summary() == "Grok · 100% used")
    #expect(known.balances.first?.balanceText(locale: Locale(identifier: "en_US")) == "$8.42 left")
    #expect(await client.limits(directory: "/offline", keeping: known) == known)
    #expect(await client.limits(directory: "/unknown", keeping: known) == known)
    #expect(await client.limits(directory: "/absent", keeping: known) == nil)
}

private final class UsageLimitsWire: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "usage-limits.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let directory = query.first { $0.name == "location[directory]" }?.value
        let (status, body) = switch (url.path, directory) {
        case ("/api/rpc/unbound.limits/listLimits", "/ready"):
            (200, #"{"output":{"providers":[{"provider":"xai","name":"Grok","windows":[{"id":"week","percent":100,"reached":true}]}],"balances":[{"provider":"openuncensored","name":"OpenUncensored","kind":"credit","state":"ok","balance":{"left":8.42,"currency":"USD"},"plan":null,"note":null,"billingUrl":"https://openuncensored.com/credits","checkedAt":1798054190000}]}}"#)
        case ("/api/rpc/unbound.limits/listLimits", "/unknown"), ("/api/rpc/unbound.limits/listLimits", "/absent"):
            (400, #"{"_tag":"RpcError","type":"rpc.unavailable"}"#)
        case ("/api/plugin", "/unknown"): (200, "{}")
        case ("/api/plugin", "/absent"): (200, #"{"data":[]}"#)
        default: (503, "")
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}


@Test func apiCreditRowsKeepCreditPlanAndBillingDetails() throws {
    let limits = try #require(OCUsageLimits([
        "alerts": true,
        "providers": [["provider": "openai", "name": "ChatGPT", "windows": [["id": "week", "percent": 25]]]],
        "balances": [
            ["provider": "openscale", "name": "OpenScale", "kind": "credit", "state": "ok",
             "balance": ["left": .number(8.42), "currency": "USD"], "plan": .null, "note": .null,
             "billingUrl": "https://app.openscale.so/credits", "checkedAt": 1_798_054_190_000],
            ["provider": "openscale-plan", "name": "OpenScale Unlimited", "kind": "plan", "state": "ok",
             "balance": .null, "plan": ["name": "Plan"], "note": .null,
             "billingUrl": "https://app.openscale.so/credits", "checkedAt": 1_798_054_190_000],
            ["provider": "runpod-endpoint", "name": "RunPod Endpoint", "kind": "not-offered", "state": "unavailable",
             "balance": .null, "plan": .null, "note": "Balance needs a RunPod account key",
             "billingUrl": "https://console.runpod.io/user/billing", "checkedAt": 1_798_054_190_000],
        ],
    ]))
    #expect(limits.plans.count == 1)
    #expect(limits.balances.map(\.id) == ["openscale", "openscale-plan", "runpod-endpoint"])
    let credit = try #require(limits.balances.first)
    #expect(credit.name == "OpenScale" && credit.kind == .credit && credit.state == .ok)
    #expect(credit.balanceText(locale: Locale(identifier: "en_US")) == "$8.42 left")
    #expect(credit.planText == nil && credit.tone == .normal && !credit.showsBillingLink)
    let plan = try #require(limits.balances.dropFirst().first)
    #expect(plan.kind == .plan && plan.state == .ok && plan.balance == nil)
    #expect(plan.balanceText(locale: Locale(identifier: "en_US")) == nil)
    #expect(plan.planText == "Plan" && plan.displayNote == nil && plan.tone == .muted)
    let notOffered = try #require(limits.balances.last)
    #expect(notOffered.kind == .notOffered && notOffered.state == .unavailable)
    #expect(notOffered.displayNote == "Balance needs a RunPod account key")
    #expect(notOffered.showsBillingLink)
    #expect(notOffered.billingURL?.absoluteString == "https://console.runpod.io/user/billing")
    #expect(notOffered.balanceText(locale: Locale(identifier: "en_US")) == nil)
}

@Test func apiCreditBalancesTurnAmberAtFiveDollarsOrLess() throws {
    func row(left: Double, state: String) throws -> OCProviderBalance {
        try #require(OCProviderBalance([
            "provider": "fixture", "name": "Fixture", "kind": "credit", "state": .string(state),
            "balance": ["left": .number(Decimal(left)), "currency": "USD"],
        ]))
    }
    let exactFive = try row(left: 5, state: "near")
    #expect(exactFive.tone == .low)
    #expect(exactFive.balanceText(locale: Locale(identifier: "en_US")) == "$5.00 left")
    let belowFive = try row(left: 3.10, state: "near")
    #expect(belowFive.tone == .low)
    #expect(belowFive.balanceText(locale: Locale(identifier: "en_US")) == "$3.10 left")
    let aboveFive = try row(left: 5.01, state: "ok")
    #expect(aboveFive.tone == .normal)
    let empty = try row(left: 0, state: "reached")
    #expect(empty.tone == .reached)
    #expect(empty.balanceText(locale: Locale(identifier: "en_US")) == "$0.00 left")
}

@Test func aNamedFlatPlanKeepsItsNameAndNoTokenLimitNote() throws {
    let plan = try #require(OCProviderBalance([
        "provider": "gateway", "name": "Gateway", "kind": "plan", "state": "ok",
        "balance": .null, "plan": ["name": "Team Plan"], "note": "No token limit",
    ]))
    #expect(plan.planText == "Team Plan")
    #expect(plan.displayNote == "No token limit")
    #expect(plan.balanceText(locale: Locale(identifier: "en_US")) == nil)
}

@Test func olderServersWithoutBalancesStillReadSubscriptions() throws {
    let limits = try #require(OCUsageLimits([
        "alerts": false,
        "providers": [["provider": "openai", "name": "ChatGPT", "windows": [["id": "week", "percent": 25]]]],
    ]))
    #expect(limits.balances.isEmpty)
    #expect(limits.plans.map(\.id) == ["openai"])
    let nullBalances = try #require(OCUsageLimits(["providers": [], "balances": .null]))
    #expect(nullBalances.balances.isEmpty)
}

@Test func savedPlansDisplayCopyKeepsCreditRowsForOfflineOpen() throws {
    let limits = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "openuncensored", "name": "OpenUncensored", "kind": "credit", "state": "near",
         "balance": ["left": .number(3.10), "currency": "USD"], "plan": .null, "note": .null,
         "billingUrl": "https://openuncensored.com/credits", "checkedAt": 1_798_054_190_000],
        ["provider": "openscale-plan", "name": "OpenScale Unlimited", "kind": "plan", "state": "ok",
         "balance": .null, "plan": ["name": "Plan"], "note": .null,
         "billingUrl": "https://app.openscale.so/credits", "checkedAt": 1_798_054_190_000],
    ]]))
    let data = try JSONEncoder().encode(OCUsageDisplayCopy(limits))
    let restored = try #require(try JSONDecoder().decode(OCUsageDisplayCopy.self, from: data).limits)
    #expect(restored.balances.map(\.id) == ["openuncensored", "openscale-plan"])
    #expect(restored.balances.map(\.name) == ["OpenUncensored", "OpenScale Unlimited"])
    #expect(restored.balances.map(\.kind) == [.credit, .plan])
    #expect(restored.balances.map(\.state) == [.near, .ok])
    #expect(restored.balances.map(\.tone) == [.low, .muted])
    #expect(restored.balances.first?.balanceText(locale: Locale(identifier: "en_US")) == "$3.10 left")
    #expect(restored.balances.first?.billingURL?.absoluteString == "https://openuncensored.com/credits")
    #expect(restored.balances.last?.planText == "Plan")
    #expect(restored.balances.last?.balanceText(locale: Locale(identifier: "en_US")) == nil)
}

@Test func offlineCreditRowExplainsThatBalanceCouldNotBeChecked() throws {
    let row = try #require(OCProviderBalance([
        "provider": "openrouter", "name": "OpenRouter", "kind": "unknown", "state": "unknown",
        "balance": .null, "plan": .null, "note": "Couldn't check balance",
        "billingUrl": "https://openrouter.ai/settings/credits",
    ]))
    #expect(row.tone == .normal)
    #expect(row.displayNote == "Couldn't check balance")
    #expect(row.showsBillingLink)
    #expect(row.balanceText(locale: Locale(identifier: "en_US")) == nil)
}

@Test func flatPlansSitApartFromPayAsYouGoCredits() throws {
    let limits = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "openscale", "name": "OpenScale", "kind": "credit", "state": "ok",
         "balance": ["left": .number(8.42), "currency": "USD"]],
        ["provider": "openscale-plan", "name": "OpenScale Unlimited", "kind": "plan", "state": "ok",
         "balance": .null, "plan": ["name": "Plan"]],
        ["provider": "openscale-plan-2", "name": "OpenScale 2", "kind": "plan", "state": "ok",
         "balance": .null, "plan": ["name": "Plan"]],
    ]]))
    #expect(limits.flatPlans.map(\.id) == ["openscale-plan", "openscale-plan-2"])
    #expect(limits.credits.map(\.id) == ["openscale"])
}

@Test func flatPlanUsageShowsCountedAnswersTokensCostAndWait() throws {
    let enUS = Locale(identifier: "en_US")
    let plan = try #require(OCProviderBalance([
        "provider": "openscale-plan", "name": "OpenScale Unlimited", "kind": "plan", "state": "ok",
        "plan": ["name": "Plan"], "note": .null,
        "usage": ["counted": "server", "timeZone": "America/New_York",
                  "today": ["answers": 42, "tokens": 231_000_000, "costUsd": .number(Decimal(12.10))],
                  "last7Days": ["answers": 1_204, "tokens": 9_200_000_000, "costUsd": .number(Decimal(176.30))],
                  "wait": ["averageMs": 2_100, "samples": 38, "minutes": 15]],
    ]))
    let usage = try #require(plan.usage)
    let today = try #require(usage.today)
    let week = try #require(usage.last7Days)
    #expect(usage.counted == "server" && usage.timeZone == "America/New_York")
    #expect(today.answers == 42 && today.tokens == 231_000_000)
    #expect(today.answersText(locale: enUS) == "42")
    #expect(today.tokensText(locale: enUS) == "231M")
    #expect(today.costText(locale: enUS) == "$12.10")
    #expect(week.answersText(locale: enUS) == "1,204")
    #expect(week.tokensText(locale: enUS) == "9.2B")
    #expect(week.costText(locale: enUS) == "$176.30")
    #expect(usage.wait?.waitText(locale: enUS) == "2.1 s")
}

@Test func flatPlanUsageLeavesOutUnknownValuesAndKeepsZeros() throws {
    let enUS = Locale(identifier: "en_US")
    let plan = try #require(OCProviderBalance([
        "provider": "openscale-plan-2", "name": "OpenScale 2", "kind": "plan", "state": "ok",
        "plan": ["name": "Plan"], "note": .null,
        "usage": ["counted": "server",
                  "today": ["answers": 0, "tokens": 0, "costUsd": 0],
                  "last7Days": ["answers": 0, "tokens": 0]],
    ]))
    let usage = try #require(plan.usage)
    let today = try #require(usage.today)
    let week = try #require(usage.last7Days)
    #expect(today.answersText(locale: enUS) == "0")
    #expect(today.tokensText(locale: enUS) == "0")
    #expect(today.costText(locale: enUS) == "$0.00")
    #expect(week.costText(locale: enUS) == nil)
    #expect(usage.wait == nil)
}

@Test func flatPlanUsageIsIgnoredWhenIncompleteOrNotServerCounted() throws {
    let base: [String: OCValue] = ["provider": "openscale-plan", "name": "OpenScale Unlimited", "kind": "plan", "state": "ok"]
    let otherCounter = try #require(OCProviderBalance(.object(base.merging([
        "usage": ["counted": "client", "today": ["answers": 1, "tokens": 10],
                  "last7Days": ["answers": 1, "tokens": 10]],
    ]) { $1 })))
    #expect(otherCounter.usage == nil)
    let missingTokens = try #require(OCProviderBalance(.object(base.merging([
        "usage": ["counted": "server", "today": ["answers": 1],
                  "last7Days": ["answers": 1, "tokens": 10]],
    ]) { $1 })))
    #expect(missingTokens.usage == nil)
    let credit = try #require(OCProviderBalance(["provider": "openscale", "name": "OpenScale", "kind": "credit",
        "state": "ok", "balance": ["left": .number(8), "currency": "USD"],
        "usage": ["counted": "server", "today": ["answers": 1, "tokens": 10],
                  "last7Days": ["answers": 1, "tokens": 10]]]))
    #expect(credit.usage == nil)
}

@Test func savedFlatPlanUsageSurvivesTheDisplayCopy() throws {
    let usage: OCValue = ["counted": "server", "timeZone": "America/New_York",
        "today": ["answers": 42, "tokens": 231_000_000, "costUsd": .number(Decimal(12.10))],
        "last7Days": ["answers": 1_204, "tokens": 9_200_000_000, "costUsd": .number(Decimal(176.30))],
        "wait": ["averageMs": 2_100, "samples": 38, "minutes": 15]]
    let limits = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "openscale-plan", "name": "OpenScale Unlimited", "kind": "plan", "state": "ok",
         "balance": .null, "plan": ["name": "Plan"], "note": .null, "usage": usage,
         "billingUrl": "https://app.openscale.so/credits", "checkedAt": 1_798_054_190_000],
        ["provider": "openscale-plan-2", "name": "OpenScale 2", "kind": "plan", "state": "ok",
         "balance": .null, "plan": ["name": "Plan"], "note": .null,
         "usage": ["counted": "server", "today": ["answers": 0, "tokens": 0, "costUsd": 0],
                   "last7Days": ["answers": 0, "tokens": 0, "costUsd": 0]],
         "billingUrl": "https://app.openscale.so/credits", "checkedAt": 1_798_054_190_000],
    ]]))
    let data = try JSONEncoder().encode(OCUsageDisplayCopy(limits))
    let restored = try #require(try JSONDecoder().decode(OCUsageDisplayCopy.self, from: data).limits)
    #expect(restored.flatPlans.map(\.id) == ["openscale-plan", "openscale-plan-2"])
    #expect(restored.flatPlans.first?.usage == limits.flatPlans.first?.usage)
    #expect(restored.flatPlans.last?.usage == limits.flatPlans.last?.usage)
    #expect(restored.flatPlans.first?.usage?.today?.costText(locale: Locale(identifier: "en_US")) == "$12.10")
}

@MainActor @Test func settingsRowNamesFlatPlansInsteadOfSayingNoSubscriptions() throws {
    let server = UUID()
    let limits = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "openscale-plan", "name": "OpenScale Unlimited", "kind": "plan", "state": "ok"],
        ["provider": "openscale-plan-2", "name": "OpenScale 2", "kind": "plan", "state": "ok"],
    ]]))
    let snapshot = OCSettingsFacts.Usage(server: server, directory: "/orchard", limits: limits)
    #expect(OCSettingsFacts.Usage.rings(snapshot, online: true, expected: .waiting(4)) == nil)
    #expect(OCSettingsFacts.Usage.label(snapshot, online: true) == "OpenScale")
    #expect(OCSettingsFacts.Usage.label(limits) == "OpenScale")
    #expect(limits.planGroups.first?.plans.map(\.id) == ["openscale-plan", "openscale-plan-2"])
    let separate = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "example-plan", "name": "Example One", "kind": "plan", "state": "ok"],
        ["provider": "example-plan-2", "name": "Example Two", "kind": "plan", "state": "ok"],
    ]]))
    #expect(separate.planGroups.count == 2, "Names alone do not establish a shared provider.")
    let none = try #require(OCUsageLimits(["providers": [], "balances": []]))
    #expect(OCSettingsFacts.Usage.label(none) == "No subscriptions")
}
@Test func flatPlanLiveShowsAgentsAnsweringWaitingPeakAndWhenCountingBegan() throws {
    let enUS = Locale(identifier: "en_US")
    let plan = try #require(OCProviderBalance([
        "provider": "example-plan", "name": "Example Plan", "kind": "plan", "state": "ok",
        "plan": ["name": "Plan"], "note": .null,
        "usage": ["counted": "server", "timeZone": "America/New_York",
                  "today": ["answers": 42, "tokens": 231_000_000],
                  "last7Days": ["answers": 1_204, "tokens": 9_200_000_000],
                  "live": ["limit": 16, "answering": 3, "waiting": 2, "peak": 12,
                           "peakSince": .number(Decimal(1_798_054_190_000))]],
    ]))
    let usage = try #require(plan.usage)
    let live = try #require(usage.live)
    #expect(live.limit == 16 && live.answering == 3 && live.waiting == 2 && live.peak == 12)
    #expect(live.answeringText() == "3 of 16")
    #expect(live.waitingText(locale: enUS) == "2")
    #expect(live.peakText(locale: enUS) == "12")
    let since = try #require(live.peakSinceText(timeZone: usage.timeZone, locale: enUS))
    #expect(since.replacingOccurrences(of: "\u{202F}", with: " ") == "2:29 PM")
    let utc = try #require(live.peakSinceText(timeZone: "UTC", locale: enUS))
    #expect(utc.replacingOccurrences(of: "\u{202F}", with: " ") == "7:29 PM")
}

@Test func flatPlanLiveKeepsZerosAndLeavesOutUnknownPeakStart() throws {
    let enUS = Locale(identifier: "en_US")
    let plan = try #require(OCProviderBalance([
        "provider": "example-plan-2", "name": "Example Plan Two", "kind": "plan", "state": "ok",
        "plan": ["name": "Plan"], "note": .null,
        "usage": ["counted": "server",
                  "today": ["answers": 0, "tokens": 0],
                  "last7Days": ["answers": 0, "tokens": 0],
                  "live": ["limit": 16, "answering": 0, "waiting": 0, "peak": 0]],
    ]))
    let live = try #require(plan.usage?.live)
    #expect(live.answeringText() == "0 of 16")
    #expect(live.waitingText(locale: enUS) == "0")
    #expect(live.peakText(locale: enUS) == "0")
    #expect(live.peakSince == nil && live.peakSinceText(locale: enUS) == nil)

    func liveValue(_ live: OCValue) throws -> OCProviderBalance.Usage.Live? {
        try #require(OCProviderBalance([
            "provider": "example-plan", "name": "Example Plan", "kind": "plan", "state": "ok",
            "usage": ["counted": "server",
                      "today": ["answers": 1, "tokens": 10],
                      "last7Days": ["answers": 1, "tokens": 10],
                      "live": live],
        ])).usage?.live
    }
    #expect(try liveValue(["limit": 16, "answering": 1, "waiting": 0]) == nil, "Missing peak is unknown.")
    #expect(try liveValue(["limit": 0, "answering": 1, "waiting": 0, "peak": 1]) == nil)
    #expect(try liveValue(["limit": 16, "answering": -1, "waiting": 0, "peak": 1]) == nil)
    let malformed = try #require(OCProviderBalance([
        "provider": "example-plan", "name": "Example Plan", "kind": "plan", "state": "ok",
        "usage": ["counted": "server",
                  "today": ["answers": 1, "tokens": 10],
                  "last7Days": ["answers": 1, "tokens": 10],
                  "live": ["limit": 16, "answering": "bad", "waiting": 0, "peak": 1]],
    ]))
    #expect(malformed.usage != nil && malformed.usage?.live == nil, "Bad live counts don't hide counted usage.")
}

@Test func aPublicPlanShowsLiveCountsWithoutInventingHistoricalTotals() throws {
    let limits = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "openscale-plan", "name": "OpenScale Unlimited", "kind": "plan", "state": "ok",
         "usage": ["counted": "server", "timeZone": "America/New_York",
                   "live": ["limit": 16, "answering": 3, "waiting": 2, "peak": 12]]],
    ]]))
    let usage = try #require(limits.flatPlans.first?.usage)
    #expect(usage.live?.answering == 3)
    #expect(usage.today == nil)
    #expect(usage.last7Days == nil)
    let data = try JSONEncoder().encode(OCUsageDisplayCopy(limits))
    let restored = try #require(try JSONDecoder().decode(OCUsageDisplayCopy.self, from: data).limits)
    #expect(restored.flatPlans.first?.usage == nil, "There are no totals to show offline.")
}

@Test func savedDisplayCopyLeavesOutLiveAgentCounts() throws {
    let limits = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "example-plan", "name": "Example Plan", "kind": "plan", "state": "ok",
         "balance": .null, "plan": ["name": "Plan"], "note": .null,
         "usage": ["counted": "server", "timeZone": "America/New_York",
                   "today": ["answers": 42, "tokens": 231_000_000, "costUsd": .number(Decimal(12.10))],
                   "last7Days": ["answers": 1_204, "tokens": 9_200_000_000, "costUsd": .number(Decimal(176.30))],
                   "live": ["limit": 16, "answering": 3, "waiting": 2, "peak": 12,
                            "peakSince": .number(Decimal(1_798_054_190_000))]],
         "billingUrl": "https://billing.example.com/credits", "checkedAt": 1_798_054_190_000],
    ]]))
    #expect(limits.flatPlans.first?.usage?.live?.answeringText() == "3 of 16")
    let data = try JSONEncoder().encode(OCUsageDisplayCopy(limits))
    let restored = try #require(try JSONDecoder().decode(OCUsageDisplayCopy.self, from: data).limits)
    #expect(restored.flatPlans.first?.usage?.live == nil, "Live counts must not come from an offline saved copy.")
    #expect(restored.flatPlans.first?.usage?.today?.answersText(locale: Locale(identifier: "en_US")) == "42")
    #expect(restored.flatPlans.first?.usage?.last7Days?.tokensText(locale: Locale(identifier: "en_US")) == "9.2B")
}

@Test func plansOfOneProviderShareAnEntryWithTheirOwnBalances() throws {
    let enUS = Locale(identifier: "en_US")
    let limits = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "example-plan", "name": "Example 1", "group": "example", "kind": "plan", "state": "ok",
         "balance": ["left": .number(0.99), "currency": "USD"], "plan": ["name": "Plan"]],
        ["provider": "example-plan-2", "name": "Example 2", "group": "example", "kind": "plan", "state": "ok",
         "balance": ["left": 1, "currency": "USD"], "plan": ["name": "Crew"]],
        ["provider": "example-paygo", "name": "Example (pay as you go)", "group": "example", "kind": "credit", "state": "ok",
         "balance": ["left": .number(0.99), "currency": "USD"]],
        ["provider": "other", "name": "Other Credit", "group": "other", "kind": "credit", "state": "ok",
         "balance": ["left": .number(8.42), "currency": "USD"]],
    ]]))
    #expect(limits.planGroups.count == 1)
    let group = try #require(limits.planGroups.first)
    #expect(group.id == "example" && group.name == "Example")
    #expect(group.plans.map(\.id) == ["example-plan", "example-plan-2"])
    #expect(group.credits.map(\.id) == ["example-paygo"], "Pay-as-you-go for the same provider joins its entry.")
    #expect(limits.creditOnlyGroups.map(\.id) == ["other"])
    let one = try #require(group.plans.first)
    let two = try #require(group.plans.dropFirst().first)
    #expect(one.planSubtitle == nil, "The generic Plan line is left out.")
    #expect(two.planSubtitle == "Crew")
    #expect(one.planBalanceText(locale: enUS) == "$0.99" && two.planBalanceText(locale: enUS) == "$1.00")
    #expect(one.state == .ok && one.tone == .muted, "A small wallet on a flat plan is plain, not a warning.")
}

@Test func oldPluginsWithoutGroupStillGroupByBillingHost() throws {
    let limits = try #require(OCUsageLimits(["providers": [], "balances": [
        ["provider": "example-plan", "name": "Example 1", "kind": "plan", "state": "ok",
         "billingUrl": "https://app.example.com/credits"],
        ["provider": "example-plan-2", "name": "Example 2", "kind": "plan", "state": "ok",
         "billingUrl": "https://app.example.com/credits"],
        ["provider": "example-paygo", "name": "Example (pay as you go)", "kind": "credit", "state": "ok",
         "balance": ["left": 1, "currency": "USD"], "billingUrl": "https://app.example.com/credits"],
    ]]))
    #expect(limits.planGroups.count == 1)
    #expect(limits.planGroups.first?.name == "Example")
    #expect(limits.planGroups.first?.credits.map(\.id) == ["example-paygo"])
}
@Test func workerPlacementNeedsTwoOpenScalePlansAndAFreshFallbackSetting() throws {
    let openScale: OCValue = ["provider": "example-plan", "name": "Example Plan", "kind": "plan", "state": "ok",
                              "billingUrl": "https://app.openscale.so/credits"]
    let openScale2: OCValue = ["provider": "example-plan-2", "name": "Example Plan Two", "kind": "plan", "state": "ok",
                               "billingUrl": "https://app.openscale.so/credits"]
    let gateway: OCValue = ["provider": "example-gateway", "name": "Example Gateway", "kind": "plan", "state": "ok",
                            "plan": ["name": "Gateway Plan"], "note": "No token limit"]
    let pair = try #require(OCUsageLimits(["providers": [], "balances": [openScale, openScale2, gateway]]))
    let single = try #require(OCUsageLimits(["providers": [], "balances": [openScale, gateway]]))
    #expect(pair.openScalePlans.map(\.id) == ["example-plan", "example-plan-2"])
    #expect(single.openScalePlans.map(\.id) == ["example-plan"])

    let on = try #require(OCFallbackSettings(["revision": 3, "settings": ["placeOpenScaleWorkers": true]]))
    let off = try #require(OCFallbackSettings(["revision": 3, "settings": ["placeOpenScaleWorkers": false]]))
    let old = try #require(OCFallbackSettings(["revision": 3, "settings": [:]]))
    #expect(pair.offersWorkerPlacement(fallbacks: on, fresh: true))
    #expect(pair.offersWorkerPlacement(fallbacks: off, fresh: true))
    #expect(!pair.offersWorkerPlacement(fallbacks: old, fresh: true))
    #expect(!pair.offersWorkerPlacement(fallbacks: on, fresh: false))
    #expect(!pair.offersWorkerPlacement(fallbacks: nil, fresh: true))
    #expect(!single.offersWorkerPlacement(fallbacks: on, fresh: true))
}

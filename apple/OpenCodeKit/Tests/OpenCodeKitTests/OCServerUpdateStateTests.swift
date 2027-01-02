import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Server update state")
@MainActor
struct OCServerUpdateStateTests {

    // MARK: Fixtures

    private actor UpdateTransportFixture: OCServerUpdateTransport {
        enum StatusStep: Sendable {
            case ok(OCServerUpdateStatus)
            case dropped
            case rpcUnavailable
            case rpcMethodMissing
        }
        enum ReleaseStep: Sendable { case ok(OCServerUpdateRelease), failed }
        enum PreviewStep: Sendable { case value([String: Int]), failed }
        enum RequestStep: Sendable { case accepted, refused, dropped }

        struct Counts: Sendable {
            let status: Int, release: Int, preflight: Int, request: Int, cancel: Int
        }
        struct Hold: Sendable {
            let id: UUID
            let active: Bool
        }

        private var statusSteps: [StatusStep]
        private var steadyStatus: StatusStep
        private var releaseSteps: [ReleaseStep]
        private var steadyRelease: ReleaseStep
        private var previewSteps: [PreviewStep]
        private var steadyPreview: PreviewStep
        private var requestSteps: [RequestStep]
        private var steadyRequest: RequestStep
        private var cancelResult: Bool
        private var holdResult: Bool
        private var releaseDelay: Duration = .zero
        private var statusCount = 0
        private var releaseCount = 0
        private var preflightCount = 0
        private var requestCount = 0
        private var cancelCount = 0
        private var holds: [Hold] = []

        init(status: StatusStep, release: ReleaseStep = .failed, preview: PreviewStep = .value([:]),
             request: RequestStep = .accepted, cancel: Bool = true) {
            statusSteps = []
            steadyStatus = status
            releaseSteps = []
            steadyRelease = release
            previewSteps = []
            steadyPreview = preview
            requestSteps = []
            steadyRequest = request
            cancelResult = cancel
            holdResult = true
        }

        func setStatus(_ steps: [StatusStep], steady: StatusStep) {
            statusSteps = steps
            steadyStatus = steady
        }
        func setRelease(_ steps: [ReleaseStep], steady: ReleaseStep) {
            releaseSteps = steps
            steadyRelease = steady
        }
        func setPreflight(_ steps: [PreviewStep], steady: PreviewStep) {
            previewSteps = steps
            steadyPreview = steady
        }
        func setRequests(_ steps: [RequestStep], steady: RequestStep) {
            requestSteps = steps
            steadyRequest = steady
        }
        func setCancel(_ value: Bool) { cancelResult = value }
        func setHold(_ value: Bool) { holdResult = value }
        func setReleaseDelay(_ value: Duration) { releaseDelay = value }
        func counts() -> Counts {
            .init(status: statusCount, release: releaseCount, preflight: preflightCount,
                  request: requestCount, cancel: cancelCount)
        }
        func held() -> [Hold] { holds }

        func release(minimumKeyGeneration: Int) async throws -> OCServerUpdateRelease {
            releaseCount += 1
            if releaseDelay > .zero { try? await Task.sleep(for: releaseDelay) }
            let step = releaseSteps.isEmpty ? steadyRelease : releaseSteps.removeFirst()
            switch step {
            case .ok(let release): return release
            case .failed: throw URLError(.cannotConnectToHost)
            }
        }

        func status(api: OCAPI) async throws -> OCServerUpdateStatus {
            statusCount += 1
            let step = statusSteps.isEmpty ? steadyStatus : statusSteps.removeFirst()
            switch step {
            case .ok(let status): return status
            case .dropped: throw URLError(.networkConnectionLost)
            case .rpcUnavailable:
                throw OCError("This plugin is unavailable on the server.", status: 400, rpcUnavailable: true)
            case .rpcMethodMissing:
                throw OCError("This plugin doesn’t support that setting.", status: 400, rpcMethodMissing: true)
            }
        }

        func request(api: OCAPI) async throws -> Bool {
            requestCount += 1
            let step = requestSteps.isEmpty ? steadyRequest : requestSteps.removeFirst()
            switch step {
            case .accepted: return true
            case .refused: return false
            case .dropped: throw URLError(.networkConnectionLost)
            }
        }

        func cancel(api: OCAPI) async throws -> Bool {
            cancelCount += 1
            return cancelResult
        }

        func preflight(api: OCAPI) async throws -> [String: Int] {
            preflightCount += 1
            let step = previewSteps.isEmpty ? steadyPreview : previewSteps.removeFirst()
            switch step {
            case .value(let counts): return counts
            case .failed: throw URLError(.networkConnectionLost)
            }
        }

        func holdCall(api: OCAPI, id: UUID, active: Bool) async throws -> Bool {
            holds.append(Hold(id: id, active: active))
            return holdResult
        }
    }

    private func fixtureStatus(managed: Bool = true, canUpdate: Bool? = true, phase: String? = "idle",
                               sequence: Int? = 1, opencode: String? = "2.6.7",
                               addons: [String: String]? = ["unbound.coordinator": "0.1.3"],
                               message: String? = nil, interrupted: [String]? = nil,
                               active: [String: Int]? = nil, keyGeneration: Int? = 1) -> OCServerUpdateStatus {
        var json: [String: Any] = ["managed": managed]
        if let canUpdate { json["canUpdate"] = canUpdate }
        if let phase { json["phase"] = phase }
        if let sequence { json["sequence"] = sequence }
        if let opencode { json["opencode"] = opencode }
        if let addons { json["addons"] = addons }
        if let message { json["message"] = message }
        if let interrupted { json["interrupted"] = interrupted }
        if let active { json["active"] = active }
        if let keyGeneration { json["keyGeneration"] = keyGeneration }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(OCServerUpdateStatus.self, from: data)
    }

    private func fixtureRelease(sequence: Int = 2, appVersion: String = "1.0.0", securityUpdate: Bool = false,
                                notes: [String] = ["Large chats open faster."], opencode: String = "2.6.8",
                                addons: [String: String] = ["unbound.coordinator": "0.1.3"],
                                keyGeneration: Int = 1) -> OCServerUpdateRelease {
        OCServerUpdateRelease(sequence: sequence, appVersion: appVersion, securityUpdate: securityUpdate,
                              notes: notes, opencode: opencode, addons: addons, keyGeneration: keyGeneration)
    }

    private func fastTiming() -> OCServerUpdateTiming {
        var timing = OCServerUpdateTiming()
        timing.poll = .milliseconds(4)
        timing.reconnectPoll = .milliseconds(4)
        timing.holdInterval = .milliseconds(12)
        timing.ambiguousWait = .milliseconds(28)
        timing.idleGrace = .milliseconds(28)
        timing.reconnectBudget = .milliseconds(120)
        timing.updateBudget = .seconds(5)
        timing.titleResolveBudget = .milliseconds(60)
        timing.rpcActivationWait = .milliseconds(28)
        return timing
    }

    private func makeController(_ fixture: UpdateTransportFixture, isLocal: Bool = false, hasKey: Bool = true,
                                appVersion: String? = "9.0.0", serverKey: String = "fixture-server",
                                defaults: UserDefaults? = nil,
                                timing: OCServerUpdateTiming? = nil) throws -> OCServerUpdateController {
        let api = try OCAPI(baseURL: URL(string: "https://fixture.example.com")!, token: "fixture-token")
        return OCServerUpdateController(api: api, serverKey: serverKey, isLocal: isLocal, transport: fixture,
                                        hasProductionKey: hasKey, appVersion: appVersion,
                                        timing: timing ?? fastTiming(), defaults: defaults)
    }

    private func waitUntil(_ timeout: Duration = .seconds(3), _ check: @MainActor () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await check() { return true }
            try? await Task.sleep(for: .milliseconds(3))
        }
        return await check()
    }

    private func availableController() async throws -> (OCServerUpdateController, UpdateTransportFixture) {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()),
                                             release: .ok(fixtureRelease()))
        let controller = try makeController(fixture)
        await controller.refresh()
        #expect(controller.phase == .available)
        return (controller, fixture)
    }

    // MARK: State from the server

    @Test func unmanagedServerExplainsManualUpdatesAndOffersNoAction() async throws {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus(managed: false)),
                                             release: .ok(fixtureRelease()))
        let controller = try makeController(fixture)
        await controller.refresh()

        #expect(controller.phase == .unmanaged)
        #expect(controller.checked)
        #expect(controller.showsNotice == false && controller.showsUpdateBadge == false)
        let row = try #require(controller.settingsRow)
        #expect(row.opensUpdate == false && row.retriesCheck == false)
        #expect(row.title == "Server updates")
        #expect(row.detail?.contains("way you installed it") == true)
        let counts = await fixture.counts()
        #expect(counts.release == 0)
        controller.review(from: .server)
        #expect(controller.sheetPlace == .none)
    }

    @Test func stockServerWithoutRpcBecomesManualButColdActivationIsWaitedFor() async throws {
        let missing = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        await missing.setStatus([.rpcMethodMissing], steady: .rpcMethodMissing)
        let missingController = try makeController(missing)
        await missingController.refresh()
        #expect(missingController.phase == .unmanaged)
        let missingCounts = await missing.counts()
        #expect(missingCounts.status == 1)

        // Leave room for the hosted runner to resume the MainActor between retries.
        var activationTiming = fastTiming()
        activationTiming.poll = .milliseconds(15)
        activationTiming.rpcActivationWait = .seconds(1)
        let cold = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        await cold.setStatus([.rpcUnavailable, .rpcUnavailable], steady: .ok(fixtureStatus()))
        let coldController = try makeController(cold, timing: activationTiming)
        await coldController.refresh()
        #expect(coldController.phase == .available)
        let coldCounts = await cold.counts()
        #expect(coldCounts.status >= 3)

        let forever = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        await forever.setStatus([], steady: .rpcUnavailable)
        let foreverController = try makeController(forever, timing: activationTiming)
        await foreverController.refresh()
        #expect(foreverController.phase == .unmanaged)
        let foreverCounts = await forever.counts()
        #expect(foreverCounts.status > 1)
    }

    @Test func connectionErrorStaysUnknownUntilAReadWorks() async throws {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        await fixture.setStatus([.dropped], steady: .dropped)
        let controller = try makeController(fixture)
        await controller.refresh()
        #expect(controller.checked == false)
        #expect(controller.settingsRow == nil)
        #expect(controller.showsNotice == false)
        #expect(controller.phase != .unmanaged)

        await fixture.setStatus([], steady: .ok(fixtureStatus()))
        await controller.refresh()
        #expect(controller.phase == .available)
    }

    @Test func noKeyOrLocalServerHonorsNoActionsAndSendsNothing() async throws {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        let noKey = try makeController(fixture, hasKey: false)
        await noKey.refresh()
        #expect(noKey.phase == .unsupported)
        #expect(noKey.settingsRow == nil && noKey.showsUpdateBadge == false)
        let local = try makeController(fixture, isLocal: true)
        await local.refresh()
        #expect(local.phase == .unsupported)
        #expect(local.settingsRow == nil)
        let counts = await fixture.counts()
        #expect(counts.status == 0)
        noKey.setCallActive(true)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(await fixture.held().isEmpty)
    }

    // MARK: Offering

    @Test func onlyAValidNewerReleaseIsOffered() async throws {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        let controller = try makeController(fixture)

        // Same sequence: nothing to install.
        await fixture.setRelease([], steady: .ok(fixtureRelease(sequence: 1, opencode: "2.6.8")))
        await controller.refresh()
        #expect(controller.phase == .current)
        #expect(controller.showsNotice == false)

        // Engine older than installed: not offered.
        await fixture.setRelease([], steady: .ok(fixtureRelease(sequence: 3, opencode: "2.6.6")))
        await controller.refresh()
        #expect(controller.phase == .current)

        // An installed add-on would go backwards: not offered.
        await fixture.setRelease([], steady: .ok(fixtureRelease(sequence: 3, opencode: "2.6.8",
                                                                addons: ["unbound.coordinator": "0.1.2"])))
        await controller.refresh()
        #expect(controller.phase == .current)

        // Sequence-only release with the same engine and add-ons is offered.
        await fixture.setRelease([], steady: .ok(fixtureRelease(sequence: 4, opencode: "2.6.7")))
        await controller.refresh()
        #expect(controller.phase == .available)
        #expect(controller.showsNotice)
        #expect(controller.release?.opencode == "2.6.7")
    }

    @Test func releaseNeedingANewerAppSaysUpdateTheAppFirst() async throws {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()),
                                             release: .ok(fixtureRelease(appVersion: "2.0.0")))
        let controller = try makeController(fixture, appVersion: "1.0.0")
        await controller.refresh()

        #expect(controller.phase == .current)
        #expect(controller.showsNotice == false)
        #expect(controller.checkFailed)
        #expect(controller.message?.contains("Update Unbound") == true)
        let row = try #require(controller.settingsRow)
        #expect(row.title != "Up to date")
        #expect(row.retriesCheck && !row.opensUpdate)
        #expect(row.detail == controller.message)
    }

    @Test func managedServerWithoutItsKeyIsUpdatedByHand() async throws {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus(canUpdate: false)),
                                             release: .ok(fixtureRelease()))
        let controller = try makeController(fixture)
        await controller.refresh()
        #expect(controller.phase == .unmanaged)
        #expect(controller.settingsRow?.opensUpdate == false)
    }

    @Test func noticeDismissalIsPerServerAndPerTargetSequence() async throws {
        let suite = "server-update-state-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        let first = try makeController(fixture, serverKey: "server-a", defaults: defaults)
        await first.refresh()
        #expect(first.showsNotice)
        first.dismissNotice()
        #expect(first.showsNotice == false)
        #expect(first.showsUpdateBadge)
        #expect(first.phase == .available)
        #expect(first.settingsRow?.opensUpdate == true)

        // The same server restores the dismissal.
        let again = try makeController(fixture, serverKey: "server-a", defaults: defaults)
        await again.refresh()
        #expect(again.showsNotice == false)

        // Another server is not affected.
        let other = try makeController(fixture, serverKey: "server-b", defaults: defaults)
        await other.refresh()
        #expect(other.showsNotice)

        // A newer target sequence brings the notice back.
        await fixture.setRelease([], steady: .ok(fixtureRelease(sequence: 3, opencode: "2.6.9")))
        await first.refresh()
        #expect(first.release?.sequence == 3)
        #expect(first.showsNotice)
    }

    // MARK: Updating

    @Test func updateChecksRunningWorkFirstThenRunsToInstalled() async throws {
        let (controller, fixture) = try await availableController()
        await fixture.setPreflight([], steady: .value(["sessions": 1, "commands": 1, "calls": 0]))
        let taskRow = OCServerUpdateTaskRow(id: "ses_a", title: "Check checkout", detail: "Driftwood")
        controller.runningTasksFor = { [taskRow] in [taskRow] }
        controller.resolveTitles = { ids in ids.map { "Chat " + $0 } }

        controller.update()
        #expect(await waitUntil { controller.phase == .busy })
        #expect(controller.activity == ["sessions": 1, "commands": 1])
        #expect(controller.runningTasks == [taskRow])
        var counts = await fixture.counts()
        #expect(counts.request == 0 && counts.preflight == 1)

        // Cancel in busy leaves the server alone and returns to the release sheet.
        controller.cancel()
        #expect(controller.phase == .available)
        #expect(controller.sheetPlace == .none)
        counts = await fixture.counts()
        #expect(counts.request == 0 && counts.cancel == 0)

        // Busy again, then Update when they’re done sends the request without another preview.
        controller.update()
        #expect(await waitUntil { controller.phase == .busy })
        await fixture.setStatus([.ok(fixtureStatus(phase: "checking")),
                                 .ok(fixtureStatus(phase: "waiting", active: ["sessions": 2])),
                                 .ok(fixtureStatus(phase: "staging")),
                                 .ok(fixtureStatus(phase: "restarting")),
                                 .ok(fixtureStatus(phase: "installed", sequence: 2, opencode: "2.6.8",
                                                   interrupted: ["ses_a", "ses_b"]))],
                                steady: .ok(fixtureStatus(phase: "installed", sequence: 2, opencode: "2.6.8",
                                                          interrupted: ["ses_a", "ses_b"])))
        controller.update()
        #expect(await waitUntil { controller.phase == .installed || controller.phase == .failed })
        #expect(controller.phase == .installed)
        #expect(controller.installedVersion == "2.6.8")
        #expect(controller.interruptedTitles == ["Chat ses_a", "Chat ses_b"])
        #expect(controller.message == nil)
        counts = await fixture.counts()
        #expect(counts.request == 1 && counts.preflight == 2)

        // Leaving success settles into the ordinary up-to-date state.
        controller.done()
        #expect(controller.phase == .current)
        #expect(controller.installedVersion == "2.6.8")
        #expect(controller.message == nil)
    }

    @Test func failedPreflightStillLetsTheServerDecideAndNamesRunningWork() async throws {
        let (controller, fixture) = try await availableController()
        await fixture.setPreflight([], steady: .failed)
        await fixture.setStatus([.ok(fixtureStatus(phase: "waiting", active: ["sessions": 2, "commands": 1, "calls": 0]))],
                                steady: .ok(fixtureStatus(phase: "waiting", active: ["sessions": 2, "commands": 1, "calls": 0])))
        let row = OCServerUpdateTaskRow(id: "ses_1", title: "Fix cart", detail: "Driftwood")
        controller.runningTasksFor = { [row] in [row] }

        controller.update()
        #expect(await waitUntil { controller.phase == .waiting })
        #expect(controller.activity == ["sessions": 2, "commands": 1])
        #expect(controller.runningTasks.count == 1)
        let counts = await fixture.counts()
        #expect(counts.request == 1 && counts.preflight == 1)

        // A wait confirmed without interruptions says nothing extra.
        await fixture.setStatus([], steady: .ok(fixtureStatus(phase: "installed", sequence: 2, opencode: "2.6.8",
                                                               interrupted: [])))
        #expect(await waitUntil { controller.phase == .installed })
        #expect(controller.interruptedTitles.isEmpty)
        #expect(controller.message == nil)
    }

    @Test func installedWithoutInterruptionListNeverSaysEveryChatWasSafe() async throws {
        let (controller, fixture) = try await availableController()
        await fixture.setPreflight([], steady: .value([:]))
        await fixture.setStatus([.ok(fixtureStatus(phase: "restarting"))], steady: .dropped)
        controller.update()
        #expect(await waitUntil { controller.phase == .restarting || controller.phase == .reconnecting })
        await fixture.setStatus([], steady: .ok(fixtureStatus(phase: "installed", sequence: 2, opencode: "2.6.8",
                                                               interrupted: nil)))
        #expect(await waitUntil { controller.phase == .installed })
        #expect(controller.interruptedTitles.isEmpty)
        #expect(controller.message != nil)
        #expect(controller.message?.lowercased().contains("couldn’t check") == true)
        #expect(controller.message?.lowercased().contains("all chats") == false)
    }

    @Test func lostRequestAnswerChecksStatusBeforeRepeating() async throws {
        // The first request answer is lost, but the server did pick it up.
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()),
                                             release: .ok(fixtureRelease()),
                                             request: .dropped)
        let controller = try makeController(fixture)
        await controller.refresh()
        await fixture.setRequests([.dropped], steady: .accepted)
        await fixture.setStatus([.ok(fixtureStatus(phase: "checking")), .ok(fixtureStatus(phase: "waiting"))],
                                steady: .ok(fixtureStatus(phase: "waiting")))
        controller.update()
        #expect(await waitUntil { controller.phase == .waiting })
        var counts = await fixture.counts()
        #expect(counts.request == 1)

        // The request never reached the server: after the look, it is sent once more.
        let lost = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        await lost.setRequests([.dropped, .dropped], steady: .dropped)
        await lost.setStatus([], steady: .ok(fixtureStatus()))
        let lostController = try makeController(lost)
        await lostController.refresh()
        lostController.update()
        #expect(await waitUntil { lostController.phase == .failed })
        counts = await lost.counts()
        #expect(counts.request == 2)
        #expect(lostController.message?.contains("couldn’t confirm") == true)
    }

    @Test func staleOutcomeStatusIsNotTakenForTheNewResult() async throws {
        // A server left on an old installed status (sequence 1) while a newer release (sequence 2) is offered.
        let staleInstalled = fixtureStatus(phase: "installed", sequence: 1, opencode: "2.6.7", interrupted: [])
        let stalled = UpdateTransportFixture(status: .ok(staleInstalled),
                                             release: .ok(fixtureRelease(sequence: 2, opencode: "2.6.8")))
        let stalledController = try makeController(stalled)
        await stalledController.refresh()
        #expect(stalledController.phase == .available)
        await stalled.setPreflight([], steady: .value([:]))
        await stalled.setStatus([], steady: .ok(staleInstalled))
        stalledController.update()
        #expect(await waitUntil { stalledController.phase == .failed })
        #expect(stalledController.phase == .failed)
        #expect(stalledController.message?.contains("couldn’t confirm") == true)

        // Once the server really starts, the stale installed status is skipped and the new sequence is accepted.
        let live = UpdateTransportFixture(status: .ok(staleInstalled),
                                          release: .ok(fixtureRelease(sequence: 2, opencode: "2.6.8")))
        let next = try makeController(live)
        await next.refresh()
        await live.setPreflight([], steady: .value([:]))
        await live.setStatus([.ok(staleInstalled), .ok(fixtureStatus(phase: "waiting")),
                              .ok(fixtureStatus(phase: "installed", sequence: 2, opencode: "2.6.8", interrupted: []))],
                             steady: .ok(fixtureStatus(phase: "installed", sequence: 2, opencode: "2.6.8", interrupted: [])))
        next.update()
        #expect(await waitUntil { next.phase == .installed && next.installedVersion == "2.6.8" })
        #expect(next.phase == .installed)

        // The same old rolled-back outcome staying unchanged past the grace window is not confirmed either.
        let staleRollback = fixtureStatus(phase: "rolled_back",
                                          message: "The update didn’t start. OpenCode is back on the previous version.")
        let rolled = UpdateTransportFixture(status: .ok(staleRollback),
                                            release: .ok(fixtureRelease(sequence: 2, opencode: "2.6.8")))
        let rolledController = try makeController(rolled)
        await rolledController.refresh()
        #expect(rolledController.phase == .rolledBack)
        await rolled.setPreflight([], steady: .value([:]))
        await rolled.setStatus([], steady: .ok(staleRollback))
        rolledController.update()
        #expect(await waitUntil { rolledController.phase == .failed })
        #expect(rolledController.phase == .failed)
        #expect(rolledController.message?.contains("couldn’t confirm") == true)
    }

    @Test func rollbackOnlyWhenConfirmedAndGenericFailureStaysGeneric() async throws {
        let (rolled, rolledFixture) = try await availableController()
        await rolledFixture.setPreflight([], steady: .value([:]))
        await rolledFixture.setStatus([.ok(fixtureStatus(phase: "restarting")),
                                       .ok(fixtureStatus(phase: "rolled_back",
                                                         message: "The update didn’t start. OpenCode is back on the previous version."))],
                                      steady: .ok(fixtureStatus(phase: "rolled_back")))
        rolled.update()
        #expect(await waitUntil { rolled.phase == .rolledBack })
        #expect(rolled.message == "The update didn’t start. OpenCode is back on the previous version.")
        #expect(rolled.settingsRow?.title == "Update didn’t finish")

        let (failed, failedFixture) = try await availableController()
        await failedFixture.setPreflight([], steady: .value([:]))
        await failedFixture.setStatus([.ok(fixtureStatus(phase: "failed", message: "The verified update could not be prepared."))],
                                      steady: .ok(fixtureStatus(phase: "failed", message: "The verified update could not be prepared.")))
        failed.update()
        #expect(await waitUntil { failed.phase == .failed })
        #expect(failed.phase == .failed)
        #expect(failed.message == "The verified update could not be prepared.")
        #expect(failed.message?.lowercased().contains("previous version") == false)

        // Without a server message, a generic failure still does not claim a rollback.
        let (quiet, quietFixture) = try await availableController()
        await quietFixture.setPreflight([], steady: .value([:]))
        await quietFixture.setStatus([.ok(fixtureStatus(phase: "failed"))], steady: .ok(fixtureStatus(phase: "failed")))
        quiet.update()
        #expect(await waitUntil { quiet.phase == .failed })
        #expect(quiet.message?.lowercased().contains("previous version") == false)
    }

    @Test func cancelWhileWaitingNeedsTheServerToConfirmAndNeverClaimsTooEarly() async throws {
        let (controller, fixture) = try await availableController()
        await fixture.setPreflight([], steady: .value([:]))
        await fixture.setStatus([.ok(fixtureStatus(phase: "waiting", active: ["sessions": 1]))],
                                steady: .ok(fixtureStatus(phase: "waiting", active: ["sessions": 1])))
        controller.update()
        #expect(await waitUntil { controller.phase == .waiting })

        controller.cancel()
        #expect(controller.phase == .waiting)
        #expect(await waitUntil { await fixture.counts().cancel == 1 })
        #expect(controller.phase == .waiting)

        // Only the server's idle status returns to What’s new.
        await fixture.setStatus([], steady: .ok(fixtureStatus(phase: "idle",
                                                               message: "The server update was canceled. No update was installed.")))
        #expect(await waitUntil { controller.phase == .available })
        #expect(controller.showsNotice)

        // A refused cancel while the update keeps going stays truthful.
        let (running, runningFixture) = try await availableController()
        await runningFixture.setPreflight([], steady: .value([:]))
        await runningFixture.setCancel(false)
        await runningFixture.setStatus([.ok(fixtureStatus(phase: "waiting"))], steady: .ok(fixtureStatus(phase: "waiting")))
        running.update()
        #expect(await waitUntil { running.phase == .waiting })
        running.cancel()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(running.phase == .waiting)
        await runningFixture.setStatus([], steady: .ok(fixtureStatus(phase: "installed", sequence: 2, opencode: "2.6.8", interrupted: [])))
        #expect(await waitUntil { running.phase == .installed })
    }

    @Test func restartDropReconnectsAndATimeoutEndsTheWaitWithoutClaimingRollback() async throws {
        let (controller, fixture) = try await availableController()
        await fixture.setPreflight([], steady: .value([:]))
        await fixture.setStatus([.ok(fixtureStatus(phase: "restarting"))], steady: .dropped)
        controller.update()
        #expect(await waitUntil { controller.phase == .restarting })
        #expect(await waitUntil { controller.phase == .reconnecting })
        await fixture.setStatus([], steady: .ok(fixtureStatus(phase: "installed", sequence: 2, opencode: "2.6.8", interrupted: [])))
        #expect(await waitUntil { controller.phase == .installed })

        let (stalled, stalledFixture) = try await availableController()
        await stalledFixture.setPreflight([], steady: .value([:]))
        await stalledFixture.setStatus([.ok(fixtureStatus(phase: "restarting"))], steady: .dropped)
        stalled.update()
        #expect(await waitUntil { stalled.phase == .failed })
        #expect(stalled.message?.contains("reconnect") == true)
        #expect(stalled.message?.lowercased().contains("previous version") == false)
    }

    @Test func refreshDoesNotOverwriteAnUpdateThatIsUnderway() async throws {
        let (controller, fixture) = try await availableController()
        await fixture.setPreflight([], steady: .value([:]))
        await fixture.setStatus([.ok(fixtureStatus(phase: "waiting"))], steady: .ok(fixtureStatus(phase: "waiting")))
        controller.update()
        #expect(await waitUntil { controller.phase == .waiting })
        controller.refreshSoon()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.phase == .waiting)
    }

    // MARK: Live-call hold lease

    @Test func liveCallIsHeldAsSoonAsManagedStatusArrivesEvenWhileReleaseCheckWaits() async throws {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        await fixture.setReleaseDelay(.milliseconds(400))
        let controller = try makeController(fixture)

        // A call already holds the microphone (connecting) when the first status read comes back.
        controller.setCallActive(true)
        let read = Task { await controller.refresh() }
        #expect(await waitUntil { (await fixture.held()).contains { $0.active } })
        // The lease is already renewed before the release check has returned.
        #expect(controller.phase == .current)
        await read.value
        #expect(controller.phase == .available)
        controller.setCallActive(false)
        #expect(await waitUntil { (await fixture.held()).contains { !$0.active } })
    }

    @Test func liveCallHeartbeatRunsOnlyOnManagedServersAndClearsBestEffort() async throws {
        let fixture = UpdateTransportFixture(status: .ok(fixtureStatus()), release: .ok(fixtureRelease()))
        let controller = try makeController(fixture)

        // Before the server status is known, nothing is sent.
        controller.setCallActive(true)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await fixture.held().isEmpty)

        // Learning it is managed starts the lease; the same id renews while the call is active.
        await controller.refresh()
        #expect(await waitUntil { (await fixture.held()).filter { $0.active }.count >= 2 })
        let first = await fixture.held().filter { $0.active }
        let lease = try #require(first.first?.id)
        #expect(first.allSatisfy { $0.id == lease })

        // Ending the call clears the same id.
        controller.setCallActive(false)
        #expect(await waitUntil { (await fixture.held()).contains { $0.id == lease && !$0.active } })
        let afterEnd = await fixture.held().count
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await fixture.held().count == afterEnd)

        // A later call gets its own lease.
        controller.setCallActive(true)
        #expect(await waitUntil { (await fixture.held()).filter { $0.active && $0.id != lease }.count >= 1 })
        controller.setCallActive(false)
        #expect(await waitUntil { (await fixture.held()).contains { $0.id != lease && !$0.active } })

        // An unmanaged server never receives a hold.
        let unmanaged = UpdateTransportFixture(status: .ok(fixtureStatus(managed: false)), release: .ok(fixtureRelease()))
        let manual = try makeController(unmanaged)
        await manual.refresh()
        manual.setCallActive(true)
        try? await Task.sleep(for: .milliseconds(45))
        #expect(await unmanaged.held().isEmpty)
    }
}

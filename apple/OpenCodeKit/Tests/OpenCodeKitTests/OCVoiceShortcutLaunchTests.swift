import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
struct OCVoiceShortcutLaunchTests {
    @Test func keepsTheTapUntilTheDirectoryHasWokenAndRetriesOnTheNewConnection() async throws {
        let launch = OCVoiceShortcutLaunch()
        let scope = UUID()
        launch.submit(profile: "https://fixture.invalid")
        let request = try #require(launch.pending)
        let asleep = OCVoiceShortcutLaunch.Connection(scope: scope, epoch: 1, online: true, hasDirectory: false, liveCall: false)
        let awake = OCVoiceShortcutLaunch.Connection(scope: scope, epoch: 1, online: true, hasDirectory: true, liveCall: false)
        let reconnected = OCVoiceShortcutLaunch.Connection(scope: scope, epoch: 2, online: true, hasDirectory: true, liveCall: false)

        #expect(launch.start(in: asleep) { _ in .finished } == nil)
        #expect(launch.pending == request)
        let first = try #require(launch.start(in: awake) { _ in .awaitReconnect })
        await first.value
        #expect(launch.pending == request)
        #expect(launch.start(in: awake) { _ in .finished } == nil)
        let second = try #require(launch.start(in: reconnected) { _ in .finished })
        await second.value
        #expect(launch.pending == nil)
    }

    @Test func anExistingCallCanBeReopenedWithoutWaitingForTheDirectory() async throws {
        let launch = OCVoiceShortcutLaunch()
        launch.submit(profile: "https://fixture.invalid")
        let existing = OCVoiceShortcutLaunch.Connection(scope: UUID(), epoch: 1, online: true, hasDirectory: false, liveCall: true)
        let task = try #require(launch.start(in: existing) { _ in .finished })
        await task.value
        #expect(launch.pending == nil)
    }

    @Test(arguments: ["sheet", "tab", "channel"])
    func aLaterDestinationCancelsATapEvenWhenNothingIsLoading(action: String) throws {
        let launch = OCVoiceShortcutLaunch()
        let profile = "https://fixture.invalid"
        let server = OCServerSelection(loadToken: { _ in nil }, transport: nil)
        let api = try OCAPI(baseURL: #require(URL(string: profile)), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        server.resume(api, snapshot: nil)
        let app = OpenCodeApplication(server: server, voiceShortcutLaunch: launch)
        let workspace = OCWorkspace(api: api, profile: profile + "/" + UUID().uuidString)
        app.workspace = workspace
        defer { workspace.deactivate(); api.transport.retire() }
        launch.submit(profile: workspace.profile)
        let sleeping = OCVoiceShortcutLaunch.Connection(scope: api.scopeID, epoch: 1, online: true, hasDirectory: false, liveCall: false)
        #expect(launch.start(in: sleeping) { _ in .finished } == nil)
        try #require(launch.pending != nil)

        switch action {
        case "sheet": app.present(.settings)
        case "tab": app.choose(.chat)
        default:
            let row = try OCSession(raw: ["id": "ses_fixture", "title": "Fixture"])
            app.chooseSession(row, in: workspace, openingSettings: false, keepsTasksOpen: false, split: false)
        }

        #expect(launch.pending == nil)
        let ready = OCVoiceShortcutLaunch.Connection(scope: api.scopeID, epoch: 1, online: true, hasDirectory: true, liveCall: false)
        #expect(launch.start(in: ready) { _ in .finished } == nil)
    }

    @Test func theLiveCallCanOpenOfflineButAnEndingCallMustWait() async throws {
        let launch = OCVoiceShortcutLaunch()
        launch.submit(profile: "https://fixture.invalid")
        let scope = UUID()
        let ending = OCVoiceShortcutLaunch.Connection(scope: scope, epoch: 1, online: true, hasDirectory: true,
                                                       liveCall: false, endingCall: true)
        #expect(launch.start(in: ending) { _ in .finished } == nil)
        #expect(launch.pending != nil)
        let running = OCVoiceShortcutLaunch.Connection(scope: scope, epoch: 1, online: false, hasDirectory: false, liveCall: true)
        let reopen = try #require(launch.start(in: running) { _ in .finished })
        await reopen.value
        #expect(launch.pending == nil)
    }

    @Test func aCallEndingBeforeReopenCanResolveTheFolderOnceOnTheSameConnection() async throws {
        let launch = OCVoiceShortcutLaunch()
        launch.submit(profile: "https://fixture.invalid")
        let scope = UUID()
        let call = OCVoiceShortcutLaunch.Connection(scope: scope, epoch: 1, online: true, hasDirectory: false, liveCall: true)
        let first = try #require(launch.start(in: call) { _ in .awaitReconnect })
        await first.value
        #expect(launch.pending != nil)
        let folder = OCVoiceShortcutLaunch.Connection(scope: scope, epoch: 1, online: true, hasDirectory: true, liveCall: false)
        let retry = try #require(launch.start(in: folder) { _ in .awaitReconnect })
        await retry.value
        #expect(launch.start(in: folder) { _ in .finished } == nil)
    }
    @Test func aNewNavigationDisarmsThisTapButDoesNotDisarmTheNextOne() async throws {
        let launch = OCVoiceShortcutLaunch()
        let profile = "https://fixture.invalid"
        let ready = OCVoiceShortcutLaunch.Connection(scope: UUID(), epoch: 1, online: true, hasDirectory: true, liveCall: false)
        launch.submit(profile: profile)
        let previous = try #require(launch.pending)
        launch.userNavigated()
        #expect(!launch.isCurrent(previous))
        #expect(launch.start(in: ready) { _ in .finished } == nil)

        launch.submit(profile: profile)
        let next = try #require(launch.pending)
        #expect(launch.isCurrent(next))
        #expect(!launch.isCurrent(previous))
        let task = try #require(launch.start(in: ready) { tap in
            #expect(launch.isCurrent(tap))
            return .finished
        })
        await task.value
        #expect(launch.pending == nil)
    }

    @Test func temporaryPresentationWorkDoesNotSpendTheFolderAttempt() async throws {
        let launch = OCVoiceShortcutLaunch()
        launch.submit(profile: "https://fixture.invalid")
        let ready = OCVoiceShortcutLaunch.Connection(scope: UUID(), epoch: 1, online: true, hasDirectory: true, liveCall: false)
        let blocked = try #require(launch.start(in: ready) { _ in .waitForReadiness })
        await blocked.value
        let unblocked = try #require(launch.start(in: ready) { _ in .finished })
        await unblocked.value
        #expect(launch.pending == nil)
    }

    @Test func coldLayoutChangesDoNotCountAsNavigationButAReaderOrTaskPageDoes() throws {
        let launch = OCVoiceShortcutLaunch()
        let profile = "https://fixture.invalid"
        let app = OpenCodeApplication(server: OCServerSelection(defaults: nil), voiceShortcutLaunch: launch)
        let api = try OCAPI(baseURL: #require(URL(string: profile)), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: profile)
        app.workspace = workspace
        defer { workspace.deactivate(); api.transport.retire() }

        launch.submit(profile: profile)
        let pending = try #require(launch.pending)
        app.tab = .tasks // Cold wide iPad layout.
        app.tab = .chat  // Unfold or resize back to the chat.
        #expect(launch.isCurrent(pending))
        app.chooseTaskPage("ses_task")
        #expect(!launch.isCurrent(pending))

        launch.submit(profile: profile)
        let next = try #require(launch.pending)
        let artifact = try #require(OCArtifactItem(link: "Artifacts/Plan.md", directory: "/fixture", title: "Plan"))
        app.open(.artifact(artifact))
        #expect(!launch.isCurrent(next))
    }
}

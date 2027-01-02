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
}

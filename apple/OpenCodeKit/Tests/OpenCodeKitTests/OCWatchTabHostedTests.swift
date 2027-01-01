#if os(macOS)
import AppKit
import Observation
import SwiftUI
import Testing
import Synchronization
import WebKit
@testable import OpenCodeKit

enum WatchHiddenChange: CaseIterable, Sendable {
    case newActivity, differentScreen, differentChat, background, reconnect, restart, takeover, password, inwardPull
}

@MainActor @Observable private final class WatchTabScene {
    var phase: ScenePhase = .active
}

private struct WatchTabSceneHost<Content: View>: View {
    let scene: WatchTabScene
    let content: Content

    var body: some View { content.environment(\.scenePhase, scene.phase) }
}

@MainActor @Suite(.serialized)
struct OCWatchTabHostedTests {
    @Test(arguments: WatchHiddenChange.allCases)
    func anOwnerHiddenViewerStaysAtTheEdge(_ change: WatchHiddenChange) async throws {
        let suite = "watch-relaunch-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let fixture = try await WatchTabHost(.folded, preferences: preferences)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
        if change == .newActivity {
            try fixture.press("watch.hide")
        } else {
            try await fixture.dragIntoDrawer()
        }

        switch change {
        case .newActivity:
            fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
            try fixture.seedStill()
        case .differentScreen:
            try fixture.seedStill(session: "ses_watch_tab_other")
            try #require(try await fixture.wait { fixture.value("watch.show")?.contains("2 screens open") == true })
            fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
        case .differentChat:
            let sibling = try #require(fixture.workspace.sessions.first { $0.id == "ses_watch_tab_sidebar" })
            fixture.workspace.select(sibling)
            try #require(try await fixture.wait { fixture.workspace.activeID == sibling.id })
        case .background:
            fixture.scene.phase = .background
            try #require(try await fixture.wait { fixture.frame("watch.show") == nil && fixture.frame("watch.open") == nil })
            fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
            try fixture.seedStill(session: "ses_watch_tab_other")
            fixture.scene.phase = .active
        case .reconnect:
            fixture.workspace.isOnline = false
            fixture.watch.close()
            try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
            fixture.workspace.isOnline = true
            fixture.watch.accept("server.connected", [:])
            try fixture.seedStill(session: "ses_watch_tab_other")
        case .restart:
            fixture.close()
            let restartedPreferences: UserDefaults = try #require(UserDefaults(suiteName: suite))
            let restarted = try await WatchTabHost(.folded, preferences: restartedPreferences)
            defer { restarted.close() }
            try restarted.seedStill(session: "ses_watch_tab_other")
            try await restarted.assertPutAwayThenRestore()
            return
        case .takeover, .password:
            WatchTabServer.request.withLock { $0 = change }
            defer { WatchTabServer.request.withLock { $0 = nil } }
            if change == .takeover {
                await fixture.workspace.refreshTakeovers()
                try #require(try await fixture.wait { fixture.frame("takeover.title") != nil })
            } else {
                await fixture.workspace.refreshSecrets()
                try #require(try await fixture.wait { fixture.frame("secret.title") != nil })
            }
            fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
            try await fixture.tick()
            #expect(fixture.value("watch.show")?.contains("a conversation needs you") == true)
            #expect(fixture.frame("watch.open") == nil)
            return
        case .inwardPull:
            let tab = try #require(fixture.frame("watch.show"))
            _ = try await fixture.drag(from: tab.center, to: CGPoint(x: tab.midX - 80, y: tab.midY))
            try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.frame("watch.show") == nil })
            return
        }
        try await fixture.assertPutAwayThenRestore()
    }

    @Test func aHiddenViewerDropsItsArrowWhenNothingIsLeftAndKeepsItHiddenWhenTheScreenReturns() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })

        fixture.watch.accept("session.deleted", ["sessionID": "ses_watch_tab"])
        try #require(try await fixture.wait { fixture.frame("watch.show") == nil && fixture.frame("watch.open") == nil },
                     "A hidden viewer must not leave an arrow behind when no screen is left.")
        #expect(fixture.putAway)

        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil },
                     "A returning screen shows the arrow again without sliding the picture out.")
        #expect(fixture.putAway)
        try fixture.press("watch.show")
        try #require(try await fixture.wait {
            fixture.frame("watch.open") != nil && fixture.frame("watch.show") == nil && fixture.hasStillPixels()
        })
    }

    @Test func tappingTheArrowJustAfterTheScreenEndsShowsTheLastPictureMarkedFinished() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })

        fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
        try await fixture.tick()
        try #require(fixture.frame("watch.show") != nil, "The ended screen stays reachable for its brief notice.")
        try fixture.press("watch.show")
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels() },
                     "Tapping the arrow when the screen just ended shows its last picture instead of vanishing.")
        #expect(fixture.label("watch.open")?.contains("Finished") == true, "The last picture is marked as ended.")
        #expect(fixture.frame("watch.show") == nil)
    }

    @Test func aPendingRequestVisibleInChatLeavesNoArrowToOpen() async throws {
        let suite = "watch-arrow-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(true, forKey: "unbound.watch.putAway")
        WatchTabServer.request.withLock { $0 = .password }
        defer { WatchTabServer.request.withLock { $0 = nil } }
        let fixture = try await WatchTabHost(.folded, preferences: preferences)
        defer { fixture.close() }
        await fixture.workspace.refreshSecrets()
        try #require(try await fixture.wait { fixture.frame("secret.title") != nil },
                     "The password card is already in this chat.")
        for _ in 0..<4 { try await fixture.tick() }
        #expect(fixture.frame("watch.show") == nil,
                "A card already in the chat needs no standalone arrow when Watch has nothing of its own to open.")
        #expect(fixture.putAway)
    }

    @Test func aPendingRequestInAnotherChatOpensThatRequestWhenTapped() async throws {
        let suite = "watch-arrow-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(true, forKey: "unbound.watch.putAway")
        WatchTabServer.request.withLock { $0 = .password }
        defer { WatchTabServer.request.withLock { $0 = nil } }
        let fixture = try await WatchTabHost(.folded, preferences: preferences)
        defer { fixture.close() }
        await fixture.workspace.refreshSecrets()
        try #require(try await fixture.wait { fixture.frame("secret.title") != nil })
        let sibling = try #require(fixture.workspace.sessions.first { $0.id == "ses_watch_tab_sidebar" })
        fixture.workspace.select(sibling)
        try #require(try await fixture.wait { fixture.workspace.activeID == sibling.id })
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil },
                     "A request in another conversation needs an arrow to reach it.")
        #expect(fixture.frame("secret.title") == nil, "Its card is not visible in this conversation.")
        try fixture.press("watch.show")
        try #require(try await fixture.wait {
            fixture.workspace.activeID == "ses_watch_tab" && fixture.frame("secret.title") != nil
        }, "Tapping the arrow opens the conversation where the request can be answered.")
    }

    @Test func offlineWithoutATargetLeavesNoArrow() async throws {
        let suite = "watch-arrow-" + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(true, forKey: "unbound.watch.putAway")
        let fixture = try await WatchTabHost(.folded, preferences: preferences)
        defer { fixture.close() }
        fixture.workspace.isOnline = false
        try await fixture.tick()
        #expect(fixture.frame("watch.show") == nil && fixture.frame("watch.open") == nil,
                "With no screen to reach, going offline leaves no arrow behind.")
        #expect(fixture.putAway)
    }

    @Test func offlineWithPixelsRestoresTheFloatingPicture() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
        fixture.workspace.isOnline = false
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
        try fixture.press("watch.show")
        #expect(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels() })
        #expect(fixture.watch.opened == nil, "An offline tap must not open a sheet.")
    }

    @Test func everyDrawnArrowTapOpensSomething() async throws {
        do {
            let fixture = try await WatchTabHost(.folded)
            defer { fixture.close() }
            try fixture.seedStill()
            try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
            try fixture.press("watch.hide")
            try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
            try fixture.press("watch.show")
            try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels() })
        }
        do {
            let fixture = try await WatchTabHost(.folded)
            defer { fixture.close() }
            try fixture.seedStill()
            try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
            try fixture.press("watch.hide")
            try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
            fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
            try await fixture.tick()
            try #require(fixture.frame("watch.show") != nil)
            try fixture.press("watch.show")
            try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels() })
        }
        do {
            let suite = "watch-arrow-" + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            preferences.set(true, forKey: "unbound.watch.putAway")
            let fixture = try await WatchTabHost(.folded, preferences: preferences)
            defer { fixture.close() }
            fixture.seed("mac-studio_window")
            for _ in 0..<4 { try await fixture.tick() }
            #expect(fixture.frame("watch.show") == nil, "A screen without pixels must not advertise its text detail.")
            #expect(fixture.putAway)
        }
        do {
            let fixture = try await WatchTabHost(.folded)
            defer { fixture.close() }
            try fixture.seedStill()
            try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
            try fixture.press("watch.hide")
            try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
            fixture.workspace.isOnline = false
            try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
            try fixture.press("watch.show")
            try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels() })
            #expect(fixture.watch.opened == nil)
        }
        do {
            let suite = "watch-arrow-" + UUID().uuidString
            let preferences = try #require(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            preferences.set(true, forKey: "unbound.watch.putAway")
            WatchTabServer.request.withLock { $0 = .password }
            defer { WatchTabServer.request.withLock { $0 = nil } }
            let fixture = try await WatchTabHost(.folded, preferences: preferences)
            defer { fixture.close() }
            await fixture.workspace.refreshSecrets()
            try #require(try await fixture.wait { fixture.frame("secret.title") != nil })
            let sibling = try #require(fixture.workspace.sessions.first { $0.id == "ses_watch_tab_sidebar" })
            fixture.workspace.select(sibling)
            try #require(try await fixture.wait { fixture.workspace.activeID == sibling.id })
            try #require(try await fixture.wait { fixture.frame("watch.show") != nil })
            try fixture.press("watch.show")
            try #require(try await fixture.wait {
                fixture.workspace.activeID == "ses_watch_tab" && fixture.frame("secret.title") != nil
            })
        }
    }

    @Test func theArrowStaysWhileARunningTaskLoadsItsNextFrame() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })

        fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
        try await fixture.tick()
        #expect(fixture.frame("watch.show") != nil)
        fixture.seed("browse_screenshot")
        for _ in 0..<8 {
            try await fixture.tick()
            #expect(fixture.frame("watch.show") != nil, "The arrow must not flicker while the next step has no picture yet.")
            #expect(fixture.frame("watch.open") == nil)
        }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil })
        for _ in 0..<8 {
            try await fixture.tick()
            #expect(fixture.frame("watch.show") != nil, "The arrow must not flicker while a new frame loads.")
            #expect(fixture.frame("watch.open") == nil)
        }
        try fixture.press("watch.show")
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels() })
    }

    @Test func aBrowseActionWithoutPixelsDoesNotOpenTheTextList() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        fixture.defaults.set(true, forKey: "unbound.watch.putAway")
        fixture.seed("browse_click")
        for _ in 0..<4 { try await fixture.tick() }

        // Exercising the old arrow, if present, makes the reported fallback visible.
        let showedArrow = fixture.frame("watch.show") != nil
        if showedArrow {
            try fixture.press("watch.show")
            _ = try await fixture.wait(milliseconds: 500) { fixture.watch.opened != nil }
        }
        #expect(fixture.watch.opened == nil, "A pictureless agent must never send the arrow to the text list.")
        #expect(!showedArrow, "There was no picture or pending request for an arrow to open.")
        #expect(fixture.putAway)
    }

    @Test(arguments: [5.0, 60.0, 76.0])
    func theLastPictureBridgesAgentTurnover(_ gap: Double) async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        let pictured = "ses_watch_tab"
        let next = "ses_watch_tab_sidebar"
        try fixture.seedStill(tool: "mac-studio_see")
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels() })
        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil })

        fixture.watch.accept("session.execution.succeeded", ["sessionID": .string(pictured)],
                             now: .now.addingTimeInterval(-gap))
        // Wait past the old three-second log expiry without waiting a real minute.
        try #require(try await fixture.wait { fixture.watch.log[pictured] == nil })
        if gap > 75 {
            #expect(fixture.frame("watch.show") == nil, "The last picture must expire, not leave a permanent arrow.")
            #expect(fixture.putAway)
            return
        }
        #expect(fixture.frame("watch.show") != nil, "The arrow disappeared during the \(gap)-second pause.")

        fixture.seed("browse_click", session: next)
        fixture.seed("mac-studio_window", session: next)
        let sibling = try #require(fixture.workspace.sessions.first { $0.id == next })
        fixture.workspace.select(sibling)
        try #require(try await fixture.wait { fixture.workspace.activeID == next })
        try await fixture.tick()
        #expect(fixture.putAway && fixture.frame("watch.open") == nil)
        try #require(fixture.frame("watch.show") != nil)
        try fixture.press("watch.show")
        let openedPicture = try await fixture.wait {
            fixture.frame("watch.open") != nil && fixture.hasStillPixels()
        }
        #expect(openedPicture, "A newer, pictureless agent must not beat the last actual picture.")
        #expect(fixture.label("watch.open")?.contains("Finished") == true)
        #expect(fixture.watch.opened == nil, "The arrow restores the floating viewer, not the text list.")
    }

    @Test func aDeletedConversationDropsItsHeldPictureEvenAfterItsTurnExpired() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
        try fixture.press("watch.hide")
        let session = "ses_watch_tab"
        fixture.watch.accept("session.execution.succeeded", ["sessionID": .string(session)],
                             now: .now.addingTimeInterval(-5))
        try #require(try await fixture.wait { fixture.watch.log[session] == nil && fixture.frame("watch.show") != nil })
        fixture.watch.accept("session.deleted", ["sessionID": .string(session)])
        #expect(try await fixture.wait { fixture.frame("watch.show") == nil && fixture.frame("watch.open") == nil })
    }

    @Test func tappingThePictureRevealsTemporaryControlsInsteadOfOpeningDetail() async throws {
        let fixture = try await WatchTabHost(.folded, assistiveControls: false)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.hasStillPixels() })
        #expect(fixture.frame("watch.hide") == nil && fixture.frame("watch.expand") == nil)

        try fixture.press("watch.open")
        try #require(try await fixture.wait {
            fixture.frame("watch.hide") != nil && fixture.frame("watch.expand") != nil && fixture.hasStillPixels()
        })
        #expect(fixture.watch.opened == nil)
        try #require(try await fixture.wait(milliseconds: 4_000) {
            fixture.frame("watch.hide") == nil && fixture.frame("watch.expand") == nil && fixture.hasStillPixels()
        })
        #expect(fixture.frame("watch.show") == nil, "Hiding controls must not tuck the picture.")

        try fixture.press("watch.open")
        try #require(try await fixture.wait { fixture.frame("watch.expand") != nil })
        try fixture.press("watch.expand")
        #expect(fixture.watch.opened != nil, "There is still an explicit larger-view action.")
    }

    @Test func activeTakeOverIsReachableBeforeTheOtherControlsAreRevealed() async throws {
        let fixture = try await WatchTabHost(.folded, assistiveControls: false)
        defer { fixture.close() }
        fixture.seed("server-chrome_browser_navigate")
        let web = try await fixture.liveSurface()
        try await fixture.frameSource(in: web)
        try await fixture.publishFrame(in: web, color: "#ff00ff")
        try #require(try await fixture.wait { fixture.hasStillPixels() && fixture.frame("watch.takeover") != nil })
        #expect(fixture.frame("watch.hide") == nil && fixture.frame("watch.expand") == nil)
    }

    @Test func assistiveControlsStayReachableAfterTheRevealTimer() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.hide") != nil && fixture.hasStillPixels() })
        try fixture.press("watch.open")
        let disappeared = try await fixture.wait(milliseconds: 3_500) {
            fixture.frame("watch.hide") == nil || fixture.frame("watch.expand") == nil
        }
        #expect(!disappeared)
        #expect(fixture.watch.opened == nil)
    }

    @Test func aReadyLivePictureWinsWhileTucked() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels() })
        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil })
        fixture.seed("server-chrome_browser_navigate", session: "ses_watch_tab_sidebar")
        let web = try await fixture.liveSurface()
        try await fixture.frameSource(in: web)
        #expect(fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil)
        try await fixture.publishFrame(in: web, color: "#00ff00")
        try #require(try await fixture.wait { fixture.label("watch.show")?.contains("Shared Chrome") == true })
        fixture.seed("browse_click", session: "ses_watch_third")
        try fixture.press("watch.show")
        #expect(try await fixture.wait { fixture.frame("watch.open") != nil && fixture.hasStillPixels(green: true) })
        #expect(fixture.watch.opened == nil)
    }

    @Test(arguments: [false, true])
    func aHeldBroadcastHasNoErrorOrRetryAfterItStops(_ finished: Bool) async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        fixture.seed("server-chrome_browser_navigate")
        let web = try await fixture.liveSurface()
        try await fixture.frameSource(in: web)
        try await fixture.publishFrame(in: web, color: "#ff00ff")
        try #require(try await fixture.wait { fixture.hasStillPixels() })
        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil })
        try fixture.press("watch.show")
        try #require(try await fixture.wait { fixture.hasStillPixels() })

        fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
        if !finished {
            // The next turn reads the browser without starting a new broadcast.
            fixture.seed("server-chrome_browser_snapshot")
        }
        try #require(try await fixture.wait { fixture.liveWebViews.isEmpty && fixture.hasStillPixels() })
        #expect(fixture.watch.log["ses_watch_tab"]?.isOver == finished)
        #expect(fixture.frame("watch.retry") == nil, "There is no broadcast to reload.")
        #expect(fixture.frame("watch.reopening") == nil, "Don’t cover retained pixels with a missing-picture error.")
        let status = fixture.value("watch.open")
        #expect(status?.hasSuffix(finished ? "Last picture · Finished" : "Last picture") == true)
        #expect((fixture.frame("watch.takeover") != nil) == !finished)
        #expect(fixture.watch.opened == nil)
    }

    @Test func aBroadcastThatEndsWithoutPixelsLeavesNoWindowOrArrow() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        fixture.defaults.set(true, forKey: "unbound.watch.putAway")
        fixture.seed("server-chrome_browser_navigate")
        _ = try await fixture.liveSurface() // It has a player but has emitted no frames.
        fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
        try #require(try await fixture.wait { fixture.liveWebViews.isEmpty })
        #expect(fixture.frame("watch.open") == nil && fixture.frame("watch.show") == nil)
        #expect(fixture.frame("watch.retry") == nil)
    }

    @Test func aLiveFailureKeepsItsPictureAndCanRecoverAndSwitchScreens() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        fixture.seed("server-chrome_browser_navigate")
        let web = try await fixture.liveSurface()
        try await fixture.frameSource(in: web)
        try await fixture.publishFrame(in: web, color: "#ff00ff")
        try #require(try await fixture.wait { fixture.hasStillPixels() })
        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.show") != nil })
        try fixture.press("watch.show")
        try #require(try await fixture.wait { fixture.hasStillPixels() })
        try await fixture.sendWebState("disconnected", in: web)
        let reconnect = try await fixture.liveSurface(excluding: web)
        try await fixture.frameSource(in: reconnect)
        try #require(try await fixture.wait(milliseconds: 7_000) { fixture.frame("watch.retry") != nil })
        let retainsPixels = try await fixture.wait { fixture.hasStillPixels() }
        #expect(retainsPixels, "A real connection failure must leave the last pixels visible.")
        let retryLabel = fixture.label("watch.retry")
        #expect(retryLabel?.hasSuffix("the screen.") == true,
                "The accessible retry action also says why the live connection failed.")
        #expect(fixture.frame("watch.reopening") == nil)

        try fixture.press("watch.retry")
        let replacement = try await fixture.liveSurface(excluding: reconnect)
        try await fixture.frameSource(in: replacement)
        try await fixture.publishFrame(in: replacement, color: "#00ff00")
        try #require(try await fixture.wait { fixture.hasStillPixels(green: true) })
        #expect(fixture.frame("watch.retry") == nil && fixture.value("watch.open")?.contains("screen.") != true)

        try fixture.seedStill(session: "ses_watch_tab_sidebar")
        try #require(try await fixture.wait { fixture.frame("watch.choose") != nil })
        try fixture.press("watch.next")
        try #require(try await fixture.wait { fixture.hasStillPixels() })
        #expect(fixture.frame("watch.retry") == nil && fixture.value("watch.open")?.contains("screen.") != true,
                "Neither retry nor stale status should move to a different picture.")
        #expect(fixture.watch.opened == nil)
    }

    @Test func longAncestryKeepsTheKnownWatchControlsWithoutClaimingAName() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WatchTabServer.self]
        let address = try #require(URL(string: "https://127.0.0.254:1"))
        let api = try OCAPI(baseURL: address, token: "fixture-only", transport: URLSession(configuration: configuration))
        let watch = OCWorkspace(api: api, profile: "watch-ancestry-fixture").watch
        let known = try #require(await watch.owner(of: "ses_watch_chain_1"))
        #expect(known.line.count == 6 && known.rootID == "ses_watch_chain_6")
        #expect(known.watchTitle == nil && known.watchTask == nil)
        let root = try #require(await watch.owner(of: "ses_watch_tab"))
        #expect(root.watchTitle == "Watch fixture")
    }

    @Test(arguments: WatchTabViewport.allCases, WatchCountAppearance.allCases)
    func aSharedPictureNamesTheMostRecentConversation(_ viewport: WatchTabViewport, _ appearance: WatchCountAppearance) async throws {
        let fixture = try await WatchTabHost(viewport, appearance: appearance.scheme, namesReview: true)
        defer { fixture.close() }
        let worker = "ses_watch_names_worker"
        fixture.seed("server-chrome_browser_navigate", session: worker)
        let web = try await fixture.liveSurface()
        try await fixture.frameSource(in: web)
        try await fixture.publishReviewFrame(in: web)
        try #require(try await fixture.wait { fixture.label("watch.open") == "Shared Chrome" },
                     "Let the selected live renderer admit its pixels before adding a second pictured screen.")
        fixture.seed("server-chrome_browser_click", session: "ses_watch_names_paperclip")
        fixture.seed("server-chrome_browser_click", session: worker)
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.watch.owners[worker]?.name == "Maple" }, "Resolve the worker to Maple.")
        try #require(try await fixture.wait { fixture.watch.owners["ses_watch_names_paperclip"]?.name == "Paperclip" }, "Resolve the second Chrome conversation.")
        try #require(try await fixture.wait { fixture.label("watch.open") == "Shared Chrome" && fixture.frame("watch.choose") != nil },
                     "A separate screenshot increases the count without replacing Shared Chrome.")
        let baseline = ProcessInfo.processInfo.environment["OC_WATCH_NAMES_VARIANT"] == "before"
        if !baseline {
            try #require(try await fixture.wait { fixture.value("watch.open")?.contains("Last used by Maple") == true })
            #expect(fixture.value("watch.open")?.contains("Verify the release notes for every supported device") == true)
            #expect(fixture.value("watch.open")?.contains("1 other conversation") == true)
        }
        try await fixture.captureNamesReview("\(viewport)-\(appearance)")
        if !baseline, viewport == .unfolded {
            if appearance == .dark {
                try await Task.sleep(for: .milliseconds(4_250))
                #expect(fixture.value("watch.open")?.contains("Last used by Maple") == true,
                        "The spoken attribution stays available after the visual caption fades.")
            }
            try await fixture.checkAndCaptureNamesDetails(appearance)
        }
    }

    @Test(arguments: WatchTabViewport.allCases, WatchCountAppearance.allCases)
    func theScreenCountReplacesTheCaption(_ viewport: WatchTabViewport, _ appearance: WatchCountAppearance) async throws {
        let fixture = try await WatchTabHost(viewport, appearance: appearance.scheme)
        defer { fixture.close() }
        try #require(try await fixture.wait { fixture.frame("conversation.composer") != nil })
        let originalComposer = try #require(fixture.frame("conversation.composer"))
        fixture.seed("server-chrome_browser_navigate")
        let web = try await fixture.liveSurface()
        try await fixture.frameSource(in: web)
        try await fixture.publishReviewFrame(in: web)
        try #require(try await fixture.wait { fixture.label("watch.open") == "Shared Chrome" })
        #expect(fixture.frame("conversation.composer") == originalComposer,
                "An automatic Watch picture cannot change the message box's frame.")
        #expect(fixture.frame("watch.choose") == nil, "One pictured screen must not get a count button.")
        #expect(fixture.frame("watch.previous") == nil && fixture.frame("watch.next") == nil)

        try fixture.seedStill(session: "ses_watch_tab_sidebar")
        try fixture.seedStill(session: "ses_watch_tab_other")
        try #require(try await fixture.wait {
            let label = fixture.label("watch.choose") ?? ""
            return label.contains("of 3") || label.contains("3 screens open")
        }, "The isolated fixture must supply three pictured screens.")
        try fixture.captureCountReview("\(viewport)-\(appearance)")
        let dot = try #require(fixture.frame("watch.choose"))
        let stop = try #require(fixture.frame("watch.stop"))
        let hide = try #require(fixture.frame("watch.hide"))
        let takeover = try #require(fixture.frame("watch.takeover"))
        let picture = try #require(fixture.frame("watch.open"))
        #expect(fixture.label("watch.choose") == "3 screens open, showing Shared Chrome")
        #expect(dot.width >= 44 && dot.height >= 44)
        #expect(abs(dot.width - stop.width) < 2 && abs(dot.height - stop.height) < 2)
        #expect(abs(dot.midX - stop.midX) < 2 && dot.midY < stop.midY)
        #expect(!dot.intersects(stop) && !dot.intersects(hide) && !dot.intersects(takeover))
        #expect(picture.contains(takeover) && takeover.height >= 44 && takeover.width >= 44)
        #expect(picture.minY >= originalComposer.maxY)
        let previous = try #require(fixture.frame("watch.previous"))
        let next = try #require(fixture.frame("watch.next"))
        #expect(previous.maxX <= takeover.minX && takeover.maxX <= next.minX)

        if viewport == .unfolded, appearance == .dark {
            // AppKit may constrain a native sheet to the physical display, even
            // for an offscreen parent. Render the real picker in its own private
            // offscreen host instead. No foreground window or simulator is used.
            try fixture.captureCountPicker()
            try fixture.press("watch.next")
            try #require(try await fixture.wait { fixture.label("watch.open")?.contains("Another channel") == true },
                         "The next arrow still chooses the next pictured screen.")
            try fixture.press("watch.next")
            try #require(try await fixture.wait { fixture.label("watch.open")?.contains("Review notes") == true },
                         "The next arrow still cycles through screens.")
            try fixture.press("watch.previous")
            try #require(try await fixture.wait { fixture.label("watch.open")?.contains("Another channel") == true },
                         "The previous arrow still cycles back.")
        }
    }

    @Test(arguments: [false, true])
    func cyclingAcrossTheWrapKeepsThePictureThroughDelayedLiveReplacement(_ liveFirst: Bool) async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        let live = "ses_watch_tab"
        let firstStill = "ses_watch_tab_sidebar"
        let secondStill = "ses_watch_tab_other"
        let turnover = "ses_watch_names_missing"
        let cyan = NSColor(deviceRed: 0, green: 1, blue: 1, alpha: 1)
        var oldLive: WKWebView? = nil

        if liveFirst {
            fixture.seed("server-chrome_browser_navigate", session: live)
            let surface = try await fixture.settledLiveSurface()
            oldLive = surface
            try await fixture.frameSource(in: surface)
            try await fixture.publishFrame(in: surface, color: "#00ff00")
            try #require(try await fixture.wait { fixture.hasStillPixels(green: true) })
        }
        try fixture.seedStill(session: firstStill)
        if !liveFirst { try #require(try await fixture.wait { fixture.hasStillPixels() }) }
        try fixture.seedStill(session: secondStill, ink: cyan, width: 50, height: 80)
        if !liveFirst { fixture.seed("server-chrome_browser_navigate", session: live) }
        try #require(try await fixture.wait { fixture.frame("watch.next") != nil })
        let panel = try #require(fixture.frame("watch.open"))
        if liveFirst {
            try fixture.press("watch.next")
            try #require(try await fixture.wait { fixture.hasStillPixels() })
        }
        try fixture.press("watch.next")
        try #require(try await fixture.wait { fixture.hasCyanPixels() }, "Confirm the second distinct still before wrapping.")
        #expect(fixture.frame("watch.open") == panel, "A portrait replacement keeps the current panel in place.")

        let direction: String
        if liveFirst {
            direction = "watch.next" // The last still wraps forward to the first (live) source.
        } else {
            try fixture.press("watch.next")
            let surface = try await fixture.settledLiveSurface()
            oldLive = surface
            try await fixture.frameSource(in: surface)
            try await fixture.publishFrame(in: surface, color: "#00ff00")
            try #require(try await fixture.wait { fixture.hasStillPixels(green: true) })
            try fixture.press("watch.next")
            try #require(try await fixture.wait { fixture.hasStillPixels() }, "Forward wrap from last live source to first still.")
            direction = "watch.previous" // The first still wraps backward to the last (live) source.
        }
        let origin = try #require(fixture.frame("watch.open"))
        let wrap = liveFirst ? "forward" : "backward"
        let requestedAt = ContinuousClock.now
        try fixture.press(direction)
        let replacement = try await fixture.settledLiveSurface(excluding: oldLive)
        try await fixture.frameSource(in: replacement) // The real player is mounted, but the fixture will not send pixels yet.
        try fixture.capture("cycle-\(wrap)-pending")

        // Add a new pictured member and finish an existing one while the live view is waiting.
        // The retained frame must not vanish even if it belonged to the member that just finished.
        try fixture.seedStill(session: turnover, ink: cyan)
        try #require(fixture.watch.log[turnover]?.picture != nil)
        fixture.watch.accept("session.execution.succeeded", ["sessionID": .string(secondStill)])
        var continuouslyVisible = true
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(90))
            try await fixture.tick()
            let frame = fixture.frame("watch.open")
            let stationary = frame.map { abs($0.midX - origin.midX) < 2 && abs($0.midY - origin.midY) < 2 } == true
            let samePixels = liveFirst ? fixture.hasCyanPixels() : fixture.hasStillPixels()
            continuouslyVisible = stationary && samePixels && fixture.frame("watch.show") == nil
                && fixture.watch.opened == nil && continuouslyVisible
        }
        #expect(continuouslyVisible, "\(wrap) wrap: keep real picture pixels in the same place through the delayed handoff and roster refresh.")
        try fixture.capture("cycle-\(wrap)-roster-refresh")
        fixture.watch.accept("session.execution.succeeded", ["sessionID": .string(turnover)])

        try #require(ContinuousClock.now - requestedAt < .seconds(7) && fixture.liveWebViews.contains { $0 === replacement },
                     "Publish the test frame to the requested player before Watch's separate timeout test applies.")
        try await fixture.publishFrame(in: replacement, color: "#00ff00")
        try #require(try await fixture.wait { fixture.hasStillPixels(green: true) },
                     "The prepared live picture should cover the new player while it connects.")
        fixture.assertPictureOnly("Replacement picture ready")
        let displayed = try await fixture.settledLiveSurface(excluding: replacement)
        try await fixture.frameSource(in: displayed)
        try #require(fixture.hasStillPixels(green: true), "The prepared frame must still be drawn during reconnect.")
        try await fixture.publishFrame(in: displayed, color: "#00ffff")
        try #require(try await fixture.wait { fixture.hasCyanPixels() }, "The displayed player must receive new pixels.")
        fixture.assertPictureOnly("The new live player is drawing")
        try fixture.press(liveFirst ? "watch.previous" : "watch.next")
        try #require(try await fixture.wait { fixture.hasStillPixels() }, "Skip the sources that finished without opening a list.")
        fixture.assertPictureOnly("Opposite wrap after the roster changed")
    }

    @Test(arguments: [true, false])
    func aCyclingDestinationThatEndsOrTimesOutIsSkippedSilently(_ finished: Bool) async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill(session: "ses_watch_tab_sidebar")
        try #require(try await fixture.wait { fixture.hasStillPixels() })
        fixture.seed("server-chrome_browser_navigate")
        try fixture.seedStill(session: "ses_watch_tab_other", ink: NSColor(deviceRed: 0, green: 1, blue: 1, alpha: 1))
        try #require(try await fixture.wait { fixture.frame("watch.next") != nil })
        try fixture.press("watch.next")
        let web = try await fixture.settledLiveSurface()
        try await fixture.frameSource(in: web)
        if finished { fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"]) }
        try #require(try await fixture.wait(milliseconds: 10_000) { fixture.hasCyanPixels() },
                     "A gone destination must hand off to the next pictured source without opening a sheet.")
        fixture.assertPictureOnly("After the pending destination ended or failed to provide a frame")
    }

    @Test(arguments: [false, true])
    func anEndedPictureHandsOffToAnAlreadyDecodedPicture(_ sameConversation: Bool) async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        if !sameConversation {
            try fixture.seedStill(session: "ses_watch_tab_sidebar")
            try #require(try await fixture.wait { fixture.hasStillPixels() })
            try fixture.seedStill(session: "ses_watch_tab_other")
            try #require(try await fixture.wait { fixture.frame("watch.next") != nil })
        }
        try fixture.seedStill(ink: NSColor(deviceRed: 0, green: 1, blue: 1, alpha: 1))
        if sameConversation { try #require(try await fixture.wait { fixture.hasCyanPixels() }) }
        try await fixture.tuck()
        try #require(try await fixture.wait { fixture.label("watch.show")?.contains("Watch fixture") == true })
        try fixture.press("watch.show")
        try #require(try await fixture.wait { fixture.hasCyanPixels() })
        fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
        if sameConversation {
            try #require(try await fixture.wait { fixture.value("watch.open")?.hasSuffix("Last picture · Finished") == true })
            try fixture.seedStill()
        }
        var wentBlank = false
        try #require(try await fixture.wait {
            wentBlank = wentBlank || !fixture.hasDrawnPixels() || fixture.frame("watch.show") != nil
            return fixture.hasStillPixels()
        }, "A ready source should replace the finished picture without a tap.")
        #expect(!wentBlank, "There must be real pixels until the replacement draws.")
        fixture.assertPictureOnly("After the displayed source finished")
    }

    @Test func restoringAnEndedPictureKeepsTheSourceNamedByTheTab() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        try fixture.seedStill(session: "ses_watch_tab_sidebar")
        try #require(try await fixture.wait { fixture.hasStillPixels() })
        try fixture.seedStill(ink: NSColor(deviceRed: 0, green: 1, blue: 1, alpha: 1))
        try await fixture.tuck()
        fixture.watch.accept("session.execution.succeeded", ["sessionID": "ses_watch_tab"])
        try #require(try await fixture.wait { fixture.label("watch.show")?.contains("Watch fixture") == true })
        try fixture.press("watch.show")
        try #require(try await fixture.wait { fixture.hasCyanPixels() })
        #expect(fixture.value("watch.open")?.hasSuffix("Last picture · Finished") == true)
    }

    @Test(arguments: WatchCountAppearance.allCases)
    func tallPicturesKeepAllThreeControlsInsideTheWindow(_ appearance: WatchCountAppearance) async throws {
        let fixture = try await WatchTabHost(.folded, appearance: appearance.scheme, size: CGSize(width: 390, height: 500))
        defer { fixture.close() }
        if let source = ProcessInfo.processInfo.environment["OC_WATCH_TAB_PORTRAIT_SOURCE"] {
            let png = try Data(contentsOf: URL(fileURLWithPath: source))
            fixture.seed("browse_screenshot", picture: "data:image/png;base64," + png.base64EncodedString())
        } else {
            try fixture.seedStill(width: 46, height: 100)
        }
        try #require(try await fixture.wait { fixture.hasStillPixels() && fixture.frame("watch.stop") != nil })
        try fixture.press("watch.open")
        let picture = try #require(fixture.frame("watch.open"))
        let controls = try ["watch.hide", "watch.expand", "watch.stop"].map { try #require(fixture.frame($0)) }
        for control in controls {
            #expect(control.width >= 47 && control.height >= 47)
            #expect(picture.insetBy(dx: -0.5, dy: -0.5).contains(control))
        }
        for (i, control) in controls.enumerated() {
            for other in controls.dropFirst(i + 1) {
                #expect(control.intersection(other).width <= 0.5, "All three controls must have their own hit area.")
            }
        }
        if ProcessInfo.processInfo.environment["OC_WATCH_TAB_CAPTURE"] != nil {
            try await Task.sleep(for: .milliseconds(320))
        }
        try fixture.capture("tall-screen-\(appearance)")
    }

    @Test(arguments: WatchTabViewport.allCases)
    func movingAndClosingThePictureLeaveChatGeometryAndScrollPositionAlone(_ viewport: WatchTabViewport) async throws {
        let fixture = try await WatchTabHost(viewport)
        defer { fixture.close() }
        try #require(try await fixture.wait {
            fixture.frame("conversation.composer") != nil && fixture.transcriptGeometry() != nil
        })
        let composer = try #require(fixture.frame("conversation.composer"))
        let transcript = try #require(fixture.transcriptGeometry())
        try fixture.seedStill()
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil })
        let defaultPicture = try #require(fixture.frame("watch.open"))
        #expect(fixture.frame("conversation.composer") == composer)
        #expect(fixture.transcriptGeometry() == transcript)

        let start = defaultPicture.center
        _ = try await fixture.drag(from: start, to: CGPoint(x: start.x - 54, y: start.y + 40))
        try #require(try await fixture.wait { (fixture.frame("watch.open")?.minX ?? defaultPicture.minX) < defaultPicture.minX - 30 })
        #expect(!fixture.putAway && fixture.watch.opened == nil)
        #expect(fixture.frame("conversation.composer") == composer)
        #expect(fixture.transcriptGeometry() == transcript)

        try fixture.press("watch.hide")
        try #require(try await fixture.wait { fixture.frame("watch.open") == nil && fixture.frame("watch.show") != nil })
        #expect(fixture.frame("conversation.composer") == composer)
        #expect(fixture.transcriptGeometry() == transcript)
    }

    @Test(arguments: WatchTabViewport.allCases)
    func aTuckedTabTracksVerticallyAndCrossesWithoutOpening(_ viewport: WatchTabViewport) async throws {
        let fixture = try await WatchTabHost(viewport)
        defer { fixture.close() }
        try fixture.seedStill()
        try await fixture.tuck()

        let start = try #require(fixture.frame("watch.show"))
        try #require(abs(start.width - 44) < 0.5 && fixture.host.bounds.contains(start),
                     "Watch reports the accessible bounds of the tab, not the window: \(start).")
        let y = start.midY - 44 // AppKit window coordinates increase upwards.
        let vertical = CGPoint(x: start.midX, y: y)
        let openedVertically = try await fixture.drag(from: start.center, to: vertical)
        _ = try await fixture.wait { fixture.frame("watch.show") != nil }
        let afterVertical = try #require(fixture.frame("watch.show"))
        print("WATCH_TAB \(viewport) vertical start=\(start.center) landing=\(afterVertical.center)")
        #expect(!openedVertically && fixture.putAway, "The vertical drag must not restore Watch.")
        #expect(abs(afterVertical.midY - y) < 6, "The tucked tab should move down 44 points with the pointer.")

        let diagonal = CGPoint(x: afterVertical.midX - 76, y: afterVertical.midY - 28)
        let openedDiagonally = try await fixture.drag(from: afterVertical.center, to: diagonal)
        #expect(!openedDiagonally && fixture.putAway, "A diagonal reposition is not an inward pull to restore.")
        let afterDiagonal = try #require(fixture.frame("watch.show"))

        let opposite = CGPoint(x: fixture.host.bounds.minX + 20, y: afterDiagonal.midY)
        let openedCrossing = try await fixture.drag(from: afterDiagonal.center, to: opposite)
        _ = try await fixture.wait(milliseconds: 750) { (fixture.frame("watch.show")?.midX ?? 999) < afterVertical.midX - 200 }
        let afterCrossing = fixture.frame("watch.show")
        print("WATCH_TAB \(viewport) crossing landing=\(String(describing: afterCrossing?.center)) "
              + "away=\(fixture.putAway) restored=\(openedCrossing)")
        #expect(!openedCrossing && fixture.putAway, "Crossing the chat must never restore Watch, including at release.")
        // The wide fixture reserves a status gutter and shows docked channels.
        let chatEdge = viewport == .unfolded ? ((viewport.size.width - viewport.gutter) * 0.37).rounded() + 0.65 : 0
        #expect(afterCrossing.map { abs($0.minX - chatEdge) < 1 } == true,
                "Land flush with the chat edge when channels are docked, or the window edge otherwise.")
        let orientation = viewport == .unfolded ? "landscape" : "portrait"
        let other = viewport == .unfolded ? "portrait" : "landscape"
        #expect(fixture.defaults.object(forKey: "unbound.watch.dock.\(orientation).right") as? Bool == false)
        #expect(fixture.defaults.object(forKey: "unbound.watch.dock.\(orientation).height") is Double)
        #expect(fixture.defaults.object(forKey: "unbound.watch.dock.\(other).right") == nil)
        if let afterCrossing {
            for control in ["conversation.project", "chat.pin", "conversation.composer",
                            "sidebar.close", "session.ses_watch_tab_sidebar"].compactMap(fixture.frame) {
                #expect(!afterCrossing.intersects(control), "Keep the tab clear of the workbench controls.")
            }
        }

        if viewport == .unfolded {
            let left = try #require(afterCrossing)
            _ = try await fixture.drag(from: left.center, to: CGPoint(x: start.midX, y: left.midY))
            try #require(try await fixture.wait { abs((fixture.frame("watch.show")?.maxX ?? 0) - start.maxX) < 1 })

            fixture.app.open(.drawing(OCDrawing(source: "<svg viewBox='0 0 40 40'></svg>", runs: false)))
            try #require(try await fixture.wait {
                fixture.frame("artifact.divider") != nil && (fixture.frame("watch.show")?.maxX ?? start.maxX) < start.maxX - 100
            })
            let tab = try #require(fixture.frame("watch.show"))
            let grip = try #require(fixture.frame("artifact.divider"))
            #expect(abs(tab.maxX - grip.minX) < 1, "The tab and resize grip must meet without sharing hit space.")

            let resize = CGPoint(x: grip.minX + grip.width / 4, y: grip.midY)
            _ = try await fixture.drag(from: resize, to: CGPoint(x: resize.x - 40, y: resize.y))
            try #require(try await fixture.wait { (fixture.frame("watch.show")?.maxX ?? tab.maxX) < tab.maxX - 30 })
            #expect(fixture.putAway)

            fixture.app.closeArtifact()
            try #require(try await fixture.wait {
                fixture.frame("artifact.divider") == nil && abs((fixture.frame("watch.show")?.maxX ?? 0) - start.maxX) < 1
            })
        }
    }

    @Test(arguments: WatchTabViewport.allCases, [false, true])
    func aTuckedLiveWatchDoesNotWaitForAReplacementFrame(_ viewport: WatchTabViewport, deliver: Bool) async throws {
        let fixture = try await WatchTabHost(viewport)
        defer { fixture.close() }
        let ticketsBefore = WatchTabServer.tickets.withLock { $0.count }
        fixture.seed("server-chrome_browser_navigate")
        let original = try await fixture.liveSurface()
        try await fixture.frameSource(in: original)
        try await fixture.publishFrame(in: original, color: "#ff00ff")
        try #require(try await fixture.wait { fixture.frame("watch.open") != nil },
                     "The fixture's real Chrome display did not admit its first picture.")
        try await fixture.tuck()
        let originalMounted = fixture.liveWebViews.contains { $0 === original }
        let reconnect = ContinuousClock.now
        if originalMounted {
            // Candidate keeps the surface mounted; disconnect it while still tucked.
            try await fixture.sendWebState("disconnected", in: original)
        }
        let until = reconnect + .milliseconds(260)
        var tabDisappeared = false
        while ContinuousClock.now < until {
            try await fixture.tick()
            tabDisappeared = tabDisappeared || fixture.frame("watch.show") == nil
        }
        #expect(!tabDisappeared, "A tucked Watch must not vanish when its live source disconnects.")
        let tap = fixture.frame("watch.show") != nil ? try await fixture.tap() : nil
        let start = originalMounted ? reconnect : (tap?.up ?? reconnect)
        let replacement = try await fixture.liveSurface(excluding: original)
        try await fixture.frameSource(in: replacement) // Leave its canvas transparent during the hold.
        let holdStart = ContinuousClock.now
        let ticket = WatchTabServer.tickets.withLock { $0.dropFirst(ticketsBefore).first { $0 >= start } }
        var restored: ContinuousClock.Instant?
        // Tapping the tab slides the float in from the edge before it shows its cached still.
        // Wait for that picture before releasing the transparent replacement frame.
        let beforeRelease = try await fixture.first(milliseconds: 3_000) {
            if tap != nil && restored == nil && !fixture.putAway { restored = .now }
            return fixture.hasStillPixels()
        }
        while ContinuousClock.now < holdStart + .milliseconds(250) { try await fixture.tick() }
        let floatPresent = fixture.frame("watch.open") != nil || fixture.frame("watch.show") != nil
        print("WATCH_TAB \(viewport) live deliver=\(deliver) original_mounted_on_tuck=\(originalMounted) "
              + "tab_disappeared=\(tabDisappeared) \(tap.map(String.init(describing:)) ?? "tap not possible") "
              + "reconnect_to_ticket_request_ms=\(milliseconds(ticket, since: start)) "
              + "tap_to_restore_ms=\(tap.map { milliseconds(restored, since: $0.up) } ?? "not tappable") "
              + "tap_to_cached_pixels_ms=\(tap.map { milliseconds(beforeRelease, since: $0.up) } ?? "not tappable")")
        #expect(tap != nil, "The tucked tab must accept a tap without a new live frame.")
        #expect(floatPresent, "Watch must not vanish while the replacement frame is unavailable.")
        #expect(beforeRelease != nil, "Before fresh pixels arrive, tap must restore the original colored picture.")
        if deliver, beforeRelease != nil { try fixture.capture("\(viewport)-cached") }
        if tap != nil {
            #expect(!fixture.putAway && fixture.watch.opened == nil, "Tap must restore the float without opening the larger view.")
        }
        if deliver {
            let release = ContinuousClock.now
            try await fixture.publishFrame(in: replacement, color: "#00ff00")

            let live = try await fixture.first(milliseconds: 2_000) {
                fixture.frame("watch.open") != nil || fixture.frame("watch.show") != nil
            }
            let livePixels = try await fixture.first(milliseconds: 2_000) { fixture.hasStillPixels(green: true) }
            print("WATCH_TAB \(viewport) injected_frame_hold_ms=\(milliseconds(release, since: holdStart)) "
                  + "reconnect_to_frame_release_ms=\(milliseconds(release, since: start)) "
                  + "released_frame_to_watch_control_ms=\(milliseconds(live, since: release)) "
                  + "released_frame_to_live_raster_ms=\(milliseconds(livePixels, since: release)) "
                  + "ticket_to_live_raster_ms=\(ticket.map { milliseconds(livePixels, since: $0) } ?? "no ticket")")
            #expect(live != nil, "The delayed live frame should eventually be admitted.")
            #expect(livePixels != nil, "The green replacement must take the place of the cached magenta frame.")
            if livePixels != nil { try fixture.capture("\(viewport)-fresh") }
        } else {
            print("WATCH_TAB \(viewport) replacement frame intentionally not delivered")
            #expect(try await fixture.wait(milliseconds: 7_000) { fixture.frame("watch.retry") != nil },
                    "A deliberate restore with no new picture must end in a visible retry, not an empty card.")
        }
    }

    @Test func aSecondChromeConversationDoesNotOpenATuckedBroadcast() async throws {
        let fixture = try await WatchTabHost(.folded)
        defer { fixture.close() }
        fixture.seed("server-chrome_browser_navigate")
        let original = try await fixture.liveSurface()
        try await fixture.frameSource(in: original)
        try await fixture.publishFrame(in: original, color: "#ff00ff")
        try await fixture.tuck()
        let request = "ses_watch_tab_sidebar"
        fixture.seed("server-chrome_browser_click", session: request)
        try #require(fixture.watch.log[request] != nil)
        try await fixture.tick()
        #expect(fixture.frame("watch.show") != nil && fixture.frame("watch.open") == nil)
        #expect(fixture.putAway)
    }
}

enum WatchCountAppearance: CaseIterable, Sendable {
    case light, dark
    var scheme: ColorScheme { self == .light ? .light : .dark }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

@MainActor
private final class WatchTabHost {
    let profile: String
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let defaults: UserDefaults
    let scene: WatchTabScene
    let window: NSWindow
    let host: NSHostingView<AnyView>
    let application: NSApplication
    var watch: OCWatch { workspace.watch }
    var putAway: Bool { defaults.bool(forKey: "unbound.watch.putAway") }
    private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    private var sequence = 0

    init(_ viewport: WatchTabViewport, appearance: ColorScheme = .dark, namesReview: Bool = false,
         preferences: UserDefaults? = nil, assistiveControls: Bool = true, size: CGSize? = nil) async throws {
        let application = NSApplication.shared
        let profile = "watch-tab-fixture-" + UUID().uuidString
        self.application = application
        self.profile = profile
        try #require(!application.isActive, "Refused to create an offscreen window from an active process.")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WatchTabServer.self]
        let address = try #require(URL(string: "https://127.0.0.254:1"))
        let api = try OCAPI(baseURL: address, token: "fixture-only", transport: URLSession(configuration: configuration))
        let workspace = OCWorkspace(api: api, profile: profile)
        let defaults = try #require(preferences ?? UserDefaults(suiteName: profile))
        self.workspace = workspace
        self.defaults = defaults
        let scene = WatchTabScene()
        self.scene = scene
        let chat = try OCSession(raw: ["id": "ses_watch_tab", "title": "Watch fixture",
                                      "location": ["directory": "/fixture"]])
        workspace.sessions = [chat]
        workspace.select(chat)
        workspace.isOnline = true
        await workspace.refresh()
        let thread = try #require(workspace.thread)
        let samples = namesReview ? [
            "Check the release checklist in the shared browser.",
            "I’ll verify the release notes while Paperclip checks the remaining tabs.",
            "Keep the conversation available without covering the picture.",
        ] : ["Watch the fixture screen."]
        thread.rows = try samples.enumerated().map {
            try OCMessage(raw: ["id": .string("msg_watch_tab_\($0)"), "type": $0 == 1 ? "assistant" : "user", "text": .string($1)])
        }
        thread.loaded = true
        thread.connected = true
        thread.active = [chat.id]

        let app = OpenCodeApplication()
        self.app = app
        app.workspace = workspace
        app.tab = .chat
        let size = size ?? viewport.size
        let palette = DuetPalette.resolved(for: appearance, theme: .unbound)
        host = NSHostingView(rootView: AnyView(WatchTabSceneHost(scene: scene, content: OCWorkbench(app: app, workspace: workspace)
            .safeAreaInset(edge: .trailing, spacing: 0) { Color.clear.frame(width: viewport.gutter) }
            .frame(width: size.width, height: size.height)
            .background(palette.background)
            .defaultAppStorage(defaults)
            .environment(\.duetPalette, palette)
            .environment(\.colorScheme, appearance)
            .environment(\.accessibilityEnabled, true)
            .environment(\.ocWatchAssistiveControls, assistiveControls)
            .preferredColorScheme(appearance))))
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.wantsLayer = true
        _ = application.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        window.orderFrontRegardless() // Offscreen only; never make key or activate.
        do {
            try assertOffscreen()
            try #require(host.bounds.size == size)
            try #require(workspace.sidebarSessions?.contains(where: { $0.id == "ses_watch_tab_sidebar" }) == true)
            if viewport == .unfolded {
                try #require(try await wait { self.frame("sidebar.close") != nil || self.hasDockedSidebar() },
                             "The unfolded fixture must show docked channels next to the right status gutter.")
            }
        } catch {
            close()
            throw error
        }
    }

    func close() {
        guard window.contentView != nil else { return }
        window.contentView = nil
        window.close()
        _ = application.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface")
        workspace.deactivate()
        OCLaunchSnapshot.remove(profile: profile)
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
        defaults.removePersistentDomain(forName: profile)
    }

    func seedStill(session: String = "ses_watch_tab", tool: String = "browse_screenshot",
                   ink: NSColor = NSColor(deviceRed: 1, green: 0, blue: 1, alpha: 1),
                   width: Int = 80, height: Int = 50) throws {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        for x in 0..<width { for y in 0..<height { rep.setColor(ink, atX: x, y: y) } }
        let png = try #require(rep.representation(using: .png, properties: [:]))
        seed(tool, picture: "data:image/png;base64," + png.base64EncodedString(), session: session)
    }

    func seed(_ tool: String, picture: String? = nil, session: String = "ses_watch_tab") {
        let input: [String: OCValue] = ["sessionID": .string(session), "assistantMessageID": "msg_watch_tool",
                                       "id": .string("watch_tab_tool_" + UUID().uuidString)]
        watch.accept("session.tool.input.started", .object(input.merging(["name": .string(tool)]) { $1 }))
        watch.accept("session.tool.called", .object(input.merging(["input": [:]]) { $1 }))
        if let picture {
            watch.accept("session.tool.success", .object(input.merging(["content": [
                ["type": "file", "uri": .string(picture), "mime": "image/png"],
            ]]) { $1 }))
        }
    }

    var liveWebViews: [WKWebView] {
        func find(_ view: NSView) -> [WKWebView] {
            if let web = view as? WKWebView,
               String(describing: type(of: web)) == "OCServerChromeWebView" { return [web] }
            return view.subviews.flatMap(find)
        }
        return find(host)
    }

    func liveSurface(excluding old: WKWebView? = nil) async throws -> WKWebView {
        try #require(try await wait(milliseconds: 5_000) { self.liveWebViews.contains { $0 !== old } },
                     "The fixture ticket never mounted a new Chrome web surface.")
        return try #require(liveWebViews.first { $0 !== old })
    }

    /// Wait until the transient mount made during a selection change has settled on one player.
    func settledLiveSurface(excluding old: WKWebView? = nil) async throws -> WKWebView {
        var previous: WKWebView?
        var stableSince = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            layout()
            let candidates = liveWebViews.filter { $0 !== old }
            if candidates.count == 1, let candidate = candidates.first, candidate === previous {
                if ContinuousClock.now - stableSince >= .milliseconds(150),
                   (try? await candidate.evaluateJavaScript("typeof window.webkit?.messageHandlers?.serverChrome?.postMessage === 'function'")) as? Bool == true {
                    return candidate
                }
            } else {
                stableSince = .now
            }
            previous = candidates.count == 1 ? candidates.first : nil
        }
        Issue.record("The fixture ticket never settled on one Chrome web surface.")
        throw CancellationError()
    }

    /// Replace only the loopback response document, not the Watch logic or its WebKit script receiver.
    /// No server, VNC session, certificate changes or real desktop pixels are needed.
    func frameSource(in web: WKWebView, ownedBy extraWindow: NSWindow? = nil) async throws {
        try assertOffscreen()
        if let extraWindow {
            try #require(web.window === extraWindow && !extraWindow.isKeyWindow
                && NSScreen.screens.allSatisfy { !$0.frame.intersects(extraWindow.frame) })
        } else {
            try #require(web.window === window && liveWebViews.contains { $0 === web })
        }
        let delegate = try #require(web.navigationDelegate)
        web.stopLoading()
        web.navigationDelegate = nil
        defer { web.navigationDelegate = delegate }
        web.loadHTMLString("""
        <style>html,body,#screen,canvas{margin:0;width:100%;height:100%;overflow:hidden}</style>
        <div id="screen"><canvas id="fixture" width="80" height="50"></canvas></div>
        """, baseURL: nil)
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            if (try? await web.evaluateJavaScript("document.getElementById('fixture') !== null")) as? Bool == true { return }
            try await tick()
        } while ContinuousClock.now < deadline
        Issue.record("The test-only WebKit response document did not load.")
        throw CancellationError()
    }

    func publishFrame(in web: WKWebView, color: String) async throws {
        _ = try await web.callAsyncJavaScript("""
          const canvas = document.getElementById('fixture');
          const ctx = canvas.getContext('2d');
          ctx.fillStyle = color;
          ctx.fillRect(0, 0, canvas.width, canvas.height);
          """, arguments: ["color": color], in: nil, contentWorld: .page)
        try await sendWebState("connected", in: web)
    }

    func publishReviewFrame(in web: WKWebView) async throws {
        _ = try await web.callAsyncJavaScript("""
          const canvas = document.getElementById('fixture');
          canvas.width = 640; canvas.height = 400;
          const ctx = canvas.getContext('2d');
          ctx.fillStyle = '#dfe6e1'; ctx.fillRect(0, 0, 640, 400);
          ctx.fillStyle = '#f6f7ef'; ctx.fillRect(28, 40, 584, 330);
          ctx.fillStyle = '#b5c3bf'; ctx.fillRect(28, 40, 584, 44);
          ctx.fillStyle = '#415b55';
          [48, 63, 78].forEach(x => { ctx.beginPath(); ctx.arc(x, 62, 4, 0, 7); ctx.fill(); });
          ctx.font = 'bold 37px sans-serif'; ctx.fillText('Release checklist', 66, 161);
          ctx.fillStyle = '#597771'; ctx.font = '21px sans-serif';
          ctx.fillText('A sample screen for Watch', 68, 204);
          ctx.fillStyle = '#8dad99'; ctx.fillRect(68, 245, 430, 12); ctx.fillRect(68, 277, 324, 12);
          """, arguments: [:], in: nil, contentWorld: .page)
        try await sendWebState("connected", in: web)
    }

    func sendWebState(_ state: String, in web: WKWebView) async throws {
        _ = try await web.callAsyncJavaScript("""
          window.webkit.messageHandlers.serverChrome.postMessage({state});
          """, arguments: ["state": state], in: nil, contentWorld: .page)
    }

    func tick() async throws {
        try await Task.sleep(for: .milliseconds(16))
        layout()
    }
    func tuck() async throws {
        try #require(try await wait { self.frame("watch.open") != nil }, "Watch card never mounted.")
        defaults.set(true, forKey: "unbound.watch.putAway")
        try #require(try await wait { self.frame("watch.show") != nil }, "Watch never published its tucked tab.")
    }

    func dragIntoDrawer() async throws {
        let picture = try #require(frame("watch.open"))
        _ = try await drag(from: picture.center, to: CGPoint(x: host.bounds.maxX - 2, y: picture.midY))
        try #require(try await wait { frame("watch.show") != nil && frame("watch.open") == nil })
    }

    func assertPutAwayThenRestore() async throws {
        try #require(try await wait { frame("watch.show") != nil && frame("watch.open") == nil },
                     "Only a deliberate restore should turn the tab back into a floating picture.")
        try press("watch.show")
        try #require(try await wait { frame("watch.show") == nil && hasStillPixels() })
    }

    func label(_ id: String) -> String? { element(id)?.accessibilityLabel?() }
    func value(_ id: String) -> String? { accessibilityValue(of: element(id)) }

    private func accessibilityValue(of element: AnyObject?) -> String? {
        let selector = #selector(NSAccessibilityProtocol.accessibilityValue)
        guard let native = element as? NSObject, native.responds(to: selector) else { return nil }
        return native.perform(selector)?.takeUnretainedValue() as? String
    }

    func press(_ id: String) throws {
        let target = try #require(element(id), "Missing hosted control \(id)")
        try #require(target.accessibilityPerformPress?() == true, "Hosted control \(id) did not activate.")
    }

    private func element(_ id: String) -> AnyObject? {
        elements.first { $0.accessibilityIdentifier?() == id }
    }

    func frame(_ id: String) -> CGRect? {
        let match = element(id)
        guard let rectangle: CGRect = match?.accessibilityFrame?(), !rectangle.isEmpty else { return nil }
        return window.convertFromScreen(rectangle)
    }

    struct TranscriptGeometry: Equatable {
        let frame: CGRect
        let visible: CGRect
    }

    func transcriptGeometry() -> TranscriptGeometry? {
        func scrollViews(_ view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        guard let view = scrollViews(host).filter({ $0.frame.height > 170 }).max(by: { $0.frame.width < $1.frame.width }) else { return nil }
        return .init(frame: view.convert(view.bounds, to: nil), visible: view.documentVisibleRect)
    }

    private func hasDockedSidebar() -> Bool {
        // Also allow the labeled channel row when offscreen accessibility omits the header button.
        let labels = elements.filter { $0.accessibilityLabel?()?.contains("Another channel") == true }
        return labels.contains { element in
            guard let frame: CGRect = element.accessibilityFrame?() else { return false }
            return window.convertFromScreen(frame).midX < 330
        }
    }

    private var elements: [AnyObject] {
        func descend(_ value: Any, depth: Int) -> [AnyObject] {
            guard depth < 40 else { return [] }
            let element = value as AnyObject
            return [element] + ((element.accessibilityChildren?() ?? nil) ?? [])
                .flatMap { descend($0, depth: depth + 1) }
        }
        return descend(window, depth: 0) + descend(host, depth: 0)
    }

    func wait(milliseconds: Int = 3_000, _ predicate: () -> Bool) async throws -> Bool {
        try await first(milliseconds: milliseconds, predicate) != nil
    }

    func first(milliseconds: Int, _ predicate: () -> Bool) async throws -> ContinuousClock.Instant? {
        let deadline = ContinuousClock.now + .milliseconds(milliseconds)
        repeat {
            layout()
            if predicate() { return .now }
            try await Task.sleep(for: .milliseconds(16))
        } while ContinuousClock.now < deadline
        return nil
    }

    private func layout() {
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    func drag(from start: CGPoint, to end: CGPoint) async throws -> Bool {
        try mouse(.leftMouseDown, start)
        var restoredDuringDrag = false
        for step in 1...12 {
            let progress = CGFloat(step) / 12
            try mouse(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * progress,
                                                y: start.y + (end.y - start.y) * progress))
            try await Task.sleep(for: .milliseconds(16))
            layout()
            restoredDuringDrag = restoredDuringDrag || !putAway || watch.opened != nil
        }
        try mouse(.leftMouseUp, end)
        try await Task.sleep(for: .milliseconds(50))
        return restoredDuringDrag || !putAway || watch.opened != nil
    }

    struct Tap: CustomStringConvertible {
        let down: ContinuousClock.Instant
        let feedback: ContinuousClock.Instant?
        let up: ContinuousClock.Instant
        var description: String { "press_feedback_ms=\(milliseconds(feedback, since: down))" }
    }

    func tap() async throws -> Tap {
        let tab = try #require(frame("watch.show"), "The restore control must remain tappable while frames are held.")
        let before = try #require(tabRaster(tab), "The offscreen host could not sample the tab before pressing.")
        let down = ContinuousClock.now
        try mouse(.leftMouseDown, tab.center)
        let feedback = try await first(milliseconds: 90) {
            self.tabRaster(tab).map { $0 != before } == true
        }
        let up = ContinuousClock.now
        try mouse(.leftMouseUp, tab.center)
        return Tap(down: down, feedback: feedback, up: up)
    }

    private func tabRaster(_ tab: CGRect) -> Data? {
        let center = host.convert(tab.center, from: nil)
        let region = CGRect(x: center.x - 20, y: center.y - 24, width: 40, height: 48).intersection(host.bounds)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: region) else { return nil }
        host.cacheDisplay(in: region, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    private func pictureInk() -> NSColor? {
        guard let picture = frame("watch.open") else { return nil }
        let center = host.convert(picture.center, from: nil)
        // Sample the same full-window bitmap we use for the visual capture. Device
        // color conversions can shift a saturated channel by a quarter of its range.
        guard host.bounds.contains(center), let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        let x = Int((center.x - host.bounds.minX) * CGFloat(rep.pixelsWide) / host.bounds.width)
        let y = Int((center.y - host.bounds.minY) * CGFloat(rep.pixelsHigh) / host.bounds.height)
        return rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
    }

    func hasStillPixels(green: Bool = false) -> Bool {
        guard let ink = pictureInk() else { return false }
        let (r, g, b) = (ink.redComponent, ink.greenComponent, ink.blueComponent)
        if green { return g > 0.7 && g - max(r, b) > 0.45 }
        return min(r, b) > 0.7 && min(r, b) - g > 0.45
    }

    func hasCyanPixels() -> Bool {
        guard let ink = pictureInk() else { return false }
        let (r, g, b) = (ink.redComponent, ink.greenComponent, ink.blueComponent)
        return min(g, b) > 0.7 && min(g, b) - r > 0.45
    }

    func hasDrawnPixels() -> Bool {
        guard let ink = pictureInk() else { return false }
        let (r, g, b) = (ink.redComponent, ink.greenComponent, ink.blueComponent)
        let green = g > 0.7 && g - max(r, b) > 0.45
        let magenta = min(r, b) > 0.7 && min(r, b) - g > 0.45
        let cyan = min(g, b) > 0.7 && min(g, b) - r > 0.45
        return green || magenta || cyan
    }

    func assertPictureOnly(_ context: String) {
        #expect(frame("watch.show") == nil, "\(context): the floating picture must not collapse to the tab.")
        #expect(frame("watch.detail") == nil && watch.opened == nil,
                "\(context): cycling must not open a list or detail sheet.")
        #expect(frame("watch.open") != nil, "\(context): the picture card must stay visible.")
        #expect(hasDrawnPixels(), "\(context): the visible card must draw real picture pixels.")
    }

    func capture(_ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["OC_WATCH_TAB_CAPTURE"] else { return }
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(name + ".png"))
    }

    func captureCountReview(_ name: String) throws {
        guard let root = ProcessInfo.processInfo.environment["OC_WATCH_COUNT_CAPTURE"],
              let variant = ProcessInfo.processInfo.environment["OC_WATCH_COUNT_VARIANT"] else { return }
        try capture(host, to: URL(fileURLWithPath: root).appendingPathComponent("\(variant)-\(name).png"))
    }

    func captureNamesReview(_ name: String) async throws {
        guard let root = ProcessInfo.processInfo.environment["OC_WATCH_NAMES_CAPTURE"],
              let variant = ProcessInfo.processInfo.environment["OC_WATCH_NAMES_VARIANT"] else { return }
        // The accessibility value arrives before the visual reveal animation finishes.
        try await Task.sleep(for: .milliseconds(320))
        try capture(host, to: URL(fileURLWithPath: root).appendingPathComponent("\(variant)-\(name).png"))
    }

    func checkAndCaptureNamesDetails(_ appearance: WatchCountAppearance) async throws {
        let chrome = try #require(OCWatchRoster(uses: watch.log.uses)["shared.chrome"])
        let identity = watch.attribution(for: chrome)
        #expect(identity.recent.map(\.name) == ["Maple", "Paperclip"])
        let expired = watch.attribution(for: chrome, at: .now.addingTimeInterval(OCWatchLog.recentUseWindow))
        #expect(expired.source == "Shared Chrome" && expired.spoken == nil && expired.recent.isEmpty)
        let still = try #require(OCWatchRoster(uses: watch.log.uses)[OCWatchRoster.chatID("ses_watch_tab")])
        let stillIdentity = watch.attribution(for: still)
        #expect(stillIdentity.spoken == "Screenshot from Watch fixture")
        #expect(stillIdentity.recent.map(\.id) == ["ses_watch_tab"])
        let choice = OCWatchChoice(id: chrome.id, name: identity.source, status: "Live view", waiting: false,
                                   members: identity.recent, lastUsedBy: identity.spoken)
        var opened: String?
        let picker = OCWatchPicker(rows: [
            choice, .init(id: still.id, name: "Watch fixture", status: "Screenshot", waiting: false,
                          lastUsedBy: stillIdentity.spoken),
        ], selected: chrome.id, close: {}, openChat: { opened = $0 }, choose: { _ in })
        try await inNamesWindow(picker, size: CGSize(width: 480, height: 330), appearance: appearance.scheme) { content, panel in
            try captureNamesPanel("picker-open-\(appearance)", content)
            let shared = try #require(namesElement("watch.choice.\(chrome.id)", in: panel))
            let screenshot = try #require(namesElement("watch.choice.\(still.id)", in: panel))
            #expect(accessibilityValue(of: shared) == "Last used by Maple · Verify the release notes for every supported device, and 1 other conversation")
            #expect(accessibilityValue(of: screenshot) == "Screenshot from Watch fixture")
            let first = try #require(namesElement("watch.member.ses_watch_names_worker", in: panel))
            let second = try #require(namesElement("watch.member.ses_watch_names_paperclip", in: panel))
            let firstFrame = try #require(first.accessibilityFrame?())
            let secondFrame = try #require(second.accessibilityFrame?())
            #expect(firstFrame.midY > secondFrame.midY, "List the most recent conversation first.")
            try #require(second.accessibilityPerformPress?() == true)
            #expect(opened == "ses_watch_names_paperclip")
        }
        let detail = OCWatchSharedDetail(entry: chrome, workspace: workspace, directory: "/fixture",
                                         members: identity.recent, openChat: { opened = $0 })
        try await inNamesWindow(detail, size: CGSize(width: 610, height: 560), appearance: appearance.scheme) { content, panel in
            @MainActor func findSurface(in view: NSView) -> WKWebView? {
                if let web = view as? WKWebView { return web }
                return view.subviews.lazy.compactMap { findSurface(in: $0) }.first
            }
            let deadline = ContinuousClock.now + .seconds(3)
            while findSurface(in: content) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
                panel.displayIfNeeded()
            }
            let web = try #require(findSurface(in: content))
            try await frameSource(in: web, ownedBy: panel)
            try await publishReviewFrame(in: web)
            try await Task.sleep(for: .milliseconds(250))
            try captureNamesPanel("detail-open-\(appearance)", content)
            #expect(namesElement("watch.member.ses_watch_names_worker", in: panel) == nil,
                    "The top bar already links to the most recent user.")
            let other = try #require(namesElement("watch.member.ses_watch_names_paperclip", in: panel))
            #expect(other.accessibilityLabel?() == "Also used by Paperclip")
            try #require(other.accessibilityPerformPress?() == true)
            #expect(opened == "ses_watch_names_paperclip")
            try #require(namesElement("watch.detail.owner", in: panel)?.accessibilityPerformPress?() == true)
            #expect(opened == "ses_watch_names_worker")
        }
        if appearance == .light {
            let only = try #require(identity.lead)
            let single = OCWatchSharedDetail(entry: chrome, workspace: workspace, directory: nil,
                                             members: [only], openChat: { _ in }, ended: true)
            try await inNamesWindow(single, size: CGSize(width: 410, height: 400), appearance: appearance.scheme) { _, panel in
                #expect(namesElement("watch.detail.owner", in: panel) != nil)
                #expect(namesElement("watch.member.\(only.id)", in: panel) == nil)
            }
        }
        seed("server-chrome_browser_click", session: "ses_watch_names_missing")
        let unresolved = watch.attribution(for: chrome)
        #expect(unresolved.source == "Shared Chrome" && unresolved.spoken == nil)
    }

    private func inNamesWindow<Content: View>(_ view: Content, size: CGSize, appearance: ColorScheme,
        run: (NSView, NSWindow) async throws -> Void) async throws {
        try assertOffscreen()
        let palette = DuetPalette.resolved(for: appearance, theme: .unbound)
        let content = NSHostingView(rootView: view.environment(\.duetPalette, palette)
            .environment(\.scenePhase, .active).environment(\.accessibilityEnabled, true).environment(\.ocWatchAssistiveControls, true).preferredColorScheme(appearance))
        let panel = NSWindow(contentRect: CGRect(origin: CGPoint(x: -7_000, y: 0), size: size),
                             styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
        panel.contentView = content
        content.wantsLayer = true
        panel.orderFrontRegardless()
        defer { panel.contentView = nil; panel.close() }
        try #require(!panel.isKeyWindow && NSScreen.screens.allSatisfy { !$0.frame.intersects(panel.frame) })
        content.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        try await run(content, panel)
    }

    private func namesElement(_ id: String, in panel: NSWindow) -> AnyObject? {
        func find(_ value: Any, depth: Int = 0) -> AnyObject? {
            guard depth < 40 else { return nil }
            let element = value as AnyObject
            if element.accessibilityIdentifier?() == id,
               (element as? NSObject)?.responds(to: #selector(NSAccessibilityProtocol.accessibilityPerformPress)) == true {
                return element
            }
            return ((element.accessibilityChildren?() ?? nil) ?? []).lazy.compactMap { find($0, depth: depth + 1) }.first
        }
        return find(panel) ?? panel.contentView.flatMap { find($0) }
    }

    private func captureNamesPanel(_ name: String, _ view: NSView) throws {
        guard let root = ProcessInfo.processInfo.environment["OC_WATCH_NAMES_CAPTURE"] else { return }
        try capture(view, to: URL(fileURLWithPath: root).appendingPathComponent(name + ".png"))
    }

    func captureCountPicker() throws {
        try assertOffscreen()
        let rows = [
            OCWatchChoice(id: "shared.chrome", name: "Shared Chrome", status: "1 conversation", waiting: false,
                          members: [OCWatchMember(id: "ses_watch_tab", name: "Watch fixture", waiting: false)]),
            OCWatchChoice(id: "session.ses_watch_tab_sidebar", name: "Another channel", status: "Screenshot", waiting: false),
            OCWatchChoice(id: "session.ses_watch_tab_other", name: "Review notes", status: "Screenshot", waiting: false),
        ]
        let presentation = OCWatchPickerPresentation(displayed: "shared.chrome", preferred: "session.ses_watch_tab_other")
        #expect(presentation.selected == "shared.chrome", "The open picker marks the actual screen, not the old preference.")
        var choice: String?
        let palette = DuetPalette.resolved(for: .dark, theme: .unbound)
        let picker = OCWatchPicker(rows: rows, selected: presentation.selected, close: {}, openChat: { _ in }, choose: { choice = $0 })
        let content = NSHostingView(rootView: picker.environment(\.duetPalette, palette)
            .environment(\.accessibilityEnabled, true).environment(\.ocWatchAssistiveControls, true).preferredColorScheme(.dark))
        let pickerWindow = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 480, height: 324),
                                    styleMask: .borderless, backing: .buffered, defer: false)
        pickerWindow.isReleasedWhenClosed = false
        pickerWindow.contentView = content
        content.wantsLayer = true
        pickerWindow.orderFrontRegardless()
        defer { pickerWindow.contentView = nil; pickerWindow.close() }
        try #require(!pickerWindow.isKeyWindow && NSScreen.screens.allSatisfy { !$0.frame.intersects(pickerWindow.frame) })
        content.layoutSubtreeIfNeeded()
        pickerWindow.displayIfNeeded()
        func find(_ id: String, in value: Any, depth: Int = 0) -> AnyObject? {
            let element = value as AnyObject
            guard depth < 40 else { return nil }
            if element.accessibilityIdentifier?() == id { return element }
            return ((element.accessibilityChildren?() ?? nil) ?? []).lazy.compactMap {
                find(id, in: $0, depth: depth + 1)
            }.first
        }
        let target = try #require(find("watch.choice.session.ses_watch_tab_sidebar", in: pickerWindow)
                                    ?? find("watch.choice.session.ses_watch_tab_sidebar", in: content))
        try #require(target.accessibilityPerformPress?() == true)
        #expect(choice == "session.ses_watch_tab_sidebar")
        if let root = ProcessInfo.processInfo.environment["OC_WATCH_COUNT_CAPTURE"],
           ProcessInfo.processInfo.environment["OC_WATCH_COUNT_VARIANT"] == "after" {
            try capture(content, to: URL(fileURLWithPath: root).appendingPathComponent("picker-open.png"))
        }
    }

    private func capture(_ view: NSView, to path: URL) throws {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: path)
    }

    private func assertOffscreen() throws {
        try #require(!application.isActive && !window.isKeyWindow && window.windowNumber > 0)
        try #require(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) })
    }

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws {
        try assertOffscreen()
        try #require(host.bounds.contains(point), "Refused synthetic input outside this host.")
        sequence += 1
        let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            eventNumber: sequence, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        window.sendEvent(event) // Never post to the session's cursor, NSApp queue, or a different process.
    }
}

private func milliseconds(_ end: ContinuousClock.Instant?, since start: ContinuousClock.Instant) -> String {
    guard let end else { return "not observed" }
    let elapsed = start.duration(to: end).components
    return String(format: "%.1f", Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15)
}

private final class WatchTabServer: URLProtocol {
    static let tickets = Mutex<[ContinuousClock.Instant]>([])
    static let request = Mutex<WatchHiddenChange?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "127.0.0.254" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let stream = url.path == "/api/event"
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": stream ? "text/event-stream" : "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let chat = #"{"id":"ses_watch_tab","title":"Watch fixture","location":{"directory":"/fixture"},"metadata":{"unbound.sidebar":{"icon":"number","color":"blue"}}}"#
        let sibling = #"{"id":"ses_watch_tab_sidebar","title":"Another channel","location":{"directory":"/fixture"},"metadata":{"unbound.sidebar":{"icon":"bubble.left","color":"green","order":1}}}"#
        let body = switch url.path {
        case "/api/session/active": #"{"data":{"ses_watch_tab":{"status":"running"}}}"#
        case "/api/session": #"{"data":[\#(chat),\#(sibling)]}"#
        case "/api/session/ses_watch_tab": #"{"data":\#(chat)}"#
        case "/api/session/ses_watch_tab_sidebar": #"{"data":\#(sibling)}"#
        case "/api/session/ses_watch_tab_other":
            #"{"data":{"id":"ses_watch_tab_other","title":"Review notes","location":{"directory":"/fixture"}}}"#
        case "/api/session/ses_watch_names_worker":
            #"{"data":{"id":"ses_watch_names_worker","title":"Verify the release notes for every supported device","parentID":"ses_watch_names_maple","location":{"directory":"/fixture"}}}"#
        case "/api/session/ses_watch_names_maple":
            #"{"data":{"id":"ses_watch_names_maple","title":"Maple","location":{"directory":"/fixture"}}}"#
        case "/api/session/ses_watch_names_paperclip":
            #"{"data":{"id":"ses_watch_names_paperclip","title":"Paperclip","location":{"directory":"/fixture"}}}"#
        case let path where path.hasPrefix("/api/session/ses_watch_chain_"):
            if let hop = path.split(separator: "_").last.flatMap({ Int($0) }) {
                #"{"data":{"id":"ses_watch_chain_\#(hop)","title":"Task \#(hop)","parentID":"ses_watch_chain_\#(hop + 1)","location":{"directory":"/fixture"}}}"#
            } else { #"{"data":[]}"# }
        case "/api/location": #"{"directory":"/fixture"}"#
        case "/api/event": "data: " + #"{"id":"evt_fixture","type":"server.connected","data":{"stream":"fixture"}}"# + "\n\n"
        case "/api/rpc/unbound.server-chrome/watch": Self.ticket()
        case "/api/rpc/unbound.server-chrome/asks":
            Self.request.withLock { $0 } == .takeover
                ? #"{"output":{"items":[{"id":"takeover_fixture","screen":"chrome","sessionID":"ses_watch_tab","title":"Please use the screen"}]}}"#
                : #"{"output":{"items":[]}}"#
        case "/api/rpc/unbound.secret/pending":
            Self.request.withLock { $0 } == .password
                ? #"{"output":{"items":[{"id":"secret_fixture","sessionID":"ses_watch_tab","kind":"password","service":"Fixture site","reason":"The viewer needs a password."}]}}"#
                : #"{"output":{"items":[]}}"#
        default: #"{"data":[]}"#
        }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        if !stream { client?.urlProtocolDidFinishLoading(self) }
    }

    private static func ticket() -> String {
        tickets.withLock { $0.append(.now) }
        return #"{"output":{"token":"0123456789abcdef0123456789abcdef"}}"#
    }

    override func stopLoading() {}
}
#endif

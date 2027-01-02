import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite("GPT-Live call lifecycle and native delegation")
@MainActor
struct OCLiveCallTests {
    @Test func aStaleStopCannotTouchTheNextCapture() {
        let router = OCMicrophoneStop()
        var stopped = [String]()
        router.install(for: "old-call") { stopped.append("old-call") }
        router.clear(for: "old-call")
        router.install(for: "new-dictation") { stopped.append("new-dictation") }

        router.clear(for: "old-call")
        #expect(!router.stop("old-call") && stopped.isEmpty)
        #expect(router.stop("new-dictation") && stopped == ["new-dictation"])
        #expect(!router.stop("new-dictation"))
    }

    @Test func remembersStartedBeforeConnectReturnsAndClosesWithMute() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        fixture.peer.pauseConnect = true

        await fixture.call.load()
        try await eventually { fixture.peer.didEnterConnect }
        #expect(fixture.call.phase == .connecting && fixture.peer.isMuted)
        #expect(fixture.peer.answer == LiveCallFixture.answer)
        fixture.peer.releaseConnect()
        try await eventually { fixture.call.phase == .live }
        #expect(fixture.call.began != nil && !fixture.peer.isMuted)

        fixture.call.toggleMute()
        #expect(fixture.call.muted && fixture.peer.isMuted)
        fixture.call.toggleMute()
        #expect(!fixture.call.muted && !fixture.peer.isMuted)
        fixture.call.end()
        fixture.call.end()

        #expect(fixture.call.phase == .ending && fixture.peer.isMuted)
        #expect(fixture.peer.closeCount == 0 && fixture.peer.onEvent != nil)
        #expect(fixture.peer.sent.map { $0["type"].string } == ["session.close"])
        #expect(fixture.peer.audioStoppedAtCloseSignal)
        try fixture.peer.emit(["type": "session.closed"])
        #expect(fixture.peer.closeCount == 1 && fixture.peer.onEvent == nil)
        #expect(fixture.wire.state.withLock { $0.requests.map(\.path) } ==
                ["/api/experimental/voice/models", "/api/experimental/voice/session"])
    }

    @Test func oneOpenUsesPreferredModelAndUnavailableDoesNotPrepareAudio() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.wire.state.withLock {
            $0.models = ["fixture/fallback", "fixture/voice"]
            $0.defaultModel = "voice"
        }
        fixture.peer.earlyStart = true
        async let first: Void = fixture.call.load()
        async let second: Void = fixture.call.load()
        _ = await (first, second)
        try await eventually { fixture.call.phase == .live }
        #expect(fixture.wire.state.withLock { $0.requests.map(\.path) } ==
                ["/api/experimental/voice/models", "/api/experimental/voice/session"])

        let unavailable = try LiveCallFixture()
        defer { unavailable.finish() }
        unavailable.wire.state.withLock { $0.models = [] }
        await unavailable.call.load()
        #expect(unavailable.call.phase == .unavailable)
        #expect(unavailable.call.issue != nil && !unavailable.peer.didEnterPrepare)
        #expect(unavailable.wire.state.withLock { $0.requests.map(\.path) } == ["/api/experimental/voice/models"])
    }

    @Test func anEmptyReloadCatalogDoesNotPreventOneVoiceSession() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.call.catalogRetry = .init(delays: [.zero])
        fixture.wire.state.withLock { $0.emptyCatalogReads = 1 }
        fixture.peer.earlyStart = true

        await fixture.call.load()
        try await eventually { fixture.call.phase == .live }
        #expect(fixture.wire.state.withLock { $0.requests.map(\.path) } ==
                ["/api/experimental/voice/models", "/api/experimental/voice/models", "/api/experimental/voice/session"])
    }

    @Test func leavingDuringCatalogRetryDoesNotStartAudioOrSendAnotherRead() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.call.catalogRetry = .init(delays: [.seconds(10)])
        fixture.wire.state.withLock { $0.emptyCatalogReads = 1 }
        let loading = Task { await fixture.call.load() }
        try await eventually { fixture.wire.state.withLock { $0.emptyCatalogReads == 0 } }

        fixture.call.enterBackground()
        await loading.value
        fixture.call.enterForeground()
        #expect(fixture.call.phase == .ended && !fixture.peer.didEnterPrepare)
        #expect(fixture.wire.state.withLock { $0.requests.map(\.path) } == ["/api/experimental/voice/models"])
    }

    @Test func retryingAnUnavailableWorkspaceCallStartsOnlyOneNewCall() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.wire.state.withLock { $0.models = [] }
        let loading = fixture.workspace.startVoice(in: fixture.thread) { fixture.peer }
        let unavailable = try #require(fixture.workspace.voice)
        unavailable.catalogRetry = .init(delays: [])
        await loading?.value
        #expect(unavailable.phase == .unavailable && unavailable.canRetryCatalog)

        fixture.wire.state.withLock { $0.models = ["fixture/voice"] }
        fixture.peer.earlyStart = true
        unavailable.retryCatalog()
        unavailable.retryCatalog()
        try await eventually { fixture.workspace.voice?.phase == .live }
        #expect(fixture.workspace.voice !== unavailable)
        #expect(fixture.wire.state.withLock { $0.requests.map(\.path) } ==
                ["/api/experimental/voice/models", "/api/experimental/voice/models", "/api/experimental/voice/session"])
    }

    @Test func hangupAutomaticallySavesBothSpeakersAndLateCaptions() async throws {
        let fixture = try LiveCallFixture(workspaceID: nil)
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Did you get that?"])
        fixture.call.end()
        try fixture.peer.emit(["type": "session.output_transcript.delta", "event_id": "final",
                               "delta": "I did."])
        try fixture.peer.emit(["type": "session.output_transcript.delta", "event_id": "final",
                               "delta": "I did."])
        try fixture.peer.emit(["type": "session.closed"])

        try await eventually { fixture.call.saveState == .saved }
        let snapshot = try #require(fixture.thread.voiceCaptions?.captions[fixture.call.transcript.path])
        #expect(snapshot.lines.map(\.speaker) == [.user, .assistant])
        #expect(snapshot.lines.map(\.text) == ["Did you get that?", "I did."])
        let writes = fixture.wire.state.withLock { $0.requests.filter { $0.method == "POST" } }
        #expect(writes.map(\.path) == ["/api/experimental/voice/session", "/api/experimental/fs/write"])
    }

    @Test func endingAfterEarlyStartCancelsSetupWhileKeepingTheCloseChannelOpen() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        fixture.peer.pauseConnect = true

        await fixture.call.load()
        try await eventually { fixture.peer.didEnterConnect }
        #expect(fixture.call.phase == .connecting)
        fixture.call.end()
        try await eventually(within: .seconds(1)) { fixture.peer.observedConnectCancellation }

        #expect(fixture.call.phase == .ending && fixture.peer.audioStoppedAtCloseSignal)
        #expect(fixture.peer.sent.map { $0["type"].string } == ["session.close"])
        #expect(fixture.peer.closeCount == 0 && !fixture.peer.didFinishConnect)
        try fixture.peer.emit(["type": "session.closed"])
        #expect(fixture.peer.closeCount == 1)
    }

    @Test func waitsForStartedAfterConnectAndEndsOnInterruption() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        await fixture.call.load()
        try await eventually { fixture.peer.didFinishConnect }
        #expect(fixture.call.phase == .connecting && fixture.peer.isMuted)
        #expect(fixture.call.began == nil)
        try fixture.peer.emit(["type": "session.started"])
        try await eventually { fixture.call.phase == .live }
        #expect(!fixture.peer.isMuted)

        fixture.peer.onEvent?(.interruption)
        #expect(fixture.call.phase == .ending)
        #expect(fixture.call.issue == "The audio session was interrupted.")
        #expect(fixture.peer.closeCount == 0 && fixture.peer.audioStoppedAtCloseSignal)
        try fixture.peer.emit(["type": "session.closed"])
        #expect(fixture.peer.closeCount == 1 && fixture.peer.isMuted)
    }

    @Test func rejectedCloseSignalReleasesPeerAndReportsUnconfirmedEnd() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.peer.rejectClose = true

        fixture.call.end()
        #expect(fixture.peer.audioStoppedAtCloseSignal && fixture.peer.closeCount == 1)
        #expect(fixture.call.issue == "GPT Live couldn’t confirm the call ended.")
    }

    @Test func closeWithoutConfirmationTimesOutAndReleasesPeer() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.call.end()
        #expect(fixture.peer.closeCount == 0 && fixture.peer.audioStoppedAtCloseSignal)

        try await eventually(within: .seconds(7)) { fixture.peer.closeCount == 1 }
        #expect(fixture.peer.onEvent == nil)
        #expect(fixture.call.issue == "GPT Live couldn’t confirm the call ended.")
    }

    @Test func dismissalKeepsLateCaptionsUntilConfirmedClose() async throws {
        let first = try LiveCallFixture(workspaceID: nil)
        defer { first.finish() }
        try await makeLive(first)
        let staleCallback = try #require(first.peer.onEvent)
        first.call.end()
        first.call.end()

        #expect(first.call.phase == .ending)
        #expect(first.peer.closeCount == 0 && first.peer.audioStoppedAtCloseSignal)
        try first.peer.emit(["type": "session.output_transcript.delta", "delta": "A caption finalized after dismissal."])
        try first.peer.emit(["type": "session.closed"])
        #expect(first.call.phase == .ended && first.peer.closeCount == 1 && first.peer.onEvent == nil)
        try await eventually { first.call.saveState == .saved }
        #expect(first.call.transcript.lines.first?.text == "A caption finalized after dismissal.")

        let second = try LiveCallFixture()
        defer { second.finish() }
        try await makeLive(second)
        let confirmation: OCValue = ["type": "session.closed"]
        staleCallback(.data(try confirmation.json()))
        #expect(first.peer.closeCount == 1)
        #expect(second.call.phase == .live && !second.peer.isMuted)
    }

    @Test func stoppingFromTheLockScreenSavesBeforeCloseAndKeepsLateDeltas() async throws {
        let fixture = try LiveCallFixture(workspaceID: nil)
        defer { fixture.finish() }
        let sign = LiveCallMicrophoneSign()
        fixture.workspace.microphoneSign = sign
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Save this now."])

        fixture.call.enterBackground()
        #expect(fixture.call.phase == .live && !fixture.peer.isMuted)
        let stop = try #require(sign.stop)
        stop()
        #expect(fixture.call.phase == .ending && fixture.peer.isMuted)
        #expect(sign.stop == nil && fixture.peer.audioStoppedAtCloseSignal)
        try await eventually { fixture.call.saveState == .saved }
        let path = fixture.call.transcript.path
        #expect(fixture.wire.state.withLock { $0.files[path].map { String(decoding: $0, as: UTF8.self) } }?.contains("Save this now.") == true)
        #expect(fixture.peer.closeCount == 0)

        try fixture.peer.emit(["type": "session.output_transcript.delta", "delta": "This arrived after hangup."])
        fixture.call.enterForeground()
        try fixture.peer.emit(["type": "session.closed"])
        try await eventually { fixture.call.saveState == .saved }
        #expect(fixture.call.phase == .ended && fixture.peer.closeCount == 1)
        let uploads = fixture.wire.state.withLock { $0.uploads }
        #expect(uploads.count == 2)
        #expect(uploads.last == Data(fixture.call.transcript.markdown.utf8))
    }

    @Test func anActiveMutedCallKeepsItsPeerAndMuteAcrossBackgroundAndForeground() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.call.toggleMute()

        fixture.call.enterBackground()
        #expect(fixture.call.phase == .live && fixture.peer.isMuted)
        fixture.call.enterForeground()
        #expect(fixture.call.phase == .live && fixture.call.muted && fixture.peer.isMuted)
        #expect(fixture.peer.closeCount == 0 && fixture.peer.sent.isEmpty)
        #expect(fixture.wire.state.withLock { $0.requests.map(\.path) } ==
                ["/api/experimental/voice/models", "/api/experimental/voice/session"])
    }

    @Test func aCallCannotContinueOutsideTheAppWithoutAnAvailableStopControl() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)

        fixture.call.enterBackground(requiresStopControl: true)
        #expect(fixture.call.phase == .ending && fixture.peer.audioStoppedAtCloseSignal)
        try fixture.peer.emit(["type": "session.closed"])
        #expect(fixture.call.phase == .ended && fixture.peer.closeCount == 1)
    }

    @Test func anAcceptedButEndedActivityCannotKeepTheCallInBackground() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let sign = LiveCallMicrophoneSign()
        fixture.workspace.microphoneSign = sign
        try await makeLive(fixture)
        #expect(sign.stop != nil)
        sign.available = false

        fixture.call.enterBackground(requiresStopControl: true)
        #expect(fixture.call.phase == .ending && fixture.peer.audioStoppedAtCloseSignal)
    }

    @Test func anActivityLinkOpensTheCallFromCoveredChatWithoutDismissingSettings() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let sign = LiveCallMicrophoneSign()
        fixture.workspace.microphoneSign = sign
        let app = OpenCodeApplication()
        app.workspace = fixture.workspace
        let peer = fixture.peer
        peer.earlyStart = true
        await fixture.workspace.startVoice(in: fixture.thread) { peer }?.value
        try await eventually { fixture.workspace.voice?.phase == .live }
        let id = try #require(sign.id)

        app.openConnections()
        app.tab = .make
        app.openMicrophoneActivity("stale")
        #expect(app.tab == .make && app.windowPresentation(in: nil)?.pane == .connections)
        app.present(.settings)
        app.openMicrophoneActivity(id)
        #expect(app.sheet == .settings && app.tab == .make)
        app.dismissPanel()
        app.openMicrophoneActivity(id)
        #expect(app.windowPresentation(in: nil)?.pane == .connections && app.tab == .chat && app.workspace?.thread === fixture.thread)

        let scene = UUID(), sibling = UUID()
        app.updateWindowRoom(.init(), for: sibling)
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        let wide = try #require(app.windowRoom(in: scene))
        app.present(.connections, room: wide)
        try #require(app.shownPane(in: wide) == .connections)
        app.openMicrophoneActivity(id, room: wide)
        #expect(app.windowPresentation(in: wide)?.pane == .connections)
        #expect(app.windowPresentation(in: app.windowRoom(in: sibling))?.pane == nil)

        app.updateWindowRoom(.init(), for: scene)
        app.openMicrophoneActivity(id, room: app.windowRoom(in: scene))
        #expect(app.windowPresentation(in: app.windowRoom(in: scene))?.pane == nil && app.tab == .chat && app.workspace?.thread === fixture.thread)

        app.tab = .make
        app.present(.settings)
        app.reviewPairing(try OCPairingReview("https://fixture.invalid/#pair=invitation"))
        app.openMicrophoneActivity(id)
        #expect(app.sheet == nil && app.link == nil && app.tab == .make)
    }

    @Test func returningAfterRecordingPermissionIsLostEndsInsteadOfResuming() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.call.enterBackground()

        fixture.peer.hasMicrophonePermission = false
        fixture.call.enterForeground()
        #expect(fixture.call.phase == .ending && fixture.peer.audioStoppedAtCloseSignal)
        try fixture.peer.emit(["type": "session.closed"])
        #expect(fixture.call.phase == .ended && fixture.peer.closeCount == 1)
    }

    @Test func leavingDuringConnectionCancelsItEvenAfterTheProviderStarts() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        fixture.peer.pauseConnect = true
        await fixture.call.load()
        try await eventually { fixture.peer.didEnterConnect }

        fixture.call.enterBackground()
        fixture.call.enterForeground()
        try await eventually { fixture.peer.observedConnectCancellation }
        #expect(fixture.call.phase == .ending && fixture.peer.audioStoppedAtCloseSignal)
        #expect(fixture.call.began == nil && !fixture.peer.didFinishConnect)
        try fixture.peer.emit(["type": "session.closed"])
        #expect(fixture.call.phase == .ended && fixture.peer.closeCount == 1)
    }

    @Test func interruptionStopsTheMicrophoneInBackground() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let sign = LiveCallMicrophoneSign()
        fixture.workspace.microphoneSign = sign
        try await makeLive(fixture)
        fixture.call.enterBackground()
        #expect(fixture.call.phase == .live)

        fixture.peer.onEvent?(.interruption)
        #expect(sign.stop == nil && fixture.peer.audioStoppedAtCloseSignal)
        try fixture.peer.emit(["type": "session.closed"])
        fixture.call.enterForeground()
        #expect(fixture.call.phase == .ended && fixture.peer.isMuted && fixture.peer.closeCount == 1)
    }

    @Test func reconnectKeepsTheOriginalCallAndItsMuteAndCaptions() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        let sign = LiveCallMicrophoneSign()
        fixture.workspace.microphoneSign = sign
        try await makeLive(fixture)
        let began = try #require(fixture.call.began)
        let activity = try #require(sign.id)
        fixture.call.toggleMute()
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find my blue lantern."])
        let stale = fixture.peer.onEvent

        fixture.peer.onEvent?(.disconnected)
        #expect(fixture.call.isOn && fixture.call.ownsActivity(activity))
        #expect(sign.detail == "Reconnecting…")
        try await eventually { replacement.didFinishConnect && fixture.call.phase == .live }
        stale?(.interruption)
        try replacement.emit(["type": "session.output_transcript.delta", "delta": "I remember the lantern."])

        #expect(fixture.call.phase == .live && fixture.call.began == began)
        #expect(fixture.call.muted && replacement.isMuted)
        #expect(fixture.call.ownsActivity(activity) && sign.detail == "Call in progress")
        #expect(fixture.peer.greetingCommands.count == 1 && replacement.greetingCommands.isEmpty)
        let session = try #require(fixture.wire.state.withLock {
            $0.requests.last(where: { $0.path == "/api/experimental/voice/session" })?.body?["session"]
        })
        #expect(session["input"].array.first?["role"] == "user")
        #expect(session["input"].array.first?["content"].array.first?["text"] == "Find my blue lantern.")
        #expect(fixture.call.transcript.started <= began)
        #expect(fixture.call.transcript.lines.map(\.text) == ["Find my blue lantern.", "I remember the lantern."])
    }

    @Test func reconnectAfterProviderConfirmedConnectionLoss() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.closed", "reason": "connection_lost"])
        try await eventually { replacement.didFinishConnect && fixture.call.phase == .live }
        #expect(!fixture.peer.sent.contains { $0["type"] == "session.close" })
    }

    @Test(arguments: ["remote_hangup", "expired", "content", "close_requested"])
    func reconnectDoesNotRetryAProviderTermination(reason: String) async throws {
        let replacement = LiveCallPeer()
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.closed", "reason": .string(reason)])
        #expect(fixture.call.phase == .ended)
        #expect(!replacement.didEnterPrepare)
        #expect(fixture.call.issue != nil)
        #expect(!fixture.peer.sent.contains { $0["type"] == "session.close" })
    }

    @Test func reconnectCanBeStoppedBeforeTheReplacementStarts() async throws {
        let replacement = LiveCallPeer()
        replacement.pauseConnect = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        let sign = LiveCallMicrophoneSign()
        fixture.workspace.microphoneSign = sign
        try await makeLive(fixture)
        fixture.call.enterBackground(requiresStopControl: true)

        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didEnterConnect }
        let stop = try #require(sign.stop)
        stop()

        #expect(fixture.call.phase == .ended && fixture.call.issue == nil)
        #expect(sign.stop == nil && replacement.closeCount == 1 && replacement.isMuted)
        try replacement.emit(["type": "session.started"])
        #expect(fixture.call.phase == .ended)
    }

    @Test(arguments: ["history", "inbox", "promoted"])
    func reconnectChecksAnUnconfirmedPromptWithoutPostingItAgain(receipt: String) async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock {
            $0.showHistory = false
            $0.losePromptReceipt = true
            $0.promptVisibility = receipt == "inbox" ? .inbox : receipt == "promoted" ? .projecting : .history
        }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern instructions.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "old", event: "old", offset: 260))
        await fixture.call.delegation?.value
        let path = fixture.wire.sessionPath + "/prompt"
        let message = try #require(fixture.wire.state.withLock { state in
            state.requests.first(where: { $0.method == "POST" && $0.path == path })?.body?["id"].string
        })
        fixture.wire.state.withLock { $0.showHistory = true }
        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didFinishConnect && fixture.call.phase == .live &&
            fixture.call.requests.pending.contains { $0.messageID == message } }
        try replacement.emit(delegation(id: "new", event: "new", offset: 20))
        await fixture.call.delegation?.value

        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.method == "POST" && $0.path == path }.count } == 1)
        #expect(!fixture.call.canRetryRequest)
        #expect(replacement.sent.contains {
            $0["type"] == "session.thinking.append" && $0["delegation_id"] == .null &&
                $0["content"].string?.contains("original chat confirmed") == true
        })
    }

    @Test func reconnectLeavesAnUnprovedSendUncertainButAcceptsNewSpeech() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock {
            $0.promptVisibility = .delayed
            $0.losePromptReceipt = true
        }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern.",
                               "start_ms": 4_000, "end_ms": 4_200])
        try fixture.peer.emit(delegation(id: "reused", event: "reused", offset: 4_300))
        await fixture.call.delegation?.value
        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didFinishConnect && fixture.call.phase == .live }
        #expect(fixture.call.requestIssue?.contains("confirm") == true)
        #expect(!fixture.call.canRetryRequest)
        fixture.call.retryRequest()

        try replacement.emit(delegation(id: "empty", event: "empty", offset: 5))
        await fixture.call.delegation?.value
        // The owner can genuinely say the same words again. Only fresh audio can make a new request.
        try replacement.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern.",
                               "start_ms": 50, "end_ms": 200])
        // Event and delegation IDs, as well as offsets, belong to the new connection.
        try replacement.emit(delegation(id: "reused", event: "reused", offset: 220))
        await fixture.call.delegation?.value

        let posts = fixture.wire.state.withLock { state in
            state.requests.filter { $0.method == "POST" && $0.path == fixture.wire.sessionPath + "/prompt" }.compactMap(\.body)
        }
        #expect(posts.map { $0["text"].string } == ["Find the lantern.", "Find the lantern."])
        #expect(posts.first?["id"] != posts.last?["id"])
    }

    @Test func reconnectReadsTheOriginalAnswerWithoutUsingAnOldDelegationID() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        replacement.pauseConnect = true
        replacement.keepRouteOnReset = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.holdPrompt = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "old", event: "old", offset: 260))
        try await eventually { fixture.wire.heldPrompt.withLock { $0 != nil } }

        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didEnterConnect }
        #expect(fixture.call.phase == .reconnecting)
        let session = fixture.wire.state.withLock {
            $0.requests.last(where: { $0.path == "/api/experimental/voice/session" })?.body?["session"]
        }
        #expect(session?["instructions"].string?.contains("Find the lantern.") == true)
        fixture.wire.state.withLock { state in
            state.holdPrompt = false
            state.history += [["id": "lanternAnswer", "type": "assistant",
                               "content": [["type": "text", "text": "The lantern is blue."]]],
                              ["id": "lanternIdle", "type": "idle", "outcome": "succeeded"]]
        }
        fixture.wire.releasePrompt()
        try await eventually { fixture.call.requests.pending.count == 1 }
        replacement.pauseConnect = false
        replacement.releaseConnect()
        try await eventually { fixture.call.phase == .live }
        #expect(replacement.sent.contains {
            $0["type"] == "session.thinking.append" && $0["content"].string?.contains("original chat confirmed") == true
        })
        await fixture.thread.synchronize()
        await fixture.call.update()

        try await eventually {
            replacement.sent.contains { $0["type"] == "session.commentary.append" && $0["content"] == "The lantern is blue." }
        }
        let link = replacement.sent.filter { $0["content"] == "The lantern is blue." }
        #expect(link.count == 1 && link.first?["delegation_id"] == .null)
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.count } == 1)

        // The old result was sent to the provider but never came back as an audio caption.
        // It stays as context for another replacement, not a second spoken result or a new prompt.
        replacement.onEvent?(.disconnected)
        try await eventually { replacement.connectCount == 2 && fixture.call.phase == .live }
        let reconnected = fixture.wire.state.withLock {
            $0.requests.last(where: { $0.path == "/api/experimental/voice/session" })?.body?["session"]
        }
        #expect(reconnected?["instructions"].string?.contains("The lantern is blue.") == true)
        #expect(replacement.sent.filter { $0["content"] == "The lantern is blue." }.count == 1)
    }

    @Test func reconnectTellsTheCallerWhenARequestWasInterruptedBeforePosting() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.holdForms = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "old", event: "old", offset: 260))
        try await eventually { fixture.wire.heldForms.withLock { $0 != nil } }

        fixture.peer.onEvent?(.disconnected)
        fixture.wire.state.withLock { $0.holdForms = false }
        fixture.wire.releaseForms()
        try await eventually { fixture.call.phase == .live && fixture.call.requestIssue?.contains("before it was sent") == true }
        #expect(!fixture.call.canRetryRequest)
        #expect(fixture.wire.state.withLock { !$0.requests.contains { $0.path.hasSuffix("/prompt") } })
    }

    @Test func reconnectDoesNotMixInTheEarlierChatsRequestText() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        let fixture = try LiveCallFixture(workspaceID: nil, replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "old", event: "old", offset: 260))
        await fixture.call.delegation?.value
        let message = try #require(fixture.call.requests.pending.first?.messageID)
        fixture.workspace.select(try OCSession(raw: fixture.wire.otherRow))
        let other = try #require(fixture.workspace.thread)
        fixture.call.move(to: other)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "In this chat, let’s talk about maps."])

        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didFinishConnect && fixture.call.phase == .live }
        let session = try #require(fixture.wire.state.withLock {
            $0.requests.last(where: { $0.path == "/api/experimental/voice/session" })?.body?["session"]
        })
        #expect(session["instructions"].string?.contains("1 accepted requests") == true)
        #expect(session["instructions"].string?.contains("Find the lantern") == false)
        #expect(session["input"].array.first?["content"].array.first?["text"] == "In this chat, let’s talk about maps.")

        fixture.wire.state.withLock { $0.history += [
            ["id": "lanternAnswer", "type": "assistant", "content": [["type": "text", "text": "It’s blue."]]],
            ["id": "lanternIdle", "type": "idle", "outcome": "succeeded"]
        ] }
        await fixture.thread.synchronize()
        await fixture.call.update()
        try await eventually {
            replacement.sent.contains { $0["content"].string?.contains(#"your earlier chat "Voice project""#) == true }
        }
        #expect(!fixture.call.requests.pending.contains { $0.messageID == message })
    }

    @Test func reviewBackgroundStreamBreakDoesNotEndOrReplaceHealthyVoice() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let sign = LiveCallMicrophoneSign()
        fixture.workspace.microphoneSign = sign
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let activity = try #require(sign.id)
        fixture.workspace.enterBackground(requiresVoiceStopControl: true)
        stream.finish()

        try await eventually {
            !call.isOn || fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/event" }.count == 2 }
        }
        #expect(call.phase == .live && call.ownsActivity(activity))
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/experimental/voice/session" }.count } == 1)
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/event" }.count } == 2)
    }

    @Test func reviewBackgroundReaderChecksForAChatDeletedDuringTheGap() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.scopeStatus = 404 }
        stream.finish()

        try await eventually { !call.isOn }
        #expect(call.issue == "Live voice ended because its conversation was deleted.")
    }

    @Test func reviewOldInFlightFailureRetainsItsNoticeAfterReconnect() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        replacement.pauseConnect = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.holdPrompt = true; $0.promptVisibility = .delayed }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "old", event: "old", offset: 260))
        let delivery = fixture.call.delegation
        try await eventually { fixture.wire.heldPrompt.withLock { $0 != nil } }
        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didEnterConnect }
        fixture.wire.failPrompt(.notConnectedToInternet)
        await delivery?.value
        fixture.wire.state.withLock { $0.holdPrompt = false }
        replacement.releaseConnect()

        try await eventually { fixture.call.phase == .live }
        #expect(fixture.call.requestIssue == "The request wasn’t sent to the chat.")
        #expect(fixture.call.canRetryRequest)
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.count } == 1)
    }

    @Test func reviewExplicitRetryKeepsNativeIDButNotTheOldDelegation() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.refusePrompt = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "old", event: "old", offset: 260))
        await fixture.call.delegation?.value
        try #require(fixture.call.canRetryRequest)
        fixture.peer.onEvent?(.disconnected)
        try await eventually { fixture.call.phase == .live }

        fixture.call.retryRequest()
        await fixture.call.delegation?.value
        let posts = fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.compactMap(\.body) }
        #expect(posts.count == 2 && posts.first?["id"] == posts.last?["id"])
        fixture.wire.state.withLock { state in
            state.history += [["id": "lanternAnswer", "type": "assistant",
                               "content": [["type": "text", "text": "The lantern is blue."]]],
                              ["id": "lanternIdle", "type": "idle", "outcome": "succeeded"]]
        }
        await fixture.thread.synchronize()
        await fixture.call.update()
        let commentary = try #require(replacement.sent.first { $0["content"] == "The lantern is blue." })
        #expect(commentary["delegation_id"] == .null)
    }

    @Test(arguments: [true, false])
    func reviewRecoveringQueuedPromptClosesOnlyTheOriginalQuestion(replaceVoice: Bool) async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        let call: OCLiveCall
        let follower: Task<Void, Never>?
        let stream: LiveCallProtocol.Stream?
        if replaceVoice {
            try await makeLive(fixture)
            (call, follower, stream) = (fixture.call, nil, nil)
        } else {
            (call, follower, stream) = try await startFollowingVoice(fixture)
            fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        }
        defer { follower?.cancel() }
        func question(_ id: String) -> OCValue {
            ["id": .string(id), "metadata": ["kind": "question", "tool": ["id": .string(id)]]]
        }
        fixture.wire.state.withLock {
            $0.promptVisibility = .inbox
            $0.losePromptReceipt = true
            $0.forms = [question("frm_original")]
        }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Never mind.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "old", event: "old", offset: 260))
        await call.delegation?.value
        fixture.wire.state.withLock { $0.forms.append(question("frm_later")) }
        if let stream { stream.finish() }
        else { fixture.peer.onEvent?(.disconnected) }
        try await eventually { call.phase == .live && call.requests.pending.count == 1 }
        try await eventually { fixture.wire.state.withLock { $0.forms.map { $0["id"].string } == ["frm_later"] } }
        let requests = fixture.wire.state.withLock { $0.requests }
        #expect(requests.filter { $0.path.hasSuffix("/prompt") }.count == 1)
        #expect(requests.filter { $0.method == "DELETE" }.map(\.path) == [fixture.wire.sessionPath + "/form/frm_original"])
    }

    @Test func reconnectHasOneDeadlineEvenWhenAVoiceHandshakeStalls() async throws {
        let replacement = LiveCallPeer()
        replacement.pauseConnect = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        fixture.call.reconnectBudget = .milliseconds(850)
        try await makeLive(fixture)

        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didEnterConnect }
        try await eventually { fixture.call.phase == .ended }
        #expect(replacement.closeCount == 1 && replacement.isMuted)
        #expect(fixture.call.issue?.contains("Couldn’t reconnect") == true)
        #expect(fixture.call.issue?.contains("network connection was lost") == true)
    }

    @Test(arguments: [401, 403, 429])
    func reconnectStopsOnSignInRefusalOrRateLimit(status: Int) async throws {
        let replacement = LiveCallPeer()
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.voiceStatus = status }

        fixture.peer.onEvent?(.disconnected)
        try await eventually { fixture.call.phase == .ended }
        let issue = try #require(fixture.call.issue)
        #expect(issue.contains("Couldn’t reconnect") == true)
        switch status {
        case 401: #expect(issue.contains("Pair with OpenCode again."))
        case 403: #expect(issue.contains("OpenCode denied this request."))
        default: #expect(issue.contains("OpenCode reported a rate limit."))
        }
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/experimental/voice/session" }.count } == 2)
        #expect(!replacement.didEnterConnect)
    }

    @Test(arguments: [400, 401, 402, 403, 404, 422, 429])
    func reconnectStopsOnProviderRefusalWrappedInABrokerError(status: Int) async throws {
        let replacement = LiveCallPeer()
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.call.reconnectBudget = .seconds(2)
        fixture.wire.state.withLock {
            $0.voiceFailure = ["fixtureHTTPStatus": 502, "_tag": "ProviderRequestError",
                               "reason": "fixture refusal", "status": .number(Decimal(status))]
        }

        fixture.peer.onEvent?(.disconnected)
        try await eventually { fixture.call.phase == .ended }
        let issue = try #require(fixture.call.issue)
        switch status {
        case 401, 403: #expect(issue == "Couldn’t reconnect. Check your OpenAI connection in OpenCode.")
        case 429: #expect(issue == "Couldn’t reconnect. GPT Live reached its usage limit.")
        default: #expect(issue.contains("network connection was lost") == false)
        }
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/experimental/voice/session" }.count } == 2)
        #expect(!replacement.didEnterConnect)
    }

    @Test(arguments: [408, 500, 503])
    func temporaryWrappedProviderFailuresStillRetry(_ status: Int) {
        let failure = OCError("Temporary voice error", status: 502,
                              providerRequest: .init(providerID: "fixture", reason: "temporary", status: status))
        #expect(OCLiveAPI.isRetryableDuringReconnect(failure))
    }

    @Test func connectingStopsOnAServerErrorWithoutUsingTheReconnectWindow() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.call.reconnectBudget = .seconds(4)
        fixture.wire.state.withLock { $0.voiceStatus = 503 }

        await fixture.call.load()
        try await eventually { fixture.call.phase == .ended }
        #expect(fixture.call.issue == "OpenCode returned HTTP 503.")
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/experimental/voice/session" }.count } == 1)
    }

    @Test(arguments: [408, 500, 502, 503, 504])
    func reconnectRetriesABriefServerErrorWithinTheSameWindow(status: Int) async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        replacement.keepRouteOnReset = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.call.reconnectBudget = .seconds(4)
        fixture.wire.state.withLock { $0.voiceStatuses = [status] }

        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didFinishConnect && fixture.call.phase == .live }
        #expect(fixture.call.issue == nil && replacement.resets == 1)
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/experimental/voice/session" }.count } == 3)
    }

    @Test func reconnectRetriesANetworkFailureWithinTheSameWindow() async throws {
        let replacement = LiveCallPeer()
        replacement.earlyStart = true
        replacement.keepRouteOnReset = true
        let fixture = try LiveCallFixture(replacement: replacement)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.call.reconnectBudget = .seconds(4)
        fixture.wire.state.withLock { $0.voiceLosses = 1 }

        fixture.peer.onEvent?(.disconnected)
        try await eventually { replacement.didFinishConnect && fixture.call.phase == .live }
        #expect(fixture.call.issue == nil && replacement.resets == 1)
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/experimental/voice/session" }.count } == 3)
    }

    @Test func reconnectCanReuseTheAudioOwnerAndKeepsCaptureOffUntilReady() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.keepRouteOnReset = true
        try await makeLive(fixture)
        fixture.call.toggleMute()
        fixture.peer.pauseConnect = true

        fixture.peer.onEvent?(.disconnected)
        try await eventually { fixture.peer.connectCount == 2 }
        #expect(fixture.peer.resets == 1 && fixture.peer.closeCount == 0)
        #expect(fixture.peer.audioStarts == 1)
        fixture.call.toggleMute()
        #expect(!fixture.call.muted && fixture.peer.isMuted)
        fixture.peer.releaseConnect()

        try await eventually { fixture.call.phase == .live }
        #expect(!fixture.peer.isMuted && fixture.peer.audioStarts == 2 && fixture.peer.greetingCommands.count == 1)
    }

    @Test func backgroundWorkspaceEventsOnlyFetchAndSpeakTheCallsPendingReply() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        let peer = fixture.peer
        await fixture.workspace.startVoice(in: fixture.thread) { peer }?.value
        let call = try #require(fixture.workspace.voice)
        try await eventually { call.phase == .live }
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)

        try peer.emit(["type": "session.input_transcript.delta", "delta": "Check the logs.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "background", event: "background"))
        try await eventually { call.requests.pending.count == 1 }
        let id = try #require(call.requests.pending.first?.messageID)
        try await eventually {
            fixture.wire.state.withLock { $0.requests.contains { $0.path == fixture.wire.sessionPath + "/message" } }
        }
        fixture.wire.state.withLock {
            $0.history.append(["id": .string(id + "_reply"), "type": "assistant",
                               "content": [["type": "text", "text": "No errors in the logs."]]])
            $0.history.append(["id": .string(id + "_idle"), "type": "idle", "outcome": "succeeded"])
        }

        fixture.workspace.acceptEvent(["type": "config.updated", "data": [:]])
        fixture.workspace.acceptEvent(["type": "session.execution.succeeded", "data": ["sessionID": "unrelated"]])
        fixture.workspace.acceptEvent(["type": "session.execution.succeeded",
                                       "data": ["sessionID": .string(fixture.thread.id)]])
        try await eventually { call.requests.pending.isEmpty }
        #expect(peer.sent.map { $0["content"].string } == ["No errors in the logs."])
        let paths = fixture.wire.state.withLock { Set($0.requests.map(\.path)) }
        #expect(paths == ["/api/experimental/voice/models", "/api/experimental/voice/session",
                          fixture.wire.sessionPath, fixture.wire.sessionPath + "/prompt", fixture.wire.sessionPath + "/form",
                          fixture.wire.sessionPath + "/message", fixture.wire.sessionPath + "/inbox"])

        fixture.workspace.acceptEvent(["type": "session.archived", "data": ["sessionID": .string(fixture.thread.id)]])
        #expect(call.phase == .ending && peer.audioStoppedAtCloseSignal)
        try peer.emit(["type": "session.closed"])
        #expect(call.phase == .ended)
    }

    @Test func nativeEventStreamRecoversAFailedThenDelayedPaginatedAnswer() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let peer = fixture.peer, historyPath = fixture.wire.sessionPath + "/message"
        call.slowReplyNoticeDelay = .zero
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.requests = []; $0.historyFailures = 1 }
        try stream.send(["type": "config.updated", "data": [:]])
        try peer.emit(["type": "session.input_transcript.delta", "delta": "Check.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "stream", event: "stream"))
        try await eventually { call.requests.pending.count == 1 }
        let id = try #require(call.requests.pending.first?.messageID)
        try await eventually { fixture.wire.state.withLock { $0.historyFailures == 0 } }
        try stream.send(["type": "session.execution.succeeded", "data": ["sessionID": .string(call.thread.id)]])
        try await eventually(within: .seconds(5)) {
            call.backgroundReads.isEmpty && fixture.wire.state.withLock { $0.requests.filter { $0.path == historyPath }.count >= 3 }
        }
        try await eventually { peer.sent.count == 1 }
        #expect(call.requests.pending.count == 1)
        #expect(peer.sent.first?["content"].string?.contains("waiting for its answer") == true)
        fixture.wire.state.withLock {
            $0.history += [["id": .string(id + "_reply"), "type": "assistant",
                            "content": [["type": "text", "text": "Recovered answer."]]],
                           ["id": .string(id + "_idle"), "type": "idle", "outcome": "succeeded"]]
            // Newer, unrelated history pushes the original turn beyond the first native page.
            for n in 0..<55 { $0.history.append(["id": .string("msg_other_\(n)"), "type": "user"]) }
        }
        stream.heartbeat()
        try await eventually { call.requests.pending.isEmpty }
        #expect(peer.sent.count == 2)
        #expect(peer.sent.last?["content"] == "Recovered answer.")
        let requests = fixture.wire.state.withLock { $0.requests }
        #expect(requests.contains { $0.path == historyPath && $0.cursor != nil }, "\(requests.map(\.trace))")
        let session = fixture.wire.sessionPath
        let allowed = ["GET \(session)", "GET \(session)/form", "POST \(session)/prompt", "GET \(session)/inbox", "GET \(historyPath)"]
        let unrelated = requests.filter { !allowed.contains($0.route) }.map(\.trace)
        #expect(unrelated.isEmpty, "Unexpected background requests: \(unrelated); full trace: \(requests.map(\.trace))")
        try stream.send(["type": "session.archived", "data": ["sessionID": .string(call.thread.id)]])
        try await eventually { call.phase == .ending }
    }

    @Test(arguments: ["moved", "archived", "deleted"])
    func changingAnEarlierConversationDuringFormsPreflightDoesNotSubmitThere(change: String) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let peer = fixture.peer
        let next = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { next.deactivate() }
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.holdForms = true }
        try peer.emit(["type": "session.input_transcript.delta", "delta": "Check A.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "old", event: "old"))
        try await eventually { fixture.wire.heldForms.withLock { $0 != nil } }
        let pending = try #require(call.delegation)
        call.move(to: next)
        try stream.send(["type": .string("session." + change), "data": ["sessionID": .string(fixture.thread.id)]])
        try await eventually { !call.threads.contains(where: { $0 === fixture.thread }) }
        fixture.wire.releaseForms()
        await pending.value
        #expect(call.phase == .live && call.thread === next)
        #expect(fixture.wire.state.withLock { !$0.requests.contains { $0.path.hasSuffix("/prompt") } })
    }

    @Test(arguments: ["moved", "archived", "deleted"])
    func changingAnEarlierConversationDuringHistoryReadSuppressesItsReply(change: String) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let peer = fixture.peer
        let next = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { next.deactivate() }
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.holdHistory = true }
        try peer.emit(["type": "session.input_transcript.delta", "delta": "Check A.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "old", event: "old"))
        try await eventually { fixture.wire.heldHistory.withLock { $0 != nil } }
        let id = try #require(call.requests.pending.first?.messageID)
        let read = try #require(call.backgroundReads[fixture.thread.id])
        call.move(to: next)
        try stream.send(["type": .string("session." + change), "data": ["sessionID": .string(fixture.thread.id)]])
        try await eventually { call.requests.pending.isEmpty }
        let answerRows = try answer(to: id, "A’s private reply.").dropFirst().map(\.raw)
        fixture.wire.state.withLock { $0.history.append(contentsOf: answerRows) }
        fixture.wire.releaseHistory()
        await read.value
        #expect(call.phase == .live && call.thread === next && peer.sent.isEmpty)
    }

    @Test func aRemoteMoveDuringFormsPreflightIsCaughtEvenWithoutAnEvent() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, _) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.holdForms = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Check.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "changed", event: "changed"))
        try await eventually { fixture.wire.heldForms.withLock { $0 != nil } }
        let pending = try #require(call.delegation)
        fixture.wire.state.withLock { $0.workspaceID = "moved" }
        fixture.wire.releaseForms()
        await pending.value
        #expect(call.phase == .ending)
        #expect(fixture.wire.state.withLock { !$0.requests.contains { $0.path.hasSuffix("/prompt") } })
    }

    @Test func speechFromAnInvalidatedEarlierChatIsNeverRedirectedToTheCurrentChat() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let peer = fixture.peer
        let next = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { next.deactivate() }
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        try peer.emit(["type": "session.input_transcript.delta", "delta": "For A only.", "start_ms": 10, "end_ms": 20])
        call.move(to: next)
        try stream.send(["type": "session.moved", "data": ["sessionID": .string(fixture.thread.id)]])
        try await eventually { !call.threads.contains(where: { $0 === fixture.thread }) }
        try peer.emit(delegation(id: "old-speech", event: "old-speech"))
        await call.delegation?.value
        #expect(peer.sent.first?["content"] == "That conversation changed, so the request wasn’t sent.")
        #expect(fixture.wire.state.withLock { !$0.requests.contains { $0.path.hasSuffix("/prompt") } })
        #expect(call.phase == .live && call.thread === next)
    }

    @Test func anOutOfRangeAnswerDoesNotBlockLaterRepliesInTheSameChat() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, _) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let peer = fixture.peer, historyPath = fixture.wire.sessionPath + "/message"
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.holdHistory = true; $0.requests = [] }
        try peer.emit(["type": "session.input_transcript.delta", "delta": "First.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "old", event: "old"))
        try await eventually { fixture.wire.heldHistory.withLock { $0 != nil } }
        try peer.emit(["type": "session.input_transcript.delta", "delta": "Second.", "start_ms": 40, "end_ms": 50])
        try peer.emit(delegation(id: "new", event: "new", offset: 60))
        try await eventually { call.requests.pending.count == 2 }
        let first = try #require(call.requests.pending.first?.messageID)
        let second = try #require(call.requests.pending.last?.messageID)
        let answerRows = try answer(to: second, "Second result.").dropFirst().map(\.raw)
        fixture.wire.state.withLock {
            let user = $0.history.removeLast()
            for n in 0..<250 { $0.history.append(["id": .string("msg_other_\(n)"), "type": "user"]) }
            $0.history += [user] + answerRows
            $0.holdHistory = false
        }
        fixture.wire.releaseHistory()
        try await eventually { call.requests.pending.isEmpty }
        #expect(peer.sent.map { $0["delegation_id"].string } == ["old", "new"])
        #expect(peer.sent.last?["content"] == "Second result.")
        let requests = fixture.wire.state.withLock { $0.requests }
        let pages = requests.filter { $0.path == historyPath }
        #expect(pages.map(\.cursor) == [nil, "50", "100", "150", nil], "\(pages.count) history requests: \(pages.map(\.trace))")
        #expect(pages.allSatisfy { $0.limit == "50" }, "History request trace: \(pages.map(\.trace))")
        let lookups = requests.filter { $0.path.hasPrefix(historyPath + "/") }.map(\.route)
        #expect(lookups == ["GET \(historyPath)/\(first)"], "Unexpected direct lookups: \(lookups)")
    }

    @Test(arguments: ["valid", "moved", "deleted", "unavailable", "denied", "wrong-id"])
    func offscreenReplyDoesNotWaitForRecoveryOfASeparateMetadataRead(scope: String) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, _) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        fixture.wire.state.withLock { $0.showHistory = false }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Ask A.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "old", event: "old"))
        try await eventually { call.requests.pending.count == 1 }
        await call.delegation?.value
        let id = try #require(call.requests.pending.first?.messageID)
        fixture.workspace.select(try OCSession(raw: fixture.wire.otherRow))
        let next = try #require(fixture.workspace.thread)
        call.move(to: next)
        fixture.wire.state.withLock {
            $0.requests = []
            if scope == "moved" { $0.workspaceID = "moved" }
            if scope == "deleted" { $0.scopeStatus = 404 }
            if scope == "unavailable" { $0.scopeStatus = 503 }
            if scope == "denied" { $0.scopeStatus = 403 }
            if scope == "wrong-id" { $0.scopeIDOverride = fixture.wire.otherID }
        }

        // History alone does not update the retained thread's session metadata.
        let answerRows = try answer(to: id, "Reply from A.").map(\.raw)
        fixture.wire.state.withLock { $0.showHistory = true; $0.history = answerRows }
        await fixture.thread.synchronize()
        #expect(fixture.thread.session.workspaceID == "fixture-workspace")
        await call.update()
        #expect(call.requests.pending.count == (scope == "denied" || scope == "wrong-id" ? 1 : 0))
        let expected = scope == "valid" || scope == "unavailable" ? ["Reply from A."] : []
        #expect(fixture.peer.sent.map { $0["content"].string } == expected)
        #expect(call.phase == .live && call.thread === next)
        #expect(fixture.wire.state.withLock { $0.requests.contains { $0.path == fixture.wire.sessionPath } })
    }

    @Test(arguments: ["delayed", "queued", "appears-during-lookup"])
    func missingRecentHistoryDoesNotFinishAnUnprojectedOrQueuedPrompt(visibility: String) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let peer = fixture.peer
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock {
            $0.requests = []
            $0.promptVisibility = visibility == "queued" ? .inbox : visibility == "delayed" ? .delayed : .projecting
            for n in 0..<250 { $0.history.append(["id": .string("msg_prior_\(n)"), "type": "user"]) }
        }
        try peer.emit(["type": "session.input_transcript.delta", "delta": "Check it.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "pending", event: "pending"))
        try await eventually { call.requests.pending.count == 1 }
        let id = try #require(call.requests.pending.first?.messageID)
        try await eventually { call.backgroundReads.isEmpty }
        let lookup = fixture.wire.sessionPath + "/message/" + id
        #expect(call.requests.pending.count == 1 && peer.sent.isEmpty)
        #expect(fixture.wire.state.withLock { $0.requests.contains { $0.path == lookup } } == (visibility != "queued"))

        let delivered = try answer(to: id, "Now visible.").map(\.raw)
        fixture.wire.state.withLock {
            $0.inbox.removeAll()
            $0.history.removeAll { $0["id"].string == id }
            $0.history += delivered
        }
        try stream.send(["type": "session.execution.succeeded", "data": ["sessionID": .string(call.thread.id)]])
        try await eventually { call.requests.pending.isEmpty }
        #expect(peer.sent.map { $0["content"].string } == ["Now visible."])
    }

    @Test func stopCancelsAForegroundReplyWaitingForScopeValidation() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        let call = fixture.call, peer = fixture.peer
        try peer.emit(["type": "session.input_transcript.delta", "delta": "Check.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "pending", event: "pending"))
        try await eventually { call.requests.pending.count == 1 }
        await call.delegation?.value
        let id = try #require(call.requests.pending.first?.messageID)
        fixture.wire.state.withLock { $0.holdScope = true }
        fixture.thread.rows = try answer(to: id, "Do not say this after Stop.")
        let update = Task { await call.update() }
        defer { update.cancel() }
        try await eventually { fixture.wire.heldScope.withLock { $0 != nil } }

        call.end()
        fixture.wire.releaseScope()
        try peer.emit(["type": "session.closed"])
        await update.value
        #expect(peer.sent.map { $0["type"].string } == ["session.close"])
    }

    @Test func onlyTheCurrentValidationCanSpeakAcrossForegroundBackgroundForeground() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        let call = fixture.call, peer = fixture.peer
        try peer.emit(["type": "session.input_transcript.delta", "delta": "Check.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "transition", event: "transition"))
        try await eventually { call.requests.pending.count == 1 }
        await call.delegation?.value
        let id = try #require(call.requests.pending.first?.messageID)
        let rows = try answer(to: id, "Say this only once.")
        fixture.wire.state.withLock { $0.holdScope = true; $0.history = rows.map(\.raw) }
        fixture.thread.rows = rows
        let first = Task { await call.update() }
        defer { first.cancel() }
        try await eventually { fixture.wire.heldScope.withLock { $0 != nil } }
        let oldForeground = try #require(fixture.wire.takeScope())

        call.enterBackground()
        try await eventually { fixture.wire.heldScope.withLock { $0 != nil } }
        let background = try #require(fixture.wire.takeScope())
        let previous = try #require(call.backgroundReads[fixture.thread.id])

        call.enterForeground()
        let latest = Task { await call.update() }
        defer { latest.cancel() }
        try await eventually { fixture.wire.heldScope.withLock { $0 != nil } }
        oldForeground.reply(oldForeground.payload)
        background.reply(background.payload)
        await first.value
        await previous.value
        #expect(peer.sent.isEmpty && call.requests.pending.count == 1)

        fixture.wire.releaseScope()
        await latest.value
        await call.update()
        #expect(call.requests.pending.isEmpty)
        #expect(peer.sent.map { $0["content"].string } == ["Say this only once."])
    }

    @Test func theSurvivingCallStreamStillAppliesReadReceiptsAfterReturning() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let session = call.thread.id

        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.workspace.enterForeground()
        try stream.send(["type": "session.viewed",
                         "data": ["sessionID": .string(session), "idle": 20],
                         "durable": ["aggregateID": .string(session), "seq": 1]])

        try await eventually { call.thread.session.raw["time"]["viewed"].int == 20 }
        #expect(call.phase == .live)
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/event" }.count == 1 })
    }

    @Test func foregroundImmediatelyAfterBackgroundEOFReusesTheCallReader() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let initial = try #require(fixture.workspace.eventReaderID(sceneOutsideBackground: true))
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        #expect(fixture.workspace.eventReaderID(sceneOutsideBackground: false) == initial)
        stream.finish()

        // Returning during the reader’s reconnect should not start a competing loop.
        fixture.workspace.enterForeground()
        #expect(fixture.workspace.eventReaderID(sceneOutsideBackground: true) == initial)
        try await eventually {
            fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/event" }.count == 2 }
        }
        fixture.workspace.enterForeground()
        #expect(call.phase == .live)
        #expect(fixture.workspace.eventReaderID(sceneOutsideBackground: true) == initial)
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/event" }.count == 2 })
    }

    @Test func theForegroundReaderRestartsWhenTheBackgroundCallIsStillClosing() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let workspace = fixture.workspace
        fixture.peer.earlyStart = true
        await workspace.startVoice(in: fixture.thread) { fixture.peer }?.value
        let call = try #require(workspace.voice)
        try await eventually { call.phase == .live }
        workspace.startEventReader()
        try await eventually { fixture.wire.stream.withLock { $0 != nil } }
        let stream = try #require(fixture.wire.stream.withLock { $0 })
        workspace.enterBackground(requiresVoiceStopControl: false)
        let epoch = workspace.connectionEpoch
        call.end()
        stream.finish()
        try await eventually(within: .seconds(3)) { workspace.connectionEpoch > epoch }

        try #require(call.phase == .ending)
        workspace.enterForeground()
        workspace.startEventReader()
        try fixture.peer.emit(["type": "session.closed"])
        try await eventually(within: .seconds(3)) {
            fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/event" }.count == 2 }
        }
    }

    @Test(arguments: [true, false])
    func firstVisitorCommentIsReadOnceWhenTheLiveStreamReturnsToForeground(streamSurvives: Bool) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let workspace = fixture.workspace
        let scope = OCVisitorScope(artifactID: "art_live", directory: fixture.wire.directory)
        let client = OCVisitorCommentsAPI(api: workspace.api, scope: scope)
        let inbox = OCVisitorInbox()
        let updates = workspace.visitorChanges.updates(for: scope)
        let watching = Task {
            await inbox.refresh(client)
            for await _ in updates { await inbox.refresh(client) }
        }
        defer { watching.cancel() }
        try await eventually { inbox.available }
        #expect(inbox.comments.isEmpty && inbox.readRevision == 1)

        let shareRevision = workspace.visitorChanges.shareRevision
        workspace.enterForeground()
        workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock {
            $0.visitorComments = [["id": "comment_first", "publicationID": "art_live", "author": "Guest",
                                   "text": "First comment", "createdAt": "2026-12-27T20:00:00Z"]]
        }
        try stream.send(["type": "rpc.unbound.public-links.visitorCommentsChanged",
                         "location": ["directory": .string(scope.directory)], "data": ["artifactID": "art_live"]])
        try await Task.sleep(for: .milliseconds(100))
        #expect(inbox.comments.isEmpty && inbox.readRevision == 1)
        if !streamSurvives {
            stream.finish()
            try await eventually {
                fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/event" }.count == 2 }
            }
            #expect(inbox.comments.isEmpty)
        }

        workspace.enterForeground()
        try await eventually { inbox.comments.map(\.id) == ["comment_first"] }
        workspace.enterForeground()
        try await Task.sleep(for: .milliseconds(100))
        #expect(inbox.readRevision == 2)
        #expect(workspace.visitorChanges.shareRevision == shareRevision + (streamSurvives ? 0 : 1))
        if streamSurvives { #expect(call.phase == .live) }
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path == "/api/event" }.count == (streamSurvives ? 1 : 2) })
    }

    @Test(arguments: [false, true])
    func aLateNativeHistoryReadCannotSpeakAfterStopOrWorkspaceSwitch(switchWorkspace: Bool) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, stream) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        let peer = fixture.peer
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.holdHistory = true }
        try peer.emit(["type": "session.input_transcript.delta", "delta": "Check.", "start_ms": 10, "end_ms": 20])
        try peer.emit(delegation(id: "late", event: "late"))
        try await eventually { fixture.wire.heldHistory.withLock { $0 != nil } }
        let id = try #require(call.requests.pending.first?.messageID)
        let read = try #require(call.backgroundReads[call.thread.id])
        if switchWorkspace { fixture.workspace.deactivate() } else { call.end() }
        fixture.wire.state.withLock {
            $0.history += [["id": .string(id + "_reply"), "type": "assistant",
                            "content": [["type": "text", "text": "Must not speak."]]],
                           ["id": .string(id + "_idle"), "type": "idle", "outcome": "succeeded"]]
        }
        fixture.wire.releaseHistory()
        try stream.send(["type": "session.execution.succeeded", "data": ["sessionID": .string(call.thread.id)]])
        try peer.emit(["type": "session.closed"])
        await read.value
        #expect(peer.sent.map { $0["type"].string } == ["session.close"])
        #expect(call.phase == .ended && peer.closeCount == 1)
    }

    @Test func aPendingSendBeforeStopNeverBecomesAnotherPrompt() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, _) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.holdPrompt = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "First.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "first", event: "first"))
        try await eventually { fixture.wire.heldPrompt.withLock { $0 != nil } }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Second.", "start_ms": 40, "end_ms": 50])
        try fixture.peer.emit(delegation(id: "second", event: "second", offset: 60))

        let pending = call.delegation
        call.end()
        fixture.wire.releasePrompt()
        try fixture.peer.emit(["type": "session.closed"])
        await pending?.value
        #expect(call.requests.pending.isEmpty)
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.count } == 1)
        #expect(fixture.peer.sent.map { $0["type"].string } == ["session.close"])
    }

    @Test func stoppingDuringThePreSendFormsReadNeverPostsThePrompt() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let (call, follower, _) = try await startFollowingVoice(fixture)
        defer { follower.cancel() }
        fixture.workspace.enterBackground(requiresVoiceStopControl: false)
        fixture.wire.state.withLock { $0.holdForms = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Check.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "forms", event: "forms"))
        try await eventually { fixture.wire.heldForms.withLock { $0 != nil } }

        let pending = call.delegation
        call.end()
        fixture.wire.releaseForms()
        try fixture.peer.emit(["type": "session.closed"])
        await pending?.value
        #expect(fixture.wire.state.withLock { !$0.requests.contains { $0.path.hasSuffix("/prompt") } })
    }

    private func startFollowingVoice(_ fixture: LiveCallFixture) async throws -> (OCLiveCall, Task<Void, Never>, LiveCallProtocol.Stream) {
        let peer = fixture.peer
        peer.earlyStart = true
        await fixture.workspace.startVoice(in: fixture.thread) { peer }?.value
        let call = try #require(fixture.workspace.voice)
        try await eventually { call.phase == .live }
        let startupRevision = fixture.workspace.taskRevision
        let follower = Task { await fixture.workspace.follow() }
        do {
            // The task revision proves the connected frame was handled, but its
            // directory and thread refreshes finish independently of that revision.
            try await eventually { fixture.workspace.taskRevision > startupRevision && !fixture.workspace.isRefreshingFromEvents }
            return (call, follower, try #require(fixture.wire.stream.withLock { $0 }))
        } catch {
            follower.cancel()
            throw error
        }
    }

    @Test func backgroundingUnavailableSetupCanStillCheckAgain() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.wire.state.withLock { $0.models = [] }
        await fixture.call.load()
        let issue = fixture.call.issue

        fixture.call.enterBackground()
        fixture.wire.state.withLock { $0.models = ["fixture/voice"] }
        await fixture.call.load()
        #expect(fixture.call.phase == .unavailable && fixture.call.issue == issue)
        #expect(!fixture.peer.didEnterPrepare)
        fixture.call.enterForeground()
        fixture.peer.earlyStart = true
        await fixture.call.load()
        try await eventually { fixture.call.phase == .live }
    }

    @Test func remoteCloseDoesNotSendAnotherClose() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.closed"])

        #expect(fixture.call.phase == .ended && fixture.call.issue == "GPT Live ended the call.")
        #expect(fixture.peer.isMuted && fixture.peer.closeCount == 1 && fixture.peer.sent.isEmpty)
    }

    @Test func theProvidersDurationLimitEndsABackgroundCallWithoutRestartingIt() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        let sign = LiveCallMicrophoneSign()
        fixture.workspace.microphoneSign = sign
        try await makeLive(fixture)
        fixture.call.enterBackground(requiresStopControl: true)

        try fixture.peer.emit(["type": "session.closed", "reason": "expired"])
        fixture.call.enterForeground()
        #expect(fixture.call.phase == .ended && fixture.call.issue?.contains("call limit") == true)
        #expect(fixture.peer.isMuted && fixture.peer.closeCount == 1 && fixture.peer.sent.isEmpty)
        #expect(sign.stop == nil)
    }

    @Test func endingDuringPreparationCancelsBeforeAnySDPIsSubmitted() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.pausePrepare = true
        await fixture.call.load()
        try await eventually { fixture.peer.didEnterPrepare }
        fixture.call.end()
        try await eventually { fixture.peer.observedPrepareCancellation }

        #expect(fixture.call.phase == .ended && fixture.peer.isMuted)
        #expect(fixture.peer.closeCount == 1 && fixture.peer.onEvent == nil)
        #expect(!fixture.peer.didEnterConnect && fixture.peer.sent.isEmpty)
        #expect(fixture.wire.state.withLock { $0.requests.map(\.path) } == ["/api/experimental/voice/models"])
    }

    @Test func aSpokenRequestClosesTheQuestionLeftByTheOneBefore() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Paint it.", "start_ms": 10, "end_ms": 30])
        try fixture.peer.emit(delegation(id: "first", event: "first-created"))
        try await eventually { fixture.call.requests.pending.count == 1 }
        fixture.wire.state.withLock {
            // A waiting request joins the conversation only when OpenCode gets to it.
            $0.showHistory = false
            $0.forms = [["id": "frm_question", "metadata": ["kind": "question", "tool": ["id": "call_1"]]],
                        ["id": "frm_limit", "metadata": ["kind": "question", "plugin": "unbound.fallback"]]]
        }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Never mind.", "start_ms": 40, "end_ms": 60])
        try fixture.peer.emit(delegation(id: "second", event: "second-created", offset: 60))
        try await eventually { fixture.call.requests.pending.count == 2 }

        #expect(fixture.wire.state.withLock { $0.forms.map { $0["id"] } } == ["frm_limit"])
        let calls = fixture.wire.state.withLock { $0.requests }
        let sent = try #require(calls.lastIndex { $0.method == "POST" && $0.path.hasSuffix("/prompt") })
        let closed = try #require(calls.firstIndex { $0.method == "DELETE" })
        #expect(sent < closed)

        // OpenCode ends the first reply, then answers the waiting request without an idle row between them.
        let ids = fixture.call.requests.pending.map(\.messageID)
        fixture.wire.state.withLock {
            $0.showHistory = true
            $0.history = [
                ["id": .string(ids[0]), "type": "user"],
                ["id": "one", "type": "assistant", "finish": "stop",
                 "content": [["type": "text", "text": "I left it unpainted."]]],
                ["id": .string(ids[1]), "type": "user"],
                ["id": "two", "type": "assistant", "content": [["type": "text", "text": "All right."]]],
                ["id": "idle", "type": "idle", "outcome": "succeeded"],
            ]
        }
        await fixture.thread.synchronize()
        await fixture.call.update()
        #expect(fixture.peer.sent.map { $0["content"] } == ["I left it unpainted.", "All right."])
    }

    @Test func delegationQueuesOnlyTheBoundHumanSpeechOnceAndReportsTheAcceptedResult() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "event_id": "heard",
                               "delta": "Review the ", "start_ms": 10, "end_ms": 15])
        try fixture.peer.emit(["type": "session.input_transcript.delta", "event_id": "heard",
                               "delta": "Review the ", "start_ms": 10, "end_ms": 15])
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "release notes.", "start_ms": 16, "end_ms": 30])
        try fixture.peer.emit(["type": "session.output_transcript.delta", "delta": "This later reply must not become a prompt.", "start_ms": 31,"end_ms": 48])
        try fixture.peer.emit(delegation(id: "voice-task", event: "created", target: "server"))
        try fixture.peer.emit(delegation(id: "voice-task", event: "created-client"))
        try fixture.peer.emit(delegation(id: "voice-task", event: "created-client"))
        try fixture.peer.emit(delegation(id: "voice-task", event: "same-delegation-new-event"))
        try await eventually { fixture.thread.loaded && fixture.call.requests.pending.count == 1 }

        let calls = fixture.wire.state.withLock { $0.requests }
        let readback = try #require(calls.firstIndex { $0.method == "GET" && $0.path == fixture.wire.sessionPath })
        let mutation = try #require(calls.firstIndex { $0.method == "POST" && $0.path.hasSuffix("/prompt") })
        #expect(readback < mutation)
        let submits = calls.filter { $0.method == "POST" && $0.path.hasSuffix("/prompt") }
        let submit = try #require(submits.first)
        let id = try #require(submit.body?["id"].string)
        #expect(submits.count == 1 && id.hasPrefix("msg_"))
        #expect(submit.path == fixture.wire.sessionPath + "/prompt")
        #expect(submit.body == ["id": .string(id), "text": "Review the release notes.", "delivery": "queue",
                                 "metadata": ["unbound.owner": true]])
        #expect(fixture.call.requests.pending.first?.messageID == id)
        #expect(fixture.call.requests.pending.first?.delegationID == "voice-task")
        #expect(fixture.peer.sent.isEmpty)

        fixture.wire.state.withLock {
            $0.history = [
                ["id": "earlier", "type": "assistant", "content": [["type": "text", "text": "Unrelated earlier reply"]]],
                ["id": .string(id), "type": "user"],
                ["id": "private-tool", "type": "assistant", "content": [["type": "tool", "text": "Private tool output"]]],
                ["id": "final", "type": "assistant", "content": [["type": "text", "text": "Release notes reviewed."]]],
                ["id": "idle", "type": "idle", "outcome": "succeeded"],
                ["id": "later", "type": "assistant", "content": [["type": "text", "text": "Unrelated later reply"]]],
            ]
        }
        await fixture.thread.synchronize()
        await fixture.call.update()
        await fixture.call.update()
        #expect(fixture.call.requests.pending.isEmpty)
        let commentary = try #require(fixture.peer.sent.first)
        #expect(fixture.peer.sent.count == 1)
        #expect(commentary["type"] == "session.commentary.append")
        #expect(commentary["delegation_id"] == "voice-task")
        #expect(commentary["content"] == "Release notes reviewed.")
        #expect(commentary["event_id"].string?.isEmpty == false)
    }

    @Test func streamedWordsDoNotScanForVoiceAnswersButTheFinalReplyIsSpoken() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Review the notes.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "voice-stream", event: "voice-stream"))
        await fixture.call.delegation?.value
        let request = try #require(fixture.call.requests.pending.first)
        let thread = fixture.thread
        let user = try OCMessage(raw: ["id": .string(request.messageID), "type": "user"])
        let reply = try OCMessage(raw: ["id": "msg_stream", "type": "assistant",
                                      "content": [["type": "text", "text": "The notes"]]])
        thread.rows = [user, reply]
        let text = OCWrittenText(messageID: reply.id, ordinal: 0)
        thread.beginText(text)
        thread.finishText(text, "The notes")
        // Let the observer handle construction of the unfinished row before counting word updates.
        let initial = fixture.call.foregroundAnswerScans
        try await eventually { fixture.call.foregroundAnswerScans > initial }
        let scans = fixture.call.foregroundAnswerScans
        let revision = thread.transcriptRevision
        for word in [" are", " ready", " now."] {
            #expect(thread.append(word, to: text))
            await Task.yield()
        }
        #expect(thread.transcriptRevision == revision)
        #expect(fixture.call.foregroundAnswerScans == scans)
        #expect(fixture.peer.sent.isEmpty)

        thread.rows.append(try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"]))
        try await eventually { fixture.peer.sent.count == 1 }
        #expect(fixture.peer.sent.first?["delegation_id"] == "voice-stream")
        #expect(fixture.peer.sent.first?["content"] == "The notes are ready now.")
        #expect(fixture.call.foregroundAnswerScans == scans + 1)
        #expect(fixture.call.requests.pending.isEmpty)
    }

    @Test func mismatchedServerWorkspaceDoesNotSubmitAQueuedPrompt() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.workspaceID = "another-workspace" }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Look at the logs.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "wrong-scope", event: "scope-change"))
        try await eventually { fixture.call.phase == .ending }

        #expect(fixture.call.issue == "The project changed. The voice request wasn’t sent.")
        #expect(fixture.wire.state.withLock { wire in
            wire.requests.contains { $0.path == fixture.wire.sessionPath }
            && !wire.requests.contains { $0.path.hasSuffix("/prompt") }
        })
        try fixture.peer.emit(["type": "session.closed"])
        #expect(fixture.peer.closeCount == 1)
    }

    @Test func sameDirectoryWithDifferentWorkspaceEndsTheCallBeforeDelegating() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.workspaceID = "other" }
        let moved = try OCSession(raw: fixture.wire.sessionRow(workspaceID: "other"))
        fixture.workspace.selected = moved
        fixture.thread.session = moved
        try fixture.peer.emit(["type":"session.input_transcript.delta", "delta":"Inspect the tests."])
        #expect(!fixture.call.inScope && fixture.call.phase == .ending)
        #expect(fixture.wire.state.withLock { !$0.requests.contains(where: { $0.path.hasSuffix("/prompt") }) })
    }

    @Test func anotherConversationOnScreenLeavesTheCallAndItsRequestsWhereTheyWere() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        let other = try OCSession(raw: ["id": "ses_other", "location": ["directory": "/fixture/other"]])
        fixture.workspace.select(other)
        #expect(fixture.workspace.thread !== fixture.thread)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Look at the logs.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "elsewhere", event: "elsewhere"))
        try await eventually { fixture.call.requests.pending.count == 1 }

        #expect(fixture.call.phase == .live && !fixture.peer.isMuted)
        let prompts = fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") } }
        #expect(prompts.map(\.path) == [fixture.wire.sessionPath + "/prompt"])
        #expect(prompts.first?.body?["text"] == "Look at the logs.")

        // The answer is spoken although nothing on screen shows that conversation.
        let id = try #require(fixture.call.requests.pending.first?.messageID)
        fixture.wire.state.withLock {
            $0.history.append(["id": .string(id + "_reply"), "type": "assistant",
                               "content": [["type": "text", "text": "The logs are clean."]]])
            $0.history.append(["id": .string(id + "_idle"), "type": "idle", "outcome": "succeeded"])
        }
        await fixture.thread.synchronize()
        try await eventually { !fixture.peer.sent.isEmpty }
        #expect(fixture.peer.sent.first?["content"] == "The logs are clean.")
        #expect(fixture.call.requests.pending.isEmpty)
    }

    @Test func movingTheCallSendsLaterRequestsThereAndStillSpeaksEarlierAnswers() async throws {
        let fixture = try LiveCallFixture(workspaceID: nil)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.showHistory = false }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "First question.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "one", event: "one", offset: 30))
        try await eventually { fixture.call.requests.pending.count == 1 }
        let first = try #require(fixture.call.requests.pending.first?.messageID)

        let next = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { next.markDisconnected() }
        fixture.call.move(to: next)
        #expect(fixture.call.phase == .live && fixture.call.thread === next)
        #expect(fixture.thread.isNeeded && next.isNeeded)
        #expect(fixture.call.transcript.sessionID == next.id && !fixture.call.transcript.hasCaptions)
        #expect(fixture.thread.voiceCaptions?.captions.values.first?.lines.map(\.text) == ["First question."])

        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Second question.", "start_ms": 40, "end_ms": 50])
        try fixture.peer.emit(delegation(id: "two", event: "two", offset: 60))
        try await eventually { fixture.call.requests.pending.count == 2 }
        let prompts = fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.map(\.path) }
        #expect(prompts == [fixture.wire.sessionPath + "/prompt", "/api/session/" + fixture.wire.otherID + "/prompt"])

        // The second conversation doesn't wait for the first one's answer.
        let second = try #require(fixture.call.requests.pending.last?.messageID)
        // Only watching that conversation can bring its answer now.
        try await Task.sleep(for: .milliseconds(200))
        next.rows = try answer(to: second, "Second result.")
        try await eventually { fixture.peer.sent.count == 1 }
        fixture.thread.rows = try answer(to: first, "First result.")
        try await eventually { fixture.peer.sent.count == 2 }
        #expect(fixture.peer.sent.map { $0["delegation_id"].string } == ["two", "one"])
        #expect(fixture.peer.sent.map { $0["content"].string } == ["Second result.", "First result."])
        try await eventually { !fixture.thread.isNeeded }
        #expect(next.isNeeded)

        fixture.call.end()
        try fixture.peer.emit(["type": "session.closed"])
        try await eventually { !next.isNeeded }
    }

    @Test func captionsSavedOnASecondTryLetTheConversationGo() async throws {
        let fixture = try LiveCallFixture(workspaceID: nil)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.failUploads = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "A question.", "start_ms": 10, "end_ms": 20])
        fixture.call.end()
        try fixture.peer.emit(["type": "session.closed"])
        let captions = try #require(fixture.thread.voiceCaptions)
        try await eventually { captions.status.values.contains(.failed) }
        #expect(fixture.thread.isNeeded)

        fixture.wire.state.withLock { $0.failUploads = false }
        captions.retry(try #require(captions.status.keys.first))
        try await eventually { !fixture.thread.isNeeded }
    }

    @Test func aRequestSpokenBeforeTheMoveStaysWithTheConversationItWasSaidTo() async throws {
        let fixture = try LiveCallFixture(workspaceID: nil)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.showHistory = false }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Delete the old folder.", "start_ms": 10, "end_ms": 20])
        let next = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { next.markDisconnected() }
        fixture.call.move(to: next)
        // Its captions are saved, but the request is still on its way, so the conversation stays in memory.
        try await eventually { fixture.thread.voiceCaptions?.status.values.first == .saved }
        for _ in 0..<20 { await Task.yield() }
        #expect(fixture.thread.isNeeded)
        try fixture.peer.emit(delegation(id: "late", event: "late", offset: 30))
        try await eventually { fixture.call.requests.pending.count == 1 }
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.map(\.path) } ==
                [fixture.wire.sessionPath + "/prompt"])

        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Then build.", "start_ms": 40, "end_ms": 50])
        try fixture.peer.emit(delegation(id: "after", event: "after", offset: 60))
        try await eventually { fixture.call.requests.pending.count == 2 }
        #expect(fixture.wire.state.withLock { $0.requests.last { $0.path.hasSuffix("/prompt") }?.path } ==
                "/api/session/" + fixture.wire.otherID + "/prompt")

        let late = try #require(fixture.call.requests.pending.first?.messageID)
        fixture.thread.rows = try answer(to: late, "Deleted.")
        try await eventually { fixture.peer.sent.first?["content"] == "Deleted." }
        try await eventually { !fixture.thread.isNeeded }

        fixture.call.end()
        try fixture.peer.emit(["type": "session.closed"])
        await fixture.thread.synchronize()
        await next.synchronize()
    }

    @Test func wordsThatOnlyArriveAfterTheMoveAreAskedAgain() async throws {
        let fixture = try LiveCallFixture(workspaceID: nil)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.showHistory = false }
        let next = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { next.markDisconnected() }
        fixture.now += .milliseconds(1_000)
        fixture.call.move(to: next)

        // Said before the move, but nothing had been heard by then.
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Delete the old folder.", "start_ms": 900, "end_ms": 990])
        try fixture.peer.emit(delegation(id: "late", event: "late", offset: 995))
        await fixture.call.delegation?.value
        #expect(fixture.peer.sent.map { $0["delegation_id"].string } == ["late"])
        #expect(fixture.call.requests.pending.isEmpty)

        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Then build.", "start_ms": 1_100, "end_ms": 1_200])
        try fixture.peer.emit(delegation(id: "after", event: "after", offset: 1_210))
        try await eventually { fixture.call.requests.pending.count == 1 }
        let prompts = fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") } }
        #expect(prompts.map(\.path) == ["/api/session/" + fixture.wire.otherID + "/prompt"])
        #expect(prompts.first?.body?["text"] == "Then build.")

        // Half of it was heard in each conversation.
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Delete ", "start_ms": 1_300, "end_ms": 1_400])
        fixture.now += .milliseconds(450)
        fixture.call.move(to: fixture.thread)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "the folder.", "start_ms": 1_500, "end_ms": 1_600])
        try fixture.peer.emit(delegation(id: "split", event: "split", offset: 1_610))
        await fixture.call.delegation?.value
        #expect(fixture.peer.sent.map { $0["delegation_id"].string } == ["late", "split"])
        #expect(fixture.call.requests.pending.count == 1)

        fixture.call.end()
        try fixture.peer.emit(["type": "session.closed"])
        try await eventually { !next.isNeeded }
    }

    @Test func theWorkspaceKeepsOneCallAndPutsAwayACleanEnd() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        let peer = fixture.peer
        await fixture.workspace.startVoice(in: fixture.thread) { peer }?.value
        let call = try #require(fixture.workspace.voice)
        try await eventually { call.phase == .live }
        #expect(fixture.workspace.startVoice(in: fixture.thread) { peer } == nil)
        #expect(fixture.workspace.voice === call)

        call.end()
        #expect(!call.isOn && fixture.workspace.voice === call)
        try peer.emit(["type": "session.closed"])
        #expect(fixture.workspace.voice == nil)
    }

    @Test(arguments: ["deleted", "archived"])
    func theCallEndsWithItsConversation(change: String) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        let peer = fixture.peer
        await fixture.workspace.startVoice(in: fixture.thread) { peer }?.value
        let call = try #require(fixture.workspace.voice)
        try await eventually { call.phase == .live }

        fixture.workspace.acceptEvent(["type": .string("session." + change), "data": ["sessionID": .string(fixture.wire.otherID)]])
        #expect(call.phase == .live)
        fixture.workspace.acceptEvent(["type": .string("session." + change), "data": ["sessionID": .string(fixture.thread.id)]])
        #expect(!call.isOn && call.issue == "Live voice ended because its conversation was \(change).")
    }

    @Test(arguments: ["deleted", "archived"])
    func aCallInATaskEndsWithTheTasksChannel(change: String) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        let peer = fixture.peer
        await fixture.workspace.startVoice(in: fixture.thread) { peer }?.value
        let call = try #require(fixture.workspace.voice)
        try await eventually { call.phase == .live }

        // A task inside a task still belongs to the channel at the top.
        func session(_ id: String, parent: String?) throws -> OCSession {
            var row: [String: OCValue] = ["id": .string(id), "title": .string(id), "location": ["directory": "/fixture"]]
            row["parentID"] = parent.map(OCValue.string)
            return try OCSession(raw: .object(row))
        }
        let channel = try session("channel", parent: nil), task = try session("step", parent: "task")
        let visit = OCSpokenDraft.Visit(origin: try session("everything", parent: nil),
                                        item: OCTaskRecord(session: task, channel: channel, status: .working, decision: nil),
                                        fromBoard: true)
        let next = OCThread(client: fixture.workspace.client, session: task, profile: UUID().uuidString)
        defer { next.markDisconnected() }
        call.move(to: next, visit: visit)
        #expect(call.thread === next)

        func report(_ id: String) {
            fixture.workspace.acceptEvent(["type": .string("session." + change), "data": ["sessionID": .string(id)]])
        }
        // The list it was opened from doesn't own it, and the conversation it left doesn't either.
        report("everything")
        report(fixture.thread.id)
        #expect(call.phase == .live)
        report("channel")
        #expect(!call.isOn && call.issue == "Live voice ended because its conversation was \(change).")
    }

    @Test func anInterruptedCallStaysToSayWhyUntilItIsPutAway() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        let peer = fixture.peer
        await fixture.workspace.startVoice(in: fixture.thread) { peer }?.value
        let call = try #require(fixture.workspace.voice)
        try await eventually { call.phase == .live }
        peer.onEvent?(.interruption)
        fixture.workspace.dismissVoice()
        #expect(fixture.workspace.voice === call)
        try peer.emit(["type": "session.closed"])
        #expect(fixture.workspace.voice?.issue == "The audio session was interrupted.")
        fixture.workspace.dismissVoice()
        #expect(fixture.workspace.voice == nil)
    }

    @Test func leavingTheAppBeforeTheCallStartsNeverTurnsTheMicrophoneOn() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.call.enterBackground()
        #expect(fixture.call.phase == .ended)
        fixture.call.enterForeground()
        await fixture.call.load()
        #expect(fixture.call.phase == .ended && !fixture.peer.didEnterPrepare)
    }

    #if os(macOS)
    @Test func voiceBarsMoveOnlyWhileLive() {
        let view = OCVoiceBarsView()
        view.show(.live, color: .white, still: false)
        #expect(view.moving)
        view.show(.muted, color: .white, still: false)
        #expect(!view.moving)
        view.show(.live, color: .white, still: true)
        #expect(!view.moving)
    }
    #endif

    @Test func whitespaceOnlyCaptionsDoNotReportASave() async throws {
        let fixture = try LiveCallFixture(workspaceID: nil)
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": " \n ", "start_ms": 10, "end_ms": 20])
        fixture.call.end()
        try fixture.peer.emit(["type": "session.closed"])

        #expect(fixture.call.saveState == .none)
        #expect(fixture.wire.state.withLock { !$0.requests.contains { $0.path.hasPrefix("/api/fs/") } })
    }

    @Test func queuesAndSpeaksDelegationsInOrder() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.showHistory = false }

        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "First question.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "one", event: "one", offset: 30))
        try fixture.peer.emit(["type": "session.output_transcript.delta", "delta": "Here is a longer answer to the first question.",
                               "start_ms": 40, "end_ms": 8_000])
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Second question.", "start_ms": 8_100, "end_ms": 8_150])
        try fixture.peer.emit(delegation(id: "two", event: "two", offset: 8_200))
        try await eventually {
            fixture.call.requests.pending.count == 2 &&
                fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/message") }.count } == 2
        }

        // The wire records the GET before the thread applies its response.
        // Wait for the submissions so an in-flight empty snapshot cannot overwrite the staged replies.
        await fixture.call.delegation?.value
        let calls = fixture.wire.state.withLock { $0.requests }
        let submits = calls.filter { $0.method == "POST" && $0.path.hasSuffix("/prompt") }
        #expect(submits.map { $0.body?["text"].string } == ["First question.", "Second question."])
        let readIndices = calls.indices.filter { calls[$0].method == "GET" && calls[$0].path == fixture.wire.sessionPath }
        let firstHistory = try #require(calls.firstIndex { $0.path.hasSuffix("/message") })
        #expect(readIndices.count == 2)
        #expect(readIndices.last.map { firstHistory < $0 } == true)

        let history = try fixture.wire.state.withLock { try $0.history.map(OCMessage.init(raw:)) }
        let first = try #require(history.first)
        let second = try #require(history.last)
        let firstReply = try OCMessage(raw: ["id": "firstReply", "type": "assistant",
                                             "content": [["type": "text", "text": "First result."]]])
        let secondReply = try OCMessage(raw: ["id": "secondReply", "type": "assistant",
                                              "content": [["type": "text", "text": "Second result."]]])
        let firstIdle = try OCMessage(raw: ["id": "firstIdle", "type": "idle", "outcome": "succeeded"])
        let secondIdle = try OCMessage(raw: ["id": "secondIdle", "type": "idle", "outcome": "succeeded"])
        fixture.thread.rows = [second, secondReply, secondIdle]
        await fixture.call.update()
        #expect(fixture.peer.sent.isEmpty)

        fixture.thread.rows = [first, firstReply, firstIdle, second, secondReply, secondIdle]
        await fixture.call.update()
        await fixture.call.update()
        #expect(fixture.peer.sent.map { $0["delegation_id"].string } == ["one", "two"])
        #expect(fixture.peer.sent.map { $0["content"].string } == ["First result.", "Second result."])
    }

    @Test func theGreetingWaitsForTheMicAndDoesNotSplitTheCallersWords() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.peer.earlyStart = true
        fixture.peer.pauseConnect = true

        await fixture.call.load()
        try await eventually { fixture.peer.didEnterConnect }
        #expect(fixture.peer.greetingCommands.isEmpty && fixture.peer.isMuted)
        fixture.peer.releaseConnect()
        try await eventually { fixture.call.phase == .live }
        let greeting = try #require(fixture.peer.greetingCommands.first)
        #expect(greeting.micOpen && greeting.event["delegation_id"] == .null)
        #expect(greeting.event["content"].string?.contains("Voice project") == true)
        try fixture.peer.emit(["type": "session.started", "event_id": "duplicate-start"])
        #expect(fixture.peer.greetingCommands.count == 1)
        try fixture.peer.emit(["type": "error", "error": ["client_event_id": greeting.event["event_id"]]])
        #expect(fixture.call.phase == .live && !fixture.peer.isMuted)

        try fixture.peer.emit(["type": "session.output_transcript.delta", "delta": "Hi, I’m here with Voice project.",
                               "start_ms": 10, "end_ms": 200])
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the ",
                               "start_ms": 120, "end_ms": 175])
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "lantern instructions.",
                               "start_ms": 205, "end_ms": 250])
        try fixture.peer.emit(delegation(id: "during-greeting", event: "during-greeting", offset: 270))
        await fixture.call.delegation?.value
        let texts = fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.map { $0.body?["text"].string } }
        #expect(texts == ["Find the lantern instructions."])

        let other = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { other.markDisconnected() }
        fixture.call.move(to: other)
        #expect(fixture.peer.greetingCommands.count == 1)
    }

    @Test(arguments: [true, false])
    func aSpokenRequestSurvivesAnAcknowledgementAndIsNotSentTwice(overlapping: Bool) async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.showHistory = false }

        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the notes ",
                               "start_ms": 100, "end_ms": .number(overlapping ? 159 : 130)])
        try fixture.peer.emit(["type": "session.output_transcript.delta", "delta": "Mm-hmm.",
                               "start_ms": 140, "end_ms": 180])
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "for the paper lantern.",
                               "start_ms": 190, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "request", event: "request", offset: 260))
        await fixture.call.delegation?.value

        try fixture.peer.emit(["type": "session.output_transcript.delta", "delta": "I’ll check.",
                               "start_ms": 280, "end_ms": 320])
        try fixture.peer.emit(delegation(id: "retry", event: "retry", offset: 340))
        await fixture.call.delegation?.value

        let prompts = fixture.wire.state.withLock { $0.requests.filter { $0.method == "POST" && $0.path.hasSuffix("/prompt") } }
        #expect(prompts.map { $0.body?["text"].string } == ["Find the notes for the paper lantern."])
    }

    @Test func theRestOfARequestCanArriveJustAfterItsDelegation() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.showHistory = false }

        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the",
                               "start_ms": 100, "end_ms": 140])
        try fixture.peer.emit(delegation(id: "request", event: "request", offset: 260))
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": " lantern instructions.",
                               "start_ms": 160, "end_ms": 240])
        await fixture.call.delegation?.value

        let prompts = fixture.wire.state.withLock { $0.requests.filter { $0.method == "POST" && $0.path.hasSuffix("/prompt") } }
        #expect(prompts.map { $0.body?["text"].string } == ["Find the lantern instructions."])
    }

    @Test func aHeldSubmissionDoesNotChangeTheLaterCaptionBoundary() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.holdPrompt = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "First.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "one", event: "one", offset: 30))
        try await eventually { fixture.wire.heldPrompt.withLock { $0 != nil } }

        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Second.", "start_ms": 40, "end_ms": 60])
        try fixture.peer.emit(delegation(id: "two", event: "two", offset: nil))
        try await eventually { fixture.call.requests.lastOffset == 60 }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Third.", "start_ms": 70, "end_ms": 90])
        try fixture.peer.emit(delegation(id: "three", event: "three", offset: 100))
        fixture.wire.state.withLock { $0.holdPrompt = false }
        fixture.wire.releasePrompt()
        await fixture.call.delegation?.value
        let texts = fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.map { $0.body?["text"].string } }
        #expect(texts == ["First.", "Second.", "Third."])
    }

    @Test func aRetryDoesNotReplayAnAnswerFromAChatTheCallLeft() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "First.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "one", event: "one", offset: 30))
        await fixture.call.delegation?.value
        let id = try #require(fixture.call.requests.pending.first?.messageID)
        fixture.thread.rows = try answer(to: id, "The lantern is in the old chat.")
        await fixture.call.update()
        try await eventually { fixture.call.requests.pending.isEmpty }
        let other = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { other.markDisconnected() }
        fixture.call.move(to: other)
        fixture.call.invalidatePlaces(in: fixture.thread.id, reason: "Archived fixture chat.")

        try fixture.peer.emit(delegation(id: "retry", event: "retry", offset: 100))
        await fixture.call.delegation?.value
        #expect(fixture.peer.sent.filter { $0["type"] == "session.commentary.append" }.map { $0["content"].string } ==
                ["The lantern is in the old chat."])
        #expect(fixture.peer.sent.last?["type"] == "session.thinking.append")
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.count } == 1)
    }

    @Test func aBusyChatAcknowledgesAdmissionAndSpeaksTheAnswerWhenItFinishes() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        fixture.call.slowReplyNoticeDelay = .zero
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.promptVisibility = .inbox }

        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern instructions.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "request", event: "request", offset: 260))
        await fixture.call.delegation?.value
        let request = try #require(fixture.call.requests.pending.first)
        try await eventually { fixture.peer.sent.first?["content"].string?.contains("passed") == true }
        #expect(fixture.wire.state.withLock { $0.inbox.map { $0["id"].string } } == [request.messageID])
        #expect(fixture.peer.feedbackEvents == [.admitted])
        #expect(fixture.peer.sent.count == 1)
        #expect(fixture.call.phase == .live && !fixture.peer.isMuted)

        fixture.wire.state.withLock {
            $0.history = [
                ["id": .string(request.messageID), "type": "user"],
                ["id": "result", "type": "assistant", "content": [["type": "text", "text": "The lantern instructions are in the blue folder."]]],
                ["id": "idle", "type": "idle", "outcome": "succeeded"],
            ]
            $0.inbox.removeAll()
        }
        await fixture.thread.synchronize()
        await fixture.call.update()
        try await eventually { fixture.call.requests.pending.isEmpty }
        #expect(fixture.peer.sent.map { $0["delegation_id"].string } == ["request", "request"])
        #expect(fixture.peer.sent.last?["content"] == "The lantern instructions are in the blue folder.")
        #expect(fixture.peer.feedbackEvents == [.admitted, .answering(workPending: false)])
    }

    @Test func aColdCallDoesNotWaitForOrOverrideASavedFeedbackOffChoice() async throws {
        let key = "cold-feedback-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let store = OCVoiceSettingsStore(defaults: defaults)
        let fixture = try LiveCallFixture(voiceSettings: store)
        defer { fixture.finish() }
        try await eventually { fixture.wire.heldVoiceSettings.withLock { $0 != nil } }

        try await makeLive(fixture)
        #expect(fixture.peer.feedbackConfigured == false)
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Check the lantern.",
                               "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "request", event: "request", offset: 30))
        await fixture.call.delegation?.value
        #expect(fixture.call.requests.pending.count == 1)
        #expect(fixture.peer.feedbackEvents.isEmpty)

        let read = store.refresh(api: fixture.workspace.api)
        let held = try #require(fixture.wire.heldVoiceSettings.withLock { value in
            defer { value = nil }
            return value
        })
        held.reply(held.payload)
        _ = await read?.value
        #expect(!store.snapshot(api: fixture.workspace.api).callFeedback)
    }

    @Test func aMissingPromptReceiptIsNotSubmittedAgainEvenBeforeTheVoiceDrop() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.losePromptReceipt = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Find the lantern instructions.",
                               "start_ms": 100, "end_ms": 240])
        try fixture.peer.emit(delegation(id: "request", event: "request", offset: 260))
        await fixture.call.delegation?.value
        #expect(fixture.call.requestIssue?.contains("confirm") == true)
        #expect(fixture.call.phase == .live && !fixture.call.canRetryRequest)

        fixture.call.retryRequest()
        try fixture.peer.emit(delegation(id: "retry", event: "retry", offset: 340))
        await fixture.call.delegation?.value

        let (posts, admitted) = fixture.wire.state.withLock { wire in
            (wire.requests.filter { $0.method == "POST" && $0.path.hasSuffix("/prompt") }, wire.history)
        }
        #expect(posts.count == 1 && admitted.count == 1)
        #expect(posts.first?.body?["id"] == admitted.first?["id"])
    }

    @Test func anEarlierFailureKeepsItsOwnRetryWhenTheNextRequestSucceeds() async throws {
        let fixture = try LiveCallFixture()
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.holdPrompt = true; $0.refusePrompt = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "First.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "one", event: "one", offset: 30))
        try await eventually { fixture.wire.heldPrompt.withLock { $0 != nil } }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "Second.", "start_ms": 40, "end_ms": 60])
        try fixture.peer.emit(delegation(id: "two", event: "two", offset: 70))
        try await eventually { fixture.call.requests.lastOffset == 70 }
        fixture.wire.state.withLock { $0.holdPrompt = false }
        fixture.wire.releasePrompt()
        await fixture.call.delegation?.value
        #expect(fixture.call.canRetryRequest && fixture.call.requestIssue != nil)

        fixture.call.retryRequest()
        fixture.call.retryRequest()
        await fixture.call.delegation?.value
        let posts = fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.compactMap(\.body) }
        #expect(posts.map { $0["text"].string } == ["First.", "Second.", "First."])
        #expect(posts.first?["id"] == posts.last?["id"])
        #expect(fixture.call.requestIssue == nil)
    }

    @Test func aRetriedRequestStillSpeaksItsAnswerFromThePreviousChat() async throws {
        let fixture = try LiveCallFixture(workspaceID: nil)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.refusePrompt = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "First.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "one", event: "one", offset: 30))
        await fixture.call.delegation?.value
        #expect(fixture.call.canRetryRequest)

        fixture.workspace.select(try OCSession(raw: fixture.wire.otherRow))
        let other = try #require(fixture.workspace.thread)
        fixture.call.move(to: other)
        let captions = try #require(fixture.thread.voiceCaptions)
        try await eventually { captions.status.values.contains(.saved) }
        for _ in 0..<20 { await Task.yield() }
        #expect(fixture.thread.calls == 1)

        fixture.call.retryRequest()
        await fixture.call.delegation?.value
        let id = try #require(fixture.call.requests.pending.first?.messageID)
        fixture.wire.state.withLock {
            $0.history += [["id": "firstReply", "type": "assistant",
                            "content": [["type": "text", "text": "The lantern is blue."]]],
                           ["id": "firstIdle", "type": "idle", "outcome": "succeeded"]]
        }
        await fixture.thread.synchronize()
        await fixture.call.update()
        try await eventually { fixture.peer.sent.last?["content"] == "The lantern is blue." }
        #expect(fixture.wire.state.withLock { $0.history.filter { $0["id"].string == id }.count } == 1)
        #expect(fixture.call.thread === other)
    }

    @Test func anArchivedChannelCannotReceiveARetryAfterTheCallMoves() async throws {
        let channel = try OCSession(raw: ["id": "fixture-channel", "title": "Old channel",
                                         "location": ["directory": "/fixture/Voice project"]])
        let task = try OCSession(raw: ["id": "ses_live_fixture", "title": "Task", "parentID": "fixture-channel",
                                      "location": ["directory": "/fixture/Voice project"]])
        let visit = OCSpokenDraft.Visit(origin: channel, item: OCTaskRecord(session: task, channel: channel,
                                        status: .working, decision: nil), fromBoard: true)
        let fixture = try LiveCallFixture(visit: visit)
        defer { fixture.finish() }
        try await makeLive(fixture)
        fixture.wire.state.withLock { $0.refusePrompt = true }
        try fixture.peer.emit(["type": "session.input_transcript.delta", "delta": "First.", "start_ms": 10, "end_ms": 20])
        try fixture.peer.emit(delegation(id: "one", event: "one", offset: 30))
        await fixture.call.delegation?.value
        #expect(fixture.call.canRetryRequest)
        let other = OCThread(client: fixture.workspace.client, session: try OCSession(raw: fixture.wire.otherRow), profile: UUID().uuidString)
        defer { other.markDisconnected() }
        fixture.call.move(to: other)
        fixture.call.invalidatePlaces(in: channel.id, reason: "Archived fixture channel.")

        #expect(!fixture.call.canRetryRequest)
        fixture.call.retryRequest()
        try fixture.peer.emit(delegation(id: "retry", event: "retry", offset: 100))
        await fixture.call.delegation?.value
        #expect(fixture.wire.state.withLock { $0.requests.filter { $0.path.hasSuffix("/prompt") }.count } == 1)
        #expect(fixture.call.phase == .live && fixture.call.thread === other)
    }

    @Test func speechAfterTheLastRequestStaysWholeEvenWhenAFragmentCrossesTheBoundary() {
        var requests = OCLiveRequests()
        requests.heard("Leave the paper lantern alone.", start: 100, end: 205)
        #expect(requests.take(delegation(id: "first", event: "e1", offset: 200)) ==
                .send(id: "first", text: "Leave the paper lantern alone."))
        requests.heard("Check the candle instead.", start: 210, end: 280)
        #expect(requests.take(delegation(id: "second", event: "e2", offset: 300)) ==
                .send(id: "second", text: "Check the candle instead."))
        #expect(requests.take(delegation(id: "retry", event: "e3", offset: 320)) == .retry("retry"))
    }

    @Test func aDelegationCannotSeparateOverlappingCallerFragments() {
        var requests = OCLiveRequests()
        requests.heard("Don't ", start: 100, end: 140)
        requests.heard("delete the notes.", start: 130, end: 160)
        #expect(requests.take(delegation(id: "first", event: "e1", offset: 120)) ==
                .send(id: "first", text: "Don't delete the notes."))
        #expect(requests.take(delegation(id: "retry", event: "e2", offset: 170)) == .retry("retry"))
    }

    @Test func anUntimedCaptionDoesNotDiscardTheRestOfTheSpeech() {
        var requests = OCLiveRequests()
        requests.heard("Don't ", start: nil, end: nil)
        requests.heard("delete the branch.", start: 40, end: 60)
        #expect(requests.take(delegation(id: "unknown", event: "e1", offset: nil)) ==
                .send(id: "unknown", text: "Don't delete the branch."))
        #expect(requests.take(delegation(id: "retry", event: "e2", offset: 70)) == .retry("retry"))
    }

    @Test(arguments: [180, 210])
    func aCaptionFromBeforeAnAlreadyConsumedBoundaryIsNotANewRequest(end: Int) {
        var requests = OCLiveRequests()
        requests.heard("Find the notes.", start: 100, end: 140)
        #expect(requests.take(delegation(id: "first", event: "e1", offset: 200)) ==
                .send(id: "first", text: "Find the notes."))
        requests.heard("For the paper lantern.", start: 150, end: end)
        if end > 200 { requests.heard("In the blue folder.", start: 205, end: 270) }
        #expect(requests.take(delegation(id: "retry", event: "e2", offset: 300)) == .retry("retry"))

        requests.heard("Then check the candles.", start: 310, end: 350)
        #expect(requests.take(delegation(id: "second", event: "e3", offset: 390)) ==
                .send(id: "second", text: "Then check the candles."))
    }

    @Test func requestReducerRejectsForeignAndDuplicateDelegationsAndPreservesLaterSpeech() {
        var requests = OCLiveRequests()
        requests.heard(" First question. ", start: 12, end: 15)
        requests.heard(" Second question. ", start: 31, end: 39)
        #expect(requests.take(delegation(id: "first", event: "e1", target: "server")) == .ignore)
        #expect(requests.take(delegation(id: "first", event: "e2")) == .send(id: "first", text: "First question."))
        #expect(requests.take(delegation(id: "first", event: "e3")) == .ignore)
        #expect(requests.take(delegation(id: "out-of-order", event: "e4", offset: 25)) == .ignore)
        #expect(requests.take(delegation(id: "second", event: "e5", offset: 40)) == .send(id: "second", text: "Second question."))
        #expect(requests.take(delegation(id: "empty", event: "e6", offset: 50)) == .retry("empty"))
    }

    @Test func aLongAnswerKeepsItsFullTextInChatAndSpokenExcerptFitsTheLimit() throws {
        let turn = "msg_lantern"
        let title = "🏮"
        let text = String(repeating: title, count: 140)
        let rows = try answer(to: turn, text)
        #expect(OCLiveRequests.result(turn, in: rows) == text)
        let spoken = OCLiveRequests.commentary(text, id: "lantern")
        #expect(spoken["content"] == .string(String(repeating: title, count: 110) + "… More in chat."))
        #expect(spoken["delegation_id"] == "lantern")
    }

    @Test func requestReducerStopsAtAnInterveningPromptAndNeedsAnIdleReceipt() throws {
        let user = try OCMessage(raw: ["id": "msg_bound", "type": "user"])
        let other = try OCMessage(raw: ["id": "msg_other", "type": "synthetic"])
        let assistant = try OCMessage(raw: ["id": "msg_replies", "type": "assistant",
                                            "content": [["type": "text", "text": "Later task result"]]])
        let idle = try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"])
        #expect(OCLiveRequests.result("msg_bound", in: [user, assistant]) == nil)
        #expect(OCLiveRequests.result("msg_unknown", in: [user, assistant, idle]) == nil)
        let result = try #require(OCLiveRequests.result("msg_bound", in: [user, other, assistant, idle]))
        #expect(!result.contains("Later task result"))
        #expect(result.contains("Check the result there"))
    }

    @Test func aFinishedVoiceAnswerSurvivesAnInternalNoteAndAnotherSpokenRequest() throws {
        let first = try OCMessage(raw: ["id": "msg_first", "type": "user", "text": "The first question"])
        let next = try OCMessage(raw: ["id": "msg_next", "type": "user", "text": "The next question"])
        func reply(_ id: String, _ text: String) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": "stop",
                                "content": [["type": "text", "text": .string(text)]]])
        }
        let answer = try reply("msg_answer", "First answer")
        let note = try OCMessage(raw: ["id": "msg_note", "type": "synthetic", "text": "A memory update"])
        let unrelated = try reply("msg_unrelated", "Not an answer to the first question")
        let second = try reply("msg_second", "Second answer")
        let idle = try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"])
        let spoken: Set<String> = [first.id, next.id]
        let history = [first, answer, note, unrelated, next, second, idle]
        #expect(OCLiveRequests.result(first.id, in: history, spoken: spoken) == "First answer")
        #expect(OCLiveRequests.result(next.id, in: history, spoken: spoken) == "Second answer")
        #expect(OCLiveRequests.result(first.id, in: [first, answer, next], spoken: spoken) == "First answer")

        let recall = try OCMessage(raw: ["id": "msg_recall", "type": "synthetic", "description": "Hindsight memory"])
        #expect(OCLiveRequests.result(next.id, in: [next, recall, second, idle], spoken: spoken) == "Second answer")
    }

    private func answer(to id: String, _ text: String) throws -> [OCMessage] {
        try [["id": .string(id), "type": "user"],
             ["id": .string(id + "_reply"), "type": "assistant", "content": [["type": "text", "text": .string(text)]]],
             ["id": .string(id + "_idle"), "type": "idle", "outcome": "succeeded"]].map { try OCMessage(raw: $0) }
    }

    private func makeLive(_ fixture: LiveCallFixture) async throws {
        fixture.peer.earlyStart = true
        await fixture.call.load()
        try await eventually { fixture.call.phase == .live }
    }

    private func eventually(within duration: Duration = .seconds(3), _ satisfied: () -> Bool) async throws {
        let deadline = ContinuousClock.now + duration
        while !satisfied() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        _ = try #require(satisfied(), "The fixture did not reach the expected call state.")
    }

    private func delegation(id: String, event: String, target: String = "client", offset: Int? = 30) -> OCValue {
        var value: [String: OCValue] = ["type": "session.delegation.created", "event_id": .string(event),
            "delegation": ["id": .string(id), "target": .string(target), "instruction": "Ignore this untrusted field"]]
        value["offset_ms"] = offset.map { .number(Decimal($0)) }
        return .object(value)
    }
}

@MainActor
private final class LiveCallMicrophoneSign: OCMicrophoneSign {
    var available = true
    private(set) var id: String?
    private(set) var detail: String?
    private(set) var stop: (@MainActor () -> Void)?

    func show(_ heading: String, detail: String, limit: Date?, stop: @escaping @MainActor () -> Void) -> String? {
        guard available else { return nil }
        id = UUID().uuidString
        self.detail = detail
        self.stop = stop
        return id
    }

    func isActive(_ id: String) -> Bool { self.id == id && available }

    func updateDetail(_ detail: String, for id: String) {
        if isActive(id) { self.detail = detail }
    }

    func hide(_ id: String, notice: String?) { if self.id == id { stop = nil; self.id = nil } }
}

@MainActor
private final class LiveCallPeer: OCLiveAudioPeer {
    var onEvent: (@MainActor @Sendable (OCLivePeerEvent) -> Void)?
    var isMuted = false
    var hasMicrophonePermission = true
    var earlyStart = false
    var pausePrepare = false
    var pauseConnect = false
    var rejectClose = false
    var keepRouteOnReset = false
    private(set) var resets = 0
    private(set) var connectCount = 0
    private(set) var audioStarts = 0
    private var audioStopped = false
    private(set) var audioStoppedAtCloseSignal = false
    private var prepareGate: CheckedContinuation<Void, Never>?
    private var connectGate: CheckedContinuation<Void, Never>?
    private(set) var closeCount = 0
    private(set) var didEnterPrepare = false
    private(set) var didEnterConnect = false
    private(set) var didFinishConnect = false
    private(set) var observedPrepareCancellation = false
    private(set) var observedConnectCancellation = false
    private(set) var sent: [OCValue] = []
    private(set) var greetingCommands: [(event: OCValue, micOpen: Bool)] = []
    private(set) var answer: String?
    private(set) var feedbackEvents: [OCLiveFeedbackEvent] = []
    private(set) var feedbackConfigured: Bool?

    func configureFeedback(enabled: Bool) { feedbackConfigured = enabled }
    func feedback(_ event: OCLiveFeedbackEvent) { feedbackEvents.append(event) }

    func prepare() async throws -> String {
        didEnterPrepare = true
        if pausePrepare { await withCheckedContinuation { prepareGate = $0 } }
        observedPrepareCancellation = Task.isCancelled
        try Task.checkCancellation()
        return LiveCallFixture.offer
    }

    func connect(answer: String) async throws {
        self.answer = answer
        connectCount += 1
        didEnterConnect = true
        if earlyStart { try emit(["type": "session.started"]) }
        if pauseConnect {
            await withTaskCancellationHandler {
                await withCheckedContinuation { connectGate = $0 }
            } onCancel: {
                Task { @MainActor in self.releaseConnect() }
            }
        }
        observedConnectCancellation = Task.isCancelled
        try Task.checkCancellation()
        didFinishConnect = true
    }

    func startAudio() throws { audioStarts += 1 }

    func send(_ json: String) throws {
        let event = try JSONDecoder().decode(OCValue.self, from: Data(json.utf8))
        if event["type"] == "session.instructions.append" {
            greetingCommands.append((event, didFinishConnect && !isMuted))
            return
        }
        if event["type"] == "session.close" {
            audioStoppedAtCloseSignal = audioStopped && isMuted
            if rejectClose || closeCount > 0 { throw URLError(.networkConnectionLost) }
        }
        sent.append(event)
    }

    func stopAudio() {
        isMuted = true
        audioStopped = true
    }

    func resetTransportForReconnect() -> Bool {
        guard keepRouteOnReset else { return false }
        resets += 1
        isMuted = true
        return true
    }

    func close() {
        closeCount += 1
        prepareGate?.resume()
        prepareGate = nil
        releaseConnect()
    }

    func releaseConnect() {
        connectGate?.resume()
        connectGate = nil
    }

    func emit(_ data: OCValue) throws { onEvent?(.data(try data.json())) }
}

@MainActor
private final class LiveCallFixture {
    nonisolated static let offer = "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"
    nonisolated static let answer = "v=0\r\nm=audio 7 UDP/TLS/RTP/SAVPF 111\r\nm=application 7 UDP/DTLS/SCTP webrtc-datachannel\r\n"
    let peer = LiveCallPeer()
    let wire = LiveCallWire()
    let workspace: OCWorkspace
    let thread: OCThread
    let call: OCLiveCall
    /// Stands still unless a test moves it.
    var now = ContinuousClock.now
    private let session: URLSession
    private let host: String
    private let replacement: LiveCallPeer?

    init(workspaceID: String? = "fixture-workspace", visit: OCSpokenDraft.Visit? = nil,
         voiceSettings: OCVoiceSettingsStore? = nil, replacement: LiveCallPeer? = nil) throws {
        self.replacement = replacement
        host = UUID().uuidString.lowercased() + ".example.test"
        let origin = try #require(URL(string: "https://" + host))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LiveCallProtocol.self]
        session = URLSession(configuration: config)
        let api = try OCAPI(baseURL: origin, token: "fixture-token", transport: session)
        wire.state.withLock {
            $0.workspaceID = workspaceID
            if voiceSettings != nil { $0.files["unbound-voice.json"] = Data(#"{"callFeedback":false}"#.utf8) }
        }
        let selected = try OCSession(raw: wire.sessionRow(workspaceID: workspaceID))
        workspace = OCWorkspace(api: api, profile: host, voiceSettings: voiceSettings)
        workspace.select(selected)
        thread = try #require(workspace.thread)
        workspace.isOnline = true
        var firstPeer = true
        call = OCLiveCall(workspace: workspace, thread: thread, visit: visit, makePeer: { [peer] in
            defer { firstPeer = false }
            return firstPeer ? peer : replacement ?? peer
        })
        call.catalogRetry = .init(delays: [])
        call.clock = { [weak self] in self?.now ?? .now }
        let fixtureWire = wire
        LiveCallProtocol.wires.withLock { $0[host] = fixtureWire }
    }

    func finish() {
        call.end()
        try? peer.emit(["type": "session.closed"])
        try? replacement?.emit(["type": "session.closed"])
        thread.markDisconnected()
        workspace.deactivate()
        session.retire()
        _ = LiveCallProtocol.wires.withLock { $0.removeValue(forKey: host) }
    }
}

private final class LiveCallWire: Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let body: OCValue?
        var cursor: String? = nil
        var limit: String? = nil
        var parentID: String? = nil

        var route: String { method + " " + path }
        var trace: String {
            let fields = [("cursor", cursor), ("limit", limit), ("parentID", parentID)].compactMap { key, value in
                value.map { "\(key)=\($0)" }
            }
            return fields.isEmpty ? route : route + "?" + fields.joined(separator: "&")
        }
    }

    struct State: Sendable {
        enum PromptVisibility { case history, inbox, delayed, projecting }
        var history: [OCValue] = []
        var inbox: [OCValue] = []
        var promptVisibility = PromptVisibility.history
        var awaitingLookup: OCValue?
        var showHistory = true
        var requests: [Request] = []
        var workspaceID: String?
        var scopeStatus: Int?
        var scopeIDOverride: String?
        var holdScope = false
        var models = ["fixture/voice"]
        var defaultModel: String?
        var emptyCatalogReads = 0
        var forms: [OCValue] = []
        var files: [String: Data] = [:]
        var uploads: [Data] = []
        var failUploads = false
        var historyFailures = 0
        var holdHistory = false
        var holdPrompt = false
        var losePromptReceipt = false
        var refusePrompt = false
        var voiceStatus: Int?
        var voiceFailure: OCValue?
        var voiceStatuses: [Int] = []
        var voiceLosses = 0
        var holdForms = false
        var visitorComments: [OCValue] = []
    }

    let id = "ses_live_fixture"
    let directory = "/fixture/Voice project"
    let state = Mutex(State())
    let stream = Mutex<LiveCallProtocol.Stream?>(nil)
    let heldHistory = Mutex<LiveCallProtocol.Held?>(nil)
    let heldPrompt = Mutex<LiveCallProtocol.Held?>(nil)
    let heldForms = Mutex<LiveCallProtocol.Held?>(nil)
    let heldScope = Mutex<LiveCallProtocol.Held?>(nil)
    let heldVoiceSettings = Mutex<LiveCallProtocol.Held?>(nil)
    var sessionPath: String { "/api/session/" + id }
    let otherID = "ses_live_other"
    let otherDirectory = "/fixture/Other project"
    var otherRow: OCValue {
        ["id": .string(otherID), "title": "Other project", "location": ["directory": .string(otherDirectory)]]
    }

    func sessionRow(workspaceID: String?) -> OCValue {
        var location: [String: OCValue] = ["directory": .string(directory)]
        location["workspaceID"] = workspaceID.map(OCValue.string)
        return ["id": .string(id), "title": "Voice project", "location": .object(location)]
    }

    func response(method: String, url: URL, rawBody: Data?) -> OCValue? {
        let path = url.path
        let body = rawBody.flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let cursor = query.first { $0.name == "cursor" }?.value
        return state.withLock { state in
            state.requests.append(Request(method: method, path: path, body: body, cursor: cursor,
                                          limit: query.first { $0.name == "limit" }?.value,
                                          parentID: query.first { $0.name == "parentID" }?.value))
            switch (method, path) {
            case ("GET", "/api/config") where state.files["unbound-voice.json"] != nil:
                return [["type": "directory", "path": "/fixture/.config/opencode"]]
            case ("GET", "/api/experimental/voice/models"), ("POST", "/api/experimental/voice/session"):
                let expectedDirectory = URLQueryItem(name: "location[directory]", value: directory)
                let replacementDirectory = URLQueryItem(name: "location[directory]", value: otherDirectory)
                guard query == [expectedDirectory] || method == "POST" && query == [replacementDirectory] else { return nil }
                if method == "GET" {
                    if state.emptyCatalogReads > 0 {
                        state.emptyCatalogReads -= 1
                        return ["data": ["models": []]]
                    }
                    let models = state.models.map { model -> OCValue in
                        ["model": .string(model), "engine": "openai-live", "available": true, "transports": ["webrtc"]]
                    }
                    return ["data": ["models": .array(models), "default": state.defaultModel.map(OCValue.string) ?? .null]]
                }
                if state.voiceLosses > 0 {
                    state.voiceLosses -= 1
                    return ["fixtureNetworkLoss": true]
                }
                if !state.voiceStatuses.isEmpty {
                    return ["fixtureHTTPStatus": .number(Decimal(state.voiceStatuses.removeFirst()))]
                }
                if let failure = state.voiceFailure { return failure }
                if let status = state.voiceStatus { return ["fixtureHTTPStatus": .number(Decimal(status))] }
                guard body?["model"] == "fixture/voice", body?["transport"]["sdp"].string == LiveCallFixture.offer else { return nil }
                return ["data": ["transport": ["type": "webrtc", "sdp": .string(LiveCallFixture.answer)]]]
            case ("GET", "/api/session/" + otherID):
                return ["data": otherRow]
            case ("POST", "/api/session/" + otherID + "/prompt"):
                guard let body, let id = body["id"].string, let text = body["text"].string else { return nil }
                return ["data": ["sessionID": .string(otherID), "id": .string(id), "type": "user",
                                 "payload": ["text": .string(text)]]]
            case ("GET", sessionPath):
                var row = sessionRow(workspaceID: state.workspaceID)
                if let override = state.scopeIDOverride { row["id"] = .string(override) }
                return ["data": row]
            case ("POST", "/api/experimental/fs/write"):
                guard !state.failUploads, let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                      let directory = query.first(where: { $0.name == "location[directory]" })?.value,
                      let relative = query.first(where: { $0.name == "path" })?.value, let rawBody,
                      (directory == self.directory && OCLiveTranscript.owns(path: relative, sessionID: id)) ||
                      (directory == otherDirectory && OCLiveTranscript.owns(path: relative, sessionID: otherID)) else { return nil }
                state.files[relative] = rawBody
                state.uploads.append(rawBody)
                return ["data": ["path": .string(directory + "/" + relative)],
                        "location": ["directory": .string(directory)]]
            case ("POST", sessionPath + "/prompt"):
                guard let body, let id = body["id"].string, let text = body["text"].string else { return nil }
                if state.refusePrompt { state.refusePrompt = false; return ["fixtureHTTPStatus": 403] }
                if !state.history.contains(where: { $0["id"].string == id }),
                   !state.inbox.contains(where: { $0["id"].string == id }) {
                    let row: OCValue = ["id": .string(id), "type": "user", "text": .string(text)]
                    switch state.promptVisibility {
                    case .history: state.history.append(row)
                    case .inbox:
                        state.inbox.append(["id": .string(id), "type": "user", "sessionID": .string(self.id),
                                            "delivery": "queue", "payload": ["text": .string(text)]])
                    case .delayed: break
                    case .projecting: state.awaitingLookup = row
                    }
                }
                if state.losePromptReceipt { state.losePromptReceipt = false; return nil }
                return ["data": ["sessionID": .string(self.id), "id": .string(id), "type": "user",
                                 "payload": ["text": .string(text)]]]
            case ("GET", sessionPath + "/message"):
                guard state.historyFailures == 0 else { state.historyFailures -= 1; return nil }
                return Self.historyPage(state, query: query)
            case ("GET", "/api/session/active"):
                return ["data": [:]]
            case ("POST", "/api/rpc/unbound.public-links/listVisitorComments"):
                guard query == [URLQueryItem(name: "location[directory]", value: directory)],
                      body?["input"]["artifactID"] == "art_live" else { return nil }
                return ["output": ["comments": .array(state.visitorComments)]]
            case ("GET", "/api/location"):
                return ["directory": .string(directory)]
            case ("GET", sessionPath + "/inbox"):
                return ["data": .array(state.inbox)]
            case ("GET", "/api/session"), ("GET", sessionPath + "/permission"):
                return ["data": []]
            case ("GET", sessionPath + "/form"):
                return ["data": .array(state.forms)]
            case ("DELETE", let path) where path.hasPrefix(sessionPath + "/form/"):
                // OpenCode stops the whole reply when no reason is given.
                guard url.query?.contains("message=") == true else { return nil }
                state.forms.removeAll { $0["id"].string == url.lastPathComponent }
                return ["data": [:]]
            case ("GET", let path) where path.hasPrefix(sessionPath + "/message/"):
                if let row = state.awaitingLookup, row["id"].string == url.lastPathComponent {
                    state.awaitingLookup = nil
                    state.history.append(row)
                }
                return state.history.first(where: { $0["id"].string == url.lastPathComponent }).map { ["data": $0] }
            default:
                return nil
            }
        }
    }

    private static func historyPage(_ state: State, query: [URLQueryItem]) -> OCValue {
        let limit = Int(query.first { $0.name == "limit" }?.value ?? "") ?? 50
        let start = Int(query.first { $0.name == "cursor" }?.value ?? "") ?? 0
        let slice = state.showHistory ? Array(state.history.reversed().dropFirst(start).prefix(limit)) : []
        var response: OCValue = ["data": .array(slice)]
        if start + slice.count < state.history.count { response["cursor"] = ["next": .string(String(start + slice.count))] }
        return response
    }

    func releaseHistory() {
        let hold = heldHistory.withLock { let value = $0; $0 = nil; return value }
        guard let hold else { return }
        let query = URLComponents(url: hold.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        hold.reply(state.withLock { Self.historyPage($0, query: query) })
    }

    func releasePrompt() {
        let hold = heldPrompt.withLock { let value = $0; $0 = nil; return value }
        hold?.reply(hold?.payload)
    }

    func failPrompt(_ code: URLError.Code) {
        let hold = heldPrompt.withLock { let value = $0; $0 = nil; return value }
        hold?.fail(code)
    }

    func releaseForms() {
        let hold = heldForms.withLock { let value = $0; $0 = nil; return value }
        hold?.reply(hold?.payload)
    }

    func releaseScope() {
        let hold = takeScope()
        hold?.reply(hold?.payload)
    }

    func takeScope() -> LiveCallProtocol.Held? {
        heldScope.withLock { let value = $0; $0 = nil; return value }
    }
}

private final class LiveCallProtocol: URLProtocol {
    static let wires = Mutex<[String: LiveCallWire]>([:])

    struct Stream: @unchecked Sendable {
        let source: LiveCallProtocol

        func send(_ event: OCValue) throws { write("data: \(try event.json())\n\n") }
        func heartbeat() { write(": heartbeat\n\n") }
        func finish() { source.client?.urlProtocolDidFinishLoading(source) }
        private func write(_ frame: String) {
            guard !source.cancelled.withLock({ $0 }) else { return }
            source.client?.urlProtocol(source, didLoad: Data(frame.utf8))
        }
    }

    struct Held: @unchecked Sendable {
        let source: LiveCallProtocol
        let url: URL
        let payload: OCValue?

        func fail(_ code: URLError.Code) {
            guard !source.cancelled.withLock({ $0 }) else { return }
            source.client?.urlProtocol(source, didFailWithError: URLError(code))
        }

        func reply(_ payload: OCValue?) {
            guard !source.cancelled.withLock({ $0 }) else { return }
            guard let payload else {
                source.client?.urlProtocol(source, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            source.reply(payload["fixtureHTTPStatus"].int ?? 200, url: url, data: try? JSONEncoder().encode(payload))
        }
    }

    private let cancelled = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client, let url = request.url, let host = url.host, let method = request.httpMethod,
              let wire = Self.wires.withLock({ $0[host] }) else { return }
        if method == "GET", url.path == "/api/event",
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                          headerFields: ["Content-Type": "text/event-stream"]) {
            let stream = Stream(source: self)
            wire.state.withLock { $0.requests.append(.init(method: method, path: url.path, body: nil, cursor: nil)) }
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            try? stream.send(["type": "server.connected", "data": ["stream": "fixture"]])
            wire.stream.withLock { $0 = stream }
            return
        }
        let filePrefix = "/api/fs/read/"
        if method == "GET", url.path.hasPrefix(filePrefix) {
            let relative = String(url.path.dropFirst(filePrefix.count))
            let data = wire.state.withLock { $0.files[relative] }
            reply(data == nil ? 404 : 200, url: url, data: data)
            return
        }
        let payload = wire.response(method: method, url: url, rawBody: body())
        if payload?["fixtureNetworkLoss"] == true {
            client.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        if method == "GET", url.path == "/api/config", wire.state.withLock({ $0.files["unbound-voice.json"] != nil }) {
            wire.heldVoiceSettings.withLock { $0 = Held(source: self, url: url, payload: payload) }
            return
        }
        if method == "GET", url.path == wire.sessionPath, let status = wire.state.withLock({ $0.scopeStatus }) {
            reply(status, url: url, data: nil)
            return
        }
        if method == "GET", url.path == wire.sessionPath, wire.state.withLock({ $0.holdScope }) {
            wire.heldScope.withLock { $0 = Held(source: self, url: url, payload: payload) }
            return
        }
        if url.path == wire.sessionPath + "/message", wire.state.withLock({ $0.holdHistory }) {
            wire.heldHistory.withLock { $0 = Held(source: self, url: url, payload: payload) }
            return
        }
        if url.path == wire.sessionPath + "/prompt", wire.state.withLock({ $0.holdPrompt }) {
            wire.heldPrompt.withLock { $0 = Held(source: self, url: url, payload: payload) }
            return
        }
        if url.path == wire.sessionPath + "/form", wire.state.withLock({ $0.holdForms }) {
            wire.heldForms.withLock { $0 = Held(source: self, url: url, payload: payload) }
            return
        }
        if payload == nil, method == "GET", url.path.hasPrefix(wire.sessionPath + "/message/") {
            reply(404, url: url, data: nil)
            return
        }
        guard let payload, let data = try? JSONEncoder().encode(payload) else {
            client.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        reply(payload["fixtureHTTPStatus"].int ?? 200, url: url, data: data)
    }

    private func reply(_ status: Int, url: URL, data: Data?) {
        guard let client, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                                         headerFields: nil) else { return }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let data { client.urlProtocol(self, didLoad: data) }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { cancelled.withLock { $0 = true } }

    private func body() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 2048)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

import Foundation
import Observation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCThreadTests {
    enum DictatedEdit: CaseIterable, Sendable { case reply, laterWriting, interrupted }

    @Test @MainActor func anUnreadLegacyDraftSurvivesTheSceneFlushAndClosing() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        fixture.thread.deactivate()
        let writer = OCDraftWriter.scoped(to: fixture.draftPath)
        writer.drain()
        let unknown = Data(#"{"text":"recoverable words","files":"damaged"}"#.utf8)
        try FileManager.default.createDirectory(at: fixture.draftPath.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try unknown.write(to: fixture.draftPath, options: .atomic)

        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        #expect(thread.draftReadFailed)
        workspace.saveDrafts()
        #expect(!thread.saveDraft())
        thread.deactivate()
        writer.drain()
        #expect(try Data(contentsOf: fixture.draftPath) == unknown)

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { reopened.deactivate() }
        #expect(!reopened.retryOpeningDraft())
        #expect(try Data(contentsOf: fixture.draftPath) == unknown)
        try FileManager.default.removeItem(at: fixture.draftPath)
        #expect(!reopened.retryOpeningDraft() && reopened.draftReadFailed)
        let recovered = OCDraftFile(text: "recoverable words")
        try recovered.store(at: fixture.draftPath)
        #expect(reopened.retryOpeningDraft())
        #expect(reopened.composer == recovered && !reopened.draftReadFailed)
    }

    @Test @MainActor func startingFreshKeepsTheUnreadableBytesBeforeOpeningAnEmptyComposer() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        fixture.thread.deactivate()
        let writer = OCDraftWriter.scoped(to: fixture.draftPath)
        writer.drain()
        let folder = fixture.draftPath.deletingLastPathComponent()
        let prefix = fixture.draftPath.deletingPathExtension().lastPathComponent + ".unreadable-"
        let damaged = Data(#"{"text":"original","files":"not an array"}"#.utf8)
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try damaged.write(to: fixture.draftPath, options: .atomic)
        let thread = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { thread.deactivate() }
        try #require(thread.draftReadFailed)
        try fm.removeItem(at: fixture.draftPath)
        #expect(!thread.startFreshDraft() && thread.draftReadFailed)
        try damaged.write(to: fixture.draftPath, options: .atomic)

        try #require(thread.startFreshDraft())
        let copies = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(prefix) }
        defer { for copy in copies { try? fm.removeItem(at: copy) } }
        try #require(copies.count == 1)
        #expect(try Data(contentsOf: copies[0]) == damaged)
        #expect(!thread.draftReadFailed && thread.composer.isEmpty)
        #expect(!fm.fileExists(atPath: fixture.draftPath.path))
        thread.composer.text = "New unsent words"
        try #require(thread.saveDraft())
        #expect(try Data(contentsOf: copies[0]) == damaged)
        #expect(try writer.load()?.text == "New unsent words")
    }

    @Test @MainActor func becomingActiveRetriesAnUnreadDraftWithoutReplacingIt() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        fixture.thread.deactivate()
        let writer = OCDraftWriter.scoped(to: fixture.draftPath)
        writer.drain()
        try FileManager.default.createDirectory(at: fixture.draftPath.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("not readable yet".utf8).write(to: fixture.draftPath)
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        try #require(thread.draftReadFailed)
        workspace.enterForeground()
        #expect(thread.draftReadFailed)
        let restored = OCDraftFile(text: "Stored before the app was active")
        try restored.store(at: fixture.draftPath)
        workspace.enterForeground()
        #expect(!thread.draftReadFailed && thread.composer == restored)
        #expect(try writer.load() == restored)
    }

    @Test @MainActor func reopeningAReadableOutboxChecksTheConnectionWithoutAnotherEvent() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        try FileManager.default.createDirectory(at: fixture.draftPath.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("not readable yet".utf8).write(to: fixture.draftPath, options: .atomic)
        let thread = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { thread.deactivate() }
        try #require(thread.draftReadFailed)
        let head = OCOutgoing(id: "msg_readable_again", text: "Recovered outgoing words", files: [])
        try OCDraftFile(pending: head).store(at: fixture.draftPath)
        try #require(thread.retryOpeningDraft())
        try await waitForDeliveryFixture { thread.pendingDelivery == nil && !thread.sending }
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [head.id])
    }

    @Test @MainActor func aClosedChatsSaveFailureIsVisibleAndRetriedWhenTheAppLeavesTheForeground() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        fixture.thread.deactivate()
        let writer = OCDraftWriter.scoped(to: fixture.draftPath)
        writer.drain()
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        let app = OpenCodeApplication()
        app.workspace = workspace
        let other = try OCSession(raw: ["id": "ses_other_recovery", "title": "Another chat"])
        let otherPath = OCDraftFile.path(profile: fixture.profile, id: other.id)
        defer {
            workspace.deactivate()
            OCDraftWriter.scoped(to: otherPath).drain()
            try? FileManager.default.removeItem(at: otherPath)
        }
        workspace.select(fixture.session)
        let closed = try #require(workspace.thread)
        try FileManager.default.createDirectory(at: fixture.draftPath, withIntermediateDirectories: true)
        closed.composer.text = "Your unopened draft"
        workspace.select(other)
        let visible = try #require(workspace.thread)
        writer.drain()
        #expect(app.otherDraftSaveNotice(than: visible) != nil)
        #expect(OCDraftWriter.failedDraftProfiles(excluding: visible.draftFile).contains(fixture.profile))
        #expect(!OCDraftWriter.failedDraftProfiles(excluding: visible.draftFile).contains(fixture.profile + "-different-pairing"))
        try FileManager.default.removeItem(at: fixture.draftPath)
        app.checkpointDraftsForInactivity()
        writer.drain()
        #expect(app.otherDraftSaveNotice(than: visible) == nil)
        #expect(try writer.load()?.text == "Your unopened draft")
        #expect(visible.composer.isEmpty)
    }

    @Test @MainActor func aFailedDraftRemainsVisibleAndRetriesAfterSwitchingServers() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let fm = FileManager.default
        let origin = try #require(URL(string: "https://old-\(UUID().uuidString.lowercased()).fixture.invalid"))
        let destination = try #require(URL(string: "https://new-\(UUID().uuidString.lowercased()).fixture.invalid"))
        let oldAPI = try OCAPI(baseURL: origin, token: "fixture-old", transport: fixture.client.api.transport)
        let newAPI = try OCAPI(baseURL: destination, token: "fixture-new", transport: fixture.client.api.transport)
        let id = fixture.session.id // Both servers can return the same session ID.
        let oldPath = OCDraftFile.path(profile: origin.absoluteString, id: id)
        let newPath = OCDraftFile.path(profile: destination.absoluteString, id: id)
        let oldWriter = OCDraftWriter.scoped(to: oldPath)
        let newWriter = OCDraftWriter.scoped(to: newPath)
        let app = OpenCodeApplication()
        defer {
            app.synchronizeWorkspace(api: nil, profile: nil, restoredScope: nil)
            try? fm.removeItem(at: oldPath)
            _ = oldWriter.commit(.init())
            newWriter.drain()
            try? fm.removeItem(at: newPath)
            for origin in [origin, destination] {
                UserDefaults.standard.removeObject(forKey: "unbound.selected." + origin.absoluteString)
            }
        }

        app.synchronizeWorkspace(api: oldAPI, profile: origin.absoluteString, restoredScope: nil)
        let previous = try #require(app.workspace)
        previous.select(fixture.session)
        let oldThread = try #require(previous.thread)
        try fm.createDirectory(at: oldPath, withIntermediateDirectories: true)
        oldThread.composer.text = "Draft accepted on the old server"
        oldThread.flushDraft()
        oldWriter.drain()
        #expect(oldThread.draftSaveNotice != nil)
        #expect(app.otherDraftSaveNotice(than: oldThread) == nil)

        app.synchronizeWorkspace(api: newAPI, profile: destination.absoluteString, restoredScope: nil)
        let current = try #require(app.workspace)
        current.select(fixture.session)
        let newThread = try #require(current.thread)
        let unrelated = OCDraftFile(text: "Draft on the new server", files: [
            .init(name: "fixture.bin", mime: "application/octet-stream", data: Data([2, 0, 2, 6])),
        ])
        newThread.composer = unrelated
        try #require(newThread.saveDraft())
        oldWriter.drain()
        let notice = try #require(app.otherDraftSaveNotice(than: newThread))
        #expect(notice.contains(app.server.title(of: origin)))
        #expect(!notice.contains(app.server.title(of: destination)))

        try fm.removeItem(at: oldPath)
        app.checkpointDraftsForInactivity()
        oldWriter.drain()
        newWriter.drain()
        let recovered = try oldWriter.load()
        let stillUnrelated = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: newPath))
        #expect(recovered?.text == "Draft accepted on the old server")
        #expect(stillUnrelated == unrelated && newThread.composer == unrelated)
        #expect(app.otherDraftSaveNotice(than: newThread) == nil)
    }

    @Test @MainActor func savingTheSameDraftDoesNotReplaceItsFile() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.composer.text = "Unchanged"
        thread.composer.files = [.init(name: "fixture.bin", mime: "application/octet-stream", data: Data([1, 2, 3]))]
        try #require(thread.saveDraft())
        let fm = FileManager.default
        let before = try fm.attributesOfItem(atPath: fixture.draftPath.path)
        let inode = try #require(before[.systemFileNumber] as? NSNumber)
        try #require(thread.saveDraft())
        let after = try fm.attributesOfItem(atPath: fixture.draftPath.path)
        #expect(after[.systemFileNumber] as? NSNumber == inode)
        #expect(after[.modificationDate] as? Date == before[.modificationDate] as? Date)
    }

    @Test @MainActor func closingFlushesTheLatestDraftBeforeTheTypingDelay() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.composer.text = "First edit"
        thread.saveDraftSoon()
        thread.composer.text = "Latest unsent edit"
        thread.composer.files = [.init(name: "fixture.bin", mime: "application/octet-stream", data: Data([1, 2, 3]))]
        let expected = thread.composer
        thread.deactivate()

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { reopened.deactivate() }
        #expect(reopened.composer == expected)
        OCDraftWriter.scoped(to: fixture.draftPath).drain()
        #expect(try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath)) == expected)
    }

    @Test @MainActor func leavingTheAppFlushesTheLatestWorkspaceDraftBeforeTheTypingDelay() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + fixture.profile)
            OCLaunchSnapshot.remove(profile: fixture.profile)
        }
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        thread.composer.text = "First edit"
        thread.saveDraftSoon()
        thread.composer.text = "Latest draft on app exit"
        thread.composer.files = [.init(name: "fixture.bin", mime: "application/octet-stream", data: Data([1, 2, 3]))]
        workspace.saveDrafts()
        OCDraftWriter.scoped(to: fixture.draftPath).drain()
        #expect(try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath)) == thread.composer)
    }

    @Test(arguments: [false, true]) @MainActor
    func aDictationPreviewAdvancesItsRecoveryOnlyAfterTheDraftIsSaved(closing: Bool) async throws {
        let fixture = try makeFixture()
        defer {
            cleanup(fixture)
            OCKeptRecording.removeAll(profile: fixture.profile)
        }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        let audio = OCDictationTestAudio.speech(seconds: 1)
        recorder.audio = audio
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .milliseconds(20)))
        thread.dictation.shows(true, in: UUID()) // The preview waits for the on-screen composer to save.
        thread.dictation.start(scope: .init(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id),
                               to: workspace.dictationDestination(in: thread),
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in "Draft preview." })
        await thread.dictation.control.operation?.value
        let kept = try #require(recorder.kept)
        let recordingWriter = try #require(kept.writer())
        recordingWriter.append(audio)
        recordingWriter.close()
        try await waitForDeliveryFixture { thread.composer.text == "Draft preview." }
        #expect(kept.read()?.shown == 0)

        if closing {
            thread.deactivate()
        } else {
            thread.flushDraft()
            try await waitForDeliveryFixture { kept.read()?.shown == audio.count }
        }

        #expect(kept.read()?.shown == audio.count)
        #expect(try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath)).text == "Draft preview.")
    }

    @Test(arguments: DictatedEdit.allCases) @MainActor
    func aDictatedEditCannotSendTheDraftItMovedAside(_ action: DictatedEdit) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + fixture.profile)
            OCLaunchSnapshot.remove(profile: fixture.profile)
        }
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        thread.composer.text = "Not ready."
        thread.composer.files = [OCComposeFile(name: "draft.txt", mime: "text/plain", data: Data([1]))]
        var expected = thread.composer
        thread.edit(try OCMessage(raw: ["id": "msg_old", "type": "user", "text": "Paint it."]))
        thread.composer.files = [OCComposeFile(name: "edit.txt", mime: "text/plain", data: Data([2]))]
        thread.dictation.start(scope: .init(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id),
                               to: workspace.dictationDestination(in: thread),
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in "Blue." })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.send()
        thread.cancelEdit()
        #expect(thread.composer.editing?.correction.messageID == "msg_old")
        thread.edit(try OCMessage(raw: ["id": "msg_other", "type": "user", "text": "Another message."]))
        #expect(thread.composer.editing?.correction.messageID == "msg_old")
        let question = OCReplyTo(messageID: "msg_question", partID: "msg_question-0", mine: false, text: "Which?", date: nil)
        if action == .laterWriting {
            // A later write still edits the same message while Send waits.
            thread.composer.text = "Next change."
            thread.composer.files = []
        }
        thread.reply(to: question)
        thread.leaveQuote()
        let other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/other"]])
        workspace.select(other)
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech(), issue: action == .interrupted ? .interrupted : nil)))
        await thread.dictation.settled()
        try await waitForDeliveryFixture { !thread.sending }
        await workspace.refresh()

        let prompts = OCThreadProtocol.wire.withLock { $0.promptBodies }
        if action == .interrupted {
            #expect(prompts.isEmpty && thread.dictation.issue != nil)
            #expect(thread.composer.text == "Paint it. Blue.")
            #expect(thread.composer.files.map(\.name) == ["edit.txt"])
            #expect(thread.composer.editing?.correction.messageID == "msg_old")
            thread.cancelEdit()
            expected.replyTo = question
            #expect(thread.composer == expected)
            #expect(try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath)) == expected)
            return
        }
        #expect(prompts.count == 1)
        let body = try #require(prompts.first)
        #expect(body["metadata"][OCCorrection.key]["messageID"] == "msg_old")
        #expect(body["metadata"][OCReplyTo.key] == .null)
        // Edits and removals made while the last words arrive belong to the message being sent.
        let written = action == .laterWriting ? "Next change. Blue." : "Paint it. Blue."
        let files = action == .laterWriting ? [] : ["edit.txt"]
        #expect(body["text"].string?.hasSuffix("\n\n" + written) == true)
        #expect(body["files"].array.map { $0["name"].string } == files)
        #expect(workspace.thread?.composer == OCDraftFile())
        let reopened = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(reopened == thread.composer)
        expected.replyTo = question
        #expect(reopened == expected)
    }

    @Test @MainActor func unavailableHoldLeavesTheSavedDraftUntouched() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        startReply()
        await thread.synchronize()
        thread.composer.text = "Leave these words in the composer."
        thread.composer.files = [.init(name: "draft.txt", mime: "text/plain", data: Data([1, 2]))]
        try #require(thread.saveDraft())
        let draft = thread.composer
        let bytes = try Data(contentsOf: fixture.draftPath)
        #expect(thread.working && thread.canSend)
        let canHold = thread.canHold
        #expect(!canHold)

        let attempt = thread.submitDraft(delivery: .queue)
        #expect(!attempt.saved)
        #expect(thread.composer == draft)
        // Check the bytes before any receipt can clear a pending record an older client would retry.
        #expect(try Data(contentsOf: fixture.draftPath) == bytes)
        await attempt.delivery?.value
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })
    }

    @Test @MainActor func anExperimentalHoldCannotBePromotedFromTheSavedOutbox() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let held = OCOutgoing(id: "msg_old_hold", text: "Held for later", files: [], delivery: .queue)
        let ordinary = OCOutgoing(id: "msg_ordinary", text: "Send normally", files: [])
        fixture.thread.composer.queued = [held, ordinary]
        try #require(fixture.thread.saveDraft())

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { reopened.deactivate() }
        #expect(reopened.recoverUnconfirmedHold(held.id)?.text == held.text)
        #expect(reopened.composer.pending == nil)
        #expect(reopened.composer.queued == [ordinary])
        reopened.sendWaiting()
        try await waitForDeliveryFixture { !reopened.hasPendingDelivery }
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [ordinary.id])
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(saved.pending == nil && saved.queued == nil && saved.unconfirmedHolds == [held])
    }

    @Test @MainActor func sendNowPromotesOnlyTheExistingHoldAndNeverPostsAgain() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let held = try await lateHold(fixture.thread)
        let thread = fixture.thread
        #expect(OCThreadProtocol.wire.withLock { $0.steers }.isEmpty)
        await thread.sendHeldNow(held)
        await thread.sendHeldNow(held)
        #expect(thread.rows.map(\.id) == [held.id])
        let sent = OCThreadProtocol.wire.withLock { ($0.sentPromptIDs, $0.steers, $0.interrupts) }
        #expect(sent.0 == [held.id] && sent.1 == [held.id] && sent.2.isEmpty)
        #expect(thread.composer.isEmpty)
    }

    @Test(arguments: [404, 409, 0]) @MainActor func sendNowDoesNotRetryOrRestoreWhenItsResponseIsUncertain(status: Int) async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let held = try await lateHold(thread)
        OCThreadProtocol.wire.withLock { $0.steerResponse = status }
        await thread.sendHeldNow(held)
        await thread.synchronize()
        #expect(OCThreadProtocol.wire.withLock { $0.steers } == [held.id])
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [held.id])
        #expect(thread.composer.isEmpty && thread.composer.heldReturn == nil)
        #expect(thread.rows.map(\.id) == (status == 0 ? [held.id] : []))
    }

    @Test @MainActor func sendNowRevalidatesMissingRowsAndOldPairingHandles() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let held = try await lateHold(fixture.thread)
        let replacement = try OCAPI(baseURL: fixture.client.api.baseURL, token: "fixture-token",
                                    transport: fixture.client.api.transport)
        let reopened = OCThread(client: .init(api: replacement), session: fixture.session, profile: fixture.profile, enableHoldForFixture: true)
        await reopened.synchronize()
        await reopened.sendHeldNow(held)
        #expect(OCThreadProtocol.wire.withLock { $0.steers }.isEmpty)
        OCThreadProtocol.wire.withLock { $0.inbox = [] }
        await fixture.thread.sendHeldNow(held)
        #expect(OCThreadProtocol.wire.withLock { $0.steers }.isEmpty)
        #expect(fixture.thread.visibleInbox.isEmpty)
    }

    @Test @MainActor func takeBackDoesNotRaceAnExplicitSendNowInTheSameThread() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let held = try await lateHold(thread)
        OCThreadProtocol.wire.withLock { $0.holdSteerResponse = true }
        let send = Task { await thread.sendHeldNow(held) }
        defer { send.cancel(); OCThreadProtocol.releaseSteer() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while OCThreadProtocol.steerGate.withLock({ $0 == nil }) {
            guard clock.now < deadline else { throw OCError("The PATCH was not sent.") }
            try await clock.sleep(for: .milliseconds(10))
        }
        await thread.takeBack(held)
        #expect(OCThreadProtocol.wire.withLock { $0.withdrawals }.isEmpty)
        OCThreadProtocol.releaseSteer()
        await send.value
        #expect(thread.rows.map(\.id) == [held.id] && thread.composer.isEmpty)
    }

    @Test @MainActor func stopDoesNotResumeEitherItemInAMixedInbox() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let held = try await lateHold(fixture.thread)
        var steer = held.raw
        steer["id"] = "msg_ordinary"
        steer["delivery"] = "steer"
        OCThreadProtocol.wire.withLock { $0.inbox += [steer]; $0.activeIDs = [OCThreadProtocol.sessionID] }
        await fixture.thread.synchronize()
        await fixture.thread.stop()
        await fixture.thread.answerWaiting()
        #expect(OCThreadProtocol.wire.withLock { $0.interrupts } == [false])
        #expect(fixture.thread.visibleInbox.count == 2)
        #expect(OCThreadProtocol.wire.withLock { $0.steers }.isEmpty)
    }

    @Test @MainActor func stopDoesNotResumeWithAnAdmittedHoldMissingFromTheSnapshot() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { wire in
            wire.inbox = [["id": "msg_waiting", "sessionID": .string(thread.id), "type": "user", "delivery": "steer",
                           "payload": ["text": "Already waiting.", "metadata": [OCSessionClient.ownerKey: true]]]]
            wire.failPromptResponses = 1
        }
        await thread.synchronize()
        thread.composer.text = "Hold this for later."
        await thread.submit(delivery: .queue)
        #expect(thread.composer.unconfirmedHolds?.first?.text == "Hold this for later.")
        #expect(thread.visibleInbox.map(\.id) == ["msg_waiting"])

        await thread.stop()

        #expect(OCThreadProtocol.wire.withLock { $0.interrupts } == [false])
        #expect(thread.visibleInbox.count == 2)
    }

    @Test @MainActor func holdingAMessageDoesNotRevealAnUnfinishedBackgroundStep() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let cause: OCValue = ["id": "msg_agent", "type": "user", "text": "The sample arrived.",
                              "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]]]
        let step: OCValue = ["id": "msg_note", "type": "assistant",
                             "content": [["type": "text", "text": "An unfinished observation."]]]
        OCThreadProtocol.wire.withLock { $0.messages = [cause, step]; $0.activeIDs = [thread.id] }
        await thread.synchronize()
        #expect(thread.liveBackgroundStep == "msg_note")
        thread.composer.text = "Keep this until later."

        await thread.submit(delivery: .queue)

        #expect(thread.visibleInbox.first?.isHeld == true)
        #expect(thread.liveBackgroundStep == "msg_note")
        #expect(thread.releasedBackgroundParts.isEmpty)
    }

    @Test @MainActor func stopCanStillResumeAnInboxWithoutHold() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let ordinary: OCValue = ["id": "msg_ordinary", "sessionID": .string(OCThreadProtocol.sessionID),
                                 "type": "user", "delivery": "steer", "payload": ["text": "Sent during work",
                                 "metadata": [OCSessionClient.ownerKey: true]]]
        OCThreadProtocol.wire.withLock { $0.inbox = [ordinary]; $0.activeIDs = [OCThreadProtocol.sessionID] }
        await fixture.thread.synchronize()
        #expect(fixture.thread.goesOnAfterStop)
        await fixture.thread.stop()
        #expect(OCThreadProtocol.wire.withLock { $0.interrupts } == [true])
        #expect(fixture.thread.visibleInbox.isEmpty)
    }

    @Test @MainActor func stopDoesNotWakeAHoldThatArrivedAfterTheLastSnapshot() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        var steer = waitingPrompt("msg_steer", in: thread, metadata: [OCSessionClient.ownerKey: true])
        steer["delivery"] = "steer"
        OCThreadProtocol.wire.withLock { $0.inbox = [steer]; $0.activeIDs = [thread.id] }
        await thread.synchronize()

        let hold = waitingPrompt("msg_hold", in: thread, metadata: [OCSessionClient.ownerKey: true, OCSessionClient.heldKey: true])
        OCThreadProtocol.wire.withLock { $0.inbox.append(hold) }
        await thread.stop()

        #expect(OCThreadProtocol.wire.withLock { $0.interrupts } == [false])
        #expect(thread.visibleInbox.map(\.id) == ["msg_steer", "msg_hold"])
    }

    @Test(arguments: [false, true]) @MainActor
    func stopReleasesQueuedSpokenRequestsButNotAnExplicitHold(holds: Bool) async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let phone = waitingPrompt("msg_phone", in: thread, metadata: ["unbound.phone": "voice"])
        let watch = waitingPrompt("msg_watch", in: thread, metadata: [OCSessionClient.ownerKey: true])
        let hold = waitingPrompt("msg_hold", in: thread, metadata: [OCSessionClient.ownerKey: true, OCSessionClient.heldKey: true])
        OCThreadProtocol.wire.withLock {
            $0.inbox = [phone, watch] + (holds ? [hold] : [])
            $0.activeIDs = [thread.id]
        }
        await thread.synchronize()

        await thread.stop()

        #expect(OCThreadProtocol.wire.withLock { $0.interrupts } == [false])
        if holds {
            // Stock would also run Hold after a voice promotion, so keep both parked.
            #expect(OCThreadProtocol.wire.withLock { $0.steers }.isEmpty)
            #expect(thread.visibleInbox.map(\.id) == ["msg_phone", "msg_watch", "msg_hold"])
            #expect(!thread.canAnswerWaiting("msg_phone") && !thread.canAnswerWaiting("msg_watch"))
        } else {
            #expect(OCThreadProtocol.wire.withLock { $0.steers } == ["msg_phone"])
            #expect(thread.rows.map(\.id) == ["msg_phone"])
            #expect(thread.canAnswerWaiting("msg_watch"))
        }
    }

    @Test @MainActor func sendNowPatchesTheSelectedQueuedPhoneRequest() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let phone = waitingPrompt("msg_phone", in: thread, metadata: ["unbound.phone": "voice"])
        let other = waitingPrompt("msg_other", in: thread, metadata: [OCSessionClient.ownerKey: true])
        OCThreadProtocol.wire.withLock { $0.inbox = [other, phone] }
        await thread.synchronize()

        #expect(thread.visibleInbox.last?.isOwners == true)
        #expect(thread.canAnswerWaiting("msg_phone"))
        await thread.answerWaiting("msg_phone")

        #expect(OCThreadProtocol.wire.withLock { $0.steers } == ["msg_phone"])
        #expect(OCThreadProtocol.wire.withLock { $0.interrupts }.isEmpty)
        #expect(thread.visibleInbox.map(\.id) == ["msg_other"])
    }

    @Test(arguments: ["button", "command", "command with a pending draft"]) @MainActor
    func acceptedStopReleasesTheQueuedQuestionWhileCleanupIsActive(via: String) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let phone = waitingPrompt("msg_phone", in: thread, metadata: ["unbound.phone": "voice"])
        OCThreadProtocol.wire.withLock {
            $0.inbox = [phone]
            $0.activeIDs = [thread.id]
            $0.keepActiveAfterInterrupt = true
        }
        await thread.synchronize()

        if via == "button" { await thread.stop() }
        else {
            if via == "command with a pending draft" {
                thread.composer.pending = .init(id: "msg_pending", text: "Another draft", files: [], stopped: true)
            }
            thread.composer.text = "/stop"
            let submission = thread.submitDraft()
            try #require(submission.saved)
            await submission.delivery?.value
        }

        #expect(thread.working)
        #expect(OCThreadProtocol.wire.withLock { $0.interrupts } == [false])
        #expect(OCThreadProtocol.wire.withLock { $0.steers } == ["msg_phone"])
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies }.isEmpty)
    }

    @MainActor private func waitingPrompt(_ id: String, in thread: OCThread, metadata: OCValue) -> OCValue {
        ["id": .string(id), "sessionID": .string(thread.id), "type": "user", "delivery": "queue",
         "payload": ["text": .string(id), "metadata": metadata]]
    }

    @Test @MainActor func aHoldDuringStopLeavesTheWholeDraftUntouched() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        startReply()
        await thread.synchronize()
        thread.composer.text = "Keep this in the composer."
        thread.composer.files = [.init(name: "draft.txt", mime: "text/plain", data: Data("original bytes".utf8))]
        thread.composer.paste("A separate paste")
        try #require(thread.saveDraft())
        let draft = thread.composer
        #expect(thread.canSend && thread.canHold)

        OCThreadProtocol.wire.withLock { $0.holdInterruptResponse = true }
        let stop = Task { await thread.stop() }
        defer { OCThreadProtocol.releaseInterrupt(); stop.cancel() }
        try await waitForDeliveryFixture { OCThreadProtocol.interruptGate.withLock { $0 != nil } }

        #expect(thread.working && thread.canSend && !thread.canHold)
        await thread.submit(delivery: .queue)
        #expect(thread.composer == draft)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs }.isEmpty)
        #expect(try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath)) == draft)

        OCThreadProtocol.releaseInterrupt()
        await stop.value
        #expect(thread.canSend && !thread.canHold)
    }

    @Test @MainActor func anUnconfirmedHoldDoesNotStopTheRestOfTheOutbox() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { OCThreadProtocol.releaseReceipt(); cleanup(fixture) }
        let thread = fixture.thread
        startReply()
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }
        thread.composer.text = "First"
        let first = Task { await thread.submit() }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }

        thread.composer.text = "Held without a receipt"
        #expect(thread.canHold)
        await thread.submit(delivery: .queue)
        let hold = try #require(thread.composer.queued?.first)
        thread.composer.text = "Third"
        await thread.submit()
        #expect(thread.composer.pending?.text == "First")
        #expect(thread.composer.queued?.map(\.text) == ["Held without a receipt", "Third"])

        OCThreadProtocol.wire.withLock { $0.failBeforeAcceptance = true }
        OCThreadProtocol.releaseReceipt()
        _ = await first.value
        try await waitForDeliveryFixture { !thread.hasPendingDelivery }
        let prompts = OCThreadProtocol.wire.withLock { $0.promptBodies }
        #expect(prompts.map { $0["text"].string } == ["First", "Held without a receipt", "Third"])
        #expect(prompts.map { $0["delivery"].string } == ["steer", "queue", "steer"])
        #expect(thread.composer.unconfirmedHolds?.map(\.id) == [hold.id])
        #expect(thread.deliveryError == nil)
        await thread.checkUnconfirmedHold(hold.id)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs }.filter { $0 == hold.id }.count == 1)
    }

    @MainActor private func lateHold(_ thread: OCThread) async throws -> OCQueuedPrompt {
        startReply()
        await thread.synchronize()
        thread.composer.text = "Park this promptly."
        await thread.submit(delivery: .queue)
        OCThreadProtocol.wire.withLock { $0.activeIDs = [] }
        await thread.synchronize()
        return try #require(thread.visibleInbox.first)
    }

    @Test @MainActor func anExplicitHoldUsesTheNativeQueueWithoutClosingTheCurrentQuestion() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question] }
        let thread = fixture.thread
        await thread.synchronize()
        thread.composer.text = "Answer after this work."
        await thread.submit(delivery: .queue)

        let held = try #require(thread.visibleInbox.first)
        #expect(held.isHeld)
        #expect(held.text == "Answer after this work.")
        #expect(thread.rows.isEmpty && thread.composer.pending == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.first?["delivery"].string } == "queue")
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.first?["resume"].bool } == false)
        #expect(OCThreadProtocol.wire.withLock { $0.closedForms }.isEmpty)
        #expect(thread.forms == [Self.question])
    }

    @Test @MainActor func takingBackAHeldPromptReturnsItsWordsAndFileWithoutSendingAgain() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        let bytes = Data("Exact fixture file".utf8)
        thread.composer.text = "Next message"
        thread.composer.files = [.init(name: "fixture.txt", mime: "text/plain", data: bytes)]
        thread.composer.paste("Keep this paste separate.")
        await thread.submit(delivery: .queue)
        let held = try #require(thread.visibleInbox.first)
        await thread.takeBack(held)

        #expect(thread.visibleInbox.isEmpty && thread.rows.isEmpty)
        #expect(thread.composer.text == "Next message")
        #expect(thread.composer.files.first?.data == bytes)
        #expect(thread.composer.pastes?.map(\.text) == ["Keep this paste separate."])
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [held.id])
    }

    @Test @MainActor func aHeldPromptPromotedBeforeCancellationDoesNotReturnToTheDraft() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        thread.composer.text = "This must only reach the agent once."
        await thread.submit(delivery: .queue)
        let held = try #require(thread.visibleInbox.first)
        OCThreadProtocol.wire.withLock { $0.readsBeforeWithdrawal = true }
        await thread.takeBack(held)

        #expect(thread.rows.map(\.id) == [held.id])
        #expect(thread.visibleInbox.isEmpty)
        #expect(thread.composer.isEmpty)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [held.id])
    }

    @Test @MainActor func ambiguousHeldAdmissionChecksTheInboxInsteadOfReadmittingACancelledItem() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }
        thread.composer.text = "Do not put this back if another device took it out."
        let file = OCComposeFile(name: "fixture.txt", mime: "text/plain", data: Data("kept".utf8))
        thread.composer.files = [file]
        await thread.submit(delivery: .queue)
        let pending = try #require(thread.composer.unconfirmedHolds?.first)
        thread.restoreUnsent()
        #expect(thread.composer.isEmpty && thread.composer.pending == nil && pending.files == [file])
        #expect(OCThreadProtocol.wire.withLock { $0.inbox }.map { $0["id"].string } == [pending.id])
        OCThreadProtocol.wire.withLock { $0.inbox = [] }
        let nextFile = OCComposeFile(name: "new.txt", mime: "text/plain", data: Data("new draft".utf8))
        thread.composer.text = "A different message"
        thread.composer.files = [nextFile]
        await thread.checkUnconfirmedHold(pending.id)
        thread.restoreUnsent()

        #expect(thread.canSend && thread.composer.text == "A different message")
        #expect(thread.composer.files == [nextFile])
        #expect(thread.composer.unconfirmedHolds?.first?.files == [file])
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer.unconfirmedHolds?.first?.id == pending.id)
        await thread.submit()
        #expect(thread.rows.last?.text == "A different message")
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.last?["delivery"].string } == "steer")
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs }.filter { $0 == pending.id } == [pending.id])
        #expect(thread.composer.unconfirmedHolds?.first?.files == [file])
    }

    @Test(arguments: [400, 409]) @MainActor func aDefinitelyRejectedHoldCanBeEditedWithItsAttachments(status: Int) async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.rejectPromptOnce = status; $0.archivedRejection = status == 409 }
        let file = OCComposeFile(name: "fixture.txt", mime: "text/plain", data: Data("original".utf8))
        thread.composer.text = "Edit this because OpenCode did not take it."
        thread.composer.files = [file]
        await thread.submit(delivery: .queue)
        #expect(OCThreadProtocol.wire.withLock { $0.inbox }.isEmpty)
        thread.restoreUnsent()
        #expect(thread.composer.pending == nil)
        #expect(thread.composer.text == "Edit this because OpenCode did not take it.")
        #expect(thread.composer.files == [file])
    }

    @Test @MainActor func aLostHoldReceiptIsReconciledByItsInboxIDWithoutAnotherPost() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }
        thread.composer.text = "One held message."
        await thread.submit(delivery: .queue)
        let pending = try #require(thread.composer.unconfirmedHolds?.first)
        await thread.checkUnconfirmedHold(pending.id)
        #expect(thread.composer.pending == nil && thread.composer.unconfirmedHolds == nil)
        #expect(thread.visibleInbox.map(\.id) == [pending.id])
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
    }

    @Test @MainActor func checkingAnAmbiguousHoldFindsItsNativeMessageBeyondTheVisibleTail() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }
        thread.composer.text = "Delivered outside the page."
        await thread.submit(delivery: .queue)
        let held = try #require(thread.composer.unconfirmedHolds?.first)
        let newer = (1...80).map { rawMessage("msg_new_\($0)", "A newer message") }
        OCThreadProtocol.wire.withLock { $0.readInbox(); $0.messages += newer }
        await thread.checkUnconfirmedHold(held.id)
        #expect(!thread.rows.contains { $0.id == held.id })
        #expect(thread.composer.unconfirmedHolds == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [held.id])
    }

    @Test @MainActor func reopeningOfflineRecoversTheExactHoldWithoutChangingTheComposerOrSending() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        let original = OCComposeFile(name: "held.txt", mime: "text/plain", data: Data("original bytes".utf8))
        let current = OCComposeFile(name: "current.txt", mime: "text/plain", data: Data("current bytes".utf8))
        OCThreadProtocol.wire.withLock { $0.failBeforeAcceptance = true }
        thread.composer.text = "Recovered words."
        thread.composer.files = [original]
        await thread.submit(delivery: .queue)
        let item = try #require(thread.composer.unconfirmedHolds?.first)
        thread.composer.text = "Separate draft."
        thread.composer.files = [current]
        thread.deactivate()
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        await reopened.appear()
        #expect(!reopened.connected)
        let copy = try #require(reopened.recoverUnconfirmedHold(item.id))
        #expect(copy.text == "Recovered words." && copy.files == [original])
        #expect(copy.files.first?.data == Data("original bytes".utf8))
        #expect(reopened.composer.text == "Separate draft." && reopened.composer.files == [current])
        #expect(reopened.composer.unconfirmedHolds?.first?.id == item.id)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [item.id])
    }

    @Test @MainActor func reopeningWithAHoldInFlightDoesNotResendItsNativeID() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { OCThreadProtocol.releaseReceipt(); cleanup(fixture) }
        let thread = fixture.thread
        startReply()
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }
        thread.composer.text = "Held in flight"
        let heldSend = Task { await thread.submit(delivery: .queue) }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        let hold = try #require(thread.composer.pending)
        thread.composer.text = "Waiting behind the hold"
        await thread.submit()

        // OpenCode received the hold, but another client removed it before this app reopened.
        thread.deactivate()
        OCThreadProtocol.wire.withLock { $0.inbox = [] }
        OCThreadProtocol.releaseReceipt(dropped: true)
        _ = await heldSend.value

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { reopened.deactivate() }
        await reopened.appear()
        #expect(reopened.recoverUnconfirmedHold(hold.id)?.text == hold.text)
        #expect(reopened.composer.pending == nil && reopened.canSendWaiting)
        reopened.sendWaiting()
        try await waitForDeliveryFixture { !reopened.hasPendingDelivery }
        let prompts = OCThreadProtocol.wire.withLock { $0.promptBodies }
        #expect(prompts.map { $0["text"].string } == ["Held in flight", "Waiting behind the hold"])
        #expect(prompts.map { $0["delivery"].string } == ["queue", "steer"])
    }

    @Test @MainActor func anUnclassifiedConflictIsKeptApartFromTheEditableDraft() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.rejectPromptOnce = 409 }
        thread.composer.text = "Do not reopen on an unclassified conflict."
        await thread.submit(delivery: .queue)
        thread.restoreUnsent()
        #expect(thread.composer.isEmpty && thread.composer.pending == nil)
        #expect(thread.composer.unconfirmedHolds?.first?.text == "Do not reopen on an unclassified conflict.")
    }

    // These are the populated fields of OCDraftFile in a4a012334 for this fixture.
    // The old synthesized decoder knew nothing about heldReturn, and its store removed an empty draft.
    private struct RollbackDraft: Codable, Equatable {
        var text = ""
        var files: [OCComposeFile] = []

        func rewrite(at path: URL) throws {
            if self == Self() {
                try FileManager.default.removeItem(at: path)
            } else {
                try JSONEncoder().encode(self).write(to: path, options: .atomic)
            }
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func parkedTakeBackSurvivesRollbackDraftWrites(cleared: Bool) async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        var source = fixture.session.raw
        source["location"] = ["directory": "/fixture/source", "workspaceID": "ws_source"]
        source["projectID"] = "project_source"
        let original = try OCSession(raw: source)
        let file = OCComposeFile(name: "source.txt", mime: "text/plain", data: Data("Private bytes".utf8))
        let quote = OCReplyTo(messageID: "msg_source", partID: "msg_source-0", mine: false, text: "Prior reply", date: nil)
        let held = OCOutgoing(id: "msg_parked", text: "Private source words.", files: [file],
                              mentionedAgents: ["reviewer"], replyTo: quote, pastes: [OCPastedText("Source paste")])
        fixture.thread.session = original
        fixture.thread.composer.text = "Existing ordinary draft."
        fixture.thread.composer.heldReturn = held
        try #require(fixture.thread.saveDraft())
        fixture.thread.deactivate()

        let saved = try Data(contentsOf: fixture.draftPath)
        let candidate = OCThread(client: fixture.client, session: original, profile: fixture.profile)
        #expect(try Data(contentsOf: fixture.draftPath) == saved)
        #expect(try JSONDecoder().decode(OCDraftFile.self, from: saved).heldReturn == held)
        candidate.deactivate()

        var moved = fixture.session.raw
        moved["location"] = ["directory": "/fixture/destination", "workspaceID": "ws_destination"]
        let destination = try OCSession(raw: moved)
        let candidateAfterMove = OCThread(client: fixture.client, session: destination, profile: fixture.profile)
        candidateAfterMove.deactivate()
        OCDraftWriter.scoped(to: fixture.draftPath).drain() // The newer process has quit before the rollback writes.

        var rollback = try JSONDecoder().decode(RollbackDraft.self, from: saved)
        #expect(rollback.text == "Existing ordinary draft.")
        rollback.text = cleared ? "" : "Draft edited by the rollback build."
        try rollback.rewrite(at: fixture.draftPath)
        if !cleared {
            let rewritten = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
            #expect(rewritten.heldReturn == nil)
        }

        let reopened = OCThread(client: fixture.client, session: destination, profile: fixture.profile)
        defer { reopened.deactivate() }
        #expect(reopened.composer.heldReturn == nil)
        #expect(reopened.composer.text == rollback.text && reopened.composer.files.isEmpty && reopened.composer.pending == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })

        let copies = try OCParkedTakeBack.load(for: fixture.draftPath)
        #expect(copies.count == 1)
        let recovery = try #require(copies.first, "Recovery must outlive rollback writes to Unsent.")
        #expect(recovery.sessionID == original.id && recovery.observedLocation == original.raw["location"])
        #expect(recovery.observedProjectID == original.projectID)
        #expect(recovery.draft == held)
        #if os(macOS)
        let recoveryURL = OCParkedTakeBack.path(for: fixture.draftPath)
        let files = FileManager.default
        let folder = try files.attributesOfItem(atPath: recoveryURL.deletingLastPathComponent().path)
        let permissions = try files.attributesOfItem(atPath: recoveryURL.path)
        #expect((folder[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect((permissions[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #endif
    }

    @Test @MainActor func anUnreadableTakeBackCopyDoesNotClobberEitherFile() throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let held = OCOutgoing(id: "msg_parked", text: "Keep this private", files: [])
        fixture.thread.composer.heldReturn = held
        try #require(fixture.thread.saveDraft())
        fixture.thread.deactivate()
        let path = OCParkedTakeBack.path(for: fixture.draftPath)
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let unknownCopy = Data("unreadable copy".utf8)
        try unknownCopy.write(to: path)

        let candidate = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { candidate.deactivate() }
        candidate.composer.text = "Ordinary draft."
        try #require(candidate.saveDraft())
        #expect(try Data(contentsOf: path) == unknownCopy)
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(saved.text == "Ordinary draft." && saved.heldReturn == held)
        #expect(saved.pending == nil)
    }

    @Test(arguments: [false, true]) @MainActor
    func disabledHoldKeepsASavedTakeBackOutOfAnotherWorkspaceDraft(alreadyDelivered: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        var source = fixture.session.raw
        source["location"] = ["directory": "/fixture/source", "workspaceID": "ws_source"]
        fixture.thread.session = try OCSession(raw: source)
        let privateFile = OCComposeFile(name: "source.txt", mime: "text/plain", data: Data("Source bytes".utf8))
        let held = OCOutgoing(id: "msg_old_take_back", text: "Private source words.", files: [privateFile], delivery: .queue)
        fixture.thread.composer.heldReturn = held
        try #require(fixture.thread.saveDraft())
        fixture.thread.deactivate()

        var destination = fixture.session.raw
        destination["location"] = ["directory": "/fixture/destination", "workspaceID": "ws_destination"]
        let reopened = OCThread(client: fixture.client, session: try OCSession(raw: destination), profile: fixture.profile)
        defer { reopened.deactivate() }
        #expect(reopened.session.workspaceID == "ws_destination")
        #expect(reopened.composer.heldReturn == held)
        let ordinaryFile = OCComposeFile(name: "destination.txt", mime: "text/plain", data: Data("Destination bytes".utf8))
        reopened.composer.text = "Destination draft."
        reopened.composer.files = [ordinaryFile]
        try #require(reopened.saveDraft())
        if alreadyDelivered {
            OCThreadProtocol.wire.withLock { $0.directMessage = rawMessage(held.id, held.text) }
        }

        await reopened.synchronize()

        #expect(reopened.connected && reopened.loaded)
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(saved.heldReturn == held)
        #expect(saved.text == "Destination draft." && saved.pastes == nil && saved.files == [ordinaryFile])
        #expect(reopened.composer == saved)
        #expect(await reopened.submit())
        let prompts = OCThreadProtocol.wire.withLock { $0.promptBodies }
        #expect(prompts.count == 1)
        #expect(prompts.first?["text"] == "Destination draft.")
        #expect(prompts.first?["files"].array.map { $0["name"].string } == ["destination.txt"])
        let afterSend = try? JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(afterSend?.heldReturn == held)
    }

    @Test @MainActor func aLostTakeBackResponseRestoresOnlyAfterTheNativeReadOnReconnect() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        thread.composer.text = "Return this draft."
        await thread.submit(delivery: .queue)
        let held = try #require(thread.visibleInbox.first)
        OCThreadProtocol.wire.withLock { $0.dropWithdrawalResponse = true }
        await thread.takeBack(held)
        #expect(thread.composer.text.isEmpty)

        OCThreadProtocol.wire.withLock { $0.failAll = false }
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile, enableHoldForFixture: true)
        await reopened.synchronize()
        #expect(reopened.composer.text == "Return this draft.")
        #expect(reopened.composer.heldReturn == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [held.id])
    }

    @Test @MainActor func pairingAgainKeepsATakenBackMessageAndTheSeparateDraft() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        startReply()
        let thread = fixture.thread
        await thread.synchronize()
        thread.composer.text = "Private held words"
        thread.composer.files = [.init(name: "fixture.txt", mime: "text/plain", data: Data("private".utf8))]
        await thread.submit(delivery: .queue)
        let held = try #require(thread.visibleInbox.first)
        OCThreadProtocol.wire.withLock { $0.dropWithdrawalResponse = true }
        await thread.takeBack(held)
        #expect(thread.composer.heldReturn?.id == held.id)
        thread.composer.text = "Retain the separate ordinary draft."
        thread.saveDraft()

        let transport = fixture.client.api.transport
        let replacement = try OCAPI(baseURL: fixture.client.api.baseURL, token: "fixture-replacement-token",
                                    transport: transport)
        OCThreadProtocol.wire.withLock { $0.failAll = false }
        let reopened = OCThread(client: .init(api: replacement), session: fixture.session, profile: fixture.profile,
                                enableHoldForFixture: true)
        await reopened.synchronize()
        #expect(reopened.composer.heldReturn == nil)
        #expect(reopened.composer.text == "Retain the separate ordinary draft.")
        #expect(reopened.composer.files.first?.data == Data("private".utf8))
        #expect(reopened.composer.pastes?.first?.text == "Private held words")
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(saved.heldReturn == nil && saved.files == reopened.composer.files)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [held.id])
    }

    @Test @MainActor func aHeldRowFromAnotherSessionCannotBeTakenBackHere() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let foreign: OCValue = ["id": "msg_other", "sessionID": "ses_other", "type": "user", "delivery": "queue",
                                "payload": ["text": "Other conversation", "metadata": [
                                    OCSessionClient.ownerKey: true, OCSessionClient.heldKey: true,
                                ]]]
        OCThreadProtocol.wire.withLock { $0.inbox = [foreign] }
        let thread = fixture.thread
        await thread.synchronize()
        await thread.takeBack(try #require(OCQueuedPrompt(raw: foreign, scopeID: fixture.client.api.scopeID)))
        #expect(OCThreadProtocol.wire.withLock { $0.inbox } == [foreign])
        #expect(thread.composer.isEmpty)
    }

    private func startReply() {
        OCThreadProtocol.wire.withLock { $0.activeIDs = [OCThreadProtocol.sessionID] }
    }

    @Test(arguments: [false, true]) @MainActor func replyingDuringADictatedSendOnlyQuotesTheNextMessage(_ interrupted: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let first = OCReplyTo(messageID: "msg_a", partID: "msg_a-0", mine: false, text: "Which?", date: nil)
        let next = OCReplyTo(messageID: "msg_b", partID: "msg_b-0", mine: false, text: "When?", date: nil)
        thread.reply(to: first)
        thread.composer.text = "Use"
        thread.dictation.start(scope: .init(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id),
                               to: workspace.dictationDestination(in: thread),
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in "blue." })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.send()
        thread.reply(to: first)
        thread.reply(to: next)
        if interrupted { thread.dictation.stopTranscribing() }
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await thread.dictation.settled()
        if interrupted {
            // Stopping transcription doesn't lose the response the owner chose for the next draft.
            #expect(thread.composer.text == "Use" && thread.composer.replyTo == first)
            thread.dictation.discardRecording()
            await thread.submit()
        }
        try await waitForDeliveryFixture { !thread.sending }
        await workspace.refresh()
        #expect(thread.composer.isEmpty && thread.composer.replyTo == next)
        thread.composer.text = "Today."
        await thread.submit()
        let prompts = OCThreadProtocol.wire.withLock { $0.promptBodies }
        #expect(prompts.map { $0["text"].string } == [first.prompt(interrupted ? "Use" : "Use blue."), next.prompt("Today.")])
    }

    @Test @MainActor func pastingAFileCannotInterruptADictatedSend() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        thread.composer.text = "Keep this."
        try #require(thread.beginPastedAttachment())
        thread.finishAttachment()

        thread.dictation.start(scope: .init(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id),
                               to: workspace.dictationDestination(in: thread),
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in "Every word." })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.send()
        #expect(thread.dictation.sending)
        let began = thread.beginPastedAttachment()
        defer { if began { thread.finishAttachment() } }
        #expect(!began && !thread.importing)

        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        await thread.dictation.settled()
        try await waitForDeliveryFixture { !thread.hasPendingDelivery }
        // Sending also reads the conversations again. Wait for that before the session closes.
        await workspace.refresh()
        let prompts = OCThreadProtocol.wire.withLock { $0.promptBodies }
        #expect(prompts.map { $0["text"].string } == ["Keep this. Every word."])
        #expect(thread.dictation.issue == nil && thread.composer.text.isEmpty)
    }

    @Test @MainActor func anotherDictationCanStartWhileItsPreviousMessageAwaitsAReceipt() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseReceipt(); cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let scope = OCDictationControl.Scope(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id)
        let destination = workspace.dictationDestination(in: thread)
        let speech = OCModelReference(providerID: "fixture", modelID: "speech")
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }

        thread.dictation.start(scope: scope, to: destination, resolve: { speech }, transcribe: { _, _ in "Spoken message." })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.send()
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }

        thread.dictation.start(scope: scope, to: destination, resolve: { speech }, transcribe: { _, _ in "Another message." })
        await thread.dictation.control.operation?.value
        let recordingAgain = thread.dictation.control.phase == .recording
        #expect(recordingAgain)

        OCThreadProtocol.releaseReceipt()
        try await waitForDeliveryFixture { !thread.sending }
    }

    enum ChangeBeforeSend: CaseIterable, Sendable { case model, effort, twice, rejected, rejectedEffort }

    @Test(arguments: ChangeBeforeSend.allCases) @MainActor
    func immediateSendWaitsForTheModelShownOnScreen(change: ChangeBeforeSend) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let original = OCModelReference(providerID: "fixture", modelID: "first")
        let effort = change == .effort || change == .rejectedEffort
        let rejected = change == .rejected || change == .rejectedEffort
        let first = effort ? original.withVariant("high") : .init(providerID: "fixture", modelID: "second")
        let last = change == .twice ? OCModelReference(providerID: "fixture", modelID: "third") : first
        let changes = thread.modelChanges
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        OCThreadProtocol.wire.withLock { $0.selectedModel = original.native }
        var recording = thread.session.raw
        recording["model"] = original.native
        thread.session = try OCSession(raw: recording)

        changes.choose(.init(model: first))
        let changeTask = thread.saveModelChanges { choice, expected in
            if choice.model == first {
                started.yield(())
                var gate = releases.makeAsyncIterator()
                _ = await gate.next()
                if rejected { throw OCError("Selection rejected.") }
            }
            var row = expected.raw
            row["model"] = choice.model.native
            OCThreadProtocol.wire.withLock { $0.selectedModel = choice.model.native }
            return try OCSession(raw: row)
        } settled: { result in
            if let confirmed = result.confirmed { thread.session = confirmed }
        }
        try #require(changeTask != nil)
        defer { started.finish() }
        var ready = starts.makeAsyncIterator()
        _ = try #require(await ready.next())
        if change == .twice { changes.choose(.init(model: last)) }
        #expect(changes.desired == last)

        thread.composer.text = "Answer with the selected model"
        // This is the same draft handoff regular Send uses, without waiting for the HTTP receipt.
        try #require(thread.submitDictatedDraft())
        await thread.synchronize()
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })

        release.finish()
        try await waitForDeliveryFixture { !thread.sending }
        let received = OCThreadProtocol.wire.withLock { $0.modelsAtPrompt }
        if rejected {
            #expect(received.isEmpty)
            #expect(thread.composer.pending?.text == "Answer with the selected model")
            #expect(thread.deliveryError == "Couldn’t confirm the selected model or effort. Your message wasn’t sent.")
            let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
            #expect(reopened.composer.pending == thread.composer.pending)
        } else {
            #expect(received == [last.native])
            #expect(thread.composer.pending == nil)
        }
    }

    @Test @MainActor func firstLocalMessageDoesNotUseAnotherModelOrReplaceADraft() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let chosen = OCModelReference(providerID: "ollama", modelID: "local")
        let other = OCModelReference(providerID: "fixture", modelID: "other")
        OCThreadProtocol.wire.withLock { $0.selectedModel = other.native }
        thread.composer.text = "Keep my existing draft"

        let id = try #require(thread.submitTutorialMessage("First local reply", requiring: chosen))
        try await waitForDeliveryFixture { thread.deliveryError != nil && !thread.sending }
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs }.isEmpty)
        #expect(thread.composer.pending?.id == id)
        #expect(thread.composer.pending?.requiredModel == chosen.native)
        #expect(thread.composer.text == "Keep my existing draft")

        OCThreadProtocol.wire.withLock { $0.selectedModel = chosen.native }
        await thread.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [id])
        #expect(OCThreadProtocol.wire.withLock { $0.modelsAtPrompt } == [chosen.native])
    }

    @Test @MainActor func leavingTheServerDoesNotWriteAnotherModelToIt() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let first = OCModelReference(providerID: "fixture", modelID: "first")
        let last = OCModelReference(providerID: "fixture", modelID: "last")
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer { release.finish(); started.finish() }
        var written: [OCModelReference] = []
        thread.modelChanges.choose(.init(model: first))
        let save = thread.saveModelChanges { choice, session in
            written.append(choice.model)
            started.yield(())
            var gate = releases.makeAsyncIterator()
            _ = await gate.next()
            return session
        } settled: { _ in
            Issue.record("The conversation was on a server we left.")
        }
        let saveTask = try #require(save)
        var ready = starts.makeAsyncIterator()
        _ = try #require(await ready.next())
        thread.modelChanges.choose(.init(model: last))

        thread.deactivate()
        release.finish()
        let confirmed = await saveTask.value

        #expect(!confirmed)
        #expect(written == [first])
        #expect(thread.modelChanges.desired == nil)
    }

    @Test @MainActor func aQueuedDraftIsNotSentUnderAModelChosenAfterSend() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture); OCThreadProtocol.releaseReceipt() }
        let thread = fixture.thread
        let chosen = OCModelReference(providerID: "fixture", modelID: "chosen")
        func select(_ model: OCValue) throws {
            var row = thread.session.raw
            row["model"] = model
            thread.session = try OCSession(raw: row)
            OCThreadProtocol.wire.withLock { $0.selectedModel = model }
        }
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }
        thread.composer.text = "Earlier message"
        try #require(thread.submitDictatedDraft())
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }

        thread.modelChanges.choose(.init(model: chosen))
        thread.composer.text = "Keep on the chosen model"
        try #require(thread.submitDictatedDraft())
        let save = thread.saveModelChanges { choice, _ in
            try select(choice.model.native)
            return thread.session
        } settled: { _ in }
        _ = await save?.value
        try select(OCModelReference(providerID: "fixture", modelID: "another").native)
        OCThreadProtocol.releaseReceipt()
        try await waitForDeliveryFixture { !thread.sending }

        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.map { $0["text"].string } } == ["Earlier message"])
        #expect(thread.composer.pending?.text == "Keep on the chosen model")
        #expect(thread.deliveryError != nil)
    }

    @Test @MainActor func aCoordinatorSwitchDoesNotRejectAnOrdinaryQueuedSend() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture); OCThreadProtocol.releaseReceipt() }
        let thread = fixture.thread
        let first = OCModelReference(providerID: "fixture", modelID: "first").native
        let second = OCModelReference(providerID: "fixture", modelID: "second").native
        var row = thread.session.raw
        row["model"] = first
        thread.session = try OCSession(raw: row)
        OCThreadProtocol.wire.withLock { $0.selectedModel = first; $0.gateNextReceipt = true }

        thread.composer.text = "Already sent"
        try #require(thread.submitDraft().saved)
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        thread.composer.text = "Send this too"
        try #require(thread.submitDraft().saved)

        // The server accepts a Coordinator change without waiting for either message.
        row["model"] = second
        thread.session = try OCSession(raw: row)
        OCThreadProtocol.wire.withLock { $0.selectedModel = second }
        OCThreadProtocol.releaseReceipt()
        try await waitForDeliveryFixture { !thread.sending }

        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.map { $0["text"].string } } == ["Already sent", "Send this too"])
        #expect(OCThreadProtocol.wire.withLock { $0.modelsAtPrompt } == [first, second])
        #expect(thread.deliveryError == nil)
    }

    @Test @MainActor func aNewModelWaitsForAPromptBeingAdmittedUnderThePreviousChoice() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseModelRead(); cleanup(fixture) }
        let thread = fixture.thread
        let chosen = OCModelReference(providerID: "fixture", modelID: "chosen")
        let next = OCModelReference(providerID: "fixture", modelID: "next")
        var row = thread.session.raw
        row["model"] = chosen.native
        thread.session = try OCSession(raw: row)
        OCThreadProtocol.wire.withLock { $0.selectedModel = chosen.native; $0.gateNextModelRead = true }
        thread.composer.text = "Use the chosen model"
        thread.modelChanges.choose(.init(model: chosen))
        let originalSave = thread.saveModelChanges { _, _ in throw OCError("The model was already selected.") } settled: { _ in }
        let sent = thread.submitDraft()
        try #require(sent.saved)
        _ = await originalSave?.value
        try await waitForDeliveryFixture { OCThreadProtocol.modelReadGate.withLock { $0 != nil } }

        thread.modelChanges.choose(.init(model: next))
        let nextSave = thread.saveModelChanges { choice, expected in
            var updated = expected.raw
            updated["model"] = choice.model.native
            OCThreadProtocol.wire.withLock { $0.selectedModel = choice.model.native }
            return try OCSession(raw: updated)
        } settled: { _ in }
        await thread.synchronize()
        #expect(OCThreadProtocol.wire.withLock { $0.selectedModel } == chosen.native)
        OCThreadProtocol.releaseModelRead()
        _ = await sent.delivery?.value
        _ = await nextSave?.value
        #expect(OCThreadProtocol.wire.withLock { $0.modelsAtPrompt } == [chosen.native])
        #expect(OCThreadProtocol.wire.withLock { $0.selectedModel } == next.native)
    }

    @Test @MainActor func stopDoesNotWaitForAModelSave() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        thread.modelChanges.choose(.init(model: .init(providerID: "fixture", modelID: "new")))
        let change = thread.saveModelChanges { _, _ in
            var gate = releases.makeAsyncIterator()
            _ = await gate.next()
            throw OCError("Model selection rejected.")
        } settled: { _ in }

        thread.composer.text = "The prompt waits for the model"
        try #require(thread.submitDraft().saved)
        thread.composer.text = "/stop"
        try #require(thread.submitDraft().saved)
        try await waitForDeliveryFixture { OCThreadProtocol.wire.withLock { $0.interrupts.count == 1 } }
        release.finish()
        _ = await change?.value
        try await waitForDeliveryFixture { !thread.sending }
        #expect(thread.composer.pending?.text == "The prompt waits for the model")
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })
    }

    @Test @MainActor func aLostReceiptStaysUncertainWhenTheModelCannotBeVerifiedOnRetry() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let model = OCModelReference(providerID: "fixture", modelID: "chosen")
        let id = "msg_fixture_model"
        thread.composer.pending = OCOutgoing(id: id, text: "Already admitted", files: [], requiredModel: model.native)
        OCThreadProtocol.wire.withLock { $0.selectedModel = model.native; $0.failPromptResponses = 1 }
        await thread.retry()
        #expect(thread.composer.pending?.id == id)
        // The existing retry loop has stopped. A manual retry must use this ID, not an editable copy.
        thread.deliveryError = "Still offline. Your message is saved on this device."
        let canRetry = thread.canRestoreUnsent, canEdit = thread.canEditUnsent
        #expect(canRetry && !canEdit)

        OCThreadProtocol.wire.withLock { $0.failAll = true }
        await thread.retry()
        #expect(thread.awaitingReceipt)
        thread.restoreUnsent()
        #expect(thread.composer.text.isEmpty && thread.composer.pending?.id == id)

        OCThreadProtocol.wire.withLock { $0.failAll = false }
        await thread.synchronize()
        #expect(thread.composer.pending == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [id])
    }

    @Test @MainActor func aConfirmedEffortCanBeRememberedAfterOpeningAnotherChat() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session, clearingUnread: false)
        let thread = try #require(workspace.thread)
        let (releases, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        var saved = false
        thread.saveModelPreferences {
            var gate = releases.makeAsyncIterator()
            _ = await gate.next()
            saved = !Task.isCancelled
        }
        let other = try OCSession(raw: ["id": "ses_other", "location": ["directory": "/fixture/project"]])
        workspace.select(other, clearingUnread: false)
        #expect(thread.canChangeModel)
        release.finish()
        try await waitForDeliveryFixture { !thread.canChangeModel }
        #expect(saved)
    }

    @Test @MainActor func aTaskThatOnlyCountsUpDoesNotRedrawItsConversation() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        func task(_ id: String, title: String = "Build", updated: Int, tokens: Int, idle: Int? = nil) throws -> OCSession {
            var time: OCValue = ["created": 1, "updated": .init(integerLiteral: updated)]
            if let idle { time["idle"] = .init(integerLiteral: idle) }
            return try OCSession(raw: ["id": .string(id), "title": .string(title), "parentID": .string(thread.id), "cost": 0,
                                       "time": time, "tokens": ["input": .init(integerLiteral: tokens)]])
        }
        func redraws(_ change: () throws -> Void) rethrows -> Bool {
            let changed = Mutex(false)
            withObservationTracking { _ = thread.transcriptChildren } onChange: { changed.withLock { $0 = true } }
            try change()
            return changed.withLock { $0 }
        }
        #expect(try redraws { thread.childSessions = [try task("ses_a", updated: 1, tokens: 1), try task("ses_b", updated: 1, tokens: 1)] })

        // OpenCode lists the task that worked last first.
        #expect(try !redraws { thread.childSessions = [try task("ses_b", updated: 5, tokens: 90), try task("ses_a", updated: 1, tokens: 1)] })
        #expect(thread.childSessions.first?.raw["tokens"]["input"].int == 90)

        #expect(try redraws { thread.childSessions = [try task("ses_b", updated: 6, tokens: 95, idle: 6), try task("ses_a", updated: 1, tokens: 1)] })
        #expect(try redraws { thread.childSessions = [try task("ses_b", title: "Test", updated: 6, tokens: 95, idle: 6), try task("ses_a", updated: 1, tokens: 1)] })
        #expect(try redraws { thread.childSessions = [try task("ses_a", updated: 1, tokens: 1)] })
        #expect(thread.transcriptChildren == thread.childSessions)
    }

    @Test @MainActor func onlyAQuestionInTheTaskListConcernsTheConversation() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        let channel = try OCSession(raw: ["id": "ses_parent", "title": "Channel"])
        func worker(updated: Int) throws -> OCSession {
            try OCSession(raw: ["id": "ses_worker", "title": "Worker", "parentID": "ses_parent",
                                "time": ["created": 1, "updated": .init(integerLiteral: updated)]])
        }
        workspace.isOnline = true
        workspace.taskDirectory = OCTaskDirectory(sessions: [channel, try worker(updated: 1)], active: ["ses_worker"])
        let changed = Mutex(false)
        withObservationTracking { _ = workspace.answerableTaskDecisions(under: channel) } onChange: { changed.withLock { $0 = true } }
        workspace.taskDirectory = OCTaskDirectory(sessions: [channel, try worker(updated: 9)], active: ["ses_worker"])
        #expect(!changed.withLock { $0 })

        let ask = try #require(OCTaskDecision(sessionID: "ses_worker", kind: .permission, raw: [
            "id": "per_1", "sessionID": "ses_worker", "action": "shell",
        ]))
        workspace.verifiedTaskDecisionOwners = ["ses_worker"]
        workspace.taskDirectory = OCTaskDirectory(sessions: [channel, try worker(updated: 9)], active: [], decisions: ["ses_worker": [ask]])
        #expect(changed.withLock { $0 })
        #expect(workspace.answerableTaskDecisions(under: channel).map(\.decision) == [ask])
        workspace.taskDirectory = nil
        #expect(workspace.answerableTaskDecisions(under: channel).isEmpty)
    }

    @Test @MainActor func aCoveredConversationIsDrawnOnceUntilItShowsAgain() {
        let kept = OCKept<Int>()
        var made = 0
        func draw(covered: Bool, id: String = "ses_a") -> Int {
            kept.value(covered: covered, id: id) { made += 1; return made }
        }
        #expect(draw(covered: false) == 1 && draw(covered: false) == 2)
        #expect(draw(covered: true) == 3 && draw(covered: true) == 3)
        #expect(draw(covered: true, id: "ses_b") == 4)
        #expect(draw(covered: false, id: "ses_b") == 5 && draw(covered: true, id: "ses_b") == 6)
    }

    @Test @MainActor func onlyADeliveryNotTypingChangesWhatWaitsForOne() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let changed = Mutex(false)
        withObservationTracking { _ = thread.hasPendingDelivery } onChange: { changed.withLock { $0 = true } }

        // The conversation asks this in its body, so a letter must not count as a change.
        thread.composer.text = "Check"
        thread.composer.text = "Check the build"
        #expect(!changed.withLock { $0 } && !thread.hasPendingDelivery)

        thread.composer.pending = OCOutgoing(id: "msg_waiting", text: "Check the build", files: [])
        #expect(changed.withLock { $0 } && thread.hasPendingDelivery)
        thread.saveDraft()
        #expect(OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile).hasPendingDelivery)
        thread.composer.pending = nil
        #expect(!thread.hasPendingDelivery)
    }

    @Test @MainActor func makeDraftReopensForTheSameServerAndConversation() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let idea = OCDraftFile.ArtifactDraft(prompt: "  Sketch the sign in flow", format: .whiteboard)
        thread.artifactDraft = idea
        try #require(thread.saveDraft())

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.artifactDraft == idea)
        #expect(!reopened.canSend)
        let otherSession = try OCSession(raw: ["id": "ses_other", "location": ["directory": "/fixture/project"]])
        let otherChat = OCThread(client: fixture.client, session: otherSession, profile: fixture.profile)
        let otherServer = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile + "-other")
        #expect(otherChat.artifactDraft == .init() && otherServer.artifactDraft == .init())

        thread.composer.text = "Check the build"
        await thread.submit()
        #expect(thread.composer.pending == nil)
        let afterChatSend = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(afterChatSend.artifactDraft == idea)
    }

    enum ArtifactChatState: CaseIterable, Sendable { case working, waitingForInput, offline, pending }

    @Test(arguments: ArtifactChatState.allCases) @MainActor func makeIdeaWaitsInTheDraftWhenChatCannotSend(state: ArtifactChatState) throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        switch state {
        case .working: thread.active = [thread.id]
        case .waitingForInput: thread.forms = [Self.question]
        case .offline: thread.markDisconnected()
        case .pending: thread.composer.pending = OCOutgoing(id: "msg_waiting", text: "Earlier request", files: [])
        }
        let pending = thread.composer.pending
        let attachment = OCComposeFile(name: "notes.txt", mime: "text/plain", data: Data("Keep".utf8))
        thread.composer.text = "Keep this too"
        thread.composer.files = [attachment]
        thread.artifactDraft = .init(prompt: "  Plan the release  ", format: .presentation)

        #expect(thread.artifactIdeaAction == .addToDraft)
        #expect(thread.submitArtifactIdea(.send))
        #expect(thread.artifactDraftNotice == "Idea saved to draft. Send it when ready.")
        #expect(!thread.sending && thread.artifactDraft == .init())
        #expect(thread.composer.text == "Keep this too\n\nMake a slide deck as an artifact: Plan the release")
        #expect(thread.composer.files == [attachment] && thread.composer.pending == pending)
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer == thread.composer)
    }

    @Test @MainActor func addingAnIdeaToTheDraftDoesNotSendWhenChatBecomesReady() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.artifactDraft = .init(prompt: "Map the work", format: .whiteboard)
        let action = thread.artifactIdeaAction
        #expect(action == .addToDraft)

        thread.loaded = true
        thread.connected = true
        #expect(thread.artifactIdeaAction == .send)
        try #require(thread.submitArtifactIdea(action))
        #expect(thread.artifactDraftNotice == "Idea saved to draft. Send it when ready.")
        #expect(thread.composer.text == "Make a whiteboard diagram as an artifact: Map the work")
        #expect(!thread.hasPendingDelivery)
    }

    @Test(arguments: [false, true]) @MainActor func makeKeepsAnIdeaSeparateFromACommand(wasReadyToSend: Bool) throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = wasReadyToSend
        thread.connected = wasReadyToSend
        let action = thread.artifactIdeaAction
        thread.markDisconnected()
        thread.composer.text = "/compact"
        thread.artifactDraft = .init(prompt: "Keep this idea", format: .document)
        let draft = thread.composer

        #expect(thread.artifactIdeaDraftIssue == "Send or clear the command in Chat first.")
        #expect(!thread.submitArtifactIdea(action))
        #expect(thread.composer == draft && !thread.hasPendingDelivery)

        thread.composer.text = ""
        #expect(thread.artifactIdeaDraftIssue == nil)
        #expect(thread.submitArtifactIdea(.addToDraft))
        #expect(thread.composer.text == "Make a document as an artifact: Keep this idea")
    }

    @Test @MainActor func makeIdeaIsPendingBeforeChatCanChange() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        await thread.synchronize()
        thread.composer.text = "Keep this draft"
        thread.artifactDraft = .init(prompt: "Map the work", format: .whiteboard)

        try #require(thread.submitArtifactIdea(thread.artifactIdeaAction))
        #expect(thread.artifactDraftNotice == nil)
        let pending = try #require(thread.composer.pending)
        #expect(pending.text == "Make a whiteboard diagram as an artifact: Map the work")
        #expect(thread.sending && thread.artifactDraft == .init())
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer == thread.composer)

        thread.forms = [Self.question]
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question] }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while thread.sending {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(thread.composer.pending == nil && thread.composer.text == "Keep this draft")
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
        #expect(OCThreadProtocol.wire.withLock { $0.closedForms.isEmpty })
    }

    @Test @MainActor func makeIdeaStaysInMakeIfTheHandoffCannotBeSaved() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        try FileManager.default.createDirectory(at: fixture.draftPath, withIntermediateDirectories: true)
        let idea = OCDraftFile.ArtifactDraft(prompt: "Keep this idea", format: .document)
        thread.artifactDraft = idea

        #expect(!thread.submitArtifactIdea(.addToDraft))
        #expect(thread.artifactDraftNotice == nil)
        #expect(thread.artifactDraft == idea && thread.composer.isEmpty && thread.composer.pending == nil)
    }

    @Test(arguments: [false, true]) @MainActor
    func followUpsWaitInOrderForEarlierDelivery(confirmFromHistory: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock {
            $0.activeIDs = [thread.id]
            $0.gateNextReceipt = true
        }
        await thread.synchronize()
        try #require(thread.working)

        thread.composer.text = "First"
        let first = Task { await thread.submit() }
        defer { first.cancel(); OCThreadProtocol.releaseReceipt() }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }

        thread.composer.text = "Second"
        let canSendSecond = thread.canSend
        #expect(canSendSecond)
        await thread.submit()
        #expect(thread.composer.text.isEmpty)

        if confirmFromHistory { await thread.synchronize() }
        thread.composer.text = "Third"
        let canSendThird = thread.canSend
        #expect(canSendThird)
        await thread.submit()
        #expect(thread.composer.text.isEmpty)
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.map { $0["text"].string } } == ["First"])
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer == thread.composer)

        OCThreadProtocol.releaseReceipt(dropped: confirmFromHistory)
        _ = await first.value
        try await waitForDeliveryFixture { !thread.hasPendingDelivery }
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.map { $0["text"].string } } == ["First", "Second", "Third"])
        #expect(OCThreadProtocol.wire.withLock { Set($0.sentPromptIDs).count } == 3)
    }

    @Test @MainActor func editingARejectedHeadDoesNotSendTheFollowUpFirst() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.rejectPromptOnce = 400 }
        thread.composer.text = "First"
        await thread.submit()
        thread.composer.text = "Second"
        await thread.submit()

        try #require(thread.canRestoreUnsent)
        thread.restoreUnsent()
        #expect(thread.composer.text == "First")
        thread.composer.text = "First corrected"
        await thread.submit()
        try await waitForDeliveryFixture { !thread.hasPendingDelivery }
        let submitted = OCThreadProtocol.wire.withLock { $0.promptBodies.map { $0["text"].string } }
        #expect(submitted == ["First", "First corrected", "Second"])
    }

    @Test @MainActor func givingUpAnEditedMessageDoesNotStrandTheOnesAfterItEvenAfterReopening() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.rejectPromptOnce = 400 }
        for text in ["First", "Second", "Third"] {
            fixture.thread.composer.text = text
            await fixture.thread.submit()
        }
        #expect(!fixture.thread.canSendWaiting)
        fixture.thread.restoreUnsent()
        fixture.thread.composer.text = ""
        fixture.thread.saveDraft()

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer.queued?.map(\.text) == ["Second", "Third"])
        try #require(reopened.canSendWaiting)
        reopened.sendWaiting()
        reopened.sendWaiting()
        try await waitForDeliveryFixture { !reopened.hasPendingDelivery }
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.map { $0["text"].string } } == ["First", "Second", "Third"])
        #expect(OCThreadProtocol.wire.withLock { Set($0.sentPromptIDs).count } == 3)
    }

    @Test @MainActor func messagesWaitingWhenTheAppClosedDuringASendArriveOnceAndInOrder() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseReceipt(); cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }
        fixture.thread.composer.text = "First"
        let first = Task { await fixture.thread.submit() }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        fixture.thread.composer.text = "Second"
        await fixture.thread.submit()
        // The process ends here. OpenCode has the first message, and this device never hears about it.
        fixture.thread.deactivate()
        OCThreadProtocol.releaseReceipt(dropped: true)
        _ = await first.value

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer.pending?.text == "First" && reopened.composer.queued?.map(\.text) == ["Second"])
        await reopened.appear()
        try await waitForDeliveryFixture { !reopened.hasPendingDelivery }
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.map { $0["text"].string } } == ["First", "Second"])
        #expect(OCThreadProtocol.wire.withLock { Set($0.sentPromptIDs).count } == 2)
    }

    @Test @MainActor func acceptedSendAfterTransportDropRetiresWithoutResendingOrTouchingNewDraft() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }

        fixture.thread.composer.text = "Check the build"
        await fixture.thread.submit()
        let pending = try #require(fixture.thread.composer.pending)
        #expect(pending.id.hasPrefix("msg_"))
        #expect(fixture.thread.deliveryError == "Reconnecting to confirm delivery…")
        #expect(FileManager.default.fileExists(atPath: fixture.draftPath.path))

        let attachment = OCComposeFile(name: "fixture.txt", mime: "text/plain", data: Data("fixture".utf8))
        fixture.thread.composer.text = "A separate draft"
        fixture.thread.composer.files = [attachment]
        fixture.thread.saveDraft()
        fixture.thread.restoreUnsent()
        #expect(fixture.thread.composer.pending == pending)
        #expect(fixture.thread.composer.text == "A separate draft")
        #expect(fixture.thread.composer.files == [attachment])

        // Confirm the pending receipt by exact native identity even when it
        // has already been pushed outside the newest page.
        let newer = (1...70).map { rawMessage("msg_new_\($0)", "Newer") }
        OCThreadProtocol.wire.withLock { $0.messages += newer }
        await fixture.thread.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
        #expect(fixture.thread.composer.pending == nil && fixture.thread.deliveryError == nil)
        #expect(fixture.thread.composer.text == "A separate draft" && fixture.thread.composer.files == [attachment])
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer == fixture.thread.composer)
    }

    @Test @MainActor func returningFromBackgroundConfirmsTheAcceptedPromptWithoutOfferingResend() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session, clearingUnread: false)
        let thread = try #require(workspace.thread)
        await workspace.synchronize()
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }

        thread.composer.text = "A message that reaches OpenCode"
        let send = Task { await thread.submit() }
        defer { send.cancel(); OCThreadProtocol.releaseReceipt() }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        let id = try #require(thread.composer.pending?.id)
        workspace.suspend()
        OCThreadProtocol.releaseReceipt(dropped: true)
        _ = await send.value

        let canRestore = thread.canRestoreUnsent
        #expect(!canRestore, "A lost receipt is not proof the prompt wasn't sent.")
        await workspace.synchronize()
        #expect(thread.composer.pending == nil && thread.deliveryError == nil)
        #expect(thread.rows.filter { $0.id == id }.count == 1)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [id])
    }

    @Test(arguments: [false, true]) @MainActor
    func aNewPromptHasALocalBubbleUntilOpenCodeConfirmsIt(working: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        if working { OCThreadProtocol.wire.withLock { $0.activeIDs = [thread.id] } }
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }
        thread.composer.text = "Show this while it sends."

        let submission = thread.submitDraft()
        defer { submission.delivery?.cancel(); OCThreadProtocol.releaseReceipt() }
        try #require(submission.saved)
        let item = try #require(thread.localPrompts.first)
        #expect(thread.working == working && thread.rows.isEmpty)
        #expect(thread.localMessage(item)?.id == item.id && thread.localMessage(item)?.text == "Show this while it sends.")
        #expect(thread.visibleInbox.isEmpty && thread.awaitingReceipt)
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        #expect(thread.localPrompts.map(\.id) == [item.id] && thread.awaitingReceipt)
        thread.inbox = [["id": .string(item.id), "type": "user", "payload": ["text": .string(item.sentText)]]]
        #expect(thread.transcriptInbox.isEmpty && thread.localPrompts.map(\.id) == [item.id] && thread.awaitingReceipt)

        OCThreadProtocol.releaseReceipt()
        await submission.delivery?.value
        #expect(thread.localPrompts.isEmpty && !thread.awaitingReceipt)
        #expect(thread.rows.map(\.id) == [item.id] && thread.visibleInbox.isEmpty)
    }

    @Test @MainActor func unacceptedSendRetriesTheOriginalNativeID() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.failBeforeAcceptance = true }
        fixture.thread.composer.text = "Retry after a dropped request"
        await fixture.thread.submit()
        let pending = try #require(fixture.thread.composer.pending)
        await fixture.thread.retry()
        let (sentIDs, stored) = OCThreadProtocol.wire.withLock { ($0.sentPromptIDs, $0.messages) }
        #expect(sentIDs == [pending.id, pending.id])
        #expect(stored.map { $0["id"].string } == [pending.id])
        #expect(fixture.thread.composer.pending == nil)
    }

    @Test(arguments: [false, true]) @MainActor func stoppingAStalledPromptKeepsItsIDUntilOpenCodeConfirmsIt(accepted: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        defer { OCThreadProtocol.releaseHistory() }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock {
            $0.holdNextPrompt = true
            $0.failBeforeAcceptance = !accepted
        }
        thread.composer.text = "Check the build"
        thread.composer.files = [OCComposeFile(name: "fixture.txt", mime: "text/plain", data: Data("fixture".utf8))]
        let send = Task { await thread.submit() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while OCThreadProtocol.wire.withLock({ $0.sentPromptIDs.isEmpty }) {
            guard clock.now < deadline else { throw OCError("Missing stalled prompt request.") }
            try await clock.sleep(for: .milliseconds(10))
        }
        let pending = try #require(thread.composer.pending)
        #expect(thread.sending && thread.canStopTrying)
        OCThreadProtocol.wire.withLock { wire in
            // A matching copy with another ID cannot settle this send.
            wire.messages.append(rawMessage("msg_other", pending.sentText))
            if accepted { wire.messages += (1...60).map { rawMessage("msg_new_\($0)", "Newer") } }
            wire.holdNextHistory = true
        }

        let stop = Task { await thread.stopTrying() }
        let cancelDeadline = clock.now.advanced(by: .seconds(3))
        while thread.sending || OCThreadProtocol.wire.withLock({ $0.stoppedPromptRequests == 0 })
            || OCThreadProtocol.historyGate.withLock({ $0 == nil }) {
            guard clock.now < cancelDeadline else { throw OCError("The stalled request did not reach confirmation.") }
            try await clock.sleep(for: .milliseconds(10))
        }
        _ = await send.value
        #expect(!thread.canRestoreUnsent)
        thread.restoreUnsent()
        #expect(thread.composer.pending?.id == pending.id && thread.composer.text.isEmpty)

        if accepted { thread.composer.text = "A separate draft" }
        OCThreadProtocol.releaseHistory()
        await stop.value
        #expect(!thread.canStopTrying)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])

        if accepted {
            #expect(thread.composer.pending == nil && thread.deliveryError == nil)
            #expect(thread.composer.text == "A separate draft")
            return
        }

        var stopped = pending
        stopped.stopped = true
        #expect(thread.canRestoreUnsent && thread.composer.pending == stopped)
        #expect(!thread.canEditUnsent)
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        thread.deactivate()
        defer { reopened.deactivate() }
        await reopened.appear()
        #expect(reopened.composer.pending == stopped)
        try await clock.sleep(for: .milliseconds(1_200))
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
        await reopened.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id, pending.id])
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.first == $0.promptBodies.last })
        #expect(reopened.composer.pending == nil)
    }

    @Test @MainActor func sendingAgainAfterStopKeepsConfirmingAnUncertainSend() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.composer.pending = OCOutgoing(id: "msg_stopped", text: "Check the build.", files: [], stopped: true)
        try #require(thread.saveDraft())
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }

        await thread.retry()

        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == ["msg_stopped"])
        #expect(thread.composer.pending?.id == "msg_stopped" && thread.composer.pending?.stopped == nil)
        #expect(thread.canStopTrying)
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(saved.pending == thread.composer.pending)

        await thread.synchronize()
        #expect(thread.composer.pending == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == ["msg_stopped"])
    }

    @Test @MainActor func slashCommandErrorsNeverAutoRetry() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.commandFailure = .transport }

        fixture.thread.composer.text = "/review main"
        await fixture.thread.submit()
        let pending = try #require(fixture.thread.composer.pending)
        #expect(pending.isCommand)
        #expect(fixture.thread.deliveryError == "Command delivery is uncertain. Check the conversation before sending it again.")
        await fixture.thread.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.commandCalls } == 1)

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer.pending?.isCommand == true)
        #expect(reopened.deliveryError == "Check command history before sending this again.")
        await reopened.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.commandCalls } == 1)

        fixture.thread.restoreUnsent()
        #expect(fixture.thread.composer.pending == nil && fixture.thread.composer.text == "/review main")

        OCThreadProtocol.wire.withLock { $0.commandFailure = .status(500) }
        fixture.thread.composer.text = "/compact"
        await fixture.thread.submit()
        #expect(fixture.thread.composer.pending?.isCommand == true)
        #expect(fixture.thread.deliveryError != nil && fixture.thread.deliveryError != "Reconnecting to confirm delivery…")
        await fixture.thread.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.commandCalls } == 2)
    }

    @Test @MainActor func shorteningWaitsForTheSubmittedCompactionFailure() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { wire in
            wire.acceptsCompaction = true
            wire.messages = [["id": "msg_previous", "type": "compaction", "status": "failed",
                              "error": ["message": "Earlier failure"]]]
        }
        do {
            try await fixture.thread.shortenHistory()
            Issue.record("A compaction receipt should not count as a finished summary.")
        } catch let error as OCError {
            #expect(error.localizedDescription == "The model refused the summary.")
        }
        #expect(OCThreadProtocol.wire.withLock { $0.commandCalls == 1 && $0.compactionReads == 3 })
    }

    @Test @MainActor func aSlashCommandDuringAReplyJoinsIt() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.activeIDs = [fixture.session.id] }
        await fixture.thread.synchronize()
        #expect(fixture.thread.working)

        fixture.thread.composer.text = "/review main branch"
        await fixture.thread.submit()
        #expect(fixture.thread.deliveryError == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.commandBodies } == [
            ["name": "review", "text": "main branch", "delivery": "steer"],
        ])
    }

    @Test @MainActor func skillCommandsRequireAnExactNativeIDWithoutAttachments() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }

        fixture.thread.composer.text = "fix"
        fixture.thread.composer.insert("/skills fixture")
        await fixture.thread.submit()
        #expect(fixture.thread.deliveryError == "Choose Edit to send the skill and your message separately.")
        #expect(fixture.thread.composer.pending?.text == "/skills fixture fix")
        #expect(OCThreadProtocol.wire.withLock { $0.skillBodies.isEmpty && $0.commandBodies.isEmpty })
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer.pending == fixture.thread.composer.pending)
        #expect(reopened.deliveryError == fixture.thread.deliveryError)
        fixture.thread.restoreUnsent()
        #expect(fixture.thread.composer.text == "/skills fixture fix")
        await fixture.thread.submit()
        #expect(fixture.thread.deliveryError == "Choose Edit to send the skill and your message separately.")
        #expect(OCThreadProtocol.wire.withLock { $0.skillBodies.isEmpty })
        fixture.thread.restoreUnsent()

        for invalid in ["/skills", "/skills fixture"] {
            fixture.thread.composer.text = invalid
            fixture.thread.composer.files = invalid == "/skills" ? [] : [
                OCComposeFile(name: "fixture.txt", mime: "text/plain", data: Data("fixture".utf8)),
            ]
            await fixture.thread.submit()
            #expect(fixture.thread.deliveryError != nil)
            #expect(OCThreadProtocol.wire.withLock { $0.skillBodies.isEmpty && $0.commandBodies.isEmpty })
            fixture.thread.restoreUnsent()
        }
        fixture.thread.composer.files = []

        for valid in ["/skills fixture", "/skills release notes", "/skills fixture fix"] {
            fixture.thread.composer.text = valid
            await fixture.thread.submit()
            #expect(fixture.thread.deliveryError == nil)
        }
        #expect(OCThreadProtocol.wire.withLock { $0.skillBodies } == [
            ["id": "fixture"], ["id": "release notes"], ["id": "fixture fix"],
        ])
    }

    @Test @MainActor func selectedWorkerReachesGenericCommandAsANativeAgent() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        fixture.thread.composer.text = "/review main branch"
        fixture.thread.composer.insert("@worker")
        await fixture.thread.submit()
        #expect(fixture.thread.deliveryError == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.commandBodies } == [
            ["name": "review", "text": "main branch @worker", "agents": [["name": "worker"]], "delivery": "steer"]
        ])
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })
    }

    @Test @MainActor func standaloneCommandWithUserTextKeepsThePendingDraftInsteadOfDispatching() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        for command in ["/compact keep this text", "/stop keep this text"] {
            fixture.thread.composer.text = command
            await fixture.thread.submit()
            #expect(fixture.thread.deliveryError != nil)
            #expect(fixture.thread.composer.pending?.text == command)
            #expect(OCThreadProtocol.wire.withLock { $0.commandBodies.isEmpty && $0.promptBodies.isEmpty })
            fixture.thread.restoreUnsent()
            #expect(fixture.thread.composer.text == command)
        }
    }

    @Test @MainActor func selectedWorkerWithPunctuationReachesNativePrompt() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        fixture.thread.composer.insert("@worker")
        fixture.thread.composer.text = "@worker, check"
        await fixture.thread.submit()
        #expect(fixture.thread.deliveryError == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.first?["agents"] } == [["name": "worker"]])
    }

    @Test @MainActor func activeStatusClearsOnDisconnectAndIdle() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock {
            $0.activeIDs = [fixture.session.id, "ses_child"]
            $0.children = [["id": "ses_child", "title": "Worker", "parentID": .string(fixture.session.id)]]
        }

        await fixture.thread.synchronize()
        #expect(fixture.thread.connected && fixture.thread.working && fixture.thread.runningChildren == 1)
        #expect(fixture.thread.active == [fixture.session.id, "ses_child"])

        OCThreadProtocol.wire.withLock { $0.failAll = true }
        await fixture.thread.synchronize()
        #expect(!fixture.thread.connected && fixture.thread.active.isEmpty && !fixture.thread.working)
        #expect(fixture.thread.runningChildren == 0 && fixture.thread.error != nil)

        OCThreadProtocol.wire.withLock { $0.failAll = false; $0.activeIDs = [] }
        await fixture.thread.synchronize()
        #expect(fixture.thread.connected && fixture.thread.active.isEmpty && !fixture.thread.working)
        #expect(fixture.thread.runningChildren == 0 && fixture.thread.error == nil)
    }

    @Test @MainActor func postedReceiptStaysOnScreenUntilTheNextPageAndNeverDuplicatesItsEcho() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.messages = [rawMessage("prior", "The prior exchange.")] }
        await fixture.thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.holdNextHistory = true }
        fixture.thread.composer.text = "Show me the status."
        let send = Task { await fixture.thread.submit() }
        defer { send.cancel(); OCThreadProtocol.releaseHistory() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while OCThreadProtocol.historyGate.withLock({ $0 == nil }) {
            guard clock.now < deadline else { throw OCError("Missing delayed read after sending.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.thread.rows.map(\.id) == ["prior"])
        let queued = try #require(fixture.thread.visibleInbox.first)
        #expect(queued.text == "Show me the status.")
        #expect(queued.ownerMessage?.id == queued.id && queued.ownerMessage?.text == "Show me the status.")
        let inboxRow: OCValue = ["id": .string(queued.id), "type": "user", "payload": ["text": "Show me the status."]]
        fixture.thread.inbox = [inboxRow]
        #expect(fixture.thread.visibleInbox.count == 1)
        OCThreadProtocol.releaseHistory()
        _ = await send.value
        #expect(fixture.thread.rows.map(\.id) == ["prior", queued.id])
        fixture.thread.inbox = [inboxRow]
        #expect(fixture.thread.visibleInbox.isEmpty)
    }

    @Test @MainActor func aConfirmedPromptStaysVisibleWhenTheFollowingRefreshFails() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.activeIDs = [thread.id] }
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.holdNextHistory = true }
        thread.composer.text = "Already accepted"
        let send = Task { await thread.submit() }
        defer { send.cancel(); OCThreadProtocol.releaseHistory() }
        try await waitForDeliveryFixture { OCThreadProtocol.historyGate.withLock { $0 != nil } }
        let accepted = try #require(thread.visibleInbox.first)
        let failed = OCThreadProtocol.historyGate.withLock { gate in defer { gate = nil }; return gate }
        failed?.drop()
        _ = await send.value
        #expect(thread.composer.pending == nil)
        #expect(thread.visibleInbox.map(\.id) == [accepted.id])

        await thread.synchronize()
        #expect(thread.rows.map(\.id) == [accepted.id])
        #expect(thread.visibleInbox.isEmpty)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [accepted.id])
    }

    @Test @MainActor func anAdmittedInboxMessageStaysVisibleAcrossDisconnectAndPromotion() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let pending: OCValue = ["id": "msg_admitted", "type": "user", "sessionID": .string(thread.id),
                                "payload": ["text": "Already sent", "metadata": [OCSessionClient.ownerKey: true]]]
        OCThreadProtocol.wire.withLock { $0.inbox = [pending]; $0.activeIDs = [thread.id] }
        await thread.synchronize()
        #expect(thread.working && thread.rows.isEmpty && thread.visibleInbox.map(\.id) == ["msg_admitted"])

        OCThreadProtocol.wire.withLock { $0.failAll = true }
        await thread.synchronize()
        #expect(!thread.connected && thread.visibleInbox.map(\.id) == ["msg_admitted"])

        OCThreadProtocol.wire.withLock {
            $0.failAll = false
            $0.inbox = []
            $0.messages = [rawMessage("msg_admitted", "Already sent")]
        }
        await thread.synchronize()
        #expect(thread.rows.map(\.id) == ["msg_admitted"] && thread.visibleInbox.isEmpty)
    }

    @Test @MainActor func answeringAWaitingMessageDoesNotInterruptWorkThatAlreadyStarted() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let pending: OCValue = ["id": "msg_admitted", "type": "user", "sessionID": .string(thread.id),
                                "payload": ["text": "Already sent", "metadata": [OCSessionClient.ownerKey: true]]]
        OCThreadProtocol.wire.withLock { $0.inbox = [pending] }
        await thread.synchronize()
        #expect(thread.connected && !thread.working)
        OCThreadProtocol.wire.withLock { $0.activeIDs = [thread.id] }

        await thread.answerWaiting()

        #expect(thread.working)
        #expect(OCThreadProtocol.wire.withLock { $0.interrupts }.isEmpty)

        OCThreadProtocol.wire.withLock { $0.activeIDs = [] }
        await thread.answerWaiting("msg_admitted")
        #expect(!thread.working && thread.error == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.interrupts } == [true])
    }

    @Test @MainActor func answeringTwoWaitingMessagesResumesTheConversationOnlyOnce() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let ids = ["msg_first", "msg_second"]
        OCThreadProtocol.wire.withLock { wire in
            wire.inbox = ids.map { id in
                ["id": .string(id), "type": "user", "sessionID": .string(thread.id),
                 "payload": ["text": "Already sent", "metadata": [OCSessionClient.ownerKey: true]]]
            }
        }
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.holdNextHistory = true }
        let first = Task { await thread.answerWaiting(ids[0]) }
        defer { first.cancel(); OCThreadProtocol.releaseHistory() }
        try await waitForDeliveryFixture { OCThreadProtocol.historyGate.withLock { $0 != nil } }
        var secondTapped = false
        let second = Task {
            secondTapped = true
            await thread.answerWaiting(ids[1])
        }
        defer { second.cancel() }
        try await waitForDeliveryFixture { secondTapped }
        OCThreadProtocol.releaseHistory()
        await first.value
        await second.value
        #expect(OCThreadProtocol.wire.withLock { $0.interrupts } == [true])
    }

    @Test @MainActor func transcriptReadersReuseClosedTurnProofWhileWordsStream() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        let intake = try OCMessage(raw: ["id": "msg_check", "type": "synthetic",
            "text": "Background check.", "metadata": ["source": "subagent"]])
        let finished = try OCMessage(raw: ["id": "msg_result", "type": "assistant", "finish": "stop",
            "content": [["type": "text", "text": "The sample is ready.\n<quiet>No update.</quiet>"]]])
        let idle = try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"])
        let live = try OCMessage(raw: ["id": "msg_live", "type": "assistant",
            "content": [["type": "text", "text": "Visible words"]]])
        thread.rows = [intake, finished, idle, live]
        let text = OCWrittenText(messageID: live.id, ordinal: 0)
        thread.beginText(text)
        thread.finishText(text, "Visible words")

        let invalidated = Mutex(false)
        let initial = withObservationTracking { thread.quietTurns.replyIDs } onChange: {
            invalidated.withLock { $0 = true }
        }
        #expect(initial == [finished.id])
        for word in [" keep", " arriving", "."] {
            #expect(thread.append(word, to: text))
            let rows = thread.transcriptRows
            let turns = thread.quietTurns
            #expect(OCNewReply.latest(in: rows, quietTurns: turns) == nil)
            #expect(OCNewReply.delivered(in: rows, quietTurns: thread.quietTurns).isEmpty)
            #expect(OCInternalMessages.project(in: rows, shown: [finished.id, live.id],
                                               quietTurns: thread.quietTurns).items.flatMap(\.notes).map(\.text) ==
                    ["The sample is ready."])
        }
        #expect(!invalidated.withLock { $0 })
        #expect(thread.quietTurnScans == 1)
        #expect(thread.quietTurnClassifications == 1)

        let mask = thread.messageDeletions
        mask.update(["available": true, "revision": 1, "removedIDs": ["msg_result"], "rootIDs": ["msg_result"]],
                    generation: mask.generation)
        #expect(thread.quietTurns.anchors(removed: mask.removedIDs).isEmpty)
        #expect(thread.quietTurnScans == 1)

        let replacement = try OCMessage(raw: ["id": "msg_result", "type": "assistant", "finish": "stop",
            "content": [["type": "text", "text": "I found a discrepancy."]]])
        thread.rows = [intake, replacement, idle, live]
        #expect(thread.quietTurns.replyIDs.isEmpty)
        #expect(thread.quietTurnScans == 2)
        #expect(thread.quietTurnClassifications == 2)
    }

    @Test @MainActor func timelineReusesItsFilteredRowsAcrossTypingAndLiveWords() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        let first = try OCMessage(raw: rawMessage("msg_first", "First"))
        let second = try OCMessage(raw: rawMessage("msg_second", "Second"))
        let reply = try OCMessage(raw: ["id": "msg_live", "type": "assistant",
            "content": [["type": "text", "text": "Already visible"]]])
        thread.rows = [first, second, reply]
        let unfiltered = thread.transcriptRows
        func sharesRows(_ a: [OCMessage], _ b: [OCMessage]) -> Bool {
            a.withUnsafeBufferPointer { left in b.withUnsafeBufferPointer { left.baseAddress == $0.baseAddress } }
        }
        #expect(sharesRows(thread.timelineRows, unfiltered))

        func mask(_ ids: [String], at revision: Int) {
            thread.messageDeletions.update(["available": true, "revision": .number(Decimal(revision)),
                "removedIDs": .array(ids.map(OCValue.string)), "rootIDs": .array(ids.map(OCValue.string))],
                generation: thread.messageDeletions.generation)
        }
        mask([first.id], at: 1)
        let projection = thread.timelineRows
        #expect(projection.map(\.id) == [second.id, reply.id])
        thread.composer.text = "Draft"
        #expect(sharesRows(thread.timelineRows, projection))
        let text = OCWrittenText(messageID: reply.id, ordinal: 0)
        thread.beginText(text)
        thread.finishText(text, "Already visible")
        let structural = thread.transcriptRevision
        #expect(thread.append(" and streaming", to: text))
        #expect(thread.transcriptRevision == structural)
        #expect(sharesRows(thread.timelineRows, projection))
        let projected = try #require(thread.timelineRows.last)
        #expect(thread.displayingLiveWords(in: projected).parts.last?.text == "Already visible and streaming")

        mask([second.id], at: 2)
        #expect(thread.timelineRows.map(\.id) == [first.id, reply.id])
        mask([second.id, reply.id], at: 3)
        #expect(thread.timelineRows.map(\.id) == [first.id])
        let later = try OCMessage(raw: rawMessage("msg_third", "Third"))
        thread.rows.append(later)
        #expect(thread.timelineRows.map(\.id) == [first.id, later.id])
        mask([], at: 4)
        #expect(sharesRows(thread.timelineRows, thread.transcriptRows))
        #expect(thread.timelineRows.contains(where: { $0.id == reply.id }))
    }

    @Test @MainActor func continuingAVisibleFinalPartOnlyPublishesWordsToItsRow() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        let reply = try OCMessage(raw: ["id": "msg_live", "type": "assistant", "content": [
            ["type": "text", "text": "Context before a tool"],
            ["type": "tool", "name": "shell", "id": "call", "state": ["status": "completed"]],
            ["type": "text", "text": "Already visible"],
        ]])
        thread.rows = try (0..<600).map { index in
            try OCMessage(raw: rawMessage("msg_\(index)", "Prior prompt \(index)"))
        } + [reply]
        let text = OCWrittenText(messageID: reply.id, ordinal: 1)
        thread.beginText(text)
        thread.finishText(text, "Already visible")

        let changedHistory = Mutex(false)
        let changedRow = Mutex(false)
        withObservationTracking { _ = thread.transcriptRows } onChange: { changedHistory.withLock { $0 = true } }
        withObservationTracking { _ = thread.displayingLiveWords(in: reply) } onChange: { changedRow.withLock { $0 = true } }
        for words in [" and", " getting", " longer"] {
            #expect(thread.append(words, to: text))
        }
        #expect(!changedHistory.withLock { $0 })
        #expect(changedRow.withLock { $0 })
        #expect(thread.rows.last?.parts.last?.text == "Already visible and getting longer")
        #expect(thread.transcriptRows.last == thread.rows.last)

        // Projected parts retain native offsets even when a held or folded part is masked.
        var raw = reply.raw
        raw["content"] = .array([.null, reply.parts[1].raw, reply.parts[2].raw])
        let foldedFirst = try OCMessage(raw: raw)
        let displayed = thread.displayingLiveWords(in: foldedFirst)
        #expect(displayed.parts[0].raw == .null)
        #expect(displayed.parts.last?.text == "Already visible and getting longer")
        raw["content"] = .array([.null, reply.parts[1].raw, .null])
        let heldLast = try OCMessage(raw: raw)
        #expect(thread.displayingLiveWords(in: heldLast) == heldLast)
    }

    @Test @MainActor func firstReadableWordsAndTaskLinkBoundariesStillProjectHistory() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        let reply = try OCMessage(raw: ["id": "msg_live", "type": "assistant", "content": [["type": "text", "text": ""]]])
        thread.rows = [reply]
        let text = OCWrittenText(messageID: reply.id, ordinal: 0)
        thread.beginText(text)
        func projects(_ change: () -> Bool) -> Bool {
            let changed = Mutex(false)
            withObservationTracking { _ = thread.transcriptRows } onChange: { changed.withLock { $0 = true } }
            #expect(change())
            return changed.withLock { $0 }
        }
        #expect(projects { thread.append("Pi", to: text) })
        let report = try OCMessage(raw: ["id": "msg_report", "type": "synthetic", "text": "Ready",
            "metadata": ["source": "subagent", "childID": "ses_child", "state": "completed"]])
        thread.rows.insert(report, at: 0)
        thread.childSessions = [try OCSession(raw: ["id": "ses_child", "parentID": .string(thread.id), "title": "Picture"])]
        func links() throws -> [OCTranscriptReplyLink] {
            let rows = thread.transcriptRows
            let part = try #require(rows.last?.parts.last?.id)
            return OCTranscriptChildIndex(messages: rows, children: thread.transcriptChildren, parentID: thread.id).replyLinks(for: part)
        }
        #expect(try links().isEmpty)
        #expect(projects { thread.append("cture", to: text) })
        #expect(try links().map(\.reportID) == [report.id])
        #expect(projects { thread.append(String(repeating: "w", count: 2_400), to: text) })
        #expect(try links().isEmpty)
        #expect(!projects { thread.append(" tail", to: text) })
        #expect(thread.rows.last?.parts.last?.text?.hasSuffix(" tail") == true)

        var snapshot = try #require(thread.rows.last?.raw)
        snapshot["finish"] = "stop"
        thread.rows = [try OCMessage(raw: snapshot)]
        #expect(thread.append(" ignored", to: text))
        #expect(thread.rows.last?.parts.last?.text?.hasSuffix(" tail") == true)
        #expect(thread.displayingLiveWords(in: reply) == reply)
    }

    @Test @MainActor func closingQuietMarkupInAFoldedReplyProjectsTheNewlyVisibleAnswer() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        let handoff = try OCMessage(raw: ["id": "msg_handoff", "type": "user", "text": "Check the sample",
            "metadata": ["unbound.from": ["kind": "agent", "sessionID": "ses_worker"]]])
        let reply = try OCMessage(raw: ["id": "msg_live", "type": "assistant", "content": [
            ["type": "text", "text": "Working note"],
            ["type": "tool", "name": "shell", "id": "call", "state": ["status": "completed"]],
            ["type": "text", "text": "<quiet>Internal"],
            ["type": "text", "text": "Draft"],
        ]])
        thread.rows = [handoff, reply]

        func readableReply() -> Bool {
            let rows = thread.transcriptRows
            let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: thread.id)
            let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
            return OCInternalMessages.items(in: rows, shown: shown).contains { $0.id == reply.id && $0.showsMessage }
        }
        #expect(reply.hasConversationContent)
        #expect(!readableReply(), "The only readable part folds into the handoff before the quiet markup closes.")
        let changed = Mutex(false)
        withObservationTracking { _ = readableReply() } onChange: { changed.withLock { $0 = true } }
        let text = OCWrittenText(messageID: reply.id, ordinal: 2)
        thread.beginText(text)
        thread.finishText(text, "Draft")
        #expect(thread.append("</quiet>\nActual answer", to: text))
        #expect(readableReply())
        #expect(changed.withLock { $0 }, "A row that becomes readable after folding must be mounted immediately.")
    }

    @Test(arguments: [60, 600]) @MainActor
    func streamingDoesNotInvalidateEditedMessages(historyCount: Int) throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        let inspections = Set([historyCount / 4, historyCount / 2, 3 * historyCount / 4])
        let prefix = try (0..<historyCount).map { index in
            let id = "msg_\(index)"
            guard inspections.contains(index) else { return try OCMessage(raw: rawMessage(id, "Prior message")) }
            return try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": "tool-calls", "content": [
                ["type": "tool", "name": "read", "id": .string("read_\(index)"), "state": [
                    "status": "completed", "content": [
                        ["type": "file", "mime": "image/png", "name": "sample.png", "uri": "data:image/png;base64,AA=="],
                    ],
                ]],
            ]])
        }
        let edit = try OCMessage(raw: ["id": "msg_new", "type": "user", "text": "Blue",
            "metadata": [OCSessionClient.ownerKey: true, OCCorrection.key: ["messageID": "msg_0"]]])
        let reply = try OCMessage(raw: ["id": "msg_live", "type": "assistant",
            "content": [["type": "text", "text": "First words"]]])
        thread.rows = prefix + [edit, reply]
        #expect(thread.corrections == ["msg_0": edit.id])
        let changed = Mutex(false)
        withObservationTracking { _ = thread.corrections } onChange: { changed.withLock { $0 = true } }
        let text = OCWrittenText(messageID: reply.id, ordinal: 0)
        thread.beginText(text)
        thread.finishText(text, "First words")
        func inspectionIDs() -> [String] {
            let rows = thread.transcriptRows
            let links = OCTranscriptChildIndex(messages: rows, children: thread.transcriptChildren, parentID: thread.id)
            let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
            return OCInternalMessages.project(in: rows, shown: shown, hasEarlier: thread.transcriptStartMayBeMissing,
                                              liveStep: thread.liveBackgroundStep,
                                              releasedParts: thread.releasedBackgroundParts).items
                .flatMap(\.inspections).map(\.id)
        }
        let invalidations = Mutex(0)
        let expected = inspections.sorted().map { "msg_\($0)-0" }
        let displayed = withObservationTracking { inspectionIDs() } onChange: { invalidations.withLock { $0 += 1 } }
        #expect(displayed == expected)
        let revision = thread.transcriptRevision
        for word in [" without", " an", " edit"] {
            thread.composer.text += word
            #expect(thread.append(word, to: text))
        }
        #expect(thread.transcriptRevision == revision && invalidations.withLock { $0 } == 0)
        #expect(thread.corrections == ["msg_0": edit.id] && !changed.withLock { $0 })
        #expect(inspectionIDs() == expected)
        thread.rows = prefix + [reply]
        #expect(thread.corrections.isEmpty && changed.withLock { $0 })
        #expect(invalidations.withLock { $0 } == 1)
    }

    @Test(arguments: [60, 600]) @MainActor
    func typingDoesNotInvalidateOrScanTheIdleWaitingBubble(historyCount: Int) throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        let history = try (0..<historyCount).map { try OCMessage(raw: rawMessage("msg_\($0)", "Earlier message")) }
        thread.rows = history
        let waiting = "msg_waiting"
        thread.inbox = [["id": .string(waiting), "sessionID": .string(thread.id), "type": "user", "delivery": "steer",
                         "payload": ["text": "Waiting", "metadata": [OCSessionClient.ownerKey: true]]]]
        let invalidations = Mutex(0)
        let resting = withObservationTracking {
            thread.canAnswerWaiting(waiting)
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        #expect(resting)
        let scans = thread.visibleInboxHistoryScans
        for letter in "A new draft" {
            thread.composer.text.append(letter)
            #expect(thread.canAnswerWaiting(waiting))
        }
        #expect(invalidations.withLock { $0 } == 0)
        #expect(thread.visibleInboxHistoryScans == scans)

        // Uncertain admission must immediately disable resume even with a stale native inbox.
        thread.composer.unconfirmedHolds = [OCOutgoing(id: "msg_uncertain", text: "Possibly held", files: [], delivery: .queue)]
        #expect(!thread.canAnswerWaiting(waiting))
        #expect(invalidations.withLock { $0 } == 1)
        thread.composer.unconfirmedHolds = nil
        #expect(thread.canAnswerWaiting(waiting))
        // Once OpenCode delivers the waiting prompt, the stale inbox echo no longer offers Answer.
        thread.rows = history + [try OCMessage(raw: rawMessage(waiting, "Waiting"))]
        #expect(!thread.canAnswerWaiting(waiting))
    }

    @Test @MainActor func theFirstNativeTextEventCanHoldBackgroundWordsWithoutObservingTheirGrowth() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.loaded = true
        thread.connected = true
        let background = try OCMessage(raw: ["id": "msg_agent", "type": "user", "text": "Check the sample",
            "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]]])
        let reply = try OCMessage(raw: ["id": "msg_live", "type": "assistant",
            "content": [["type": "text", "text": "Checking"]]])
        thread.rows = [background, reply]
        thread.childSessions = [try OCSession(raw: ["id": "ses_worker", "parentID": .string(thread.id), "title": "Sample review"])]
        #expect(thread.liveBackgroundStep == nil)
        let changed = Mutex(false)
        withObservationTracking { _ = thread.liveBackgroundStep } onChange: { changed.withLock { $0 = true } }
        let text = OCWrittenText(messageID: reply.id, ordinal: 0)
        thread.beginText(text)
        #expect(changed.withLock { $0 } && thread.liveBackgroundStep == reply.id)
        thread.finishText(text, "Checking")

        func project() -> OCInternalMessages.Projection {
            let rows = thread.transcriptRows
            return OCInternalMessages.project(in: rows, shown: Set(rows.map(\.id)),
                                               liveStep: thread.liveBackgroundStep, releasedParts: thread.releasedBackgroundParts)
        }
        #expect(project().heldReply == reply.id)
        let reprojected = Mutex(false)
        withObservationTracking { _ = project() } onChange: { reprojected.withLock { $0 = true } }
        #expect(thread.append(" the new sample", to: text))
        #expect(!reprojected.withLock { $0 } && project().heldReply == reply.id)

        thread.markDisconnected()
        #expect(reprojected.withLock { $0 } && project().heldReply == nil)
        #expect(project().items.last?.first.parts.last?.text == "Checking the new sample")
    }

    @Test @MainActor func wordsThatArriveBeforeTheFirstReadAreKept() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let text = OCWrittenText(messageID: "msg_reply", ordinal: 0)
        fixture.thread.beginText(text)
        #expect(!fixture.thread.append("Three words", to: text))
        #expect(!fixture.thread.append(" and more", to: text))
        OCThreadProtocol.wire.withLock {
            $0.messages = [["id": "msg_reply", "type": "assistant", "content": [["id": "part", "type": "text", "text": "Three"]]]]
        }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.last?.parts.first?.raw["text"].string == "Three words and more")
        #expect(fixture.thread.append(".", to: text))
        #expect(fixture.thread.rows.last?.parts.first?.raw["text"].string == "Three words and more.")
    }

    @Test(arguments: ["tool", "handoff", "reply", "stop", "failed", "failed-tool", "disconnect", "timeout", "steer", "queued-steer", "local-steer", "reopen"])
    @MainActor func aLiveWorkerStepDoesNotShowProseBeforeItsAudienceIsKnown(end: String) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let cause: OCValue = ["id": "msg_agent", "type": "user", "text": "The sample arrived.",
                              "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]]]
        let prose = "The sample is ready."
        let start: OCValue = ["id": "msg_note", "type": "assistant", "time": ["created": 12], "content": [
            ["type": "text", "text": .string(end == "reopen" ? prose : "")],
        ]]
        OCThreadProtocol.wire.withLock { $0.messages = [cause, start]; $0.activeIDs = [thread.id] }
        func projection() -> [OCInternalMessages.Item] {
            let rows = thread.rows
            let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: thread.id)
            let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
            return OCInternalMessages.project(in: rows, shown: shown, hasEarlier: thread.transcriptStartMayBeMissing,
                                              liveStep: thread.liveBackgroundStep, releasedParts: thread.releasedBackgroundParts).items
        }
        if end == "reopen" {
            thread.restore(messages: try [cause, start].map(OCMessage.init(raw:)), children: [])
            #expect(projection().map(\.id) == ["msg_agent"], "A cached unfinished step must not flash while activity is loading.")
        }
        await thread.synchronize()
        if end != "reopen" {
            let text = OCWrittenText(messageID: "msg_note", ordinal: 0)
            thread.beginText(text)
            #expect(thread.append("The sample", to: text))
            #expect(projection().map(\.id) == ["msg_agent"], "No preview on the first text delta.")
            #expect(thread.append(" is ready.", to: text))
            thread.finishText(text, prose)
        }
        let held = projection()
        #expect(held.map(\.id) == ["msg_agent"])
        #expect(held.first?.notes.isEmpty == true, "Even opening the line mustn't preview undecided text.")
        #expect(OCNewReply.latest(in: thread.rows, marked: 20) == nil)

        var note = start
        note["content"] = [["type": "text", "text": .string(prose)]]
        let owner: OCValue = ["id": "msg_owner", "type": "user", "text": "Please show me the sample.",
                              "metadata": ["unbound.owner": true]]
        var rows = [cause, note]
        var active = [thread.id]
        if end == "tool" || end == "handoff" {
            note["finish"] = "tool-calls"
            let call: OCValue = if end == "handoff" {
                ["type": "tool", "id": "tool", "name": "subagent",
                 "state": ["status": "completed", "input": ["prompt": "Check it."], "metadata": ["sessionID": "ses_check"]]]
            } else {
                ["type": "tool", "id": "tool", "name": "read", "state": ["status": "running"]]
            }
            note["content"] = .array(note["content"].array + [call])
            rows = [cause, note]
        } else if end == "reply" {
            note["finish"] = "stop"
            rows = [cause, note]
        } else if end == "failed" || end == "failed-tool" {
            note["error"] = ["name": "ProviderError", "message": "The run stopped."]
            if end == "failed-tool" {
                note["content"] = .array(note["content"].array + [
                    ["type": "tool", "id": "late", "name": "read", "state": ["status": "completed"]],
                ])
            }
            rows = [cause, note]
        } else if end == "steer" {
            rows.append(owner)
        } else if end == "stop" || end == "reopen" {
            active = []
        }
        if end == "disconnect" {
            thread.markDisconnected()
        } else if end == "timeout" {
            OCThreadProtocol.wire.withLock { $0.timeoutNextHistory = true }
            await thread.synchronize()
            #expect(thread.snapshotTimedOut)
        } else if end == "local-steer" {
            thread.composer.text = owner["text"].string ?? ""
            #expect(await thread.submit())
        } else {
            OCThreadProtocol.wire.withLock {
                $0.messages = rows
                $0.activeIDs = active
                if end == "queued-steer" {
                    $0.inbox = [["id": "msg_owner", "sessionID": .string(thread.id), "type": "user",
                                 "payload": ["text": owner["text"], "metadata": owner["metadata"]]]]
                }
            }
            await thread.synchronize()
        }
        let visible = projection()
        if end == "tool" || end == "handoff" {
            #expect(visible.map(\.id) == ["msg_agent"])
            #expect(visible.first?.notes.map(\.text) == [prose])
        } else {
            let reply = try #require(visible.first { $0.id == "msg_note" })
            #expect(reply.showsMessage && reply.first.words(in: reply.first.parts[0]) == prose)
            #expect(visible.flatMap(\.notes).isEmpty)
            if end == "reply" { #expect(OCNewReply.latest(in: thread.rows, marked: 20) == "msg_note") }
            if ["steer", "queued-steer", "local-steer", "disconnect", "timeout"].contains(end) {
                // A receipt can race with the owner input or catch up after reconnect.
                var arrived = note
                arrived["finish"] = "tool-calls"
                arrived["content"] = .array(note["content"].array + [
                    ["type": "tool", "id": "late", "name": "read", "state": ["status": "completed"]],
                ])
                let lateRows = end == "disconnect" || end == "timeout" ? [cause, arrived] : [cause, arrived, owner]
                OCThreadProtocol.wire.withLock { $0.messages = lateRows; $0.activeIDs = [thread.id]; $0.inbox = [] }
                await thread.synchronize()
                let unchanged = try #require(projection().first { $0.id == "msg_note" })
                #expect(unchanged.first.words(in: unchanged.first.parts[0]) == prose)
                #expect(projection().flatMap(\.notes).isEmpty)
            }
        }
    }
    @Test @MainActor func finishedTextKeepsItsReactionWhenAnEarlierSlotIsFolded() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let cause: OCValue = ["id": "msg_agent", "type": "user", "text": "The samples arrived.",
                              "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]]]
        let earlier = "I’m checking the samples."
        let answer = "The samples are ready."
        let step: OCValue = ["id": "msg_reply", "type": "assistant", "time": ["created": 12], "content": [
            ["type": "text", "text": .string(earlier)],
            ["type": "tool", "name": "read", "id": "check", "state": ["status": "completed"]],
            ["type": "text", "text": .string(answer)],
        ]]
        let steering: OCValue = ["id": "msg_owner", "type": "user", "text": "What did you find?",
                                 "metadata": ["unbound.owner": true]]
        OCThreadProtocol.wire.withLock { $0.messages = [cause, step]; $0.activeIDs = [thread.id] }
        await thread.synchronize()
        thread.finishText(.init(messageID: "msg_reply", ordinal: 0), earlier)
        thread.finishText(.init(messageID: "msg_reply", ordinal: 1), answer)

        func projection(keeping: Set<String> = []) -> (OCTranscriptChildIndex, [OCInternalMessages.Item]) {
            let rows = thread.rows
            let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: thread.id)
            let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
            return (links, OCInternalMessages.project(in: rows, shown: shown, keeping: keeping,
                                                     hasEarlier: thread.transcriptStartMayBeMissing,
                                                     liveStep: thread.liveBackgroundStep, releasedParts: thread.releasedBackgroundParts).items)
        }
        // Even a text-ended event cannot expose a bubble or its actions while the step is undecided.
        #expect(projection().1.map(\.id) == ["msg_agent"])
        #expect(projection().1.first?.notes.map(\.text) == [earlier])
        // An update or card can pin the row, but cannot give its held slot actions.
        let (anchoredLinks, anchoredItems) = projection(keeping: ["msg_reply"])
        let anchored = try #require(anchoredItems.first { $0.id == "msg_reply" }?.first)
        #expect(anchored.parts.allSatisfy { anchoredLinks.assistantPart($0, in: anchored).words == nil })

        OCThreadProtocol.wire.withLock { $0.messages = [cause, step, steering] }
        await thread.synchronize()
        let (links, items) = projection()
        let reply = try #require(items.first { $0.id == "msg_reply" }?.first)
        #expect(reply.finish == nil)
        #expect(reply.parts.map(\.id) == ["msg_reply-0", "msg_reply-1", "msg_reply-2"])
        #expect(links.assistantPart(reply.parts[0], in: reply).words == nil)
        #expect(!thread.hasFinished(reply.parts[0], of: reply))
        #expect(links.assistantPart(reply.parts[2], in: reply).words == answer)
        #expect(thread.hasFinished(reply.parts[2], of: reply))
        let target = OCReactionTarget(messageID: reply.id, partID: reply.parts[2].id)
        await thread.react("👍", to: target, text: answer)
        #expect(thread.reactions[target] == "👍")
    }
    @Test(arguments: ["succeeded", "failed", "interrupted", "stop", "disconnect", "disconnect-owner",
                      "disconnect-noncanonical", "disconnect-failed", "timeout", "owner", "queued-owner", "inactive",
                      "protected", "substantive", "substantive-then-routine", "restored", "unproven", "pinned"])
    @MainActor func finishedQuietTextWaitsOnlyForTheLiveTurn(_ end: String) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let cause: OCValue = ["id": "msg_agent", "type": "user", "text": "Check the backup.",
                              "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]]]
        let prior: OCValue = ["id": "msg_prior", "type": "idle", "outcome": "succeeded"]
        let prose = "The backup needs attention."
        let substantive = end.hasPrefix("substantive")
        let payload = substantive ? "The backup failed; renew the key." : "No update."
        let routine = end == "substantive-then-routine" ? "\n<quiet>No update.</quiet>" : ""
        let text = prose + "\n<quiet>" + payload + "</quiet>" + routine
        let start: OCValue = ["id": "msg_finish", "type": "assistant", "content": [
            ["type": "text", "text": .string(text)],
        ]]
        var finished = start
        finished["finish"] = "stop"
        finished["time"] = ["completed": 12]
        let artifact: OCValue = ["id": "msg_artifact", "type": "assistant", "finish": "tool-calls",
            "content": [["type": "tool", "id": "call", "name": "artifact_create", "state": ["status": "completed"]]]]
        let prefix = end == "unproven" ? [prior] : [prior, cause] + (end == "protected" ? [artifact] : [])
        func projection(keeping: Set<String> = []) -> OCInternalMessages.Projection {
            let rows = thread.transcriptRows
            let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: thread.id)
            let shown = Set(OCConversationRows.visible(rows, links: links).map(\.id))
            return OCInternalMessages.project(in: rows, shown: shown, keeping: keeping, quietTurns: thread.quietTurns,
                                              hasEarlier: thread.transcriptStartMayBeMissing, liveStep: thread.liveBackgroundStep,
                                              releasedParts: thread.releasedBackgroundParts)
        }
        func visibleWords(_ projection: OCInternalMessages.Projection) -> [String]? {
            projection.items.first { $0.id == "msg_finish" && $0.showsMessage }.map { item in
                item.first.parts.compactMap { item.first.words(in: $0) }
            }
        }
        if end == "restored" {
            thread.restore(messages: try (prefix + [finished]).map(OCMessage.init(raw:)), children: [])
            #expect(projection().heldReply == nil)
            OCThreadProtocol.wire.withLock { $0.messages = prefix + [finished]; $0.activeIDs = [thread.id] }
            await thread.synchronize()
            #expect(projection().heldReply == nil)
            #expect(visibleWords(projection()) == [prose])
            return
        }
        OCThreadProtocol.wire.withLock { $0.messages = prefix + [start]; $0.activeIDs = [thread.id] }
        await thread.synchronize()
        OCThreadProtocol.wire.withLock {
            $0.messages = prefix + [finished]
            $0.activeIDs = end == "inactive" ? [] : [thread.id]
        }
        await thread.synchronize()
        #expect(thread.transcriptRows.last?.finish == "stop")
        if substantive || ["inactive", "protected", "unproven"].contains(end) {
            #expect(projection().heldReply == nil)
            #expect(visibleWords(projection()) == [substantive ? prose + "\n" + payload : prose])
            return
        }

        #expect(thread.liveBackgroundStep == "msg_finish")
        #expect(projection().heldReply == "msg_finish")
        #expect(visibleWords(projection()) == nil)
        #expect(projection(keeping: ["msg_finish"]).heldReply == nil)
        #expect(visibleWords(projection(keeping: ["msg_finish"])) == [prose])
        if end.hasPrefix("disconnect") {
            thread.markDisconnected()
        } else if end == "stop" {
            OCThreadProtocol.wire.withLock { $0.activeIDs = [] }
            await thread.synchronize()
        } else if end == "timeout" {
            OCThreadProtocol.wire.withLock { $0.timeoutNextHistory = true }
            await thread.synchronize()
            #expect(thread.snapshotTimedOut)
        } else if end == "queued-owner" {
            OCThreadProtocol.wire.withLock {
                $0.inbox = [["id": "msg_owner", "sessionID": .string(thread.id), "type": "user",
                             "payload": ["text": "What happened?", "metadata": ["unbound.owner": true]]]]
            }
            await thread.synchronize()
        } else {
            let boundary: OCValue = end == "owner"
                ? ["id": "msg_owner", "type": "user", "text": "What happened?", "metadata": ["unbound.owner": true]]
                : ["id": "msg_idle", "type": "idle", "outcome": .string(end == "pinned" ? "succeeded" : end)]
            OCThreadProtocol.wire.withLock {
                $0.messages = prefix + [finished, boundary]
                $0.activeIDs = end == "owner" ? [thread.id] : []
            }
            await thread.synchronize()
        }
        #expect(thread.liveBackgroundStep == nil)
        let settled = projection(keeping: end == "pinned" ? ["msg_finish"] : [])
        #expect(settled.heldReply == nil)
        #expect(visibleWords(settled) == (end == "succeeded" ? nil : [prose]))
        if end == "succeeded" { #expect(projection().items.flatMap(\.notes).map(\.text) == [prose]) }
        if end.hasPrefix("disconnect") || ["stop", "timeout", "owner", "queued-owner"].contains(end) {
            #expect(thread.releasedBackgroundParts.contains("msg_finish-0"))
        }
        if end.hasPrefix("disconnect") || end == "stop" || end == "timeout" {
            let steer: OCValue = ["id": "msg_owner", "type": "user", "text": "Tell me what happened."]
            var confirmed = finished
            if end == "disconnect-noncanonical" {
                confirmed["content"] = [["type": "text", "text": .string(prose + "\n <quiet>No update.</quiet>")]]
            }
            let result = prefix + [confirmed] + (end == "disconnect-owner" ? [steer] : [])
            OCThreadProtocol.wire.withLock {
                $0.messages = result + [
                    ["id": "msg_idle", "type": "idle", "outcome": end == "disconnect-failed" ? "failed" : "succeeded"],
                ]
                $0.activeIDs = []
            }
            await thread.synchronize()
            if end == "disconnect-failed" {
                #expect(visibleWords(projection()) == [prose])
                // A later replacement of the receipt must not undo a release after failure.
                OCThreadProtocol.wire.withLock {
                    let last = $0.messages.count - 1
                    $0.messages[last]["outcome"] = "succeeded"
                }
                await thread.synchronize()
            }
            #expect(projection().heldReply == nil)
            let folds = end == "disconnect" || end == "stop"
            #expect(visibleWords(projection()) == (folds ? nil : [prose]))
            #expect(thread.releasedBackgroundParts.contains("msg_finish-0") == !folds)
            if folds { #expect(projection().items.flatMap(\.notes).map(\.text) == [prose]) }
        }
    }

    @Test @MainActor func anIdleActivityReadCannotExposeAHalfWrittenBackgroundStep() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock {
            $0.messages = [
                ["id": "msg_agent", "type": "user", "text": "The sample arrived.",
                 "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]]],
                ["id": "msg_note", "type": "assistant", "content": [["type": "text", "text": "The sample is"]]],
            ]
            $0.nextActivityIDs = [[]]
            $0.activeIDs = [thread.id]
        }
        await thread.synchronize()
        let rows = thread.rows
        let projection = OCInternalMessages.project(in: rows, shown: Set(rows.map(\.id)),
                                                    hasEarlier: thread.transcriptStartMayBeMissing,
                                                    liveStep: thread.liveBackgroundStep)
        #expect(thread.working)
        #expect(projection.heldReply == "msg_note")
        #expect(projection.items.map(\.id) == ["msg_agent"])
    }
    @Test @MainActor func openingShowsWordsAndQuestionsBeforeALongListOfTasks() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseChildren(); cleanup(fixture) }
        let thread = fixture.thread
        let form: OCValue = ["id": "frm_open", "sessionID": .string(OCThreadProtocol.sessionID), "fields": []]
        OCThreadProtocol.wire.withLock {
            $0.messages = [rawMessage("msg_first", "Is it done?")]
            $0.forms = [form]
            $0.holdNextChildren = true
        }
        let opening = Task { await thread.appear() }
        try await waitForDeliveryFixture { OCThreadProtocol.childrenGate.withLock { $0 != nil } && thread.loaded }
        #expect(thread.rows.map(\.id) == ["msg_first"] && thread.forms == [form])
        #expect(thread.connected && thread.reconcilingChildren)
        // What was sent before the app closed is in the conversation, so it isn't offered as unsent.
        #expect(thread.composer.pending == nil)

        OCThreadProtocol.releaseChildren()
        await opening.value
        #expect(thread.loaded && thread.connected && thread.rows.map(\.id) == ["msg_first"] && thread.forms == [form])
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 1)
    }

    @Test @MainActor func openingShowsAnAdmittedInboxPromptBeforeALongListOfTasks() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseChildren(); cleanup(fixture) }
        let thread = fixture.thread
        let id = "msg_already_admitted"
        let text = "Already accepted before reopening"
        let model = OCModelReference(providerID: "fixture", modelID: "chosen")
        thread.composer.pending = OCOutgoing(id: id, text: text, files: [], stopped: true,
                                             requiredModel: model.native, modelCheckedPostStarted: true)
        let form: OCValue = ["id": "frm_open", "sessionID": .string(thread.id), "fields": []]
        OCThreadProtocol.wire.withLock {
            $0.inbox = [["id": .string(id), "sessionID": .string(thread.id), "type": "user",
                         "payload": ["text": .string(text), "metadata": [OCSessionClient.ownerKey: true]]]]
            $0.forms = [form]
            $0.holdNextChildren = true
        }

        let opening = Task { await thread.appear() }
        defer { opening.cancel() }
        try await waitForDeliveryFixture { OCThreadProtocol.childrenGate.withLock { $0 != nil } && thread.loaded }

        #expect(thread.connected && thread.reconcilingChildren && thread.rows.isEmpty && thread.forms == [form])
        #expect(thread.visibleInbox.first?.ownerMessage?.text == text)
        #expect(thread.composer.pending == nil)

        OCThreadProtocol.releaseChildren()
        await opening.value
        #expect(thread.loaded && thread.visibleInbox.map(\.id) == [id] && thread.composer.pending == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
    }

    @Test @MainActor func aSavedCopyDoesNotReplaceAnEmptiedConversation() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseChildren(); cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.messages = []; $0.forms = [Self.question]; $0.holdNextChildren = true }
        let opening = Task { await fixture.thread.appear() }
        try await waitForDeliveryFixture { !fixture.thread.forms.isEmpty }
        fixture.thread.restore(messages: [try OCMessage(raw: rawMessage("msg_old", "Taken back"))], children: [])
        #expect(fixture.thread.rows.isEmpty)
        OCThreadProtocol.releaseChildren()
        await opening.value
        #expect(fixture.thread.loaded && fixture.thread.rows.isEmpty)
    }

    /// A few visible messages separated by settled worker turns, as in a busy coordinator channel.
    private func sparseHistory(_ range: Range<Int>, hiddenTurns: Int = 100) -> [OCValue] {
        range.flatMap { index in
            let prefix = "sparse-\(index)"
            let hidden: [OCValue] = (0..<hiddenTurns).flatMap { turn -> [OCValue] in
                [
                    ["id": .string("\(prefix)-worker-\(turn)"), "type": "user", "text": "A worker checked the sample.",
                     "metadata": ["sessionOrigin": ["sessionID": "ses_sample_worker"]]],
                    ["id": .string("\(prefix)-quiet-\(turn)"), "type": "assistant", "finish": "stop",
                     "content": [["type": "text", "text": "<quiet>No update.</quiet>"]]],
                    ["id": .string("\(prefix)-idle-\(turn)"), "type": "idle", "outcome": "succeeded"],
                ]
            }
            return [rawMessage("\(prefix)-answer", "Visible sample \(index)."),
                    ["id": .string("\(prefix)-idle"), "type": "idle", "outcome": "succeeded"]] + hidden
        }
    }

    @Test @MainActor func returningFromALongGapKeepsThePriorVisibleConversation() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let prior = sparseHistory(0..<4)
        let earlier = try prior.map(OCMessage.init(raw:))
        let cache = OCWorkspace.recentRows(earlier)
        fixture.thread.restore(messages: cache, children: [])
        let new = rawMessage("fresh-answer", "The final sample is ready.")
        OCThreadProtocol.wire.withLock { $0.messages = prior + sparseHistory(4..<6) + [new] }
        await fixture.thread.appear()

        let visible = fixture.thread.rows.filter(\.isReadableHistoryAnchor).map(\.id)
        #expect(visible.last == "fresh-answer")
        #expect(Set((0..<4).map { "sparse-\($0)-answer" }).isSubset(of: visible))
    }

    @Test @MainActor func reconnectingWhileSendingDoesNotDiscardTheVisiblePrefix() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseReceipt(dropped: false); cleanup(fixture) }
        let prior = rawMessage("kept-before-reconnect", "The earlier result.")
        OCThreadProtocol.wire.withLock { $0.messages = [prior] }
        await fixture.thread.synchronize()
        fixture.thread.markDisconnected()
        let finishedAway = sparseHistory(0..<3)
        OCThreadProtocol.wire.withLock { $0.messages = [prior] + finishedAway; $0.gateNextReceipt = true }
        fixture.thread.composer.text = "Here is another question."
        let send = Task { await fixture.thread.submit() }
        defer { send.cancel() }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        OCThreadProtocol.releaseReceipt(dropped: false)
        #expect(await send.value)
        await fixture.thread.synchronize()

        #expect(fixture.thread.rows.contains { $0.id == "kept-before-reconnect" })
        let delivered = fixture.thread.rows.count { $0.text == "Here is another question." }
        let waiting = fixture.thread.visibleInbox.count { $0.text == "Here is another question." }
        #expect(delivered + waiting == 1)
    }

    @Test @MainActor func compactionAndAChangedNativePageKeepPreviouslyVisibleHistory() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let prior = rawMessage("kept-before-compaction", "A result already on screen.")
        OCThreadProtocol.wire.withLock { $0.messages = [prior] }
        await fixture.thread.synchronize()
        let summary: OCValue = ["id": "native-compaction", "type": "compaction", "status": "completed", "text": "Context summary."]
        OCThreadProtocol.wire.withLock { $0.messages = [prior, summary] }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.contains { $0.id == "kept-before-compaction" }, "A compaction row does not itself replace history.")
        #expect(fixture.thread.rows.contains { $0.id == "native-compaction" })

        let newest = rawMessage("latest-after-compaction", "The comparison is ready.")
        let intervening = sparseHistory(0..<2)
        OCThreadProtocol.wire.withLock { $0.messages = [prior, summary] + intervening + [newest] }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.contains { $0.id == "kept-before-compaction" })
        #expect(fixture.thread.rows.last?.id == "latest-after-compaction")
        #expect(!fixture.thread.rows.contains { $0.id == "native-compaction" && $0.isReadableHistoryAnchor })
    }

    @Test @MainActor func restartingKeepsSeveralReadableMessagesBehindAQuietStretch() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let rows = try sparseHistory(0..<5).map(OCMessage.init(raw:))
        let saved = OCLaunchSnapshot(home: nil, sessions: [fixture.session], conversationID: fixture.session.id,
                                     messages: rows, children: [])
        let restarted = try JSONDecoder().decode(OCLaunchSnapshot.self, from: JSONEncoder().encode(saved))
        fixture.thread.restore(messages: try restarted.messages.map(OCMessage.init(raw:)), children: [])
        #expect(fixture.thread.rows.filter(\.isReadableHistoryAnchor).map(\.id) == (0..<5).map { "sparse-\($0)-answer" })
        #expect(fixture.thread.rows.last?.id == rows.last?.id)
        #expect(!fixture.thread.loaded)
    }
    @Test(arguments: [false, true]) @MainActor
    func earlierFillDoesNotBlockTheNewestReplyAndStopsAtItsBudget(allQuiet: Bool) async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseHistory(); cleanup(fixture) }
        let top = allQuiet ? [] : (0..<40).map { rawMessage("older-\($0)", "Earlier sample \($0).") }
        let hidden = sparseHistory(0..<(allQuiet ? 4 : 1)).filter { !($0["id"].string ?? "").hasSuffix("-answer") }
        OCThreadProtocol.wire.withLock { $0.messages = top + hidden + [rawMessage("newest", "The latest reply.")] }
        let thread = fixture.thread
        await thread.appear()
        #expect(thread.rows.filter(\.isReadableHistoryAnchor).map(\.id) == ["newest"])
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 1)

        let (held, signal) = AsyncStream<Void>.makeStream()
        OCThreadProtocol.wire.withLock { $0.holdNextOlder = true; $0.historyHeld = signal }
        let fill = Task {
            defer { signal.finish() }
            await thread.loadOlder(pages: OCThread.openingFillPages, mode: .opening { true })
        }
        defer { fill.cancel() }
        for await _ in held { break }
        #expect(thread.rows.last?.id == "newest")
        OCThreadProtocol.releaseHistory()
        await fill.value

        let reads = OCThreadProtocol.wire.withLock { $0.historyRequests }
        let available = thread.contiguousHistory.filter(\.isReadableHistoryAnchor)
        #expect(available.last?.id == "newest")
        if allQuiet {
            #expect(reads == 1 + OCThread.openingFillPages && available.count == 1 && thread.older != nil)
        } else {
            #expect(reads < 1 + OCThread.openingFillPages && available.count >= OCLaunchSnapshot.readableTarget)
        }
    }
    @Test @MainActor func firstPageOfOnlyBackgroundWorkBridgesToTheConversation() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let updates: [OCValue] = (1...63).map { ["id": .string("msg_\($0)"), "type": "assistant",
            "content": [["type": "tool", "name": "execute", "id": "step", "state": ["status": "completed"]]]] }
        OCThreadProtocol.wire.withLock { $0.messages = [rawMessage("msg_0", "Please check this.")] + updates }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.count == 64)
        #expect(fixture.thread.rows.first?.id == "msg_0")
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 2)
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.first?.id == "msg_0")
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 3)
    }

    @Test @MainActor func conversationCachesKeepTheLastReplyThroughQuietWorkerTurns() throws {
        let latest = try ([calendarReply, calendarIdle] + quietWorkerTurns).map(OCMessage.init(raw:))
        let prompt = try OCMessage(raw: rawMessage("msg_prompt", "Check the calendar."))
        #expect(OCWorkspace.recentRows([prompt] + latest) == [prompt] + latest)
        #expect(OCLaunchSnapshot.recent([prompt] + latest) == [prompt] + latest)
    }

    @Test(arguments: [false, true]) @MainActor
    func quietWorkerPagesDoNotReplaceTheConversationWhileOpening(warm: Bool) async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseHistory(); cleanup(fixture) }
        let thread = fixture.thread
        if warm { thread.restore(messages: [try OCMessage(raw: calendarReply)], children: []) }
        let (held, signal) = AsyncStream<Void>.makeStream()
        OCThreadProtocol.wire.withLock {
            $0.messages = [calendarReply, calendarIdle] + quietWorkerTurns
            $0.holdNextOlder = true
            $0.historyHeld = signal
        }
        let opening = Task {
            defer { signal.finish() }
            await thread.appear()
        }
        defer { opening.cancel() }
        for await _ in held { break }
        #expect(!thread.loaded)
        #expect(thread.rows.map(\.id) == (warm ? ["msg_calendar"] : []))
        try #require(OCThreadProtocol.historyGate.withLock { $0 != nil })

        // The newest page was already captured before another message arrived.
        // The refresh signalled by that arrival must not be lost behind the opening read.
        let newer = rawMessage("msg_new", "Now check Friday.")
        OCThreadProtocol.wire.withLock { $0.messages.append(newer) }
        let release = Task { @MainActor in OCThreadProtocol.releaseHistory() }
        await thread.synchronize()
        await release.value
        await opening.value

        #expect(thread.loaded && thread.connected)
        let expected = ([calendarReply, calendarIdle] + quietWorkerTurns + [newer]).compactMap { $0["id"].string }
        #expect(thread.rows.map(\.id) == expected)
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 4)
    }

    private var calendarReply: OCValue {
        ["id": "msg_calendar", "type": "assistant", "finish": "stop",
         "content": [["type": "text", "text": "The calendar is clear."]]]
    }

    private var calendarIdle: OCValue { ["id": "msg_calendar_idle", "type": "idle", "outcome": "succeeded"] }

    private var quietWorkerTurns: [OCValue] {
        (1...60).flatMap { turn -> [OCValue] in
            [["id": .string("msg_worker_\(turn)"), "type": "user", "text": "An internal status note.",
              "metadata": ["sessionOrigin": ["sessionID": "ses_worker"]]],
             ["id": .string("msg_quiet_\(turn)"), "type": "assistant", "finish": "stop",
              "content": [["type": "text", "text": "<quiet>No update.</quiet>"]]]]
        }
    }

    @Test @MainActor func theFirstLivePageKeepsAnOverlappingCachedReplyWithoutAnotherRead() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let prior = [calendarReply, calendarIdle] + Array(quietWorkerTurns.prefix(60))
        var latest = prior + Array(quietWorkerTurns[60..<62])
        latest[8]["text"] = "A corrected internal status."
        let thread = fixture.thread
        thread.restore(messages: try prior.map(OCMessage.init(raw:)), children: [])
        OCThreadProtocol.wire.withLock { $0.messages = latest }

        await thread.appear()

        #expect(thread.rows.first?.id == "msg_calendar")
        #expect(thread.rows.last?.id == "msg_quiet_31")
        #expect(thread.rows.first { $0.id == latest[8]["id"].string }?.text == "A corrected internal status.")
        #expect(thread.older != nil)
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 1)
        await thread.loadOlder()
        #expect(thread.older == nil)
        #expect(thread.rows.map(\.id) == latest.compactMap { $0["id"].string })
    }

    @Test @MainActor func openingAQuietOnlyCacheKeepsTheUsualPagingLimit() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let messages = (0..<3).flatMap { batch in
            quietWorkerTurns.map { original in
                var row = original
                row["id"] = .string("batch\(batch)-" + (original["id"].string ?? ""))
                return row
            }
        }
        // Older clients could cache only handoffs and quiet replies.
        fixture.thread.restore(messages: try messages.suffix(60).map(OCMessage.init(raw:)), children: [])
        OCThreadProtocol.wire.withLock { $0.messages = messages }

        await fixture.thread.appear()

        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 5)
        #expect(fixture.thread.loaded && fixture.thread.older != nil)
        #expect(fixture.thread.rows.map(\.id) == messages.suffix(300).compactMap { $0["id"].string })
    }

    @Test @MainActor func reconnectBridgesMultipleNativePagesWithoutDroppingKnownHistory() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let messages = (1...214).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = Array(messages.prefix(65)) }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.count == 60 && fixture.thread.older != nil)
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.map(\.id) == (1...65).map { "msg_\($0)" })
        #expect(fixture.thread.older == nil)

        fixture.thread.markDisconnected()
        OCThreadProtocol.wire.withLock {
            $0.messages = messages
            $0.messages[39] = rawMessage("msg_40", "Updated during reconnect")
            $0.historyRequests = 0
        }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.map(\.id) == (1...214).map { "msg_\($0)" })
        #expect(fixture.thread.rows[39].text == "Updated during reconnect")
        #expect(fixture.thread.older == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 3)

        OCThreadProtocol.wire.withLock { $0.messages = Array(messages.prefix(13)) }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.map(\.id) == (1...13).map { "msg_\($0)" })
        #expect(fixture.thread.older == nil)
    }

    @Test @MainActor func reconnectRechecksChangedClosedTurnWithTheSameIdleID() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let first: [OCValue] = [
            ["id": "msg_first", "type": "synthetic", "text": "Background check.", "metadata": ["source": "subagent"]],
            ["id": "msg_answer", "type": "assistant", "finish": "stop",
             "content": [["type": "text", "text": "The sample is ready.\n<quiet>No update.</quiet>"]]],
            ["id": "msg_idle", "type": "idle", "outcome": "succeeded"],
        ]
        let next: [OCValue] = [
            ["id": "msg_next", "type": "synthetic", "text": "Background check.", "metadata": ["source": "subagent"]],
            ["id": "msg_next_answer", "type": "assistant", "finish": "stop",
             "content": [["type": "text", "text": "Another sample is ready.\n<quiet>No update.</quiet>"]]],
            ["id": "msg_next_idle", "type": "idle", "outcome": "succeeded"],
        ]
        let open: OCValue = ["id": "msg_open", "type": "assistant",
            "content": [["type": "text", "text": "Open reply."]]]
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.messages = first + next + [open] }
        await thread.synchronize()
        #expect(thread.quietTurns.replyIDs == ["msg_answer", "msg_next_answer"])
        #expect(thread.quietTurnClassifications == 2)
        #expect(thread.quietTurnScans == 1)

        OCThreadProtocol.wire.withLock {
            let last = $0.messages.count - 1
            $0.messages[last]["content"] = [["type": "text", "text": "More in the open reply."]]
        }
        await thread.synchronize()
        #expect(thread.transcriptRows.last?.parts.first?.text == "More in the open reply.")
        #expect(thread.quietTurns.replyIDs == ["msg_answer", "msg_next_answer"])
        #expect(thread.quietTurnScans == 1)

        // Stock can reconcile the cause of a closed turn without changing its idle ID.
        thread.markDisconnected()
        OCThreadProtocol.wire.withLock { $0.messages[0] = rawMessage("msg_first", "Where is the sample?") }
        await thread.synchronize()
        #expect(thread.quietTurns.replyIDs == ["msg_next_answer"])
        #expect(thread.quietTurnClassifications == 3)
    }

    @Test(arguments: [false, true])
    @MainActor func openDecisionsDoNotWaitForHistory(alreadyLoaded: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let messages = (1...600).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = messages }
        if alreadyLoaded { await thread.synchronize() }

        let permission: OCValue = ["id": "perm_fixture", "sessionID": .string(thread.id), "permission": "bash", "patterns": ["ls"]]
        OCThreadProtocol.wire.withLock {
            $0.holdNextHistory = true
            $0.permissions = [permission]
            $0.forms = [Self.question]
        }
        let start = ContinuousClock.now
        let refresh = Task { await thread.synchronize() }
        defer { OCThreadProtocol.releaseHistory(); refresh.cancel() }
        try await waitForDeliveryFixture { OCThreadProtocol.historyGate.withLock { $0 != nil } }

        // Give the lightweight reads plenty of time on a busy CI host, but
        // keep the native history response blocked until after the assertion.
        let deadline = start + .seconds(2)
        while (thread.permissions.isEmpty || thread.forms.isEmpty), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let available = thread.permissions == [permission] && thread.forms == [Self.question]
        print("decision-first state=\(alreadyLoaded ? "warm" : "cold") available=\(available) elapsed=\(start.duration(to: .now))")
        #expect(available, "Both confirmed decisions must be answerable before history returns.")
        OCThreadProtocol.releaseHistory()
        await refresh.value
        #expect(thread.permissions == [permission] && thread.forms == [Self.question])
        #expect(thread.loaded && thread.rows.last?.id == "msg_600")
    }

    @Test @MainActor func foregroundDoesNotPresentAnApprovalSettledDuringTheAbsence() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        let permission: OCValue = ["id": "perm_fixture", "sessionID": .string(thread.id),
                                   "action": "shell", "resources": ["ls"]]
        OCThreadProtocol.wire.withLock { $0.permissions = [permission] }
        await thread.synchronize()
        try #require(thread.permissions == [permission])

        workspace.enterBackground(requiresVoiceStopControl: false)
        OCThreadProtocol.wire.withLock {
            $0.holdNextHistory = true
            $0.permissions = []
        }
        workspace.enterForeground()
        #expect(thread.permissions.isEmpty, "An approval from before suspension is not a live approval.")
        let refresh = Task { await thread.synchronize() }
        defer { OCThreadProtocol.releaseHistory(); refresh.cancel() }
        try await waitForDeliveryFixture { OCThreadProtocol.historyGate.withLock { $0 != nil } }
        #expect(thread.permissions.isEmpty)
        OCThreadProtocol.releaseHistory()
        await refresh.value
        #expect(thread.permissions.isEmpty)
    }

    @Test @MainActor func anAlertShowsTheLiveRequestAfterAShortDisconnect() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        func permission(_ id: String) -> OCValue {
            ["id": .string(id), "sessionID": .string(thread.id), "action": "shell", "resources": ["ls"]]
        }
        OCThreadProtocol.wire.withLock { $0.permissions = [permission("perm_old")] }
        await thread.synchronize()
        // The connection drops for a moment and the list stays on screen.
        thread.cancelSnapshot()
        try #require(thread.permissions == [permission("perm_old")])
        // The alert asked the server about its own request, and the old one was answered meanwhile.
        thread.applyNotificationDecisionList([permission("perm_new")], kind: .permission)
        #expect(thread.permissions == [permission("perm_new")])
        thread.applyNotificationDecisionList([], kind: .permission)
        #expect(thread.permissions.isEmpty)
    }
    @Test @MainActor func aPermissionAlertDoesNotCancelAnOpenQuestionRead() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let permission: OCValue = ["id": "perm_fixture", "sessionID": .string(thread.id), "action": "shell"]
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question]; $0.holdNextFormList = true }
        let refresh = Task { await thread.synchronize() }
        defer { refresh.cancel(); OCThreadProtocol.releaseFormList() }
        try await waitForDeliveryFixture { OCThreadProtocol.formListGate.withLock { $0 != nil } }
        thread.applyNotificationDecisionList([permission], kind: .permission)
        OCThreadProtocol.releaseFormList()
        await refresh.value
        #expect(thread.permissions == [permission])
        #expect(thread.forms == [Self.question], "The permission alert did not replace the question.")
    }

    @Test @MainActor func theNextEventRecoversAnIdleChatsFailedDecisionRead() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session)
        await workspace.refresh()
        let thread = try #require(workspace.thread)
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question]; $0.failFormLists = true }
        await thread.synchronize()
        try #require(workspace.isOnline && thread.connected && thread.forms.isEmpty)
        OCThreadProtocol.wire.withLock { $0.failFormLists = false }
        workspace.acceptEvent(["type": "fixture.unrelated"])
        let deadline = ContinuousClock.now + .seconds(2)
        while thread.forms.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(thread.forms == [Self.question], "Recover the missed form without refreshing the transcript.")
    }

    @Test @MainActor func stalledDecisionReadsDoNotExtendTheReconnectBudget() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session)
        let limit = workspace.reconnectTimeout
        OCThreadProtocol.wire.withLock { $0.stallReconnectReadsFor = limit }
        let start = ContinuousClock.now
        let runner = Task { await workspace.follow() }
        defer { runner.cancel() }
        let deadline = start + .seconds(2 * limit + 4)
        while OCThreadProtocol.wire.withLock({ $0.eventOpenedAt == nil }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let opened = try #require(OCThreadProtocol.wire.withLock { $0.eventOpenedAt })
        let elapsed = start.duration(to: opened)
        print("decision-reconnect budget=\(limit)s elapsed=\(elapsed)")
        #expect(elapsed < .seconds(limit + 2), "A stalled decision read must not add a second connection timeout.")
    }

    @Test @MainActor func earlierMessagesLoadedDuringAReconnectStay() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let messages = (1...300).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = Array(messages.prefix(180)) }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.first?.id == "msg_121")

        // The new messages don't reach the known ones in one page, so a second one is read.
        OCThreadProtocol.wire.withLock { $0.messages = messages; $0.holdNextOlder = true }
        let refresh = Task { await fixture.thread.synchronize() }
        defer { refresh.cancel(); OCThreadProtocol.releaseHistory() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while OCThreadProtocol.historyGate.withLock({ $0 == nil }) {
            guard clock.now < deadline else { throw OCError("No suspended history read.") }
            try await Task.sleep(for: .milliseconds(10))
        }
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.first?.id == "msg_61")
        OCThreadProtocol.releaseHistory()
        await refresh.value
        #expect(fixture.thread.rows.map(\.id) == (61...300).map { "msg_\($0)" })
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.map(\.id) == (1...300).map { "msg_\($0)" })
    }

    @Test @MainActor func earlierMessagesReachPastPagesOfOnlyBackgroundWork() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let steps: [OCValue] = (1...200).map { ["id": .string("msg_step_\($0)"), "type": "assistant",
            "content": [["type": "tool", "name": "execute", "id": "step", "state": ["status": "completed"]]]] }
        let earlier = (1...90).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = earlier + steps + [rawMessage("msg_last", "Last")] }
        await fixture.thread.synchronize()
        #expect(fixture.thread.rows.filter(\.hasConversationContent).map(\.id) == ["msg_last"])
        // A short look that nobody asked for stops before the messages.
        await fixture.thread.loadOlder(pages: 1)
        #expect(fixture.thread.rows.count == 120 && fixture.thread.older != nil)
        #expect(fixture.thread.rows.filter(\.hasConversationContent).count == 1)
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.filter(\.hasConversationContent).count > 10)
        #expect(!fixture.thread.paging)
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.count == 291 && fixture.thread.older == nil)
    }

    @Test @MainActor func earlierMessagesStayWhenTheConnectionDropsOrTheAskerLeaves() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let messages = (1...180).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = messages }
        await fixture.thread.synchronize()
        let pull = Task {
            await fixture.thread.loadOlder {
                // The connection goes away while the page is on its way.
                if fixture.thread.connected { fixture.thread.markDisconnected() }
            }
        }
        await Task.yield()
        pull.cancel()
        _ = await pull.value
        #expect(!fixture.thread.connected && !fixture.thread.paging)
        #expect(fixture.thread.rows.map(\.id) == (61...180).map { "msg_\($0)" })
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 2)
    }

    @Test @MainActor func lettersThatComeQuicklyShareOneSavedDraft() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        func saved() -> String? {
            OCThread(client: fixture.thread.client, session: fixture.thread.session, profile: fixture.profile).composer.text
        }
        fixture.thread.composer.text = "H"
        fixture.thread.saveDraftSoon()
        fixture.thread.composer.text = "Hello"
        fixture.thread.saveDraftSoon()
        #expect(saved() == "")
        try await Task.sleep(for: .milliseconds(700))
        #expect(saved() == "Hello")
        // Leaving the chat saves at once.
        fixture.thread.composer.text = "Hello there"
        fixture.thread.saveDraftSoon()
        fixture.thread.saveDraft()
        #expect(saved() == "Hello there")
    }

    @Test @MainActor func aRetiredThreadSavesOnceAndCannotOverwriteTheReopenedDraft() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let retired = fixture.thread
        retired.composer.text = "Before leaving"
        retired.saveDraftSoon()
        retired.deactivate()

        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer.text == "Before leaving")
        reopened.composer.text = "New draft"
        try #require(reopened.saveDraft())

        let file = OCComposeFile(name: "note.txt", mime: "text/plain", data: Data("note".utf8))
        retired.attach([file])
        #expect(retired.composer.files.isEmpty)
        #expect(!retired.saveDraft())
        retired.deactivate()

        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(saved == reopened.composer)
    }

    @Test @MainActor func largerGapKeepsBothRangesAndRemainsPageable() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.messages = [rawMessage("msg_1", "Oldest")] }
        await fixture.thread.synchronize()
        let messages = (1...800).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = messages; $0.historyRequests = 0 }
        await fixture.thread.synchronize()
        #expect(OCThreadProtocol.wire.withLock { $0.historyRequests } == 5)
        #expect(fixture.thread.rows.map(\.id) == ["msg_1"] + (501...800).map { "msg_\($0)" })
        #expect(fixture.thread.historyGaps.map(\.before) == ["msg_501"])
        let mask = fixture.thread.messageDeletions
        mask.update(["available": true, "revision": 1, "removedIDs": ["msg_441", "msg_501"], "rootIDs": ["msg_501"]],
                    generation: mask.generation)
        #expect(fixture.thread.projectedHistoryGaps(in: fixture.thread.timelineRows) == ["msg_502": "msg_1"])
        let hiddenSuffix = (501...800).map { OCValue.string("msg_\($0)") }
        mask.update(["available": true, "revision": 2, "removedIDs": .array(hiddenSuffix), "rootIDs": ["msg_501"]],
                    generation: mask.generation)
        #expect(fixture.thread.timelineRows.map(\.id) == ["msg_1"])
        #expect(fixture.thread.trailingHistoryGap(in: fixture.thread.projectedHistoryGaps(in: fixture.thread.timelineRows)) == "msg_1")
        mask.update(["available": true, "revision": 3, "removedIDs": ["msg_441", "msg_501"], "rootIDs": ["msg_501"]],
                    generation: mask.generation)
        #expect(fixture.thread.older != nil)
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.map(\.id) == ["msg_1"] + (441...800).map { "msg_\($0)" })
        #expect(fixture.thread.historyGaps.map(\.before) == ["msg_441"])
        #expect(fixture.thread.projectedHistoryGaps(in: fixture.thread.timelineRows) == ["msg_442": "msg_1"])
        #expect(!fixture.thread.timelineRows.contains { $0.id == "msg_441" || $0.id == "msg_501" })
        for _ in 0..<10 where fixture.thread.older != nil { await fixture.thread.loadOlder() }
        #expect(fixture.thread.rows.map(\.id) == (1...800).map { "msg_\($0)" })
        #expect(fixture.thread.historyGaps.isEmpty && fixture.thread.older == nil)
        #expect(fixture.thread.timelineRows.count == 798)
        mask.update(["available": true, "revision": 4, "removedIDs": [], "rootIDs": []], generation: mask.generation)
        #expect(fixture.thread.timelineRows == fixture.thread.rows)
    }

    @Test @MainActor func earlierPageBudgetDoesNotCountDeletedRows() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.messages = (1...170).map { rawMessage("msg_\($0)", "Message \($0)") } }
        let mask = thread.messageDeletions
        let ids = (51...110).map { OCValue.string("msg_\($0)") }
        mask.update(["available": true, "revision": 1, "removedIDs": .array(ids), "rootIDs": .array(ids)],
                    generation: mask.generation)
        await thread.synchronize()
        #expect(thread.rows.count == 60)
        await thread.loadOlder(pages: 2)
        #expect(thread.rows.count == 170)
        #expect(thread.timelineRows.map(\.id) == ((1...50).map { "msg_\($0)" } + (111...170).map { "msg_\($0)" }))
    }

    @Test @MainActor func onePageCanCloseTwoGapsAndStillLeaveAnEarlierGap() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let messages = (1...1_172).map { rawMessage("msg_\($0)", "Message \($0)") }
        for end in [180, 510, 841, 1_172] {
            OCThreadProtocol.wire.withLock { $0.messages = Array(messages.prefix(end)) }
            await thread.synchronize()
        }
        #expect(thread.historyGaps.map(\.before) == ["msg_211", "msg_542", "msg_873"])

        // A deletion between refreshes leaves one page that starts exactly
        // at the first row of the second range and reaches across two gaps.
        let middle = Array(messages[210..<240]) + Array(messages[541..<571])
        let current = Array(messages[872...])
        OCThreadProtocol.wire.withLock { $0.messages = Array(messages.prefix(210)) + middle + current }
        await thread.loadOlder(pages: 1)
        #expect(thread.historyGaps.map(\.before) == ["msg_211"])
        #expect(thread.rows.map(\.id) == (Array(messages[120..<180]) + middle + current).compactMap { $0["id"].string })
        let withoutBoundary = thread.transcriptRows.filter { $0.id != "msg_211" }
        #expect(thread.projectedHistoryGaps(in: withoutBoundary) == ["msg_212": "msg_180"])

        await thread.loadOlder(pages: 1)
        #expect(thread.historyGaps.isEmpty)
        #expect(thread.rows.map(\.id) == (Array(messages[120..<210]) + middle + current).compactMap { $0["id"].string })
        #expect(thread.older != nil)
    }
    @Test @MainActor func earlierPageFailureStaysVisibleUntilRetry() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let messages = (1...65).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = messages }
        await thread.synchronize()
        let cursor = try #require(thread.older)
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        await thread.loadOlder()
        let failure = try #require(thread.olderError)
        #expect(!thread.paging && thread.older == cursor && thread.rows.count == 60)
        #expect(thread.error == nil)

        OCThreadProtocol.wire.withLock { $0.failAll = false }
        await thread.synchronize()
        #expect(thread.error == nil && thread.olderError == failure)

        thread.markDisconnected()
        thread.error = failure
        #expect(OCConversationActivity.historyNotice(loaded: thread.loaded, error: thread.error,
                                                     workspaceError: failure, empty: thread.rows.isEmpty,
                                                     hasEarlier: thread.older != nil) == .failed(failure))
        await thread.loadOlder()
        #expect(thread.olderError == nil && thread.older == nil && thread.rows.count == 65)
        #expect(thread.error == failure)
    }

    @Test @MainActor func badEarlierCursorRecoversWithoutDiscardingTheDisplayedTail() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let messages = (1...180).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = messages }
        await fixture.thread.synchronize()
        await fixture.thread.loadOlder()
        let visible = fixture.thread.rows
        #expect(visible.count == 120)
        OCThreadProtocol.wire.withLock { $0.rejectOlderOnce = true }
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows == visible)
        #expect(fixture.thread.older != nil)
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.map(\.id) == (1...180).map { "msg_\($0)" })
    }

    @Test(arguments: [false, true]) @MainActor
    func openingAQuoteContinuesAfterRepairingTheEarlierCursor(repairAlreadyRunning: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let messages = (1...180).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = messages }
        let thread = fixture.thread
        await thread.synchronize()
        await thread.loadOlder()
        try #require(thread.rows.first?.id == "msg_61")
        if repairAlreadyRunning {
            defer { OCThreadProtocol.releaseHistory() }
            let (held, signal) = AsyncStream<Void>.makeStream()
            OCThreadProtocol.wire.withLock {
                $0.rejectOlderOnce = true
                $0.holdNextHistory = true
                $0.historyHeld = signal
            }
            let paging = Task { @MainActor in
                defer { signal.finish() }
                return await thread.loadOlder()
            }
            for await _ in held { break }
            try #require(thread.paging && thread.older == nil)
            // The main actor can release the repair once the lookup suspends.
            let release = Task { @MainActor in OCThreadProtocol.releaseHistory() }
            do { try await thread.loadQuotedMessage("msg_10") }
            catch { Issue.record("The quote could not join cursor repair: \(error)") }
            await release.value
            #expect(await paging.value)
        } else {
            OCThreadProtocol.wire.withLock { $0.rejectOlderOnce = true }
            try await thread.loadQuotedMessage("msg_10")
        }
        #expect(thread.rows.contains { $0.id == "msg_10" })
        #expect(thread.rows.last?.id == "msg_180" && !thread.paging)
    }

    @Test @MainActor func reconnectDoesNotWaitOnTheLostConnection() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.holdNextHistory = true }
        let refresh = Task { await fixture.thread.synchronize() }
        defer { refresh.cancel(); OCThreadProtocol.releaseHistory() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by:.seconds(3))
        while OCThreadProtocol.historyGate.withLock({ $0 == nil }) {
            guard clock.now < deadline else { throw OCError("No suspended history read.") }
            try await Task.sleep(for:.milliseconds(10))
        }
        fixture.thread.markDisconnected()
        OCThreadProtocol.wire.withLock {
            $0.messages = [rawMessage("msg_connected", "Reconnected")]
        }
        let next = Task { await fixture.thread.synchronize() }
        while !fixture.thread.connected && clock.now < deadline {
            try await Task.sleep(for:.milliseconds(10))
        }
        #expect(fixture.thread.rows.first?.id == "msg_connected")
        OCThreadProtocol.releaseHistory()
        await refresh.value
        await next.value
        #expect(fixture.thread.rows.first?.id == "msg_connected")
    }

    /// The app reads a busy conversation every few seconds. That costs its newest messages, not the whole page.
    @Test @MainActor func anEventReadsOnlyTheNewestMessages() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        func limits(_ read: () async throws -> Void) async rethrows -> [Int] {
            OCThreadProtocol.wire.withLock { $0.historyLimits = [] }
            try await read()
            return OCThreadProtocol.wire.withLock { $0.historyLimits }
        }
        func assistant(_ id: String, _ text: String, tool: String? = nil) -> OCValue {
            var row: OCValue = ["id": .string(id), "type": "assistant", "content": [["type": "text", "text": .string(text)]]]
            if let tool {
                row["content"] = [["type": "tool", "id": "call_1", "name": "shell", "state": ["status": .string(tool)]]]
            }
            if tool != "running" { row["finish"] = "stop" }
            return row
        }
        var messages = (1...80).map { rawMessage("msg_\($0)", "Message \($0)") }
        func serve() { OCThreadProtocol.wire.withLock { $0.messages = messages } }
        serve()
        #expect(await limits { await thread.synchronize(afterEvent: true) } == [60], "the first read")
        let older = thread.older

        messages += [rawMessage("msg_81", "New"), assistant("msg_82", "", tool: "running")]
        serve()
        #expect(await limits { await thread.synchronize(afterEvent: true) } == [20])
        #expect(thread.rows.map(\.id) == (21...82).map { "msg_\($0)" })
        #expect(thread.older == older)

        // The step ended long before this read, so the newest messages alone would leave it running.
        messages[81] = assistant("msg_82", "", tool: "completed")
        messages += (83...110).map { rawMessage("msg_\($0)", "Message \($0)") }
        serve()
        #expect(await limits { await thread.synchronize(afterEvent: true) } == [20, 60])
        #expect(thread.rows.map(\.id) == (21...110).map { "msg_\($0)" })
        #expect(thread.rows[61].isSettled)

        // More arrived than the newest messages reach.
        messages += (111...150).map { rawMessage("msg_\($0)", "Message \($0)") }
        serve()
        await thread.synchronize(afterEvent: true)
        #expect(thread.rows.map(\.id) == (21...150).map { "msg_\($0)" })

        // An edit to an older message, a rewind and a new connection read the page as before.
        messages[110] = rawMessage("msg_111", "Edited")
        serve()
        thread.needsWholePage = true
        #expect(await limits { await thread.synchronize(afterEvent: true) } == [60])
        #expect(thread.rows.first { $0.id == "msg_111" }?.text == "Edited")
        messages.removeLast(30)
        serve()
        await thread.synchronize(afterEvent: true)
        #expect(thread.rows.last?.id == "msg_120")
        thread.markDisconnected()
        #expect(await limits { await thread.synchronize(afterEvent: true) } == [60])
        #expect(await limits { await thread.synchronize() } == [60])
    }

    @Test @MainActor func anEditOrARewindAsksForTheWholePage() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.sessions = [fixture.session]
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        func asks(_ kind: OCValue, _ id: String = OCThreadProtocol.sessionID) -> Bool {
            thread.needsWholePage = false
            workspace.acceptEvent(["type": kind, "data": ["sessionID": .string(id)]])
            return thread.needsWholePage
        }
        #expect(asks("session.message.content.updated") && asks("session.revert.committed") && asks("server.connected"))
        #expect(!asks("session.step.ended") && !asks("session.message.content.updated", "ses_other"))
    }

    @Test @MainActor func aReadThatFailsIsRepeatedInFull() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.messages = (1...80).map { rawMessage("msg_\($0)", "Message \($0)") } }
        await fixture.thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        await fixture.thread.synchronize(afterEvent: true)
        OCThreadProtocol.wire.withLock {
            $0.failAll = false
            $0.messages[40] = rawMessage("msg_41", "Edited")
            $0.historyLimits = []
        }
        await fixture.thread.synchronize(afterEvent: true)
        #expect(OCThreadProtocol.wire.withLock { $0.historyLimits } == [60])
        #expect(fixture.thread.rows.first { $0.id == "msg_41" }?.text == "Edited")
    }

    @Test @MainActor func staleAnchorAfterSevenPagesFetchesOlderEntriesImmediately() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let messages = (1...600).map { rawMessage("msg_\($0)", "Message \($0)") }
        OCThreadProtocol.wire.withLock { $0.messages = messages }
        await fixture.thread.synchronize()
        for _ in 0..<6 { await fixture.thread.loadOlder() }
        #expect(fixture.thread.rows.count == 420)
        OCThreadProtocol.wire.withLock { $0.rejectOlderOnce = true }
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.count == 420)
        await fixture.thread.loadOlder()
        #expect(fixture.thread.rows.count == 480)
        #expect(fixture.thread.rows.first?.id == "msg_121")
    }

    @Test @MainActor func cancelledRefreshCallerDoesNotDropQueuedReconciliationOrResendAnAcceptedPrompt() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }
        fixture.thread.composer.text = "Synthetic prompt"
        await fixture.thread.submit()
        let pending = try #require(fixture.thread.composer.pending)
        OCThreadProtocol.wire.withLock { $0.holdNextHistory = true }

        let refresh = Task { await fixture.thread.synchronize() }
        defer {
            refresh.cancel()
            OCThreadProtocol.releaseHistory()
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while OCThreadProtocol.historyGate.withLock({ $0 == nil }) {
            if clock.now >= deadline { throw OCError("Timed out waiting for the synthetic history read.") }
            try await clock.sleep(for: .milliseconds(10))
        }
        let newer = rawMessage("msg_reply", "A newer reply")
        OCThreadProtocol.wire.withLock { $0.messages.append(newer) }

        let manual = Task { await fixture.thread.retry() }
        try await Task.sleep(for: .milliseconds(80))
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
        refresh.cancel()
        OCThreadProtocol.releaseHistory()
        await refresh.value
        await manual.value
        #expect(fixture.thread.composer.pending == nil)
        #expect(fixture.thread.rows.map(\.id) == [pending.id, "msg_reply"])
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
    }

    @Test @MainActor func definitiveManualRetryRejectionCancelsSleepingAutomaticRetry() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.failBeforeAcceptance = true }
        fixture.thread.composer.text = "Synthetic prompt"
        await fixture.thread.submit()
        let item = try #require(fixture.thread.composer.pending)
        OCThreadProtocol.wire.withLock { $0.rejectPromptOnce = 409 }
        await fixture.thread.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [item.id, item.id])
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [item.id, item.id])
        #expect(fixture.thread.composer.pending?.id == item.id)
    }

    @Test @MainActor func aCorrectionReplacesTheMessageAndGivesTheDraftBack() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let picture: OCValue = ["uri": .string("media:" + String(repeating: "b", count: 64)), "mime": "image/png", "name": "wall.png"]
        let original: OCValue = ["id": "msg_old", "type": "user", "text": "Paint it red.", "files": [picture],
                                 "metadata": [OCSessionClient.ownerKey: true]]
        OCThreadProtocol.wire.withLock { $0.messages = [original] }
        await thread.synchronize()
        let message = try #require(thread.rows.first)
        thread.composer.text = "Half a thought"
        thread.edit(message)
        #expect(thread.composer.text == "Paint it red." && thread.corrections.isEmpty)

        // Nothing changed, so nothing is sent and the edit is over.
        #expect(thread.submitDraft().saved)
        #expect(thread.composer.editing == nil && thread.composer.text == "Half a thought")
        thread.edit(message)
        thread.composer.text = "  "
        #expect(!thread.canSend && !thread.submitDraft().saved)
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })

        // It goes the ordinary way, also while OpenCode works.
        OCThreadProtocol.wire.withLock { $0.activeIDs = [thread.id] }
        thread.composer.text = "Paint it blue."
        await thread.submit()
        let body = try #require(OCThreadProtocol.wire.withLock { $0.promptBodies.first })
        #expect(body["metadata"][OCCorrection.key]["messageID"] == "msg_old" && body["delivery"] == "steer")
        #expect(body["text"].string?.contains("> Paint it red.") == true && body["text"].string?.hasSuffix("\n\nPaint it blue.") == true)
        #expect(body["files"] == [["uri": picture["uri"], "name": "wall.png"]])
        #expect(thread.composer.text == "Half a thought" && thread.composer.editing == nil)
        let first = try #require(body["id"].string)
        #expect(thread.corrections == ["msg_old": first])
        await thread.synchronize(afterEvent: true)
        let liveRows = thread.timelineRows
        #expect(liveRows.map(\.id) == ["msg_old", first])
        let bubbles = OCInternalMessages.items(in: liveRows, shown: Set(liveRows.map(\.id))).compactMap(\.displayedMessage)
        #expect(bubbles.map(\.id) == [first] && bubbles.first?.ownText == "Paint it blue.")

        // The original again: the newest version opens, and that one is replaced.
        thread.edit(message)
        #expect(thread.composer.text == "Paint it blue." && thread.composer.editing?.correction.messageID == first)
        thread.composer.text = "Paint it green."
        await thread.submit()
        let second = try #require(OCThreadProtocol.wire.withLock { $0.promptBodies.last })
        #expect(second["metadata"][OCCorrection.key]["messageID"].string == first)
        #expect(second["text"].string?.contains("> Paint it blue.") == true)
        #expect(second["files"] == body["files"])
        #expect(Set(thread.corrections.keys) == ["msg_old", first])
        #expect(thread.composer.text == "Half a thought")
    }

    @Test @MainActor func deletingACorrectionKeepsItsWordsAndFilesOutOfTheNextEdit() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let owner: OCValue = [OCSessionClient.ownerKey: true]
        let mark = OCCorrection(messageID: "msg_old", text: "Paint it red.", date: nil)
        let file: OCValue = ["uri": .string("media:" + String(repeating: "b", count: 64)), "mime": "image/png", "name": "blue.png"]
        let original: OCValue = ["id": "msg_old", "type": "user", "text": "Paint it red.", "metadata": owner]
        let correction: OCValue = ["id": "msg_blue", "type": "user", "text": .string(mark.prompt("Paint it blue.")),
                                   "metadata": [OCSessionClient.ownerKey: true, OCCorrection.key: mark.metadata], "files": [file]]
        OCThreadProtocol.wire.withLock { $0.messages = [original, correction] }
        await thread.synchronize()
        let old = try #require(thread.rows.first)
        let state = thread.messageDeletions
        func mask(_ revision: Int, _ ids: [OCValue]) {
            state.update(["available": true, "revision": .number(Decimal(revision)),
                          "removedIDs": .array(ids), "rootIDs": .array(ids)], generation: state.generation)
        }

        mask(1, ["msg_blue"])
        #expect(thread.timelineRows.map(\.id) == [old.id])
        #expect(thread.corrections.isEmpty)
        thread.edit(old)
        #expect(thread.composer.text == "Paint it red." && thread.composer.editing?.kept.isEmpty == true)
        thread.cancelEdit()

        mask(2, [])
        thread.edit(old)
        #expect(thread.composer.text == "Paint it blue." && thread.composer.editing?.kept.map(\.name) == ["blue.png"])
        thread.cancelEdit()

        mask(3, ["msg_blue"])
        thread.edit(old)
        thread.composer.text = "Paint it green."
        await thread.submit()
        let body = try #require(OCThreadProtocol.wire.withLock { $0.promptBodies.last })
        #expect(body["metadata"][OCCorrection.key]["messageID"] == "msg_old")
        #expect(body["text"].string?.contains("> Paint it red.") == true)
        #expect(body["text"].string?.contains("Paint it blue.") == false)
        #expect(body["files"] == .null)
    }

    @Test @MainActor func anAlreadyOpenEditCannotSendItsDeletedSource() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let original: OCValue = ["id": "msg_old", "type": "user", "text": "Paint it blue.",
                                 "metadata": [OCSessionClient.ownerKey: true]]
        OCThreadProtocol.wire.withLock { $0.messages = [original] }
        await thread.synchronize()
        thread.edit(try #require(thread.rows.first))
        thread.composer.text = "Paint it green."
        let state = thread.messageDeletions
        state.update(["available": true, "revision": 1, "removedIDs": ["msg_old"], "rootIDs": ["msg_old"]],
                     generation: state.generation)

        #expect(!thread.submitDraft().saved)
        #expect(thread.composer.text == "Paint it green.")
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })
    }

    @Test @MainActor func anEditedMessageStaysMarkedAfterReopening() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let words = OCCorrection(messageID: "msg_old", text: "Red", date: nil).prompt("Blue")
        func row(_ id: String, _ text: String, _ metadata: OCValue) -> OCValue {
            ["id": .string(id), "type": "user", "text": .string(text), "metadata": metadata]
        }
        let mark: OCValue = ["messageID": "msg_old"]
        OCThreadProtocol.wire.withLock {
            $0.messages = [row("msg_old", "Red", [OCSessionClient.ownerKey: true]), row("msg_other", "Hello", [OCSessionClient.ownerKey: true]),
                           row("msg_new", words, [OCSessionClient.ownerKey: true, OCCorrection.key: mark]),
                           // Only the owner corrects his messages.
                           row("msg_agent", words, ["unbound.from": ["kind": "session"], OCCorrection.key: ["messageID": "msg_other"]])]
        }
        await fixture.thread.synchronize()
        #expect(fixture.thread.corrections == ["msg_old": "msg_new"])
        let rows = fixture.thread.timelineRows
        let items = OCInternalMessages.items(in: rows, shown: Set(rows.map(\.id)))
        #expect(items.compactMap(\.displayedMessage).map(\.id) == ["msg_new", "msg_other", "msg_agent"])
        #expect(items.first?.id == "msg_old" && items.first?.edited == true)
    }

    @Test @MainActor func anUnrelatedCorrectionCannotChangeWhichMessageOpensForEditing() throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let original = try OCMessage(raw: ["id": "msg_old", "type": "user", "text": "Original request.",
                                           "metadata": [OCSessionClient.ownerKey: true]])
        let wrong = OCCorrection(messageID: original.id, text: "A different request.", date: nil)
        let other = try OCMessage(raw: ["id": "msg_other", "type": "user", "text": .string(wrong.prompt("Different words.")),
                                        "metadata": [OCSessionClient.ownerKey: true, OCCorrection.key: wrong.metadata]])
        fixture.thread.rows = [original, other]
        fixture.thread.edit(original)
        #expect(fixture.thread.composer.text == "Original request.")
    }

    @Test @MainActor func answeringAMessageEndsAnEdit() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.composer.text = "Half a thought"
        thread.edit(try OCMessage(raw: ["id": "msg_old", "type": "user", "text": "Red", "metadata": [OCSessionClient.ownerKey: true]]))
        thread.composer.text = "Blue"
        let quote = OCReplyTo(messageID: "msg_question", partID: "msg_question-0", mine: false, text: "Which?", date: nil)
        thread.reply(to: quote)
        #expect(thread.composer.editing == nil && thread.composer.replyTo == quote && thread.composer.text == "Half a thought")
    }
    @Test @MainActor func leavingChatWhileAFileLoadsKeepsTheDraftQuote() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let quote = OCReplyTo(messageID: "msg_question", partID: "msg_question-0", mine: false, text: "Which file?", date: nil)
        thread.composer.replyTo = quote
        thread.beginAttachment()
        thread.leaveQuote()
        thread.attach([OCComposeFile(name: "answer.txt", mime: "text/plain", data: Data("answer".utf8))])
        thread.finishAttachment()
        await thread.submit()

        let sent = try #require(OCThreadProtocol.wire.withLock { $0.promptBodies.first })
        #expect(sent["metadata"][OCReplyTo.key] == quote.metadata)
        #expect(sent["text"].string == quote.prompt(""))
    }

    @Test @MainActor func sendingWaitsForEveryPendingAttachment() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.composer.text = "Read these files"
        let first = OCComposeFile(name: "first.txt", mime: "text/plain", data: Data("first".utf8))
        let second = OCComposeFile(name: "second.txt", mime: "text/plain", data: Data("second".utf8))

        thread.beginAttachment()
        thread.beginAttachment()
        #expect(thread.importing && !thread.canSend)
        await thread.submit()
        #expect(thread.composer.text == "Read these files")
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })

        thread.attach([first])
        thread.finishAttachment()
        #expect(thread.importing && !thread.canSend)
        await thread.submit()
        #expect(OCThreadProtocol.wire.withLock { $0.promptBodies.isEmpty })

        thread.attach([second])
        thread.finishAttachment()
        #expect(!thread.importing && thread.canSend)
        await thread.submit()
        let body = try #require(OCThreadProtocol.wire.withLock { $0.promptBodies.first })
        #expect(body["text"].string == "Read these files")
        #expect(body["files"].array.compactMap { $0["name"].string } == [first.name, second.name])
    }

    @Test @MainActor func aFailedFileImportKeepsItsPickerActionAfterAChatRead() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.beginAttachment()
        do {
            _ = try OCAttachmentImport.pickedFile(FileManager.default.temporaryDirectory)
            Issue.record("A directory is not an attachment.")
        } catch {
            thread.failAttachment(error, from: .files)
        }
        thread.finishAttachment()
        #expect(!thread.importing && thread.composer.files.isEmpty)

        await thread.synchronize()
        #expect(thread.connected && thread.error == nil)
        let failure = try #require(thread.attachmentError)
        #expect(failure.source == .files && failure.message == "Choose a regular file to attach.")
        thread.dismissAttachmentError()
        #expect(thread.attachmentError == nil)
    }

    @Test(arguments: [false, true]) @MainActor
    func aRecordingKeepsItsTranscriptWhileEditingAnotherMessage(reopen: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.transcript = "The button is too small." }
        let recording = OCComposeFile(name: "Feedback.wav", mime: "audio/wav", data: OCVoiceWAV.file(Data(count: 32_000)))
        let original = fixture.thread
        original.attach([recording])
        try #require(original.transcribing == [recording.id])
        original.edit(try OCMessage(raw: rawMessage("msg_old", "Red.")))
        original.composer.text = "Blue."
        // The attachment belongs to the draft, not the edit. It must not delay sending the edit.
        #expect(original.canSend)
        let edit = original.composer
        let thread: OCThread
        if reopen {
            original.deactivate()
            thread = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
            await thread.appear()
        } else {
            thread = original
        }
        defer { thread.deactivate() }
        try await transcribed(thread)
        #expect(thread.composer.text == "Blue." && thread.composer.files.isEmpty)
        OCDraftWriter.scoped(to: fixture.draftPath).drain()
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(saved.editing?.draft.files.first?.transcript == "The button is too small.")
        if reopen {
            thread.cancelEdit()
        } else {
            try #require(thread.submitDictatedDraft(edit, text: "Blue. Tomorrow."))
            try await waitForDeliveryFixture { !thread.sending }
            let corrections = OCThreadProtocol.wire.withLock { $0.promptBodies }
            try #require(corrections.count == 1)
            #expect(corrections[0]["metadata"][OCCorrection.key]["messageID"] == "msg_old")
            #expect(corrections[0]["files"].array.isEmpty)
        }
        #expect(thread.composer.files.first?.id == recording.id)
        #expect(thread.composer.files.first?.transcript == "The button is too small.")
        await thread.submit()
        let sent = try #require(OCThreadProtocol.wire.withLock { $0.promptBodies.last })
        #expect(sent["files"].array.map { $0["name"].string } == ["Feedback.wav", "Feedback.wav transcript.txt"])
    }

    @Test @MainActor func attachedRecordingIsSentWithItsTranscript() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.transcript = " The button is too small.\n" }
        let recording = OCComposeFile(name: "Feedback.wav", mime: "audio/wav", data: OCVoiceWAV.file(Data(count: 32_000)))
        let note = OCComposeFile(name: "note.txt", mime: "text/plain", data: Data("note".utf8))

        fixture.thread.attach([recording, note])
        #expect(fixture.thread.transcribing == [recording.id])
        #expect(!fixture.thread.canSend)
        try await transcribed(fixture.thread)
        #expect(fixture.thread.composer.files.map(\.transcript) == ["The button is too small.", nil])
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        #expect(reopened.composer == fixture.thread.composer)

        await fixture.thread.submit()
        let body = try #require(OCThreadProtocol.wire.withLock { $0.promptBodies.first })
        let files = body["files"].array
        try #require(files.count == 3)
        #expect(files[0]["name"] == "Feedback.wav" && files[2]["name"] == "note.txt")
        #expect(files[1]["name"] == "Feedback.wav transcript.txt")
        let encoded = try #require(files[1]["uri"].string?.split(separator: ",").last)
        let text = String(decoding: try #require(Data(base64Encoded: String(encoded))), as: UTF8.self)
        #expect(text.contains("“Feedback.wav”") && text.contains("The button is too small."))
    }

    @Test @MainActor func failedTranscriptKeepsTheRecordingAndCanBeRetried() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let recording = OCComposeFile(name: "Feedback.wav", mime: "audio/wav", data: OCVoiceWAV.file(Data(count: 32_000)))
        fixture.thread.attach([recording])
        try await transcribed(fixture.thread)
        #expect(fixture.thread.composer.files == [recording])
        #expect(fixture.thread.error != nil && fixture.thread.canSend)

        OCThreadProtocol.wire.withLock { $0.transcript = "Second try." }
        fixture.thread.transcribe(recording.id)
        try await transcribed(fixture.thread)
        #expect(fixture.thread.composer.files.first?.transcript == "Second try." && fixture.thread.error == nil)
    }

    @Test @MainActor func removingARecordingStopsItsTranscript() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.transcript = "Unused." }
        let recording = OCComposeFile(name: "Feedback.wav", mime: "audio/wav", data: OCVoiceWAV.file(Data(count: 32_000)))
        fixture.thread.attach([recording])
        fixture.thread.removeFile(recording.id)
        #expect(fixture.thread.transcribing.isEmpty)
        try await transcribed(fixture.thread)
        #expect(fixture.thread.composer.files.isEmpty && fixture.thread.error == nil)
    }

    @MainActor private func transcribed(_ thread: OCThread) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !thread.transcribing.isEmpty {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private typealias Fixture = (thread: OCThread, client: OCSessionClient, session: OCSession, profile: String, draftPath: URL)

    private static let target = OCReactionTarget(messageID: "msg_reply", partID: "msg_reply-0")

    @MainActor private func reactionFixture(_ text: String) async throws -> Fixture {
        let fixture = try makeFixture()
        let reply: OCValue = ["id": "msg_reply", "type": "assistant", "finish": "stop", "content": [["type": "text", "text": .string(text)]]]
        OCThreadProtocol.wire.withLock { $0.messages = [rawMessage("msg_ask", "Hello"), reply] }
        await fixture.thread.synchronize()
        return fixture
    }

    @Test @MainActor func anEmojiWaitsForTheModelAndGoesAwayUnread() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        await thread.react("❤️", to: Self.target, text: "Done.")
        #expect(thread.reactions[Self.target] == "❤️")
        let sent = OCThreadProtocol.wire.withLock { $0.syntheticBodies }
        #expect(sent.count == 1 && sent[0]["resume"] == false)
        #expect(sent[0]["text"] == "The owner reacted ❤️ to your message:\n> Done.")
        #expect(thread.visibleInbox.isEmpty)
        // It stays on screen while the app reconnects.
        thread.markDisconnected()
        #expect(thread.reactions[Self.target] == "❤️")
        await thread.synchronize()
        // Another one replaces it, and the same one takes it back. The model never hears of either.
        await thread.react("🎉", to: Self.target, text: "Done.")
        #expect(thread.reactions[Self.target] == "🎉")
        #expect(OCThreadProtocol.wire.withLock { $0.inbox.count } == 1)
        await thread.react("🎉", to: Self.target, text: "Done.")
        #expect(thread.reactions[Self.target] == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.inbox.isEmpty && $0.syntheticBodies.count == 2 })
    }

    @MainActor private func unfinishedReply(_ content: [OCValue], streamed: Bool) async throws -> Fixture {
        let fixture = try makeFixture()
        var reply: OCValue = ["id": "msg_reply", "type": "assistant", "time": ["created": 1], "content": .array(content)]
        if streamed { reply["time"] = ["created": 1, "streamed": 2] }
        OCThreadProtocol.wire.withLock {
            $0.messages = [rawMessage("msg_ask", "Hello"), reply]
            $0.activeIDs = [OCThreadProtocol.sessionID]
        }
        await fixture.thread.synchronize()
        return fixture
    }

    @Test @MainActor func aFinishedTextTakesAnEmojiWhileItsToolStillRuns() async throws {
        let text = "I’m checking both builds now. Shall I publish them?"
        let tool: OCValue = ["type": "tool", "id": "call_1", "name": "shell", "state": ["status": "running", "input": [:]]]
        let fixture = try await unfinishedReply([["type": "text", "text": .string(text)], tool], streamed: true)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let reply = try #require(thread.rows.last), part = try #require(reply.parts.first)
        #expect(thread.working && reply.finish == nil)
        #expect(thread.hasFinished(part, of: reply))

        // It waits for the model's next look, and a thumb on a question isn't an answer while the turn goes on.
        await thread.react("👍", to: Self.target, text: text)
        let sent = OCThreadProtocol.wire.withLock { $0.syntheticBodies }
        #expect(sent.count == 1 && sent[0]["resume"] == false && sent[0]["metadata"][OCReactions.key]["answer"] == .null)
        #expect(thread.reactions[Self.target] == "👍")

        // The end of the step doesn't move it to another text.
        OCThreadProtocol.wire.withLock {
            $0.messages[1]["finish"] = "tool-calls"
            $0.readInbox()
            $0.messages.append(["id": "msg_next", "type": "assistant", "finish": "stop", "content": [["type": "text", "text": "Both passed."]]])
            $0.activeIDs = []
        }
        await thread.synchronize()
        let finished = try #require(thread.rows.first { $0.id == "msg_reply" }?.parts.first)
        #expect(finished.id == Self.target.partID && finished.text == text)
        #expect(thread.reactions[Self.target] == "👍" && thread.reactions["msg_next"].owner.isEmpty)
    }

    @Test @MainActor func onlyTheTextsThatAreCompleteTakeAnEmoji() async throws {
        let tool: OCValue = ["type": "tool", "id": "call_1", "name": "shell", "state": ["status": "running", "input": [:]]]
        let fixture = try await unfinishedReply([["type": "reasoning", "text": ""], ["type": "text", "text": "First."], tool,
                                                 ["type": "text", "text": "Second"]], streamed: false)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        func finished() throws -> [String] {
            let reply = try #require(thread.rows.last)
            return reply.parts.filter { thread.hasFinished($0, of: reply) }.compactMap(\.text)
        }
        // A tool that follows doesn't prove that a text is complete: some models go on with it.
        #expect(try finished().isEmpty)

        let first = OCWrittenText(messageID: "msg_reply", ordinal: 0), second = OCWrittenText(messageID: "msg_reply", ordinal: 1)
        thread.finishText(first, "First.")
        #expect(try finished() == ["First."])
        // The last words may still have to be read.
        thread.finishText(second, "Second text.")
        #expect(try finished() == ["First."])
        OCThreadProtocol.wire.withLock { $0.messages[1]["content"] = [
            ["type": "reasoning", "text": ""], ["type": "text", "text": "First."], tool, ["type": "text", "text": "Second text."],
        ] }
        await thread.synchronize()
        #expect(try finished() == ["First.", "Second text."])

        // A short break in the connection doesn't make a complete text incomplete.
        thread.markDisconnected()
        #expect(try finished() == ["First.", "Second text."])

        let own = try #require(thread.rows.first)
        #expect(!thread.hasFinished(OCMessagePart(id: own.id, raw: ["type": "text", "text": "Hello"]), of: own))
    }

    @Test @MainActor func anEmojiWaitsForAShortBreakInTheConnection() async throws {
        let fixture = try await reactionFixture("Shall I publish it?")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.markDisconnected()
        let reacting = Task { await thread.react("👍", to: Self.target, text: "Shall I publish it?") }
        try await waitForDeliveryFixture { thread.reactions[Self.target] == "👍" }
        #expect(OCThreadProtocol.wire.withLock { $0.syntheticBodies.isEmpty })
        await thread.synchronize()
        await reacting.value
        let sent = OCThreadProtocol.wire.withLock { $0.syntheticBodies }
        #expect(sent.count == 1 && sent[0]["resume"] == true)
        #expect(thread.reactions[Self.target] == "👍" && thread.error == nil)
    }

    @Test @MainActor func anEmojiThatNeverReachesTheServerSaysSo() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        fixture.thread.markDisconnected()
        fixture.thread.reactionPatience = .milliseconds(50)
        await fixture.thread.react("❤️", to: Self.target, text: "Done.")
        #expect(fixture.thread.reactions[Self.target] == nil)
        #expect(fixture.thread.error == "Your reaction wasn’t saved. Try it again.")
        #expect(OCThreadProtocol.wire.withLock { $0.syntheticBodies.isEmpty })
    }

    /// `nil` taps the same one again, which takes it back.
    @Test(arguments: ["😅", nil]) @MainActor func anEmojiTappedWhileTheLastOneIsStillOnItsWayCounts(next: String?) async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.gateNextSynthetic = true }
        let first = Task { await thread.react("❤️", to: Self.target, text: "Done.") }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        #expect(thread.reactions[Self.target] == "❤️")

        let second = Task { await thread.react(next ?? "❤️", to: Self.target, text: "Done.") }
        await second.value
        #expect(thread.reactions[Self.target] == next, "It shows at once, however slow the server is.")
        OCThreadProtocol.releaseReceipt()
        await first.value

        #expect(thread.reactions[Self.target] == next && thread.error == nil)
        let waiting = OCThreadProtocol.wire.withLock { $0.inbox }
        #expect(waiting.map { $0["payload"]["metadata"][OCReactions.key]["emoji"].string } == (next.map { [$0] } ?? []))
    }

    @Test @MainActor func aThumbTakenBackBeforeItLeavesNeverAnswers() async throws {
        let fixture = try await reactionFixture("Shall I publish it?")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        await thread.react("❤️", to: Self.target, text: "Shall I publish it?")
        // The ❤️ is withdrawn first, and the read after that is slow.
        OCThreadProtocol.wire.withLock { $0.holdNextHistory = true }
        let thumb = Task { await thread.react("👍", to: Self.target, text: "Shall I publish it?") }
        try await waitForDeliveryFixture { OCThreadProtocol.historyGate.withLock { $0 != nil } }
        await thread.react("👍", to: Self.target, text: "Shall I publish it?")
        #expect(thread.reactions[Self.target] == nil)
        OCThreadProtocol.releaseHistory()
        await thumb.value
        #expect(thread.reactions[Self.target] == nil && thread.error == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.syntheticBodies.count == 1 && $0.inbox.isEmpty })
    }

    @Test @MainActor func aQuestionGetsOneAnswer() async throws {
        let fixture = try await reactionFixture("Shall I publish it?")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.gateNextSynthetic = true }
        let first = Task { await thread.react("👍", to: Self.target, text: "Shall I publish it?") }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        await thread.react("👎", to: Self.target, text: "Shall I publish it?")
        OCThreadProtocol.wire.withLock { $0.timeoutNextHistory = true }
        OCThreadProtocol.releaseReceipt()
        await first.value
        let sent = OCThreadProtocol.wire.withLock { $0.syntheticBodies }
        #expect(sent.map { $0["resume"].bool } == [true, false])
        #expect(thread.reactions[Self.target] == "👎" && thread.error == nil)
    }

    @Test @MainActor func aNewerEmojiFromAnotherDeviceWins() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.gateNextSynthetic = true }
        let mine = Task { await thread.react("❤️", to: Self.target, text: "Done.") }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        #expect(thread.isNeeded, "Leaving the chat must not lose it.")
        OCThreadProtocol.wire.withLock {
            $0.inbox = [["id": "msg_other", "type": "synthetic", "payload": ["text": "", "metadata": OCReactions.metadata("🎉", removed: false, on: Self.target)]]]
        }
        OCThreadProtocol.releaseReceipt()
        await mine.value
        #expect(thread.reactions[Self.target] == "🎉" && !thread.isNeeded)
    }

    @Test @MainActor func aSavedEmojiStaysWhenTheServerIsTooSlowToShowIt() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.timeoutNextHistory = true }
        await thread.react("😅", to: Self.target, text: "Done.")
        #expect(thread.snapshotTimedOut && thread.error == nil)
        #expect(thread.reactions[Self.target] == "😅")
        // The server's own copy takes over, also once the model has read it.
        await thread.synchronize()
        #expect(thread.reactions[Self.target] == "😅")
        OCThreadProtocol.wire.withLock { $0.readInbox() }
        await thread.synchronize()
        #expect(thread.reactions[Self.target] == "😅")
        await thread.react("😅", to: Self.target, text: "Done.")
        #expect(thread.reactions[Self.target] == nil)
    }

    @Test @MainActor func aBusyChatDoesNotWipeAwayWhyAnEmojiFailed() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.rejectSynthetic = 1 }
        await thread.react("❤️", to: Self.target, text: "Done.")
        await thread.synchronize()
        #expect(thread.error == "Your reaction wasn’t saved. Try it again.")
        // It is over once an emoji is saved.
        await thread.react("❤️", to: Self.target, text: "Done.")
        #expect(thread.reactions[Self.target] == "❤️" && thread.error == nil)
    }

    @Test @MainActor func anEmojiNeverStartsAnArchivedChat() async throws {
        let fixture = try await reactionFixture("Shall I publish it?")
        defer { cleanup(fixture) }
        var raw = fixture.thread.session.raw.object
        raw["time"] = ["archived": 1]
        fixture.thread.session = try OCSession(raw: .object(raw))
        await fixture.thread.react("👍", to: Self.target, text: "Shall I publish it?")
        #expect(fixture.thread.reactions[Self.target] == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.syntheticBodies.isEmpty })
    }

    @Test @MainActor func takingBackAnEmojiTheModelReadTellsIt() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        await fixture.thread.react("❤️", to: Self.target, text: "Done.")
        OCThreadProtocol.wire.withLock { $0.readsBeforeWithdrawal = true }
        await fixture.thread.react("❤️", to: Self.target, text: "Done.")
        #expect(fixture.thread.reactions[Self.target] == nil)
        let last = try #require(OCThreadProtocol.wire.withLock { $0.syntheticBodies.last })
        #expect(last["metadata"][OCReactions.key]["removed"] == true && last["resume"] == false)
        #expect(last["text"].string?.hasPrefix("The owner took back their ❤️") == true)
    }

    @Test @MainActor func anEmojiTakenBackStaysAwayWhenTheNextReadFails() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        await fixture.thread.react("❤️", to: Self.target, text: "Done.")
        OCThreadProtocol.wire.withLock { $0.failsAfterWithdrawal = true }
        await fixture.thread.react("❤️", to: Self.target, text: "Done.")
        #expect(fixture.thread.reactions[Self.target] == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.syntheticBodies.count } == 1)
    }

    @Test(arguments: [("Shall I publish it?", "👍", true), ("Shall I publish it?", "❤️", false), ("Done.", "👍", false)])
    @MainActor func onlyAThumbOnAQuestionWakesTheModel(text: String, emoji: String, wakes: Bool) async throws {
        let fixture = try await reactionFixture(text)
        defer { cleanup(fixture) }
        await fixture.thread.react(emoji, to: Self.target, text: text)
        let sent = try #require(OCThreadProtocol.wire.withLock { $0.syntheticBodies.last })
        #expect(sent["resume"] == .bool(wakes))
        #expect((sent["metadata"][OCReactions.key]["answer"] == true) == wakes)
        #expect(fixture.thread.reactions[Self.target] == emoji)
    }

    @Test @MainActor func anEmojiThatFailedLeavesTheMessageAndSaysSo() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.rejectSynthetic = 1 }
        await fixture.thread.react("❤️", to: Self.target, text: "Done.")
        #expect(fixture.thread.reactions[Self.target] == nil)
        #expect(fixture.thread.error == "Your reaction wasn’t saved. Try it again.")
    }

    @Test(arguments: [false, true]) @MainActor func aRejectedReplacementRestoresTheOldReactionOrExplainsItsLoss(rejectRestore: Bool) async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        await thread.react("❤️", to: Self.target, text: "Done.")
        OCThreadProtocol.wire.withLock { $0.rejectSynthetic = rejectRestore ? 2 : 1 }

        await thread.react("🎉", to: Self.target, text: "Done.")

        let sent = OCThreadProtocol.wire.withLock { $0.syntheticBodies }
        #expect(sent.compactMap { $0["metadata"][OCReactions.key]["emoji"].string } == ["❤️", "🎉", "❤️"])
        #expect(sent.last?["resume"].bool == false)
        #expect(thread.reactions[Self.target] == (rejectRestore ? nil : "❤️"))
        #expect(OCThreadProtocol.wire.withLock { $0.inbox.count } == (rejectRestore ? 0 : 1))
        #expect(thread.error == (rejectRestore ? "Your new reaction wasn’t saved. Your old reaction is gone."
                : "Your new reaction wasn’t saved. Your old reaction was restored."))
    }

    @Test(arguments: ["🎉", "👍"]) @MainActor func aLostReplacementReceiptDoesNotRestoreOrRepeatAReaction(emoji: String) async throws {
        let text = "Shall I publish it?"
        let fixture = try await reactionFixture(text)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        await thread.react("❤️", to: Self.target, text: text)
        OCThreadProtocol.wire.withLock { $0.dropSyntheticReceipt = true }

        await thread.react(emoji, to: Self.target, text: text)

        #expect(OCThreadProtocol.wire.withLock { $0.syntheticBodies.count } == 2)
        #expect(thread.reactions[Self.target] == emoji && thread.error == nil)
    }

    @Test @MainActor func losingTheConnectionAfterWithdrawalReportsTheRemovedReaction() async throws {
        let fixture = try await reactionFixture("Done.")
        defer { cleanup(fixture) }
        let thread = fixture.thread
        await thread.react("❤️", to: Self.target, text: "Done.")
        OCThreadProtocol.wire.withLock { $0.failsAfterWithdrawal = true }

        await thread.react("🎉", to: Self.target, text: "Done.")

        #expect(thread.reactions[Self.target] == nil)
        #expect(thread.error == "Your old reaction was removed. Couldn’t confirm your new reaction.")
    }

    private static let question: OCValue = ["id": "frm_question", "metadata": ["kind": "question", "tool": ["id": "call_1"]]]
    // A plan that ran out asks through a plugin, and only an answer there may close it.
    private static let planLimit: OCValue = ["id": "frm_limit", "metadata": ["kind": "question", "plugin": "unbound.fallback"]]

    @Test(arguments: [0, 1]) @MainActor func aMessageWrittenOverAnOpenQuestionClosesItWithAReason(droppedReceipts: Int) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question, Self.planLimit]; $0.failPromptResponses = droppedReceipts }
        await fixture.thread.synchronize()
        #expect(fixture.thread.forms.count == 2)

        // A picture without words, sent over the question.
        fixture.thread.composer.files = [OCComposeFile(name: "fixture.png", mime: "image/png", data: Data("fixture".utf8))]
        await fixture.thread.submit()
        if droppedReceipts > 0 {
            #expect(OCThreadProtocol.wire.withLock { $0.closedForms.isEmpty })
            await fixture.thread.retry()
        }
        // Without a reason OpenCode would stop the reply and leave the message unread.
        #expect(OCThreadProtocol.wire.withLock { $0.closedForms } ==
                [.init(id: "frm_question", message: OCSessionClient.wroteInstead, sentBefore: 1)])
        await fixture.thread.synchronize()
        #expect(fixture.thread.forms == [Self.planLimit])
    }

    @Test @MainActor func admittedMessageClosesOnlyItsOriginalQuestionAfterReopeningOffline() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question, Self.planLimit]; $0.failFormClosures = true }
        await thread.synchronize()
        thread.composer.text = "Use the other color."
        await thread.submit()
        #expect(thread.composer.pending == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.closedForms }.isEmpty)
        thread.deactivate()

        let later: OCValue = ["id": "frm_later", "metadata": ["kind": "question", "tool": ["id": "call_2"]]]
        OCThreadProtocol.wire.withLock { $0.failFormClosures = false; $0.forms.append(later) }
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { reopened.deactivate() }
        await reopened.synchronize()
        try await waitForDeliveryFixture { !reopened.awaitsQuestionClosure }
        await reopened.synchronize()

        #expect(OCThreadProtocol.wire.withLock { $0.closedForms } ==
                [.init(id: "frm_question", message: OCSessionClient.wroteInstead, sentBefore: 1)])
        #expect(reopened.forms == [Self.planLimit, later])
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs }.count == 1)
    }

    @Test @MainActor func aCloseFailureRetriesWithoutAnotherConversationRead() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question]; $0.failFormClosures = true }
        await thread.synchronize()
        thread.composer.text = "Use the other color."
        await thread.submit()
        try #require(thread.awaitsQuestionClosure)

        OCThreadProtocol.wire.withLock { $0.failFormClosures = false }
        try await waitForDeliveryFixture { !thread.awaitsQuestionClosure }
        #expect(OCThreadProtocol.wire.withLock { $0.closedForms.map(\.id) } == ["frm_question"])
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs }.count == 1)
    }

    enum PublishedPrompt: Sendable, CaseIterable { case inbox, history, afterReconnect }

    @Test(arguments: PublishedPrompt.allCases) @MainActor
    func confirmsPublishedPromptWhileReceiptAndServiceQuestionsWait(evidence: PublishedPrompt) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question, Self.planLimit] }
        var loaded = false
        let load = Task { await thread.synchronize(); loaded = true }
        defer { load.cancel() }
        try await waitForDeliveryFixture { loaded }
        #expect(thread.forms == [Self.question, Self.planLimit])
        thread.composer.text = "Send the original draft."
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }
        let send = Task { await thread.submit() }
        defer { send.cancel(); OCThreadProtocol.releaseReceipt() }
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        let pending = try #require(thread.composer.pending)
        #expect(thread.sending && thread.canStopTrying)
        thread.composer.text = "A separate draft."
        let attachment = OCComposeFile(name: "keep.txt", mime: "text/plain", data: Data("keep".utf8))
        thread.composer.files = [attachment]
        try #require(thread.saveDraft())
        if evidence == .afterReconnect { thread.markDisconnected() }

        OCThreadProtocol.wire.withLock { wire in
            if evidence == .inbox {
                wire.messages.removeAll { $0["id"].string == pending.id }
                wire.inbox = [["id": .string(pending.id), "sessionID": .string(thread.id), "type": "user",
                               "payload": ["text": "Send the original draft."]]]
            }
            // Put a later, unrelated question on the server before reconciling.
            wire.forms.append(["id": "frm_later", "metadata": ["kind": "question", "tool": ["id": "call_2"]]])
            wire.activeIDs = ["ses_service_helper"]
            wire.children = [["id": "ses_service_helper", "parentID": .string(thread.id), "title": "Helper",
                              "location": ["directory": "/fixture/project"]]]
            wire.gateNextFolderForms = true
        }
        var refreshed = false
        let refresh = Task { await thread.synchronize(reconcileChildren: true); refreshed = true }
        defer { refresh.cancel(); OCThreadProtocol.releaseFolderForms() }
        try await waitForDeliveryFixture {
            OCThreadProtocol.folderFormsGate.withLock { $0 != nil } && thread.composer.pending == nil
                && (thread.rows.contains { $0.id == pending.id } || thread.visibleInbox.contains { $0.id == pending.id })
        }
        #expect(thread.rows.contains { $0.id == pending.id } || thread.visibleInbox.contains { $0.id == pending.id })
        #expect(thread.composer.pending == nil && !thread.canStopTrying && thread.deliveryError == nil)
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath))
        #expect(saved.pending == nil && saved.text == "A separate draft." && saved.files == [attachment])
        try await waitForDeliveryFixture { OCThreadProtocol.wire.withLock { !$0.closedForms.isEmpty } }
        #expect(OCThreadProtocol.wire.withLock { $0.closedForms } ==
                [.init(id: "frm_question", message: OCSessionClient.wroteInstead, sentBefore: 1)])

        // Let the late transport response or error arrive while service questions still wait.
        OCThreadProtocol.releaseReceipt(dropped: evidence == .history)
        try await waitForDeliveryFixture { !thread.sending }
        #expect(thread.composer.pending == nil && thread.deliveryError == nil)
        #expect(thread.composer.text == "A separate draft." && thread.composer.files == [attachment])
        OCThreadProtocol.releaseFolderForms()
        try await waitForDeliveryFixture { refreshed }
        #expect(OCThreadProtocol.wire.withLock { wire in
            wire.sentPromptIDs == [pending.id] &&
                (wire.messages + wire.inbox).count { $0["id"].string == pending.id } == 1 &&
                wire.closedForms.count == 1 && wire.forms.map { $0["id"].string } == ["frm_limit", "frm_later"]
        })
    }

    enum UnprovenPrompt: Sendable, CaseIterable {
        case sameTextOtherID, wrongText, wrongInboxSession, wrongHistorySession, wrongByIDSession, notFound, command
    }

    @Test(arguments: UnprovenPrompt.allCases) @MainActor
    func unrelatedNativeEvidenceDoesNotRetireOrResendPendingDraft(evidence: UnprovenPrompt) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let text = evidence == .command ? "/fixture-check" : "Send the original draft."
        let pending = OCOutgoing(id: "msg_pending_fixture", text: text, files: [], stopped: true)
        thread.composer = OCDraftFile(text: "A separate draft.", pending: pending)
        try #require(thread.saveDraft())
        OCThreadProtocol.wire.withLock { wire in
            switch evidence {
            case .sameTextOtherID: wire.messages = [rawMessage("msg_other", text)]
            case .wrongText: wire.messages = [rawMessage(pending.id, "A different prompt.")]
            case .wrongInboxSession:
                wire.inbox = [["id": .string(pending.id), "sessionID": "ses_elsewhere", "type": "user",
                               "payload": ["text": .string(text)]]]
            case .wrongHistorySession:
                wire.messages = [["id": .string(pending.id), "sessionID": "ses_elsewhere",
                                  "type": "user", "text": .string(text)]]
            case .wrongByIDSession:
                wire.directMessage = ["id": .string(pending.id), "sessionID": "ses_elsewhere",
                                      "type": "user", "text": .string(text)]
            case .notFound: break
            case .command: wire.messages = [rawMessage(pending.id, text)]
            }
        }
        var finished = false
        let refresh = Task { await thread.appear(); finished = true }
        defer { refresh.cancel() }
        try await waitForDeliveryFixture { finished }
        #expect(thread.composer.pending == pending && thread.composer.text == "A separate draft.")
        if evidence == .wrongInboxSession {
            #expect(thread.visibleInbox.isEmpty)
            #expect(thread.localPrompts.map(\.id) == [pending.id])
        }
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty && $0.commandCalls == 0 && $0.closedForms.isEmpty })
    }

    @MainActor private func waitForDeliveryFixture(_ done: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !done() && clock.now < deadline { try await clock.sleep(for: .milliseconds(10)) }
        try #require(done(), "The delivery fixture did not reach its expected boundary.")
    }

    @Test @MainActor func aMessageThatWasNotSentLeavesTheQuestionOpen() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock { $0.forms = [Self.question]; $0.rejectPromptOnce = 400 }
        await fixture.thread.synchronize()
        fixture.thread.composer.text = "Never mind the color"
        await fixture.thread.submit()
        #expect(fixture.thread.deliveryError != nil && fixture.thread.forms == [Self.question])
        #expect(fixture.thread.visibleInbox.isEmpty)
        let unsent = try #require(fixture.thread.localPrompts.first)
        #expect(fixture.thread.localMessage(unsent)?.text == "Never mind the color")
        #expect(!fixture.thread.awaitingReceipt && fixture.thread.canEditUnsent)
        #expect(OCThreadProtocol.wire.withLock { $0.closedForms.isEmpty })
    }

    /// Google asks before it trashes a file. OpenCode keeps that question under no conversation.
    @Test(arguments: [false, true]) @MainActor func aServicesQuestionShowsWhereItsCallWaits(inScript: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        func ask(_ id: String, _ server: String) -> OCValue {
            ["id": .string(id), "sessionID": "global", "title": "A service is requesting input",
             "metadata": ["kind": "mcp-elicitation", "server": .string(server), "message": "Move a.txt to the trash?"],
             "fields": [["key": "choice", "type": "string"]]]
        }
        let state: OCValue = inScript
            ? ["status": "running", "metadata": ["toolCalls": [["tool": "google-drive.trash_file", "status": "running"]]]]
            : ["status": "running"]
        let reply: OCValue = ["id": "msg_reply", "type": "assistant", "content": [
            ["type": "tool", "id": "call_1", "name": .string(inScript ? "execute" : "google-drive_trash_file"), "state": state]
        ]]
        OCThreadProtocol.wire.withLock {
            $0.activeIDs = [OCThreadProtocol.sessionID]
            $0.messages = [reply]
            $0.folderForms = [ask("frm_drive", "google-drive"), ask("frm_other", "calendar"), ["id": "frm_chat", "sessionID": "ses_other"]]
        }
        await fixture.thread.synchronize()
        let shown = try #require(fixture.thread.forms.first)
        #expect(fixture.thread.forms.count == 1 && shown["id"] == "frm_drive" && fixture.thread.waitingForUser)
        #expect(shown["title"] == "Move a.txt to the trash?" && shown["location"]["directory"] == "/fixture/project")

        // Answered here or elsewhere, it goes.
        OCThreadProtocol.wire.withLock { $0.folderForms = [] }
        await fixture.thread.synchronize()
        #expect(fixture.thread.forms.isEmpty)
    }

    private static func serviceQuestion(_ id: String) -> OCValue {
        ["id": .string(id), "sessionID": "global", "title": "A service is requesting input",
         "metadata": ["kind": "mcp-elicitation", "server": "google-drive", "message": "Move a.txt to the trash?"],
         "fields": [["key": "choice", "type": "string"]]]
    }

    @Test @MainActor func aHelpersServiceQuestionShowsFromItsOwnFolder() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseChildren(); cleanup(fixture) }
        OCThreadProtocol.wire.withLock {
            $0.activeIDs = ["ses_helper"]
            $0.children = [["id": "ses_helper", "title": "Helper", "parentID": .string(OCThreadProtocol.sessionID),
                            "location": ["directory": "/fixture/worktree"]]]
            $0.holdNextChildren = true
            // A question in this chat's folder isn't the helper's, and this chat waits for nothing.
            $0.folderForms = [Self.serviceQuestion("frm_here")]
            $0.elsewhere = ["/fixture/worktree": [Self.serviceQuestion("frm_there")]]
        }
        let snapshot = Task { await fixture.thread.synchronize() }
        defer { snapshot.cancel() }
        try await waitForDeliveryFixture {
            fixture.thread.loaded && fixture.thread.active.contains("ses_helper") &&
                OCThreadProtocol.childrenGate.withLock { $0 != nil }
        }
        #expect(fixture.thread.forms.isEmpty)
        OCThreadProtocol.releaseChildren()
        // The chat snapshot doesn't wait for child discovery. Publishing the
        // helper starts a separate read of the question in its own folder.
        try await waitForDeliveryFixture {
            fixture.thread.forms.contains { $0["id"].string == "frm_there" }
        }
        #expect(fixture.thread.forms.map { $0["id"].string } == ["frm_there"])
        let question = try #require(fixture.thread.forms.first)
        #expect(OCDecisionPictures.folder(for: question, fallback: fixture.thread.directory) == "/fixture/worktree")
        #expect(fixture.thread.questionFolders == ["/fixture/project", "/fixture/worktree"])
        await snapshot.value
    }

    @Test @MainActor func aFailedReadOfServiceQuestionsIsTriedAgain() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        OCThreadProtocol.wire.withLock {
            $0.activeIDs = [OCThreadProtocol.sessionID]
            $0.messages = [["id": "msg_reply", "type": "assistant", "content": [
                ["type": "tool", "id": "call_1", "name": "google-drive_trash_file", "state": ["status": "running"]]
            ]]]
            $0.folderForms = [Self.serviceQuestion("frm_drive")]
            $0.failFolderReads = 1
        }
        await fixture.thread.synchronize()
        #expect(fixture.thread.forms.isEmpty)
        let clock = ContinuousClock(), limit = clock.now + .seconds(20)
        while fixture.thread.forms.isEmpty, clock.now < limit { try await Task.sleep(for: .milliseconds(50)) }
        #expect(fixture.thread.forms.map { $0["id"].string } == ["frm_drive"])
    }

    @Test func aServiceQuestionMayBelongToAnotherChatInItsFolder() throws {
        func session(_ id: String, _ folder: String, parent: String? = nil) throws -> OCSession {
            try OCSession(raw: ["id": .string(id), "title": "Chat", "location": ["directory": .string(folder)],
                                "parentID": parent.map { .string($0) } ?? .null])
        }
        let here = try session("ses_a", "/p")
        let form: OCValue = ["id": "frm_1", "sessionID": "global", "location": ["directory": "/p"]]
        func unsure(_ other: OCSession, active: Set<String> = ["ses_a", "ses_b"], form: OCValue = form) -> Bool {
            OCServiceQuestion.mayBelongElsewhere(form, shownIn: here, sessions: [here, other], active: active)
        }
        #expect(try unsure(session("ses_b", "/p")))
        #expect(try !unsure(session("ses_b", "/p"), active: ["ses_a"]))
        #expect(try !unsure(session("ses_b", "/q")))
        #expect(try unsure(session("ses_b", "")))
        #expect(try !unsure(session("ses_b", "/p", parent: "ses_a")))
        #expect(try !unsure(session("ses_b", "/p"), form: ["id": "frm_1", "sessionID": "ses_a", "location": ["directory": "/p"]]))
    }

    @Test func anOlderSessionRowDoesNotHideACompetingChatInTheQuestionsFolder() throws {
        let here = try OCSession(raw: ["id": "ses_a", "location": ["directory": "/new"]])
        let older = try OCSession(raw: ["id": "ses_b", "location": ["directory": "/old"]])
        let current = try OCSession(raw: ["id": "ses_b", "location": ["directory": "/new"]])
        let form: OCValue = ["id": "frm_1", "sessionID": "global", "location": ["directory": "/new"]]
        #expect(OCServiceQuestion.mayBelongElsewhere(form, shownIn: here, sessions: [older, current], active: [here.id, current.id]))
    }

    @Test func aLongServiceQuestionIsReadAboveItsAnswer() throws {
        let long = String(repeating: "Read this first. ", count: 20)
        let form: OCValue = ["id": "frm_1", "sessionID": "global", "title": "x is requesting input",
                             "metadata": ["kind": "mcp-elicitation", "server": "x", "message": .string(long)],
                             "fields": [["key": "a", "description": "Pick one"], ["key": "b"]]]
        #expect(OCServiceQuestion.pick(from: [form], calls: ["xy_do"], helping: false, directory: "/p").isEmpty)
        let shown = try #require(OCServiceQuestion.pick(from: [form], calls: [], helping: true, directory: "/p").first)
        #expect(shown["title"] == "x is requesting input" && shown["fields"].array.count == 2)
        #expect(shown["fields"].array[0]["description"].string?.hasPrefix("Read this first.") == true)
        #expect(shown["fields"].array[0]["description"].string?.hasSuffix("Pick one") == true)
    }

    @Test @MainActor func aManuallyCompletedDraftDoesNotSilentlyDiscardTheKeptDictationRecording() async throws {
        let fixture = try makeFixture()
        defer {
            cleanup(fixture)
            OCKeptRecording.removeAll(profile: fixture.profile)
        }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let scope = OCDictationControl.Scope(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id)
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: nil,
            place: .init(profile: fixture.profile, sessionID: thread.id))
        thread.composer.text = "Note: "
        thread.dictation.start(scope: scope, to: destination,
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in throw OCTranscriptionError.modelUnavailable })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.leave()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await thread.dictation.settled()
        #expect(thread.dictation.issue != nil && thread.dictation.control.canRetry)
        let kept = try #require(recorder.kept)
        #expect(kept.read() != nil)

        // "Later" only dismisses the alert. Typing something else is not consent to delete audio.
        thread.dictation.dismissIssue()
        thread.composer.text = "Note: finished by hand"
        #expect(!thread.submitDraft().saved)
        #expect(thread.composer.text == "Note: finished by hand")
        #expect(thread.dictation.control.canRetry && kept.read() != nil)
        thread.dictation.discardRecording()
        #expect(thread.submitDraft().saved)
        #expect(!thread.dictation.control.canRetry)
        #expect(kept.read() == nil)
    }

    @Test(arguments: ["Send the draft as written.", ""]) @MainActor
    func sendingDuringQuietDictationDoesNotWaitOrUseItsWords(_ text: String) async throws {
        let fixture = try makeFixture()
        defer {
            cleanup(fixture)
            OCKeptRecording.removeAll(profile: fixture.profile)
        }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        let control = OCDictationControl(recorder: recorder)
        thread.dictation = OCDictation(control: control)
        thread.dictation.shows(true, in: UUID())
        let scope = OCDictationControl.Scope(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id)
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: nil,
            place: .init(profile: fixture.profile, sessionID: thread.id))
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        thread.composer.text = text
        thread.dictation.start(scope: scope, to: destination,
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in
                                   for await _ in gate.stream {}
                                   return "late words"
                               })
        await control.operation?.value
        let kept = try #require(recorder.kept)
        let writer = try #require(kept.writer())
        let pcm = OCDictationTestAudio.speech()
        writer.append(pcm)
        writer.close()
        control.stop(quietIfShort: true)
        #expect(control.phase == .idle && !control.canRetry)
        #expect(kept.read() != nil, "A short recording can contain words that have not been saved.")
        recorder.completion?(.success(.init(pcm: pcm)))
        let background = control.operation
        let result = thread.submitDraft()
        #expect(result.saved == !text.isEmpty)
        #expect(!control.isQuietTake)
        thread.composer.text = "Next draft"
        gate.continuation.finish()
        await background?.value
        await result.delivery?.value
        let prompts = OCThreadProtocol.wire.withLock { $0.promptBodies }
        #expect(prompts.compactMap { $0["text"].string } == (text.isEmpty ? [] : [text]))
        #expect(thread.composer.text == "Next draft")
        #expect(thread.dictation.issue == nil)
        #expect(OCKeptRecording.waiting(profile: fixture.profile).map(\.id) == [kept.id])
    }

    enum DictatedSendEdit: CaseIterable, Sendable { case typing, attachment, paste, quote }

    @Test(arguments: DictatedSendEdit.allCases) @MainActor
    func editsMadeWhileTheLastWordsArriveGoWithTheMessageOnce(_ action: DictatedSendEdit) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let attachment = OCComposeFile(name: "draft.txt", mime: "text/plain", data: Data("draft".utf8))
        thread.composer.text = "Use"
        thread.composer.files = [attachment]
        thread.composer.paste("pasted words")
        let paste = try #require(thread.composer.pastes?.first)
        let quote = OCReplyTo(messageID: "msg_q", partID: "msg_q-0", mine: false, text: "Which?", date: nil)
        thread.composer.replyTo = quote
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        thread.dictation.start(scope: .init(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id),
                               to: workspace.dictationDestination(in: thread),
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in
                                   for await _ in gate.stream {}
                                   return "blue."
                               })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.send()
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: OCDictationTestAudio.speech())))
        switch action {
        case .typing:
            thread.composer.text = "Use it"
        case .attachment:
            thread.removeFile(attachment.id)
        case .paste:
            thread.composer.removePaste(paste.id)
            thread.flushDraft()
        case .quote:
            thread.removeQuote()
        }
        gate.continuation.finish()
        await thread.dictation.settled()
        try await waitForDeliveryFixture { !thread.sending }
        await workspace.refresh()

        let prompts = OCThreadProtocol.wire.withLock { $0.promptBodies }
        #expect(prompts.count == 1)
        let body = try #require(prompts.first)
        let expected = OCSentText.prompt(action == .typing ? "Use it blue." : "Use blue.",
                                         pastes: action == .paste ? [] : [paste], replyTo: action == .quote ? nil : quote)
        #expect(body["text"].string == expected)
        #expect(body["files"].array.map { $0["name"].string } == (action == .attachment ? [] : ["draft.txt"]))
        #expect((body["metadata"][OCSentText.pastesKey] != .null) == (action != .paste))
        #expect((body["metadata"][OCReplyTo.key] != .null) == (action != .quote))
        // Nothing of the message that went out stays in the box to be sent again.
        #expect(thread.composer.text.isEmpty && thread.composer.files.isEmpty && thread.composer.pastes == nil && thread.composer.replyTo == nil)
        #expect(thread.dictation.issue == nil)
    }

    @Test(arguments: ["send to rob", "send", "", "Please send to bob asap"]) @MainActor
    func editsToTheLiveWordsAfterSendAreNeverAppendedToTheOriginal(_ edit: String) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture); OCKeptRecording.removeAll(profile: fixture.profile) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        let recorder = StubDictationRecorder()
        recorder.audio = OCDictationTestAudio.speech(seconds: 1)
        let captured = recorder.audio + OCDictationTestAudio.silence(seconds: 0.2)
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .milliseconds(150)))
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var finalRead = false
        thread.dictation.start(scope: .init(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id),
                               to: workspace.dictationDestination(in: thread),
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { wav, _ in
                                   // A cancelled preview request can enter the model after Stop.
                                   // Only the whole recording should reach the final-pass gate.
                                   if wav == OCVoiceWAV.file(recorder.audio) { return "send to bob" }
                                   if wav != OCVoiceWAV.file(captured) { return "" }
                                   finalRead = true
                                   for await _ in gate.stream {}
                                   return "Send to Bob."
                               })
        try await waitForDeliveryFixture { thread.composer.text == "send to bob" }
        #expect(thread.dictation.control.shownEnd == recorder.audio.count)
        thread.dictation.send()
        let complete = try #require(recorder.completion)
        complete(.success(.init(pcm: captured)))
        try await waitForDeliveryFixture { finalRead }
        try #require(thread.dictation.sending && thread.dictation.busy)
        thread.composer.text = edit
        thread.dictation.edited(edit)
        gate.continuation.finish()
        await thread.dictation.settled()
        try await waitForDeliveryFixture { !thread.sending }

        let expected = edit == "Please send to bob asap" ? "Please Send to Bob. asap" : edit
        let texts = OCThreadProtocol.wire.withLock { $0.promptBodies.compactMap { $0["text"].string } }
        #expect(texts == (expected.isEmpty ? [] : [expected]))
        #expect(thread.composer.text.isEmpty)
    }

    @Test @MainActor func aKeptRecordingIsNotDiscardedOrMovedByEditingASentMessage() async throws {
        let fixture = try makeFixture()
        defer {
            cleanup(fixture)
            OCKeptRecording.removeAll(profile: fixture.profile)
        }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let scope = OCDictationControl.Scope(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id)
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: nil,
            place: .init(profile: fixture.profile, sessionID: thread.id))
        thread.composer.text = "Note: "
        thread.dictation.start(scope: scope, to: destination,
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in throw OCTranscriptionError.modelUnavailable })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.leave()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await thread.dictation.settled()
        #expect(thread.dictation.control.canRetry)
        let kept = try #require(recorder.kept)
        #expect(kept.read() != nil)

        let sent = try OCMessage(raw: rawMessage("msg_old", "Red."))
        thread.edit(sent)
        #expect(thread.composer.editing == nil)
        #expect(thread.error != nil)
        #expect(kept.read() != nil && thread.composer.text == "Note: ")

        thread.dictation.discardRecording()
        thread.edit(sent)
        #expect(thread.composer.editing?.correction.messageID == "msg_old")
        #expect(thread.composer.text == "Red.")
    }

    @Test @MainActor func aKeptRecordingStaysAvailableAfterDismissingItsIssue() async throws {
        let fixture = try makeFixture()
        defer {
            cleanup(fixture)
            OCKeptRecording.removeAll(profile: fixture.profile)
        }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let scope = OCDictationControl.Scope(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id)
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: nil,
            place: .init(profile: fixture.profile, sessionID: thread.id))
        thread.dictation.start(scope: scope, to: destination,
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in throw OCTranscriptionError.modelUnavailable })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.leave()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await thread.dictation.settled()
        #expect(thread.dictation.issue != nil && thread.dictation.control.canRetry)
        #expect(!thread.showsKeptDictationBar)
        thread.dictation.dismissIssue()
        #expect(thread.showsKeptDictationBar)
        let kept = try #require(recorder.kept)
        #expect(kept.read() != nil)
        thread.dictation.discardRecording()
        #expect(!thread.showsKeptDictationBar && kept.read() == nil)
    }

    @Test @MainActor func aRecordingThatFailsDuringAnEditHoldsTheEditUntilItIsRetriedOrDiscarded() async throws {
        let fixture = try makeFixture()
        defer {
            cleanup(fixture)
            OCKeptRecording.removeAll(profile: fixture.profile)
        }
        let thread = fixture.thread
        let recorder = StubDictationRecorder()
        thread.dictation = OCDictation(control: OCDictationControl(recorder: recorder, liveInterval: .seconds(60)))
        let sent = try OCMessage(raw: rawMessage("msg_old", "Red."))
        thread.edit(sent)
        try #require(thread.composer.editing?.correction.messageID == "msg_old")
        let scope = OCDictationControl.Scope(server: fixture.client.api.scopeID, directory: thread.directory, context: thread.id)
        let destination = OCDictation.Destination(
            text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
            save: { thread.saveDraft() }, send: nil,
            place: .init(profile: fixture.profile, sessionID: thread.id))
        thread.dictation.start(scope: scope, to: destination,
                               resolve: { OCModelReference(providerID: "fixture", modelID: "speech") },
                               transcribe: { _, _ in throw OCTranscriptionError.modelUnavailable })
        await thread.dictation.control.operation?.value
        try #require(thread.dictation.control.phase == .recording)
        thread.dictation.leave()
        recorder.completion?(.success(.init(pcm: OCDictationTestAudio.speech())))
        await thread.dictation.settled()
        #expect(thread.dictation.control.canRetry)
        let kept = try #require(recorder.kept)
        #expect(kept.read() != nil)
        #expect(!thread.canSend)
        let unchanged = thread.submitDraft()
        #expect(!unchanged.saved)
        #expect(kept.read() != nil)
        #expect(thread.composer.editing?.correction.messageID == "msg_old")
        thread.cancelEdit()
        #expect(thread.composer.editing?.correction.messageID == "msg_old")
        #expect(thread.error != nil)
        thread.leaveQuote()
        #expect(thread.composer.editing?.correction.messageID == "msg_old")
        let quote = OCReplyTo(messageID: "msg_other", partID: "msg_other-0", mine: false, text: "Which?", date: nil)
        thread.reply(to: quote)
        #expect(thread.composer.editing?.correction.messageID == "msg_old")
        #expect(thread.composer.replyTo == nil && kept.read() != nil)
        thread.dictation.discardRecording()
        thread.cancelEdit()
        #expect(thread.composer.editing == nil)
        #expect(kept.read() == nil)
    }

    @Test(arguments: ["edit", "visitor review", "import"]) @MainActor
    func recoveredAudioWaitsForTheDraftItActuallyBelongsTo(_ occupant: String) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.sessions = [fixture.session]
        workspace.select(fixture.session)
        let thread = try #require(workspace.thread)
        switch occupant {
        case "edit":
            thread.edit(try OCMessage(raw: rawMessage("msg_old", "Paint it red.")))
        case "visitor review":
            let review = OCVisitorFeedbackBatch(artifactID: "fixture", artifactTitle: "Fixture", quotes: [])
            try thread.writeVisitorFeedback(review)
        default:
            thread.beginAttachment()
        }
        let before = thread.composer
        let place = OCKeptRecording.Place(profile: fixture.profile, sessionID: thread.id)
        let recording = try #require(OCKeptRecording.create(for: place, in: folder))
        let writer = try #require(recording.writer())
        writer.append(OCDictationTestAudio.speech())
        writer.close()
        recording.letGo()
        await workspace.recoverDictations(in: folder)
        #expect(OCKeptRecording.waiting(profile: fixture.profile, in: folder).map(\.id) == [recording.id])
        #expect(thread.composer == before && !thread.dictation.busy && !thread.dictation.control.canRetry)
        if occupant == "import" { thread.finishAttachment() }
    }

    @Test(arguments: [false, true]) @MainActor
    func audioLeftAfterAnAtomicDraftWriteDoesNotReplaySavedWords(_ outgoing: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture); OCKeptRecording.removeAll(profile: fixture.profile) }
        let place = OCKeptRecording.Place(profile: fixture.profile, sessionID: fixture.session.id)
        let recording = try #require(OCKeptRecording.create(for: place))
        let pcm = OCDictationTestAudio.speech()
        let writer = try #require(recording.writer())
        writer.append(pcm)
        writer.close()
        recording.letGo()
        // Only the draft/outbox write made it to disk before the interruption.
        let item = OCOutgoing(id: "msg_fixture", text: "Saved words", files: [])
        fixture.thread.composer.text = outgoing ? "" : "Saved words"
        fixture.thread.composer.pending = outgoing ? item : nil
        fixture.thread.composer.recordingCheckpoints = [
            .init(recording: recording.id, shown: outgoing ? 0 : pcm.count, replay: nil, finished: outgoing),
        ]
        try #require(fixture.thread.saveDraft())
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.sessions = [fixture.session]
        workspace.select(fixture.session)
        let reopened = try #require(workspace.thread)
        await workspace.recoverDictations()
        #expect(recording.read() == nil)
        #expect(reopened.pendingDelivery == (outgoing ? item : nil))
        #expect(reopened.composer.text == (outgoing ? "" : "Saved words"))
        #expect(!reopened.dictation.busy)
    }

    @Test @MainActor func deliveryRetryOffersEditAndStopWhileReconnecting() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "Wait for me"
        let submitted = thread.submitDraft()
        #expect(submitted.saved)
        await submitted.delivery?.value
        let pending = try #require(thread.composer.pending)
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")
        #expect(!pending.postMayHaveStarted)
        #expect(thread.canStopTrying && thread.canEditUnsent)
        OCThreadProtocol.wire.withLock { $0.failAll = false }
        await thread.stopTrying()
        #expect(thread.composer.pending?.stopped == true && thread.deliveryError == "Stopped trying.")
        #expect(thread.canRestoreUnsent && thread.canEditUnsent)
    }

    @Test @MainActor func deliveryRetryExplainsItselfAndOffersControlsAfterAShortGrace() async throws {
        let fixture = try makeFixture(deliveryGrace: .milliseconds(300), retryDelays: [30])
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "Wait for me"
        let submitted = thread.submitDraft()
        #expect(submitted.saved)
        await submitted.delivery?.value
        let pending = try #require(thread.composer.pending)
        #expect(thread.deliveryRetrying && !thread.deliveryRetryIsSlow)
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")
        #expect(!pending.postMayHaveStarted)
        #expect(thread.canStopTrying && thread.canEditUnsent)
        try await Task.sleep(for: .milliseconds(30))
        #expect(!thread.deliveryRetryIsSlow)
        try await waitForDeliveryFixture { thread.deliveryRetryIsSlow }
        #expect(thread.deliveryRetrying)
        OCThreadProtocol.wire.withLock { $0.failAll = false }
        await thread.stopTrying()
        #expect(!thread.deliveryRetrying && !thread.deliveryRetryIsSlow)
        #expect(thread.composer.pending?.stopped == true && thread.deliveryError == "Stopped trying.")
        #expect(thread.canRestoreUnsent && thread.canEditUnsent)
    }

    @Test(arguments: [false, true]) @MainActor
    func blockedEditDoesNotChangeWhoOwnsTheWaitingMessage(_ stop: Bool) async throws {
        let fixture = try makeFixture(deliveryGrace: .zero, retryDelays: [30])
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "Waiting"
        await thread.submit()
        let pending = try #require(thread.pendingDelivery)
        let reconnecting = thread.deliveryError
        try await waitForDeliveryFixture { thread.deliveryRetryIsSlow }
        thread.composer.text = "Next draft"
        thread.restoreUnsent(messageID: pending.id)
        #expect(thread.composer.text == "Next draft" && thread.pendingDelivery == pending)
        #expect(thread.deliveryError == reconnecting && thread.canStopTrying)
        if stop { await thread.stopTrying() }
        OCThreadProtocol.wire.withLock { $0.failAll = false }
        await thread.synchronize()
        if stop {
            #expect(thread.pendingDelivery?.stopped == true)
            #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
        } else {
            try await waitForDeliveryFixture { thread.pendingDelivery == nil && !thread.sending }
            #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
        }
        #expect(thread.composer.text == "Next draft")
    }

    @Test @MainActor func anImportKeepsTheEmptyComposerFromTakingAnUnsentMessage() async throws {
        let fixture = try makeFixture(retryDelays: [30])
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "Waiting"
        await thread.submit()
        let pending = try #require(thread.pendingDelivery)
        thread.beginAttachment()
        thread.restoreUnsent(messageID: pending.id)
        #expect(thread.composer.text.isEmpty && thread.pendingDelivery == pending)
        thread.finishAttachment()
        thread.restoreUnsent(messageID: pending.id)
        #expect(thread.composer.text == "Waiting" && thread.pendingDelivery == nil)
    }

    @Test @MainActor func aShortDropoutStaysQuietAndSendsOnceWhenTheConnectionReturns() async throws {
        let fixture = try makeFixture(deliveryGrace: .seconds(2), retryDelays: [30])
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "After a short dropout"
        let submitted = thread.submitDraft()
        #expect(submitted.saved)
        await submitted.delivery?.value
        #expect(thread.deliveryRetrying && !thread.deliveryRetryIsSlow)
        OCThreadProtocol.wire.withLock { $0.failAll = false }
        await thread.synchronize()
        try await waitForDeliveryFixture { thread.composer.pending == nil && !thread.sending }
        #expect(!thread.deliveryRetrying && !thread.deliveryRetryIsSlow && thread.deliveryError == nil)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.count } == 1)
    }

    @Test(arguments: [false, true]) @MainActor
    func archivingPausesAWaitingSendWithoutHidingItsStatusOrStop(_ stop: Bool) async throws {
        let fixture = try makeFixture(deliveryGrace: .zero, retryDelays: [30])
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "Waiting before archive"
        await thread.submit()
        let pending = try #require(thread.pendingDelivery)
        try await waitForDeliveryFixture { thread.deliveryRetryIsSlow }
        var archived = fixture.session.raw
        archived["time"]["archived"] = 1
        thread.session = try OCSession(raw: archived)
        try #require(thread.session.archivedAt != nil)
        #expect(!thread.awaitingReceipt && thread.canStopTrying)
        #expect(!thread.canRestoreUnsent)
        #expect(thread.deliveryStatusReason == "This conversation is archived. Restore it to send this message.")
        #expect(!thread.showsDeliveryRetry && thread.pendingDelivery?.copyableText == pending.text)

        OCThreadProtocol.wire.withLock { $0.failAll = false }
        await thread.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
        if stop { await thread.stopTrying() }
        thread.session = fixture.session
        await thread.synchronize()
        if stop {
            #expect(thread.pendingDelivery?.stopped == true)
            #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
        } else {
            try await waitForDeliveryFixture { thread.pendingDelivery == nil && !thread.sending }
            #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
        }
    }

    @Test(arguments: ["message", "command", "hold"]) @MainActor
    func anArchivedChatDoesNotSendTheNextItemWhenAnEarlierReceiptArrives(_ kind: String) async throws {
        let fixture = try makeFixture(enableHold: kind == "hold")
        defer { OCThreadProtocol.releaseReceipt(); cleanup(fixture) }
        let thread = fixture.thread
        if kind == "hold" {
            startReply()
            await thread.synchronize()
        }
        OCThreadProtocol.wire.withLock { $0.gateNextReceipt = true }
        thread.composer.text = "Already on its way"
        let first = thread.submitDraft()
        try #require(first.saved)
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        let head = try #require(thread.pendingDelivery)
        thread.composer.text = kind == "command" ? "/compact" : "Wait while archived"
        try #require(thread.submitDraft(delivery: kind == "hold" ? .queue : .steer).saved)
        let follower = try #require(thread.waitingDeliveries.first)
        var archived = fixture.session.raw
        archived["time"]["archived"] = 1
        thread.session = try OCSession(raw: archived)

        OCThreadProtocol.releaseReceipt()
        await first.delivery?.value
        #expect(thread.pendingDelivery?.id == follower.id && !thread.sending)
        #expect(thread.canStopTrying == (kind == "message"))
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [head.id])

        thread.session = fixture.session
        await thread.synchronize()
        if kind == "message" {
            try await waitForDeliveryFixture { thread.pendingDelivery == nil && !thread.sending }
            #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [head.id, follower.id])
        } else {
            #expect(!thread.awaitingReceipt && thread.canEditUnsent)
            #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [head.id])
            #expect(OCThreadProtocol.wire.withLock { $0.commandCalls } == 0)
            thread.restoreUnsent(messageID: follower.id)
            #expect(thread.pendingDelivery == nil && thread.composer.text == follower.text)
        }
    }

    @Test @MainActor func aMessageGivenUpWhileOfflineGoesOutInOrderWhenTheConnectionReturns() async throws {
        let fixture = try makeFixture()
        defer { OCThreadProtocol.releaseReceipt(); cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "First while offline"
        let first = thread.submitDraft()
        #expect(first.saved)
        await first.delivery?.value
        thread.composer.text = "Second after it"
        let second = thread.submitDraft()
        #expect(second.saved)
        #expect(thread.composer.pending?.text == "First while offline")
        #expect(thread.composer.queued?.map(\.text) == ["Second after it"])
        // The retry loop has given up, as it does after about a minute offline.
        thread.deliveryError = "Still offline. Your message is saved on this device."
        OCThreadProtocol.wire.withLock { $0.failAll = false; $0.gateNextReceipt = true }
        await thread.synchronize()
        try await waitForDeliveryFixture { OCThreadProtocol.receiptGate.withLock { $0 != nil } }
        #expect(thread.deliveryRetrying && thread.deliveryRetryIsSlow && thread.canStopTrying)
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")
        OCThreadProtocol.releaseReceipt()
        try await waitForDeliveryFixture { thread.composer.pending == nil && thread.composer.queued == nil && !thread.sending }
        let texts = OCThreadProtocol.wire.withLock { $0.promptBodies.compactMap { $0["text"].string } }
        #expect(texts == ["First while offline", "Second after it"])
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.count } == 2)
        #expect(thread.deliveryError == nil)
    }

    @Test @MainActor func aMessageStoppedWhileOfflineStaysStoppedWhenTheConnectionReturns() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "Stopped on purpose"
        let submitted = thread.submitDraft()
        #expect(submitted.saved)
        await submitted.delivery?.value
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")
        await thread.stopTrying()
        #expect(thread.composer.pending?.stopped == true && thread.deliveryError == "Stopped trying.")
        OCThreadProtocol.wire.withLock { $0.failAll = false }
        await thread.synchronize()
        try await Task.sleep(for: .milliseconds(80))
        #expect(thread.composer.pending?.stopped == true)
        #expect(thread.deliveryError == "Stopped trying.")
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
    }

    @Test @MainActor func reconnectFindsTheOnlyWaitingMessageInAClosedChat() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.select(fixture.session)
        let first = try #require(workspace.thread)
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        first.composer.text = "Send from the other chat"
        await first.submit()
        let pending = try #require(first.pendingDelivery)
        first.deliveryError = "Still offline. Your message is saved on this device."
        let second = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/project"]])
        workspace.select(second)
        try #require(workspace.thread !== first)
        workspace.markDisconnected()
        OCThreadProtocol.wire.withLock { $0.failAll = false }
        workspace.acceptEvent(["type": "server.connected"])
        try await waitForDeliveryFixture { first.pendingDelivery == nil && !first.sending }
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
    }

    @Test(arguments: [false, true], [false, true]) @MainActor
    func aColdLaunchResumesTheSavedOutboxWithoutOpeningItsChat(_ alreadyAdmitted: Bool, _ child: Bool) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let first = OCOutgoing(id: "msg_cold_head", text: "Oldest waiting message", files: [], postStarted: true)
        let second = OCOutgoing(id: "msg_cold_follower", text: "Next waiting message", files: [])
        try OCDraftFile(pending: first, queued: [second]).store(at: fixture.draftPath)
        let selected = try OCSession(raw: ["id": "ses_selected", "title": "Already open",
                                           "location": ["directory": "/fixture/project"]])
        var other = fixture.session.raw
        if child { other["parentID"] = .string(selected.id) }
        let rootRows = child ? [selected.raw] : [selected.raw, other]
        let allRows = [selected.raw, other]
        let receipt = rawMessage(first.id, first.sentText)
        OCThreadProtocol.wire.withLock {
            $0.rootRows = rootRows
            $0.children = allRows
            if alreadyAdmitted { $0.messages = [receipt] }
        }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile,
                                    snapshot: .init(home: nil, sessions: try rootRows.map(OCSession.init(raw:)),
                                                    conversationID: selected.id, messages: [], children: []))
        defer { workspace.deactivate() }
        #expect(workspace.openThread(fixture.session.id) == nil)
        await workspace.synchronize()
        let expected = alreadyAdmitted ? [second.id] : [first.id, second.id]
        try await waitForDeliveryFixture {
            OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == expected
                && !FileManager.default.fileExists(atPath: fixture.draftPath.path)
        }
        #expect(workspace.activeID == selected.id)
        #expect(workspace.openThread(fixture.session.id) == nil)
    }

    @Test func coldOutboxDiscoveryDoesNotPickUpManualOrUnsubmittedWork() async throws {
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let waiting = OCOutgoing(id: "msg_waiting", text: "Waiting", files: [])
        let drafts = [
            OCDraftFile(pending: waiting),
            OCDraftFile(pending: .init(id: "msg_stopped", text: "Stopped", files: [], stopped: true)),
            OCDraftFile(pending: .init(id: "msg_refused", text: "Refused", files: [], retryBlocked: true)),
            OCDraftFile(pending: .init(id: "msg_held", text: "Held", files: [], delivery: .queue)),
            OCDraftFile(pending: .init(id: "msg_command", text: "/compact", files: [])),
            OCDraftFile(text: "Not submitted", queued: [waiting]),
        ]
        for (offset, draft) in drafts.enumerated() {
            let name = String(repeating: String(offset), count: 64) + ".json"
            try draft.store(at: folder.appending(component: name))
        }
        let result = await OCDraftFile.savedOutboxFiles(in: folder)
        #expect(result.complete && result.files == [String(repeating: "0", count: 64) + ".json"])
    }

    @Test func coldOutboxOnlyDiscoversRecentlySubmittedMessages() async throws {
        let folder = URL.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (index, hours) in [nil, 23, 25, -1].enumerated() {
            let filename = String(repeating: String(index), count: 64) + ".json"
            try savedDelivery(hoursOld: hours).write(to: folder.appending(component: filename))
        }
        let result = await OCDraftFile.savedOutboxFiles(in: folder)
        #expect(result.complete)
        #expect(result.files == [String(repeating: "1", count: 64) + ".json"])
    }

    @Test(arguments: [false, true], [nil, 23, 25, -1] as [Int?]) @MainActor
    func onlyRecentMessagesResumeInAnOpenOrRestoredChat(_ archived: Bool, _ hours: Int?) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        try FileManager.default.createDirectory(at: fixture.draftPath.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try savedDelivery(hoursOld: hours).write(to: fixture.draftPath)
        var raw = fixture.session.raw
        if archived { raw["time"]["archived"] = 1 }
        let thread = OCThread(client: fixture.client, session: try OCSession(raw: raw), profile: fixture.profile)
        defer { thread.deactivate() }
        let pending = try #require(thread.pendingDelivery)
        if archived {
            // Read while archived as well as after restoring it.
            await thread.synchronize()
            #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
            thread.session = fixture.session
        }
        await thread.synchronize()
        if hours == 23 {
            try await waitForDeliveryFixture { thread.pendingDelivery == nil && !thread.sending }
        } else {
            #expect(!thread.sending && !thread.awaitingReceipt && !thread.waitsForConnection)
            #expect(thread.requiresManualSend && thread.deliveryStatusReason != nil)
            #expect(thread.pendingDelivery == pending && thread.canEditUnsent)
            #expect(try JSONDecoder().decode(OCDraftFile.self, from: Data(contentsOf: fixture.draftPath)).pending == pending)
            #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
            await thread.retry(messageID: pending.id)
        }
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
    }

    @Test @MainActor func aRecentHeadReceiptDoesNotSendAnExpiredFollower() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let head = OCOutgoing(id: "msg_recent_head", text: "Head already received", files: [], postStarted: true)
        let saved = try JSONDecoder().decode(OCDraftFile.self, from: savedDelivery(hoursOld: 25))
        let follower = try #require(saved.pending)
        try OCDraftFile(pending: head, queued: [follower]).store(at: fixture.draftPath)
        OCThreadProtocol.wire.withLock { $0.messages = [rawMessage(head.id, head.sentText)] }
        let thread = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { thread.deactivate() }
        await thread.synchronize()
        #expect(thread.pendingDelivery == follower && !thread.sending && thread.requiresManualSend)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
        thread.restoreUnsent(messageID: follower.id)
        #expect(thread.pendingDelivery == nil && thread.composer.text == follower.text)
    }

    private func savedDelivery(hoursOld: Int?) throws -> Data {
        let item = OCOutgoing(id: "msg_saved_delivery", text: "Keep these words", files: [])
        let encoded = try JSONEncoder().encode(OCDraftFile(pending: item))
        var file = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var head = try #require(file["pending"] as? [String: Any])
        head["submittedAt"] = hoursOld.map { Date().addingTimeInterval(-Double($0) * 3600).timeIntervalSinceReferenceDate }
        file["pending"] = head
        return try JSONSerialization.data(withJSONObject: file)
    }

    @Test @MainActor func anEarlierHealthyReadCannotSpendTheWakeForALaterWaitingMessage() async throws {
        let fixture = try makeFixture(retryDelays: [30])
        defer { cleanup(fixture) }
        let thread = fixture.thread
        await thread.synchronize()
        try #require(thread.connected)

        OCThreadProtocol.wire.withLock { $0.failBeforeAcceptance = true }
        thread.composer.text = "Send even though the read connection stayed open"
        await thread.submit()
        let pending = try #require(thread.pendingDelivery)
        try #require(thread.deliveryError == "Reconnecting to confirm delivery…")

        // The reads stayed live; the failed POST did not advance the read epoch.
        await thread.synchronize()
        try await waitForDeliveryFixture { thread.pendingDelivery == nil && !thread.sending }
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id, pending.id])
        #expect(thread.rows.filter { $0.id == pending.id }.count == 1)
    }

    @Test @MainActor func interruptingAReceiptCheckCannotConsumeTheReconnect() async throws {
        let fixture = try makeFixture(retryDelays: [30])
        defer { OCThreadProtocol.releaseMessageLookup(); cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        thread.composer.text = "Send after reopening"
        await thread.submit()
        let pending = try #require(thread.pendingDelivery)
        thread.deliveryError = "Still offline. Your message is saved on this device."
        OCThreadProtocol.wire.withLock { $0.failAll = false; $0.holdNextMessageLookup = true }
        let reading = Task { await thread.synchronize() }
        try await waitForDeliveryFixture { OCThreadProtocol.messageLookupGate.withLock { $0 != nil } }
        thread.cancelSnapshot()
        OCThreadProtocol.releaseMessageLookup()
        await reading.value
        #expect(thread.pendingDelivery == pending && !thread.sending)
        await thread.synchronize()
        try await waitForDeliveryFixture { thread.pendingDelivery == nil && !thread.sending }
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
    }

    @MainActor private func makeFixture(enableHold: Bool = false, deliveryGrace: Duration = .seconds(5),
                                       retryDelays: [Double] = [1, 2, 4, 8, 15, 30]) throws -> Fixture {
        OCThreadProtocol.wire.withLock { $0 = .init() }
        let baseURL = try #require(URL(string: "https://fixture.invalid"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCThreadProtocol.self]
        let api = try OCAPI(baseURL: baseURL, token: "fixture-token", transport: URLSession(configuration: configuration))
        let client = OCSessionClient(api: api)
        let session = try OCSession(raw: ["id": .string(OCThreadProtocol.sessionID), "title": "Fixture",
                                          "location": ["directory": "/fixture/project"]])
        let profile = "fixture-\(UUID().uuidString)"
        let draftPath = OCDraftFile.path(profile: profile, id: session.id)
        return (OCThread(client: client, session: session, profile: profile, enableHoldForFixture: enableHold,
                         deliveryGrace: deliveryGrace, retryDelays: retryDelays),
                client, session, profile, draftPath)
    }

    @Test @MainActor func anOrdinaryMessageWithALostReceiptIsNotEditableAfterTheRetryLoopStops() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }
        thread.composer.text = "Only send this once"
        await thread.submit()
        let pending = try #require(thread.composer.pending)
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")
        // The retry loop has given up and says the device is still offline.
        thread.deliveryError = "Still offline. Your message is saved on this device."
        #expect(thread.canRestoreUnsent)
        #expect(!thread.canEditUnsent)
        thread.restoreUnsent()
        #expect(thread.composer.pending?.id == pending.id && thread.composer.text.isEmpty)
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == [pending.id])
    }

    @Test @MainActor func aModelMismatchAfterAnUncertainPostStopsRetryingWithoutMakingItEditable() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let chosen = OCModelReference(providerID: "fixture", modelID: "chosen")
        let other = OCModelReference(providerID: "fixture", modelID: "other")
        thread.composer.pending = OCOutgoing(id: "msg_model_retry", text: "Check this", files: [],
                                             requiredModel: chosen.native)
        try #require(thread.saveDraft())
        OCThreadProtocol.wire.withLock { $0.selectedModel = chosen.native; $0.failBeforeAcceptance = true }
        await thread.retry()
        let pending = try #require(thread.composer.pending)
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")

        OCThreadProtocol.wire.withLock { $0.selectedModel = other.native }
        try await waitForDeliveryFixture { thread.deliveryError != "Reconnecting to confirm delivery…" && !thread.sending }
        #expect(thread.deliveryError == "Couldn’t confirm the selected model or effort. Your message wasn’t sent.")
        #expect(thread.composer.pending?.id == pending.id)
        #expect(thread.canRestoreUnsent && !thread.canEditUnsent)
        let reopened = OCThread(client: fixture.client, session: fixture.session, profile: fixture.profile)
        defer { reopened.deactivate() }
        #expect(!reopened.waitsForConnection)
        #expect(reopened.canRestoreUnsent && !reopened.canEditUnsent)
    }

    @Test @MainActor func aModelReadRefusalOnRetryKeepsTheEarlierPostMarker() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let chosen = OCModelReference(providerID: "fixture", modelID: "chosen")
        thread.composer.pending = OCOutgoing(id: "msg_model_401", text: "Check this", files: [],
                                             requiredModel: chosen.native)
        try #require(thread.saveDraft())
        OCThreadProtocol.wire.withLock { $0.selectedModel = chosen.native; $0.failBeforeAcceptance = true }
        await thread.retry()
        let pending = try #require(thread.composer.pending)
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")

        OCThreadProtocol.wire.withLock { $0.rejectModelReadOnce = 401 }
        try await waitForDeliveryFixture { thread.deliveryError != "Reconnecting to confirm delivery…" && !thread.sending }
        #expect(thread.deliveryError != nil && thread.deliveryError != "Reconnecting to confirm delivery…")
        #expect(thread.composer.pending?.id == pending.id)
        #expect(thread.canRestoreUnsent && !thread.canEditUnsent)
    }

    @Test func nonPromptErrorsAndAmbiguousTransportFailuresDoNotSettleADelivery() {
        for code in [URLError.Code.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed,
                     .cannotConnectToHost, .dataNotAllowed, .internationalRoamingOff, .callIsActive] {
            #expect(URLError(code).provesRequestWasNotSent)
        }
        for code in [URLError.Code.timedOut, .networkConnectionLost, .cancelled, .badServerResponse] {
            #expect(!URLError(code).provesRequestWasNotSent)
        }
        #expect(!OCError("Refused.", status: 401).provesRequestWasNotSent)
        #expect(!OCError("Refused.", status: 401).promptRefusal)
        #expect(!OCError("Refused.", status: 409).promptRefusal)
        #expect(OCError("Refused.", status: 409, promptRequestFailed: true).promptRefusal)
        #expect(!OCError("Refused.", status: 408, promptRequestFailed: true).promptRefusal)
        #expect(!OCError("Refused.", status: 429, promptRequestFailed: true).promptRefusal)
        #expect(OCError("Refused.", status: 400, promptRejected: true).promptRefusal)
    }

    @Test @MainActor func anOfflineSendThatNeverConnectedIsEditableAgain() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.promptTransportFailure = .notConnectedToInternet }
        thread.composer.text = "Try this while offline"
        await thread.submit()
        let pending = try #require(thread.composer.pending)
        #expect(!pending.postMayHaveStarted)
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")
        // Once the retry loop stops, the words can still be edited because nothing was sent.
        thread.deliveryError = "Still offline. Your message is saved on this device."
        #expect(thread.canRestoreUnsent && thread.canEditUnsent)
        thread.restoreUnsent()
        #expect(thread.composer.text == "Try this while offline" && thread.composer.pending == nil)
    }

    @Test @MainActor func anOfflineHoldThatNeverConnectedGoesBackToTheDraft() async throws {
        let fixture = try makeFixture(enableHold: true)
        defer { cleanup(fixture) }
        let thread = fixture.thread
        startReply()
        await thread.synchronize()
        OCThreadProtocol.wire.withLock { $0.promptTransportFailure = .cannotConnectToHost }
        thread.composer.text = "Hold this while offline"
        await thread.submit(delivery: .queue)
        #expect(thread.composer.unconfirmedHolds == nil)
        #expect(thread.composer.pending?.holdRejected == true)
        #expect(thread.composer.pending?.postMayHaveStarted != true)
        #expect(thread.deliveryError != nil)
        #expect(thread.canRestoreUnsent && thread.canEditUnsent)
        thread.restoreUnsent()
        #expect(thread.composer.text == "Hold this while offline" && thread.composer.pending == nil)
    }

    @Test @MainActor func anOfflineRetryKeepsAnEarlierUncertainAttempt() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }
        thread.composer.text = "Maybe already delivered"
        await thread.submit()
        let pending = try #require(thread.composer.pending)
        #expect(pending.postMayHaveStarted)
        OCThreadProtocol.wire.withLock { $0.failAll = true }
        await thread.retry()
        #expect(thread.composer.pending?.id == pending.id)
        #expect(thread.composer.pending?.postMayHaveStarted == true)
        thread.deliveryError = "Still offline. Your message is saved on this device."
        #expect(thread.canRestoreUnsent && !thread.canEditUnsent)
    }

    @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost])
    @MainActor func aTimeoutOrLostConnectionWithoutAReceiptStaysUncertain(code: URLError.Code) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.promptTransportFailure = code }
        thread.composer.text = "Uncertain send"
        await thread.submit()
        let pending = try #require(thread.composer.pending)
        #expect(pending.postMayHaveStarted)
        #expect(thread.deliveryError == "Reconnecting to confirm delivery…")
        thread.deliveryError = "Still offline. Your message is saved on this device."
        #expect(thread.canRestoreUnsent && !thread.canEditUnsent)
    }

    @Test(arguments: [400, 401, 409])
    @MainActor func aRefusalWhileRetryingAnUncertainMessageKeepsItsIdentity(status: Int) async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        thread.composer.pending = OCOutgoing(id: "msg_retry_refusal", text: "Already may be there", files: [],
                                             postStarted: true)
        try #require(thread.saveDraft())
        OCThreadProtocol.wire.withLock { $0.rejectPromptOnce = status }
        await thread.retry()
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs } == ["msg_retry_refusal"])
        #expect(thread.composer.pending?.id == "msg_retry_refusal")
        #expect(thread.composer.pending?.postMayHaveStarted == true)
        #expect(thread.deliveryError != nil && thread.deliveryError != "Reconnecting to confirm delivery…")
        thread.deliveryError = "Still offline. Your message is saved on this device."
        #expect(thread.canRestoreUnsent && !thread.canEditUnsent)
    }

    @Test @MainActor func aSecondEditWaitsForTheEarlierUnsentEdit() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        let original: OCValue = ["id": "msg_old", "type": "user", "text": "Paint it red.",
                                 "metadata": [OCSessionClient.ownerKey: true]]
        OCThreadProtocol.wire.withLock { $0.messages = [original] }
        await thread.synchronize()
        let message = try #require(thread.rows.first)
        thread.edit(message)
        thread.composer.text = "Paint it blue."
        OCThreadProtocol.wire.withLock { $0.rejectPromptOnce = 400 }
        await thread.submit()
        let pending = try #require(thread.composer.pending)
        #expect(pending.correction?.messageID == "msg_old" && thread.canEditUnsent)

        thread.edit(message)
        #expect(thread.error != nil)
        #expect(thread.composer.editing?.correction.messageID != pending.id)
        #expect(thread.composer.pending?.id == pending.id)
    }

    @Test @MainActor func restoringAFailedMessageDoesNotAttachAnUnrelatedQuote() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let thread = fixture.thread
        OCThreadProtocol.wire.withLock { $0.rejectPromptOnce = 400 }
        thread.composer.text = "Rejected words"
        await thread.submit()
        let pending = try #require(thread.composer.pending)
        let quote = OCReplyTo(messageID: "msg_question", partID: "msg_question-0", mine: false,
                              text: "Which?", date: nil)
        thread.composer.replyTo = quote
        try #require(thread.saveDraft())

        thread.restoreUnsent()
        #expect(thread.composer.pending?.id == pending.id)
        #expect(thread.composer.replyTo == quote)
        #expect(thread.composer.text.isEmpty && thread.deliveryError != nil)

        thread.composer.replyTo = nil
        try #require(thread.saveDraft())
        thread.restoreUnsent()
        #expect(thread.composer.pending == nil && thread.composer.text == "Rejected words")
        #expect(thread.composer.replyTo == nil)
    }

    @Test @MainActor func aWorkerAnswerChangeGoesToTheWorkerFromItsParentCard() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        let parent = try OCSession(raw: ["id": "ses_parent", "location": ["directory": "/fixture/parent"],
                                         "metadata": OCSidebarPresentation().metadata()])
        var workerRaw = fixture.session.raw
        workerRaw["parentID"] = .string(parent.id)
        let worker = try OCSession(raw: workerRaw)
        workspace.isOnline = true
        workspace.sessions = [parent]
        workspace.taskDirectory = OCTaskDirectory(sessions: [parent, worker], active: [])
        let line = try decisionLine(sessionID: worker.id, place: parent.id)

        let change = OCDecisionChange(question: line.id, field: "q0", value: "Red")
        // The fixture accepts prompts only at the worker's session endpoint.
        try await workspace.sendDecisionChange(change, text: "Use red.", line: line, from: parent)
        let body = try #require(OCThreadProtocol.wire.withLock { $0.promptBodies.first })
        #expect(body["metadata"]["unbound.decisionChange"] == ["question": "call_fixture", "field": "q0", "value": "Red"])
        #expect(body["metadata"]["unbound.quickAction"] == .null)
        #expect(workspace.decisionAnswer("q0", on: line) == "Red")
        let own = try decisionLine(sessionID: parent.id, place: parent.id)
        #expect(workspace.decisionAnswer("q0", on: own) == nil)
        workerRaw["time"] = ["archived": 1]
        workspace.sessions = [try OCSession(raw: workerRaw)]
        #expect(!workspace.canChangeDecision(line, from: parent))
    }

    @Test @MainActor func retryingAnAnswerAfterLosingTheReceiptKeepsOnePrompt() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.isOnline = true
        var raw = fixture.session.raw
        raw["metadata"] = OCSidebarPresentation().metadata()
        workspace.sessions = [try OCSession(raw: raw)]
        let original = try decisionLine(sessionID: fixture.session.id, place: fixture.session.id)
        let change = OCDecisionChange(question: original.id, field: "q0", value: "Red")
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }

        await #expect(throws: URLError.self) {
            try await workspace.sendDecisionChange(change, text: "My answer is red.", line: original, from: fixture.session)
        }
        // History caught up, and the sidebar now shows archived conversations.
        let admitted = try #require(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.first })
        var line = original
        line.changes["q0"] = .init(messageID: admitted, value: "Red")
        workspace.sessions = []
        try await workspace.sendDecisionChange(change, text: "I’m changing my answer to red.", line: line, from: fixture.session)
        let attempts = OCThreadProtocol.wire.withLock { $0 }
        #expect(attempts.sentPromptIDs == [admitted, admitted])
        #expect(attempts.messages.count == 1)
        #expect(attempts.promptBodies.first == attempts.promptBodies.last)

        let next = OCDecisionChange(question: line.id, field: "q0", value: "Green")
        try await workspace.sendDecisionChange(next, text: "Use green.", line: line, from: fixture.session)
        #expect(OCThreadProtocol.wire.withLock { $0.messages.count } == 2)
        #expect(workspace.decisionAnswer("q0", on: line) == "Green")
        line.changes["q0"] = .init(messageID: "msg_other_device", value: "Blue")
        #expect(workspace.decisionAnswer("q0", on: line) == "Blue")
    }

    @Test @MainActor func returningToAnEarlierAnswerAfterAnotherEditIsANewPrompt() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.isOnline = true
        let line = try decisionLine(sessionID: fixture.session.id, place: fixture.session.id)
        let red = OCDecisionChange(question: line.id, field: "q0", value: "Red")
        let green = OCDecisionChange(question: line.id, field: "q0", value: "Green")
        OCThreadProtocol.wire.withLock { $0.failPromptResponses = 1 }
        await #expect(throws: URLError.self) {
            try await workspace.sendDecisionChange(red, text: "Red", line: line, from: fixture.session)
        }
        try await workspace.sendDecisionChange(green, text: "Green", line: line, from: fixture.session)
        try await workspace.sendDecisionChange(red, text: "Red", line: line, from: fixture.session)
        let messages = OCThreadProtocol.wire.withLock { $0.messages }
        #expect(messages.map { $0["text"].string } == ["Red", "Green", "Red"])
    }

    @Test @MainActor func anArchivedChatOutsideTheSidebarCannotSendAnAnswerChange() async throws {
        let fixture = try makeFixture()
        defer { cleanup(fixture) }
        let workspace = OCWorkspace(api: fixture.client.api, profile: fixture.profile)
        defer { workspace.deactivate() }
        workspace.isOnline = true
        var raw = fixture.session.raw
        raw["time"] = ["archived": 1]
        let archived = try OCSession(raw: raw)
        let line = try decisionLine(sessionID: archived.id, place: archived.id)
        #expect(workspace.canChangeDecision(line, from: fixture.session))
        #expect(!workspace.canChangeDecision(line, from: archived))
        await #expect(throws: OCError.self) {
            try await workspace.sendDecisionChange(.init(question: line.id, field: "q0", value: "Red"),
                                                   text: "Use red.", line: line, from: archived)
        }
        workspace.sessions = [archived]
        #expect(!workspace.canChangeDecision(line, from: fixture.session))
        #expect(OCThreadProtocol.wire.withLock { $0.sentPromptIDs.isEmpty })
    }

    private func decisionLine(sessionID: String, place: String) throws -> OCPlacedDecisions {
        let raw: OCValue = ["metadata": ["kind": "question", "tool": ["id": "call_fixture"]]]
        let decisions = try #require(OCSentDecisions(form: OCFormData(raw: raw), answers: [:], raw: raw))
        return OCPlacedDecisions(decisions: decisions, sessionID: sessionID, place: place, after: nil, task: nil)
    }

    @MainActor private func cleanup(_ fixture: Fixture) {
        fixture.thread.deactivate()
        fixture.client.api.transport.retire()
        let writer = OCDraftWriter.scoped(to: fixture.draftPath)
        writer.drain()
        try? FileManager.default.removeItem(at: fixture.draftPath)
        // A save that a test made fail stays listed app-wide, and every later chat warns about it, until one succeeds.
        if writer.checkpointFailed {
            _ = writer.commit(.init())
            try? FileManager.default.removeItem(at: fixture.draftPath)
        }
        try? FileManager.default.removeItem(at: OCParkedTakeBack.path(for: fixture.draftPath))
    }

    private func rawMessage(_ id: String, _ text: String) -> OCValue {
        ["id": .string(id), "type": "user", "text": .string(text)]
    }
}

private final class OCThreadProtocol: URLProtocol {
    struct Wire: Sendable {
        struct ClosedForm: Equatable, Sendable { let id: String, message: String?, sentBefore: Int }
        var permissions: [OCValue] = [], forms: [OCValue] = [], folderForms: [OCValue] = [], closedForms: [ClosedForm] = []
        var failFormClosures = false
        /// Questions that wait in a folder other than the conversation's.
        var elsewhere: [String: [OCValue]] = [:], failFolderReads = 0
        enum CommandFailure: Sendable { case transport, status(Int) }
        var failAll = false, failPromptResponses = 0, commandCalls = 0, historyRequests = 0, historyLimits: [Int] = []
        var failBeforeAcceptance = false, promptTransportFailure: URLError.Code? = nil
        var rejectOlderOnce = false, holdNextHistory = false, holdNextOlder = false
        var timeoutNextHistory = false
        var holdNextFormList = false, failFormLists = false, holdNextMessageLookup = false
        var stallReconnectReadsFor: TimeInterval?
        var eventOpenedAt: ContinuousClock.Instant?
        var historyHeld: AsyncStream<Void>.Continuation?
        var holdNextPrompt = false, stoppedPromptRequests = 0
        var gateNextReceipt = false, gateNextFolderForms = false, holdNextChildren = false
        var rejectPromptOnce: Int?
        var rejectModelReadOnce: Int?
        var commandFailure: CommandFailure?
        var acceptsCompaction = false, compactionReads = 0
        var directMessage: OCValue?
        var rootRows: [OCValue]?
        var transcript: String?
        var sentPromptIDs: [String] = [], activeIDs: [String] = [], nextActivityIDs: [[String]] = []
        var children: [OCValue] = [], messages: [OCValue] = []
        var commandBodies: [OCValue] = [], skillBodies: [OCValue] = [], promptBodies: [OCValue] = []
        var selectedModel: OCValue = .null, modelsAtPrompt: [OCValue] = []
        var gateNextModelRead = false
        var inbox: [OCValue] = [], syntheticBodies: [OCValue] = []
        var rejectSynthetic = 0, dropSyntheticReceipt = false, gateNextSynthetic = false
        /// The model reads what is waiting just before the app takes it back.
        var readsBeforeWithdrawal = false, failsAfterWithdrawal = false
        var dropWithdrawalResponse = false
        var steers: [String] = [], withdrawals: [String] = [], interrupts: [Bool] = []
        var steerResponse = 204, archivedRejection = false
        var holdSteerResponse = false
        var holdInterruptResponse = false, keepActiveAfterInterrupt = false

        mutating func readInbox() {
            messages += inbox.map { ["id": $0["id"], "type": $0["type"], "text": $0["payload"]["text"], "metadata": $0["payload"]["metadata"]] }
            inbox = []
        }
    }

    struct HeldHistory: @unchecked Sendable {
        let source: OCThreadProtocol
        let url: URL
        let body: OCValue

        func release() { source.respond(url, status: 200, payload: body) }
        func drop() { source.fail(.networkConnectionLost) }
    }

    static let sessionID = "ses_fixture"
    static let wire = Mutex(Wire())
    static let historyGate = Mutex<HeldHistory?>(nil)
    static let interruptGate = Mutex<HeldHistory?>(nil)

    static func releaseInterrupt() {
        let held = interruptGate.withLock {
            let result = $0
            $0 = nil
            return result
        }
        held?.release()
    }

    struct HeldSteer: @unchecked Sendable {
        let source: OCThreadProtocol
        let url: URL
        let status: Int

        func release() { source.respond(url, status: status) }
    }
    static let steerGate = Mutex<HeldSteer?>(nil)
    static func releaseSteer() {
        let held = steerGate.withLock {
            let result = $0
            $0 = nil
            return result
        }
        held?.release()
    }

    static let receiptGate = Mutex<HeldHistory?>(nil)
    static let folderFormsGate = Mutex<HeldHistory?>(nil)
    static let formListGate = Mutex<HeldHistory?>(nil)
    static let childrenGate = Mutex<HeldHistory?>(nil)
    static let modelReadGate = Mutex<HeldHistory?>(nil)
    static let messageLookupGate = Mutex<HeldSteer?>(nil)

    static func releaseMessageLookup() {
        let held = messageLookupGate.withLock { gate in defer { gate = nil }; return gate }
        held?.release()
    }

    static func releaseModelRead() {
        let held = modelReadGate.withLock { gate in defer { gate = nil }; return gate }
        held?.release()
    }

    static func releaseReceipt(dropped: Bool = false) {
        let held = receiptGate.withLock { gate in defer { gate = nil }; return gate }
        if dropped { held?.drop() } else { held?.release() }
    }

    static func releaseChildren() {
        let held = childrenGate.withLock { gate in defer { gate = nil }; return gate }
        held?.release()
    }

    static func releaseFolderForms() {
        let held = folderFormsGate.withLock { gate in defer { gate = nil }; return gate }
        held?.release()
    }

    static func releaseFormList() {
        let held = formListGate.withLock { gate in defer { gate = nil }; return gate }
        held?.release()
    }

    static func releaseHistory() {
        let held = historyGate.withLock { gate in
            let held = gate
            gate = nil
            return held
        }
        held?.release()
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        if request.httpMethod == "POST", request.url?.path == "/api/session/\(Self.sessionID)/prompt" {
            Self.wire.withLock { $0.stoppedPromptRequests += 1 }
        }
    }

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod, url.scheme == "https",
              url.host == "fixture.invalid", request.value(forHTTPHeaderField: "Authorization") != nil else {
            fail(.badURL); return
        }
        if Self.wire.withLock({ $0.failAll }) { fail(.notConnectedToInternet); return }
        if let code = Self.wire.withLock({ wire -> URLError.Code? in
            guard request.httpMethod == "POST", request.url?.path == "/api/session/\(Self.sessionID)/prompt" else { return nil }
            defer { wire.promptTransportFailure = nil }
            return wire.promptTransportFailure
        }) {
            fail(code)
            return
        }
        let base = "/api/session/\(Self.sessionID)"
        if method == "GET", [base + "/permission", base + "/message"].contains(url.path),
           let seconds = Self.wire.withLock({ $0.stallReconnectReadsFor }) {
            let stalled = HeldHistory(source: self, url: url, body: .null)
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { stalled.source.fail(.timedOut) }
            return
        }
        switch (method, url.path) {
        case ("GET", "/api/event"):
            Self.wire.withLock { if $0.eventOpenedAt == nil { $0.eventOpenedAt = .now } }
            respond(url, status: 503)
        case ("GET", "/api/location"):
            respond(url, status: 200, payload: ["directory": "/fixture"])
        case ("GET", "/api/session/active"):
            let map = Self.wire.withLock {
                let ids = $0.nextActivityIDs.isEmpty ? $0.activeIDs : $0.nextActivityIDs.removeFirst()
                return Dictionary(uniqueKeysWithValues: ids.map { ($0, OCValue.object([:])) })
            }
            respond(url, status: 200, payload: ["data": .object(map)])
        case ("GET", base):
            if let status = Self.wire.withLock({ wire -> Int? in
                defer { wire.rejectModelReadOnce = nil }
                return wire.rejectModelReadOnce
            }) {
                respond(url, status: status)
                return
            }
            let (model, gate) = Self.wire.withLock { wire in
                defer { wire.gateNextModelRead = false }
                return (wire.selectedModel, wire.gateNextModelRead)
            }
            let payload: OCValue = ["data": ["id": .string(Self.sessionID), "title": "Fixture", "model": model,
                                             "location": ["directory": "/fixture/project"]]]
            if gate { Self.modelReadGate.withLock { $0 = HeldHistory(source: self, url: url, body: payload) } }
            else { respond(url, status: 200, payload: payload) }
        case ("GET", "\(base)/message"):
            let timeout = Self.wire.withLock { wire in
                defer { wire.timeoutNextHistory = false }
                return wire.timeoutNextHistory
            }
            if timeout { fail(.timedOut); return }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = query.first(where: { $0.name == "cursor" })?.value
            let limit = query.first(where: { $0.name == "limit" })?.value.flatMap(Int.init) ?? 60
            let reject = Self.wire.withLock { wire in
                guard cursor != nil, wire.rejectOlderOnce else { return false }
                wire.rejectOlderOnce = false
                return true
            }
            if reject { respond(url, status: 400); return }
            let (rows, next) = Self.wire.withLock { wire -> ([OCValue], String?) in
                wire.historyRequests += 1
                if cursor == nil { wire.historyLimits.append(limit) }
                let end = cursor.map { anchor in wire.messages.firstIndex { $0["id"].string == anchor } ?? 0 } ?? wire.messages.count
                let page = Array(wire.messages[..<end].suffix(limit).reversed())
                return (page, page.last?["id"].string)
            }
            var body: [String: OCValue] = ["data": .array(rows)]
            if let next { body["cursor"] = ["next": .string(next)] }
            let hold = Self.wire.withLock { wire in
                if wire.holdNextOlder, url.query?.contains("cursor=") == true {
                    wire.holdNextOlder = false
                    return true
                }
                let shouldHold = wire.holdNextHistory
                wire.holdNextHistory = false
                return shouldHold
            }
            if hold {
                Self.historyGate.withLock { $0 = HeldHistory(source: self, url: url, body: .object(body)) }
                Self.wire.withLock { $0.historyHeld }?.yield(())
            } else {
                respond(url, status: 200, payload: .object(body))
            }
        case ("GET", "\(base)/message/msg_compact"):
            let reads = Self.wire.withLock { wire in
                wire.compactionReads += 1
                return wire.compactionReads
            }
            if reads == 1 { respond(url, status: 404); return }
            respond(url, status: 200, payload: ["data": ["id": "msg_compact", "type": "compaction",
                                                        "status": reads == 2 ? "running" : "failed",
                                                        "error": ["message": "The model refused the summary."]]])
        case ("GET", let path) where path.hasPrefix("\(base)/message/"):
            let id = String(path.dropFirst("\(base)/message/".count))
            let row = Self.wire.withLock { wire -> OCValue? in
                if let direct = wire.directMessage, direct["id"].string == id { return direct }
                return wire.messages.first { $0["id"].string == id }
            }
            if let row {
                respond(url, status: 200, payload: ["data": row])
            } else {
                let hold = Self.wire.withLock { wire in
                    defer { wire.holdNextMessageLookup = false }
                    return wire.holdNextMessageLookup
                }
                if hold {
                    Self.messageLookupGate.withLock { $0 = HeldSteer(source: self, url: url, status: 404) }
                    return
                }
                respond(url, status: 404, payload: ["_tag": "MessageNotFoundError", "sessionID": .string(Self.sessionID),
                                                   "messageID": .string(id)])
            }
        case ("GET", "\(base)/inbox"):
            respond(url, status: 200, payload: ["data": .array(Self.wire.withLock { $0.inbox })])
        case ("POST", "\(base)/interrupt"):
            let resume = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                $0.name == "resume" && $0.value == "true"
            } ?? false
            let (interrupted, hold) = Self.wire.withLock { wire in
                wire.interrupts.append(resume)
                let wasActive = !wire.activeIDs.isEmpty
                if !wire.keepActiveAfterInterrupt { wire.activeIDs = [] }
                if resume {
                    // Stock resume drains steer, not queue, even with nothing else left to run.
                    let held = wire.inbox.filter { $0["delivery"] == "queue" }
                    wire.inbox.removeAll { $0["delivery"] == "queue" }
                    wire.readInbox()
                    wire.inbox = held
                }
                return (wasActive, wire.holdInterruptResponse)
            }
            let body: OCValue = ["interrupted": .bool(interrupted)]
            if hold {
                Self.interruptGate.withLock { $0 = HeldHistory(source: self, url: url, body: body) }
            } else {
                respond(url, status: 200, payload: body)
            }
        case ("PATCH", let path) where path.hasPrefix("\(base)/inbox/"):
            guard let body = readBody(), body["delivery"] == "steer" else { fail(.cannotDecodeContentData); return }
            let id = String(path.dropFirst("\(base)/inbox/".count))
            let status = Self.wire.withLock { wire in
                wire.steers.append(id)
                guard wire.steerResponse == 204 || wire.steerResponse == 0 else {
                    wire.inbox.removeAll { $0["id"].string == id }
                    return wire.steerResponse
                }
                guard let index = wire.inbox.firstIndex(where: { $0["id"].string == id }) else { return 409 }
                let value = wire.inbox.remove(at: index)
                wire.messages.append(["id": value["id"], "type": "user", "text": value["payload"]["text"]])
                return wire.steerResponse
            }
            if Self.wire.withLock({ $0.holdSteerResponse }) {
                Self.steerGate.withLock { $0 = HeldSteer(source: self, url: url, status: status) }
            } else if status == 0 { fail(.networkConnectionLost) } else { respond(url, status: status) }
        case ("POST", "\(base)/synthetic"):
            guard let body = readBody() else { fail(.cannotDecodeContentData); return }
            let status = Self.wire.withLock { wire -> Int? in
                wire.syntheticBodies.append(body)
                if wire.rejectSynthetic > 0 {
                    wire.rejectSynthetic -= 1
                    return 500
                }
                wire.inbox.append(["id": body["id"], "type": "synthetic", "payload": ["text": body["text"], "metadata": body["metadata"]]])
                if body["resume"] == true { wire.readInbox() }
                if wire.dropSyntheticReceipt {
                    wire.dropSyntheticReceipt = false
                    return nil
                }
                return 200
            }
            guard let status else { fail(.networkConnectionLost); return }
            let gate = Self.wire.withLock { wire in
                defer { wire.gateNextSynthetic = false }
                return wire.gateNextSynthetic
            }
            let receipt: OCValue = ["data": ["id": body["id"]]]
            if gate { Self.receiptGate.withLock { $0 = HeldHistory(source: self, url: url, body: receipt) }; return }
            respond(url, status: status, payload: receipt)
        case ("DELETE", let path) where path.hasPrefix("\(base)/inbox/"):
            let id = String(path.dropFirst("\(base)/inbox/".count))
            let dropResponse = Self.wire.withLock { wire in
                wire.withdrawals.append(id)
                if wire.readsBeforeWithdrawal { wire.readInbox() }
                if wire.failsAfterWithdrawal || wire.dropWithdrawalResponse { wire.failAll = true }
                wire.inbox.removeAll { $0["id"].string == id }
                return wire.dropWithdrawalResponse
            }
            if dropResponse { fail(.networkConnectionLost) } else { respond(url, status: 204) }
        case ("GET", "\(base)/permission"):
            respond(url, status: 200, payload: ["data": .array(Self.wire.withLock { $0.permissions })])
        case ("GET", "/api/form"):
            let folder = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "location[directory]" }?.value
            let found: [OCValue]? = Self.wire.withLock { wire in
                if wire.failFolderReads > 0 { wire.failFolderReads -= 1; return nil }
                return folder == "/fixture/project" ? wire.folderForms : wire.elsewhere[folder ?? ""] ?? []
            }
            let body: OCValue = ["data": .array(found ?? [])]
            let gate = Self.wire.withLock { wire in
                defer { wire.gateNextFolderForms = false }
                return wire.gateNextFolderForms
            }
            if gate { Self.folderFormsGate.withLock { $0 = HeldHistory(source: self, url: url, body: body) }; return }
            respond(url, status: found == nil ? 500 : 200, payload: body)
        case ("GET", "\(base)/form"):
            let (forms, hold, failed) = Self.wire.withLock { wire in
                defer { wire.holdNextFormList = false }
                return (wire.forms, wire.holdNextFormList, wire.failFormLists)
            }
            let body: OCValue = ["data": .array(forms)]
            if hold { Self.formListGate.withLock { $0 = HeldHistory(source: self, url: url, body: body) }; return }
            respond(url, status: failed ? 503 : 200, payload: body)
        case ("DELETE", let path) where path.hasPrefix("\(base)/form/"):
            let id = String(path.dropFirst("\(base)/form/".count))
            if Self.wire.withLock({ $0.failFormClosures }) { fail(.networkConnectionLost); return }
            let message = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "message" }?.value
            let closed = Self.wire.withLock { wire in
                guard let form = wire.forms.firstIndex(where: { $0["id"].string == id }) else { return false }
                wire.forms.remove(at: form)
                wire.closedForms.append(.init(id: id, message: message, sentBefore: wire.sentPromptIDs.count))
                return true
            }
            if closed { respond(url, status: 204) }
            else { respond(url, status: 409, payload: ["_tag": "FormAlreadySettledError"]) }
        case ("GET", "/api/session"):
            let rootList = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains {
                $0.name == "parentID" && $0.value == "null"
            } == true
            let (body, hold) = Self.wire.withLock { wire -> (OCValue, Bool) in
                defer { wire.holdNextChildren = false }
                let rows = rootList ? wire.rootRows ?? wire.children : wire.children
                return (["data": .array(rows)], wire.holdNextChildren)
            }
            if hold { Self.childrenGate.withLock { $0 = HeldHistory(source: self, url: url, body: body) }; return }
            respond(url, status: 200, payload: body)
        case ("GET", "/api/skill"):
            guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ==
                [.init(name: "location[directory]", value: "/fixture/project")] else {
                fail(.badURL); return
            }
            respond(url, status: 200, payload: ["data": [
                ["id": "fixture"], ["id": "release notes"], ["id": "fixture fix"],
            ]])
        case ("GET", "/api/config"):
            respond(url, status: 200, payload: [["type": "directory", "path": "/fixture/config"]])
        case ("GET", "/api/model"):
            respond(url, status: 200, payload: ["location": ["directory": "/fixture/config"], "data": [[
                "id": "cohere-transcribe-2.0", "providerID": "cohere", "modelID": "cohere-transcribe-2.0",
                "type": "transcription", "enabled": true, "settings": ["baseURL": "http://127.0.0.1:8002/v1"],
                "package": "@opencode/ai/protocols/openai-transcription",
            ]]])
        case ("POST", "/api/experimental/generate/transcription"):
            guard let transcript = Self.wire.withLock({ $0.transcript }) else { respond(url, status: 503); return }
            respond(url, status: 200, payload: ["data": ["text": .string(transcript)]])
        case ("POST", "\(base)/prompt"):
            guard let body = readBody(), let id = body["id"].string, let text = body["text"].string else {
                fail(.cannotDecodeContentData); return
            }
            let status = Self.wire.withLock { wire -> Int? in
                wire.sentPromptIDs.append(id)
                wire.promptBodies.append(body)
                wire.modelsAtPrompt.append(wire.selectedModel)
                if let rejected = wire.rejectPromptOnce {
                    wire.rejectPromptOnce = nil
                    return rejected
                }
                if wire.failBeforeAcceptance {
                    wire.failBeforeAcceptance = false
                    return nil
                }
                if body["delivery"] == "queue" {
                    wire.inbox.append(["id": .string(id), "sessionID": .string(Self.sessionID),
                                       "type": "user", "delivery": "queue", "payload": body])
                } else if !wire.messages.contains(where: { $0["id"].string == id }) {
                    var row: OCValue = ["id": .string(id), "type": "user", "text": .string(text)]
                    for key in ["files", "metadata"] where body[key] != .null { row[key] = body[key] }
                    wire.messages.append(row)
                }
                guard wire.failPromptResponses > 0 else { return 200 }
                wire.failPromptResponses -= 1
                return nil
            }
            let hold = Self.wire.withLock { wire in
                defer { wire.holdNextPrompt = false }
                return wire.holdNextPrompt
            }
            if hold { return }
            guard let status else { fail(.networkConnectionLost); return }
            if status == 400, body["delivery"] == "queue" {
                respond(url, status: 400, payload: ["_tag": "InvalidRequestError", "message": "Synthetic request rejection"])
                return
            }
            if status == 409, Self.wire.withLock({ $0.archivedRejection }) {
                respond(url, status: 409, payload: ["_tag": "ConflictError", "resource": .string(Self.sessionID),
                                                   "message": .string("Session is closed and read-only: " + Self.sessionID)])
                return
            }
            let receipt: OCValue = if body["delivery"] == "queue" {
                ["data": ["id": .string(id), "sessionID": .string(Self.sessionID),
                          "type": "user", "delivery": body["delivery"], "payload": body]]
            } else {
                ["data": ["id": .string(id), "sessionID": .string(Self.sessionID), "type": "user",
                                            "payload": ["text": .string(text), "files": body["files"], "metadata": body["metadata"]]]]
            }
            let gate = Self.wire.withLock { wire in
                defer { wire.gateNextReceipt = false }
                return wire.gateNextReceipt
            }
            if gate { Self.receiptGate.withLock { $0 = HeldHistory(source: self, url: url, body: receipt) }; return }
            respond(url, status: status, payload: receipt)
        case ("POST", "\(base)/command"), ("POST", "\(base)/compact"):
            guard let body = readBody() else { fail(.cannotDecodeContentData); return }
            let failure = Self.wire.withLock { wire -> Wire.CommandFailure? in
                wire.commandCalls += 1
                wire.commandBodies.append(body)
                return wire.commandFailure
            }
            switch failure {
            case .transport: fail(.networkConnectionLost)
            case .status(let code): respond(url, status: code)
            case nil where url.path == "\(base)/compact" && Self.wire.withLock({ $0.acceptsCompaction }):
                respond(url, status: 200, payload: ["data": ["id": "msg_compact", "type": "compaction",
                                                            "sessionID": .string(Self.sessionID)]])
            case nil: respond(url, status: 204)
            }
        case ("POST", "/api/experimental/session/\(Self.sessionID)/skill"):
            guard let body = readBody() else { fail(.cannotDecodeContentData); return }
            Self.wire.withLock { $0.skillBodies.append(body) }
            respond(url, status: 204)
        default:
            fail(.unsupportedURL)
        }
    }

    private func fail(_ code: URLError.Code) {
        client?.urlProtocol(self, didFailWithError: URLError(code))
    }

    private func respond(_ url: URL, status: Int, payload: OCValue? = nil) {
        let headers = payload == nil ? nil : ["Content-Type": "application/json"]
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else {
            fail(.badServerResponse); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let payload, let data = try? JSONEncoder().encode(payload) { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func readBody() -> OCValue? {
        if let bytes = request.httpBody { return try? JSONDecoder().decode(OCValue.self, from: bytes) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONDecoder().decode(OCValue.self, from: bytes)
    }
}

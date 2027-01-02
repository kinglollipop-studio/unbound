import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor
struct OCMessageDeletionTests {
    private func snapshot(_ revision: Int, _ ids: [String] = [], available: Bool = true) -> OCValue {
        ["available": .bool(available), "revision": .number(Decimal(revision)),
         "removedIDs": .array(ids.map(OCValue.string)), "rootIDs": .array(ids.prefix(1).map(OCValue.string))]
    }

    @Test func oldResponsesCannotRestoreDeletedRowsOrEnableAnotherLocation() throws {
        let state = OCMessageDeletions()
        let old = state.generation
        state.update(snapshot(2, ["msg_a"]), generation: old)
        state.update(snapshot(1), generation: old)
        state.update(snapshot(2, ["msg_conflicting"]), generation: old)
        #expect(state.removedIDs == ["msg_a"])
        #expect(state.revision == 2)

        state.invalidate(clear: true)
        state.update(snapshot(3, ["msg_a"]), generation: old)
        #expect(state.removedIDs.isEmpty)
        #expect(state.revision == nil)
    }

    @Test func failedCapabilityCannotEnableWritesOrChangeConfirmedVisibility() {
        let state = OCMessageDeletions()
        let generation = state.generation
        state.update(snapshot(2, ["msg_a"]), generation: generation)
        state.update(nil, generation: generation)
        #expect(state.removedIDs == ["msg_a"])
        #expect(state.revision == nil)
        state.update(snapshot(0, available: false), generation: generation)
        #expect(state.revision == nil)
        #expect(state.removedIDs == ["msg_a"])
    }

    @Test func onlySettledNativeMessagesInAnIdleConversationCanBeDeleted() throws {
        let thread = try makeThread()
        let owner = try OCMessage(raw: ["id": "msg_user", "type": "user", "text": "Original"])
        let draft = try OCMessage(raw: ["id": "msg_draft", "type": "user", "text": "Not sent"])
        let reply = try OCMessage(raw: ["id": "msg_reply", "type": "assistant", "finish": "stop", "time": ["completed": 1]])
        let writing = try OCMessage(raw: ["id": "msg_writing", "type": "assistant"])
        thread.rows = [owner, reply]
        thread.connected = true
        thread.loaded = true
        #expect(!thread.deletableMessageIDs.contains(owner.id))
        thread.messageDeletions.update(snapshot(0), generation: thread.messageDeletions.generation)
        #expect(thread.deletableMessageIDs.contains(owner.id))
        #expect(thread.deletableMessageIDs.contains(reply.id))
        #expect(!thread.deletableMessageIDs.contains(draft.id))
        thread.active = [thread.id]
        #expect(!thread.deletableMessageIDs.contains(reply.id))
        thread.active = []
        thread.forms = [["id": "open-form"]]
        #expect(!thread.deletableMessageIDs.contains(reply.id))
        thread.forms = []
        thread.permissions = [["id": "open-permission"]]
        #expect(!thread.deletableMessageIDs.contains(reply.id))
        thread.permissions = []
        thread.rows = [owner, reply, writing]
        #expect(!thread.deletableMessageIDs.contains(owner.id))
        #expect(!thread.deletableMessageIDs.contains(writing.id))
    }

    private func makeThread() throws -> OCThread {
        let session = try OCSession(raw: ["id": "ses_example", "location": ["directory": "/tmp/fixture"]])
        let api = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:1")), token: "fixture")
        return OCThread(client: .init(api: api), session: session, profile: UUID().uuidString)
    }

    @Test func projectionDropsWholeNativeRowsAndRestoresTheSameRecords() throws {
        let thread = try makeThread()
        let owner = try OCMessage(raw: ["id": "msg_u", "type": "user", "text": "Original",
            "files": [["type": "file", "name": "draft.txt", "uri": "file:///tmp/draft.txt"]]])
        let reply = try OCMessage(raw: ["id": "msg_a", "type": "assistant", "finish": "stop", "time": ["completed": 1],
            "content": [["type": "tool", "id": "call_1", "name": "drive_save",
                         "state": ["status": "completed", "metadata": ["unboundDrive":
                            ["action": "saved", "id": "file1", "name": "draft.txt",
                             "url": "https://drive.google.com/file/d/file1/view"]]]]]])
        let other = try OCMessage(raw: ["id": "msg_other", "type": "user", "text": "Keep this"])
        thread.rows = [owner, reply, other]
        let state = thread.messageDeletions
        state.update(snapshot(2, ["msg_u", "msg_a"]), generation: state.generation)
        #expect(thread.timelineRows == [other])
        #expect(thread.rows == [owner, reply, other])
        #expect(OCDriveFile.placed(in: thread.timelineRows, shown: ["msg_other"], working: false).isEmpty)
        state.update(snapshot(3), generation: state.generation)
        #expect(thread.timelineRows == [owner, reply, other])
    }

    @Test func aDeletedToolResultCannotRetitleAnArtifactOnAnEarlierRow() throws {
        let thread = try makeThread()
        func artifact(_ id: String, _ title: String) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": "assistant", "content": [
                ["type": "tool", "name": "artifact_update", "state": ["status": "completed",
                  "metadata": ["unboundArtifact": ["id": "art_page", "title": .string(title)]]]],
            ]])
        }
        thread.rows = try [artifact("msg_first", "First title"), artifact("msg_later", "Later title")]
        #expect(thread.transcriptArtifacts["msg_first"]?.first?.title == "Later title")
        let state = thread.messageDeletions
        state.update(snapshot(1, ["msg_later"]), generation: state.generation)
        #expect(thread.transcriptArtifacts["msg_first"]?.first?.title == "First title")
    }

    @Test func deletingAMockupDeliveryHidesItsReviewWithoutAffectingOtherEntrances() throws {
        let thread = try makeThread()
        let workspace = OCWorkspace(api: thread.client.api, profile: UUID().uuidString)
        defer { workspace.deactivate() }
        workspace.thread = thread
        let delivered = try OCMessage(raw: ["id": "msg_mockup", "type": "assistant", "content": [
            ["type": "tool", "id": "tool_mockup", "name": "artifact_create", "state": ["status": "completed",
              "metadata": ["unboundArtifact": ["id": "art_mockup", "title": "Trail map"]]]],
        ]])
        let other = try OCMessage(raw: ["id": "msg_other", "type": "assistant", "content": [
            ["type": "tool", "id": "tool_other", "name": "artifact_create", "state": ["status": "completed",
              "metadata": ["unboundArtifact": ["id": "art_other", "title": "Sign"]]]],
        ]])
        thread.rows = [delivered, other]
        let item = try #require(OCArtifactItem(published: [
            "id": "art_mockup", "title": "Trail map", "entry": "index.html", "sessionID": .string(thread.id),
        ], workspace: nil))
        let fromMessage = item.delivered(in: thread.id, by: delivered.id)
        let review = OCArtifactActions(workspace: workspace, item: fromMessage, arrive: {})
        let fromLibrary = OCArtifactActions(workspace: workspace, item: item, arrive: {})
        let form: OCValue = [
            "id": "form_review", "title": "Questions",
            "metadata": ["kind": "question", "tool": ["id": "tool_mockup", "messageID": .string(delivered.id)]],
            "fields": [["key": "q0", "title": "Mockup review", "type": "string", "custom": true,
                         "description": "Build version 1 of Trail map as shown?\n\nOpen mockup: /api/experimental/artifacts/art_mockup/view/"]],
        ]
        try #require(OCMockupReview.Question(form) != nil)
        #expect(thread.transcriptArtifacts[delivered.id]?.first?.id == "art_mockup")
        #expect(review.canOfferReview())
        #expect(workspace.showsMockupQuestion(form, in: thread.id))

        let mask = thread.messageDeletions
        mask.update(snapshot(1, [delivered.id]), generation: mask.generation)
        #expect(thread.timelineRows == [other])
        #expect(thread.rows == [delivered, other])
        #expect(thread.transcriptArtifacts[delivered.id] == nil)
        #expect(thread.transcriptArtifacts[other.id]?.first?.id == "art_other")
        #expect(!review.canOfferReview())
        #expect(fromLibrary.canOfferReview())
        #expect(!workspace.showsMockupQuestion(form, in: thread.id))
        #expect(workspace.showsMockupQuestion(form, in: "ses_different"))

        mask.update(snapshot(2), generation: mask.generation)
        #expect(thread.transcriptArtifacts[delivered.id]?.first?.id == "art_mockup")
        #expect(review.canOfferReview())
        #expect(workspace.showsMockupQuestion(form, in: thread.id))
    }

    @Test func missingRPCDoesNotChangeTheDiscoveryIdentity() async throws {
        let wire = try makeWire { _, _ in .json(400, ["_tag": "RpcError", "type": "rpc.unavailable"]) }
        let state = OCMessageDeletions()
        let session = try makeSession("ses_main")
        let generation = state.generation
        state.update(snapshot(2, ["msg_old"]), generation: generation)
        await state.refresh(api: wire.api, session: session)
        await state.refresh(api: wire.api, session: session)
        #expect(wire.calls.records.map(\.0) == ["list"])
        #expect(state.generation == generation)
        #expect(state.revision == nil)
        #expect(state.removedIDs == ["msg_old"])
    }

    @Test func anUnopenedWorkerReaderChecksTheNativeMaskBeforeOfferingOrRetryingReview() async throws {
        let phase = Mutex(0)
        let wire = try makeWire { method, _ in
            if method == "ses_unopened_worker" {
                return .json(200, ["data": ["id": "ses_unopened_worker", "location": ["directory": "/tmp/work"]]])
            }
            return switch phase.withLock({ $0 }) {
            case 0: .result(Self.reply(1, ["msg_deleted"]))
            case 1: .json(500, [:])
            case 2: .result(Self.reply(2, []))
            default: .json(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
            }
        }
        let session = try makeSession("ses_unopened_worker")
        let delivery = OCArtifactItem.Delivery(session: session.id, message: "msg_deleted")
        let other = OCArtifactItem.Delivery(session: session.id, message: "msg_visible")
        let workspace = OCWorkspace(api: wire.api, profile: UUID().uuidString)
        defer { workspace.deactivate() }
        var reader = OCArtifactReviewDelivery(delivery)
        #expect(workspace.openThread(session.id) == nil)
        #expect(!reader.allowsReview(at: 0))
        #expect(try await workspace.confirmsMockupDelivery(other))
        reader.confirm(visible: try await workspace.confirmsMockupDelivery(delivery), at: 0)
        #expect(!reader.allowsReview(at: 0))

        phase.withLock { $0 = 1 }
        await #expect(throws: OCError.self) {
            _ = try await workspace.confirmsMockupDelivery(delivery)
        }
        phase.withLock { $0 = 2 }
        reader.confirm(visible: try await workspace.confirmsMockupDelivery(delivery), at: 1)
        #expect(reader.allowsReview(at: 1))
        #expect(!reader.allowsReview(at: 2), "A new deletion event invalidates the previous reader check.")
        #expect(OCArtifactReviewDelivery(nil).allowsReview(at: 2), "Make has no source message to mask.")
        let lastVisible = workspace.mockupDeliveryRevision
        workspace.enterBackground(requiresVoiceStopControl: false)
        workspace.enterForeground()
        #expect(workspace.mockupDeliveryRevision != lastVisible)

        let thread = OCThread(client: workspace.client, session: session, profile: workspace.profile)
        workspace.thread = thread
        thread.messageDeletions.update(snapshot(1, [delivery.message]), generation: thread.messageDeletions.generation)
        #expect(!workspace.showsArtifactDelivery(delivery))
        #expect(try await workspace.confirmsMockupDelivery(delivery), "A fresh undo wins over a stale transcript mask.")

        phase.withLock { $0 = 3 }
        #expect(try await OCMessageDeletions.readForReview(api: wire.api, session: session) == nil)
        #expect(try await workspace.confirmsMockupDelivery(nil))
        #expect(wire.calls.records.filter { $0.0 == "list" }.allSatisfy { $0.1["sessionID"].string == session.id })
    }

    @Test func launchCopyKeepsNativeRowsButAppliesOnlyItsOwnMaskBeforeShowingThem() throws {
        let wire = try makeWire { _, _ in .dropped }
        let session = try makeSession("ses_launch")
        let different = try makeSession("ses_same_folder")
        let hidden = try OCMessage(raw: ["id": "msg_hidden", "type": "user", "text": "Hidden"])
        let visible = try OCMessage(raw: ["id": "msg_visible", "type": "user", "text": "Keep"])
        let copy = try #require(OCMessageDeletionCopy(session: session, removedIDs: [hidden.id]))
        let saved = OCLaunchSnapshot(home: nil, sessions: [session], conversationID: session.id,
                                     messages: [hidden, visible], children: [], deletedMessages: copy)
        let reopened = try JSONDecoder().decode(OCLaunchSnapshot.self, from: JSONEncoder().encode(saved))
        let native = try reopened.messages.map(OCMessage.init(raw:))
        let client = OCSessionClient(api: wire.api)
        let chat = OCThread(client: client, session: session, profile: UUID().uuidString)
        chat.restore(messages: native, children: [], deletedMessages: reopened.deletedMessages)
        #expect(chat.rows == [hidden, visible] && chat.timelineRows == [visible])
        #expect(!chat.loaded && chat.messageDeletions.revision == nil)
        chat.messageDeletions.update(snapshot(1), generation: chat.messageDeletions.generation)
        #expect(chat.timelineRows == [hidden, visible])

        let other = OCThread(client: client, session: different, profile: UUID().uuidString)
        other.restore(messages: native, children: [], deletedMessages: reopened.deletedMessages)
        #expect(other.timelineRows.isEmpty, "A copy with a different session's mask is not safe to show.")
    }

    @Test func watchKeepsConfirmedVisibilityThroughFailureAndLetsFreshStockReadNormally() async throws {
        let phase = Mutex(0)
        let wire = try makeWire { _, _ in
            switch phase.withLock({ $0 }) {
            case 0: .result(Self.reply(1, ["msg_hidden"]))
            case 1: .dropped
            case 2: .result(Self.reply(2, []))
            default: .json(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
            }
        }
        let client = OCSessionClient(api: wire.api)
        let session = try makeSession("ses_watch")
        let visibility = WatchHistoryVisibility()
        let first = try await visibility.snapshot(client: client, session: session)
        #expect(first.confirmed && first.removed == ["msg_hidden"])
        phase.withLock { $0 = 1 }
        let retained = try await visibility.snapshot(client: client, session: session)
        #expect(!retained.confirmed && retained.removed == ["msg_hidden"])
        phase.withLock { $0 = 3 }
        let missing = try await visibility.snapshot(client: client, session: session)
        #expect(!missing.confirmed && missing.removed == ["msg_hidden"])
        phase.withLock { $0 = 2 }
        let restored = try await visibility.snapshot(client: client, session: session)
        #expect(restored.removed.isEmpty && restored.restored == ["msg_hidden"])
        phase.withLock { $0 = 3 }
        let other = try OCSession(raw: ["id": "ses_stock_watch", "location": ["directory": "/tmp/stock"]])
        let stock = try await visibility.snapshot(client: client, session: other)
        #expect(stock.confirmed && stock.removed.isEmpty)
        #expect(try await visibility.snapshot(client: client, session: other).restored.isEmpty)
        #expect(wire.calls.records.map { $0.1["sessionID"].string } ==
                [session.id, session.id, session.id, session.id, other.id])
    }

    @Test func aLateCopyMasksLiveRowsWithoutReplacingThemOrOverridingAnAuthoritativeRestore() async throws {
        let wire = try makeWire { _, _ in .dropped }
        let client = OCSessionClient(api: wire.api)
        let profile = UUID().uuidString
        defer { OCLaunchSnapshot.remove(profile: profile) }
        let session = try makeSession("ses_late_copy")
        let hidden = try OCMessage(raw: ["id": "msg_hidden", "type": "user", "text": "Hidden"])
        let old = try OCMessage(raw: ["id": "msg_old", "type": "user", "text": "Stale"])
        let fresh = try OCMessage(raw: ["id": "msg_fresh", "type": "user", "text": "Live"])
        let mask = try #require(OCMessageDeletionCopy(session: session, removedIDs: [hidden.id]))
        OCConversationCopy.save(session.id, profile: profile, messages: [hidden, old], children: [], deletedMessages: mask)

        let thread = OCThread(client: client, session: session, profile: profile)
        thread.beginLoadingConversationCopy()
        thread.rows = [hidden, fresh]
        thread.loaded = true
        await thread.refreshMessageDeletions()
        #expect(thread.timelineRows.isEmpty, "Live rows are not published before their matching disk mask has loaded.")
        let copy = try #require(await OCConversationCopy.load(session.id, profile: profile))
        thread.finishLoadingConversationCopy(copy)
        #expect(thread.rows == [hidden, fresh] && thread.timelineRows == [fresh])

        let updated = try makeSession("ses_authoritative_copy")
        let updatedMask = try #require(OCMessageDeletionCopy(session: updated, removedIDs: [hidden.id]))
        let current = OCThread(client: client, session: updated, profile: profile)
        current.beginLoadingConversationCopy()
        current.rows = [hidden, fresh]
        current.loaded = true
        current.messageDeletions.update(snapshot(2), generation: current.messageDeletions.generation)
        #expect(current.timelineRows == [hidden, fresh])
        current.restore(messages: [hidden, old], children: [], deletedMessages: updatedMask)
        current.finishLoadingConversationCopy(nil)
        #expect(current.rows == [hidden, fresh] && current.timelineRows == [hidden, fresh])

        let stock = OCThread(client: client, session: try makeSession("ses_without_copy"), profile: profile)
        stock.beginLoadingConversationCopy()
        stock.rows = [fresh]
        stock.loaded = true
        stock.finishLoadingConversationCopy(nil)
        #expect(stock.timelineRows == [fresh] && stock.deletableMessageIDs.isEmpty)
    }

    @Test func voiceNeedsAFreshMaskEvenAfterAnEmptySnapshot() async throws {
        let phase = Mutex(0)
        let wire = try makeWire { _, _ in
            switch phase.withLock({ $0 }) {
            case 0: .result(Self.reply(1, []))
            case 1: .dropped
            default: .json(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
            }
        }
        let client = OCSessionClient(api: wire.api)
        let session = try makeSession("ses_voice_mask")
        let visibility = WatchHistoryVisibility()
        #expect(try await visibility.snapshot(client: client, session: session, requiresFresh: true).removed.isEmpty)
        phase.withLock { $0 = 1 }
        await #expect(throws: OCError.self) {
            try await visibility.snapshot(client: client, session: session, requiresFresh: true)
        }
        phase.withLock { $0 = 2 }
        visibility.reconnect()
        let display = try await visibility.snapshot(client: client, session: session)
        #expect(!display.confirmed, "A known Delete folder cannot reuse saved lines without a fresh list.")
        await #expect(throws: OCError.self) {
            try await visibility.snapshot(client: client, session: session, requiresFresh: true)
        }
    }

    @Test func emptyDeleteListProtectsSavedAndSpokenHistoryAfterRelaunch() async throws {
        let available = Mutex(true)
        let wire = try makeWire { _, _ in
            if available.withLock({ $0 }) { return .result(Self.reply(1, [])) }
            return .json(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
        }
        let client = OCSessionClient(api: wire.api)
        let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = OCWatchLink(address: wire.api.baseURL, token: "fixture", name: "Fixture")
        let cache = OCWatchCache(link: link, directory: directory)
        let original = try makeSession("ses_before_relaunch")
        let session = try makeSession("ses_after_relaunch")
        let owner = try OCMessage(raw: ["id": "msg_owner", "type": "user", "text": "Status?"])
        let reply = try OCMessage(raw: ["id": "msg_reply", "type": "assistant", "finish": "stop",
                                       "content": [["type": "text", "text": "Visible answer"]]])
        let done = try OCMessage(raw: ["id": "msg_idle", "type": "idle", "outcome": "succeeded"])
        let page = OCHistoryPage(rows: [owner, reply, done], next: "earlier", previous: nil)
        let saved = [WatchLine(id: "msg_saved", mine: false, text: "Saved prefix"),
                     WatchLine(id: owner.id, mine: true, text: "Status?")]
        var shelf = OCWatchSnapshot()
        shelf.save(lines: saved, in: session)
        let first = WatchHistoryVisibility(rememberDelete: { _, folder in
            if shelf.rememberDelete(in: folder) { cache.save(shelf) }
        })
        let opening = try await client.visibleWatchTranscript(page, session: original, visibility: first)
        let answer = try #require(WatchTurn.response(to: owner.id, in: opening))
        #expect(answer.canReplay(in: opening))

        let loaded = try #require(cache.load())
        let otherLink = OCWatchLink(address: link.address, token: "other-fixture", name: "Another pairing")
        let otherShelf = OCWatchCache(link: otherLink, directory: directory).load()
        let otherAPI = try OCAPI(baseURL: wire.api.baseURL, token: otherLink.token, transport: wire.api.transport)
        let reopened = WatchHistoryVisibility(deleteFolders: { scope in
            (scope == wire.api.scopeID ? loaded.deleteFolders : otherShelf?.deleteFolders) ?? []
        })
        available.withLock { $0 = false }
        let fallback = try await reopened.snapshot(client: client, session: session)
        let native = WatchTranscript(rows: page.rows, hasEarlier: true, removedIDs: fallback.removed)
        #expect(loaded.lines(in: session) == saved)
        #expect(native.lines(over: loaded.lines(in: session), visibilityConfirmed: fallback.confirmed).map(\.id) ==
                [owner.id, reply.id])
        let hidden = try? await client.visibleWatchTranscript(page, session: session, visibility: reopened)
        #expect(hidden == nil)
        #expect(!answer.canReplay(in: hidden))
        #expect(WatchTurn.Response("A local status.").canReplay(in: hidden))

        let other = OCSessionClient(api: otherAPI)
        let stock = try await reopened.snapshot(client: other, session: session)
        #expect(native.lines(over: saved, visibilityConfirmed: stock.confirmed).map(\.id) == ["msg_saved", owner.id, reply.id])
        let spoken = try await other.visibleWatchTranscript(page, session: session, visibility: reopened)
        #expect(answer.canReplay(in: spoken))
    }

    @Test func unavailableOldFolderCannotAuthorizeHistoryForAMovedSession() async throws {
        let directory = Mutex("/tmp/stock")
        let wire = try makeWire { method, _ in
            if method == "ses_moved_watch" {
                return .json(200, ["data": ["id": "ses_moved_watch",
                                           "location": ["directory": .string(directory.withLock { $0 })]]])
            }
            return .json(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
        }
        let client = OCSessionClient(api: wire.api)
        let old = try OCSession(raw: ["id": "ses_moved_watch", "location": ["directory": "/tmp/stock"]])
        let visibility = WatchHistoryVisibility(deleteFolders: { _ in ["/tmp/delete"] })
        #expect(try await visibility.snapshot(client: client, session: old, requiresFresh: true).confirmed)
        directory.withLock { $0 = "/tmp/delete" }
        #expect(try await visibility.snapshot(client: client, session: old).confirmed == false)
        await #expect(throws: OCError.self) {
            try await client.visibleWatchTranscript(.init(rows: [], next: nil, previous: nil),
                                                    session: old, visibility: visibility)
        }
    }

    @Test func aMoveDuringTheWatchPageDiscardsTheOldScopesSavedPrefix() async throws {
        let directory = Mutex("/tmp/stock")
        let wire = try makeWire { method, _ in
            if method == "ses_held_watch" {
                return .json(200, ["data": ["id": "ses_held_watch",
                                           "location": ["directory": .string(directory.withLock { $0 })]]])
            }
            if directory.withLock({ $0 }) == "/tmp/delete" { return .result(Self.reply(1, ["msg_hidden"])) }
            return .json(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
        }
        let client = OCSessionClient(api: wire.api)
        let old = try OCSession(raw: ["id": "ses_held_watch", "location": ["directory": "/tmp/stock"]])
        let visibility = WatchHistoryVisibility(deleteFolders: { _ in ["/tmp/delete"] })
        let history = WatchHistory()
        let visible = try OCMessage(raw: ["id": "msg_visible", "type": "user", "text": "Current line"])
        let hidden = try OCMessage(raw: ["id": "msg_hidden", "type": "user", "text": "Deleted in the new folder"])
        let saved = [WatchLine(id: "msg_saved", mine: true, text: "Saved prefix"),
                     WatchLine(id: visible.id, mine: true, text: "Current line")]
        let prior = try OCMessage(raw: ["id": "msg_old", "type": "user", "text": "Old folder only"])
        try await history.read { _ in .init(rows: [prior], next: nil, previous: nil) } publish: { _ in }
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var checked = WatchHistoryMask()
        var published: [[String]] = []
        let read = Task {
            defer { started.continuation.finish() }
            try await history.read { cursor in
                guard cursor == nil else { return .init(rows: [], next: nil, previous: nil) }
                started.continuation.yield(())
                for await _ in release.stream { break }
                return .init(rows: [visible, hidden], next: "earlier", previous: nil)
            } refreshVisibility: {
                checked = try await visibility.snapshot(client: client, session: old)
                return checked
            } confirmLocation: {
                try await visibility.requireCurrentLocation(client: client, session: old)
            } publish: {
                published.append($0.lines(over: saved, visibilityConfirmed: checked.confirmed).map(\.id))
            }
        }
        for await _ in started.stream { break }
        #expect(checked.confirmed, "The old folder was verified before the page began.")
        directory.withLock { $0 = "/tmp/delete" }
        release.continuation.yield(())
        release.continuation.finish()
        let moved: OCSession
        do {
            try await read.value
            Issue.record("The page was accepted under the old folder’s visibility.")
            return
        } catch let change as WatchHistoryLocationChanged {
            moved = change.session
        }
        #expect(published.isEmpty)
        #expect(moved.directory == "/tmp/delete")

        try await history.read { _ in .init(rows: [visible, hidden], next: nil, previous: nil) }
          refreshVisibility: { try await visibility.snapshot(client: client, session: moved, requiresFresh: true) }
          confirmLocation: { try await visibility.requireCurrentLocation(client: client, session: moved) }
          publish: { published.append($0.lines.map(\.id)) }
        #expect(published == [[visible.id]])
    }

    @Test func aDroppedCommitOffersOnlyExplicitRecoveryAndRestoresExactlyOnce() async throws {
        let revision = Mutex(1)
        let wire = try makeWire { method, input in
            switch method {
            case "delete":
                revision.withLock { $0 = 2 }
                return .dropped
            case "restore":
                revision.withLock { $0 = 3 }
                return .result(Self.reply(3, ["msg_other"], status: "ok"))
            default:
                let old = revision.withLock { $0 }
                return .result(Self.reply(old, old == 2 ? ["msg_target", "msg_other"] : ["msg_other"]))
            }
        }
        let session = try makeSession("ses_main")
        let state = OCMessageDeletions()
        state.update(Self.reply(1, ["msg_other"]), generation: state.generation)
        await state.delete(root: "msg_target", api: wire.api, session: session)
        #expect(state.removedIDs == ["msg_target", "msg_other"])
        #expect(state.undo == nil)
        let choice = try #require(state.recovery)
        #expect(choice.root == "msg_target")
        #expect(choice.revision == 2)
        for _ in 0..<2 { await state.restore(choice, api: wire.api, session: session) }
        let calls = wire.calls.records
        #expect(calls.map(\.0) == ["delete", "list", "restore"])
        #expect(calls.last?.1["revision"].int == 2)
        #expect(calls.last?.1["messageID"].string == "msg_target")
        #expect(state.removedIDs == ["msg_other"])
        #expect(state.recovery == nil)
    }

    @Test func anotherClientDeletingTheSameRootCannotAcknowledgeTheLostRequest() async throws {
        let gate = AsyncStream.makeStream(of: DeletionWire.Release.self)
        let remote = Mutex((received: 0, deleted: false))
        let wire = try makeWire { method, _ in
            remote.withLock { server in
                if method == "delete" {
                    server.received += 1
                    if server.received == 1 { return .hold(gate.continuation) }
                    server.deleted = true
                    return .result(Self.reply(2, ["msg_target"], status: "ok"))
                }
                return server.deleted ? .result(Self.reply(2, ["msg_target"])) : .result(Self.reply(1, []))
            }
        }
        let session = try makeSession("ses_main")
        let a = OCMessageDeletions(), b = OCMessageDeletions()
        a.update(Self.reply(1, []), generation: a.generation)
        b.update(Self.reply(1, []), generation: b.generation)
        let send = Task { await a.delete(root: "msg_target", api: wire.api, session: session) }
        var waiting = gate.stream.makeAsyncIterator()
        let received = await waiting.next()
        let release = try #require(received)
        await b.delete(root: "msg_target", api: wire.api, session: session)
        #expect(b.undo != nil)
        release.drop()
        await send.value
        #expect(a.removedIDs == ["msg_target"])
        #expect(a.undo == nil)
        #expect(a.recovery?.root == "msg_target")
        #expect(a.recovery?.revision == 2)
        #expect(wire.calls.records.map(\.0) == ["delete", "delete", "list"])
    }

    @Test func restoringThePinnedRootElsewhereDoesNotOfferAnOlderDeletion() async throws {
        let wire = try makeWire { method, input in
            switch (method, input["messageID"].string) {
            case ("delete", "msg_a"): return .result(Self.reply(2, ["msg_a"], status: "ok"))
            case ("delete", "msg_b"): return .result(Self.reply(3, ["msg_a", "msg_b"], status: "ok"))
            case ("restore", "msg_b"): return .result(Self.reply(4, ["msg_a"], status: "ok"))
            case ("restore", "msg_a"): return .result(Self.reply(5, [], status: "ok"))
            default: return .result(Self.reply(4, ["msg_a"]))
            }
        }
        let session = try makeSession("ses_main")
        let state = OCMessageDeletions()
        state.update(Self.reply(1, []), generation: state.generation)
        await state.delete(root: "msg_a", api: wire.api, session: session)
        let first = try #require(state.recovery)
        await state.delete(root: "msg_b", api: wire.api, session: session)
        let latest = try #require(state.recovery)
        #expect(latest.root == "msg_b")

        let other = try await wire.api.send("POST", "/api/rpc/unbound.message-delete/restore",
                                           body: ["input": ["sessionID": "ses_main", "messageID": "msg_b", "revision": 3]])
        #expect(other["output"]["status"] == "ok")
        await state.refresh(api: wire.api, session: session)
        #expect(state.recovery == nil)
        if let fallback = state.recovery { await state.restore(fallback, api: wire.api, session: session) }
        await state.restore(latest, api: wire.api, session: session)
        await state.restore(first, api: wire.api, session: session)
        #expect(state.removedIDs == ["msg_a"])
        let restores = wire.calls.records.filter { $0.0 == "restore" }
        #expect(restores.map { $0.1["messageID"].string } == ["msg_b"])
    }
    @Test func absentPinnedAttemptHidesOlderRecoveryAndCanReconcileALateCommit() async throws {
        let committed = Mutex(false)
        let wire = try makeWire { method, input in
            if method == "delete" {
                return input["messageID"].string == "msg_a"
                    ? .result(Self.reply(2, ["msg_a"], status: "ok")) : .dropped
            }
            return committed.withLock { $0 ? .result(Self.reply(3, ["msg_a", "msg_b"])) : .result(Self.reply(2, ["msg_a"])) }
        }
        let session = try makeSession("ses_main")
        let state = OCMessageDeletions()
        state.update(Self.reply(1, []), generation: state.generation)
        await state.delete(root: "msg_a", api: wire.api, session: session)
        #expect(state.recovery?.root == "msg_a")
        await state.delete(root: "msg_b", api: wire.api, session: session)
        #expect(state.recovery == nil)
        #expect(state.removedIDs == ["msg_a"])

        committed.withLock { $0 = true }
        await state.refresh(api: wire.api, session: session)
        #expect(state.recovery?.root == "msg_b")
        #expect(state.recovery?.revision == 3)
        #expect(state.undo == nil)
        #expect(wire.calls.records.map(\.0) == ["delete", "delete", "list", "list"])
    }
    @Test func undoUsesItsExactReceiptEvenWhenAnotherClientRestoresAndDeletesAgain() async throws {
        let remote = Mutex((revision: 1, deleted: false))
        let wire = try makeWire { method, input in
            remote.withLock { server in
                func result(_ status: String? = nil) -> DeletionWire.Reply {
                    .result(Self.reply(server.revision, server.deleted ? ["msg_target"] : [], status: status))
                }
                if method == "list" { return result() }
                let deleting = method == "delete"
                if server.deleted == deleting { return result("unchanged") }
                if input["revision"].int != server.revision { return result("conflict") }
                server.revision += 1
                server.deleted = deleting
                return result("ok")
            }
        }
        let session = try makeSession("ses_main")
        let a = OCMessageDeletions()
        a.update(Self.reply(1, []), generation: a.generation)
        await a.delete(root: "msg_target", api: wire.api, session: session)
        let undo = try #require(a.undo)
        let oldRestore = try #require(a.recovery)
        #expect(undo.revision == 2)

        func peer(_ method: String, revision: Int) async throws -> OCValue {
            try await wire.api.send("POST", "/api/rpc/unbound.message-delete/" + method,
                                    body: ["input": ["sessionID": "ses_main", "messageID": "msg_target",
                                                     "revision": .number(Decimal(revision))]])
        }
        let peerRestore = try await peer("restore", revision: 2)
        let peerDelete = try await peer("delete", revision: 3)
        #expect(peerRestore["output"]["status"] == "ok")
        #expect(peerDelete["output"]["status"] == "ok")

        // A has not read revision 4 yet. Its old Undo may only send revision 2.
        await a.restore(undo, api: wire.api, session: session)
        #expect(a.undo == nil)
        #expect(a.removedIDs == ["msg_target"])
        #expect(a.revision == 4)
        a.update(Self.reply(2, ["msg_target"]), generation: a.generation)
        await a.restore(oldRestore, api: wire.api, session: session)
        await a.restore(undo, api: wire.api, session: session)
        let before = wire.calls.records
        #expect(before.map(\.0) == ["delete", "restore", "delete", "restore", "list"])
        #expect(before.dropFirst(3).first?.1["revision"].int == 2)

        let freshRestore = try #require(a.recovery)
        #expect(freshRestore.revision == 4)
        await a.restore(freshRestore, api: wire.api, session: session)
        #expect(wire.calls.records.last?.1["revision"].int == 4)
        #expect(a.removedIDs.isEmpty)
    }

    @Test func aNewListClearsUndoEvenWhenItsRootIsStillPresent() async throws {
        let wire = try makeWire { _, _ in .result(Self.reply(2, ["msg_target"], status: "ok")) }
        let session = try makeSession("ses_main")
        let a = OCMessageDeletions()
        a.update(Self.reply(1, []), generation: a.generation)
        await a.delete(root: "msg_target", api: wire.api, session: session)
        let undo = try #require(a.undo)
        a.update(Self.reply(2, ["msg_target"]), generation: a.generation)
        #expect(a.undo == undo)

        a.update(Self.reply(4, ["msg_target"]), generation: a.generation)
        #expect(a.removedIDs == ["msg_target"])
        #expect(a.undo == nil)
        #expect(a.recovery?.revision == 4)
    }
    @Test func aLateSuccessReceiptCannotCreateUndoAfterANewerList() async throws {
        let gate = AsyncStream.makeStream(of: DeletionWire.Release.self)
        let wire = try makeWire { method, _ in
            if method == "delete" { return .hold(gate.continuation) }
            return .result(Self.reply(4, ["msg_target"]))
        }
        let session = try makeSession("ses_main")
        let state = OCMessageDeletions()
        state.update(Self.reply(1, []), generation: state.generation)
        let send = Task { await state.delete(root: "msg_target", api: wire.api, session: session) }
        var waiting = gate.stream.makeAsyncIterator()
        let received = await waiting.next()
        let release = try #require(received)
        await state.refresh(api: wire.api, session: session)
        release.succeed(Self.reply(2, ["msg_target"], status: "ok"))
        await send.value
        #expect(state.undo == nil)
        #expect(state.recovery?.revision == 4)
        #expect(wire.calls.records.map(\.0) == ["delete", "list", "list"])
    }

    @Test func expiredUndoCannotBeUsedAsAnExplicitRestoreAtTheSameRevision() async throws {
        let wire = try makeWire { method, _ in
            method == "delete" ? .result(Self.reply(2, ["msg_target"], status: "ok"))
                : .result(Self.reply(3, [], status: "ok"))
        }
        let session = try makeSession("ses_main")
        let state = OCMessageDeletions()
        state.update(Self.reply(1, []), generation: state.generation)
        await state.delete(root: "msg_target", api: wire.api, session: session)
        let receipt = try #require(state.undo)
        state.dismissUndo()
        await state.restore(receipt, api: wire.api, session: session)
        #expect(wire.calls.records.map(\.0) == ["delete"])
        let explicit = try #require(state.recovery)
        #expect(explicit.revision == 2)
        await state.restore(explicit, api: wire.api, session: session)
        #expect(wire.calls.records.map(\.0) == ["delete", "restore"])
        #expect(state.removedIDs.isEmpty)
    }
    @Test func conflictAndStaleListsDoNotMintRecoveryForAnotherDeletion() async throws {
        let wire = try makeWire { method, _ in
            switch method {
            case "delete": return .result(Self.reply(4, ["msg_target"], status: "conflict"))
            default: return .result(Self.reply(5, ["msg_other"]))
            }
        }
        let session = try makeSession("ses_main")
        let state = OCMessageDeletions()
        state.update(Self.reply(3, []), generation: state.generation)
        await state.delete(root: "msg_target", api: wire.api, session: session)
        state.update(Self.reply(4, ["msg_target"]), generation: state.generation)
        #expect(state.removedIDs == ["msg_other"])
        #expect(state.recovery == nil)
        #expect(wire.calls.records.map(\.0) == ["delete", "list"])
    }

    @Test func anUnchangedDeleteDoesNotCreateAttributedUndo() async throws {
        let wire = try makeWire { method, _ in
            .result(Self.reply(4, ["msg_target"], status: method == "delete" ? "unchanged" : nil))
        }
        let state = OCMessageDeletions()
        state.update(snapshot(3), generation: state.generation)
        await state.delete(root: "msg_target", api: wire.api, session: try makeSession("ses_main"))
        #expect(state.removedIDs == ["msg_target"])
        #expect(state.undo == nil)
        #expect(state.recovery?.root == "msg_target")
        #expect(state.recovery?.revision == 4)
    }

    @Test func aSameRevisionListAllowsOnlyADeliberateRetry() async throws {
        let writes = Mutex(0)
        let wire = try makeWire { method, _ in
            if method == "list" { return .result(Self.reply(1, [])) }
            return writes.withLock { count in
                count += 1
                return count == 1 ? .dropped : .result(Self.reply(2, ["msg_target"], status: "ok"))
            }
        }
        let state = OCMessageDeletions()
        let session = try makeSession("ses_main")
        state.update(snapshot(1), generation: state.generation)
        await state.delete(root: "msg_target", api: wire.api, session: session)
        #expect(wire.calls.records.map(\.0) == ["delete", "list"])
        #expect(state.removedIDs.isEmpty)
        #expect(state.recovery == nil)
        await state.delete(root: "msg_target", api: wire.api, session: session)
        #expect(state.undo?.revision == 2)
        #expect(wire.calls.records.map(\.0) == ["delete", "list", "delete"])
        #expect(wire.calls.records.filter { $0.0 == "delete" }.map { $0.1["revision"].int } == [1, 1])
    }

    @Test func aResponseAfterSwitchingCanRestoreTheOriginalRootAfterThreadEviction() async throws {
        let gate = AsyncStream.makeStream(of: DeletionWire.Release.self)
        let wire = try makeWire { method, _ in
            if method == "delete" { return .hold(gate.continuation) }
            return .result(Self.reply(2, ["msg_target"]))
        }
        let a = try makeSession("ses_a")
        let b = try makeSession("ses_b")
        let workspace = OCWorkspace(api: wire.api, profile: UUID().uuidString)
        defer { workspace.deactivate() }
        workspace.select(a, clearingUnread: false)
        let old = try #require(workspace.thread)
        let generation = old.messageDeletions.generation
        old.messageDeletions.update(Self.reply(1, []), generation: generation)
        let send = Task { await old.messageDeletions.delete(root: "msg_target", api: wire.api, session: a) }
        var waiting = gate.stream.makeAsyncIterator()
        let received = await waiting.next()
        let release = try #require(received)
        workspace.select(b, clearingUnread: false)
        #expect(old.messageDeletions.generation != generation)
        #expect(workspace.thread?.messageDeletions.recovery == nil)
        workspace.select(a, clearingUnread: false)
        let reopened = try #require(workspace.thread)
        #expect(reopened !== old)
        release.drop()
        await send.value
        await reopened.refreshMessageDeletions()
        #expect(reopened.messageDeletions.undo == nil)
        #expect(reopened.messageDeletions.recovery?.root == "msg_target")
        #expect(reopened.messageDeletions.removedIDs == ["msg_target"])
        #expect(wire.calls.records.filter { $0.0 == "delete" }.count == 1)
    }

    @Test func foregroundReadsTheMissedDeletionWithoutServerConnected() async throws {
        let wire = try makeWire { _, _ in .result(Self.reply(4, ["msg_target"])) }
        let session = try makeSession("ses_foreground")
        let workspace = OCWorkspace(api: wire.api, profile: UUID().uuidString)
        defer { workspace.deactivate() }
        workspace.select(session, clearingUnread: false)
        let thread = try #require(workspace.thread)
        thread.messageDeletions.update(Self.reply(3, []), generation: thread.messageDeletions.generation)
        workspace.enterBackground(requiresVoiceStopControl: false)
        workspace.acceptEvent(["type": .string(OCMessageDeletions.changed), "data": ["sessionID": "ses_foreground"],
                               "location": ["directory": "/tmp/fixture"]])
        #expect(thread.messageDeletions.removedIDs.isEmpty)
        let backgroundGeneration = thread.messageDeletions.generation
        workspace.enterForeground()
        #expect(thread.messageDeletions.generation != backgroundGeneration)
        #expect(thread.messageDeletions.revision == nil)
        // The mounted chat task uses the new generation, not a server.connected event.
        await thread.refreshMessageDeletions()
        #expect(wire.calls.records.map(\.0) == ["list"])
        #expect(thread.messageDeletions.removedIDs == ["msg_target"])
    }

    @Test func aCapturedControlCannotRestoreTheSameRootOnAnotherServer() async throws {
        let a = try makeWire { _, _ in .result(Self.reply(2, ["msg_target"], status: "ok")) }
        let b = try makeWire { _, _ in .result(Self.reply(2, ["msg_target"], status: "ok")) }
        let session = try makeSession("ses_same")
        let first = OCWorkspace(api: a.api, profile: UUID().uuidString)
        let second = OCWorkspace(api: b.api, profile: UUID().uuidString)
        defer { first.deactivate(); second.deactivate() }
        first.select(session, clearingUnread: false)
        second.select(session, clearingUnread: false)
        let old = try #require(first.thread?.messageDeletions)
        let current = try #require(second.thread?.messageDeletions)
        for (state, api) in [(old, a.api), (current, b.api)] {
            state.update(Self.reply(1, []), generation: state.generation)
            await state.delete(root: "msg_target", api: api, session: session)
        }
        let elsewhere = try #require(old.recovery)
        let here = try #require(current.recovery)
        #expect(here.root == elsewhere.root)
        #expect(here.revision == elsewhere.revision)
        #expect(here != elsewhere)
        await current.restore(elsewhere, api: b.api, session: session)
        #expect(b.calls.records.map(\.0) == ["delete"])
        #expect(current.removedIDs == ["msg_target"])
    }
    @Test func watchChatAndCallKeepSeparateVisibilityWhileReadingTheSameSession() async throws {
        let gate = AsyncStream.makeStream(of: DeletionWire.Release.self)
        let requests = Mutex(0)
        let wire = try makeWire { _, _ in
            let count = requests.withLock { value in
                value += 1
                return value
            }
            return count == 1 ? .hold(gate.continuation) : .result(Self.reply(1, ["msg_hidden"]))
        }
        let client = OCSessionClient(api: wire.api)
        let session = try makeSession("ses_watch_chat_and_call")
        let chat = WatchHistoryVisibility()
        let call = WatchHistoryVisibility()
        let opening = Task { try await chat.snapshot(client: client, session: session, requiresFresh: true) }
        var waiting = gate.stream.makeAsyncIterator()
        let pending = try #require(await waiting.next())
        let callMask = try await call.snapshot(client: client, session: session, requiresFresh: true)
        #expect(callMask.confirmed && callMask.removed == ["msg_hidden"])
        pending.succeed(Self.reply(1, ["msg_hidden"]))
        let chatMask = try await opening.value
        #expect(chatMask.confirmed && chatMask.removed == ["msg_hidden"])
    }

    @Test func anOverlappingRefreshDoesNotDiscardVisibilityConfirmedByAnother() async throws {
        let gate = AsyncStream.makeStream(of: DeletionWire.Release.self)
        let requests = Mutex(0)
        let wire = try makeWire { _, _ in
            let count = requests.withLock { value in
                value += 1
                return value
            }
            return count == 1 ? .hold(gate.continuation) : .result(Self.reply(4, ["msg_hidden"]))
        }
        let state = OCMessageDeletions()
        let session = try makeSession("ses_watch_overlap")
        let first = Task { await state.refresh(api: wire.api, session: session) }
        var waiting = gate.stream.makeAsyncIterator()
        let pending = try #require(await waiting.next())
        let second = await state.refresh(api: wire.api, session: session)
        #expect(second == .confirmed)
        pending.drop()
        let firstResult = await first.value
        #expect(firstResult == .confirmed)
        #expect(state.removedIDs == ["msg_hidden"])
    }

    @Test func anOlderStaleReadCannotConfirmANewerFailedRead() async throws {
        let gate = AsyncStream.makeStream(of: DeletionWire.Release.self)
        let wire = try makeWire { _, _ in .hold(gate.continuation) }
        let state = OCMessageDeletions()
        let session = try makeSession("ses_watch_order")
        let older = Task { await state.refresh(api: wire.api, session: session) }
        var waiting = gate.stream.makeAsyncIterator()
        let olderRelease = try #require(await waiting.next())
        let newer = Task { await state.refresh(api: wire.api, session: session) }
        let newerRelease = try #require(await waiting.next())
        olderRelease.succeed(Self.reply(1, []))
        let olderResult = await older.value
        #expect(olderResult == .confirmed)
        newerRelease.drop()
        let newerResult = await newer.value
        #expect(newerResult == .unconfirmed)
    }

    @Test func aNewerUnavailableReadIsNotConfirmedByAnOlderRead() async throws {
        let gate = AsyncStream.makeStream(of: DeletionWire.Release.self)
        let wire = try makeWire { _, _ in .hold(gate.continuation) }
        let state = OCMessageDeletions()
        let session = try makeSession("ses_watch_unavailable")
        let older = Task { await state.refresh(api: wire.api, session: session) }
        var waiting = gate.stream.makeAsyncIterator()
        let olderRelease = try #require(await waiting.next())
        let newer = Task { await state.refresh(api: wire.api, session: session) }
        let newerRelease = try #require(await waiting.next())
        olderRelease.succeed(Self.reply(1, []))
        let olderResult = await older.value
        #expect(olderResult == .confirmed)
        newerRelease.respond(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
        let newerResult = await newer.value
        #expect(newerResult == .unavailable)
    }

    @Test func nonProseMessagesUseTheirExistingActionSurfaces() throws {
        let file = try OCMessage(raw: ["id": "msg_file", "type": "user",
            "files": [["name": "test.txt", "mime": "text/plain", "uri": "data:text/plain,fixture"]]])
        let pastes = [OCPastedText("A long paste")]
        let paste = try OCMessage(raw: ["id": "msg_paste", "type": "user", "text": .string(OCSentText.prompt("", pastes: pastes, replyTo: nil)),
            "metadata": [OCSentText.pastesKey: OCSentText.metadata(pastes)]])
        let tool = try OCMessage(raw: ["id": "msg_tool", "type": "assistant", "content": [["type": "tool", "name": "read"]]])
        #expect(file.deleteMenuSurface == .attachment)
        #expect(paste.deleteMenuSurface == .paste)
        #expect(tool.deleteMenuSurface == .activity)
    }

    private func makeSession(_ id: String) throws -> OCSession {
        try OCSession(raw: ["id": .string(id), "location": ["directory": "/tmp/fixture"]])
    }

    nonisolated private static func reply(_ revision: Int, _ roots: [String], status: String? = nil) -> OCValue {
        var reply: OCValue = ["available": true, "revision": .number(Decimal(revision)),
                              "removedIDs": .array(roots.map(OCValue.string)), "rootIDs": .array(roots.map(OCValue.string))]
        if let status { reply["status"] = .string(status) }
        return reply
    }

    private func makeWire(_ respond: @escaping @Sendable (String, OCValue) -> DeletionWire.Reply) throws
        -> (api: OCAPI, calls: DeletionWire.Calls) {
        let host = UUID().uuidString.lowercased() + ".fixture.invalid"
        let calls = DeletionWire.Calls()
        DeletionWire.fixtures.withLock { $0[host] = (calls, respond) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeletionWire.self]
        return (try OCAPI(baseURL: #require(URL(string: "https://" + host)), token: "fixture",
                          transport: URLSession(configuration: config)), calls)
    }
}

private final class DeletionWire: URLProtocol {
    final class Calls: Sendable {
        private let log = Mutex<[(String, OCValue)]>([])
        var records: [(String, OCValue)] { log.withLock { $0 } }
        func record(_ item: (String, OCValue)) { log.withLock { $0.append(item) } }
    }
    struct Release: @unchecked Sendable {
        let wire: DeletionWire
        func drop() { wire.client?.urlProtocol(wire, didFailWithError: URLError(.networkConnectionLost)) }
        func succeed(_ output: OCValue) {
            guard let url = wire.request.url else { return drop() }
            wire.send(["output": output], status: 200, url: url)
        }
        func respond(_ status: Int, _ value: OCValue) {
            guard let url = wire.request.url else { return drop() }
            wire.send(value, status: status, url: url)
        }
    }
    enum Reply: Sendable {
        case json(Int, OCValue), result(OCValue), dropped, hold(AsyncStream<Release>.Continuation)
    }
    static let fixtures = Mutex<[String: (Calls, @Sendable (String, OCValue) -> Reply)]>([:])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, let fixture = Self.fixtures.withLock({ $0[host] }),
              url.path.hasPrefix("/api/rpc/unbound.message-delete/")
                || (request.httpMethod == "GET" && [
                    "/api/session/ses_unopened_worker", "/api/session/ses_moved_watch", "/api/session/ses_held_watch",
                ].contains(url.path)) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let method = url.lastPathComponent
        let input = (body().flatMap { try? JSONDecoder().decode(OCValue.self, from: $0) })?["input"] ?? .null
        fixture.0.record((method, input))
        switch fixture.1(method, input) {
        case let .json(status, result): send(result, status: status, url: url)
        case let .result(output): send(["output": output], status: 200, url: url)
        case .dropped: Release(wire: self).drop()
        case let .hold(gate): gate.yield(Release(wire: self))
        }
    }

    private func send(_ value: OCValue, status: Int, url: URL) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil),
              let bytes = try? JSONEncoder().encode(value) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func body() -> Data? {
        if let bytes = request.httpBody { return bytes }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

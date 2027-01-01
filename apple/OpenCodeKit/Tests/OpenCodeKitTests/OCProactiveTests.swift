import Combine
import Foundation
import Testing
import os
@testable import OpenCodeKit

@Suite("OCProactive")
struct OCProactiveTests {
    @Test("Everything merges multiple project overviews with channel attribution and deduplicates")
    func mergeMultipleProjects() {
        let sugA: OCValue = [
            "id": "sug_aaa",
            "projectDirectory": "/tmp/proj_a",
            "channelID": "ses_a",
            "channelTitle": "App",
            "title": "Fix login flake",
            "detail": "From todo",
            "evidence": "todowrite",
            "sourceKind": "todo_item",
            "actionPrompt": "Fix it",
            "childSessionID": "ses_11111111111111111111111111",
            "promptMessageID": "msg_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "status": "open",
            "updatedAt": 1700000002000
        ]
        let sugB: OCValue = [
            "id": "sug_aaa",
            "projectDirectory": "/tmp/proj_b",
            "channelID": "ses_b",
            "channelTitle": "Backend",
            "title": "Add index",
            "detail": "From vcs",
            "evidence": "vcs.status",
            "sourceKind": "vcs_dirty",
            "actionPrompt": "Review",
            "childSessionID": "ses_22222222222222222222222222",
            "promptMessageID": "msg_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "status": "open",
            "updatedAt": 1700000003000
        ]
        let ovA = OCProactive.ProjectOverview(
            directory: "/tmp/proj_a",
            settings: .init(revision: 1, proactiveModel: OCModelReference(providerID: "local", modelID: "muse")),
            stateHash: "h1",
            lastCheckedAt: Date(timeIntervalSince1970: 100),
            morningBrief: [OCProactive.BriefItem(["id": "b1", "title": "Decision A", "channelID": "ses_a", "channelTitle": "App", "updatedAt": 1700000001000], directory: "/tmp/proj_a")!],
            suggestions: [OCProactive.Suggestion(sugA, fallbackDirectory: "/tmp/proj_a")!]
        )
        let ovB = OCProactive.ProjectOverview(
            directory: "/tmp/proj_b",
            settings: .init(revision: 2, proactiveModel: nil),
            stateHash: "h2",
            lastCheckedAt: Date(timeIntervalSince1970: 200),
            morningBrief: [OCProactive.BriefItem(["id": "b1", "title": "Decision B", "channelID": "ses_b", "channelTitle": "Backend", "updatedAt": 1700000004000], directory: "/tmp/proj_b")!],
            suggestions: [OCProactive.Suggestion(sugB, fallbackDirectory: "/tmp/proj_b")!]
        )
        var ranked = sugA
        ranked["rank"] = 2
        let ovRanked = OCProactive.ProjectOverview(directory: "/tmp/proj_a", settings: .init(), stateHash: "h1", lastCheckedAt: nil,
                                                   morningBrief: [], suggestions: [OCProactive.Suggestion(ranked, fallbackDirectory: "/tmp/proj_a")!])
        #expect(OCProactiveClient.merge([ovB, ovRanked]).suggestions.first?.channelTitle == "App")

        let combined = OCProactiveClient.merge([ovA, ovB, ovA], orderedDirectories: ["/tmp/proj_b", "/tmp/proj_a"])
        #expect(combined.morningBrief.count == 2)
        #expect(combined.suggestions.count == 2)
        #expect(combined.suggestions.first?.channelTitle == "Backend")
        #expect(combined.suggestions.last?.channelTitle == "App")
        #expect(combined.lastCheckedAt == Date(timeIntervalSince1970: 200))
        // Deterministic ordering and strict per-directory settings lookup
        #expect(combined.orderedDirectories == ["/tmp/proj_b", "/tmp/proj_a"])
        #expect(combined.overview(for: "/tmp/proj_a")?.settings.proactiveModel?.modelID == "muse")
        #expect(combined.overview(for: "/tmp/proj_b")?.settings.proactiveModel == nil)
        #expect(combined.overview(for: "/tmp/proj_b")?.settings.revision == 2)
        #expect(combined.overview(for: "/tmp/proj_a")?.settings.revision == 1)
    }

    @Test("Workspace refreshes check-ins on proposal and catalog changes",
          arguments: ["rpc.unbound.proactive.updated", "plugin.updated", "config.updated"])
    @MainActor
    func workspaceBumpsProactiveRevisionOnSSE(kind: String) async throws {
        let api = try OCAPI(baseURL: URL(string: "http://127.0.0.1:9")!, token: "test")
        let workspace = OCWorkspace(api: api, profile: "proactive-sse-test")
        let before = workspace.proactiveRevision
        workspace.acceptEvent([
            "type": .string(kind),
            "data": ["directory": "/tmp/proj_a", "reason": "proposal", "timestamp": 1700000000000]
        ])
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while workspace.proactiveRevision == before && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(workspace.proactiveRevision > before)
    }

    @Test("OCJSONDocument preserves JSONC comments when adding and removing file tarball plugin")
    func jsoncCommentsPreservedOnFileTarballInstallAndRemove() throws {
        let original = """
        // header comment
        {
          /* block comment */
          "plugins": [
            // existing plugin note
            "existing@1.0.0"
          ],
          // trailing model comment
          "model": "cloud/frontier"
        }
        """
        let spec = "file:/tmp/unbound-opencode-proactive-0.1.0.tgz"
        let installedData = try OCJSONDocument(Data(original.utf8)).appending(.string(spec), to: ["plugins"])
        let installed = String(decoding: installedData, as: UTF8.self)
        #expect(installed.contains("// header comment"))
        #expect(installed.contains("/* block comment */"))
        #expect(installed.contains("// existing plugin note"))
        #expect(installed.contains("// trailing model comment"))
        #expect(installed.contains(spec))

        let removedData = try OCJSONDocument(installedData).removing(.string(spec), from: ["plugins"])
        let after = String(decoding: removedData, as: UTF8.self)
        #expect(after.contains("// header comment"))
        #expect(after.contains("/* block comment */"))
        #expect(after.contains("// existing plugin note"))
        #expect(after.contains("// trailing model comment"))
        #expect(!after.contains(spec))
        #expect(after.contains("existing@1.0.0"))
    }

    @Test("BriefItem names the model that wrote it")
    func modelPickerSynthesisDecoding() throws {
        let brief = OCProactive.BriefItem([
            "id": "brief_summary",
            "kind": "summary",
            "title": "Morning brief",
            "detail": "Synthesized summary",
            "synthesizedModel": "local/muse",
            "updatedAt": 1700000005000
        ], directory: "/tmp/proj_a")
        #expect(brief?.synthesizedModel == "local/muse")
    }

    @Test("Unavailable plugin returns .unavailable cleanly")
    func unavailableFallback() async throws {
        final class UnavailableProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let client, let url = request.url else { return }
                let inventory = url.path == "/api/plugin"
                let resp = HTTPURLResponse(url: url, statusCode: inventory ? 200 : 400,
                                           httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                let body = inventory ? #"{"location":{"directory":"/tmp/proj_a"},"data":[]}"#
                    : #"{"_tag":"RpcError","type":"rpc.unavailable","message":"RPC is unavailable: unbound.proactive"}"#
                let data = Data(body.utf8)
                client.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(self, didLoad: data)
                client.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [UnavailableProtocol.self]
        let api = try OCAPI(baseURL: URL(string: "http://127.0.0.1:9")!, token: "test", transport: URLSession(configuration: cfg))
        let client = OCProactiveClient(api: api)
        let state = await client.combinedOverview(directories: ["/tmp/proj_a"], channelID: nil)
        #expect(state == .unavailable)
    }

    @Test("A cold plugin retries its first overview after the inventory confirms activation")
    func coldPlugin() async throws {
        final class ColdProtocol: URLProtocol {
            private static let count = OSAllocatedUnfairLock(initialState: 0)

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let client, let url = request.url else { return }
                let code: Int
                let body: String
                if url.path == "/api/plugin" {
                    code = 200
                    body = #"{"location":{"directory":"/app"},"data":[{"id":"unbound.proactive","state":{"status":"active"}}]}"#
                } else if url.path == "/api/rpc/unbound.proactive/getOverview" {
                    let attempt = Self.count.withLock { value in
                        value += 1
                        return value
                    }
                    if attempt == 1 {
                        code = 400
                        body = #"{"_tag":"RpcError","type":"rpc.unavailable"}"#
                    } else {
                        code = 200
                        body = #"{"output":{"stateHash":"s","directory":"/app","channelID":"root","suggestions":[],"morningBrief":[],"recentOnly":true}}"#
                    }
                } else {
                    code = 400
                    body = #"{"_tag":"RpcError","type":"rpc.invalid_input"}"#
                }
                let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1",
                                               headerFields: ["Content-Type": "application/json"])!
                client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(self, didLoad: Data(body.utf8))
                client.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ColdProtocol.self]
        let api = try OCAPI(baseURL: URL(string: "http://127.0.0.1:9")!, token: "test",
                            transport: URLSession(configuration: config))
        let client = OCProactiveClient(api: api)
        let result = await client.combinedOverview(directories: ["/app", "/app"], channelID: "root")
        guard case .available(let report) = result else {
            Issue.record("A plugin that is still loading should recover on the first check.")
            return
        }
        #expect(report.orderedDirectories == ["/app"])
        #expect(report.recentOnly)
        #expect(!report.incomplete)
        do {
            _ = try await api.send("POST", "/api/rpc/unbound.proactive/unrecognized", body: [:])
            Issue.record("Other RPC errors must propagate.")
        } catch let error as OCError {
            #expect(error.status == 400 && !error.rpcUnavailable)
        }
        let mismatch = await client.combinedOverview(directories: ["/other"], channelID: "root")
        #expect(mismatch == .failed)
    }

    @Test("Only a timestamp can change while reviewing a suggestion for Start")
    func reviewTracksIntent() throws {
        var raw: OCValue = [
            "id": "s1", "channelID": "root", "title": "Review the release",
            "childSessionID": "child", "promptMessageID": "prompt", "status": "open",
            "updatedAt": 1, "actionPrompt": "Review Notes.md"
        ]
        func decode(_ value: OCValue) -> OCProactive.Suggestion? {
            OCProactive.Suggestion(value, fallbackDirectory: "/project")
        }
        let reviewed = try #require(decode(raw))
        raw["updatedAt"] = 2
        #expect(decode(raw)?.canStart(from: reviewed) == true)
        for key in ["channelID", "projectDirectory", "promptMessageID", "childSessionID", "actionPrompt", "evidence"] {
            var changed = raw
            changed[key] = "changed"
            #expect(decode(changed)?.canStart(from: reviewed) == false)
        }
        // Only a plugin that sends the editable text accepts a changed one.
        #expect(OCProposedTask(reviewed, originID: "root").canEdit == false)
        var editable = raw
        editable["prompt"] = "Notes.md"
        let card = try #require(decode(editable))
        #expect(card.canStart(from: reviewed) == false)
        #expect(OCProposedTask(card, originID: "root").canEdit)
        #expect(OCProposedTask(card, originID: "root").prompt == "Notes.md")
        raw["status"] = "snoozed"
        #expect(decode(raw)?.canStart(from: reviewed) == false)
        raw["status"] = "unexpected"
        #expect(decode(raw) == nil)
    }

    @Test("Multiple task quick actions on one reply keep separate draft keys and one shared receipt")
    func replyTaskProposalIDsAreDistinct() throws {
        let message = try OCMessage(raw: ["id": "msg_reply", "type": "assistant"])
        let channel = try OCSession(raw: ["id": "ses_root", "title": "App", "location": ["directory": "/tmp/proj_a"]])
        let firstAction = OCReplyFollowUp(label: "Write tests", request: "Write unit tests.", kind: .task)
        let secondAction = OCReplyFollowUp(label: "Update docs", request: "Update the guide.", kind: .task)
        let first = try #require(OCProposedTask(reply: firstAction, to: message, in: channel))
        let second = try #require(OCProposedTask(reply: secondAction, to: message, in: channel))
        #expect(first.id != second.id)
        guard case .reply(_, _, let launchA) = first.source,
              case .reply(_, _, let launchB) = second.source else {
            Issue.record("Expected reply task proposals.")
            return
        }
        #expect(launchA.messageID == launchB.messageID)
        #expect(launchA.sessionID == launchB.sessionID)
    }

    @Test("Proposals only close immediately when started inside the active conversation")
    @MainActor
    func startsInPlaceOnlyInsideTheActiveConversation() {
        #expect(OCProposalController.startsInPlace(place: .chat, channelID: "ses_a", activeID: "ses_a"))
        #expect(OCProposalController.startsInPlace(place: .reply, channelID: "ses_a", activeID: "ses_a"))
        #expect(!OCProposalController.startsInPlace(place: .suggestions, channelID: "ses_a", activeID: "ses_a"))
        #expect(!OCProposalController.startsInPlace(place: .brief, channelID: "ses_a", activeID: "ses_a"))
        #expect(!OCProposalController.startsInPlace(place: .chat, channelID: "ses_a", activeID: "ses_b"))
        #expect(!OCProposalController.startsInPlace(place: .reply, channelID: "ses_a", activeID: nil))
    }

    @Test("Snoozing and hiding keep edited instructions for the same request")
    @MainActor
    func keepsEditedSuggestionInstructionsAfterSnoozingAndHiding() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuggestionDraftProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://suggestion-draft.invalid")), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "suggestion-draft-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        let channel = try OCSession(raw: ["id": "ses_root", "title": "App", "location": ["directory": "/app"]])
        workspace.isOnline = true
        workspace.sessions = [channel]
        workspace.selected = channel
        workspace.thread = OCThread(client: workspace.client, session: channel, profile: workspace.profile)

        var raw = SuggestionDraftProtocol.suggestion
        let card = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        let proposal = OCProposedTask(card, originID: channel.id)
        let controller = workspace.proposals
        controller.show(proposal, in: .suggestions)
        controller.text = "Review only the install instructions."
        await controller.perform(OCSnooze.tomorrow.action(), proposal: proposal, in: workspace)
        try #require(controller.issue == nil)
        try #require(controller.selected == nil)

        raw["updatedAt"] = 2
        let returned = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        let reopened = OCProposedTask(returned, originID: channel.id)
        controller.show(reopened, in: .suggestions)
        #expect(controller.text == "Review only the install instructions.")

        controller.close()
        controller.hid(returned)
        controller.show(reopened, in: .suggestions)
        #expect(controller.text == "Review only the install instructions.")
    }

    @Test("Only a matching delivered prompt clears edited instructions",
          arguments: ["started", "shared", "matching", "tagged", "unedited"])
    @MainActor
    func clearsOnlyDeliveredSuggestionDraft(_ start: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuggestionDraftProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let url = try #require(URL(string: "https://\(start).suggestion-draft.invalid"))
        let api = try OCAPI(baseURL: url, token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "suggestion-draft-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.isOnline = true
        let card = try #require(OCProactive.Suggestion(SuggestionDraftProtocol.suggestion, fallbackDirectory: "/app"))
        let proposal = OCProposedTask(card, originID: card.channelID)
        let controller = workspace.proposals
        let edit = start == "tagged"
            ? "Review only the <SuGgEsTiOn>setup</suggestion> instructions."
            : SuggestionDraftProtocol.edit
        controller.show(proposal, in: .suggestions)
        controller.text = edit
        controller.close()
        let started = await workspace.start(card, prompt: start == "unedited" ? nil : edit)
        try #require(started)
        #expect(workspace.starts.all.first?.id == card.childSessionID)
        controller.show(proposal, in: .suggestions)
        #expect(controller.text == (start == "matching" || start == "tagged" ? proposal.prompt : edit))
    }

    @Test("A confirmed Hide or Snooze survives failed and older chat and brief reads", .timeLimit(.minutes(1)),
          arguments: ["hide", "snooze"])
    @MainActor
    func removesConfirmedCardFromChatAndBrief(_ action: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuggestionDraftProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let host = "\(action).suggestion-draft.invalid"
        let api = try OCAPI(baseURL: #require(URL(string: "https://\(host)")), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "suggestion-cache-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        let channel = try OCSession(raw: ["id": "ses_root", "title": "App", "location": ["directory": "/app"]])
        workspace.isOnline = true
        workspace.sessions = [channel]
        workspace.selected = channel
        workspace.thread = OCThread(client: workspace.client, session: channel, profile: workspace.profile)

        let suggestions = workspace.suggestions
        await suggestions.read(channel, workspace)
        await suggestions.readBrief(["/app"], workspace)
        let card = try #require(suggestions.cards(in: channel).first)
        try #require(suggestions.brief == [card])

        let (responses, hold) = AsyncStream<SuggestionDraftProtocol.HeldOverview>.makeStream()
        let modes = SuggestionDraftProtocol.overviewModes
        modes.withLock { $0[host] = .hold(hold) }
        defer {
            modes.withLock { $0[host] = nil }
            hold.finish()
        }
        let oldChat = Task { await suggestions.read(channel, workspace) }
        let oldBrief = Task { await suggestions.readBrief(["/app"], workspace) }
        defer { oldChat.cancel(); oldBrief.cancel() }
        var replies = responses.makeAsyncIterator()
        let first = try #require(await replies.next())
        let second = try #require(await replies.next())
        modes.withLock { $0[host] = nil }

        let proposal = OCProposedTask(card, originID: channel.id)
        let controller = workspace.proposals
        controller.show(proposal, in: action == "hide" ? .chat : .brief)
        await controller.perform(action == "hide" ? .hide : OCSnooze.tomorrow.action(), proposal: proposal, in: workspace)
        #expect(controller.issue == nil)
        #expect(controller.selected == nil)
        #expect(suggestions.cards(in: channel).isEmpty)
        #expect(suggestions.brief.isEmpty)

        modes.withLock { $0[host] = .fail }
        await suggestions.read(channel, workspace)
        await suggestions.readBrief(["/app"], workspace)
        first.release()
        second.release()
        await oldChat.value
        await oldBrief.value
        #expect(suggestions.cards(in: channel).isEmpty)
        #expect(suggestions.brief.isEmpty)
        #expect(suggestions.briefIncomplete)
    }

    @Test("The workspace wakes the earliest snooze even in another channel")
    @MainActor
    func schedulesConfirmedSnooze() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuggestionDraftProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://wake.suggestion-draft.invalid")), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "suggestion-snooze-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.isOnline = true
        workspace.selected = try OCSession(raw: ["id": "ses_root", "title": "App", "location": ["directory": "/app"]])
        let card = try #require(OCProactive.Suggestion(SuggestionDraftProtocol.suggestion, fallbackDirectory: "/app"))
        let other = try #require(OCProactive.Suggestion(SuggestionDraftProtocol.notesSuggestion, fallbackDirectory: "/notes"))
        let suggestions = workspace.suggestions
        let before = Date.now
        try await suggestions.change(card, .snooze(until: before.addingTimeInterval(10_800)), workspace)
        let later = try #require(suggestions.nextSnooze)
        #expect(later >= before.addingTimeInterval(10_800))
        #expect(later <= Date.now.addingTimeInterval(10_800))
        try await suggestions.change(other, .snooze(until: .now), workspace)
        let deadline = try #require(suggestions.nextSnooze)
        try #require(deadline < later)
        let revision = workspace.proactiveRevision
        await suggestions.finishSnoozes(at: deadline, in: workspace)
        #expect(workspace.proactiveRevision == revision + 1)
        #expect(suggestions.nextSnooze == later)
        await suggestions.finishSnoozes(at: deadline, in: workspace)
        #expect(workspace.proactiveRevision == revision + 1)
    }

    @Test("A failed first read and an incomplete overview both offer a retry")
    func suggestionReadIssues() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuggestionDraftProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://suggestion-draft.invalid")), token: "fixture", transport: transport)
        let client = OCProactiveClient(api: api)
        let first = await client.combinedOverview(directories: ["/other"], channelID: nil)
        #expect(first == .failed)
        #expect(first.readIssue == "Couldn’t update suggestions. Try again.")
        let partial = await client.combinedOverview(directories: ["/app", "/other"], channelID: nil)
        guard case .available(let overview) = partial else {
            Issue.record("Expected the suggestions from the project that answered.")
            return
        }
        #expect(overview.suggestions.count == 1)
        #expect(overview.incomplete)
        #expect(partial.readIssue == "Some suggestions are missing. Try again.")
        let complete = await client.combinedOverview(directories: ["/app"], channelID: nil)
        #expect(complete.readIssue == nil)
    }

    @Test("A confirmed action removes only its open card from the cached overview")
    func removesConfirmedCardWithoutAnotherRead() throws {
        var raw = SuggestionDraftProtocol.suggestion
        let card = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        raw["channelID"] = "ses_other"
        let other = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        let project = OCProactive.ProjectOverview(directory: "/app", settings: .init(), stateHash: "review",
                                                   lastCheckedAt: nil, morningBrief: [], suggestions: [card, other])
        var overview = OCProactiveClient.merge([project])
        overview.incomplete = true
        var cached = OCProactive.LoadState.available(overview)

        cached.removeConfirmed(card)

        guard case .available(let remaining) = cached else {
            Issue.record("Expected to keep the cached overview.")
            return
        }
        #expect(remaining.suggestions == [other])
        #expect(remaining.overview(for: "/app")?.suggestions == [other])
        #expect(remaining.incomplete)
    }

    @Test("A confirmed Hide or Snooze removes the cached Tasks card without another read",
          arguments: ["hide", "snooze"])
    @MainActor
    func removesCachedTasksCardOnConfirmation(_ action: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuggestionDraftProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let url = try #require(URL(string: "https://\(action).tasks.suggestion-draft.invalid"))
        let api = try OCAPI(baseURL: url, token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "suggestion-cache-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        workspace.isOnline = true

        var cached = await OCProactiveClient(api: api).combinedOverview(directories: ["/app"], channelID: nil)
        guard case .available(let overview) = cached else {
            Issue.record("Expected to load the Tasks overview.")
            return
        }
        let card = try #require(overview.suggestions.first)
        let changes = workspace.suggestions.confirmedChanges.sink { cached.removeConfirmed($0) }
        defer { changes.cancel() }

        try await workspace.suggestions.change(card, action == "hide" ? .hide : OCSnooze.tomorrow.action(), workspace)

        guard case .available(let remaining) = cached else {
            Issue.record("Expected to keep the Tasks overview.")
            return
        }
        #expect(remaining.suggestions.isEmpty)
        #expect(remaining.overview(for: "/app")?.suggestions.isEmpty == true)
    }

    @Test("Tasks opens cached requests while offline or waiting for a fresh read")
    @MainActor
    func reviewsCachedTaskSuggestion() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://suggestion-draft.invalid")), token: "fixture")
        let workspace = OCWorkspace(api: api, profile: "suggestion-review-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        let channel = try OCSession(raw: ["id": "ses_root", "title": "App", "location": ["directory": "/app"]])
        workspace.sessions = [channel]
        workspace.selected = channel
        workspace.thread = OCThread(client: workspace.client, session: channel, profile: workspace.profile)
        let card = try #require(OCProactive.Suggestion(SuggestionDraftProtocol.suggestion, fallbackDirectory: "/app"))
        let board = OCProactiveSectionView(workspace: workspace, channels: [channel], selectedChannel: channel,
                                           channelID: channel.id, refreshRevision: 0, onStarted: {})
        board.review(card)
        let proposal = try #require(workspace.proposals.opened(card, in: .suggestions))
        let offline = OCProposalCard(workspace: workspace, proposal: proposal)
        #expect(!offline.canStart)
        #expect(offline.issue == "Reconnect to start this task.")
        workspace.proposals.close()
        workspace.isOnline = true
        board.review(card)
        #expect(workspace.proposals.opened(card, in: .suggestions) == proposal)
        let stale = OCProposalCard(workspace: workspace, proposal: proposal, needsRefresh: true)
        #expect(!stale.canStart)
        #expect(stale.issue == "Refresh suggestions to make changes.")
        #expect(OCProposalCard(workspace: workspace, proposal: proposal).canStart)
    }

    @Test("Closing an inline suggestion keeps its draft and cannot close another card")
    @MainActor func closeInlineSuggestionKeepsItsDraft() throws {
        let controller = OCProposalController()
        let first = try #require(OCProactive.Suggestion(SuggestionDraftProtocol.suggestion, fallbackDirectory: "/app"))
        var raw = SuggestionDraftProtocol.suggestion
        raw["id"] = "other"
        let second = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        let opened = OCProposedTask(first, originID: first.channelID)
        controller.show(opened, in: .chat)
        controller.text = SuggestionDraftProtocol.edit
        controller.closeInlineSuggestion(second)
        #expect(controller.opened(first, in: .chat) == opened)
        controller.closeInlineSuggestion(first)
        #expect(controller.opened(first, in: .chat) == nil)
        let other = OCProposedTask(second, originID: second.channelID)
        controller.show(other, in: .chat)
        #expect(controller.text == other.prompt)
        controller.show(opened, in: .chat)
        #expect(controller.text == SuggestionDraftProtocol.edit)
    }

    @Test("Proposals in the brief, Tasks and a reply close where they opened and keep their draft")
    @MainActor func closeSuggestionKeepsItsDraftEverywhere() throws {
        let controller = OCProposalController()
        let first = try #require(OCProactive.Suggestion(SuggestionDraftProtocol.suggestion, fallbackDirectory: "/app"))
        var raw = SuggestionDraftProtocol.suggestion
        raw["id"] = "other"
        let second = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        let opened = OCProposedTask(first, originID: first.channelID)
        let other = OCProposedTask(second, originID: second.channelID)
        for place in [OCProposalController.Place.brief, .suggestions] {
            controller.show(opened, in: place)
            controller.text = SuggestionDraftProtocol.edit
            controller.close(other, in: place)
            controller.close(opened, in: place == .brief ? .suggestions : .brief)
            #expect(controller.opened(first, in: place) == opened)
            controller.close(opened, in: place)
            #expect(controller.opened(first, in: place) == nil)
            controller.show(other, in: place)
            #expect(controller.text == other.prompt)
            controller.show(opened, in: place)
            #expect(controller.text == SuggestionDraftProtocol.edit)
        }
        let message = try OCMessage(raw: ["id": "msg_reply", "type": "assistant"])
        let channel = try OCSession(raw: ["id": "ses_root", "title": "App", "location": ["directory": "/app"]])
        let action = OCReplyFollowUp(label: "Review the draft", request: "Review the draft in a separate task.", kind: .task)
        let reply = try #require(OCProposedTask(reply: action, to: message, in: channel))
        controller.show(reply, in: .reply)
        controller.text = "Edited reply task"
        controller.close(opened, in: .reply)
        controller.close(reply, in: .suggestions)
        #expect(controller.opened(replyTo: message.id) == reply)
        controller.close(reply, in: .reply)
        #expect(controller.opened(replyTo: message.id) == nil)
        controller.show(reply, in: .reply)
        #expect(controller.text == "Edited reply task")
    }

    @Test("A card stays open while its start is running", .timeLimit(.minutes(1)))
    @MainActor func closingWaitsForStart() async throws {
        let host = "heldstart.suggestion-draft.invalid"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SuggestionDraftProtocol.self]
        let transport = URLSession(configuration: configuration)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://\(host)")), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "held-start-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        let channel = try OCSession(raw: ["id": "ses_root", "title": "App", "location": ["directory": "/app"]])
        workspace.isOnline = true
        workspace.sessions = [channel]
        workspace.selected = channel
        workspace.thread = OCThread(client: workspace.client, session: channel, profile: workspace.profile)
        let card = try #require(OCProactive.Suggestion(SuggestionDraftProtocol.suggestion, fallbackDirectory: "/app"))
        let proposal = OCProposedTask(card, originID: channel.id)
        let controller = workspace.proposals
        controller.show(proposal, in: .suggestions)
        let (requests, hold) = AsyncStream<SuggestionDraftProtocol.HeldStart>.makeStream()
        SuggestionDraftProtocol.startModes.withLock { $0[host] = hold }
        defer {
            SuggestionDraftProtocol.startModes.withLock { $0[host] = nil }
            hold.finish()
        }
        let start = Task { await controller.perform(.start, proposal: proposal, in: workspace) }
        var iterator = requests.makeAsyncIterator()
        let held = try #require(await iterator.next())
        #expect(controller.busy)
        controller.close(proposal, in: .suggestions)
        #expect(controller.opened(card, in: .suggestions) == proposal)
        held.release()
        await start.value
        #expect(!controller.busy)
        #expect(controller.selected == nil)
    }

    @Test("A revised suggestion needs a new review and keeps the earlier draft")
    @MainActor
    func revisedSuggestionKeepsItsDraftWithTheReviewedRequest() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://suggestion-draft.invalid")), token: "fixture")
        let workspace = OCWorkspace(api: api, profile: "suggestion-review-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        let channel = try OCSession(raw: ["id": "ses_root", "title": "App", "location": ["directory": "/app"]])
        workspace.isOnline = true
        workspace.sessions = [channel]
        workspace.selected = channel
        workspace.thread = OCThread(client: workspace.client, session: channel, profile: workspace.profile)
        let board = OCProactiveSectionView(workspace: workspace, channels: [channel], selectedChannel: channel,
                                           channelID: channel.id, refreshRevision: 0, onStarted: {})
        var raw = SuggestionDraftProtocol.suggestion
        raw["sourceKind"] = "model_proposal"
        let card = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        board.review(card)
        let controller = workspace.proposals
        let reviewed = try #require(controller.opened(card, in: .suggestions))
        controller.text = SuggestionDraftProtocol.edit

        raw["updatedAt"] = 2
        let refreshed = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        #expect(OCProposalCard(workspace: workspace, proposal: reviewed, currentSuggestion: refreshed).canStart)

        raw["actionPrompt"] = "Review the updated guide. Ask before sharing."
        raw["prompt"] = "Review the updated guide."
        let revised = try #require(OCProactive.Suggestion(raw, fallbackDirectory: "/app"))
        let stale = OCProposalCard(workspace: workspace, proposal: reviewed, currentSuggestion: revised)
        #expect(controller.opened(revised, in: .suggestions) == reviewed)
        #expect(!stale.canStart)
        #expect(stale.issue == "This suggestion has changed. Close it to see the latest version.")
        #expect(controller.text == SuggestionDraftProtocol.edit)

        controller.close()
        board.review(revised)
        let reopened = try #require(controller.opened(revised, in: .suggestions))
        #expect(OCProposalCard(workspace: workspace, proposal: reopened, currentSuggestion: revised).canStart)
        #expect(controller.text == "Review the updated guide.")
        #expect(controller.earlierDrafts(for: reopened) == [SuggestionDraftProtocol.edit])
        controller.clearDraft(for: revised, matching: SuggestionDraftProtocol.edit)
        #expect(controller.earlierDrafts(for: reopened) == [SuggestionDraftProtocol.edit])
    }

    @Test("Settings parse arbitrary local or cloud model and nil default")
    func modelSettingsParsing() {
        let local = OCProactive.Settings(["revision": 3, "proactiveModel": ["providerID": "local", "id": "muse"]])
        #expect(local.revision == 3)
        #expect(local.proactiveModel?.providerID == "local")
        #expect(local.proactiveModel?.modelID == "muse")

        let followDefault = OCProactive.Settings(["revision": 4, "proactiveModel": .null])
        #expect(followDefault.revision == 4)
        #expect(followDefault.proactiveModel == nil)
    }
}

private final class SuggestionDraftProtocol: URLProtocol {
    struct HeldOverview: @unchecked Sendable {
        let source: SuggestionDraftProtocol
        let url: URL
        let body: OCValue
        func release() { source.reply(body, at: url) }
    }

    struct HeldStart: @unchecked Sendable {
        let source: SuggestionDraftProtocol
        let url: URL
        let body: OCValue
        func release() { source.reply(body, at: url) }
    }

    static let startModes = OSAllocatedUnfairLock(initialState: [String: AsyncStream<HeldStart>.Continuation]())

    enum OverviewMode: Sendable {
        case hold(AsyncStream<HeldOverview>.Continuation)
        case fail
    }

    static let overviewModes = OSAllocatedUnfairLock(initialState: [String: OverviewMode]())
    static let edit = "Review only the setup instructions."
    private static let prefix = "Read the source again first.\n<suggestion>\n"
    private static let suffix = "\n</suggestion>\nAsk before sharing."
    static let suggestion: OCValue = [
        "id": "review", "projectDirectory": "/app", "channelID": "ses_root", "title": "Review the guide",
        "sourceKind": "background", "actionPrompt": .string(prefix + "Review the whole guide." + suffix),
        "prompt": "Review the whole guide.", "childSessionID": "ses_child", "promptMessageID": "msg_review",
        "status": "open", "updatedAt": 1,
    ]
    static var notesSuggestion: OCValue {
        var card = suggestion
        card["projectDirectory"] = "/notes"
        card["channelID"] = "ses_notes"
        return card
    }

    override static func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return host == "suggestion-draft.invalid" || host.hasSuffix(".suggestion-draft.invalid")
    }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let client, let url = request.url, let host = url.host else { return }
        let start = host.split(separator: ".").first
        let directory = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value
        let notes = start == "wake" && directory == "/notes"
        let body: OCValue
        switch url.path {
        case "/api/rpc/unbound.proactive/getOverview", "/api/rpc/unbound.proactive/getDailyBrief":
            guard directory == "/app" || notes else {
                client.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            var card = notes ? Self.notesSuggestion : Self.suggestion
            if start == "started" { card["status"] = "started" }
            body = ["output": ["stateHash": "review", "directory": card["projectDirectory"], "channelID": card["channelID"],
                               "suggestions": .array([card]), "morningBrief": []]]
            switch Self.overviewModes.withLock({ $0[host] }) {
            case .hold(let hold):
                hold.yield(HeldOverview(source: self, url: url, body: body))
                return
            case .fail:
                client.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            case nil: break
            }
        case "/api/rpc/unbound.proactive/actOnSuggestion":
            var card = notes ? Self.notesSuggestion : Self.suggestion
            card["status"] = start == "hide" ? "dismissed" : "snoozed"
            card["updatedAt"] = 2_000
            card["snoozedUntil"] = notes ? 2_001 : 10_802_000
            body = ["output": ["ok": true, "card": card]]
        case "/api/rpc/unbound.proactive/startSuggestion":
            body = ["output": ["ok": true, "alreadyStarted": .bool(start == "started"),
                               "childSessionID": "ses_child", "promptMessageID": "msg_review", "parentID": "ses_root"]]
            if start == "heldstart", let hold = Self.startModes.withLock({ $0[host] }) {
                hold.yield(HeldStart(source: self, url: url, body: body))
                return
            }
        case "/api/session/ses_child/message/msg_review":
            let text = start == "matching" || start == "tagged" ? Self.edit : "Review the whole guide."
            body = ["data": ["id": "msg_review", "sessionID": "ses_child", "type": "user",
                             "text": .string(Self.prefix + text + Self.suffix)]]
        case "/api/session/ses_child":
            body = ["data": ["id": "ses_child", "title": "Review the guide", "parentID": "ses_root",
                             "metadata": ["unbound.ownerStart": "ses_child"]]]
        default:
            client.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        reply(body, at: url)
    }

    private func reply(_ body: OCValue, at url: URL) {
        guard let client else { return }
        guard let data = try? JSONEncoder().encode(body),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: data)
        client.urlProtocolDidFinishLoading(self)
    }
}

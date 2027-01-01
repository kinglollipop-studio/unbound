import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private func notice(_ kind: String, _ state: String, _ body: String, path: String? = nil) throws -> OCMessage {
    var metadata: OCValue = ["source": .string("generate_" + kind), "jobID": "vid_1", "state": .string(state)]
    if let path { metadata["path"] = .string(path) }
    return try OCMessage(raw: [
        "id": "msg_1", "type": "synthetic", "metadata": metadata,
        "text": .string("<background-result kind=\"\(kind)\" id=\"vid_1\" state=\"\(state)\">\n\(body)\n</background-result>"),
    ])
}

@Test func aFinishedPictureNamesItsFile() throws {
    let message = try notice("image", "completed", """
    Image request finished. Saved image: /srv/cafe/Pictures/a-lighthouse-at-dusk-779f07.png (xai/grok-imagine-image-2.0).
    Use the read tool to look at it.
    """, path: "/srv/cafe/Pictures/a-lighthouse-at-dusk-779f07")
    let made = try #require(OCMadeMedia(message))
    #expect(made.kind == .picture && made.state == .finished && made.jobID == "vid_1")
    let items = made.items(in: "/srv/cafe", messageID: message.id)
    #expect(items == [.project(.init(id: "msg_1.0", name: "A lighthouse at dusk", path: "Pictures/a-lighthouse-at-dusk-779f07.png",
                                     directory: "/srv/cafe"))])
    #expect(items.first?.isPicture == true)
    #expect(made.items(in: "/srv/other", messageID: message.id).isEmpty)
}

@Test(arguments: [
    ("image", "Image request finished. Saved 2 images: /p/a, b.png, /p/c (1).png (openai/gpt-image-2).", ["/p/a, b.png", "/p/c (1).png"]),
    ("image", "Image request finished. Saved 1 of 2 images: /p/a.png (openai/gpt-image-2); stopped at a limit (429/quota) here.", ["/p/a.png"]),
    ("video", "Video request finished. Saved video: /p/Videos/waves-7b7817.mp4.", ["/p/Videos/waves-7b7817.mp4"]),
    ("video", "Video request finished. Saved 2 videos: /p/a.mp4, /p/a-1.mp4.", ["/p/a.mp4", "/p/a-1.mp4"]),
    ("video", "Words from a later version", ["/p/target"]),
    ("image", "Words from a later version", []),
])
func aNoticeNamesEveryFile(_ kind: String, _ body: String, _ paths: [String]) throws {
    #expect(try OCMadeMedia(notice(kind, "completed", body, path: "/p/target"))?.paths == paths)
}

@Test func whatWentWrongIsInPlainWords() throws {
    func problem(_ reason: String) throws -> String? {
        try OCMadeMedia(notice("video", "error", "Video request failed for /p/a: b.mp4: \(reason)", path: "/p/a: b.mp4"))?.problem
    }
    #expect(try problem("Request blocked by content moderation") == "The model turned this request down. Different words may work.")
    #expect(try problem("429 insufficient_quota") == "This plan has reached its limit.")
    #expect(try problem("The start image is too small.\nstack") == "The start image is too small.")
    #expect(try problem("{\"error\":1}") == "The provider didn’t say why.")
    let stopped = try OCMadeMedia(notice("image", "cancelled", "Image request for /p/a was cancelled.", path: "/p/a"))
    #expect(stopped?.state == .stopped && stopped?.problem == nil && stopped?.paths == [])
}

@Test func onlyResultsOfTheTwoToolsCount() throws {
    #expect(try OCMadeMedia(OCMessage(raw: ["id": "a", "type": "synthetic", "metadata": ["source": "subagent", "state": "completed"]])) == nil)
    #expect(try OCMadeMedia(OCMessage(raw: ["id": "a", "type": "user", "metadata": ["source": "generate_image", "state": "completed"]])) == nil)
}

@Test func aReplyDoesNotShowWhatStandsRightAboveIt() throws {
    let made = try notice("video", "completed", "Video request finished. Saved video: /p/Videos/waves-7b7817.mp4.")
    func row(_ id: String, _ type: String) throws -> OCMessage { try OCMessage(raw: ["id": .string(id), "type": .string(type)]) }
    let rows = try [row("before", "assistant"), made, row("after", "assistant"), row("question", "user"), row("later", "assistant")]
    #expect(OCMadeMedia.alreadyShown(in: rows, directory: "/p") == ["after": ["Videos/waves-7b7817.mp4"]])
    #expect(OCMadeMedia.alreadyShown(in: rows, directory: "/q").isEmpty)
}

@Test func theNewestResultCanBeAskedForAgain() throws {
    let failed = try notice("video", "error", "Video request failed for /p/a.mp4: busy", path: "/p/a.mp4")
    let reply = try OCMessage(raw: ["id": "reply", "type": "assistant"])
    let question = try OCMessage(raw: ["id": "question", "type": "user", "text": "Never mind"])
    let done = try notice("video", "completed", "Video request finished. Saved video: /p/a.mp4.")
    #expect(OCMadeMedia.retryable(in: [question, failed, reply]) == "msg_1")
    #expect(OCMadeMedia.retryable(in: [failed, question, reply]) == nil)
    #expect(OCMadeMedia.retryable(in: [failed, done]) == nil)
    #expect(OCMadeMedia.paths(in: [question, done]) == ["/p/a.mp4"])
}

@Test func aPictureTheAgentLooksAtIsNotShownTwice() throws {
    let made: Set = ["/srv/cafe/Pictures/a.png"]
    func tool(_ name: String, _ state: OCValue) throws -> OCToolCard {
        try #require(OCToolCard(raw: ["id": "t", "name": .string(name), "state": state]))
    }
    let direct = try tool("read", ["status": "completed", "input": ["path": "Pictures/a.png"]])
    let nested = try tool("execute", ["status": "completed", "metadata": ["toolCalls": [
        ["tool": "read", "input": ["path": "/srv/cafe/Pictures/a.png"]],
    ]]])
    let mixed = try tool("execute", ["status": "completed", "metadata": ["toolCalls": [
        ["tool": "read", "input": ["path": "/srv/cafe/Pictures/a.png"]], ["tool": "read", "input": ["path": "other.png"]],
    ]]])
    let withOtherTool = try tool("execute", ["status": "completed", "metadata": ["toolCalls": [
        ["tool": "read", "input": ["path": "/srv/cafe/Pictures/a.png"]], ["tool": "screenshot", "input": [:]],
    ]]])
    let missingPath = try tool("execute", ["status": "completed", "metadata": ["toolCalls": [
        ["tool": "read", "input": ["path": "/srv/cafe/Pictures/a.png"]], ["tool": "read", "input": [:]],
    ]]])
    let emptyExecute = try tool("execute", ["status": "completed", "metadata": ["toolCalls": []]])
    let otherTool = try tool("bash", ["status": "completed", "metadata": ["toolCalls": [
        ["tool": "read", "input": ["path": "/srv/cafe/Pictures/a.png"]],
    ]]])
    #expect(OCMadeMedia.onlyLooked(direct, at: made) && OCMadeMedia.onlyLooked(nested, at: made))
    #expect(!OCMadeMedia.onlyLooked(mixed, at: made) && !OCMadeMedia.onlyLooked(direct, at: []))
    #expect(!OCMadeMedia.onlyLooked(withOtherTool, at: made) && !OCMadeMedia.onlyLooked(missingPath, at: made))
    #expect(!OCMadeMedia.onlyLooked(emptyExecute, at: made) && !OCMadeMedia.onlyLooked(otherTool, at: made))
}

@Test func aJobKnowsItsModel() throws {
    let start = try OCMessage(raw: ["id": "a", "type": "assistant", "content": [["type": "tool", "id": "t", "name": "execute", "state": [
        "status": "completed", "metadata": ["toolCalls": [
            ["tool": "generate_video", "metadata": ["jobID": "vid_1", "model": "xai/grok-imagine-video-1.5-lite"]],
        ]],
    ]]]])
    let model = OCMadeMedia.model(of: "vid_1", in: [start])
    #expect(model?.key == "xai/grok-imagine-video-1.5-lite" && model?.readable == "Grok Imagine Video 1.5 Lite" && model?.family == "Grok")
    #expect(OCMadeMedia.model(of: "vid_2", in: [start]) == nil)
}

@Test func progressReadsAsWords() throws {
    func job(_ progress: OCValue, kind: OCValue = "video") throws -> OCMakingJob {
        try #require(OCMakingJob(["id": "vid_1", "sessionID": "ses_1", "status": "running", "kind": kind, "title": "Waves", "progress": progress]))
    }
    #expect(try job(["progress": .number(Decimal(48) / 100), "etaSeconds": 31]).fraction == 0.48)
    #expect(try job(["progress": 3, "total": 4]).fraction == 0.75)
    #expect(try job(["progress": 2]).fraction == 1)
    #expect(try job([:]).line == "Usually takes a few minutes")
    #expect(try job([:], kind: "image").line == "Usually takes less than a minute")
    #expect(OCMakingJob(["id": "a", "sessionID": "b", "status": "running", "kind": "shell"]) == nil)
    #expect(OCMakingJob(["id": "a", "sessionID": "b", "status": "completed", "kind": "video"]) == nil)
}

@Test func aRequestAsksInPlainWords() {
    let asked = OCMakeRequest(action: "generate_video", metadata: ["prompt": "Waves", "duration": 6, "model": "xai/grok-imagine-video-1.5-lite"])
    #expect(asked?.title() == "Make a 6 second video?" && asked?.title(seconds: 10) == "Make a 6 second video?")
    #expect(OCMakeRequest(action: "generate_video", metadata: ["prompt": "Waves"])?.title(seconds: 10) == "Make a 10 second video?")
    #expect(OCMakeRequest(action: "generate_image", metadata: ["prompt": "Waves"])?.title() == "Make a picture?")
    #expect(OCMakeRequest(action: "shell", metadata: [:]) == nil)
}

private func media(_ text: String, main: OCValue? = nil) throws -> OCMediaSettings {
    let file = OCFile(directory: "/c", name: "opencode.jsonc", original: Data(text.utf8))
    return try OCMediaSettings(file: file, configured: file.document.value, main: main, models: [:])
}

private func after(_ change: OCMediaSettings.Change, _ text: String, main: OCValue? = nil) throws -> OCMediaSettings {
    try media(String(decoding: media(text, main: main).edited(change), as: UTF8.self), main: main)
}

@Test func mediaSettingsReadWhatOpenCodeUses() throws {
    let empty = try media("{}")
    // OpenCode allows everything until a rule says otherwise.
    #expect(empty.isOn(.picture) && empty.isOn(.video) && empty.effect(.video) == .allow && empty.model(.picture) == nil)
    let open = try media(#"{"permissions":[{"action":"*","resource":"*","effect":"allow"},{"action":"generate_image","resource":"*","effect":"deny"}]}"#)
    #expect(!open.isOn(.picture) && open.effect(.video) == .allow)
    #expect(try !media(#"{"experimental":{"video_generate":false}}"#).isOn(.video))
    // OpenCode ignores a length that has no model.
    #expect(try media(#"{"experimental":{"video_generate":{"duration":10}}}"#).seconds == nil)
}

@Test func turningVideosOffKeepsTheirModel() throws {
    let text = #"{"experimental":{"video_generate":{"model":"xai/lite","duration":6}},"permissions":[{"action":"*","resource":"*","effect":"allow"}]}"#
    let off = try after(.on(.video, false), text)
    #expect(!off.isOn(.video) && off.model(.video)?.key == "xai/lite" && off.isOn(.picture))
    let on = try after(.on(.video, true), String(decoding: #require(off.file.original), as: UTF8.self))
    #expect(on.isOn(.video) && on.effect(.video) == .ask && on.seconds == 6)
    #expect(try after(.asks(false), text).effect(.video) == .allow)
    #expect(try after(.on(.picture, true), #"{"experimental":{"image_generate":false}}"#).isOn(.picture))
}

private let looser = [
    #"{"action":"generate_video","resource":"*","effect":"deny"},{"action":"*","resource":"*","effect":"allow"}"#,
    #"{"action":"generate_video","resource":"xai/full","effect":"allow"}"#,
    #"{"action":"generate_video","resource":"*","effect":"ask"},{"action":"generate_video","resource":"xai/*","effect":"allow"}"#,
    #"{"action":"generate_*","resource":"*","effect":"allow"},{"action":"generate_*","resource":"xai/full","effect":"allow"}"#,
    #"{"action":"generate_video","resource":"*","effect":"allow"},{"action":"generate_video","resource":"*","effect":"allow"}"#,
]

/// The answer OpenCode gives: the last rule that fits.
private func answer(_ settings: OCMediaSettings, _ model: String) -> String? {
    let rows = (settings.main?["permissions"].array ?? []) + settings.configured["permissions"].array
    return rows.last {
        OCWildcard.overlaps($0["action"].string ?? "", "generate_video") && OCWildcard.overlaps($0["resource"].string ?? "", model)
    }?["effect"].string ?? "allow"
}

@Test(arguments: looser, [false, true])
func whatIsChosenHoldsForEveryModel(_ rules: String, inMain: Bool) throws {
    let text = "{\"permissions\":[\(rules)]}"
    let main = inMain ? try media(text).configured : nil
    let start = try media(inMain ? "{}" : text, main: main)
    #expect(start.effect(.video) == .allow && start.isOn(.video) && !start.asksFirst)
    for (change, effect) in [(.on(.video, false), .deny), (.on(.video, true), .ask), (.asks(true), .ask),
                             (.asks(false), .allow)] as [(OCMediaSettings.Change, OCPermissionEffect)] {
        let now = try after(change, inMain ? "{}" : text, main: main)
        #expect(now.effect(.video) == effect)
        for model in ["xai/full", "xai/lite", "openai/any"] { #expect(answer(now, model) == effect.rawValue) }
    }
}

@Test func aModelThatIsNeverAllowedStaysThatWay() throws {
    let text = #"{"permissions":[{"action":"generate_video","resource":"xai/full","effect":"deny"}]}"#
    let off = try after(.on(.video, false), text)
    let on = try after(.on(.video, true), String(decoding: #require(off.file.original), as: UTF8.self))
    let free = try after(.asks(false), String(decoding: #require(on.file.original), as: UTF8.self))
    #expect(!off.isOn(.video) && on.asksFirst && !free.asksFirst)
    #expect([off, on, free].map { answer($0, "xai/full") } == ["deny", "deny", "deny"])
    #expect([off, on, free].map { answer($0, "xai/lite") } == ["deny", "ask", "allow"])
}

@Test func whatStillAllowsVideosIsNotHidden() throws {
    var settings = try media(#"{"permissions":[{"action":"generate_video","resource":"*","effect":"ask"}],"agents":{"general":{"permissions":[{"action":"*","resource":"*","effect":"allow"}]},"plan":{"permissions":[{"action":"edit","resource":"*","effect":"allow"}]}}}"#)
    #expect(settings.asksFirst && settings.freerAgents(.video) == ["general"] && settings.freerAgents(.picture).isEmpty)
    settings.saved = [try OCSavedPermission(["id": "psv_1", "projectID": "p", "action": "generate_video", "resource": "*",
                                             "time": ["created": 1, "updated": 1]])]
    #expect(!settings.asksFirst)
}

@Test func aModelAndItsLengthAreSavedTogether() throws {
    let picked = try after(.model(.video, .init(providerID: "xai", modelID: "lite")), "{\n  // Mine\n  \"model\": \"openai/gpt\"\n}")
    #expect(picked.configured["experimental"]["video_generate"]["model"] == "xai/lite")
    #expect(String(decoding: try #require(picked.file.original), as: UTF8.self).contains("// Mine"))
    let text = String(decoding: try #require(picked.file.original), as: UTF8.self)
    let long = try after(.length(10), text)
    #expect(long.seconds == 10 && long.model(.video)?.key == "xai/lite")
    let automatic = try after(.model(.video, nil), String(decoding: #require(long.file.original), as: UTF8.self))
    #expect(automatic.configured["experimental"] == .null && automatic.configured["model"] == "openai/gpt")
}

@Test func aProjectChangesOnlyItself() throws {
    let main: OCValue = ["experimental": ["video_generate": ["model": "xai/lite", "duration": 6]],
                         "permissions": [["action": "generate_video", "resource": "*", "effect": "ask"]]]
    let same = try media("{}", main: main)
    #expect(!same.differs && same.model(.video)?.key == "xai/lite" && same.seconds == 6)
    // OpenCode takes the project's entry whole, so the model has to come along with the length.
    let longer = try after(.length(15), "{}", main: main)
    #expect(longer.differs && longer.model(.video)?.key == "xai/lite" && longer.seconds == 15)
    let automatic = try after(.model(.video, nil), "{}", main: main)
    #expect(automatic.model(.video) == nil && automatic.isOn(.video))
    let off = try after(.on(.picture, false), String(decoding: #require(longer.file.original), as: UTF8.self), main: main)
    #expect(!off.isOn(.picture))
    let back = try after(.sameAsMain, String(decoding: #require(off.file.original), as: UTF8.self), main: main)
    #expect(!back.differs && back.isOn(.picture) && back.seconds == 6)
}

@Test func aCardFindsTheUsualLength() {
    let entries: [OCValue] = [
        ["type": "document", "info": ["experimental": ["video_generate": ["model": "xai/lite", "duration": 6]]]],
        ["type": "document", "info": ["model": "openai/gpt"]],
    ]
    #expect(OCMediaSettings.length(for: .init(providerID: "xai", modelID: "lite"), in: entries) == 6)
    #expect(OCMediaSettings.length(for: .init(providerID: "xai", modelID: "full"), in: entries) == nil)
}

@Suite(.serialized)
struct OCMediaSaveTests {
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    @MainActor func aHeldMediaSaveSettlesFromFileReadBackOrRefusal(refused: Bool) async throws {
        let before = #"{"experimental":{"image_generate":{"model":"fixture/before"}}}"#
        let api = try fixture(file: Data(before.utf8), saved: [])
        let sent = AsyncStream<Void>.makeStream()
        let gate = DispatchSemaphore(value: 0)
        MediaSaveProtocol.state.withLock {
            $0.writeStatus = refused ? 403 : 204
            $0.beforeWrite = {
                sent.continuation.yield(())
                _ = gate.wait(timeout: .now() + .seconds(5))
            }
        }
        let settings = try media(before)
        let next = OCModelReference(providerID: "fixture", modelID: "after")
        let queue = OCModelSettingsSaveQueue()
        #expect(queue.enqueue(.media(settings.edit(.model(.picture, next))), reviewed: settings.file))
        let save = Task {
            defer { sent.continuation.finish() }
            await queue.drain(using: OCModelClient(api: api))
        }
        for await _ in sent.stream { break }
        #expect(queue.saving && queue.mediaSettings(basedOn: settings).model(.picture) == next)
        #expect(MediaSaveProtocol.state.withLock { $0.file == Data(before.utf8) })
        gate.signal()
        await save.value
        if refused {
            #expect((queue.failure?.error as? OCError)?.status == 403)
            #expect(queue.mediaSettings(basedOn: settings).model(.picture) == settings.model(.picture))
            #expect(MediaSaveProtocol.state.withLock { $0.file == Data(before.utf8) })
        } else {
            #expect(queue.failure == nil && queue.mediaSettings(basedOn: settings).model(.picture) == next)
            let bytes = MediaSaveProtocol.state.withLock { $0.file }
            #expect(try media(String(decoding: bytes, as: UTF8.self)).model(.picture) == next)
        }
        #expect(MediaSaveProtocol.state.withLock { $0.configReads == 0 })
    }

    @Test func exactFileReadBackThenRevokesSavedVideoPermissionsWithoutWaitingForConfiguration() async throws {
        let rowJSON: OCValue = ["id": "psv_1", "projectID": "p", "action": "generate_video", "resource": "*",
                                "time": ["created": 1, "updated": 1]]
        let shared: OCValue = ["id": "psv_all", "projectID": "p", "action": "*", "resource": "*",
                               "time": ["created": 1, "updated": 1]]
        let api = try fixture(file: Data("{}".utf8), saved: [rowJSON, shared])
        var settings = try media("{}", main: [:])
        settings.saved = try [rowJSON, shared].map(OCSavedPermission.init)

        try await settings.save(.asks(true), api: api)
        let outcome = MediaSaveProtocol.state.withLock { ($0.revoked, $0.saved.isEmpty, $0.configReads) }
        #expect(outcome.0 == ["psv_1", "psv_all"] && outcome.1 && outcome.2 == 0)
    }

    @Test func failedWriteDoesNotRevokeSavedVideoPermissions() async throws {
        let rowJSON: OCValue = ["id": "psv_1", "projectID": "p", "action": "generate_video", "resource": "*",
                                "time": ["created": 1, "updated": 1]]
        // Different bytes on disk make OCFile.write fail with 409 before confirmation.
        let api = try fixture(file: Data("{\"model\":\"other\"}".utf8), saved: [rowJSON])
        var settings = try media("{}", main: [:])
        settings.saved = [try OCSavedPermission(rowJSON)]

        await #expect(throws: OCError.self) { try await settings.save(.asks(true), api: api) }
        let outcome = MediaSaveProtocol.state.withLock { ($0.revoked, $0.saved.count) }
        #expect(outcome.0.isEmpty && outcome.1 == 1)
    }

    @Test(arguments: ["generate_video", "GENERATE_VIDEO"])
    func followingMainSettingsForgetsOnlyVideoSpecificPermissions(_ action: String) async throws {
        let rowJSON: OCValue = ["id": "psv_1", "projectID": "p", "action": .string(action), "resource": "*",
                                "time": ["created": 1, "updated": 1]]
        let broadRows: [OCValue] = [
            ["id": "psv_all", "projectID": "p", "action": "*", "resource": "*", "time": ["created": 1, "updated": 1]],
            ["id": "psv_media", "projectID": "p", "action": "generate_*", "resource": "*", "time": ["created": 1, "updated": 1]],
        ]
        let main: OCValue = ["permissions": [["action": "generate_video", "resource": "*", "effect": "ask"]]]
        let api = try fixture(file: Data("{}".utf8), saved: broadRows + [rowJSON])
        var settings = try media("{}", main: main)
        settings.saved = try broadRows.map(OCSavedPermission.init)
        #expect(!settings.differs && !settings.asksFirst)
        settings.saved.append(try OCSavedPermission(rowJSON))
        #expect(settings.differs && !settings.asksFirst)

        try await settings.save(.sameAsMain, api: api)
        let outcome = MediaSaveProtocol.state.withLock { ($0.revoked, $0.saved) }
        #expect(outcome.0 == ["psv_1"] && outcome.1 == broadRows)
    }

    private func fixture(file: Data, saved: [OCValue]) throws -> OCAPI {
        MediaSaveProtocol.state.withLock { $0 = .init(file: file, saved: saved) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MediaSaveProtocol.self]
        let baseURL = try #require(URL(string: "https://media-fixture.invalid"))
        return try OCAPI(baseURL: baseURL, token: "fixture-only", transport: URLSession(configuration: config))
    }

    @Test @MainActor func aChangedVideoGrantRemainsActiveAndDoesNotRollBackVerifiedBytes() async throws {
        let text = #"{"permissions":[{"action":"generate_video","resource":"*","effect":"allow"}]}"#
        let active: OCValue = ["id": "psv_1", "projectID": "p", "action": "generate_video",
                               "resource": "*", "time": ["created": 1, "updated": 2]]
        let api = try fixture(file: Data(text.utf8), saved: [active])
        var settings = try media(text, main: [:])
        settings.saved = [try OCSavedPermission(["id": "psv_1", "projectID": "p", "action": "generate_video",
                                                "resource": "*", "time": ["created": 1, "updated": 1]])]
        let queue = OCModelSettingsSaveQueue()
        #expect(queue.enqueue(.media(settings.edit(.sameAsMain)), reviewed: settings.file))
        #expect(!queue.enqueue(.defaultAgent("plan"), reviewed: settings.file))
        await queue.drain(using: OCModelClient(api: api))
        #expect(queue.message == nil)
        #expect(queue.mediaMessage?.contains("Always Allow") == true)
        #expect(queue.mediaSettings(basedOn: settings).saved == (try [OCSavedPermission(active)]))
        let saved = try #require(queue.file)
        #expect(try saved.document.value["default_agent"] == "plan")
        #expect(try saved.document.value["permissions"].array.allSatisfy { $0["action"] != "generate_video" })
        #expect(MediaSaveProtocol.state.withLock { $0.fileWrites == 2 && $0.revoked.isEmpty && $0.saved == [active] })
        let refreshed = try media(String(decoding: #require(saved.original), as: UTF8.self), main: [:])
        queue.didReadMedia(refreshed, since: OCModelSettingsSaveQueue.readStamp())
        #expect(queue.mediaMessage == nil)
    }

    @Test @MainActor func askDoesNotRevokeOrHideAGrantAddedBeforeTheQueuedSave() async throws {
        let before = #"{"permissions":[{"action":"generate_video","resource":"*","effect":"allow"}]}"#
        let settings = try media(before, main: [:])
        let api = try fixture(file: Data(before.utf8), saved: [])
        let queue = OCModelSettingsSaveQueue()
        #expect(queue.enqueue(.media(settings.edit(.asks(true))), reviewed: settings.file))
        #expect(queue.mediaSettings(basedOn: settings).asksFirst)
        let added: OCValue = ["id": "psv_new", "projectID": "p", "action": "generate_*", "resource": "video-only",
                              "time": ["created": 1, "updated": 1]]
        MediaSaveProtocol.state.withLock { $0.saved = [added] }
        await queue.drain(using: OCModelClient(api: api))
        let visible = queue.mediaSettings(basedOn: settings)
        #expect(visible.effect(.video) == .ask && !visible.asksFirst)
        #expect(visible.saved == (try [OCSavedPermission(added)]))
        #expect(queue.mediaMessage?.contains("Always Allow") == true)
        #expect(MediaSaveProtocol.state.withLock { $0.revoked.isEmpty && $0.saved == [added] })
    }

    @Test @MainActor func useMainSettingsImmediatelyShowsAnUnreviewedWildcardThatItLeavesInPlace() async throws {
        let before = #"{"experimental":{"video_generate":{"model":"fixture/local"}}}"#
        let main: OCValue = ["permissions": [["action": "generate_video", "resource": "*", "effect": "ask"]]]
        let exact: OCValue = ["id": "psv_exact", "projectID": "p", "action": "generate_video", "resource": "*",
                              "time": ["created": 1, "updated": 1]]
        let wildcard: OCValue = ["id": "psv_wildcard", "projectID": "p", "action": "generate_*", "resource": "*",
                                 "time": ["created": 2, "updated": 2]]
        let api = try fixture(file: Data(before.utf8), saved: [exact])
        var settings = try media(before, main: main)
        settings.saved = [try OCSavedPermission(exact)]
        let queue = OCModelSettingsSaveQueue()
        #expect(queue.enqueue(.media(settings.edit(.sameAsMain)), reviewed: settings.file))
        MediaSaveProtocol.state.withLock { $0.saved.append(wildcard) }
        await queue.drain(using: OCModelClient(api: api))
        let shown = queue.mediaSettings(basedOn: settings)
        #expect(shown.effect(.video) == .ask && !shown.asksFirst)
        #expect(shown.saved == (try [OCSavedPermission(wildcard)]))
        #expect(queue.mediaMessage == nil)
        #expect(MediaSaveProtocol.state.withLock { $0.revoked == ["psv_exact"] && $0.saved == [wildcard] })

        // The verified wildcard is visible now, before the page's next network read returns.
        let ask = queue.reviewedMediaEdit(.asks(true), in: settings)
        #expect(queue.enqueue(.media(ask), reviewed: settings.file))
        await queue.drain(using: OCModelClient(api: api))
        #expect(queue.mediaMessage == nil && queue.mediaSettings(basedOn: settings).asksFirst)
        #expect(MediaSaveProtocol.state.withLock { $0.revoked == ["psv_exact", "psv_wildcard"] && $0.saved.isEmpty })
    }

    @Test @MainActor func aPausedVideoLengthRemainsVisibleDuringPictureWriteReconciliation() async throws {
        let before = #"{"experimental":{"image_generate":{"model":"fixture/before"},"video_generate":{"model":"fixture/video","duration":6}}}"#
        let settings = try media(before)
        let api = try fixture(file: Data(before.utf8), saved: [])
        MediaSaveProtocol.state.withLock { $0.loseFirstWrite = true }
        let queue = OCModelSettingsSaveQueue()
        let model = OCModelReference(providerID: "fixture", modelID: "after")
        #expect(queue.enqueue(.media(settings.edit(.model(.picture, model))), reviewed: settings.file))
        #expect(!queue.enqueue(.media(settings.edit(.length(15))), reviewed: settings.file))
        await queue.drain(using: OCModelClient(api: api))
        #expect(queue.failure?.uncertain == true && queue.paused)
        #expect(queue.mediaSettings(basedOn: settings).model(.picture) == model)
        #expect(queue.mediaSettings(basedOn: settings).seconds == 15)
        #expect(MediaSaveProtocol.state.withLock { $0.fileWrites == 1 })
        await queue.reconcile(using: OCModelClient(api: api))
        #expect(queue.failure == nil && queue.mediaSettings(basedOn: settings).seconds == 15)
        #expect(MediaSaveProtocol.state.withLock { $0.fileWrites == 2 })
    }

    @Test @MainActor func queuedMediaControlsEditTheVerifiedProjectFileInTapOrder() async throws {
        let before = #"{"share":"disabled","experimental":{"video_generate":{"model":"fixture/override"}}}"#
        let main: OCValue = ["experimental": ["video_generate": ["model": "fixture/inherited", "duration": 6]]]
        let settings = try media(before, main: main)
        let api = try fixture(file: Data(before.utf8), saved: [])
        let queue = OCModelSettingsSaveQueue()
        let model = OCModelReference(providerID: "fixture", modelID: "next")
        let actions: [OCMediaSettings.Change] = [
            .model(.video, model), .length(15), .on(.picture, false), .asks(true), .sameAsMain
        ]
        for action in actions { _ = queue.enqueue(.media(settings.edit(action)), reviewed: settings.file) }
        #expect(queue.mediaSettings(basedOn: settings).model(.video)?.modelID == "inherited")
        await queue.drain(using: OCModelClient(api: api))
        #expect(queue.failure == nil)
        let writes = try MediaSaveProtocol.state.withLock { $0.writes }.map { try OCJSONDocument($0).value }
        try #require(writes.count == 5)
        #expect(writes[1]["experimental"]["video_generate"] == ["model": "fixture/next", "duration": 15])
        #expect(writes[2]["permissions"].array.contains { $0["action"] == "generate_image" && $0["effect"] == "deny" })
        #expect(writes[3]["permissions"].array.contains { $0["action"] == "generate_video" && $0["effect"] == "ask" })
        #expect(writes[4]["experimental"]["video_generate"] == .null && writes[4]["permissions"].array.isEmpty)
        #expect(writes.allSatisfy { $0["share"] == "disabled" })
        #expect(queue.mediaSettings(basedOn: settings).seconds == 6)
    }
}

private final class MediaSaveProtocol: URLProtocol {
    struct State: Sendable {
        var file: Data
        var saved: [OCValue]
        var revoked: [String] = []
        var writeStatus = 204
        var fileWrites = 0
        var writes: [Data] = []
        var loseFirstWrite = false
        var configReads = 0
        var beforeWrite: (@Sendable () -> Void)?
    }

    static let state = Mutex(State(file: Data(), saved: []))

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "media-fixture.invalid", let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body = requestBody()
        if method == "POST", url.path == "/api/experimental/fs/write" {
            let beforeWrite = Self.state.withLock { state in
                defer { state.beforeWrite = nil }
                return state.beforeWrite
            }
            beforeWrite?()
        }
        let result: (Int, Data) = Self.state.withLock { state in
            switch (method, url.path) {
            case ("GET", "/api/fs/read/opencode.jsonc"):
                if state.loseFirstWrite, state.fileWrites == 1 {
                    state.loseFirstWrite = false
                    return (503, Data())
                }
                return (200, state.file)
            case ("POST", "/api/experimental/fs/write"):
                state.fileWrites += 1
                guard state.writeStatus == 204 else { return (state.writeStatus, Data()) }
                if let body { state.file = body; state.writes.append(body) }
                if state.loseFirstWrite, state.fileWrites == 1 { return (502, Data()) }
                return (204, Data())
            case ("GET", "/api/config"):
                state.configReads += 1
                return (503, Data())
            case ("GET", "/api/agent"):
                return (200, Data(#"{"location":{"directory":"/c"},"data":[{"id":"plan","mode":"primary"}]}"#.utf8))
            case ("GET", "/api/permission/saved"):
                return (200, (try? JSONEncoder().encode(OCValue.object(["data": .array(state.saved)]))) ?? Data())
            case ("DELETE", let path) where path.hasPrefix("/api/permission/saved/"):
                let id = String(path.dropFirst("/api/permission/saved/".count))
                state.revoked.append(id)
                state.saved.removeAll { $0["id"].string == id }
                return (204, Data())
            default:
                return (404, Data())
            }
        }
        guard let response = HTTPURLResponse(url: url, statusCode: result.0, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !result.1.isEmpty { client?.urlProtocol(self, didLoad: result.1) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(contentsOf: buffer.prefix(read))
        }
        return data
    }
}

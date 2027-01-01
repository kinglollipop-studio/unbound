import Foundation
import Testing
@testable import OpenCodeKit

@Test func nativeMessagesKeepPartOrderAndToolState() throws {
    let row: OCValue = [
        "id": "msg_fixture", "type": "assistant", "time": ["created": 1500], "finish": "stop",
        "content": [
            ["type": "text", "text": "one"],
            ["type": "reasoning", "text": "two"],
            ["type": "tool", "id": "call_fixture", "name": "read", "state": [
                "status": "completed", "input": ["path": "example.txt"], "content": [["type": "text", "text": "three"]]
            ]],
            ["type": "text", "text": "four"]
        ]
    ]
    let message = try OCMessage(raw: row)
    #expect(message.parts.map(\.type) == ["text", "reasoning", "tool", "text"])
    #expect(Set(message.parts.map(\.id)).count == message.parts.count)
    let tool = try #require(message.parts[2].tool)
    #expect(tool.name == "read")
    #expect(tool.status == "completed")
    #expect(tool.output.count == 1)
    #expect(message.createdAt == Date(timeIntervalSince1970: 1.5))
}

@Test func aNativeSessionCanStartWithoutATitle() throws {
    let session = try OCSession(raw: ["id": "ses_fixture", "location": ["directory": "/fixture"]])
    #expect(session.title.isEmpty)
    #expect(session.directory == "/fixture")
}

@Test func promptAndHistoryUseNativeFileRepresentations() throws {
    let bytes = Data([1, 2, 3])
    let file = try OCPromptFile(data: bytes, name: "Fixture.txt", mimeType: "text/plain")
    #expect(file.encoded["uri"].string == "data:text/plain;base64,AQID")
    #expect(file.encoded["name"].string == "Fixture.txt")
    #expect(throws: OCError.self) { try OCPromptFile(data: bytes, name: "Fixture.txt", mimeType: "text/plain;base64") }
    let hash = String(repeating: "a", count: 64)
    let message = try OCMessage(raw: ["id": "msg_fixture", "type": "user", "files": [
        ["mime": "text/plain", "data": "AQID"],
        ["mime": "image/png", "uri": .string("media:" + hash)],
        ["mime": "image/png", "uri": "https://example.invalid/never-requested"]
    ]])
    #expect(message.files.count == 3)
    #expect(message.files[0].inlineData == bytes)
    #expect(message.files[1].mediaHash == hash)
    #expect(message.files[2].mediaHash == nil)
}

private let stockFixtureKey = "OC_DIRECT_SESSION_FIXTURE"

/// The descriptor is written by the isolated server fixture and only points to IPv4 loopback.
private struct StockSessionFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
    let siblingDirectory: String
}

private func requireFixture(_ condition: Bool, _ failure: String) throws {
    if !condition { throw OCError(failure) }
}

private func until<T: Sendable>(_ description: String, _ query: () async throws -> T?) async throws -> T {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: .seconds(20))
    while clock.now < end {
        if let value = try await query() { return value }
        try await clock.sleep(for: .milliseconds(45))
    }
    throw OCError(description)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[stockFixtureKey] != nil))
func directStockSessionLifecycle() async throws {
    guard let manifest = ProcessInfo.processInfo.environment[stockFixtureKey] else {
        throw OCError("The isolated fixture descriptor is unavailable.")
    }
    let fixture = try JSONDecoder().decode(StockSessionFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    guard (1...65535).contains(fixture.port), let base = URL(string: "http://127.0.0.1:\(fixture.port)") else {
        throw OCError("The isolated fixture address is unavailable.")
    }
    let paired = try await OCAPI.redeem(fixture.pairingCode, at: base)
    let api = try OCAPI(baseURL: base, token: paired)
    let version = try await api.get("/api/info")["version"].string
    try requireFixture(version == "2.6.6", "Expected the pinned stock fixture.")
    let chat = OCSessionClient(api: api)
    let id = OCSessionClient.newSessionID()
    let row = try await chat.create(directory: fixture.directory, id: id, title: "Native fixture")
    let sibling = try await chat.create(directory: fixture.siblingDirectory)
    let duplicate = try await chat.create(directory: fixture.directory, id: id, title: "Unchanged fixture")
    try requireFixture(row.id == id && duplicate.title == row.title, "Stock create did not retain the original session for the same ID.")
    do {
        _ = try await chat.create(directory: fixture.siblingDirectory, id: id)
        throw OCError("An existing session ID was confirmed for a different project.")
    } catch let error as OCError where error.status == 409 {
        // Stock retains the first location for the ID.
    }
    let projected = try await chat.session(id)
    try requireFixture(projected.directory == fixture.directory, "Stock session location readback did not match.")
    let project = try await chat.list(directory: fixture.directory, parentID: "null")
    try requireFixture(project.rows.contains { $0.id == id } && !project.rows.contains { $0.id == sibling.id },
                       "The stock session list crossed project directories.")
    let initialHistory = try await chat.history(id)
    try requireFixture(initialHistory.rows.isEmpty, "Creating the session delivered a message.")

    let fileBytes = Data("Synthetic file for the stock fixture.".utf8)
    let file = try OCPromptFile(data: fileBytes, name: "fixture.txt", mimeType: "text/plain")
    let messageID = OCSessionClient.newMessageID()
    let prompt = "Request synthetic native shell permission."
    let first = try await chat.send(id, messageID: messageID, text: prompt, files: [file])
    let repeated = try await chat.send(id, messageID: messageID, text: prompt, files: [file])
    try requireFixture(first["id"] == repeated["id"], "The native admission receipt changed on retry.")
    do {
        _ = try await chat.send(id, messageID: messageID, text: "Reuse the fixture ID for another prompt.")
        throw OCError("A different prompt was confirmed for the same native ID.")
    } catch let error as OCError where error.status == 409 {
        // Stock returns the original item. The client keeps later text out of that receipt.
    }
    let permission = try await until("The native shell permission did not appear.") { try await chat.permissions(id).first }
    guard let permissionID = permission["id"].string else { throw OCError("Stock permission ID is missing.") }
    let running = try await chat.active()
    try requireFixture(running[id] != nil, "The pending permission was not linked to an active native run.")

    let heldID = OCSessionClient.newMessageID()
    let heldReceipt = try await chat.send(id, messageID: heldID, text: "A held fixture that should never be delivered.",
                                          delivery: .queue, resume: false, held: true)
    try requireFixture(OCQueuedPrompt(raw: heldReceipt)?.isHeld == true, "OpenCode did not acknowledge a held prompt.")
    try await chat.withdraw(sibling.id, inboxID: heldID)
    let inboxWhileBlocked = try await chat.inbox(id)
    try requireFixture(inboxWhileBlocked.contains { $0["id"].string == heldID },
                       "Cancellation crossed session boundaries.")
    try await chat.withdraw(id, inboxID: heldID)
    let inboxAfterCancellation = try await chat.inbox(id)
    try requireFixture(!inboxAfterCancellation.contains { $0["id"].string == heldID }, "The cancelled item stayed in the inbox.")
    do {
        _ = try await chat.message(id, messageID: heldID)
        throw OCError("The held prompt was delivered during cancellation.")
    } catch let error as OCError where error.messageMissing {
        // Only this session and message's typed not-found confirms it did not enter history.
    }

    try await chat.answerPermission(id, requestID: permissionID, decision: .once)
    let history = try await until("The native tool or reply did not complete.") {
        let page = try await chat.history(id)
        let tools = page.rows.flatMap(\.parts).compactMap(\.tool)
        return page.rows.contains(where: { $0.type == "assistant" && $0.finish == "stop" })
            && tools.contains(where: { $0.name == "shell" && $0.status == "completed" }) ? page : nil
    }
    try requireFixture(history.rows.filter { $0.id == messageID }.count == 1, "The duplicate admission reached native history.")
    try requireFixture(!history.rows.isEmpty && history.rows.count < 50 && history.next == nil,
                       "A stock anchor on a short page should not offer earlier messages.")
    let message = try await chat.message(id, messageID: messageID)
    guard let attachment = message.files.first else { throw OCError("The native upload was missing from the user message.") }
    let downloaded = try await chat.attachmentData(attachment)
    try requireFixture(downloaded == fileBytes, "OpenCode changed the fixture attachment bytes.")
    let recent = try await chat.history(id, limit: 2)
    guard let cursor = recent.next else { throw OCError("The native history cursor was missing.") }
    let earlier = try await chat.history(id, cursor: cursor, limit: 2)
    let order = history.rows.map(\.id)
    let combined = (earlier.rows + recent.rows).map(\.id)
    try requireFixture(order.suffix(combined.count).elementsEqual(combined), "Native history pages were out of order or duplicated.")

    let formPath = "/api/session/" + OCAPI.segment(id) + "/form"
    let payload: OCValue = ["title": "Fixture question", "fields": [["type": "boolean", "key": "confirmed", "required": true]]]
    let formCreated = try await api.send("POST", formPath, body: payload)["data"]
    guard let formID = formCreated["id"].string else { throw OCError("Stock form ID is missing.") }
    let pendingForms = try await chat.forms(id)
    try requireFixture(pendingForms.contains { $0["id"].string == formID }, "The pending native form was missing.")
    try await chat.answerForm(id, formID: formID, values: ["confirmed": true])
    let answered = try await chat.form(id, formID: formID)
    try requireFixture(answered["state"]["status"].string == "answered", "The native answer did not settle the form.")
    let cancellable = try await api.send("POST", formPath, body: payload)["data"]
    guard let cancelledID = cancellable["id"].string else { throw OCError("Stock cancellation form ID is missing.") }
    try await chat.cancelForm(id, formID: cancelledID)
    let cancelled = try await chat.form(id, formID: cancelledID)
    try requireFixture(cancelled["state"]["status"].string == "cancelled", "The native form was not cancelled.")

    try await chat.command(id, name: "fixture-check", arguments: "fixture argument @general", agents: ["general"])
    let command = try await until("The native command did not enter history.") {
        let page = try await chat.history(id)
        return page.rows.first { $0.type == "user" && $0.text?.contains("Fixture command was dispatched") == true }
    }

    try requireFixture(command.text?.contains("fixture argument @general") == true,
                       "Stock OpenCode did not preserve the command arguments.")
    try requireFixture(command.raw["agents"].array.contains { $0["name"].string == "general" },
                       "Stock OpenCode did not preserve the native command's agent mention.")

    let abortID = OCSessionClient.newMessageID()
    try await chat.send(sibling.id, messageID: abortID, text: "Hold the synthetic native run for interruption.")
    _ = try await until("The native run did not become active.") { try await chat.active()[sibling.id] }
    let interrupted = try await chat.abort(sibling.id)
    try requireFixture(interrupted, "Stock OpenCode did not interrupt its active run.")
    _ = try await until("The interrupted session did not settle.") {
        try await chat.active()[sibling.id] == nil ? true : nil
    }
    let parkedID = OCSessionClient.newMessageID()
    try await chat.send(sibling.id, messageID: parkedID, text: "Do not restart the stopped session.",
                        files: [file], delivery: .queue, resume: false, held: true)
    let stillIdle = try await chat.active()
    try requireFixture(stillIdle[sibling.id] == nil, "A non-resuming hold restarted the stopped session.")
    let resumed = try await chat.abort(sibling.id, resume: true)
    try requireFixture(!resumed, "The queue-only session should still be idle.")
    let parkedInbox = try await chat.inbox(sibling.id)
    guard let raw = parkedInbox.first(where: { $0["id"].string == parkedID }),
          let parked = OCQueuedPrompt(raw: raw, scopeID: api.scopeID) else {
        throw OCError("The queue-only hold did not stay parked.")
    }
    try await chat.steerHeldPrompt(parked, in: sibling.id)
    let released = try await until("The explicit Send now did not release the original hold.") {
        try await chat.history(sibling.id).rows.first { $0.id == parkedID }
    }
    try requireFixture(released.text == "Do not restart the stopped session.", "The released prompt text changed.")
    guard let releasedFile = released.files.first else { throw OCError("The released prompt lost its attachment.") }
    try requireFixture(try await chat.attachmentData(releasedFile) == fileBytes, "The released prompt attachment changed.")
    let releasedHistory = try await chat.history(sibling.id)
    try requireFixture(releasedHistory.rows.filter { $0.id == parkedID }.count == 1,
                       "The released prompt appeared more than once.")

    let mixed = try await chat.create(directory: fixture.siblingDirectory)
    try await chat.send(mixed.id, messageID: OCSessionClient.newMessageID(), text: "Request a synthetic permission for mixed Stop.")
    _ = try await until("The mixed Stop run did not block.") { try await chat.permissions(mixed.id).first }
    let heldMixed = OCSessionClient.newMessageID(), steerMixed = OCSessionClient.newMessageID()
    try await chat.send(mixed.id, messageID: heldMixed, text: "Leave this held.", delivery: .queue, resume: false, held: true)
    try await chat.send(mixed.id, messageID: steerMixed, text: "Leave steering parked too.", delivery: .steer, resume: false)
    try requireFixture(try await chat.abort(mixed.id), "The mixed inbox run was not interrupted.")
    _ = try await until("Stop did not leave the mixed inbox idle.") {
        try await chat.active()[mixed.id] == nil ? true : nil
    }
    let stoppedInbox = try await chat.inbox(mixed.id)
    try requireFixture(Set(stoppedInbox.compactMap { $0["id"].string }) == [heldMixed, steerMixed],
                       "Stop drained a mixed inbox without an explicit continuation.")
}

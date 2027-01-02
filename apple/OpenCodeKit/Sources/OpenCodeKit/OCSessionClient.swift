import Foundation

enum OCPermissionDecision: String, Sendable {
    case once, always, reject

    /// What a list says once the owner has answered.
    var answered: String {
        switch self {
        case .once: String(localized: "Allowed once")
        case .always: String(localized: "Always allowed")
        case .reject: String(localized: "Not allowed")
        }
    }

    /// What OpenCode passes on. Without any words a denial ends the whole turn, so it says to carry on without the step.
    var feedback: String? {
        guard self == .reject else { return nil }
        return """
        The owner declined this step. Leave it out and don’t reach the same result another way. \
        Finish what doesn’t depend on it, and say in one line what you left out.
        """
    }
}

enum OCDelivery: String, Codable, Sendable {
    case steer, queue
}

enum OCOfferStyle: String, Codable, Sendable { case off, standard, helpful }

struct OCDecisionChange: Equatable, Sendable {
    static let key = "unbound.decisionChange"
    let question: String
    let field: String
    let value: OCValue

    var metadata: OCValue { ["question": .string(question), "field": .string(field), "value": value] }
}

struct OCSessionClient: Sendable {
    enum QuestionsToLeave: Sendable {
        /// For a message that is sent only once.
        case current
        /// A retry must use the IDs saved before its first attempt.
        case only([String])
    }

    /// OpenCode has no limit of its own. Each further page costs another trip to the server.
    static let wholeList = 1_000

    /// On everything the owner sends, so those messages never need checking.
    static let ownerKey = "unbound.owner"
    static let heldKey = "unbound.heldPrompt"
    let api: OCAPI

    static func newMessageID() -> String { "msg_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
    static func newSessionID() -> String { "ses_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    /// Pass `parentID: "null"` to list only roots. A cursor carries the original filters.
    func list(directory: String? = nil, parentID: String? = nil, cursor: String? = nil, limit: Int = 50,
              archived: Bool? = nil, projectID: String? = nil, waiting: Bool = true,
              requireComplete: Bool = false) async throws -> OCSessionPage {
        guard limit > 0 else { throw OCError("Choose a positive session page size.") }
        var query = ["limit": String(limit)]
        if let cursor {
            query["cursor"] = cursor
        } else {
            query["directory"] = directory
            query["parentID"] = parentID
            query["archived"] = archived.map(String.init)
            query["project"] = projectID
        }
        let inventory = try await api.inventory("/api/session", query: query, paged: true, waiting: waiting)
        let response = inventory.data
        let cursors = response["cursor"]
        let validCursors = ["next", "previous"].allSatisfy { cursors[$0] == .null || cursors[$0].string?.isEmpty == false }
        if requireComplete {
            guard inventory.complete else { throw OCError("OpenCode returned an incomplete inventory.") }
            guard validCursors else { throw Self.invalidResponse() }
        }
        return try OCSessionPage(
            rows: Self.rows(response).map(OCSession.init(raw:)),
            next: response["cursor"]["next"].string,
            previous: response["cursor"]["previous"].string,
            verified: inventory.complete && validCursors
        )
    }

    func session(_ id: String) async throws -> OCSession {
        let session = try await OCSession(raw: Self.object(api.get(Self.path(id))))
        guard session.id == id else { throw Self.invalidResponse() }
        return session
    }

    /// The map is keyed by the sessions whose agent is running on this server.
    func active() async throws -> [String: OCValue] { try await activeInventory().rows }

    func activeInventory() async throws -> (rows: [String: OCValue], complete: Bool) {
        let read = try await api.inventory("/api/session/active")
        return (try Self.object(read.data).object, read.complete)
    }

    func create(directory: String, id: String? = nil, title: String? = nil, model: OCValue? = nil,
                metadata: OCValue? = nil) async throws -> OCSession {
        var body: [String: OCValue] = ["location": ["directory": .string(directory)]]
        body["id"] = id.map(OCValue.string)
        body["title"] = title.map(OCValue.string)
        body["model"] = model
        body["metadata"] = metadata
        let session = try await OCSession(raw: Self.object(api.send("POST", "/api/session", body: .object(body))))
        guard id == nil || id == session.id else { throw Self.invalidResponse() }
        guard session.directory == directory else {
            throw OCError("The OpenCode session belongs to another project directory.", status: 409)
        }
        return session
    }

    /// A retry uses the same caller-supplied native ID. The receipt confirms admission, not completion.
    /// `leavingQuestions` closes the questions that were open before the message, once OpenCode has it.
    /// It is for places that don't follow the conversation's questions themselves.
    @discardableResult
    func send(_ sessionID: String, messageID: String, text: String, files: [OCPromptFile] = [], agents: [String] = [],
              delivery: OCDelivery? = nil, resume: Bool? = nil, offers: OCOfferStyle = .off,
              replyTo: OCReplyTo? = nil, pastes: [OCPastedText] = [], correction: OCCorrection? = nil, comments: OCSentComments? = nil,
              leavingQuestions: QuestionsToLeave = .only([]), decisionChange: OCDecisionChange? = nil,
              held: Bool = false, visitorFeedback: OCVisitorFeedbackBatch? = nil) async throws -> OCValue {
        guard messageID.hasPrefix("msg_"), messageID.utf8.count > 4 else {
            throw OCError("Include the native message ID before sending.")
        }
        var body = Self.prompt(text, files: files, agents: agents)
        body["id"] = .string(messageID)
        body["delivery"] = delivery.map { .string($0.rawValue) }
        body["resume"] = resume.map(OCValue.bool)
        var metadata: OCValue = [Self.ownerKey: true]
        if held && delivery == .queue { metadata[Self.heldKey] = true }
        if offers != .off {
            metadata["unbound.quickAction"] = true
            if offers == .helpful { metadata["unbound.moreProactive"] = true }
        }
        if let replyTo { metadata[OCReplyTo.key] = replyTo.metadata }
        if !pastes.isEmpty { metadata[OCSentText.pastesKey] = OCSentText.metadata(pastes) }
        if let correction { metadata[OCCorrection.key] = correction.metadata }
        if let comments { metadata[OCSentComments.key] = comments.metadata }
        if let decisionChange { metadata[OCDecisionChange.key] = decisionChange.metadata }
        if let visitorFeedback {
            guard text == visitorFeedback.prompt, visitorFeedback.metadata != .null else { throw Self.invalidResponse() }
            metadata[OCVisitorFeedbackBatch.key] = visitorFeedback.metadata
        }
        body["metadata"] = metadata
        let questions: [String] = switch leavingQuestions {
        case .current: (try? await openAgentQuestions(in: sessionID)) ?? []
        case .only(let ids): ids
        }
        let receipt = try await Self.object(api.send("POST", Self.path(sessionID) + "/prompt", body: .object(body)))
        guard receipt["id"].string == messageID, receipt["sessionID"].string == sessionID, receipt["type"].string == "user" else {
            throw Self.invalidResponse()
        }
        guard receipt["payload"]["text"].string == text else {
            throw OCError("That native message ID already belongs to a different prompt.", status: 409)
        }
        if let visitorFeedback, OCVisitorFeedbackBatch.read(receipt, text: text) != visitorFeedback {
            throw OCError("OpenCode didn’t confirm the visitor quote card for this message.", status: 409)
        }
        _ = await leaveOpen(questions, in: sessionID)
        return receipt
    }

    /// The native command endpoint does not support a client-generated receipt ID.
    func command(_ sessionID: String, name: String, arguments: String = "", files: [OCPromptFile] = [],
                 agents: [String] = [], delivery: OCDelivery? = nil) async throws {
        var body = Self.prompt(arguments, files: files, agents: agents)
        body["name"] = .string(name)
        body["delivery"] = delivery.map { .string($0.rawValue) }
        try await api.send("POST", Self.path(sessionID) + "/command", body: .object(body))
    }

    @discardableResult
    func abort(_ sessionID: String, resume: Bool? = nil) async throws -> Bool {
        var query: [String: String] = [:]
        query["resume"] = resume.map(String.init)
        let response = try await api.send("POST", Self.path(sessionID) + "/interrupt", query: query)
        guard let interrupted = response["interrupted"].bool else { throw Self.invalidResponse() }
        return interrupted
    }

    /// `next` loads older entries. Rows within each page are in chronological order.
    func history(_ sessionID: String, cursor: String? = nil, limit: Int = 50) async throws -> OCHistoryPage {
        guard (1...200).contains(limit) else { throw OCError("Choose a message page size from 1 to 200.") }
        var query = ["limit": String(limit)]
        if let cursor {
            query["cursor"] = cursor
        } else {
            query["order"] = "desc"
        }
        let response = try await api.sessionMedia(sessionID, .history, query: query)
        let rows = try Self.rows(response).reversed().map(OCMessage.init(raw:))
        guard rows.allSatisfy({ $0.raw["sessionID"].string.map { $0 == sessionID } ?? true }) else {
            throw Self.invalidResponse()
        }
        return OCHistoryPage(
            rows: rows,
            // Stock always emits an anchor for a nonempty page, even at the beginning.
            next: rows.count < limit ? nil : response["cursor"]["next"].string,
            previous: response["cursor"]["previous"].string
        )
    }

    func message(_ sessionID: String, messageID: String) async throws -> OCMessage {
        let message = try await OCMessage(raw: Self.object(api.sessionMedia(sessionID, .message(messageID))))
        guard message.id == messageID, message.raw["sessionID"].string.map({ $0 == sessionID }) ?? true else {
            throw Self.invalidResponse()
        }
        return message
    }

    func inbox(_ sessionID: String) async throws -> [OCValue] {
        try await Self.rows(api.sessionMedia(sessionID, .inbox))
    }

    /// Wake native execution by promoting the existing queue entry, never with a new prompt.
    func steerQueuedPrompt(_ prompt: OCQueuedPrompt, in sessionID: String) async throws {
        guard prompt.scopeID == api.scopeID, prompt.isQueued, prompt.raw["sessionID"].string == sessionID else {
            throw OCError("This message is no longer queued in this conversation.")
        }
        try await api.send("PATCH", Self.path(sessionID) + "/inbox/" + OCAPI.segment(prompt.id),
                           body: ["delivery": "steer"])
    }

    func permissions(_ sessionID: String) async throws -> [OCValue] {
        try await Self.rows(api.get(Self.path(sessionID) + "/permission"))
    }

    func answerPermission(_ sessionID: String, requestID: String, decision: OCPermissionDecision, message: String? = nil) async throws {
        var body: [String: OCValue] = ["decision": .string(decision.rawValue)]
        body["message"] = message.map(OCValue.string)
        let path = Self.path(sessionID) + "/permission/" + OCAPI.segment(requestID) + "/reply"
        // A busy server can take longer than usual, and giving up would leave it unclear what came of the answer.
        try await api.send("POST", path, body: .object(body), timeout: 90)
    }

    func forms(_ sessionID: String) async throws -> [OCValue] {
        try await Self.rows(api.get(Self.path(sessionID) + "/form"))
    }

    func pendingDecisions(_ sessionID: String, kind: OCPushRequest.Kind) async throws -> [OCValue] {
        switch kind {
        case .permission: try await permissions(sessionID)
        case .form: try await forms(sessionID)
        }
    }

    /// Every question that waits in a folder, also those that belong to no conversation.
    func forms(in directory: String) async throws -> [OCValue] {
        try await Self.rows(api.get("/api/form", query: OCAPI.location(directory)))
    }

    /// `directory` finds a question that belongs to a folder instead of a conversation.
    func form(_ sessionID: String, formID: String, directory: String? = nil) async throws -> OCValue {
        try await Self.object(api.get(Self.formPath(sessionID, formID), query: directory.map(OCAPI.location) ?? [:]))
    }

    func answerForm(_ sessionID: String, formID: String, directory: String? = nil, values: OCValue) async throws {
        guard case .object = values else { throw OCError("Include answers by field name.") }
        try await api.send("POST", Self.formPath(sessionID, formID) + "/reply", body: ["answer": values],
                           query: directory.map(OCAPI.location) ?? [:])
    }

    func cancelForm(_ sessionID: String, formID: String, directory: String? = nil, message: String? = nil) async throws {
        var query = directory.map(OCAPI.location) ?? [:]
        query["message"] = message
        try await api.send("DELETE", Self.formPath(sessionID, formID), query: query)
    }

    /// OpenCode stops the whole reply when a question closes without a word, and messages that wait stay unread.
    /// With a reason, the agent reads it as the question's result and goes on.
    static let skippedQuestion = "The user skipped this question. Carry on without an answer where you can, and don't take it as a yes."
    static let wroteInstead = "The user left this question open and wrote a message instead. Their message follows."

    /// The agent's own questions. Forms from plugins wait for their own answer.
    static func isAgentQuestion(_ form: OCValue) -> Bool {
        form["metadata"]["kind"].string == "question" && form["metadata"]["tool"]["id"].string != nil
    }

    static func agentQuestions(in forms: [OCValue]) -> [String] {
        forms.filter(isAgentQuestion).compactMap { $0["id"].string }
    }

    func openAgentQuestions(in sessionID: String) async throws -> [String] {
        do { return Self.agentQuestions(in: try await forms(sessionID)) }
        catch {
            // A retry can look again if we're offline and haven't tried the POST yet.
            if error.provesRequestWasNotSent { throw error }
            // A forms error needn't prevent sending. Once posted, never guess which questions were there.
            return []
        }
    }

    /// OpenCode reads a message only after the open question ends, so writing one instead of answering ends it.
    func leaveOpen(_ questions: [String], in sessionID: String) async -> Set<String> {
        guard !questions.isEmpty else { return [] }
        // OpenCode already has the message, so this goes on even when the call or screen that sent it closes.
        return await Task {
            var settled: Set<String> = []
            var missing: Set<String> = []
            for question in questions {
                do {
                    try await cancelForm(sessionID, formID: question, message: Self.wroteInstead)
                    settled.insert(question)
                } catch let error as OCError where error.status == 409 {
                    // This endpoint's conflict means that the form was already settled.
                    settled.insert(question)
                } catch let error as OCError where error.status == 404 {
                    // A 404 can also name the session or location, so confirm what is pending.
                    missing.insert(question)
                } catch {
                    // A lost connection isn't evidence the question closed.
                }
            }
            if !missing.isEmpty, let pending = try? await forms(sessionID) {
                settled.formUnion(missing.subtracting(pending.compactMap { $0["id"].string }))
            }
            return settled
        }.value
    }

    func attachmentData(_ attachment: OCMessageAttachment) async throws -> Data {
        if let bytes = attachment.inlineData { return bytes }
        return try await api.data(attachmentPath(attachment))
    }

    func downloadAttachment(_ attachment: OCMessageAttachment) async throws -> URL {
        try await api.download(attachmentPath(attachment))
    }

    func assets(_ sessionID: String, cursor: String? = nil, limit: Int = 50) async throws -> OCSessionAssetPage {
        guard (1...100).contains(limit) else { throw OCError("Choose an asset page size from 1 to 100.") }
        var query = ["order": "desc", "limit": String(limit)]
        query["cursor"] = cursor
        let response = try await api.get("/api/experimental/session/" + OCAPI.segment(sessionID) + "/asset", query: query)
        let assets = try Self.rows(response).map { try OCSessionAsset(raw: $0, sessionID: sessionID) }
        return OCSessionAssetPage(rows: assets, next: response["cursor"]["next"].string)
    }

    func downloadAsset(_ asset: OCSessionAsset) async throws -> URL {
        guard let blobID = asset.blobID else { throw OCError("OpenCode did not provide original bytes for this asset.") }
        return try await api.download("/api/experimental/blob/" + OCAPI.segment(blobID) + "/content")
    }

    private func attachmentPath(_ attachment: OCMessageAttachment) throws -> String {
        guard let hash = attachment.mediaHash else { throw OCError("OpenCode did not provide bytes for this attachment.") }
        return "/api/experimental/media/" + hash
    }

    static func path(_ id: String) -> String { "/api/session/" + OCAPI.segment(id) }

    private static func formPath(_ id: String, _ form: String) -> String { path(id) + "/form/" + OCAPI.segment(form) }

    private static func prompt(_ text: String, files: [OCPromptFile], agents: [String]) -> [String: OCValue] {
        var body = ["text": OCValue.string(text)]
        if !files.isEmpty { body["files"] = .array(files.map(\.encoded)) }
        if !agents.isEmpty { body["agents"] = .array(agents.map { ["name": .string($0)] }) }
        return body
    }

    private static func rows(_ response: OCValue) throws -> [OCValue] {
        guard case .array(let rows) = response["data"] else { throw invalidResponse() }
        return rows
    }

    private static func object(_ response: OCValue) throws -> OCValue {
        guard case .object = response["data"] else { throw invalidResponse() }
        return response["data"]
    }

    private static func invalidResponse() -> OCError { OCError("OpenCode did not confirm this session request.") }
}

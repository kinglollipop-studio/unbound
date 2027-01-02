import Foundation
import Observation
import SwiftUI

struct OCTaskLaunch: Codable, Equatable, Sendable {
    let parentID: String
    let text: String
    var sessionID = OCSessionClient.newSessionID()
    var messageID = OCSessionClient.newMessageID()

    var title: String {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = words.split(whereSeparator: \.isNewline).first ?? Substring(words)
        return line.count > 80 ? String(line.prefix(79)) + "…" : String(line)
    }

    /// Without an agent, OpenCode runs a task with the main chat's agent and its
    /// model. An agent it doesn't have would never answer, so ask first.
    private static func worker(in directory: String?, client: OCSessionClient) async -> String? {
        guard let directory else { return nil }
        // The first list for a folder OpenCode hasn't opened yet is empty; it fills a moment later.
        for attempt in 0..<8 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled,
                  let response = try? await client.api.get("/api/agent", query: OCAPI.location(directory)) else { return nil }
            let agents = response["data"].array.compactMap { $0["id"].string }
            if !agents.isEmpty { return agents.first { $0 == "general" } }
        }
        return nil
    }

    /// The task uses its agent's model unless the owner chose one for it.
    func submit(_ client: OCSessionClient, titleOverride: String? = nil, model: OCModelReference? = nil,
                verifiedParent: OCSession? = nil) async throws {
        try Task.checkCancellation()
        let requestedTitle = titleOverride ?? title
        var fields: OCValue = [
            "id": .string(sessionID), "parentID": .string(parentID), "title": .string(requestedTitle),
        ]
        let parent: OCSession?
        if let verifiedParent { parent = verifiedParent }
        else { parent = try? await client.session(parentID) }
        if let agent = await Self.worker(in: parent?.directory, client: client) { fields["agent"] = .string(agent) }
        // A task copies its parent's metadata only when it is given none of its own.
        if let parent { fields["metadata"] = parent.metadata(ownerStarted: sessionID) }
        if let model { fields["model"] = model.native }
        let response = try await client.api.send("POST", "/api/session", body: fields)
        let created = try OCSession(raw: response["data"])
        guard created.id == sessionID, created.parentID == parentID else {
            throw OCError("OpenCode returned a task for another conversation.")
        }
        // Reusing a child that was created before its prompt was refused keeps its ID,
        // but OpenCode returns that existing session's old title, so update it.
        if created.raw["title"].string != requestedTitle {
            _ = try? await client.api.send("PATCH", "/api/session/" + OCAPI.segment(sessionID),
                                           body: ["title": .string(requestedTitle)])
        }
        try await sendPrompt(client, exact: verifiedParent != nil)
    }

    typealias ReceiptReadGuard = @MainActor @Sendable () -> Bool

    /// Reads the exact native prompt slot, not the child's existence or its first arbitrary message.
    func admittedPrompt(in client: OCSessionClient, whileReadable: ReceiptReadGuard? = nil) async throws -> String? {
        if let whileReadable, !(await whileReadable()) { throw CancellationError() }
        // OpenCode promotes an inbox entry into history; read the inbox first so it cannot slip between reads.
        let inbox = try await client.inbox(sessionID)
        if let whileReadable, !(await whileReadable()) { throw CancellationError() }
        if let item = inbox.first(where: { $0["id"].string == messageID }) {
            guard item["sessionID"].string == sessionID, item["type"].string == "user",
                  let text = item["payload"]["text"].string else {
                throw OCError("OpenCode returned a different task prompt.")
            }
            return text
        }
        do {
            let message = try await client.message(sessionID, messageID: messageID)
            guard message.type == "user", let text = message.text else {
                throw OCError("OpenCode returned a different task prompt.")
            }
            return text
        } catch let error as OCError where error.status == 404 {
            return nil
        }
    }

    /// For an interrupted start, never create the same child again or replace an admitted prompt.
    func resume(_ child: OCSession, in client: OCSessionClient) async throws {
        guard child.id == sessionID, child.parentID == parentID, child.startedByOwner, child.archivedAt == nil else {
            throw OCError("OpenCode returned a task that cannot be resumed for this suggestion.")
        }
        if let admitted = try await admittedPrompt(in: client) {
            guard admitted.utf8.elementsEqual(text.utf8) else { throw OCError("This task already received different instructions.") }
            return
        }
        try await sendPrompt(client, exact: true)
    }

    private func sendPrompt(_ client: OCSessionClient, exact: Bool) async throws {
        func matches(_ delivered: String?) -> Bool {
            guard let delivered else { return false }
            return exact ? delivered.utf8.elementsEqual(text.utf8) : delivered == text
        }
        try Task.checkCancellation()
        do {
            let receipt = try await client.send(sessionID, messageID: messageID, text: text)
            guard matches(receipt["payload"]["text"].string) else { throw OCError("This task received different instructions.") }
        } catch {
            try Task.checkCancellation()
            // A retry can receive a conflict after the original request entered
            // the inbox or history. Only the original text and identity settle it.
            let queued = try? await client.inbox(sessionID)
            if queued?.contains(where: {
                $0["id"].string == messageID && $0["sessionID"].string == sessionID
                    && $0["type"].string == "user" && matches($0["payload"]["text"].string)
            }) == true { return }
            let message = try? await client.message(sessionID, messageID: messageID)
            try Task.checkCancellation()
            guard message?.type == "user", matches(message?.text) else { throw error }
        }
    }
}

struct OCTaskDraft: Codable, Equatable {
    var text = ""
    var pending: OCTaskLaunch?
    /// The child session an earlier attempt created before its prompt failed.
    var createdSessionID: String?
    var recordingCheckpoints: [OCKeptRecording.Checkpoint]?

    static func read(at path: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: path.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path))
    }

    func store(at path: URL) throws {
        let fm = FileManager.default
        if self == Self() {
            if fm.fileExists(atPath: path.path) { try fm.removeItem(at: path) }
            return
        }
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let bytes = try JSONEncoder().encode(self)
        #if os(iOS)
        // Dictated words are saved while the device is locked too.
        try bytes.write(to: path, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try bytes.write(to: path, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        #endif
    }
}

struct OCTaskDraftScope: Hashable {
    let profile: String
    let parentID: String

    var path: URL { OCDraftFile.path(profile: profile, id: "task-composer:" + parentID) }
}

/// An explicitly reviewed reply task, saved before the first write to OpenCode.
/// Reuse the protected task-delivery file format, in a separate slot per exact offer and pairing.
struct OCReplyTaskRecovery {
    let path: URL
    let launch: OCTaskLaunch
    private let actionKey: String

    init(api: OCAPI, profile: String, messageID: String, action: OCReplyFollowUp, launch: OCTaskLaunch) {
        let fields = [action.kind.rawValue, action.label, action.request]
        let offer = fields.map { "\($0.utf8.count):\($0)" }.joined()
        let scope = "reply-task:" + api.pendingTaskScope
        path = OCDraftFile.path(profile: profile, id: scope + ":" + launch.sessionID + ":" + messageID)
        actionKey = OCDraftFile.path(profile: scope, id: offer).lastPathComponent
        self.launch = launch
    }

    func pending() throws -> OCTaskLaunch? {
        let draft = try OCTaskDraft.read(at: path)
        guard let saved = draft.pending else { return nil }
        guard draft.text == actionKey, saved.parentID == launch.parentID, saved.sessionID == launch.sessionID,
              saved.messageID == launch.messageID,
              !saved.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OCError("The unfinished launch belongs to a different offer. Nothing was sent.")
        }
        return saved
    }

    func keep(_ reviewed: OCTaskLaunch) throws {
        try OCTaskDraft(text: actionKey, pending: reviewed).store(at: path)
    }

    func confirm(_ text: String) throws {
        guard let saved = try pending(), saved.text.utf8.elementsEqual(text.utf8) else { return }
        try OCTaskDraft().store(at: path)
    }
}

/// A pending launch belongs to its original destination even when the Tasks
/// view is torn down for another channel. Reopening attaches to any live send.
@MainActor @Observable
final class OCTaskDraftState {
    private final class Reference {
        weak var value: OCTaskDraftState?
        init(_ value: OCTaskDraftState) { self.value = value }
    }

    private static var opened: [URL: Reference] = [:]
    // Keep an unwritable edit in memory across navigation until it can be saved.
    private static var unsaved: [URL: OCTaskDraftState] = [:]

    private(set) var draft = OCTaskDraft()
    private(set) var ready = false
    private(set) var saveFailed = false
    private(set) var issue: String?
    private(set) var submitting = false
    let dictation = OCDictation()
    private let scope: OCTaskDraftScope
    private let path: URL

    private init(scope: OCTaskDraftScope, path: URL) {
        self.scope = scope
        self.path = path
        load()
    }

    static func open(_ scope: OCTaskDraftScope, draftDirectory: URL? = nil) -> OCTaskDraftState {
        let path = draftDirectory?.appending(component: scope.path.lastPathComponent) ?? scope.path
        if let state = opened[path]?.value { return state }
        opened = opened.filter { $0.value.value != nil }
        let state = OCTaskDraftState(scope: scope, path: path)
        opened[path] = Reference(state)
        return state
    }

    func load() {
        guard !ready else { return }
        do {
            let stored = try OCTaskDraft.read(at: path)
            if let pending = stored.pending, pending.parentID != scope.parentID {
                throw OCError("The saved task belongs to another channel.")
            }
            draft = stored
            ready = true
            issue = nil
        } catch {
            issue = "This device couldn’t open the saved task draft."
        }
    }

    var text: String {
        get { draft.text }
        set {
            guard canWriteDraft else { return }
            draft.text = newValue
            dictation.edited(newValue)
            save()
        }
    }

    var canWriteDraft: Bool { ready && draft.pending == nil && !submitting }
    var canLaunch: Bool { ready && !submitting && !dictation.control.canRetry }

    @discardableResult
    func save() -> Bool {
        guard ready, !submitting else { return false }
        return commit(draft, failure: "This device couldn’t save the task draft.")
    }

    /// Publish one draft or one launch only after the file has that same owner.
    private func commit(_ next: OCTaskDraft, failure: String) -> Bool {
        var next = next
        let checkpoint = dictation.checkpoint(for: next.text)
        next.recordingCheckpoints = OCKeptRecording.checkpoints(next.recordingCheckpoints, adding: checkpoint)
        do {
            try next.store(at: path)
            if draft != next { draft = next }
            dictation.draftWasSaved(checkpoint)
            saveFailed = false
            issue = nil
            Self.unsaved.removeValue(forKey: path)
            return true
        } catch {
            saveFailed = true
            issue = failure
            Self.unsaved[path] = self
            return false
        }
    }

    /// Belongs to this draft, so a dictation can finish and send after the view has gone.
    func dictationDestination(start: @escaping @MainActor (OCTaskLaunch) async throws -> Void,
                              onSubmit: @escaping () -> Void = {}) -> OCDictation.Destination {
        .init(text: Binding(get: { self.text }, set: { self.text = $0 }), save: {
            self.canWriteDraft && self.save()
        }, send: {
            let sent = await self.submit(fromDictation: true) { try await start($0) }
            if sent { onSubmit() }
            return sent
        }, place: .init(profile: scope.profile, sessionID: scope.parentID, isNewTask: true),
           acceptsWords: { self.canWriteDraft })
    }

    func submit(fromDictation: Bool = false, _ send: (OCTaskLaunch) async throws -> Void) async -> Bool {
        dictation.discardQuietTake()
        guard canLaunch, !dictation.busy, fromDictation || dictation.delivery == nil else { return false }
        if OCDemoStorage.owns(scope.profile) {
            // Nothing was sent, so there is nothing to retry. The words stay.
            issue = OCDemoServer.needsServer
            return false
        }
        let isRetry = draft.pending != nil
        let launch: OCTaskLaunch
        if let pending = draft.pending {
            launch = pending
        } else {
            let text = draft.text
            guard text.contains(where: { !$0.isWhitespace }) else { return false }
            let createdSessionID = draft.createdSessionID
            launch = OCTaskLaunch(parentID: scope.parentID, text: text,
                                  sessionID: createdSessionID ?? OCSessionClient.newSessionID())
            let next = OCTaskDraft(text: draft.text, pending: launch, createdSessionID: createdSessionID,
                                   recordingCheckpoints: draft.recordingCheckpoints)
            guard commit(next, failure: "This device couldn’t save the task before sending.") else { return false }
        }
        submitting = true
        issue = nil
        defer { submitting = false }
        do { try await send(launch) }
        catch {
            if !isRetry, Self.confirmedNonDelivery(error) {
                var next = draft
                next.pending = nil
                // OpenCode may already have created the child before accepting the prompt failed.
                // Keep its ID so the next edited send reuses that task instead of leaving it empty.
                next.createdSessionID = launch.sessionID
                if commit(next, failure: "This device couldn’t save the task draft.") {
                    issue = "OpenCode didn’t start this task. " + OCServerSelection.explain(error)
                }
            } else {
                issue = "Couldn’t confirm task delivery. Retry to check this task. " + OCServerSelection.explain(error)
            }
            return false
        }
        _ = commit(OCTaskDraft(recordingCheckpoints: draft.recordingCheckpoints),
                   failure: "OpenCode accepted this task. Retry to clear the saved delivery.")
        dictation.draftWasSent()
        return true
    }

    /// A clear refusal of this attempt means OpenCode didn't take the task, so the words can be
    /// edited and sent again. This is only consulted on the first attempt: a refusal during an
    /// uncertain retry settles that retry, not an earlier launch that may already exist.
    private static func confirmedNonDelivery(_ error: Error) -> Bool {
        if error.provesRequestWasNotSent { return true }
        if error is CancellationError { return false }
        guard let error = error as? OCError, let status = error.status,
              (400..<500).contains(status), ![408, 429].contains(status) else { return false }
        return error.promptRefusal || error.sessionCreationRefused
    }
}

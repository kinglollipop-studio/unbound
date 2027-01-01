import Foundation

/// A recovery copy, never an outbox entry. Older clients only write the sibling Unsent folder.
struct OCParkedTakeBack: Codable, Sendable {
    let sessionID: String
    let observedProjectID: String?
    // The experimental draft did not save its workspace. Record where it was found, not a guessed origin.
    let observedLocation: OCValue
    let draft: OCOutgoing

    static func path(for draftPath: URL) -> URL {
        draftPath.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "HoldRecovery").appending(component: draftPath.lastPathComponent)
    }

    static func load(for draftPath: URL) throws -> [Self] {
        do { return try JSONDecoder().decode([Self].self, from: Data(contentsOf: path(for: draftPath))) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    func keep(for draftPath: URL) throws {
        var kept = try Self.load(for: draftPath)
        // Reopening or editing the ordinary draft must not duplicate this copy or update its source.
        guard !kept.contains(where: { $0.draft == draft }) else { return }
        kept.append(self)
        let path = Self.path(for: draftPath)
        let folder = path.deletingLastPathComponent()
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let bytes = try JSONEncoder().encode(kept)
        #if os(iOS)
        try bytes.write(to: path, options: [.atomic, .completeFileProtectionUnlessOpen])
        #else
        try bytes.write(to: path, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        #endif
    }
}

extension OCSessionClient {
    func ownsHeldPrompt(_ prompt: OCQueuedPrompt, in sessionID: String) -> Bool {
        prompt.scopeID == api.scopeID && prompt.isHeld && prompt.raw["sessionID"].string == sessionID
    }

    /// Only an explicit Send now changes the original native item. This is not a second prompt.
    func steerHeldPrompt(_ prompt: OCQueuedPrompt, in sessionID: String) async throws {
        guard ownsHeldPrompt(prompt, in: sessionID) else {
            throw OCError("This message isn’t held in this conversation.")
        }
        try await steerQueuedPrompt(prompt, in: sessionID)
    }

    /// Read the editable content before deletion: stock OpenCode releases the queued item's media on cancellation.
    func draftForHold(_ prompt: OCQueuedPrompt, in sessionID: String) async throws -> OCOutgoing {
        guard ownsHeldPrompt(prompt, in: sessionID),
              let text = prompt.raw["payload"]["text"].string else {
            throw OCError("This message isn’t held in this conversation.")
        }
        let payload = prompt.raw["payload"]
        guard prompt.files.count == payload["files"].array.count else {
            throw OCError("OpenCode didn’t provide all of this held message’s attachments.")
        }
        var files: [OCComposeFile] = []
        for attachment in prompt.files {
            let data = try await attachmentData(attachment)
            files.append(OCComposeFile(name: attachment.name ?? "Attachment", mime: attachment.mimeType, data: data))
        }
        let sent = OCSentText.read(prompt.raw, text: text)
        let pastes = sent.pastes.map { OCPastedText($0) }
        let agents = payload["agents"].array.compactMap { $0["name"].string }
        return OCOutgoing(id: prompt.id, text: sent.words, files: files, mentionedAgents: agents.isEmpty ? nil : agents,
                          replyTo: sent.reply, pastes: pastes.isEmpty ? nil : pastes)
    }
}

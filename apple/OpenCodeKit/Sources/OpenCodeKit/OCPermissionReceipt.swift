import SwiftUI

/// What the last answer to a request did, and the way back from it.
struct OCPermissionReceipt: Equatable, Identifiable {
    enum Outcome: Equatable {
        /// Nothing was saved, so there is nothing to take back.
        case once
        /// Undo removes these from OpenCode's saved permissions.
        case saved(session: OCSession, [OCSavedPermission])
        /// Undo removes these from the project's configuration file.
        case written(OCPermissionGrant.Written)
        /// The same choice was saved before, so there is nothing new to take back.
        case alreadySaved
        case denied(chat: String, text: String, messageID: String)
        /// Denied with a note. OpenCode passed it on and kept working.
        case redirected
        /// It was answered elsewhere or cancelled first, so this device's answer changed nothing.
        case settled
        case undone, askedAgain

        func message(_ subject: String) -> LocalizedStringResource {
            switch self {
            case .once: "Allowed once: \(subject)"
            case .saved, .written, .alreadySaved: "Always allowed: \(subject)"
            case .denied: "Not allowed: \(subject)"
            case .redirected: "Not allowed: \(subject). Your note was sent."
            case .settled: "Already answered or cancelled: \(subject)"
            case .undone: "It will ask next time. This step already had your OK."
            case .askedAgain: "Asked it to try again"
            }
        }

        var undo: LocalizedStringResource? {
            switch self {
            case .saved, .written: "Undo"
            case .denied: "Try again"
            case .once, .alreadySaved, .redirected, .settled, .undone, .askedAgain: nil
            }
        }
    }

    let id = UUID()
    /// The chat or task page where the person answered.
    let place: String
    /// The message it follows in that chat.
    let after: String?
    /// What was asked, in a few words.
    let subject: String
    var outcome: Outcome

    var message: LocalizedStringResource { outcome.message(subject) }

    /// Receipts by the visible message they follow. The ones that belong after
    /// everything, because no message was there yet, are under nil.
    static func placed(_ receipts: [Self], rows: [String], shown: Set<String>) -> [String?: [Self]] {
        var result: [String?: [Self]] = [:]
        for receipt in receipts {
            guard let after = receipt.after else { result[nil, default: []].append(receipt); continue }
            // A message that isn't loaded any more takes its receipt with it.
            guard let index = rows.lastIndex(of: after) else { continue }
            result[rows[...index].last(where: shown.contains), default: []].append(receipt)
        }
        return result
    }

    /// Receipts and answered questions can follow the same message. An approval that
    /// was asked for once the question was there belongs below its answer.
    static func around(_ decisions: [OCPlacedDecisions], _ receipts: [Self], rows: [OCMessage]) -> (before: [Self], after: [Self]) {
        guard !receipts.isEmpty, !decisions.isEmpty else { return (receipts, []) }
        let ids = Set(decisions.map(\.id))
        guard let question = rows.lastIndex(where: { row in
            row.type == "assistant" && row.parts.contains { $0.raw["id"].string.map(ids.contains) == true }
        }) else { return (receipts, []) }
        let later = Set(rows[question...].map(\.id))
        return (receipts.filter { !later.contains($0.after ?? "") }, receipts.filter { later.contains($0.after ?? "") })
    }
}

/// One answer from a permission card.
struct OCPermissionAnswer {
    let sessionID: String
    let requestID: String
    let decision: OCPermissionDecision
    let action: String
    /// The patterns that OpenCode saves for an Always answer.
    var patterns: [String] = []
    /// Set when OpenCode would save nothing for an Always answer.
    var grant: OCPermissionGrant?
    /// The saved permissions from before this answer, when they could be read.
    var known: Set<String>?
    var message: String?
    var subject = ""
    let place: String
    var after: String?

    /// The owner’s own words, or the standard ones for a denial.
    var feedback: String? { message ?? decision.feedback }
}

extension OCWorkspace {
    func permissionProjectTitle(for sessionID: String, task: OCTaskRecord? = nil) -> String? {
        let owner = taskDirectory?.channel(for: sessionID) ?? task?.channel ?? permissionTask(for: sessionID)?.channel
        let channelID = owner?.id ?? openThread(sessionID)?.session.parentID ?? sessionID
        let channel = sessions.first { $0.id == channelID && $0.parentID == nil }
            ?? owner
            ?? openThread(channelID)?.session
        // A folder name can be a generated ID, even when its session is known.
        guard let channel, channel.parentID == nil, channel.appearance.primary || !channel.title.isEmpty else { return nil }
        return channel.sidebarTitle
    }

    private func permissionTask(for sessionID: String) -> OCTaskRecord? {
        if let task = taskDirectory?.tasks.first(where: { $0.id == sessionID && $0.session.parentID != nil }) { return task }
        if let task = taskVisit?.item, task.id == sessionID, task.session.parentID != nil { return task }
        return nil
    }

    /// Answer first, because a configuration change can cancel an open request.
    /// The workspace owns every step: the card closes as soon as OpenCode
    /// reports the answer, before the choice is saved. False when the request no longer waited, so nothing was answered.
    @discardableResult
    func answer(_ answer: OCPermissionAnswer, task: OCTaskRecord? = nil) async throws -> Bool {
        // The notice can appear after the owner leaves the task or its chat.
        let source = answer.grant.map { grant in
            let origin = task ?? permissionTask(for: grant.sessionID)
            let session = openThread(grant.sessionID)?.session ?? origin?.session
            let name: String? = session.flatMap { $0.parentID == nil ? nil : $0.displayName }
            let project = permissionProjectTitle(for: grant.sessionID, task: origin)
            return (name.map { " for “\($0)”" } ?? "") + (project.map { " in “\($0)”" } ?? "")
        } ?? ""
        let client = client
        let reply = Task { () -> Bool in
            do {
                // A busy server can take longer than usual, and giving up would leave it unclear what came of the answer.
                try await client.answerPermission(answer.sessionID, requestID: answer.requestID,
                                                  decision: answer.grant == nil ? answer.decision : .once,
                                                  message: answer.feedback, timeout: 90)
                return true
            } catch let error as OCError where error.permissionMissing || error.missingSessionID == answer.sessionID {
                return false
            }
        }
        let previous = permissionGrantTask
        permissionGrantTask = Task {
            await previous?.value
            guard (try? await reply.value) == true else { return }
            await finish(answer, source: source)
        }
        do {
            let arrived = try await reply.value
            permissionSlot(sessionID: answer.sessionID, requestID: answer.requestID).isTold = true
            settleApproval(answer.sessionID, requestID: answer.requestID)
            if !arrived { addSettledReceipt(subject: answer.subject, place: answer.place, after: answer.after) }
            return arrived
        } catch {
            if isSettled(answer.sessionID, answer.requestID) {
                // Its card is gone, so the error has no other place.
                permissionNotice = String(localized: "“\(answer.subject)” was answered, but it’s unclear if your answer counted. ")
                    + OCServerSelection.explain(error)
            }
            // Only the reply to this answer may have been lost.
            checkPendingApprovals(again: true)
            throw error
        }
    }

    private func finish(_ answer: OCPermissionAnswer, source: String) async {
        let outcome: OCPermissionReceipt.Outcome
        switch answer.decision {
        case .once:
            // A task's page has no conversation for the line to stay in.
            guard answer.after != nil else { return }
            outcome = .once
        case .reject:
            // The owner’s own note already says how to go on. A plain no can still be taken back.
            if answer.message != nil {
                outcome = .redirected
            } else {
                guard let request = await retryRequest(for: answer.sessionID) else { return }
                outcome = .denied(chat: request.chat, text: request.text, messageID: OCSessionClient.newMessageID())
            }
        case .always:
            if let grant = answer.grant {
                do {
                    outcome = .written(try await grant.save(api: api))
                    permissionNotice = nil
                } catch {
                    permissionNotice = "Allowed once\(source), but not always. " + OCServerSelection.explain(error)
                    return
                }
            } else {
                outcome = await savedOutcome(answer)
            }
        }
        let receipt = OCPermissionReceipt(place: answer.place, after: answer.after, subject: answer.subject, outcome: outcome)
        permissionReceipts = permissionReceipts.suffix(49) + [receipt]
        AccessibilityNotification.Announcement(String(localized: receipt.message)).post()
    }

    /// Only what this answer added may be taken back.
    private func savedOutcome(_ answer: OCPermissionAnswer) async -> OCPermissionReceipt.Outcome {
        // Without the list from before, a rule that another answer saved looks the same. It isn't this one's to take back.
        guard let known = answer.known, let session = try? await client.session(answer.sessionID),
              let rows = try? await OCSavedPermissionClient(api: api, session: session).list() else { return .alreadySaved }
        let added = rows.filter { row in
            row.action == answer.action && answer.patterns.contains(row.resource) && !known.contains(row.id)
        }
        return added.isEmpty ? .alreadySaved : .saved(session: session, added)
    }

    /// A task that was turned down reports to the chat that started it, so that chat is the one to ask.
    private func retryRequest(for sessionID: String) async -> (chat: String, text: String)? {
        guard let asking = await knownSession(sessionID) else { return nil }
        var chat = asking
        var seen: Set = [asking.id]
        while let parent = chat.parentID, seen.insert(parent).inserted, let next = await knownSession(parent) {
            chat = next
        }
        let text = chat.id == asking.id
            ? String(localized: "I didn’t mean to say no to that step. Please try it again.")
            : String(localized: "I didn’t mean to say no when the task “\(asking.sidebarTitle)” asked to go ahead. Please have it try that step again.")
        return (chat.id, text)
    }

    /// Workers aren't always in the sidebar's list.
    private func knownSession(_ id: String) async -> OCSession? {
        if let session = sessions.first(where: { $0.id == id }) { return session }
        return try? await client.session(id)
    }

    func undo(_ receipt: OCPermissionReceipt) async {
        guard undoingReceipts.insert(receipt.id).inserted else { return }
        defer { undoingReceipts.remove(receipt.id) }
        let outcome: OCPermissionReceipt.Outcome
        let index = { self.permissionReceipts.firstIndex { $0.id == receipt.id } }
        do {
            switch receipt.outcome {
            case let .saved(session, rows):
                let saved = OCSavedPermissionClient(api: api, session: session)
                var left = rows
                while let row = left.first {
                    try await saved.revoke(row, allowMissing: true)
                    left.removeFirst()
                    // If the next one fails, Undo tries only what is left.
                    if !left.isEmpty, let index = index() { permissionReceipts[index].outcome = .saved(session: session, left) }
                }
                outcome = .undone
            case .written(let written):
                try await written.undo(api: api)
                outcome = .undone
            case let .denied(chat, text, messageID):
                try await client.send(chat, messageID: messageID, text: text, offers: offers(in: chat))
                outcome = .askedAgain
            case .once, .alreadySaved, .redirected, .settled, .undone, .askedAgain: return
            }
        } catch {
            permissionNotice = OCServerSelection.explain(error)
            return
        }
        guard let index = index() else { return }
        permissionReceipts[index].outcome = outcome
        AccessibilityNotification.Announcement(String(localized: permissionReceipts[index].message)).post()
    }
}

/// A short line where the request was. It stays, so a slip can still be put right.
struct OCPermissionReceiptRow: View {
    let workspace: OCWorkspace
    let receipt: OCPermissionReceipt

    @Environment(\.duetPalette) private var palette
    private var working: Bool { workspace.undoingReceipts.contains(receipt.id) }

    private var symbol: String {
        switch receipt.outcome {
        case .once, .saved, .written, .alreadySaved: "checkmark"
        case .denied, .redirected: "xmark"
        case .settled: "info"
        case .undone, .askedAgain: "arrow.uturn.backward"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.footnote.weight(.bold)).accessibilityHidden(true)
            OCDecisionText(String(localized: receipt.message)).fontWeight(.medium).lineLimit(3).truncationMode(.middle)
            if let undo = receipt.outcome.undo {
                Button {
                    Task { await workspace.undo(receipt) }
                } label: {
                    Text(undo).fontWeight(.semibold).foregroundStyle(palette.accentInk).fixedSize()
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(working)
                .padding(.vertical, -9)
                .accessibilityIdentifier("permission.receipt.undo")
            }
        }
        .font(.subheadline).foregroundStyle(palette.userBubbleInk)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(palette.userBubble, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.leading, 48)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("permission.receipt")
    }
}

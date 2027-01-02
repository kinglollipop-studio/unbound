import Foundation
import SwiftUI

/// An approval this device already knows, from its alert or from just before the connection went away.
/// It shows at once. The server then only has to confirm that it still waits.
struct OCPendingApproval: Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// Everything needed to decide is here. An answer names this exact request, so the server can't mix it up.
        case readable
        /// The alert was shortened or leaves something out. Only the server's copy can be allowed.
        case partial
        /// The server listed it after this device showed it.
        case confirmed
    }

    var request: OCPushRequest
    /// What asks, when that isn't the conversation itself.
    var task: String?
    var raw: OCValue
    var state: State
    /// The owner tapped its alert, so it can't just vanish when it was already settled.
    var tapped = false

    var id: String { Self.id(request.sessionID, request.requestID) }
    static func id(_ session: String, _ request: String) -> String { session + "/" + request }

    /// What these ask for is all in the command, address or path. Other tools can add a change or a message
    /// that an alert doesn't carry.
    private static let plainActions: Set = ["shell", "bash", "external_directory", "webfetch", "read"]

    init(request: OCPushRequest, task: String? = nil, raw: OCValue, state: State = .readable) {
        self.request = request
        self.task = task
        self.raw = raw
        self.state = state
    }

    /// `cleared`: the server has withdrawn the alert, so only its own list can still allow this.
    init?(_ message: OCPushMessage, tapped: Bool = false, cleared: Bool = false) {
        guard let request = message.requestTarget, request.kind == .permission,
              let action = message.data["action"].string, !action.isEmpty else { return nil }
        var raw: [String: OCValue] = ["id": .string(request.requestID), "sessionID": .string(request.sessionID)]
        for key in ["action", "resources", "save", "message", "source"] where message.data[key] != .null {
            raw[key] = message.data[key]
        }
        func words(_ key: String) -> [String] { message.data[key].array.compactMap(\.string).filter { !$0.isEmpty } }
        // The server says how many there are when it left some out.
        let listed = message.data["resources"].array.count
        let whole = !cleared && message.data["truncated"].bool != true && Self.plainActions.contains(action)
            && !words("resources").isEmpty && words("resources").count == listed
            && (message.data["resourceCount"].int ?? listed) == listed
            && !words("save").isEmpty && words("save").count == message.data["save"].array.count
        self.init(request: request, raw: .object(raw), state: whole ? .readable : .partial)
        self.tapped = tapped
    }
}

/// An answer given with an alert's own button, which goes out without any card.
struct OCAlertAnswer: Identifiable, Sendable {
    let id: UUID
    let target: OCApprovalTarget
    let action: OCApprovalAction
    let outcome: Task<OCApprovalOutcome, Never>
}

/// Every card, list, alert and server check goes by the request's own slot: it waits, is being answered, or is over.
extension OCWorkspace {
    /// Alerts can show a request before any read finishes, also when the owner opened the app without tapping one.
    func show(_ approvals: [OCPendingApproval]) {
        guard !deactivated else { return }
        var added = false
        for approval in approvals {
            if isSettled(approval.request.sessionID, approval.request.requestID) {
                if approval.tapped { close(approval) }
            } else if pendingApprovals[approval.id] != nil {
                // The alert knows which chat this belongs to.
                pendingApprovals[approval.id]?.request = approval.request
                if approval.tapped { pendingApprovals[approval.id]?.tapped = true }
            } else if knownRow(approval.request.sessionID)?.archivedAt == nil {
                pendingApprovals[approval.id] = approval
                added = true
            }
        }
        if added { checkPendingApprovals() }
    }

    /// Those of one conversation or task that no list from the server shows yet, the oldest first.
    func pendingApprovals(in conversation: String, except listed: Set<OCPushRequest.Anchor> = []) -> [OCPendingApproval] {
        pendingApprovals.values.filter { approval in
            belongs(approval, to: conversation) && !listed.contains(approval.request.anchor)
        }.sorted { $0.request.requestID < $1.request.requestID }
    }

    /// To its channel, the task that asks, or the task that started that one.
    private func belongs(_ approval: OCPendingApproval, to conversation: String) -> Bool {
        let request = approval.request
        return [request.conversationID, request.sessionID, knownRow(request.sessionID)?.parentID].contains(conversation)
    }

    func askerTitle(_ approval: OCPendingApproval, in conversation: String) -> String? {
        let owner = approval.request.sessionID
        guard owner != conversation else { return nil }
        return approval.task ?? knownRow(owner)?.sidebarTitle ?? String(localized: "a task")
    }

    /// A session this device has read before. Workers aren't always in the sidebar's list.
    func knownRow(_ id: String) -> OCSession? {
        openThread(id)?.session
            ?? thread?.childSessions.first { $0.id == id }
            ?? taskDirectory?.tasks.first { $0.id == id }?.session
            ?? taskDirectory?.channels.first { $0.id == id }
            ?? sessions.first { $0.id == id }
    }

    /// What was open when the connection went away stays on screen, until the server says that it is settled.
    func keepApprovals() {
        var visited = Set<ObjectIdentifier>()
        for chat in [thread, shownOrigin].compactMap({ $0 }) + readerThreads {
            guard visited.insert(ObjectIdentifier(chat)).inserted, chat.session.archivedAt == nil else { continue }
            // A task's own page can be open. Its requests still belong to the channel.
            let channel = taskDirectory?.channel(for: chat.id)?.id ?? chat.session.parentID ?? chat.id
            for row in chat.permissions {
                guard let request = row["id"].string, row["sessionID"].string == chat.id else { continue }
                keep(.init(conversationID: channel, sessionID: chat.id, requestID: request, kind: .permission), task: nil, raw: row)
            }
            for (task, ask) in answerableTaskDecisions(under: chat.session) where ask.kind == .permission {
                keep(.init(conversationID: channel, sessionID: ask.sessionID, requestID: ask.requestID, kind: .permission),
                     task: task.title, raw: ask.raw)
            }
        }
        for (id, approval) in pendingApprovals where approval.state == .confirmed { pendingApprovals[id]?.state = .readable }
    }

    private func keep(_ request: OCPushRequest, task: String?, raw: OCValue) {
        guard !isSettled(request.sessionID, request.requestID) else { return }
        let new = OCPendingApproval(request: request, task: task, raw: raw)
        var approval = pendingApprovals[new.id] ?? new
        approval.raw = raw
        approval.state = .readable
        pendingApprovals[new.id] = approval
    }

    func isSettled(_ session: String, _ request: String) -> Bool {
        permissionSlot(sessionID: session, requestID: request).answered
    }

    /// The card of a request follows an answer from its alert like one of its own: it waits, closes, or says what went wrong.
    func follow(_ answer: OCAlertAnswer) {
        let request = answer.target
        guard !deactivated, request.kind == .permission else { return }
        permissionSlot(sessionID: request.sessionID, requestID: request.requestID).submission.start(answer.action.decision) { [self] in
            let outcome = await answer.outcome.value
            if let reason = outcome.notSent {
                checkPendingApprovals(again: true)
                throw OCError(reason)
            }
            // The alert's own result already said what came of it.
            permissionSlot(sessionID: request.sessionID, requestID: request.requestID).isTold = true
            settleApproval(request.sessionID, requestID: request.requestID)
        } onSuccess: {}
    }

    /// Asks the server whether they still wait. After a change, what it said before no longer counts, and a new check
    /// starts beside one that is under way, because that one can hang on a connection that no longer works.
    func checkPendingApprovals(again: Bool = false) {
        guard !deactivated, !sceneInBackground else { return }
        for (id, approval) in pendingApprovals where again || (approval.state != .confirmed && approvalChecks[id, default: 0] == 0) {
            if approval.state == .confirmed { pendingApprovals[id]?.state = .readable }
            approvalChecks[id, default: 0] += 1
            check(approval.request, id: id)
        }
    }

    private func check(_ request: OCPushRequest, id: String) {
        Task(priority: .userInitiated) { [weak self] in
            var limit = self?.reconnectTimeout ?? 10
            var failures = 0
            defer { self?.approvalChecks[id, default: 1] -= 1 }
            while failures < 3 {
                guard let self, let state = pendingApprovals[id]?.state, state != .confirmed,
                      !deactivated, !sceneInBackground else { return }
                let client = client
                let epoch = taskConnectionEpoch, revision = decisionEventRevision
                do {
                    let rows = try await OCAPI.$readTimeout.withValue(limit) { try await client.permissions(request.sessionID) }
                    // Something happened to this conversation's requests meanwhile, so the list can be from before it.
                    if decisionEvent(for: request.sessionID, since: revision) { continue }
                    accept(rows, for: id, isCurrent: epoch == taskConnectionEpoch && !decisionChanged(for: request.sessionID, since: revision))
                    continue
                } catch let error as OCError where error.missingSessionID == request.sessionID {
                    return accept([], for: id, isCurrent: true)
                } catch {}
                // The first read can go to a connection that stopped working, so it gives up soon. A slow server gets longer.
                failures += 1
                limit = min(limit * 3, 90)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// A list from before this connection still says what is asked, but not that it still waits.
    private func accept(_ rows: [OCValue], for id: String, isCurrent: Bool) {
        // A newer list can arrive first.
        guard var approval = pendingApprovals[id], approval.state != .confirmed, !deactivated else { return }
        guard let row = rows.first(where: {
            $0["sessionID"].string == approval.request.sessionID && $0["id"].string == approval.request.requestID
        }) else {
            return close(approval)
        }
        approval.raw = row
        approval.state = isCurrent ? .confirmed : .readable
        pendingApprovals[id] = approval
    }

    /// Somebody else settled it. Who tapped its alert reads that, instead of finding nothing.
    private func close(_ approval: OCPendingApproval) {
        let request = approval.request
        let slot = permissionSlot(sessionID: request.sessionID, requestID: request.requestID)
        // An answer that is still on its way says for itself what came of it.
        if approval.tapped, !slot.submission.isBusy, !slot.isTold {
            slot.isTold = true
            addSettledReceipt(subject: OCPermissionCard.subject(of: approval.raw), place: request.conversationID,
                              after: openThread(request.conversationID)?.timelineRows.last?.id)
        }
        settleApproval(request.sessionID, requestID: request.requestID)
    }

    /// The request is over. Its alert, or a read from before, must not bring it back.
    func settleApproval(_ session: String, requestID: String) {
        permissionSlot(sessionID: session, requestID: requestID).answered = true
        pendingApprovals[OCPendingApproval.id(session, requestID)] = nil
        forgetEarlyTaskDecisions { waiting in
            waiting.task.id == session && waiting.decisions.contains { $0.requestID == requestID && $0.kind == .permission }
        }
        #if os(iOS)
        OCNotificationDelegate.forgetApproval(requestID, api: api)
        #endif
    }

    /// An event can leave out the conversation, or even the request.
    func settleApprovals(request: String?, owner: String?) {
        guard let request else { return checkPendingApprovals(again: true) }
        if let held = pendingApprovals.values.first(where: { $0.request.requestID == request }) {
            close(held)
        } else if let owner {
            permissionSlot(sessionID: owner, requestID: request).answered = true
        }
    }

    /// An archived or deleted conversation asks for nothing, and neither do its tasks.
    func forgetApprovals(of conversation: String) {
        for (id, approval) in pendingApprovals where belongs(approval, to: conversation) { pendingApprovals[id] = nil }
    }

    func addSettledReceipt(subject: String, place: String, after: String?) {
        let receipt = OCPermissionReceipt(place: place, after: after, subject: subject, outcome: .settled)
        permissionReceipts = permissionReceipts.suffix(49) + [receipt]
        AccessibilityNotification.Announcement(String(localized: receipt.message)).post()
    }
}
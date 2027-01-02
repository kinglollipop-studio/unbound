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

    let request: OCPushRequest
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

    init?(_ message: OCPushMessage, tapped: Bool = false) {
        guard let request = message.requestTarget, request.kind == .permission,
              let action = message.data["action"].string, !action.isEmpty else { return nil }
        var raw: [String: OCValue] = ["id": .string(request.requestID), "sessionID": .string(request.sessionID)]
        for key in ["action", "resources", "save", "message", "source"] where message.data[key] != .null {
            raw[key] = message.data[key]
        }
        func words(_ key: String) -> [String] { message.data[key].array.compactMap(\.string).filter { !$0.isEmpty } }
        // The server says how many there are when it left some out.
        let listed = message.data["resources"].array.count
        let whole = message.data["truncated"].bool != true && Self.plainActions.contains(action)
            && !words("resources").isEmpty && words("resources").count == listed
            && (message.data["resourceCount"].int ?? listed) == listed
            && !words("save").isEmpty && words("save").count == message.data["save"].array.count
        self.init(request: request, raw: .object(raw), state: whole ? .readable : .partial)
        self.tapped = tapped
    }
}

extension OCWorkspace {
    /// Alerts can show a request before any read finishes, also when the owner opened the app without tapping one.
    func show(_ approvals: [OCPendingApproval]) {
        guard !deactivated else { return }
        var added = false
        for approval in approvals {
            if isSettled(approval.request.sessionID, approval.request.requestID) {
                if approval.tapped { close(approval) }
            } else if pendingApprovals[approval.id] != nil {
                if approval.tapped { pendingApprovals[approval.id]?.tapped = true }
            } else {
                pendingApprovals[approval.id] = approval
                added = true
            }
        }
        if added { checkPendingApprovals() }
    }

    /// Those of one conversation that no list from the server shows yet, the oldest first.
    func pendingApprovals(in conversation: String, except listed: Set<OCPushRequest.Anchor> = []) -> [OCPendingApproval] {
        pendingApprovals.values.filter { approval in
            approval.request.conversationID == conversation && !listed.contains(approval.request.anchor)
        }.sorted { $0.request.requestID < $1.request.requestID }
    }

    func askerTitle(_ approval: OCPendingApproval) -> String? {
        let owner = approval.request.sessionID
        guard owner != approval.request.conversationID else { return nil }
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
        for chat in [thread, shownOrigin].compactMap({ $0 }) where chat.session.archivedAt == nil {
            for row in chat.permissions {
                guard let request = row["id"].string, row["sessionID"].string == chat.id else { continue }
                keep(.init(conversationID: chat.id, sessionID: chat.id, requestID: request, kind: .permission), task: nil, raw: row)
            }
            for (task, ask) in answerableTaskDecisions(under: chat.session) where ask.kind == .permission {
                keep(.init(conversationID: chat.id, sessionID: ask.sessionID, requestID: ask.requestID, kind: .permission),
                     task: task.title, raw: ask.raw)
            }
        }
        for (id, approval) in pendingApprovals where approval.state == .confirmed { pendingApprovals[id]?.state = .readable }
    }

    private func keep(_ request: OCPushRequest, task: String?, raw: OCValue) {
        guard !isSettled(request.sessionID, request.requestID) else { return }
        var approval = OCPendingApproval(request: request, task: task, raw: raw)
        approval.tapped = pendingApprovals[approval.id]?.tapped == true
        pendingApprovals[approval.id] = approval
    }

    func isSettled(_ session: String, _ request: String) -> Bool {
        settledApprovals.contains(OCPendingApproval.id(session, request)) || hasAnswered(session, requestID: request)
    }

    /// Asks the server whether they still wait. A new connection asks again without waiting for an older read,
    /// because that one can hang on a connection that no longer works.
    func checkPendingApprovals(again: Bool = false) {
        guard !deactivated, !sceneInBackground else { return }
        if again { approvalCheckRound &+= 1 }
        for (id, approval) in pendingApprovals where again || approvalChecks[id, default: 0] == 0 {
            approvalChecks[id, default: 0] += 1
            check(approval.request, id: id, round: approvalCheckRound)
        }
    }

    private func check(_ request: OCPushRequest, id: String, round: UInt64) {
        Task(priority: .userInitiated) { [weak self] in
            var limit = self?.reconnectTimeout ?? 10
            defer { self?.approvalChecks[id, default: 1] -= 1 }
            for attempt in 0..<3 {
                guard let self, pendingApprovals[id] != nil, !deactivated, !sceneInBackground,
                      attempt == 0 || round == approvalCheckRound else { return }
                let client = client
                do {
                    let rows = try await OCAPI.$readTimeout.withValue(limit) { try await client.permissions(request.sessionID) }
                    return accept(rows, for: id)
                } catch let error as OCError where error.missingSessionID == request.sessionID {
                    return accept([], for: id)
                } catch {}
                // The first read can go to a connection that stopped working, so it gives up soon. A slow server gets longer.
                limit = min(limit * 3, 90)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func accept(_ rows: [OCValue], for id: String) {
        guard var approval = pendingApprovals[id], !deactivated else { return }
        guard let row = rows.first(where: {
            $0["sessionID"].string == approval.request.sessionID && $0["id"].string == approval.request.requestID
        }) else {
            return close(approval)
        }
        approval.raw = row
        approval.state = .confirmed
        if pendingApprovals[id] != approval { pendingApprovals[id] = approval }
    }

    /// Somebody else settled it. Who tapped its alert reads that, instead of finding nothing.
    private func close(_ approval: OCPendingApproval) {
        let request = approval.request
        // An answer that is still on its way says for itself what came of it.
        if approval.tapped, !isAnswering(request.sessionID, requestID: request.requestID),
           !hasAnswered(request.sessionID, requestID: request.requestID), toldApprovals.insert(approval.id).inserted {
            addSettledReceipt(subject: OCPermissionCard.subject(of: approval.raw), place: request.conversationID,
                              after: openThread(request.conversationID)?.timelineRows.last?.id)
        }
        settleApproval(request.sessionID, requestID: request.requestID)
    }

    /// The request is over. Its alert, or a read from before, must not bring it back.
    func settleApproval(_ session: String, requestID: String) {
        let id = OCPendingApproval.id(session, requestID)
        settledApprovals.insert(id)
        pendingApprovals[id] = nil
        forgetEarlyTaskDecisions { waiting in
            waiting.task.id == session && waiting.decisions.contains { $0.requestID == requestID && $0.kind == .permission }
        }
        #if os(iOS)
        OCNotificationDelegate.forgetApproval(requestID, api: api)
        #endif
    }

    /// An event can leave out the conversation, or even the request.
    func settleApprovals(request: String?, owner: String?) {
        for approval in pendingApprovals.values where owner == nil || owner == approval.request.sessionID {
            if request == approval.request.requestID {
                close(approval)
            } else if request == nil {
                checkPendingApprovals(again: true)
                return
            }
        }
        if let request, let owner { settledApprovals.insert(OCPendingApproval.id(owner, request)) }
    }

    func addSettledReceipt(subject: String, place: String, after: String?) {
        let receipt = OCPermissionReceipt(place: place, after: after, subject: subject, outcome: .settled)
        permissionReceipts = permissionReceipts.suffix(49) + [receipt]
        AccessibilityNotification.Announcement(String(localized: receipt.message)).post()
    }
}
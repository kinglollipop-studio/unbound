import Foundation

/// Answers the exact request named by an alert. The server's own pending list decides: a request
/// that is there gets the answer, and one that isn't was already settled.
struct OCApprovalResponder: Sendable {
    /// The server doesn't know the alert's conversation, and nothing shows that the alert came from it.
    struct NotHere: Error {}

    let client: OCSessionClient
    /// Whether the alert is known to come from this client's server. Only then does a missing
    /// conversation mean that its request went away.
    var isAlertsServer = true
    /// A device that is still starting or reconnecting gets this long to reach the server.
    var limit: Duration = .seconds(20)

    /// The request while it still waits, or nil once it doesn't. Reading changes nothing on the
    /// server, so this repeats until the connection is up. Only a refusal by the server ends it early.
    /// A server that knows the conversation settles it, whatever this device saved about the alert.
    func waiting(_ target: OCApprovalTarget, willRead: @MainActor () -> Void = {}) async throws -> OCValue? {
        let deadline = ContinuousClock.now + limit
        while true {
            await willRead()
            do {
                let rows = try await OCAPI.$readTimeout.withValue(8) {
                    switch target.kind {
                    case .permission: try await client.permissions(target.sessionID)
                    case .form: try await client.forms(target.sessionID)
                    }
                }
                return rows.first { $0["id"].string == target.requestID && $0["sessionID"].string == target.sessionID }
            } catch {
                let status = (error as? OCError)?.status ?? 0
                if status == 404 {
                    guard isAlertsServer else { throw NotHere() }
                    // The request went away with its conversation.
                    return nil
                }
                guard !(400..<500).contains(status), ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: min(.milliseconds(500), limit))
                // The system may have paused the app meanwhile. An old answer isn't sent when it returns.
                guard ContinuousClock.now < deadline else { throw error }
            }
        }
    }

    /// True only when the server says that nothing waits there anymore.
    func isSettled(_ target: OCApprovalTarget) async -> Bool {
        do { return try await waiting(target) == nil } catch { return false }
    }

    func answer(target: OCApprovalTarget, action: OCApprovalAction) async -> OCApprovalOutcome {
        guard target.kind == .permission else {
            return .failed(String(localized: "This request needs to be opened in Unbound."))
        }
        let started = ContinuousClock.now
        let row: OCValue
        do {
            guard let found = try await waiting(target) else { return .alreadyAnswered }
            row = found
        } catch is NotHere {
            return .notHere
        } catch {
            return .failed(Self.reason(error))
        }
        // A read that was under way when the system paused the app can still finish after it returns.
        guard ContinuousClock.now - started < limit + .seconds(10) else { return .failed(Self.tooLate) }
        let decision = action.decision
        let saved = row["save"].array.compactMap(\.string).filter { !$0.isEmpty }
        let resources = row["resources"].array.compactMap(\.string).filter { !$0.isEmpty }
        let grant = action == .alwaysAllow && saved.isEmpty
            ? OCPermissionGrant(sessionID: target.sessionID, requestID: target.requestID,
                                action: row["action"].string ?? "", resources: resources)
            : nil
        do {
            try await client.answerPermission(
                target.sessionID, requestID: target.requestID,
                decision: grant == nil ? decision : .once, message: decision.feedback)
        } catch {
            // Another device may have answered first, or only the reply to this answer got lost.
            return await isSettled(target) ? .alreadyAnswered : .failed(Self.reason(error))
        }
        guard let grant else {
            switch decision {
            case .once: return .allowedOnce
            case .always: return .alwaysAllowed
            case .reject: return .declined
            }
        }
        do {
            _ = try await grant.save(api: client.api)
            return .alwaysAllowed
        } catch {
            return .alwaysAllowedNotSaved(Self.reason(error))
        }
    }

    static let tooLate = String(localized: "Couldn’t connect to your server in time.")

    private static func reason(_ error: any Error) -> String {
        error.localizedDescription
    }
}

extension OCApprovalAction {
    var decision: OCPermissionDecision {
        switch self {
        case .allowOnce: .once
        case .alwaysAllow: .always
        case .decline: .reject
        }
    }
}

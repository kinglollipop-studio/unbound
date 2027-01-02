import Foundation
#if canImport(UserNotifications)
import UserNotifications
#endif

/// Which server an approval alert came from, compared with the one a device is using now.
enum OCApprovalServer: Equatable, Sendable {
    case here
    case other(String)
    /// This device can't tell, so only the request itself can.
    case unknown
}

/// Where an approval alert's request lives, carried in the notification's userInfo
/// so the Watch app and the action handler open and answer that exact request.
struct OCApprovalTarget: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case permission
        case form
    }

    let conversationID: String
    /// The session that actually waits for the answer (a task's own session, when a task asks).
    let sessionID: String
    let requestID: String
    let kind: Kind
    /// The folder the request waits in, when the server reported it.
    let directory: String?
    /// The server origin this alert came from, carried so the Watch can tell
    /// whether the alert belongs to the server it is linked to.
    let origin: String?

    var userInfo: [String: String] {
        var fields = [
            "conversationID": conversationID,
            "sessionID": sessionID,
            "requestID": requestID,
            "kind": kind.rawValue,
        ]
        if let directory, !directory.isEmpty { fields["directory"] = directory }
        if let origin, !origin.isEmpty { fields["origin"] = origin }
        return fields
    }

    init(conversationID: String, sessionID: String, requestID: String, kind: Kind,
         directory: String? = nil, origin: String? = nil) {
        self.conversationID = conversationID
        self.sessionID = sessionID
        self.requestID = requestID
        self.kind = kind
        self.directory = directory
        self.origin = origin
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let raw = userInfo[OCApprovalNotifications.targetKey] as? [String: Any]
            ?? (userInfo[OCApprovalNotifications.targetKey] as? [AnyHashable: Any]).map({ dictionary in
                Dictionary(uniqueKeysWithValues: dictionary.compactMap { key, value in
                    (key as? String).map { ($0, value) }
                })
            }),
              let conversationID = raw["conversationID"] as? String, !conversationID.isEmpty,
              let sessionID = raw["sessionID"] as? String, !sessionID.isEmpty,
              let requestID = raw["requestID"] as? String, !requestID.isEmpty,
              let kind = (raw["kind"] as? String).flatMap(Kind.init(rawValue:))
        else { return nil }
        let directory = (raw["directory"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let origin = (raw["origin"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        self.init(conversationID: conversationID, sessionID: sessionID, requestID: requestID, kind: kind,
                  directory: directory, origin: origin)
    }

    /// The origin of a paired HTTPS server, matching what push enrollment uses.
    static func serverOrigin(of server: URL) throws -> String {
        guard server.scheme?.lowercased() == "https",
              var parts = URLComponents(url: server, resolvingAgainstBaseURL: false),
              let host = parts.host, !host.isEmpty else {
            throw OCError("Apple notifications require a paired HTTPS server.")
        }
        parts.host = host.lowercased()
        parts.user = nil
        parts.password = nil
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        if parts.port == 443 { parts.port = nil }
        guard let origin = parts.string else { throw OCError("The server address is invalid.") }
        return origin
    }
}

/// The three buttons an approval alert offers. Allow once is first and nondestructive,
/// so Double Tap invokes it.
enum OCApprovalAction: String, CaseIterable, Sendable {
    case allowOnce = "UNBOUND_ALLOW_ONCE"
    case alwaysAllow = "UNBOUND_ALWAYS_ALLOW"
    case decline = "UNBOUND_DECLINE"

    init?(notificationActionIdentifier: String) {
        guard let action = Self(rawValue: notificationActionIdentifier) else { return nil }
        self = action
    }
}

/// What happened when an alert action answered its request.
enum OCApprovalOutcome: Equatable, Sendable {
    case allowedOnce
    case alwaysAllowed
    case alwaysAllowedNotSaved(String)
    case declined
    case alreadyAnswered
    /// This device isn't connected to the server that sent the alert, so nothing was sent.
    case notHere
    case failed(String)

    /// Also shown when an alert's request is opened and this device's server doesn't have it.
    static let otherServer = String(localized: "This alert seems to come from another server. Open that server in Unbound on your iPhone, then try again.")

    var title: String {
        switch self {
        case .allowedOnce: String(localized: "Allowed once")
        case .alwaysAllowed: String(localized: "Always allowed")
        case .alwaysAllowedNotSaved: String(localized: "Allowed once, not always")
        case .declined: String(localized: "Declined")
        case .alreadyAnswered: String(localized: "Already answered")
        case .notHere: String(localized: "Not sent")
        case .failed: String(localized: "Still open")
        }
    }

    var detail: String {
        switch self {
        case .allowedOnce, .alwaysAllowed, .declined:
            String(localized: "OpenCode received your answer.")
        case .alwaysAllowedNotSaved(let reason):
            String(localized: "OpenCode received your answer, but Always allow wasn’t saved. \(reason)")
        case .alreadyAnswered:
            String(localized: "Nothing is waiting here anymore.")
        case .notHere:
            Self.otherServer
        case .failed(let reason):
            String(localized: "Couldn’t send your answer. \(reason) The request is still open.")
        }
    }

    /// The request may still wait for an answer, so its alert stays.
    var stillOpen: Bool {
        switch self {
        case .notHere, .failed: true
        case .allowedOnce, .alwaysAllowed, .alwaysAllowedNotSaved, .declined, .alreadyAnswered: false
        }
    }

    var symbol: String {
        switch self {
        case .allowedOnce, .alwaysAllowed: "checkmark"
        case .alwaysAllowedNotSaved: "exclamationmark.triangle"
        case .declined: "xmark"
        case .alreadyAnswered: "checkmark"
        case .notHere, .failed: "exclamationmark.triangle"
        }
    }
}

/// Registers the approval categories and actions on the device that displays them.
enum OCApprovalNotifications {
    static let permissionCategory = "UNBOUND_PERMISSION_REQUEST"
    static let targetKey = "unboundApprovalTarget"
    static let outcomeIdentifierPrefix = "unbound.approval.outcome."

    #if canImport(UserNotifications)
    static var categories: Set<UNNotificationCategory> {
        let allowOnce = UNNotificationAction(
            identifier: OCApprovalAction.allowOnce.rawValue, title: String(localized: "Allow once"),
            options: [.foreground, .authenticationRequired])
        let alwaysAllow = UNNotificationAction(
            identifier: OCApprovalAction.alwaysAllow.rawValue, title: String(localized: "Always allow"),
            options: [.foreground, .authenticationRequired])
        let decline = UNNotificationAction(
            identifier: OCApprovalAction.decline.rawValue, title: String(localized: "Decline"),
            options: [.foreground, .destructive])
        return [UNNotificationCategory(
            identifier: permissionCategory, actions: [allowOnce, alwaysAllow, decline],
            intentIdentifiers: [], options: [])]
    }

    static func register() {
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }

    /// Shows a short result banner for an action that ran in the app or in the background.
    static func postOutcome(_ outcome: OCApprovalOutcome) async {
        let content = UNMutableNotificationContent()
        content.title = outcome.title
        content.body = outcome.detail
        content.sound = nil
        let request = UNNotificationRequest(
            identifier: outcomeIdentifierPrefix + UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    static func isOutcomeIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(outcomeIdentifierPrefix)
    }
    #endif
}

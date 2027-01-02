import Foundation

/// One pending request named by a notification, shared by the iPhone and Watch targets.
struct OCPushRequest: Equatable, Sendable {
    enum Kind: String, Hashable, Sendable { case permission, form }

    struct Anchor: Hashable, Sendable {
        let sessionID: String
        let requestID: String
        let kind: Kind
    }

    let conversationID: String
    let sessionID: String
    let requestID: String
    let kind: Kind

    var anchor: Anchor { Anchor(sessionID: sessionID, requestID: requestID, kind: kind) }

    enum Status: Equatable, Sendable { case pending, absent, unavailable }

    func status(from rows: [OCValue]?) -> Status {
        guard let rows else { return .unavailable }
        return isPending(in: rows) ? .pending : .absent
    }

    func isPending(in rows: [OCValue]) -> Bool {
        rows.contains { $0["sessionID"].string == sessionID && $0["id"].string == requestID }
    }
}

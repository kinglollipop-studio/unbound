import Foundation

/// An approval this device already knows from its alert. Nothing shows it yet.
struct OCPendingApproval: Equatable, Sendable {
    enum State: Equatable, Sendable { case readable, partial, confirmed }

    let request: OCPushRequest
    var raw: OCValue
    var state: State

    init?(_ message: OCPushMessage, tapped: Bool = false) {
        guard let request = message.requestTarget else { return nil }
        self.request = request
        raw = .null
        state = .readable
    }
}

extension OCWorkspace {
    func show(_ approvals: [OCPendingApproval]) {}
    func pendingApprovals(in conversation: String) -> [OCPendingApproval] { [] }
}
import Foundation
import Observation

extension OCApprovalTarget {
    /// The push identity saved in Keychain names the server that sent this alert.
    /// An alert without a push envelope can only belong to the connected server.
    static func server(
        for envelope: OCPushEnvelope?, api: URL,
        owner: (String) throws -> String? = { try OCPushKeychain().enrolledOrigin(deviceID: $0) },
        origin: (URL) throws -> String = { try OCPushClient.origin(of: $0) }
    ) -> OCApprovalServer {
        guard let envelope else { return .here }
        guard let enrolled = try? owner(envelope.deviceID), !enrolled.isEmpty,
              let current = try? origin(api), !current.isEmpty else { return .unknown }
        return enrolled == current ? .here : .other(enrolled)
    }
}

/// One answer tapped on an iPhone alert.
struct OCPendingApproval: Identifiable, Sendable {
    let id = UUID()
    let target: OCApprovalTarget
    let action: OCApprovalAction
    let notificationID: String
    let envelope: OCPushEnvelope?
}

/// Answers tapped on alerts, kept outside any screen. Each one waits for its server, is sent
/// once and ends with one result, in the order tapped. A later tap never replaces an earlier one.
@MainActor @Observable
final class OCApprovalQueue {
    private(set) var pending: [OCPendingApproval] = []
    /// What kept an answer waiting, for when its time runs out.
    @ObservationIgnored private var reasons: [UUID: String] = [:]
    @ObservationIgnored private var failed: Set<UUID> = []
    @ObservationIgnored private var last: Task<Void, Never>?
    private let limit: Duration

    /// Time for a phone that is still starting or reconnecting, and short enough for the time
    /// iOS gives an app that was just left.
    init(limit: Duration = .seconds(20)) { self.limit = limit }

    /// `connection` is nil until the alert's own server is the connected one. `send` gets the time
    /// that is left since the tap.
    @discardableResult
    func add(_ item: OCPendingApproval, connection: @escaping @MainActor () -> OCAPI?,
             send: @escaping @MainActor (OCAPI, Duration) async -> OCApprovalOutcome,
             finish: @escaping @MainActor (OCApprovalOutcome) async -> Void) -> Task<Void, Never> {
        pending.append(item)
        let earlier = last
        let deadline = ContinuousClock.now + limit
        let task = Task {
            await earlier?.value
            let outcome: OCApprovalOutcome
            if let api = await wait(for: item.id, until: deadline, connection: connection) {
                outcome = await send(api, max(.zero, deadline - .now))
            } else {
                outcome = .failed(reasons[item.id] ?? String(localized: "Couldn’t connect to your server in time."))
            }
            pending.removeAll { $0.id == item.id }
            reasons[item.id] = nil
            failed.remove(item.id)
            await finish(outcome)
        }
        last = task
        return task
    }

    /// Opening the alert's server didn't work. Unless that is final, the answer goes on waiting.
    func notConnected(_ id: UUID, _ reason: String, final: Bool) {
        guard isPending(id) else { return }
        reasons[id] = reason
        if final { failed.insert(id) }
    }

    func isPending(_ id: UUID) -> Bool { pending.contains { $0.id == id } }

    private func wait(for id: UUID, until deadline: ContinuousClock.Instant,
                      connection: @MainActor () -> OCAPI?) async -> OCAPI? {
        while !failed.contains(id) {
            if let api = connection() { return api }
            guard ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }
}

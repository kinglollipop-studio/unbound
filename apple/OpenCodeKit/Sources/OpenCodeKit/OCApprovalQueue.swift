import Foundation

/// Answers tapped on alerts, kept outside any screen. They go out one at a time in the order tapped.
/// Each is sent once and ends with its own result, so a later tap never replaces an earlier one.
@MainActor
final class OCApprovalQueue {
    private let limit: Duration
    private var last: Task<OCApprovalOutcome, Never>?

    /// Time for a device that is still unlocking or reconnecting, and short enough for the time
    /// the system gives an app that was just left. It starts when an answer's turn comes.
    init(limit: Duration = .seconds(20)) { self.limit = limit }

    /// `responder` is asked for when the answer's turn comes. It throws while the connection can't be
    /// read yet, and is nil when this device isn't connected to the alert's server. `finish` shows the
    /// result before the next answer starts.
    func answer(_ target: OCApprovalTarget, _ action: OCApprovalAction,
                using responder: @escaping @MainActor () throws -> OCApprovalResponder?,
                finish: @escaping @MainActor (OCApprovalOutcome) async -> Void) -> Task<OCApprovalOutcome, Never> {
        let earlier = last
        let task = Task { [limit] in
            _ = await earlier?.value
            let outcome = await Self.send(target, action, within: limit, using: responder)
            await finish(outcome)
            return outcome
        }
        last = task
        return task
    }

    private static func send(_ target: OCApprovalTarget, _ action: OCApprovalAction, within limit: Duration,
                             using responder: @MainActor () throws -> OCApprovalResponder?) async -> OCApprovalOutcome {
        let deadline = ContinuousClock.now + limit
        while true {
            do {
                guard var ready = try responder() else { return .notHere }
                ready.limit = max(.zero, deadline - ContinuousClock.now)
                return await ready.answer(target: target, action: action)
            } catch {
                guard ContinuousClock.now < deadline else { return .failed(error.localizedDescription) }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
}

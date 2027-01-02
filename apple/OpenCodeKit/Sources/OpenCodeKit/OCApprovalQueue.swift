import Foundation

/// Answers tapped on alerts, kept outside any screen. They go out one at a time in the order tapped.
/// Each is sent once and ends with its own result, so a later tap never replaces an earlier one.
@MainActor
final class OCApprovalQueue {
    /// Ends an answer at once, with the reason it isn't sent.
    struct Stop: Error { let reason: String }

    private let limit: Duration
    private let patience: Duration
    private var last: Task<OCApprovalOutcome, Never>?

    /// Time for a device that is still unlocking or reconnecting, and short enough for the time
    /// the system gives an app that was just left. It starts when an answer's turn comes. An answer whose
    /// turn comes only after `patience`, such as when the app was paused, isn't sent anymore.
    init(limit: Duration = .seconds(20), patience: Duration = .seconds(60)) {
        (self.limit, self.patience) = (limit, patience)
    }

    /// `responder` is asked for when the answer's turn comes. It throws while the connection can't be
    /// read yet, and is nil when this device isn't connected to the alert's server. `finish` shows the
    /// result before the next answer starts.
    func answer(_ target: OCApprovalTarget, _ action: OCApprovalAction,
                using responder: @escaping @MainActor () throws -> OCApprovalResponder?,
                finish: @escaping @MainActor (OCApprovalOutcome) async -> Void) -> Task<OCApprovalOutcome, Never> {
        let earlier = last
        let tapped = ContinuousClock.now
        let task = Task { [limit, patience] in
            _ = await earlier?.value
            let outcome = ContinuousClock.now - tapped < patience
                ? await Self.send(target, action, within: limit, using: responder)
                : .failed(OCApprovalResponder.tooLate)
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
                ready.limit = deadline - ContinuousClock.now
                guard ready.limit > .zero else { return .failed(OCApprovalResponder.tooLate) }
                return await ready.answer(target: target, action: action)
            } catch let stop as Stop {
                return .failed(stop.reason)
            } catch {
                guard ContinuousClock.now < deadline else { return .failed(error.localizedDescription) }
                try? await Task.sleep(for: .milliseconds(100))
                guard ContinuousClock.now < deadline else { return .failed(error.localizedDescription) }
            }
        }
    }
}

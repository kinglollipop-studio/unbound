import SwiftUI

/// Where the work is in the list of steps that OpenCode keeps for a conversation.
struct OCStepPosition: Equatable, Sendable {
    let current: Int
    let total: Int

    /// Nil when there are no steps or none is left.
    init?(_ items: [OCSessionTodo]) {
        let steps = items.filter { $0.status != "cancelled" }
        guard let open = steps.firstIndex(where: { $0.status == "in_progress" })
                ?? steps.firstIndex(where: { $0.status != "completed" }) else { return nil }
        current = open + 1
        total = steps.count
    }

    var label: String { String(localized: "Step \(current) of \(total)") }
}

/// Follows the steps of the conversation on screen. It reads the messages here, so a
/// streaming reply doesn't lay out the header again.
struct OCStepWatcher: View {
    let thread: OCThread
    @Binding var position: OCStepPosition?

    private struct Key: Equatable {
        let session: String
        let working: Bool
        let boundary: String?
        let last: String?
        let finished: Int
    }

    /// Counts finished outer steps and completed todowrite calls inside Code Mode scripts,
    /// which report progress while their outer execute call is still running.
    static func finishedCount(in message: OCMessage?) -> Int {
        guard let parts = message?.raw["content"].array else { return 0 }
        return parts.reduce(0) { total, part in
            let state = part["state"]
            let outer = state["status"].string == "completed" ? 1 : 0
            let inner = part["type"].string == "tool" && part["name"].string == "execute"
                ? state["metadata"]["toolCalls"].array.compactMap(OCInnerCall.init)
                    .count { $0.tool == "todowrite" && $0.completed }
                : 0
            return total + outer + inner
        }
    }

    var body: some View {
        let last = thread.rows.last
        let key = Key(session: thread.id, working: thread.working,
                      boundary: thread.session.raw["revert"]["messageID"].string, last: last?.id,
                      finished: Self.finishedCount(in: last))
        Color.clear
            .onChange(of: key, initial: true) { _, key in
                let steps = key.working ? OCSessionTodo.latest(thread.rows, boundary: key.boundary) : nil
                position = steps.flatMap(OCStepPosition.init)
            }
            .accessibilityHidden(true)
    }
}

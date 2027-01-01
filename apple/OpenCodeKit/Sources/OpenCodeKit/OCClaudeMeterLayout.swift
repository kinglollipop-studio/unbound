import Foundation

/// The host reports ordinal profiles, not the identity behind each slot.
/// A previous layout can show the meter outline, but never a reading or an action target.
struct OCClaudeMeterLayout: OCSettingsDisplaySnapshot, Equatable {
    enum Window: String, Codable, Sendable {
        case fiveHours = "5h"
        case week
        case opus = "week:opus"
        case sonnet = "week:sonnet"
    }

    struct Slot: Codable, Sendable, Equatable, Identifiable {
        enum ID: String, Codable, Sendable {
            case first, second, combined

            var ordinal: Int? {
                switch self {
                case .first: 1
                case .second: 2
                case .combined: nil
                }
            }
        }

        let id: ID
        let windows: [Window]

        init(id: ID, windows: [OCPlanUsage.Window]) {
            self.id = id
            var seen = Set<Window>()
            self.windows = windows.compactMap { Window(rawValue: $0.id) }.filter { seen.insert($0).inserted }
        }
    }

    let slots: [Slot]

    init(plan: OCPlanUsage?, now: Date) {
        if let accounts = plan?.accounts {
            slots = [Slot.ID.first, .second].compactMap { id in
                guard let ordinal = id.ordinal, let account = accounts.first(where: { $0.ordinal == ordinal }) else { return nil }
                return Slot(id: id, windows: account.displayWindows(now: now))
            }
        } else if let plan {
            let combined = Slot(id: .combined, windows: plan.claudeCombinedWindows(now: now))
            slots = combined.windows.isEmpty ? [] : [combined]
        } else {
            slots = []
        }
    }
}

/// A disk read and provider check can finish in either order. Both must belong to this request.
struct OCClaudeMeterPreview {
    private var candidate: (request: OCClaudeAccountReads.Request, layout: OCClaudeMeterLayout?)?
    private var verified: OCClaudeAccountReads.Request?

    mutating func receive(_ layout: OCClaudeMeterLayout?, requested: OCClaudeAccountReads.Request,
                          current: OCClaudeAccountReads.Request?) {
        guard !Task.isCancelled, requested == current else { return }
        candidate = (requested, layout)
    }

    mutating func verify(_ allowed: Bool, requested: OCClaudeAccountReads.Request,
                         current: OCClaudeAccountReads.Request?) {
        guard !Task.isCancelled, requested == current else { return }
        verified = allowed ? requested : nil
    }

    func visible(for request: OCClaudeAccountReads.Request?, hasLiveSnapshot: Bool) -> OCClaudeMeterLayout? {
        guard !hasLiveSnapshot, let request, verified == request, let candidate, candidate.request == request,
              let layout = candidate.layout, !layout.slots.isEmpty else { return nil }
        return layout
    }
}

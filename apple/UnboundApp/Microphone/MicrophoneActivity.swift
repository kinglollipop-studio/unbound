import ActivityKit
import AppIntents
import Foundation

/// What the Lock Screen and the Dynamic Island show while the microphone is on.
struct MicrophoneAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        var heading: String
        var detail: String
        /// Nil once the microphone is off.
        var since: Date?
    }

    /// Looks up the activity here so only the ID and content cross the actor boundary.
    nonisolated static func update(_ id: String, with content: ActivityContent<ContentState>) async {
        guard let activity = Activity<Self>.activities.first(where: { $0.id == id }),
              activity.activityState == .active, !Task.isCancelled else { return }
        await activity.update(content)
    }

    /// Finds them by ID, because an `Activity` can't leave the main actor.
    nonisolated static func end(_ ids: Set<String>, with content: ActivityContent<ContentState>? = nil,
                                dismissalPolicy: ActivityUIDismissalPolicy = .immediate) async {
        for activity in Activity<Self>.activities where ids.contains(activity.id) {
            await activity.end(content, dismissalPolicy: dismissalPolicy)
        }
    }
}

/// The Stop button. The system runs it in the app's process.
struct StopMicrophone: LiveActivityIntent {
    static let title: LocalizedStringResource = "Turn Off Microphone"
    static let isDiscoverable = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed
    @Parameter(title: "Microphone activity") var activityID: String?

    init() {}
    init(activityID: String) { self.activityID = activityID }

    /// Set by the app while its microphone is on.
    @MainActor static var action: (@MainActor (String) -> Bool)?

    @MainActor func perform() async throws -> some IntentResult {
        if let activityID, Self.action?(activityID) != true {
            // A stale button may only dismiss its own activity, never the current capture.
            await MicrophoneAttributes.end([activityID])
        }
        return .result()
    }
}

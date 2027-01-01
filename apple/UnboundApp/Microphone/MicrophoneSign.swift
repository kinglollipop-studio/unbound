import ActivityKit
import Foundation
import OpenCodeKit

/// Keeps a Live Activity up for as long as the microphone is on.
@MainActor
final class MicrophoneSign: OCMicrophoneSign {
    private var shown: Activity<MicrophoneAttributes>?
    private let stop = OCMicrophoneStop()
    private var removal: Task<Void, Never>?
    private var authorization: Task<Void, Never>?
    private var detailUpdate: Task<Void, Never>?

    /// Clears what an earlier run of the app left behind.
    init() {
        StopMicrophone.action = { [weak self] id in self?.stop.stop(id) == true }
        endAll()
    }

    func show(_ heading: String, detail: String, limit: Date?, stop action: @escaping @MainActor () -> Void) -> String? {
        guard shown == nil else { return nil }
        let settings = ActivityAuthorizationInfo()
        guard settings.areActivitiesEnabled else { return nil }
        let state = MicrophoneAttributes.ContentState(heading: heading, detail: detail, since: .now)
        guard let activity = try? Activity.request(attributes: MicrophoneAttributes(),
                                                   content: .init(state: state, staleDate: limit)) else { return nil }
        shown = activity
        stop.install(for: activity.id, action: action)
        let id = activity.id
        removal = Task { [weak self] in
            guard activity.activityState == .active else { self?.stop.stop(id); return }
            for await state in activity.activityStateUpdates where state != .active {
                if !Task.isCancelled { self?.stop.stop(id) }
                return
            }
        }
        authorization = Task { [weak self] in
            guard settings.areActivitiesEnabled else { self?.stop.stop(id); return }
            for await enabled in settings.activityEnablementUpdates where !enabled {
                if !Task.isCancelled { self?.stop.stop(id) }
                return
            }
        }
        return id
    }

    func isActive(_ id: String) -> Bool {
        shown?.id == id && shown?.activityState == .active && ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func updateDetail(_ detail: String, for id: String) {
        guard let activity = shown, activity.id == id, activity.activityState == .active else { return }
        let previous = detailUpdate
        previous?.cancel()
        detailUpdate = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let activity = self?.shown, activity.id == id,
                  activity.activityState == .active else { return }
            let content = activity.content
            var state = content.state
            state.detail = detail
            await Self.sendUpdate(id: id, state: state, staleDate: content.staleDate)
        }
    }

    /// Activity is not Sendable, so the nonisolated update looks it up by ID.
    nonisolated private static func sendUpdate(id: String, state: MicrophoneAttributes.ContentState,
                                              staleDate: Date?) async {
        guard let activity = Activity<MicrophoneAttributes>.activities.first(where: { $0.id == id }),
              activity.activityState == .active else { return }
        await activity.update(.init(state: state, staleDate: staleDate))
    }

    func hide(_ id: String, notice: String?) {
        guard let shown, shown.id == id else { return }
        detailUpdate?.cancel()
        detailUpdate = nil
        removal?.cancel()
        removal = nil
        authorization?.cancel()
        authorization = nil
        stop.clear(for: id)
        self.shown = nil
        var last = shown.content.state
        last.since = nil
        if let notice { last.heading = notice }
        end([id], with: .init(state: last, staleDate: nil),
            dismissalPolicy: notice == nil ? .immediate : .after(.now + 15 * 60))
    }

    private func endAll() {
        let left = Set(Activity<MicrophoneAttributes>.activities.map(\.id))
        if !left.isEmpty { end(left, with: nil, dismissalPolicy: .immediate) }
    }

    private func end(_ ids: Set<String>, with content: ActivityContent<MicrophoneAttributes.ContentState>?,
                     dismissalPolicy: ActivityUIDismissalPolicy) {
        // The microphone no longer keeps the app running.
        let time = OCBackgroundTime("Update the microphone's Live Activity")
        Task {
            await MicrophoneAttributes.end(ids, with: content, dismissalPolicy: dismissalPolicy)
            time.end()
        }
    }
}

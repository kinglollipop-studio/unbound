import SwiftUI

/// What the owner's phones get from one channel. OpenCode keeps one choice for the conversation and its tasks.
struct OCChannelNotifications: View {
    let api: OCAPI
    let sessionID: String
    let noun: String
    @State private var choice: OCPushChoice?
    @State private var saving = false
    @State private var problem: String?
    @Environment(\.scenePhase) private var phase
    private var client: OCPushClient { OCPushClient(api: api) }

    var body: some View {
        Group {
            if let choice {
                OCSettingsGroup(note: emptyNote(choice)) {
                    OCSettingsSwitch(title: String(localized: "Notify me about this \(noun)"), isOn: Binding {
                        choice.isOn
                    } set: { save($0 ? choice.levelWhenOn : .none) }, id: "channel.notifications.on")
                }
                if choice.isOn {
                    OCSettingsGroup(String(localized: "Send me"),
                                    note: String(localized: "Covers this \(noun) and its tasks on your iPhone and iPad.")) {
                        answer(String(localized: "Every reply"), .all, in: choice)
                        answer(String(localized: "Only what needs me"), .attention, in: choice)
                    }
                }
            } else if problem == nil {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            if let problem { OCSettingsProblem(text: problem) { Task { await load() } } }
        }
        .disabled(saving)
        .task(id: phase) { if phase == .active { await load() } }
    }

    private func emptyNote(_ choice: OCPushChoice) -> String? {
        guard !choice.hasPhones else { return nil }
        #if os(iOS)
        if case .unavailable(let reason) = OCNotificationSummary.delivery(for: api) {
            return OCAlertSetupCopy.unavailableSentence(reason)
        }
        #endif
        return String(localized: "No iPhone or iPad gets notifications from this server yet. Turn them on in Settings there.")
    }

    private func answer(_ title: String, _ level: OCPushLevel, in choice: OCPushChoice) -> some View {
        OCSettingsChoice(title: title, selected: choice.level == level) { save(level) }
            .accessibilityIdentifier("channel.notifications." + level.rawValue)
    }

    private func load() async {
        do {
            let current = try await client.choice(for: sessionID)
            guard !Task.isCancelled else { return }
            choice = current
            problem = nil
        } catch {
            if !Task.isCancelled { problem = OCServerSelection.explain(error) }
        }
    }

    private func save(_ level: OCPushLevel) {
        guard !saving, choice?.own != level else { return }
        saving = true
        problem = nil
        Task {
            defer { saving = false }
            do {
                try await client.choose(level, for: sessionID)
                choice = try await client.choice(for: sessionID)
            } catch { problem = OCServerSelection.explain(error) }
        }
    }
}

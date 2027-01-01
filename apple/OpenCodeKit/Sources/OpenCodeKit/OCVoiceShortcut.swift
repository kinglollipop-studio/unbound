import Foundation

enum OCVoiceShortcutChoice: String {
    case everything, lastVoice
    static let key = "unbound.voiceShortcut.destination"

    static func saved(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .everything
    }
}

/// The last place that actually reached live voice. This stays in the app, not in either widget.
@MainActor
struct OCVoiceShortcutHistory {
    static let shared = Self(defaults: .standard)
    let defaults: UserDefaults

    private struct Location: Codable, Equatable {
        let id: String
        let directory: String
        let workspace: String?

        init?(_ row: OCSession) {
            guard row.isSidebarRoot, row.archivedAt == nil, let directory = row.directory, !directory.isEmpty else { return nil }
            // An OpenCode upgrade can change the Git project ID without moving this conversation.
            (id, self.directory, workspace) = (row.id, directory, row.workspaceID)
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.workspace == rhs.workspace
                && lhs.directory.utf8.elementsEqual(rhs.directory.utf8)
        }
    }

    private func key(_ profile: String) -> String { "unbound.voiceShortcut.last." + profile }

    func remember(_ row: OCSession, profile: String) {
        guard let location = Location(row), let data = try? JSONEncoder().encode(location) else {
            forget(profile)
            return
        }
        defaults.set(data, forKey: key(profile))
    }

    func forget(_ profile: String) { defaults.removeObject(forKey: key(profile)) }

    func resolve(_ choice: OCVoiceShortcutChoice, profile: String, everything: () async throws -> OCSession?,
                 fetch: (String) async throws -> OCSession) async throws -> OCSession? {
        if choice == .lastVoice, let data = defaults.data(forKey: key(profile)),
           let recent = try? JSONDecoder().decode(Location.self, from: data) {
            do {
                let row = try await fetch(recent.id)
                return Location(row) == recent ? row : nil
            } catch let error as OCError where error.status == 404 || error.status == 410 {
                // Never start in a different chat when the saved one no longer exists.
                return nil
            }
        }
        try Task.checkCancellation()
        guard let home = try await everything(), home.appearance.primary, Location(home) != nil else { return nil }
        return home
    }
}

#if os(iOS)
import SwiftUI
import WidgetKit

/// The app owns the choice and its server. Only the display snapshot leaves its container.
@MainActor @Observable
final class OCHomeWidgets {
    static let shared = OCHomeWidgets()

    private struct Favorite: Codable {
        let profile: String
        let session: String
    }

    private let included: Bool
    private let defaults: UserDefaults
    private let file: () -> URL?
    private let reload: (String) -> Void
    private var favorite: Favorite?
    private var profile: String?
    private var saved: OCHomeWidgetSnapshot?
    private(set) var revision: UUID
    private(set) var enabled: Bool

    init(defaults: UserDefaults = .standard, included: Bool = OCCompanionFeatures.included,
         file: @escaping () -> URL? = { OCHomeWidgetSnapshot.file },
         reload: @escaping (String) -> Void = { WidgetCenter.shared.reloadTimelines(ofKind: $0) }) {
        self.included = included
        self.defaults = defaults
        self.file = file
        self.reload = reload
        enabled = defaults.bool(forKey: "unbound.homeWidgets.details")
        profile = defaults.string(forKey: "unbound.homeWidgets.profile")
        favorite = defaults.data(forKey: "unbound.homeWidgets.favorite").flatMap {
            try? JSONDecoder().decode(Favorite.self, from: $0)
        }
        revision = defaults.string(forKey: "unbound.homeWidgets.revision").flatMap(UUID.init(uuidString:)) ?? UUID()
        if !enabled || profile == nil { removeSnapshot() }
    }

    func selectProfile(_ profile: String?) {
        guard self.profile != profile else { return }
        self.profile = profile
        defaults.set(profile, forKey: "unbound.homeWidgets.profile")
        clear()
    }

    func forget(_ profile: String) {
        if favorite?.profile == profile { setFavorite(nil) }
        if self.profile == profile { selectProfile(nil) }
    }

    func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        defaults.set(enabled, forKey: "unbound.homeWidgets.details")
        clear()
    }

    func favoriteID(in profile: String) -> String? {
        guard enabled, self.profile == profile, favorite?.profile == profile else { return nil }
        return favorite?.session
    }

    func acceptsCounts(profile: String, revision: UUID) -> Bool {
        included && enabled && self.profile == profile && self.revision == revision
    }

    static func mayOpen(_ row: OCSession) -> Bool {
        row.isSidebarRoot && row.archivedAt == nil && !row.appearance.primary && row.appearance.project != false
    }

    static func label(_ row: OCSession) -> String {
        String(row.sidebarTitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
    }

    func choose(_ row: OCSession, in workspace: OCWorkspace) {
        guard enabled, workspace.isOnline, profile == workspace.profile, Self.mayOpen(row) else { return }
        let removing = favoriteID(in: workspace.profile) == row.id
        let previous = saved
        setFavorite(removing ? nil : .init(profile: workspace.profile, session: row.id))
        clear()
        publish(profile: workspace.profile, revision: revision, project: removing ? nil : Self.label(row),
                needs: previous?.needs, activity: previous?.activity)
    }

    private func setFavorite(_ choice: Favorite?) {
        favorite = choice
        defaults.set(choice.flatMap { try? JSONEncoder().encode($0) }, forKey: "unbound.homeWidgets.favorite")
    }

    private func clear() {
        revision = UUID()
        defaults.set(revision.uuidString, forKey: "unbound.homeWidgets.revision")
        removeSnapshot()
        if included { OCHomeWidgetSnapshot.kinds.forEach(reload) }
    }

    private func removeSnapshot() {
        saved = nil
        if included, let file = file() { try? FileManager.default.removeItem(at: file) }
    }

    func clearCounts(profile: String, revision: UUID) {
        guard acceptsCounts(profile: profile, revision: revision) else { return }
        publish(profile: profile, revision: revision, project: saved?.project, needs: nil, activity: nil)
    }

    func publish(profile: String, revision: UUID, project: String?, needs: OCHomeWidgetSnapshot.Count?,
                 activity: OCHomeWidgetSnapshot.Count?) {
        guard acceptsCounts(profile: profile, revision: revision), let file = file() else { return }
        func coalesced(_ count: OCHomeWidgetSnapshot.Count?, previous: OCHomeWidgetSnapshot.Count?) -> OCHomeWidgetSnapshot.Count? {
            guard let count, let previous, count.value == previous.value,
                  (0..<300).contains(count.verifiedAt.timeIntervalSince(previous.verifiedAt)) else { return count }
            return previous
        }
        // Inventory can be read many times while work streams. A matching
        // value does not need another WidgetKit reload just for a newer clock.
        let next = OCHomeWidgetSnapshot(revision: revision, project: project,
                                        needs: coalesced(needs, previous: saved?.needs),
                                        activity: coalesced(activity, previous: saved?.activity))
        guard next != saved else { return }
        guard project != nil || needs != nil || activity != nil else {
            removeSnapshot()
            saved = next
            OCHomeWidgetSnapshot.kinds.forEach(reload)
            return
        }
        do {
            let directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: [.atomic, .completeFileProtection])
            let previous = saved
            saved = next
            for (kind, changed) in zip(OCHomeWidgetSnapshot.kinds,
                                       [previous?.project != next.project, previous?.needs != next.needs, previous?.activity != next.activity])
            where previous?.revision != revision || changed {
                reload(kind)
            }
        } catch {
            removeSnapshot()
            OCHomeWidgetSnapshot.kinds.forEach(reload)
        }
    }
}

@MainActor
struct OCHomeWidgetSettings: View {
    private let widgets = OCHomeWidgets.shared

    var body: some View {
        OCSettingsGroup(String(localized: "Home Screen widgets"),
                        note: String(localized: "Show project names and counts. Hold a project in the sidebar to choose it for Launcher.")) {
            OCSettingsSwitch(
                title: String(localized: "Share widget details"),
                isOn: Binding(get: { widgets.enabled }, set: { widgets.setEnabled($0) }),
                id: "settings.homeWidgets.details"
            )
            .id("settings.homeWidgets.details")
        }
    }
}
#endif

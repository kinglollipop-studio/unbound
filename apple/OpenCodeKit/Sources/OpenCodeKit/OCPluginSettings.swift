import SwiftUI

extension OCPlugin {
    /// One of the plugins that come with this app.
    static func unbound(_ name: String) -> OCPlugin? {
        catalog.first { $0.id == "unbound." + name && $0.isBundled }
    }
}

/// A feature that runs on the server, with its state. The row opens the page that installs or removes it.
struct OCPluginRow: View {
    let plugin: OCPlugin
    let title: String
    var note: String?
    let api: OCAPI
    let directory: String
    let state: OCPluginCatalogState
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @Environment(\.scenePhase) private var phase

    private var trigger: OCCatalogRead<String>? {
        guard phase == .active, !directory.isEmpty, state.change == nil, catalogs?.reloading != true else { return nil }
        return OCCatalogRead(scope: directory, revision: catalogs?.revision(.plugins, in: directory, including: state.snapshot?.file.directory))
    }

    private var value: String? {
        if let change = state.change, change.id == plugin.id { return change.title }
        if state.readIssue != nil { return String(localized: "Can’t check") }
        guard let snapshot = state.snapshot else { return nil }
        if snapshot.runs(plugin) { return String(localized: "On") }
        return switch snapshot.status(plugin) {
        case .available: String(localized: "Off")
        case .waiting, .installed, .updateAvailable: String(localized: "Starting")
        case .removing: String(localized: "Stopping")
        case .failed: String(localized: "Didn’t start")
        case .other, .differentVersion: String(localized: "Set up elsewhere")
        }
    }

    var body: some View {
        NavigationLink {
            OCPluginDetail(api: api, directory: directory, item: plugin, state: state, featureTitle: title)
                .onDisappear { state.clearIssue() }
        } label: {
            OCSettingsLine(title: title, note: note, value: value)
        }
        .buttonStyle(.plain)
        .disabled(directory.isEmpty || state.snapshot == nil && state.readIssue == nil)
        .accessibilityIdentifier("settings.plugin." + plugin.id)
        .task(id: trigger) {
            if trigger != nil { await state.refresh(api, directory: directory) }
        }
    }
}

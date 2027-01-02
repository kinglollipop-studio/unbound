import SwiftUI

/// The server this device uses, and what keeps it running.
struct OCServerPage: View {
    let server: OCServerSelection
    let workspace: OCWorkspace
    /// The Everything conversation, whose brief and check-ins follow the same clock.
    let home: OCSession?
    let onDone: () -> Void

    // The page that opens this one holds plain values only, so the two never redraw each other.
    var body: some View { OCServerForm(server: server, workspace: workspace, home: home, onDone: onDone) }

    /// Finds the active Everything conversation even when the sidebar is showing archived chats.
    static func primaryHome(using client: OCSessionClient) async throws -> OCSession? {
        var cursor: String?
        var seen = Set<String>()
        repeat {
            let page = try await client.list(parentID: "null", cursor: cursor, limit: 100, archived: false)
            if let found = page.rows.first(where: { $0.appearance.primary && $0.archivedAt == nil }) { return found }
            cursor = page.next
            if let cursor, !seen.insert(cursor).inserted { throw OCError("OpenCode repeated a page of chats.") }
        } while cursor != nil
        return nil
    }

    @MainActor private static var savingTimeZones = Set<URL>()

    /// Hold both settings together even if the owner moves between Server and Advanced.
    @MainActor static func saveTimeZone(_ zone: String?, api: OCAPI, home: OCSession? = nil,
                                        save: @MainActor () async -> Bool) async -> (saved: Bool, issue: String?) {
        guard savingTimeZones.insert(api.baseURL).inserted else {
            return (false, String(localized: "Wait for the time zone to finish saving."))
        }
        defer { savingTimeZones.remove(api.baseURL) }
        guard await save() else { return (false, nil) }
        return (true, await syncTimeZone(zone, api: api, home: home))
    }

    private static func syncTimeZone(_ zone: String?, api: OCAPI, home: OCSession?) async -> String? {
        do {
            var folder = home?.directory
            if folder == nil { folder = try await primaryHome(using: OCSessionClient(api: api))?.directory }
            guard let folder, !folder.isEmpty else { return nil }
            let proactive = OCProactiveClient(api: api)
            guard let found = try await proactive.background(directory: folder) else { return nil }
            guard let zone else { return String(localized: "Choose a time zone to update Proactive.") }
            guard found.settings.timeZone != zone else { return nil }
            _ = try await proactive.updateBackground(directory: folder, changes: ["timeZone": .string(zone)], revision: found.revision)
            return nil
        } catch {
            return String(localized: "Proactive still uses its earlier time zone. Try again.")
        }
    }
}

private struct OCServerForm: View {
    let server: OCServerSelection
    let workspace: OCWorkspace
    let home: OCSession?
    let onDone: () -> Void
    @State private var pairing = false
    @State private var choosingZone = false
    @State private var version: String?
    @Environment(\.duetPalette) private var palette

    private var api: OCAPI { workspace.api }
    private var directory: String { workspace.thread?.directory ?? workspace.home ?? "" }
    private var update: OCServerUpdateController { workspace.serverUpdate }

    private struct VersionKey: Hashable {
        let scope: UUID
        let installed: String?
        let online: Bool
    }

    var body: some View {
        OCSettingFilesPage(api: api, title: String(localized: "Server")) { files, selection in
            OCSettingsGroup {
                NavigationLink { OCServerView(selection: server, isPage: true, update: update).ocEscapeGoesBack() } label: {
                    OCSettingsLine(title: server.name, value: workspace.isOnline ? String(localized: "Connected") : String(localized: "Not connected"),
                                   dot: workspace.isOnline ? palette.ok : palette.warn)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.server.list")
                if !server.local {
                    Button { pairing = true } label: { OCSettingsLine(title: String(localized: "Pair another device")) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.server.pair")
                }
            }
            if let row = update.settingsRow {
                OCSettingsGroup(String(localized: "Server updates")) {
                    OCServerUpdateSettingsRow(title: row.title, detail: row.detail, version: row.version, icon: row.icon,
                                              action: row.opensUpdate ? { update.review(from: .server) }
                                                : row.retriesCheck ? { update.refreshSoon() } : nil)
                        .accessibilityIdentifier("settings.server.update")
                }
            }
            OCSettingsGroup {
                Button { choosingZone = true } label: {
                    OCSettingsLine(title: OCSettingIndex.label("timezone").1, note: String(localized: "For schedules and Proactive"),
                                   value: files.file == nil ? nil : zone(files).map(OCTimeZoneList.title) ?? String(localized: "Same as the server"),
                                   warning: files.timeZoneIssue)
                }
                .buttonStyle(.plain)
                .disabled(!files.canEdit || !files.pending.isEmpty)
                .accessibilityIdentifier("native-settings.key.timezone")
                .navigationDestination(isPresented: $choosingZone) {
                    OCTimeZoneList(selection: Binding { zone(files) ?? "" } set: { files.set("timezone", to: .string($0), home: home) })
                        .disabled(!files.canEdit || !files.pending.isEmpty)
                }
                OCSettingFileRow(key: "update", files: files, selection: selection)
                OCReloadConfiguration(api: api, waiting: workspace.waitingTitles, isRow: true)
            }
            OCSettingsGroup(String(localized: "About")) {
                OCSettingsLine(title: String(localized: "App build"), value: Bundle.main.infoDictionary?["CFBundleVersion"] as? String, indicator: nil)
                    .accessibilityIdentifier("settings.about.build")
                OCSettingsLine(title: String(localized: "Server version"),
                               value: version ?? update.installedVersion ?? String(localized: "Unavailable"), indicator: nil)
                    .accessibilityIdentifier("settings.about.opencode")
            }
            OCSettingsGroup {
                NavigationLink {
                    OCServerSettings(api: api, directory: directory, serverName: server.name).ocEscapeGoesBack()
                        #if os(iOS)
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done", action: onDone) } }
                        #endif
                } label: {
                    OCSettingsLine(title: String(localized: "Advanced"), note: String(localized: "Chats, files, code and server options"))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("settings.config")
            }
        }
        .sheet(isPresented: $pairing) { OCPairCode(api: api) }
        .ocServerUpdateSheet(update, serverName: server.name, place: .server)
        .task(id: VersionKey(scope: api.scopeID, installed: update.installedVersion, online: workspace.isOnline)) {
            if let current = try? await api.get("/api/info")["version"].string, !Task.isCancelled { version = current }
        }
    }

    private func zone(_ files: OCSettingFiles) -> String? { (files.pending["timezone"] ?? files.fields["timezone"])?.string }
}

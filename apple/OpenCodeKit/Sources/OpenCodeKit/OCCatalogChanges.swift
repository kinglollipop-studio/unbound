import Foundation
import Observation

/// OpenCode announces when its inventory and settings change. Remember which screens need another native read.
@MainActor @Observable
final class OCCatalogChanges {
    let modelSettingsSaves = OCModelSettingsSaveQueue.Registry()
    let contextWindows = OCContextWindowChanges()

    enum Screen: CaseIterable {
        case models, connections, commands, plugins, options, schedules, coordinator, goal, limits, limitsAccess

        static let directoryScreens: [Self] = [.models, .connections, .commands, .plugins, .options, .schedules, .limits, .limitsAccess]
    }

    private struct Key: Hashable {
        let screen: Screen
        let scope: String?
    }

    @ObservationIgnored private var pending: Set<Key> = []
    @ObservationIgnored private var sequence: UInt64 = 0
    private var revisions: [Key: UInt64] = [:]
    private(set) var reloading = false
    private(set) var claudeModelRevision: UInt64 = 0
    struct ClaudeModels: Equatable {
        let catalog: OCModelCatalog
        let credential: String
    }
    private(set) var claudeProjectModels: [String: ClaudeModels] = [:]
    var sidebarProjectIDs: Set<String> = []

    func rememberClaudeModels(_ catalog: OCModelCatalog, credential: String?, in directory: String, readAt revision: UInt64) {
        guard !reloading, revision == claudeModelRevision else { return }
        guard let credential else { claudeProjectModels.removeValue(forKey: directory); return }
        // Only already-opened directories are eligible; bound memory even on long-running workspaces.
        if claudeProjectModels.count >= 64, claudeProjectModels[directory] == nil, let old = claudeProjectModels.keys.first {
            claudeProjectModels.removeValue(forKey: old)
        }
        let snapshot = ClaudeModels(catalog: catalog, credential: credential)
        if claudeProjectModels[directory] != snapshot { claudeProjectModels[directory] = snapshot }
    }

    func forgetClaudeModels(in directory: String) {
        // Reject in-flight reads, even when the closing location had no snapshot yet.
        claudeModelRevision &+= 1
        claudeProjectModels.removeValue(forKey: directory)
    }

    func removeClaudeModels(in directory: String, readAt revision: UInt64) {
        if revision == claudeModelRevision { claudeProjectModels.removeValue(forKey: directory) }
    }

    func invalidateClaudeModels() {
        claudeModelRevision &+= 1
        claudeProjectModels.removeAll()
    }

    /// One in-flight UI action for all presentations of this server.
    func reloadConfiguration(using api: OCAPI) async throws {
        guard !reloading else { throw OCError("OpenCode is already reloading this server.") }
        reloading = true
        defer { reloading = false }
        try await OCGlobalConfig(api: api).reload()
        // A fast reload may finish in a single SwiftUI render pass. Refresh
        // every open catalog once even if that pass missed the busy state.
        enqueueAll()
        publish()
    }

    func revision(_ screen: Screen, in directory: String, including globalConfig: String? = nil) -> UInt64 {
        let global = revisions[Key(screen: screen, scope: nil)] ?? 0
        let project = revisions[Key(screen: screen, scope: directory)] ?? 0
        let config = revisions[Key(screen: screen, scope: globalConfig)] ?? 0
        return max(global, project, config)
    }

    func revision(_ screen: Screen, for sessionID: String) -> UInt64 {
        revision(screen, in: sessionID)
    }

    static func scheduleRead(in directory: String, catalogs: OCCatalogChanges?, active: Bool,
                             writing: Bool = false) -> OCCatalogRead<String>? {
        guard active, !writing else { return nil }
        return OCCatalogRead(scope: directory, revision: catalogs?.revision(.schedules, in: directory))
    }

    private func enqueueAll() {
        invalidateClaudeModels()
        for screen in Screen.allCases { pending.insert(Key(screen: screen, scope: nil)) }
    }

    func enqueue(_ type: String, directory: String?, data: OCValue = .null) -> Bool {
        let screens: [Screen]
        switch type {
        case "server.connected": enqueueAll(); return true
        case "session.instructions.updated":
            guard let sessionID = data["sessionID"].string,
                  data["delta"].object["api/" + OCCoordinatorEntries.key] != nil else { return false }
            pending.insert(Key(screen: .coordinator, scope: sessionID))
            return true
        case "rpc.opencode.goal.changed":
            guard let sessionID = data["sessionID"].string else { return false }
            pending.insert(Key(screen: .goal, scope: sessionID))
            return true
        case "rpc.unbound.proactive.updated" where data["reason"].string == "background_settings":
            pending.insert(Key(screen: .schedules, scope: nil))
            return true
        case "rpc.unbound.limits.updated" where data["provider"].string == "claude-agent":
            // The plugin reports the same two server-owned slots in each project.
            pending.insert(Key(screen: .limits, scope: nil))
            return true
        case "config.updated", "plugin.updated": screens = Screen.directoryScreens
        case "model.updated": screens = [.models]
        case "agent.updated": screens = [.models, .commands]
        case "command.updated": screens = [.commands]
        case "skill.updated": screens = [.commands, .connections]
        case "provider.updated", "integration.updated", "credential.updated", "credential.switched":
            // Access can change for every project even when the event has a location.
            // Stock provider and integration events don't name the changed integration.
            let integrationID = data["integrationID"].string
            if integrationID == nil || integrationID == "claude-agent" {
                pending.insert(Key(screen: .limitsAccess, scope: nil))
            }
            screens = [.connections, .models]
        case "mcp.status.changed": screens = [.connections]
        default: return false
        }
        if screens.contains(.models) { invalidateClaudeModels() }
        for screen in screens { pending.insert(Key(screen: screen, scope: directory)) }
        return true
    }

    /// A Claude account rename changed the account labels and its model titles in every model list.
    func claudeAccountRenamed() {
        invalidateClaudeModels()
        pending.insert(Key(screen: .models, scope: nil))
        pending.insert(Key(screen: .connections, scope: nil))
        publish()
    }

    func discard() { pending.removeAll() }

    func publish() {
        guard !pending.isEmpty else { return }
        sequence &+= 1
        var next = revisions
        let global = Set(pending.compactMap { $0.scope == nil ? $0.screen : nil })
        if !global.isEmpty { next = next.filter { !global.contains($0.key.screen) } }
        for key in pending where key.scope == nil || !global.contains(key.screen) {
            next[key] = sequence
        }
        revisions = next
        discard()
    }
}

/// Refresh a read in place. Replacing the view would also reset its selection,
/// search field and any open editor.
struct OCCatalogRead<Scope: Equatable>: Equatable {
    let scope: Scope
    let revision: UInt64?
}

import SwiftUI
#if os(iOS)
import UIKit
#endif

/// A page of the open project that Settings can still find by name.
enum OCProjectRoute: String, CaseIterable, Identifiable {
    case channel, models, goal, schedules, usage, context, notifications, activity, changes, permissions, instructions, coordinator, repositories, configuration
    var id: Self { self }

    func canOpen(in session: OCSession) -> Bool {
        switch self {
        case .coordinator, .repositories, .configuration, .models, .notifications:
            session.parentID == nil
        default: true
        }
    }

    var keywords: [String] {
        switch self {
        case .channel: ["Project settings", "Channel settings", "Conversation", "Rename", "Icon", "Color", "Pin", "Archive", "Delete"]
        case .models: ["Other models", "More model settings", "Effort", "Context window"]
        case .goal: ["Goal", "Objective"]
        case .schedules: ["Schedules", "Scheduled tasks", "Automation", "Timer", "Routine"]
        case .usage: ["Usage", "Tokens", "Breakdown", "Estimated API cost"]
        case .context: ["How full this chat is", "Context", "Compaction", "Usage"]
        case .notifications: ["Notify me", "Tell me", "Send me", "Every reply", "When it needs you", "Only what needs me"]
        case .activity: ["Activity", "Tools", "Steps", "Reasoning", "Conversation updates"]
        case .changes: ["Diff", "Changes", "Patch"]
        case .permissions: ["Approvals", "Rules", "Access"]
        case .instructions: ["Guidance", "AGENTS.md", "Rules"]
        case .coordinator: ["Coordinator instructions", "Extra for this coordinator", "Guidance", "System prompt"]
        case .repositories: ["Repositories", "GitHub", "Code", "Clone", "Branch"]
        case .configuration: ["Advanced", "Project configuration", "Configuration file", "Options"]
        }
    }

    var icon: String {
        switch self {
        case .channel: "folder"
        case .models: "cpu"
        case .goal: "target"
        case .schedules: "calendar"
        case .usage, .context: "chart.bar"
        case .notifications: "bell"
        case .activity: "clock.arrow.circlepath"
        case .changes: "arrow.triangle.branch"
        case .permissions: "hand.raised"
        case .instructions, .coordinator: "text.alignleft"
        case .repositories: "book.closed"
        case .configuration: "slider.horizontal.3"
        }
    }

    func title(_ session: OCSession) -> String {
        switch self {
        case .channel: session.sidebarTitle
        case .models: "Other models"
        case .goal: "Goal"
        case .schedules: "Schedules"
        case .usage: "Usage"
        case .context: "Chat context"
        case .notifications: "Notifications"
        case .activity: "Conversation activity"
        case .changes: "File changes"
        case .permissions: "Project permissions"
        case .instructions: "Project instructions"
        case .coordinator: "This coordinator only"
        case .repositories: "Repositories"
        case .configuration: "Advanced"
        }
    }
}

enum OCSettingsPage: Hashable, Identifiable, Sendable {
    case general, models, voice, dictation, usage, proactive, instructions, permissions, connections
    case appearance, notifications, lostDevice, server, setupChecklist, help
    /// Opens from Server, or from a search for an option that has no page of its own.
    case advanced
    case project(OCProjectRoute)

    var id: String {
        switch self {
        case .general: "settings.device.general"
        case .models: "settings.models"
        case .voice: "settings.voice"
        case .dictation: "settings.dictation"
        case .usage: "settings.usage"
        case .proactive: "settings.proactive"
        case .instructions: "settings.global"
        case .permissions: "settings.permissions"
        case .connections: "settings.connections"
        case .appearance: "settings.general"
        case .notifications: "settings.notifications"
        case .lostDevice: "settings.security.lost-device"
        case .server: "settings.server"
        case .setupChecklist: "settings.setupChecklist"
        case .help: "settings.help"
        case .advanced: "settings.config"
        case .project(let route): "settings.project." + route.rawValue
        }
    }

    var icon: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .models: "cpu"
        case .voice: "waveform"
        case .dictation: "mic"
        case .usage: "chart.bar"
        case .proactive: "sparkle"
        case .instructions: "text.alignleft"
        case .permissions: "hand.raised"
        case .connections: "powerplug"
        case .appearance: "circle.lefthalf.filled"
        case .notifications: "bell"
        case .lostDevice: "shield"
        case .server: "server.rack"
        case .setupChecklist: "checklist"
        case .help: "questionmark.circle"
        case .advanced: "slider.horizontal.3"
        case .project(let route): route.icon
        }
    }

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .models: String(localized: "Models & agents")
        case .voice: String(localized: "Voice")
        case .dictation: String(localized: "Dictation")
        case .usage: String(localized: "Plans and limits")
        case .proactive: String(localized: "Proactive")
        case .instructions: String(localized: "Instructions")
        case .permissions: String(localized: "Permissions")
        case .connections: String(localized: "Connections")
        case .appearance: String(localized: "Appearance")
        case .notifications: String(localized: "Notifications")
        case .lostDevice: String(localized: "Lost device")
        case .server: String(localized: "Server")
        case .setupChecklist: String(localized: "Setup checklist")
        case .help: String(localized: "Help")
        case .advanced: String(localized: "Advanced")
        case .project: ""
        }
    }

    /// The page's older names. What is on a page is found by its own name.
    var terms: [String] {
        switch self {
        case .models: ["Models"]
        case .voice: ["Live calls", "Live voice"] + OCVoiceOption.all.map(\.name)
        case .dictation: ["Transcription", "Speech to text", "Apple", "Cohere Transcribe 2"]
        case .usage: ["Usage", "Credits", "Allowance", "Subscriptions", "Week"]
        case .proactive: ["Brief & check-ins", "Morning brief"]
        case .instructions: ["Global instructions", "AGENTS.md"]
        case .permissions: ["Access on this Mac", "Approvals", "Privacy"]
        case .connections: ["Features", "Integrations", "Plugins"]
        case .appearance: ["Appearance & Code"]
        case .lostDevice: ["Security", "Find My", "Tailscale"]
        case .server: ["OpenCode server"]
        case .setupChecklist: ["First day", "Get started"]
        case .help: ["Ask", "Guides", "FAQ", "Features", "Tutorial", "Replay"]
        case .advanced: ["Server settings", "OpenCode settings", "Configuration file", "opencode.jsonc"]
        case .project(let route): route.keywords
        default: []
        }
    }
}

/// Both columns show this state and share the same reconnect action.
struct OCSettingsReconnect: View {
    let serverName: String
    let checking: Bool
    let prefix: String
    let retry: () -> Void

    var body: some View {
        if checking {
            OCSettingsStatusCard(title: String(localized: "Checking server settings…"),
                                 message: String(localized: "Your device settings are available."), id: "\(prefix).loading") {
                ProgressView().controlSize(.small).accessibilityHidden(true)
            }
        } else {
            OCSettingsStatusCard(title: String(localized: "Couldn’t reach \(serverName)"),
                                 message: String(localized: "Server choices are unavailable. Your settings haven’t changed."),
                                 id: "\(prefix).offline") {
                Button("Try again", action: retry).accessibilityIdentifier("\(prefix).retry")
            }
        }
    }
}

private struct OCSettingsStatusCard<Action: View>: View {
    let title: String
    let message: String
    let id: String
    @ViewBuilder let action: () -> Action
    @Environment(\.duetPalette) private var palette

    var body: some View {
        OCSettingsCard {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: title).font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier(id)
                Text(verbatim: message).font(.footnote).foregroundStyle(palette.muted)
                action().font(.footnote.weight(.medium)).padding(.top, 2)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
    }
}

/// The values beside the rows, read once for the list and again when the server reports a change.
@MainActor @Observable
final class OCSettingsFacts {
    private(set) var model: Model?
    private(set) var brief: String?
    private(set) var usage: Usage?

    struct Model {
        let server: UUID
        let configurationDirectory: String?
        let name: String?
        let noAccounts: Bool
        let catalog: OCModelCatalog?

        @MainActor static func reads(server: UUID, directory: String, catalogs: OCCatalogChanges) -> [OCCatalogRead<UUID>] {
            [OCCatalogChanges.Screen.models, .connections].map {
                OCCatalogRead(scope: server, revision: catalogs.revision($0, in: directory))
            }
        }
    }

    struct Usage {
        let server: UUID
        let directory: String
        var limits: OCUsageLimits?
        var accountNames: OCClaudeAccountNames?
        /// False while the saved account names still have to be read.
        var namesKnown = true
        var offersPlanLimit = false
        var failed = false

        /// The rings for the row, or nil when `label` says it better: offline, not set up or nothing to show.
        static func rings(_ usage: Self?, online: Bool, expected: OCUsageRings?, now: Date = .now) -> OCUsageRings? {
            guard online else { return nil }
            guard let usage else { return expected }
            guard !usage.failed, let limits = usage.limits, !limits.plans.isEmpty else { return nil }
            return .accounts(limits.gauges(accountNames: usage.accountNames, namesKnown: usage.namesKnown, now: now))
        }

        static func label(_ usage: Self?, online: Bool) -> String {
            guard online else { return String(localized: "Offline") }
            guard let usage else { return String(localized: "Checking…") }
            if usage.failed { return String(localized: "Unavailable") }
            return label(usage.limits)
        }

        static func label(_ limits: OCUsageLimits?) -> String {
            guard let limits else { return String(localized: "Not set up") }
            if limits.plans.isEmpty, !limits.flatPlans.isEmpty {
                return limits.planGroups.map(\.name).formatted(.list(type: .and))
            }
            return String(localized: "No subscriptions")
        }
    }

    func usage(in directory: String, server: UUID) -> Usage? {
        usage?.server == server && usage?.directory == directory ? usage : nil
    }

    func readModel(_ api: OCAPI) async {
        let client = OCModelClient(api: api)
        let preferences = try? await client.preferences()
        let name = preferences?.newChatName
        var noAccounts = false
        if let preferences, name == nil, preferences.global.models.isEmpty {
            // A completed model catalog may be empty even when a provider is configured.
            let providers = try? await OCIntegrationAuth(api: api, directory: preferences.file.directory).providers()
            noAccounts = providers?.filter(\.isModelAccount).allSatisfy { !$0.installed } == true
        }
        if !Task.isCancelled {
            let previousDirectory = model?.server == api.scopeID ? model?.configurationDirectory : nil
            model = Model(server: api.scopeID, configurationDirectory: preferences?.file.directory ?? previousDirectory,
                          name: name, noAccounts: noAccounts, catalog: preferences?.global)
        }
    }

    func readUsage(_ api: OCAPI, directory: String, includePlanLimit: Bool = true) async {
        let configTask = Task { try? await OCGlobalConfig(api: api).file().document.value }
        defer { configTask.cancel() }
        do {
            let found = try await OCUsageLimitsClient(api: api).limits(directory: directory, fresh: false)
            guard !Task.isCancelled else { return }
            OCUsageRings.remember(found)
            let previous = usage.flatMap { $0.server == api.scopeID && $0.directory == directory ? $0 : nil }
            let knownBefore = previous.map { $0.namesKnown || $0.accountNames != nil } ?? false
            var snapshot = Usage(server: api.scopeID, directory: directory, limits: found)
            snapshot.offersPlanLimit = previous?.offersPlanLimit ?? false
            if knownBefore {
                snapshot.accountNames = previous?.accountNames
                snapshot.namesKnown = true
            }
            let hasClaudeAccounts = found?.claudeAccounts.isEmpty == false
            if hasClaudeAccounts, !knownBefore {
                // Both reads started together. Publish the meters with an empty name of
                // the same height while the saved names are still on their way.
                snapshot.accountNames = nil
                snapshot.namesKnown = false
            }
            usage = snapshot
            async let fallback: OCFallbackSettings? = includePlanLimit ? (try? OCFallbackClient(api: api).settings(directory: directory)) : nil
            if hasClaudeAccounts {
                if let config = await configTask.value {
                    snapshot.accountNames = OCClaudeAccountNames(config)
                } else if !knownBefore {
                    snapshot.accountNames = nil
                }
                // A failed read keeps names already known for this server and folder;
                // when none were ever read, the standard account label shows.
                snapshot.namesKnown = true
                if !Task.isCancelled { usage = snapshot }
            }
            snapshot.offersPlanLimit = await fallback?.offersPlanLimit == true
            if !Task.isCancelled { usage = snapshot }
        } catch {
            // A failed read says nothing about the plugin, so the row stays as it was.
            guard !Task.isCancelled, usage?.server != api.scopeID || usage?.directory != directory else { return }
            usage = Usage(server: api.scopeID, directory: directory, failed: true)
        }
    }

    func readBrief(_ api: OCAPI, home: OCSession?) async {
        guard let folder = home?.directory else { return }
        do {
            let found = try await OCProactiveClient(api: api).background(directory: folder)
            guard !Task.isCancelled else { return }
            brief = found.map { !$0.settings.enabled ? String(localized: "Off") : $0.settings.paused ? String(localized: "Paused") : String(localized: "On") }
                ?? String(localized: "Off")
        } catch {
            if !Task.isCancelled { brief = nil }
        }
    }
}

struct OCSettingsHome: View {
    @Environment(\.ocWindowRoom) private var room
    @Environment(\.ocDemo) private var demo
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let firstDay: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @AppStorage("unbound.appearance") private var appearance = 0
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var rowSymbol: CGFloat = 17
    @State private var query = ""
    @State private var nativeSearch: OCSettingIndex.SearchIndex?
    @State private var loadedNativeSearch = false
    @State private var facts = OCSettingsFacts()
    @State private var edit = OCOpenEdit()
    @State private var voiceEdits = OCVoiceSettingsEdits()
    @State private var voiceEditScope = OCOpenEdit.Scope()
    @State private var voiceLoadAttempt = 0
    @State private var leaving: Way?
    @State private var pendingHelpOpen: OCLearnHelpDestination?
    @State private var navigation: OCSettingsNavigation
    @State private var selectedJump: OCSettingsJump?
    @State private var advancedQuery = ""
    @State private var loadedHome: (server: UUID, session: OCSession)?
    @State private var reconnecting = false
    #if os(iOS)
    @State private var iPadSplit: Bool?
    #endif

    init(app: OpenCodeApplication, workspace: OCWorkspace, initialPage: OCSettingsPage? = nil,
         initialLink: OCSettingsLink? = nil, firstDay: Bool = false) {
        self.app = app
        self.workspace = workspace
        self.firstDay = firstDay
        _navigation = State(initialValue: OCSettingsNavigation(link: initialLink ?? initialPage.map { .page($0) }))
    }

    private var selection: OCSettingsPage { navigation.selection }
    private var api: OCAPI { workspace.api }
    private var settingsThread: OCThread? { app.sheetThread ?? workspace.thread }
    private var directory: String { settingsThread?.directory ?? workspace.home ?? "" }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var advancedSearch: String {
        matches(.advanced) || hits.contains { $0.page == .advanced && $0.anchor == nil } ? "" : search
    }
    private var usage: OCSettingsFacts.Usage? {
        workspace.isOnline ? facts.usage(in: directory, server: api.scopeID) : nil
    }
    private var usageRings: OCUsageRings? {
        demo != nil ? nil : OCSettingsFacts.Usage.rings(usage, online: workspace.isOnline, expected: .expected())
    }
    private var model: OCSettingsFacts.Model? {
        guard let model = facts.model, model.server == api.scopeID else { return nil }
        return model
    }
    private var projectCatalog: OCModelCatalog? {
        // The chat picker already has this scoped catalog for account attribution on some projects.
        // Don't load a location or wait for a second catalog just to show a hint or search result.
        guard workspace.isOnline, !workspace.catalogs.reloading, let thread = settingsThread,
              thread.session.isSidebarRoot, thread.session.workspaceID == nil else { return nil }
        return workspace.catalogs.claudeProjectModels[thread.directory]?.catalog
    }

    private var projectRoles: OCModelSettings.ProjectRoles? {
        guard let thread = settingsThread, let catalog = projectCatalog else { return nil }
        return .init(name: thread.session.sidebarTitle, catalog: catalog) { roles in
            let coordinator = catalog.defaultAgent?.id
            let roleIDs = Set(roles.map(\.id))
            let worker = catalog.projectWorkers(excluding: coordinator).first { roleIDs.contains($0.id) }
            let route: OCProjectRoute
            let anchor: String?
            if let worker {
                route = .channel
                anchor = "channel.settings.model." + worker.id
            } else if let coordinator, roleIDs.contains(coordinator) {
                route = .channel
                anchor = "channel.settings.coordinator.agent"
            } else {
                route = .models
                anchor = roles.first.map { "models.settings.agent." + $0.id }
            }
            return AnyView(OCProjectPage(app: app, workspace: workspace, thread: thread, route: route)
                .environment(\.ocSettingsJump, anchor.map { OCSettingsJump(row: $0) })
                .ocEscapeGoesBack())
        }
    }
    private var modelReads: [OCCatalogRead<UUID>]? {
        guard demo == nil, phase == .active, workspace.isOnline, !workspace.catalogs.reloading else { return nil }
        return OCSettingsFacts.Model.reads(server: api.scopeID, directory: model?.configurationDirectory ?? directory,
                                          catalogs: workspace.catalogs)
    }
    private var checkingServer: Bool { reconnecting || (!workspace.isOnline && workspace.checking) }
    private var listedHome: OCSession? { workspace.sessions.first { $0.appearance.primary && $0.archivedAt == nil } }
    /// The list has no Everything while it shows archived chats, so it's read on its own then.
    private var home: OCSession? { listedHome ?? (loadedHome?.server == api.scopeID ? loadedHome?.session : nil) }
    private var voiceExit: OCEditorExit { .init(changed: voiceEdits.hasUnsavedChanges, busy: voiceEdits.saving) }
    private var voiceLoadKey: String { "\(workspace.isOnline)-\(voiceLoadAttempt)" }

    var body: some View {
        layout
            .task {
                let index = await OCSettingIndex.bundledSearchIndex.value
                guard !Task.isCancelled else { return }
                nativeSearch = index
                loadedNativeSearch = true
            }
            .task(id: modelReads) { if modelReads != nil { await facts.readModel(api) } }
            .task(id: [read(.plugins), read(.schedules), read(.connections), briefRead]) {
                if workspace.isOnline { await facts.readBrief(api, home: home) }
            }
            .task(id: voiceLoadKey) {
                voiceEdits.loaded = false
                voiceEdits.loadFailed = false
                guard demo == nil, workspace.isOnline else { return }
                let legacy = OCVoiceOption.showsWidgetDestination
                    ? UserDefaults.standard.string(forKey: OCVoiceShortcutChoice.key) : nil
                guard let loaded = await OCVoiceSettingsStore.shared.refresh(api: api, migratingStartIn: legacy)?.value,
                      !Task.isCancelled else { return }
                voiceEdits.loaded = loaded
                voiceEdits.loadFailed = !loaded
            }
            .task(id: [read(.limits), read(.connections), read(.models)]) {
                guard read(.limits) != nil else { return }
                while !Task.isCancelled {
                    await facts.readUsage(api, directory: directory)
                    try? await Task.sleep(for: OCUsagePage.interval)
                }
            }
            .task(id: HomeRead(server: api.scopeID, online: workspace.isOnline, needed: listedHome == nil)) {
                guard demo == nil, workspace.isOnline, listedHome == nil else { return }
                let server = api.scopeID
                if let found = try? await OCServerPage.primaryHome(using: workspace.client), !Task.isCancelled {
                    loadedHome = (server, found)
                }
            }
            .environment(edit)
            .interactiveDismissDisabled(voiceExit != .dismiss)
            .onChange(of: voiceExit, initial: true) { _, _ in
                voiceEditScope.update(in: edit, changed: voiceEdits.hasUnsavedChanges, saving: voiceEdits.saving) { [weak voiceEdits = voiceEdits] in
                    voiceEdits?.discard()
                }
            }
            .onChange(of: voiceEdits.failed) { _, failed in
                if failed { AccessibilityNotification.Announcement(String(localized: "Couldn’t save voice settings.")).post() }
            }
            .confirmationDialog("Discard your changes?", isPresented: Binding(
                get: { leaving != nil && !edit.saving }, set: { if !$0 { leaving = nil } }
            ), titleVisibility: .visible, presenting: leaving) { way in
                Button("Discard changes", role: .destructive) { go(way) }
                Button("Keep editing", role: .cancel) {}
            }
            .onChange(of: edit.saving) { _, saving in if saving { leaving = nil } }
            .onChange(of: leaving) { _, way in
                if way == nil, pendingHelpOpen != nil { pendingHelpOpen = nil }
            }
    }

    private struct Scope: Equatable {
        let server: UUID
        let directory: String
    }

    private var briefRead: OCCatalogRead<Scope>? {
        guard workspace.isOnline, let directory = home?.directory else { return nil }
        return OCCatalogRead(scope: Scope(server: api.scopeID, directory: directory), revision: nil)
    }

    private struct HomeRead: Equatable {
        let server: UUID
        let online: Bool
        let needed: Bool
    }

    /// The list stays in reach beside an open editor, so leaving one asks before anything is lost.
    private enum Way: Equatable {
        case out
        case to(OCSettingsPage, anchor: String? = nil)
    }

    private func leave(_ way: Way) {
        guard !edit.saving else { return }
        if case .to(let page, let anchor) = way, anchor == nil, selectedJump == nil,
           !OCSettingsSearch.changesPage(page, from: selection, query: advancedSearch, openQuery: advancedQuery) { return }
        if edit.changed { leaving = way } else { go(way) }
    }

    private func go(_ way: Way) {
        guard edit.discard() else {
            pendingHelpOpen = nil
            return
        }
        switch way {
        case .out:
            if let destination = pendingHelpOpen {
                pendingHelpOpen = nil
                app.queuedHelpOpen = (destination, room?.sceneID)
            }
            if firstDay { app.dismissPanel() } else { dismiss() }
        case .to(let page, let anchor):
            pendingHelpOpen = nil
            if page == .advanced { advancedQuery = advancedSearch }
            navigation.select(page)
            selectedJump = anchor.map { OCSettingsJump(row: $0) }
            navigation.compactPath = Self.routedCompactPath(navigation.compactPath, to: page, stacked: usesStack)
        }
    }

    /// The stacked layout (iPhone, narrow iPad) navigates by its path; the split
    /// layout (Mac, wide iPad) navigates by selection and leaves the path alone.
    static func usesStackedLayout(iPad: Bool, showsSplit: Bool?) -> Bool {
        !iPad || showsSplit != true
    }

    static func routedCompactPath(_ compactPath: [OCSettingsPage], to page: OCSettingsPage,
                                  stacked: Bool) -> [OCSettingsPage] {
        stacked ? [page] : compactPath
    }

    /// "Back to connecting" from the Help sample always lands on Server, even
    /// when Settings was opened directly to Server and selection is unchanged.
    static func helpServerFromSample(selection: OCSettingsPage, compactPath: [OCSettingsPage],
                                     stacked: Bool) -> (selection: OCSettingsPage, compactPath: [OCSettingsPage]) {
        (.server, routedCompactPath(compactPath, to: .server, stacked: stacked))
    }

    private func openServerFromHelp() {
        pendingHelpOpen = nil
        guard !edit.saving else { return }
        if edit.changed {
            leaving = .to(.server)
        } else {
            let route = Self.helpServerFromSample(selection: selection, compactPath: navigation.compactPath,
                                                  stacked: usesStack)
            navigation.select(route.selection)
            selectedJump = nil
            navigation.compactPath = route.compactPath
        }
    }

    private var usesStack: Bool {
        #if os(macOS)
        false
        #else
        Self.usesStackedLayout(iPad: UIDevice.current.userInterfaceIdiom == .pad, showsSplit: iPadSplit)
        #endif
    }

    private func read(_ screen: OCCatalogChanges.Screen) -> OCCatalogRead<Scope>? {
        guard demo == nil, phase == .active, workspace.isOnline, !workspace.catalogs.reloading else { return nil }
        return OCCatalogRead(scope: Scope(server: api.scopeID, directory: directory),
                             revision: workspace.catalogs.revision(screen, in: directory))
    }

    @ViewBuilder private var layout: some View {
        if firstDay { NavigationStack { checklist } }
        else { regularLayout }
    }

    @ViewBuilder private var regularLayout: some View {
        #if os(macOS)
        split(sidebar: 236)
            .toolbar {
                // While editing, only the editor should decide whether the sheet can close.
                if !edit.changed && !edit.saving {
                    OCFinishToolbarItem {
                        // Without this it answers Escape on every page. That key goes back first, then closes.
                        done.keyboardShortcut(nil)
                    }
                }
            }
        #else
        if UIDevice.current.userInterfaceIdiom == .pad {
            GeometryReader { page in
                // At the largest text sizes a narrow list would break its words.
                let fitsSplit = page.size.width >= 680 && !textSize.isAccessibilitySize
                let showsSplit = Self.showsIPadSplit(preferred: fitsSplit, current: iPadSplit, edit: edit)
                Group {
                    if showsSplit { split(sidebar: fitsSplit ? (page.size.width < 860 ? 250 : 290) : nil) }
                    else { stack }
                }
                .onChange(of: showsSplit, initial: true) { _, shown in iPadSplit = shown }
            }
        } else { stack }
        #endif
    }

    static func showsIPadSplit(preferred: Bool, current: Bool?, edit: OCOpenEdit) -> Bool {
        // Each layout owns a stack, so changing layouts would remove the editor.
        if let current, edit.changed || edit.saving { return current }
        return preferred
    }

    private var done: some View {
        Button("Done") { leave(.out) }.disabled(edit.saving)
            .accessibilityIdentifier("settings.done")
    }

    // MARK: Pages

    private struct Batch: Identifiable {
        let id: String
        var title: String?
        let pages: [OCSettingsPage]
    }

    private var groups: [Batch] {
        var all = [
            Batch(id: "device", title: Self.device, pages: [.general, .appearance, .notifications, .setupChecklist, .help]),
            Batch(id: "conversations", title: String(localized: "Conversations"),
                  pages: [.models, .voice, .dictation, .proactive, .instructions, .permissions]),
            Batch(id: "server", title: String(localized: "Accounts & server"),
                  pages: [.connections, .usage, .server, .lostDevice])
        ]
        // The open project has its own settings page, so its rows appear here only when they are searched for.
        if !search.isEmpty, let session = settingsThread?.session {
            all.append(Batch(id: "project", title: session.sidebarTitle, pages: OCProjectRoute.allCases
                .filter { $0.canOpen(in: session) }
                .map(OCSettingsPage.project)))
        }
        return all.compactMap { group in
            let shown = group.pages.filter { matches($0) && (demo == nil || ![.setupChecklist, .lostDevice].contains($0)) }
            return shown.isEmpty ? nil : Batch(id: group.id, title: group.title, pages: shown)
        }
    }

    private func matches(_ page: OCSettingsPage) -> Bool {
        OCSettingsSearch.matches(query, [title(page)] + page.terms)
    }

    /// Settings found by their own names. A page that is already listed under the same name isn't repeated.
    private var hits: [OCSettingsHit] {
        let listed = Set(groups.flatMap(\.pages).map(title))
        var rows = OCSettingsSearch.hits(search, usage: usage?.limits != nil, planLimit: usage?.offersPlanLimit == true,
                                         catalog: model?.catalog)
            .filter { !listed.contains($0.title) }
        if let session = settingsThread?.session {
            let keys = OCSettingsSchema.bundled.map { Set($0.properties.keys) } ?? []
            rows += OCSettingsSearch.projectHits(search, name: session.sidebarTitle, task: session.parentID != nil,
                                                 nativeKeys: keys, catalog: projectCatalog)
        }
        return rows
    }

    /// An option without a page of its own is in Advanced, which opens with the same search.
    private var isInAdvanced: Bool {
        guard !search.isEmpty else { return false }
        if matches(.advanced) { return true }
        let keys = nativeSearch?.keys(matching: search) ?? []
        return !keys.subtracting(OCSettingOptions.dedicatedKeys).isEmpty && !hits.contains { $0.page == .advanced }
    }

    private func title(_ page: OCSettingsPage) -> String {
        if case .project(let route) = page { return settingsThread.map { route.title($0.session) } ?? "" }
        return page.title
    }

    private func value(_ page: OCSettingsPage) -> String? {
        if demo != nil, page.demoNeeds != nil { return String(localized: "Needs a server") }
        return switch page {
        case .server:
            if workspace.isOnline { app.server.name }
            else if checkingServer { String(localized: "Checking…") }
            else { String(localized: "Offline") }
        case .models:
            if checkingServer { String(localized: "Checking…") }
            else if !workspace.isOnline { String(localized: "Unavailable") }
            else if let model { model.name ?? String(localized: "Unavailable") }
            else { String(localized: "Checking…") }
        case .voice: OCVoiceOption.displayName(OCVoiceSettingsStore.shared.snapshot(api: api).liveVoice)
        case .usage: OCSettingsFacts.Usage.label(usage, online: workspace.isOnline)
        case .proactive: workspace.isOnline ? facts.brief : nil
        case .appearance:
            appearance == 0 ? String(localized: "System") : appearance == 1 ? String(localized: "Light") : String(localized: "Dark")
        #if os(iOS)
        case .notifications: workspace.isOnline ? OCNotificationSummary.value(for: api) : String(localized: "Offline")
        #endif
        default: nil
        }
    }

    private func accessibleValue(_ page: OCSettingsPage, for id: String) -> String {
        guard id == page.id else { return "" }
        if page == .usage, let usageRings { return usageRings.spoken() }
        if page == .server, demo == nil {
            if workspace.isOnline { return String(localized: "\(app.server.name), Connected") }
            if checkingServer { return String(localized: "\(app.server.name), Checking…") }
            return String(localized: "\(app.server.name), Offline")
        }
        return value(page) ?? ""
    }

    private static var device: String {
        #if os(macOS)
        String(localized: "This Mac")
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "This iPad") : String(localized: "This iPhone")
        #endif
    }

    @ViewBuilder private func destination(_ page: OCSettingsPage, beside: Bool, anchor: String? = nil) -> some View {
        if let demo, let needs = page.demoNeeds {
            OCDemoNeedsServer(title: needs.title, detail: needs.detail, demo: demo)
        } else if let demo, page == .project(.channel) {
            OCDemoProjectPage(app: app, workspace: workspace, demo: demo)
        } else { fullPage(page, beside: beside, anchor: anchor) }
    }

    @ViewBuilder private func fullPage(_ page: OCSettingsPage, beside: Bool, anchor: String?) -> some View {
        switch page {
        case .general: OCGeneralSettings(device: Self.device)
        case .models:
            OCModelSettings(api: api, directory: directory, usageFacts: facts,
                            offline: workspace.isOnline ? nil : reconnectStatus(prefix: "models.settings"),
                            projectRoles: projectRoles)
        case .voice: OCVoiceSettingsPage(workspace: workspace, edits: voiceEdits, reload: { voiceLoadAttempt += 1 })
        case .dictation: dictationPage
        case .usage: OCUsagePage(api: api, directory: directory, serverName: app.server.name, initialLimits: usage?.limits)
        case .proactive: OCProactiveSettings(api: api, session: home, workspace: workspace)
        case .instructions: OCMainInstructions(api: api, directory: directory)
        case .permissions: OCPermissionsPage(workspace: workspace, project: nil)
        case .connections:
            OCConnectionsPage(workspace: workspace, directory: directory, place: beside ? .beside : .pushed,
                              claudeAccountCount: usage?.limits?.claudeAccounts.count,
                              route: $navigation.connectionRoute)
        case .appearance: OCPreferences()
        case .notifications: notificationsPage
        case .lostDevice: OCLostDevice(server: app.server, workspace: workspace).id(api.scopeID)
        case .server: serverPage
        case .setupChecklist: checklist
        case .help:
            OCSettingsHelpPage(app: app, workspace: workspace, visit: app.server.learn,
                               leave: { leave(.out) },
                               onServer: { openServerFromHelp() },
                               onOpen: { destination in
                                   pendingHelpOpen = nil
                                   guard !edit.saving else { return }
                                   pendingHelpOpen = destination
                                   leave(.out)
                               })
        case .advanced: OCServerSettings(api: api, initialQuery: beside ? advancedQuery : advancedSearch,
                                         directory: directory, serverName: app.server.name, initialKey: anchor)
        case .project(let route):
            if let thread = settingsThread, route.canOpen(in: thread.session) {
                OCProjectPage(app: app, workspace: workspace, thread: thread, route: route, anchor: anchor)
            }
        }
    }

    private var checklist: some View {
        OCSetupChecklist(workspace: workspace, directory: directory, firstDay: firstDay,
                         finish: { leave(.out) }) { route in
            switch route {
            case .server: serverPage.ocEscapeGoesBack()
            case .dictation: dictationPage.ocEscapeGoesBack()
            case .notifications: notificationsPage.ocEscapeGoesBack()
            case .providers:
                OCConnections(api: api, directory: directory, place: .pushed, category: .providers).ocEscapeGoesBack()
            }
        }
    }

    private var serverPage: some View {
        OCServerPage(server: app.server, workspace: workspace, home: home) { leave(.out) }
    }

    private var dictationPage: some View {
        OCDictationSettingsPage(workspace: workspace, directory: directory)
    }

    private var notificationsPage: some View {
        #if os(iOS)
        OCNotifications(api: api)
        #else
        OCSettingsScroll(title: OCSettingsPage.notifications.title) {
            Text(verbatim: OCAlertSetupCopy.otherDevices)
                .foregroundStyle(palette.muted).padding(.horizontal, 16)
                .id("notifications.availability")
        }
        #endif
    }

    // MARK: iPhone, and an iPad window too narrow for two columns

    private var stack: some View {
        NavigationStack(path: $navigation.compactPath) {
            OCSettingsScroll(title: String(localized: "Settings")) {
                OCSettingsSearchField(prompt: String(localized: "Search"), query: $query)
                if search.isEmpty { serverStatus(beside: false) }
                ForEach(groups) { group in
                    OCSettingsGroup(group.title, separatorInset: 28 + OCSettingsLine.iconWidth(for: rowSymbol)) {
                        ForEach(group.pages) { page in link(page, id: page.id) { line(page) } }
                    }
                }
                if let demo, search.isEmpty { demoGroup(demo) }
                if !search.isEmpty {
                    let hits = hits
                    if !hits.isEmpty || isInAdvanced {
                        OCSettingsGroup {
                            ForEach(hits) { hit in
                                link(hit.page, id: "settings.hit." + hit.id, anchor: hit.anchor) {
                                    OCSettingsLine(title: hit.title, note: hit.place)
                                }
                            }
                            if isInAdvanced { link(.advanced, id: OCSettingsPage.advanced.id) { advanced } }
                        }
                    } else if groups.isEmpty { nothingFound }
                }
            }
            #if os(iOS)
            .ocOnEscape { if query.isEmpty { leave(.out) } else { query = "" } }
            #endif
            .toolbar { OCFinishToolbarItem { done } }
            .navigationDestination(for: OCSettingsPage.self) { page in
                destination(page, beside: false)
                    .ocEscapeGoesBack()
                    .toolbar { OCFinishToolbarItem { done } }
            }
        }
    }

    private static let demoNote = String(localized: "Demo chats and choices are separate from your own. Leaving clears them.")

    private func demoGroup(_ demo: OCDemo) -> some View {
        OCSettingsGroup(String(localized: "Demo"), note: Self.demoNote, separatorInset: 28 + OCSettingsLine.iconWidth(for: rowSymbol)) {
            Button { demo.go(.again) } label: { OCSettingsLine(title: String(localized: "Start over"), icon: "arrow.clockwise") }
                .buttonStyle(.plain).accessibilityIdentifier("settings.demo.again")
            Button { demo.go(.exit) } label: { OCSettingsLine(title: String(localized: "Exit demo"), icon: "rectangle.portrait.and.arrow.right") }
                .buttonStyle(.plain).accessibilityIdentifier("settings.demo.exit")
        }
    }

    private func demoSidebar(_ demo: OCDemo) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Demo").font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                .padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 3).accessibilityAddTraits(.isHeader)
            ForEach([OCDemo.Way.again, .exit], id: \.self) { way in
                Button { demo.go(way) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: way == .again ? "arrow.clockwise" : "rectangle.portrait.and.arrow.right")
                            .frame(width: iconWidth).foregroundStyle(palette.muted).accessibilityHidden(true)
                        Text(way == .again ? "Start over" : "Exit demo").foregroundStyle(palette.ink)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6).frame(minHeight: Self.rowHeight).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier(way == .again ? "settings.demo.again" : "settings.demo.exit")
            }
            Text(verbatim: Self.demoNote).font(.footnote).foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10).padding(.top, 6)
        }
    }

    private func link<Row: View>(_ page: OCSettingsPage, id: String, anchor: String? = nil, @ViewBuilder row: () -> Row) -> some View {
        NavigationLink {
            destination(page, beside: false, anchor: anchor)
                .environment(\.ocSettingsJump, anchor.map { OCSettingsJump(row: $0) })
                .ocEscapeGoesBack()
                #if os(iOS)
                .toolbar { OCFinishToolbarItem { done } }
                #endif
        } label: { row() }
            .buttonStyle(.plain).accessibilityIdentifier(id)
            .accessibilityValue(accessibleValue(page, for: id))
    }

    @ViewBuilder private func line(_ page: OCSettingsPage) -> some View {
        if page == .usage, let usageRings {
            OCUsageRow(rings: usageRings) {
                Image(systemName: page.icon).font(.system(size: min(rowSymbol, 30))).foregroundStyle(palette.muted)
                    .frame(width: OCSettingsLine.iconWidth(for: rowSymbol))
                    .accessibilityHidden(true)
            }
            .padding(.top, 11).padding(.bottom, 8)
        } else {
            OCSettingsLine(title: title(page), icon: page.icon, value: value(page),
                           dot: page == .server && demo == nil ? (workspace.isOnline ? palette.ok : palette.warn) : nil)
        }
    }

    @ViewBuilder private func serverStatus(beside: Bool) -> some View {
        if demo != nil {
            EmptyView()
        } else if !workspace.isOnline {
            reconnectStatus(prefix: "settings.status")
        } else if checkingServer || model == nil {
            OCSettingsStatusCard(title: String(localized: "Checking server settings…"),
                                 message: String(localized: "Your device settings are available."), id: "settings.status.loading") {
                ProgressView().controlSize(.small).accessibilityHidden(true)
            }
        } else if model?.noAccounts == true {
            OCSettingsStatusCard(title: String(localized: "No model accounts"),
                                 message: String(localized: "Connect a provider to see its models."), id: "settings.status.no-accounts") {
                if beside {
                    Button("Connect a provider") { leave(.to(.connections)) }
                        .accessibilityIdentifier("settings.status.connect")
                } else {
                    link(.connections, id: "settings.status.connect") { Text("Connect a provider") }
                }
            }
        }
    }

    private func reconnectStatus(prefix: String) -> OCSettingsReconnect {
        OCSettingsReconnect(serverName: app.server.name, checking: checkingServer, prefix: prefix) {
            guard !checkingServer else { return }
            reconnecting = true
            Task {
                await workspace.refresh()
                reconnecting = false
            }
        }
    }

    private var advanced: some View {
        OCSettingsLine(title: OCSettingsPage.advanced.title,
                       note: matches(.advanced) ? OCSettingsPage.server.title : String(localized: "Includes “\(search)”"))
    }

    @ViewBuilder private var nothingFound: some View {
        if loadedNativeSearch {
            ContentUnavailableView.search(text: search).accessibilityIdentifier("settings.empty")
        } else {
            ProgressView("Searching…").frame(maxWidth: .infinity).padding(.vertical, 24)
        }
    }

    // MARK: Mac, and a wide iPad window: the page opens beside the list

    private func split(sidebar width: CGFloat?) -> some View {
        HStack(spacing: 0) {
            if let width {
                sidebar.frame(width: width).background(palette.sidebar).disabled(edit.saving)
                Divider().overlay(palette.border).ignoresSafeArea()
            }
            NavigationStack {
                destination(selection, beside: true, anchor: selectedJump?.row)
                    .environment(\.ocSettingsJump, selectedJump)
                    #if os(iOS)
                    .ocOnEscape { if query.isEmpty { leave(.out) } else { query = "" } }
                    .toolbar { OCFinishToolbarItem { done } }
                    #else
                    .ocOnEscape { if query.isEmpty { leave(.out) } else { query = "" } }
                    #endif
            }
            .id(selection)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(palette.background)
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                Text("Settings").font(.title2.weight(.semibold)).foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 10).padding(.bottom, 12)
                OCSettingsSearchField(prompt: String(localized: "Search"), query: $query) {
                    if let first = groups.first?.pages.first { leave(.to(first)) }
                    else if let hit = hits.first { leave(.to(hit.page, anchor: hit.anchor)) }
                    else if isInAdvanced { leave(.to(.advanced)) }
                }
                .padding(.bottom, 10)
                if search.isEmpty { serverStatus(beside: true) }
                ForEach(groups) { group in
                    if let heading = group.title {
                        Text(verbatim: heading).font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                            .padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 3)
                            .accessibilityAddTraits(.isHeader)
                    } else if group.id != groups.first?.id {
                        Color.clear.frame(height: 10).accessibilityHidden(true)
                    }
                    ForEach(group.pages) { page in
                        sidebarRow(page, id: page.id, selected: page == selection) {
                            Image(systemName: page.icon).frame(width: iconWidth)
                                .foregroundStyle(palette.muted).accessibilityHidden(true)
                            Text(verbatim: title(page))
                        }
                    }
                }
                if let demo, search.isEmpty { demoSidebar(demo) }
                if !search.isEmpty { sidebarHits }
            }
            .padding(.horizontal, 12).padding(.vertical, 18)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder private var sidebarHits: some View {
        let hits = hits
        if hits.isEmpty && !isInAdvanced {
            if groups.isEmpty { nothingFound }
        } else {
            if !groups.isEmpty { Color.clear.frame(height: 10).accessibilityHidden(true) }
            ForEach(hits) { hit in
                sidebarRow(hit.page, id: "settings.hit." + hit.id, anchor: hit.anchor) { found(hit.title, in: hit.place) }
            }
            if isInAdvanced {
                sidebarRow(.advanced, id: OCSettingsPage.advanced.id, selected: selection == .advanced) {
                    found(OCSettingsPage.advanced.title,
                          in: matches(.advanced) ? OCSettingsPage.server.title : String(localized: "Includes “\(search)”"))
                }
            }
        }
    }

    private func found(_ title: String, in place: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title)
            Text(verbatim: place).font(.footnote).foregroundStyle(palette.muted)
        }
    }

    private func sidebarRow<Row: View>(_ page: OCSettingsPage, id: String, selected: Bool = false, anchor: String? = nil,
                                       @ViewBuilder row: () -> Row) -> some View {
        Button {
            leave(.to(page, anchor: anchor))
        } label: {
            sidebarLabel(page, id: id, row: row)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(palette.ink)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(minHeight: Self.rowHeight)
                .background(selected ? palette.hover : .clear, in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(accessibleValue(page, for: id))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private func sidebarLabel<Row: View>(_ page: OCSettingsPage, id: String,
                                                     @ViewBuilder row: () -> Row) -> some View {
        if id == page.id, page == .usage, let usageRings {
            // The sidebar is narrow, so the rings reach into the row's padding.
            OCUsageRow(rings: usageRings, inset: 0, ringInset: -6, iconSpacing: 8, compact: true,
                       weight: page == selection ? .semibold : nil) {
                Image(systemName: page.icon).frame(width: iconWidth)
                    .foregroundStyle(palette.muted).accessibilityHidden(true)
            }
            .padding(.top, 2)
        } else if id == page.id, [.models, .voice, .proactive, .appearance, .usage, .server].contains(page) && demo == nil || page == .appearance,
                  let value = value(page) {
            let summary = HStack(alignment: .firstTextBaseline, spacing: 6) {
                if page == .server, demo == nil {
                    Circle().fill(workspace.isOnline ? palette.ok : palette.warn).frame(width: 8, height: 8)
                }
                Text(verbatim: value).font(.callout).foregroundStyle(palette.muted)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    HStack(spacing: 8) { row() }.fixedSize()
                    Spacer(minLength: 0)
                    summary.fixedSize().accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) { row() }
                    summary.fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, iconWidth + 8)
                        .accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
        } else {
            HStack(spacing: 10) {
                row().multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
        }
    }

    #if os(macOS)
    private static let rowHeight: CGFloat = 34
    #else
    private static let rowHeight: CGFloat = 44
    #endif
}

#if os(iOS)
/// Room on an iPad for the list and a page side by side.
struct OCSettingsSheetSize: ViewModifier {
    let wide: Bool

    private struct Wide: PresentationSizing {
        func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
            ProposedViewSize(width: 1000, height: 820)
        }
    }

    func body(content: Content) -> some View {
        if wide { content.presentationSizing(Wide()) } else { content }
    }
}

/// In dark, a sheet that floats over the chat is as dark as the dimmed chat around it, so its edge gets a hairline.
struct OCSheetEdge: ViewModifier {
    let floats: Bool
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.overlay {
            if floats, scheme == .dark {
                // The sheet cuts off the outer half.
                ConcentricRectangle(corners: .concentric, isUniform: true).stroke(palette.border, lineWidth: 2)
                    .ignoresSafeArea().allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}
#endif

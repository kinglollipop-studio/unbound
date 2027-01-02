import SwiftUI

/// What Unbound is connected to, with the directory of everything else one tap away.
struct OCConnectionsPage: View {
    let workspace: OCWorkspace
    let directory: String
    /// How the directory it opens is left.
    let place: OCConnections.Place
    /// From Settings' existing scoped Plans and limits read.
    let claudeAccountCount: Int?
    /// A destination from a settings link, cleared once it has opened.
    @Binding var route: OCConnectionRoute?

    init(workspace: OCWorkspace, directory: String, place: OCConnections.Place,
         claudeAccountCount: Int?, route: Binding<OCConnectionRoute?> = .constant(nil)) {
        self.workspace = workspace
        self.directory = directory
        self.place = place
        self.claudeAccountCount = claudeAccountCount
        _route = route
    }

    var body: some View {
        OCConnectionsOverview(workspace: workspace, directory: directory, place: place,
                              claudeAccountCount: claudeAccountCount, route: $route)
            .id(Scope(server: workspace.api.scopeID, directory: directory))
    }

    private struct Scope: Hashable {
        let server: UUID
        let directory: String
    }

    enum InventoryNotice: Equatable {
        case checking, offline, retry

        init?(online: Bool, reading: Bool, failed: Bool) {
            if reading { self = .checking }
            else if !online { self = .offline }
            else if failed { self = .retry }
            else { return nil }
        }
    }

    enum RecapLinkDestination {
        case checking, retry
        case existing(OCMCPDetailTarget)
        case setup(OCConnections.Setup)
    }

    static func isRecapLink(_ route: OCConnectionRoute?) -> Bool {
        guard case .named(let name) = route else { return false }
        return name.caseInsensitiveCompare("recap") == .orderedSame
    }

    /// A failed read cannot establish that a connection name is free.
    static func resolveRecapLink(_ route: inout OCConnectionRoute?, preset: OpenCodeMCPPreset,
                                 running: OCInventoryResult<[OCMCPServer]>,
                                 saved: OCInventoryResult<OCMCPConfiguration>,
                                 reading: Bool = false) -> RecapLinkDestination? {
        guard isRecapLink(route) else { return nil }
        if reading || running.isLoading || saved.isLoading { return .checking }
        guard let servers = running.value, let configuration = saved.value else { return .retry }
        let names = Set(servers.map(\.name)).union(configuration.definitions.keys)
        route = nil
        if let name = names.contains(preset.id) ? preset.id
            : names.sorted().first(where: { $0.caseInsensitiveCompare(preset.id) == .orderedSame }) {
            return .existing(.init(configured: configuration.definitions[name], live: servers.first { $0.name == name }))
        }
        return .setup(.init(preset: preset, servers: servers, configuration: configuration))
    }

    static func readGitHub(previous: OCInventoryResult<OCGitHub.Account>,
                           using read: @Sendable () async throws -> OCGitHub.Account) async -> OCInventoryResult<OCGitHub.Account> {
        do { return .available(try await read()) }
        catch { return previous.value == nil ? .failed : previous }
    }
}

private struct OCConnectionsOverview: View {
    private enum NamedPage: Identifiable {
        case github
        case chrome

        var id: String {
            switch self {
            case .github: "github"
            case .chrome: "chrome"
            }
        }
    }

    let workspace: OCWorkspace
    let directory: String
    let place: OCConnections.Place
    let claudeAccountCount: Int?
    @Binding var route: OCConnectionRoute?

    @State private var providers = OCInventoryResult<[OCProviderEntry]>.loading
    @State private var servers = OCInventoryResult<[OCMCPServer]>.loading
    @State private var saved = OCInventoryResult<OCMCPConfiguration>.loading
    @State private var skills: Int?
    @State private var account = OCInventoryResult<OCGitHub.Account>.loading
    @State private var driveStatus: OCGoogleDrive.Status?
    @State private var provider: OCProviderEntry?
    @State private var service: OCProviderEntry?
    @State private var server: OCMCPDetailTarget?
    @State private var drivePage: OCGoogleDrive.Status?
    @State private var directoryPage: OCConnectionCategory?
    @State private var recapSetup: OCConnections.Setup?
    @State private var namedPage: NamedPage?
    @State private var inventoryLoaded = false
    @State private var signingIn = false
    @State private var showsLocalModels = false
    @State private var attempt = 0
    @State private var githubAttempt = 0
    @State private var readID: UUID?
    @State private var accountReadID: UUID?
    @State private var keyChecks = OCProviderKeyChecks.shared
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase

    private var api: OCAPI { workspace.api }
    private var listedProviders: [OCProviderEntry] {
        (providers.value ?? []).map { $0.applyingKeyCheck(keyChecks, server: api.pendingTaskScope) }
    }
    private var inventory: OCConnectionInventory { .init(api: api, directory: directory) }
    private var github: OCGitHub { .init(command: OCServerCommand(api: api, directory: directory)) }
    private var drive: OCGoogleDrive { .init(api: api, directory: directory) }
    private var overviewGitHubRead: Int? {
        if case .github? = namedPage { return nil }
        return githubAttempt
    }
    /// An open page has its own copy, and this one reads again when it closes.
    private var covered: Bool {
        provider != nil || service != nil || server != nil || drivePage != nil || directoryPage != nil
            || recapSetup != nil || namedPage != nil || showsLocalModels
    }

    private var trigger: OCCatalogRead<Int>? {
        guard phase == .active, workspace.isOnline, !directory.isEmpty, !covered, !workspace.catalogs.reloading else { return nil }
        return OCCatalogRead(scope: attempt, revision: workspace.catalogs.revision(.connections, in: directory, including: saved.value?.configDirectory))
    }

    var body: some View {
        OCSettingsScroll(title: String(localized: "Connections")) {
            if OCConnectionsPage.isRecapLink(route) { recapLinkStatus }
            models
            apps
            OCSettingsGroup(String(localized: "Skills")) {
                Button { directoryPage = .skills } label: {
                    OCSettingsLine(title: String(localized: "Your skills"), value: skills.map { $0.formatted() })
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("connections.skills")
            }
            OCSettingsGroup {
                Button { directoryPage = .all } label: {
                    Text("Add a connection or skill").foregroundStyle(palette.accentInk)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("connections.add")
            }
        }
        .refreshable {
            async let githubCheck: Void = checkGitHub()
            await reload()
            await githubCheck
        }
        .task(id: trigger) { if trigger != nil { await reload() } }
        // Asking GitHub takes a command, so catalog changes only refresh inventory.
        .task(id: overviewGitHubRead) { if overviewGitHubRead != nil { await checkGitHub() } }
        .ocPage($provider) { entry in
            OCSignIn(isPage: true, api: api, directory: directory, integrationID: entry.id, provider: entry)
        }
        .ocPage($service) { entry in
            OCSignIn(isPage: true, api: api, directory: directory, integrationID: entry.id, serviceName: entry.name)
        }
        .ocPage($server) { target in
            OCMCPDetails(inventory: inventory, target: target).ocEscapeGoesBack()
        }
        .ocPage($drivePage) { status in
            OCGoogleDrivePage(drive: drive, status: status) { updated in
                readID = nil
                driveStatus = updated
                attempt += 1
            }
            .ocEscapeGoesBack()
        }
        .ocPage($directoryPage) { category in
            OCConnections(api: api, directory: directory, place: place, category: category)
        }
        .sheet(isPresented: $showsLocalModels) {
            OCLocalModelSetup(models: .init(api: api, directory: directory))
                .environment(\.duetPalette, palette)
        }
        .ocPage($recapSetup) { setup in
            OCConnections(api: api, directory: directory, place: place, setup: setup)
        }
        .ocPage($namedPage) { page in
            switch page {
            case .github:
                githubPage
                    .task(id: githubAttempt) { await checkGitHub() }
                    .sheet(isPresented: $signingIn) {
                        NavigationStack { OCGitHubSignIn(github: github) { signingIn = false; githubAttempt += 1 } }
                            .modifier(OCRepositorySheetSize())
                    }
            case .chrome:
                OCChromePage(workspace: workspace).ocEscapeGoesBack()
            }
        }
        .onChange(of: route, initial: true) { _, _ in applyRoute() }
    }

    // MARK: Models

    @ViewBuilder private var models: some View {
        OCSettingsGroup(String(localized: "Model accounts")) {
            ForEach(listedProviders.filter { $0.installed && $0.isModelAccount }) { entry in
                Button { provider = entry } label: {
                    OCSettingsLine(title: entry.name, value: entry.overviewStatus(claudeAccountCount: claudeAccountCount))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("opencode.provider.\(entry.id)")
            }
            Button { directoryPage = .providers } label: {
                OCSettingsLine(title: String(localized: "Sign in to a model provider"))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("connections.providers.sign-in")
            Button { showsLocalModels = true } label: {
                OCSettingsLine(title: String(localized: "Use a local model"), note: String(localized: "No AI account needed"))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("connections.providers.local")
        }
        switch providers {
        case .loading: inventoryStatus(nil)
        case .failed: inventoryStatus(String(localized: "Your model accounts couldn’t be read."))
        case .unavailable, .available: EmptyView()
        }
    }

    // MARK: Apps

    /// This Mac's Chrome is a connection of its own on the server. It has its own row here.
    private func listed(excluding driveServer: String?) -> [OCMCPServer] {
        #if os(macOS)
        let chrome = workspace.chromeBridge.enabled ? workspace.chromeBridge.serverName : nil
        #else
        let chrome: String? = nil
        #endif
        return (servers.value ?? []).filter { $0.name != chrome && $0.name != driveServer }
            .sorted { title($0).localizedStandardCompare(title($1)) == .orderedAscending }
    }

    private func statusNeedsSignIn(_ entry: OCProviderEntry) -> Bool {
        entry.integration?.needsSignIn == true || entry.integration?.connections.first?.needsSignIn == true
    }

    private func serviceStatus(_ entry: OCProviderEntry) -> String {
        guard let integration = entry.integration else { return String(localized: "Sign in") }
        if statusNeedsSignIn(entry) { return String(localized: "Sign in needed") }
        if let current = integration.connections.first, !current.needsSignIn {
            return current.label.isEmpty ? String(localized: "Signed in") : current.label
        }
        return String(localized: "Sign in")
    }

    private func title(_ server: OCMCPServer) -> String {
        server.displayName(verifiedPreset: saved.value?.definitions[server.name]?.verifiedPreset)
    }

    private var apps: some View {
        let drive = OCConnections.driveRow(driveStatus, alongside: servers.value)
        return VStack(alignment: .leading, spacing: 8) {
            OCSettingsGroup(String(localized: "Apps")) {
                gitHub
                ForEach(listedProviders.filter { !$0.isModelAccount && ($0.integration?.methods.isEmpty == false || $0.integration?.connections.isEmpty == false || $0.integration?.needsSignIn == true) }) { entry in
                    Button { service = entry } label: {
                        OCSettingsLine(title: entry.name, value: serviceStatus(entry),
                                       dot: statusNeedsSignIn(entry) ? palette.warn : nil)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("connections.service.\(entry.id)")
                }
                if let drive {
                    Button { drivePage = drive } label: {
                        OCSettingsLine(title: "Google Drive", note: OCGoogleDrive.summary, value: drive.label)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("connections.drive")
                }
                ForEach(listed(excluding: drive?.server)) { row in
                    Button { server = .init(configured: saved.value?.definitions[row.name], live: row) } label: {
                        OCSettingsLine(title: title(row), value: row.state.label,
                                       dot: [.failed, .needsAuth].contains(row.state) ? palette.warn : nil)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("opencode-mcp.server.\(row.name)")
                }
                ForEach(servers.value.flatMap { saved.value?.absentFromRuntime($0) } ?? []) { entry in
                    Button { server = .init(configured: entry, live: nil) } label: {
                        OCSettingsLine(title: entry.displayName, value: String(localized: "Not loaded"))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("opencode-mcp.saved.\(entry.name)")
                }
                Button { namedPage = .chrome } label: {
                    OCSettingsLine(title: "Chrome", note: String(localized: "Sites and tabs you share"), value: chrome)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("connections.chrome")
                OCWebSearchRow(api: api)
            }
            if case .failed = servers, !OCConnectionsPage.isRecapLink(route) {
                inventoryStatus(String(localized: "Your other apps couldn’t be read."), showActivity: !showsModelStatus)
            }
        }
    }

    private var chrome: String? {
        #if os(macOS)
        guard workspace.chromeBridge.isAvailable else { return nil }
        return workspace.chromeBridge.statusText(online: workspace.isOnline, directory: directory)
        #else
        return nil
        #endif
    }

    @ViewBuilder private var gitHub: some View {
        let note = String(localized: "Repositories for your projects")
        switch account {
        case .available(.signedIn), .available(.signedOut):
            let status = account.value == .signedOut ? String(localized: "Not signed in") : String(localized: "Connected")
            Button { namedPage = .github } label: {
                OCSettingsLine(title: "GitHub", note: note, value: status)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("connections.github")
        case .available(.unavailable):
            OCSettingsLine(title: "GitHub", note: OCGitHub.missingTool, indicator: nil)
        case .failed, .unavailable:
            OCSettingsLine(title: "GitHub", note: note, value: String(localized: "Unavailable"), indicator: nil)
            OCSettingsProblem(text: String(localized: "Couldn’t check GitHub.")) { githubAttempt += 1 }
                .disabled(accountReadID != nil)
        case .loading:
            OCSettingsLine(title: "GitHub", note: note, indicator: nil)
        }
    }

    @ViewBuilder private var githubPage: some View {
        if case .available(.signedIn(let name)) = account {
            OCGitHubAccount(github: github, name: name) {
                accountReadID = nil
                account = .loading
                githubAttempt += 1
            }
        } else {
            OCSettingsScroll(title: "GitHub") {
                switch account {
                case .available(.signedOut):
                    OCSettingsGroup(note: String(localized: "Sign in on this server to copy repositories, push branches and open pull requests.")) {
                        Button { signingIn = true } label: {
                            OCSettingsLine(title: String(localized: "Sign in"), indicator: nil)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Sign in to GitHub")
                        .accessibilityIdentifier("connections.github.sign-in")
                    }
                case .available(.unavailable):
                    OCSettingsProblem(text: OCGitHub.missingTool)
                case .failed, .unavailable:
                    if directory.isEmpty {
                        OCSettingsProblem(text: String(localized: "The server folder is not available yet."))
                    } else {
                        OCSettingsProblem(text: String(localized: "Couldn’t check GitHub.")) { githubAttempt += 1 }
                            .disabled(accountReadID != nil)
                    }
                case .loading:
                    ProgressView("Checking GitHub…").frame(maxWidth: .infinity).padding(.vertical, 24)
                case .available(.signedIn):
                    EmptyView()
                }
            }
            .ocEscapeGoesBack()
        }
    }

    // MARK: Reading

    private var showsModelStatus: Bool {
        switch providers {
        case .loading, .failed: true
        default: false
        }
    }

    @ViewBuilder private var recapLinkStatus: some View {
        if !workspace.isOnline {
            Text("Recap will be checked when Unbound reconnects.")
                .foregroundStyle(palette.muted).padding(.horizontal, 16)
        } else if readID != nil || servers.isLoading || saved.isLoading {
            ProgressView("Checking Recap…").frame(maxWidth: .infinity).padding(.vertical, 16)
        } else {
            OCSettingsProblem(text: String(localized: "Couldn’t check whether Recap is set up.")) {
                attempt += 1
            }
            .accessibilityIdentifier("connections.recap.retry")
        }
    }

    @ViewBuilder private func inventoryStatus(_ failure: String?, showActivity: Bool = true) -> some View {
        switch OCConnectionsPage.InventoryNotice(online: workspace.isOnline, reading: readID != nil, failed: failure != nil) {
        case .checking:
            if showActivity { ProgressView("Checking connections…").frame(maxWidth: .infinity).padding(.vertical, 24) }
        case .offline:
            if showActivity { OCSettingsProblem(text: String(localized: "Connections will be checked when you’re back online.")) }
        case .retry:
            if let failure {
                OCSettingsProblem(text: failure) {
                    guard workspace.isOnline else { return }
                    attempt += 1
                }
            }
        case nil: EmptyView()
        }
    }

    private func reload() async {
        let ticket = UUID()
        readID = ticket
        defer { if readID == ticket { readID = nil } }
        let source = inventory, api = api
        async let models = OCInventoryResult.load { try await OCIntegrationAuth(api: api, directory: source.directory).providers() }
        async let running = OCInventoryResult.load { try await source.mcpServers() }
        async let configured = OCInventoryResult.load { try await OCGlobalConfig(api: api).mcpConfiguration(directory: source.directory) }
        async let count = try? await source.skills().count
        let drive = drive, previousDrive = driveStatus
        async let google = drive.refreshedStatus(previous: previousDrive)
        let found = await (models, running, configured, count, google)
        guard !Task.isCancelled, readID == ticket else { return }
        (providers, servers, saved) = (found.0, found.1, found.2)
        skills = found.3
        driveStatus = found.4
        inventoryLoaded = true
        readID = nil
        applyRoute()
    }

    private func checkGitHub() async {
        guard !directory.isEmpty else {
            account = .failed
            return
        }
        let ticket = UUID()
        accountReadID = ticket
        defer { if accountReadID == ticket { accountReadID = nil } }
        let github = github
        let found = await OCConnectionsPage.readGitHub(previous: account) { try await github.account() }
        if !Task.isCancelled, accountReadID == ticket {
            account = found
        }
    }

    // MARK: Link destinations

    private func serverTarget(named name: String) -> OCMCPDetailTarget? {
        let live = servers.value?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        let configured = saved.value?.definitions.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
        guard live != nil || configured != nil else { return nil }
        return OCMCPDetailTarget(configured: configured, live: live)
    }

    /// Opens the page named by a settings link, without changing configuration.
    private func applyRoute() {
        guard let route else { return }
        if let preset = OpenCodeMCPPreset.all.first(where: { $0.id == "recap" }),
           let recap = OCConnectionsPage.resolveRecapLink(&self.route, preset: preset, running: servers, saved: saved,
                                                          reading: readID != nil) {
            switch recap {
            case .checking, .retry: break
            case .existing(let target): server = target
            case .setup(let setup): recapSetup = setup
            }
            return
        }
        switch route {
        case .category(let category):
            self.route = nil
            directoryPage = category
        case .chrome:
            self.route = nil
            namedPage = .chrome
        case .googleDrive:
            guard inventoryLoaded else { return }
            self.route = nil
            if let driveStatus { drivePage = driveStatus }
        case .github:
            self.route = nil
            namedPage = .github
        case .provider, .service:
            guard inventoryLoaded else { return }
            self.route = nil
            guard let entry = route.typedEntry(in: providers.value ?? []) else { return }
            if entry.isModelAccount { provider = entry } else { service = entry }
        case .named(let id):
            guard inventoryLoaded else { return }
            self.route = nil
            if let entry = providerEntry(matching: id) {
                if entry.isModelAccount { provider = entry } else { service = entry }
                return
            }
            if let target = serverTarget(named: id) { server = target }
        case .server(let name):
            guard inventoryLoaded else { return }
            self.route = nil
            if let target = serverTarget(named: name) { server = target }
        }
    }

    private func providerEntry(matching name: String) -> OCProviderEntry? {
        let entries = providers.value ?? []
        return entries.first { $0.id.caseInsensitiveCompare(name) == .orderedSame }
            ?? entries.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }
}

extension OCProviderEntry {
    /// A word or two beside the name.
    func overviewStatus(claudeAccountCount: Int?) -> String {
        if integration?.needsSignIn == true || integration?.connections.first?.needsSignIn == true {
            return String(localized: "Sign in again")
        }
        if id == "claude-agent", let count = claudeAccountCount, count > 0 {
            return count == 1 ? String(localized: "1 account") : String(localized: "\(count) accounts")
        }
        guard let integration else { return String(localized: "Ready") }
        return switch integration.connections.first?.kind {
        case nil: String(localized: "Ready")
        case "key":
            switch keyCheck {
            case .accepted: String(localized: "Connected")
            case .checking: String(localized: "Checking API key…")
            case .refused: String(localized: "API key not accepted")
            case .inconclusive, .unchecked: String(localized: "Key saved")
            }
        case "external", "env": String(localized: "Set up on the server")
        default: String(localized: "Signed in")
        }
    }
}

struct OCWebSearchRow: View {
    @State private var files: OCSettingFiles
    @State private var selection: OCSettingSelection?
    @Environment(\.scenePhase) private var phase

    init(api: OCAPI) { _files = State(initialValue: OCSettingFiles(api: api, project: nil)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            OCSettingFileRow(key: "websearch", files: files, selection: $selection)
            if let issue = files.issue {
                OCSettingsProblem(text: issue) { Task { await Self.retry(files) } }
                    .padding(.bottom, 12)
            }
        }
        .task(id: phase) { if phase == .active, selection == nil { await files.load() } }
        .ocSettingPages($selection, files: files, onClose: { files.refresh() })
    }

    @MainActor static func retry(_ files: OCSettingFiles) async {
        guard files.issue != nil else { return }
        await files.load()
    }
}

/// Sharing Chrome is set up on the Mac that runs it.
struct OCChromePage: View {
    let workspace: OCWorkspace
    @Environment(\.duetPalette) private var palette

    var body: some View {
        OCSettingsScroll(title: "Chrome") {
            #if os(macOS)
            if workspace.chromeBridge.isAvailable { OCChromeBridgeSection(workspace: workspace) } else {
                words("Chrome sharing isn’t in this build of Unbound.")
            }
            #else
            words("Set this up in Unbound on the Mac that runs Chrome. Open Settings there, then Connections.")
                .accessibilityIdentifier("connections.chrome.mac")
            #endif
        }
    }

    private func words(_ text: LocalizedStringKey) -> some View {
        Text(text).foregroundStyle(palette.muted).padding(.horizontal, 16).frame(maxWidth: .infinity, alignment: .leading)
    }
}

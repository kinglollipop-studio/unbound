import SwiftUI

struct OCConnections: View {
    let api: OCAPI
    let directory: String
    var place = Place.cover
    var category = OCConnectionCategory.all
    /// Set where the page sits in the window instead of on its own.
    var close: (() -> Void)?
    var setup: Setup?

    struct Setup: Identifiable {
        let preset: OpenCodeMCPPreset
        let servers: [OCMCPServer]
        let configuration: OCMCPConfiguration
        var id: String { preset.id }
    }

    /// Where the page sits decides how it is left.
    enum Place {
        /// On its own over the app.
        case cover
        /// On top of the settings list.
        case pushed
        /// Beside the settings list, which stays in view.
        case beside
    }

    private struct Scope: Hashable {
        let api: UUID
        let directory: String
    }

    var body: some View {
        OCConnectionDirectory(api: api, directory: directory, place: place, close: close, category: category, setup: setup)
            .ocStack(unless: place != .cover)
            .id(Scope(api: api.scopeID, directory: directory))
    }

    nonisolated static func serviceRows(_ runtime: [OCMCPServer], saved: [OCConfiguredMCP],
                                        drive: OCGoogleDrive.Status?, connectedOnly: Bool)
        -> (runtime: [OCMCPServer], saved: [OCConfiguredMCP], drive: OCGoogleDrive.Status?) {
        guard connectedOnly else { return (runtime, saved, drive) }
        return (runtime.filter { $0.state == .connected }, [], drive?.state == .connected ? drive : nil)
    }

    nonisolated static func driveRow(_ drive: OCGoogleDrive.Status?, alongside runtime: [OCMCPServer]?) -> OCGoogleDrive.Status? {
        guard let drive, drive.state == .connected, let name = drive.server, let runtime else { return drive }
        return runtime.contains { $0.name == name && $0.state == .connected } ? drive : nil
    }

    nonisolated static func addHeading(for remote: OCMCPRemote?, original: OpenCodeMCPPreset?)
        -> (title: String, changedAddress: String?) {
        let preset = (original?.editableAddress == true ? original : nil)
            ?? OpenCodeMCPPreset.verified(address: remote?.url)
        let title = preset.map { String(localized: "Connect \($0.title)") } ?? String(localized: "Add a connection")
        let expected: String?
        if let original {
            expected = original.requiresAddress ? nil
                : (OCMCPRemote(name: original.id, address: original.address, preset: original)?.url ?? original.address)
        } else {
            expected = nil
        }
        return (title, expected == remote?.url ? nil : remote?.url)
    }
}

enum OCConnectionCategory: String, CaseIterable, Identifiable {
    case all = "All"
    case providers = "Models"
    case plugins = "Plugins"
    case skills = "Skills"
    case design = "Design & media"
    case developer = "Developer"
    case productivity = "Productivity"
    case search = "Search & research"

    var id: String { rawValue }

    static func preset(_ preset: OpenCodeMCPPreset) -> Self {
        switch preset.id {
        case "better-design", "cloudinary", "cloudinary-analysis", "cloudinary-video", "contentful", "contentful-eu",
             "drawio", "elevenlabs", "figma", "framer", "lucid", "miro", "penpot", "sanity", "webflow", "webflow-eu":
            .design
        case "airtable", "amplitude", "amplitude-eu", "atlassian", "attio", "clickup", "coda", "composio", "fellow",
             "fireflies", "granola", "intercom", "intercom-eu", "linear", "mixpanel", "mixpanel-eu", "mixpanel-in", "monday",
             "graphban", "notion", "otter", "recap", "spinach", "square", "stripe", "todoist", "todoist-automations", "todoist-comms":
            .productivity
        case "astro", "aws-docs", "cloudflare-docs", "context7", "exa", "huggingface", "langchain-docs", "livekit-docs",
             "microsoft-learn", "mintlify-docs", "openai-docs":
            .search
        default:
            .developer
        }
    }
}

enum OCInventoryResult<Value: Sendable>: Sendable {
    case loading
    case available(Value)
    case unavailable
    case failed

    var value: Value? {
        if case .available(let result) = self { return result }
        return nil
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    mutating func beginRetry() -> Bool {
        guard case .failed = self else { return false }
        self = .loading
        return true
    }

    static func load(_ action: @Sendable () async throws -> Value) async -> Self {
        do {
            return .available(try await action())
        } catch let failure as OCError where failure.status.map({ [404, 405, 501].contains($0) }) == true {
            return .unavailable
        } catch {
            return .failed
        }
    }
}

private struct OCConnectionDirectory: View {
    let api: OCAPI
    let directory: String
    let place: OCConnections.Place
    let close: (() -> Void)?
    let opensInSetup: Bool

    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var searchFocused: Bool

    @State private var query = ""
    @State var category: OCConnectionCategory
    @State private var installedOnly = false
    @State private var discoverOffset = 0
    @State private var servers: OCInventoryResult<[OCMCPServer]> = .loading
    @State private var providers: OCInventoryResult<[OCProviderEntry]> = .loading
    @State private var skills: OCInventoryResult<[OCConnectionSkill]> = .loading
    @State private var saved: OCInventoryResult<OCMCPConfiguration> = .loading
    @State private var driveStatus: OCGoogleDrive.Status?
    @State private var readID: UUID?
    @State private var refresh = UUID()
    @State private var pluginRefresh = UUID()
    @State private var pluginState = OCPluginCatalogState()
    @State private var showsLocalModels = false
    @State private var skillFilter = SkillFilter.all

    private enum SkillFilter: String, CaseIterable {
        case all = "All skills"
        case discoverable = "Used when it fits"
        case requested = "Only when asked for"
    }
    @State private var mutation: Task<Void, Never>?
    @State private var issue: String?
    @State private var notice: String?
    @State private var formIssue: String?
    @State private var addDraft: OCConnectionDraft?
    @State private var removing: OCConnectionRemoval?
    @State private var signIn: OCConnectionSignIn?
    @State private var signInLookup: Task<Void, Never>?
    @State private var details: OCMCPDetailTarget?
    @State private var skillDetails: OCConnectionSkill?
    @State private var provider: OCProviderEntry?
    @State private var plugin: OCPlugin?
    @State private var serverPlugin: OCServerComponent?
    @State private var drivePage: OCGoogleDrive.Status?
    @State private var keyChecks = OCProviderKeyChecks.shared
    /// A page opened from here hides this one, but its work goes on.
    private var covered: Bool {
        addDraft != nil || details != nil || skillDetails != nil || provider != nil || plugin != nil || serverPlugin != nil ||
            drivePage != nil || showsLocalModels
    }

    private var inventory: OCConnectionInventory { .init(api: api, directory: directory) }
    private var drive: OCGoogleDrive { .init(api: api, directory: directory) }
    private var search: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var connected: [OCConnectionMark]? {
        guard let servers = servers.value, let providers = providers.value else { return nil }
        return OCConnectionMark.connected(servers: servers, providers: providers, configuration: saved.value)
    }
    private var connectedSpoken: String {
        guard let connected else { return "Connected" }
        return "\(connected.count) connected"
    }
    private var canAdd: Bool { servers.value != nil && saved.value != nil && mutation == nil && catalogs?.reloading != true }

    private var readTrigger: OCCatalogRead<UUID>? {
        guard scenePhase == .active, mutation == nil, catalogs?.reloading != true,
              addDraft == nil, signIn == nil, removing == nil, details == nil else { return nil }
        return OCCatalogRead(scope: refresh, revision: catalogs?.revision(
            .connections, in: directory, including: saved.value?.configDirectory
        ))
    }

    init(api: OCAPI, directory: String, place: OCConnections.Place, close: (() -> Void)?,
         category: OCConnectionCategory, setup: OCConnections.Setup?) {
        self.api = api
        self.directory = directory
        self.place = place
        self.close = close
        opensInSetup = setup != nil
        _category = State(initialValue: category)
        if let setup {
            _servers = State(initialValue: .available(setup.servers))
            _saved = State(initialValue: .available(setup.configuration))
            _addDraft = State(initialValue: .init(
                key: .init(api: api.scopeID, directory: directory, preset: setup.preset.id),
                globallyEditable: setup.configuration.canSaveGlobally, preset: setup.preset
            ))
        }
    }

    var body: some View {
        destination
            .disabled(catalogs?.reloading == true)
            .task(id: readTrigger) {
                guard readTrigger != nil else { return }
                await reload()
            }
            .onChange(of: keyChecks.revision) { _, _ in
                guard !covered else { return }
                requestRefresh()
            }
            .onDisappear {
                // A pane also goes when the window turns or another takes its place. What it started finishes.
                guard !covered, close == nil else { return }
                mutation?.cancel()
                mutation = nil
                signInLookup?.cancel()
                signInLookup = nil
            }
            .sheet(item: $signIn, onDismiss: requestRefresh) { request in
                OCSignIn(api: api, directory: directory, integrationID: request.id, onChange: requestRefresh,
                         automatic: true, serviceName: request.serviceName, verifiedLogo: request.verifiedLogo,
                         endpointHost: request.endpointHost)
            }
            .ocPage($details, onClose: requestRefresh) { target in
                OCMCPDetails(inventory: inventory, target: target, onChange: requestRefresh)
            }
            .ocPage($skillDetails, onClose: requestRefresh) { skill in
                OCConnectionSkillDetails(inventory: inventory, opened: skill, configDirectory: saved.value?.configDirectory)
                    .ocEscapeGoesBack()
            }
            .sheet(isPresented: $showsLocalModels, onDismiss: requestRefresh) {
                OCLocalModelSetup(models: .init(api: api, directory: directory))
                    .environment(\.duetPalette, palette)
            }
            .ocPage($provider, onClose: requestRefresh) { entry in
                OCSignIn(isPage: true, api: api, directory: directory, integrationID: entry.id,
                         onChange: requestRefresh, provider: entry)
            }
            .ocPage($drivePage, onClose: requestRefresh) { status in
                OCGoogleDrivePage(drive: drive, status: status) { updated in
                    readID = nil
                    driveStatus = updated
                    requestRefresh()
                }
                .ocEscapeGoesBack()
            }
            .ocPage($plugin, onClose: { pluginState.clearIssue() }) { item in
                OCPluginDetail(api: api, directory: directory, item: item, state: pluginState)
            }
            .ocPage($serverPlugin, onClose: { pluginState.clearIssue() }) { item in
                OCServerPluginDetail(api: api, directory: directory, opened: item, skills: skills.value ?? [], state: pluginState)
            }
            .alert("Remove \(removing?.name ?? "connection")?",
                   isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                   presenting: removing) { selection in
                Button("Remove", role: .destructive) { remove(selection) }
                Button("Cancel", role: .cancel) {}
            } message: { selection in
                Text(selection.message)
            }
    }

    @ViewBuilder private var destination: some View {
        if opensInSetup, let addDraft {
            addPage(addDraft)
        } else {
            directoryLayout.ocPage($addDraft, onClose: { formIssue = nil }) { addPage($0) }
        }
    }

    private func addPage(_ draft: OCConnectionDraft) -> some View {
        OCConnectionAddPage(draft: draft, busy: mutation != nil, issue: formIssue, add: add)
    }

    private var directoryLayout: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 560
            let inset: CGFloat = compact ? 17 : 24
            let count = typeSize.isAccessibilitySize || geometry.size.width < 720 ? 1 : 2
            let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 28, alignment: .topLeading), count: count)
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            results(columns: columns, compact: compact).padding(.top, 12).padding(.bottom, 30)
                        } header: {
                            categoryChips.padding(.vertical, 6).background(palette.background)
                        }
                    }
                    .id("plugins.top")
                    .frame(maxWidth: 1120, alignment: .leading)
                    .padding(.horizontal, inset)
                    .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("plugins.directory")
                .onChange(of: query) { reader.scrollTo("plugins.top", anchor: .top) }
                .onChange(of: category) { reader.scrollTo("plugins.top", anchor: .top) }
                .onChange(of: installedOnly) { reader.scrollTo("plugins.top", anchor: .top) }
                .scrollDismissesKeyboard(.interactively)
                .refreshable { issue = nil; pluginRefresh = UUID(); await reload() }
                .safeAreaInset(edge: .top, spacing: 0) {
                    header(compact: compact)
                        .frame(maxWidth: 1120).padding(.horizontal, inset)
                        .frame(maxWidth: .infinity).background(palette.background)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    searchBar.padding(.horizontal, inset)
                }
            }
        }
        .background(palette.background)
        .navigationTitle("Connections")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(place == .beside ? .automatic : .hidden, for: .navigationBar)
        #endif
    }

    private func leave() {
        if let close { close() } else { dismiss() }
    }

    /// A window of its own on the Mac already has the title in its bar.
    private var showsTitle: Bool {
        #if os(macOS)
        close != nil
        #else
        true
        #endif
    }

    private func header(compact: Bool) -> some View {
        HStack(spacing: compact ? 5 : 12) {
            if place == .pushed { leaveButton }
            if place != .beside, showsTitle {
                Text("Connections").font(.headline).foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                    .layoutPriority(1)
            }
            Spacer(minLength: 0)
            Button(action: requestRefresh) {
                Group {
                    if readID != nil { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise").ocIconSize() }
                }
                .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(mutation != nil || readID != nil)
            .accessibilityLabel(readID == nil ? "Refresh connections" : "Checking connections…")
            .accessibilityIdentifier("plugins.refresh")
            Button { openAdd() } label: {
                Image(systemName: "plus").ocIconSize().frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .disabled(!canAdd)
            .accessibilityLabel("Add connection")
            .accessibilityIdentifier("opencode-mcp.add")
            if place == .cover { leaveButton }
        }
        .padding(.vertical, 9)
    }

    private var leaveButton: some View {
        Button(action: leave) {
            Image(systemName: place == .pushed ? "chevron.backward" : "xmark")
                .ocIconSize().frame(width: 44, height: 44)
                #if os(iOS)
                .background(palette.surface, in: Circle())
                .overlay(Circle().strokeBorder(palette.border, lineWidth: 1))
                #else
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.plain)
        .accessibilityLabel(place == .pushed ? "Back" : "Close")
        .accessibilityIdentifier("native-connections.close")
        // Last, so the view that listens for the key isn't named as a second button.
        .ocCancelKey(perform: leave)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 5) {
                chip("All", selected: category == .all && !installedOnly) {
                    category = .all
                    installedOnly = false
                }
                chip("Connected", selected: installedOnly) {
                    category = .all
                    installedOnly.toggle()
                }
                .accessibilityLabel(connectedSpoken)
                .accessibilityIdentifier("plugins.connected.count")
                ForEach(OCConnectionCategory.allCases.filter { $0 != .all }) { item in
                    chip(item.rawValue, selected: category == item && !installedOnly) {
                        installedOnly = false
                        category = item
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
        .accessibilityIdentifier("plugins.categories")
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? palette.background : palette.muted)
                .padding(.horizontal, 13).padding(.vertical, 8)
                .background(selected ? palette.ink : .clear, in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Button { searchFocused = true } label: {
                Image(systemName: "magnifyingglass").frame(minWidth: 26, minHeight: 38)
            }
            .buttonStyle(.plain)
            .keyboardShortcut("f", modifiers: .command)
            .accessibilityLabel("Focus connection search")
            TextField("Search connections, plugins & skills", text: $query)
                .textFieldStyle(.plain)
                .font(.subheadline)
                .foregroundStyle(palette.ink)
                .focused($searchFocused)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { searchFocused = false }
                .accessibilityIdentifier("plugins.search")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").frame(minWidth: 28, minHeight: 38)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .foregroundStyle(palette.muted)
        .padding(.horizontal, 16).frame(minHeight: 48)
        .background(palette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.09), radius: 8, y: 3)
        .frame(maxWidth: 720)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(alignment: .bottom) {
            LinearGradient(colors: [palette.background.opacity(0), palette.background, palette.background],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea(edges: .bottom)
        }
    }

    private var featured: [OpenCodeMCPPreset] {
        let names: Set<String> = ["better-design", "figma", "linear", "notion", "sentry", "stripe", "supabase", "cloudflare"]
        return OpenCodeMCPPreset.all.filter { names.contains($0.id) }
    }

    @ViewBuilder
    private func discover(compact: Bool) -> some View {
        if !typeSize.isAccessibilitySize, !featured.isEmpty {
            let offset = discoverOffset % featured.count
            let ordered = Array(featured[offset...]) + Array(featured[..<offset])
            let split = (ordered.count + 1) / 2
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Discover").font(.title3.weight(.semibold)).foregroundStyle(palette.ink)
                    Spacer()
                    Button {
                        discoverOffset += max(1, split - 1)
                    } label: {
                        Image(systemName: "shuffle").ocIconSize().frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.plain).foregroundStyle(palette.muted)
                    .accessibilityLabel("Shuffle featured connections")
                }
                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 6) {
                        if compact {
                            discoverLine(Array(ordered.prefix(split)))
                            discoverLine(Array(ordered.dropFirst(split))).padding(.leading, 14)
                        } else {
                            discoverLine(ordered)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .scrollIndicators(.hidden)
            }
            .padding(.bottom, 10)
        }
    }

    private func discoverLine(_ items: [OpenCodeMCPPreset]) -> some View {
        HStack(spacing: 8) {
            ForEach(items) { item in
                Button {
                    category = .all
                    query = item.title
                    searchFocused = false
                } label: {
                    HStack(spacing: 8) {
                        ConnectionLogo(service: item.id, title: item.title, size: 24, framed: false)
                            .accessibilityHidden(true)
                        Text(item.title).font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(palette.ink)
                    .padding(.leading, 8).padding(.trailing, 14)
                    .frame(minHeight: 42)
                    .background(palette.surface, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show \(item.title)")
            }
        }
    }

    private func results(columns: [GridItem], compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 23) {
            if let issue {
                Label(issue, systemImage: "exclamationmark.circle").font(.footnote)
                    .foregroundStyle(palette.warn)
            }
            if let notice {
                Label(notice, systemImage: "info.circle").font(.footnote)
                    .foregroundStyle(palette.muted)
            }
            if signInLookup != nil {
                ProgressView("Checking if you need to sign in…").controlSize(.small)
            }
            if category == .all || category == .providers {
                if !installedOnly, Self.matchesLocalModels(search) {
                    Button("Use a local model", systemImage: "desktopcomputer") { showsLocalModels = true }
                        .buttonStyle(OCConnectionActionStyle())
                        .accessibilityIdentifier("connections.local-model")
                }
                OCProviders(query: search, installedOnly: installedOnly, columns: columns, result: providers,
                            refresh: retryProviders) { provider = $0 }
            }
            if !installedOnly, search.isEmpty, category == .all {
                discover(compact: compact)
            }
            if ![.providers, .skills, .plugins].contains(category) {
                services(columns: columns)
            }
            if category == .all || category == .plugins
                || (category != .skills && OCPlugin.catalog.contains { $0.visible(in: category) && $0.category != nil }) {
                OCPlugins(api: api, directory: directory, query: search, installedOnly: installedOnly,
                          columns: columns, refresh: pluginRefresh, standalone: category == .plugins,
                          category: category, state: pluginState,
                          skills: skills.value ?? [], open: { plugin = $0 }, openOther: { serverPlugin = $0 })
            }
            if category == .all || category == .skills {
                skillSection(columns: columns)
            }
        }
    }

    @ViewBuilder
    private func services(columns: [GridItem]) -> some View {
        switch servers {
        case .loading:
            ProgressView("Checking OpenCode connections…").controlSize(.small)
        case .unavailable:
            Text("This OpenCode server can’t manage connections.").foregroundStyle(palette.muted)
        case .failed:
            Button("Retry checking connections", systemImage: "arrow.clockwise", action: requestRefresh)
                .buttonStyle(OCConnectionActionStyle())
        case .available(let current):
            if case .failed = saved {
                Button("Retry checking saved connections", systemImage: "arrow.clockwise", action: requestRefresh)
                    .buttonStyle(OCConnectionActionStyle())
            } else if case .unavailable = saved {
                Text("OpenCode’s saved configuration is unavailable.").foregroundStyle(palette.muted)
            }
            let visibleDrive = OCConnections.driveRow(driveStatus, alongside: current)
            let matching = current.filter { server in
                if let driveStatus, server.name == driveStatus.server {
                    return visibleDrive == nil && driveStatus.fits(category, search: search, statusLabel: server.state.label)
                }
                let preset = verifiedPreset(server)
                return matchesCategory(preset)
                    && OpenCodeMCPPreset.matches(search, preset: preset, labels: [server.name, server.displayName, server.state.label])
            }
            let matchingDrive = visibleDrive.flatMap { $0.fits(category, search: search) ? $0 : nil }
            let (selected, savedWithoutRuntime, drive) = OCConnections.serviceRows(
                matching, saved: savedRows(current), drive: matchingDrive, connectedOnly: installedOnly
            )
            serverGrid("Needs attention", rows: selected.filter { [.failed, .needsAuth, .unknown].contains($0.state) }, columns: columns,
                       drive: drive?.state == .signIn ? drive : nil)
            serverGrid("Connected", rows: selected.filter { $0.state == .connected }, columns: columns,
                       drive: drive?.state == .connected ? drive : nil)
            serverGrid("Off and connecting", rows: selected.filter { [.pending, .disabled].contains($0.state) }, columns: columns)
            savedGrid(savedWithoutRuntime, columns: columns)

            if !installedOnly {
                let definitions = saved.value?.definitions ?? [:]
                let takenNames = Set(current.map { $0.name.lowercased() }).union(definitions.keys.map { $0.lowercased() })
                let takenAddresses = Set(definitions.values.compactMap(\.remoteURL))
                let candidates = OpenCodeMCPPreset.matching(search).filter { item in
                    matchesCategory(item) && !takenNames.contains(item.id.lowercased())
                        && (item.requiresAddress || !takenAddresses.contains(item.address))
                }
                let newDrive = drive?.state == .setup ? drive : nil
                if search.isEmpty && category == .all {
                    let highlights = Set(featured.map(\.id))
                    presetGrid("Featured connections", rows: candidates.filter { highlights.contains($0.id) }, columns: columns, drive: newDrive)
                    presetGrid("More connections", rows: candidates.filter { !highlights.contains($0.id) }, columns: columns)
                } else {
                    presetGrid("Apps & services", rows: candidates, columns: columns, drive: newDrive)
                }
                let punctuationOnly = !search.isEmpty && OpenCodeMCPPreset.terms(in: search).isEmpty
                if candidates.isEmpty && selected.isEmpty && drive == nil && savedWithoutRuntime.isEmpty && (punctuationOnly || category != .all) {
                    Text("No matching connections.").foregroundStyle(palette.muted)
                }
            } else if selected.isEmpty && search.isEmpty && drive == nil {
                Text(category == .all ? "Nothing is connected." : "No matching connections.").foregroundStyle(palette.muted)
            }
        }
    }

    private func matchesCategory(_ preset: OpenCodeMCPPreset?) -> Bool {
        category == .all || category == (preset.map(OCConnectionCategory.preset) ?? .developer)
    }

    private func verifiedPreset(_ server: OCMCPServer) -> OpenCodeMCPPreset? {
        saved.value?.definitions[server.name]?.displayPreset
    }

    private func savedRows(_ runtime: [OCMCPServer]) -> [OCConfiguredMCP] {
        (saved.value?.absentFromRuntime(runtime) ?? []).filter { entry in
            matchesCategory(entry.displayPreset)
                && OpenCodeMCPPreset.matches(search, preset: entry.displayPreset, labels: [entry.name])
        }
    }

    @ViewBuilder
    private func savedGrid(_ rows: [OCConfiguredMCP], columns: [GridItem]) -> some View {
        if !rows.isEmpty {
            OCConnectionSection(title: "Configured in OpenCode", columns: columns) {
                ForEach(rows) { entry in
                    OCConnectionTile(title: entry.displayPreset?.title ?? entry.displayName,
                                     detail: "Not loaded in this project", icon: "point.3.connected.trianglepath.dotted",
                                     logo: entry.displayPreset?.id) {
                        Button("Details") { details = .init(configured: entry, live: nil) }
                            .buttonStyle(OCConnectionActionStyle())
                        if let removal = entry.removal {
                            Button("Remove…", role: .destructive) {
                                removing = OCConnectionRemoval(global: removal, preset: entry.displayPreset)
                            }
                                .buttonStyle(OCConnectionActionStyle())
                                .disabled(mutation != nil)
                        }
                    }
                    .accessibilityIdentifier("opencode-mcp.saved.\(entry.name)")
                }
            }
        }
    }

    private func matches(_ labels: String...) -> Bool {
        search.split(whereSeparator: \.isWhitespace).allSatisfy { term in
            labels.contains { $0.localizedStandardContains(String(term)) }
        }
    }

    @ViewBuilder
    private func serverGrid(_ title: String, rows: [OCMCPServer], columns: [GridItem], drive: OCGoogleDrive.Status? = nil) -> some View {
        if !rows.isEmpty || drive != nil {
            OCConnectionSection(title: title, columns: columns) {
                if let drive { driveTile(drive) }
                ForEach(rows) { server in
                    let preset = verifiedPreset(server)
                    OCConnectionTile(title: server.displayName(verifiedPreset: preset), detail: server.state.label,
                                     icon: "point.3.connected.trianglepath.dotted", logo: preset?.id,
                                     warning: [.failed, .needsAuth].contains(server.state)) {
                        serverActions(server)
                    }
                    .accessibilityIdentifier("opencode-mcp.server.\(server.name)")
                }
            }
        }
    }

    @ViewBuilder
    private func serverActions(_ server: OCMCPServer) -> some View {
        HStack(spacing: 4) {
            if server.state == .needsAuth {
                if let integrationID = server.integrationID {
                    Button("Sign in") {
                        perform {
                            try await inventory.checkSignIn(server)
                            let definition = saved.value?.definitions[server.name]
                            let preset = definition?.displayPreset
                            signIn = .init(id: integrationID, serviceName: server.displayName(verifiedPreset: preset),
                                           verifiedLogo: preset?.id, endpointHost: definition?.endpointHost)
                        }
                    }
                    .buttonStyle(OCConnectionActionStyle())
                    .accessibilityIdentifier("opencode-mcp.sign-in.\(server.name)")
                } else {
                    Text("Sign-in unavailable").font(.footnote).foregroundStyle(palette.muted)
                }
            } else if let action = server.action {
                Button(server.state == .failed ? "Reconnect" : action.label) {
                    perform {
                        try await inventory.change(server, action: action)
                        requestRefresh()
                    }
                }
                .buttonStyle(OCConnectionActionStyle())
                .accessibilityIdentifier("opencode-mcp.\(action.rawValue).\(server.name)")
            }
            Menu {
                Button("Details") {
                    details = .init(configured: saved.value?.definitions[server.name], live: server)
                }
                Button("Remove…", role: .destructive) {
                    let preset = saved.value?.definitions[server.name]?.displayPreset
                    if let removal = saved.value?.definitions[server.name]?.removal {
                        removing = OCConnectionRemoval(global: removal, preset: preset)
                    } else {
                        removing = OCConnectionRemoval(runtime: server, preset: preset)
                    }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 32, height: 44)
            }
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .accessibilityLabel("More actions for \(server.displayName(verifiedPreset: verifiedPreset(server)))")
            .accessibilityIdentifier("opencode-mcp.more.\(server.name)")
        }
        .disabled(mutation != nil)
    }

    @ViewBuilder
    private func presetGrid(_ title: String, rows: [OpenCodeMCPPreset], columns: [GridItem], drive: OCGoogleDrive.Status? = nil) -> some View {
        if !rows.isEmpty || drive != nil {
            OCConnectionSection(title: title, columns: columns) {
                if let drive { driveTile(drive) }
                ForEach(rows) { item in
                    Button {
                        openAdd(item)
                    } label: {
                        OCConnectionTile(title: item.title, detail: item.summary, icon: item.symbol,
                                         logo: item.requiresAddress ? nil : item.id) {
                            pill("Connect")
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canAdd)
                    .accessibilityIdentifier("plugins.preset.\(item.id)")
                }
            }
        }
    }

    private func pill(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
    }

    private func driveTile(_ status: OCGoogleDrive.Status) -> some View {
        Button { drivePage = status } label: {
            OCConnectionTile(title: "Google Drive", detail: OCGoogleDrive.summary, icon: "externaldrive", logo: "google-drive") {
                switch status.state {
                case .setup: pill("Connect")
                case .signIn: pill("Sign in")
                case .connected:
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.faint)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("connections.drive")
    }

    @ViewBuilder
    private func skillSection(columns: [GridItem]) -> some View {
        switch skills {
        case .loading:
            ProgressView("Checking project skills…").controlSize(.small)
        case .failed:
            Button("Retry checking skills", systemImage: "arrow.clockwise", action: requestRefresh)
                .buttonStyle(OCConnectionActionStyle())
        case .unavailable:
            Text("Skill inventory is unavailable in this version of OpenCode.").foregroundStyle(palette.muted)
        case .available(let current):
            let candidates = current.filter { matches($0.summary.name, $0.id, $0.summary.description) }
                .sorted { $0.summary.name.localizedStandardCompare($1.summary.name) == .orderedAscending }
            let rows = candidates.filter { skill in
                guard category == .skills else { return true }
                switch skillFilter {
                case .all: return true
                case .discoverable: return skill.discovery == .discoverable
                case .requested: return skill.discovery != .discoverable
                }
            }
            if category == .skills || !rows.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Skills").font(.headline).accessibilityAddTraits(.isHeader)
                        Text(rows.count.formatted()).foregroundStyle(palette.muted)
                        Spacer()
                        if category == .skills {
                            Menu {
                                Picker("Show skills", selection: $skillFilter) {
                                    ForEach(SkillFilter.allCases, id: \.self) { option in
                                        Text(option.rawValue).tag(option)
                                    }
                                }
                            } label: {
                                Label(skillFilter.rawValue, systemImage: "line.3.horizontal.decrease")
                                    .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                            }
                            .accessibilityIdentifier("skills.filter")
                        }
                    }
                    if category == .skills && !current.isEmpty {
                        let available = current.filter { $0.discovery == .discoverable }.count
                        let summary = current.count == available
                            ? "The agent can discover all \(available) skills."
                            : "\(available) used when they fit · \(current.count - available) only when asked for"
                        Text("\(summary)\nOpen one to read it or choose who can use it.")
                            .font(.subheadline).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    if rows.isEmpty {
                        Text(current.isEmpty ? "No skills in this project." : "No skills match these filters.")
                            .foregroundStyle(palette.muted)
                    } else {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 4) {
                            ForEach(rows) { skill in
                                Button { skillDetails = skill } label: {
                                    OCConnectionTile(title: skill.summary.name, detail: skill.summary.description,
                                                     icon: skill.discovery.symbol,
                                                     subtitle: skill.discovery.title) {
                                        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                                            .foregroundStyle(palette.faint)
                                    }
                                    .accessibilityIdentifier("native-connections.skill.\(skill.id)")
                                }
                                .buttonStyle(.plain)
                                .accessibilityHint("Review instructions and manage agent access")
                                .accessibilityIdentifier("native-connections.skill-details.\(skill.id)")
                            }
                        }
                    }
                }
            }
        }
    }

    private func requestRefresh() {
        issue = nil
        notice = nil
        pluginRefresh = UUID()
        refresh = UUID()
    }

    private static func matchesLocalModels(_ search: String) -> Bool {
        let words = "local model own computer no account Ollama LM Studio oMLX"
        return search.split(whereSeparator: \.isWhitespace).allSatisfy {
            words.localizedStandardContains(String($0))
        }
    }

    private func retryProviders() {
        if providers.beginRetry() { requestRefresh() }
    }

    private func reload() async {
        guard mutation == nil else { return }
        let ticket = UUID()
        readID = ticket
        defer { if readID == ticket { readID = nil } }
        let source = inventory
        let api = api
        let google = drive
        let previousDrive = driveStatus
        async let nextServers = OCInventoryResult.load { try await source.mcpServers() }
        async let nextSkills = OCInventoryResult.load { try await OCConnectionSkill.list(in: source) }
        async let nextSaved = OCInventoryResult.load { try await OCGlobalConfig(api: api).mcpConfiguration(directory: source.directory) }
        async let nextProviders = OCInventoryResult.load {
            try await OCIntegrationAuth(api: api, directory: source.directory).providers()
        }
        async let nextDrive = google.refreshedStatus(previous: previousDrive)
        let providerResult = await nextProviders
        guard !Task.isCancelled, readID == ticket else { return }
        providers = providerResult
        let (serverResult, skillResult, savedResult, driveResult) = await (nextServers, nextSkills, nextSaved, nextDrive)
        guard !Task.isCancelled, readID == ticket else { return }
        servers = serverResult
        skills = skillResult
        saved = savedResult
        driveStatus = driveResult
    }

    private func openAdd(_ preset: OpenCodeMCPPreset? = nil) {
        guard canAdd else { return }
        addDraft = .init(key: .init(api: api.scopeID, directory: directory, preset: preset?.id),
                         globallyEditable: saved.value?.canSaveGlobally == true, preset: preset)
    }

    private func add(_ remote: OCMCPRemote, text: OCConnectionText) {
        guard let addDraft, canAdd else { return }
        guard addDraft.globallyEditable == (saved.value?.canSaveGlobally == true) else {
            formIssue = "OpenCode’s available installation scope changed. Reopen this form before adding the connection."
            return
        }
        let revision = OCUnsent.revision(for: addDraft.key, matching: text)
        let finish: @MainActor () -> Void = {
            OCUnsent.clear(addDraft.key, ifRevision: revision)
            if self.addDraft?.id == addDraft.id { self.addDraft = nil }
        }
        let profile = OCBuildProfile.current
        let skillSource = addDraft.preset?.skillSource(connection: remote.name, profile: profile)
        perform(onAddSaved: finish) {
            var insertedSkill = false
            if addDraft.globallyEditable {
                try await inventory.ensureNew(remote)
                do {
                    insertedSkill = try await OCGlobalConfig(api: api).addServer(
                        name: remote.name, url: remote.url, headers: remote.headers,
                        allowsHTTP: addDraft.preset?.allowsHTTP == true,
                        skillSource: skillSource, directory: directory)
                } catch let pending as OCConfigurationPending {
                    insertedSkill = pending.insertedSkillSource ?? false
                }
            } else {
                let config = try await OCGlobalConfig(api: api).mcpConfiguration(directory: directory)
                guard !config.canSaveGlobally,
                      !config.definitions.keys.contains(where: { $0.caseInsensitiveCompare(remote.name) == .orderedSame }) else {
                    throw OCError("The available OpenCode configuration or connection name changed. Refresh before trying again.", status: 409)
                }
                try await inventory.addForRuntime(remote)
            }
            try Task.checkCancellation()
            if let preset = addDraft.preset, preset.requiresAddress {
                let check = await OCConnectionAddCheck.wait(for: remote, preset: preset) {
                    try await inventory.mcpServers()
                }
                try Task.checkCancellation()
                if let message = check.message {
                    do {
                        try await rollback(remote, editable: addDraft.globallyEditable,
                                           preset: addDraft.preset, profile: profile,
                                           skillInserted: insertedSkill)
                    } catch {
                        let reason = (error as? OCError)?.errorDescription ?? "The unfinished connection could not be removed."
                        throw OCError(message + " " + reason)
                    }
                    throw OCError(message)
                }
                if check.result == .needsSignIn {
                    finish()
                    requestRefresh()
                    openSignIn(for: remote, preset: preset)
                    return
                }
                if check.result == .pending {
                    finish()
                    requestRefresh()
                    return
                }
            }
            finish()
            requestRefresh()
            if remote.headers.isEmpty { openSignIn(for: remote, preset: addDraft.preset) }
        }
    }

    /// Takes back a new offline or refused connection so the form can be corrected and nothing is left behind.
    private func rollback(_ remote: OCMCPRemote, editable: Bool, preset: OpenCodeMCPPreset?,
                          profile: OCBuildProfile, skillInserted: Bool) async throws {
        if editable {
            if let definition = try? await OCGlobalConfig(api: api).mcpConfiguration(directory: directory).definitions[remote.name] {
                guard let removal = definition.removal else {
                    throw OCError("The unfinished connection is still in OpenCode’s settings. Remove it in Connections before trying again.")
                }
                do {
                    try await OCGlobalConfig(api: api).removeServer(removal, directory: directory)
                } catch is OCConfigurationPending {
                } catch {
                    throw OCError("The unfinished connection could not be removed from OpenCode’s settings. Remove it in Connections before trying again.")
                }
            }
            if let rows = try? await inventory.mcpServers(),
               let server = rows.first(where: { $0.name == remote.name }) {
                do {
                    try await inventory.change(server, action: .remove)
                    try await inventory.confirmRemoved(remote.name)
                } catch {
                    throw OCError("The unfinished connection could not be removed from OpenCode. Remove it in Connections before trying again.")
                }
            }
            if skillInserted, let preset, preset.skillPath != nil {
                do {
                    try await inventory.removeOwnedSkillSourcesIfUnused(for: preset, profile: profile,
                                                                       excluding: remote.name, directory: directory)
                } catch {
                    throw OCError("The connection was removed, but its skill source could not be removed.")
                }
            }
        } else if let rows = try? await inventory.mcpServers(),
                  let server = rows.first(where: { $0.name == remote.name }) {
            do {
                try await inventory.change(server, action: .remove)
                try await inventory.confirmRemoved(remote.name)
            } catch {
                throw OCError("The unfinished connection could not be removed from OpenCode. Remove it in Connections before trying again.")
            }
        }
    }

    /// A service that needs an account asks for it straight away, instead of waiting to be found in the list.
    private func openSignIn(for remote: OCMCPRemote, preset: OpenCodeMCPPreset? = nil) {
        signInLookup?.cancel()
        let source = inventory
        signInLookup = Task {
            let found = await OCConnectionSignIn.lookup(for: remote) { try await source.mcpServers() }
            guard !Task.isCancelled else { return }
            signInLookup = nil
            // The user may have opened another connection while the lookup ran.
            guard !covered, mutation == nil, signIn == nil, removing == nil, catalogs?.reloading != true else { return }
            let request = found.map { request in
                guard let preset else { return request }
                return OCConnectionSignIn(id: request.id, serviceName: preset.title,
                                          verifiedLogo: preset.id, endpointHost: request.endpointHost)
            }
            if let request { signIn = request }
            if readID == nil { refresh = UUID() }
        }
    }

    private func remove(_ selection: OCConnectionRemoval) {
        notice = nil
        perform {
            let kept = try await inventory.remove(selection)
            requestRefresh()
            notice = kept
        }
    }

    private func perform(onAddSaved: (@MainActor () -> Void)? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard mutation == nil, catalogs?.reloading != true else { return }
        issue = nil
        formIssue = nil
        mutation = Task {
            defer { if !Task.isCancelled { mutation = nil } }
            do {
                try await action()
            } catch {
                guard !Task.isCancelled else { return }
                if error is OCConfigurationPending {
                    // The file was already saved before confirmation timed out, so clear the unsent draft.
                    onAddSaved?()
                    requestRefresh()
                    return
                }
                let message = (error as? OCError)?.errorDescription ?? "OpenCode couldn’t confirm the change."
                if onAddSaved != nil { formIssue = message } else { issue = message; refresh = UUID() }
            }
        }
    }
}

struct OCConnectionSignIn: Identifiable, Equatable, Sendable {
    let id: String
    let serviceName: String
    let verifiedLogo: String?
    let endpointHost: String?

    init(id: String, serviceName: String, verifiedLogo: String?, endpointHost: String? = nil) {
        self.id = id
        self.serviceName = serviceName
        self.verifiedLogo = verifiedLogo
        self.endpointHost = endpointHost
    }

    /// The saved inventory may not have caught up with the new connection.
    init?(server: OCMCPServer, remote: OCMCPRemote) {
        guard server.state == .needsAuth, let integration = server.integrationID else { return nil }
        let preset = OpenCodeMCPPreset.verified(address: remote.url)
        self.init(id: integration, serviceName: server.displayName(verifiedPreset: preset),
                  verifiedLogo: preset?.id, endpointHost: remote.endpointHost)
    }

    static func lookup(for remote: OCMCPRemote, within limit: Duration = .seconds(6),
                       read: @escaping @Sendable () async throws -> [OCMCPServer]) async -> Self? {
        await withTaskGroup(of: Self?.self) { group in
            group.addTask {
                for _ in 0..<6 {
                    guard !Task.isCancelled else { return nil }
                    let server = try? await read().first(where: { $0.name == remote.name })
                    if let server, server.state != .pending, server.state != .unknown {
                        return Self(server: server, remote: remote)
                    }
                    do { try await Task.sleep(for: .milliseconds(700)) } catch { return nil }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}

struct OCConnectionRemoval: Identifiable, Sendable {
    enum Target: Equatable, Sendable {
        case global(OCGlobalMCPEntry)
        case runtime(OCMCPServer)
    }

    let target: Target
    let preset: OpenCodeMCPPreset?
    let profile: OCBuildProfile

    init(global entry: OCGlobalMCPEntry, preset: OpenCodeMCPPreset?, profile: OCBuildProfile = .current) {
        target = .global(entry)
        self.preset = preset
        self.profile = profile
    }

    init(runtime server: OCMCPServer, preset: OpenCodeMCPPreset?, profile: OCBuildProfile = .current) {
        target = .runtime(server)
        self.preset = preset
        self.profile = profile
    }

    var id: String { name }

    var message: String {
        switch target {
        case .global: "This removes the connection from OpenCode’s saved settings."
        case .runtime: "This removes the connection for now. It can come back when OpenCode restarts."
        }
    }

    var name: String {
        switch target {
        case .global(let entry): entry.name
        case .runtime(let server): server.name
        }
    }
}

extension OCConnectionInventory {
    static let keptSignInNote = "The saved sign-in was kept. Remove it in OpenCode’s Connections page if you no longer need it."

    func checkSignIn(_ server: OCMCPServer) async throws {
        let latest = try await mcpServers()
        guard latest.contains(server) else { throw OCError("The connection changed. Refresh and try again.") }
        try Task.checkCancellation()
    }

    @discardableResult
    func remove(_ selection: OCConnectionRemoval) async throws -> String? {
        let profile = selection.profile
        let live = try? await mcpServers().first(where: { $0.name == selection.name })
        let integrationID: String?
        switch selection.target {
        case .runtime(let server):
            integrationID = live?.integrationID ?? server.integrationID
        case .global:
            integrationID = live?.integrationID
        }
        // A renamed connection is still ours when its marked skill source names it.
        let preset = await ownedPreset(for: selection.name, profile: profile) ?? selection.preset
        let ownServer = preset?.requiresAddress == true
        // Read this server's own credential IDs before its configuration disappears. nil means the read failed.
        let credentialRead: [String]?
        if ownServer, let integrationID {
            credentialRead = await storedCredentialIDs(for: integrationID)
        } else {
            credentialRead = []
        }
        let credentials = credentialRead ?? []
        let keptNote: String? = ownServer && (integrationID == nil || credentialRead == nil || !credentials.isEmpty)
            ? Self.keptSignInNote : nil

        switch selection.target {
        case .runtime(let server):
            // Removed for now: its configuration, skill source and sign-in stay.
            try await change(server, action: .remove)
            try await confirmRemoved(server.name)
            return keptNote

        case .global(let entry):
            var configurationConfirmed = false
            do {
                try await OCGlobalConfig(api: api).removeServer(entry, directory: directory)
                configurationConfirmed = true
            } catch is OCConfigurationPending {
                if let rows = try? await mcpServers() {
                    if let server = rows.first(where: { $0.name == selection.name }) {
                        do {
                            try await change(server, action: .remove)
                            try await confirmRemoved(server.name)
                            configurationConfirmed = true
                        } catch {
                            configurationConfirmed = false
                        }
                    } else {
                        configurationConfirmed = true
                    }
                }
            } catch {
                throw error
            }
            if let preset, preset.skillPath != nil {
                do {
                    try await removeOwnedSkillSourcesIfUnused(for: preset, profile: profile,
                                                             excluding: selection.name, directory: directory)
                } catch {
                    let note = keptNote.map { " " + $0 } ?? ""
                    throw OCError("The connection was removed, but its skill source could not be removed." + note)
                }
            }
            guard ownServer, configurationConfirmed, let integrationID else { return keptNote }
            guard let credentialRead, !credentialRead.isEmpty else { return credentialRead == nil ? keptNote : nil }
            guard let otherUses = await otherServerUses(integrationID), !otherUses else { return keptNote }
            var failed = false
            for id in credentialRead {
                do {
                    _ = try await api.send("DELETE", "/api/credential/" + OCAPI.segment(id))
                } catch {
                    failed = true
                }
            }
            if failed {
                throw OCError("The connection was removed, but its saved sign-in could not be removed. Remove it in OpenCode’s Connections page if you no longer need it.")
            }
            return nil
        }
    }

    /// Removes marked skill sources of a preset only when no connection of that preset can be seen.
    func removeOwnedSkillSourcesIfUnused(for preset: OpenCodeMCPPreset, profile: OCBuildProfile,
                                         excluding connection: String, directory: String) async throws {
        switch await visibleConnection(of: preset, profile: profile, excluding: connection) {
        case false:
            try await OCGlobalConfig(api: api).removeOwnedSkillSources(for: preset, profile: profile)
        case true, nil:
            return
        }
    }

    private func ownedPreset(for connection: String, profile: OCBuildProfile) async -> OpenCodeMCPPreset? {
        guard let file = try? await OCGlobalConfig(api: api).file(),
              let document = try? file.document else { return nil }
        let skills = document.value["skills"].array
        for preset in OpenCodeMCPPreset.catalog(profile: profile) where preset.skillPath != nil {
            for entry in skills {
                guard let raw = entry.string, let url = URL(string: raw),
                      preset.skillConnection(in: url, profile: profile) == connection else { continue }
                return preset
            }
        }
        return nil
    }

    private func storedCredentialIDs(for integrationID: String) async -> [String]? {
        guard let response = try? await api.get("/api/credential"),
              case let .array(rows) = response["data"] else { return nil }
        return rows.compactMap { row in
            guard row["integrationID"].string == integrationID,
                  let id = row["id"].string, id.hasPrefix("cred_"),
                  let type = row["value"]["type"].string else { return nil }
            switch type {
            case "oauth":
                // Only an MCP server's own OAuth credential, never one shared through a named identity.
                guard row["value"]["methodID"].string == integrationID else { return nil }
                return id
            case "key":
                return id
            default:
                return nil
            }
        }
    }

    private func projectDirectories() async -> [String]? {
        guard let response = try? await api.get("/api/project") else { return nil }
        let projects: [OCValue]
        switch response {
        case .array(let rows): projects = rows
        case .object(let object):
            guard let data = object["data"], case .array(let rows) = data else { return nil }
            projects = rows
        default: return nil
        }
        var directories = [directory]
        for project in projects {
            guard let path = project["canonical"].string, path.hasPrefix("/"), !directories.contains(path) else { continue }
            directories.append(path)
        }
        return directories
    }

    /// True when a read server still registers this integration; nil when some project could not be read.
    private func otherServerUses(_ integrationID: String) async -> Bool? {
        guard let directories = await projectDirectories() else { return nil }
        for path in directories {
            guard let rows = try? await mcpServers(directory: path) else { return nil }
            if rows.contains(where: { $0.integrationID == integrationID }) { return true }
        }
        return false
    }

    /// True when another connection of the preset is seen; nil when some configuration could not be read.
    private func visibleConnection(of preset: OpenCodeMCPPreset, profile: OCBuildProfile,
                                   excluding connection: String) async -> Bool? {
        guard let directories = await projectDirectories() else { return nil }
        guard let file = try? await OCGlobalConfig(api: api).file(),
              let document = try? file.document else { return nil }
        for entry in document.value["skills"].array {
            guard let raw = entry.string, let url = URL(string: raw),
                  let name = preset.skillConnection(in: url, profile: profile), name != connection else { continue }
            return true
        }
        for path in directories {
            guard let configuration = try? await OCGlobalConfig(api: api).mcpConfiguration(directory: path) else {
                return nil
            }
            if configuration.definitions.values.contains(where: {
                $0.displayPreset?.id.caseInsensitiveCompare(preset.id) == .orderedSame
            }) {
                return true
            }
        }
        return false
    }

    func confirmRemoved(_ name: String) async throws {
        for delay in [50, 100, 200, 400, 700, 1_000] {
            try await Task.sleep(for: .milliseconds(delay))
            if let rows = try? await mcpServers(), !rows.contains(where: { $0.name == name }) { return }
        }
        throw OCError("OpenCode didn’t confirm that the connection was removed. Its saved sign-in was kept.")
    }
}

enum OCConnectionAddResult: Equatable, Sendable {
    case connected, needsSignIn, keyRefused, pending
    case unreachable(String), untrustedCertificate(String), notMCP(String)
}

/// What OpenCode reports after a connection with the user’s own server address is added.
enum OCConnectionAddCheck {
    static func result(remote: OCMCPRemote, server: OCMCPServer?) -> OCConnectionAddResult {
        guard let server else { return .pending }
        let host = remote.endpointHost ?? remote.url
        switch server.state {
        case .connected: return .connected
        case .pending, .unknown, .disabled: return .pending
        case .needsAuth: return remote.headers.isEmpty ? .needsSignIn : .keyRefused
        case .failed:
            let reason = (server.error ?? "").lowercased()
            if ["certificate", "self-signed", "self signed", "tls", "ssl"].contains(where: { reason.contains($0) }) {
                return .untrustedCertificate(host)
            }
            if reason.isEmpty || ["econnrefused", "enotfound", "econnreset", "etimedout", "unable to connect",
                                  "connection refused", "getaddrinfo", "network", "fetch failed", "timed out",
                                  "ehostunreach", "enetunreach"].contains(where: { reason.contains($0) }) {
                return .unreachable(host)
            }
            return .notMCP(host)
        }
    }

    static func message(_ result: OCConnectionAddResult, preset: OpenCodeMCPPreset, remote: OCMCPRemote) -> String? {
        let title = preset.title
        switch result {
        case .connected, .needsSignIn, .pending:
            return nil
        case .keyRefused:
            return "\(title) didn’t accept this API key. Check that it was copied whole and is still active."
        case .unreachable(let host):
            return "OpenCode couldn’t reach \(title) at \(host). Check the address and that the server is running on the computer running OpenCode."
        case .untrustedCertificate(let host):
            return "OpenCode didn’t trust the certificate at \(host). Install your \(title) server’s certificate authority on the computer running OpenCode, then try again."
        case .notMCP(let host):
            return "OpenCode reached \(host), but \(title) didn’t answer as an MCP server there. Check the address, such as \(preset.addressPlaceholder ?? remote.url)."
        }
    }

    static func wait(for remote: OCMCPRemote, preset: OpenCodeMCPPreset, within limit: Duration = .seconds(8),
                     read: @escaping @Sendable () async throws -> [OCMCPServer]) async -> (result: OCConnectionAddResult, message: String?) {
        await withTaskGroup(of: (OCConnectionAddResult, String?).self) { group in
            group.addTask {
                for _ in 0..<12 {
                    guard !Task.isCancelled else { return (.pending, nil) }
                    if let server = try? await read().first(where: { $0.name == remote.name }) {
                        let result = Self.result(remote: remote, server: server)
                        if result != .pending { return (result, Self.message(result, preset: preset, remote: remote)) }
                    }
                    do { try await Task.sleep(for: .milliseconds(650)) } catch { return (.pending, nil) }
                }
                return (.pending, nil)
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return (.pending, nil)
            }
            defer { group.cancelAll() }
            return await group.next() ?? (.pending, nil)
        }
    }
}

/// What was typed into the add page. The pane around it can close or move without asking.
private struct OCConnectionText: Equatable {
    var name: String
    var address: String
    var key = ""

    struct Key: Hashable {
        let api: UUID
        let directory: String
        let preset: String?
    }
}

private struct OCConnectionDraft: Identifiable {
    let id = UUID()
    let key: OCConnectionText.Key
    let globallyEditable: Bool
    let preset: OpenCodeMCPPreset?
}

private struct OCConnectionAddPage: View {
    let draft: OCConnectionDraft
    let busy: Bool
    let issue: String?
    let add: (OCMCPRemote, OCConnectionText) -> Void

    @Environment(\.duetPalette) private var palette
    @State private var name: String
    @State private var address: String
    @State private var apiKey: String
    @State private var showsAddress = false

    private var text: OCConnectionText { .init(name: name, address: address, key: apiKey) }
    private var initialAddress: String { draft.preset?.requiresAddress == true ? "" : draft.preset?.address ?? "" }
    private var changed: Bool { name != (draft.preset?.id ?? "") || address != initialAddress || !apiKey.isEmpty }
    private var keyInput: String? { draft.preset?.apiKeyHeader == nil ? nil : apiKey }
    private var trimmedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var signInNeedsHTTPS: Bool {
        draft.preset?.allowsHTTP == true && trimmedAddress.lowercased().hasPrefix("http://")
            && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var keyIsInvalid: Bool {
        guard let key = keyInput else { return false }
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && (value.utf8.count > 4096
            || value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains))
    }
    private var remote: OCMCPRemote? {
        guard !signInNeedsHTTPS else { return nil }
        return .init(name: name, address: address, preset: draft.preset, key: keyInput)
    }
    private var addressHost: String? {
        guard let components = URLComponents(string: trimmedAddress), let scheme = components.scheme?.lowercased(),
              ["https", "http"].contains(scheme) else { return nil }
        return components.host
    }
    private var showsLocalAddressHint: Bool {
        guard draft.preset?.localAddressHint != nil else { return false }
        return OCMCPRemote.isLocalHost(addressHost)
    }
    private var preset: OpenCodeMCPPreset? {
        .verified(address: remote?.url)
    }
    /// An own-server preset keeps its guide while the user enters a different address.
    private var guidePreset: OpenCodeMCPPreset? {
        if let original = draft.preset, original.requiresAddress { return original }
        return preset
    }

    init(draft: OCConnectionDraft, busy: Bool, issue: String?, add: @escaping (OCMCPRemote, OCConnectionText) -> Void) {
        self.draft = draft
        self.busy = busy
        self.issue = issue
        self.add = add
        let kept: OCConnectionText? = OCUnsent.value(draft.key)
        let initial = draft.preset?.requiresAddress == true ? "" : draft.preset?.address ?? ""
        _name = State(initialValue: kept?.name ?? draft.preset?.id ?? "")
        _address = State(initialValue: kept?.address ?? initial)
        _apiKey = State(initialValue: kept?.key ?? "")
    }

    var body: some View {
        let heading = OCConnections.addHeading(for: remote, original: draft.preset)
        Form {
            if let preset = guidePreset {
                OCMCPGuideSection(preset: preset, showsTitle: true,
                                  documentationIdentifier: "opencode-mcp.preset-docs")
            }
            if let original = draft.preset {
                if original.requiresAddress {
                    Section {
                        addressField
                        nameField
                    } header: {
                        Text("Your \(original.title) server")
                    } footer: {
                        if address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("Enter the address of your own \(original.title) server, starting with \(original.allowsHTTP ? "http:// or https://" : "https://").")
                        } else if OCMCPRemote.usesExampleAddress(address, preset: original) {
                            Text("That’s the example address. Enter the address of your own \(original.title) server.")
                        } else if !OCMCPRemote.validName(name) {
                            Text("Enter a name that starts with a letter or number. Use up to 64 letters, numbers, hyphens or underscores.")
                        } else if keyIsInvalid {
                            Text("Enter the API key on one line, without control characters.")
                        } else if original.allowsHTTP, trimmedAddress.lowercased().hasPrefix("http://"),
                                  let host = addressHost, !OCMCPRemote.allowsPlainHTTP(host) {
                            Text("Use https:// for a server outside this computer, a private network address or Tailscale. http:// is allowed only there.")
                        } else if signInNeedsHTTPS {
                            Text("Sign-in needs an https:// address. Enter an API key to connect over http://.")
                        } else if let host = remote?.endpointHost {
                            Text("OpenCode will connect to \(host). Check that this is your \(original.title) server before continuing.")
                        } else {
                            Text("Enter a valid \(original.allowsHTTP ? "http:// or https://" : "https://") address, such as \(original.addressPlaceholder ?? "https://example.com/mcp").")
                        }
                        if showsLocalAddressHint, let hint = original.localAddressHint {
                            Text(verbatim: hint)
                        }
                    }
                } else {
                    Section {
                        DisclosureGroup("Name and address", isExpanded: $showsAddress) { fields }
                    } footer: {
                        if !showsAddress, let address = heading.changedAddress {
                            Text(verbatim: address).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if original.apiKeyHeader != nil {
                    Section {
                        SecureField("API key (optional)", text: $apiKey)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .accessibilityIdentifier("opencode-mcp.key")
                    } header: {
                        Text("Sign in or use an API key")
                    } footer: {
                        Text("Leave this empty to sign in in your browser. Or paste an API key for your \(original.title) server to connect now. OpenCode saves the key on its host.")
                    }
                }
                if original.editableAddress, guidePreset == nil, let documentation = original.documentation {
                    Section {
                        Link(destination: documentation) {
                            Label("Documentation", systemImage: "arrow.up.right.square")
                        }
                        .accessibilityIdentifier("opencode-mcp.preset-docs")
                    }
                }
            } else {
                Section { fields } footer: {
                    Text("The name can have letters, numbers, hyphens and underscores.")
                }
            }
            if !draft.globallyEditable {
                Section {
                    Label("This connection lasts until OpenCode restarts, because its settings can’t be changed from here.",
                          systemImage: "clock").foregroundStyle(palette.muted)
                }
            }
            if let issue {
                Section { Text(issue).foregroundStyle(palette.warn) }
            }
        }
        .ocForm()
        .navigationTitle(heading.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onChange(of: issue) { _, value in if value != nil { showsAddress = true } }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(busy ? "Connecting…" : draft.preset == nil ? "Add" : "Connect") {
                    if let remote { add(remote, text) }
                }
                .disabled(busy || remote == nil)
                .accessibilityIdentifier("opencode-mcp.save")
            }
        }
        .onChange(of: text) { _, text in
            OCUnsent.keep(changed ? text : nil, for: draft.key)
        }
        .ocEditingPage(changed: changed, busy: busy) { OCUnsent.keep(nil as OCConnectionText?, for: draft.key) }
    }

    @ViewBuilder private var fields: some View {
        nameField
        addressField
    }

    private var nameField: some View {
        TextField("Name", text: $name)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .accessibilityIdentifier("opencode-mcp.name")
    }

    private var addressLabel: String {
        if draft.preset?.requiresAddress == true { return "Address" }
        return draft.preset?.allowsHTTP == true ? "Address, starting with http:// or https://" : "Address, starting with https://"
    }

    private var addressField: some View {
        TextField(addressLabel, text: $address, prompt: addressPrompt)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            #endif
            .accessibilityIdentifier("opencode-mcp.url")
    }

    private var addressPrompt: Text? {
        guard draft.preset?.requiresAddress == true else { return nil }
        return Text(verbatim: draft.preset?.addressPlaceholder ?? "https://example.com/mcp")
    }
}

private struct OCConnectionSection<Content: View>: View {
    let title: String
    let columns: [GridItem]
    @ViewBuilder let content: () -> Content
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline).foregroundStyle(palette.ink)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 4, content: content)
        }
    }
}

private struct OCConnectionTile<Action: View>: View {
    let title: String
    let detail: String
    let icon: String
    var logo: String? = nil
    var warning = false
    var subtitle: String?
    @ViewBuilder let action: () -> Action

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            HStack(spacing: 11) {
                Group {
                    if let logo {
                        ConnectionLogo(service: logo, title: title)
                    } else {
                        Image(systemName: icon).frame(width: 38, height: 38)
                            .foregroundStyle(warning ? palette.warn : palette.muted)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).font(.body.weight(.medium)).foregroundStyle(palette.ink)
                    if let subtitle {
                        Text(verbatim: subtitle).font(.caption.weight(.medium)).foregroundStyle(palette.accentInk)
                    }
                    if !detail.isEmpty {
                        Text(verbatim: detail).font(.footnote).foregroundStyle(palette.muted)
                            .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            action().accessibilityHint(title)
        }
        .multilineTextAlignment(.leading)
        .frame(minHeight: 55, alignment: .leading)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.border).frame(height: 1).padding(.leading, 50)
        }
        .accessibilityElement(children: .contain)
    }
}

struct OCConnectionActionStyle: ButtonStyle {
    private let fixedWidth: Bool

    @Environment(\.duetPalette) private var palette
    @Environment(\.isEnabled) private var enabled

    init(fixedWidth: Bool = true) {
        self.fixedWidth = fixedWidth
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.medium))
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(configuration.isPressed ? palette.hover : palette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .fixedSize(horizontal: fixedWidth, vertical: false)
            .opacity(enabled ? 1 : 0.55)
    }
}

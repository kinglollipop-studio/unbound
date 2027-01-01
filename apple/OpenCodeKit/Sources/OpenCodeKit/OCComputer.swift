import SwiftUI

struct OCComputer: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    var onOpenChannel: (() -> Void)?

    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    #endif
    @State private var managingServers = false
    @State private var managingConnections = false
    @State private var refresh = UUID()
    @State private var info: OCInventoryResult<String> = .loading
    @State private var machines: OCInventoryResult<[OCComputerMachine]> = .loading
    @State private var tools: OCInventoryResult<[OCMCPServer]> = .loading
    @State private var toolsDirectory: String?
    @State private var confirmedSSH: (read: OCCatalogRead<ScopedRead>, destinations: [String: OCPty.SSHDestination])?
    @State private var activity: OCInventoryResult<[OCComputerJob]> = .loading
    @State private var activitySession: String?
    @State private var shells: Int?
    @State private var stopping: OCComputerJob.ID?
    @State private var stopIssue: String?

    private var api: OCAPI { workspace.api }
    private var inventory: OCComputerInventory { .init(api: api) }
    private var directory: String? { workspace.thread?.session.directory ?? workspace.selected?.directory ?? workspace.home }
    private var label: String { app.server.name.isEmpty ? (api.baseURL.host ?? "OpenCode") : app.server.name }
    private var connected: Bool { workspace.isOnline && info.value != nil }
    private var projectTools: OCInventoryResult<[OCMCPServer]> { toolsDirectory == directory ? tools : .loading }
    private var sshDestinations: [String: OCPty.SSHDestination] {
        guard let confirmedSSH, confirmedSSH.read == toolRead else { return [:] }
        return confirmedSSH.destinations
    }
    private var conversationJobs: OCInventoryResult<[OCComputerJob]> {
        activitySession == workspace.activeID ? activity : .loading
    }

    private struct Read: Equatable {
        let scope: UUID
        let refresh: UUID
        let active: Bool
        let online: Bool
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if geometry.size.width >= 850 && !typeSize.isAccessibilitySize && workspace.isOnline {
                        HStack(alignment: .top, spacing: 24) {
                            computers.frame(maxWidth: .infinity)
                            resources.frame(maxWidth: .infinity)
                        }
                    } else {
                        computers
                        if workspace.isOnline { resources }
                    }
                }
                .frame(maxWidth: geometry.size.width >= 850 ? 1040 : 680)
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
            }
        }
        .refreshable {
            refresh = UUID()
            await workspace.synchronize()
        }
        .background(palette.background)
        #if os(macOS)
        .modifier(OCMacPage(title: "Computer") {
            if let onOpenChannel {
                Button("Show sidebar", systemImage: "line.3.horizontal", action: onOpenChannel)
                    .accessibilityIdentifier("computer.sidebar")
            }
        } actions: {
            OCWorkspaceActions(app: app, workspace: workspace)
        })
        .accessibilityIdentifier("computer.screen")
        #else
        .navigationTitle("Computer")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("computer.screen")
        .toolbar {
            if let onOpenChannel {
                ToolbarItem(placement: .navigation) {
                    Button("Show sidebar", systemImage: "line.3.horizontal", action: onOpenChannel)
                        .accessibilityIdentifier("computer.sidebar")
                }
            }
            if widthClass == .regular && heightClass != .compact {
                // These controls draw their own capsule, so keep them out of the toolbar's.
                ToolbarItem(placement: .primaryAction) { OCWorkspaceActions(app: app, workspace: workspace) }
                    .sharedBackgroundVisibility(.hidden)
            }
        }
        #endif
        .sheet(isPresented: $managingServers) {
            OCServerView(selection: app.server)
                #if os(macOS)
                .frame(minWidth: 520, minHeight: 560)
                #endif
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $managingConnections, onDismiss: { refresh = UUID() }) {
            if let directory { OCConnections(api: api, directory: directory) }
        }
        #else
        .sheet(isPresented: $managingConnections, onDismiss: { refresh = UUID() }) {
            if let directory {
                OCConnections(api: api, directory: directory).frame(minWidth: 760, minHeight: 580)
            }
        }
        #endif
        .task(id: read) { [request = read] in await readServer(request) }
        .task(id: toolRead) { [request = toolRead] in await readTools(request) }
        .task(id: activityRead) { [request = activityRead] in await readActivity(request) }
        .task(id: ScopedRead(read: read, value: directory)) {
            shells = nil
            guard read.active, read.online, let directory else { return }
            while !Task.isCancelled {
                if let open = try? await OCPty(api: api, directory: directory).running(), !Task.isCancelled {
                    shells = open.count
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    private var computers: some View {
        VStack(alignment: .leading, spacing: 16) {
            serverSection
            #if os(macOS)
            if workspace.chromeBridge.isAvailable { OCChromeBridgeSection(workspace: workspace) }
            #endif
            if workspace.isOnline {
                workspaceSection
            } else {
                note("Not connected. This page fills in when OpenCode is back.", symbol: "wifi.slash")
            }
        }
    }

    @ViewBuilder private var resources: some View {
        if !runningJobs.isEmpty || jobsFailed || !linked.isEmpty || !sshServers.isEmpty || machinesFailed {
            VStack(alignment: .leading, spacing: 22) {
                if !runningJobs.isEmpty || jobsFailed { activitySection }
                if !linked.isEmpty || !sshServers.isEmpty || machinesFailed { machinesSection }
            }
        } else {
            Text("Running commands and other computers show up here when you have some.")
                .font(.footnote).foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("computer.quiet")
        }
    }

    private var runningJobs: [OCComputerJob] { (conversationJobs.value ?? []).filter { $0.state == .running } }
    private var jobsFailed: Bool { if case .failed = conversationJobs { true } else { false } }
    private var linked: [OCComputerMachine] { machines.value ?? [] }
    private var machinesFailed: Bool { if case .failed = machines { true } else { false } }

    private var read: Read {
        .init(scope: api.scopeID, refresh: refresh, active: scenePhase == .active, online: workspace.isOnline)
    }

    private var toolRead: OCCatalogRead<ScopedRead> {
        .init(scope: .init(read: read, value: directory),
              revision: directory.map { workspace.catalogs.revision(.connections, in: $0) })
    }

    private var activityRead: ScopedRead { .init(read: read, value: workspace.activeID) }

    private struct ScopedRead: Equatable {
        let read: Read
        let value: String?
    }

    private var serverSection: some View {
        VStack(spacing: 0) {
            Button { managingServers = true } label: {
                row(label, detail: serverDetail, symbol: app.server.local ? "desktopcomputer" : "server.rack", opens: true,
                    dot: connected ? palette.ok : workspace.isOnline && info.isLoading ? palette.faint : palette.warn)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Pair or switch server")
            .accessibilityIdentifier("computer.manageServers")
            separator
            Button { workspace.watch.screenPickerRequests += 1 } label: {
                row("Open screens", detail: nil, symbol: "rectangle.on.rectangle", opens: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open screens")
            .accessibilityIdentifier("watch.screens")
            OCServerChromeRow(workspace: workspace, directory: directory)
        }
        .duetCard(cornerRadius: 18)
    }

    private var serverDetail: String {
        guard workspace.isOnline else { return "Not connected" }
        return switch info {
        case .loading: "Checking connection…"
        case .available: "Connected"
        case .failed, .unavailable: "Couldn’t reach OpenCode"
        }
    }

    @ViewBuilder private var workspaceSection: some View {
        if let directory {
            VStack(spacing: 0) {
                NavigationLink {
                    OCTerminal(workspace: workspace, directory: directory, hostName: label)
                        .navigationTitle("Terminal")
                        .modifier(OCInnerPage(app: app))
                } label: { row("Terminal", detail: shellSummary, symbol: "terminal", opens: true) }
                .buttonStyle(.plain)
                .disabled(!connected)
                .accessibilityIdentifier("computer.terminal")
                separator
                NavigationLink {
                    OCModelSettings(api: api, directory: directory).modifier(OCInnerPage(app: app))
                } label: { row("Models and agents", detail: nil, symbol: "cpu", opens: true) }
                .buttonStyle(.plain)
                .disabled(!connected)
                .accessibilityIdentifier("computer.models")
                separator
                Button { managingConnections = true } label: {
                    row("Tools", detail: toolSummary, symbol: "powerplug", opens: true)
                }
                .buttonStyle(.plain)
                .disabled(!connected)
                .accessibilityIdentifier("computer.connections")
            }
            .duetCard(cornerRadius: 18)
        } else {
            note("Open a channel to use its terminal and tools.", symbol: "folder")
        }
    }

    private var shellSummary: String? {
        guard let shells, shells > 0 else { return nil }
        return shells == 1 ? "1 shell open" : "\(shells) shells open"
    }

    private var toolSummary: String {
        switch projectTools {
        case .loading: return "Checking…"
        case .unavailable, .failed: return "Couldn’t check the connected tools."
        case .available(let servers):
            let on = servers.filter { $0.state == .connected }.count
            let signIn = servers.filter { $0.state == .needsAuth }.count
            let failed = servers.filter { $0.state == .failed }.count
            var parts: [String] = []
            if on > 0 { parts.append("\(on) connected") }
            if signIn > 0 { parts.append(signIn == 1 ? "1 needs you to sign in" : "\(signIn) need you to sign in") }
            if failed > 0 { parts.append("\(failed) couldn’t connect") }
            return parts.isEmpty ? "Connect mail, calendar and other apps" : parts.joined(separator: ", ")
        }
    }

    private var sshServers: [OCMCPServer] {
        (projectTools.value ?? []).filter { sshDestinations[$0.name] != nil && $0.state != .disabled }
    }

    private var machinesSection: some View {
        section("Other computers") {
            VStack(spacing: 0) {
                if machinesFailed {
                    row("Couldn’t check linked computers", detail: nil, symbol: "exclamationmark.circle")
                }
                ForEach(linked) { machine in
                    if machine.id != linked.first?.id { separator }
                    row(machine.id, detail: machine.state == .online ? "Ready" : machine.state.label, symbol: "laptopcomputer",
                        dot: machine.state == .online ? palette.ok : palette.faint)
                        .accessibilityIdentifier("computer.machine.\(machine.id)")
                }
                if let directory {
                    ForEach(sshServers) { server in
                        if let destination = sshDestinations[server.name] {
                            if server.id != sshServers.first?.id || !linked.isEmpty || machinesFailed { separator }
                            NavigationLink {
                                OCTerminal(workspace: workspace, directory: directory, hostName: label,
                                           sshDestination: destination)
                                    .navigationTitle("SSH")
                                    .modifier(OCInnerPage(app: app))
                            } label: {
                                let title = server.title ?? server.name.replacingOccurrences(of: "-", with: " ").capitalized
                                row(title, detail: "Open a terminal on \(destination.name)", symbol: "laptopcomputer",
                                    opens: true, dot: server.state == .connected ? palette.ok : palette.faint)
                            }
                            .buttonStyle(.plain)
                            .disabled(!connected)
                            .accessibilityIdentifier("computer.ssh." + server.id)
                        }
                    }
                }
            }
            .duetCard(cornerRadius: 18)
        }
    }

    private var activitySection: some View {
        section("Running commands") {
            VStack(spacing: 0) {
                if jobsFailed { row("Couldn’t check running commands", detail: nil, symbol: "exclamationmark.circle") }
                ForEach(runningJobs) { job in
                    if job.id != runningJobs.first?.id { separator }
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                    layout {
                        TimelineView(.periodic(from: .now, by: 60)) { _ in
                            row(job.title, detail: "Started " + job.startedAt.formatted(.relative(presentation: .named)),
                                symbol: "clock")
                        }
                        .accessibilityIdentifier("computer.job.\(job.id)")
                        Button("Stop") { stopping = job.id }
                        .buttonStyle(.plain).font(.subheadline.weight(.medium)).foregroundStyle(palette.ink)
                        .padding(.horizontal, 16).frame(minHeight: 48).contentShape(Rectangle())
                        .disabled(!connected)
                        .accessibilityLabel(Text("Stop \(job.title)"))
                        .accessibilityIdentifier("computer.job.stop.\(job.id)")
                        .confirmationDialog("Stop this command?", isPresented: asksToStop(job), titleVisibility: .visible) {
                            Button("Stop command", role: .destructive) { Task { await stop(job) } }
                        } message: {
                            Text(verbatim: job.title)
                        }
                    }
                }
                if let stopIssue {
                    Text(verbatim: stopIssue).font(.footnote).foregroundStyle(palette.warn)
                        .frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .bottom], 16)
                }
            }
            .duetCard(cornerRadius: 18)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                .padding(.horizontal, 16).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private var separator: some View {
        Divider().overlay(palette.border).padding(.leading, 58)
    }

    private func note(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.subheadline).foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .duetCard(cornerRadius: 18)
    }

    private func row(_ title: String, detail: String?, symbol: String, opens: Bool = false,
                     dot: Color? = nil) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        return layout {
            Image(systemName: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(palette.muted)
                .frame(minWidth: 30)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(.body).foregroundStyle(palette.ink)
                if let detail {
                    HStack(spacing: 6) {
                        if let dot { Circle().fill(dot).frame(width: 8, height: 8).accessibilityHidden(true) }
                        Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if opens && !typeSize.isAccessibilitySize {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(palette.faint).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func readServer(_ request: Read) async {
        guard request.active, request.online, request == read, !Task.isCancelled else { return }
        let inventory = inventory
        async let machineRead = inventory.machineStatus()
        if let status = await OCComputerInventory.read(inventory.version), request == read, !Task.isCancelled {
            info = status
        }
        if let items = await machineRead, request == read, !Task.isCancelled {
            machines = items
        }
        while request == read, !Task.isCancelled {
            let unsupported = if case .unavailable = machines { true } else { false }
            if unsupported, info.value != nil { return }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard request == read, !Task.isCancelled else { return }
            if info.value == nil, let updated = await OCComputerInventory.read(inventory.version),
               request == read, !Task.isCancelled {
                info = updated
            }
            guard request == read, !Task.isCancelled else { return }
            if !unsupported, let updated = await inventory.machineStatus(), request == read, !Task.isCancelled {
                machines = updated
            }
        }
    }

    private func readTools(_ request: OCCatalogRead<ScopedRead>) async {
        guard request.scope.read.active, request.scope.read.online, request == toolRead, !Task.isCancelled,
              let directory = request.scope.value else { return }
        if toolsDirectory != directory {
            tools = .loading
            toolsDirectory = directory
        }
        let configSource = OCGlobalConfig(api: api)
        let inventory = OCConnectionInventory(api: api, directory: directory)
        repeat {
            confirmedSSH = nil
            async let entries = OCComputerInventory.read { try await configSource.entries(directory: directory) }
            let result = await OCComputerInventory.read(inventory.mcpServers)
            let config = await entries
            guard !Task.isCancelled, request == toolRead else { return }
            if let result {
                if case .available(let servers) = result {
                    tools = .available(servers.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending })
                } else {
                    tools = result
                }
            }
            confirmedSSH = (request, OCComputerSSH.destinations(from: config))
            if case .available? = config, result?.value != nil { return }
            if case .unavailable? = config { return }
            if case .unavailable? = result { return }
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
        } while request == toolRead && !Task.isCancelled
    }

    private func asksToStop(_ job: OCComputerJob) -> Binding<Bool> {
        Binding { stopping == job.id } set: { if !$0, stopping == job.id { stopping = nil } }
    }

    private func stop(_ job: OCComputerJob) async {
        stopIssue = nil
        do {
            try await inventory.stop(job)
        } catch {
            stopIssue = "Couldn’t confirm that the command stopped. If it is still listed, try again."
        }
        refresh = UUID()
    }

    private func readActivity(_ request: ScopedRead) async {
        guard request.read.active, request.read.online, request == activityRead, !Task.isCancelled,
              let sessionID = request.value else { return }
        if activitySession != sessionID {
            activity = .loading
            activitySession = sessionID
        }
        let inventory = inventory
        repeat {
            let result = await OCComputerInventory.read { try await inventory.jobs(sessionID: sessionID) }
            guard !Task.isCancelled, request == activityRead else { return }
            if let result { activity = result }
            if case .unavailable = activity { return }
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
        } while request == activityRead && !Task.isCancelled
    }
}

/// The swipe from the left edge goes back here instead of opening the sidebar.
private struct OCInnerPage: ViewModifier {
    let app: OpenCodeApplication

    func body(content: Content) -> some View {
        content
            .onAppear { app.showsInnerPage = true }
            .onDisappear { app.showsInnerPage = false }
    }
}

import SwiftUI

struct OCMCPDetailTarget: Identifiable {
    let configured: OCConfiguredMCP?
    let live: OCMCPServer?
    var usesSSH = false

    var id: String { live?.name ?? configured?.name ?? "" }
    var displayName: String {
        live?.displayName(verifiedPreset: configured?.displayPreset) ?? configured?.displayPreset?.title ?? configured?.displayName ?? id
    }

    var customOverview: (symbol: String, description: String) {
        switch (usesSSH, configured?.transport) {
        case (true, "Local process"):
            ("desktopcomputer", "OpenCode reaches this connection over SSH.")
        case (false, "Local process"):
            ("terminal", "This connection runs on the computer running OpenCode.")
        case (_, "Remote"):
            ("network", "OpenCode reaches this connection over the network.")
        default:
            ("point.3.connected.trianglepath.dotted", "OpenCode reports this connection’s name and status.")
        }
    }
}

struct OCMCPDetails: View {
    let inventory: OCConnectionInventory
    let target: OCMCPDetailTarget
    var onChange: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var snapshot: OCMCPDetailTarget?
    @State private var serverError: String?
    @State private var configurationIssue: String?
    @State private var resources: [OCMCPDetailResource]?
    @State private var resourceIssue: String?
    @State private var readIssue: String?
    @State private var actionIssue: String?
    @State private var actionNote: String?
    @State private var signIn: OCConnectionSignIn?
    @State private var removing: OCConnectionRemoval?
    @State private var mutation: Task<Void, Never>?
    @State private var readID: UUID?
    @State private var readingStatus = false
    @State private var configDirectory: String?
    @State private var refresh = UUID()

    private var record: OCMCPDetailTarget { snapshot ?? target }
    private var blocked: Bool { readID != nil || mutation != nil || catalogs?.reloading == true }
    private var canAct: Bool {
        snapshot != nil && readIssue == nil && !readingStatus && mutation == nil && catalogs?.reloading != true
    }

    private var readTrigger: OCCatalogRead<UUID>? {
        guard scenePhase == .active, mutation == nil, signIn == nil,
              removing == nil, catalogs?.reloading != true else { return nil }
        return OCCatalogRead(scope: refresh, revision: catalogs?.revision(.connections, in: inventory.directory, including: configDirectory))
    }

    var body: some View {
        Form {
            if let preset = record.configured?.displayPreset {
                OCMCPGuideSection(preset: preset, documentationIdentifier: "opencode-mcp.details.preset-docs")
            } else if record.live != nil || record.configured != nil {
                Section {
                    Label(record.customOverview.description, systemImage: record.customOverview.symbol)
                        .font(.callout)
                        .accessibilityIdentifier("opencode-mcp.details.custom")
                }
            }
            if canShowActions { actionSection }
            serverSection
            if record.live?.state == .connected { resourceSection }
            if let readIssue { Section { Label(readIssue, systemImage: "exclamationmark.circle") } }
            if let actionIssue { Section { Label(actionIssue, systemImage: "exclamationmark.circle") } }
            if let actionNote {
                Section {
                    Label(actionNote, systemImage: "info.circle").font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let server = record.live, server.state == .needsAuth,
               record.configured?.authorization == "API key header" {
                Section {
                    Text("OpenCode didn’t accept the saved API key. Sign in, or remove this connection and add it again with a new key.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .ocForm()
        .navigationTitle(record.displayName.isEmpty ? target.id : record.displayName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Refresh connection", systemImage: "arrow.clockwise", action: requestRefresh)
                    .disabled(blocked)
                    .accessibilityIdentifier("opencode-mcp.details.refresh")
            }
        }
        .refreshable { actionIssue = nil; await load() }
        .task(id: readTrigger) {
            guard readTrigger != nil else { return }
            await load()
        }
        .interactiveDismissDisabled(mutation != nil)
        .navigationBarBackButtonHidden(mutation != nil)
        .ocOnEscape(mutation == nil) { dismiss() }
        .sheet(item: $signIn, onDismiss: requestRefresh) { request in
            OCSignIn(api: inventory.api, directory: inventory.directory, integrationID: request.id,
                     onChange: onChange, automatic: true, serviceName: request.serviceName,
                     verifiedLogo: request.verifiedLogo, endpointHost: request.endpointHost)
        }
        .alert("Remove \(removing?.name ?? "connection")?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { selection in
            Button("Remove", role: .destructive) {
                perform {
                    let kept = try await inventory.remove(selection)
                    actionNote = kept
                }
            }
                .accessibilityIdentifier("opencode-mcp.details.remove.confirm")
            Button("Cancel", role: .cancel) {}
        } message: { selection in
            Text(selection.message)
        }
        .onDisappear { mutation?.cancel() }
    }

    private var serverSection: some View {
        Section("Server") {
            if let server = record.live {
                LabeledContent("Status", value: server.state.label)
                if server.integrationID != nil { LabeledContent("Sign-in", value: "OpenCode integration") }
                if let serverError {
                    Text(verbatim: serverError).font(.footnote).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("opencode-mcp.details.server-error")
                }
            } else {
                LabeledContent("Status", value: record.configured == nil ? "Unavailable" : "Not loaded in this project")
            }
            if record.displayName != record.id { metadata("Name", record.id) }
            if let configured = record.configured {
                LabeledContent("Source", value: configured.scope.rawValue)
                if let transport = configured.transport { metadata("Transport", transport) }
                if let host = configured.endpointHost { metadata("Host", host) }
                if let protocolName = configured.negotiatedProtocol { metadata("Configured protocol", protocolName) }
                if let authorization = configured.authorization { metadata("Authorization", authorization) }
            }
            if let configurationIssue { Text(configurationIssue).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func metadata(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(verbatim: value).textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var resourceSection: some View {
        Section("Resources") {
            if let resourceIssue {
                Label(resourceIssue, systemImage: "exclamationmark.circle").font(.footnote)
                Button("Retry resources", action: requestRefresh).disabled(blocked)
            } else if let resources {
                if resources.isEmpty {
                    Text("OpenCode reports no resources or templates for this connection.").foregroundStyle(.secondary)
                }
                ForEach(resources) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(item.name, systemImage: item.template ? "doc.badge.plus" : "doc")
                        if let description = item.description, !description.isEmpty {
                            Text(verbatim: description).font(.footnote).foregroundStyle(.secondary)
                        }
                        if let mimeType = item.mimeType, !mimeType.isEmpty {
                            Text(verbatim: mimeType).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(verbatim: item.address).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                    .textSelection(.enabled)
                }
            } else if readIssue == nil {
                ProgressView("Loading resources")
            }
        }
        .accessibilityIdentifier("opencode-mcp.details.resources")
    }

    private var canShowActions: Bool { record.live != nil || record.configured?.removal != nil }

    private var actionSection: some View {
        Section {
            if let server = record.live, server.state == .needsAuth {
                if let integrationID = server.integrationID {
                    Button("Sign in") {
                        perform {
                            try await inventory.checkSignIn(server)
                            let preset = record.configured?.displayPreset
                            signIn = .init(id: integrationID, serviceName: server.displayName(verifiedPreset: preset),
                                           verifiedLogo: preset?.id, endpointHost: record.configured?.endpointHost)
                        }
                    }
                    .accessibilityIdentifier("opencode-mcp.details.sign-in")
                } else {
                    Text("Sign-in unavailable").foregroundStyle(.secondary)
                }
            } else if let server = record.live, let action = server.action {
                Button(server.state == .failed ? "Reconnect" : action.label) {
                    perform { try await inventory.change(server, action: action) }
                }
                .accessibilityIdentifier("opencode-mcp.details.\(action.rawValue)")
            }
            if let removal = record.configured?.removal {
                Button("Remove…", role: .destructive) {
                    removing = OCConnectionRemoval(global: removal, preset: record.configured?.displayPreset)
                }
                .accessibilityIdentifier("opencode-mcp.details.remove-global")
            } else if let server = record.live {
                Button("Remove…", role: .destructive) {
                    removing = OCConnectionRemoval(runtime: server, preset: record.configured?.displayPreset)
                }
                .accessibilityIdentifier("opencode-mcp.details.remove-runtime")
            }
        } header: {
            Text("Manage")
        } footer: {
            if record.live?.action == .disconnect { Text("Turn off lasts until OpenCode restarts.") }
        }
        .disabled(!canAct)
    }

    private func requestRefresh() { actionIssue = nil; actionNote = nil; refresh = UUID() }

    private func load() async {
        guard mutation == nil else { return }
        let ticket = UUID()
        readID = ticket
        readingStatus = true
        defer {
            if readID == ticket {
                readID = nil
                readingStatus = false
            }
        }
        readIssue = nil
        resourceIssue = nil
        do {
            async let configurationResult = loadConfiguration()
            let rows = try await inventory.detailRows(name: target.id)
            let configuration = await configurationResult
            guard !Task.isCancelled, readID == ticket else { return }
            snapshot = .init(configured: configuration.definition, live: rows.server, usesSSH: configuration.usesSSH)
            serverError = rows.error
            if let configRoot = configuration.directory { configDirectory = configRoot }
            configurationIssue = configuration.issue
            readingStatus = false
            resources = nil
            if rows.server?.state == .connected {
                do {
                    let catalog = try await inventory.detailResources(name: target.id)
                    guard !Task.isCancelled, readID == ticket else { return }
                    resources = catalog
                } catch {
                    guard !Task.isCancelled, readID == ticket else { return }
                    resourceIssue = OCServerSelection.explain(error)
                }
            }
        } catch {
            guard !Task.isCancelled, readID == ticket else { return }
            resources = nil
            readIssue = OCServerSelection.explain(error)
        }
    }

    private func loadConfiguration() async -> (definition: OCConfiguredMCP?, directory: String?, usesSSH: Bool, issue: String?) {
        let source = OCGlobalConfig(api: inventory.api)
        do {
            let configuration = try await source.mcpConfiguration(directory: inventory.directory)
            let definition = configuration.definitions[target.id]
            let usesSSH: Bool
            if definition?.transport == "Local process", let entries = try? await source.entries(directory: inventory.directory) {
                usesSSH = OCComputerSSH.destinations(in: entries)[target.id] != nil
            } else {
                usesSSH = false
            }
            return (definition, configuration.configDirectory, usesSSH, nil)
        } catch {
            return (nil, nil, false, OCServerSelection.explain(error))
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard canAct else { return }
        actionIssue = nil
        actionNote = nil
        mutation = Task {
            defer {
                mutation = nil
                onChange()
                refresh = UUID()
            }
            do {
                try await action()
            } catch is OCConfigurationPending {
                // The file was saved. Refresh the inventory without interrupting open chats.
            } catch {
                if !Task.isCancelled { actionIssue = OCServerSelection.explain(error) }
            }
        }
    }
}

struct OCMCPDetailResource: Identifiable, Sendable {
    let address: String
    let name: String
    let description: String?
    let mimeType: String?
    let template: Bool

    var id: String { "\(template):\(address)" }

    static func rows(_ response: OCValue, directory: String, server: String) throws -> [Self] {
        guard response["location"]["directory"].string == directory,
              case .array(let resources) = response["data"]["resources"],
              case .array(let templates) = response["data"]["templates"] else {
            throw OCError("OpenCode did not verify this project’s connection resources.")
        }
        let rows = resources.map { ($0, false) } + templates.map { ($0, true) }
        var seen = Set<String>()
        return try rows.compactMap { row, template -> Self? in
            guard row["server"].string == server else { return nil }
            guard let address = row[template ? "uriTemplate" : "uri"].string, !address.isEmpty,
                  let name = row["name"].string, !name.isEmpty else {
                throw OCError("OpenCode returned an invalid connection resource.")
            }
            let resource = Self(address: address, name: name, description: row["description"].string,
                                mimeType: row["mimeType"].string, template: template)
            return seen.insert(resource.id).inserted ? resource : nil
        }.sorted { ($0.template ? 1 : 0, $0.name, $0.address) < ($1.template ? 1 : 0, $1.name, $1.address) }
    }
}

private extension OCConnectionInventory {
    func detailRows(name: String) async throws -> (server: OCMCPServer?, error: String?) {
        let payload = try await api.get("/api/mcp", query: OCAPI.location(directory))
        let matches = try Self.rows(payload, directory: directory).filter { $0["name"].string == name }
        guard matches.count <= 1 else { throw OCError("OpenCode returned duplicate connection names.") }
        guard let row = matches.first else { return (nil, nil) }
        return (try OCMCPServer(row), row["status"]["error"].string)
    }

    func detailResources(name: String) async throws -> [OCMCPDetailResource] {
        let payload = try await api.get("/api/mcp/resource", query: OCAPI.location(directory))
        return try OCMCPDetailResource.rows(payload, directory: directory, server: name)
    }
}

struct OCConnectionSkill: Identifiable, Sendable {
    let summary: OCProjectSkill
    let path: String?
    let content: String?
    let autoinvoke: Bool?
    let discovery: OCSkillDiscovery

    var id: String { summary.id }
    /// Many skills are named after their own ID, which isn't written to be read.
    var title: String { summary.name == id ? OCServerComponent.words(id) : summary.name }

    static func list(in inventory: OCConnectionInventory) async throws -> [Self] {
        let payload = try await inventory.api.get("/api/skill", query: OCAPI.location(inventory.directory))
        let rows = try OCConnectionInventory.rows(payload, directory: inventory.directory).map(Self.init)
        guard Set(rows.map(\.id)).count == rows.count else {
            throw OCError("OpenCode returned duplicate skill identifiers.")
        }
        return rows
    }

    init(_ row: OCValue) throws {
        summary = try OCProjectSkill(row)
        path = row["path"].string
        content = row["content"].string.flatMap { $0.isEmpty ? nil : $0 }
        autoinvoke = row["autoinvoke"].bool
        discovery = OCSkillDiscovery(autoinvoke: autoinvoke, hasDescription: row["description"].string != nil)
    }

    func refreshed(from skills: [Self]) throws -> Self {
        guard let skill = skills.first(where: { $0.id == id }) else {
            throw OCError("OpenCode no longer lists this skill.")
        }
        return skill
    }

    @MainActor
    func refresh(in inventory: OCConnectionInventory, publish: (Self) -> Void) async throws -> String {
        let skills = try await Self.list(in: inventory)
        try Task.checkCancellation()
        let current = try refreshed(from: skills)
        publish(current)
        return try await current.readBody(in: inventory)
    }

    private func readBody(in inventory: OCConnectionInventory) async throws -> String {
        if let content { return content }
        guard id != ".", id != ".." else { throw OCError("OpenCode returned an invalid skill ID.") }
        let path = "/api/experimental/skill/" + OCAPI.segment(id) + "/file/SKILL.md"
        let bytes = try await inventory.api.data(path, query: OCAPI.location(inventory.directory))
        guard let body = String(data: bytes, encoding: .utf8) else {
            throw OCError("The OpenCode skill instructions are not UTF-8 text.")
        }
        return body
    }
}

struct OCConnectionSkillDetails: View {
    let inventory: OCConnectionInventory
    let opened: OCConnectionSkill
    let configDirectory: String?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var snapshot: OCConnectionSkill?
    @State private var instructions: String?
    @State private var issue: String?
    @State private var retry = UUID()

    private var readTrigger: OCCatalogRead<UUID>? {
        guard scenePhase == .active, catalogs?.reloading != true else { return nil }
        return OCCatalogRead(scope: retry, revision: catalogs?.revision(
            .connections, in: inventory.directory, including: configDirectory
        ))
    }

    var body: some View {
        let skill = snapshot ?? opened
        Form {
            if !skill.summary.description.isEmpty {
                Section { Text(verbatim: skill.summary.description) }
            }
            Section {
                LabeledContent("How it’s used") {
                    // A Label here makes the row take several times its height.
                    HStack(spacing: 6) {
                        Image(systemName: skill.discovery.symbol).accessibilityHidden(true)
                        Text(skill.discovery.title)
                    }
                }
                LabeledContent("Skill ID") {
                    Text(verbatim: skill.id).monospaced().textSelection(.enabled)
                }
                if let path = skill.path, !path.isEmpty {
                    LabeledContent(path.hasPrefix("skill://") ? "Registry source" : "Source file") {
                        Text(verbatim: path).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            } header: {
                Text("About this skill")
            } footer: {
                Text(skill.discovery.explanation)
            }
            OCSkillAccessSection(editor: .init(inventory: inventory, skillID: skill.id))
            Section {
                Text("Type / in a chat, choose Skills and pick this one, or send:")
                Text(verbatim: "/skills " + skill.id).font(.callout.monospaced()).textSelection(.enabled)
            } header: {
                Text("Use it in a chat")
            }
            Section("Instructions") {
                if let instructions {
                    Text(verbatim: instructions.isEmpty ? "This skill has no instructions." : instructions)
                        .textSelection(.enabled)
                } else if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                    Button("Retry instructions") { retry = UUID() }
                } else {
                    ProgressView("Loading skill instructions")
                }
            }
        }
        .ocForm()
        .navigationTitle(skill.summary.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: readTrigger) { await loadDetails() }
    }

    private func loadDetails() async {
        guard readTrigger != nil, !Task.isCancelled else { return }
        issue = nil
        do {
            let text = try await opened.refresh(in: inventory) { current in
                snapshot = current
                instructions = nil
            }
            try Task.checkCancellation()
            instructions = text
        } catch {
            guard !Task.isCancelled else { return }
            instructions = nil
            issue = OCServerSelection.explain(error)
        }
    }
}

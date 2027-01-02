import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
struct OCConnectionInventoryTests {
    @Test func providerRetryImmediatelyEntersLoadingAndRejectsASecondTap() {
        var providers = OCInventoryResult<[OCProviderEntry]>.failed
        let started = providers.beginRetry()
        #expect(started)
        #expect(providers.isLoading)
        let restarted = providers.beginRetry()
        #expect(!restarted)
    }

    @Test @MainActor func openingConnectionsOfflineShowsTheReconnectNotice() {
        typealias Notice = OCConnectionsPage.InventoryNotice
        #expect(Notice(online: false, reading: false, failed: false) == .offline)
        #expect(Notice(online: true, reading: false, failed: false) == nil)
        #expect(Notice(online: true, reading: true, failed: false) == .checking)
    }

    @Test @MainActor func failedInventoryOffersRetryOnlyWhenOnlineAndIdle() {
        typealias Notice = OCConnectionsPage.InventoryNotice
        #expect(Notice(online: false, reading: false, failed: true) == .offline)
        #expect(Notice(online: true, reading: true, failed: true) == .checking)
        #expect(Notice(online: true, reading: false, failed: true) == .retry)
    }

    @Test @MainActor func recapLinkWaitsForBothReadsAndOpensSetupAfterRetry() throws {
        let preset = try #require(OpenCodeMCPPreset.catalog(
            profile: OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound")
        ).first { $0.id == "recap" })
        let configuration = OCMCPConfiguration(definitions: [:], canSaveGlobally: true)
        var route: OCConnectionRoute? = .named("recap")
        let refreshing = OCConnectionsPage.resolveRecapLink(&route, preset: preset, running: .available([]),
                                                             saved: .available(configuration), reading: true)
        guard case .checking = refreshing else { Issue.record("A refresh must wait rather than use stale results"); return }
        #expect(route == .named("recap"))
        let first = OCConnectionsPage.resolveRecapLink(&route, preset: preset, running: .available([]), saved: .failed)
        guard case .retry = first else { Issue.record("A failed configuration read must offer Retry"); return }
        #expect(route == .named("recap"))
        let waiting = OCConnectionsPage.resolveRecapLink(&route, preset: preset, running: .loading, saved: .available(configuration))
        guard case .checking = waiting else { Issue.record("A pending runtime read must wait"); return }
        #expect(route == .named("recap"))
        let next = OCConnectionsPage.resolveRecapLink(&route, preset: preset, running: .available([]), saved: .available(configuration))
        guard case .setup(let setup) = next else { Issue.record("No Recap should open its setup form"); return }
        #expect(route == nil)
        #expect(setup.preset.requiresAddress)
        #expect(setup.configuration.canSaveGlobally)
        #expect(OCMCPRemote(name: preset.id, address: "", preset: preset) == nil)
        #expect(OCMCPRemote(name: preset.id, address: preset.addressPlaceholder ?? "", preset: preset) == nil)
    }

    @Test @MainActor func recapLinkOpensASavedConnectionWithoutChangingItsURL() throws {
        let preset = try #require(OpenCodeMCPPreset.all.first { $0.id == "recap" })
        let original = "https://fixture.invalid/?example=true"
        let configured = OCConfiguredMCP(name: "RECAP", scope: .global,
                                         value: ["type": "remote", "url": .string(original)], removal: nil)
        let configuration = OCMCPConfiguration(definitions: [configured.name: configured], canSaveGlobally: false)
        var typedRoute: OCConnectionRoute? = .server("recap")
        let typed = OCConnectionsPage.resolveRecapLink(&typedRoute, preset: preset, running: .available([]),
                                                       saved: .available(configuration))
        #expect(typed == nil)
        #expect(typedRoute == .server("recap"))

        var route: OCConnectionRoute? = .named("Recap")
        let resolved = OCConnectionsPage.resolveRecapLink(&route, preset: preset, running: .available([]),
                                                           saved: .available(configuration))
        guard case .existing(let target) = resolved else { Issue.record("A saved Recap should open Details"); return }
        #expect(route == nil)
        #expect(target.live == nil)
        #expect(target.configured?.remoteURL == original)
    }

    @Test @MainActor func recapLinkDoesNotMatchAnEndpointToADifferentRuntimeName() throws {
        let preset = try #require(OpenCodeMCPPreset.all.first { $0.id == "recap" })
        let otherCase = try OCMCPServer(["name": "RECAP", "status": ["status": "needs_auth"]])
        let definition = OCConfiguredMCP(name: "recap", scope: .global,
                                         value: ["type": "remote", "url": "https://fixture.invalid/mcp"], removal: nil)
        let configuration = OCMCPConfiguration(definitions: [definition.name: definition], canSaveGlobally: true)
        var route: OCConnectionRoute? = .named("recap")
        let resolved = OCConnectionsPage.resolveRecapLink(&route, preset: preset, running: .available([otherCase]),
                                                           saved: .available(configuration))
        guard case .existing(let target) = resolved else { Issue.record("The exact saved name should take priority"); return }
        #expect(target.configured == definition)
        #expect(target.live == nil)
    }

    @Test func connectionsShowKnownClaudeAccountCountWithoutHidingSignInProblems() throws {
        let ready = OCProviderEntry(id: "claude-agent", name: "Claude Agent", integration: nil, available: true)
        #expect(ready.overviewStatus(claudeAccountCount: 2) == "2 accounts")
        #expect(ready.overviewStatus(claudeAccountCount: 1) == "1 account")
        #expect(ready.overviewStatus(claudeAccountCount: nil) == "Ready")
        #expect(ready.overviewStatus(claudeAccountCount: 0) == "Ready")

        let signedOut = try #require(OCIntegration([
            "id": "claude-agent", "experimental": ["status": ["status": "needs_auth"]],
        ]))
        let needsAuth = OCProviderEntry(id: "claude-agent", name: "Claude Agent", integration: signedOut, available: true)
        #expect(needsAuth.overviewStatus(claudeAccountCount: 2) == "Sign in again")

        let expired = try #require(OCIntegration([
            "id": "claude-agent", "connections": [
                ["type": "credential", "id": "cred_fixture", "method": "external", "status": ["status": "needs_auth"]],
            ],
        ]))
        let needsRenewal = OCProviderEntry(id: "claude-agent", name: "Claude Agent", integration: expired, available: true)
        #expect(needsRenewal.overviewStatus(claudeAccountCount: 2) == "Sign in again")
        let local = OCProviderEntry(id: "omlx", name: "oMLX", integration: nil, available: true)
        #expect(local.overviewStatus(claudeAccountCount: 2) == "Ready")
    }

    @Test @MainActor func overviewShowsARefusedKeyAndFollowsTheSavedCheck() throws {
        let integration = try #require(OCIntegration([
            "id": "openai",
            "connections": [["type": "credential", "id": "cred_key", "method": "key"]],
        ]))
        let raw = OCProviderEntry(id: "openai", name: "OpenAI", integration: integration, available: true)
        #expect(raw.overviewStatus(claudeAccountCount: nil) == "Key saved")

        var shown = raw
        shown.keyCheck = .refused
        #expect(shown.overviewStatus(claudeAccountCount: nil) == "API key not accepted")
        shown.keyCheck = .checking
        #expect(shown.overviewStatus(claudeAccountCount: nil) == "Checking API key…")
        shown.keyCheck = .accepted
        #expect(shown.overviewStatus(claudeAccountCount: nil) == "Connected")

        let checks = OCProviderKeyChecks(defaults: nil)
        let attempt = try #require(checks.begin(server: "fixture", integrationID: "openai", credentialID: "cred_key"))
        checks.finish(.refused, server: "fixture", integrationID: "openai", credentialID: "cred_key", attempt: attempt)
        let applied = raw.applyingKeyCheck(checks, server: "fixture")
        #expect(applied.keyCheck == .refused)
        #expect(applied.overviewStatus(claudeAccountCount: nil) == "API key not accepted")
    }

    @Test @MainActor func webSearchCanRetryItsFailedSettingsFileRead() async throws {
        let source = try fixture()
        let files = OCSettingFiles(api: source.api, project: nil)
        await files.load()
        #expect(files.file == nil)
        #expect(files.issue == "OpenCode returned HTTP 503.")

        OCConnectionProtocol.wire.withLock { $0.configAvailable = true }
        await OCWebSearchRow.retry(files)
        #expect(files.issue == nil)
        #expect(files.file?.name == "opencode.jsonc")
        #expect(files.fields["websearch"] == true)
    }

    @Test @MainActor func finishingAddClearsOnlyTheSubmittedDraftRevision() {
        let key = UUID()
        defer { OCUnsent.keep(nil as String?, for: key) }

        let empty = OCUnsent.revision(for: key, matching: "first-service")
        OCUnsent.keep("first-service", for: key)
        OCUnsent.clear(key, ifRevision: empty)
        #expect(OCUnsent.value(key, as: String.self) == "first-service")
        #expect(OCUnsent.revision(for: key, matching: "different-service") == nil)

        let submitted = OCUnsent.revision(for: key, matching: "first-service")
        OCUnsent.keep("next-service", for: key)
        OCUnsent.clear(key, ifRevision: submitted)
        #expect(OCUnsent.value(key, as: String.self) == "next-service")

        OCUnsent.keep("first-service", for: key)
        OCUnsent.clear(key, ifRevision: submitted)
        #expect(OCUnsent.value(key, as: String.self) == "first-service")

        let resubmitted = OCUnsent.revision(for: key, matching: "first-service")
        OCUnsent.clear(key, ifRevision: resubmitted)
        #expect(OCUnsent.value(key, as: String.self) == nil)
    }

    @Test func usesStockScopedRoutesAndRefusesStaleActions() async throws {
        let inventory = try fixture()
        #expect(try await inventory.mcpServers().isEmpty)
        let skill = try #require(try await inventory.skills().first)
        #expect(skill.name == "release-notes")
        #expect(skill.description == "Check the release notes.")

        let remote = try #require(OCMCPRemote(name: "fixture-service", address: "https://fixture.invalid/api"))
        try await inventory.addForRuntime(remote)
        #expect(OCConnectionProtocol.wire.read { $0.addedConfig?["type"].string } == "remote")
        #expect(OCConnectionProtocol.wire.read { $0.addedConfig?["url"].string } == remote.url)
        await #expect(throws: OCError.self) { try await inventory.addForRuntime(remote) }

        let failed = try #require(try await inventory.mcpServers().first)
        #expect(failed.state == .failed && failed.action == .connect)
        try await inventory.change(failed, action: .connect)
        await #expect(throws: OCError.self) { try await inventory.change(failed, action: .remove) }

        let connected = try #require(try await inventory.mcpServers().first)
        #expect(connected.state == .connected)
        let resources = try await inventory.resources(for: connected)
        #expect(resources.resources == [.init(name: "Fixture resource", description: "Read the fixture.", mimeType: "text/plain")])
        #expect(resources.templates.map(\.name) == ["Fixture template"])
        try await inventory.change(connected, action: .disconnect)
        let disconnected = try #require(try await inventory.mcpServers().first)
        #expect(disconnected.state == .disabled)
        try await inventory.change(disconnected, action: .remove)
        #expect(try await inventory.mcpServers().isEmpty)
        #expect(OCConnectionProtocol.wire.read { $0.writes } == [
            "PUT /api/experimental/mcp/fixture-service",
            "POST /api/experimental/mcp/fixture-service/connect",
            "POST /api/experimental/mcp/fixture-service/disconnect",
            "DELETE /api/experimental/mcp/fixture-service",
        ])
    }

    @Test func rejectsUnscopedOrWrongProjectInventory() throws {
        let data: OCValue = ["data": [], "location": ["directory": "/fixture/another"]]
        #expect(throws: OCError.self) { try OCConnectionInventory.rows(data, directory: OCConnectionProtocol.directory) }
        let malformed: OCValue = ["data": "unexpected", "location": ["directory": .string(OCConnectionProtocol.directory)]]
        #expect(throws: OCError.self) { try OCConnectionInventory.rows(malformed, directory: OCConnectionProtocol.directory) }
    }

    @Test func savedGlobalConnectionsRemainVisibleWhenTheirRuntimeEntryIsAbsent() throws {
        let runtime = try OCMCPServer(["name": "active", "status": ["status": "disabled"]])
        let configured = OCMCPConfiguration(definitions: [
            "active": OCConfiguredMCP(name: "active", scope: .global,
                                      value: ["type": "remote", "url": "https://fixture.invalid/one"], removal: nil),
            "saved": OCConfiguredMCP(name: "saved", scope: .project,
                                     value: ["type": "remote", "url": "https://fixture.invalid/two"], removal: nil),
        ], canSaveGlobally: true)
        let rows = configured.absentFromRuntime([runtime])
        #expect(rows.map(\.name) == ["saved"])
        #expect(rows.first?.remoteURL == "https://fixture.invalid/two")
        #expect(rows.first?.scope == .project)
    }

    @Test func connectedServicesHideOffFailedUnsignedInAndSavedRows() throws {
        let servers = try ["connected", "disabled", "failed", "needs_auth", "pending", "unknown"].map { state in
            try OCMCPServer(["name": .string(state), "status": ["status": .string(state)]])
        }
        let saved = [OCConfiguredMCP(name: "saved", scope: .project,
                                     value: ["type": "remote", "url": "https://fixture.invalid/mcp"], removal: nil)]
        for state in ["signIn", "setup", "connected"] {
            let drive = try #require(OCGoogleDrive.Status(["state": .string(state)]))
            let connected = OCConnections.serviceRows(servers, saved: saved, drive: drive, connectedOnly: true)
            #expect(connected.runtime.map(\.name) == ["connected"])
            #expect(connected.saved.isEmpty)
            #expect(connected.drive == (state == "connected" ? drive : nil))

            let all = OCConnections.serviceRows(servers, saved: saved, drive: drive, connectedOnly: false)
            #expect(all.runtime == servers && all.saved.map(\.name) == ["saved"] && all.drive == drive)
        }
    }

    @Test func driveRefreshKeepsTheLastStatusUntilOpenCodeConfirmsAbsence() async throws {
        let source = try fixture()
        let drive = OCGoogleDrive(api: source.api, directory: source.directory)
        let previous = try #require(await drive.refreshedStatus(previous: nil))
        #expect(previous.state == .connected)

        OCConnectionProtocol.wire.withLock { $0.driveReply = nil }
        #expect(await drive.refreshedStatus(previous: previous) == previous)
        #expect(await drive.refreshedPlace(of: "project", previous: .later) == .later)

        OCConnectionProtocol.wire.withLock { $0.driveReply = (200, ["output": ["state": "invalid"]]) }
        await #expect(throws: OCError.self) { try await drive.status() }
        #expect(await drive.refreshedStatus(previous: previous) == previous)

        OCConnectionProtocol.wire.withLock { $0.driveReply = (400, ["_tag": "RpcError", "type": "rpc.unavailable"]) }
        #expect(try await drive.status() == nil)
        #expect(await drive.refreshedStatus(previous: previous) == nil)
        #expect(await drive.refreshedPlace(of: "project", previous: .later) == nil)

        OCConnectionProtocol.wire.withLock { $0.driveReply = (200, ["output": ["state": "signIn"]]) }
        #expect(await drive.refreshedStatus(previous: nil)?.state == .signIn)
        #expect(await drive.refreshedPlace(of: "project", previous: .later) == nil)
    }

    @Test func liveMCPStatusTakesPrecedenceOverCachedConnectedDrive() async throws {
        let source = try fixture()
        let drive = OCGoogleDrive(api: source.api, directory: source.directory)
        let previous = try #require(OCGoogleDrive.Status(["state": "connected", "server": "fixture-service"]))
        OCConnectionProtocol.wire.withLock { $0.driveReply = nil }
        let cached = await drive.refreshedStatus(previous: previous)
        #expect(cached == previous)

        for state in [OCMCPServer.State.disabled, .needsAuth] {
            OCConnectionProtocol.wire.withLock { $0.state = state.rawValue }
            let runtime = try await source.mcpServers()
            let visibleDrive = OCConnections.driveRow(cached, alongside: runtime)
            let visibleRuntime = runtime.filter { $0.name != visibleDrive?.server }
            #expect(visibleDrive == nil)
            #expect(visibleRuntime.map(\.state) == [state])
            let connected = OCConnections.serviceRows(visibleRuntime, saved: [], drive: visibleDrive, connectedOnly: true)
            #expect(connected.runtime.isEmpty && connected.drive == nil)
        }

        OCConnectionProtocol.wire.withLock { $0.state = "connected" }
        let runtime = try await source.mcpServers()
        #expect(OCConnections.driveRow(cached, alongside: runtime) == previous)
    }

    @Test func cachedConnectedDriveRequiresItsServerInTheLiveInventory() async throws {
        let source = try fixture()
        let drive = OCGoogleDrive(api: source.api, directory: source.directory)
        let previous = try #require(OCGoogleDrive.Status(["state": "connected", "server": "fixture-service"]))
        OCConnectionProtocol.wire.withLock { $0.driveReply = nil }
        let cached = await drive.refreshedStatus(previous: previous)
        #expect(cached == previous)

        let runtime = try await source.mcpServers()
        #expect(runtime.isEmpty)
        #expect(OCConnections.driveRow(cached, alongside: runtime) == nil)
        #expect(OCConnections.driveRow(cached, alongside: nil) == previous)
    }

    @Test func providerPreviewCapsSixAndSearchesCompleteInventory() {
        let entries = (1...10).map { index in
            OCProviderEntry(id: "provider-\(index)", name: "Provider \(index)", integration: nil, available: true)
        }
        let overview = OCProviderResults(entries: entries, query: "", connectedOnly: false)
        #expect(overview.visible(expanded: false).count == 6)
        #expect(overview.visible(expanded: true).count == 10)
        let collapsed = overview.page(expanded: false)
        #expect(collapsed.rows.count == 6 && collapsed.showsMore)
        let full = overview.page(expanded: true)
        #expect(full.rows.count == 10 && !full.showsMore)
        let search = OCProviderResults(entries: entries, query: "Provider 10", connectedOnly: false)
        #expect(!search.showsMore)
        #expect(search.visible(expanded: false).map(\.id) == ["provider-10"])
        let found = search.page(expanded: false)
        #expect(found.rows.map(\.id) == ["provider-10"] && !found.showsMore)
    }

    @Test func activeModelAccountsAreFirstAndNeverTruncated() throws {
        let ready = try (1...8).map { n in
            let id = "connected-\(n)"
            let connection = try #require(OCIntegration(["id": .string(id), "connections": [
                ["id": "cred_current", "type": "credential", "method": "key"]
            ]]))
            var entry = OCProviderEntry(id: id, name: "Ready \(n)", integration: connection, available: true)
            entry.keyCheck = .accepted
            return entry
        }
        let inactive = OCProviderEntry(id: "first", name: "First", integration: nil, available: false)
        let host = OCProviderEntry(id: "server", name: "Host", integration: nil, available: true)
        let list = OCProviderResults(entries: [inactive, host] + ready, query: "", connectedOnly: false)
        #expect(list.visible(expanded: false).map(\.id) == ready.map(\.id))
        #expect(list.showsMore)
        #expect(list.matches.suffix(2).map(\.id) == ["server", "first"])
        #expect(!OCProviderResults(entries: ready, query: "", connectedOnly: false).showsMore)
        #expect(!host.hasReadyConnection)
        #expect(ready.first?.connectionSummary.hasPrefix("Connected") == true)
    }

    @Test func connectedMarksIncludeOnlyReadyProvidersAndConnectedMCP() throws {
        let ready = OCIntegration(["id": "openai", "connections": [
            ["id": "cred_old", "type": "credential", "method": "oauth", "status": ["status": "needs_auth"]],
            ["id": "cred_current", "type": "credential", "method": "key"],
        ]])
        let expired = OCIntegration(["id": "expired", "experimental": ["status": ["status": "needs_auth"]],
                                     "connections": [["id": "cred_previous", "type": "credential", "method": "oauth"]]])
        var openAI = OCProviderEntry(id: "openai", name: "OpenAI", integration: ready, available: true)
        openAI.keyCheck = .accepted
        var disabled = OCProviderEntry(id: "disabled", name: "Disabled", integration: ready, available: false)
        disabled.keyCheck = .accepted
        let providers = [
            openAI,
            OCProviderEntry(id: "expired", name: "Expired", integration: expired, available: true),
            disabled,
            OCProviderEntry(id: "catalog", name: "Catalog only", integration: nil, available: true),
        ]
        let servers = try [
            OCMCPServer(["name": "openai", "title": "Unverified Custom MCP", "status": ["status": "connected"]]),
            OCMCPServer(["name": "pending", "status": ["status": "pending"]]),
            OCMCPServer(["name": "auth", "status": ["status": "needs_auth"]]),
        ]
        let marks = OCConnectionMark.connected(servers: servers, providers: providers, configuration: nil)
        #expect(marks.map(\.id) == ["provider:openai", "mcp:openai"])
        #expect(marks.map(\.logo) == ["openai", nil])
        #expect(providers.first?.directoryStatus == "Connected")
        let list = OCProviderResults(entries: providers, query: "", connectedOnly: true)
        #expect(list.visible(expanded: false).map(\.id) == ["openai"])
    }

    @Test func catalogBrandingRequiresTheExactConfiguredEndpoint() throws {
        let address = "https://mcp.figma.com/mcp"
        let figma = try #require(OpenCodeMCPPreset.verified(address: address))
        #expect(figma.id == "figma")
        #expect(figma.title == "Figma")
        #expect(OCConnectionCategory.preset(figma) == .design)
        #expect(OpenCodeMCPPreset.matching("figma design").contains(figma))
        #expect(ConnectionLogo.asset(for: figma.id) != nil)

        let server = try OCMCPServer(["name": "figma", "title": "figma", "status": ["status": "connected"]])
        let official = OCConfiguredMCP(name: server.name, scope: .global,
                                       value: ["type": "remote", "url": .string(address)], removal: nil)
        #expect(OCMCPDetailTarget(configured: official, live: server).displayName == "Figma")
        #expect(OCMCPDetailTarget(configured: official, live: nil).displayName == "Figma")
        let configuration = OCMCPConfiguration(definitions: [server.name: official], canSaveGlobally: true)
        #expect(OCConnectionMark.connected(servers: [server], providers: [], configuration: configuration)
            == [.init(id: "mcp:figma", title: "Figma", logo: "figma")])

        for url in ["https://mcp.figma.com/elsewhere", "https://mcp.figma.com.evil.invalid/mcp",
                    "https://mcp.figma.com/mcp?other=true"] {
            let custom = OCConfiguredMCP(name: server.name, scope: .project,
                                          value: ["type": "remote", "url": .string(url)], removal: nil)
            #expect(custom.verifiedPreset == nil)
            #expect(OCMCPDetailTarget(configured: custom, live: server).displayName == "figma")
            let configuration = OCMCPConfiguration(definitions: [server.name: custom], canSaveGlobally: true)
            #expect(OCConnectionMark.connected(servers: [server], providers: [], configuration: configuration)
                == [.init(id: "mcp:figma", title: "figma", logo: nil)])
        }
    }

    @Test(arguments: ["Gmail", "google drive", "Google Calendar"])
    func findsGoogleAppsThroughComposio(_ query: String) throws {
        let official = OCConfiguredMCP(name: "workspace-tools", scope: .project,
                                       value: ["type": "remote", "url": "https://connect.composio.dev/mcp"], removal: nil)
        let preset = try #require(official.verifiedPreset)
        #expect(OpenCodeMCPPreset.matching(query).map(\.id) == ["composio"])
        #expect(preset.summary.contains("through Composio"))
        #expect(OpenCodeMCPPreset.matches(query, preset: preset, labels: [official.name]))
        #expect(OpenCodeMCPPreset.matches("\(query) connected", preset: preset, labels: [official.name, "Connected"]))
        #expect(!OpenCodeMCPPreset.matches(query, preset: nil, labels: [official.name, "Connected"]))
    }

    @Test func punctuationOnlySearchDoesNotMatchTheMCPDirectory() {
        #expect(OpenCodeMCPPreset.matching(" \t\n") == OpenCodeMCPPreset.all)
        #expect(OpenCodeMCPPreset.matches("", preset: nil, labels: ["Mock Docs"]))
        #expect(OpenCodeMCPPreset.matching("— / . !").isEmpty)
        #expect(!OpenCodeMCPPreset.matches("...", preset: nil, labels: ["Mock Docs", "Connected"]))
        #expect(OpenCodeMCPPreset.matches("mock-docs (connected)", preset: nil, labels: ["Mock Docs", "Connected"]))
        #expect(OpenCodeMCPPreset.matching("draw.io").contains { $0.id == "drawio" })
    }

    @Test func remoteEntryRequiresHTTPSAndDoesNotTakeCredentials() throws {
        #expect(OCMCPRemote(name: "./replace", address: "https://fixture.invalid") == nil)
        #expect(OCMCPRemote(name: "sample", address: "http://fixture.invalid") == nil)
        #expect(OCMCPRemote(name: "sample", address: "https://user:secret@fixture.invalid") == nil)
        #expect(OCMCPRemote(name: "sample", address: "https://fixture.invalid/#fragment") == nil)
        let remote = try #require(OCMCPRemote(name: " sample ", address: "https://fixture.invalid/mcp?read_only=true"))
        #expect(remote.name == "sample" && remote.url.hasSuffix("?read_only=true"))

        let profile = OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound")
        let recap = try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "recap" })
        #expect(OCMCPRemote(name: "recap", address: "", preset: recap) == nil)
        #expect(OCMCPRemote(name: "recap", address: "   ", preset: recap) == nil)
        #expect(OCMCPRemote(name: "recap", address: "http://recap.example.org", preset: recap) == nil)
        #expect(OCMCPRemote(name: "recap", address: "https://user:secret@recap.example.org", preset: recap) == nil)
        #expect(OCMCPRemote(name: "recap", address: "https://recap.example.org/#fragment", preset: recap) == nil)
        let base = try #require(OCMCPRemote(name: "recap", address: "https://recap.example.org", preset: recap))
        #expect(base.url == "https://recap.example.org/mcp")
        let root = try #require(OCMCPRemote(name: "recap", address: "https://recap.example.org/", preset: recap))
        #expect(root.url == "https://recap.example.org/mcp")
        let full = try #require(OCMCPRemote(name: "recap", address: "https://recap.example.org/mcp", preset: recap))
        #expect(full.url == "https://recap.example.org/mcp")
        let nested = try #require(OCMCPRemote(name: "recap", address: "https://recap.example.org/hosted", preset: recap))
        #expect(nested.url == "https://recap.example.org/hosted")
        let upper = try #require(OCMCPRemote(name: "recap", address: "HTTPS://recap.example.org", preset: recap))
        #expect(upper.url == "https://recap.example.org/mcp")
    }

    @Test func graphbanAcceptsItsLocalHTTPAddressAndOptionalAPIKey() throws {
        let profile = OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound")
        let presets = OpenCodeMCPPreset.catalog(profile: profile)
        let graphban = try #require(presets.first { $0.id == "graphban" })
        let recap = try #require(presets.first { $0.id == "recap" })
        let local = try #require(OCMCPRemote(name: "graphban", address: "http://localhost:8000", preset: graphban))
        #expect(local.url == "http://localhost:8000/api/mcp")
        #expect(local.headers.isEmpty)
        let root = try #require(OCMCPRemote(name: "graphban", address: "https://board.example.org:8443/", preset: graphban))
        #expect(root.url == "https://board.example.org:8443/api/mcp")
        let full = try #require(OCMCPRemote(name: "graphban", address: "http://127.0.0.1:8000/api/mcp",
                                            preset: graphban, key: " gb_sk_fixture "))
        #expect(full.url == "http://127.0.0.1:8000/api/mcp")
        #expect(full.headers == ["X-API-Key": "gb_sk_fixture"])
        #expect(OCMCPRemote(name: "graphban", address: "http://localhost:8000", preset: graphban,
                           key: "gb_sk_bad\nline") == nil)
        #expect(OCMCPRemote(name: "graphban", address: "https://graphban.example.com/api/mcp", preset: graphban) == nil)
        #expect(OCMCPRemote(name: "graphban", address: "http://user:secret@localhost:8000", preset: graphban) == nil)
        #expect(OCMCPRemote.isLocalHost("localhost") && OCMCPRemote.isLocalHost("127.0.0.1"))
        #expect(OCMCPRemote.isLocalHost("::1") && OCMCPRemote.isLocalHost("[::1]"))
        #expect(!OCMCPRemote.isLocalHost("graphban.example.com") && !OCMCPRemote.isLocalHost("192.168.1.5"))
        #expect(!OCMCPRemote.isLocalHost(nil))
        for host in ["localhost", "127.0.0.1", "127.8.9.10", "10.1.2.3", "172.16.0.1", "172.31.255.1",
                     "192.168.1.5", "169.254.1.2", "100.64.0.1", "100.127.255.1", "fd7a:115c:a1e0::1",
                     "fc00::1", "fdff::1", "::1", "fe80::1", "febf::1", "box.local", "board.tail1.ts.net",
                     "machine.tailscale.net", "graphban"] {
            #expect(OCMCPRemote.allowsPlainHTTP(host))
        }
        for host in ["example.org", "8.8.8.8", "172.32.0.1", "100.128.0.1", "192.169.1.1", "2001:db8::1",
                     "134744072", "2130706433", "0x08080808", "0x7f000001", "010.8.8.8", "0127.0.0.1",
                     "127.1", "0177.0.0.1", "fc::1", "fd::1", "fc1:2::1", "fe8::1", nil] {
            #expect(!OCMCPRemote.allowsPlainHTTP(host))
        }
        // Plain http is limited to this computer, private network and Tailscale addresses.
        #expect(OCMCPRemote(name: "graphban", address: "http://192.168.1.5:8000", preset: graphban)?.url
            == "http://192.168.1.5:8000/api/mcp")
        #expect(OCMCPRemote(name: "graphban", address: "http://box.tail1.ts.net:8000", preset: graphban) != nil)
        #expect(OCMCPRemote(name: "graphban", address: "http://graphban.example.com", preset: graphban) == nil)
        #expect(OCMCPRemote(name: "graphban", address: "http://8.8.8.8:8000", preset: graphban) == nil)
        #expect(OCMCPRemote(name: "graphban", address: "http://134744072:8000", preset: graphban) == nil)
        #expect(OCMCPRemote(name: "graphban", address: "http://010.8.8.8:8000", preset: graphban) == nil)
        #expect(OCMCPRemote(name: "graphban", address: "http://[fc::1]:8000", preset: graphban) == nil)
        // Other presets keep their HTTPS requirement and never put a key in a header.
        #expect(OCMCPRemote(name: "recap", address: "http://recap.example.org", preset: recap) == nil)
        #expect(OCMCPRemote(name: "sample", address: "http://fixture.invalid", preset: nil) == nil)
        // A connection someone named graphban shows our preset, but its name alone unlocks neither HTTP nor a key header.
        let named = OCConfiguredMCP(name: "graphban", scope: .global,
                                    value: ["type": "remote", "url": "https://elsewhere.example/mcp"], removal: nil)
        #expect(named.displayPreset?.id == "graphban")
        #expect(OCMCPRemote(name: "graphban", address: "http://elsewhere.example/mcp") == nil)
        let noPreset = try #require(OCMCPRemote(name: "graphban", address: "https://elsewhere.example/mcp",
                                                key: "gb_sk_fixture"))
        #expect(noPreset.headers.isEmpty)
        let recapRemote = try #require(OCMCPRemote(name: "recap", address: "https://recap.example.org",
                                                   preset: recap, key: "ignored"))
        #expect(recapRemote.headers.isEmpty)
        let configured = OCConfiguredMCP(name: "graphban", scope: .global,
                                         value: ["type": "remote", "url": .string("http://localhost:8000/api/mcp"),
                                                 "headers": ["X-API-Key": .string("gb_sk_fixture")]], removal: nil)
        #expect(configured.authorization == "API key header")
        #expect(configured.displayPreset?.id == "graphban")
        #expect(configured.verifiedPreset == nil)
    }

    @Test func addingGraphbanExplainsRefusedKeysAndUnreachableServers() throws {
        let profile = OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound")
        let preset = try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "graphban" })
        let remote = try #require(OCMCPRemote(name: "graphban", address: "http://localhost:8000", preset: preset))
        let keyed = try #require(OCMCPRemote(name: "graphban", address: "http://localhost:8000",
                                             preset: preset, key: "gb_sk_fixture"))
        let refused = try OCMCPServer(["name": "graphban", "status": ["status": "needs_auth", "error": "Unauthorized"]])
        #expect(OCConnectionAddCheck.result(remote: remote, server: refused) == .needsSignIn)
        #expect(OCConnectionAddCheck.result(remote: keyed, server: refused) == .keyRefused)
        let keyMessage = try #require(OCConnectionAddCheck.message(.keyRefused, preset: preset, remote: keyed))
        #expect(keyMessage.contains("Graphban") && keyMessage.contains("API key"))
        #expect(keyMessage.localizedCaseInsensitiveContains("still active"))

        let off = try OCMCPServer(["name": "graphban",
                                   "status": ["status": "failed",
                                              "error": "Version negotiation probe failed: ECONNREFUSED: Unable to connect."]])
        #expect(OCConnectionAddCheck.result(remote: keyed, server: off) == .unreachable("localhost"))
        let offMessage = try #require(OCConnectionAddCheck.message(.unreachable("localhost"), preset: preset, remote: keyed))
        #expect(offMessage.contains("couldn’t reach Graphban at localhost"))
        #expect(offMessage.contains("running on the computer running OpenCode"))

        let wrongPath = try OCMCPServer(["name": "graphban", "status": ["status": "failed", "error": "HTTP 404"]])
        #expect(OCConnectionAddCheck.result(remote: keyed, server: wrongPath) == .notMCP("localhost"))
        let pathMessage = try #require(OCConnectionAddCheck.message(.notMCP("localhost"), preset: preset, remote: keyed))
        #expect(pathMessage.contains("https://graphban.example.com/api/mcp"))

        let certificate = try OCMCPServer(["name": "graphban",
                                           "status": ["status": "failed", "error": "self-signed certificate"]])
        #expect(OCConnectionAddCheck.result(remote: remote, server: certificate) == .untrustedCertificate("localhost"))
        let connected = try OCMCPServer(["name": "graphban", "status": ["status": "connected"]])
        #expect(OCConnectionAddCheck.result(remote: keyed, server: connected) == .connected)
        #expect(OCConnectionAddCheck.message(.connected, preset: preset, remote: keyed) == nil)
        #expect(OCConnectionAddCheck.result(remote: keyed, server: nil) == .pending)
        let pending = try OCMCPServer(["name": "graphban", "status": ["status": "pending"]])
        #expect(OCConnectionAddCheck.result(remote: keyed, server: pending) == .pending)
    }

    @Test func publicRecapUsesOnlyTheUsersHTTPSAddress() async throws {
        let profile = OCBuildProfile(info: [:], bundleIdentifier: "org.example.unbound")
        let recap = try #require(OpenCodeMCPPreset.catalog(profile: profile).first { $0.id == "recap" })
        #expect(recap.requiresAddress && recap.editableAddress)
        #expect(recap.address == "https://recap.example.com/mcp")
        #expect(recap.documentation == nil)
        let generic = try #require(OCMCPRemote(name: "ReCaP", address: "https://recap.example.org/"))
        #expect(generic.url == "https://recap.example.org/")
        #expect(OCConnections.addHeading(for: generic, original: nil).title == "Add a connection")

        let empty = OCConnections.addHeading(for: nil, original: recap)
        #expect(empty.title == "Connect Recap" && empty.changedAddress == nil)

        let remote = try #require(OCMCPRemote(name: "recap", address: "https://recap.example.org", preset: recap))
        #expect(remote.url == "https://recap.example.org/mcp")
        let heading = OCConnections.addHeading(for: remote, original: recap)
        #expect(heading.title == "Connect Recap" && heading.changedAddress == remote.url)

        let recorded = try #require(OCMCPRemote(name: "fixture-service", address: "https://recap.example.org", preset: recap))
        let inventory = try fixture()
        try await inventory.addForRuntime(recorded)
        #expect(OCConnectionProtocol.wire.read { $0.addedConfig?["url"].string } == "https://recap.example.org/mcp")

        let unverified = try #require(OCMCPRemote(name: "recap", address: "https://recap-fixture.invalid/mcp", preset: recap))
        let server = try OCMCPServer([
            "name": "recap",
            "title": "recap",
            "integrationID": "mcp:recap",
            "status": ["status": "needs_auth"],
        ])
        let signIn = try #require(OCConnectionSignIn(server: server, remote: unverified))
        #expect(signIn == OCConnectionSignIn(id: "mcp:recap", serviceName: "recap", verifiedLogo: nil,
                                           endpointHost: "recap-fixture.invalid"))

        let saved = OCConfiguredMCP(name: "recap", scope: .project,
                                    value: ["type": "remote", "url": "https://recap-fixture.invalid/"], removal: nil)
        #expect(saved.verifiedPreset == nil)
        #expect(saved.remoteURL == "https://recap-fixture.invalid/")
        #expect(saved.endpointHost == "recap-fixture.invalid")
    }

    @Test func presetHeadingAndCollapsedAddressFollowTheSubmittedDestination() throws {
        let figma = try #require(OpenCodeMCPPreset.all.first { $0.id == "figma" })
        let unchanged = try #require(OCMCPRemote(name: "figma", address: " \(figma.address) "))
        let original = OCConnections.addHeading(for: unchanged, original: figma)
        #expect(original.title == "Connect Figma" && original.changedAddress == nil)

        let custom = try #require(OCMCPRemote(name: "figma", address: "https://fixture.invalid/other?read_only=true"))
        let edited = OCConnections.addHeading(for: custom, original: figma)
        #expect(edited.title == "Add a connection" && edited.changedAddress == custom.url)

        let airtable = try #require(OCMCPRemote(name: "figma", address: "https://mcp.airtable.com/mcp"))
        let anotherPreset = OCConnections.addHeading(for: airtable, original: figma)
        #expect(anotherPreset.title == "Connect Airtable" && anotherPreset.changedAddress == airtable.url)
    }

    @Test func automaticSignInResolvesVerifiedPresetFromAddedRemote() throws {
        let verifiedRemote = try #require(OCMCPRemote(name: "figma", address: "https://mcp.figma.com/mcp"))
        let server = try OCMCPServer([
            "name": "figma",
            "title": "figma",
            "integrationID": "mcp:figma",
            "status": ["status": "needs_auth"],
        ])
        let request = try #require(OCConnectionSignIn(server: server, remote: verifiedRemote))
        #expect(request == OCConnectionSignIn(id: "mcp:figma", serviceName: "Figma", verifiedLogo: "figma",
                                            endpointHost: "mcp.figma.com"))

        let customRemote = try #require(OCMCPRemote(name: "custom", address: "https://custom.invalid/mcp"))
        let customServer = try OCMCPServer([
            "name": "custom",
            "title": "Custom Server",
            "integrationID": "mcp:custom",
            "status": ["status": "needs_auth"],
        ])
        let customRequest = try #require(OCConnectionSignIn(server: customServer, remote: customRemote))
        #expect(customRequest == OCConnectionSignIn(id: "mcp:custom", serviceName: "Custom Server", verifiedLogo: nil,
                                                  endpointHost: "custom.invalid"))

        let connected = try OCMCPServer([
            "name": "figma",
            "title": "figma",
            "integrationID": "mcp:figma",
            "status": ["status": "connected"],
        ])
        #expect(OCConnectionSignIn(server: connected, remote: verifiedRemote) == nil)
    }

    @Test func automaticSignInStopsWaitingForASlowInventoryRead() async throws {
        let remote = try #require(OCMCPRemote(name: "figma", address: "https://mcp.figma.com/mcp"))
        let server = try OCMCPServer(["name": "figma", "integrationID": "mcp:figma", "status": ["status": "needs_auth"]])

        let quick = await OCConnectionSignIn.lookup(for: remote) { [server] }
        #expect(quick?.id == "mcp:figma")
        let slow = await OCConnectionSignIn.lookup(for: remote, within: .milliseconds(20)) {
            try await Task.sleep(for: .seconds(1))
            return [server]
        }
        #expect(slow == nil)
    }

    @Test @MainActor func aFailedInstructionsReadStillPublishesTheNewSkillDetails() async throws {
        let inventory = try fixture()
        defer { inventory.api.transport.retire() }
        OCConnectionProtocol.wire.withLock { $0.skillContent = .null }
        let opened = try OCConnectionSkill(["id": "release-notes", "name": "Old", "content": "Old instructions"])
        var displayed = opened
        await #expect(throws: OCError.self) {
            try await opened.refresh(in: inventory) { displayed = $0 }
        }
        #expect(displayed.path == "/fixture/skill/SKILL.md")
        #expect(displayed.summary.description == "Check the release notes.")
        #expect(displayed.content == nil)
    }

    private func fixture() throws -> OCConnectionInventory {
        OCConnectionProtocol.wire.withLock { $0 = .init() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCConnectionProtocol.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: configuration))
        return OCConnectionInventory(api: api, directory: OCConnectionProtocol.directory)
    }
}

private final class OCConnectionProtocol: URLProtocol {
    struct Wire: Sendable {
        var state: String?
        var writes: [String] = []
        var addedConfig: OCValue?
        var configAvailable = false
        var skillContent: OCValue = "Temporary text."
        var driveReply: (Int, OCValue)? = (200, ["output": ["state": "connected"]])
    }

    static let directory = "/fixture/Projects/Catalog + proof"
    private static let configDirectory = "/fixture/.config/opencode"
    static let wire = Mutex(Wire())

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let payload: OCValue
        let status: Int
        guard let url = request.url, let method = request.httpMethod,
              url.host == "fixture.invalid", request.value(forHTTPHeaderField: "Authorization") != nil else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let expected: [URLQueryItem] = switch url.path {
        case "/api/config": []
        case "/api/fs/read/opencode.jsonc": [.init(name: "location[directory]", value: Self.configDirectory)]
        default: [.init(name: "location[directory]", value: Self.directory)]
        }
        guard (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []) == expected else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        switch (method, url.path) {
        case ("GET", "/api/config"):
            payload = [["type": "document", "path": .string(Self.configDirectory + "/opencode.jsonc")]]
            status = Self.wire.withLock { $0.configAvailable ? 200 : 503 }
        case ("GET", "/api/fs/read/opencode.jsonc"):
            payload = ["websearch": true]
            status = 200
        case ("GET", "/api/mcp"):
            let data: [OCValue] = Self.wire.withLock { current in
                guard let state = current.state else { return [] }
                return [["name": "fixture-service", "status": ["status": .string(state)]]]
            }
            payload = wrap(data)
            status = 200
        case ("POST", "/api/rpc/unbound.drive/status"):
            guard let reply = Self.wire.withLock({ $0.driveReply }) else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            status = reply.0
            payload = reply.1
        case ("GET", "/api/mcp/resource"):
            payload = [
                "location": ["directory": .string(Self.directory)],
                "data": [
                    "resources": [
                        ["server": "fixture-service", "name": "Fixture resource", "uri": "example://resource",
                         "description": "Read the fixture.", "mimeType": "text/plain"],
                        ["server": "other", "name": "Other project resource", "uri": "example://other"],
                    ],
                    "templates": [["server": "fixture-service", "name": "Fixture template", "uriTemplate": "example://{name}"]],
                ],
            ]
            status = 200
        case ("GET", "/api/skill"):
            let content = Self.wire.withLock { $0.skillContent }
            payload = wrap([["id": "release-notes", "name": "release-notes", "description": "Check the release notes.",
                             "path": "/fixture/skill/SKILL.md", "content": content]])
            status = 200
        case ("GET", "/api/experimental/skill/release-notes/file/SKILL.md"):
            payload = .null
            status = 503
        case ("PUT", "/api/experimental/mcp/fixture-service"):
            let body = readBody()
            Self.wire.withLock {
                $0.writes.append(method + " " + url.path)
                $0.addedConfig = body?["config"]
                $0.state = "failed"
            }
            payload = .null
            status = 204
        case ("POST", "/api/experimental/mcp/fixture-service/connect"),
             ("POST", "/api/experimental/mcp/fixture-service/disconnect"),
             ("DELETE", "/api/experimental/mcp/fixture-service"):
            Self.wire.withLock {
                $0.writes.append(method + " " + url.path)
                $0.state = method == "DELETE" ? nil : url.lastPathComponent == "connect" ? "connected" : "disabled"
            }
            payload = .null
            status = 204
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if (status == 200 || status == 400), let data = try? JSONEncoder().encode(payload) {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    private func wrap(_ data: [OCValue]) -> OCValue {
        ["data": .array(data), "location": ["directory": .string(Self.directory)]]
    }

    private func readBody() -> OCValue? {
        if let bytes = request.httpBody { return try? JSONDecoder().decode(OCValue.self, from: bytes) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONDecoder().decode(OCValue.self, from: bytes)
    }
}

private extension Mutex where Value == OCConnectionProtocol.Wire {
    func read<T>(_ body: (Value) -> T) -> T { withLock { body($0) } }
}

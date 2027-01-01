import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

@Test func nativeModelAndConfigurationReferencesUseTheirOwnShapes() throws {
    let text: OCValue = "fixture/provider/model#medium"
    let reference = try #require(OCModelReference(configured: text))
    #expect(reference.providerID == "fixture")
    #expect(reference.modelID == "provider/model")
    #expect(reference.variant == "medium")
    #expect(reference.native == ["providerID": "fixture", "id": "provider/model", "variant": "medium"])
    let object: OCValue = ["model": "provider/model"]
    #expect(reference.configured(preserving: object) == ["providerID": "fixture", "model": "provider/model", "variant": "medium"])
    #expect(reference.configured(preserving: text) == text)
    #expect(reference.withVariant("default").native["variant"] == .null)
    #expect(OCModelReference(configured: "fixture/model#two#variants") == nil)
}

@Test func onlyEnabledNativeModelsOfferReportedEffortOptions() throws {
    let info: OCValue = ["providerID": "fixture", "id": "model", "enabled": true, "variants": [
        ["id": "default"], ["id": "medium"], ["id": "medium"], ["id": "high"]
    ]]
    let option = try #require(OCModelOption(native: info))
    #expect(option.variants == ["medium", "high"])
    #expect(option.allows(option.reference.withVariant("medium")))
    #expect(!option.allows(option.reference.withVariant("extra")))
    #expect(OCModelOption(native: ["providerID": "fixture", "id": "model", "enabled": false]) == nil)
}

@Test func nativeDefaultNameDoesNotRequireTheModelInventory() throws {
    let nativeDefault = try #require(OCModelDefault(native: [
        "providerID": "project-only", "id": "first", "name": "Project model"
    ]))
    let catalog = OCModelCatalog(models: [], agents: [], nativeDefault: nativeDefault)
    #expect(catalog.defaultModel?.key == "project-only/first")
    #expect(catalog.displayName(nativeDefault.reference) == "Project model")
    #expect(nativeDefault.displayName == "Project model")
    #expect(OCModelDefault(native: ["providerID": "fixture", "id": "unnamed"])?.displayName == "unnamed · fixture")
    #expect(OCModelDefault(native: .null) == nil)
}

@Test func newChatPickerWaitsForTheCurrentAutomaticModel() throws {
    let old = try #require(OCModelDefault(native: ["providerID": "fixture", "id": "first"]))
    let latest = try #require(OCModelDefault(native: ["providerID": "fixture", "id": "second"]))
    let preferences = OCModelPreferences(
        file: OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil), configured: [:],
        global: OCModelCatalog(models: [], agents: [], nativeDefault: old), channelDefault: nil
    )

    let pending = OCModelSettings.newChatPickerDefault(in: preferences, read: nil)
    #expect(pending.loading && pending.model == nil)
    let fresh = OCModelSettings.newChatPickerDefault(in: preferences, read: .success(latest))
    #expect(!fresh.loading && fresh.model == latest)
    let empty = OCModelSettings.newChatPickerDefault(in: preferences, read: .success(nil))
    #expect(!empty.loading && empty.model == nil)
    let failed = OCModelSettings.newChatPickerDefault(in: preferences, read: .failure(OCError("Connection lost.")))
    #expect(!failed.loading && failed.model == nil && failed.error == "Connection lost.")
}

@Test func inheritedEffortNoOpAndStaleEffortResetUseNativeOptions() throws {
    let available = try #require(OCModelOption(native: [
        "providerID": "fixture", "id": "model", "enabled": true, "variants": [["id": "medium"]]
    ]))
    let inherited = available.reference
    #expect(available.effortChoices(for: inherited) == ["medium"])
    #expect(available.changingEffort(nil, of: inherited) == nil)
    #expect(available.changingEffort("default", of: inherited) == nil)
    #expect(available.changingEffort("medium", of: inherited) == inherited.withVariant("medium"))

    let variantless = try #require(OCModelOption(native: ["providerID": "fixture", "id": "model", "enabled": true]))
    let stale = inherited.withVariant("high")
    #expect(variantless.effortChoices(for: inherited) == nil)
    #expect(variantless.effortChoices(for: stale) == [])
    #expect(variantless.changingEffort(nil, of: stale) == inherited)
    #expect(variantless.changingEffort("medium", of: stale) == nil)
}

@Test func anEffortIsRememberedForItsModelAndKeepsOtherMetadata() throws {
    let session = try OCSession(raw: ["id": "root", "metadata": [
        "other": true, "unbound.modelEfforts": ["fixture/other": "low"]
    ]])
    let option = try #require(OCModelOption(native: [
        "providerID": "fixture", "id": "model", "enabled": true, "variants": [["id": "medium"], ["id": "high"]]
    ]))
    #expect(option.remembering(session.modelEfforts) == option.reference)
    let written = session.metadata(remembering: option.reference.withVariant("high"))
    #expect(written["other"] == true)
    let saved = try OCSession(raw: ["id": "root", "metadata": written])
    #expect(saved.modelEfforts == ["fixture/other": "low", "fixture/model": "high"])
    #expect(option.remembering(saved.modelEfforts).variant == "high")
    #expect(option.remembering(["fixture/model": "retired"]) == option.reference)
    #expect(try OCSession(raw: ["id": "root", "metadata": saved.metadata(remembering: option.reference)]).modelEfforts
        == ["fixture/other": "low"])
}

@Test func onlyStoredModelOverridesAreListedForUnavailableAgents() throws {
    let build = try #require(OCModelAgent(native: ["id": "build", "mode": "primary"]))
    let preferences = OCModelPreferences(
        file: OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil),
        configured: ["agents": [
            "build": ["model": "fixture/model"],
            "disabled": ["disabled": true, "model": "fixture/model"],
            "with-description": ["description": "Keep existing role settings"]
        ]],
        global: OCModelCatalog(models: [], agents: [build], nativeDefault: nil),
        channelDefault: nil
    )
    #expect(preferences.unavailableRoleOverrides == ["disabled"])
}

@Test func anAgentWithItsOwnModelDecidesForNewChats() throws {
    let sol = try #require(OCModelOption(native: ["providerID": "fixture", "id": "sol", "enabled": true]))
    let build = try #require(OCModelAgent(native: [
        "id": "build", "mode": "primary", "model": ["providerID": "fixture", "id": "sol"]
    ]))
    let plain = try #require(OCModelAgent(native: ["id": "build", "mode": "primary"]))
    func deciding(_ agent: OCModelAgent, models: [OCModelOption], configured: OCValue = [:]) -> String? {
        OCModelPreferences(file: OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil),
                           configured: configured,
                           global: OCModelCatalog(models: models, agents: [agent], nativeDefault: nil),
                           channelDefault: nil).agentDecidingNewChats?.id
    }
    #expect(deciding(build, models: [sol]) == "build")
    #expect(deciding(build, models: [sol], configured: ["model": "fixture/astra"]) == "build")
    #expect(deciding(build, models: [sol], configured: ["model": "fixture/sol"]) == nil)
    // Picking another default would change nothing here, because the agent keeps its own.
    #expect(deciding(build, models: [sol], configured: [
        "model": "fixture/sol", "agents": ["build": ["model": "fixture/sol"]]
    ]) == "build")
    #expect(deciding(build, models: []) == nil)
    #expect(deciding(plain, models: [sol]) == nil)

    let plan = try #require(OCModelAgent(native: [
        "id": "plan", "mode": "primary", "model": ["providerID": "fixture", "id": "sol"]
    ]))
    let preferences = OCModelPreferences(file: .init(directory: "/fixture", name: "opencode.jsonc", original: nil),
        configured: ["model": "fixture/sol", "default_agent": "build"],
        global: .init(models: [sol], agents: [build, plan], nativeDefault: nil), channelDefault: nil)
    // A newly selected starting agent is not an override just because the native list reports its inherited model.
    #expect(preferences.agentDecidingNewChats(starting: plan, model: plan.model) == nil)
    #expect(preferences.agentDecidingNewChats(starting: plan, model: plan.model, hasOverride: true)?.id == "plan")
}

private let modelFixtureKey = "OC_DIRECT_MODEL_FIXTURE"
private let catalogFixtureKey = "OC_DIRECT_CATALOG_FIXTURE"

private struct StockModelFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
    let siblingDirectory: String
    let exerciseUnavailableSelections: Bool?
}

private func requireModelFixture(_ condition: Bool, _ message: String) throws {
    if !condition { throw OCError(message) }
}

private func awaitModelFixture<T: Sendable>(_ message: String, read: () async throws -> T?) async throws -> T {
    let clock = ContinuousClock()
    let end = clock.now.advanced(by: .seconds(15))
    while clock.now < end {
        if let result = try await read() { return result }
        try await clock.sleep(for: .milliseconds(70))
    }
    throw OCError(message)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[catalogFixtureKey] != nil))
@MainActor func directStockColdCatalogEvents() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[catalogFixtureKey])
    let fixture = try JSONDecoder().decode(StockModelFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    let url = try #require(URL(string: "http://127.0.0.1:\(fixture.port)"))
    let api = try await OCAPI(baseURL: url, token: OCAPI.redeem(fixture.pairingCode, at: url))
    let workspace = OCWorkspace(api: api, profile: "fixture-" + UUID().uuidString)
    let events = Task { await workspace.follow() }
    defer { events.cancel(); workspace.deactivate() }
    let changes = workspace.catalogs
    let directory = fixture.directory
    func waitForEvent(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(12))
        while !condition() {
            guard clock.now < deadline else { throw OCError("OpenCode did not announce the catalog change.") }
            try await clock.sleep(for: .milliseconds(25))
        }
    }
    try await waitForEvent { changes.revision(.models, in: directory) > 0 }
    let initial = changes.revision(.models, in: directory)
    // Wake a directory the server hasn't seen. Wait on app state only. No API polling.
    let models = OCModelClient(api: api)
    _ = try await models.catalog(directory: directory)
    try await waitForEvent {
        OCCatalogChanges.Screen.directoryScreens.allSatisfy { changes.revision($0, in: directory) > initial }
    }
    #expect(changes.revision(.models, in: fixture.siblingDirectory) == initial)
    let loaded = try await models.catalog(directory: directory)
    #expect(loaded.defaultModel?.key == "omlx/first")
    #expect(loaded.agents.contains { $0.id == "general" })
    let servers = try await OCConnectionInventory(api: api, directory: directory).mcpServers()
    #expect(servers.contains { $0.name == "fixture-docs" })
    let commands = try await api.get("/api/command", query: OCAPI.location(directory))
    #expect(commands["data"].array.contains { $0["name"] == "cold-check" })
    #expect(!(try await OCPluginSnapshot.read(api, directory: directory)).rows.isEmpty)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[modelFixtureKey] != nil))
func directStockModelAndRoleWrites() async throws {
    guard let manifest = ProcessInfo.processInfo.environment[modelFixtureKey] else {
        throw OCError("The isolated model fixture descriptor is unavailable.")
    }
    let fixture = try JSONDecoder().decode(StockModelFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    guard (1...65535).contains(fixture.port), let url = URL(string: "http://127.0.0.1:\(fixture.port)") else {
        throw OCError("The isolated model fixture address is unavailable.")
    }
    let token = try await OCAPI.redeem(fixture.pairingCode, at: url)
    let api = try OCAPI(baseURL: url, token: token)
    let version = try await api.get("/api/info")["version"].string
    try requireModelFixture(version == "2.6.6", "Expected the pinned stock model fixture.")
    let client = OCModelClient(api: api)
    let sessions = OCSessionClient(api: api)
    // A volume can miss a file notification. Exercise the explicit /reload
    // action on this disposable server, never repeat the write. The tests below
    // still require the configured value and the actual model used by OpenCode.
    func save(_ action: () async throws -> OCFile) async throws -> OCFile {
        do { return try await action() }
        catch is OCConfigurationPending {
            let config = OCGlobalConfig(api: api)
            let written = try await config.file()
            try await config.reload()
            try requireModelFixture(try await config.file() == written, "Reload changed the saved document.")
            return written
        }
    }
    let first = OCModelReference(providerID: "omlx", modelID: "first")
    let second = OCModelReference(providerID: "omlx", modelID: "second")
    let siblingModel = OCModelReference(providerID: "project-only", modelID: "first")
    let settings = try await awaitModelFixture("The stock model inventory did not settle.") {
        let result = try await client.preferences(directory: fixture.directory)
        return result.global.option(second) != nil && result.effectiveModel == first ? result : nil
    }
    try requireModelFixture(OCModelReference(configured: settings.configured["model"]) == first.withVariant("medium"),
                            "The structured configured default was not preserved.")
    try requireModelFixture(settings.global.agents.contains { $0.id == "general" && $0.mode == "subagent" },
                            "The native role inventory omitted a stock subagent.")
    try requireModelFixture(settings.global.option(siblingModel) == nil, "A sibling model leaked into the global inventory.")
    let siblingSettings = try await awaitModelFixture("The sibling's native model did not load.") {
        let scoped = try await client.preferences(directory: fixture.siblingDirectory)
        return scoped.effectiveModel == siblingModel ? scoped : nil
    }
    #expect(siblingSettings.global.defaultModel == first)
    #expect(siblingSettings.global.nativeDefault?.displayName == "first")
    #expect(siblingSettings.channelDefault?.displayName == "first")
    let mainOnly = try await client.preferences()
    #expect(mainOnly.effectiveModel == first)
    #expect(mainOnly.global.option(siblingModel) == nil)
    #expect(mainOnly.newChatName == "first")
    if fixture.exerciseUnavailableSelections == true {
        let project = try await client.projectPreferences(directory: fixture.directory)
        let reviewer = try #require(project.projectWorkerChoices.first { $0.id == "code-review" })
        #expect(reviewer.title == "Code review")
        #expect(!mainOnly.global.agents.contains { $0.id == reviewer.id })
        let sibling = try await client.catalog(directory: fixture.siblingDirectory, includingProviderNames: false)
        #expect(!sibling.agents.contains { $0.id == reviewer.id })
        let saved: OCFile
        do {
            saved = try await client.setRoleModel(second, agent: reviewer.id, file: project.file)
        } catch let pending as OCConfigurationPending {
            saved = try #require(pending.savedFile)
            try await OCGlobalConfig(api: api).reload()
        }
        let agents = try saved.document.value["agents"]
        #expect(OCModelReference(configured: agents["code-review"]["model"]) == second)
        #expect(agents["Code review"] == .null)
    }

    let unpinned = try await sessions.create(directory: fixture.directory)
    try await sessions.send(unpinned.id, messageID: OCSessionClient.newMessageID(), text: "Run the synthetic global fallback.")
    let baseline = try await awaitModelFixture("The stock global fallback did not reply.") {
        try await sessions.history(unpinned.id).rows.first { $0.type == "assistant" && $0.finish == "stop" }
    }
    try requireModelFixture(OCModelReference(native: baseline.raw["model"]) == first,
                            "Stock applied a configured global variant to its fallback unexpectedly.")

    var source = settings.file
    if fixture.exerciseUnavailableSelections == true {
        let retired = "retired-fixture"
        #expect(settings.unavailableRoleOverrides == [retired])
        await #expect(throws: OCError.self) {
            try await client.setRoleModel(first, agent: retired, file: settings.file)
        }
        source = try await save { try await client.setRoleModel(nil, agent: retired, file: settings.file) }
        let savedRole = try source.document.value["agents"][retired]
        #expect(savedRole.object["model"] == nil)
        #expect(savedRole["disabled"] == true && savedRole["description"] == "Keep this fixture description")
        #expect(try source.document.value["model"] == settings.configured["model"])
    }

    let written = try await save { try await client.setGlobalModel(second, file: source) }
    let raw = try written.document.value
    try requireModelFixture(raw["model"]["model"].string == second.modelID && raw["share"] == settings.configured["share"],
                            "The stock global edit rewrote an unrelated configuration value.")
    try requireModelFixture(written.original.map { String(decoding: $0, as: UTF8.self).hasPrefix("// Keep this fixture comment") } == true,
                            "The stock global edit removed the JSONC comment.")
    _ = try await awaitModelFixture("The native default did not reflect its saved configuration.") {
        let effective = try await client.defaultModel(directory: fixture.directory)
        return effective == second ? effective : nil
    }
    let untouched = try await client.defaultModel(directory: fixture.siblingDirectory)
    try requireModelFixture(untouched == siblingModel, "The global model write replaced the sibling's override.")

    let role = try await save { try await client.setRoleModel(first.withVariant("medium"), agent: "build", file: written) }
    let configured = try await save { try await client.setDefaultAgent("build", file: role) }
    try requireModelFixture(try configured.document.value["default_agent"].string == "build", "The default agent did not read back.")
    _ = try await awaitModelFixture("The native agent did not read its configured effort.") {
        let inventory = try await client.catalog(directory: fixture.directory)
        return inventory.agents.first { $0.id == "build" && $0.model == first.withVariant("medium") }
    }
    let roleSession = try await sessions.create(directory: fixture.directory)
    try await sessions.send(roleSession.id, messageID: OCSessionClient.newMessageID(), text: "Run the synthetic role model.")
    let roleReply = try await awaitModelFixture("The configured stock agent did not reply.") {
        try await sessions.history(roleSession.id).rows.first { $0.type == "assistant" && $0.finish == "stop" }
    }
    try requireModelFixture(OCModelReference(native: roleReply.raw["model"]) == first.withVariant("medium"),
                            "The stock agent did not use its configured effort.")

    let fresh = try await sessions.create(directory: fixture.directory)
    let pinned = try await client.setSessionModel(second.withVariant("medium"), session: fresh)
    let reswitched = try await client.setSessionAgent("plan", session: pinned)
    try requireModelFixture(reswitched.agent == "plan" && OCModelReference(native: reswitched.model) == second.withVariant("medium"),
                            "Changing a stock session's role also changed its model.")
    do {
        _ = try await client.setSessionModel(first, session: pinned)
        throw OCError("A stale session read overwrote a changed agent.")
    } catch let error as OCError where error.status == 409 {
        let current = try await sessions.session(fresh.id)
        try requireModelFixture(current.agent == "plan" && OCModelReference(native: current.model) == second.withVariant("medium"),
                                "A stale model write changed the confirmed session.")
    }
    let defaultEffort = try await client.setSessionModel(second, session: reswitched)
    try requireModelFixture(OCModelReference(native: defaultEffort.model) == second,
                            "The stock session did not restore native default effort.")

    // The already-used session inherits the project agent. An agent with no model
    // of its own can keep the model from the previous turn on this stock release.
    let project = try await client.projectPreferences(directory: fixture.directory)
    let projectFile: OCFile
    do {
        projectFile = try await client.setDefaultAgent("plan", file: project.file)
    } catch let pending as OCConfigurationPending {
        projectFile = try #require(pending.savedFile)
        try await OCGlobalConfig(api: api).reload()
    }
    #expect(try projectFile.document.value["default_agent"] == "plan")
    let changedProject = try await awaitModelFixture("The project did not report Plan as its default agent.") {
        let updated = try await client.projectPreferences(directory: fixture.directory)
        return updated.projectAgent?.id == "plan" ? updated : nil
    }
    #expect(changedProject.main?.catalog.defaultAgent?.id == "build")
    #expect(changedProject.projectChoice == second)
    let inherited = try await sessions.session(roleSession.id)
    #expect(inherited.agent == nil)
    #expect(OCModelReference(native: inherited.model) == nil)
    try await sessions.send(inherited.id, messageID: OCSessionClient.newMessageID(), text: "Check the changed project agent.")
    let afterChange = try await awaitModelFixture("The existing chat did not reply with the new project agent.") {
        try await sessions.history(inherited.id).rows.first {
            $0.type == "assistant" && $0.finish == "stop" && $0.id != roleReply.id
        }
    }
    #expect(afterChange.raw["agent"] == "plan")
    #expect(OCModelReference(native: afterChange.raw["model"]) == first.withVariant("medium"))

    do {
        _ = try await client.setProjectModel(second, agent: "plan", file: changedProject.file)
    } catch is OCConfigurationPending {
        try await OCGlobalConfig(api: api).reload()
    }
    _ = try await awaitModelFixture("The project agent did not report its saved model.") {
        let updated = try await client.projectPreferences(directory: fixture.directory)
        return updated.projectAgent?.model == second ? updated : nil
    }
    try await sessions.send(inherited.id, messageID: OCSessionClient.newMessageID(), text: "Check the project agent's own model.")
    let onOwnModel = try await awaitModelFixture("The inherited chat did not reply with the project agent's own model.") {
        try await sessions.history(inherited.id).rows.first {
            $0.type == "assistant" && $0.finish == "stop" && $0.id != roleReply.id && $0.id != afterChange.id
        }
    }
    #expect(onOwnModel.raw["agent"] == "plan")
    #expect(OCModelReference(native: onOwnModel.raw["model"]) == second)
    let stillInherited = try await sessions.session(inherited.id)
    #expect(stillInherited.agent == nil)
    #expect(OCModelReference(native: stillInherited.model) == nil)

    if fixture.exerciseUnavailableSelections == true {
        let variantless = OCModelReference(providerID: "omlx", modelID: "variantless")
        let catalog = try await client.catalog(directory: fixture.directory)
        let option = try #require(catalog.option(variantless))
        #expect(option.variants.isEmpty)
        let stale = variantless.withVariant("retired-effort")
        let restoredSession = try await sessions.create(directory: fixture.directory, model: stale.native)
        #expect(OCModelReference(native: restoredSession.model) == stale)
        let selection = try #require(option.changingEffort(nil, of: stale))
        let clearedSession = try await client.setSessionModel(selection, session: restoredSession)
        #expect(OCModelReference(native: clearedSession.model) == variantless)

        let staleRole = try await configured.edit(["agents", "build", "model"], value: "omlx/variantless#retired-effort", api: api)
        let readBack = try OCModelReference(configured: staleRole.document.value["agents"]["build"]["model"])
        #expect(readBack == stale)
        let clearedRole = try await save { try await client.setRoleModel(selection, agent: "build", file: staleRole) }
        #expect(try OCModelReference(configured: clearedRole.document.value["agents"]["build"]["model"]) == variantless)
    }
}

@Test func stockAgentsSayWhatTheyAreForAndTheOwnersWordsStay() throws {
    func purpose(_ id: String, _ text: String) throws -> String? {
        try #require(OCModelAgent(native: ["id": .string(id), "mode": "primary", "description": .string(text)])).purpose
    }
    let stock = "The default agent. Executes tools based on configured permissions."
    #expect(try purpose("build", stock) == "Writes and changes code")
    #expect(try purpose("build", "Only for the shop") == "Only for the shop")
    #expect(try purpose("review", stock) == stock)
    #expect(try purpose("designer", "Makes and checks artifacts and mockups, from a simple page to a working interactive tool.")
        == "Makes pages and mockups")
    #expect(try purpose("reviewer", "Independent read-only review of one finished, risky change by a different model than its builder.")
        == "Checks risky changes")
    #expect(try purpose("designer", "Makes my shop drawings.") == "Makes my shop drawings.")
    #expect(try purpose("reviewer", "Reviews the manuscript.") == "Reviews the manuscript.")
}

@Test func agentTitlesFormatOnlyAnIDAndDoNotChangeThePickerSelection() throws {
    let examples: [(String, String?, String)] = [
        ("code-review", "code-review", "Code review"), ("qa_check", nil, "Qa check"),
        ("bible", nil, "Bible"), ("designer", nil, "Designer"), ("reviewer", nil, "Reviewer"),
        ("code-review", " code_REVIEW ", " code_REVIEW "), ("build", "build bot", "build bot"),
    ]
    for (id, name, expected) in examples {
        var raw: OCValue = ["id": .string(id), "mode": "primary"]
        if let name { raw["name"] = .string(name) }
        let agent = try #require(OCModelAgent(native: raw))
        #expect(agent.displayTitle == expected)
        let catalog = OCModelCatalog(models: [], agents: [agent], nativeDefault: nil)
        let choice = try #require(OCSessionModelPicker.projectAgentMatch(in: catalog, task: false))
        #expect(choice.title == "Same as project (\(expected))")
        #expect(choice.id == id)
    }
}

@Test func aProjectModelAlsoReachesTheAgentThatStartsItsChats() throws {
    let model = OCModelReference(providerID: "fixture", modelID: "own", variant: "high")
    let source = Data("// Mine\n{\n  \"agents\": {\"general\": {\"model\": \"fixture/kept\"}}\n}\n".utf8)
    let set = try OCModelClient.projectModelEdit(model, agent: "build", document: OCJSONDocument(source))
    let saved = try OCJSONDocument(set)
    #expect(saved.value["model"] == "fixture/own#high")
    #expect(saved.value["agents"]["build"]["model"] == "fixture/own#high")
    #expect(saved.value["agents"]["general"]["model"] == "fixture/kept")
    #expect(String(decoding: set, as: UTF8.self).hasPrefix("// Mine"))

    let cleared = try OCJSONDocument(OCModelClient.projectModelEdit(nil, agent: "build", document: saved))
    #expect(cleared.value == ["agents": ["general": ["model": "fixture/kept"]]])
    // Clearing a project that never had a model must not touch another agent.
    #expect(try OCModelClient.projectModelEdit(nil, agent: "build", document: cleared) == cleared.bytes)

    let empty = try OCModelClient.projectModelEdit(model, agent: nil, document: OCJSONDocument(Data()))
    #expect(try OCJSONDocument(empty).value == ["model": "fixture/own#high"])
}

@Test func aProjectShowsWhatItHasAndWhatTheMainSettingsGiveIt() throws {
    func agents(_ model: OCValue) throws -> [OCModelAgent] {
        [try #require(OCModelAgent(native: ["id": "build", "mode": "primary", "model": model]))]
    }
    let shared = OCModelCatalog(models: [], agents: try agents(["providerID": "fixture", "id": "main"]), nativeDefault: nil)
    let main = OCModelPreferences.Main(directory: "/main", configured: [:], catalog: shared)
    let file = OCFile(directory: "/project", name: "opencode.jsonc", original: nil)
    let follows = OCModelPreferences(file: file, configured: [:], global: shared, channelDefault: nil, main: main)
    #expect(follows.projectModel == nil)
    #expect(follows.projectChoice?.modelID == "main" && follows.mainChoice?.modelID == "main")

    let catalog = OCModelCatalog(models: [], agents: try agents(["providerID": "fixture", "id": "own"]), nativeDefault: nil)
    let own = OCModelPreferences(file: file, configured: ["model": "fixture/own", "agents": ["build": ["model": "fixture/own"]]],
                                 global: catalog, channelDefault: nil, main: main)
    #expect(own.projectModel?.modelID == "own" && own.projectChoice?.modelID == "own" && own.mainChoice?.modelID == "main")
}

@Test func coordinatorModelAndAgentChangesResolveOnlyTheirMainChatSelection() throws {
    let build = try #require(OCModelAgent(native: ["id": "build", "mode": "primary",
                                                   "model": ["providerID": "fixture", "id": "first"]]))
    let plan = try #require(OCModelAgent(native: ["id": "plan", "mode": "primary",
                                                  "model": ["providerID": "fixture", "id": "second", "variant": "high"]]))
    let main = OCModelPreferences.Main(directory: "/main", configured: [:],
                                       catalog: .init(models: [], agents: [plan, build], nativeDefault: nil))
    let preferences = OCModelPreferences(
        file: OCFile(directory: "/project", name: "opencode.jsonc", original: nil),
        configured: ["model": "fixture/first"], global: .init(models: [], agents: [build, plan], nativeDefault: nil),
        channelDefault: nil, main: main)
    let next = try #require(plan.model)

    let model = try #require(OCModelSettings.Change.projectModel(next, agent: build.id).coordinatorSelection(in: preferences))
    #expect(model.agent == nil && model.model == next)
    let agent = try #require(OCModelSettings.Change.defaultAgent(plan.id).coordinatorSelection(in: preferences))
    #expect(agent.agent == plan.id && agent.model == next)
    let inherited = try #require(OCModelSettings.Change.defaultAgent(nil).coordinatorSelection(in: preferences))
    #expect(inherited.agent == plan.id && inherited.model == next)
    #expect(OCModelSettings.Change.agentModel("general", next).coordinatorSelection(in: preferences) == nil)
}

@Test func projectOnlyWorkersAppearBelowGeneralAndExploreButNotInOtherModels() throws {
    let shared: [OCValue] = [
        ["id": "build", "mode": "primary"], ["id": "explore", "mode": "subagent"],
        ["id": "general", "mode": "subagent"], ["id": "plan", "mode": "primary"],
        ["id": "proactive", "mode": "subagent"], ["id": "hidden-worker", "mode": "subagent", "hidden": true],
    ]
    let local: [OCValue] = [
        ["id": "reviewer", "mode": "subagent", "model": ["providerID": "fixture", "id": "own", "variant": "high"]],
        ["id": "designer", "name": "my Design Desk", "mode": "subagent"],
    ]
    let model = try #require(OCModelOption(native: ["providerID": "fixture", "id": "own", "name": "Own", "enabled": true]))
    let main = OCModelCatalog(models: [model], agents: shared.compactMap(OCModelAgent.init(native:)), nativeDefault: nil)
    let project = OCModelCatalog(models: [model], agents: (shared + local).compactMap(OCModelAgent.init(native:)), nativeDefault: nil)
    let preferences = OCModelPreferences(file: .init(directory: "/project", name: "opencode.jsonc", original: nil),
        configured: ["agents": ["explore": ["model": "fixture/own"]]], global: project, channelDefault: nil,
        main: .init(directory: "/main", configured: [:], catalog: main))

    let rows = preferences.projectWorkerChoices
    #expect(rows.map(\.id) == ["general", "explore", "reviewer", "designer"])
    #expect(rows.map(\.title) == ["General", "Explore", "Reviewer", "my Design Desk"])
    #expect(rows.map(\.value) == ["Same as chat", "Own", "Own · High", "Same as chat"])
    #expect(project.settingsAgents(excluding: "build", omittingWorkers: true).map(\.id) == ["plan"])
    #expect(project.projectWorkers(excluding: "general").map(\.id) == ["explore", "reviewer", "designer"])
    #expect(project.agentsNotInMain(main.agents).map(\.id) == ["reviewer", "designer"])
    #expect(main.agentsNotInMain(main.agents).isEmpty)
}

@Test func recentModelsAreNewestFirstUniqueCappedAtEightAndKeepOtherMetadata() throws {
    let raw: OCValue = ["id": "root", "metadata": [
        "otherPlugin": ["flag": true],
        "unbound.modelEfforts": ["fixture/a": "high"],
        "unbound.recentModels": ["fixture/a", "", 42, "fixture/b", "fixture/a", "fixture/c", "fixture/d",
                                 "fixture/e", "fixture/f", "fixture/g", "fixture/h", "fixture/i"]
    ]]
    let session = try OCSession(raw: raw)
    #expect(session.recentModels == [
        "fixture/a", "fixture/b", "fixture/c", "fixture/d", "fixture/e", "fixture/f", "fixture/g", "fixture/h"
    ])
    let promoted = try OCSession(raw: ["id": "root", "metadata": session.metadata(rememberingUseOf: OCModelReference(providerID: "fixture", modelID: "c", variant: "high"))])
    #expect(promoted.recentModels == [
        "fixture/c", "fixture/a", "fixture/b", "fixture/d", "fixture/e", "fixture/f", "fixture/g", "fixture/h"
    ])
    #expect(promoted.raw["metadata"]["otherPlugin"] == ["flag": true])
    #expect(promoted.modelEfforts == ["fixture/a": "high"])

    let ninth = try OCSession(raw: ["id": "root", "metadata": promoted.metadata(rememberingUseOf: OCModelReference(providerID: "fixture", modelID: "z"))])
    #expect(ninth.recentModels == [
        "fixture/z", "fixture/c", "fixture/a", "fixture/b", "fixture/d", "fixture/e", "fixture/f", "fixture/g"
    ])
}

@Test func usedModelsOrdersUniqueAvailableModelsByUseThenProjectThenName() throws {
    func model(_ provider: String, _ id: String, name: String) throws -> OCModelOption {
        try #require(OCModelOption(native: ["providerID": .string(provider), "id": .string(id), "name": .string(name), "enabled": true]))
    }
    let models = [
        try model("fixture", "cur", name: "Current"),
        try model("fixture", "rec1", name: "Recent One"),
        try model("fixture", "rec2", name: "Recent Two"),
        try model("fixture", "proj", name: "Project Model"),
        try model("fixture", "zeta", name: "Zeta"),
        try model("fixture", "alpha", name: "Alpha"),
        try model("fixture", "beta", name: "Beta"),
        try model("fixture", "named", name: "Named Only"),
        try model("fixture", "output", name: "Output Only"),
        try model("fixture", "unused", name: "Unused")
    ]
    let configured: OCValue = ["providers": ["fixture": ["models": [
        "alpha": ["limit": ["context": 200_000]],
        "beta": ["limit": ["input": 200_000, "context": 328_000]],
        "named": ["name": "Custom label"],
        "output": ["limit": ["output": 64_000]],
        "cur": ["limit": ["context": 200_000]],
        "retired-file": ["limit": ["context": 200_000]]
    ]]]]
    let used = OCModelClient.usedModels(
        models,
        current: "fixture/cur",
        recent: ["fixture/rec1", "fixture/retired-recent", "fixture/cur", "fixture/rec2"],
        project: "fixture/proj",
        efforts: ["fixture/zeta": "high", "fixture/rec1": "low", "fixture/retired-effort": "medium"],
        configured: configured
    )
    #expect(used == [
        "fixture/cur", "fixture/rec1", "fixture/rec2", "fixture/proj",
        "fixture/alpha", "fixture/beta", "fixture/zeta"
    ])
    #expect(OCModelClient.usedModels(models, current: "fixture/retired", recent: [], project: "fixture/retired",
                                     efforts: [:], configured: [:]).isEmpty)
}

@Test func fallbackUsesTheLiveAgentModelWhileItsConfiguredChangeIsPending() throws {
    let live = try #require(OCModelAgent(native: ["id": "build", "mode": "primary",
                                                 "model": ["providerID": "fixture", "id": "a"]]))
    let fallback = OCModelReference(providerID: "fixture", modelID: "b", variant: nil)
    let option = try #require(OCModelOption(native: ["providerID": "fixture", "id": "b", "enabled": true]))
    let catalog = OCModelCatalog(models: [option], agents: [live], nativeDefault: nil)
    let preferences = OCModelPreferences(file: .init(directory: "/fixture", name: "opencode.jsonc", original: nil),
                                         configured: ["agents": ["build": ["model": "fixture/b"]]],
                                         global: catalog, channelDefault: nil)
    #expect(preferences.agentModel(live)?.key == "fixture/a")
    #expect(OCModelSettings.fallbackWarning(fallback, primary: preferences.agentModel(live), in: catalog) == nil)
}

@MainActor
struct OCModelSettingsSaveQueueTests {
    private let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: Data("{}".utf8))
    private let muse = OCModelReference(providerID: "fixture", modelID: "muse", variant: nil)
    private let terra = OCModelReference(providerID: "fixture", modelID: "terra", variant: nil)

    @Test func aHeldSaveShowsTheLatestChoiceAndWritesInTapOrderAcrossTargets() async throws {
        let registry = OCModelSettingsSaveQueue.Registry()
        let queue = registry.queue(file: file)
        let secondForm = registry.queue(file: file)
        #expect(queue === secondForm)
        #expect(queue !== OCModelSettingsSaveQueue.Registry().queue(file: file))
        let readStartedBeforeSave = OCModelSettingsSaveQueue.readStamp()
        let first = OCModelSettings.Change.agentModel("explore", muse)
        let middle = OCModelSettings.Change.defaultAgent("plan")
        let last = OCModelSettings.Change.agentModel("explore", terra)
        let firstSaved = OCFile(directory: file.directory, name: file.name, original: Data("first".utf8))
        let middleSaved = OCFile(directory: file.directory, name: file.name, original: Data("middle".utf8))
        let winner = OCFile(directory: file.directory, name: file.name, original: Data("last".utf8))
        let held = AsyncStream<Void>.makeStream()
        let entered = AsyncStream<Void>.makeStream()
        let baseline = file
        var writes: [OCModelSettings.Change] = []
        #expect(queue.enqueue(first, reviewed: file))
        let saving = Task {
            await queue.drain { choice, reviewed in
                writes.append(choice)
                switch choice {
                case first:
                    #expect(reviewed == baseline)
                    entered.continuation.yield(())
                    for await _ in held.stream { break }
                    return .init(file: firstSaved)
                case middle:
                    #expect(reviewed == firstSaved)
                    return .init(file: middleSaved)
                default:
                    #expect(reviewed == middleSaved)
                    return .init(file: winner)
                }
            }
        }
        for await _ in entered.stream { break }
        #expect(queue.saving)
        #expect(queue.displayed(first.key) == first)
        #expect(!secondForm.enqueue(middle, reviewed: file))
        #expect(!secondForm.enqueue(last, reviewed: file))
        #expect(queue.displayed(first.key) == last)
        #expect(queue.displayed(middle.key) == middle)
        #expect(queue.file == file)
        held.continuation.yield(())
        await saving.value
        #expect(writes == [first, middle, last])
        secondForm.didRead(file, since: readStartedBeforeSave)
        #expect(queue.file == winner)
        #expect(!queue.saving)
    }

    @Test func aRejectedChoiceReturnsToTheLastVerifiedWinner() async {
        let queue = OCModelSettingsSaveQueue()
        let first = OCModelSettings.Change.agentModel("explore", muse)
        let last = OCModelSettings.Change.agentModel("explore", terra)
        let saved = OCFile(directory: file.directory, name: file.name, original: Data("verified".utf8))
        #expect(queue.enqueue(first, reviewed: file))
        #expect(!queue.enqueue(last, reviewed: file))
        await queue.drain { choice, reviewed in
            if choice == first { return .init(file: saved) }
            #expect(reviewed == saved)
            throw OCError("Save rejected.", status: 403)
        }
        #expect(queue.displayed(last.key) == first)
        #expect(queue.file == saved)
        #expect(queue.failure?.change == last)
    }
}

@Suite(.serialized)
struct OCRecentModelClientTests {
    @Test func openingMainModelSettingsNeedsOnlyOneGlobalConfigurationIndexRead() async throws {
        RecentModelWire.state.withLock {
            $0 = .init(file: Data(#"{"model":"fixture/b"}"#.utf8), traceReads: true)
        }
        let preferences = try await OCModelClient(api: makeAPI()).preferences()
        #expect(preferences.configured["model"] == "fixture/b")
        #expect(preferences.global.models.map(\.id) == ["fixture/b"])
        let reads = RecentModelWire.state.withLock { $0.reads }
        #expect(reads.filter { $0.path == "/api/config" && $0.scope == nil }.count == 1)
        #expect(reads.filter { $0.path == "/api/fs/read/opencode.jsonc" }.map(\.scope) == ["/fixture/.config/opencode"])
    }

    @Test func refreshingContextWithKnownModelsRefreshesInUseWithoutProviderReads() async throws {
        let client = OCModelClient(api: try makeAPI())
        RecentModelWire.state.withLock {
            $0 = .init(file: Data(#"{"providers":{"fixture":{"models":{"b":{"limit":{"input":64000}}}}}}"#.utf8),
                      traceReads: true)
        }
        let cached = try await client.preferences()
        RecentModelWire.state.withLock {
            $0.reads.removeAll()
            $0.file = Data(#"{"providers":{"fixture":{"models":{"b":{"limit":{"input":128000}}}}}}"#.utf8)
            $0.planIsDefault = true
        }
        let revised = await OCContextWindowList.read(using: client, directory: "/fixture", forProject: false, keeping: cached)
        let preferences = try #require(revised.preferences)
        let model = try #require(preferences.global.models.first)
        #expect(revised.error == nil)
        #expect(preferences.global.defaultAgent?.id == "plan")
        #expect(OCContextWindow(option: model, configured: preferences.configured, main: nil).limit?.window == 128_000)
        let paths = RecentModelWire.state.withLock { $0.reads.map(\.path) }
        #expect(paths.sorted() == ["/api/agent", "/api/config", "/api/fs/read/opencode.jsonc", "/api/model",
                                   "/api/model/default", "/api/model/default"])
    }

    /// The transport is synthetic. These are client-completion timings, not
    /// measurements of when a real device first displays a row.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OC_MEASURE_MODEL_READS"] == "1"))
    func measureModelSettingsReadBoundaries() async throws {
        for latency in [0, 80] {
            let api = try makeAPI()
            let client = OCModelClient(api: api)
            RecentModelWire.state.withLock {
                $0 = .init(file: Data(#"{"model":"fixture/b"}"#.utf8), traceReads: true, latencyMS: latency)
            }
            func measure(_ surface: String, _ read: () async throws -> Void) async throws {
                RecentModelWire.state.withLock { $0.reads.removeAll(keepingCapacity: true) }
                let start = ContinuousClock.now
                try await read()
                let span = start.duration(to: .now).components
                let milliseconds = Double(span.seconds) * 1000 + Double(span.attoseconds) / 1_000_000_000_000_000
                let reads = RecentModelWire.state.withLock { $0.reads }
                let detail = reads.map { "\($0.path)@\($0.scope ?? "default")" }.joined(separator: ",")
                print("MODEL_READ_TIMING \(surface) injected_ms=\(latency) completed_ms=\(Int(milliseconds.rounded())) requests=\(reads.count) \(detail)")
                #expect(!reads.isEmpty)
            }
            try await measure("main.cold") { _ = try await client.preferences(directory: "/fixture") }
            try await measure("main.reopen") { _ = try await client.preferences(directory: "/fixture") }
            let contextSeed = try await client.preferences(directory: "/fixture")
            try await measure("context.open") {
                if ProcessInfo.processInfo.environment["OC_MEASURE_NEW_CONTEXT"] != "1" {
                    _ = try await client.contextWindowFiles(project: nil)
                }
                let result = await OCContextWindowList.read(using: client, directory: "/fixture", forProject: false, keeping: contextSeed)
                #expect(result.error == nil)
            }
            try await measure("project.models") { _ = try await client.projectPreferences(directory: "/fixture") }
            try await measure("picker.core") { _ = try await client.catalog(directory: "/fixture", includingProviderNames: false) }
            try await measure("picker.providerNames") {
                _ = try await OCIntegrationAuth(api: api, directory: "/fixture").providerNames()
            }
            try await measure("backup.settings") {
                _ = try #require(await OCFallbackClient(api: api).settings(directory: "/fixture"))
            }
            try await measure("plans.firstReading") {
                _ = try #require(await OCUsageLimitsClient(api: api).limits(directory: "/fixture", fresh: false))
            }
            try await measure("plans.refreshWithFallback") {
                let limits = OCUsageLimitsClient(api: api)
                _ = try await limits.limits(directory: "/fixture", fresh: false)
                _ = try await OCFallbackClient(api: api).settings(directory: "/fixture")
                _ = try await limits.limits(directory: "/fixture", fresh: true)
            }
            // Delay only the catalog. Other endpoints should retain exactly the
            // same transport delay, including the configuration in the editor.
            RecentModelWire.state.withLock { $0.catalogDelayMS = 2_000 }
            try await measure("context.editor.heldCatalog") { _ = try await client.contextWindowFiles(project: nil) }
            try await measure("main.heldCatalog") { _ = try await client.preferences(directory: "/fixture") }
        }
    }

    @Test(arguments: [true, false]) func aFailedSessionChoiceRetriesOnceWhileStillCurrent(pickModel: Bool) async throws {
        let raw: OCValue = ["id": "root", "location": ["directory": "/fixture"], "agent": "build"]
        let session = try OCSession(raw: raw)
        let client = OCModelClient(api: try makeAPI())
        let wanted = OCModelReference(providerID: "fixture", modelID: "b", variant: "high")
        let choice: OCModelClient.SessionSelection = pickModel ? .model(wanted) : .agent("plan")
        RecentModelWire.state.withLock { $0 = .init(sessions: ["root": raw], offline: true) }

        await #expect(throws: OCError.self) {
            _ = try await client.setSessionSelection(choice, session: session, retrying: false)
        }
        RecentModelWire.state.withLock { $0.offline = false }
        let saved = try await client.setSessionSelection(choice, session: session, retrying: true)
        if pickModel { #expect(OCModelReference(native: saved.model) == wanted) }
        else { #expect(saved.agent == "plan") }

        _ = try await client.setSessionSelection(choice, session: session, retrying: true)
        RecentModelWire.state.withLock { $0.sessions["root"]?["agent"] = "different" }
        let stale: OCModelClient.SessionSelection = pickModel ? .model(wanted.withVariant(nil)) : .agent("plan")
        await #expect(throws: OCError.self) {
            _ = try await client.setSessionSelection(stale, session: session, retrying: true)
        }
        #expect(RecentModelWire.state.withLock { $0.selections } == 1)
    }

    @Test(arguments: [true, false], [true, false])
    func retryingAnAcknowledgedSessionChoiceNeverWritesAgain(pickModel: Bool, reverted: Bool) async throws {
        let raw: OCValue = ["id": "root", "location": ["directory": "/fixture"], "agent": "build"]
        let session = try OCSession(raw: raw)
        let client = OCModelClient(api: try makeAPI())
        let wanted = OCModelReference(providerID: "fixture", modelID: "b", variant: "high")
        let choice: OCModelClient.SessionSelection = pickModel ? .model(wanted) : .agent("plan")
        RecentModelWire.state.withLock { $0 = .init(sessions: ["root": raw], failSelectionReadBack: true) }

        await #expect(throws: OCModelClient.SessionSelectionUnconfirmed.self) {
            _ = try await client.setSessionSelection(choice, session: session, retrying: false)
        }
        if reverted {
            RecentModelWire.state.withLock { $0.sessions["root"] = raw }
            await #expect(throws: OCError.self) {
                _ = try await client.setSessionSelection(choice, session: session, retrying: true, confirmingOnly: true)
            }
            #expect(RecentModelWire.state.withLock { $0.sessions["root"] } == raw)
        } else {
            let saved = try await client.setSessionSelection(choice, session: session, retrying: true, confirmingOnly: true)
            #expect(pickModel ? OCModelReference(native: saved.model) == wanted : saved.agent == "plan")
        }
        #expect(RecentModelWire.state.withLock { $0.selections } == 1)
    }

    @Test(arguments: [true, false])
    func lostSessionSelectionResponseIsConfirmedWithoutResending(pickModel: Bool) async throws {
        let raw: OCValue = ["id": "root", "location": ["directory": "/fixture"], "agent": "build"]
        let expected = try OCSession(raw: raw)
        let client = OCModelClient(api: try makeAPI())
        let model = OCModelReference(providerID: "fixture", modelID: "b", variant: "high")
        let selection: OCModelClient.SessionSelection = pickModel ? .model(model) : .agent("plan")
        RecentModelWire.state.withLock { $0 = .init(sessions: ["root": raw], loseSelectionResponse: true) }

        await #expect(throws: OCModelClient.SessionSelectionUnconfirmed.self) {
            _ = try await client.setSessionSelection(selection, session: expected, retrying: false)
        }
        let saved = try await client.setSessionSelection(selection, session: expected, retrying: true, confirmingOnly: true)
        #expect(pickModel ? OCModelReference(native: saved.model) == model : saved.agent == "plan")
        #expect(RecentModelWire.state.withLock { $0.selections } == 1)
    }

    @Test @MainActor func retryCannotReplaceAnExternalEditFoundByARefresh() async throws {
        let client = OCModelClient(api: try makeAPI())
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc",
                              original: Data(#"{"default_agent":"build","share":"disabled"}"#.utf8))
        let change = OCModelSettings.Change.defaultAgent("plan")
        let queue = OCModelSettingsSaveQueue()
        RecentModelWire.state.withLock { $0 = .init(file: reviewed.original, offline: true) }
        #expect(queue.enqueue(change, reviewed: reviewed))
        await queue.drain(using: client)
        let failure = try #require(queue.failure)
        let external = Data(#"{"default_agent":"review","share":"manual"}"#.utf8)
        RecentModelWire.state.withLock { $0 = .init(file: external) }
        let update = try await client.preferences(directory: reviewed.directory)
        queue.didRead(update.file, since: OCModelSettingsSaveQueue.readStamp())
        #expect(!queue.accepts(reviewed))
        #expect(!queue.retry(failure))
        #expect(queue.failure?.needsReview == true)
        #expect(RecentModelWire.state.withLock { $0.fileWrites == 0 && $0.file == external })
    }

    @Test @MainActor func aLostResponsePausesLaterChoicesAndRefreshContinuesWithoutReposting() async throws {
        let client = OCModelClient(api: try makeAPI())
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc",
                              original: Data(#"{"default_agent":"build"}"#.utf8))
        RecentModelWire.state.withLock { $0 = .init(file: reviewed.original, failReadBack: true, loseWriteResponse: true) }
        let queue = OCModelSettingsSaveQueue()
        let first = OCModelSettings.Change.defaultAgent("plan")
        let later = OCModelSettings.Change.defaultModel(.init(providerID: "fixture", modelID: "b"))
        #expect(queue.enqueue(first, reviewed: reviewed))
        #expect(!queue.enqueue(later, reviewed: reviewed))
        await queue.drain(using: client)
        #expect(queue.displayed(first.key) == first)
        #expect(queue.failure?.error is OCFileSaveUnconfirmed)
        #expect(queue.file == reviewed)
        #expect(RecentModelWire.state.withLock { $0.fileWrites } == 1)
        let confirming = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        RecentModelWire.state.withLock {
            $0.loseWriteResponse = false
            $0.beforeConfig = {
                confirming.continuation.yield(())
                _ = release.wait(timeout: .now() + .seconds(5))
            }
        }
        let recovery = Task {
            defer { confirming.continuation.finish() }
            await queue.reconcile(using: client)
        }
        for await _ in confirming.stream { break }
        #expect(queue.file != reviewed && queue.failure == nil)
        #expect(queue.paused)
        release.signal()
        await recovery.value
        #expect(queue.failure == nil)
        #expect(queue.displayed(later.key) == later)
        let saved = try #require(queue.file)
        let config = try saved.document.value
        #expect(config["default_agent"] == "plan" && config["model"] == "fixture/b")
        #expect(RecentModelWire.state.withLock { $0.fileWrites } == 2)
    }

    @Test @MainActor func savedSelectionsOutlastSeparateStaleRuntimeReads() async throws {
        let client = OCModelClient(api: try makeAPI())
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc",
                              original: Data(#"{"default_agent":"build"}"#.utf8))
        RecentModelWire.state.withLock { $0 = .init(file: reviewed.original) }
        let queue = OCModelSettingsSaveQueue()
        let model = OCModelReference(providerID: "fixture", modelID: "b", variant: "high")
        let role = OCModelSettings.Change.agentModel("build", model)
        let standard = OCModelSettings.Change.defaultModel(model)
        let agent = OCModelSettings.Change.defaultAgent("plan")
        for change in [role, standard, agent] { _ = queue.enqueue(change, reviewed: reviewed) }
        await queue.drain(using: client)
        #expect(queue.failure == nil)

        // The document reads are fresh, but the independent native endpoints still return "build" and default effort.
        let staged = try await client.preferences(directory: reviewed.directory)
        #expect(staged.global.defaultAgent?.id == "build")
        #expect(staged.global.defaultModel?.variant == nil)
        #expect(staged.global.agents.first?.model == nil)
        queue.didRead(staged.file, since: OCModelSettingsSaveQueue.readStamp())
        for change in [role, standard, agent] { #expect(queue.displayed(change.key) == change) }

        RecentModelWire.state.withLock { $0.file = Data(#"{"default_agent":"build","model":"fixture/b#high"}"#.utf8) }
        let external = try await client.preferences(directory: reviewed.directory)
        queue.didRead(external.file, since: OCModelSettingsSaveQueue.readStamp())
        #expect(queue.displayed(role.key) == nil)
        #expect(queue.displayed(agent.key) == nil)
        #expect(queue.displayed(standard.key) == standard)
    }

    @Test func aLostWriteResponseDoesNotMeanTheSettingWasNotSaved() async throws {
        let client = OCModelClient(api: try makeAPI())
        let before = Data(#"{"default_agent":"build"}"#.utf8)
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc", original: before)
        RecentModelWire.state.withLock { $0 = .init(file: before, loseWriteResponse: true) }
        let change = OCModelSettings.Change.defaultAgent("plan")
        await #expect(throws: OCFileSaveUnconfirmed.self) { try await change.save(using: client, reviewed: reviewed) }
        #expect(RecentModelWire.state.withLock { $0.fileWrites == 1 && $0.file != before })
    }

    @Test(arguments: [true, false])
    @MainActor func lostWriteResponseContinuesOnlyFromExactReadBack(externalEdit: Bool) async throws {
        let client = OCModelClient(api: try makeAPI())
        let before = Data(#"{"default_agent":"build"}"#.utf8)
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc", original: before)
        let external = externalEdit ? Data(#"{"default_agent":"plan","share":"disabled"}"#.utf8) : nil
        RecentModelWire.state.withLock { $0 = .init(file: before, loseWriteResponse: true, replaceAfterWrite: external) }
        let queue = OCModelSettingsSaveQueue()
        let first = OCModelSettings.Change.defaultAgent("plan")
        let next = OCModelSettings.Change.defaultModel(.init(providerID: "fixture", modelID: "b", variant: nil))
        #expect(queue.enqueue(first, reviewed: reviewed))
        #expect(!queue.enqueue(next, reviewed: reviewed))
        await queue.drain(using: client)
        let (writes, saved) = RecentModelWire.state.withLock { ($0.fileWrites, $0.file) }
        #expect(writes == (externalEdit ? 1 : 2))
        if externalEdit {
            #expect(saved == external)
            #expect(queue.failure?.error is OCFileSaveUnconfirmed)
            #expect(queue.displayed(first.key) == first)
            await queue.reconcile(using: client)
            #expect(queue.failure?.needsReview == true)
            #expect(queue.failure?.uncertain == false)
            #expect(queue.failure?.skippedChoices == true)
            #expect(queue.displayed(next.key) == nil)
            #expect(RecentModelWire.state.withLock { $0.fileWrites == 1 && $0.file == external })
        } else {
            let config = try OCJSONDocument(#require(saved)).value
            #expect(config["model"] == "fixture/b")
            #expect(config["default_agent"] == "plan")
            #expect(queue.file?.original == saved)
            #expect(queue.failure == nil)
        }
    }

    @Test @MainActor func effectiveConfigPendingKeepsTheVerifiedChoiceAndBaseline() async throws {
        let client = OCModelClient(api: try makeAPI())
        let before = Data(#"{"default_agent":"build"}"#.utf8)
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc", original: before)
        RecentModelWire.state.withLock { $0 = .init(file: before, configUnavailableAfterFirstWrite: true) }
        let queue = OCModelSettingsSaveQueue()
        let first = OCModelSettings.Change.defaultAgent("plan")
        let next = OCModelSettings.Change.agentModel("build", .init(providerID: "fixture", modelID: "b", variant: nil))
        #expect(queue.enqueue(first, reviewed: reviewed))
        #expect(!queue.enqueue(next, reviewed: reviewed))
        await queue.drain(using: client)
        #expect(queue.displayed(first.key) == first)
        #expect(queue.failure?.error is OCConfigurationPending)
        #expect(queue.message == nil)
        #expect(RecentModelWire.state.withLock { $0.fileWrites } == 2)
        let saved = try #require(queue.file)
        let config = try saved.document.value
        #expect(config["default_agent"] == "plan")
        #expect(config["agents"]["build"]["model"] == "fixture/b")
    }

    @Test @MainActor func anExternallySupersededChoiceIsWrittenWhenPickedAgain() async throws {
        let client = OCModelClient(api: try makeAPI())
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc",
                              original: Data(#"{"default_agent":"build"}"#.utf8))
        let queue = OCModelSettingsSaveQueue()
        let change = OCModelSettings.Change.defaultAgent("plan")
        RecentModelWire.state.withLock { $0 = .init(file: reviewed.original, configUnavailableAfterFirstWrite: true) }
        #expect(queue.enqueue(change, reviewed: reviewed))
        await queue.drain(using: client)
        #expect(queue.failure?.error is OCConfigurationPending)

        // Keep the runtime stale: it still advertises "plan" even though the file now says "build".
        RecentModelWire.state.withLock {
            $0.file = reviewed.original
            $0.configUnavailableAfterFirstWrite = false
            $0.loadedConfig = ["default_agent": "plan"]
        }
        let current = try await client.preferences(directory: reviewed.directory)
        queue.didRead(current.file, since: OCModelSettingsSaveQueue.readStamp())
        #expect(queue.failure == nil)
        #expect(queue.enqueue(change, reviewed: current.file))
        await queue.drain(using: client)
        #expect(RecentModelWire.state.withLock { $0.fileWrites } == 2)
        #expect(try queue.file?.document.value["default_agent"] == "plan")
    }

    @Test @MainActor func theFourSettingsWriteInOrderWithoutDroppingOtherFields() async throws {
        let client = OCModelClient(api: try makeAPI())
        let before = Data(#"""
        // Keep this comment.
        {"model":"fixture/a","agents":{"build":{"model":"fixture/a","description":"keep"}},"default_agent":"build","share":"disabled"}
        """#.utf8)
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc", original: before)
        RecentModelWire.state.withLock { $0 = .init(file: before, readsDefaultAgentFromFile: true) }
        let queue = OCModelSettingsSaveQueue()
        let model = OCModelReference(providerID: "fixture", modelID: "b")
        let changes: [OCModelSettings.Change] = [
            .defaultModel(model), .agentModel("build", model), .defaultAgent("plan"),
            .projectModel(model.withVariant("high"), agent: "plan")
        ]
        for change in changes {
            _ = queue.enqueue(change, reviewed: reviewed, projectAgents: .init(initial: "build", inherited: "build"))
        }
        await queue.drain(using: client)
        #expect(queue.failure == nil)
        let (count, bytes) = RecentModelWire.state.withLock { ($0.fileWrites, $0.file) }
        #expect(count == 4)
        let saved = try #require(bytes)
        let config = try OCJSONDocument(saved).value
        #expect(String(decoding: saved, as: UTF8.self).hasPrefix("// Keep this comment."))
        #expect(config["share"] == "disabled")
        #expect(config["model"] == "fixture/b#high")
        #expect(config["agents"]["plan"]["model"] == "fixture/b#high")
        #expect(config["agents"]["build"]["model"] == "fixture/b")
        #expect(config["agents"]["build"]["description"] == "keep")
        #expect(config["default_agent"] == "plan")
        await queue.projectModelConfirmation?.value
    }

    @Test @MainActor func anExternalEditStopsQueuedChoicesEvenWhenTheNextChoiceLooksUnchanged() async throws {
        let client = OCModelClient(api: try makeAPI())
        let before = Data(#"{"default_agent":"build","model":"fixture/b"}"#.utf8)
        let external = Data(#"{"default_agent":"plan","model":"fixture/a","share":"disabled"}"#.utf8)
        let reviewed = OCFile(directory: "/fixture/.config/opencode", name: "opencode.jsonc", original: before)
        RecentModelWire.state.withLock { $0 = .init(file: before) }
        let queue = OCModelSettingsSaveQueue()
        let first = OCModelSettings.Change.defaultAgent("plan")
        let next = OCModelSettings.Change.defaultModel(.init(providerID: "fixture", modelID: "b"))
        let later = OCModelSettings.Change.defaultAgent("build")
        for change in [first, next, later] { _ = queue.enqueue(change, reviewed: reviewed) }
        await queue.drain { change, file in
            let saved = try await change.saveCheckingWrite(using: client, reviewed: file)
            if change == first { RecentModelWire.state.withLock { $0.file = external } }
            return saved
        }
        #expect(queue.failure?.change == next)
        #expect(queue.failure?.needsReview == true)
        #expect(queue.failure?.skippedChoices == true)
        #expect(queue.displayed(first.key) == first)
        #expect(RecentModelWire.state.withLock { $0.fileWrites == 1 && $0.file == external })
    }

    @Test(arguments: [nil, "plan"] as [String?])
    func copyingTheProjectAgentSavesOneExplicitChatAgent(previous: String?) async throws {
        let api = try makeAPI()
        defer { api.transport.retire() }
        let model = OCModelReference(providerID: "fixture", modelID: "b", variant: "high")
        var raw: OCValue = ["id": "root", "location": ["directory": "/fixture"], "model": model.native]
        if let previous { raw["agent"] = .string(previous) }
        let session = try OCSession(raw: raw)
        RecentModelWire.state.withLock { $0 = .init(sessions: ["root": session.raw], buildName: "my Code Desk") }
        let client = OCModelClient(api: api)
        let catalog = try await client.catalog(directory: "/fixture", includingProviderNames: false)
        let match = try #require(OCSessionModelPicker.projectAgentMatch(in: catalog, task: false))
        #expect(match.title == "Same as project (my Code Desk)")

        let saved = try await client.setSessionAgentMatchingProject(match, session: session, retrying: false)
        _ = try await client.setSessionAgentMatchingProject(match, session: saved, retrying: false)
        RecentModelWire.state.withLock { $0.planIsDefault = true }
        let reread = try await OCSessionClient(api: api).session(session.id)
        #expect(saved.agent == "build" && reread.agent == "build")
        #expect(reread.model == model.native)
        #expect(RecentModelWire.state.withLock { $0.selections == 1 && $0.fileWrites == 0 && $0.patches == 0 })
    }

    @Test(arguments: [true, false])
    func changedProjectAgentRequiresReviewBeforeAnyWrite(newDefault: Bool) async throws {
        let api = try makeAPI()
        defer { api.transport.retire() }
        let session = try OCSession(raw: ["id": "root", "location": ["directory": "/fixture"], "agent": "plan"])
        RecentModelWire.state.withLock { $0 = .init(sessions: ["root": session.raw]) }
        let client = OCModelClient(api: api)
        let catalog = try await client.catalog(directory: "/fixture", includingProviderNames: false)
        let match = try #require(OCSessionModelPicker.projectAgentMatch(in: catalog, task: false))
        RecentModelWire.state.withLock { state in
            if newDefault { state.planIsDefault = true }
            else { state.buildName = "Build renamed" }
        }

        let error = await #expect(throws: OCError.self) {
            try await client.setSessionAgentMatchingProject(match, session: session, retrying: false)
        }
        #expect(error?.status == 409)
        #expect(RecentModelWire.state.withLock { $0.selections == 0 && $0.fileWrites == 0 })
    }

    @Test func confirmingALostAgentSaveDoesNotWriteOrPickTheNewProjectDefault() async throws {
        let api = try makeAPI()
        defer { api.transport.retire() }
        let session = try OCSession(raw: ["id": "root", "location": ["directory": "/fixture"]])
        RecentModelWire.state.withLock { $0 = .init(sessions: ["root": session.raw], loseSelectionResponse: true) }
        let client = OCModelClient(api: api)
        let catalog = try await client.catalog(directory: "/fixture", includingProviderNames: false)
        let match = try #require(OCSessionModelPicker.projectAgentMatch(in: catalog, task: false))

        await #expect(throws: OCModelClient.SessionSelectionUnconfirmed.self) {
            try await client.setSessionAgentMatchingProject(match, session: session, retrying: false)
        }
        RecentModelWire.state.withLock { $0.planIsDefault = true }
        let saved = try await client.setSessionAgentMatchingProject(match, session: session, retrying: true, confirmingOnly: true)
        #expect(saved.agent == "build")
        #expect(RecentModelWire.state.withLock { $0.selections == 1 && $0.fileWrites == 0 })
    }

    @Test func pickerSearchUsesTheProviderNameFromConnectionsAndItsID() async throws {
        let api = try makeAPI()
        RecentModelWire.state.withLock { $0 = .init() }
        let core = try await OCModelClient(api: api).catalog(directory: "/fixture", includingProviderNames: false)
        #expect(core.models.map(\.id) == ["fixture/b"] && RecentModelWire.state.withLock { $0.providerReads } == 0)
        let auth = OCIntegrationAuth(api: api, directory: "/fixture")
        let names = try await auth.providerNames()
        let catalog = core.namedProviders(names)
        let entries = try await auth.providers()
        let name = try #require(entries.first?.name)
        #expect(name == "Workshop Models")
        #expect(OCModelGroup.sections(catalog.models, search: name, favorites: []).flatMap(\.options).map(\.id) == ["fixture/b"])
        #expect(OCModelGroup.sections(catalog.models, search: "fixture", favorites: []).flatMap(\.options).map(\.id) == ["fixture/b"])
        let chat = OCModelGroup.forChat(catalog.models, used: ["fixture/b"], search: name, favorites: [])
        #expect(chat.used.map(\.id) == ["fixture/b"] && chat.others.isEmpty)
    }

    @MainActor
    @Test func advancedModelPickerAwaitsTheCatalogRead() async throws {
        RecentModelWire.state.withLock { $0 = .init() }
        let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
        let edit = try OCSettingsEdit(file: file, key: "model")
        let schema = try #require(OCSettingsSchema.bundled)
        let draft = OCSettingDraft(api: try makeAPI(), project: nil, edit: edit, main: nil, schema: schema) { _, _ in }
        let row = OCSettingModelRow(place: OCSettingPlace(key: "model"), required: false, inherited: nil, value: .constant(nil))
        let refresh = try #require(row.picker(using: draft).refresh)

        await refresh()

        #expect(draft.catalog?.models.map(\.id) == ["fixture/b"])
        #expect(!draft.loadingCatalog)
    }

    @Test func rememberUseUpdatesProjectRootPreservesMetadataAndSkipsNoOpWrites() async throws {
        let root: OCValue = ["id": "root", "metadata": [
            "otherPlugin": ["version": 2],
            "unbound.modelEfforts": ["fixture/a": "high"],
            "unbound.recentModels": ["fixture/a"]
        ]]
        let childRaw: OCValue = ["id": "child", "parentID": "root"]
        RecentModelWire.state.withLock {
            $0 = .init(sessions: ["root": root, "child": childRaw])
        }
        let client = OCModelClient(api: try makeAPI())
        let child = try OCSession(raw: childRaw)

        // Another plugin writes to the root before our write starts; re-read must keep it.
        RecentModelWire.state.withLock { state in
            var updated = state.sessions["root"] ?? [:]
            updated["metadata"]["external"] = "keep-me"
            state.sessions["root"] = updated
        }

        let b = OCModelReference(providerID: "fixture", modelID: "b", variant: "medium")
        let saved = try await client.rememberUse(of: b, near: child)
        #expect(saved.id == "root")
        #expect(saved.recentModels == ["fixture/b", "fixture/a"])
        #expect(saved.modelEfforts == ["fixture/a": "high"])
        #expect(saved.raw["metadata"]["otherPlugin"] == ["version": 2])
        #expect(saved.raw["metadata"]["external"] == "keep-me")
        #expect(RecentModelWire.state.withLock { $0.patches } == 1)

        // Already first: must not PATCH.
        let again = try await client.rememberUse(of: OCModelReference(providerID: "fixture", modelID: "b"), near: child)
        #expect(again.recentModels == ["fixture/b", "fixture/a"])
        #expect(RecentModelWire.state.withLock { $0.patches } == 1)

        // Existing entry moves to front without duplicating.
        let moved = try await client.rememberUse(of: OCModelReference(providerID: "fixture", modelID: "a"), near: child)
        #expect(moved.recentModels == ["fixture/a", "fixture/b"])
        #expect(moved.modelEfforts == ["fixture/a": "high"])
        #expect(moved.raw["metadata"]["otherPlugin"] == ["version": 2])
        #expect(RecentModelWire.state.withLock { $0.patches } == 2)

        // Capped at 8 entries.
        var latest = moved
        for index in 1...7 {
            latest = try await client.rememberUse(of: OCModelReference(providerID: "fixture", modelID: "m\(index)"), near: child)
        }
        #expect(latest.recentModels == [
            "fixture/m7", "fixture/m6", "fixture/m5", "fixture/m4",
            "fixture/m3", "fixture/m2", "fixture/m1", "fixture/a"
        ])
        #expect(latest.modelEfforts == ["fixture/a": "high"])
        #expect(latest.raw["metadata"]["otherPlugin"] == ["version": 2])
    }

    private func makeAPI() throws -> OCAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecentModelWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://recent-models.invalid")),
                         token: "fixture-only", transport: URLSession(configuration: config))
    }
}

private final class RecentModelWire: URLProtocol {
    struct Read: Sendable {
        let path: String
        let scope: String?
    }

    struct State: Sendable {
        var sessions: [String: OCValue] = [:]
        var patches = 0
        var selections = 0
        var file: Data?
        var fileWrites = 0
        var providerReads = 0
        var offline = false
        var loadedConfig: OCValue?
        var failReadBack = false
        var loseWriteResponse = false
        var replaceAfterWrite: Data?
        var beforeConfig: (@Sendable () -> Void)?
        var configUnavailableAfterFirstWrite = false
        var failSelectionReadBack = false
        var loseSelectionResponse = false
        var planIsDefault = false
        var readsDefaultAgentFromFile = false
        var buildName = "build"
        var traceReads = false
        var latencyMS = 0
        var catalogDelayMS = 0
        var reads: [Read] = []
    }

    static let state = Mutex(State())
    private let stopped = Mutex(false)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopped.withLock { $0 = true } }

    override func startLoading() {
        guard let url = request.url, url.host == "recent-models.invalid", let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let scope = query.first { $0.name == "location[directory]" }?.value
        let directory = scope ?? "/fixture"
        let path = url.path
        let body = requestBody()
        let latency = Self.state.withLock { state in
            if state.traceReads, method == "GET" || path.hasSuffix("/getFallbacks") || path.hasSuffix("/listLimits") {
                state.reads.append(.init(path: path, scope: scope))
            }
            return state.latencyMS + (path == "/api/model" ? state.catalogDelayMS : 0)
        }
        if path == "/api/config" {
            let observe = Self.state.withLock { state in
                defer { state.beforeConfig = nil }
                return state.beforeConfig
            }
            observe?()
        }
        let (status, bytes) = Self.state.withLock { state -> (Int, Data) in
            if state.offline { return (503, Data()) }
            let location: OCValue = ["directory": .string(directory)]
            switch (method, path) {
            case ("GET", "/api/model"):
                return (200, Self.json(["location": location, "data": [
                    ["providerID": "fixture", "id": "b", "enabled": true, "variants": [["id": "high"]]]
                ]]))
            case ("GET", "/api/model/default"):
                return (200, Self.json(["location": location, "data": ["providerID": "fixture", "id": "b"]]))
            case ("GET", "/api/agent"):
                let build: OCValue = ["id": "build", "mode": "primary", "name": .string(state.buildName)]
                let plan: OCValue = ["id": "plan", "mode": "primary"]
                let configuredAgent = state.file.flatMap { try? OCJSONDocument($0).value["default_agent"].string }
                let planFirst = state.readsDefaultAgentFromFile ? configuredAgent == "plan" : state.planIsDefault
                return (200, Self.json(["location": location, "data": .array(planFirst ? [plan, build] : [build, plan])]))
            case ("GET", "/api/integration"):
                state.providerReads += 1
                return (200, Self.json(["data": [["id": "account", "name": "Workshop Models"]]]))
            case ("GET", "/api/provider"):
                state.providerReads += 1
                return (200, Self.json(["data": [["id": "fixture", "integrationID": "account", "name": "Other Name"]]]))
            case ("GET", "/api/config"):
                if state.configUnavailableAfterFirstWrite && state.fileWrites == 1 { return (503, Data()) }
                guard let file = state.file, let info = try? OCJSONDocument(file).value else {
                    return (200, Self.json([["type": "directory", "path": "/fixture/.config/opencode"]]))
                }
                return (200, Self.json([["type": "document", "path": "/fixture/.config/opencode/opencode.jsonc",
                                         "info": state.loadedConfig ?? info]]))
            case ("GET", "/api/fs/read/opencode.jsonc"):
                if state.failReadBack, state.fileWrites > 0 {
                    state.failReadBack = false
                    return (503, Data())
                }
                return state.file.map { (200, $0) } ?? (404, Data())
            case ("GET", "/api/fs/read/opencode.json"):
                return (404, Data())
            case ("POST", "/api/rpc/unbound.fallback/getFallbacks"):
                return (200, Self.json(["output": ["revision": 1, "settings": ["fallback": "fixture/b", "planLimit": "ask"]]]))
            case ("POST", "/api/rpc/unbound.limits/listLimits"):
                return (200, Self.json(["output": ["providers": [], "alerts": true]]))
            case ("POST", "/api/experimental/fs/write"):
                guard let body else { return (400, Data()) }
                state.fileWrites += 1
                state.file = state.replaceAfterWrite ?? body
                if state.loseWriteResponse { return (502, Data()) }
                return (204, Data())
            case ("GET", _) where path.hasPrefix("/api/session/"):
                if state.failSelectionReadBack, state.selections > 0 {
                    state.failSelectionReadBack = false
                    return (503, Data())
                }
                let id = String(path.dropFirst("/api/session/".count))
                guard let session = state.sessions[id] else { return (404, Data()) }
                return (200, Self.json(["data": session]))
            case ("POST", "/api/session/root/model"), ("POST", "/api/session/root/agent"):
                guard var session = state.sessions["root"], let body,
                      let payload = try? JSONDecoder().decode(OCValue.self, from: body) else { return (400, Data()) }
                let field = path.hasSuffix("/model") ? "model" : "agent"
                session[field] = payload[field]
                state.sessions["root"] = session
                state.selections += 1
                return (state.loseSelectionResponse ? 502 : 204, Data())
            case ("PATCH", _) where path.hasPrefix("/api/session/"):
                let id = String(path.dropFirst("/api/session/".count))
                guard var session = state.sessions[id], let body,
                      let payload = try? JSONDecoder().decode(OCValue.self, from: body) else {
                    return (400, Data())
                }
                state.patches += 1
                session["metadata"] = payload["metadata"]
                state.sessions[id] = session
                return (204, Data())
            default:
                return (405, Data())
            }
        }
        if latency > 0 {
            // As with OCTaskListWire, only the fixture's single response crosses queues.
            // A canceled request is checked through the mutex before delivery.
            nonisolated(unsafe) let source = self
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(latency)) {
                source.deliver(url: url, status: status, bytes: bytes)
            }
        } else {
            deliver(url: url, status: status, bytes: bytes)
        }
    }

    private func deliver(url: URL, status: Int, bytes: Data) {
        guard !stopped.withLock({ $0 }) else { return }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !bytes.isEmpty { client?.urlProtocol(self, didLoad: bytes) }
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func json(_ value: OCValue) -> Data { (try? JSONEncoder().encode(value)) ?? Data() }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            result.append(contentsOf: buffer.prefix(read))
        }
        return result
    }
}

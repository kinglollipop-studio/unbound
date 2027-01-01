import Foundation
import Testing
@testable import OpenCodeKit

private let routingFixtureKey = "OC_DIRECT_PROJECT_ROUTING_FIXTURE"

private struct StockRoutingFixture: Decodable {
    let version: String
    let port: Int
    let pairingCode: String
    let directory: String
    let siblingDirectory: String
    let heldPrompt: String
    let nextPrompt: String
    let siblingPrompt: String
    let modelEntered: String
    let releaseModel: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[routingFixtureKey] != nil), .timeLimit(.minutes(1)))
@MainActor
func directStockProjectRoutingAppliesWhileBusy() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[routingFixtureKey])
    let fixture = try JSONDecoder().decode(StockRoutingFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    guard (1...65535).contains(fixture.port), let base = URL(string: "http://127.0.0.1:\(fixture.port)") else {
        throw OCError("Invalid stock project routing fixture address.")
    }
    let api = try await OCAPI(baseURL: base, token: OCAPI.redeem(fixture.pairingCode, at: base))
    try #require(try await api.get("/api/info")["version"] == .string(fixture.version))
    let sessions = OCSessionClient(api: api)
    let client = OCModelClient(api: api)
    let first = OCModelReference(providerID: "omlx", modelID: "first")
    let second = OCModelReference(providerID: "omlx", modelID: "second")

    func pinnedRoot(_ directory: String) async throws -> OCSession {
        // A cold location can temporarily return an empty catalog.
        let _: Bool = try await waitForStockRouting("OpenCode did not load Build, Plan and both fixture models.") {
            guard let catalog = try? await client.catalog(directory: directory, includingProviderNames: false),
                  catalog.defaultAgent?.id == "build", catalog.agents.contains(where: { $0.id == "plan" }),
                  catalog.option(first) != nil, catalog.option(second) != nil else { return nil }
            return true
        }
        var appearance = OCSidebarPresentation()
        appearance.project = true
        let row = try await sessions.create(directory: directory, model: first.native, metadata: appearance.metadata())
        return try await client.setSessionAgent("build", session: row)
    }

    func expectSelection(_ session: OCSession, model: OCModelReference, agent: String) {
        #expect(OCModelReference(native: session.model) == model)
        #expect(session.agent == agent)
    }

    func expectReply(_ reply: OCMessage, model: OCModelReference, agent: String) {
        #expect(OCModelReference(native: reply.raw["model"]) == model)
        #expect(reply.raw["agent"] == .string(agent))
    }

    func assistantSteps(in sessionID: String) async throws -> [OCMessage] {
        try await sessions.history(sessionID).rows.filter { $0.type == "assistant" }
    }

    func finishedReply(in sessionID: String, after previous: String? = nil) async throws -> OCMessage {
        try await waitForStockRouting("The native reply did not finish for \(sessionID).") {
            guard let latest = try await assistantSteps(in: sessionID).last, latest.finish == "stop", latest.id != previous,
                  try await sessions.active()[sessionID] == nil else { return nil }
            return latest
        }
    }

    func prompt(_ text: String, in sessionID: String, after previous: String? = nil) async throws -> OCMessage {
        try await sessions.send(sessionID, messageID: OCSessionClient.newMessageID(), text: text)
        return try await finishedReply(in: sessionID, after: previous)
    }

    let root = try await pinnedRoot(fixture.directory)
    let sibling = try await pinnedRoot(fixture.siblingDirectory)
    let file = try await OCFile.read(api: api, directory: fixture.directory, name: "opencode.jsonc")
    let projectURL = URL(fileURLWithPath: fixture.directory).appendingPathComponent(file.name)
    let siblingURL = URL(fileURLWithPath: fixture.siblingDirectory).appendingPathComponent(file.name)
    let siblingBytes = try Data(contentsOf: siblingURL)
    let release = URL(fileURLWithPath: fixture.releaseModel)
    let thread = OCThread(client: sessions, session: root, profile: UUID().uuidString)
    let routing = thread.projectRouting
    let queue = OCModelSettingsSaveQueue()

    func routingResult(_ failure: String) async throws -> Bool {
        let task = try #require(routing.inFlight)
        defer { task.cancel() }
        _ = try await waitForStockRouting(failure, seconds: 6) { routing.inFlight == nil ? true : nil }
        return await task.value
    }

    expectSelection(root, model: first, agent: "build")
    try await sessions.send(root.id, messageID: OCSessionClient.newMessageID(), text: fixture.heldPrompt)
    _ = try await waitForStockRouting("The first step did not reach the provider gate.") {
        FileManager.default.fileExists(atPath: fixture.modelEntered) ? true : nil
    }
    try #require(try await sessions.active()[root.id] != nil)

    thread.startProjectRouting(model: second, agent: nil, save: {
        try await queue.saveCoordinatorRouting(.projectModel(second, agent: "build"), reviewed: file,
                                               projectAgents: .init(initial: "build", inherited: "build"),
                                               request: UUID(), using: client)
    }, accept: { thread.session = $0 })
    try #require(try await routingResult("Routing did not settle while the provider was held."),
                 "\(routing.problem ?? "The project model change failed.")")
    let changedFile = try await OCFile.read(api: api, directory: file.directory, name: file.name)
    let changed = try changedFile.document.value
    let changedBytes = try Data(contentsOf: projectURL)
    try #require(changedBytes == changedFile.original && changedBytes != file.original)
    try #require(OCModelClient.matchesProjectModel(second, agent: "build", in: changed))
    #expect(changed["default_agent"] == "build")
    #expect(changed["agents"]["plan"]["model"] == "omlx/second#medium")
    #expect(String(decoding: changedBytes, as: UTF8.self).hasPrefix("// Keep this project comment"))
    let native = try await sessions.session(root.id)
    try #require(OCModelReference(native: native.model) == second && native.agent == "build")
    #expect(thread.session.id == root.id && thread.session.directory == fixture.directory)
    expectSelection(thread.session, model: second, agent: "build")
    try #require(try await sessions.active()[root.id] != nil)
    try #require(try await sessions.permissions(root.id).isEmpty)
    try Data().write(to: release, options: .atomic)

    // The same first step must still reach its native approval on Build/first.
    let permission = try await waitForStockRouting("The held step did not reach its shell approval.") {
        try await sessions.permissions(root.id).first?["id"].string
    }
    let held = try #require(try await assistantSteps(in: root.id).first)
    expectReply(held, model: first, agent: "build")
    try await sessions.answerPermission(root.id, requestID: permission, decision: .once)
    let continued = try await finishedReply(in: root.id, after: held.id)
    let steps = try await assistantSteps(in: root.id)
    try #require(steps.count == 2 && steps[0].id == held.id && steps[1].id == continued.id)
    expectReply(steps[0], model: first, agent: "build")
    let tools = steps[0].parts.compactMap(\.tool)
    try #require(tools.count == 1 && tools[0].name == "shell" && tools[0].status == "completed")
    #expect(tools[0].output.contains { $0["text"].string?.contains("routing-fixture") == true })
    #expect(try await sessions.permissions(root.id).isEmpty)
    expectReply(continued, model: second, agent: "build")

    let next = try await prompt(fixture.nextPrompt, in: root.id, after: continued.id)
    expectReply(next, model: second, agent: "build")
    expectReply(try await prompt(fixture.siblingPrompt, in: sibling.id), model: first, agent: "build")
    expectSelection(try await sessions.session(sibling.id), model: first, agent: "build")

    let planModel = second.withVariant("medium")
    thread.startProjectRouting(model: planModel, agent: "plan", save: {
        try await queue.saveCoordinatorRouting(.defaultAgent("plan"), reviewed: changedFile, projectAgents: nil,
                                               request: UUID(), using: client)
    }, accept: { thread.session = $0 })
    try #require(try await routingResult("The idle Coordinator Agent change did not settle."),
                 "\(routing.problem ?? "The Coordinator Agent change failed.")")
    expectSelection(try await sessions.session(root.id), model: planModel, agent: "plan")
    let planReply = try await prompt("Reply with the changed Coordinator agent.", in: root.id, after: next.id)
    expectReply(planReply, model: planModel, agent: "plan")
    let planFile = try await OCFile.read(api: api, directory: file.directory, name: file.name)
    let planConfig = try planFile.document.value
    #expect(planConfig["default_agent"] == "plan")
    #expect(planConfig["model"] == changed["model"] && planConfig["agents"] == changed["agents"])

    // Another client changed the native model after the project file was saved.
    let reviewed = try await sessions.session(root.id)
    var conflictingSaves = 0
    thread.startProjectRouting(model: second, agent: "build", save: {
        conflictingSaves += 1
        let saved = try await queue.saveCoordinatorRouting(.defaultAgent("build"), reviewed: planFile, projectAgents: nil,
                                                           request: UUID(), using: client)
        _ = try await client.setSessionModel(first, session: reviewed)
        return saved
    }, accept: { thread.session = $0 })
    let conflict = try await routingResult("Routing did not report the competing native choice.")
    try #require(!conflict)
    #expect(routing.problem?.contains("Saved to the project") == true)
    let conflictedBytes = try Data(contentsOf: projectURL)
    let conflicted = try OCJSONDocument(conflictedBytes).value
    #expect(conflicted["default_agent"] == "build")
    #expect(OCModelClient.matchesProjectModel(second, agent: "build", in: conflicted))

    thread.retryProjectRouting()
    let blocked = try await routingResult("Retry did not settle with the competing native choice.")
    try #require(!blocked)
    let overridden = try await sessions.session(root.id)
    expectSelection(overridden, model: first, agent: "plan")

    _ = try await client.setSessionModel(planModel, session: overridden)
    thread.retryProjectRouting()
    try #require(try await routingResult("Retry did not apply the verified file choice."),
                 "\(routing.problem ?? "Retry did not recover the Coordinator change.")")
    #expect(routing.problem == nil && conflictingSaves == 1)
    expectSelection(try await sessions.session(root.id), model: second, agent: "build")
    #expect(try Data(contentsOf: projectURL) == conflictedBytes)
    #expect(try Data(contentsOf: siblingURL) == siblingBytes)
}

@MainActor
private func waitForStockRouting<T: Sendable>(_ failure: String, seconds: Int = 10,
                                              read: @MainActor () async throws -> T?) async throws -> T {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(seconds))
    while clock.now < deadline {
        if let value = try await read() { return value }
        try await clock.sleep(for: .milliseconds(45))
    }
    throw OCError(failure)
}

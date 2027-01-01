import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
@MainActor
struct OCProjectModelSaveTests {
    private let model = OCModelReference(providerID: "fixture", modelID: "new", variant: "high")
    private let source = Data(#"{"model":"fixture/old","agents":{"build":{"model":"fixture/old"},"plan":{"model":"fixture/keep"}}}"#.utf8)
    private let directory = "/fixture/project"

    @Test func theStartingAgentIsCheckedAgainEvenWhenTheProjectFileDidNotChange() async throws {
        ProjectModelSaveWire.state.withLock { $0 = .init(file: source) }
        let client = try makeClient()
        defer { client.api.transport.retire() }
        let reviewed = OCFile(directory: directory, name: "opencode.jsonc", original: source)
        let catalog = try await client.catalog(directory: directory, includingProviderNames: false)
        let starting = try #require(catalog.defaultAgent?.id)
        #expect(starting == "build")
        let queue = OCModelSettingsSaveQueue()
        let change = OCModelSettings.Change.projectModel(model, agent: starting)
        let request = UUID()
        #expect(queue.enqueue(change, reviewed: reviewed, projectAgents: .init(initial: starting, inherited: starting), id: request))
        // Main Settings changed the inherited agent without changing these project bytes.
        ProjectModelSaveWire.state.withLock { $0.agent = "plan" }

        await queue.drain(using: client)

        #expect(queue.failure?.change == change)
        #expect(queue.failure?.needsReview == true)
        #expect(queue.lastVerifiedRequest != request)
        #expect(queue.displayed(.model) == nil)
        #expect(ProjectModelSaveWire.state.withLock { $0.file == source && $0.writes == 0 })
        await queue.drain(using: client)
        #expect(ProjectModelSaveWire.state.withLock { $0.writes == 0 })

        let current = try await client.catalog(directory: directory, includingProviderNames: false)
        queue.didRead(reviewed, since: OCModelSettingsSaveQueue.readStamp(), reviewing: true)
        #expect(queue.enqueue(.projectModel(model, agent: current.defaultAgent?.id), reviewed: reviewed))
        await queue.drain(using: client)
        await queue.projectModelConfirmation?.value
        let saved = try OCJSONDocument(ProjectModelSaveWire.state.withLock { $0.file }).value
        #expect(saved["agents"]["build"]["model"] == "fixture/old")
        #expect(saved["agents"]["plan"]["model"] == "fixture/new#high")
        #expect(ProjectModelSaveWire.state.withLock { $0.writes == 1 })
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func exactReadBackCompletesTheSaveWhileTheRuntimeReadIsStillHeld(replaced: Bool) async throws {
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        let entered = AsyncStream<Void>.makeStream()
        ProjectModelSaveWire.state.withLock {
            $0 = .init(file: source, beforeConfig: {
                entered.continuation.yield(())
                entered.continuation.finish()
                _ = held.wait(timeout: .now() + 10)
            })
        }
        let client = try makeClient()
        defer { client.api.transport.retire() }
        let reviewed = OCFile(directory: directory, name: "opencode.jsonc", original: source)
        let catalog = try await client.catalog(directory: directory, includingProviderNames: false)
        let parentRead = OCModelSettingsSaveQueue.readStamp()
        let parentFile = OCFile(directory: directory, name: "opencode.jsonc",
                                original: try reviewed.document.editing(["share"], value: "disabled"))
        let preferences = try OCModelPreferences(file: reviewed, configured: reviewed.document.value, global: catalog,
            channelDefault: catalog.nativeDefault, main: .init(directory: "/fixture/main", configured: [:], catalog: catalog))
        let parent = try OCModelPreferences(file: parentFile, configured: parentFile.document.value, global: catalog,
            channelDefault: catalog.nativeDefault, main: preferences.main)
        let change = OCModelSettings.Change.projectModel(model, agent: "build")
        let registry = OCModelSettingsSaveQueue.Registry()
        let queue = registry.queue(file: reviewed)
        queue.didRead(reviewed, since: OCModelSettingsSaveQueue.readStamp())
        let request = UUID()
        #expect(queue.enqueue(change, reviewed: reviewed, id: request))
        let save = Task { await queue.drain(using: client) }
        for await _ in entered.stream { break }

        #expect(!queue.saving)
        #expect(queue.completed == 1)
        #expect(queue.lastVerifiedRequest == request)
        #expect(queue.failure == nil)
        #expect(queue.displayed(.model) == change)
        #expect(preferences.projectChoice?.modelID == "old")
        #expect(registry.queue(file: parentFile).projectModelSettingsChoice(in: parent, readAt: parentRead) == model)
        #expect(!queue.accepts(parentFile))
        #expect(queue.projectModelSettingsChoice(in: parent, readAt: OCModelSettingsSaveQueue.readStamp()) == parent.projectChoice)
        let verified = try #require(queue.file)
        #expect(verified.original == ProjectModelSaveWire.state.withLock { $0.file })
        let config = try verified.document.value
        #expect(config["model"] == "fixture/new#high")
        #expect(config["agents"]["build"]["model"] == "fixture/new#high")
        #expect(config["agents"]["plan"]["model"] == "fixture/keep")

        // A 503 isn't a rejection. Only a different model read back from the file is conclusive.
        if replaced { ProjectModelSaveWire.state.withLock { $0.file = source } }
        held.signal()
        await save.value
        await queue.projectModelConfirmation?.value
        #expect(ProjectModelSaveWire.state.withLock { $0.writes == 1 })
        #expect((registry.queue(file: reviewed).projectModelProblem != nil) == replaced)
        #expect(registry.queue(file: reviewed).projectModelSettingsChoice(in: preferences, readAt: parentRead)
                == (replaced ? preferences.projectChoice : model))
    }

    @Test func retryOfAFailedPreflightCompletesTheOriginalPickerRequest() async throws {
        ProjectModelSaveWire.state.withLock { $0 = .init(file: source, modelStatus: 503) }
        let client = try makeClient()
        defer { client.api.transport.retire() }
        let reviewed = OCFile(directory: directory, name: "opencode.jsonc", original: source)
        let queue = OCModelSettingsSaveQueue()
        let change = OCModelSettings.Change.projectModel(model, agent: "build")
        let request = UUID()
        #expect(queue.enqueue(change, reviewed: reviewed, id: request))
        await queue.drain(using: client)
        let failure = try #require(queue.failure)
        #expect(failure.canRetry)
        #expect(queue.lastVerifiedRequest == nil)
        #expect(ProjectModelSaveWire.state.withLock { $0.writes == 0 })

        ProjectModelSaveWire.state.withLock { $0.modelStatus = 200 }
        #expect(queue.retry(failure))
        await queue.drain(using: client)
        await queue.projectModelConfirmation?.value
        #expect(queue.lastVerifiedRequest == request)
        #expect(queue.failure == nil)
        #expect(ProjectModelSaveWire.state.withLock { $0.writes == 1 })
    }

    @Test func anExactReadBackAfterALostResponseDoesNotPostTheProjectChoiceAgain() async throws {
        ProjectModelSaveWire.state.withLock { $0 = .init(file: source, writeStatus: 502) }
        let client = try makeClient()
        defer { client.api.transport.retire() }
        let reviewed = OCFile(directory: directory, name: "opencode.jsonc", original: source)
        let queue = OCModelSettingsSaveQueue()
        let change = OCModelSettings.Change.projectModel(model, agent: "build")
        let request = UUID()
        #expect(queue.enqueue(change, reviewed: reviewed, id: request))

        await queue.drain(using: client)
        await queue.projectModelConfirmation?.value

        #expect(!queue.saving)
        #expect(queue.lastVerifiedRequest == request)
        #expect(queue.failure == nil)
        #expect(queue.projectModelProblem == nil)
        let verified = queue.file?.original
        #expect(ProjectModelSaveWire.state.withLock { $0.writes == 1 && $0.file == verified })
    }

    private func makeClient() throws -> OCModelClient {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [ProjectModelSaveWire.self]
        return try OCModelClient(api: OCAPI(baseURL: #require(URL(string: "https://project-model-save.invalid")),
                                           token: "fixture-only", transport: URLSession(configuration: settings)))
    }
}

private final class ProjectModelSaveWire: URLProtocol {
    struct State: Sendable {
        var file: Data
        var beforeConfig: (@Sendable () -> Void)?
        var agent = "build"
        var writes = 0
        var writeStatus = 204
        var modelStatus = 200
    }

    static let state = Mutex(State(file: Data()))

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "project-model-save.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let directory = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "location[directory]" }?.value ?? ""
        if url.path == "/api/config" {
            let start = Self.state.withLock { state in
                defer { state.beforeConfig = nil }
                return state.beforeConfig
            }
            start?()
        }
        let (status, data) = Self.state.withLock { state -> (Int, Data) in
            let location: OCValue = ["directory": .string(directory)]
            switch (request.httpMethod, url.path) {
            case ("GET", "/api/model"):
                if state.modelStatus != 200 { return (state.modelStatus, Data()) }
                return (200, Self.json(["location": location, "data": [
                    ["providerID": "fixture", "id": "new", "enabled": true, "variants": [["id": "high"]]]
                ]]))
            case ("GET", "/api/model/default"):
                return (200, Self.json(["location": location, "data": ["providerID": "fixture", "id": "old"]]))
            case ("GET", "/api/agent"):
                let build: OCValue = ["id": "build", "mode": "primary"]
                let plan: OCValue = ["id": "plan", "mode": "primary"]
                return (200, Self.json(["location": location, "data": .array(state.agent == "build" ? [build, plan] : [plan, build])]))
            case ("GET", "/api/config"): return (503, Data())
            case ("GET", "/api/fs/read/opencode.jsonc"): return (200, state.file)
            case ("POST", "/api/experimental/fs/write"):
                guard let body = requestBody() else { return (400, Data()) }
                state.file = body
                state.writes += 1
                return (state.writeStatus, Data())
            default: return (405, Data())
            }
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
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

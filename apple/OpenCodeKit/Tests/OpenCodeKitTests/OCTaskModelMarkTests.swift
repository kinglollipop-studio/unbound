import Foundation
import Synchronization
import Testing
#if os(macOS)
import AppKit
import SwiftUI
#endif
@testable import OpenCodeKit

struct OCTaskModelMarkTests {
    @Test func makerFollowsEachModelMaker() throws {
        #expect(OCModelMakerResolver.maker(providerID: "deepseek", modelID: "deepseek-chat") == .deepseek)
        #expect(OCModelMakerResolver.maker(providerID: "openai", modelID: "gpt-6.2-sol") == .openai)
        #expect(OCModelMakerResolver.maker(providerID: "openai", modelID: "o3-mini") == .openai)
        #expect(OCModelMakerResolver.maker(providerID: "claude-agent", modelID: "opus-5.6") == .claude)
        #expect(OCModelMakerResolver.maker(providerID: "anthropic", modelID: "claude-sonnet-4-5") == .claude)
        #expect(OCModelMakerResolver.maker(providerID: "xai", modelID: "grok-4.1-fast") == .grok)
    }

    @Test func makerIgnoresTheResellerAndReadsTheModel() {
        #expect(OCModelMakerResolver.maker(providerID: "openscale", modelID: "deepseek/deepseek-v4.1-flash") == .deepseek)
        #expect(OCModelMakerResolver.maker(providerID: "routerplus", modelID: "claude-opus-5.6") == .claude)
        #expect(OCModelMakerResolver.maker(providerID: "openrouter", modelID: "openai/gpt-6.2-sol") == .openai)
        #expect(OCModelMakerResolver.maker(providerID: "openrouter", modelID: "x-ai/grok-4.1-fast") == .grok)
        #expect(OCModelMakerResolver.maker(providerID: "openscale", modelID: "unknown-model") == .other)
    }

    @Test func localAndUnknownModelsGetTheNeutralChipWithTheirOwnSpokenName() {
        let local = OCModelMakerResolver.maker(providerID: "omlx", modelID: "muse")
        #expect(local == .local)
        #expect(local?.spokenName == "Local model")
        #expect(OCModelMakerResolver.maker(providerID: "ollama", modelID: "deepseek-r1") == .local)
        #expect(OCModelMakerResolver.maker(providerID: "local", modelID: "local-model") == .local)
        let other = OCModelMakerResolver.maker(providerID: "custom-seller", modelID: "mystery-model")
        #expect(other == .other)
        #expect(other?.spokenName == "Other model")
        #expect(OCModelMakerResolver.maker(providerID: "openscale", modelID: "glm-4.6") == .other)
    }

    @Test func missingModelShowsNoMark() throws {
        let session = try OCSession(raw: ["id": "ses_missing"])
        #expect(OCModelMakerResolver.maker(for: session) == nil)
        #expect(OCModelMakerResolver.maker(providerID: "", modelID: "deepseek-chat") == nil)
        #expect(OCModelMakerResolver.maker(providerID: "deepseek", modelID: "  ") == nil)
        #expect(OCModelMakerResolver.maker(for: .null) == nil)
    }

    @Test func changingTheModelChangesTheMark() throws {
        var raw: OCValue = ["id": "ses_changing", "model": ["providerID": "deepseek", "id": "deepseek-v4.1-flash"]]
        #expect(OCModelMakerResolver.maker(for: try OCSession(raw: raw)) == .deepseek)
        // A backup model taking over updates the session model.
        raw["model"] = ["providerID": "claude-agent", "id": "opus-5.6"]
        #expect(OCModelMakerResolver.maker(for: try OCSession(raw: raw)) == .claude)
        raw["model"] = ["providerID": "openscale", "id": "gpt-6.2-sol"]
        #expect(OCModelMakerResolver.maker(for: try OCSession(raw: raw)) == .openai)
        raw["model"] = .null
        #expect(OCModelMakerResolver.maker(for: try OCSession(raw: raw)) == nil)
    }

    @Test func missingModelUsesWhatRanBeforeTheCurrentAgentOrDefault() throws {
        let deepseek = OCModelReference(providerID: "openscale", modelID: "deepseek/deepseek-v4.1-flash")
        let claude = OCModelReference(providerID: "claude-agent", modelID: "opus-5.6")
        let openai = OCModelReference(providerID: "openai", modelID: "gpt-6.2-sol")
        let original = try catalog(agentModel: claude, defaultModel: deepseek)
        let changed = try catalog(agentModel: deepseek, defaultModel: claude)
        let session = try OCSession(raw: [
            "id": "ses_inherited", "agent": "build", "location": ["directory": "/fixture/project"],
        ])

        #expect(OCModelMakerResolver.maker(for: session, catalog: original) == .claude)
        #expect(OCModelMakerResolver.maker(for: session, catalog: original, observed: openai) == .openai)
        // A finished task whose real model is known keeps its mark after defaults move.
        #expect(OCModelMakerResolver.maker(for: session, catalog: changed, observed: openai) == .openai)
    }

    @Test func missingModelFallsBackToTheAgentThenTheFoldersDefault() throws {
        let deepseek = OCModelReference(providerID: "openscale", modelID: "deepseek/deepseek-v4.1-flash")
        let claude = OCModelReference(providerID: "claude-agent", modelID: "opus-5.6")
        let openai = OCModelReference(providerID: "openai", modelID: "gpt-6.2-sol")
        let withAgent = try catalog(agentModel: claude, defaultModel: deepseek)
        let withoutAgent = try catalog(agentModel: nil, defaultModel: deepseek)
        let build = try OCSession(raw: ["id": "ses_build", "agent": "build"])
        let plan = try OCSession(raw: ["id": "ses_plan", "agent": "plan"])
        let plain = try OCSession(raw: ["id": "ses_plain"])
        let stored = try OCSession(raw: ["id": "ses_stored", "agent": "build", "model": openai.native])

        #expect(OCModelMakerResolver.maker(for: build, catalog: withAgent) == .claude)
        #expect(OCModelMakerResolver.maker(for: plan, catalog: withAgent) == .deepseek)
        #expect(OCModelMakerResolver.maker(for: plain, catalog: withAgent) == .claude)
        #expect(OCModelMakerResolver.maker(for: build, catalog: withoutAgent) == .deepseek)
        // A stored choice wins over an inherited model.
        #expect(OCModelMakerResolver.maker(for: stored, catalog: withAgent, observed: claude) == .openai)
        #expect(OCModelMakerResolver.maker(for: build, catalog: nil, observed: nil) == nil)
    }

    @Test @MainActor func onlyAModelChangeNotifiesTaskMarkViews() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture",
                            transport: URLSession(configuration: .ephemeral))
        let session = try OCSession(raw: ["id": "ses_steps"])
        let deepseek = OCModelReference(providerID: "openscale", modelID: "deepseek/deepseek-v4.1-flash")
        let openai = OCModelReference(providerID: "openai", modelID: "gpt-6.2-sol")
        func makeModels() -> OCTaskModels {
            OCTaskModels(api: api, catalogs: OCCatalogChanges())
        }
        // Subsequent steps on the same model do not invalidate the mark.
        let same = makeModels()
        let sameNotifications = Mutex(0)
        func trackSame() {
            withObservationTracking {
                _ = same.maker(for: session)
            } onChange: {
                sameNotifications.withLock { $0 += 1 }
            }
        }
        trackSame()
        same.observe(OCTaskObservedModel(model: deepseek, messageID: "msg_1",
                                         at: Date(timeIntervalSince1970: 1)), for: session.id)
        #expect(same.maker(for: session) == .deepseek)
        #expect(sameNotifications.withLock { $0 } == 1)
        trackSame()
        for index in 2...25 {
            same.observe(OCTaskObservedModel(model: deepseek, messageID: "msg_\(index)",
                                             at: Date(timeIntervalSince1970: Double(index))), for: session.id)
        }
        #expect(sameNotifications.withLock { $0 } == 1)

        // A new model reference publishes exactly one change.
        let changed = makeModels()
        let changedNotifications = Mutex(0)
        func trackChanged() {
            withObservationTracking {
                _ = changed.maker(for: session)
            } onChange: {
                changedNotifications.withLock { $0 += 1 }
            }
        }
        trackChanged()
        changed.observe(OCTaskObservedModel(model: deepseek, messageID: "msg_26",
                                            at: Date(timeIntervalSince1970: 26)), for: session.id)
        #expect(changedNotifications.withLock { $0 } == 1)
        trackChanged()
        changed.observe(OCTaskObservedModel(model: openai, messageID: "msg_27",
                                            at: Date(timeIntervalSince1970: 27)), for: session.id)
        #expect(changed.maker(for: session) == .openai)
        #expect(changedNotifications.withLock { $0 } == 2)

        // A late older step never overwrites a newer model or notifies views.
        let ordered = makeModels()
        let orderedNotifications = Mutex(0)
        ordered.observe(OCTaskObservedModel(model: openai, messageID: "msg_30",
                                            at: Date(timeIntervalSince1970: 30)), for: session.id)
        withObservationTracking {
            _ = ordered.maker(for: session)
        } onChange: {
            orderedNotifications.withLock { $0 += 1 }
        }
        ordered.observe(OCTaskObservedModel(model: deepseek, messageID: "msg_27",
                                            at: Date(timeIntervalSince1970: 27)), for: session.id)
        ordered.observe(OCTaskObservedModel(model: openai, messageID: "msg_31",
                                            at: Date(timeIntervalSince1970: 31)), for: session.id)
        #expect(ordered.maker(for: session) == .openai)
        #expect(orderedNotifications.withLock { $0 } == 0)
    }

    @Test func theNewestAssistantStepNamesItsModel() throws {
        let openai = OCModelReference(providerID: "openai", modelID: "gpt-6.2-sol")
        let deepseek = OCModelReference(providerID: "openscale", modelID: "deepseek/deepseek-v4.1-flash")
        let newest: OCValue = ["id": "msg_new", "type": "assistant", "model": openai.native,
                               "time": ["created": 2_000]]
        let older: OCValue = ["id": "msg_old", "type": "assistant", "model": deepseek.native,
                              "time": ["created": 1_000]]
        let observed = try #require(OCTaskObservedModel.latestAssistant(inNewestFirst: [newest, older]))
        #expect(observed.model == openai)
        #expect(observed.messageID == "msg_new")
        #expect(observed.at == Date(timeIntervalSince1970: 2))
        let chronological = [try OCMessage(raw: older), try OCMessage(raw: newest)]
        #expect(OCTaskObservedModel.latestAssistant(in: chronological)?.model == openai)
        // Stock reads the newest assistant step's model even when that step has none.
        let withoutModel: OCValue = ["id": "msg_newest", "type": "assistant", "time": ["created": 3_000]]
        let withMissingNewest = chronological + [try OCMessage(raw: withoutModel)]
        #expect(OCTaskObservedModel.latestAssistant(inNewestFirst: [withoutModel, newest, older]) == nil)
        #expect(OCTaskObservedModel.latestAssistant(in: withMissingNewest) == nil)
    }

    @Test @MainActor func taskMarksShareOneCatalogReadAndKeepAKnownModelAcrossDefaultChanges() async throws {
        OCTaskModelsWire.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OCTaskModelsWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://task-models.invalid")), token: "fixture",
                            transport: URLSession(configuration: config))
        let changes = OCCatalogChanges()
        let models = OCTaskModels(api: api, catalogs: changes)
        let directory = "/fixture/project"
        let location: OCValue = ["directory": .string(directory)]
        let build = try OCSession(raw: ["id": "ses_build", "agent": "build", "location": location])
        let plan = try OCSession(raw: ["id": "ses_plan", "agent": "plan", "location": location])
        let stored = try OCSession(raw: ["id": "ses_stored", "agent": "build", "location": location,
                                        "model": ["providerID": "xai", "id": "grok-4.1-fast"]])

        await withTaskGroup(of: Void.self) { group in
            for session in [build, plan, stored] {
                group.addTask { await models.prepare(for: session) }
            }
        }
        let first = OCTaskModelsWire.state.withLock { $0.requests }
        #expect(first.sorted() == ["/api/agent", "/api/model", "/api/model/default"])
        #expect(models.maker(for: build) == .claude)
        #expect(models.maker(for: plan) == .deepseek)
        #expect(models.maker(for: stored) == .grok)

        await models.prepare(for: build)
        await models.prepare(for: plan)
        #expect(OCTaskModelsWire.state.withLock { $0.requests.count } == 3)

        let openai = OCModelReference(providerID: "openai", modelID: "gpt-6.2-sol")
        models.observe(OCTaskObservedModel(model: openai, messageID: "msg_latest",
                                           at: Date(timeIntervalSince1970: 10)), for: plan.id)
        #expect(models.maker(for: plan) == .openai)
        OCTaskModelsWire.state.withLock { $0.defaultModel = ["providerID": "claude-agent", "id": "opus-5.6"] }
        _ = changes.enqueue("model.updated", directory: directory, data: .null)
        changes.publish()
        let newer = try OCSession(raw: ["id": "ses_new", "agent": "plan", "location": location])
        await models.prepare(for: newer)
        #expect(models.maker(for: newer) == .claude)
        #expect(models.maker(for: plan) == .openai)
        #expect(OCTaskModelsWire.state.withLock { $0.requests.count } == 6)
    }

    private func catalog(agentModel: OCModelReference?, defaultModel: OCModelReference) throws -> OCModelCatalog {
        let references = [
            OCModelReference(providerID: "openscale", modelID: "deepseek/deepseek-v4.1-flash"),
            OCModelReference(providerID: "claude-agent", modelID: "opus-5.6"),
            OCModelReference(providerID: "openai", modelID: "gpt-6.2-sol"),
        ]
        let models = try references.map { reference in
            try #require(OCModelOption(native: [
                "providerID": .string(reference.providerID), "id": .string(reference.modelID), "enabled": true,
            ]))
        }
        var build: OCValue = ["id": "build", "mode": "primary"]
        build["model"] = agentModel?.native ?? .null
        let agent = try #require(OCModelAgent(native: build))
        return OCModelCatalog(models: models, agents: [agent],
                              nativeDefault: OCModelDefault(native: defaultModel.native))
    }

    @Test func aRowPutsTheMarkOnTheQuietLineOrAfterTheTitle() {
        #expect(OCTaskRowModelPlacement.place(hasSecondLine: true) == .quietLine)
        #expect(OCTaskRowModelPlacement.place(hasSecondLine: false) == .title)
    }

    @Test func modelLineNamesTheModelAndItsConnection() throws {
        var data = OCTaskModelLineData()
        data.modelNames["openscale/deepseek-v4.1-flash"] = "DeepSeek V4.1 Flash"
        data.providerNames["openscale"] = "OpenScale Unlimited"
        let deepseek = OCModelReference(providerID: "openscale", modelID: "deepseek-v4.1-flash")
        let deepseekLine = try #require(OCTaskModelLineResolver.resolve(model: deepseek, data: data))
        #expect(deepseekLine.maker == .deepseek)
        #expect(deepseekLine.text == "DeepSeek V4.1 Flash · OpenScale Unlimited")

        data.modelNames["claude-agent/opus-5.6"] = "Claude Opus 5.6"
        data.providerNames["claude-agent"] = "Claude Agent"
        data.claudeAccountPins["claude-agent/opus-5.6"] = ["high": "claude-1", "": "claude-1"]
        data.claudeAccountNames["claude-1"] = "Claude 1"
        let claude = OCModelReference(providerID: "claude-agent", modelID: "opus-5.6", variant: "high")
        let claudeLine = try #require(OCTaskModelLineResolver.resolve(model: claude, data: data))
        #expect(claudeLine.maker == .claude)
        #expect(claudeLine.text == "Claude Opus 5.6 · Claude 1")
    }

    @Test func aClaudeVariantWithoutItsOwnAccountPinKeepsTheConnectionName() throws {
        var data = OCTaskModelLineData()
        data.modelNames["claude-agent/opus-5.6"] = "Claude Opus 5.6"
        data.providerNames["claude-agent"] = "Claude Agent"
        data.claudeAccountPins["claude-agent/opus-5.6"] = ["": "claude-1"]
        data.claudeAccountNames["claude-1"] = "Claude 1"
        let claude = OCModelReference(providerID: "claude-agent", modelID: "opus-5.6", variant: "high")
        let line = try #require(OCTaskModelLineResolver.resolve(model: claude, data: data))
        #expect(line.maker == .claude)
        #expect(line.text == "Claude Opus 5.6 · Claude Agent")
    }

    @Test func anUnnamedClaudeAccountUsesItsConnectionName() throws {
        var data = OCTaskModelLineData()
        data.modelNames["claude-agent/opus-5.6"] = "Claude Opus 5.6"
        data.providerNames["claude-agent"] = "Claude Agent"
        data.claudeAccountPins["claude-agent/opus-5.6"] = ["": "claude-1"]
        let claude = OCModelReference(providerID: "claude-agent", modelID: "opus-5.6")
        let line = try #require(OCTaskModelLineResolver.resolve(model: claude, data: data))
        #expect(line.text == "Claude Opus 5.6 · Claude Agent")
    }

    @Test func modelLineFallsBackToTheModelReferenceWhenNamesAreUnavailable() throws {
        let model = OCModelReference(providerID: "routerplus", modelID: "claude-opus-5.6")
        let line = try #require(OCTaskModelLineResolver.resolve(model: model, data: nil))
        #expect(line.maker == .claude)
        #expect(line.text == "claude-opus-5.6 · routerplus")
    }

    @Test func openTaskNamesAreReadOncePerDirectoryAndRevision() async throws {
        OCTaskModelWire.paths.withLock { $0 = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OCTaskModelWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://task-model.invalid")), token: "fixture",
                            transport: URLSession(configuration: config))
        let reader = OCTaskModelDetailsReader()
        let directory = "/fixture/project"
        let first = try #require(await reader.read(api: api, directory: directory, revision: 1,
                                                   online: true, needsClaudeNames: false))
        let deepseek = OCModelReference(providerID: "openscale", modelID: "deepseek-v4.1-flash")
        let line = try #require(OCTaskModelLineResolver.resolve(model: deepseek, data: first))
        #expect(line.text == "DeepSeek V4.1 Flash · OpenScale Unlimited")
        #expect(first.claudeAccountPins["claude-agent/opus-5.6"]?["high"] == "claude-1")
        #expect(first.claudeAccountPins["claude-agent/opus-5.6"]?[""] == "claude-1")
        let paths = OCTaskModelWire.paths.withLock { $0 }
        #expect(paths.count == 3)
        #expect(Set(paths) == ["/api/model", "/api/provider", "/api/integration"])

        let second = try #require(await reader.read(api: api, directory: directory, revision: 1,
                                                    online: true, needsClaudeNames: false))
        #expect(second == first)
        #expect(OCTaskModelWire.paths.withLock { $0.count } == 3)
        #expect(await reader.cached(api: api, directory: directory, revision: 1, needsClaudeNames: false) == first)
    }
}

private final class OCTaskModelWire: URLProtocol {
    static let paths = Mutex<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "task-model.invalid" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.paths.withLock { $0.append(url.path) }
        let body: String
        switch url.path {
        case "/api/model":
            body = #"""
            {"location":{"directory":"/fixture/project"},"data":[
              {"providerID":"openscale","id":"deepseek-v4.1-flash","name":"DeepSeek V4.1 Flash","enabled":true},
              {"providerID":"claude-agent","id":"opus-5.6","name":"Claude Opus 5.6","enabled":true,
               "package":"aisdk:@opencode/claude-agent","settings":{"configDir":"~/.claude"},"variants":[{"id":"high"}]}
            ]}
            """#
        case "/api/integration":
            body = #"{"location":{"directory":"/fixture/project"},"data":[]}"#
        case "/api/provider":
            body = #"""
            {"location":{"directory":"/fixture/project"},"data":[
              {"id":"openscale","name":"OpenScale Unlimited","activation":"auto"},
              {"id":"claude-agent","name":"Claude Agent","activation":"auto"}
            ]}
            """#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        let bytes = Data(body.utf8)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": String(bytes.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class OCTaskModelsWire: URLProtocol {
    struct State: Sendable {
        var requests: [String] = []
        var buildModel: OCValue = ["providerID": "claude-agent", "id": "opus-5.6"]
        var defaultModel: OCValue = ["providerID": "openscale", "id": "deepseek/deepseek-v4.1-flash"]
    }

    static let state = Mutex(State())

    static func reset() {
        state.withLock { $0 = State() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "task-models.invalid",
              let directory = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "location[directory]" })?.value else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let location: OCValue = ["directory": .string(directory)]
        let (status, response): (Int, OCValue) = Self.state.withLock { state in
            state.requests.append(url.path)
            switch url.path {
            case "/api/model":
                return (200, ["location": location, "data": [
                    ["providerID": "openscale", "id": "deepseek/deepseek-v4.1-flash", "enabled": true],
                    ["providerID": "claude-agent", "id": "opus-5.6", "enabled": true],
                ]])
            case "/api/agent":
                return (200, ["location": location, "data": [
                    ["id": "build", "mode": "primary", "model": state.buildModel],
                    ["id": "plan", "mode": "primary", "model": .null],
                ]])
            case "/api/model/default":
                return (200, ["location": location, "data": state.defaultModel])
            default:
                return (404, ["message": "No fixture for this path"])
            }
        }
        let bytes = try? JSONEncoder().encode(response)
        guard let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                         headerFields: ["Content-Type": "application/json"]),
              let bytes else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

#if os(macOS)
@Suite(.serialized) @MainActor
struct OCTaskModelMarkLayoutTests {
    private func fixtureAPI() throws -> OCAPI {
        try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture",
                  transport: URLSession(configuration: .ephemeral))
    }

    private func record(model: OCValue, status: OCTaskStatus) throws -> OCTaskRecord {
        let channel = try OCSession(raw: ["id": "ses_channel", "title": "Project"])
        var raw: OCValue = ["id": "ses_task", "parentID": "ses_channel", "title": "Check the release"]
        raw["model"] = model
        let session = try OCSession(raw: raw)
        return OCTaskRecord(session: session, channel: channel, status: status, decision: nil)
    }

    private func height(of view: some View) -> CGFloat {
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 358, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        return host.fittingSize.height
    }

    @Test(arguments: [true, false], [DynamicTypeSize.large, DynamicTypeSize.accessibility5])
    func aMarkDoesNotChangeRowHeight(working: Bool, typeSize: DynamicTypeSize) throws {
        let status: OCTaskStatus = working ? .working : .idle
        let api = try fixtureAPI()
        let client = OCSessionClient(api: api)
        let models: [OCValue] = [
            .null,
            ["providerID": "deepseek", "id": "deepseek-v4.1-flash"],
            ["providerID": "claude-agent", "id": "opus-5.6"],
            ["providerID": "openscale", "id": "gpt-6.2-sol"],
            ["providerID": "xai", "id": "grok-4.1-fast"],
            ["providerID": "omlx", "id": "muse"],
        ]
        var heights: [CGFloat] = []
        for model in models {
            let task = try record(model: model, status: status)
            let row = OCTaskRow(task: task, showChannel: false, stale: true, client: client, locations: nil,
                                canRead: { _ in false }, showStatus: true, unread: false)
                .environment(\.duetPalette, .light)
                .environment(\.scenePhase, .background)
                .dynamicTypeSize(typeSize)
                .frame(width: 358)
            heights.append(height(of: row))
        }
        let first = try #require(heights.first)
        #expect(first > 0)
        #expect(heights.allSatisfy { abs($0 - first) < 0.5 })
    }

    @Test(arguments: [true, false], [DynamicTypeSize.large, DynamicTypeSize.accessibility5])
    func aRowIsNoTallerThanBeforeTheMark(working: Bool, typeSize: DynamicTypeSize) throws {
        let api = try fixtureAPI()
        let task = try record(model: ["providerID": "deepseek", "id": "deepseek-v4.1-flash"],
                              status: working ? .working : .idle)
        let row = OCTaskRow(task: task, showChannel: false, stale: true, client: OCSessionClient(api: api),
                            locations: nil, canRead: { _ in false }, showStatus: true, unread: false)
            .environment(\.duetPalette, .light)
            .environment(\.scenePhase, .background)
            .dynamicTypeSize(typeSize)
            .frame(width: 358)
        let content = VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(verbatim: "Check the release")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(DuetPalette.light.ink)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if working {
                Text(verbatim: "Working")
                    .font(.footnote)
                    .foregroundStyle(DuetPalette.light.muted)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        let before = HStack(alignment: .top, spacing: 11) {
            OCTaskRing(status: working ? .working : .idle, size: 18).padding(.top, 3)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
        .environment(\.duetPalette, .light)
        .dynamicTypeSize(typeSize)
        .frame(width: 358)
        let now = height(of: row), previously = height(of: before)
        #expect(now > 0 && previously > 0)
        #expect(now <= previously + 0.1)
    }

    @Test func theMarkFitsTheLargestTextSize() throws {
        func size(_ typeSize: DynamicTypeSize) -> CGSize {
            let host = NSHostingView(rootView: OCModelMark(maker: .claude).dynamicTypeSize(typeSize))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize
        }
        let normal = size(.large), largest = size(.accessibility5)
        #expect(normal.width > 0 && normal.height > 0)
        #expect(largest.width >= normal.width)
        #expect(largest.height >= normal.height)
    }

    private func accessibilityText(of view: some View) -> String {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 358, height: 200),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.contentView = nil; window.close() }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        var nodes: [Any] = [window]
        var seen = Set<ObjectIdentifier>()
        var labels: [String] = []
        while let candidate = nodes.popLast() {
            let node = candidate as AnyObject
            guard seen.insert(ObjectIdentifier(node)).inserted else { continue }
            if let label = node.accessibilityLabel?(), label.contains("model") || label.contains("DeepSeek") {
                labels.append(label)
            }
            if let children = node.accessibilityChildren?() { nodes.append(contentsOf: children.reversed()) }
        }
        return labels.joined(separator: " | ")
    }

    @Test(arguments: [true, false])
    func voiceOverReadsTheMakerOncePerRow(working: Bool) throws {
        let api = try fixtureAPI()
        let task = try record(model: ["providerID": "deepseek", "id": "deepseek-v4.1-flash"],
                              status: working ? .working : .idle)
        let row = OCTaskRow(task: task, showChannel: false, stale: true, client: OCSessionClient(api: api),
                            locations: nil, canRead: { _ in false }, showStatus: true, unread: false)
            .environment(\.duetPalette, .light)
            .environment(\.accessibilityEnabled, true)
            .frame(width: 358)
        let all = accessibilityText(of: row)
        let count = all.components(separatedBy: "DeepSeek").count - 1
        #expect(count == 1, "Expected one DeepSeek label, got: \(all)")
    }

    @Test func aMissingModelRowShowsTheObservedModelInsteadOfAGap() throws {
        let api = try fixtureAPI()
        let task = try record(model: .null, status: .done)
        let models = OCTaskModels(api: api, catalogs: OCCatalogChanges())
        models.observe(OCTaskObservedModel(
            model: OCModelReference(providerID: "deepseek", modelID: "deepseek-v4.1-flash"),
            messageID: "msg_model", at: nil
        ), for: task.id)
        let row = OCTaskRow(task: task, showChannel: false, stale: true, client: OCSessionClient(api: api),
                            locations: nil, canRead: { _ in false }, showStatus: true, unread: false,
                            taskModels: models)
            .environment(\.duetPalette, .light)
            .environment(\.accessibilityEnabled, true)
            .frame(width: 358)
        let all = accessibilityText(of: row)
        #expect(all.components(separatedBy: "DeepSeek").count - 1 == 1, "Expected one DeepSeek label, got: \(all)")
    }

    @Test(arguments: [true, false])
    func voiceOverNamesTheNeutralChipByProvider(local: Bool) throws {
        let api = try fixtureAPI()
        let model: OCValue = local ? ["providerID": "omlx", "id": "muse"]
            : ["providerID": "openscale", "id": "glm-4.6"]
        let task = try record(model: model, status: .working)
        let row = OCTaskRow(task: task, showChannel: false, stale: true, client: OCSessionClient(api: api),
                            locations: nil, canRead: { _ in false }, showStatus: true, unread: false)
            .environment(\.duetPalette, .light)
            .environment(\.accessibilityEnabled, true)
            .frame(width: 358)
        let all = accessibilityText(of: row)
        let expected = local ? "Local model" : "Other model"
        let wrong = local ? "Other model" : "Local model"
        #expect(all.components(separatedBy: expected).count - 1 == 1, "Expected one \(expected), got: \(all)")
        #expect(!all.contains(wrong), "Did not expect \(wrong), got: \(all)")
    }
}
#endif

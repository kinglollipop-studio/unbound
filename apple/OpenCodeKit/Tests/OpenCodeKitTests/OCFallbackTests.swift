import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private func settings(_ value: OCValue) throws -> OCFallbackSettings {
    try #require(OCFallbackSettings(["revision": 3, "settings": value]))
}

@Test func anAgentUsesItsOwnFallbackBeforeTheDefault() throws {
    let saved = try settings(["fallback": "cloud/default", "planLimit": "continue",
                              "agents": ["explore": "local/org/own#high", "plan": "off"]])
    #expect(saved.model(for: "explore") == OCModelReference(providerID: "local", modelID: "org/own", variant: "high"))
    #expect(saved.model(for: "build")?.key == "cloud/default")
    #expect(saved.model(for: "plan") == nil && saved.choice("plan") == .off)
    #expect(saved.model(for: "proactive") == nil)
    #expect(saved.planLimit == .keepGoing && saved.revision == 3)
}

@Test func aPlanThatRunsOutAsksFirstAndNothingIsChosen() throws {
    let saved = try settings([:])
    #expect(saved.planLimit == .ask && saved.standard == nil && saved.choice("build") == .inherit)
    #expect(OCFallbackSettings(["settings": [:]]) == nil)
    // An older plugin never lists the choice, so the menu stays away.
    #expect(!saved.offersPlanLimit)
    #expect(try settings(["planLimit": "ask"]).offersPlanLimit)
}

@Test func fallbackChoicesUseThePluginsForm() {
    #expect(OCFallbackChoice.inherit.value == .null)
    #expect(OCFallbackChoice.off.value == "off")
    #expect(OCFallbackChoice.model(.init(providerID: "a", modelID: "b/c", variant: "high")).value == "a/b/c#high")
}

@Test func aFallbackMatchingItsPrimaryIsInactiveEvenWithDifferentEffort() throws {
    let fallback = try #require(OCModelOption(native: [
        "providerID": "cloud", "id": "spare", "enabled": true, "variants": [["id": "high"]]
    ]))
    let choice = fallback.reference.withVariant("high")
    let catalog = OCModelCatalog(models: [fallback], agents: [], nativeDefault: nil)
    let previous = OCModelReference(providerID: "local", modelID: "spare")
    #expect(OCModelSettings.fallbackWarning(choice, primary: previous, in: catalog) == nil)
    #expect(OCModelSettings.fallbackWarning(choice, primary: fallback.reference, in: catalog) ==
            "Inactive. Same as the primary model.")
}

@Test func onlySwitchesThePluginMadeAreExplained() throws {
    func row(_ id: String, _ model: String, _ created: Int) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": "model-switched", "time": ["created": .number(Decimal(created))],
                            "model": ["providerID": "p", "id": .string(model)]])
    }
    func change(_ to: String, _ at: Int, _ reason: OCValue) throws -> OCFallbackChange {
        try #require(OCFallbackChange(["at": .number(Decimal(at)), "from": ["providerID": "p", "id": "old"], "fromName": "Old",
                                       "to": ["providerID": "p", "id": .string(to)], "toName": .string(to.capitalized), "reason": reason]))
    }
    let rows = try [row("mine", "spare", 1_000_000), row("auto", "spare", 2_000_000), row("back", "old", 3_000_000)]
    let found = try OCFallbackChange.matched([change("spare", 2_000_040, "limit"), change("old", 3_000_020, "recovered")], to: rows)
    #expect(Set(found.keys) == ["auto", "back"])
    #expect(found["auto"]?.title == "Switched to Spare" && found["auto"]?.detail == "Old reached its limit.")
    #expect(found["back"]?.title == "Back to Old" && found["back"]?.detail == nil)

    let update = try #require(OCConversationUpdate(rows[1], sessions: [])).explained(by: #require(found["auto"]))
    #expect(update.title == "Switched to Spare" && update.detail == "Old reached its limit.")
    #expect(update.fields.map(\.1) == ["Old", "Spare"] && update.technical.contains(where: { $0.1 == "p/spare" }))

    let links = OCTranscriptChildIndex(messages: rows, children: [], parentID: "chat")
    #expect(OCConversationRows.visible(rows, links: links).isEmpty)
    #expect(OCConversationRows.visible(rows, links: links, fallbacks: Set(found.keys)).map(\.id) == ["auto", "back"])
}

@Test func newChatsFallbackUsesTheStartingAgentsOwnOverride() throws {
    let build = try #require(OCModelAgent(native: ["id": "build", "mode": "primary"]))
    let proactive = try #require(OCModelAgent(native: ["id": "proactive", "mode": "primary"]))
    let off = try settings(["fallback": "cloud/a", "agents": ["build": "off"]])
    let own = try settings(["fallback": "cloud/a", "agents": ["build": "cloud/b"]])
    let inherited = try settings(["fallback": "cloud/a"])
    #expect(OCModelSettings.fallbackOwner(build, in: off)?.id == "build")
    #expect(OCModelSettings.fallbackOwner(build, in: own)?.id == "build")
    #expect(OCModelSettings.fallbackOwner(build, in: inherited) == nil)
    #expect(OCModelSettings.fallbackOwner(nil, in: off) == nil)
    #expect(OCModelSettings.fallbackOwner(proactive, in: inherited)?.id == "proactive")
}

@Test func aProjectOnlyAgentInheritsOrOverridesWithoutChangingTheServerModel() throws {
    let project = try #require(OCFallbackSettings([
        "revision": 3, "projectSessionID": "root",
        "settings": ["fallback": "claude-1/sonnet", "agents": ["general": "claude-1/opus"]],
        "projectAgents": ["reviewer": "claude-2/sonnet#medium", "explore": "off"],
    ], projectSessionID: "root"))

    #expect(project.projectChoice("reviewer").reference?.key == "claude-2/sonnet")
    #expect(project.projectModel(for: "reviewer")?.variant == "medium")
    #expect(project.model(for: "reviewer")?.key == "claude-1/sonnet")
    #expect(project.projectModel(for: "general")?.key == "claude-1/opus")
    #expect(project.projectModel(for: "explore") == nil)
    #expect(project.planLimit == .ask)
}

@Test func anUnrelatedProjectReplyCannotAuthorizeAWrite() {
    let response: OCValue = [
        "revision": 3, "projectSessionID": "other",
        "settings": ["fallback": "claude-1/sonnet"], "projectAgents": ["general": "claude-2/sonnet"],
    ]
    #expect(OCFallbackSettings(response, projectSessionID: "root") == nil)
    #expect(OCFallbackSettings(response)?.projectSessionID == nil)
}

@Test func aProjectBackupReplyMustContainAnAgentMap() {
    let response: OCValue = ["revision": 3, "projectSessionID": "root", "settings": [:]]
    #expect(OCFallbackSettings(response, projectSessionID: "root") == nil)
    var malformed = response
    malformed["projectAgents"] = ["reviewer"]
    #expect(OCFallbackSettings(malformed, projectSessionID: "root") == nil)
}

@Test func anOlderPluginMakesTheProjectBackupReadOnly() async throws {
    let api = try fallbackAPI("legacy")
    let client = OCFallbackClient(api: api)
    let saved = try #require(try await client.projectSettings(session: "root", directory: "/fixture"))
    #expect(saved.projectSessionID == nil)
    #expect(saved.projectModel(for: "general")?.key == "claude-1/sonnet")
    await #expect(throws: OCError.self) {
        try await client.setProject(.off, agent: "general", session: "root", after: saved, directory: "/fixture")
    }
    #expect(FallbackWire.globalWrites.withLock { $0 } == 0)
}

@Test func aScopedWriteVerifiesTheReturnedProjectAndLeavesTheServerChoiceAlone() async throws {
    let client = OCFallbackClient(api: try fallbackAPI("current"))
    let existing = try #require(try await client.projectSettings(session: "root", directory: "/fixture"))
    let saved = try await client.setProject(.off, agent: "reviewer", session: "root", after: existing, directory: "/fixture")
    #expect(saved.projectChoice("reviewer") == .off)
    #expect(saved.model(for: "reviewer")?.key == "claude-1/sonnet")
    #expect(saved.revision == 4)
}

@Test func backupSummaryNamesInheritanceAndMarksAnInactiveOverride() throws {
    let terra = try #require(OCModelOption(native: [
        "providerID": "local", "id": "terra", "name": "Terra", "enabled": true,
    ]))
    let catalog = OCModelCatalog(models: [terra], agents: [], nativeDefault: nil)
    let saved = try #require(OCFallbackSettings([
        "revision": 3, "projectSessionID": "root", "settings": ["fallback": "local/terra"],
        "projectAgents": ["explore": "local/terra"],
    ], projectSessionID: "root"))
    let inherited = saved.projectSummary("general", primary: nil, catalog: catalog)
    #expect(inherited.value == "Same as everywhere, Terra")
    #expect(inherited.next?.contains("Then Terra") == true && inherited.next?.contains("Same as everywhere") == true)
    #expect(inherited.warning == nil)
    let duplicate = saved.projectSummary("explore", primary: terra.reference, catalog: catalog)
    #expect(duplicate.next == "Then Terra")
    #expect(duplicate.warning == "Inactive. Same as the primary model.")
}

private func fallbackAPI(_ host: String) throws -> OCAPI {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FallbackWire.self]
    return try OCAPI(baseURL: #require(URL(string: "https://\(host).invalid")), token: "fixture-only",
                     transport: URLSession(configuration: config))
}

private final class FallbackWire: URLProtocol {
    static let globalWrites = Mutex(0)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let base = "/api/rpc/unbound.fallback/"
        let unavailable: OCValue = ["_tag": "RpcError", "type": "rpc.method_not_found"]
        let settings: OCValue = ["fallback": "claude-1/sonnet", "agents": [:], "planLimit": "ask"]
        let stock: OCValue = ["revision": 3, "settings": settings]
        let legacy = url.host == "legacy.invalid"
        var output = stock
        var status = 200
        switch url.path {
        case base + "getProjectFallbacks" where !legacy:
            output = ["revision": 3, "settings": settings, "projectSessionID": "root", "projectAgents": [:]]
        case base + "getFallbacks":
            break
        case base + "updateProjectFallbacks" where !legacy:
            guard let data = requestBody(),
                  let body = try? JSONDecoder().decode(OCValue.self, from: data),
                  body["input"] == [
                    "projectSessionID": "root", "expectedRevision": 3, "settings": ["agents": ["reviewer": "off"]],
                  ] else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            output = ["ok": true, "revision": 4, "settings": settings,
                      "projectSessionID": "root", "projectAgents": ["reviewer": "off"]]
        case base + "updateFallbacks":
            Self.globalWrites.withLock { $0 += 1 }
            fallthrough
        default:
            status = 400
        }
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        let data = try! JSONEncoder().encode(status == 200 ? ["output": output] : unavailable)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var contents = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let size = stream.read(&bytes, maxLength: bytes.count)
            guard size > 0 else { break }
            contents.append(contentsOf: bytes.prefix(size))
        }
        return contents
    }
}
@Test func workerPlacementSettingIsOptionalAndParsedWhenPresent() throws {
    #expect(try settings([:]).placeOpenScaleWorkers == nil)
    #expect(try settings(["placeOpenScaleWorkers": true]).placeOpenScaleWorkers == true)
    #expect(try settings(["placeOpenScaleWorkers": false]).placeOpenScaleWorkers == false)
}

@Test func workerPlacementWriteUsesTheFallbackRpcAndVerifiesTheReply() async throws {
    let client = OCFallbackClient(api: try placementAPI("placement"))
    let existing = try #require(try await client.settings(directory: "/fixture"))
    #expect(existing.placeOpenScaleWorkers == true)
    let saved = try await client.setOpenScalePlacement(false, after: existing, directory: "/fixture")
    #expect(saved.placeOpenScaleWorkers == false && saved.revision == 4)
    let sent = try #require(PlacementWire.inputs.withLock { $0.last })
    #expect(sent["expectedRevision"] == 3)
    #expect(sent["settings"] == ["placeOpenScaleWorkers": false])

    let ignored = OCFallbackClient(api: try placementAPI("placement-ignore"))
    do {
        _ = try await ignored.setOpenScalePlacement(false, after: existing, directory: "/fixture")
        Issue.record("An unverified placement save must fail.")
    } catch {
        #expect(error.localizedDescription == "This setting couldn't be saved. Try again.")
    }

    let failing = OCFallbackClient(api: try placementAPI("placement-failure"))
    do {
        _ = try await failing.setOpenScalePlacement(false, after: existing, directory: "/fixture")
        Issue.record("A failed placement save must throw.")
    } catch {
        #expect(error.localizedDescription == "This setting couldn't be saved. Try again.")
    }
}

private func placementAPI(_ host: String) throws -> OCAPI {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [PlacementWire.self]
    return try OCAPI(baseURL: #require(URL(string: "https://\(host).invalid")), token: "fixture-only",
                     transport: URLSession(configuration: config))
}


private final class PlacementWire: URLProtocol {
    static let inputs = Mutex<[OCValue]>([])

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let base = "/api/rpc/unbound.fallback/"
        let settings: OCValue = ["fallback": .null, "agents": [:], "planLimit": "ask", "placeOpenScaleWorkers": true]
        let output: OCValue
        var status = 200
        switch url.path {
        case base + "getFallbacks":
            output = ["revision": 3, "settings": settings]
        case base + "updateFallbacks":
            guard let body = requestBody(), let decoded = try? JSONDecoder().decode(OCValue.self, from: body) else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            let input = decoded["input"]
            Self.inputs.withLock { $0.append(input) }
            let next: OCValue = url.host == "placement-ignore.invalid" ? settings
                : ["fallback": .null, "agents": [:], "planLimit": "ask", "placeOpenScaleWorkers": false]
            output = url.host == "placement-failure.invalid"
                ? ["ok": false, "error": "fixture_save_failed"]
                : ["ok": true, "revision": 4, "settings": next]
        default:
            status = 400
            output = ["_tag": "RpcError", "type": "rpc.method_not_found"]
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        let data = try! JSONEncoder().encode(["output": output])
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestBody() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var contents = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let size = stream.read(&bytes, maxLength: bytes.count)
            guard size > 0 else { break }
            contents.append(contentsOf: bytes.prefix(size))
        }
        return contents
    }
}

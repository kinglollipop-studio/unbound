import Foundation
import Testing
@testable import OpenCodeKit

private let fixtureKey = "OC_DIRECT_NATIVE_SETTINGS_FIXTURE"

private struct StockSettingsFixture: Decodable {
    let port: Int
    let phase: String
    let pairingCode: String
    let directory: String
    let siblingDirectory: String
    let endpoint: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[fixtureKey] != nil))
func nativeSettingsPersistOnPairedStockOpenCode() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[fixtureKey])
    let fixture = try JSONDecoder().decode(StockSettingsFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    try #require((1...65535).contains(fixture.port))
    let origin = try #require(URL(string: "http://127.0.0.1:\(fixture.port)"))
    let api = try await OCAPI(baseURL: origin, token: OCAPI.redeem(fixture.pairingCode, at: origin))
    try #require(await api.get("/api/info")["version"].string == "2.6.6")
    let cfg = OCGlobalConfig(api: api)
    let chat = OCSessionClient(api: api)
    let inspect = OCConnectionInventory(api: api, directory: fixture.directory)

    func editServer(_ name: String, expected: String?, _ action: () async throws -> Void) async throws {
        do { try await action() }
        catch is OCConfigurationPending {
            let written = try await cfg.file()
            try await cfg.reload()
            #expect(try await cfg.file() == written)
        }
        let loaded = try await cfg.mcpConfiguration(directory: fixture.directory)
        if let expected { #expect(loaded.definitions[name]?.remoteURL == expected) }
        else { #expect(loaded.definitions[name] == nil) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(12))
        while try await inspect.mcpServers().contains(where: { $0.name == name }) != (expected != nil) {
            guard clock.now < deadline else { throw OCError("The live MCP inventory disagrees with the saved change.") }
            try await clock.sleep(for: .milliseconds(100))
        }
    }

    if fixture.phase == "initial" {
        let initial = try await cfg.mcpConfiguration(directory: fixture.directory)
        try #require(initial.canSaveGlobally)
        #expect(initial.definitions["custom-stable"]?.removal == nil)
        #expect(initial.definitions["shadowed"]?.scope == .project)
        #expect(initial.definitions["shadowed"]?.removal == nil)
        #expect(initial.definitions["project-only"]?.scope == .project)
        await #expect(throws: OCError.self) {
            try await cfg.addServer(name: "PROJECT-ONLY", url: fixture.endpoint, directory: fixture.directory)
        }
        // Saving a setting must not silently run the server-wide reload.
        let review = try await makePermissionSession(api, directory: fixture.siblingDirectory, title: "Pending review")
        let request = try await api.send("POST", "/api/session/" + OCAPI.segment(review.id) + "/permission",
                                         body: ["action": "fixture.review", "resources": ["fixture/reload"]])
        let requestID = try #require(request["data"]["id"].string)
        func stillPending() async throws -> Bool {
            try await chat.permissions(review.id).contains { $0["id"].string == requestID }
        }
        try #require(await stillPending())
        // A server can share its name with the enclosing dictionary.
        try await editServer("servers", expected: fixture.endpoint) {
            do {
                try await cfg.addServer(name: "servers", url: fixture.endpoint, directory: fixture.directory)
            } catch is OCConfigurationPending {
                try #require(await stillPending())
                throw OCConfigurationPending()
            }
            try #require(await stillPending())
        }
        if try await stillPending() { try await cfg.reload() }
        #expect(try await !stillPending())
        let named = try await cfg.mcpConfiguration(directory:fixture.directory)
        let lease = try #require(named.definitions["servers"]?.removal)
        try await editServer("servers", expected: nil) { try await cfg.removeServer(lease, directory: fixture.directory) }
        for name in ["fixture-persistent", "fixture-remove"] {
            try await editServer(name, expected: fixture.endpoint) {
                try await cfg.addServer(name: name, url: fixture.endpoint, directory: fixture.directory)
            }
        }
        let editable = try await cfg.mcpConfiguration(directory: fixture.directory)
        let removable = try #require(editable.definitions["fixture-remove"]?.removal)
        try await editServer("fixture-remove", expected: nil) {
            try await cfg.removeServer(removable, directory: fixture.directory)
        }

        let stale = try #require(editable.definitions["changed-after-review"]?.removal)
        let original = try await cfg.file()
        try await original.edit(["mcp", "servers", "changed-after-review", "headers"],
                                value: ["X-Fixture": "synthetic"], api: api)
        await #expect(throws: OCError.self) { try await cfg.removeServer(stale, directory: fixture.directory) }

        let session = try await makePermissionSession(api, directory: fixture.directory, title: "Native fixture permissions")
        let sibling = try await makePermissionSession(api, directory: fixture.siblingDirectory, title: "Native fixture sibling")
        try #require(session.projectID != sibling.projectID)
        let grants = OCSavedPermissionClient(api: api, session: session)
        let siblingGrants = OCSavedPermissionClient(api: api, session: sibling)
        for resource in ["fixture/src/*", "fixture/docs/*"] {
            try await approveFixtureGrant(api, session: session.id, resource: resource)
        }
        try await approveFixtureGrant(api, session: sibling.id, resource: "fixture/sibling/*")
        let originalGrant = try #require(try await grants.list().first(where: { $0.resource == "fixture/src/*" }))
        let siblingGrant = try #require(try await siblingGrants.list().first)
        try await grants.edit(originalGrant, action: "fixture.review", resource: "fixture/src/allowed")
        await #expect(throws: OCError.self) { try await grants.revoke(originalGrant) }
        await #expect(throws: OCError.self) { try await grants.revoke(siblingGrant) }
    } else {
        let saved = try await cfg.mcpConfiguration(directory: fixture.directory)
        #expect(saved.definitions["fixture-persistent"]?.remoteURL == fixture.endpoint)
        #expect(saved.definitions["fixture-remove"] == nil)
        #expect(saved.definitions["changed-after-review"]?.removal == nil)
        #expect(saved.definitions["custom-stable"]?.authorization == "OAuth disabled")
        var runtime = try await inspect.mcpServers()
        for _ in 0..<30 where !runtime.contains(where: { $0.name == "fixture-persistent" }) {
            try await Task.sleep(for: .milliseconds(200))
            runtime = try await inspect.mcpServers()
        }
        #expect(runtime.contains(where: { $0.name == "fixture-persistent" }))
        #expect(!runtime.contains(where: { $0.name == "fixture-remove" }))
        let source = try await cfg.file()
        let document = try source.document.value
        #expect(document["mcp"]["servers"]["changed-after-review"]["headers"]["X-Fixture"].string == "synthetic")
        #expect(document["mcp"]["servers"]["custom-stable"]["headers"]["X-Fixture"].string == "preserve")
        #expect(String(decoding: source.original ?? Data(), as: UTF8.self).contains("// Preserve fixture comment"))

        let session = try #require(try await chat.list(directory: fixture.directory).rows
            .first(where: { $0.title == "Native fixture permissions" }))
        let grants = OCSavedPermissionClient(api: api, session: session)
        let savedGrants = try await grants.list()
        #expect(savedGrants.map(\.resource).sorted() == ["fixture/docs/*", "fixture/src/allowed"])
        let revoked = try #require(savedGrants.first(where: { $0.resource == "fixture/src/allowed" }))
        try await grants.revoke(revoked)
        #expect(try await grants.list().map(\.resource) == ["fixture/docs/*"])
        let sibling = try #require(try await chat.list(directory: fixture.siblingDirectory).rows
            .first(where: { $0.title == "Native fixture sibling" }))
        #expect(try await OCSavedPermissionClient(api: api, session: sibling).list().map(\.resource) == ["fixture/sibling/*"])
    }
}

private func makePermissionSession(_ api: OCAPI, directory: String, title: String) async throws -> OCSession {
    let created = try await api.send("POST", "/api/session", body: [
        "title": .string(title), "location": ["directory": .string(directory)],
        "permissions": [["action": "fixture.review", "resource": "*", "effect": "ask"]],
    ])
    return try OCSession(raw: created["data"])
}

private func approveFixtureGrant(_ api: OCAPI, session: String, resource: String) async throws {
    let path = "/api/session/" + OCAPI.segment(session) + "/permission"
    let request = try await api.send("POST", path, body: [
        "action": "fixture.review", "resources": [.string(resource)], "save": [.string(resource)],
    ])
    try #require(request["data"]["effect"].string == "ask")
    let requestID = try #require(request["data"]["id"].string)
    try await api.send("POST", path + "/" + OCAPI.segment(requestID) + "/reply", body: ["decision": "always"])
}

import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenCodeKit

@MainActor
@Test func jsonEditorBindingPreservesUnicodeAndPunctuation() {
    var draft = "{\"text\":\"café -- “test”\"}"
    let editor = OCJSONEditor.Coordinator(text: Binding(get: { draft }, set: { draft = $0 }))
    let decomposed = "{\"text\":\"cafe\u{301} -- “test”\"}"
    editor.edited(decomposed)
    #expect(draft.utf16.elementsEqual(decomposed.utf16))
}

@MainActor
@Test func textSettingsKeepCachedRowsButWaitForAFreshFile() async throws {
    let fixture = try SettingsRefreshFixture()
    let project = "/fixture/project"
    let files = OCSettingFiles(api: fixture.api, project: project, readsMain: false)
    fixture.reply(#"{"username":"Before"}"#, in: project)
    await files.load()
    #expect(files.open("username")?.edit.original == "Before")

    files.invalidate()
    #expect(files.open("username") == nil)
    fixture.reply(nil, in: project)
    await files.load()
    #expect(files.issue != nil)
    #expect(files.fields["username"] == "Before")
    #expect(files.open("username") == nil)

    fixture.reply(#"{"snapshots":false}"#, in: project)
    await files.load()
    #expect(files.issue == nil)
    #expect(files.fields["username"] == nil)
    #expect(files.open("snapshots")?.edit.original == false)
}

@Test func configurationCatalogUsesPinnedSchemaAndExperimentMetadata() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let keys = Set(schema.properties.keys)
    #expect(keys.count == 32)
    #expect(Set(OCSettingIndex.groups(keys: keys).flatMap(\.keys)) == keys)
    #expect(OCSettingIndex.matches("headerTimeout", key: "providers", field: schema.properties["providers"],
                                   definitions: schema.definitions))
    #expect(!schema.format(for: "providers")["$defs"]["Config.ProviderEncoded"].object.isEmpty)
    let experiments = try #require(schema.properties["experimental"])
    #expect(Set(experiments["properties"].object.keys) == Set(OCExperimentMeta.catalog.keys))
    #expect(OCExperimentMeta.catalog["machine_relays"]?.requiresRestart == true)
    #expect(OCExperimentMeta.catalog["opencode_api"]?.isReadOnly == true)
    #expect(schema.accepts(["codemode_shell_timeout": true, "location_idle_timeout": "2 hours"], at: experiments))
    #expect(schema.accepts(["location_idle_timeout": false, "subagent_depth": 0], at: experiments))
    #expect(!schema.accepts(["codemode_shell_timeout": 300_000], at: experiments))
    #expect(!schema.accepts(["location_idle_timeout": true], at: experiments))
    #expect(!schema.accepts(["subagent_depth": -1], at: experiments))
    #expect(!schema.accepts(["subagent_depth": .number(Decimal(2.5))], at: experiments))

    let compaction = try #require(schema.properties["compaction"])
    #expect(schema.accepts(["auto": false, "keep": ["tokens": 2048], "buffer": "12.5%"], at: compaction))
    #expect(!schema.accepts(["buffer": "100%"], at: compaction))
    #expect(!schema.accepts(["keep": ["tokens": 9_007_199_254_740_992]], at: compaction))
    #expect(!schema.accepts(["new_field": true], at: compaction))
    #expect(!schema.accepts(["providerID": "fixture"], at: try #require(schema.properties["model"])))
}

@Test func configurationEditsMaskCredentialsAndPreserveNestedComments() throws {
    let text = """
    // fixture root comment
    {
      "providers": {
        "fixture": {
          // keep this comment by the credential
          "headers": {"X-Fixture-Authorization": "fixture-inert-credential"},
          "settings": {
            "fixtureApiKey": "fixture-inert-credential",
            // keep this field comment
            "timeout": 10,
          },
          "name": "Fixture",
        }
      },
      "username": "Keep this user",
    }
    """
    let bytes = Data(text.utf8)
    let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: bytes)
    let schema = try #require(OCSettingsSchema.bundled)
    let edit = try OCSettingsEdit(file: file, key: "providers")
    var draft = try #require(edit.visibleValue)
    #expect(edit.hasProtectedValues)
    #expect(!((try draft.json()).contains("fixture-inert-credential")))
    #expect(draft["fixture"]["headers"] == ["X-Fixture-Authorization": .null])
    #expect(draft["fixture"]["settings"]["fixtureApiKey"] == .null)
    #expect(try edit.updatedBytes(draft, schema: schema) == nil)

    draft["fixture"]["settings"]["timeout"] = 20
    let output = try #require(try edit.updatedBytes(draft, schema: schema))
    #expect(String(decoding: output, as: UTF8.self) ==
            text.replacingOccurrences(of: "\"timeout\": 10", with: "\"timeout\": 20"))
    draft["fixture"]["settings"]["fixtureApiKey"] = "fixture-inert-new-value"
    #expect(throws: OCError.self) { try edit.updatedBytes(draft, schema: schema) }
    #expect(throws: OCError.self) { try edit.updatedBytes(nil, schema: schema) }
}

@Test func configEditorProtectsMCPTransportAndReleaseManagedValues() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let payload: OCValue = [
        "experimental": ["opencode_api": false, "todo": true],
        "mcp": ["servers": [
            "remote": ["type": "remote", "url": "https://test.invalid?token=opaque",
                       "oauth": ["client_id": "test-id", "client_secret": "opaque"]],
            "local": ["type": "local", "command": ["test", "--token", "opaque"]]
        ]]
    ]
    let file = OCFile(directory: "/fixture", name: "opencode.json", original: Data(try payload.json().utf8))
    let edit = try OCSettingsEdit(file: file, key: "mcp")
    let draft = try #require(edit.visibleValue)
    #expect(!((try draft.json()).contains("opaque")))
    #expect(draft["servers"]["remote"]["oauth"]["client_id"] == "test-id")
    let flags = try OCSettingsEdit(file: file, key: "experimental")
    #expect(throws: OCError.self) { try flags.updatedBytes(["opencode_api": true, "todo": true], schema: schema) }
    #expect(throws: OCError.self) { try flags.updatedBytes(nil, schema: schema) }
    #expect(try flags.updatedBytes(["opencode_api": false, "todo": false], schema: schema) != nil)
}

@Test func tlsPassphraseIsProtectedAndIdentityTokenSelectorIsVisible() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let payload: OCValue = [
        "providers": ["acme": ["settings": [
            "tls": ["cert": "{file:/cert.pem}", "key": "{file:/key.pem}", "passphrase": "inert-passphrase"],
            "customPassphrase": "inert-custom-passphrase"
        ]]],
        "identities": ["sso": [
            "type": "oidc",
            "name": "Acme SSO",
            "issuer": "https://sso.invalid",
            "client_id": "client-id",
            "client_secret": "inert-secret",
            "token": "id"
        ]]
    ]
    let file = OCFile(directory: "/fixture", name: "opencode.json", original: Data(try payload.json().utf8))
    let providers = try OCSettingsEdit(file: file, key: "providers")
    let visibleProviders = try #require(providers.visibleValue)
    #expect(visibleProviders["acme"]["settings"]["tls"]["passphrase"] == .null)
    #expect(visibleProviders["acme"]["settings"]["customPassphrase"] == .null)
    #expect(OCSettingsEdit.isSecret(at: ["providers", "acme", "settings", "tls", "passphrase"]))

    let identities = try OCSettingsEdit(file: file, key: "identities")
    var visibleIdentities = try #require(identities.visibleValue)
    #expect(visibleIdentities["sso"]["client_secret"] == .null)
    #expect(visibleIdentities["sso"]["token"] == "id")
    visibleIdentities["sso"]["token"] = "access"
    #expect(try identities.updatedBytes(visibleIdentities, schema: schema) != nil)
    let typed = OCFile(directory: "/fixture", name: "opencode.json",
                       original: Data(try OCValue.object(["identities": ["sso": ["token": "inert-token"]]]).json().utf8))
    #expect(try OCSettingsEdit(file: typed, key: "identities").visibleValue?["sso"]["token"] == .null)
    #expect(OCSettingsEdit.isSecret(at: ["providers", "acme", "token"]))
}

final class SettingsRefreshFixture {
    static let main = "/fixture/.config/opencode"
    private let host: String
    let api: OCAPI

    init() throws {
        let host = UUID().uuidString.lowercased() + ".invalid"
        self.host = host
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SettingsRefreshProtocol.self]
        api = try OCAPI(baseURL: #require(URL(string: "https://\(host)")), token: "fixture",
                        transport: URLSession(configuration: configuration))
    }

    func reply(_ contents: String?, in directory: String) {
        SettingsRefreshProtocol.files.withLock { $0[host, default: [:]][directory] = contents }
    }

    deinit { SettingsRefreshProtocol.files.withLock { $0[host] = nil } }
}

private final class SettingsRefreshProtocol: URLProtocol {
    static let files = Mutex<[String: [String: String]]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host, request.httpMethod == "GET" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let directory = items.first { $0.name == "location[directory]" }?.value ?? SettingsRefreshFixture.main
        let contents: String?
        switch url.path {
        case "/api/config": contents = #"[{"type":"document","path":"\#(directory)/opencode.jsonc"}]"#
        case "/api/fs/read/opencode.jsonc": contents = Self.files.withLock { $0[host]?[directory] }
        default: contents = nil
        }
        guard let contents, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(contents.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private let configurationFixtureKey = "OC_DIRECT_CONFIG_FIXTURE"
private struct ConfigurationFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
    let siblingDirectory: String
    let globalConfigDirectory: String
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment[configurationFixtureKey] != nil))
func directStockConfigFilesPreserveCommentsAndSiblingScope() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[configurationFixtureKey])
    let fixture = try JSONDecoder().decode(ConfigurationFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    guard (1...65535).contains(fixture.port), let url = URL(string: "http://127.0.0.1:\(fixture.port)") else {
        throw OCError("Invalid fixture address.")
    }
    let api = try await OCAPI(baseURL: url, token: OCAPI.redeem(fixture.pairingCode, at: url))
    let info = try await api.get("/api/info")
    #expect(info["version"] == "2.6.6")
    let schema = try #require(OCSettingsSchema.bundled)
    let config = OCGlobalConfig(api: api)
    let entries = try await config.entries()
    try #require(entries.contains { $0["type"] == "directory" && $0["path"].string == fixture.directory + "/.opencode" })
    let global = try await config.file()
    let project = try await config.file(project: fixture.directory)
    let sibling = try await config.file(project: fixture.siblingDirectory)
    #expect(global.directory == fixture.globalConfigDirectory)
    #expect(global.name == "opencode.jsonc")
    #expect(project.name == "opencode.jsonc")
    #expect(sibling.name == "opencode.json")
    #expect(global.original != project.original)
    #expect(sibling.original != project.original)

    let globalEdit = try OCSettingsEdit(file: global, key: "experimental")
    var flags = try #require(globalEdit.visibleValue)
    #expect(try globalEdit.updatedBytes(flags, schema: schema) == nil)
    #expect(try await config.file() == global)
    flags["codemode_shell_timeout"] = true
    let globalUpdate = try #require(try globalEdit.updatedBytes(flags, schema: schema))
    let globalSaved = try await globalEdit.save(globalUpdate, api: api, project: nil)
    #expect(try await config.file() == globalSaved)
    #expect(try await config.file(project: fixture.directory) == project)
    #expect(try await config.file(project: fixture.siblingDirectory) == sibling)
    #expect(String(decoding: globalUpdate, as: UTF8.self).contains("// Keep this fixture comment"))

    let serverOptions = OCSettingFiles(api: api, project: nil)
    await serverOptions.load()
    #expect(await serverOptions.set("snapshots", to: .bool(false)).value)
    let serverSaved = try await config.file()
    #expect(try serverSaved.document.value["snapshots"] == false)
    #expect(try serverSaved.document.value["experimental"] == flags)
    #expect(try await config.file(project: fixture.directory) == project)
    #expect(try await config.file(project: fixture.siblingDirectory) == sibling)

    let projectOptions = OCSettingFiles(api: api, project: fixture.directory)
    await projectOptions.load()
    let projectEdit = try #require(projectOptions.open("compaction")).edit
    var compaction = try #require(projectEdit.controlValue)
    compaction["keep"]["tokens"] = 4096
    let projectUpdate = try #require(try projectEdit.updatedBytes(compaction, schema: schema, from: .controls))
    let projectSaved = try await projectEdit.save(projectUpdate, api: api, project: fixture.directory)
    let readBack = try await config.file(project: fixture.directory)
    #expect(readBack == projectSaved)
    #expect(try readBack.document.value["compaction"]["keep"]["tokens"] == 4096)
    #expect(try readBack.document.value["share"] == project.document.value["share"])
    #expect(String(decoding: projectUpdate, as: UTF8.self).contains("// Keep the project token comment"))
    #expect(try await config.file() == serverSaved)
    #expect(try await config.file(project: fixture.siblingDirectory) == sibling)

    do {
        _ = try await projectEdit.save(projectUpdate, api: api, project: fixture.directory)
        Issue.record("Writing against a stale project file should require a refresh.")
    } catch let failure as OCError {
        #expect(failure.status == 409)
    }
}

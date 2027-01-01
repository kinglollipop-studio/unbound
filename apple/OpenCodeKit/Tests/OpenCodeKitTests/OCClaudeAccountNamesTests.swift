import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Test func renamingClaudeAccountChangesOnlyTheNameAndNativeModelTitles() throws {
    let original = Data("""
    {
      // User settings stay where they are.
      "agents": { "build": { "model": "claude-agent/opus#medium" } },
      "providers": { "claude-agent": {
        "models": {
          "opus-2": { "modelID": "opus", "name": "Opus (Claude 2)", "settings": { "configDir": "~/.claude-1" } },
          "sonnet-2": { "modelID": "sonnet", "name": "Sonnet (Claude 2)", "settings": { "configDir": "~/.claude-1" } },
          "opus-other": { "modelID": "opus", "name": "Another model", "settings": { "configDir": "~/.claude-other" } }
        }
      } }
    }
    """.utf8)
    let rows: [OCValue] = [
        ["providerID": "claude-agent", "id": "opus", "modelID": "opus", "name": "Opus", "enabled": true],
        ["providerID": "claude-agent", "id": "opus-2", "modelID": "opus", "name": "Opus (Claude 2)", "enabled": true,
         "settings": ["configDir": "~/.claude-1"]],
        ["providerID": "claude-agent", "id": "sonnet-2", "modelID": "sonnet", "name": "Sonnet (Claude 2)", "enabled": true,
         "settings": ["configDir": "~/.claude-1"]],
        ["providerID": "claude-agent", "id": "opus-other", "modelID": "opus", "name": "Another model", "enabled": true,
         "settings": ["configDir": "~/.claude-other"]],
    ]
    let before = try OCJSONDocument(original)
    let changed = try OCClaudeAccountNames.edit(accountID: "claude-2", draft: " Work ", document: before, models: rows).bytes
    let after = try OCJSONDocument(changed)
    #expect(OCClaudeAccountNames(after.value).name(for: "claude-2") == "Work")
    #expect(after.value["agents"] == before.value["agents"])
    let a = after.value["providers"]["claude-agent"]["models"]
    let b = before.value["providers"]["claude-agent"]["models"]
    #expect(a["opus-2"]["name"] == "Opus (Work)" && a["sonnet-2"]["name"] == "Sonnet (Work)")
    #expect(a["opus-2"]["settings"] == b["opus-2"]["settings"] && a["opus-2"]["modelID"] == b["opus-2"]["modelID"])
    #expect(a["opus"] == .null && a["opus-other"] == b["opus-other"])
    #expect(String(decoding: changed, as: UTF8.self).contains("// User settings stay where they are."))
    let renamed = try OCJSONDocument(OCClaudeAccountNames.edit(accountID: "claude-2", draft: "Research", document: after, models: rows).bytes)
    #expect(renamed.value["providers"]["claude-agent"]["models"]["opus-2"]["name"] == "Opus (Research)")
}

@Test func namingPrimaryDoesNotCreateAnAccountPinOrMutateEffort() throws {
    let before = try OCJSONDocument(Data(#"{"model":"claude-agent/opus#medium","providers":{}}"#.utf8))
    let row: OCValue = ["providerID": "claude-agent", "id": "opus", "modelID": "opus", "enabled": true, "name": "Opus"]
    let after = try OCJSONDocument(OCClaudeAccountNames.edit(accountID: "claude-1", draft: "Personal", document: before, models: [row]).bytes)
    let claude = after.value["providers"]["claude-agent"]
    #expect(after.value["model"] == before.value["model"])
    #expect(claude["models"]["opus"] == ["name": "Opus (Personal)"])
    #expect(claude["settings"]["configDir"] == .null)
    #expect(throws: OCError.self) {
        try OCClaudeAccountNames.edit(accountID: "claude-1", draft: "two\nlines", document: before, models: [row])
    }
}

@Test func renamingClaudeAccountRejectsSharedNamesAndDoesNotLabelRotatingModels() throws {
    let row: OCValue = ["providerID": "claude-agent", "id": "opus", "enabled": true, "name": "Opus"]
    let duplicate = try OCJSONDocument(Data(#"{"providers":{"claude-agent":{"settings":{"unboundAccountNames":{"claude-2":"Work"}}}}}"#.utf8))
    #expect(throws: OCError.self) {
        try OCClaudeAccountNames.edit(accountID: "claude-1", draft: "work", document: duplicate, models: [row])
    }
    let rotating = try OCJSONDocument(Data(#"{"providers":{"claude-agent":{"settings":{"configDir":["~/.claude","~/.claude-1"]}}}}"#.utf8))
    #expect(throws: OCError.self) {
        try OCClaudeAccountNames.edit(accountID: "claude-1", draft: "Personal", document: rotating, models: [row])
    }
    var shifted = row
    shifted["settings"] = ["configDir": "~/.claude-1"]
    #expect(throws: OCError.self) {
        try OCClaudeAccountNames.edit(accountID: "claude-1", draft: "Personal", document: duplicate, models: [shifted])
    }
}

@Test func renamingClaudeAccountDoesNotWriteOverAChangedFile() async throws {
    let file = OCFile(directory: ClaudeRenameWire.directory, name: "opencode.jsonc", original: Data("{}".utf8))
    let transport = URLSessionConfiguration.ephemeral
    transport.protocolClasses = [ClaudeRenameWire.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://rename.invalid")), token: "fixture",
                        transport: URLSession(configuration: transport))

    do {
        _ = try await OCModelClient(api: api).renameClaudeAccount("claude-1", to: "Personal", file: file)
        Issue.record("The rename should reject a stale file")
    } catch let error as OCError {
        #expect(error.status == 409)
    }
    #expect(ClaudeRenameWire.paths.withLock { $0 } == ["GET /api/model", "GET /api/fs/read/opencode.jsonc"])
}

@Test func renamingClaudeAccountRejectsAPinMissingFromTheEditedFile() throws {
    let original = try OCJSONDocument(Data(#"""
    {"providers":{"claude-agent":{"models":{"opus-2":{"settings":{"configDir":"~/.claude-1"}}}}}}
    """#.utf8))
    let rows: [OCValue] = [
        ["providerID": "claude-agent", "id": "opus-2", "name": "Opus (Claude 2)", "enabled": true,
         "settings": ["configDir": "~/.claude-1"]],
        ["providerID": "claude-agent", "id": "sonnet-2", "name": "Sonnet (Claude 2)", "enabled": true,
         "settings": ["configDir": "~/.claude-1"]],
    ]
    do {
        _ = try OCClaudeAccountNames.edit(accountID: "claude-2", draft: "Work", document: original, models: rows)
        Issue.record("Renaming only one of the account’s two models should fail before saving")
    } catch let error as OCError {
        #expect(error.status == 409)
    }
}

@Test func renamingClaudeAccountReportsPendingTitlesAfterADurableSave() async throws {
    let file = OCFile(directory: ClaudeRenameWire.directory, name: "opencode.jsonc", original: Data("{}".utf8))
    let transport = URLSessionConfiguration.ephemeral
    transport.protocolClasses = [ClaudeRenameWire.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://rename-pending.invalid")), token: "fixture",
                        transport: URLSession(configuration: transport))

    await #expect(throws: OCConfigurationPending.self) {
        try await OCModelClient(api: api).renameClaudeAccount("claude-1", to: "Personal", file: file)
    }
    let writes = ClaudeRenameWire.pendingWrites.withLock { $0 }
    #expect(writes.count == 1)
    let saved = try OCJSONDocument(#require(writes.first))
    #expect(OCClaudeAccountNames(saved.value).name(for: "claude-1") == "Personal")
    #expect(saved.value["providers"]["claude-agent"]["models"]["opus"]["name"] == "Opus (Personal)")
}

private final class ClaudeRenameWire: URLProtocol {
    static let directory = "/fixture/.config/opencode"
    static let paths = Mutex<[String]>([])
    static let pendingWrites = Mutex<[Data]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod else { return }
        let pending = url.host == "rename-pending.invalid"
        if !pending { Self.paths.withLock { $0.append("\(method) \(url.path)") } }
        let reply: (Int, Data) = switch url.path {
        case "/api/model":
            (200, Data("""
            {"location":{"directory":"\(Self.directory)"},"data":[
              {"providerID":"claude-agent","id":"opus","enabled":true,"name":"Opus"}
            ]}
            """.utf8))
        case "/api/fs/read/opencode.jsonc" where pending:
            (200, Self.pendingWrites.withLock { $0.last } ?? Data("{}".utf8))
        case "/api/fs/read/opencode.jsonc": (200, Data(#"{"model":"claude-agent/opus#medium"}"#.utf8))
        case "/api/experimental/fs/write" where pending && method == "POST":
            (200, recordPendingWrite())
        default: (500, Data("{}".utf8))
        }
        guard let response = HTTPURLResponse(url: url, statusCode: reply.0, httpVersion: "HTTP/1.1",
                                             headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.1)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func recordPendingWrite() -> Data {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            var buffer = [UInt8](repeating: 0, count: 1024)
            stream.open()
            defer { stream.close() }
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        Self.pendingWrites.withLock { $0.append(data) }
        return Data("{}".utf8)
    }
}

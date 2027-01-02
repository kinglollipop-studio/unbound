#if os(macOS)
import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private final class WelcomeFixture: URLProtocol {
    struct State: Sendable {
        /// OpenCode answers 404 until it has read its providers.
        var missesLeft = 0
        var chatGPTStatus = "complete"
        var needsCode = false
        var chatGPT = false
        var keyConnection = false
        /// nil: no link; false: linked while Claude Code was signed out.
        var claude: Bool?
        var claudeReads = 0
        var log: [String] = []
    }
    static let state = Mutex(State())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let method = request.httpMethod ?? "GET", path = request.url?.path ?? ""
        let (status, value) = Self.state.withLock { state -> (Int, OCValue) in
            if method != "GET" { state.log.append(method + " " + path) }
            switch (method, path) {
            case ("GET", "/api/integration"), ("GET", "/api/provider"):
                return (200, ["data": []])
            case ("GET", "/api/integration/openai"):
                if state.missesLeft > 0 { state.missesLeft -= 1; return (404, .null) }
                let saved: [OCValue] = state.keyConnection
                    ? [["type": "credential", "id": "cred_key", "method": "key"]]
                    : (state.chatGPT ? [["type": "credential", "id": "cred_gpt", "method": "oauth"]] : [])
                return (200, ["data": ["id": "openai", "name": "OpenAI", "connections": .array(saved),
                                       "methods": [["type": "oauth", "id": "chatgpt-token-sharing"]]]])
            case ("POST", "/api/integration/openai/connect/oauth"):
                return (200, ["data": ["attemptID": "con_gpt", "mode": state.needsCode ? "code" : "auto",
                                       "url": "https://auth.example.invalid/authorize"]])
            case ("GET", "/api/integration/openai/connect/oauth/con_gpt"):
                if state.chatGPTStatus == "complete" { state.chatGPT = true; state.keyConnection = false }
                return (200, ["data": ["status": .string(state.chatGPTStatus)]])
            case ("GET", "/api/integration/claude-agent"):
                state.claudeReads += 1
                var saved: [OCValue] = []
                if let ready = state.claude {
                    saved = [["type": "credential", "id": ready ? "cred_new" : "cred_old", "method": "external",
                              "status": ["status": ready ? "ok" : "needs_auth"]]]
                }
                return (200, ["data": ["id": "claude-agent", "name": "Claude Agent", "connections": .array(saved),
                                       "methods": [["type": "external", "id": "claude-login"]]]])
            case ("POST", "/api/integration/claude-agent/connect/external"):
                state.claude = true
                return (204, .null)
            case ("DELETE", _):
                if path == "/api/credential/cred_old" { state.claude = nil }
                return (204, .null)
            default:
                return (404, .null)
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if status == 200, let bytes = try? JSONEncoder().encode(value) { client?.urlProtocol(self, didLoad: bytes) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized) @MainActor
struct OCWelcomeTests {
    /// Stands in for Claude Code on this Mac.
    private final class Computer: Sendable {
        let claude: Mutex<OCClaudeCode.State>
        let installs = Mutex(0)
        let signIns = Mutex(0)
        let installWorks: Bool

        init(_ claude: OCClaudeCode.State, installWorks: Bool = true) {
            self.claude = Mutex(claude)
            self.installWorks = installWorks
        }

        var tools: OCClaudeCode {
            OCClaudeCode(state: { self.claude.withLock { $0 } }, install: {
                self.installs.withLock { $0 += 1 }
                guard self.installWorks else { throw OCError("offline") }
                self.claude.withLock { $0 = .signedOut }
            }, signIn: {
                self.signIns.withLock { $0 += 1 }
                self.claude.withLock { $0 = .ready }
            })
        }
    }

    private final class Opened { var urls: [URL] = [] }

    private func fixtureAPI(_ state: WelcomeFixture.State = .init()) throws -> OCAPI {
        WelcomeFixture.state.withLock { $0 = state }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WelcomeFixture.self]
        return try OCAPI(baseURL: #require(URL(string: "https://offline.invalid")), token: "fixture",
                         transport: URLSession(configuration: config))
    }

    private func accounts(_ computer: Computer, opened: Opened = Opened(),
                          state: WelcomeFixture.State = .init(), pause: Duration = .milliseconds(1)) throws -> OCWelcomeAccounts {
        accounts(computer, opened: opened, api: try fixtureAPI(state), pause: pause)
    }

    private func accounts(_ computer: Computer, opened: Opened = Opened(),
                          api: OCAPI, pause: Duration = .milliseconds(1)) -> OCWelcomeAccounts {
        OCWelcomeAccounts(auth: .init(api: api, directory: "/files"), tools: computer.tools,
                          pause: pause) { opened.urls.append($0) }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test func chatGPTOpensTheBrowserAndFinishesByItself() async throws {
        let opened = Opened()
        let model = try accounts(Computer(.missing), opened: opened, state: .init(missesLeft: 3))
        #expect(!model.isReady)
        model.signInToChatGPT()
        try await eventually { model.chatGPT != .waiting }
        #expect(model.chatGPT == .signedIn && model.isReady && !model.claudeLeads)
        #expect(opened.urls.map(\.host) == ["auth.example.invalid"])
    }

    @Test func aFailedChatGPTSignInCanBeTriedAgain() async throws {
        let model = try accounts(Computer(.missing), state: .init(chatGPTStatus: "failed"))
        model.signInToChatGPT()
        try await eventually { model.chatGPT != .waiting }
        #expect(model.chatGPT == .failed && !model.isReady)
        WelcomeFixture.state.withLock { $0.chatGPTStatus = "complete" }
        model.signInToChatGPT()
        try await eventually { model.chatGPT == .signedIn }
    }

    @Test func cancellingChatGPTReleasesTheAttempt() async throws {
        let opened = Opened()
        let model = try accounts(Computer(.missing), opened: opened, state: .init(chatGPTStatus: "pending"))
        model.signInToChatGPT()
        try await eventually { !opened.urls.isEmpty }
        model.cancelChatGPT()
        try await eventually { model.chatGPT == .signedOut }
        try await eventually {
            WelcomeFixture.state.withLock { $0.log.contains("DELETE /api/integration/openai/connect/oauth/con_gpt") }
        }
    }

    @Test func aSignInThatNeedsACodeUsesTheFullForm() async throws {
        let opened = Opened()
        let model = try accounts(Computer(.missing), opened: opened, state: .init(needsCode: true))
        model.signInToChatGPT()
        try await eventually { model.needsChatGPTForm }
        #expect(model.chatGPT == .signedOut && opened.urls.isEmpty)
        // The attempt is given back in the background, and the next test reads the same log.
        try await eventually {
            WelcomeFixture.state.withLock { $0.log.contains("DELETE /api/integration/openai/connect/oauth/con_gpt") }
        }
    }

    @Test func aRefusedAPIKeyIsNotTreatedAsSignedInOnTheMacWelcome() async throws {
        let api = try fixtureAPI(.init(keyConnection: true))
        let checks = OCProviderKeyChecks.shared
        let server = api.pendingTaskScope
        func setKey(_ state: OCKeyCheckState?) {
            checks.clear(server: server, integrationID: "openai", credentialID: "cred_key")
            guard let state else { return }
            guard let attempt = checks.begin(server: server, integrationID: "openai", credentialID: "cred_key") else {
                Issue.record("Expected a new key check attempt")
                return
            }
            checks.finish(state, server: server, integrationID: "openai", credentialID: "cred_key", attempt: attempt)
        }
        defer { setKey(nil) }

        setKey(.refused)
        let refused = accounts(Computer(.missing), opened: Opened(), api: api)
        await refused.load()
        #expect(refused.chatGPT == .signedOut && !refused.isReady)

        // A key that looked saved before its check finished stops counting once it is refused.
        setKey(.inconclusive(.server))
        let pending = accounts(Computer(.missing), opened: Opened(), api: api)
        await pending.load()
        #expect(pending.chatGPT == .signedIn && pending.isReady)
        setKey(.refused)
        await pending.load()
        #expect(pending.chatGPT == .signedOut && !pending.isReady)

        setKey(.accepted)
        let accepted = accounts(Computer(.missing), opened: Opened(), api: api)
        await accepted.load()
        #expect(accepted.chatGPT == .signedIn && accepted.isReady)

        // Signing in with the refused key still on file opens the real sign-in flow.
        setKey(.refused)
        let opened = Opened()
        let signingIn = accounts(Computer(.missing), opened: opened, api: api)
        await signingIn.load()
        signingIn.signInToChatGPT()
        try await eventually { signingIn.chatGPT != .waiting }
        #expect(signingIn.chatGPT == .signedIn && opened.urls.map(\.host) == ["auth.example.invalid"])
    }

    @Test func claudeAsksBeforeInstallingThenSignsInAndLinksOnce() async throws {
        let computer = Computer(.missing)
        let model = try accounts(computer)
        model.signInToClaude()
        try await eventually { model.claude != .waiting }
        #expect(model.claude == .missing && model.claudeLeads)
        #expect(computer.installs.withLock { $0 } == 0)
        model.installClaude()
        #expect(model.claude == .installing)
        try await eventually { model.claude == .signedIn }
        #expect(computer.installs.withLock { $0 } == 1 && computer.signIns.withLock { $0 } == 1)
        #expect(WelcomeFixture.state.withLock { $0.log } == ["POST /api/integration/claude-agent/connect/external"])
    }

    @Test func anAccountAlreadySignedInOnThisMacIsUsedAsIs() async throws {
        let computer = Computer(.ready)
        // Linked earlier while signed out, so the old link has to go.
        let model = try accounts(computer, state: .init(claude: false))
        model.signInToClaude()
        try await eventually { model.claude == .signedIn }
        #expect(computer.signIns.withLock { $0 } == 0)
        #expect(WelcomeFixture.state.withLock { $0.log } == [
            "DELETE /api/credential/cred_old", "POST /api/integration/claude-agent/connect/external",
        ])
    }

    @Test func aFailedInstallSaysSoAndKeepsClaudeInCharge() async throws {
        let model = try accounts(Computer(.missing, installWorks: false))
        model.installClaude()
        try await eventually { model.claude != .installing }
        #expect(model.claude == .notInstalled && model.claudeLeads)
    }

    @Test func returningToTheScreenShowsEarlierSignIns() async throws {
        let model = try accounts(Computer(.ready), state: .init(chatGPT: true, claude: true))
        await model.load()
        #expect(model.chatGPT == .signedIn && model.claude == .signedIn && model.isReady)
    }

    @Test func aSlowReadDoesntUndoASignInThatFinishedMeanwhile() async throws {
        // OpenAI isn't known yet, so the read stays under way long after its answer about Claude.
        let model = try accounts(Computer(.ready), state: .init(missesLeft: 1000), pause: .milliseconds(50))
        let read = Task { await model.load() }
        try await eventually { WelcomeFixture.state.withLock { $0.claudeReads } == 1 }
        model.signInToClaude()
        try await eventually { model.claude == .signedIn }
        await read.value
        #expect(model.claude == .signedIn)
    }

    @Test func anUpdatedClaudeCodeComesBeforeAnOlderCopy() throws {
        let home = URL(filePath: "/Users/someone")
        let folders = OCMacServer.searchPath(home: home).split(separator: ":").map(String.init)
        let updated = try #require(folders.firstIndex(of: "/Users/someone/.local/bin"))
        for older in ["/opt/homebrew/bin", "/usr/local/bin"] { #expect(try updated < #require(folders.firstIndex(of: older))) }
        #expect(folders.first == "/usr/bin")
    }

    @Test func theIsolatedClaudeInstallerCannotFindSharedNpm() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "installer-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let shared = home.appending(path: "shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let npm = shared.appending(path: "npm")
        let marker = home.appending(path: "ran")
        try Data("#!/bin/sh\nprintf shared-npm > \"$HOME/ran\"\n".utf8).write(to: npm)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: npm.path)

        func probe(isolated: Bool) throws {
            let shell = Process()
            shell.executableURL = URL(filePath: "/bin/sh")
            shell.arguments = ["-c", "command -v npm >/dev/null && npm uninstall -g fake"]
            shell.environment = [
                "HOME": home.path,
                "PATH": OCClaudeCode.installerPath(home: home, isolated: isolated, shared: [shared.path])
            ]
            shell.standardError = FileHandle.nullDevice
            try shell.run()
            shell.waitUntilExit()
        }

        try probe(isolated: true)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        try probe(isolated: false)
        #expect(try String(contentsOf: marker, encoding: .utf8) == "shared-npm")
    }

    @Test func readsClaudeCodeVersions() {
        #expect(OCClaudeCode.isCurrent("2.1.248 (Claude Code)") == true)
        #expect(OCClaudeCode.isCurrent("2.1.247 (Claude Code)") == false)
        #expect(OCClaudeCode.isCurrent("2.2.0-beta.1") == true)
        #expect(OCClaudeCode.isCurrent("zsh: command not found") == nil)
    }

    @Test func readsTheStateOfARealProgram() async throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "welcome-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appending(path: ".local/bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let program = folder.appending(path: "claude")
        // This Mac may have a copy of its own in a folder shared by everyone.
        if OCClaudeCode.find(home: home) == nil { #expect(try await OCClaudeCode.state(home: home) == .missing) }
        func write(version: String, signedIn: Bool) throws {
            let script = "#!/bin/sh\n[ \"$1\" = --version ] && echo '\(version) (Claude Code)' && exit 0\nexit \(signedIn ? 0 : 1)\n"
            try Data(script.utf8).write(to: program)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        }
        try write(version: "2.1.300", signedIn: false)
        #expect(OCClaudeCode.find(home: home)?.path == program.path)
        #expect(try await OCClaudeCode.state(home: home) == .signedOut)
        try write(version: "2.1.300", signedIn: true)
        #expect(try await OCClaudeCode.state(home: home) == .ready)
        try write(version: "2.0.1", signedIn: true)
        #expect(try await OCClaudeCode.state(home: home) == .outdated)
    }
}
#endif

import Foundation
import Testing
@testable import OpenCodeKit

@Test func terminalSocketRetainsScopedAuthorization() throws {
    let api = try OCAPI(baseURL: #require(URL(string: "https://example.invalid:8443")), token: "fixture-token")
    let terminal = OCPty(api: api, directory: "/projects/Scope & one")
    let request = try terminal.socketRequest("pty_fixture")
    let url = try #require(request.url)
    #expect(url.scheme == "wss")
    #expect(url.host == "example.invalid")
    #expect(url.port == 8443)
    #expect(url.path == "/api/pty/pty_fixture/connect")
    #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ==
            [URLQueryItem(name: "location[directory]", value: "/projects/Scope & one")])
    let auth = try api.request("/api/info").value(forHTTPHeaderField: "Authorization")
    #expect(request.value(forHTTPHeaderField: "Authorization") == auth)
    #expect(throws: OCError.self) { try terminal.socketRequest("pty_../escape") }
    let resumed = try #require(terminal.socketRequest("pty_fixture", after: 17).url)
    #expect(URLComponents(url: resumed, resolvingAgainstBaseURL: false)?.queryItems?
        .contains(URLQueryItem(name: "cursor", value: "17")) == true)

    let localAPI = try OCAPI(baseURL: #require(URL(string: "http://127.0.0.1:8123")), token: "fixture-token")
    #expect(try OCPty(api: localAPI, directory: "/fixture").socketRequest("pty_fixture").url?.scheme == "ws")
}

@Test func runningSSHShellKeepsItsDestination() throws {
    for (host, user) in [("studio", ""), ("studio.local", "builder")] {
        let destination = try #require(OCPty.SSHDestination(host: host, user: user))
        let arguments = OCPty.createBody(connectingTo: destination)["args"].array.compactMap(\.string)
        #expect(OCPty.SSHDestination(arguments: arguments) == destination)
    }
    #expect(OCPty.SSHDestination(arguments: ["-p", "22", "--", "studio"]) == nil)
    #expect(OCPty.SSHDestination(arguments: ["studio"]) == nil)
}

@MainActor
@Test func terminalOffersOnlyPlainWebAddresses() {
    #expect(TerminalDisplay.webAddress("https://example.com/a?b=1#c")?.host() == "example.com")
    for link in ["file:///etc/hosts", "javascript:alert(1)", "unbound://settings", "https://", "https://bank.example@evil.example"] {
        #expect(TerminalDisplay.webAddress(link) == nil)
    }
}

@Test func nativeTerminalSeparatesCursorFromOutput() throws {
    #expect(try OCPty.Frame(.string("\u{1b}[32mfixture")) == .output("\u{1b}[32mfixture"))
    let meta = Data([0]) + Data(#"{"cursor":17}"#.utf8)
    #expect(try OCPty.Frame(.data(meta)) == .replayComplete(cursor: 17))
    #expect(throws: OCError.self) { try OCPty.Frame(.data(Data("unrecognized".utf8))) }
    #expect(throws: OCError.self) { try OCPty.Frame(.data(Data([0]) + Data(#"{"cursor":-1}"#.utf8))) }
}

@Test func aMissingShellListDoesNotLookEmpty() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MissingShellListWire.self]
    let transport = URLSession(configuration: config)
    defer { transport.retire() }
    let url = try #require(URL(string: "https://terminal.fixture.invalid"))
    let api = try OCAPI(baseURL: url, token: "fixture-token", transport: transport)
    let terminal = OCPty(api: api, directory: "/fixture")
    await #expect(throws: OCError.self) { try await terminal.running() }
}

private final class MissingShellListWire: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"location":{"directory":"/fixture"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private let ptyFixtureKey = "OC_DIRECT_PTY_FIXTURE"

/// This test only accepts a disposable stock fixture listening on IPv4 loopback.
private struct StockPtyFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
    let siblingDirectory: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[ptyFixtureKey] != nil))
func directStockTerminalLifecycle() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[ptyFixtureKey])
    let fixture = try JSONDecoder().decode(StockPtyFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    try #require((1...65535).contains(fixture.port))
    let url = try #require(URL(string: "http://127.0.0.1:\(fixture.port)"))
    let token = try await OCAPI.redeem(fixture.pairingCode, at: url)
    let api = try OCAPI(baseURL: url, token: token)
    try #require(await api.get("/api/info")["version"].string == "2.6.6")

    let terminal = OCPty(api: api, directory: fixture.directory)
    let title = "Unbound \(UUID().uuidString)"
    let id = try await terminal.create(title: title)
    do {
        #expect(try await terminal.running().first(where: { $0.id == id })?.title == title)
        let sibling = OCPty(api: api, directory: fixture.siblingDirectory)
        await #expect(throws: OCError.self) { try await sibling.resize(id, to: .init(rows: 22, cols: 75)) }
        try await exerciseReconnect(terminal, id: id)
        try await exerciseStockSocket(terminal, id: id)
        try await terminal.remove(id)
        try await terminal.remove(id)
        #expect(try await terminal.status(id) == .gone)
    } catch {
        try? await terminal.remove(id)
        throw error
    }
}

/// Leaves the shell, lets it print, and returns with the cursor. Only the new output may arrive.
private func exerciseReconnect(_ terminal: OCPty, id: String) async throws {
    #expect(try await terminal.running().map(\.id) == [id])
    let first = try terminal.socket(id)
    let second: URLSessionWebSocketTask
    let timeout = Task {
        try await Task.sleep(for: .seconds(12))
        first.cancel(with: .goingAway, reason: nil)
    }
    defer { timeout.cancel() }
    first.resume()
    var cursor: Int?
    while cursor == nil {
        if case .replayComplete(let position) = try OCPty.Frame(await first.receive()) { cursor = position }
    }
    // The fixture's sandbox refuses /bin/sleep, so the shell waits with its own `read`.
    try await first.send(.string("printf 'bef%s\\n' ore; read -t 1; printf 'aft%s\\n' er\r"))
    var seen = ""
    while !seen.contains("before") {
        if case .output(let text) = try OCPty.Frame(await first.receive()) {
            seen += text
            cursor = cursor.map { $0 + text.utf16.count }
        }
    }
    first.cancel(with: .goingAway, reason: nil)
    try await Task.sleep(for: .seconds(2))
    #expect(try await terminal.status(id) == .running)

    second = try terminal.socket(id, after: cursor)
    second.resume()
    defer { second.cancel(with: .goingAway, reason: nil) }
    var missed = ""
    while case .output(let text) = try OCPty.Frame(await second.receive()) { missed += text }
    #expect(missed.contains("after"))
    #expect(!missed.contains("before"))
}

private func exerciseStockSocket(_ terminal: OCPty, id: String) async throws {
    let socket = try terminal.socket(id)
    socket.resume()
    defer { socket.cancel(with: .goingAway, reason: nil) }
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            try await Task.sleep(for: .seconds(12))
            socket.cancel(with: .goingAway, reason: nil)
            throw OCError("The native terminal socket fixture timed out.")
        }
        group.addTask {
            while case .output = try OCPty.Frame(await socket.receive()) {}
            try await terminal.resize(id, to: .init(rows: 37, cols: 91))
            // The printed marker is assembled by the shell so echoing the input cannot satisfy the test.
            try await socket.send(.string("printf 'unbound-%s\\n' 'pty-fixture'; stty size\r"))
            var output = ""
            while !output.contains("unbound-pty-fixture") || !output.contains("37 91") {
                if case .output(let text) = try OCPty.Frame(await socket.receive()) { output += text }
                try #require(output.utf8.count <= 8192)
            }
            try await socket.send(.string("exit 7\r"))
            do {
                while !Task.isCancelled { _ = try await socket.receive() }
            } catch {
                try #require(socket.closeCode == .normalClosure)
            }
            try #require(await terminal.status(id) == .exited(7))
        }
        _ = try await group.next()
        group.cancelAll()
    }
}

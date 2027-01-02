import CryptoKit
import Foundation

/// A signed Unbound server release, as published on the server-stable channel.
struct OCServerUpdateRelease: Sendable, Equatable {
    let sequence: Int
    let appVersion: String
    let securityUpdate: Bool
    let notes: [String]
    let opencode: String
    let addons: [String: String]
    let keyGeneration: Int
}

/// The managed server update status reported by OpenCode's Unbound plugin.
struct OCServerUpdateStatus: Decodable, Sendable, Equatable {
    let managed: Bool
    let canUpdate: Bool?
    let phase: String?
    let sequence: Int?
    let opencode: String?
    let addons: [String: String]?
    let message: String?
    let interrupted: [String]?
    let active: [String: Int]?
    let keyGeneration: Int?
}

/// Reads and verifies the signed Unbound server release. The update itself is
/// installed by the server; this client only verifies what the server will stage.
struct OCServerUpdateClient: Sendable {
    static let manifestURL = URL(string: "https://github.com/kinglollipop-studio/unbound/releases/download/server-stable/server-release.json")!
    static let signatureURL = URL(string: "https://github.com/kinglollipop-studio/unbound/releases/download/server-stable/server-release.sig")!
    private static let rpcPath = "/api/rpc/unbound.server-update/"
    private static let manifestLimit = 64 * 1024
    private static let chainLimit = 8
    private static let spkiHeader: [UInt8] = [0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00]
    private static let versionPattern = "(?:0|[1-9][0-9]{0,8})(?:\\.(?:0|[1-9][0-9]{0,8})){2}"
    private static let addonIDPattern = "unbound\\.[a-z0-9-]{1,64}"

    /// The raw 32-byte Ed25519 public key from the bundled release key file.
    static var productionKey: Data? {
        guard let url = Bundle.module.url(forResource: "unbound-server-release-key.pem", withExtension: nil),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return rawKey(fromPEM: text)
    }

    /// Parses a canonical Ed25519 SubjectPublicKeyInfo PEM key and returns its raw 32-byte key.
    static func rawKey(fromPEM pem: String) -> Data? {
        let lines = pem.split(whereSeparator: { $0.isNewline }).map(String.init)
        guard lines.count >= 3, lines.first == "-----BEGIN PUBLIC KEY-----",
              lines.last == "-----END PUBLIC KEY-----" else { return nil }
        let body = lines.dropFirst().dropLast()
        guard !body.isEmpty, body.allSatisfy({ !$0.isEmpty }) else { return nil }
        guard let der = Data(base64Encoded: body.joined()), der.count == spkiHeader.count + 32,
              der.starts(with: spkiHeader) else { return nil }
        return Data(der.dropFirst(spkiHeader.count))
    }

    private let key: Data?
    private let transport: URLSession?
    private let manifestURL: URL
    private let signatureURL: URL
    #if DEBUG
    private let loopbackFixture: Bool
    #endif
    var hasKey: Bool { key?.count == 32 }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration)
    }()

    init() {
        self.init(key: Self.productionKey, transport: nil)
    }

    init(api: OCAPI) {
        #if DEBUG
        // Native UI tests use a separate signed feed beside an isolated stock
        // OpenCode listener. Never let a fixture key authorize a remote host.
        let environment = ProcessInfo.processInfo.environment
        if api.baseURL.scheme == "http", api.baseURL.host == "127.0.0.1",
           let address = environment["OC_TEST_SERVER_UPDATE_RELEASE_URL"],
           let feed = URL(string: address), feed.scheme == "http", feed.host == "127.0.0.1",
           feed.port != nil, feed.path == "/release", feed.user == nil, feed.password == nil,
           feed.query == nil, feed.fragment == nil, Self.productionKey != nil,
           let pem = environment["OC_TEST_SERVER_UPDATE_RELEASE_KEY"], let key = Self.rawKey(fromPEM: pem) {
            self.init(key: key, transport: nil,
                      manifestURL: feed.appendingPathComponent("server-release.json"),
                      signatureURL: feed.appendingPathComponent("server-release.sig"), loopbackFixture: true)
            return
        }
        #endif
        self.init()
    }

    /// Test injection. Production uses the bundled key and fixed GitHub URLs.
    init(key: Data?, transport: URLSession?, manifestURL: URL = OCServerUpdateClient.manifestURL,
         signatureURL: URL = OCServerUpdateClient.signatureURL) {
        #if DEBUG
        self.init(key: key, transport: transport, manifestURL: manifestURL, signatureURL: signatureURL,
                  loopbackFixture: false)
        #else
        self.key = key
        self.transport = transport
        self.manifestURL = manifestURL
        self.signatureURL = signatureURL
        #endif
    }

    #if DEBUG
    private init(key: Data?, transport: URLSession?, manifestURL: URL, signatureURL: URL, loopbackFixture: Bool) {
        self.key = key
        self.transport = transport
        self.manifestURL = manifestURL
        self.signatureURL = signatureURL
        self.loopbackFixture = loopbackFixture
    }
    #endif

    /// Downloads the published manifest and its detached Ed25519 signature and
    /// verifies the signing key chain before returning any release fields.
    func release(minimumKeyGeneration: Int) async throws -> OCServerUpdateRelease {
        guard let key = self.key, key.count == 32 else {
            throw OCError("The Unbound server update signing key is not available.")
        }
        let bytes = try await fetch(manifestURL, limit: Self.manifestLimit)
        let signature = try await fetch(signatureURL, limit: 64)
        guard signature.count == 64 else {
            throw OCError("The Unbound server update signature has an invalid size.")
        }

        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: bytes)
        } catch {
            throw OCError("The signed Unbound server update is not supported.")
        }
        let chain = manifest.keyChain ?? []
        guard chain.count <= Self.chainLimit else {
            throw OCError("The Unbound server update signing key chain is invalid.")
        }

        var leaf = key
        for (offset, link) in chain.enumerated() {
            let generation = offset + 2
            guard let next = Self.decodeBase64(link.key, count: 32),
                  let proof = Self.decodeBase64(link.signature, count: 64),
                  let current = try? Curve25519.Signing.PublicKey(rawRepresentation: leaf),
                  current.isValidSignature(proof, for: Data("Unbound server release key \(generation)\n\(link.key)\n".utf8)) else {
                throw OCError("The Unbound server update signing key chain is invalid.")
            }
            leaf = next
        }
        guard let leafKey = try? Curve25519.Signing.PublicKey(rawRepresentation: leaf),
              leafKey.isValidSignature(signature, for: bytes) else {
            throw OCError("The Unbound server update signature did not verify.")
        }
        guard chain.count + 1 >= max(1, minimumKeyGeneration) else {
            throw OCError("The Unbound server update uses an older signing key.")
        }

        try Self.validate(manifest)
        var addons: [String: String] = [:]
        for addon in manifest.addons { addons[addon.id] = addon.version }
        return OCServerUpdateRelease(sequence: manifest.sequence, appVersion: manifest.appVersion,
                                     securityUpdate: manifest.securityUpdate, notes: manifest.notes,
                                     opencode: manifest.engine.version, addons: addons,
                                     keyGeneration: chain.count + 1)
    }

    /// Early activity counts for the consent UI. Process-wide sessions and jobs are
    /// read directly; terminals and shell commands are read only for locations the
    /// native service already has loaded, so no old project is opened. The server
    /// still checks every location, inbox and call hold itself before stopping work.
    func preflight(api: OCAPI) async throws -> [String: Int] {
        async let activeRead = api.get("/api/session/active")
        async let jobsRead = api.get("/api/experimental/job", query: ["status": "running"])
        let loaded = try await api.loadedLocations()
        var terminalIDs = Set<String>()
        var commandIDs = Set<String>()
        for directory in loaded.directories.sorted() {
            let query = OCAPI.location(directory)
            async let terminalsRead = api.get("/api/pty", query: query)
            async let commandsRead = api.get("/api/shell", query: query)
            let (terminals, commands) = try await (terminalsRead, commandsRead)
            guard case .array(let terminalRows) = terminals["data"],
                  case .array(let commandRows) = commands["data"] else {
                throw OCError("OpenCode returned an unexpected activity snapshot.")
            }
            for (offset, row) in terminalRows.enumerated() where row["status"].string == "running" {
                terminalIDs.insert(row["id"].string ?? "\(directory)#\(offset)")
            }
            for (offset, row) in commandRows.enumerated() where row["status"].string == "running" {
                commandIDs.insert(row["id"].string ?? "\(directory)#\(offset)")
            }
        }
        let (active, jobs) = try await (activeRead, jobsRead)
        guard case .object(let sessions) = active["data"],
              case .array(let jobRows) = jobs["data"] else {
            throw OCError("OpenCode returned an unexpected activity snapshot.")
        }
        return [
            "sessions": sessions.count,
            "jobs": jobRows.filter { $0["status"].string == "running" }.count,
            "terminals": terminalIDs.count,
            "commands": commandIDs.count,
        ]
    }

    /// Reads the managed update status reported by the server.
    func status(api: OCAPI) async throws -> OCServerUpdateStatus {
        let output = try await Self.emptyCall("getStatus", api: api)
        do {
            let bytes = try JSONEncoder().encode(output)
            return try JSONDecoder().decode(OCServerUpdateStatus.self, from: bytes)
        } catch {
            throw OCError("OpenCode returned an unexpected server update status.")
        }
    }

    /// Asks the server to install the newest published release.
    func request(api: OCAPI) async throws -> Bool {
        let output = try await Self.emptyCall("requestUpdate", api: api)
        return try Self.requested(output)
    }

    /// Asks the server to cancel a requested or running update.
    func cancel(api: OCAPI) async throws -> Bool {
        let output = try await Self.emptyCall("cancelUpdate", api: api)
        return try Self.requested(output)
    }

    /// Tells the server that a live call is active and the update must wait for it.
    func holdCall(api: OCAPI, id: UUID, active: Bool) async throws -> Bool {
        let body: OCValue = ["input": .object(["id": .string(id.uuidString.lowercased()), "active": .bool(active)])]
        let response = try await api.send("POST", Self.rpcPath + "holdCall", body: body)
        let output = try Self.output(response)
        return try Self.requested(output)
    }

    private static func emptyCall(_ method: String, api: OCAPI) async throws -> OCValue {
        let body: OCValue = ["input": .object([:])]
        let response = try await api.send("POST", rpcPath + method, body: body)
        return try output(response)
    }

    private static func output(_ response: OCValue) throws -> OCValue {
        let output = response["output"]
        guard case .object = output else {
            throw OCError("OpenCode returned an unexpected server update response.")
        }
        return output
    }

    private static func requested(_ output: OCValue) throws -> Bool {
        guard let requested = output["requested"].bool else {
            throw OCError("OpenCode did not confirm the server update request.")
        }
        return requested
    }

    private func fetch(_ url: URL, limit: Int) async throws -> Data {
        let session = transport ?? Self.session
        let redirect = OCServerUpdateRedirect()
        var current = url
        var redirects = 0
        while true {
            try Task.checkCancellation()
            #if DEBUG
            let allowLocalFixture = loopbackFixture && current == url
            #else
            let allowLocalFixture = false
            #endif
            guard (current.scheme == "https" || allowLocalFixture), let host = current.host, !host.isEmpty,
                  current.user == nil, current.password == nil else {
                throw OCError("The Unbound server update address is not secure.")
            }
            var request = URLRequest(url: current, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            let (bytes, response) = try await session.bytes(for: request, delegate: redirect)
            guard let http = response as? HTTPURLResponse, let responseURL = http.url else {
                throw OCError("The Unbound server update could not be downloaded.")
            }
            if [301, 302, 303, 307, 308].contains(http.statusCode) {
                guard !allowLocalFixture else { throw OCError("The local test feed redirected unexpectedly.") }
                redirects += 1
                guard redirects <= 5 else {
                    throw OCError("The Unbound server update redirected too many times.")
                }
                guard let location = http.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: location, relativeTo: responseURL)?.absoluteURL,
                      let parts = URLComponents(url: next, resolvingAgainstBaseURL: false),
                      parts.scheme == "https", let nextHost = parts.host, !nextHost.isEmpty,
                      parts.user == nil, parts.password == nil else {
                    throw OCError("The Unbound server update redirect is not secure.")
                }
                current = next
                continue
            }
            guard http.statusCode == 200 else {
                throw OCError("The Unbound server update could not be downloaded.")
            }
            guard http.expectedContentLength <= Int64(limit) else {
                throw OCError("The Unbound server update has an invalid size.")
            }
            var data = Data()
            if http.expectedContentLength > 0 {
                data.reserveCapacity(Int(http.expectedContentLength))
            }
            for try await byte in bytes {
                guard data.count < limit else {
                    throw OCError("The Unbound server update has an invalid size.")
                }
                data.append(byte)
            }
            return data
        }
    }

    private static func decodeBase64(_ value: String, count: Int) -> Data? {
        guard let data = Data(base64Encoded: value), data.count == count, data.base64EncodedString() == value else {
            return nil
        }
        return data
    }

    private static func validate(_ manifest: Manifest) throws {
        let invalid = OCError("The signed Unbound server update is not supported.")
        guard manifest.schema == 1, manifest.sequence >= 1, manifest.sequence < (1 << 53),
              matches(versionPattern, manifest.appVersion),
              manifest.notes.count >= 1, manifest.notes.count <= 20,
              manifest.notes.allSatisfy({ note in
                  (1...500).contains(note.count)
                      && note.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
              }),
              matches(versionPattern, manifest.engine.version),
              manifest.addons.count <= 50 else { throw invalid }
        var ids = Set<String>()
        for addon in manifest.addons {
            guard matches(addonIDPattern, addon.id), matches(versionPattern, addon.version),
                  ids.insert(addon.id).inserted else { throw invalid }
        }
    }

    private static func matches(_ pattern: String, _ value: String) -> Bool {
        value.range(of: "^(?:" + pattern + ")$", options: .regularExpression) != nil
    }

    private struct Manifest: Decodable {
        struct Engine: Decodable {
            let version: String
        }
        struct Addon: Decodable {
            let id: String
            let version: String
        }
        struct Link: Decodable {
            let key: String
            let signature: String
        }

        let schema: Int
        let sequence: Int
        let appVersion: String
        let securityUpdate: Bool
        let notes: [String]
        let engine: Engine
        let addons: [Addon]
        let keyChain: [Link]?

        enum CodingKeys: String, CodingKey {
            case schema, sequence, notes, engine, addons
            case appVersion = "app_version"
            case securityUpdate = "security_update"
            case keyChain = "key_chain"
        }
    }
}

/// Keeps release downloads from following redirects on their own so each hop can be checked.
private final class OCServerUpdateRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

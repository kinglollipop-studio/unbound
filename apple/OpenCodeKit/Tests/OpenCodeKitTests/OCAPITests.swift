import Testing
import Foundation
@testable import OpenCodeKit

private struct CapturedRequest: Sendable {
    let url: URL
    let method: String?
    let headers: [String: String]
    let body: Data?

    func header(_ name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

private enum StubReply: Sendable {
    case http(status: Int, headers: [String: String], body: Data)
    case nonHTTP(body: Data)

    static func json(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> StubReply {
        var merged = ["Content-Type": "application/json"]
        for (key, value) in headers { merged[key] = value }
        return .http(status: status, headers: merged, body: Data(text.utf8))
    }
}

private final class StubRegistry: @unchecked Sendable {
    static let shared = StubRegistry()
    private let lock = NSLock()
    private var handlers: [String: @Sendable (CapturedRequest) -> StubReply] = [:]

    func register(_ id: String, handler: @escaping @Sendable (CapturedRequest) -> StubReply) {
        lock.lock(); defer { lock.unlock() }
        handlers[id] = handler
    }

    func unregister(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        handlers.removeValue(forKey: id)
    }

    func handler(for id: String) -> (@Sendable (CapturedRequest) -> StubReply)? {
        lock.lock(); defer { lock.unlock() }
        return handlers[id]
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [CapturedRequest] = []
    func append(_ request: CapturedRequest) { lock.lock(); items.append(request); lock.unlock() }
    var all: [CapturedRequest] { lock.lock(); defer { lock.unlock() }; return items }
}

private final class StubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client else { return }
        guard let id = request.value(forHTTPHeaderField: "X-OC-Stub"),
              let handler = StubRegistry.shared.handler(for: id),
              let url = request.url else {
            client.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let captured = CapturedRequest(
            url: url,
            method: request.httpMethod,
            headers: request.allHTTPHeaderFields ?? [:],
            body: Self.readBody(from: request)
        )
        switch handler(captured) {
        case let .http(status, headers, body):
            guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
                client.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
                return
            }
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client.urlProtocol(self, didLoad: body) }
            client.urlProtocolDidFinishLoading(self)
        case let .nonHTTP(body):
            let response = URLResponse(url: url, mimeType: nil, expectedContentLength: body.count, textEncodingName: nil)
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty { client.urlProtocol(self, didLoad: body) }
            client.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private func parseURL(_ raw: String) throws -> URL {
    try #require(URL(string: raw))
}

@discardableResult
private func expectOCError(_ op: () async throws -> Void) async -> OCError? {
    do {
        try await op()
        Issue.record("Expected OCError")
        return nil
    } catch let error as OCError {
        return error
    } catch {
        Issue.record("Unexpected error: \(type(of: error))")
        return nil
    }
}

@discardableResult
private func expectSyncOCError(_ op: () throws -> Void) -> OCError? {
    do {
        try op()
        Issue.record("Expected OCError")
        return nil
    } catch let error as OCError {
        return error
    } catch {
        Issue.record("Unexpected error: \(type(of: error))")
        return nil
    }
}

private func withStubAPI(
    baseURL: URL,
    token: String = "fixture-secret-token",
    reply: @escaping @Sendable (CapturedRequest) -> StubReply,
    body: (OCAPI, RequestRecorder) async throws -> Void
) async throws {
    let id = UUID().uuidString
    let recorder = RequestRecorder()
    StubRegistry.shared.register(id) { req in
        recorder.append(req)
        return reply(req)
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    config.httpAdditionalHeaders = ["X-OC-Stub": id]
    let session = URLSession(configuration: config)
    defer {
        session.retire()
        StubRegistry.shared.unregister(id)
    }
    let api = try OCAPI(baseURL: baseURL, token: token, transport: session)
    try await body(api, recorder)
}

@Suite("OpenCodeKit URL, transport, and value tests")
struct OpenCodeKitTests {
    @Test func admittedReadsStopAtRetiredVisit() async throws {
        let gate = OCReadAdmission()
        try await withStubAPI(baseURL: parseURL("http://127.0.0.1:4096"), reply: { _ in .json("{\"data\":true}") }) {
            api, requests in
            let first = try await OCAPI.$readAdmission.withValue(gate) { try await api.get("/api/session/active") }
            #expect(first["data"].bool == true)
            gate.close()
            do {
                _ = try await OCAPI.$readAdmission.withValue(gate) { try await api.get("/api/session/active") }
                Issue.record("A retired visit reached the transport")
            } catch is CancellationError {}
            #expect(requests.all.count == 1)
        }
    }

    @Test func acceptsPrivateHTTPSAndLoopbackHTTP() throws {
        let validOrigins = [
            "https://10.0.0.5:4096",
            "https://192.168.1.20",
            "https://172.16.0.9:8443/",
            "https://studio.local:4096",
            "https://[::1]:4096",
            "http://[::1]:4096",
            "http://127.0.0.1:4096",
            "http://localhost:4096",
            "http://localhost/"
        ]
        for raw in validOrigins {
            let origin = try parseURL(raw)
            #expect(OCAPI.valid(origin))
            let api = try OCAPI(baseURL: origin, token: "fixture-token")
            #expect(api.baseURL == origin)
        }
    }

    @Test func rejectsUnsafeOriginsAndInvalidTokens() throws {
        let invalidOrigins = [
            "http://[::2]:4096",
            "http://10.0.0.5:4096",
            "http://192.168.1.20",
            "http://example.com",
            "https://user:pass@10.0.0.5:4096",
            "https://10.0.0.5:4096/api",
            "https://10.0.0.5:4096?x=1",
            "https://10.0.0.5:4096#frag",
            "https://10.0.0.5:0",
            "ftp://10.0.0.5:4096"
        ]
        for raw in invalidOrigins {
            let origin = try parseURL(raw)
            #expect(!OCAPI.valid(origin))
            expectSyncOCError { _ = try OCAPI(baseURL: origin, token: "fixture-token") }
        }
        let origin = try parseURL("https://10.0.0.5:4096")
        let badTokens = ["", "bad\ntoken", "bad\rtoken", "bad\0token", String(repeating: "a", count: 4097)]
        for token in badTokens {
            expectSyncOCError { _ = try OCAPI(baseURL: origin, token: token) }
        }
    }

    @Test func escapesPathSegmentsAndRejectsUnsafePaths() throws {
        #expect(OCAPI.segment("Az09-_.~") == "Az09-_.~")
        #expect(OCAPI.segment("a/b?c#d%e f+g") == "a%2Fb%3Fc%23d%25e%20f%2Bg")
        #expect(OCAPI.segment("café") == "caf%C3%A9")

        let token = "fixture-secret-token"
        let api = try OCAPI(baseURL: try parseURL("https://10.0.0.5:4096"), token: token)
        let encodedSegment = OCAPI.segment("dir/my item?k=1#v")
        let req = try api.request("/api/session/" + encodedSegment, query: OCAPI.location("/tmp/my repo"))
        let url = try #require(req.url)
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.percentEncodedPath == "/api/session/dir%2Fmy%20item%3Fk%3D1%23v")
        #expect(parts.percentEncodedQuery == "location%5Bdirectory%5D=%2Ftmp%2Fmy%20repo")
        #expect(req.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(req.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        let expectedAuth = "Basic " + Data("opencode:\(token)".utf8).base64EncodedString()
        let authMatches = req.value(forHTTPHeaderField: "Authorization") == expectedAuth
        #expect(authMatches)

        #expect(try api.request("/api/event", savingData: false).value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        #expect(try api.request("/api/event", savingData: true).value(forHTTPHeaderField: "Accept-Encoding") == nil)

        let sortedReq = try api.request("/api/session/s1", query: ["z": "a b", "a": "1/2"])
        let sortedURL = try #require(sortedReq.url)
        let sortedParts = try #require(URLComponents(url: sortedURL, resolvingAgainstBaseURL: false))
        #expect(sortedParts.percentEncodedQuery == "a=1%2F2&z=a%20b")

        let unsafePaths = [
            "/v1/session",
            "/api/session/../secret",
            "/api/session/%2e%2e/secret",
            "/api/session/./item",
            "/api/session/id?x=1",
            "/api/session/id#frag",
            "/api/session/id\\bad",
            "/api/session/id\r\nX-Test: 1",
            "/api/%ZZ"
        ]
        for path in unsafePaths {
            expectSyncOCError { _ = try api.request(path) }
        }
    }

    @Test func leavingAConnectionReplacesOnlyTheSharedSession() throws {
        let origin = try parseURL("https://10.0.0.5:4096")
        let shared = try OCAPI(baseURL: origin, token: "fixture-token")
        let before = shared.transport
        shared.leaveConnection()
        #expect(shared.transport !== before)

        let own = URLSession(configuration: .ephemeral)
        defer { own.retire() }
        let api = try OCAPI(baseURL: origin, token: "fixture-token", transport: own)
        api.leaveConnection()
        #expect(api.transport === own)
    }

    @Test func refusesRedirectsAndIsolatesDefaultSession() async throws {
        let origin = try parseURL("https://10.0.0.5:4096")
        let defaultAPI = try OCAPI(baseURL: origin, token: "fixture-token")
        let config = defaultAPI.transport.configuration
        #expect(config.urlCache == nil)
        #expect(config.httpCookieStorage == nil)
        #expect(config.urlCredentialStorage == nil)
        #expect(!config.httpShouldSetCookies)

        let delegate = try #require(defaultAPI.transport.delegate as? OCSessionDelegate)
        let original = try defaultAPI.request("/api/session")
        let target = URLRequest(url: try parseURL("https://other.example/steal"))
        let originalURL = try #require(original.url)
        let redirResponse = try #require(HTTPURLResponse(
            url: originalURL, statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://other.example/steal"]
        ))
        let task = defaultAPI.transport.dataTask(with: original)
        defer { task.cancel() }
        let next: URLRequest? = await withCheckedContinuation { result in
            delegate.urlSession(defaultAPI.transport, task: task, willPerformHTTPRedirection: redirResponse,
                                newRequest: target, completionHandler: { result.resume(returning: $0) })
        }
        #expect(next == nil)

        try await withStubAPI(baseURL: origin, reply: { _ in
            .http(status: 302, headers: ["Location": "https://other.example/steal"], body: Data("canary_redirect_body".utf8))
        }) { api, recorder in
            let err = try #require(await expectOCError { _ = try await api.get("/api/session") })
            #expect(err.status == 302)
            #expect(err.errorDescription == "OpenCode returned HTTP 302.")
            #expect(!(err.errorDescription ?? "").contains("other.example"))
            #expect(!(err.errorDescription ?? "").contains("canary_redirect_body"))
            #expect(recorder.all.count == 1)
        }
    }

    @Test func sanitizesMalformedAndErrorResponses() async throws {
        let origin = try parseURL("http://127.0.0.1:4096")
        let canary = "internal_stack_trace_canary"

        try await withStubAPI(baseURL: origin, reply: { _ in
            .http(status: 200, headers: ["Content-Type": "text/html"], body: Data("<html>\(canary)</html>".utf8))
        }) { api, _ in
            let err = try #require(await expectOCError { _ = try await api.get("/api/session") })
            #expect(err.status == nil)
            #expect(err.errorDescription == "OpenCode returned an unexpected response for this request.")
            #expect(!(err.errorDescription ?? "").contains(canary))
        }

        try await withStubAPI(baseURL: origin, reply: { _ in .nonHTTP(body: Data()) }) { api, _ in
            let err = try #require(await expectOCError { _ = try await api.get("/api/session") })
            #expect(err.status == nil)
            #expect(err.errorDescription == "The server didn’t respond.")
        }

        let statuses: [(Int, String)] = [
            (401, "Pair with OpenCode again. The code or token is no longer valid."),
            (403, "OpenCode denied this request. Check the server’s access policy."),
            (404, "OpenCode couldn’t find this item on the connected server."),
            (409, "OpenCode reported a conflict. Refresh before trying again."),
            (429, "OpenCode reported a rate limit. Try again later."),
            (502, "OpenCode returned HTTP 502.")
        ]
        for (code, expected) in statuses {
            try await withStubAPI(baseURL: origin, reply: { _ in
                .http(status: code, headers: ["Content-Type": "text/plain"], body: Data(canary.utf8))
            }) { api, _ in
                let err = try #require(await expectOCError { _ = try await api.get("/api/session") })
                #expect(err.status == code)
                #expect(err.errorDescription == expected)
                #expect(!(err.errorDescription ?? "").contains(canary))
                #expect(!err.folderMissing)
            }
        }
    }

    /// A finished task's folder can be gone. That is different from an address the server doesn't have.
    @Test func tellsAMissingFolderFromAMissingItem() async throws {
        let origin = try parseURL("http://127.0.0.1:4096")
        for (tag, missing) in [("LocationNotFoundError", true), ("SessionNotFoundError", false)] {
            try await withStubAPI(baseURL: origin, reply: { _ in
                .http(status: 404, headers: ["Content-Type": "application/json"], body: Data(#"{"_tag":"\#(tag)"}"#.utf8))
            }) { api, _ in
                let err = try #require(await expectOCError { _ = try await api.get("/api/form", query: OCAPI.location("/gone")) })
                #expect(err.status == 404)
                #expect(err.folderMissing == missing)
            }
        }
    }

    @Test func verifiesOutgoingMethodHeadersAndBodies() async throws {
        let origin = try parseURL("https://10.0.0.5:4096")
        let token = "fixture-secret-token"
        let expectedAuth = "Basic " + Data("opencode:\(token)".utf8).base64EncodedString()

        try await withStubAPI(baseURL: origin, token: token, reply: { req in
            switch req.method {
            case "DELETE": return .http(status: 204, headers: [:], body: Data())
            default: return .json(#"{"ok":true,"count":1}"#)
            }
        }) { api, recorder in
            let payload: OCValue = ["title": "Demo", "active": true, "disabled": false, "count": 2, "note": .null]
            let created = try await api.send("POST", "/api/session", body: payload, query: OCAPI.location("/tmp/work"))
            #expect(created["ok"] == .bool(true))
            #expect(created["count"].int == 1)

            let deleted = try await api.send("DELETE", "/api/session/s1")
            #expect(deleted == .null)

            let binary = Data([0x00, 0x01, 0xFE, 0xFF])
            _ = try await api.upload(binary, to: "/api/file", query: ["name": "a b.bin"])

            let sent = recorder.all
            try #require(sent.count == 3)

            let post = sent[0]
            #expect(post.method == "POST")
            #expect(post.header("Content-Type") == "application/json")
            #expect(post.header("Accept") == "application/json")
            #expect(post.header("Cache-Control") == "no-store")
            let postAuthOK = post.header("Authorization") == expectedAuth
            #expect(postAuthOK)
            let postBody = try #require(post.body)
            let decodedPost = try JSONDecoder().decode(OCValue.self, from: postBody)
            #expect(decodedPost == payload)

            let del = sent[1]
            #expect(del.method == "DELETE")
            #expect(del.header("Content-Type") == nil)
            #expect(del.body == nil || del.body?.isEmpty == true)

            let up = sent[2]
            #expect(up.method == "POST")
            #expect(up.header("Content-Type") == "application/octet-stream")
            #expect(up.body == binary)
            let upParts = try #require(URLComponents(url: up.url, resolvingAgainstBaseURL: false))
            #expect(upParts.percentEncodedQuery == "name=a%20b.bin")
        }
    }

    @Test func decodesAndRoundTripsTypedJSONValues() throws {
        let raw = #"{"t":true,"f":false,"zero":0,"one":1,"neg":-42,"frac":3.5,"nil":null,"str":"ok","arr":[1,true,null],"obj":{"k":"v"}}"#
        var value = try JSONDecoder().decode(OCValue.self, from: Data(raw.utf8))

        #expect(value["t"] == .bool(true))
        #expect(value["t"].bool == true)
        #expect(value["t"].int == nil)
        #expect(value["f"] == .bool(false))
        #expect(value["f"].bool == false)
        #expect(value["f"].int == nil)

        #expect(value["zero"] == .number(0))
        #expect(value["zero"].int == 0)
        #expect(value["zero"].bool == nil)
        #expect(value["one"] == .number(1))
        #expect(value["one"].int == 1)
        #expect(value["one"].bool == nil)
        #expect(value["neg"].int == -42)
        #expect(value["frac"] == .number(Decimal(sign: .plus, exponent: -1, significand: 35)))
        #expect(value["frac"].int == nil)

        #expect(value["nil"] == .null)
        #expect(value["nil"].string == nil)
        #expect(value["nil"].bool == nil)
        #expect(value["nil"].int == nil)
        #expect(value["missing"] == .null)
        #expect(value["str"].string == "ok")
        #expect(value["arr"].array == [1, true, .null])
        #expect(value["obj"]["k"].string == "v")

        value["added"] = false
        let encoded = try value.json()
        let roundTripped = try JSONDecoder().decode(OCValue.self, from: Data(encoded.utf8))
        #expect(roundTripped == value)
        #expect(roundTripped["added"] == .bool(false))
    }
}

@Test func widgetSessionCensusRejectsAPartialFinalPageWithoutChangingBoardReads() async throws {
    try await withStubAPI(baseURL: parseURL("https://fixture.invalid"), reply: { request in
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems
        if query?.contains(where: { $0.name == "cursor" && $0.value == "page-two" }) == true {
            return .json(#"{"data":[{"id":"second"}]}"#, status: 206)
        }
        return .json(#"{"data":[{"id":"first"}],"cursor":{"next":"page-two"}}"#)
    }) { api, _ in
        let client = OCSessionClient(api: api)
        let ordinary = try await OCTaskDirectory.sessions(client)
        #expect(ordinary.map(\.id) == ["first", "second"])
        let error = await expectOCError {
            _ = try await OCTaskDirectory.sessions(client, requireComplete: true)
        }
        #expect(error?.localizedDescription == "OpenCode returned an incomplete inventory.")
    }
}

@Test func widgetSessionCensusFollowsACompleteNativeCursor() async throws {
    try await withStubAPI(baseURL: parseURL("https://fixture.invalid"), reply: { request in
        let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems
        if query?.contains(where: { $0.name == "cursor" && $0.value == "page-two" }) == true {
            return .json(#"{"data":[{"id":"second"}],"cursor":{"previous":"page-one"}}"#)
        }
        return .json(#"{"data":[{"id":"first"}],"cursor":{"next":"page-two"}}"#)
    }) { api, _ in
        let complete = try await OCTaskDirectory.sessions(OCSessionClient(api: api), requireComplete: true)
        #expect(complete.map(\.id) == ["first", "second"])
    }
}

@Test func negotiatesMediaReferencesOnlyOnNativeAttachmentReads() async throws {
    try await withStubAPI(baseURL: parseURL("https://fixture.invalid"), reply: { _ in .json("{}") }) { api, recorder in
        _ = try await api.sessionMedia("ses_a", .history, query: ["limit": "60"])
        _ = try await api.sessionMedia("ses_a", .message("msg_c"))
        _ = try await api.sessionMedia("ses_a", .inbox)
        _ = try await api.get("/api/session/ses_a")
        _ = try await api.get("/api/experimental/session/ses_a/asset")
        _ = try await api.send("POST", "/api/session/ses_a/prompt", body: ["text": "Fixture"])
        _ = try await api.data("/api/experimental/media/" + String(repeating: "a", count: 64))
        let requests = recorder.all
        #expect(requests.count == 7)
        #expect(requests.prefix(3).map { $0.url.path } == [
            "/api/session/ses_a/message", "/api/session/ses_a/message/msg_c", "/api/session/ses_a/inbox"
        ])
        #expect(requests.prefix(3).allSatisfy {
            $0.method == "GET" && $0.header("X-OpenCode-Capabilities") == "experimental-media-uri"
        })
        #expect(requests.dropFirst(3).allSatisfy { $0.header("X-OpenCode-Capabilities") == nil })
    }
}

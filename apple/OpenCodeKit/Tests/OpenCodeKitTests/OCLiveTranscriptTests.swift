import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite(.serialized)
@MainActor
struct OCLiveTranscriptTests {
    @Test func captionOrderAndMarkdown() throws {
        var transcript = OCLiveTranscript(
            sessionID: "ses/fixture", title: "Research\n# heading", started: Date(timeIntervalSince1970: 0)
        )
        let firstPath = transcript.path
        transcript.append("Hello", speaker: .user)
        let firstID = transcript.lines.first?.id
        transcript.append(" there\n<image>", speaker: .user)
        transcript.append("Got it", speaker: .assistant)
        transcript.append("Thanks", speaker: .user)
        transcript.append("", speaker: .assistant)

        #expect(transcript.path == firstPath)
        #expect(firstPath.hasPrefix("History/Voice/"))
        #expect(firstPath.hasSuffix(".md"))
        #expect(firstPath.split(separator: "/").count == 3)
        #expect(firstPath != OCLiveTranscript(sessionID: "ses/fixture", title: "Research").path)
        #expect(transcript.lines.map(\.speaker) == [.user, .assistant, .user])
        #expect(transcript.lines.first?.id == firstID)
        #expect(transcript.lines.map(\.text) == ["Hello there\n<image>", "Got it", "Thanks"])
        #expect(transcript.markdown.contains("1970-01-01T00:00:00.000Z"))
        #expect(transcript.markdown.contains("**Session** · ses/fixture"))
        #expect(transcript.markdown.contains("## You\n\n> Hello there\n> &lt;image&gt;\n\n## GPT Live\n\n> Got it\n\n## You\n\n> Thanks"))
    }

    @Test func scopedListingReadsOnlyOwnedFilesAndRendersLiteralCaptions() async throws {
        let writer = try makeWriter()
        let began = Date(timeIntervalSince1970: 3.125)
        var spoken = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha", started: began)
        let user = "First\n\n## GPT Live\n> &lt;escaped&gt; ![example](example.test) \\"
        spoken.append(user, speaker: .user)
        spoken.append("<script> & **literal**", speaker: .assistant)
        let other = OCLiveTranscript(sessionID: "ses_beta", title: "Beta")
        let conflict = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha")
        let wrongSession = spoken.markdown.replacingOccurrences(of: "ses\\_alpha", with: "ses\\_beta")
        TranscriptWire.state.withLock {
            $0.files[spoken.path] = Data(spoken.markdown.utf8)
            $0.files[other.path] = Data(wrongSession.utf8)
            $0.files[conflict.path] = Data(wrongSession.utf8)
            $0.files["History/Voice/Unrelated.md"] = Data("Unrelated document".utf8)
        }

        await writer.load(sessionID: "ses_alpha")
        let loaded = try #require(writer.captions[spoken.path])
        #expect(writer.captions.count == 1)
        #expect(loaded.started == began)
        #expect(loaded.lines.map(\.speaker) == [.user, .assistant])
        #expect(loaded.lines.map(\.text) == [user, "<script> & **literal**"])
        let reads = TranscriptWire.state.withLock { $0.requests }
        #expect(reads.first?.path == "/api/fs/list")
        #expect(reads.first?.query["path"] == "History/Voice")
        #expect(Set(reads.dropFirst().map(\.path)) ==
                ["/api/fs/read/" + spoken.path, "/api/fs/read/" + conflict.path])
        #expect(reads.allSatisfy { $0.query["location[directory]"] == TranscriptWire.directory })
    }

    @Test func refreshReplacesARemoteCheckpointButKeepsLocalFailedCaptions() async throws {
        let reader = try makeWriter()
        var checkpoint = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha")
        checkpoint.append("Waiting for the answer.", speaker: .user)
        let path = checkpoint.path
        TranscriptWire.state.withLock { $0.files[path] = Data(checkpoint.markdown.utf8) }
        await reader.load(sessionID: "ses_alpha")
        #expect(reader.captions[path]?.lines.map(\.text) == ["Waiting for the answer."])

        checkpoint.append("Here is the final answer.", speaker: .assistant)
        TranscriptWire.state.withLock { $0.files[path] = Data(checkpoint.markdown.utf8) }
        await reader.load(sessionID: "ses_alpha", refresh: true)
        #expect(reader.captions[path]?.lines.map(\.text) == ["Waiting for the answer.", "Here is the final answer."])

        checkpoint.append("Local unsaved caption.", speaker: .user)
        await reader.saveFinal(checkpoint)?.value
        #expect(reader.status[path] == .failed)
        await reader.load(sessionID: "ses_alpha", refresh: true)
        #expect(reader.captions[path]?.lines.last?.text == "Local unsaved caption.")
    }

    @Test func transcriptPlacementFollowsNativeDatesAndPaging() throws {
        let old = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha", started: Date(timeIntervalSince1970: 1))
        let mid = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha", started: Date(timeIntervalSince1970: 3))
        let tail = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha", started: Date(timeIntervalSince1970: 5))
        let messages = try [
            OCMessage(raw: ["id": "a", "type": "user", "time": ["created": 2_000]]),
            OCMessage(raw: ["id": "b", "type": "assistant", "time": ["created": 4_000]])
        ]
        let visible = OCLiveCaptionPlacement(captions: [mid, tail, old], messages: messages, hasEarlier: true)
        #expect(visible.before["a"] == nil)
        #expect(visible.before["b"]?.map(\.path) == [mid.path])
        #expect(visible.tail.map(\.path) == [tail.path])
        let complete = OCLiveCaptionPlacement(captions: [mid, tail, old], messages: messages, hasEarlier: false)
        #expect(complete.before["a"]?.map(\.path) == [old.path])
    }

    @Test func scopedToOriginalProjectAndSession() async throws {
        let writer = try makeWriter()
        var empty = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha")
        empty.append("   \n", speaker: .user)
        try await writer.save(empty)
        #expect(TranscriptWire.state.withLock { $0.requests.isEmpty })

        var mismatched = OCLiveTranscript(sessionID: "ses_beta", title: "Beta")
        mismatched.append("Keep in Beta", speaker: .user)
        let wrongProject = await #expect(throws: OCError.self) { try await writer.save(mismatched) }
        #expect(wrongProject?.status == 409)
        var workspace = OCLiveTranscript(sessionID: "ses_workspace", title: "Remote")
        workspace.append("Keep in the original workspace", speaker: .user)
        let wrongWorkspace = await #expect(throws: OCError.self) { try await writer.save(workspace) }
        #expect(wrongWorkspace?.status == 409)
        #expect(TranscriptWire.state.withLock { $0.writes.isEmpty })

        var transcript = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha")
        transcript.append("Keep in Alpha", speaker: .user)
        try await writer.save(transcript)
        let requests = TranscriptWire.state.withLock { $0.requests }
        #expect(requests.map(\.path) == [
            "/api/session/ses_beta", "/api/session/ses_workspace", "/api/session/ses_alpha",
            "/api/fs/read/" + transcript.path, "/api/experimental/fs/write"
        ])
        #expect(requests.suffix(2).allSatisfy { $0.query["location[directory]"] == TranscriptWire.directory })
        #expect(requests.last?.query["path"] == transcript.path)
        #expect(TranscriptWire.state.withLock { $0.files[transcript.path] } == Data(transcript.markdown.utf8))
    }

    @Test func rejectsUnrelatedContentAndUnexpectedReceipt() async throws {
        let writer = try makeWriter()
        var transcript = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha")
        transcript.append("Spoken", speaker: .user)
        let name = transcript.path
        let unrelated = Data("Already belongs to another file".utf8)
        TranscriptWire.state.withLock { $0.files[name] = unrelated }
        let conflict = await #expect(throws: OCError.self) { try await writer.save(transcript) }
        #expect(conflict?.status == 409)
        #expect(TranscriptWire.state.withLock { $0.files[name] == unrelated && $0.writes.isEmpty })

        TranscriptWire.state.withLock { state in
            state.files.removeValue(forKey: name)
            state.invalidReceipt = true
        }
        await #expect(throws: OCError.self) { try await writer.save(transcript) }
        #expect(TranscriptWire.state.withLock { $0.writes.count } == 1)
    }

    @Test func retryConfirmsWriteAfterLostResponse() async throws {
        let writer = try makeWriter()
        var transcript = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha")
        transcript.append("First", speaker: .user)
        TranscriptWire.state.withLock { $0.dropNextReceipt = true }
        await #expect(throws: URLError.self) { try await writer.save(transcript) }
        try await writer.save(transcript)
        #expect(TranscriptWire.state.withLock { $0.writes.count } == 1)

        transcript.append(" and second", speaker: .user)
        try await writer.save(transcript)
        let name = transcript.path
        #expect(TranscriptWire.state.withLock { $0.writes.count } == 2)
        #expect(TranscriptWire.state.withLock { $0.files[name] } == Data(transcript.markdown.utf8))
    }

    @Test func serializesUpdatesAndRejectsStaleSnapshots() async throws {
        let writer = try makeWriter()
        var transcript = OCLiveTranscript(sessionID: "ses_alpha", title: "Alpha")
        transcript.append("First", speaker: .user)
        let old = transcript
        TranscriptWire.state.withLock { $0.holdNextReceipt = true }
        let first = Task { try await writer.save(old) }
        defer { TranscriptWire.release() }
        let deadline = ContinuousClock.now + .seconds(2)
        while TranscriptWire.held.withLock({ $0 == nil }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(TranscriptWire.held.withLock { $0 != nil })

        transcript.append("Second", speaker: .assistant)
        let newest = transcript
        var secondStarted = false
        let second = Task {
            secondStarted = true
            try await writer.save(newest)
        }
        while !secondStarted { await Task.yield() }
        #expect(TranscriptWire.state.withLock { $0.writes.count } == 1)
        TranscriptWire.release()
        try await first.value
        try await second.value
        try await writer.save(old)

        #expect(TranscriptWire.state.withLock { $0.writes } == [Data(old.markdown.utf8), Data(newest.markdown.utf8)])
        let name = newest.path
        #expect(TranscriptWire.state.withLock { $0.files[name] } == Data(newest.markdown.utf8))
    }

    private func makeWriter() throws -> OCLiveTranscriptWriter {
        TranscriptWire.state.withLock { $0 = .init() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TranscriptWire.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://transcript-fixture.invalid")),
                            token: "fixture", transport: URLSession(configuration: config))
        return OCLiveTranscriptWriter(api: api, directory: TranscriptWire.directory)
    }
}

private final class TranscriptWire: URLProtocol {
    static let directory = "/fixture/Project #1"

    struct Request: Sendable {
        let path: String
        let query: [String: String]
    }

    struct State: Sendable {
        var requests: [Request] = []
        var files: [String: Data] = [:]
        var writes: [Data] = []
        var invalidReceipt = false
        var dropNextReceipt = false
        var holdNextReceipt = false
    }

    struct Receipt: @unchecked Sendable {
        let source: TranscriptWire
        let url: URL
        let data: Data
    }

    static let state = Mutex(State())
    static let held = Mutex<Receipt?>(nil)

    static func release() {
        let receipt = held.withLock { receipt in
            defer { receipt = nil }
            return receipt
        }
        if let receipt { receipt.source.reply(200, at: receipt.url, data: receipt.data) }
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { first, _ in first })
        let path = url.path
        Self.state.withLock { $0.requests.append(Request(path: path, query: query)) }
        switch request.httpMethod {
        case "GET" where path.hasPrefix("/api/session/"):
            let id = url.lastPathComponent
            var location = ["directory": id == "ses_beta" ? "/fixture/Beta" : Self.directory]
            if id == "ses_workspace" { location["workspaceID"] = "workspace_other" }
            reply(200, at: url, data: Self.json(["data": ["id": id, "location": location]]))
        case "GET" where path == "/api/fs/list":
            let entries = Self.state.withLock { $0.files.keys.sorted() }.map { ["path": $0, "type": "file"] }
            reply(200, at: url, data: Self.json(["data": entries, "location": ["directory": Self.directory]]))
        case "GET" where path.hasPrefix("/api/fs/read/"):
            let name = String(path.dropFirst("/api/fs/read/".count))
            let data = Self.state.withLock { $0.files[name] }
            reply(data == nil ? 404 : 200, at: url, data: data ?? Data())
        case "POST" where path == "/api/experimental/fs/write":
            guard let name = query["path"], let directory = query["location[directory]"], let data = readBody() else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData)); return
            }
            let flags = Self.state.withLock { state in
                state.files[name] = data
                state.writes.append(data)
                defer { state.dropNextReceipt = false; state.holdNextReceipt = false }
                return (state.invalidReceipt, state.dropNextReceipt, state.holdNextReceipt)
            }
            if flags.1 {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let absolute = (directory as NSString).appendingPathComponent(name)
            let receipt = Self.json(["location": ["directory": directory],
                                     "data": ["path": flags.0 ? "/fixture/Wrong file.md" : absolute]])
            if flags.2 {
                Self.held.withLock { $0 = Receipt(source: self, url: url, data: receipt) }
            } else {
                reply(200, at: url, data: receipt)
            }
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    private func readBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let length = stream.read(&bytes, maxLength: bytes.count)
            if length < 0 { return nil }
            if length == 0 { break }
            data.append(bytes, count: length)
        }
        return data
    }

    private static func json(_ value: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: value)) ?? Data()
    }

    private func reply(_ status: Int, at url: URL, data: Data) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

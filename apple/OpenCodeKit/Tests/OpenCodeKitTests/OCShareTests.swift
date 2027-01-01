import Foundation
import Synchronization
import Testing
#if os(iOS)
import UIKit
#endif
import UniformTypeIdentifiers
@testable import OpenCodeKit

@Suite("Sharing from other apps", .serialized)
@MainActor
struct OCShareTests {
    @Test func offersEverythingFirstThenTheChannelsUsedLast() async throws {
        let share = try makeShare()
        await share.open([])
        #expect(share.destination?.id == "ses_main")
        #expect(share.suggestions.map(\.id) == ["ses_main", "ses_new", "ses_old"])
        #expect(share.tasks.map(\.id) == ["ses_task"])
        share.destination = share.suggestions.last
        #expect(share.suggestions.map(\.id) == ["ses_main", "ses_new", "ses_old"])
        let task = try #require(share.tasks.first)
        #expect(share.parent(of: task)?.id == "ses_new")
        // A chat picked from the full list joins the short one.
        share.destination = task
        #expect(share.suggestions.map(\.id) == ["ses_main", "ses_task", "ses_new"])
        #expect(!share.canSend)
    }

    @Test func allChatsLoadsStockRootsAndChannelsBeyondTheFirstPage() async throws {
        let share = try makeShare()
        ShareWire.state.withLock { $0.pagedRoots = true }
        await share.open([])
        #expect(share.warning == nil)
        #expect(share.suggestions.map(\.id) == ["ses_main", "ses_new", "ses_old"])
        #expect(share.channels.contains { $0.id == "ses_later" })
        #expect(share.otherChats.count == 97)
        let stock = try #require(share.otherChats.first { $0.id == "ses_stock" })
        #if os(iOS)
        #expect(OCShareSheet.matches(stock, query: "Stock conversation"))
        #endif
        share.destination = stock
        share.text = "Share to this chat"
        #expect(share.canSend)
    }

    @Test func aFailedOlderPageKeepsTheChatsAlreadyLoaded() async throws {
        let share = try makeShare()
        ShareWire.state.withLock {
            $0.pagedRoots = true
            $0.failOlderPage = true
        }
        await share.open([])
        share.text = "For this chat"
        #expect(!share.canSend && share.destination == nil)
        #expect(share.channels.contains { $0.id == "ses_main" })
        #expect(share.otherChats.contains { $0.id == "ses_stock" })
        #expect(share.warning != nil)

        let chosen = try #require(share.channels.first { $0.id == "ses_new" })
        share.destination = chosen
        #expect(share.canSend)
        ShareWire.state.withLock { $0.failOlderPage = false }
        await share.retry()
        #expect(share.warning == nil && share.canSend && share.destination?.id == "ses_new")
        #expect(share.channels.contains { $0.id == "ses_later" })
    }

    @Test func choosingAChatAfterAPartialLoadTranscribesBeforeSending() async throws {
        let share = try makeShare()
        ShareWire.state.withLock {
            $0.pagedRoots = true
            $0.failOlderPage = true
        }
        await share.open([try provider("Feedback.wav", OCVoiceWAV.file(Data(count: 32_000)))])
        #expect(share.hasChats && share.canRetryChats)
        #expect(share.destination == nil && share.transcribing.isEmpty)
        let chosen = try #require(share.channels.first { $0.id == "ses_main" })
        share.destination = chosen
        await share.send()
        let sent = try #require(ShareWire.state.withLock { $0.prompts.first })
        #expect(sent["files"].array.map { $0["name"] } == ["Feedback.wav", "Feedback.wav transcript.txt"])
    }

    @Test func sendsARecordingWithItsTranscriptAndSharedText() async throws {
        let share = try makeShare()
        await share.open([try provider("Feedback.wav", OCVoiceWAV.file(Data(count: 32_000))),
                          NSItemProvider(object: "From a friend" as NSString)])
        #expect(share.files.map(\.name) == ["Feedback.wav"] && share.text == "From a friend")
        await share.send()
        #expect(share.sent && share.issue == nil)
        let sent = try #require(ShareWire.state.withLock { $0.prompts.first })
        #expect(sent["text"] == "From a friend")
        #expect(sent["files"].array.map { $0["name"] } == ["Feedback.wav", "Feedback.wav transcript.txt"])
    }

    @Test func aWebPageWithAFileLikeTitleStaysALink() async throws {
        let share = try makeShare()
        let page = NSItemProvider(object: try #require(URL(string: "https://nodejs.org/en")) as NSURL)
        page.suggestedName = "Node.js"
        await share.open([page])
        #expect(share.files.isEmpty && share.text == "https://nodejs.org/en" && share.issue == nil)
    }

    @Test func attachesARecordingOfferedBesideALink() async throws {
        let share = try makeShare()
        let recording = try provider("Feedback.wav", OCVoiceWAV.file(Data(count: 32_000)))
        recording.registerObject(try #require(URL(string: "https://example.com/feedback")) as NSURL, visibility: .all)
        await share.open([recording])
        #expect(share.files.map(\.name) == ["Feedback.wav"] && share.text.isEmpty)
    }

    @Test func addsOnlyTheFirstTenItems() async throws {
        let share = try makeShare()
        await share.open((0..<11).map { NSItemProvider(object: "Line \($0)" as NSString) })
        #expect(share.text.split(separator: "\n").count == 10 && share.warning != nil)
    }

    @Test func countsEverythingLeftOutAndStillSendsAtOnce() async throws {
        let share = try makeShare()
        let large = try provider("large.pdf", Data(count: OCShare.maximumBytes + 1))
        let recording = try provider("Feedback.wav", OCVoiceWAV.file(Data(count: 32_000)))
        await share.open([large, recording] + (0..<9).map { NSItemProvider(object: "Line \($0)" as NSString) })
        #expect(share.warning?.hasPrefix("2 items") == true)
        await share.send()
        #expect(share.sent)
    }

    @Test func saysWhenATranscriptIsMissingBeforeSendingWithoutIt() async throws {
        let share = try makeShare()
        ShareWire.state.withLock { $0.transcript = nil }
        await share.open([try provider("Feedback.wav", OCVoiceWAV.file(Data(count: 32_000)))])
        await share.send()
        #expect(!share.sent && share.issue != nil)
        await share.send()
        #expect(share.sent)
    }

    private static func question(_ id: String) -> OCValue {
        ["id": .string(id), "metadata": ["kind": "question", "tool": ["id": "call_1"]]]
    }

    @Test func cancellingWhileTheChatsLoadStartsNoTranscript() async throws {
        let share = try makeShare()
        share.cancel()
        await share.open([try provider("Feedback.wav", OCVoiceWAV.file(Data(count: 32_000)))])
        #expect(share.files.count == 1 && share.destination != nil)
        #expect(share.transcribing.isEmpty)
    }

    @Test(arguments: [false, true])
    func aRepeatedSendKeepsItsMessageIDAndLeavesNewQuestionsOpen(lookupFailed: Bool) async throws {
        let share = try makeShare()
        await share.open([])
        share.text = "Hello"
        ShareWire.state.withLock {
            $0.dropReply = true
            $0.forms = lookupFailed ? nil : [Self.question("frm_before")]
        }
        await share.send()
        #expect(!share.sent && share.issue != nil)
        ShareWire.state.withLock { $0.forms = [Self.question("frm_after")] }
        await share.send()
        #expect(share.sent)
        let ids = ShareWire.state.withLock { $0.prompts.map { $0["id"] } }
        #expect(ids.count == 2 && ids.first == ids.last)
        let expected: [String: Int] = lookupFailed ? [:] : ["frm_before": 2]
        #expect(ShareWire.state.withLock { $0.closed } == expected)
    }

    @Test func aFailedOneShotSendLeavesNoQuestionSnapshotForAnotherAttempt() async throws {
        let client = OCSessionClient(api: try makeAPI())
        let id = OCSessionClient.newMessageID()
        ShareWire.state.withLock {
            $0.rejectPrompt = true
            $0.forms = [Self.question("frm_before")]
        }
        let rejected = try? await client.send("ses_main", messageID: id, text: "Hello", leavingQuestions: .current)
        #expect(rejected == nil)
        #expect(ShareWire.state.withLock { $0.closed.isEmpty })
        // The server rejected this ID before admission. Probe it for a stale process-wide entry.
        ShareWire.state.withLock {
            $0.rejectPrompt = false
            $0.forms = [Self.question("frm_current")]
        }
        try await client.send("ses_main", messageID: id, text: "Hello", leavingQuestions: .current)
        #expect(ShareWire.state.withLock { $0.closed } == ["frm_current": 1])
    }

    @Test func sharingOverAnOpenQuestionClosesOnlyTheAgentsOwn() async throws {
        let share = try makeShare()
        ShareWire.state.withLock {
            $0.forms = [["id": "frm_question", "metadata": ["kind": "question", "tool": ["id": "call_1"]]],
                        ["id": "frm_limit", "metadata": ["kind": "question", "plugin": "unbound.fallback"]]]
        }
        await share.open([NSItemProvider(object: "From a friend" as NSString)])
        await share.send()
        #expect(share.sent)
        #expect(ShareWire.state.withLock { $0.closed } == ["frm_question": 1])
    }

    @Test func leavesOutFilesTooLargeForTheShareSheet() async throws {
        let share = try makeShare()
        await share.open([try provider("large.pdf", Data(count: OCShare.maximumBytes + 1))])
        #expect(share.files.isEmpty && share.warning?.contains("large.pdf") == true)
    }

    @Test func retryingTheChatListKeepsTheWarningAboutAnOmittedFile() async throws {
        let share = try makeShare()
        ShareWire.state.withLock { $0.offline = true }
        let large = try provider("large.pdf", Data(count: OCShare.maximumBytes + 1))
        await share.open([large, NSItemProvider(object: "From a friend" as NSString)])
        #expect(share.files.isEmpty && share.channels.isEmpty)
        let warning = try #require(share.warning)
        #expect(warning.contains("large.pdf") && warning.contains("Couldn’t reach OpenCode"))

        ShareWire.state.withLock { $0.offline = false }
        await share.retry()
        #expect(share.canSend && share.files.isEmpty)
        #expect(share.warning == "large.pdf is too large to share here. Open Unbound and attach it in the chat.")
    }

    #if os(iOS)
    @Test func chatSearchTrimsLeadingAndTrailingWhitespace() throws {
        let chat = try OCSession(raw: ["id": "ses_research", "title": "Research", "location": ["directory": "/fixture"]])
        #expect(OCShareSheet.matches(chat, query: "Research "))
        #expect(OCShareSheet.matches(chat, query: "  research\n"))
        #expect(OCShareSheet.matches(chat, query: "   "))
        #expect(!OCShareSheet.matches(chat, query: "Finance "))
    }

    @Test func firstResponderFindsNestedViewWithoutUIApplication() {
        final class ActiveView: UIView {
            override var isFirstResponder: Bool { true }
        }
        let root = UIView()
        let container = UIView()
        let active = ActiveView()
        root.addSubview(container)
        #expect(OCShareSheet.firstResponder(in: root) == nil)
        container.addSubview(active)
        #expect(OCShareSheet.firstResponder(in: root) === active)
    }
    #endif

    private func makeShare() throws -> OCShare { OCShare(api: try makeAPI()) }

    private func makeAPI() throws -> OCAPI {
        ShareWire.state.withLock { $0 = .init() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ShareWire.self]
        let url = try #require(URL(string: "https://share.invalid"))
        return try OCAPI(baseURL: url, token: "fixture-token", transport: URLSession(configuration: configuration))
    }

    /// A file held in memory, offered the way another app does.
    private func provider(_ name: String, _ data: Data) throws -> NSItemProvider {
        let type = try #require(UTType(filenameExtension: (name as NSString).pathExtension))
        let provider = NSItemProvider()
        provider.suggestedName = name
        provider.registerDataRepresentation(for: type, visibility: .all) { done in
            done(data, nil)
            return nil
        }
        return provider
    }
}

private final class ShareWire: URLProtocol {
    struct State: Sendable {
        var transcript: String? = "The button is too small."
        var pagedRoots = false
        var failOlderPage = false
        var offline = false
        var dropReply = false
        var rejectPrompt = false
        var prompts: [OCValue] = []
        var forms: [OCValue]? = []
        /// Each closed question, with how many messages had arrived by then.
        var closed: [String: Int] = [:]
    }

    static let state = Mutex(State())

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/session"):
            if Self.state.withLock({ $0.offline }) {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            let rootsOnly = url.query?.contains("parentID=null") == true
            if Self.state.withLock({ $0.pagedRoots }) {
                if url.query?.contains("cursor=older") == true {
                    if Self.state.withLock({ $0.failOlderPage }) { return respond(url, .null, status: 503) }
                    respond(url, ["data": [Self.channel("ses_later", updated: 0)]])
                    return
                }
                if rootsOnly {
                    guard url.query?.contains("archived=false") == true, url.query?.contains("limit=100") == true else {
                        return respond(url, .null, status: 400)
                    }
                    let stock: OCValue = ["id": "ses_stock", "title": "Stock conversation", "location": ["directory": "/fixture"]]
                    let extra: [OCValue] = (0..<96).map { ["id": .string("ses_extra_\($0)")] }
                    respond(url, ["data": .array(Self.channels + [stock] + extra), "cursor": ["next": "older"]])
                    return
                }
            }
            respond(url, ["data": .array(rootsOnly ? Self.channels : Self.channels + [Self.task])])
        case ("GET", "/api/config"):
            respond(url, [["type": "directory", "path": "/fixture/config"]])
        case ("GET", "/api/model"):
            respond(url, ["location": ["directory": "/fixture/config"], "data": [[
                "id": "cohere-transcribe-2.0", "providerID": "cohere", "modelID": "cohere-transcribe-2.0",
                "type": "transcription", "enabled": true, "settings": ["baseURL": "http://127.0.0.1:8002/v1"],
                "package": "@opencode/ai/protocols/openai-transcription",
            ]]])
        case ("POST", "/api/experimental/generate/transcription"):
            guard let transcript = Self.state.withLock({ $0.transcript }) else { return respond(url, .null, status: 503) }
            respond(url, ["data": ["text": .string(transcript)]])
        case ("GET", "/api/session/ses_main/form"):
            guard let forms = Self.state.withLock({ $0.forms }) else { return respond(url, .null, status: 503) }
            respond(url, ["data": .array(forms)])
        case ("DELETE", let path) where path.hasPrefix("/api/session/ses_main/form/"):
            guard url.query?.contains("message=") == true else { return respond(url, .null, status: 400) }
            Self.state.withLock { $0.closed[url.lastPathComponent] = $0.prompts.count }
            respond(url, .null)
        case ("POST", "/api/session/ses_main/prompt"):
            if Self.state.withLock({ $0.rejectPrompt }) { return respond(url, .null, status: 400) }
            guard let body = readBody() else { return respond(url, .null, status: 400) }
            let dropped = Self.state.withLock { state in
                state.prompts.append(body)
                defer { state.dropReply = false }
                return state.dropReply
            }
            if dropped { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
            respond(url, ["data": ["id": body["id"], "sessionID": "ses_main", "type": "user", "payload": ["text": body["text"]]]])
        default:
            respond(url, .null, status: 404)
        }
    }

    private static let channels: [OCValue] = [
        channel("ses_old", updated: 1), channel("ses_new", updated: 3), channel("ses_main", updated: 2, primary: true),
    ]
    private static let task: OCValue = ["id": "ses_task", "title": "Task", "parentID": "ses_new",
                                        "location": ["directory": "/fixture"]]

    private static func channel(_ id: String, updated: Int, primary: Bool = false) -> OCValue {
        ["id": .string(id), "title": .string(id), "location": ["directory": "/fixture"],
         "time": ["created": 1, "updated": .number(Decimal(updated * 1_000))],
         "metadata": ["unbound.sidebar": ["icon": "number", "primary": .bool(primary)]]]
    }

    private func respond(_ url: URL, _ payload: OCValue, status: Int = 200) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil),
              let data = try? JSONEncoder().encode(payload) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func readBody() -> OCValue? {
        if let bytes = request.httpBody { return try? JSONDecoder().decode(OCValue.self, from: bytes) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONDecoder().decode(OCValue.self, from: bytes)
    }
}

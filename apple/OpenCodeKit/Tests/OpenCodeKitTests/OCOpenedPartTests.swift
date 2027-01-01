import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite("Opening things in a conversation")
struct OCOpenedPartTests {
    private func part(_ minY: CGFloat, _ maxY: CGFloat) -> OCOpenedPart {
        OCOpenedPart(open: true, byItself: false, minY: minY, maxY: maxY)
    }

    @Test("What is already in view stays where it is")
    func staysPut() {
        #expect(part(1_100, 1_300).offset(top: 1_000, viewport: 500) == nil)
    }

    @Test("Something opened behind the message box moves up just far enough")
    func movesIntoView() {
        #expect(part(1_450, 1_600).offset(top: 1_000, viewport: 500) == 1_112)
    }

    @Test("Something taller than the screen shows its start")
    func startsAtTheFirstLine() {
        #expect(part(1_450, 3_000).offset(top: 1_000, viewport: 500) == 1_438)
    }

    @Test("Opening never moves the conversation back")
    func neverGoesBack() {
        #expect(part(600, 3_000).offset(top: 1_000, viewport: 500) == nil)
    }

    @Test("A card that is typed in keeps its place only for someone who had it in view")
    func keepsItsPlace() {
        var card = part(1_300, 1_500)
        #expect(card.wasInView(top: 0, viewport: 500))
        card.was = 1_100...1_300
        #expect(card.wasInView(top: 900, viewport: 500))
        #expect(card.offset(top: 900, viewport: 500) == 1_012)
        #expect(!card.wasInView(top: 200, viewport: 500))
    }

    @Test("Typing at the end of a card taller than the screen keeps the line being typed in view")
    func followsTheLineBeingTyped() {
        var card = part(1_000, 1_700)
        #expect(card.offset(top: 1_000, viewport: 500) == nil)
        card.typesAtEnd = true
        #expect(card.offset(top: 1_000, viewport: 500) == 1_212)
        #expect(card.offset(top: 1_212, viewport: 500) == nil)
    }

    @Test("A tall brief shows its start once, and only while nothing came after it")
    func briefPullsOnce() {
        let brief = OCOpenedPart(open: true, byItself: true, minY: 2_000, maxY: 2_900)
        let before = Date(timeIntervalSince1970: 1_000), arrived = Date(timeIntervalSince1970: 2_000)
        #expect(brief.mayPull(content: 2_912, viewport: 500, arrived: arrived, shown: before))
        #expect(!brief.mayPull(content: 2_912, viewport: 500, arrived: arrived, shown: arrived))
        #expect(!brief.mayPull(content: 4_000, viewport: 500, arrived: arrived, shown: before))
        #expect(!brief.mayPull(content: 2_912, viewport: 1_000, arrived: arrived, shown: before))
    }

    private func card(_ id: String, created: Double) throws -> OCProactive.Suggestion {
        try #require(OCProactive.Suggestion([
            "id": .string(id), "channelID": "root", "title": "Look at this", "childSessionID": "ses_child",
            "promptMessageID": "msg_prompt", "status": "open", "createdAt": .number(Decimal(created * 1_000)),
        ], fallbackDirectory: "/app"))
    }

    @Test("A brief stays open until it is folded, and a later suggestion opens it again")
    func newBrief() throws {
        let evening = try card("evening", created: 2_000), later = try card("later", created: 2_500)
        #expect(OCDailyBrief.isNew([evening], folded: []))
        #expect(!OCDailyBrief.isNew([evening], folded: [evening.scopedKey]))
        #expect(OCDailyBrief.isNew([evening, later], folded: [evening.scopedKey]))
        #expect(!OCDailyBrief.isNew([], folded: []))
    }

    private func message(_ id: String, at created: Double) throws -> OCMessage {
        try OCMessage(raw: ["id": .string(id), "type": "user", "time": ["created": .number(Decimal(created * 1_000))]])
    }

    private func place(_ card: OCProactive.Suggestion, _ messages: [OCMessage], earlier: Bool = false) -> OCPlacedSuggestions.Place? {
        OCPlacedSuggestions.place(card.arrived, in: messages, hasEarlier: earlier)
    }

    @Test("A suggestion stays after the message it arrived after")
    func staysInPlace() throws {
        let suggestion = try card("note", created: 2_000)
        let before = try [message("one", at: 1_000), message("two", at: 1_900)]
        #expect(place(suggestion, before) == .after("two"))
        let after = try [message("three", at: 2_100), message("four", at: 9_000)]
        #expect(place(suggestion, before + after) == .after("two"))
    }

    @Test("A suggestion older than what is loaded waits for the earlier messages")
    func waitsForEarlier() throws {
        let suggestion = try card("note", created: 500), messages = try [message("one", at: 1_000)]
        #expect(place(suggestion, messages, earlier: true) == nil)
        #expect(place(suggestion, messages) == .top)
        #expect(place(suggestion, []) == .top)
    }

    @Test("A later change to a suggestion doesn’t move it")
    func ignoresUpdates() throws {
        let changed = try #require(OCProactive.Suggestion([
            "id": "note", "channelID": "root", "title": "Look at this", "childSessionID": "ses_child",
            "promptMessageID": "msg_prompt", "status": "open", "createdAt": 1_500_000, "updatedAt": 9_000_000,
        ], fallbackDirectory: "/app"))
        let messages = try [message("one", at: 1_000), message("two", at: 2_000)]
        #expect(place(changed, messages) == .after("one"))
    }
}

@Suite("Folding long step output")
struct OCStepOutputFoldTests {
    // The collapsed preview starts at the old top control's position.
    private let fold = OCStepOutputFold(start: 1_000, textStart: 1_052, end: 3_052, previewHeight: 200)

    @Test("A surviving output line stays on the same screen line after a top fold")
    func keepsPreviewLine() {
        let before: CGFloat = 950
        let after = fold.offset(top: before, viewport: 600, content: 5_000, from: .top)
        #expect(1_000 - after == 1_052 - before)
    }

    @Test("A visible footer or following line stays on the same screen line after a bottom fold")
    func keepsFollowingText() {
        let before: CGFloat = 2_700
        let after = fold.offset(top: before, viewport: 600, content: 5_000, from: .bottom)
        #expect(1_248 - after == 3_100 - before)
    }

    @Test("When no surviving text is in view the fold returns to the preview")
    func returnsToPreview() {
        let after = fold.offset(top: 2_400, viewport: 600, content: 5_000, from: .bottom)
        #expect(1_000 - after == 12)
    }

    @Test("A missing preview measurement still keeps the output within reach")
    func returnsToMeasuredStartWithoutPreviewHeight() {
        let pending = OCStepOutputFold(start: 1_000, textStart: 1_052, end: 3_052, previewHeight: nil)
        let after = pending.offset(top: 2_700, viewport: 600, content: 5_000, from: .bottom)
        #expect(1_000 - after == 12)
    }

    @Test("A fold near the top or bottom stays inside the new scroll bounds")
    func clampsAtEdges() {
        let first = OCStepOutputFold(start: 20, textStart: 72, end: 400, previewHeight: 100)
        #expect(first.offset(top: 0, viewport: 500, content: 1_200, from: .top) == 0)
        let last = OCStepOutputFold(start: 100, textStart: 152, end: 1_052, previewHeight: 30)
        #expect(last.offset(top: 550, viewport: 600, content: 1_152, from: .bottom) == 0)
        #expect(fold.offset(top: 2_460, viewport: 600, content: 3_056, from: .bottom) == 604)
    }

    @Test("The same viewport favors the surviving side nearest the activated control")
    func favorsActivatedSide() {
        let compact = OCStepOutputFold(start: 500, textStart: 552, end: 800, previewHeight: 150)
        let before: CGFloat = 450
        let top = compact.offset(top: before, viewport: 500, content: 1_200, from: .top)
        let bottom = compact.offset(top: before, viewport: 500, content: 1_200, from: .bottom)
        #expect(500 - top == 552 - before)
        #expect(675 - bottom == 825 - before)
    }
}

@Suite("Inline suggestion notes", .serialized)
struct OCPlacedSuggestionNoteTests {
    @Test("An inline suggestion can be reviewed after losing the connection")
    @MainActor
    func reviewsCachedInlineSuggestion() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoteProtocol.self]
        let transport = URLSession(configuration: config)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://note-fixture.invalid")), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "note-fixture-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        let channel = try OCSession(raw: ["id": "root", "title": "App", "location": ["directory": "/app"]])
        workspace.selected = channel
        workspace.isOnline = true
        let suggestions = workspace.suggestions
        NoteProtocol.mode.withLock { $0 = .stillOpen }
        await suggestions.read(channel, workspace)
        let card = try #require(suggestions.cards(in: channel).first)

        workspace.isOnline = false
        let proposal = try #require(suggestions.proposal(for: card, in: workspace))
        #expect(proposal.originID == channel.id)
        #expect(proposal.prompt == card.actionPrompt)
    }

    @Test("Clears a failed inline note when its suggestion is gone, unavailable, or reviewed")
    @MainActor
    func clearsStaleInlineNote() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NoteProtocol.self]
        let transport = URLSession(configuration: config)
        defer { transport.retire() }
        let api = try OCAPI(baseURL: #require(URL(string: "https://note-fixture.invalid")), token: "fixture", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "note-fixture-\(UUID().uuidString)")
        workspace.isOnline = true
        let channel = try OCSession(raw: ["id": "root", "title": "App", "location": ["directory": "/app"]])
        let suggestion = try #require(OCProactive.Suggestion([
            "id": "note", "projectDirectory": "/app", "channelID": "root", "title": "Look at this",
            "childSessionID": "ses_child", "promptMessageID": "msg_prompt", "status": "open",
            "createdAt": 1_500_000, "updatedAt": 1_500_000,
        ], fallbackDirectory: "/app"))
        let suggestions = OCPlacedSuggestions()

        NoteProtocol.mode.withLock { $0 = .stillOpen }
        await suggestions.act(suggestion, .hide, workspace)
        #expect(suggestions.note?.channelID == "root")
        #expect(suggestions.note?.arrived == suggestion.arrived)

        await suggestions.read(channel, workspace)
        #expect(suggestions.note != nil)

        NoteProtocol.mode.withLock { $0 = .empty }
        await suggestions.read(channel, workspace)
        #expect(suggestions.note == nil)

        await suggestions.act(suggestion, .hide, workspace)
        #expect(suggestions.note != nil)
        NoteProtocol.mode.withLock { $0 = .unavailable }
        await suggestions.read(channel, workspace)
        #expect(suggestions.note == nil)

        await suggestions.act(suggestion, .hide, workspace)
        #expect(suggestions.note != nil)
        suggestions.clearNote(for: suggestion)
        #expect(suggestions.note == nil)
    }
}

private final class NoteProtocol: URLProtocol {
    enum Mode: Sendable { case stillOpen, empty, unavailable }
    static let mode = Mutex(Mode.empty)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let client, let url = request.url else { return }
        let mode = Self.mode.withLock { $0 }
        let code: Int
        let body: String
        if url.path == "/api/plugin" {
            code = 200
            body = mode == .unavailable
                ? #"{"location":{"directory":"/app"},"data":[]}"#
                : #"{"location":{"directory":"/app"},"data":[{"id":"unbound.proactive","state":{"status":"active"}}]}"#
        } else if url.path == "/api/rpc/unbound.proactive/getOverview" {
            switch mode {
            case .unavailable:
                code = 400
                body = #"{"_tag":"RpcError","type":"rpc.unavailable"}"#
            case .empty:
                code = 200
                body = #"{"output":{"stateHash":"s","directory":"/app","channelID":"root","suggestions":[],"morningBrief":[]}}"#
            case .stillOpen:
                code = 200
                body = #"{"output":{"stateHash":"s","directory":"/app","channelID":"root","suggestions":[{"id":"note","projectDirectory":"/app","channelID":"root","title":"Look at this","childSessionID":"ses_child","promptMessageID":"msg_prompt","status":"open","createdAt":1500000,"updatedAt":1500000}],"morningBrief":[]}}"#
            }
        } else {
            code = 500
            body = #"{"message":"failed"}"#
        }
        guard let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else { return }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: Data(body.utf8))
        client.urlProtocolDidFinishLoading(self)
    }
}

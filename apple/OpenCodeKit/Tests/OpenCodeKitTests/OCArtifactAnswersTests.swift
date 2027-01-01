import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit
#if os(macOS)
import AppKit
import SwiftUI
#endif

@Suite @MainActor struct OCArtifactAnswersTests {
    private let first = OCArtifactAnswer(id: "color", question: "Which color?", answer: "Blue")
    private let second = OCArtifactAnswer(id: "position", question: "Which position?", answer: "Left")

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    @Test func answersSurviveCloseAndPageReload() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let firstPage = OCArtifactAnswers(file: file)
        #expect(try firstPage.handle(#"{"action":"load"}"#) as? String == "[]")
        #expect(try firstPage.handle(#"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}]}"#) as? Bool == true)
        let reopened = OCArtifactAnswers(file: file)
        let reload = try #require(try reopened.handle(#"{"action":"load"}"#) as? String)
        #expect(try JSONDecoder().decode([OCArtifactAnswer].self, from: Data(reload.utf8)) == [first])
        try reopened.save([first, second])
        #expect(OCArtifactAnswers(file: file).rows == [first, second])
    }

    @Test func anUncertainSendRetriesWithTheSameIDTextAndChatAcrossAReopen() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        var attempts: [OCArtifactAnswers.Submission] = []
        await draft.send(title: "Pick a style", publication: "art_sample", rows: [first],
                         chat: { "ses_reader" }, questions: { _ in ["frm_before"] }) {
            attempts.append($0)
            throw OCError("Connection lost after submission.")
        }
        #expect(draft.pending != nil)
        #expect(draft.problem != nil)
        try draft.save([first, second])

        let reopened = OCArtifactAnswers(file: file)
        await reopened.send(title: "Renamed", publication: "art_sample", rows: [first], chat: { "ses_other" }) { _ in
            Issue.record("Retried in a conversation that wasn't the original reader")
        }
        #expect(reopened.pending != nil && reopened.problem != nil)
        await reopened.send(title: "Renamed", publication: "art_sample", rows: [first],
                            chat: { "ses_reader" }, questions: { _ in throw OCError("Must reuse the original questions.") }) {
            attempts.append($0)
        }
        #expect(attempts.count == 2)
        #expect(attempts.first == attempts.last)
        #expect(attempts.first?.sessionID == "ses_reader")
        #expect(attempts.first?.questions == ["frm_before"])
        #expect(attempts.first?.text == "My answers to the artifact “Pick a style” (art_sample):\n\n1. Which color?\n   Blue")
        #expect(reopened.rows == [first, second])
        #expect(reopened.sent == [first])
        #expect(reopened.pending == nil)
        await reopened.send(title: "Renamed", publication: "art_sample", rows: [first], chat: { "ses_other" }) { _ in
            Issue.record("Sent the old answers a second time")
        }
    }

    @Test(arguments: ArtifactReceiptWire.Refusal.allCases)
    func answersKeepTheirReceiptUnlessTheExactChatWasDeleted(refusal: ArtifactReceiptWire.Refusal) async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        let wire = try ArtifactReceiptWire.fixture(refusal)
        defer { wire.close() }

        await draft.send(title: "Style", publication: "art_sample", rows: [first],
                         chat: { wire.sessionID }, wire.send)
        let pending = try #require(draft.pending)
        let reopened = OCArtifactAnswers(file: file)
        await reopened.send(title: "Style", publication: "art_sample", rows: [first],
                            chat: { wire.sessionID }, wire.send)

        let saved = OCArtifactAnswers(file: file)
        if refusal == .exactSession {
            #expect(saved.pending == nil)
            await saved.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_replacement" }) {
                #expect($0.sessionID == "ses_replacement" && $0.messageID != pending.messageID)
            }
        } else {
            #expect(saved.pending == pending)
            await saved.send(title: "Renamed", publication: "art_sample", rows: [first], chat: { "ses_replacement" }) { _ in
                Issue.record("Retargeted a pending receipt without proof its destination was deleted")
            }
            await saved.send(title: "Renamed", publication: "art_sample", rows: [first],
                             chat: { wire.sessionID }, wire.send)
            #expect(wire.attempts == [pending.messageID, pending.messageID, pending.messageID])
        }
        #expect(saved.isSent)
    }

    @Test func expectedCountIsOptionalAndKeptWithTheDraft() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        #expect(draft.expected == nil)
        #expect(try draft.handle(#"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}]}"#) as? Bool == true)
        let old = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(old["expected"] == nil)
        #expect(draft.expected == nil)
        #expect(try draft.handle(#"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}],"expected":6}"#) as? Bool == true)
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect((saved["expected"] as? Int) == 6)
        #expect(draft.expected == 6 && draft.answerCount == 1 && !draft.allAnswered)

        let reopened = OCArtifactAnswers(file: file)
        #expect(reopened.expected == 6)
        #expect(reopened.rows == [first])
        #expect(reopened.answerCount == 1 && !reopened.allAnswered)

        let legacyFile = folder.appending(path: "legacy.json")
        try Data(#"{"rows":[{"id":"color","question":"Which color?","answer":"Blue"}]}"#.utf8).write(to: legacyFile)
        let legacy = OCArtifactAnswers(file: legacyFile)
        #expect(legacy.expected == nil && legacy.rows == [first])

        for body in [
            #"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}],"expected":0}"#,
            #"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}],"expected":33}"#,
            #"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}],"expected":2.5}"#,
            #"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}],"expected":"6"}"#,
            #"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}],"expected":true}"#,
            #"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}],"expected":null}"#,
            #"{"action":"save","answers":[{"id":"color","question":"Which color?","answer":"Blue"}],"expected":6,"extra":1}"#,
        ] {
            #expect(throws: (any Error).self) { try reopened.handle(body) }
        }
        #expect(reopened.expected == 6 && reopened.rows == [first])
        #expect(OCArtifactAnswers(file: file).expected == 6)
    }


    @Test func retryingAFailedAnswerSendStillReachesTheSavedConversationWhenItIsArchived() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        var delivered: [OCArtifactAnswers.Submission] = []
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) {
            delivered.append($0)
            throw OCError("Connection lost after submission.")
        }
        #expect(draft.pending != nil)

        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: {
            throw OCError("The chat that made this is archived or deleted.")
        }) { delivered.append($0) }
        #expect(delivered.count == 2 && delivered[0] == delivered[1])
        #expect(draft.pending == nil && draft.isSent && draft.problem == nil)
    }

    @Test func aRejectedFirstAnswerPromptReturnsTheAnswersForANewSend() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        var attempts: [OCArtifactAnswers.Submission] = []
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) {
            attempts.append($0)
            throw OCError("Prompt refused.", status: 400, promptRejected: true, promptRequestFailed: true)
        }
        #expect(draft.pending == nil)
        #expect(draft.problem != nil && draft.rows == [first] && draft.sent == nil)

        await draft.send(title: "Renamed", publication: "art_sample", rows: [first],
                         chat: { "ses_reader" }, questions: { _ in [] }) { attempts.append($0) }
        #expect(attempts.count == 2 && attempts[1].messageID != attempts[0].messageID)
        #expect(draft.pending == nil && draft.sent == [first] && draft.problem == nil)
    }

    @Test func aPostAdmissionConflictOnTheFirstAttemptKeepsTheSameAnswerSubmission() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        var attempts: [OCArtifactAnswers.Submission] = []
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) {
            attempts.append($0)
            throw OCError("That native message ID already belongs to a different prompt.", status: 409)
        }
        let pending = try #require(draft.pending)
        #expect(attempts.count == 1 && attempts[0] == pending)
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) {
            attempts.append($0)
        }
        #expect(attempts.count == 2 && attempts[1] == pending)
        #expect(draft.pending == nil && draft.sent == [first] && draft.problem == nil)
    }

    @Test(arguments: [400, 401, 409])
    func aRefusalWhileRetryingAnUncertainAnswerSendKeepsItsIdentity(status: Int) async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        var attempts: [OCArtifactAnswers.Submission] = []
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) {
            attempts.append($0)
            throw OCError("Connection lost after submission.")
        }
        let pending = try #require(draft.pending)
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) {
            attempts.append($0)
            throw OCError("Prompt refused.", status: status, promptRejected: true)
        }
        #expect(draft.pending == pending)
        #expect(draft.problem != nil)
        #expect(attempts.count == 2 && attempts[0] == attempts[1])
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) {
            attempts.append($0)
        }
        #expect(attempts.count == 3 && attempts[2] == pending)
        #expect(draft.pending == nil && draft.sent == [first] && draft.problem == nil)
    }

    @Test func anOfflineAnswerSendThatNeverConnectedReturnsToEditableAnswers() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) { _ in
            throw URLError(.notConnectedToInternet)
        }
        #expect(draft.pending == nil)
        #expect(draft.rows == [first] && draft.sent == nil && draft.problem != nil)
        var resent: OCArtifactAnswers.Submission?
        await draft.send(title: "Renamed", publication: "art_sample", rows: [first], chat: { "ses_reader" },
                         questions: { _ in [] }) { resent = $0 }
        #expect(resent != nil && draft.pending == nil && draft.sent == [first] && draft.problem == nil)
    }

    @Test func discardingAPendingAnswerSendReturnsToTheEditableAnswers() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) { _ in
            throw OCError("Connection lost after submission.")
        }
        #expect(draft.pending != nil)
        draft.discardPending()
        #expect(draft.pending == nil && draft.rows == [first] && draft.problem == nil)
        #expect(OCArtifactAnswers(file: file).pending == nil && OCArtifactAnswers(file: file).rows == [first])
    }

    #if os(macOS)
    @Test func theAnswerDockNamesTheActionForEditingAnswers() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        await draft.send(title: "Style", publication: "art_sample", rows: [first], chat: { "ses_reader" }) { _ in
            throw OCError("Connection lost after submission.")
        }
        _ = NSApplication.shared
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        try #require(!bounds.isNull)
        let host = NSHostingView(rootView: OCArtifactAnswerDock(answers: draft, send: {}))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 260)
        let window = NSWindow(contentRect: CGRect(x: bounds.maxX + 1024, y: bounds.maxY + 1024, width: 420, height: 260),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        host.wantsLayer = true
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }

        var button: AnyObject?
        let deadline = ContinuousClock.now + .seconds(5)
        while button == nil && ContinuousClock.now < deadline {
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
            var seen = Set<ObjectIdentifier>()
            func find(_ node: Any, depth: Int) -> AnyObject? {
                guard depth < 40 else { return nil }
                let element = node as AnyObject
                guard seen.insert(ObjectIdentifier(element)).inserted else { return nil }
                if element.accessibilityIdentifier?() == "artifacts.answers.discard" { return element }
                for child in ((element.accessibilityChildren?() ?? nil) ?? []) {
                    if let found = find(child, depth: depth + 1) { return found }
                }
                return nil
            }
            button = find(window, depth: 0) ?? find(host, depth: 0)
            if button == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        let element = try #require(button)
        let label = element.accessibilityLabel?() ?? ""
        let title = element.accessibilityTitle?() ?? ""
        #expect(label == "Edit answers" || title == "Edit answers")
        #expect(!label.contains("Discard") && !title.contains("Discard"))
    }
    #endif
    @Test func aQuestionRevisionDoesNotRestoreTheOldAnswers() throws {
        let bundle: (String) -> OCPublishedSnapshot = { question in
            OCPublishedSnapshot(["info": ["entry": "index.html", "time": ["updated": 10]],
                                 "files": ["index.html": "static entry", "questions.js": .string(question)]])
        }
        let old = bundle("Which color?"), new = bundle("Which position?")
        let oldRevision = try #require(old.answerRevision(for: "index.html"))
        let newRevision = try #require(new.answerRevision(for: "index.html"))
        #expect(oldRevision == bundle("Which color?").answerRevision(for: "index.html"))
        #expect(oldRevision != newRevision)
        #expect(old.answerRevision(for: "questions.js") == nil)
        let partial = OCPublishedSnapshot(["info": ["entry": "index.html"],
                                           "files": ["index.html": "static entry"], "omitted": ["questions.js": 100_000]])
        #expect(partial.answerRevision(for: "index.html") == nil)
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let initial = OCArtifactAnswers(file: folder.appending(path: oldRevision))
        try initial.save([first])
        let revised = OCArtifactAnswers(file: folder.appending(path: newRevision))
        #expect(revised.rows.isEmpty)
        #expect(revised.pending == nil)
    }

    @Test func pastedTabsLineBreaksAndWrappedQuestionsAreNormalized() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        let pasted = OCArtifactAnswer(id: "notes", question: "Which\ncolor?\tPlease pick one",
                                      answer: "Blue\tgreen\r\nDark\rLight")
        try draft.save([pasted])
        let saved = try #require(OCArtifactAnswers(file: file).rows.first)
        #expect(saved.question == "Which color? Please pick one")
        #expect(saved.answer == "Blue green\nDark\nLight")

        #expect(try draft.handle(#"{"action":"save","answers":[{"id":"color","question":"Which\ncolor?","answer":"A\tB\r\nC"}]}"#) as? Bool == true)
        #expect(draft.rows.first?.question == "Which color?" && draft.rows.first?.answer == "A B\nC")
    }

    @Test func malformedOversizedAndSendMessagesCannotChangeAnswers() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")
        let draft = OCArtifactAnswers(file: file)
        try draft.save([first])
        for body in [
            #"{"action":"send"}"#,
            #"{"action":"load","sessionID":"ses_other"}"#,
            #"{"action":"save","answers":[{"id":"a","question":false,"answer":"x"}]}"#,
            #"{"action":"save","answers":[{"id":"a","question":"One","answer":"x"},{"id":"a","question":"Two","answer":"y"}]}"#,
            #"{"action":"save","answers":[{"id":"a","question":"One","answer":"x","sessionID":"ses_other"}]}"#,
            #"{"action":"save","answers":[{"id":"a","question":"One","answer":"\u202Ehide"}]}"#,
            String(repeating: " ", count: 16_385),
        ] {
            #expect(throws: (any Error).self) { try draft.handle(body) }
        }
        #expect(draft.rows == [first])
        #expect(OCArtifactAnswers(file: file).rows == [first])
    }
}

/// A stock prompt can arrive even when its caller loses the response.
final class ArtifactReceiptWire: URLProtocol {
    enum Refusal: String, CaseIterable {
        case untyped, folder, otherSession, missingSessionID, exactSession
    }

    struct Fixture {
        let sessionID: String
        let transport: URLSession
        let client: OCSessionClient
        var attempts: [String] { ArtifactReceiptWire.states.withLock { $0[sessionID]?.attempts ?? [] } }

        func close() {
            transport.invalidateAndCancel()
            ArtifactReceiptWire.states.withLock { _ = $0.removeValue(forKey: sessionID) }
        }

        @MainActor func send(_ pending: OCArtifactAnswers.Submission) async throws {
            try await client.send(pending.sessionID, messageID: pending.messageID, text: pending.text)
        }

        @MainActor func send(_ pending: OCArtifactComments.Submission) async throws {
            try await client.send(pending.sessionID, messageID: pending.messageID, text: pending.comments.prompt)
        }
    }

    private struct State {
        let refusal: Refusal
        var attempts: [String] = []
        var receipt: OCValue?
    }

    private static let states = Mutex<[String: State]>([:])

    static func fixture(_ refusal: Refusal) throws -> Fixture {
        let sessionID = "ses_" + UUID().uuidString
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [self]
        let transport = URLSession(configuration: config)
        let api = try OCAPI(baseURL: #require(URL(string: "https://artifact-receipt.fixture.invalid")), token: "fixture-only",
                            transport: transport)
        states.withLock { $0[sessionID] = State(refusal: refusal) }
        return .init(sessionID: sessionID, transport: transport, client: OCSessionClient(api: api))
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "artifact-receipt.fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "POST",
              url.lastPathComponent == "prompt", let body = body(),
              let prompt = try? JSONDecoder().decode(OCValue.self, from: body),
              let id = prompt["id"].string else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let sessionID = url.deletingLastPathComponent().lastPathComponent
        let (status, reply): (Int, OCValue) = Self.states.withLock {
            guard var state = $0[sessionID] else { return (500, .null) }
            defer { $0[sessionID] = state }
            state.attempts.append(id)
            if state.attempts.count == 1 {
                state.receipt = ["data": ["id": .string(id), "sessionID": .string(sessionID),
                                          "type": "user", "payload": ["text": prompt["text"]]]]
                return (503, .null)
            }
            if state.attempts.count == 2 {
                let refusal: OCValue = switch state.refusal {
                case .untyped: .null
                case .folder: ["_tag": "LocationNotFoundError"]
                case .otherSession: ["_tag": "SessionNotFoundError", "sessionID": "ses_other"]
                case .missingSessionID: ["_tag": "SessionNotFoundError"]
                case .exactSession: ["_tag": "SessionNotFoundError", "sessionID": .string(sessionID)]
                }
                return (404, refusal)
            }
            guard let receipt = state.receipt else { return (500, .null) }
            return (200, receipt)
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil),
              let data = try? JSONEncoder().encode(reply) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func body() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

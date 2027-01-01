#if os(macOS)
import Foundation
import Synchronization
import Testing
import WebKit
@testable import OpenCodeKit

@MainActor struct OCArtifactAnswersMacTests {
    @Test(.timeLimit(.minutes(1))) func aReopenedPreviewRestoresAnswersAndSendsOnePromptToTheReaderChat() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "answers.json")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtifactAnswerWire.self]
        let transport = URLSession(configuration: configuration)
        defer {
            transport.invalidateAndCancel()
            ArtifactAnswerWire.requests.withLock { $0.removeAll() }
        }
        let server = try #require(URL(string: "https://artifact-answers.fixture.invalid"))
        let api = try OCAPI(baseURL: server, token: "fixture-token", transport: transport)
        let workspace = OCWorkspace(api: api, profile: "artifact-answers-\(UUID().uuidString)")
        defer { workspace.deactivate() }
        let author = try OCSession(raw: ["id": "ses_author"])
        workspace.sessions = [
            author,
            try OCSession(raw: ["id": "ses_reader"]),
            try OCSession(raw: ["id": "ses_reader_task", "parentID": "ses_reader"]),
        ]
        workspace.selected = author
        let publication = "art_workshop"
        let item = try #require(OCArtifactItem(published: [
            "id": .string(publication), "title": "Workshop plan", "entry": "index.html", "sessionID": "ses_author",
        ], workspace: nil)).shown(in: "ses_reader_task")
        let actions = OCArtifactActions(workspace: workspace, item: item, arrive: {})

        do {
            let draft = OCArtifactAnswers(file: file)
            let (view, coordinator) = try await openPreview(draft)
            defer { coordinator.end(view) }
            let saved = try await view.callAsyncJavaScript(#"""
            await restoreAnswers();
            document.getElementById('pace').value = 'Slow & steady';
            document.getElementById('notes').value = 'Start with a démo.\nLeave time for questions.';
            return await saveAnswers();
            """#, arguments: [:], in: nil, contentWorld: .page)
            try #require(saved as? Bool == true, "WebKit must acknowledge the draft write before the preview closes.")
        }

        // The first view was ended and released; the new store has to read the file again.
        let reopened = OCArtifactAnswers(file: file)
        let (view, coordinator) = try await openPreview(reopened)
        defer { coordinator.end(view) }
        let restored = try await view.callAsyncJavaScript("""
        await restoreAnswers();
        return JSON.stringify(fields().map(field => field.value));
        """, arguments: [:], in: nil, contentWorld: .page)
        let answerJSON = try #require(restored as? String)
        let values = try JSONDecoder().decode([String].self, from: Data(answerJSON.utf8))
        try #require(values == ["Slow & steady", "Start with a démo.\nLeave time for questions."])
        try #require(ArtifactAnswerWire.requests.withLock { $0.isEmpty }, "Drafting must not send a native request.")

        let expected = """
        My answers to the artifact “Workshop plan” (art_workshop):

        1. How fast?
           Slow & steady
        2. What should we cover?
           Start with a démo.
           Leave time for questions.
        """
        #expect(reopened.preview(title: item.title, publication: publication) == expected)
        await reopened.send(title: item.title, publication: publication, rows: reopened.toSend,
                            chat: actions.answerChat, questions: actions.questions, actions.sendAnswers)

        let requests = ArtifactAnswerWire.requests.withLock { $0 }
        #expect(requests.map(\.route) == ["GET /api/session/ses_reader/form", "POST /api/session/ses_reader/prompt"])
        let prompt = try #require(requests.last?.body)
        #expect(prompt["text"].string == expected)
        #expect(reopened.problem == nil)
        #expect(OCArtifactAnswers(file: file).isSent)
    }

    private func openPreview(_ draft: OCArtifactAnswers) async throws -> (OCPageView, OCArtifactPage.Coordinator) {
        var ready = false, failed = false
        let page = OCArtifactPage(path: "index.html", html: Data(Self.html.utf8),
                                  read: { _ in throw URLError(.fileDoesNotExist) },
                                  onReady: { _ in ready = true }, onFailure: { failed = true }, answers: draft)
        let coordinator = page.makeCoordinator()
        let view = page.makeWebView(coordinator)
        do {
            let deadline = ContinuousClock.now + .seconds(10)
            while !ready, !failed, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            try #require(ready && !failed, "The local artifact preview did not finish loading.")
            return (view, coordinator)
        } catch {
            coordinator.end(view)
            throw error
        }
    }

    private static let html = """
    <h1>Workshop plan</h1>
    <label for="pace">How fast?</label><input id="pace">
    <label for="notes">What should we cover?</label><textarea id="notes"></textarea>
    <script>
    const fields = () => Array.from(document.querySelectorAll('input, textarea'));
    const bridge = window.webkit.messageHandlers.unboundAnswers;
    async function restoreAnswers() {
      const rows = JSON.parse(await bridge.postMessage(JSON.stringify({action: 'load'})));
      for (const {id, answer} of rows) document.getElementById(id).value = answer;
    }
    async function saveAnswers() {
      const answers = fields().filter(field => field.value).map(field => ({
        id: field.id, question: field.labels[0].textContent, answer: field.value
      }));
      return bridge.postMessage(JSON.stringify({action: 'save', answers}));
    }
    </script>
    """
}

private final class ArtifactAnswerWire: URLProtocol {
    struct Request: Sendable {
        let route: String
        let body: OCValue?
    }

    static let requests = Mutex<[Request]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let route = "\(method) \(url.path)"
        let body = method == "POST" ? readBody() : nil
        Self.requests.withLock { $0.append(Request(route: route, body: body)) }

        let reply: OCValue
        switch route {
        case "GET /api/session/ses_reader/form":
            reply = ["data": []]
        case "POST /api/session/ses_reader/prompt":
            reply = ["data": ["id": body?["id"] ?? .null, "sessionID": "ses_reader", "type": "user",
                              "payload": ["text": body?["text"] ?? .null]]]
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONEncoder().encode(reply) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func readBody() -> OCValue? {
        if let bytes = request.httpBody { return try? JSONDecoder().decode(OCValue.self, from: bytes) }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data(), buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return try? JSONDecoder().decode(OCValue.self, from: bytes)
    }
}
#endif

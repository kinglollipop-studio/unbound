import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

/// Catches what the app would send outside the demo's own session.
private final class Tripwire: URLProtocol {
    static let hits = Mutex<[String]>([])
    override static func canInit(with request: URLRequest) -> Bool {
        hits.withLock { $0.append(request.url?.absoluteString ?? "") }
        return false
    }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

/// The demos share one place for what they save, so they run one at a time.
@Suite(.serialized) @MainActor
struct OCDemoTests {
    @MainActor private struct Run {
        let demo: OCDemo
        let workspace: OCWorkspace
        let thread: OCThread
        var server: OCDemoServer { demo.server }
        var story: OCDemoStory { demo.server.story }
        let root = OCDemoStory.rootID
    }

    private func wait(_ what: Comment, seconds: Double = 20, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            try #require(ContinuousClock.now < end, what)
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func open(pace: Double = 0.02, leave: @escaping (OCDemo.Way) -> Void = { _ in }) async throws -> Run {
        let demo = try #require(OCDemo(pace: pace, leave: leave))
        let workspace = try #require(demo.app.workspace)
        workspace.startEventReader()
        try await wait("The sample chat appears") { workspace.sessions.contains { $0.id == OCDemoStory.rootID } }
        await workspace.open(OCDemoStory.rootID)
        let thread = try #require(workspace.thread)
        await thread.appear()
        try await wait("The chat is connected") { thread.connected }
        return Run(demo: demo, workspace: workspace, thread: thread)
    }

    private func toQuestion(_ run: Run) async throws -> OCValue {
        #expect(run.thread.submitTutorialMessage(OCDemoContent.example) != nil)
        try await wait("The question is asked") { !run.thread.forms.isEmpty }
        return try #require(run.thread.forms.first)
    }

    private func toPermission(_ run: Run, _ link: OCDemoContent.Link = .browse) async throws -> OCValue {
        let form = try await toQuestion(run)
        try await run.workspace.client.answerForm(run.root, formID: form["id"].string ?? "", values: ["q0": .string(link.label)])
        try await wait("The approval is asked") { !run.thread.permissions.isEmpty }
        return try #require(run.thread.permissions.first)
    }

    private func decide(_ run: Run, _ request: OCValue, _ decision: OCPermissionDecision) async throws {
        try await run.workspace.client.answerPermission(run.root, requestID: request["id"].string ?? "", decision: decision)
    }

    private func toReport(_ run: Run) async throws {
        try await wait("The work is reported") { run.story.stage == .done && run.story.active.isEmpty }
        try await wait("The chat shows the report") { run.thread.replyFollowUps() != nil }
    }

    private func words(_ run: Run) -> String {
        run.thread.transcriptRows.flatMap(\.parts).compactMap(\.text).joined(separator: "\n")
    }

    // MARK: The whole story

    @Test func theWholeStoryRunsThroughTheAppWithoutANetwork() async throws {
        Tripwire.hits.withLock { $0 = [] }
        URLProtocol.registerClass(Tripwire.self)
        defer { URLProtocol.unregisterClass(Tripwire.self) }
        let run = try await open()
        defer { run.demo.end() }
        #expect(run.workspace.api.isDemo)
        let permission = try await toPermission(run)
        #expect(permission["resources"].array.first?.string == OCDemoContent.command)
        try await decide(run, permission, .once)
        try await wait("Three tasks work at the same time") {
            run.story.children.count == 3 && run.story.active.isSuperset(of: OCDemoStory.Work.allCases.map(\.sessionID))
        }
        try await toReport(run)
        try await wait("The chat knows its three tasks") { run.thread.transcriptChildren.count == 3 }
        #expect(words(run).contains("Browse the shop") && words(run).contains("All three checkout tests passed."))
        #expect(run.thread.replyFollowUps()?.actions.map(\.label) == ["View code", "Run tests again", "Start over"])
        let changes = try await run.workspace.client.api.get("/api/session/\(run.root)/diff")
        #expect(changes["data"].array.first?["patch"].string?.contains("/shop") == true)
        let added = changes["data"].array.first?["patch"].string?.split(separator: "\n").filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") } ?? []
        #expect(changes["data"].array.first?["additions"].int == added.count && added.allSatisfy { $0.count <= 38 },
                "The change is counted right and fits a phone")

        // The approval was for one time, so running the tests again asks again.
        #expect(run.thread.submitTutorialMessage("Run tests again") != nil)
        try await wait("The approval is asked again") { run.thread.permissions.first.map { $0["id"] != permission["id"] } == true }
        let again = try #require(run.thread.permissions.first)
        try await decide(run, again, .always)
        try await wait("The tests ran again") { run.story.testRuns == 2 && run.story.active.isEmpty }
        #expect(run.server.unanswered == [])
        #expect(Tripwire.hits.withLock { $0 } == [])
    }

    @Test func nothingTheDemoAsksForCanLeaveTheDevice() async throws {
        let server = OCDemoServer()
        defer { server.close() }
        #expect(server.baseURL.host?.hasSuffix(".invalid") == true)
        #expect(server.transport.configuration.protocolClasses?.first.map { $0 == OCDemoProtocol.self } == true)
        for address in ["https://example.com/", "http://127.0.0.1:1/", "https://api.example.com/api/info"] {
            let url = try #require(URL(string: address))
            #expect(OCDemoProtocol.canInit(with: URLRequest(url: url)))
            await #expect(throws: URLError.self) { _ = try await server.transport.data(from: url) }
        }
        // A server that has closed answers nothing either.
        server.close()
        #expect(server.reply(to: "GET", "/api/info", query: [:], body: .null).status == 200)
        await #expect(throws: (any Error).self) { _ = try await URLSession(configuration: OCDemoProtocol.configuration).data(from: server.baseURL) }
    }

    // MARK: Every choice

    @Test func theSecondLinkReachesTheCodeAndTheShop() async throws {
        let run = try await open()
        defer { run.demo.end() }
        let permission = try await toPermission(run, .saved)
        try await decide(run, permission, .once)
        try await toReport(run)
        #expect(run.story.diff.first?["patch"].string?.contains("/saved") == true)
        let page = run.server.reply(to: "GET", "/api/experimental/artifacts/\(OCDemoContent.artifactID)/view/", query: [:], body: .null)
        let html = String(decoding: page.body, as: UTF8.self)
        #expect(page.status == 200 && html.contains("View saved items"))
        // The page carries everything it shows.
        #expect(html.range(of: #"(src|href)="https?:"#, options: .regularExpression) == nil && !html.contains("url(http"))
    }

    @Test func sayingNoReviewsTheCasesInsteadAndCanBeTriedAgain() async throws {
        let run = try await open()
        defer { run.demo.end() }
        try await decide(run, try await toPermission(run), .reject)
        try await toReport(run)
        #expect(!run.story.tested && run.story.testRuns == 0)
        try await wait("The task reviews the cases") { run.thread.transcriptChildren.contains { $0.title == "Review test cases" } }
        #expect(run.thread.replyFollowUps()?.actions.map(\.label).contains("Run tests") == true)
        #expect(run.thread.submitTutorialMessage("Run tests") != nil)
        try await wait("The approval is asked") { !run.thread.permissions.isEmpty }
        try await decide(run, try #require(run.thread.permissions.first), .once)
        try await wait("The tests ran") { run.story.tested && run.story.testRuns == 1 && run.story.active.isEmpty }
    }

    @Test func alwaysAllowIsRememberedAndCanBeTakenBack() async throws {
        let run = try await open()
        defer { run.demo.end() }
        try await decide(run, try await toPermission(run), .always)
        try await toReport(run)
        #expect(run.story.saved.count == 1)
        #expect(run.thread.submitTutorialMessage("Run tests again") != nil)
        try await wait("The tests ran again without asking") { run.story.testRuns == 2 && run.story.active.isEmpty }
        #expect(run.story.permission == nil)
        let saved = run.story.saved.first?["id"].string ?? ""
        try await run.workspace.client.api.send("DELETE", "/api/permission/saved/\(saved)")
        #expect(run.story.saved.isEmpty)
        #expect(run.thread.submitTutorialMessage("Run tests again") != nil)
        try await wait("It asks again") { run.story.permission != nil }
    }

    @Test func aTypedMessageGetsAnHonestAnswerAndTheWayOn() async throws {
        let run = try await open()
        defer { run.demo.end() }
        #expect(run.thread.submitTutorialMessage("Book me a flight") != nil)
        try await wait("The demo explains itself") { run.thread.replyFollowUps() != nil }
        #expect(words(run).contains("This demo uses prepared replies."))
        #expect(run.thread.replyFollowUps()?.actions.map(\.label) == [OCDemoStory.sendExample])
        // Words written over an open question ask it again.
        let first = try await toQuestion(run)
        #expect(run.thread.submitTutorialMessage("Why do you ask?") != nil)
        try await wait("The question comes back") { run.story.form.map { $0["id"] != first["id"] } == true }
    }

    @Test func aCommentOnTheShopArrivesInTheChat() async throws {
        let run = try await open()
        defer { run.demo.end() }
        try await decide(run, try await toPermission(run), .once)
        try await toReport(run)
        let before = run.story.rows.count
        try await run.workspace.client.api.send("POST", "/api/session/\(run.root)/prompt", body: [
            "id": "msg_comment", "text": "Make the heading larger", "metadata": .object([OCSentComments.key: ["title": "Driftwood"]])
        ])
        try await wait("The comment is answered") { run.story.rows.count > before + 2 && run.story.active.isEmpty }
        #expect(words(run).contains("Your comment is on the shop preview.") || run.story.rows.description.contains("Your comment is on the shop preview."))
    }

    @Test func wordsInATaskGetAnHonestAnswerThere() async throws {
        let run = try await open()
        defer { run.demo.end() }
        try await decide(run, try await toPermission(run), .once)
        try await toReport(run)
        let task = OCDemoStory.Work.dark.sessionID
        for _ in 0..<2 {
            try await run.workspace.client.api.send("POST", "/api/session/\(task)/prompt", body: ["id": "msg_note", "text": "Thanks"])
        }
        let history = try #require(run.story.history(task))
        #expect(history.filter { $0["id"] == "msg_note" }.count == 1)
        #expect(history.contains { $0["id"] == "msg_note_reply" && $0["content"].array.first?["text"].string?.hasPrefix(OCDemoContent.honest) == true })
        #expect(run.story.active.isEmpty)
    }

    @Test func aNewTaskSaysWhatItNeedsAndKeepsItsWords() async throws {
        let server = OCDemoServer()
        defer { server.close() }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let state = OCTaskDraftState.open(.init(profile: server.baseURL.absoluteString, parentID: OCDemoStory.rootID), draftDirectory: folder)
        state.text = "Add a gift card"
        let sent = await state.submit { _ in Issue.record("The demo started a task") }
        #expect(!sent && state.issue == OCDemoServer.needsServer && state.text == "Add a gift card" && state.canWriteDraft)
    }

    // MARK: What stays apart

    @Test func leavingRemovesEverythingAndTouchesNothingOfThePersons() async throws {
        let mine = UserDefaults.standard
        let before = Set(mine.dictionaryRepresentation().keys)
        let appearance = mine.object(forKey: "unbound.appearance") as? Int
        let run = try await open()
        OCDemoStorage.defaults.set(2, forKey: "unbound.appearance")
        run.thread.composer.text = "A draft of the demo"
        run.workspace.saveDrafts()
        try await decide(run, try await toPermission(run), .once)
        try await toReport(run)
        #expect(mine.object(forKey: "unbound.appearance") as? Int == appearance)
        let host = run.server.baseURL.host ?? ""
        run.demo.end()
        #expect(!FileManager.default.fileExists(atPath: OCDemoStorage.folder.path))
        #expect(UserDefaults.standard.persistentDomain(forName: OCDemoStorage.suite)?.isEmpty ?? true)
        #expect(run.demo.app.workspace == nil)
        let added = Set(mine.dictionaryRepresentation().keys).subtracting(before)
        #expect(added.filter { $0.contains(host) || $0.contains(OCDemoStory.rootID) || $0.localizedCaseInsensitiveContains("demo") }.isEmpty)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let files = (FileManager.default.enumerator(at: support.appending(path: OCBuildProfile.current.storageDirectory), includingPropertiesForKeys: nil)?
            .allObjects as? [URL] ?? []).map(\.path)
        #expect(files.filter { $0.contains(host) || $0.contains(OCDemoStory.rootID) }.isEmpty)
        // Ending twice does nothing.
        run.demo.end()
    }

    @Test func aDemoOverAConnectedServerLeavesThatServerAlone() async throws {
        let demoAsServer = OCDemoServer(pace: 0.02)
        defer { demoAsServer.close() }
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: demoAsServer.transport, defaults: nil)
        selection.selectServer = { _ in }; selection.writeToken = { _, _ in }; selection.removeToken = { _ in }
        selection.learn.finish()
        let app = OpenCodeApplication(server: selection, voiceShortcutLaunch: OCVoiceShortcutLaunch())
        let api = try OCAPI(baseURL: demoAsServer.baseURL, token: "one", transport: demoAsServer.transport)
        selection.resume(api, snapshot: nil)
        app.synchronizeWorkspace(api: api, profile: selection.selectedKey, restoredScope: nil)
        defer { app.stop() }
        let workspace = try #require(app.workspace)
        #expect(app.demo == nil && app.front === app)

        app.openDemo()
        let demo = try #require(app.demo)
        #expect(app.front === demo.app && app.workspace === workspace)
        app.openDemo()
        #expect(app.demo === demo)
        demo.go(.again)
        let second = try #require(app.demo)
        #expect(second !== demo && demo.app.workspace == nil && second.app.workspace != nil)
        second.go(.exit)
        #expect(app.demo == nil && app.front === app && app.workspace === workspace && app.sheet == nil)
        app.openDemo()
        try #require(app.demo).go(.connect)
        #expect(app.demo == nil && app.sheet == .settings)
    }

    @Test func theMessageForAMissingServerIsTheSameEverywhere() async throws {
        let server = OCDemoServer()
        defer { server.close() }
        let api = try OCAPI(baseURL: server.baseURL, token: "demo", transport: server.transport)
        #expect(api.isDemo)
        do {
            _ = try await api.send("POST", "/api/project", body: [:])
            Issue.record("The demo took a request that needs a server")
        } catch { #expect(error.localizedDescription == OCDemoServer.needsServer) }
        // Each page either works or says what it needs.
        let needy: [OCSettingsPage] = [.models, .voice, .dictation, .usage, .proactive, .instructions, .connections, .notifications, .server, .advanced]
        for page in needy { #expect(page.demoNeeds != nil, "\(page.id)") }
        for page in [OCSettingsPage.general, .appearance, .permissions, .help] { #expect(page.demoNeeds == nil) }
    }

    // MARK: The story by itself

    @Test func stoppingAndStaleBeatsKeepTheStoryGoing() {
        var story = OCDemoStory()
        _ = story.send(id: "one", text: OCDemoContent.example, metadata: [:])
        #expect(story.stop().interrupted)
        #expect(story.form != nil)
        let id = story.form?["id"].string ?? ""
        #expect(story.answer(form: id, ["q0": "View saved items"]) != nil)
        // A second tap on the same card changes nothing.
        #expect(story.answer(form: id, ["q0": "Browse the shop"]) == nil)
        #expect(story.link == .saved)
        let rows = story.rows.count
        _ = story.send(id: "one", text: OCDemoContent.example, metadata: [:])
        #expect(story.rows.count == rows)
        #expect(story.advance(.finish(.dark, run: 9)).events.isEmpty)
    }

    @Test func aTypedLinkStaysPlainTextInThePage() {
        let link = OCDemoContent.Link(answer: "<script>\"go\"</script> `x`")
        #expect(link?.plain.contains("<") == false && link?.plain.contains("\"") == false && link?.plain.contains("`") == false)
        #expect(OCDemoStory.pieces("One two three.\nFour").joined() == "One two three.\nFour")
    }
}
import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

/// A message goes to the conversation on screen, wherever its owner has been meanwhile.
@Suite(.serialized) @MainActor
struct OCMessageTargetTests {
    enum WayBack: CaseIterable { case closingTheWorker, tappingAnAlert }

    @Test(arguments: WayBack.allCases) func theMainChatKeepsItsDraftAndItsMessages(after wayBack: WayBack) async throws {
        OCPromptRecorder.sent.withLock { $0 = [] }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OCPromptRecorder.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: configuration))
        let profile = "target-" + UUID().uuidString
        let workspace = OCWorkspace(api: api, profile: profile)
        defer {
            workspace.deactivate()
            OCLaunchSnapshot.remove(profile: profile)
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
        }
        let main = try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture/alpha"]])
        let worker = try OCSession(raw: ["id": "ses_worker", "parentID": "ses_main", "title": "Worker",
                                         "location": ["directory": "/fixture/alpha"]])
        workspace.sessions = [main]
        workspace.taskDirectory = OCTaskDirectory(sessions: [main, worker], active: [])
        workspace.isOnline = true
        workspace.select(main)
        let mainChat = try #require(workspace.thread)
        mainChat.composer.text = "For the main chat"

        workspace.openTask(OCTaskRecord(session: worker, channel: main, status: .idle, decision: nil), fromBoard: false)
        let workerChat = try #require(workspace.thread)
        #expect(workerChat.id == worker.id && workerChat.composer.text.isEmpty)
        workerChat.composer.text = "For the worker"
        await workerChat.submit()

        switch wayBack {
        case .closingTheWorker: workspace.closeTask()
        case .tappingAnAlert: await workspace.open(main.id)
        }

        #expect(workspace.taskVisit == nil)
        #expect(workspace.thread === mainChat)
        #expect(mainChat.composer.text == "For the main chat")
        await workspace.thread?.submit()
        #expect(OCPromptRecorder.sent.withLock { $0 } == ["/api/session/ses_worker/prompt", "/api/session/ses_main/prompt"])
    }
}

/// Notes where each message is sent. Everything else is out of reach.
private final class OCPromptRecorder: URLProtocol {
    static let sent = Mutex<[String]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let path = request.url?.path, request.httpMethod == "POST", path.hasSuffix("/prompt") {
            Self.sent.withLock { $0.append(path) }
        }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

/// A worker's chat looks much like its project's own, so it says whose task it is and who a message goes to.
@Suite(.serialized) @MainActor
struct OCWorkerChatLabelTests {
    @Test(arguments: [false, true]) func aWorkersChatSaysWhoseItIsAndWhoItWritesTo(roomBeside: Bool) throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let profile = "label-" + UUID().uuidString
        let workspace = OCWorkspace(api: api, profile: profile)
        defer {
            workspace.deactivate()
            OCLaunchSnapshot.remove(profile: profile)
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + profile)
        }
        let main = try OCSession(raw: ["id": "ses_main", "title": "Unbound", "location": ["directory": "/fixture/alpha"]])
        let worker = try OCSession(raw: ["id": "ses_worker", "parentID": "ses_main", "title": "Set up the number",
                                         "location": ["directory": "/fixture/alpha"]])
        workspace.sessions = [main]
        workspace.taskDirectory = OCTaskDirectory(sessions: [main, worker], active: [])
        let app = OpenCodeApplication()
        app.workspace = workspace
        let room = OCWindowRoom(hasSideRoom: roomBeside)

        // Both opened on their own, as a tapped alert or link does it.
        for (session, line, prompt) in [(worker, "Task in Unbound, Not running", roomBeside ? "Message this task" : "Add a reply"),
                                        (main, nil, "Message")] {
            workspace.select(session)
            let thread = try #require(workspace.thread)
            let header = OCChatHeader(app: app, thread: thread, showMenu: false, toggleSidebar: {})
            #expect(header.task.map(header.taskValue) == line)
            let chat = OCChat(app: app, workspace: workspace, thread: thread, showMenu: false, toggleSidebar: {},
                              editorFocused: .constant(false))
            #expect(chat.composerPrompt(in: room) == prompt)
        }
    }
}

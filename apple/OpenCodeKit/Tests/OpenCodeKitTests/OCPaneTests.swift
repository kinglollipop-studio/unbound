import Foundation
import Testing
@testable import OpenCodeKit

/// Terminal and Connections open beside the chat, or in its place where there is no room.
@Suite @MainActor
struct OCPaneTests {
    private let app = OpenCodeApplication()
    private let note = OCOpened.artifact(.init(location: OCArtifactWorkspace(directory: "/fixture/alpha", title: "Alpha"),
                                               file: .init(path: "note.md", isDirectory: false)))

    init() throws {
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")), token: "fixture-only",
                            transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: "fixture-" + UUID().uuidString)
        let session = try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture/alpha"]])
        workspace.thread = OCThread(client: workspace.client, session: session, profile: workspace.profile)
        app.workspace = workspace
        app.tab = .chat
    }

    @Test(arguments: [true, false]) func theSameControlOpensAndCloses(_ paneFits: Bool) {
        let room = OCWindowRoom(hasPaneRoom: paneFits, split: paneFits)
        app.present(.connections, room: room)
        #expect(app.windowPresentation(in: room)?.pane == .connections && app.sheet == nil)
        app.present(.terminal, room: room)
        #expect(app.windowPresentation(in: room)?.pane == .terminal)
        app.present(.terminal, room: room)
        #expect(app.windowPresentation(in: room)?.pane == nil && app.tab == .chat)
    }

    @Test func tasksReturnOnceThePaneBesideTheChatCloses() {
        let wide = OCWindowRoom(hasPaneRoom: true, split: true)
        app.openTasks(room: wide)
        app.present(.terminal, room: wide)
        #expect(app.tab == .chat)
        app.present(.connections, room: wide)
        app.hidePane(in: wide)
        #expect(app.tab == .tasks && app.windowPresentation(in: wide)?.pane == nil)
    }

    @Test func theChatStaysOnceTheWindowHasNoRoomForTheTasks() {
        let wide = OCWindowRoom(hasPaneRoom: true, split: true)
        app.openTasks(room: wide)
        app.present(.terminal, room: wide)
        app.hidePane(in: .init())
        #expect(app.tab == .chat && app.windowPresentation(in: wide)?.pane == nil)
    }

    @Test func allTasksLeavesTheTaskThatWasOpen() {
        app.showTask("ses_child")
        #expect(app.taskPage == "ses_child")
        app.openTasks()
        #expect(app.taskPage == nil)
    }

    @Test(arguments: [true, false]) func tasksReturnsFromTheTaskPageWithoutResettingTheList(_ header: Bool) {
        app.showTask("ses_child")
        let requests = app.taskRequests

        pressTasks(header: header)

        #expect(app.tab == .tasks && app.taskPage == nil)
        #expect(app.taskRequests == requests)
    }

    @Test(arguments: [true, false], [true, false])
    func tasksReturnsFromTheTaskChatAndKeepsItsDraft(_ header: Bool, _ fromBoard: Bool) throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        let origin = try #require(workspace.thread)
        defer { cleanUpSelection(in: workspace) }
        if fromBoard {
            app.showTask(child.id)
            workspace.openTask(.init(session: child, channel: main, status: .working, decision: nil), fromBoard: true)
        } else {
            workspace.openLinkedTask(child)
        }
        let chat = try #require(workspace.openThread(child.id))
        chat.composer.text = "An unsent follow-up"
        let filters = OCTaskBoardFilters(all: false, search: true, query: "Follow up", requests: app.taskRequests)
        origin.taskBoardFilters = filters
        if fromBoard { origin.taskBoardFilters?.plan = true }

        pressTasks(header: header)

        #expect(app.tab == .tasks && app.taskPage == nil && workspace.taskVisit == nil)
        #expect(workspace.thread === origin)
        #expect(OCTaskBoardFilters.opening(saved: origin.taskBoardFilters, requests: app.taskRequests, showsToday: false) == filters)
        workspace.openLinkedTask(child)
        let reopened = try #require(workspace.openThread(child.id))
        #expect(reopened.composer.text == "An unsent follow-up")
        reopened.composer.text = ""
        reopened.saveDraft()
    }

    @Test(arguments: [true, false]) func tasksLeavesAChildChatSelectedDirectly(_ header: Bool) throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        defer { cleanUpSelection(in: workspace) }
        app.openSearchResult(child, in: workspace)
        try #require(workspace.activeID == child.id && workspace.taskVisit == nil)

        pressTasks(header: header)

        #expect(app.tab == .tasks && workspace.activeID == main.id)
    }

    @Test(arguments: [true, false]) func tasksKeepsItsOrdinaryChatAndListBehavior(_ header: Bool) {
        pressTasks(header: header)
        #expect(app.tab == .tasks && app.taskPage == nil)

        pressTasks(header: header)
        #expect(app.tab == (header ? .chat : .tasks))
    }

    private func pressTasks(header: Bool) {
        if header { app.toggleTasks(in: .init()) } else { app.choose(.tasks, room: .init()) }
    }

    private func taskSessions(in workspace: OCWorkspace) throws -> (OCSession, OCSession) {
        let main = try #require(workspace.thread?.session)
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_main", "title": "Follow up",
                                        "location": ["directory": "/fixture/alpha"]])
        workspace.taskDirectory = OCTaskDirectory(sessions: [main, child], active: [child.id])
        workspace.select(main)
        return (main, child)
    }

    private func cleanUpSelection(in workspace: OCWorkspace) {
        workspace.deactivate()
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
    }

    @Test func tasksTakeThePlaceOfAPane() {
        app.present(.terminal)
        let requests = app.taskRequests
        app.openTasks(room: .init())
        #expect(app.windowPresentation(in: nil)?.pane == nil && app.tab == .tasks && app.taskRequests == requests + 1)
    }

    @Test func theTasksButtonShowsAndHidesThePanel() {
        let wide = OCWindowRoom(hasPaneRoom: true, split: true)
        app.toggleTasks(in: wide)
        #expect(app.showsTasks(in: wide))
        app.toggleTasks(in: wide)
        #expect(!app.showsTasks(in: wide) && app.tab == .chat)
        // A pane has the panel's place, so the button brings the tasks back.
        app.present(.connections, room: wide)
        #expect(!app.showsTasks(in: wide))
        app.toggleTasks(in: wide)
        #expect(app.showsTasks(in: wide) && app.windowPresentation(in: wide)?.pane == nil)
        app.toggleTasks(in: wide)
        #expect(!app.showsTasks(in: wide) && app.windowPresentation(in: wide)?.pane == nil)
    }

    @Test func openingSettingsFromChatKeepsTheArtifactReader() throws {
        let thread = try #require(app.workspace?.thread)
        let wide = OCWindowRoom(hasSideRoom: true)
        app.open(note, room: wide)
        let presentation = try #require(app.windowPresentation(in: wide))
        let reader = try #require(presentation.artifact?.reading)
        reader.place.scroll = 240

        let missing = try #require(URL(string: "unbound://settings/no-such-page"))
        #expect(!app.openChatSettingsLink(missing, from: thread, room: wide))
        #expect(app.sheet == nil)
        #expect(presentation.artifact?.reading === reader)

        app.present(.server)
        #expect(!app.openChatSettingsLink(OCSettingsLink.page(.general).url, from: thread, room: wide))
        #expect(app.sheet == .server)
        #expect(presentation.artifact?.reading === reader)
        app.dismissPanel()

        let unmatched = OCSettingsLink.connection(.service("not-configured"))
        #expect(app.openChatSettingsLink(unmatched.url, from: thread, room: wide))
        #expect(app.sheet == .settings && app.initialSettingsLink == unmatched)
        #expect(presentation.artifact?.reading === reader && reader.place.scroll == 240)
    }

    @Test func projectOnlySettingsStayClosedFromChildChat() throws {
        let workspace = try #require(app.workspace)
        let main = try #require(workspace.thread)
        let child = try OCSession(raw: ["id": "ses_child", "parentID": .string(main.id),
                                        "location": ["directory": "/fixture/alpha"]])
        let task = OCThread(client: workspace.client, session: child, profile: workspace.profile)
        workspace.thread = task

        for route in [OCProjectRoute.coordinator, .repositories, .configuration, .models, .notifications] {
            let link = OCSettingsLink.page(.project(route))
            #expect(!app.openChatSettingsLink(link.url, from: task))
            #expect(app.sheet == nil)
        }
        let goal = OCSettingsLink.page(.project(.goal))
        #expect(app.openChatSettingsLink(goal.url, from: task))
        #expect(app.sheet == .settings && app.panelThread === task)
        app.dismissPanel()

        workspace.thread = main
        let coordinator = OCSettingsLink.page(.project(.coordinator))
        #expect(app.openChatSettingsLink(coordinator.url, from: main))
        #expect(app.sheet == .settings && app.panelThread === main)
    }

    @Test func aPaneWaitsForTheSheetInFrontOfIt() {
        app.present(.connections)
        app.present(.settings)
        app.present(.connections)
        #expect(app.sheet == nil)
        app.panelClosed()
        // It was open already, and asking for it from a sheet must not close it.
        #expect(app.windowPresentation(in: nil)?.pane == .connections && app.sheet == nil)
    }

    @Test func tasksReturnWhenTheArtifactFitsButTerminalDoesNot() {
        let room = OCWindowRoom(hasSideRoom: OCSidePane.hasRoom(880, sideStatus: false, isLow: false, largeText: false))
        app.openTasks(room: room)
        app.open(note, room: room)
        #expect(!app.showsTasks(in: room))
        app.toggleTasks(in: room)
        #expect(app.showsTasks(in: room) && app.windowPresentation(in: room)?.artifact == nil)
    }

    @Test func onlyAPaneOverTheChatGivesWayToIt() {
        let wide = OCWindowRoom(hasPaneRoom: true, split: true)
        app.present(.terminal, room: wide)
        app.uncoverChat(in: wide)
        #expect(app.windowPresentation(in: wide)?.pane == .terminal)
        app.uncoverChat(in: .init())
        #expect(app.windowPresentation(in: wide)?.pane == nil)
    }

    @Test func uncoveringChatWithoutAWindowLeavesTheSharedPaneAlone() {
        let wide = UUID(), compact = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: wide)
        app.updateWindowRoom(.init(), for: compact)
        app.present(.terminal, room: app.windowRoom(in: wide))
        let presentation = app.windowPresentation(in: app.windowRoom(in: wide))
        presentation?.paneExpanded = true

        app.uncoverChat()

        #expect(presentation?.pane == .terminal && presentation?.paneExpanded == true)
    }

    @Test func aTaskReturnsFromAClosedArtifactToItsOrigin() throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        let scene = UUID()
        app.updateWindowRoom(.init(), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        workspace.openLinkedTask(child)
        let taskChat = try #require(workspace.thread)
        #expect(workspace.taskVisit?.item.id == child.id && taskChat.id == child.id)

        app.open(note, room: room)
        #expect(workspace.readerChat(in: scene) === taskChat)
        #expect(workspace.readerTaskVisit(in: scene)?.item.id == child.id)

        app.closeArtifact(in: room)
        #expect(app.windowPresentation(in: room)?.artifact == nil)
        #expect(workspace.readerChat(in: scene) == nil && workspace.readerTaskVisit(in: scene) == nil)
        #expect(workspace.thread === taskChat && workspace.taskVisit?.item.id == child.id)

        let header = OCChatHeader(app: app, thread: taskChat, showMenu: false, toggleSidebar: {})
        #expect(header.showsBack)
        app.backFromTask(in: room, split: false)
        #expect(workspace.taskVisit == nil && workspace.activeID == main.id && workspace.thread?.id == main.id)
        #expect(workspace.readerChat(in: scene) == nil)
        #expect(!header.showsBack)
    }

    @Test func headerBackUsesTheVisibleTaskVisitAndPreservesItsOrigin() throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        let scene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        workspace.openLinkedTask(child)
        let origin = try #require(workspace.taskVisit?.origin)
        let taskChat = try #require(workspace.thread)
        app.open(note, room: room)
        #expect(workspace.readerTaskVisit(in: scene)?.item.id == child.id)

        let other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/other"]])
        workspace.select(other)
        let otherThread = try #require(workspace.thread)
        #expect(workspace.taskVisit == nil && otherThread.id == other.id)

        #expect(app.canGoBack(from: taskChat, in: room))
        let launch = app.voiceShortcutLaunch
        launch.submit(profile: workspace.profile)
        #expect(launch.pending != nil)
        app.backFromTask(in: room, split: true)
        #expect(launch.pending == nil)

        #expect(workspace.activeID == other.id && workspace.thread === otherThread && workspace.taskVisit == nil)
        #expect(workspace.readerChat(in: scene) === origin)
        #expect(workspace.readerTaskVisit(in: scene) == nil)
        #expect(workspace.openThread(main.id) === origin)
        #expect(app.windowPresentation(in: room)?.artifact != nil)
        #expect(app.visibleThread(in: room) === origin)
        #expect(!app.canGoBack(from: taskChat, in: room))
    }

    @Test func backFromADirectChildReleasesItsHoldAfterOpeningTheParent() async throws {
        let workspace = try #require(app.workspace)
        let main = try #require(workspace.thread?.session)
        let child = try OCSession(raw: ["id": "ses_direct_child", "parentID": .string(main.id),
                                        "title": "Child", "location": ["directory": "/fixture/alpha"]])
        let other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/beta"]])
        workspace.sessions = [main, child, other]
        let scene = UUID()
        app.updateWindowRoom(.init(), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        workspace.select(child)
        let childThread = try #require(workspace.thread)
        app.open(note, room: room)
        #expect(workspace.readerChat(in: scene) === childThread)

        workspace.select(other)
        let otherThread = try #require(workspace.thread)
        #expect(workspace.readerChat(in: scene) === childThread && workspace.thread === otherThread)
        #expect(app.canGoBack(from: childThread, in: room))

        await app.returnToParent(of: childThread, in: room)
        #expect(workspace.activeID == main.id && workspace.thread?.id == main.id)
        #expect(workspace.readerChat(in: scene) == nil)
        #expect(app.visibleThread(in: room)?.id == main.id)
        #expect(!app.canGoBack(from: childThread, in: room))
    }

    @Test func backFromTaskLeavesASharedTaskWithADifferentVisitAlone() throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        let scene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        workspace.openLinkedTask(child)
        let origin = try #require(workspace.taskVisit?.origin)
        let taskChat = try #require(workspace.thread)
        app.open(note, room: room)
        #expect(workspace.readerTaskVisit(in: scene)?.fromBoard == false)

        let sharedVisit = OCTaskRecord(session: child, channel: main, status: .idle, decision: nil)
        workspace.openTask(sharedVisit, fromBoard: true)
        #expect(workspace.taskVisit?.item.id == child.id && workspace.taskVisit?.fromBoard == true)

        app.backFromTask(in: room, split: false)
        #expect(workspace.taskVisit?.item.id == child.id && workspace.taskVisit?.fromBoard == true)
        #expect(workspace.activeID == child.id && workspace.thread === taskChat)
        #expect(workspace.readerChat(in: scene) === origin && workspace.readerTaskVisit(in: scene) == nil)
        #expect(app.visibleThread(in: room) === origin)
    }

    @Test func returningToTasksKeepsALocalHeldTaskWhenAnotherWindowHasAnotherChat() throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        let scene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        workspace.openLinkedTask(child)
        let origin = try #require(workspace.taskVisit?.origin)
        let taskChat = try #require(workspace.thread)
        app.open(note, room: room)
        #expect(workspace.readerChat(in: scene) === taskChat)

        let other = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/other"]])
        workspace.select(other)
        let otherThread = try #require(workspace.thread)
        #expect(workspace.activeID == other.id && workspace.taskVisit == nil)

        app.choose(.tasks, room: room)
        #expect(workspace.activeID == other.id && workspace.thread === otherThread && workspace.taskVisit == nil)
        #expect(workspace.readerChat(in: scene) === origin && workspace.readerTaskVisit(in: scene) == nil)
        #expect(workspace.openThread(main.id) === origin)
        #expect(app.windowPresentation(in: room)?.artifact == nil)
        #expect(app.tab == .tasks && app.visibleTab(in: room) == .tasks)
        #expect(app.visibleThread(in: room) === origin && app.visibleTaskVisit(in: room) == nil)
    }

    @Test func returningToTasksLeavesAnotherWindowsTaskOpen() throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        let scene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        workspace.openLinkedTask(child)
        let origin = try #require(workspace.taskVisit?.origin)
        let taskChat = try #require(workspace.thread)
        app.open(note, room: room)
        #expect(workspace.readerChat(in: scene) === taskChat)

        let other = try OCSession(raw: ["id": "ses_other_task", "parentID": .string(main.id),
                                        "title": "Other task", "location": ["directory": "/fixture/alpha"]])
        let otherRecord = OCTaskRecord(session: other, channel: main, status: .idle, decision: nil)
        workspace.openTask(otherRecord, fromBoard: true)
        let otherThread = try #require(workspace.thread)
        #expect(workspace.activeID == other.id && workspace.taskVisit?.item.id == other.id)

        app.choose(.tasks, room: room)
        #expect(workspace.activeID == other.id && workspace.thread === otherThread)
        #expect(workspace.taskVisit?.item.id == other.id && workspace.taskVisit?.fromBoard == true)
        #expect(workspace.readerChat(in: scene) === origin && workspace.readerTaskVisit(in: scene) == nil)
        #expect(app.windowPresentation(in: room)?.artifact == nil)
        #expect(app.tab == .tasks && app.visibleThread(in: room) === origin)
        #expect(app.visibleTaskVisit(in: room) == nil)
    }

    @Test func closingAnArtifactLetsANewChatShow() throws {
        let workspace = try #require(app.workspace)
        let scene = UUID()
        app.updateWindowRoom(.init(), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        let first = try #require(workspace.thread)
        app.open(note, room: room)
        #expect(workspace.readerChat(in: scene) === first)

        app.closeArtifact(in: room)
        #expect(workspace.readerChat(in: scene) == nil && app.windowPresentation(in: room)?.readerChat == nil)
        let created = try OCSession(raw: ["id": "ses_created", "title": "Created", "location": ["directory": "/fixture/created"]])
        workspace.select(created)
        #expect(app.visibleThread(in: room)?.id == created.id)
        #expect(workspace.readerChat(in: scene) == nil)
    }

    @Test func swappingAnArtifactForAPaneKeepsTheTaskUntilBothClose() throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        let scene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        workspace.openLinkedTask(child)
        let taskChat = try #require(workspace.thread)
        app.open(note, room: room)
        #expect(workspace.readerChat(in: scene) === taskChat)
        #expect(workspace.readerTaskVisit(in: scene)?.item.id == child.id)

        app.present(.terminal, room: room)
        #expect(app.windowPresentation(in: room)?.artifact == nil && app.windowPresentation(in: room)?.pane == .terminal)
        #expect(workspace.readerChat(in: scene) === taskChat)
        #expect(workspace.readerTaskVisit(in: scene)?.item.id == child.id)

        app.hidePane(in: room)
        #expect(app.windowPresentation(in: room)?.pane == nil)
        #expect(workspace.readerChat(in: scene) == nil && workspace.readerTaskVisit(in: scene) == nil)
        #expect(workspace.thread === taskChat && workspace.taskVisit?.item.id == child.id)
        workspace.closeTask()
        #expect(workspace.activeID == main.id)
    }

    @Test func toggleTasksReleasesAStaleReaderWhileDocked() throws {
        let workspace = try #require(app.workspace)
        let (main, child) = try taskSessions(in: workspace)
        let scene = UUID()
        app.updateWindowRoom(.init(hasSideRoom: true, hasPaneRoom: true, split: true), for: scene)
        let room = try #require(app.windowRoom(in: scene))
        defer {
            app.sceneClosed(scene)
            cleanUpSelection(in: workspace)
        }
        workspace.openLinkedTask(child)
        app.tab = .tasks
        app.open(note, room: room)
        #expect(workspace.readerTaskVisit(in: scene)?.item.id == child.id)
        #expect(app.visibleTaskVisit(in: room)?.item.id == child.id)

        app.toggleTasks(in: room)
        #expect(workspace.taskVisit == nil && workspace.thread?.id == main.id)
        #expect(workspace.readerChat(in: scene) == nil && workspace.readerTaskVisit(in: scene) == nil)
        #expect(app.visibleThread(in: room)?.id == main.id)
        #expect(app.windowPresentation(in: room)?.artifact == nil && app.tab == .tasks)
    }

    @Test func openingAnArtifactWithoutAWindowDoesNotCloseThePane() {
        let wide = OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true)
        app.present(.terminal)

        app.open(note)

        #expect(app.windowPresentation(in: wide)?.artifact?.item == note && app.windowPresentation(in: wide)?.pane == .terminal && app.shownPane(in: wide) == nil)
        app.closeArtifact()
        #expect(app.shownPane(in: wide) == .terminal)

        app.open(note, room: wide)
        #expect(app.windowPresentation(in: wide)?.artifact?.item == note && app.windowPresentation(in: wide)?.pane == nil)
    }

    @Test func goingToTheChatNarrowsWhatFillsTheWindow() {
        let presentation = app.windowPresentation(in: nil)
        app.present(.terminal)
        presentation?.paneExpanded = true
        app.open(note)
        presentation?.artifact?.expanded = true
        app.uncoverChat(in: .init(hasPaneRoom: true, split: true))
        #expect(presentation?.pane == .terminal && presentation?.paneExpanded == false && presentation?.artifact?.expanded == false)
    }

    @Test func aPaneThatGetsRoomTakesThePlaceOfTheTasks() {
        app.openTasks()
        app.present(.terminal, room: .init())
        #expect(app.tab == .tasks)
        let wide = OCWindowRoom(hasPaneRoom: true, split: true)
        #expect(!app.showsTasks(in: wide))
        app.toggleTasks(in: wide)
        #expect(app.showsTasks(in: wide) && app.windowPresentation(in: wide)?.pane == nil)
    }

    @Test func aShortcutLeavesTheOpenSheetAlone() {
        app.newChannel()
        #expect(app.sheet == .newChannel)
        app.dismissPanel()
        app.present(.channel)
        app.newChannel()
        app.newProject()
        app.settings()
        #expect(app.sheet == .channel && !app.canCreate)
        app.dismissPanel()
        #expect(app.canCreate)
    }

    @Test func settingsIsAvailableWhenItCanOpen() throws {
        let workspace = try #require(app.workspace)
        app.workspace = nil
        #expect(!app.canOpenSettings)
        app.settings()
        #expect(app.sheet == nil)

        app.workspace = workspace
        #expect(app.canOpenSettings)
        app.settings()
        #expect(app.sheet == .settings && !app.canOpenSettings)

        app.reviewPairing(try OCPairingReview("https://fixture.invalid/#pair=invitation"))
        #expect(app.sheet == nil && !app.canOpenSettings)
        app.settings()
        #expect(app.sheet == nil)
        app.panelClosed()
        #expect(app.sheet == .server && !app.canOpenSettings)
        app.dismissPanel()
        #expect(app.canOpenSettings)
    }

    #if os(macOS)
    @Test func theSidebarShortcutWorksInAnEmptyWorkspace() throws {
        let workspace = try #require(app.workspace)
        workspace.thread = nil
        #expect(!app.canToggleSidebar)

        app.server.resume(workspace.api, snapshot: nil)
        #expect(app.canToggleSidebar && !app.canNavigate)
        app.toggleSidebar()
        #expect(app.sidebarRequests == 1)

        app.settings()
        #expect(!app.canToggleSidebar)
        app.toggleSidebar()
        #expect(app.sidebarRequests == 1)
    }
    #endif

    @Test func openingAChatFromMessageSearchLeavesTasks() throws {
        let workspace = try #require(app.workspace)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
        }
        let result = try OCSession(raw: ["id": "ses_result", "title": "Result", "location": ["directory": "/fixture/alpha"]])
        app.openTasks()
        app.present(.terminal)
        app.presentBoardSettings()
        let compact = OCWindowRoom()
        #expect(app.tab == .tasks && app.windowPresentation(in: compact)?.pane == .terminal && app.sheet == .channel)

        app.openSearchResult(result, in: workspace, room: compact)
        #expect(workspace.thread?.id == result.id && app.tab == .chat && app.windowPresentation(in: compact)?.pane == nil && app.sheet == nil)
    }

    @Test func theChatShortcutsKeepTheirConversation() throws {
        let (chat, task) = try openTaskFromAnotherChannel()
        defer { app.workspace?.deactivate() }
        app.present(.connections, in: task)
        app.presentBoardSettings()
        #expect(app.sheet == .channel && app.sheetThread === chat)
        for panel in [OCPanel.schedules, .files, .changes, .search] {
            app.present(panel, in: chat)
            #expect(app.sheet == panel && app.sheetThread === chat)
        }
        app.present(.connections, in: chat)
        #expect(app.paneThread(in: nil) === task)
        app.panelClosed()
        #expect(app.isPaneOpen(.connections, in: chat))
        app.present(.connections, in: task)
        #expect(app.isPaneOpen(.connections, in: task))
        app.present(.connections, in: task)
        #expect(app.windowPresentation(in: nil)?.pane == nil)
    }

    @Test func anOpenPaneFollowsTheChosenConversation() throws {
        let (chat, task) = try openTaskFromAnotherChannel()
        defer { app.workspace?.deactivate() }
        app.present(.terminal, in: chat)
        #expect(app.paneThread(in: nil) === chat)
        app.paneFollowsChat(in: nil)
        #expect(app.windowPresentation(in: nil)?.pane == .terminal && app.paneThread(in: nil) === task)
    }

    @Test(arguments: [true, false]) func terminalOpensInTheChatDirectory(_ room: Bool) throws {
        let (chat, _) = try openTaskFromAnotherChannel()
        defer { app.workspace?.deactivate() }
        let windowRoom = OCWindowRoom(hasPaneRoom: room, split: room)
        app.present(.terminal, in: chat, room: windowRoom)
        #expect(app.windowPresentation(in: windowRoom)?.pane == .terminal && app.paneThread(in: windowRoom)?.directory == "/fixture/alpha")
    }

    @Test func anArtifactHidesTheChatOnlyWithoutRoomBesideIt() {
        let wide = OCWindowRoom(hasSideRoom: true)
        app.open(note)
        let presentation = app.windowPresentation(in: nil)
        #expect(!app.coversChat(in: wide))
        presentation?.artifact?.expanded = true
        #expect(app.coversChat(in: wide))
        presentation?.artifact?.expanded = false
        #expect(app.coversChat(in: OCWindowRoom()))
        app.closeArtifact()
        #expect(!app.coversChat(in: OCWindowRoom()))
    }

    @Test func escapeNarrowsAnArtifactBeforeItCloses() {
        let wide = OCWindowRoom(hasSideRoom: true)
        app.open(note)
        app.windowPresentation(in: wide)?.artifact?.expanded = true
        app.leaveArtifact(in: wide)
        #expect(app.windowPresentation(in: wide)?.artifact != nil && app.windowPresentation(in: wide)?.artifact?.expanded == false)
        app.leaveArtifact(in: wide)
        #expect(app.windowPresentation(in: wide)?.artifact == nil)
        // Without room beside it there is nothing to go back to.
        app.open(note)
        app.windowPresentation(in: wide)?.artifact?.expanded = true
        app.leaveArtifact(in: .init())
        #expect(app.windowPresentation(in: wide)?.artifact == nil)
    }

    @Test func anArtifactOpensTheSameWayFromEveryPage() {
        for tab in [DuetTab.chat, .tasks, .make] {
            app.tab = tab
            app.open(note)
            #expect(app.windowPresentation(in: nil)?.artifact?.item == note && app.tab == tab && app.sheet == nil)
            app.closeArtifact()
        }
        app.open(note)
        app.choose(.tasks, room: .init())
        #expect(app.windowPresentation(in: nil)?.artifact == nil && app.tab == .tasks)
    }

    @Test func anArtifactOpensBesideTheChatWhereBothFit() {
        func room(_ width: CGFloat, duo: Bool = false, low: Bool = false, large: Bool = false) -> Bool {
            OCSidePane.hasRoom(width, sideStatus: duo, isLow: low, largeText: large)
        }
        // iPad upright and sideways, a Mac window, and an open iPhone Duo.
        #expect(room(744) && room(834) && room(1_180) && room(1_160) && room(720, duo: true, low: true))
        // iPhone both ways around, a closed Duo sideways, a narrow Split View and the smallest Mac window.
        #expect(!room(402) && !room(956, low: true) && !room(600, duo: true, low: true) && !room(507) && !room(660))
        #expect(!room(834, large: true) && room(1_024, large: true))
    }

    @Test func theWidthOfAnArtifactLeavesRoomForTheChat() {
        #expect(OCSidePane.width(0, in: 1_180) == 496)
        #expect(OCSidePane.readerWidth(0, in: 867, sideStatus: true, tablet: false) == 406)
        #expect(OCSidePane.readerWidth(0, in: 1_180, sideStatus: false, tablet: true) == 673)
        #expect(OCSidePane.readerWidth(440, in: 867, sideStatus: true, tablet: false) == 440)
        #expect(OCSidePane.width(0, in: 744) == 404)
        #expect(OCSidePane.width(600, in: 1_180) == 600)
        #expect(OCSidePane.width(5_000, in: 1_180) == 840)
        #expect(OCSidePane.width(10, in: 1_180) == OCSidePane.least)
        // A width chosen in a large window comes back there after a small one.
        #expect(OCSidePane.width(900, in: 744) == 404 && OCSidePane.width(900, in: 1_600) == 900)
    }

    @Test func aLinkToAnArtifactOpensAsOne() {
        func item(_ path: String) -> OCArtifactItem? { .init(link: path, directory: "/fixture/alpha", title: "Alpha") }
        #expect(item("Artifacts/Plan - 123456789a.html")?.title == "Plan")
        #expect(item("docs/plan.md") == nil && item("Artifacts/.hidden") == nil && item("Artifacts/Versions/Plan/1.md") == nil)
    }

    @Test func goingToTheChatLeavesATask() throws {
        let workspace = try #require(app.workspace)
        let main = try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture/alpha"]])
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_main", "title": "Follow up",
                                        "location": ["directory": "/fixture/alpha"]])
        workspace.taskDirectory = OCTaskDirectory(sessions: [main, child], active: [])
        workspace.select(main)
        workspace.openTask(OCTaskRecord(session: child, channel: main, status: .idle, decision: nil), fromBoard: false)
        #expect(workspace.activeID == "ses_child")
        app.show(.chat)
        #expect(workspace.activeID == "ses_main" && workspace.taskVisit == nil && app.tab == .chat)
        workspace.deactivate()
        UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
    }

    @Test(arguments: [true, false]) func goToTasksDoesNotInferRoomFromOtherWindows(_ hasCompactSibling: Bool) throws {
        let workspace = try #require(app.workspace)
        defer { cleanUpSelection(in: workspace) }
        let (main, child) = try taskSessions(in: workspace)
        workspace.openLinkedTask(child)
        #expect(workspace.taskVisit != nil)

        let wide = OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true)
        let wideScene = UUID()
        app.updateWindowRoom(wide, for: wideScene)
        if hasCompactSibling { app.updateWindowRoom(.init(), for: UUID()) }
        let wideRoom = app.windowRoom(in: wideScene)
        app.present(.connections, in: workspace.thread, room: wideRoom)

        app.show(.tasks)

        #expect(app.tab == .tasks && workspace.activeID == child.id)
        #expect(workspace.taskVisit?.item.channel.id == main.id)
        #expect(app.windowPresentation(in: wideRoom)?.pane == .connections)

        app.show(.tasks, in: wideScene)
        #expect(app.tab == .tasks && workspace.activeID == main.id && workspace.taskVisit == nil)
        #expect(app.windowPresentation(in: wideRoom)?.pane == nil)
    }

    @Test func aLinkedTaskOpensAsItIsNow() throws {
        let workspace = try #require(app.workspace)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
        }
        func worker(updated: Int) throws -> OCSession {
            try OCSession(raw: ["id": "ses_worker", "title": "Worker", "parentID": "ses_main", "location": ["directory": "/fixture/alpha"],
                                "time": ["created": 1, "updated": .init(integerLiteral: updated)]])
        }
        workspace.select(try OCSession(raw: ["id": "ses_main", "title": "Main", "location": ["directory": "/fixture/alpha"]]))
        let chat = try #require(workspace.thread)
        chat.childSessions = [try worker(updated: 1000)]
        chat.childSessions = [try worker(updated: 9000)]
        let shown = try #require(chat.transcriptChildren.first)
        #expect(shown.raw["time"]["updated"].int == 1000)
        workspace.openLinkedTask(shown)
        #expect(workspace.selected?.raw["time"]["updated"].int == 9000)
    }

    @Test func aTaskBesideItsConversationLeavesThatOneInUse() throws {
        let workspace = try #require(app.workspace)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
        }
        func session(_ id: String, parent: String? = nil) throws -> OCSession {
            var raw: OCValue = ["id": .string(id), "title": .string(id), "location": ["directory": "/fixture/alpha"]]
            if let parent { raw["parentID"] = .string(parent) }
            return try OCSession(raw: raw)
        }
        let main = try session("ses_main"), one = try session("ses_one", parent: "ses_main"), two = try session("ses_two", parent: "ses_main")
        workspace.taskDirectory = OCTaskDirectory(sessions: [main, one, two], active: [])
        workspace.select(main)
        let chat = try #require(workspace.thread)
        let wide = OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true)
        app.openTasks(room: wide)
        #expect(app.showsTasks(in: wide))
        workspace.openLinkedTask(one)
        workspace.showsOrigin = true
        #expect(workspace.shownOrigin === chat && workspace.activeID == one.id && !app.showsTasks(in: wide))
        #expect(workspace.isOpen(main.id) && workspace.isOpen(one.id) && !workspace.isOpen(two.id))

        // What opens from the left is about the conversation there.
        app.present(.channel, in: chat)
        #expect(app.sheet == .channel && app.sheetThread === chat)
        app.dismissPanel()
        let shown: OCThread = try #require(workspace.thread)
        app.present(.files, in: shown)
        #expect(app.sheet == .files && app.sheetThread?.id == one.id)
        app.dismissPanel()

        // Another task of the conversation takes the place of the first, and one elsewhere doesn't open.
        workspace.openLinkedTask(two)
        #expect(workspace.activeID == two.id && workspace.shownOrigin === chat)
        workspace.openLinkedTask(try session("ses_other", parent: "ses_elsewhere"))
        #expect(workspace.activeID == two.id)

        // Asking for the tasks gives them back their place.
        app.toggleTasks(in: wide)
        #expect(app.showsTasks(in: wide) && workspace.taskVisit == nil && workspace.thread === chat)
    }

    @Test func onlyTheSelectedTaskHeaderShowsBack() throws {
        let workspace = try #require(app.workspace)
        defer {
            workspace.deactivate()
            UserDefaults.standard.removeObject(forKey: "unbound.selected." + workspace.profile)
        }
        let child = try OCSession(raw: ["id": "ses_child", "parentID": "ses_main"])
        let nested = try OCSession(raw: ["id": "ses_nested", "parentID": "ses_child"])
        workspace.select(child)
        let origin = try #require(workspace.thread)
        let left = OCChatHeader(app: app, thread: origin, showMenu: false, toggleSidebar: {})
        #expect(left.showsBack)

        workspace.openLinkedTask(nested)
        workspace.showsOrigin = true
        let task = try #require(workspace.thread)
        let right = OCChatHeader(app: app, thread: task, showMenu: false, toggleSidebar: {})
        #expect(workspace.shownOrigin === origin && task.id == nested.id)
        #expect(!left.showsBack && right.showsBack)
    }

    @Test func withoutAChatConnectionsKeepsItsOwnPage() {
        app.workspace?.thread = nil
        app.present(.connections)
        #expect(app.sheet == .connections && app.windowPresentation(in: nil)?.pane == nil)
    }

    private func openTaskFromAnotherChannel() throws -> (OCThread, OCThread) {
        let workspace = try #require(app.workspace)
        let chat = try #require(workspace.thread)
        let channel = try OCSession(raw: ["id": "ses_other", "title": "Other", "location": ["directory": "/fixture/beta"]])
        let task = try OCSession(raw: ["id": "ses_child", "parentID": "ses_other", "location": ["directory": "/fixture/beta"]])
        workspace.openTask(OCTaskRecord(session: task, channel: channel, status: .idle, decision: nil), fromBoard: true)
        return (chat, try #require(workspace.openThread(task.id)))
    }
}

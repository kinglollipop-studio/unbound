import SwiftUI
#if os(iOS)
import UIKit.UIGestureRecognizerSubclass
#endif

struct OCWindowRoom: Equatable {
    var hasSideRoom = false
    var hasPaneRoom = false
    var split = false
    var sceneID: UUID?
}

extension EnvironmentValues {
    @Entry var ocWindowRoom: OCWindowRoom?
}

private struct OCNavigationSceneKey: FocusedValueKey {
    typealias Value = UUID
}

public extension FocusedValues {
    var ocNavigationScene: UUID? {
        get { self[OCNavigationSceneKey.self] }
        set { self[OCNavigationSceneKey.self] = newValue }
    }
}

@Observable @MainActor
public final class OpenCodeApplication {
    let server: OCServerSelection
    let voiceShortcutLaunch: OCVoiceShortcutLaunch
    var workspace: OCWorkspace? {
        didSet { workspace?.voiceShortcutLaunch = voiceShortcutLaunch }
    }
    var tab: DuetTab = .chat {
        didSet {
            if tab != .tasks {
                forgetTaskReturn(ifNot: nil)
                widgetActivityVisit = nil
            }
        }
    }
    func chooseTab(_ destination: DuetTab) {
        voiceShortcutLaunch.userNavigated()
        tab = destination
    }

    struct WidgetChatRequest: Equatable {
        let id = UUID()
        let focus: String?
        var sceneID: UUID? = nil
    }
    var widgetChatRequest: WidgetChatRequest?
    /// The inline reader can stay mounted behind a native notice in its own window.
    func showVisitorNotice(_ notice: OCVisitorNotice, room: OCWindowRoom?) {
        windowPresentation(in: room)?.visitorNotice = notice
    }

    var widgetNeedsChannel: String?
    private(set) var widgetActivityVisit: UUID?
    private(set) var sheet: OCPanel?
    private(set) var sheetThread: OCThread?
    // Keep the server list open after “Use another link”, even on a cold launch.
    // The discarded review holds no code and cannot be presented again.
    private(set) var incomingLink: OCPairingReview?
    var link: OCPairingReview? { server.currentReview(incomingLink) }
    private(set) var linkRevision = 0
    private var queuedLink: OCPairingReview?
    private var queuedPanel: (destination: OCPanel, thread: OCThread?, room: OCWindowRoom?)?

    func visibleTab(in room: OCWindowRoom?) -> DuetTab {
        guard workspace?.readerChat(in: room?.sceneID) != nil else { return tab }
        return windowPresentation(in: room)?.readerTab ?? .chat
    }

    private func taskVisit(in room: OCWindowRoom?) -> OCWorkspace.TaskVisit? {
        guard let workspace else { return nil }
        if workspace.readerChat(in: room?.sceneID) != nil { return workspace.readerTaskVisit(in: room?.sceneID) }
        return workspace.taskVisit
    }

    func paneThread(in room: OCWindowRoom?) -> OCThread? {
        windowPresentation(in: room)?.paneThread(in: workspace)
    }

    /// A task or reader that takes the pane's place doesn't have to close the pane.
    func shownPane(in room: OCWindowRoom?) -> OCPane? {
        let visible = visibleTab(in: room)
        guard let presentation = windowPresentation(in: room), visible == .chat || visible == .tasks,
              presentation.artifact == nil,
              workspace?.taskVisit == nil || presentation.paneOrigin != nil || presentation.readerChat != nil else { return nil }
        return presentation.pane
    }
    /// Counts what asked for the list of tasks, which then shows all of this chat's again.
    private(set) var taskRequests = 0
    /// Counts returns to the list, without asking it to reset its filters.
    private(set) var taskListReturns = 0
    /// Counts what asked the open conversation for its newest message.
    private(set) var latestRequests = 0
    /// The task whose page is open in the list of tasks.
    var taskPage: String? {
        didSet { if taskPage != nil { cancelTaskChannelLookup() } }
    }
    /// The list can be shown without the child chat while its parent is looked up.
    private var returningDirectTask: String?
    @ObservationIgnored private(set) var taskChannelLookup: Task<Void, Never>?
    /// Computer shows a page opened from its first one.
    var showsInnerPage = false
    @ObservationIgnored private var pendingArtifact: OCArtifactReturn?
    @ObservationIgnored private var allowsArtifactRestore = true
    @ObservationIgnored private weak var checkpointedReader: OCArtifactWindowPresentation?
    private var windowRooms: [UUID: OCWindowRoom] = [:]
    private var windowPresentations: [UUID: OCWindowPresentation] = [:]
    /// Used only before there is a scene, e.g. a restored workspace not yet put on screen.
    private let unattachedPresentation = OCWindowPresentation()
    @ObservationIgnored private var taskOriginWindows: Set<UUID> = []

    func updateWindowRoom(_ room: OCWindowRoom, for scene: UUID, presentation: OCWindowPresentation? = nil) {
        var measured = room
        measured.sceneID = scene
        windowRooms[scene] = measured
        if let presentation { windowPresentations[scene] = presentation }
        else if windowPresentations[scene] == nil { windowPresentations[scene] = OCWindowPresentation() }
    }

    func windowPresentation(in room: OCWindowRoom?) -> OCWindowPresentation? {
        if let scene = room?.sceneID { return windowPresentations[scene] }
        return windowPresentations.isEmpty ? unattachedPresentation : nil
    }

    func keepReaderChat(_ chat: OCThread?, visit: OCWorkspace.TaskVisit? = nil,
                        on tab: DuetTab = .chat, in room: OCWindowRoom?) {
        guard let scene = room?.sceneID, let presentation = windowPresentation(in: room) else { return }
        presentation.readerChat = chat
        presentation.readerTab = tab
        workspace?.keepReaderChat(chat, visit: visit, in: scene)
    }

    /// The conversation this window is showing, including one retained while another window changes the workspace.
    func visibleThread(in room: OCWindowRoom?) -> OCThread? {
        workspace?.readerChat(in: room?.sceneID) ?? workspace?.thread
    }

    /// The task visit this window is showing, including one retained beneath an overlay.
    func visibleTaskVisit(in room: OCWindowRoom?) -> OCWorkspace.TaskVisit? {
        taskVisit(in: room)
    }

    /// Whether this window can go back from the conversation it is actually showing.
    func canGoBack(from thread: OCThread, in room: OCWindowRoom?) -> Bool {
        guard visibleThread(in: room) === thread else { return false }
        return thread.session.parentID != nil || visibleTaskVisit(in: room) != nil
    }

    private func sameVisit(_ first: OCWorkspace.TaskVisit?, _ second: OCWorkspace.TaskVisit?) -> Bool {
        if first == nil || second == nil { return first == nil && second == nil }
        guard let first, let second else { return false }
        return first.origin === second.origin && first.item.id == second.item.id && first.fromBoard == second.fromBoard
    }

    /// Drops the retained reader chat for one window and gives its visible tab back to the app.
    /// A close only drops it when no overlay remains and it merely repeats the workspace's own
    /// chat and task visit; a distinct chat another window moved away from stays held until this
    /// window navigates itself. Other windows' holds are never touched.
    func releaseReaderChat(in room: OCWindowRoom?, whenRedundant: Bool = false) {
        guard let scene = room?.sceneID, let workspace, let presentation = windowPresentation(in: room) else { return }
        guard workspace.readerChat(in: scene) != nil || presentation.readerChat != nil else { return }
        if whenRedundant {
            guard presentation.artifact == nil, presentation.pane == nil,
                  let held = workspace.readerChat(in: scene) ?? presentation.readerChat,
                  held === workspace.thread,
                  sameVisit(workspace.readerTaskVisit(in: scene), workspace.taskVisit) else { return }
        }
        let readerTab = presentation.readerTab
        keepReaderChat(nil, in: room)
        if tab != readerTab { tab = readerTab }
    }

    private var presentations: [OCWindowPresentation] {
        [unattachedPresentation] + Array(windowPresentations.values)
    }

    func showTaskOrigin(_ beside: Bool, in scene: UUID?, workspace: OCWorkspace? = nil) {
        if let workspace, self.workspace !== workspace { return }
        if let scene {
            if beside { taskOriginWindows.insert(scene) } else { taskOriginWindows.remove(scene) }
            self.workspace?.showsOrigin = !taskOriginWindows.isEmpty
        } else {
            workspace?.showsOrigin = beside
        }
    }

    /// Only the addressed scene can supply room; unmeasured is not compact.
    func windowRoom(in scene: UUID) -> OCWindowRoom? { windowRooms[scene] }

    @ObservationIgnored private var foregroundScenes: [UUID: ScenePhase] = [:]
    private(set) var appInBackground = false

    private var sharedScenePhase: ScenePhase {
        if foregroundScenes.values.contains(.active) { return .active }
        return foregroundScenes.isEmpty ? .background : .inactive
    }

    /// A window going inactive or away does not put the whole app there.
    func scenePhase(_ id: UUID, _ phase: ScenePhase) {
        let previous = sharedScenePhase
        if phase != .active, foregroundScenes[id] == .active, let presentation = windowPresentations[id] {
            checkpointArtifact(in: presentation)
        }
        foregroundScenes[id] = phase == .background ? nil : phase
        updateSharedScene(from: previous)
    }

    /// A window can close without reporting .background first, especially on macOS.
    func sceneClosed(_ id: UUID) {
        windowRooms.removeValue(forKey: id)
        windowPresentations.removeValue(forKey: id)?.finish()
        workspace?.keepReaderChat(nil, in: id)
        if widgetChatRequest?.sceneID == id { widgetChatRequest = nil }
        if queuedHelpOpen?.sceneID == id { queuedHelpOpen = nil }
        showTaskOrigin(false, in: id)
        let previous = sharedScenePhase
        guard foregroundScenes.removeValue(forKey: id) != nil else { return }
        updateSharedScene(from: previous)
    }

    private func updateSharedScene(from previous: ScenePhase) {
        let current = sharedScenePhase
        appInBackground = current == .background
        if current != previous, current != .active { checkpointDraftsForInactivity() }
        guard let workspace else { return }
        if current != previous {
            if current != .active {
                workspace.finishArtifactCheckpoint()
            }
            if current != .background {
                workspace.replySpeech.sceneChanged(active: current == .active, background: false)
                if previous == .background || current == .active {
                    enterForeground(workspace, active: current == .active)
                }
            }
        }
        // Also handle the first window if it mounts already in the background.
        if current == .background, !workspace.sceneInBackground { enterBackground(workspace) }
    }

    private func enterForeground(_ workspace: OCWorkspace, active: Bool) {
        workspace.enterForeground()
        guard active else { return }
        #if os(iOS)
        let legacy = OCCompanionFeatures.included
            ? UserDefaults.standard.string(forKey: OCVoiceShortcutChoice.key) : nil
        workspace.voiceSettings?.refresh(api: workspace.api, migratingStartIn: legacy)
        #else
        workspace.voiceSettings?.refresh(api: workspace.api)
        #endif
    }

    private func enterBackground(_ workspace: OCWorkspace) {
        workspace.replySpeech.sceneChanged(active: false, background: true)
        #if os(iOS)
        workspace.enterBackground(requiresVoiceStopControl: true)
        #else
        workspace.enterBackground(requiresVoiceStopControl: false)
        #endif
    }

    /// Set while a guide has stepped aside for the real chat (for example the
    /// microphone step), so coversChat stays truthful during that time.
    var learnGuideYieldingForChat = false

    /// Tutorial sheets are local to their presenters. Closing another guide
    /// or window cannot mark an outstanding sheet as safe to navigate past.
    private var learnSheetOwners: Set<UUID> = []
    var learnSheetOpen: Bool { !learnSheetOwners.isEmpty }

    func setLearnSheetOpen(_ open: Bool, by owner: UUID) {
        if open {
            if learnSheetOwners.insert(owner).inserted { voiceShortcutLaunch.userNavigated() }
        } else { learnSheetOwners.remove(owner) }
    }

    var canOpenExternalDestination: Bool {
        sheet == nil && !learnSheetOpen && incomingLink == nil && queuedLink == nil
            && queuedPanel == nil && queuedHelpOpen == nil
    }

    /// Called after an outside destination is ready, before its UI is shown.
    func prepareExternalNavigation(in workspace: OCWorkspace) -> Bool {
        guard canOpenExternalDestination, self.workspace === workspace,
              server.api?.scopeID == workspace.api.scopeID, !server.isSettingUp else { return false }
        closeDemo()
        pauseLearnForChat()
        return true
    }

    /// True while the tutorial guide must step aside for a real app surface,
    /// so the feature it opened is visible and usable.
    var learnGuideYields: Bool {
        let voice = workspace?.voice
        let waiting = workspace?.thread?.waitingForUser == true
        var pendingDecision = false
        if learnGuideYieldingForChat { return true }
        #if os(iOS)
        if let workspace, let activeID = workspace.activeID {
            pendingDecision = OCNotificationDelegate.decisionHint(api: workspace.api,
                                                                 conversationID: activeID) != nil
        }
        #endif
        return OCLearnGuideSurface.yields(
            sheet: sheet != nil, pane: presentations.contains { $0.pane != nil },
            artifact: presentations.contains { $0.artifact != nil },
            hasVoice: voice != nil, waitingForUser: waiting, pendingDecision: pendingDecision)
    }

    /// A workspace that already has a conversation open or saved.
    var hasExistingChats: Bool { workspace?.hasChats ?? false }

    /// One rule for the first-run setup screens at the app root. A pairing
    /// link, saved or connecting server, or workspace still resolving its
    /// first directory read shows the normal app; only a finished read with no
    /// chats shows the tutorial.
    var learnSetupScreen: OCLearnSetupScreen {
        let learn = server.learn
        return OCLearnFlowDecision.setupScreen(
            showsSetup: learn.showsSetup,
            untouched: learn.isUntouchedSetup,
            linkActive: incomingLink != nil || link != nil,
            serverActive: server.hasKnownOrConnectingServer || workspace != nil,
            firstRead: workspace?.firstDirectoryRead ?? .pending)
    }

    /// The first directory read found chats, so an untouched first-run setup
    /// belongs behind the person. Finish it outside the tutorial so Help stays
    /// usable and it never returns.
    func settleLearnSetup() {
        guard learnSetupScreen == .finishOutsideTutorial else { return }
        server.learn.finish()
        server.setupChecklist.finish(for: server.selectedKey)
    }

    /// Something on top hides the conversation, so a reply that arrives there wasn't seen.
    func coversChat(in room: OCWindowRoom?) -> Bool {
        let presentation = windowPresentation(in: room)
        let paneIsShown = shownPane(in: room) != nil
        if paneIsShown, room?.hasPaneRoom != true { return true }
        let learn = server.learn
        let setupCovers = learnSetupScreen == .tutorial
        return OCLearnGuideSurface.coversChat(
            learnActive: (setupCovers || learn.active) && [.setup, .goals, .guide, .done].contains(learn.progress.phase),
            phase: learn.progress.phase,
            yielding: learnGuideYields,
            sheet: sheet != nil,
            paneExpanded: paneIsShown && presentation?.paneExpanded == true,
            artifact: presentation?.artifact != nil,
            artifactExpanded: presentation?.artifact?.expanded == true,
            hasSideRoom: room?.hasSideRoom == true,
            learnSheet: learnSheetOpen)
    }

    /// Pauses a tutorial guide or setup flow before a chat opens from outside it.
    func pauseLearnForChat() {
        let learn = server.learn
        let phase = learn.progress.phase
        if learn.showsSetup || (learn.active && [.goals, .guide, .done].contains(phase)) {
            learn.pause(label: String(localized: "Your chat"))
        }
    }

    var panelThread: OCThread? { sheetThread ?? workspace?.thread }

    func dismissPanel() {
        if sheet == .setupChecklist {
            server.setupChecklist.finish(for: server.selectedKey)
        }
        sheet = nil
    }

    var canOfferSetupChecklist: Bool {
        guard let workspace else { return false }
        return workspace.api.scopeID == server.api?.scopeID && server.setupChecklist.shouldOffer(for: server.selectedKey)
            && !server.isSettingUp && sheet == nil && link == nil && queuedLink == nil && queuedPanel == nil
    }

    func presentBoardSettings() {
        present(.channel, in: workspace?.boardThread)
    }

    func openSearchResult(_ session: OCSession, in workspace: OCWorkspace, room: OCWindowRoom? = nil) {
        guard self.workspace === workspace else { return }
        if room != nil { closeArtifact(in: room) }
        keepReaderChat(nil, in: room)
        workspace.select(session)
        paneFollowsChat(in: room)
        uncoverChat(in: room)
        tab = .chat
        dismissPanel()
    }

    /// Shows a task among the others of the chat it belongs to.
    func showTask(_ id: String, room: OCWindowRoom? = nil) {
        openTasks(room: room)
        chooseTaskPage(id)
    }

    func chooseTaskPage(_ id: String) {
        voiceShortcutLaunch.userNavigated()
        taskPage = id
    }

    /// A pane, an artifact or an open task beside the chat takes the place of the tasks.
    func showsTasks(in room: OCWindowRoom?) -> Bool {
        guard visibleTab(in: room) == .tasks else { return false }
        guard let room else { return true }
        return !(room.hasPaneRoom && shownPane(in: room) != nil)
            && !(room.hasSideRoom && windowPresentation(in: room)?.artifact != nil)
            && !(room.hasSideRoom && room.split && taskVisit(in: room)?.isOwnChat == false)
    }

    func openTasks(fromActivityWidget: Bool = false, room: OCWindowRoom? = nil) {
        if !fromActivityWidget { voiceShortcutLaunch.userNavigated() }
        keepReaderChat(nil, in: room)
        if let room {
            hidePane(in: room)
            closeArtifact(in: room)
            if room.hasSideRoom, workspace?.taskVisit?.isOwnChat == false,
               tab == .chat || room.split { workspace?.closeTask() }
        }
        taskPage = nil
        widgetActivityVisit = fromActivityWidget ? UUID() : nil
        if !fromActivityWidget { taskRequests += 1 }
        tab = .tasks
    }

    func presentChannelSettings(for session: OCSession, room: OCWindowRoom? = nil) {
        guard let workspace else { return }
        releaseReaderChat(in: room)
        workspace.select(session, clearingUnread: false)
        guard let thread = workspace.openThread(session.id) else { return }
        present(.channel, in: thread)
    }

    func toggleTasks(in room: OCWindowRoom? = nil) {
        voiceShortcutLaunch.userNavigated()
        if returnFromTask(in: room) { return }
        if showsTasks(in: room) {
            releaseReaderChat(in: room)
            tab = .chat
        } else {
            openTasks(room: room)
        }
    }

    var canReturnToTasks: Bool { canReturnToTasks(in: nil) }

    func canReturnToTasks(in room: OCWindowRoom?) -> Bool {
        let visible = visibleTab(in: room)
        guard visible == .chat || visible == .tasks else { return false }
        let thread = visibleThread(in: room)
        return taskPage != nil || taskVisit(in: room) != nil ||
            (thread?.session.parentID != nil && !showsTaskListWithoutChat)
    }

    var showsTaskListWithoutChat: Bool {
        tab == .tasks && workspace?.taskVisit == nil &&
            returningDirectTask != nil && workspace?.activeID == returningDirectTask
    }

    /// Returning to the list is not a fresh request for tasks: keep its filters and position.
    private func returnFromTask(in room: OCWindowRoom?) -> Bool {
        guard let workspace, canReturnToTasks(in: room) else { return false }
        let scene = room?.sceneID
        let held = scene.flatMap { workspace.readerChat(in: $0) }
        let visible = visibleThread(in: room)
        let visit = taskVisit(in: room)
        if let room {
            hidePane(in: room)
            closeArtifact(in: room)
        }
        taskPage = nil
        var uncached: (child: String, parent: String)?
        var board = visit?.origin ?? visible
        if let visit {
            if sameVisit(workspace.taskVisit, visit) {
                workspace.closeTask()
                if workspace.thread === visit.origin, workspace.taskVisit == nil {
                    releaseReaderChat(in: room)
                } else if held != nil {
                    keepReaderChat(visit.origin, on: .tasks, in: room)
                }
            } else if workspace.thread === visit.origin, workspace.taskVisit == nil {
                releaseReaderChat(in: room)
            } else if let room {
                // Keep this window's task origin without closing another window's task.
                keepReaderChat(visit.origin, on: .tasks, in: room)
            }
            board = visit.origin
        } else if !showsTaskListWithoutChat, let child = visible?.session, let parent = child.parentID {
            // Search, a pin or a notification can select a child without an originating visit.
            if let channel = workspace.taskDirectory?.channel(for: child.id) ??
                workspace.sessions.first(where: { $0.id == parent && $0.parentID == nil }) {
                if let room, held === visible, (workspace.thread !== visible || workspace.taskVisit != nil) {
                    if let channelThread = workspace.unreadThread(channel.id) {
                        keepReaderChat(channelThread, on: .tasks, in: room)
                        board = channelThread
                    } else {
                        workspace.select(channel, clearingUnread: false)
                        releaseReaderChat(in: room)
                        board = workspace.thread
                    }
                } else {
                    workspace.select(channel, clearingUnread: false)
                    if held != nil { releaseReaderChat(in: room) }
                    board = workspace.thread
                }
            } else {
                uncached = (child.id, parent)
            }
        }
        board?.taskBoardFilters?.plan = false
        taskListReturns += 1
        tab = .tasks
        if let uncached { lookUpTaskChannel(in: workspace, child: uncached.child, parent: uncached.parent) }
        return true
    }

    private func lookUpTaskChannel(in workspace: OCWorkspace, child: String, parent: String) {
        cancelTaskChannelLookup()
        returningDirectTask = child
        let requests = taskRequests
        let listReturn = taskListReturns
        let origin = workspace.boardThread
        let startingFilters = OCTaskBoardFilters.opening(saved: origin?.taskBoardFilters, requests: requests, showsToday: false)
        taskChannelLookup = Task {
            let channel = await workspace.openTaskChannel(parent, while: {
                // Applying a late resolution would replace the board the owner is now using.
                self.workspace === workspace && self.returningDirectTask == child && self.showsTaskListWithoutChat &&
                    self.taskPage == nil && self.sheet == nil && self.taskListReturns == listReturn && self.taskRequests == requests &&
                    workspace.boardThread === origin &&
                    OCTaskBoardFilters.opening(saved: origin?.taskBoardFilters, requests: requests, showsToday: false) == startingFilters
            })
            if let channel, self.workspace === workspace, self.tab == .tasks, workspace.activeID == channel {
                workspace.boardThread?.taskBoardFilters?.plan = false
            }
        }
    }

    private func cancelTaskChannelLookup() {
        taskChannelLookup?.cancel()
        taskChannelLookup = nil
    }

    func forgetTaskReturn(ifNot id: String?) {
        if let child = returningDirectTask, id != child {
            returningDirectTask = nil
            cancelTaskChannelLookup()
        }
    }

    /// What a button of the dock does. Chat always means the main conversation, also from a task of it.
    func choose(_ next: DuetTab, room: OCWindowRoom? = nil) {
        guard let workspace else { return }
        voiceShortcutLaunch.userNavigated()
        let previous = visibleTab(in: room)
        cancelArtifactReturn()
        if next == .tasks, returnFromTask(in: room) { return }
        if next == .chat, returnToConversation(in: room) {
            workspace.clearSelectedUnreadMark()
            return
        }
        if next != .chat { keepReaderChat(nil, in: room) }
        let visiting = next == .chat && workspace.taskVisit != nil
        if next == previous, !visiting {
            // Like any tab that is already open, it goes to the newest message.
            if next == .chat { workspace.clearSelectedUnreadMark(); latestRequests += 1 }
            return
        }
        workspace.saveDrafts()
        if visiting { workspace.closeTask() }
        tab = next
        if let room, next != .chat {
            hidePane(in: room)
            if next == .tasks { closeArtifact(in: room) }
        }
        if next == .chat { workspace.clearSelectedUnreadMark() }
        if next == .sessions { workspace.saveArtifact(nil) }
    }

    /// A sidebar row chooses its conversation. The row of the conversation already open also
    /// leaves what is open over or beside it.
    func chooseSession(_ session: OCSession, in workspace: OCWorkspace, openingSettings: Bool,
                       keepsTasksOpen: Bool, split: Bool, room: OCWindowRoom? = nil) {
        guard self.workspace === workspace else { return }
        if openingSettings {
            presentChannelSettings(for: session, room: room)
            return
        }
        let selected = (!tab.isSidebarPlace || !split) &&
            (workspace.readerChat(in: room?.sceneID)?.id
             ?? (workspace.showArchived ? workspace.activeID : workspace.selectedChannelID)) == session.id
        keepReaderChat(nil, in: room)
        let exposesChat = OCReadPresentation.sidebarExposesChat(keepingTasksOpen: keepsTasksOpen, split: split)
        workspace.select(session, clearingUnread: exposesChat)
        if selected { returnToConversation(in: room) }
        else if let room {
            closeArtifact(in: room)
            paneFollowsChat(in: room)
        }
    }

    /// The conversation pill opens its settings, unless something covers the chat, which it
    /// leaves first. A pane, artifact or task beside the visible chat leaves it alone.
    func chooseChannelPill(in thread: OCThread, split: Bool, room: OCWindowRoom? = nil) {
        guard let room else { return }
        if conversationIsCovered(split: split, room: room) {
            voiceShortcutLaunch.userNavigated()
            returnToConversation(in: room)
            return
        }
        present(.channel, in: thread)
    }

    /// Whether the chat is hidden behind a sheet, a full-window panel or another place, so the
    /// pill must return to it first rather than open the visible conversation's settings.
    private func conversationIsCovered(split: Bool, room: OCWindowRoom) -> Bool {
        if sheet != nil { return true }
        guard tab == .chat || tab == .tasks else { return true }
        let presentation = windowPresentation(in: room)
        if let reader = presentation?.artifact, reader.expanded || !room.hasSideRoom { return true }
        if shownPane(in: room) != nil && (presentation?.paneExpanded == true || !room.hasPaneRoom) { return true }
        if let visit = workspace?.taskVisit {
            let taskBeside = room.hasSideRoom && !visit.isOwnChat && (tab == .chat || split)
            return !taskBeside
        }
        return tab == .tasks && !(split && workspace?.thread != nil && !showsTaskListWithoutChat)
    }

    /// Returns a directly opened child conversation to its parent in this window, dropping only its own held reader.
    func returnToParent(of thread: OCThread, in room: OCWindowRoom?) async {
        guard let workspace, let parent = thread.session.parentID,
              visibleThread(in: room) === thread else { return }
        await workspace.open(parent)
        guard !Task.isCancelled, self.workspace === workspace,
              workspace.activeID == parent, visibleThread(in: room) === thread else { return }
        releaseReaderChat(in: room)
    }

    /// Leaves the task visible in this window, returning to the conversation it came from.
    /// Another window's selection stays where it is; this window keeps the origin if needed.
    func backFromTask(in room: OCWindowRoom?, split: Bool) {
        guard let workspace, let visit = taskVisit(in: room) else { return }
        workspace.saveDrafts()
        if sameVisit(workspace.taskVisit, visit) {
            workspace.closeTask()
        } else {
            // No shared task was closed, so Back still counts as the owner's navigation for Voice.
            voiceShortcutLaunch.userNavigated()
        }
        let destination: DuetTab = !split || tab != .tasks ? (visit.fromBoard ? .tasks : .chat) : .tasks
        if workspace.readerChat(in: room?.sceneID) != nil {
            if workspace.thread === visit.origin, workspace.taskVisit == nil {
                releaseReaderChat(in: room)
            } else {
                keepReaderChat(visit.origin, on: destination, in: room)
            }
        }
        if tab != destination { tab = destination }
    }

    /// Leaves what is open over or beside the conversation, using the same close paths as
    /// its Back, Close and Escape controls and keeping the chat where it was left.
    /// Returns true when it had something to leave, so the button can keep its usual job.
    @discardableResult
    func returnToConversation(in room: OCWindowRoom? = nil) -> Bool {
        guard let workspace else { return false }
        let visible = visibleTab(in: room)
        var left = false
        if sheet != nil {
            dismissPanel()
            left = true
        }
        if let visit = workspace.readerTaskVisit(in: room?.sceneID) {
            workspace.saveDrafts()
            if workspace.taskVisit?.item.id == visit.item.id { workspace.closeTask() }
            keepReaderChat(visit.origin, in: room)
            left = true
        } else if workspace.readerChat(in: room?.sceneID) == nil, workspace.taskVisit != nil {
            workspace.saveDrafts()
            workspace.closeTask()
            left = true
        }
        if taskPage != nil {
            taskPage = nil
            left = true
        }
        if let room, let presentation = windowPresentation(in: room), visible == .chat || visible == .tasks {
            if presentation.artifact != nil {
                closeArtifact(in: room)
                left = true
            }
            if presentation.pane != nil {
                hidePane(in: room)
                left = true
            }
        }
        if visible != .chat {
            workspace.saveDrafts()
            tab = .chat
            left = true
        }
        return left
    }

    /// Shows the end of the open conversation, where its question is.
    func showLatest() {
        tab = .chat
        latestRequests += 1
    }

    private func open(_ next: OCPane, in thread: OCThread?, room: OCWindowRoom?) {
        guard let presentation = windowPresentation(in: room) else { return }
        let visible = visibleTab(in: room)
        // Beside this chat, a pane takes the place of its tasks.
        if room?.hasPaneRoom == true, visible == .tasks {
            presentation.tasksBehindPane = true
            tab = .chat
        } else if visible != .tasks {
            tab = .chat
        }
        closeArtifact(in: room, releasingReader: false)
        presentation.paneExpanded = false
        let held = workspace?.readerChat(in: room?.sceneID)
        let heldVisit = workspace?.readerTaskVisit(in: room?.sceneID)
        let visiting = held == nil && workspace?.taskVisit != nil
        presentation.paneOrigin = thread ?? (visiting ? workspace?.thread : nil)
        presentation.paneChat = thread ?? held ?? workspace?.thread
        if tab == .chat, !visiting {
            keepReaderChat(presentation.paneChat, visit: presentation.paneChat === held ? heldVisit : nil, in: room)
        }
        presentation.pane = next
    }

    /// Every artifact opens in the scene that requested it, including a reply beside the current chat.
    func open(_ item: OCOpened, publication: OCValue? = nil,
              room: OCWindowRoom? = nil, from thread: OCThread? = nil, choosing: Bool = true) {
        guard let presentation = windowPresentation(in: room) else { return }
        if choosing { voiceShortcutLaunch.userNavigated() }
        let origin = thread?.id ?? workspace?.readerChat(in: room?.sceneID)?.id ?? workspace?.activeID
        if case .artifact(let incoming) = item, let existing = presentation.artifact,
           case .artifact(let shown) = existing.item,
           incoming.id == shown.id, incoming.presentingChat == shown.presentingChat,
           incoming.changingReview == shown.changingReview,
           incoming.reviewFromQuestion == shown.reviewFromQuestion,
           incoming.openingQuestion == shown.openingQuestion,
           incoming.delivery == shown.delivery, existing.originID == origin { return }
        let growFrom: OCGrowTransition.Place?
        if let room, room.sceneID != nil, !room.hasSideRoom,
           case .artifact(let artifact) = item {
            let card = presentation.artifactFrames.place(of: artifact.growSourceID)
            growFrom = card.fades ? card : nil
        } else {
            growFrom = nil
        }
        cancelArtifactReturn()
        if let room { hidePane(in: room, releasingReader: false) }
        let visible = visibleTab(in: room)
        let displayed = workspace?.readerChat(in: room?.sceneID) ?? workspace?.thread
        let visit = taskVisit(in: room)
        let requested = thread ?? displayed
        if let visit, displayed?.id == visit.item.id, requested === displayed || requested === visit.origin,
           visible == .chat || visible == .tasks {
            keepReaderChat(displayed, visit: visit, on: visible, in: room)
        } else if visible == .chat {
            keepReaderChat(requested, in: room)
        }
        let expanded: Bool
        if case .pictures(let items, _) = item { expanded = items.count > 1 } else { expanded = false }
        let reader = OCArtifactWindowPresentation(item: item, originID: origin, expanded: expanded,
                                                  publication: publication)
        reader.growFrom = growFrom
        installArtifact(reader, in: presentation)
        checkpointArtifact(in: presentation)
    }

    /// Escape first gives the originating window its conversation back.
    func leaveArtifact(in room: OCWindowRoom? = nil) {
        guard let room, let reader = windowPresentation(in: room)?.artifact else { return }
        voiceShortcutLaunch.userNavigated()
        if let layer = reader.back.top { reader.back.perform(ifTop: layer) }
        else if reader.expanded, room.hasSideRoom { reader.expanded = false }
        else { closeArtifact(in: room) }
    }

    func closeArtifact(in room: OCWindowRoom? = nil, releasingReader: Bool = true) {
        guard let presentation = windowPresentation(in: room) else { return }
        cancelArtifactReturn()
        guard let reader = presentation.artifact else { return }
        presentation.artifact = nil
        reader.finish()
        if checkpointedReader === reader {
            checkpointedReader = nil
            workspace?.saveArtifact(nil)
        }
        if releasingReader { releaseReaderChat(in: room, whenRedundant: true) }
    }

    /// The artifact has just prepared or sent to a verified chat in this scene.
    func showConversation(for opening: OCArtifactWindowPresentation, in room: OCWindowRoom?) {
        guard windowPresentation(in: room)?.artifact === opening else { return }
        showPreparedConversation(in: room)
    }

    func showPreparedConversation(in room: OCWindowRoom?) {
        guard windowPresentation(in: room) != nil else { return }
        keepReaderChat(workspace?.thread, visit: workspace?.taskVisit, in: room)
        uncoverChat(in: room)
        tab = .chat
        releaseReaderChat(in: room, whenRedundant: true)
    }

    func artifactBelongs(to conversationID: String?, in room: OCWindowRoom?) -> Bool {
        guard let reader = windowPresentation(in: room)?.artifact else { return false }
        return reader.originID == conversationID
    }

    private func installArtifact(_ reader: OCArtifactWindowPresentation, in presentation: OCWindowPresentation) {
        let previous = presentation.artifact
        previous?.finish()
        if let previous, checkpointedReader === previous {
            checkpointedReader = nil
            workspace?.saveArtifact(nil)
        }
        presentation.artifact = reader
        let changed: () -> Void = { [weak self, weak presentation, weak reader] in
            guard let presentation, let reader, presentation.artifact === reader else { return }
            self?.checkpointArtifact(in: presentation)
        }
        reader.changed = changed
        reader.reading?.changed = changed
    }

    private func checkpointArtifact(in presentation: OCWindowPresentation) {
        guard let workspace, let reader = presentation.artifact, case .artifact(let item) = reader.item,
              let origin = workspace.boardThread?.session, origin.archivedAt == nil, !workspace.showArchived,
              (reader.originID == workspace.activeID || reader.originID == workspace.boardThread?.id),
              tab != .sessions, let reading = reader.reading else { return }
        checkpointedReader = reader
        guard item.openingQuestion == nil || reading.questionTarget != nil else {
            workspace.saveArtifact(nil)
            return
        }
        var visit = workspace.taskVisit.map { OCArtifactReturn.Visit(id: $0.item.id, channelID: $0.item.channel.id, fromBoard: $0.fromBoard) }
        if visit == nil, origin.parentID != nil, let channel = workspace.selectedChannelID {
            visit = .init(id: origin.id, channelID: channel, fromBoard: false, direct: true)
        }
        let originID = visit?.direct == true ? visit?.channelID ?? origin.id : origin.id
        workspace.saveArtifact(OCArtifactReturn(item: .init(item), originID: originID, tab: tab.rawValue,
                                                task: visit, taskPage: taskPage, lastRootID: visit?.direct == true ? workspace.lastSelectedRootID : nil,
                                                expanded: reader.expanded, reading: reading.saved,
                                                presentingChat: item.presentingChat,
                                                reviewFromQuestion: reading.leftQuestionVersion ? nil : reading.questionTarget ?? item.reviewFromQuestion,
                                                delivery: item.delivery))
    }

    /// A new destination (including a notification for the already visible chat) wins over launch.
    func cancelArtifactReturn() {
        allowsArtifactRestore = false
        guard pendingArtifact != nil else { return }
        pendingArtifact = nil
        workspace?.saveArtifact(nil)
    }

    func restoreArtifact(in workspace: OCWorkspace, room: OCWindowRoom? = nil) async {
        guard let presentation = windowPresentation(in: room), presentation.artifact == nil,
              let saved = pendingArtifact, self.workspace === workspace, workspace.hasDirectorySnapshot else { return }
        #if os(iOS)
        if OCNotificationDelegate.hasPendingNavigation { cancelArtifactReturn(); return }
        #endif
        guard voiceShortcutLaunch.deferredArtifactRequest(for: workspace.profile) == nil else { return }
        guard let selected = workspace.activeID,
              selected == saved.originID || selected == saved.task?.id
                  || (saved.task?.direct == true && selected == saved.lastRootID),
              let tab = DuetTab(rawValue: saved.tab), tab != .sessions else { cancelArtifactReturn(); return }
        func isCurrent() -> Bool {
            #if os(iOS)
            if OCNotificationDelegate.hasPendingNavigation { return false }
            #endif
            return !Task.isCancelled && self.workspace === workspace && workspace.hasDirectorySnapshot
                && workspace.activeID == selected && pendingArtifact == saved
                && voiceShortcutLaunch.deferredArtifactRequest(for: workspace.profile) == nil
                && windowPresentation(in: room) === presentation && presentation.artifact == nil
        }
        func unavailable() {
            guard isCurrent() else { return }
            cancelArtifactReturn()
            self.tab = .chat
        }
        do {
            let library = OCArtifactLibrary(api: workspace.api)
            guard let (item, publication) = try await saved.item.resolve(using: library) else {
                unavailable()
                return
            }
            guard isCurrent() else { return }
            let makeOwner: String?
            if tab == .make, let publisher = item.session {
                guard let owner = try await library.activeRoot(of: publisher, sessions: workspace.sessions) else {
                    unavailable()
                    return
                }
                makeOwner = owner.id
            } else { makeOwner = nil }
            guard isCurrent() else { return }
            var taskSession: OCSession?
            if let visit = saved.task {
                if let known = workspace.sessions.first(where: { $0.id == visit.id }) { taskSession = known }
                else { taskSession = try await workspace.client.session(visit.id) }
            }
            guard isCurrent() else { return }
            let live = workspace.sessions.filter { $0.archivedAt == nil }
            guard let origin = live.first(where: { $0.id == saved.originID }) else { unavailable(); return }
            if tab == .make {
                if case .file(let directory, _) = item.source {
                    let channel = live.first { $0.id == saved.task?.channelID } ?? origin
                    let places = OCArtifactWorkspace.library(sessions: live, selected: channel, directory: channel.directory ?? "")
                    guard places.contains(where: { $0.directory == directory }) else { unavailable(); return }
                }
                if let makeOwner, !live.contains(where: { $0.id == makeOwner && $0.isSidebarRoot }) { unavailable(); return }
            }
            if let visit = saved.task, let session = taskSession {
                guard session.archivedAt == nil, session.parentID != nil || live.contains(where: { $0.id == session.id }),
                      let channel = live.first(where: { $0.id == visit.channelID }) else { unavailable(); return }
                let task = OCTaskRecord(session: session, channel: channel, status: .idle, decision: nil)
                if visit.direct { workspace.select(task.session, clearingUnread: false, choosing: false) }
                else {
                    if workspace.activeID != origin.id { workspace.select(origin, clearingUnread: false, choosing: false) }
                    workspace.openTask(task, fromBoard: visit.fromBoard, clearingUnread: false, choosing: false)
                }
            }
            pendingArtifact = nil
            self.tab = tab
            taskPage = saved.taskPage
            // A split window can open an artifact from a chat other than the focused conversation.
            let shown = saved.presentingChat.map { item.shown(in: $0) } ?? item
            let fromMessage = saved.delivery.map { shown.delivered(in: $0.session, by: $0.message) } ?? shown
            let restoredItem = saved.reviewFromQuestion.map { fromMessage.answeringReview($0) } ?? fromMessage
            let reader = OCArtifactWindowPresentation(item: .artifact(restoredItem), originID: workspace.activeID,
                                                       expanded: saved.expanded, saved: saved.reading,
                                                       publication: publication)
            if tab == .chat || workspace.taskVisit != nil {
                keepReaderChat(workspace.thread, visit: workspace.taskVisit, on: tab, in: room)
            }
            installArtifact(reader, in: presentation)
            checkpointedReader = reader
        } catch let error as OCError where [403, 404, 410].contains(error.status ?? 0) {
            unavailable()
        } catch {
            // The chat is already up. A later reconnect gets another chance.
        }
    }

    func hidePane(in room: OCWindowRoom? = nil, releasingReader: Bool = true) {
        guard let presentation = windowPresentation(in: room) else { return }
        presentation.pane = nil
        presentation.paneOrigin = nil
        presentation.paneChat = nil
        presentation.paneExpanded = false
        // Restore the reader's tab first so a task panel behind the pane takes its place last.
        if releasingReader { releaseReaderChat(in: room, whenRedundant: true) }
        // Turned upright since, the window would show the tasks in place of the chat.
        if presentation.tasksBehindPane, room?.hasPaneRoom == true, tab == .chat { tab = .tasks }
        presentation.tasksBehindPane = false
    }

    /// Goes back to the chat where a pane would cover it.
    func uncoverChat(in room: OCWindowRoom? = nil) {
        guard let room, let presentation = windowPresentation(in: room) else { return }
        if !room.hasPaneRoom { hidePane(in: room) }
        presentation.paneExpanded = false
        presentation.artifact?.expanded = false
    }

    /// A Live Activity opens only its current capture and can't dismiss sheets or bypass pairing.
    func openMicrophoneActivity(_ id: String, room: OCWindowRoom? = nil) {
        guard canOpenExternalDestination, !server.isSettingUp, let workspace else { return }
        if workspace.voice?.ownsActivity(id) == true {
            if room?.hasSideRoom == false { closeArtifact(in: room) }
            openVoice(split: false, room: room)
        } else if workspace.spokenDraft?.dictation.ownsActivity(id) == true {
            if room?.hasSideRoom == false { closeArtifact(in: room) }
            openSpokenDraft(split: false, room: room)
        }
    }

    /// Opens connections, and leaves them open if they already are.
    func openConnections(in room: OCWindowRoom? = nil, choosing: Bool = true) {
        if shownPane(in: room) != .connections { present(.connections, room: room, choosing: choosing) }
    }

    /// Another conversation was chosen, so an open pane goes along with it.
    func paneFollowsChat(in room: OCWindowRoom?) {
        guard let presentation = windowPresentation(in: room), presentation.pane != nil else { return }
        // A pane explicitly opened into the new visit can already show that chat.
        if let visit = workspace?.taskVisit, presentation.paneOrigin?.id == visit.item.id { return }
        presentation.paneOrigin = nil
        presentation.paneChat = workspace?.thread
    }

    func isPaneOpen(_ next: OCPane, in thread: OCThread?, room: OCWindowRoom? = nil) -> Bool {
        let chat = thread ?? workspace?.readerChat(in: room?.sceneID) ?? workspace?.thread
        return shownPane(in: room) == next && paneThread(in: room)?.id == chat?.id
    }

    private var canPresentPanel: Bool { workspace != nil && queuedLink == nil }

    // A full-screen panel must finish closing before a different sheet can be presented.
    func present(_ destination: OCPanel, in thread: OCThread? = nil,
                 settingsPage: OCSettingsPage? = nil, settingsLink: OCSettingsLink? = nil, room: OCWindowRoom? = nil, choosing: Bool = true) {
        queuedHelpOpen = nil
        guard canPresentPanel else { return }
        // The rest works in a conversation, and there is none before the setup is finished.
        guard !server.isSettingUp || [.settings, .server].contains(destination) else { return }
        if choosing { voiceShortcutLaunch.userNavigated() }
        if destination == .settings {
            initialSettingsPage = settingsPage
            initialSettingsLink = settingsLink ?? settingsPage.map { .page($0) }
        }
        let chat = thread ?? workspace?.readerChat(in: room?.sceneID) ?? workspace?.thread
        let next = chat == nil ? nil : OCPane(destination)
        let changesPresentation = next != nil || sheet?.coversPhone != destination.coversPhone
        if queuedPanel != nil || (sheet != nil && changesPresentation) {
            queuedPanel = (destination, thread, room)
            sheet = nil
        } else if let next {
            if isPaneOpen(next, in: thread, room: room) { hidePane(in: room) } else { open(next, in: thread, room: room) }
        } else {
            sheetThread = thread
            sheet = destination
        }
    }

    func openPairingLink(_ url: URL, room: OCWindowRoom? = nil) -> Bool {
        guard let pairing = OCPairing.invitationLink(from: url, scheme: OCBuildProfile.current.pairingURLScheme) else {
            return false
        }
        voiceShortcutLaunch.userNavigated()
        closeDemo()
        closeArtifact(in: room)
        reviewPairing(OCPairingReview(pairing))
        return true
    }

    func restoreServer() async {
        if incomingLink == nil { await server.restore() }
    }

    #if os(macOS)
    func showsMacWelcome(choosesComputer: Bool) -> Bool {
        incomingLink == nil && !choosesComputer && server.showsWelcome
    }
    #endif

    // Present the native pairing preview once the previous modal is gone.
    func reviewPairing(_ address: OCPairingReview) {
        queuedHelpOpen = nil
        guard server.currentReview(address) != nil else { return }
        if incomingLink !== address { incomingLink?.discard() }
        if queuedPanel != nil || (sheet != nil && sheet != .server) {
            queuedPanel = nil
            queuedLink = address
            sheet = nil
        } else if queuedLink != nil {
            queuedLink = address
        } else {
            incomingLink = address
            linkRevision &+= 1
            sheetThread = nil
            if workspace != nil { sheet = .server }
        }
    }

    func panelClosed(in scope: UUID? = nil) {
        if let scope, scope != workspace?.api.scopeID { return }
        if sheet == nil { sheetThread = nil }
        let preempted = queuedLink != nil || queuedPanel != nil
        if let address = queuedLink {
            queuedLink = nil
            reviewPairing(address)
        } else if let pending = queuedPanel {
            queuedPanel = nil
            if let next = OCPane(pending.destination), workspace?.thread != nil { open(next, in: pending.thread, room: pending.room) }
            else if workspace != nil && sheet == nil {
                sheetThread = pending.thread
                sheet = pending.destination
            }
        } else if sheet == nil {
            incomingLink = nil
        }
        if let help = queuedHelpOpen {
            queuedHelpOpen = nil
            let room = help.sceneID.flatMap { windowRoom(in: $0) }
            if !preempted, sheet == nil, queuedLink == nil, queuedPanel == nil, help.sceneID == nil || room != nil {
                OCLearnHelpRouter.open(help.destination, app: self, workspace: workspace, visit: server.learn, room: room, choosing: false)
            }
        }
    }

    // A window can close and reopen while the same OpenCode session is still running.
    func synchronizeWorkspace(api: OCAPI?, profile: String?, restoredScope: UUID?,
                              snapshot: OCLaunchSnapshot? = nil) {
        guard workspace?.api.scopeID != api?.scopeID else { return }
        let restoring = workspace == nil && restoredScope == api?.scopeID
        let pending = queuedLink ?? (restoring ? link : nil)
        let artifactToRestore = restoring && pending == nil && allowsArtifactRestore ? snapshot?.artifact : nil
        let wasReading = presentations.contains { $0.artifact != nil }
            || pendingArtifact != nil || artifactToRestore != nil
        queuedLink = nil
        queuedPanel = nil
        queuedHelpOpen = nil
        if workspace != nil {
            cancelArtifactReturn()
            checkpointedReader = nil
            for presentation in presentations { presentation.finish() }
        }
        workspace?.deactivate()
        // The workspace could save again between disconnecting and closing.
        if api == nil, let workspace { OCLaunchSnapshot.remove(profile: workspace.profile) }
        workspace = nil
        taskOriginWindows.removeAll()
        taskPage = nil
        tab = wasReading ? .chat : DuetTab(rawValue: UserDefaults.standard.string(forKey:"duet.app.defaultTab") ?? "") ?? .chat
        incomingLink = nil
        sheet = nil
        sheetThread = nil
        if let api, let profile {
            let next = OCWorkspace(api:api, profile:profile, snapshot:snapshot, voiceSettings: api.isDemo ? nil : .shared)
            workspace = next
            if appInBackground { enterBackground(next) }
            else if !foregroundScenes.isEmpty {
                let active = sharedScenePhase == .active
                next.replySpeech.sceneChanged(active: active, background: false)
                enterForeground(next, active: active)
            }
            pendingArtifact = artifactToRestore
            if artifactToRestore == nil { workspace?.saveArtifact(nil) }
        }
        if let pending { reviewPairing(pending) }
        workspace?.microphoneSign = microphoneSign
    }

    @ObservationIgnored let makeVoicePeer: (@MainActor () -> any OCLiveAudioPeer)?
    @ObservationIgnored private let microphoneSign: (any OCMicrophoneSign)?
    public convenience init(makeVoicePeer: (@MainActor () -> any OCLiveAudioPeer)? = nil,
                            microphoneSign: (any OCMicrophoneSign)? = nil) {
        self.init(server: OCServerSelection(), makeVoicePeer: makeVoicePeer, microphoneSign: microphoneSign)
    }

    init(server: OCServerSelection, makeVoicePeer: (@MainActor () -> any OCLiveAudioPeer)? = nil,
         microphoneSign: (any OCMicrophoneSign)? = nil, voiceShortcutLaunch: OCVoiceShortcutLaunch = .shared) {
        self.server = server
        self.voiceShortcutLaunch = voiceShortcutLaunch
        self.makeVoicePeer = makeVoicePeer
        self.microphoneSign = microphoneSign
    }
    /// The shortcuts work everywhere, and what is open can hold changes that aren't saved.
    private func presentIfFree(_ panel: OCPanel) { if sheet == nil { present(panel) } }
    public var canOpenSettings: Bool { canPresentPanel && sheet == nil }
    private(set) var initialSettingsPage: OCSettingsPage?
    private(set) var initialSettingsLink: OCSettingsLink?

    /// A Help row waiting for the Settings sheet to finish closing before it opens.
    var queuedHelpOpen: (destination: OCLearnHelpDestination, sceneID: UUID?)? {
        didSet { if queuedHelpOpen != nil { voiceShortcutLaunch.userNavigated() } }
    }
    public func settings() { if canOpenSettings { present(.settings) } }
    func openDictationSettings() { present(.settings, settingsPage: .dictation) }

    /// Only a visible chat can navigate to Settings. Keep any side-by-side
    /// reader open, including when Connections still has to resolve the name.
    func openChatSettingsLink(_ url: URL, from thread: OCThread, room: OCWindowRoom? = nil) -> Bool {
        guard let destination = OCSettingsLink(url: url),
              let workspace, workspace.thread === thread || workspace.boardThread === thread,
              tab == .chat || tab == .tasks, !coversChat(in: room),
              canPresentPanel, link == nil, queuedPanel == nil else { return false }
        if case .page(.project(let route)) = destination {
            guard route.canOpen(in: thread.session),
                  route != .repositories || workspace.home != nil else { return false }
        }
        present(.settings, in: thread, settingsLink: destination)
        return sheet == .settings
    }
    public func newProject() { presentIfFree(.project) }
    public func newChannel() { presentIfFree(.newChannel) }
    public func terminal(in scene: UUID? = nil) {
        present(.terminal, room: scene.flatMap { windowRoom(in: $0) })
    }
    public func search() { present(.search) }

    /// The places the menu bar and keyboard can reach.
    public enum Place: String, CaseIterable, Identifiable {
        case chat = "Chat", tasks = "Tasks", make = "Artifacts", computer = "Computer"
        public var id: Self { self }
    }

    /// Connections has a search of its own on the same shortcut.
    public func canSearchChat(in scene: UUID? = nil) -> Bool {
        canNavigate && shownPane(in: scene.flatMap { windowRoom(in: $0) }) != .connections
    }
    public var canCreate: Bool { workspace != nil && !server.isSettingUp && sheet == nil }
    public var canNavigate: Bool { workspace?.thread != nil && sheet == nil }
    public var canToggleSidebar: Bool {
        guard let workspace, workspace.api.scopeID == server.api?.scopeID else { return false }
        return !server.isSettingUp && sheet == nil
    }
    private(set) var sidebarRequests = 0
    public func toggleSidebar() { if canToggleSidebar { sidebarRequests += 1 } }

    public func show(_ place: Place, in scene: UUID? = nil) {
        guard canNavigate else { return }
        let room = scene.flatMap { windowRoom(in: $0) }
        guard scene == nil || room != nil else { return }
        workspace?.saveDrafts()
        switch place {
        case .chat: choose(.chat, room: room)
        case .tasks: openTasks(room: room)
        case .make:
            keepReaderChat(nil, in: room)
            chooseTab(.make)
        case .computer:
            keepReaderChat(nil, in: room)
            chooseTab(.sessions)
        }
    }

    /// Moves through the channels in the order the sidebar lists them.
    public func changeChannel(by offset: Int, in scene: UUID? = nil) {
        guard canNavigate, let workspace else { return }
        let room = scene.flatMap { windowRoom(in: $0) }
        guard scene == nil || room != nil, windowPresentation(in: room) != nil else { return }
        let sections = OCSidebarSections(workspace.sessions)
        let rows = [sections.primary].compactMap { $0 } + sections.channels
        guard !rows.isEmpty else { return }
        let id = workspace.readerTaskVisit(in: scene)?.item.channel.id
            ?? workspace.readerChat(in: scene)?.id ?? workspace.selectedChannelID ?? workspace.activeID
        let current = rows.firstIndex { $0.id == id }
        let step = offset % rows.count
        let next = current.map { ($0 + step + rows.count) % rows.count } ?? 0
        guard rows[next].id != id else { return }
        if let room {
            chooseSession(rows[next], in: workspace, openingSettings: false,
                          keepsTasksOpen: visibleTab(in: room) == .tasks, split: room.split, room: room)
        } else { workspace.select(rows[next]) }
    }
    func checkpointDraftsForInactivity() {
        workspace?.saveDrafts()
        // A checkpoint belongs to its original draft path even after switching or disconnecting.
        OCDraftWriter.retryFailed()
    }

    func otherDraftSaveNotice(than chat: OCThread) -> String? {
        let profiles = OCDraftWriter.failedDraftProfiles(excluding: chat.draftFile)
        guard !profiles.isEmpty else { return nil }
        let names = profiles.map { profile in
            if profile == OCServerSelection.localID { return String(localized: "This Mac") }
            guard let origin = URL(string: profile), origin.host != nil else { return String(localized: "Another server") }
            return server.title(of: origin)
        }.sorted().formatted(.list(type: .and))
        if profiles.count == 1 { return String(localized: "This device couldn’t save an unsent draft on \(names).") }
        return String(localized: "This device couldn’t save unsent drafts on \(names).")
    }

    /// The built-in demo while it is open. The server, chats and settings here stay as they are behind it.
    private(set) var demo: OCDemo?
    /// What the menu bar and keyboard act on.
    public var front: OpenCodeApplication { demo?.app ?? self }

    func openDemo() {
        guard demo == nil, !server.isSettingUp else { return }
        voiceShortcutLaunch.userNavigated()
        if workspace?.voice != nil {
            workspace?.error = String(localized: "End live voice before you open the demo.")
            return
        }
        workspace?.saveDrafts()
        workspace?.replySpeech.stop()
        demo = makeDemo()
    }

    private func makeDemo() -> OCDemo? {
        OCDemo { [weak self] way in
            guard let self else { return }
            switch way {
            case .exit: closeDemo()
            case .connect: closeDemo(connecting: true)
            case .again:
                demo?.end()
                demo = makeDemo()
            }
        }
    }

    /// Newcomers go on to the screen that connects a computer. Everyone else is back in their chats.
    func closeDemo(connecting: Bool = false) {
        guard let open = demo else { return }
        demo = nil
        open.end()
        if learnSetupScreen == .tutorial {
            #if os(macOS)
            let page = OCLearnFlowDecision.resumedSetupPage(
                isMac: true, local: server.local, serversEmpty: server.servers.isEmpty,
                showsWelcome: server.showsWelcome, isSettingUp: server.isSettingUp)
            #else
            let page = "pair"
            #endif
            server.learn.update { $0.setupPage = page }
        } else if connecting, workspace != nil {
            present(.settings, settingsPage: .server)
        }
    }

    public func stop() {
        closeDemo()
        workspace?.saveDrafts(beforeClosing: true)
        if let reader = checkpointedReader, let owner = presentations.first(where: { $0.artifact === reader }) {
            checkpointArtifact(in: owner)
        }
        workspace?.finishArtifactCheckpoint()
        workspace?.saveSnapshot(waiting: true)
        OCDraftWriter.finishWrites()
        #if os(macOS)
        server.stopMac()
        #endif
    }
}

/// Pages that open beside the conversation, or in its place on a smaller screen.
enum OCPane {
    case terminal, connections

    init?(_ panel: OCPanel) {
        switch panel {
        case .terminal: self = .terminal
        case .connections: self = .connections
        default: return nil
        }
    }
}

enum OCPanel: String, Identifiable {
    case schedules, settings, setupChecklist, server, project, newChannel, channel, terminal, connections, files, commands, search, changes
    #if os(iOS)
    case notifications
    #endif
    var id: String { rawValue }
    var coversPhone: Bool { self == .connections || self == .setupChecklist }
    #if os(iOS)
    /// Panels a notification tap may close. The others can hold unsaved text.
    var yieldsToNotification: Bool {
        switch self {
        case .notifications, .search, .files, .changes: true
        case .settings, .setupChecklist, .schedules, .server, .project, .newChannel, .channel, .terminal, .connections, .commands: false
        }
    }
    #endif
    var usesSession: Bool {
        switch self {
        #if os(iOS)
        case .notifications: false
        #endif
        case .server, .settings, .setupChecklist, .project, .newChannel: false
        case .schedules, .channel, .terminal, .connections, .files, .commands, .search, .changes: true
        }
    }
}


#if os(iOS)
/// Notification actions and taps run at the root, so they keep working behind any sheet or tutorial.
private struct OCNotificationHost: ViewModifier {
    let app: OpenCodeApplication
    let sceneID: UUID

    func body(content: Content) -> some View {
        // The lifecycle lives in a hidden background so the root content keeps its identity
        // when the workspace appears or changes servers.
        content.background {
            if let workspace = app.workspace, workspace.api.scopeID == app.server.api?.scopeID {
                let room = app.windowRoom(in: sceneID)
                Color.clear
                    .frame(width: 0, height: 0)
                    .ocNotificationLifecycle(
                        api: workspace.api, isOnline: workspace.isOnline,
                        conversationID: workspace.thread != nil && (app.tab == .chat || app.tab == .tasks)
                            ? workspace.activeID : nil,
                        canOpen: room != nil && app.canOpenExternalDestination, connecting: app.server.loading,
                        connectionEnds: app.server.connectionEnds,
                        makeRoom: { if app.sheet?.yieldsToNotification == true { app.dismissPanel() } },
                        showApprovals: { workspace.show($0) },
                        followAnswer: { workspace.follow($0) },
                        openServer: { origin, tap in
                            guard let server = app.server.servers.first(where: {
                                (try? OCPushClient.origin(of: $0)) == origin
                            }) else { return false }
                            let current = workspace
                            // Connecting replaces this workspace, so it must outlive this view's task.
                            Task {
                                guard !app.server.loading, OCNotificationDelegate.isCurrentTap(tap) else { return }
                                app.cancelArtifactReturn()
                                guard await !app.server.connect(server),
                                      OCNotificationDelegate.failedServerSwitch(for: tap) else { return }
                                let message = app.server.error ?? String(localized: "Couldn’t reach that server to open this notification.")
                                if app.workspace === current { current.error = message }
                            }
                            return true
                        }
                    ) { sessionID, alert, decision in
                        guard app.windowRoom(in: sceneID) != nil,
                              app.workspace === workspace, app.canOpenExternalDestination,
                              app.server.api?.scopeID == workspace.api.scopeID,
                              // A decision alert needs only its native chat, not the general connection checks.
                              decision != nil || workspace.isOnline || workspace.sessions.contains(where: { $0.id == sessionID })
                        else { return .notReady }
                        if let alert {
                            // Like a widget's chat request, this keeps a split visit from bouncing to Tasks.
                            app.widgetChatRequest = .init(focus: nil, sceneID: sceneID)
                            let opened = await app.openVisitorAlert(alert, in: workspace, sceneID: sceneID)
                            guard opened, app.prepareExternalNavigation(in: workspace) else { return .notReady }
                            workspace.watch.bringToFront()
                            return .opened
                        }
                        app.cancelArtifactReturn()
                        if decision != nil {
                            guard await workspace.openForDecision(sessionID) else { return Task.isCancelled ? .notReady : .failed }
                        } else {
                            await workspace.open(sessionID, choosing: false)
                        }
                        guard !Task.isCancelled, app.workspace === workspace,
                              let room = app.windowRoom(in: sceneID), app.canOpenExternalDestination,
                              app.server.api?.scopeID == workspace.api.scopeID else { return .notReady }
                        guard workspace.activeID == sessionID else { return decision != nil && !workspace.isOnline ? .notReady : .failed }
                        guard app.prepareExternalNavigation(in: workspace) else { return .notReady }
                        workspace.watch.bringToFront()
                        // The chat may have been open already, behind a pane.
                        app.widgetChatRequest = .init(focus: nil, sceneID: sceneID)
                        app.keepReaderChat(nil, in: room)
                        app.paneFollowsChat(in: room)
                        app.closeArtifact(in: room)
                        app.uncoverChat(in: room)
                        app.tab = .chat
                        return .opened
                    }
            }
        }
    }
}
#endif

#if os(iOS)
/// Hands the Watch the current server's origin whenever the iPhone has one, so a link
/// saved before origins were carried learns it without linking again.
private struct OCWatchOriginPublisher: ViewModifier {
    let app: OpenCodeApplication
    @Environment(\.scenePhase) private var phase

    private struct Moment: Hashable {
        let scope: UUID?
        let online: Bool
        let active: Bool
    }

    func body(content: Content) -> some View {
        let moment = Moment(scope: app.server.api?.scopeID, online: app.workspace?.isOnline == true, active: phase == .active)
        content.task(id: moment) {
            guard moment.online, moment.active, let api = app.server.api else { return }
            await OCWatchHost.shared.publishOrigin(using: api)
        }
    }
}
#endif

public struct UnboundRoot: View {
    @Bindable private var app: OpenCodeApplication
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase
    @State private var sceneID = UUID()
    @State private var presentation = OCWindowPresentation()
    @State private var showNotificationsAfterRestore = false
    @State private var learnHelpOpen = false
    @State private var pendingLearnHelp: OCLearnHelpDestination?
    @State private var learnHelpSample = false
    @State private var sampleConnectPending = false
    #if os(macOS)
    @State private var choosesComputer = false
    #else
    @Environment(\.horizontalSizeClass) private var width
    @State private var homeWidgetLaunch: OCHomeWidgetLaunch?
    @State private var watchKeyboardVisible = false
    #endif
    @AppStorage("duet.visualTheme") private var theme: DuetVisualTheme = .unbound
    @AppStorage("unbound.appearance") private var appearance = 0
    private var forcedScheme: ColorScheme? {
        switch app.demo?.appearance ?? appearance {
        case 0: nil
        case 2: .dark
        default: .light
        }
    }
    private var palette: DuetPalette {
        .resolved(for: forcedScheme ?? scheme, theme:theme)
    }

    private struct EventReader: Equatable {
        let scope: UUID
        let generation: UInt64
    }

    private var eventReader: EventReader? {
        guard !previewRequested, let workspace = app.workspace, workspace.api.scopeID == app.server.api?.scopeID,
              let generation = workspace.eventReaderID(sceneOutsideBackground: phase != .background) else { return nil }
        return .init(scope: workspace.api.scopeID, generation: generation)
    }

    private var displayedSheet: Binding<OCPanel?> {
        Binding(get: {
            #if os(iOS)
            if app.sheet?.coversPhone == true { return nil }
            #endif
            return app.sheet
        }, set: { value in
            #if os(iOS)
            if value == nil && app.sheet?.coversPhone == true { return }
            #endif
            if let value { app.present(value) } else { app.dismissPanel() }
        })
    }

    #if os(iOS)
    private var displayedCover: Binding<OCPanel?> {
        Binding(get: { app.sheet?.coversPhone == true ? app.sheet : nil },
                set: { if $0 == nil && app.sheet?.coversPhone == true { app.dismissPanel() } })
    }
    #endif

    public init(app: OpenCodeApplication) {
        self.app = app
        #if os(iOS)
        OCOpenMenu.staysStill
        #endif
    }

    private var serverChoice: some View {
        OCServerView(selection:app.server, connecting:app.link)
            .id(app.linkRevision)
    }

    /// The first-run tutorial replaces the normal app only when the single
    /// setup rule says so.
    private var learnActive: Bool {
        app.learnSetupScreen == .tutorial
    }

    @ViewBuilder private func learnCoach(_ workspace: OCWorkspace) -> some View {
        let learn = app.server.learn
        if learn.active, learn.progress.phase == .firstReply,
           let messageID = learn.progress.firstMessageID, let thread = workspace.thread,
           OCLearnCatalog.hasReply(in: thread.rows, after: messageID) {
            OCLearnCoachBanner(
                onGoals: { learn.update { $0.phase = .goals } },
                onPause: { learn.pause(label: String(localized: "Your first reply")) },
                onHelp: { learnHelpOpen = true })
        }
    }

    @ViewBuilder private func learnOverlay(_ workspace: OCWorkspace) -> some View {
        let learn = app.server.learn
        if learn.active,
           learn.progress.phase == .goals || learn.progress.phase == .guide || learn.progress.phase == .done {
            OCLearnGuidesFlow(app: app, visit: learn, workspace: workspace)
        }
    }

    private func runPendingLearnHelp() {
        guard let destination = pendingLearnHelp else { return }
        pendingLearnHelp = nil
        let learn = app.server.learn
        switch destination {
        case .sample:
            app.openDemo()
        default:
            OCLearnHelpRouter.open(destination, app: app, workspace: app.workspace, visit: learn, room: app.windowRoom(in: sceneID), choosing: false)
        }
    }

    private func sampleConnectFromHelp() {
        let learn = app.server.learn
        if OCLearnHelpRouter.sampleConnectResumesSetup(learn) {
            #if os(macOS)
            let fallback = OCLearnFlowDecision.resumedSetupPage(
                isMac: true, local: app.server.local, serversEmpty: app.server.servers.isEmpty,
                showsWelcome: app.server.showsWelcome, isSettingUp: app.server.isSettingUp)
            #else
            let fallback = "pair"
            #endif
            let connected = app.workspace.map {
                $0.isOnline && $0.hasDirectorySnapshot && (app.server.local || !($0.home ?? "").isEmpty)
            } ?? false
            let page = OCLearnFlowDecision.sampleConnectPage(
                remembered: learn.progress.setupPage, hasConnection: connected, fallback: fallback)
            learn.update {
                $0.paused = false
                $0.pausedPage = nil
                $0.pausedLabel = nil
                $0.setupPage = page
            }
        } else {
            sampleConnectPending = true
        }
        learnHelpSample = false
    }

    private func runPendingSampleConnect() {
        guard sampleConnectPending else { return }
        sampleConnectPending = false
        OCLearnHelpRouter.open(.settings(.server), app: app, workspace: app.workspace, visit: app.server.learn,
                               room: app.windowRoom(in: sceneID))
    }

    private var previewRequested: Bool {
        #if DEBUG
        OCLearnPreviewHost.isRequested
        #else
        false
        #endif
    }

    public var body: some View {
        Group {
            if previewRequested {
                #if DEBUG
                OCLearnPreviewHost()
                #endif
            } else if let demo = app.demo {
                OCDemoRoot(demo: demo, sceneID: sceneID).id(demo.id)
            } else if app.server.opening && app.incomingLink == nil {
                UnboundEmblemMedallion(size:70)
                    .frame(maxWidth:.infinity, maxHeight:.infinity)
                    .background(palette.background.ignoresSafeArea())
                    .accessibilityElement(children:.ignore).accessibilityLabel("Opening Unbound")
            } else if learnActive {
                OCLearnFlow(app: app, visit: app.server.learn)
                    .id(app.server.learn.replayID)
            } else if let workspace = app.workspace, workspace.api.scopeID == app.server.api?.scopeID,
               app.server.isSettingUp {
                #if os(macOS)
                OCWelcomeSignIn(selection: app.server, workspace: workspace) {
                    choosesComputer = true
                    app.server.disconnect()
                }
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if app.server.learn.canResume {
                            OCLearnLinkButton(String(localized: "Help"), identifier: "learn.pausedHelp") {
                                learnHelpOpen = true
                            }
                            .background(palette.background)
                        }
                    }
                    .sheet(item: displayedSheet, onDismiss: { app.panelClosed(in: workspace.api.scopeID) }) { panel in
                        OCPanelView(app: app, workspace: workspace, panel: panel)
                            .preferredColorScheme(forcedScheme)
                    }
                    .environment(workspace.catalogs)
                    .id(workspace.api.scopeID)
                #endif
            } else if let workspace = app.workspace, workspace.api.scopeID == app.server.api?.scopeID {
                let snooze = phase == .active && workspace.isOnline ? workspace.suggestions.nextSnooze : nil
                let room = app.windowRoom(in: sceneID)
                let readerCovers = presentation.artifact != nil && room?.hasSideRoom == false
                let restoreReader = phase == .active && workspace.hasDirectorySnapshot && room != nil
                    && app.voiceShortcutLaunch.deferredArtifactRequest(for: workspace.profile) == nil
                OCWorkbench(app: app, workspace: workspace, sceneID: sceneID, presentation: presentation)
                    .environment(\.ocDecisionApp, app)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if !readerCovers { learnCoach(workspace) }
                    }
                    .overlay {
                        if !readerCovers { learnOverlay(workspace) }
                    }
                    .modifier(OCWorkspaceTaskReader(workspace: workspace))
                    .task(id: snooze) {
                        guard let snooze else { return }
                        await workspace.suggestions.finishSnoozes(at: snooze, in: workspace)
                    }
                    .task(id: restoreReader) {
                        if restoreReader, let room { await app.restoreArtifact(in: workspace, room: room) }
                    }
                    .sheet(item:displayedSheet, onDismiss:{ app.panelClosed(in:workspace.api.scopeID) }) { panel in
                        OCPanelView(app:app, workspace:workspace, panel:panel)
                            .environment(\.ocWindowRoom, app.windowRoom(in: sceneID))
                            .id(panel.usesSession ? app.sheetThread?.id ?? workspace.activeID : nil)
                            #if os(iOS)
                            .modifier(OCSettingsSheetSize(wide: panel == .settings))
                            .modifier(OCSheetEdge(floats: width == .regular))
                            #endif
                            .preferredColorScheme(forcedScheme)
                    }
                    .alert(presentation.visitorNotice?.title ?? "", isPresented: Binding {
                        presentation.visitorNotice != nil
                    } set: { if !$0 { presentation.visitorNotice = nil } }, presenting: presentation.visitorNotice) { _ in
                        Button("OK") {}
                    } message: { notice in
                        // A visitor's words are shown as written, never as markup.
                        if let message = notice.message { Text(verbatim: message) }
                    }
                    #if os(iOS)
                    .fullScreenCover(item: displayedCover, onDismiss: { app.panelClosed(in:workspace.api.scopeID) }) { panel in
                        OCPanelView(app: app, workspace: workspace, panel: panel)
                            .environment(\.ocWindowRoom, app.windowRoom(in: sceneID))
                            .id(panel.usesSession ? workspace.activeID : nil)
                            .preferredColorScheme(forcedScheme)
                    }
                    #endif
                    .environment(workspace.catalogs)
                    .environment(\.ocPullRequests, workspace.pullRequests)
                    .environment(workspace)
                    .modifier(OCNoticesCoveredWindow())
                    .id(workspace.api.scopeID)
            } else {
                Group {
                    #if os(macOS)
                    if app.showsMacWelcome(choosesComputer: choosesComputer) {
                        OCWelcome(selection: app.server) { choosesComputer = true }
                    } else {
                        serverChoice
                    }
                    #else
                    serverChoice
                    #endif
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if app.server.learn.canResume, app.incomingLink == nil, app.link == nil {
                        OCLearnLinkButton(String(localized: "Help"), identifier: "learn.offlineHelp") {
                            learnHelpOpen = true
                        }
                        .background(palette.background)
                    }
                }
            }
        }
        #if os(iOS)
        .modifier(OCNotificationHost(app: app, sceneID: sceneID))
        #endif
        .focusedSceneValue(\.ocNavigationScene, sceneID)
        .environment(\.ocWindowRoom, app.windowRoom(in: sceneID))
        .tint(palette.accentInk)
        .environment(\.duetPalette, palette)
        .environment(\.colorScheme, forcedScheme ?? scheme)
        .preferredColorScheme(forcedScheme)
        .sheet(isPresented: $learnHelpOpen, onDismiss: { runPendingLearnHelp() }) {
            OCLearnHelpSheet(app: app, workspace: app.workspace, visit: app.server.learn, onOpen: { destination in
                app.voiceShortcutLaunch.userNavigated()
                pendingLearnHelp = destination
                learnHelpOpen = false
            }, onClose: {
                learnHelpOpen = false
            })
            .environment(\.duetPalette, palette)
        }
        .sheet(isPresented: $learnHelpSample, onDismiss: { runPendingSampleConnect() }) {
            OCLearnHelpSamplePage(visit: app.server.learn, onConnect: sampleConnectFromHelp, onClose: {
                learnHelpSample = false
            })
            .environment(\.duetPalette, palette)
        }
        .onChange(of: learnHelpOpen || learnHelpSample || pendingLearnHelp != nil || sampleConnectPending, initial: true) { _, open in
            app.setLearnSheetOpen(open, by: sceneID)
        }
        // First-run setup, Welcome and the workbench are the same app scene.
        .onChange(of: phase, initial: true) { _, phase in
            if !previewRequested { app.scenePhase(sceneID, phase) }
        }
        .onChange(of: eventReader, initial: true) { _, reader in
            guard let reader, let workspace = app.workspace, workspace.api.scopeID == reader.scope else { return }
            workspace.startEventReader()
        }
        #if os(iOS)
        .modifier(OCHomeWidgetNavigation(app: app, launch: $homeWidgetLaunch, sceneID: sceneID))
        .modifier(OCWatchOriginPublisher(app: app))
        // Observe before the workbench mounts, and only release its keyboard
        // tuck once the keyboard has actually left the screen.
        .environment(\.ocWatchKeyboardVisible, watchKeyboardVisible)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            watchKeyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in
            watchKeyboardVisible = false
        }
        #endif
        .onChange(of: app.server.api?.scopeID, initial:true) { _, _ in
            app.synchronizeWorkspace(api: app.server.api, profile: app.server.selectedKey,
                                     restoredScope: app.server.restoredScope,
                                     snapshot: app.server.takeLaunchSnapshot())
            #if os(iOS)
            if showNotificationsAfterRestore, let workspace = app.workspace {
                showNotificationsAfterRestore = false
                if app.prepareExternalNavigation(in: workspace) { app.present(.notifications, choosing: false) }
            }
            #endif
        }
        .onChange(of: phase == .active && app.canOfferSetupChecklist, initial: true) { _, offer in
            if offer && !learnActive && app.server.learn.progress.finished { app.present(.setupChecklist, choosing: false) }
        }
        .task { await app.restoreServer() }
        .task(id: app.learnSetupScreen) {
            if !previewRequested { app.settleLearnSetup() }
        }
        // Started while the device was locked, the app opens its server once it can.
        .onChange(of: phase) { _, phase in
            if phase == .active { Task { await app.restoreServer() } }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            Task { await app.restoreServer() }
        }
        #endif
        .onOpenURL { url in
            #if os(iOS)
            if url.scheme == "unbound", url.host == "home-widget" {
                guard OCCompanionFeatures.included else { return }
                guard let route = OCHomeWidgetRoute(url: url) else { return }
                app.voiceShortcutLaunch.userNavigated()
                homeWidgetLaunch = OCHomeWidgetLaunch(route: route)
                return
            }
            if url.scheme == "unbound", url.host == "microphone" {
                if app.workspace?.api.scopeID == app.server.api?.scopeID,
                   url.path.isEmpty, url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
                   let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                   query.count == 1, query[0].name == "activity", let id = query[0].value {
                    app.openMicrophoneActivity(id, room: app.windowRoom(in: sceneID))
                }
                return
            }
            // Navigation only. Enrollment always requires the button in Settings.
            if url.absoluteString == "unbound://settings/notifications" {
                guard app.canOpenExternalDestination else { return }
                app.voiceShortcutLaunch.userNavigated()
                if let workspace = app.workspace {
                    guard app.prepareExternalNavigation(in: workspace) else { return }
                    app.closeArtifact(in: app.windowRoom(in: sceneID))
                    app.present(.notifications, choosing: false)
                } else { showNotificationsAfterRestore = true }
                return
            }
            #endif
            // Every other Settings link is handled inside chat, never from another app.
            if OCSettingsLink.isSettingsURL(url) { return }
            if app.openPairingLink(url, room: app.windowRoom(in: sceneID)) { showNotificationsAfterRestore = false }
        }
        .onDisappear {
            app.setLearnSheetOpen(false, by: sceneID)
            app.sceneClosed(sceneID)
        }
    }
}

/// How far the drawer is pulled out, from 0 to 1. Nothing while no finger holds it.
@Observable @MainActor
final class OCDrawerPull {
    static let commitProgress: CGFloat = 0.5
    var open: CGFloat?
    #if os(iOS)
    @ObservationIgnored var didSignalOpen = false
    #endif

    func settlesOpen(startedOpen: Bool, projectedDistance: CGFloat?, width: CGFloat) -> Bool {
        // Only a release can commit. UIKit sends no projection when it cancels a drag.
        guard let projectedDistance, open != nil else { return startedOpen }
        return (startedOpen ? 1 : 0) + projectedDistance / width > Self.commitProgress
    }
}

private struct OCDrawerShift: ViewModifier {
    let pull: OCDrawerPull
    let width: CGFloat
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        let progress = pull.open ?? 1
        #if os(iOS)
        content
            .offset(x: reduceMotion ? 0 : (progress - 1) * width)
            .opacity(reduceMotion ? progress : 1)
        #else
        content.offset(x: (progress - 1) * width)
        #endif
    }
}

#if os(iOS)
extension EnvironmentValues {
    @Entry var ocWorkbenchKeyboardTarget: UIView?
}

/// Reports the window of this mounted workbench, not whichever scene currently has the keys.
private struct OCWorkbenchKeyboardTarget: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView {
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

@Observable @MainActor private final class OCArtifactPull {
    var distance: CGFloat = 0
    var reader: UUID?
    var layer: UUID?

    func clear() {
        distance = 0
        reader = nil
        layer = nil
    }
}

private struct OCArtifactPullOffset: ViewModifier {
    let pull: OCArtifactPull
    let active: Bool

    func body(content: Content) -> some View {
        content.offset(x: active ? pull.distance : 0)
    }
}

/// Pulls the sidebar out from the leading edge, and pushes it back from anywhere. A SwiftUI drag leaves the button
/// under the finger pressed, so lifting the finger would also open that row or picture. This one takes the touch away
/// from it once the swipe begins.
private struct OCDrawerSwipe: UIGestureRecognizerRepresentable {
    let isOpen: Bool
    var yieldsToHorizontalContent = false
    let canBegin: () -> Bool
    let moved: (CGFloat) -> Void
    /// How far the finger was going, or nothing when the system took the touch away.
    let ended: (CGFloat?) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isOpen = false
        var yieldsToHorizontalContent = false
        weak var page: OCPageView?
        var canBegin: () -> Bool = { false }

        // While the sidebar is closed, touches that start elsewhere are never held up here.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard (isOpen || (0...OCDrawerEdge.width).contains(touch.location(in: touch.window).x)),
                  canBegin() else { return false }
            guard yieldsToHorizontalContent else { return true }
            page = nil
            var view = touch.view
            while let touched = view {
                if let scroll = touched as? UIScrollView, scroll.isScrollEnabled,
                   scroll.contentSize.width + scroll.adjustedContentInset.left + scroll.adjustedContentInset.right
                        > scroll.bounds.width + 1 {
                    return false
                }
                if let web = touched as? OCPageView {
                    page = web
                    web.edgeTouchMovesSideways = nil
                }
                view = touched.superview
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? OCWindowPan else { return false }
            if yieldsToHorizontalContent, let page, page.edgeTouchMovesSideways != false { return false }
            let distance = pan.displacement
            return (isOpen ? -distance.x : distance.x) > 1.8 * abs(distance.y) && canBegin()
        }
    }

    /// The button's own gesture can recognize in the same instant and would otherwise stop the swipe from starting.
    private final class Pan: OCWindowPan {
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = Pan()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        configure(context.coordinator)
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        configure(context.coordinator)
    }

    private func configure(_ coordinator: Coordinator) {
        coordinator.isOpen = isOpen
        coordinator.yieldsToHorizontalContent = yieldsToHorizontalContent
        coordinator.canBegin = canBegin
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        guard let pan = pan as? OCWindowPan else { return }
        let distance = pan.displacement.x
        switch pan.state {
        case .began, .changed: moved(distance)
        case .ended: ended(distance + pan.velocity(in: pan.view?.window).x * 0.2)
        case .cancelled, .failed: ended(nil)
        default: break
        }
    }
}
#endif

private struct OCDrawerDim: ViewModifier {
    let pull: OCDrawerPull

    func body(content: Content) -> some View {
        content.opacity(pull.open ?? 1)
    }
}

/// The dock in the status column. On a closed iPhone Duo the front camera sits in that column's lower corner.
private struct OCColumnDock: View {
    @Binding var selection: DuetTab
    let badge: (DuetTab) -> Int
    /// How far below the content the dock reaches where nothing is in its way.
    let drop: CGFloat
    /// The conversation whose overlay must keep clear of these buttons and the camera.
    let chat: String

    var body: some View {
        GeometryReader { column in
            let limit = camera(in: column)
            let regions = occlusions(in: column)
            DuetVerticalFloatingDock(selection: $selection, badge: badge, compact: limit != nil)
                .ocWatchBounds(.rail, in: chat, when: !chat.isEmpty)
                .frame(width: column.size.width, height: column.size.height, alignment: .bottom)
                .offset(y: limit.map { $0 - column.size.height } ?? drop)
                .overlay(alignment: .topLeading) {
                    ForEach(Array(regions.enumerated()), id: \.offset) { _, frame in
                        Color.clear
                            .frame(width: frame.width, height: frame.height)
                            .ocWatchBounds(.occlusion, in: chat, when: !chat.isEmpty)
                            .position(x: frame.midX, y: frame.midY)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
        }
    }

    private func occlusions(in column: GeometryProxy) -> [CGRect] {
        #if os(iOS)
        guard #available(iOS 27.1, *) else { return [] }
        return column.reservedRegions(kind: .occlusion).map(\.frame)
        #else
        return []
        #endif
    }

    /// Where the camera begins, when it is low enough to meet the dock.
    private func camera(in column: GeometryProxy) -> CGFloat? {
        #if os(iOS)
        guard #available(iOS 27.1, *) else { return nil }
        return column.reservedRegions(kind: .occlusion).map(\.frame.minY).filter { $0 > column.size.height / 2 }.min()
        #else
        nil
        #endif
    }
}

private struct OCWorkbenchProposalNotice: ViewModifier {
    let proposals: OCProposalController
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(OCInlineRequestIDs.self, alignment: .top) { requests in
                if requests.isEmpty, let notice = proposals.notice {
                    Label(notice, systemImage: "checkmark.circle")
                        .foregroundStyle(palette.ink)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.top, 68).padding(.horizontal)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("proposal.notice")
                }
            }
            .task(id: proposals.notice) {
                guard proposals.notice != nil else { return }
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { proposals.clearNotice() }
            }
    }
}

struct OCWorkbench: View {

    let app: OpenCodeApplication
    @Bindable var workspace: OCWorkspace
    var sceneID: UUID? = nil
    @State private var presentation: OCWindowPresentation
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.scenePhase) private var phase
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var keyboardTarget = UIView()
    @State private var artifactPull = OCArtifactPull()
    @State private var swipingArtifact = false
    private var compactHeight: Bool { verticalSize == .compact }
    #else
    private let compactHeight = false
    @State private var macLasso = OCMacLasso()
    #endif
    @AppStorage("unbound.tablet.taskPanel") private var showsTasks = true
    @AppStorage("unbound.appearance") private var appearance = 0
    private var forcedScheme: ColorScheme? { appearance == 0 ? nil : appearance == 2 ? .dark : .light }
    private var visibleTab: DuetTab { app.visibleTab(in: windowRoom) }
    private var readerChat: OCThread? { workspace.readerChat(in: sceneID) }
    private var thread: OCThread? { readerChat ?? workspace.thread }
    private var visit: OCWorkspace.TaskVisit? {
        readerChat == nil ? workspace.taskVisit : workspace.readerTaskVisit(in: sceneID)
    }
    private var boardThread: OCThread? { visit?.origin ?? thread }

    private var tablet: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    @State private var collapsed = false
    /// The task panel was open before a visit to Make or Computer.
    @State private var tasksBehindVisit = false
    @State private var drawer = false
    /// Follows a finger that is pulling the drawer. Only the drawer itself reads how far.
    @State private var pull = OCDrawerPull()
    @State private var pulling = false
    @GestureState private var touching = false
    @State private var editorFocused = false
    /// The keyboard belongs to a task's chat on the right, beside the list of tasks or the main conversation.
    @State private var typesBeside = false
    @State private var windowRoom: OCWindowRoom?
    @Environment(\.ocDemo) private var demo
    /// How wide the owner made an open artifact, or zero.
    @AppStorage("unbound.artifacts.width") private var artifactWidth = 0.0
    init(app: OpenCodeApplication, workspace: OCWorkspace, sceneID: UUID? = nil,
         presentation: OCWindowPresentation? = nil) {
        self.app = app
        self.workspace = workspace
        self.sceneID = sceneID
        _presentation = State(initialValue: presentation
            ?? app.windowPresentation(in: sceneID.flatMap { app.windowRoom(in: $0) })
            ?? OCWindowPresentation())
    }

    private var animation: Animation? { reduceMotion ? nil : .snappy(duration:0.22) }

    var body: some View {
        GeometryReader { geo in
            // An open Duo reserves a status column outside the usable content width.
            // Put the dock there so the keyboard and tabs never squeeze the transcript.
            let sideStatus = geo.safeAreaInsets.trailing >= 64
            // Closed and held sideways, the same iPhone has that column too, but only about 600 points beside it.
            let wide = OCSidePane.isWide(geo.size.width, sideStatus: sideStatus, largeText: size.isAccessibilitySize)
            let split = !sideStatus && geo.size.width >= (size.isAccessibilitySize ? 1160 : 870) &&
                !compactHeight
            let paneRoom = split && geo.size.width >= 900 && thread != nil
            let inChat = thread != nil && (visibleTab == .chat || visibleTab == .tasks)
            #if os(iOS)
            let compactChatEditing = OCChatEditingLayout.usesCompactChrome(
                phone: UIDevice.current.userInterfaceIdiom == .phone, compactHeight: compactHeight,
                focused: editorFocused && inChat && (visibleTab == .chat || visit != nil),
                room: geo.size.height)
            #else
            let compactChatEditing = false
            #endif
            // The acting scene supplies room and owns what is open within it.
            let sideRoom = OCSidePane.hasRoom(geo.size.width, sideStatus: sideStatus, isLow: compactHeight, largeText: size.isAccessibilitySize)
            let room = OCWindowRoom(hasSideRoom: sideRoom, hasPaneRoom: paneRoom, split: split, sceneID: sceneID)
            let shownPane = app.shownPane(in: room)
            let openPane = paneRoom ? shownPane : nil
            let cover = !paneRoom && inChat ? shownPane : nil
            let reader = presentation.artifact
            let showsArtifact = reader != nil
            let compactArtifact = showsArtifact && !sideRoom
            let artifactBeside = sideRoom && showsArtifact
            let artifactFills = showsArtifact && (!sideRoom || reader?.expanded == true)
            let paneBeside = openPane != nil || artifactBeside
            let paneWidth = artifactBeside
                ? OCSidePane.readerWidth(artifactWidth, in: geo.size.width, sideStatus: sideStatus, tablet: tablet)
                : OCSidePane.usual(in: geo.size.width)
            // The artifact takes the right half of an open Duo, so the list or the task's chat gets the whole left one.
            let showProgress = sideStatus && wide && visibleTab == .tasks && !artifactBeside
            // The upright dock would be under the artifact. The one below the chat takes over.
            let rail = !split && (sideStatus || !artifactBeside) && (wide || (geo.safeAreaInsets.trailing >= 40 && geo.size.height >= 350))
            let insideTask = visit != nil && (visibleTab == .chat || visibleTab == .tasks)
            // A task that is the conversation itself has nothing to stand beside.
            let taskBeside = insideTask && sideRoom && visit?.isOwnChat != true && (visibleTab == .chat || split)
            let besideChat = split && visibleTab == .tasks && thread != nil && !paneBeside && !taskBeside &&
                !app.showsTaskListWithoutChat
            let onTaskPage = visibleTab == .tasks && app.taskPage != nil && !showProgress
            // The keyboard leaves no room beside it, so the dock steps aside while writing on an open Duo.
            let showRail = rail && !artifactFills && (!insideTask || showProgress || taskBeside) && !onTaskPage && cover == nil && thread != nil &&
                !((editorFocused || typesBeside) && (sideStatus || geo.size.height < 360))
            let showDock = thread != nil && !insideTask && !onTaskPage && cover == nil && !split && !rail && !editorFocused
            let panelWidth = min(410, max(size.isAccessibilitySize ? 380 : 320, (geo.size.width * 0.262).rounded()))
            let sidebarWidth = sideStatus ? min(326, max(218, (geo.size.width * 0.37).rounded()))
                                          : Self.sidebarWidth(in: geo.size.width)
            // On an open Duo a task opens beside the list, and the two of them need the sidebar's place.
            // The list alone leaves the sidebar where it is.
            let taskBesideList = showProgress && (app.taskPage != nil || insideTask)
            let takesRight = paneBeside || (split && taskBeside)
            // Beside its conversation, only a large window keeps the sidebar too.
            // On a short phone, give the reply all the width while the keyboard is open.
            // The channel drawer is still available, and the saved sidebar choice stays put.
            let canShowSidebarBeside = wide && !taskBesideList && (split || !taskBeside) &&
                (!besideChat || geo.size.width >= (size.isAccessibilitySize ? 1290 : 1030)) &&
                (!takesRight || geo.size.width - sidebarWidth - paneWidth >= 400)
            let tuckedSidebar = canShowSidebarBeside && compactChatEditing
            let fitsSidebar = canShowSidebarBeside && !tuckedSidebar
            let visible = fitsSidebar && !collapsed
            let chatDockEdges = (visible || (showProgress && insideTask) ? HorizontalEdge.Set.leading : [])
                .union(paneBeside || taskBeside || (besideChat && boardThread != nil) ? .trailing : [])
            let drawerWidth = min(352, geo.size.width * 0.88)
            let workbench = ZStack(alignment:.leading) {
                let columns = HStack(spacing:0) {
                    if visible {
                        sidebarBeside(split: split)
                            .frame(width:sidebarWidth)
                            .transition(.move(edge:.leading))
                        divider
                    }
                    VStack(spacing:0) {
                        detail(wide:fitsSidebar, showMenu:!visible, tuckedSidebar: tuckedSidebar,
                               split:split, progressSplit: showProgress,
                               taskBeside: taskBeside, taskWidth: split || artifactBeside ? paneWidth : nil,
                               taskCovered: paneBeside, cover: cover, hasTasksDock: showRail || showDock)
                            .frame(maxWidth:.infinity,maxHeight:.infinity)
                        // Chats and the task list show it above their message box.
                        // A task's own page and an empty chat have no message box to end live voice or dictation from.
                        if visibleTab == .make || visibleTab == .sessions || cover != nil ||
                            ((workspace.voice != nil || workspace.spokenDraft != nil) && (thread == nil || (onTaskPage && !insideTask && !split))) {
                            OCMicrophoneBar(workspace: workspace,
                                            openDraft: { app.openSpokenDraft(split: split, room: room) },
                                            openVoice: { app.openVoice(split: split, room: room) },
                                            openConnections: { app.openConnections(in: windowRoom) })
                                .padding(.horizontal, 14).padding(.vertical, 8).frame(maxWidth: 760)
                        }
                        if showDock {
                            DuetFloatingTabBar(selection:dockSelection,badge:badge)
                                .frame(maxWidth:530)
                                .ocWatchBounds(.dock, in: thread?.id ?? "", when: thread?.id != nil)
                        }
                    }
                    if besideChat, let thread = boardThread {
                        divider
                        NavigationStack {
                            OCProjectWork(workspace: workspace, thread: thread, panel: true,
                                          page: Bindable(app).taskPage, requests: app.taskRequests, listReturns: app.taskListReturns,
                                          widgetActivityVisit: app.widgetActivityVisit,
                                          onSettings: { app.presentBoardSettings() }, onClose: { closeTasks(split: true) },
                                          onOpenThread: {}, onOpenArtifact: { app.open(.artifact($0), room: windowRoom, from: thread) }, editorFocused: $editorFocused)
                        }
                        // Follow a child into chat without losing this channel’s
                        // search, preview, or selected grouping in the task pane.
                        .id(thread.id)
                        .frame(width: panelWidth, alignment: .leading)
                        .transition(.move(edge: .trailing))
                        .accessibilityIdentifier("tasks.panel")
                    }
                    // Over an open task, a pane has its place already.
                    if paneBeside && !taskBeside { Color.clear.frame(width: paneWidth) }
                    if showRail && !sideStatus {
                        VStack {
                            Spacer()
                            DuetVerticalFloatingDock(selection:dockSelection,badge:badge)
                                .padding(.bottom,14).padding(.trailing,12)
                                .ocWatchBounds(.rail, in: thread?.id ?? "", when: thread?.id != nil)
                        }
                    }
                }
                let overlays = columns
                .environment(\.ocCovered, artifactFills || (drawer || pulling) && !fitsSidebar)
                .environment(\.ocUnderArtifact, artifactFills)
                #if os(iOS)
                .ocGrowArea(presentation.artifactFrames)
                #endif
                .ocCoversQuestionEditors(artifactFills || app.sheet != nil ||
                                         (openPane != nil && presentation.paneExpanded && presentation.paneThread(in: workspace) != nil))
                .accessibilityHidden(artifactFills)
                .allowsHitTesting(!artifactFills)
                .overlay(alignment: .trailing) {
                    if let openPane, let thread = presentation.paneThread(in: workspace) {
                        // An overlay can grow over the conversation without laying out its transcript again.
                        HStack(spacing: 0) {
                            divider
                            paneContent(openPane, thread: thread, expanded: Bindable(presentation).paneExpanded)
                        }
                        .frame(width: presentation.paneExpanded ? geo.size.width - (visible ? sidebarWidth + 0.65 : 0) : paneWidth)
                        .background(palette.background.ignoresSafeArea())
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier(openPane == .terminal ? "terminal.panel" : "connections.panel")
                        .transition(.move(edge: .trailing))
                    } else if let reader {
                        // One mounted reader: filling the window must not end its editors, playback or WebKit.
                        OCOpenedItem(app: app, workspace: workspace, opening: reader, beside: sideRoom)
                            .id(reader.id)
                            .modifier(OCDemoMarked(isShown: artifactFills))
                            .environment(\.ocWindowRoom, room)
                            .environment(\.ocArtifactToolbarInHeader,
                                          sideStatus && !tablet && !artifactFills && visibleTab == .chat && cover == nil)
                            .modifier(OCArtifactPanel(width: paneWidth, window: geo.size.width, fills: artifactFills,
                                                      chosen: $artifactWidth))
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("artifact.panel")
                            .accessibilityAddTraits(artifactFills ? .isModal : [])
                            .accessibilityAction(.escape) { if artifactFills { app.leaveArtifact(in: room) } }
                            #if os(iOS)
                            .modifier(OCArtifactPullOffset(pull: artifactPull, active: compactArtifact && !reduceMotion))
                            .onAppear {
                                if compactArtifact, UIAccessibility.isVoiceOverRunning {
                                    UIAccessibility.post(notification: .screenChanged, argument: nil)
                                }
                            }
                            .transition(artifactTransition(reader, compact: compactArtifact,
                                size: .init(width: artifactFills ? geo.size.width : paneWidth, height: geo.size.height)))
                            #else
                            .transition(.move(edge: .trailing))
                            #endif
                    }
                }
                overlays
                .animation(animation, value: presentation.pane)
                .animation(animation, value: presentation.paneExpanded)
                .animation(animation, value: showsArtifact)
                .animation(animation, value: reader?.expanded)
                .animation(animation, value: taskBeside)
                #if os(iOS)
                .onChange(of: compactArtifact, initial: true) { _, compact in
                    if !compact {
                        artifactPull.clear()
                        swipingArtifact = false
                    }
                }
                .onChange(of: geo.size) { _, _ in
                    presentation.artifact?.growFrom = nil
                }
                .environment(\.ocArtifactGrowFrames, presentation.artifactFrames)
                #endif
                .onChange(of: room, initial: true) { _, room in
                    windowRoom = room
                    if let sceneID { app.updateWindowRoom(room, for: sceneID, presentation: presentation) }
                }
                .onChange(of: taskBeside, initial: true) { _, beside in
                    app.showTaskOrigin(beside, in: sceneID, workspace: workspace)
                }
                .onChange(of: app.taskRequests) { _, _ in if tablet && split { showsTasks = true } }
                .onChange(of: cover) { _, cover in
                    guard cover != nil else { return }
                    editorFocused = false
                    typesBeside = false
                }
                .overlay(alignment: .trailing) {
                    if showRail && sideStatus {
                        OCColumnDock(selection: dockSelection, badge: badge, drop: min(14, geo.safeAreaInsets.bottom - 21),
                                     chat: thread?.id ?? "")
                            .frame(width: geo.safeAreaInsets.trailing)
                            .offset(x: geo.safeAreaInsets.trailing)
                    }
                }
                .environment(\.ocSplitWorkbench, split)
                .environment(\.ocCompactChatEditing, compactChatEditing)
                .environment(\.ocHasTasksDock, showRail || showDock)
                .environment(\.ocCovered, (drawer || pulling) && !fitsSidebar)
                .allowsHitTesting(!drawer || fitsSidebar)
                .accessibilityHidden(drawer && !fitsSidebar)
                if (drawer || pulling) && !fitsSidebar {
                    Color.black.opacity(0.28).ignoresSafeArea()
                        .modifier(OCDrawerDim(pull: pull))
                        .onTapGesture { withAnimation(animation) { drawer = false } }
                        .ocOnEscape { withAnimation(animation) { drawer = false } }
                        .transition(.opacity)
                    sidebar(wide:false, split:split)
                        .frame(width: drawerWidth)
                        // Only its edge casts the shadow, not every row on it.
                        .background { palette.sidebar.shadow(color:.black.opacity(0.13),radius:24,x:4).ignoresSafeArea() }
                        .modifier(OCDrawerShift(pull: pull, width: drawerWidth, reduceMotion: reduceMotion))
                        .accessibilityAddTraits(.isModal)
                        .accessibilityAction(.escape) { drawer = false }
                        .transition(.move(edge:.leading))
                }
                #if os(macOS)
                if besideChat {
                    OCMacLassoOverlay(lasso: macLasso)
                        .background { OCMacLassoFrame { _, frame in macLasso.overlayArea = frame } }
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                #endif
            }
            let placed = workbench
            #if os(macOS)
            .environment(\.ocMacLasso, macLasso)
            .onChange(of: thread?.id, initial: true) { _, id in
                macLasso.scope(chat: id, pane: besideChat && !reduceMotion && app.sheet == nil)
            }
            .onChange(of: besideChat && !reduceMotion && app.sheet == nil, initial: true) { _, pane in
                macLasso.scope(chat: thread?.id, pane: pane)
            }
            #endif
            .environment(\.ocWindowRoom, room)
            .background(palette.background.ignoresSafeArea())
            #if os(iOS)
            .background { OCWorkbenchKeyboardTarget(view: keyboardTarget).accessibilityHidden(true).allowsHitTesting(false) }
            .environment(\.ocWorkbenchKeyboardTarget, keyboardTarget)
            #endif
            let interactive = placed
            #if os(macOS)
            .simultaneousGesture(edgePan(drawerWidth), including: fitsSidebar ? .subviews : .all)
            #else
            .gesture(OCDrawerSwipe(isOpen: drawer && !compactArtifact, yieldsToHorizontalContent: compactArtifact) {
                compactArtifact || (!canShowSidebarBeside && (drawer || opensSidebar))
            } moved: { distance in
                if compactArtifact, let reader {
                    if artifactPull.reader == nil {
                        artifactPull.reader = reader.id
                        artifactPull.layer = reader.back.top
                    }
                    guard artifactPull.reader == reader.id, artifactPull.layer == nil, !reduceMotion else { return }
                    swipingArtifact = true
                    artifactPull.distance = max(0, min(geo.size.width, distance))
                    return
                }
                if !pulling {
                    editorFocused = false
                    typesBeside = false
                    pull.didSignalOpen = false
                    pulling = true
                }
                let progress = min(1, max(0, (drawer ? 1 : 0) + distance / drawerWidth))
                pull.open = progress
                signalDrawerOpen(when: progress > OCDrawerPull.commitProgress)
            } ended: { going in
                if compactArtifact {
                    if let reader, artifactPull.reader == reader.id, let going,
                       going > drawerWidth * OCDrawerPull.commitProgress {
                        app.voiceShortcutLaunch.userNavigated()
                        if let layer = artifactPull.layer { reader.back.perform(ifTop: layer) }
                        else if reader.back.top == nil {
                            app.closeArtifact(in: room)
                            return
                        }
                    }
                    withAnimation(animation) { artifactPull.clear() }
                    swipingArtifact = false
                    return
                }
                guard pulling else { return }
                let opens = pull.settlesOpen(startedOpen: drawer, projectedDistance: going, width: drawerWidth)
                // A flick can commit on momentum without crossing the halfway mark under the finger.
                if going != nil { signalDrawerOpen(when: opens) }
                settleDrawer(open: opens)
            })
            #endif
            let notices = interactive
            // Outside the edge swipe, so moving the window never opens the sidebar.
            .ocWatchWindow(app: app, workspace: workspace, edgeInsets: geo.safeAreaInsets,
                           chatDockEdges: chatDockEdges, dockChatID: taskBeside ? visit?.origin.id : nil)
            .onChange(of: touching) { _, touching in
                // The system can end a touch without telling the gesture.
                if !touching && pulling { settleDrawer(open: (pull.open ?? 0) > OCDrawerPull.commitProgress) }
            }
            .onChange(of: workspace.proposals.selected?.id) { _, value in
                if value != nil { editorFocused = false; drawer = false }
            }
            .modifier(OCWorkbenchProposalNotice(proposals: workspace.proposals))
            let routing = notices
            .onChange(of: tablet && split && geo.size.width >= (size.isAccessibilitySize ? 1290 : 1030) &&
                        boardThread != nil, initial: true) { wasWide, isWide in
                guard tablet, showsTasks, presentation.pane == nil else { return }
                if isWide, visibleTab == .chat, visit == nil { app.tab = .tasks }
                if wasWide, !isWide, visibleTab == .tasks, thread != nil { app.tab = .chat }
            }
            .onChange(of:fitsSidebar) { _,_ in drawer = false }
            .onChange(of: app.sidebarRequests) { _, _ in toggleSidebar(wide: fitsSidebar, tucked: tuckedSidebar) }
            .onChange(of: app.widgetChatRequest, initial: true) { _, request in
                guard let request, request.sceneID == nil || request.sceneID == sceneID else { return }
                app.cancelArtifactReturn()
                tasksBehindVisit = false
                pull.open = nil
                drawer = false
                workspace.typing = request.focus
                app.widgetChatRequest = nil
            }
            routing
            .onChange(of: editorFocused) { _, focused in if focused { app.cancelArtifactReturn() } }
            .onChange(of:drawer) { _, value in
                guard value else { return }
                editorFocused = false
                typesBeside = false
                #if os(iOS)
                // The question's own editor may have focus in this window, but never dismiss another window's keyboard.
                keyboardTarget.window?.endEditing(true)
                #endif
            }
            .onChange(of: showProgress && insideTask || taskBeside) { _, beside in if !beside { typesBeside = false } }
            .onChange(of:visibleTab) { previous, tab in
                let visits: [DuetTab] = [.make, .sessions]
                if visits.contains(tab) {
                    if !visits.contains(previous) { tasksBehindVisit = split && previous == .tasks }
                } else if visits.contains(previous) {
                    if tasksBehindVisit, tab == .chat, split, presentation.pane == nil, app.widgetChatRequest == nil { app.tab = .tasks }
                    tasksBehindVisit = false
                }
                if !workspace.proposals.busy { workspace.proposals.close() }
                editorFocused = false
                drawer = false
                if tab != .tasks { app.taskPage = nil }
                // Shown again beside a task's chat, the panel returns to that task.
                else if split, app.taskPage == nil, let visit = visit, visit.fromBoard { app.taskPage = visit.item.id }
                if tab != .chat && tab != .tasks && split { collapsed = false }
            }
            .onChange(of: boardThread?.id) { _, _ in
                if !app.artifactBelongs(to: thread?.id, in: windowRoom) { app.taskPage = nil }
            }
            .onChange(of: thread?.id) { previous, current in
                app.forgetTaskReturn(ifNot: current)
                if previous != nil, presentation.artifact == nil,
                   app.voiceShortcutLaunch.deferredArtifactRequest(for: workspace.profile) == nil {
                    app.cancelArtifactReturn()
                }
                workspace.proposals.close()
                drawer = false
                editorFocused = false
                typesBeside = false
                if previous != nil && visibleTab != .tasks && visit == nil { app.tab = .chat }
                if thread == nil { collapsed = false }
            }
        }
    }

    #if os(macOS)
    /// A Mac has no full-screen cover, so the panel itself fills a narrow window.
    private static let onMac = true
    #else
    private static let onMac = false
    #endif

    private static func sidebarWidth(in width: CGFloat) -> CGFloat {
        #if os(macOS)
        min(290, max(264, (width * 0.22).rounded()))
        #else
        min(320, max(268, (width * 0.28).rounded()))
        #endif
    }

    /// Only the panel beside the chat is remembered as hidden, not the page in its place.
    #if os(iOS)
    private func artifactTransition(_ opening: OCArtifactWindowPresentation, compact: Bool, size: CGSize) -> OCGrowTransition {
        // Always use the same modifier on the mounted reader, even if a resize changes its destination.
        if reduceMotion { return .init(place: .stationary(in: size), extendsSlideIntoSafeArea: true) }
        // A back swipe follows the finger. A button can return to its visible card.
        if compact, !swipingArtifact, let card = opening.growFrom {
            return .init(place: card)
        }
        // Wide panes and entries without a visible card keep their trailing slide.
        return .init(place: .edge(of: size), extendsSlideIntoSafeArea: true)
    }
    #endif

    private func closeTasks(split: Bool) {
        if tablet && split && app.widgetActivityVisit == nil { showsTasks = false }
        // Beside the chat, a task's own chat stays. The list in its place takes the task with it.
        withAnimation(animation) { if split { app.chooseTab(.chat) } else { app.choose(.chat, room: windowRoom) } }
    }

    /// `expanded` is left out where the pane already has the whole place of the chat.
    @ViewBuilder private func paneContent(_ pane: OCPane, thread: OCThread, expanded: Binding<Bool>? = nil) -> some View {
        let panel: OCPanel = pane == .terminal ? .terminal : .connections
        if let demo, let needs = panel.demoNeeds {
            NavigationStack {
                OCDemoNeedsServer(title: needs.title, detail: needs.detail, demo: demo)
                    .toolbar { OCFinishToolbarItem { Button("Done") { app.hidePane(in: windowRoom) } } }
            }
        } else {
        switch pane {
        case .terminal:
            OCTerminal(workspace: workspace, directory: thread.directory, hostName: app.server.name,
                       beside: .init(expanded: expanded, close: { app.hidePane(in: windowRoom) }))
        case .connections:
            OCConnections(api: workspace.api, directory: thread.directory, close: { app.hidePane(in: windowRoom) })
                .id(thread.directory)
        }
        }
    }

    private var divider: some View {
        Rectangle().fill(palette.border.opacity(0.8)).frame(width:0.65).ignoresSafeArea()
    }

    /// On a page that was opened from another, the same swipe goes back.
    private var opensSidebar: Bool {
        guard let windowRoom else { return false }
        if let reader = presentation.artifact, reader.expanded || !windowRoom.hasSideRoom { return false }
        return switch visibleTab {
        case .chat, .make: true
        case .tasks: windowRoom.hasSideRoom && windowRoom.split && visit?.isOwnChat == false
            || app.taskPage == nil && visit == nil
        case .sessions: !app.showsInnerPage
        }
    }

    #if os(macOS)
    /// iPhone and iPad use `OCDrawerSwipe`.
    private func edgePan(_ width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 24)
            .updating($touching) { _, state, _ in state = drawer || opensSidebar }
            .onChanged { value in
                let across = value.translation.width
                if !pulling {
                    guard abs(across) > 1.8 * abs(value.translation.height),
                          drawer ? across < 0 : opensSidebar && value.startLocation.x <= 24 && across > 0 else { return }
                    editorFocused = false
                    pulling = true
                }
                pull.open = min(1, max(0, (drawer ? 1 : 0) + across / width))
            }
            .onEnded { value in
                guard pulling else { return }
                settleDrawer(open: (drawer ? 1 : 0) + value.predictedEndTranslation.width / width > OCDrawerPull.commitProgress)
            }
    }
    #endif

    #if os(iOS)
    private func signalDrawerOpen(when ready: Bool) {
        guard ready, !drawer, !pull.didSignalOpen else { return }
        pull.didSignalOpen = true
        OCTap.light()
    }
    #endif

    private func settleDrawer(open: Bool) {
        withAnimation(animation) {
            pull.open = open ? 1 : 0
            drawer = open
            pulling = false
        } completion: {
            if !pulling { pull.open = nil }
        }
    }

    /// Its rows can be dragged. In the chat's own view, that would add Ask Siri to every message's menu.
    @ViewBuilder private func sidebarBeside(split: Bool) -> some View {
        #if os(iOS)
        NavigationStack { sidebar(wide: true, split: split).toolbar(.hidden, for: .navigationBar) }
        #else
        sidebar(wide: true, split: split)
        #endif
    }

    private func sidebar(wide:Bool, split: Bool = false) -> some View {
        OCChannelSidebar(app:app,workspace:workspace,showsPlaces:split,openedTask:{ withAnimation(animation) { drawer = false } }) {
            withAnimation(animation) {
                if !wide { drawer = false }
                else { collapsed = true }
            }
        } choose: { session, openingSettings in
            let keepsTasksOpen = (split || wide) && visibleTab == .tasks
            app.chooseSession(session, in: workspace, openingSettings: openingSettings,
                              keepsTasksOpen: keepsTasksOpen, split: split, room: windowRoom)
            withAnimation(animation) {
                app.uncoverChat(in: windowRoom)
                // Beside the sidebar, the tasks stay open and follow the chosen channel.
                if !keepsTasksOpen { app.tab = .chat }
                drawer = false
            }
        }
    }

    /// Keeps the place of what is on the left, under a layer that only covers the right.
    private var leftHalf: some View {
        Color.clear.frame(maxWidth:.infinity).allowsHitTesting(false).accessibilityHidden(true)
    }

    private func rightHalf(_ width: CGFloat?) -> some View {
        Color.clear.frame(minWidth:width ?? 0, maxWidth:width ?? .infinity).allowsHitTesting(false).accessibilityHidden(true)
    }

    private var dockSelection: Binding<DuetTab> {
        Binding(get: { visibleTab }, set: { app.choose($0, room: windowRoom) })
    }

    private func toggleSidebar(wide: Bool, tucked: Bool) {
        withAnimation(animation) {
            if tucked {
                // Opening Channels is intentional. Close the keyboard, as the drawer does,
                // then open the sidebar even if it was already collapsed before typing.
                editorFocused = false
                collapsed = false
            } else if !wide { pull.open = nil; drawer.toggle() }
            else { collapsed.toggle() }
        }
    }

    private func badge(_ tab:DuetTab) -> Int {
        guard tab == .tasks, let thread = boardThread else { return 0 }
        return workspace.openTaskCount(for: thread.session)
    }

    @ViewBuilder private func detail(wide:Bool,showMenu:Bool,tuckedSidebar:Bool,split:Bool,progressSplit:Bool,
                                     taskBeside:Bool,taskWidth:CGFloat?,taskCovered:Bool,cover:OCPane?,hasTasksDock:Bool) -> some View {
        let menu: (() -> Void)? = showMenu ? { toggleSidebar(wide:wide, tucked: tuckedSidebar) } : nil
        if let thread {
            let visiting = visit != nil && (visibleTab == .chat || visibleTab == .tasks)
            // With a task or a pane on the right half, the main conversation stays in use on the left.
            let chatVisible = taskBeside || !visiting && cover == nil &&
                (visibleTab == .chat || (split && visibleTab == .tasks && !app.showsTaskListWithoutChat))
            let original = visit?.origin ?? thread
            // An open iPhone keeps the list of tasks on the left and the task's chat on the right.
            let beside = visiting && progressSplit
            let behind = visiting || cover != nil
            let rightWidth = taskBeside ? taskWidth : nil
            let taskVisible = cover == nil && !(taskBeside && taskCovered)
            // Keep the open transcript mounted. Returning from a dock tab must not
            // collapse a long answer, move the reading position, or discard a draft.
            ZStack {
                // Keep a real layout behind the opaque front surface. Setting
                // a lazy scroll view to zero opacity can evict every visible
                // row while its separate safe-area bars are still mounted.
                HStack(spacing:1) {
                    OCChat(app:app, workspace:workspace, thread:original, showMenu:showMenu,
                           toggleSidebar:{ menu?() }, editorFocused:$editorFocused, isVisible: chatVisible,
                           neighborTypes: taskBeside && typesBeside)
                        .frame(minWidth:0, maxWidth:.infinity)
                        .id(original.id)
                        .allowsHitTesting(chatVisible)
                        .accessibilityHidden(!chatVisible)
                        .disabled(!chatVisible)
                        // The keyboard of the conversation on the right leaves this one where it is.
                        .ignoresSafeArea(taskBeside && typesBeside ? .keyboard : [], edges:.bottom)
                    if taskBeside { rightHalf(taskWidth) }
                }
                switch visibleTab {
                case .chat: EmptyView()
                case .tasks where split && !app.showsTaskListWithoutChat: EmptyView()
                case .tasks:
                    let origin = boardThread ?? thread
                    NavigationStack {
                        OCProjectWork(workspace:workspace, thread:origin, progressSplit:progressSplit,
                                      besideChat:beside, typesBeside:beside && typesBeside, page:Bindable(app).taskPage, requests:app.taskRequests,
                                      listReturns:app.taskListReturns, widgetActivityVisit:app.widgetActivityVisit, onSettings:{ app.presentBoardSettings() },
                                      onClose:{ closeTasks(split:split) }, onOpenThread:{ app.chooseTab(.chat) },
                                      onOpenConnections:{ app.openConnections(in: windowRoom) },
                                      onOpenArtifact:{ app.open(.artifact($0), room: windowRoom, from: origin) }, editorFocused:$editorFocused,
                                      taskPageApplication: hasTasksDock ? nil : app)
                    }
                    .id(origin.id)
                    .modifier(OCDemoMarked())
                    .allowsHitTesting(!behind || beside)
                    .accessibilityHidden(behind && !beside)
                    .disabled(behind && !beside)
                    .environment(\.ocOutOfSight, behind && !beside)
                case .make, .sessions:
                    place(visibleTab, thread: thread, menu: menu).modifier(OCDemoMarked())
                }
                if visiting {
                    HStack(spacing:1) {
                        if beside || taskBeside { leftHalf }
                        OCChat(app:app, workspace:workspace, thread:thread, showMenu:showMenu && !taskBeside,
                               toggleSidebar:{ menu?() }, editorFocused:beside || taskBeside ? $typesBeside : $editorFocused, isVisible:taskVisible,
                               neighborTypes: (beside || taskBeside) && editorFocused)
                            .environment(\.ocDemoMarked, beside || taskBeside)
                            .frame(minWidth:rightWidth ?? 0, maxWidth:rightWidth ?? .infinity)
                            .background(palette.background.ignoresSafeArea())
                            .overlay(alignment:.leading) { if taskBeside { divider } }
                            .id(thread.id)
                            .allowsHitTesting(taskVisible)
                            .accessibilityHidden(!taskVisible)
                            .disabled(!taskVisible)
                            .ignoresSafeArea(taskBeside && editorFocused ? .keyboard : [], edges:.bottom)
                    }
                    .transition(taskBeside ? .move(edge:.trailing) : .identity)
                }
                if let cover, let thread = presentation.paneThread(in: workspace) {
                    HStack(spacing:1) {
                        if beside || taskBeside { leftHalf }
                        VStack(spacing:0) {
                            OCChatHeader(app:app, thread:thread, showMenu:showMenu, toggleSidebar:{ menu?() })
                            paneContent(cover, thread:thread)
                                .frame(maxWidth:.infinity, maxHeight:.infinity)
                        }
                        .frame(minWidth:rightWidth ?? 0, maxWidth:rightWidth ?? .infinity)
                        .background(palette.background.ignoresSafeArea())
                        .accessibilityElement(children:.contain)
                        .accessibilityIdentifier("pane.cover")
                    }
                    .id(thread.id)
                    .transition(.opacity)
                }
            }
        } else if visibleTab.isSidebarPlace {
            place(visibleTab, thread: nil, menu: menu)
        } else {
            ScrollView {
                VStack(spacing:21) {
                    if workspace.checking {
                        ProgressView("Opening OpenCode…")
                    } else if let error = workspace.error {
                        Label("Server unavailable", systemImage:"wifi.exclamationmark")
                            .font(.title2.weight(.semibold))
                        Text(error).foregroundStyle(palette.muted)
                        Button("Reconnect") { Task { await workspace.refresh() } }
                            .ocProminent().controlSize(.large)
                    } else {
                        UnboundEmblemMedallion(size:70)
                        Text("What are we working on?").font(.title2.weight(.semibold))
                        Button("New channel", systemImage:"plus") { app.present(.newChannel) }
                            .ocProminent().controlSize(.large)
                        Button("Connections", systemImage:"square.grid.2x2") { app.present(.connections, room: windowRoom) }
                        Button("Settings", systemImage:"gearshape") { app.settings() }
                    }
                    if showMenu {
                        Button("Channels",systemImage:"line.3.horizontal") {
                            withAnimation(animation) { if wide { collapsed = false } else { pull.open = nil; drawer = true } }
                        }
                        .accessibilityIdentifier("conversation.sidebar")
                    }
                    Button("Servers", systemImage:"server.rack") { app.present(.server) }
                }
                .multilineTextAlignment(.center)
                .padding(28).frame(maxWidth:.infinity)
            }
            .defaultScrollAnchor(.center, for:.alignment)
            .scrollBounceBehavior(.basedOnSize)
            .background(palette.background)
        }
    }

    @ViewBuilder private func place(_ tab: DuetTab, thread: OCThread?, menu: (() -> Void)?) -> some View {
        switch tab {
        case .make:
            let draft = thread.map { Bindable($0).artifactDraft } ?? .constant(.init())
            let action = thread?.artifactIdeaAction ?? .send
            OCArtifacts(workspace:workspace, app:app, directory:thread?.directory ?? "", onOpenChannel:menu,
                        onOpenFiles:{ app.present(.files) }, prompt:draft.prompt, format:draft.format, ideaAction:action,
                        ideaDraftIssue:action == .addToDraft ? thread?.artifactIdeaDraftIssue : nil,
                        draftIsUnreadable: thread?.draftReadFailed == true,
                        onCreate:submitIdea(in:thread, action:action))
                .id(thread?.id)
        case .sessions where demo != nil:
            if let demo {
                NavigationStack {
                    OCDemoNeedsServer(title: String(localized: "Computer"),
                                      detail: String(localized: "See and control the computer that does the work."), demo: demo)
                        .toolbar {
                            if let menu {
                                ToolbarItem(placement: .navigation) {
                                    Button("Channels and sidebar", systemImage: "line.3.horizontal", action: menu)
                                        .accessibilityIdentifier("conversation.sidebar")
                                }
                            }
                        }
                }
            }
        case .sessions:
            NavigationStack {
                OCComputer(app:app, workspace:workspace, onOpenChannel:menu)
            }
            .ocServerChromePage(app: app, workspace: workspace)
            .id(thread?.id)
        case .chat, .tasks: EmptyView()
        }
    }

    private func submitIdea(in thread: OCThread?, action: OCThread.ArtifactIdeaAction) -> (@MainActor () -> Bool)? {
        guard let thread else { return nil }
        return {
            guard self.thread === thread, thread.submitArtifactIdea(action) else { return false }
            app.chooseTab(.chat)
            return true
        }
    }
}

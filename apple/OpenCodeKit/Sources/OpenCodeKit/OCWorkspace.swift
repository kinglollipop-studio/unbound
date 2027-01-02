import Foundation
import Observation
import CryptoKit
import SwiftUI

/// The session list, delivery receipts and active state come from the same
/// OpenCode server. A disconnect makes activity unknown until the next read.
@MainActor @Observable
final class OCWorkspace {
    let api: OCAPI
    let client: OCSessionClient
    let catalogs: OCCatalogChanges
    let taskModels: OCTaskModels
    let pullRequests = OCPullRequests()
    let proposals: OCProposalController
    let watch: OCWatch
    let replySpeech: OCReplySpeech
    let visitorChanges = OCVisitorChanges()
    var showsFollowUps: Bool {
        didSet { UserDefaults.ocProfile(profile).set(showsFollowUps, forKey: "unbound.replyOffers." + profile) }
    }
    var moreProactive: Bool {
        didSet { UserDefaults.ocProfile(profile).set(moreProactive, forKey: "unbound.moreProactive." + profile) }
    }
    private var offerStyle: OCOfferStyle {
        showsFollowUps ? (moreProactive ? .helpful : .standard) : .off
    }
    /// For a message that goes to a conversation from another place than its message box.
    /// The buttons follow the owner's newest message, so each one has to ask for them.
    func offers(in id: String) -> OCOfferStyle {
        sessions.contains { $0.id == id && $0.isSidebarChannel && $0.archivedAt == nil } ? offerStyle : .off
    }
    func refreshSuggestions() { proactiveRevision &+= 1 }
    let profile: String
    var sessions: [OCSession] = []
    private var directoryArchived: Bool?
    var sidebarSessions: [OCSession]? {
        guard directoryArchived == showArchived else { return nil }
        return sessions.filter { ($0.archivedAt != nil) == showArchived }
    }
    var active: Set<String> = []
    /// An earlier outcome can't confirm completion if the task was busy or waiting when we lost contact.
    private(set) var unsettledAtDisconnect: Set<String> = []
    var selected: OCSession? {
        didSet { if oldValue?.id != selected?.id { replySpeech.forgetLiveTurn() } }
    }
    var home: String?
    var isOnline = false
    var checking = true
    var error: String?
    var activeID: String? { selected?.id }
    var thread: OCThread?
    // The originating conversation remains mounted while a task is open.
    // This also keeps an Everything list scoped to Everything when it opens
    // a task from a different channel.
    struct TaskVisit {
        let origin: OCThread
        let item: OCTaskRecord
        let fromBoard: Bool
        /// A channel's own reply can be a task too. Its chat has nothing to sit beside.
        @MainActor var isOwnChat: Bool { origin.id == item.id }
    }
    private(set) var taskVisit: TaskVisit?
    var boardThread: OCThread? { taskVisit?.origin ?? thread }
    /// The open task has its place beside the conversation it was opened from, which stays in use.
    var showsOrigin = false {
        didSet {
            if showsOrigin, !oldValue { changed([.others]) }
            if !showsOrigin, oldValue, let origin = taskVisit?.origin, origin !== thread {
                origin.dictation.discardQuietTake()
            }
        }
    }
    /// The conversation on the left while a task is open beside it.
    var shownOrigin: OCThread? { showsOrigin ? taskVisit?.origin : nil }

    /// One of the conversations that are open, by its session.
    func openThread(_ id: String?) -> OCThread? {
        ([thread, taskVisit?.origin].compactMap { $0 } + readerThreads).first { $0.id == id }
    }

    /// Both halves of a task conversation are part of the scene's retained transcript.
    private struct ReaderChat {
        let thread: OCThread
        let visit: TaskVisit?

        var threads: [OCThread] { [thread, visit?.origin].compactMap { $0 } }
    }

    private var readerChats: [UUID: ReaderChat] = [:]
    var readerThreads: [OCThread] { readerChats.values.flatMap(\.threads) }

    func readerChat(in scene: UUID?) -> OCThread? {
        scene.flatMap { readerChats[$0]?.thread }
    }

    func readerTaskVisit(in scene: UUID?) -> TaskVisit? {
        scene.flatMap { readerChats[$0]?.visit }
    }

    func keepReaderChat(_ chat: OCThread?, visit: TaskVisit? = nil, in scene: UUID) {
        let previous = readerChats[scene]
        if previous?.thread === chat, previous?.visit?.origin === visit?.origin,
           previous?.visit?.item.id == visit?.item.id, previous?.visit?.fromBoard == visit?.fromBoard { return }
        readerChats[scene] = chat.map { ReaderChat(thread: $0, visit: visit) }
        for thread in previous?.threads ?? [] { pruneThread(thread.id) }
        if chat != nil { changed([.others]) }
    }

    func unreadThread(_ id: String) -> OCThread? { retainedThreads[id] ?? openThread(id) }

    /// Lazy sidebar rows opt in. Opening the app does not fetch every chat's history.
    func watchRootUnread(_ session: OCSession) {
        guard session.parentID == nil, session.archivedAt == nil, unreadSidebarIDs.insert(session.id).inserted else { return }
        refreshRootUnread()
    }

    private func refreshRootUnread(invalidating ids: Set<String>? = []) {
        guard isOnline, hasDirectorySnapshot, !sceneInBackground else { return }
        rootUnread.refresh(sessions.filter { unreadSidebarIDs.contains($0.id) && $0.archivedAt == nil && $0.parentID == nil },
                           api: api, invalidating: ids)
    }

    func confirmedClaudeProjectSessions() -> [OCSession] {
        guard isOnline, hasDirectorySnapshot else { return [] }
        return sessions.filter { !awaitingSessionRefresh.contains($0.id) && unconfirmedClaudeSelections[$0.id] == nil }
            .map { openThread($0.id)?.session ?? $0 }
    }

    /// Whether this conversation is the open one, or the one an open task belongs to.
    func isOpen(_ id: String) -> Bool { id == activeID || id == taskVisit?.origin.id }

    func saveDrafts(beforeClosing: Bool = false) {
        thread?.flushDraft(beforeClosing: beforeClosing)
        taskVisit?.origin.flushDraft(beforeClosing: beforeClosing)
    }

    func prepareVisitorFeedback(_ batch: OCVisitorFeedbackBatch, for item: OCArtifactItem,
                                using feedback: OCVisitorCommentsAPI, artifactVisit: OCVisitorVisit,
                                sheetVisit: OCVisitorVisit,
                                clientForQuote: ((OCVisitorFeedbackBatch.Quote) -> OCVisitorCommentsAPI?)? = nil) async throws -> OCSession {
        guard case .published(let artifactID) = item.source, artifactID == batch.artifactID,
              artifactID == feedback.scope.artifactID, item.title == batch.artifactTitle,
              api.scopeID == feedback.api.scopeID else { throw CancellationError() }
        guard let selection = navigationGeneration else { throw CancellationError() }
        let epoch = connectionEpoch
        let sourceDirectory = feedback.scope.directory
        let cannotVerify = OCError("OpenCode couldn’t verify this artifact’s main chat.")
        func checkVisit() throws {
            try artifactVisit.check()
            try sheetVisit.check()
            guard !deactivated, isOnline, epoch == connectionEpoch, navigationGeneration == selection else { throw CancellationError() }
        }
        var authors: Set<String> = []
        var needsLegacyAuthor = false
        let chatID = try await batch.destination { quote in
            try checkVisit()
            // A mixed batch must use each row's authoritative public or named link client.
            let source = clientForQuote == nil ? feedback : clientForQuote?(quote)
            guard let source, source.api.scopeID == api.scopeID, source.scope.artifactID == artifactID,
                  source.scope.directory.utf8.elementsEqual(sourceDirectory.utf8) else { return nil }
            try await source.requireCurrentQuote(quote)
            try checkVisit()
            guard let witness = try await source.destinationWitness(for: quote.comment) else { return nil }
            if let author = witness.sourceSessionID { authors.insert(author) }
            else { needsLegacyAuthor = true }
            return witness.sessionID
        }
        try checkVisit()
        if needsLegacyAuthor {
            // Older owners return only the root. Read the exact native publication, not the displayed item or a chat cache.
            let record = try await OCArtifactLibrary(api: api).publishedContent(item)
            try checkVisit()
            let info = record["data"]["info"]
            guard record["location"]["directory"].string?.utf8.elementsEqual(sourceDirectory.utf8) == true,
                  record["location"]["workspaceID"] == .null, OCArtifactItem.publicationID(info) == artifactID,
                  info["provider"] == "local", info["visibility"] == "local",
                  let author = info["sessionID"].string else { throw cannotVerify }
            authors.insert(author)
        }

        let chat = try await verifiedVisitorMain(chatID, authors: authors, checkVisit: checkVisit)
        if let retained = retainedThreads[chat.id] {
            try retained.writeVisitorFeedback(batch)
        } else {
            if let spokenDraft, !spokenDraft.isNewTask, spokenDraft.session.id == chat.id {
                throw OCError("Finish dictation in the owning chat first.")
            }
            do {
                let path = OCDraftFile.path(profile: profile, id: chat.id)
                try OCDraftWriter.scoped(to: path, profile: profile).writeVisitorFeedback(batch)
            } catch let error as OCError { throw error }
            catch { throw OCError("This device couldn’t open or save the draft in the owning chat.") }
        }
        return chat
    }

    /// The author's native parents identify the root. The worker and main can
    /// use different projects, so verify each session against its own Location.
    /// Starting rows and their locations are read together when possible.
    func verifiedVisitorMain(_ chatID: String, authors: Set<String>, checkVisit: () throws -> Void,
                             prefetchedSessions: [String: OCSession] = [:],
                             prefetchedLocations: [String: OCValue] = [:]) async throws -> OCSession {
        let cannotVerify = OCError("OpenCode couldn’t verify this artifact’s main chat.")
        func valid(_ id: String) -> Bool {
            let tail = id.utf8.dropFirst(4)
            return id.hasPrefix("ses_") && (1...128).contains(tail.count) &&
                tail.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                    (97...122).contains($0) || $0 == 45 || $0 == 95 })
        }
        guard !authors.isEmpty else { throw cannotVerify }
        let initial = Set([chatID]).union(authors)
        for id in initial where !valid(id) { throw cannotVerify }
        let client = self.client, api = self.api
        var rows: [String: OCSession] = [:]
        for id in initial {
            if let prefetched = prefetchedSessions[id] { rows[id] = prefetched }
        }
        let missingRows = initial.filter { rows[$0] == nil }
        if !missingRows.isEmpty {
            try checkVisit()
            let fetched = try await withThrowingTaskGroup(of: (String, OCSession).self) { group in
                for id in missingRows {
                    group.addTask { (id, try await client.session(id)) }
                }
                var result: [String: OCSession] = [:]
                for try await (id, row) in group { result[id] = row }
                return result
            }
            try checkVisit()
            for (id, row) in fetched { rows[id] = row }
        }
        func confirmFields(_ id: String, _ row: OCSession) throws {
            // Workers get archived all the time, and reading past them is fine. The draft's own chat must be open.
            guard row.id == id, row.raw["location"]["workspaceID"] == .null,
                  id != chatID || row.raw["time"]["archived"] == .null,
                  let directory = row.directory, !directory.isEmpty,
                  let project = row.projectID, !project.isEmpty else { throw cannotVerify }
        }
        for (id, row) in rows { try confirmFields(id, row) }
        var places: [String: OCValue] = [:]
        for (directory, place) in prefetchedLocations { places[directory] = place }
        let directories = Set(rows.values.compactMap(\.directory))
        let missingDirectories = directories.filter { places[$0] == nil }
        if !missingDirectories.isEmpty {
            try checkVisit()
            let fetched = try await withThrowingTaskGroup(of: (String, OCValue).self) { group in
                for directory in missingDirectories {
                    group.addTask { (directory, try await api.get("/api/location", query: OCAPI.location(directory))) }
                }
                var result: [String: OCValue] = [:]
                for try await (directory, place) in group { result[directory] = place }
                return result
            }
            try checkVisit()
            for (directory, place) in fetched { places[directory] = place }
        }
        var verifiedSessions: [String: OCSession] = [:]
        var locationProjects: [[UInt8]: String] = [:]
        for directory in directories {
            guard let place = places[directory] else { throw cannotVerify }
            let key = Array(directory.utf8)
            guard place["directory"].string?.utf8.elementsEqual(key) == true, place["workspaceID"] == .null,
                  place["project"]["workspaceID"] == .null,
                  let confirmed = place["project"]["id"].string, !confirmed.isEmpty else { throw cannotVerify }
            locationProjects[key] = confirmed
        }
        for (id, row) in rows {
            guard let directory = row.directory, let project = row.projectID,
                  locationProjects[Array(directory.utf8)]?.utf8.elementsEqual(project.utf8) == true else { throw cannotVerify }
            verifiedSessions[id] = row
        }
        func verifiedSession(_ id: String) async throws -> OCSession {
            try checkVisit()
            guard valid(id) else { throw cannotVerify }
            if let known = verifiedSessions[id] { return known }
            let row = try await client.session(id)
            try checkVisit()
            try confirmFields(id, row)
            guard let directory = row.directory, let project = row.projectID else { throw cannotVerify }
            let key = Array(directory.utf8)
            if locationProjects[key] == nil {
                let place = try await api.get("/api/location", query: OCAPI.location(directory))
                try checkVisit()
                guard place["directory"].string?.utf8.elementsEqual(key) == true, place["workspaceID"] == .null,
                      place["project"]["workspaceID"] == .null,
                      let confirmed = place["project"]["id"].string, !confirmed.isEmpty else { throw cannotVerify }
                locationProjects[key] = confirmed
            }
            guard locationProjects[key]?.utf8.elementsEqual(project.utf8) == true else { throw cannotVerify }
            verifiedSessions[id] = row
            return row
        }
        for author in authors {
            var id = author
            var seen: Set<String> = []
            while true {
                guard seen.count < 30, seen.insert(id).inserted else { throw cannotVerify }
                let row = try await verifiedSession(id)
                if id == chatID {
                    guard row.raw["parentID"] == .null else { throw cannotVerify }
                    break
                }
                guard let parent = row.parentID else { throw cannotVerify }
                id = parent
            }
        }
        try checkVisit()
        guard let chat = verifiedSessions[chatID] else { throw cannotVerify }
        return chat
    }

    /// The artifact stays in view until storage succeeds, even when its chat isn't open.
    func writeVisitorFeedback(_ text: String, in chat: OCSession) throws {
        guard !deactivated, chat.archivedAt == nil else { throw OCError("The owning chat is no longer available.") }
        if let retained = retainedThreads[chat.id] {
            try retained.writeVisitorFeedback(text)
        } else {
            if let spokenDraft, !spokenDraft.isNewTask, spokenDraft.session.id == chat.id {
                throw OCError("Finish dictation in the owning chat first.")
            }
            let path = OCDraftFile.path(profile: profile, id: chat.id)
            do { try OCDraftWriter.scoped(to: path).writeVisitorFeedback(text) }
            catch let error as OCError { throw error }
            catch { throw OCError("This device couldn’t open or save the draft in the owning chat.") }
        }
    }
    @ObservationIgnored var renameDrafts: [String: String] = [:]
    var renamingSessions: Set<String> = []
    /// The draft the owner last dictated into. It may no longer be on screen.
    private(set) var spokenDraft: OCSpokenDraft? {
        didSet {
            if let previous = oldValue, !previous.isNewTask, previous.dictation !== spokenDraft?.dictation {
                pruneThread(previous.session.id)
            }
        }
    }
    /// The live voice conversation. It goes on wherever the owner is in the app.
    private(set) var voice: OCLiveCall?
    @ObservationIgnored let voiceSettings: OCVoiceSettingsStore?
    /// A question or artifact editor can finish its words without becoming a movable chat draft.
    private var editorDictation: OCDictation?
    /// Dictations that may still need leaving or stopping, including ones not yet on the microphone.
    @ObservationIgnored private var trackedDictations: [ObjectIdentifier: OCDictation] = [:]
    private func trackDictation(_ dictation: OCDictation) {
        pruneDictations()
        trackedDictations[ObjectIdentifier(dictation)] = dictation
    }
    private func pruneDictations() {
        trackedDictations = trackedDictations.filter { $0.value.needsDraft || $0.value.holdsMicrophone }
    }
    private func dictationHoldsMicrophone(except dictation: OCDictation? = nil) -> Bool {
        trackedDictations.values.contains {
            $0 !== dictation && $0.holdsMicrophone
        }
    }
    func leaveAppDictations() {
        pruneDictations()
        for dictation in Array(trackedDictations.values) { dictation.leaveApp() }
    }
    func returnToAppDictations() {
        for dictation in Array(trackedDictations.values) { dictation.returnToApp() }
        pruneDictations()
    }
    var canListen: Bool {
        guard !deactivated, voice?.hasMicrophone != true, editorDictation?.busy != true else { return false }
        guard let dictation = spokenDraft?.dictation else { return !dictationHoldsMicrophone() }
        return !dictation.holdsMicrophone && !dictationHoldsMicrophone(except: dictation)
    }

    func listen(to message: OCMessage) {
        guard canListen else { return }
        replySpeech.listen(to: message)
    }

    @ObservationIgnored var microphoneSign: (any OCMicrophoneSign)?
    private(set) var sceneInBackground = false
    #if os(iOS)
    @ObservationIgnored private var lastBackgroundedAt: ContinuousClock.Instant?
    #endif
    private var eventReaderGeneration: UInt64 = 0
    @ObservationIgnored private var recoveringDictations = false
    @ObservationIgnored private var taskDictations: [String: OCDictation] = [:]
    var showArchived = false {
        didSet { if showArchived != oldValue { returnToChannels = false } }
    }
    var taskContinuations: [String: TaskContinuation] = [:]
    @ObservationIgnored var continuationReads: [String: (ticket: UUID, task: Task<TaskRun, Error>)] = [:]
    @ObservationIgnored var confirmedTaskRun: (revision: UInt64, run: TaskRun)?
    private(set) var taskRevision: UInt64 = 0 {
        didSet {
            // The read this starts also covers what was waiting for the pause.
            tasksChangedAt = .now
            dirty.remove(.background)
        }
    }
    @ObservationIgnored private var tasksChangedAt: ContinuousClock.Instant?
    /// How long changes that nobody waits for are collected before the task list is read again.
    @ObservationIgnored var backgroundPause: Duration = .seconds(5)
    @ObservationIgnored var taskInventory = OCTaskInventory()
    @ObservationIgnored var boardRead: BoardRead?
    @ObservationIgnored private var taskRetry: Task<Void, Never>?
    /// Goes up when events begin to arrive. A question asked before that was never announced, so a running
    /// conversation counts as checked only once its requests were read after it.
    private(set) var decisionCheck: UInt64 = 0
    var decisionConnection: UInt64 { connectionEpoch &+ decisionCheck }
    @ObservationIgnored var checkedDecisionOwners: [String: UInt64] = [:]
    /// When the steps of tasks that simply go on may be read again.
    @ObservationIgnored var taskStepsDue: ContinuousClock.Instant?
    /// Goes up when a project's ledgers change on the server.
    private(set) var planRevision: UInt64 = 0
    /// The plans by folder. A folder whose server keeps none has no entry.
    private(set) var plans: [String: OCPlan] = [:]
    var taskScheduleRevision: UInt64 = 0
    var taskSchedules: [OCScheduleItem] = []
    var taskScheduleLoad = OCProjectWork.ScheduleLoad.loading
    @ObservationIgnored var taskWaits = OCTaskWaits()
    @ObservationIgnored var taskScheduleEvents = OCTaskScheduleEvents()
    var taskWaitDeadline: Date?
    var taskWaitPlanFolders: Set<String> = []
    var taskWaitPlanChanges: [String: UInt64] = [:]
    var taskWaitPlanConfig: UInt64 = 0
    @ObservationIgnored var taskWaitPlanReads: [String: TaskWaitPlanRead.Receipt] = [:]
    @ObservationIgnored private(set) var taskPresentationRevision: UInt64 = 0
    var taskDirectory: OCTaskDirectory? {
        didSet {
            taskPresentationRevision &+= 1
            let waiting = taskDirectory?.waiting ?? []
            if waitingTasks != waiting { waitingTasks = waiting }
            #if os(macOS)
            if chromeBridge.enabled { syncChromeBridge() }
            #endif
        }
    }
    /// The tasks in the list that wait for an answer. A conversation reads this instead of the list, which changes
    /// every few seconds while tasks work.
    private(set) var waitingTasks: [OCWaitingTask] = []
    // Fresh decisions in the visible chat, before the task directory catches up.
    var earlyTaskDecisions: [String: OCWaitingTask] = [:]
    @ObservationIgnored var visibleDecisionScan: Task<Void, Never>?
    @ObservationIgnored var visibleDecisionScanID: UUID?
    /// A scan from before the event stream opened. It still shows what it finds.
    @ObservationIgnored var earlierDecisionScan: Task<Void, Never>?
    @ObservationIgnored var visibleDecisionRound: UInt64 = 0
    @ObservationIgnored var visibleDecisionFolders: [String: UInt64] = [:]
    /// Approvals this device knows of before the server has listed them.
    var pendingApprovals: [String: OCPendingApproval] = [:]
    @ObservationIgnored var approvalChecks: [String: Int] = [:]
    /// What still runs on the server, by the chat it belongs to.
    var taskJobs: [String: [OCTaskJob]] = [:]
    var cutOffTasks: Set<String> = []
    var taskSteps: [String: OCTaskStepsRead] = [:] {
        didSet { taskPresentationRevision &+= 1 }
    }
    @ObservationIgnored var announcedSteps = OCAnnouncedSteps()
    var taskLocationScope: OCTaskLocationScope?
    @ObservationIgnored var taskLocationRevision: UInt64 = 0
    @ObservationIgnored var taskLocationShutdowns: [String: UInt64] = [:]
    /// The conversation that should open ready to type in.
    var typing: String?
    var taskIssue: String?
    var taskDirectoryEpoch: UInt64?
    var taskDirectoryRevision: UInt64 = 0
    var taskConnectionEpoch: UInt64 { connectionEpoch }
    var verifiedTaskDecisionOwners: Set<String> = []
    /// Some conversations still can't be checked for questions after several tries.
    var missesDecisions = false
    /// Nil until the first scan on this connection settles.
    var recentDecisionsIncomplete: Bool?
    @ObservationIgnored var failedRecentDecisionLocations: Set<String> = []
    @ObservationIgnored var decisionRecheck: Task<Void, Never>?
    /// An Always allow choice that reached OpenCode once but wasn't saved.
    var permissionNotice: String?
    var repositoryNotices: [String: String] = [:]
    /// What the person answered since the app opened, kept where they answered it.
    var permissionReceipts: [OCPermissionReceipt] = []
    /// Receipts whose Undo is on its way, so a second tap waits instead of repeating it.
    var undoingReceipts: Set<UUID> = []
    @ObservationIgnored private var permissionSlots: [String: OCPermissionSlot] = [:]
    /// The answer state for one request, shared by every card that shows it.
    func permissionSlot(sessionID: String, requestID: String) -> OCPermissionSlot {
        let key = sessionID + "/" + requestID
        if let slot = permissionSlots[key] { return slot }
        let slot = OCPermissionSlot()
        permissionSlots[key] = slot
        return slot
    }
    /// Answers from this device, until OpenCode shows them in the same chat.
    var sentDecisions: [OCPlacedDecisions] = []
    private struct DecisionField: Hashable {
        let sessionID: String
        let question: String
        let field: String
    }
    private struct DecisionAttempt {
        let id = OCSessionClient.newMessageID()
        let previous: String?
        let change: OCDecisionChange
        let text: String
        let offers: OCOfferStyle
    }
    @ObservationIgnored private var decisionAttempts: [DecisionField: DecisionAttempt] = [:]
    private var changedDecisions: [DecisionField: (previous: String?, value: OCValue)] = [:]
    @ObservationIgnored var permissionGrantTask: Task<Void, Never>?
    @ObservationIgnored var taskDecisionScan: (id: UUID, task: Task<Bool?, Never>)?
    var scannedTaskDecisionOwners: [String: UUID] = [:]
    struct FolderDecisionRead {
        let revision: UInt64
        let started: ContinuousClock.Instant
        let owners: Set<String>
        let decisions: [String: [OCTaskDecision]]
    }
    @ObservationIgnored var folderDecisionReads: [String: FolderDecisionRead] = [:]
    @ObservationIgnored var nativeDecisionChecks: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private(set) var decisionEventRevision: UInt64 = 0
    @ObservationIgnored private var decisionOwnerChanges: [String: UInt64] = [:]
    @ObservationIgnored private var unnamedDecisionChange: UInt64 = 0
    /// The last event that settled or asked something without naming its conversation.
    @ObservationIgnored private var unnamedDecisionEvent: UInt64 = 0
    @ObservationIgnored var pendingDecisionRechecks = Set<String>()
    @ObservationIgnored var resolvedTaskDecisions = Set<ResolvedTaskDecision>()
    struct ResolvedTaskDecision: Hashable {
        let kind: OCTaskDecision.Kind
        let request: String
        let owner: String?
    }

    func wasResolved(_ decision: OCTaskDecision) -> Bool {
        resolvedTaskDecisions.contains(.init(kind: decision.kind, request: decision.requestID, owner: decision.sessionID))
            || resolvedTaskDecisions.contains(.init(kind: decision.kind, request: decision.requestID, owner: nil))
    }

    func reloadTasks() { taskRevision &+= 1 }
    func reloadTaskSchedules() { taskScheduleRevision &+= 1 }

    /// Keeps the last known plan when the server can't be reached.
    @discardableResult
    func readPlan(_ directory: String, waitForPlugin: Bool = true) async -> Bool {
        let epoch = taskConnectionEpoch
        let change = taskWaitPlanChanges[directory]
        let config = taskWaitPlanConfig
        do {
            let plan = try await OCPlan.read(api, directory: directory, waitForPlugin: waitForPlugin)
            guard !deactivated, !Task.isCancelled, taskConnectionEpoch == epoch,
                  taskWaitPlanChanges[directory] == change, taskWaitPlanConfig == config else { return false }
            if plans[directory] != plan { plans[directory] = plan }
            taskWaits.keepPlan(plan, in: directory)
            refreshTaskWaits()
            return true
        } catch { return false }
    }

    func canChangeDecision(_ line: OCPlacedDecisions, from session: OCSession) -> Bool {
        guard isOnline, line.place == session.id, session.archivedAt == nil else { return false }
        if sessions.contains(where: { ($0.id == line.place || $0.id == line.sessionID) && $0.archivedAt != nil }) { return false }
        if line.sessionID == session.id { return true }
        if let worker = openThread(line.sessionID) { return worker.session.archivedAt == nil }
        return taskDirectory?.tasks.contains { $0.id == line.sessionID } == true
    }

    func decisionAnswer(_ field: String, on line: OCPlacedDecisions) -> OCValue? {
        let key = DecisionField(sessionID: line.sessionID, question: line.id, field: field)
        // A parent has no worker history. In the worker itself a newer native message wins.
        if let local = changedDecisions[key], line.changes[field] == nil || line.changes[field]?.messageID == local.previous {
            return local.value
        }
        return line.answer(field)
    }

    func sendDecisionChange(_ change: OCDecisionChange, text: String, line: OCPlacedDecisions, from session: OCSession) async throws {
        guard canChangeDecision(line, from: session) else { throw OCError("This conversation is unavailable.") }
        let key = DecisionField(sessionID: line.sessionID, question: change.question, field: change.field)
        let previous = line.changes[change.field]?.messageID
        let attempt: DecisionAttempt
        // A lost receipt can appear in history before the retry. Another edit supersedes it.
        if let prior = decisionAttempts[key], prior.change == change,
           previous == nil || previous == prior.previous || previous == prior.id {
            attempt = prior
        } else {
            attempt = DecisionAttempt(previous: previous, change: change, text: text, offers: offers(in: line.sessionID))
            decisionAttempts[key] = attempt
        }
        try await client.send(line.sessionID, messageID: attempt.id, text: attempt.text,
                              offers: attempt.offers, decisionChange: attempt.change)
        guard decisionAttempts[key]?.id == attempt.id else { return }
        decisionAttempts[key] = nil
        changedDecisions[key] = (attempt.previous, change.value)
    }

    // Route hints only. The board always reads the current requests from OpenCode.
    struct TaskDecisionHint: Equatable {
        let sessionID: String
        // A repeated event can arrive while a session or decision snapshot is in flight.
        private let receipt = UUID()
    }
    private(set) var requestOwners: [String: TaskDecisionHint] = [:]
    var taskDecisionOwners: Set<String> { Set(requestOwners.values.map(\.sessionID)) }

    func reconcileTaskDecisionHints(_ observed: [String: TaskDecisionHint], valid: Set<String>,
                                    verified: Set<String>, decisions: [String: [OCTaskDecision]]) {
        for (id, hint) in observed where requestOwners[id] == hint {
            let owner = hint.sessionID
            if !valid.contains(owner) || (verified.contains(owner) && decisions[owner]?.contains(where: { $0.requestID == id }) != true) {
                requestOwners[id] = nil
            }
        }
    }
    private(set) var artifactRevision: UInt64 = 0
    private var reviewRevisions: [String: UInt64] = [:]
    private var reviewConnection: UInt64 = 0
    private(set) var mockupDeliveryRevision: UInt64 = 0
    func mockupReviewRevision(for artifact: String) -> UInt64 { reviewConnection &+ (reviewRevisions[artifact] ?? 0) }
    func mockupReviewsChanged(_ artifact: String) { reviewRevisions[artifact, default: 0] &+= 1 }
    func showsArtifactDelivery(_ delivery: OCArtifactItem.Delivery?) -> Bool {
        guard let delivery else { return true }
        if let source = retainedThreads[delivery.session] ?? openThread(delivery.session) {
            return source.historyVisibilityReady && !source.messageDeletions.removedIDs.contains(delivery.message)
        }
        return recent.first(where: { $0.id == delivery.session })?.deleted?.removedIDs.contains(delivery.message) != true
    }

    func showsMockupQuestion(_ row: OCValue, in session: String) -> Bool {
        showsArtifactDelivery(OCMockupReview.Question(row)?.delivery(in: session))
    }

    func confirmsMockupDelivery(_ delivery: OCArtifactItem.Delivery?) async throws -> Bool {
        guard let delivery else { return true }
        guard !deactivated else { return false }
        let revision = mockupDeliveryRevision
        let source = retainedThreads[delivery.session] ?? openThread(delivery.session)
        let session: OCSession
        if let source {
            session = source.session
        } else {
            session = try await client.session(delivery.session)
        }
        let removed = try await OCMessageDeletions.readForReview(api: api, session: session)
        guard !Task.isCancelled, !deactivated, revision == mockupDeliveryRevision else { return false }
        if let removed { return !removed.contains(delivery.message) }
        let saved = removed == nil && source == nil && profile != OCServerSelection.localID
            ? await OCConversationCopy.load(session.id, profile: profile)?.deletedMessages : nil
        guard !Task.isCancelled, !deactivated, revision == mockupDeliveryRevision else { return false }
        if let saved, saved.matches(session), saved.removedIDs.contains(delivery.message) { return false }
        return showsArtifactDelivery(delivery)
    }
    private var deletedArtifacts: Set<OCArtifactItem.Source> = []
    /// OpenCode doesn't always tell about a change that was made here.
    func artifactsChanged(deleting item: OCArtifactItem? = nil) {
        if let item, case .published = item.source {
            deletedArtifacts.insert(item.id)
            OCArtifactPins.set(false, item, profile: profile)
            OCArtifactOpeningCopy.forget(item, api: api)
        }
        artifactRevision &+= 1
    }

    func availableArtifacts(_ items: [OCArtifactItem]) -> [OCArtifactItem] {
        items.filter { !deletedArtifacts.contains($0.id) }
    }
    /// Passwords and codes that conversations on this server are waiting for.
    private(set) var secretRequests: [OCSecretRequest] = []
    /// Steps on the server's screen that conversations are waiting for.
    private(set) var takeoverAsks: [OCTakeoverAsk] = []
    private(set) var proactiveRevision: UInt64 = 0
    let suggestions = OCPlacedSuggestions()
    let starts = OCTaskStarts()
    var busy: Bool { isOnline && !active.isEmpty }
    @ObservationIgnored private var listRead: Task<Void, Never>?
    @ObservationIgnored private var needsList = false
    @ObservationIgnored private var returnToChannels = false
    let rootUnread = OCRootUnread()
    @ObservationIgnored private var unreadSidebarIDs = Set<String>()
    @ObservationIgnored var unreadWrites: [String: (key: UUID, task: Task<Void, Error>)] = [:]
    private(set) var hasDirectorySnapshot = false
    /// What the first finished directory read saw. Held for this connection so
    /// a dropped stream or cancelled read never decides first-run setup again.
    private(set) var firstDirectoryRead: OCLearnFirstRead = .pending

    /// A conversation is open or saved in this workspace's directory.
    var hasChats: Bool {
        if thread != nil { return true }
        return sessions.contains { $0.parentID == nil && $0.archivedAt == nil }
    }

    @ObservationIgnored private(set) var artifactCheckpoint: OCArtifactReturn?
    @ObservationIgnored private var artifactWritePending = false
    @ObservationIgnored private var eventRefresh: [RefreshKind: Task<Void, Never>] = [:]
    var isRefreshingFromEvents: Bool { !eventRefresh.isEmpty }
    @ObservationIgnored private var dirty: Set<RefreshKind> = []
    /// Lists that couldn't be read when they changed.
    @ObservationIgnored private var missed: Set<RefreshKind> = []
    /// When each failed read may be tried again, and how long it waits after that.
    @ObservationIgnored private var retries: [RefreshKind: (at: ContinuousClock.Instant, wait: Duration)] = [:]
    /// The first wait after a failed read, before each following wait doubles.
    @ObservationIgnored var retryPause: Duration = .seconds(1)
    @ObservationIgnored private var needsActivity = false
    @ObservationIgnored private var activityRead: Task<Set<String>, Error>?
    @ObservationIgnored private var retainedThreads: [String: OCThread] = [:]
    @ObservationIgnored private var savedOutboxRead: Task<Void, Never>?
    @ObservationIgnored private var readSavedOutbox = false
    /// What recently open conversations last showed, newest last, so coming back doesn't start with an empty screen.
    @ObservationIgnored private var recent: [(id: String, messages: [OCMessage], children: [OCSession], deleted: OCMessageDeletionCopy?,
                                              place: OCReadingPlace?, end: String?)] = []
    private static let recentLimit = 8
    @ObservationIgnored private var shells: [String: OCTerminalShells] = [:]
    @ObservationIgnored private var openGeneration = UUID()
    private var pendingOpen: UUID?
    @ObservationIgnored weak var voiceShortcutLaunch: OCVoiceShortcutLaunch?
    /// A shortcut must not replace a newer navigation, even before its chat has opened.
    var navigationGeneration: UUID? { pendingOpen == nil ? openGeneration : nil }
    @ObservationIgnored private var eventReader: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var streamOwner: UUID?
    @ObservationIgnored private var streamSentInitialSnapshot = false
    @ObservationIgnored private var backgroundStreamGreeting: OCValue?
    @ObservationIgnored private var streamReadReceiptEpoch: UInt64 = 0
    @ObservationIgnored var reconnectTimeout: TimeInterval = 10
    private(set) var connectionEpoch: UInt64 = 0
    @ObservationIgnored private var claudeSelectionRevision: UInt64 = 0
    private var unconfirmedClaudeSelections: [String: UInt64] = [:]
    // Native read acknowledgements do not change time.updated. A list or
    // task snapshot already in flight can still carry the old watermark.
    @ObservationIgnored private var confirmedViews: [String: Int] = [:] {
        didSet { taskPresentationRevision &+= 1 }
    }
    var taskViewWatermarks: [String: Int] { confirmedViews }
    @ObservationIgnored private var awaitingSessionRefresh = Set<String>()
    func isAwaitingSessionRefresh(_ id: String) -> Bool { awaitingSessionRefresh.contains(id) }
    @ObservationIgnored private(set) var deactivated = false
    // A conversation opened from the saved snapshot may since have been
    // archived or deleted on another device.
    @ObservationIgnored private var restoredIDs: Set<String> = []
    @ObservationIgnored private var launchSelection: (id: String, generation: UUID)?
    @ObservationIgnored private var selectionKey: String { "unbound.selected." + profile }
    var lastSelectedRootID: String? { UserDefaults.ocProfile(profile).string(forKey: selectionKey) }
    #if os(macOS)
    let chromeBridge = OCChromeClientMCP()
    @ObservationIgnored private var chromeProjectDirectories: [String: String]?
    @ObservationIgnored private var chromeProjectRead: Task<Void, Never>?
    @ObservationIgnored private var chromeRootBySession: [String: String] = [:]
    @ObservationIgnored private var chromeLocationHints: [String: (root: String, directory: String)] = [:]
    #endif

    private enum RefreshKind: CaseIterable {
        case list, selection, activity, thread, decisions, catalogs, tasks, background, artifacts, proactive, secrets, takeovers, others, schedules
    }

    private enum BackgroundVoiceEvent: String {
        case archived = "session.archived", deleted = "session.deleted", moved = "session.moved"
        case succeeded = "session.execution.succeeded", failed = "session.execution.failed"
        case interrupted = "session.execution.interrupted", idle = "session.idle"
    }

    init(api: OCAPI, profile: String, snapshot: OCLaunchSnapshot? = nil, voiceSettings: OCVoiceSettingsStore? = nil) {
        self.api = api
        self.profile = profile
        self.voiceSettings = voiceSettings
        let catalogs = OCCatalogChanges()
        self.catalogs = catalogs
        taskModels = OCTaskModels(api: api, catalogs: catalogs)
        proposals = OCProposalController(api: api, profile: profile)
        let defaults = UserDefaults.ocProfile(profile)
        showsFollowUps = defaults.object(forKey: "unbound.replyOffers." + profile) as? Bool ?? true
        moreProactive = defaults.object(forKey: "unbound.moreProactive." + profile) as? Bool ?? true
        client = OCSessionClient(api: api)
        watch = OCWatch(client: client)
        replySpeech = OCReplySpeech(profile: profile, defaults: defaults)
        artifactCheckpoint = snapshot?.artifact
        #if os(macOS)
        if !api.isDemo { chromeBridge.configure(api: api, profile: profile, isOnline: false) }
        #endif
        if let snapshot { restore(snapshot) }
        watch.offers = { [weak self] in self?.offers(in: $0) ?? .off }
        watch.pendingTakeovers = { [weak self] in self?.takeoverAsks ?? [] }
        pullRequests.ready = { [weak self] in self.map { $0.isOnline && !$0.deactivated && $0.home != nil } ?? false }
        pullRequests.read = { [weak self, api] asked in
            guard let home = self?.home else { return [:] }
            return try await OCGitHub(command: OCServerCommand(api: api, directory: home)).pullRequests(asked)
        }
    }

    private func restore(_ snapshot: OCLaunchSnapshot) {
        let rows = snapshot.sessions.compactMap { try? OCSession(raw: $0) }
        // A newer selection may have been saved before its history and directory were read.
        let preferred = lastSelectedRootID
        guard let row = rows.first(where: { $0.id == preferred })
            ?? rows.first(where: { $0.id == snapshot.conversationID })
            ?? rows.first(where: { $0.appearance.primary })
            ?? rows.first else { return }
        home = snapshot.home
        sessions = rows
        directoryArchived = false
        let missing = preferred.flatMap { $0 == row.id ? nil : $0 }
        select(row, readMetadata: true, remembering: missing == nil)
        if let missing { launchSelection = (missing, openGeneration) }
        restoredIDs = Set(rows.map(\.id))
        awaitingSessionRefresh.formUnion(restoredIDs)
        checking = false
        if row.id == snapshot.conversationID {
            thread?.readingPlace = snapshot.readingPlace
            thread?.transcriptEndMessage = snapshot.readingPlace == nil ? snapshot.transcriptEndMessage : nil
            thread?.restore(messages: snapshot.messages.compactMap { try? OCMessage(raw: $0) },
                            children: snapshot.children.compactMap { try? OCSession(raw: $0) }, deletedMessages: snapshot.deletedMessages)
            // This same-profile launch snapshot already carries the chosen
            // conversation's visibility beside its native rows.
            if snapshot.deletedMessages?.matches(row) != false {
                thread?.finishLoadingConversationCopy(nil)
            }
        }
    }

    /// Save only what OpenCode confirmed, from the ordinary channel list.
    func saveSnapshot(waiting: Bool = false) {
        guard profile != OCServerSelection.localID, !deactivated, !showArchived, let origin = boardThread, origin.loaded,
              origin.historyVisibilityReady, origin.session.archivedAt == nil,
              sessions.contains(where: { $0.id == origin.id }) else { return }
        let (home, sessions, id, rows, children) = (home, sessions, origin.id, origin.contiguousHistory, origin.childSessions)
        let artifact = artifactCheckpoint
        let deleted = origin.deletedMessageCopy
        let readingPlace = origin.readingPlace
        let transcriptEndMessage = readingPlace == nil ? origin.transcriptEndMessage : nil
        // Measuring and encoding a long conversation takes a moment. The screen must not wait for it.
        OCLaunchSnapshot.save(profile: profile, waiting: waiting) {
            var snapshot = OCLaunchSnapshot(home: home, sessions: sessions, conversationID: id, messages: rows, children: children,
                                            deletedMessages: deleted, readingPlace: readingPlace)
            snapshot.artifact = artifact
            snapshot.transcriptEndMessage = transcriptEndMessage
            return snapshot
        }
    }

    func saveArtifact(_ artifact: OCArtifactReturn?) {
        guard !deactivated, artifactCheckpoint != artifact else { return }
        artifactCheckpoint = artifact
        artifactWritePending = true
        OCLaunchSnapshot.saveArtifact(artifact, profile: profile)
    }

    func finishArtifactCheckpoint() {
        guard artifactWritePending else { return }
        OCLaunchSnapshot.finishWrites()
        artifactWritePending = false
    }

    #if os(macOS)
    func syncChromeBridge() {
        // Tasks started here outlive reconnecting, so they must not keep its
        // shorter limit.
        OCAPI.$readTimeout.withValue(nil) { updateChromeBridge() }
    }

    private func updateChromeBridge() {
        guard !deactivated, !api.isDemo else { return }
        chromeBridge.configure(api: api, profile: profile, isOnline: isOnline)
        guard chromeBridge.enabled, isOnline else {
            chromeRootBySession.removeAll()
            chromeLocationHints.removeAll()
            return
        }
        if chromeProjectDirectories == nil, chromeProjectRead == nil {
            chromeProjectRead = Task { [weak self, api] in
                let result = try? await api.get("/api/project")
                guard let self, !Task.isCancelled, !self.deactivated else { return }
                self.chromeProjectRead = nil
                guard let result, case .array(let projects) = result else { return }
                self.chromeProjectDirectories = [:]
                for project in projects { self.updateChromeProjectDirectory(project) }
                self.syncChromeBridge()
            }
        }
        let routes = chromeWorkspaceRoutes(projectDirectories: chromeProjectDirectories ?? [:])
        chromeRootBySession = routes.roots
        chromeBridge.updateDirectories(routes.directories)
    }

    func chromeWorkspaceRoutes(projectDirectories: [String: String])
        -> (directories: [String], roots: [String: String]) {
        var eligibleRoots = Set<String>()
        var known: [String: String] = [:]
        // A Chrome connection keeps its folder loaded on the server, with every plugin and
        // connection in it. So only work that is running or open in the app now gets one.
        // A conversation that has been idle for hours does not, even if it ran today.
        let current = ([selected, taskVisit?.origin.session].compactMap { $0 }
            + retainedThreads.values.filter(\.hasPendingDelivery).map(\.session)).filter { $0.archivedAt == nil }
        var paths = current.compactMap(\.directory)
        if let home { paths.append(home) }
        var seen = Set<String>()
        for row in current + sessions + (taskDirectory?.channels ?? []) where row.parentID == nil {
            guard seen.insert(row.id).inserted, row.archivedAt == nil else { continue }
            let canonical = row.projectID.flatMap { projectDirectories[$0] }
            let nativeProjectRoot = row.isSidebarRoot && canonical != nil && canonical == row.directory
            guard row.isSidebarChannel || nativeProjectRoot
                || current.contains(where: { $0.id == row.id }) || selectedChannelID == row.id
                || (active.contains(row.id) && chromeRootBySession[row.id] != nil) else { continue }
            eligibleRoots.insert(row.id)
            known[row.id] = row.id
            let inUse = active.contains(row.id) || selectedChannelID == row.id || current.contains { $0.id == row.id }
            if inUse, let directory = row.directory { paths.append(directory) }
        }
        for task in taskDirectory?.tasks ?? [] where eligibleRoots.contains(task.channel.id) {
            known[task.id] = task.channel.id
            // Idle historical tasks need no separate location until opened or resumed.
            if active.contains(task.id) || current.contains(where: { $0.id == task.id }), let directory = task.session.directory {
                paths.append(directory)
            }
        }
        for (id, hint) in chromeLocationHints where eligibleRoots.contains(hint.root) {
            known[id] = hint.root
            paths.append(hint.directory)
        }
        return (paths, known)
    }

    private func updateChromeProjectDirectory(_ project: OCValue) {
        guard let id = project["id"].string else { return }
        let name = project["name"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
        if project["time"]["archived"] == .null, name?.isEmpty == false || project["vcs"].string?.isEmpty == false {
            chromeProjectDirectories?[id] = project["canonical"].string
        } else {
            chromeProjectDirectories?[id] = nil
        }
    }

    private func acceptChromeEvent(_ kind: String, event: OCValue) {
        guard chromeBridge.enabled, isOnline else { return }
        let data = event["data"]
        if kind == "project.updated", let id = data["id"].string, chromeProjectDirectories != nil {
            let previous = chromeProjectDirectories?[id]
            updateChromeProjectDirectory(data)
            if previous != chromeProjectDirectories?[id] { syncChromeBridge() }
            return
        }
        guard let id = data["sessionID"].string else { return }
        switch kind {
        case "session.archived", "session.deleted", "session.moved":
            chromeBridge.invalidateParentChainCache()
        default: break
        }
        switch kind {
        case "session.created", "session.moved", "session.execution.started":
            let row = chromeSession(id)
            let parent = data["parentID"].string ?? row?.parentID
            guard let root = chromeRootBySession[id] ?? parent.flatMap({ chromeRootBySession[$0] }) ?? chromeRoot(for: id),
                  let path = data["location"]["directory"].string ?? event["location"]["directory"].string ?? row?.directory,
                  path.hasPrefix("/") else { return }
            if chromeLocationHints[id]?.directory != path, chromeLocationHints.count < 128 || chromeLocationHints[id] != nil {
                chromeLocationHints[id] = (root, path)
                syncChromeBridge()
            }
        case "session.archived", "session.deleted", "session.idle", "session.execution.succeeded",
             "session.execution.failed", "session.execution.interrupted":
            if chromeLocationHints.removeValue(forKey: id) != nil { syncChromeBridge() }
        default: break
        }
    }

    /// A start event names only the conversation. Find its folder and channel among what the app already shows.
    private func chromeSession(_ id: String) -> OCSession? {
        if selected?.id == id { return selected }
        if let row = sessions.first(where: { $0.id == id }) { return row }
        if let row = taskDirectory?.channels.first(where: { $0.id == id }) { return row }
        if let task = taskDirectory?.tasks.first(where: { $0.id == id }) { return task.session }
        if let row = taskInventory.row(id) { return row }
        return retainedThreads[id]?.session
    }

    private func chromeRoot(for id: String) -> String? {
        var seen = Set<String>()
        var current = id
        while seen.insert(current).inserted {
            if let root = chromeRootBySession[current] { return root }
            guard let row = chromeSession(current) else { return nil }
            guard let parent = row.parentID else { return row.id }
            current = parent
        }
        return nil
    }
    #endif

    func noteUserNavigation() {
        if !deactivated { voiceShortcutLaunch?.userNavigated() }
    }

    func select(_ row: OCSession, clearingUnread: Bool = true, choosing: Bool = true) {
        if choosing { noteUserNavigation() }
        select(row, readMetadata: true)
        if clearingUnread { reopened(row) }
    }

    /// The owner came back to a conversation they had marked unread. If the server
    /// can't be reached, the mark stays until the next time.
    private func reopened(_ row: OCSession) {
        clearUnreadMark(row)
    }

    /// The owner explicitly brought the open conversation into view.
    func clearSelectedUnreadMark() {
        guard let selected else { return }
        let current = sessions.first { $0.id == selected.id } ?? selected
        guard current.isMarkedUnread || unreadWrites[current.id] != nil else { return }
        reopened(current)
    }

    func openTask(_ item: OCTaskRecord, fromBoard: Bool, clearingUnread: Bool = true, choosing: Bool = true) {
        guard !deactivated, let current = thread, item.session.archivedAt == nil else { return }
        if choosing { noteUserNavigation() }
        let origin = taskVisit?.origin ?? current
        taskVisit = TaskVisit(origin: origin, item: item, fromBoard: taskVisit?.fromBoard == true || fromBoard)
        select(item.session, readMetadata: true, keepingVisit: true)
        if clearingUnread { reopened(item.session) }
    }

    func closeTask(choosing: Bool = true) {
        guard !deactivated, let origin = taskVisit?.origin else { return }
        if choosing { noteUserNavigation() }
        taskVisit = nil
        let latest = sessions.first { $0.id == origin.id } ?? origin.session
        select(latest, readMetadata: true)
        changed([.thread])
    }

    /// Dictation goes on while the owner moves around the app, so it is known here.
    var editorHoldsMicrophone: Bool {
        editorDictation?.holdsMicrophone == true
    }

    func dictating(_ draft: OCSpokenDraft) {
        if draft.dictation.listening, editorHoldsMicrophone { draft.dictation.cancel(); return }
        if draft.isNewTask { keepTaskDictation(draft.dictation, for: draft.session.id) }
        trackDictation(draft.dictation)
        // Whichever draft gets the microphone is the one leaving the app must reach.
        draft.dictation.announce(on: microphoneSign, into: draft.title) { [weak self] in
            guard let self, !self.deactivated, draft.dictation.control.phase == .recording else { return }
            // Only one draft has the microphone. A second one can't take it from the first.
            if let current = self.spokenDraft, current.dictation !== draft.dictation, current.dictation.listening {
                draft.dictation.cancel()
                return
            }
            if self.editorHoldsMicrophone {
                draft.dictation.cancel()
                return
            }
            if draft.dictation.listening { self.replySpeech.stop() }
            // What the last call had to say makes room for the dictation.
            self.dismissVoice()
            self.spokenDraft = draft
        }
        // Only one draft has the microphone. A second one can't take it from the first.
        if let current = spokenDraft, current.dictation !== draft.dictation, current.dictation.listening { return }
        if draft.dictation.listening { replySpeech.stop() }
        // What the last call had to say makes room for the dictation.
        dismissVoice()
        spokenDraft = draft
    }

    func canDictateEditor(_ dictation: OCDictation) -> Bool {
        !deactivated && isOnline && voice?.hasMicrophone != true && !dictationHoldsMicrophone(except: dictation) &&
            (editorDictation === dictation || editorDictation?.busy != true)
    }

    func dictatingEditor(_ dictation: OCDictation, onSettled: (@MainActor () -> Void)? = nil) {
        guard canDictateEditor(dictation) else {
            dictation.cancel()
            return
        }
        trackDictation(dictation)
        replySpeech.stop()
        editorDictation = dictation
        dictation.onSettled = { [weak self, weak dictation] in
            onSettled?()
            guard let self, let dictation, editorDictation === dictation else { return }
            editorDictation = nil
        }
    }

    /// A new-task composer can still be finishing or waiting for retry after another chat gets the microphone.
    private func keepTaskDictation(_ dictation: OCDictation, for id: String) {
        taskDictations[id] = dictation
        dictation.onSettled = { [weak self, weak dictation] in
            guard let self, let dictation, !dictation.ownsDraft, taskDictations[id] === dictation else { return }
            taskDictations[id] = nil
        }
    }

    func dictate(into destination: OCDictation.Destination, in thread: OCThread) {
        guard !thread.draftReadFailed else { return }
        let visit = visit(to: thread)
        dictating(.init(dictation: thread.dictation, destination: destination, session: visit?.item.session ?? thread.session,
                        visit: visit))
    }

    private func visit(to thread: OCThread) -> OCSpokenDraft.Visit? {
        guard let visit = taskVisit, visit.item.id == thread.id else { return nil }
        return .init(origin: visit.origin.session, item: visit.item, fromBoard: visit.fromBoard)
    }

    /// Starts talking with a conversation. One call at a time has the microphone.
    @discardableResult
    func startVoice(in thread: OCThread, makePeer: @escaping @MainActor () -> any OCLiveAudioPeer) -> Task<Void, Never>? {
        guard !deactivated, voice == nil || voice?.phase == .ended || voice?.phase == .unavailable else { return nil }
        replySpeech.stop()
        let call = OCLiveCall(workspace: self, thread: thread, visit: visit(to: thread), makePeer: makePeer)
        call.onEnded = { [weak self, weak call] in
            guard let self, let call, voice === call else { return }
            if sceneInBackground { stopEventReader() }
            if call.issue == nil { voice = nil }
        }
        voice = call
        // A dictation in any chat ends here and keeps its words, also one that hasn't reached the microphone yet.
        pruneDictations()
        for dictation in Array(trackedDictations.values) { dictation.leave() }
        editorDictation?.leave()
        return Task {
            await OCVoiceRecorder.stopForVoice()
            await call.load()
        }
    }

    func moveVoice(to thread: OCThread) { voice?.move(to: thread, visit: visit(to: thread)) }

    /// Puts away what a call that is over had to say.
    func dismissVoice() {
        if voice?.phase == .ended || voice?.phase == .unavailable { voice = nil }
    }

    /// Goes to the conversation live voice talks with, or to the one that needs an answer first.
    func openVoice(choosing: Bool = true) {
        guard let voice, !deactivated else { return }
        if choosing { noteUserNavigation() }
        let place = voice.asking.flatMap { $0.thread.id == activeID ? nil : $0 } ?? voice.place
        reopen(place.visit?.item.session ?? place.thread.session, visit: place.visit)
    }

    /// Belongs to this chat, so a dictation can finish and send after another one opens.
    func dictationDestination(in thread: OCThread, origin: String? = nil) -> OCDictation.Destination {
        let visit = taskVisit?.item.id == thread.id ? taskVisit : nil
        let correction = thread.composer.editing?.correction
        let reply = thread.composer.replyTo
        let visitorFeedback = thread.composer.visitorFeedback
        let place = OCKeptRecording.Place(profile: profile, sessionID: thread.id, originID: origin ?? visit?.origin.id,
                                          correctionID: correction?.messageID, visitorReview: thread.visitorDictationKey)
        return .init(text: Binding(get: { thread.composer.text }, set: { thread.composer.text = $0 }),
                     save: { thread.saveDraft() }, send: nil,
                     place: place, acceptsWords: { thread.acceptsDictation(for: place) },
                     acceptsQuietWords: { [weak self] in
                         guard let self, !deactivated, thread.session.archivedAt == nil,
                               self.thread === thread || shownOrigin === thread else { return false }
                         return thread.composer.editing?.correction == correction
                             && thread.composer.replyTo == reply && thread.composer.visitorFeedback == visitorFeedback
                     }) {
            let draft = thread.composer
            return .init(text: draft.text) { text in
                guard thread.submitDictatedDraft(text: text) else { return false }
                Task { await self.refresh() }
                return true
            }
        }
    }

    /// Finishes the dictations this app was closed during. What can't be finished now waits for the next connection.
    func recoverDictations(in folder: URL = OCKeptRecording.folder) async {
        guard !recoveringDictations else { return }
        recoveringDictations = true
        defer { recoveringDictations = false }
        for recording in OCKeptRecording.waiting(profile: profile, in: folder) {
            let place = recording.place
            guard let session = await dictatedSession(place.sessionID), !deactivated else { continue }
            defer { if !place.isNewTask { pruneThread(session.id) } }
            var visit: OCSpokenDraft.Visit?
            if let id = place.originID {
                guard let origin = await dictatedSession(id), !deactivated else { continue }
                visit = .init(origin: origin, item: .init(session: session, channel: origin, status: .idle, decision: nil),
                              fromBoard: true)
            }
            let dictation: OCDictation, destination: OCDictation.Destination
            let checkpoint: OCKeptRecording.Checkpoint?
            if place.isNewTask {
                let draft = OCTaskDraftState.open(.init(profile: profile, parentID: session.id))
                checkpoint = draft.draft.recordingCheckpoints?.first { $0.recording == recording.id }
                guard draft.canWriteDraft || checkpoint?.finished == true else { continue }
                dictation = draft.dictation
                destination = draft.dictationDestination(start: { try await self.start($0) })
            } else {
                let thread = retainThread(session)
                checkpoint = thread.savedRecordingCheckpoint(recording.id)
                guard thread.canRecoverDictation(for: place) || checkpoint?.finished == true else { continue }
                dictation = thread.dictation
                destination = dictationDestination(in: thread, origin: place.originID)
            }
            let directory = session.directory ?? ""
            let service = OCTranscriptionClient(api: api).dictation(directory: directory,
                                                                    preference: .success(recording.dictation))
            guard dictation.recover(recording, scope: .init(server: api.scopeID, directory: directory, context: session.id),
                                    to: destination, checkpoint: checkpoint, resolve: service.resolve, transcribe: service.transcribe,
                                    probe: service.probe) else { continue }
            if spokenDraft?.state == nil {
                dictating(.init(dictation: dictation, destination: destination, session: session, visit: visit,
                                isNewTask: place.isNewTask))
            } else if place.isNewTask {
                keepTaskDictation(dictation, for: session.id)
            }
        }
    }

    private func dictatedSession(_ id: String) async -> OCSession? {
        var session = sessions.first { $0.id == id }
        if session == nil { session = try? await client.session(id) }
        return session?.archivedAt == nil ? session : nil
    }

    func forgetSavedSpokenDraft(_ dictation: OCDictation) {
        if spokenDraft?.dictation === dictation, spokenDraft?.state == .saved { spokenDraft = nil }
    }

    /// Ends the dictation and brings its whole draft into another chat's message box.
    @discardableResult
    func moveSpokenDraft(to chat: OCThread) -> Task<Void, Never>? {
        guard chat.canAcceptSpokenDraft, let draft = spokenDraft, draft.dictation !== chat.dictation,
              draft.isNewTask || draft.session.id != chat.id,
              retainedThreads[chat.id] === chat else { return nil }
        if case .moving = draft.move { return nil }
        let moving = OCSpokenDraft.Move.moving(to: chat.id, id: UUID())
        spokenDraft?.move = moving
        draft.dictation.leave()
        return Task {
            defer {
                if spokenDraft?.move == moving { spokenDraft?.move = draft.move }
                if !draft.isNewTask { pruneThread(draft.session.id) }
                pruneThread(chat.id)
            }
            await draft.dictation.settled()
            guard !Task.isCancelled, spokenDraft?.move == moving, retainedThreads[chat.id] === chat,
                  chat.canAcceptSpokenDraft, draft.dictation.issue == nil, !draft.dictation.control.canRetry else { return }
            var source = draft.destination
            if !draft.isNewTask, let current = retainedThreads[draft.session.id], current.dictation !== draft.dictation {
                source = dictationDestination(in: current)
            }
            guard source.acceptsWords() else { return }
            let words = source.text.wrappedValue
            let movedWords: String
            if case let .cleanupFailed(savedWords) = draft.move {
                movedWords = savedWords
            } else {
                guard words.contains(where: { !$0.isWhitespace }) else { return }
                guard chat.appendMovedDictation(words) else {
                    spokenDraft?.move = .saveFailed
                    return
                }
                movedWords = words
            }
            // A retry clears only the source text that made it into the other draft.
            let remaining = words == movedWords ? "" : words
            guard (words == remaining || source.write(remaining)), source.save() else {
                if words != remaining { _ = source.write(words) }
                spokenDraft?.move = .cleanupFailed(movedWords)
                return
            }
            spokenDraft = nil
        }
    }

    /// Goes back to the chat the owner dictated into.
    func openSpokenDraft() {
        guard let draft = spokenDraft, !deactivated else { return }
        noteUserNavigation()
        if draft.isNewTask {
            if boardThread?.id != draft.session.id { select(draft.session) } else { closeTask() }
        } else {
            reopen(draft.session, visit: draft.visit)
        }
    }

    private func reopen(_ session: OCSession, visit: OCSpokenDraft.Visit?) {
        if taskVisit?.origin.id == session.id {
            closeTask(choosing: false)
        } else if activeID != session.id {
            if let visit {
                if boardThread?.id != visit.origin.id {
                    // Only passing through, so the channel stays marked unread.
                    select(sessions.first { $0.id == visit.origin.id } ?? visit.origin, readMetadata: true)
                }
                openTask(visit.item, fromBoard: visit.fromBoard, choosing: false)
            } else {
                select(sessions.first { $0.id == session.id } ?? session, choosing: false)
            }
        }
    }

    /// Back in the chat with the words, its own message box shows them.
    private func forgetShownDraft() {
        if let draft = spokenDraft, !draft.isNewTask, draft.session.id == activeID, draft.state == .saved { spokenDraft = nil }
    }

    private func select(_ row: OCSession, readMetadata: Bool, keepingVisit: Bool = false, remembering: Bool = true) {
        guard !deactivated else { return }
        let row = preservingConfirmedView(row)
        let previous = thread
        let previousOrigin = shownOrigin
        defer {
            // A task's originating chat stays mounted in case it is shown beside it.
            for chat in [previous, previousOrigin].compactMap({ $0 })
                where chat !== thread && chat !== shownOrigin && chat !== taskVisit?.origin {
                guard !readerThreads.contains(where: { $0 === chat }) else { continue }
                chat.dictation.discardQuietTake()
            }
            forgetShownDraft()
        }
        if !keepingVisit, let visit = taskVisit {
            taskVisit = nil
            if row.id != visit.origin.id { pruneThread(visit.origin.id) }
            else { changed([.thread]) }
        }
        defer { if readMetadata, isOnline, selectionOutsideList { changed([.selection]) } }
        openGeneration = UUID()
        pendingOpen = nil
        if remembering, row.parentID == nil, row.archivedAt == nil {
            UserDefaults.ocProfile(profile).set(row.id, forKey: selectionKey)
        }
        if selected?.id == row.id, thread?.id == row.id {
            refreshSelectedSession(with: row)
            return
        }
        selected = row
        if let previous, !readerThreads.contains(where: { $0 === previous }) {
            previous.leavesTranscript?()
        }
        previous?.flushDraft()
        thread = retainThread(row)
        cancelVisibleDecisionScan()
        if isOnline { refreshVisibleWorkerDecisions() }
        if let thread, thread.connected {
            thread.messageDeletions.invalidate()
        }
        if let previous { pruneThread(previous.id) }
        #if os(macOS)
        if chromeBridge.enabled { syncChromeBridge() }
        #endif
    }

    private func retainThread(_ row: OCSession) -> OCThread {
        if let retained = retainedThreads[row.id] {
            retained.session = row
            return retained
        }
        let next = OCThread(client: client, session: row, profile: profile) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.readActivity()
        }
        #if os(macOS)
        next.lassoActivityIsCurrent = { [weak self, id = row.id] in
            guard let self, isOnline, thread?.id == id, active.isEmpty else { return false }
            // A busy event can already be queued for the next snapshot.
            return eventRefresh[.activity] == nil && eventRefresh[.thread] == nil
                && !missed.contains(.activity) && !missed.contains(.thread)
        }
        #endif
        next.replyTaskLocationGuard = { [weak self] directory in
            await self?.replyTaskLocationGuard(in: directory)
        }
        next.cachedChild = { [weak self] id in
            guard let self else { return nil }
            return taskInventory.currentRow(id, epoch: taskConnectionEpoch)
        }
        next.confirmChildView = { [weak self] row in self?.confirmedView(for: row) ?? row }
        next.offerStyle = { [weak self] in self?.offerStyle ?? .off }
        next.onAssistantModel = { [weak self] observed in self?.taskModels.observe(observed, for: row.id) }
        next.onDeliverySettled = { [weak self] in self?.pruneThread($0) }
        next.onDeletionProjectionChanged = { [weak self, weak next] in
            guard let self, let next, retainedThreads[next.id] === next else { return }
            remember(next)
            if boardThread === next { saveSnapshot() }
        }
        if let shown = recent.first(where: { $0.id == row.id }) {
            next.readingPlace = shown.place
            next.transcriptEndMessage = shown.end
            next.restore(messages: shown.messages, children: shown.children, deletedMessages: shown.deleted)
        } else if profile != OCServerSelection.localID {
            next.beginLoadingConversationCopy()
            Task { [weak self, weak next, profile] in
                let copy = await OCConversationCopy.load(row.id, profile: profile)
                guard let next else { return }
                next.finishLoadingConversationCopy(copy)
                if let self, retainedThreads[row.id] === next { pruneThread(row.id) }
            }
        }
        retainedThreads[row.id] = next
        return next
    }

    func canDeleteMessages(in chat: OCThread) -> Bool {
        isOnline && (thread === chat || shownOrigin === chat) && !active.contains(chat.id)
            && !requestOwners.values.contains { $0.sessionID == chat.id }
    }

    private func pruneThread(_ id: String) {
        // Moving the words still needs to save changes to the original draft.
        if let draft = spokenDraft, !draft.isNewTask, draft.session.id == id,
           draft.dictation.arrivedUnseen || draft.move != nil { return }
        // Reopening the destination while dictation finishes has to show the same composer.
        if case let .moving(destination, _) = spokenDraft?.move, destination == id { return }
        guard selected?.id != id, taskVisit?.origin.id != id, !readerThreads.contains(where: { $0.id == id }),
              let thread = retainedThreads[id], !thread.isNeeded, !thread.keepsHistoryUntilCopyLoaded else { return }
        retainedThreads.removeValue(forKey: id)
        remember(thread)
        thread.onDeletionProjectionChanged = nil
        thread.deactivate()
    }

    private func remember(_ thread: OCThread) {
        guard thread.historyVisibilityReady, !thread.rows.isEmpty else { return }
        let rows = thread.contiguousHistory
        recent.removeAll { $0.id == thread.id }
        let deleted = thread.deletedMessageCopy
        let place = thread.readingPlace
        let end = place == nil ? thread.transcriptEndMessage : nil
        recent.append((thread.id, Self.recentRows(rows, removedIDs: deleted?.removedIDs ?? [], from: place?.message),
                       thread.childSessions, deleted, place, end))
        if recent.count > Self.recentLimit { recent.removeFirst() }
        // A conversation deleted elsewhere can still be open here. Its words don't go back on the disk.
        let listed = taskInventory.rows.isEmpty || taskInventory.rows.contains { $0.id == thread.id }
        if thread.loaded, listed, profile != OCServerSelection.localID {
            OCConversationCopy.save(thread.id, profile: profile, messages: rows, children: thread.childSessions,
                                    deletedMessages: deleted, readingPlace: place, transcriptEndMessage: end)
        }
    }

    static func recentRows(_ rows: [OCMessage], limit: Int = 60, removedIDs: Set<String> = [], from place: String? = nil) -> [OCMessage] {
        OCLaunchSnapshot.recent(rows, maximumBytes: nil, minimumRows: limit, removedIDs: removedIDs, from: place)
    }

    /// Opens a chat whose row was just read and verified from this server.
    func openVerified(_ row: OCSession) {
        guard !deactivated else { return }
        select(confirmedView(for: row), readMetadata: false)
        reopened(row)
    }

    func open(_ id: String, choosing: Bool = true) async {
        if choosing { noteUserNavigation() }
        _ = await open(id, containingChannel: false, while: { true })
    }

    /// A tap on an alert waits for a slow server instead of giving up. False when the owner went somewhere else meanwhile.
    func openForDecision(_ id: String) async -> Bool {
        if !sessions.contains(where: { $0.id == id }), let row = knownRow(id) {
            openVerified(row)
            return true
        }
        let before = activeID
        _ = await open(id, containingChannel: false, limits: [reconnectTimeout, 30, 90], while: { true })
        return activeID == id || activeID == before
    }

    /// Cold task links can point to a child of another task, not directly to the channel.
    func openTaskChannel(_ parentID: String, while stillOpening: () -> Bool) async -> String? {
        await open(parentID, containingChannel: true, while: stillOpening)
    }

    private func open(_ id: String, containingChannel: Bool, limits: [TimeInterval] = [],
                      while stillOpening: () -> Bool) async -> String? {
        guard !deactivated, !Task.isCancelled, stillOpening() else { return nil }
        if let found = sessions.first(where: { $0.id == id }), !containingChannel || found.parentID == nil {
            select(found, clearingUnread: !containingChannel, choosing: false)
            return found.id
        }
        let key = UUID()
        let epoch = connectionEpoch
        openGeneration = key
        pendingOpen = key
        defer { if pendingOpen == key { pendingOpen = nil } }
        func current() -> Bool {
            !deactivated && !Task.isCancelled && key == openGeneration && epoch == connectionEpoch && stillOpening()
        }
        do {
            var next = id
            var visited: Set<String> = []
            while visited.insert(next).inserted, current() {
                let found: OCSession
                if let cached = sessions.first(where: { $0.id == next }) { found = cached }
                else { found = try await session(next, limits: limits, while: current) }
                guard current() else { return nil }
                if containingChannel, let parent = found.parentID {
                    next = parent
                    continue
                }
                select(confirmedView(for: found), readMetadata: false)
                if !containingChannel { reopened(found) }
                return found.id
            }
        } catch {
            if current() { self.error = OCServerSelection.explain(error) }
        }
        return nil
    }

    private func session(_ id: String, limits: [TimeInterval], while current: () -> Bool) async throws -> OCSession {
        for limit in limits.dropLast() {
            do {
                return try await OCAPI.$readTimeout.withValue(limit) { try await client.session(id) }
            } catch let error as OCError where error.missingSessionID == id {
                throw error
            } catch {
                guard current() else { throw error }
                try await Task.sleep(for: .seconds(1))
                guard current() else { throw error }
            }
        }
        guard let last = limits.last else { return try await client.session(id) }
        return try await OCAPI.$readTimeout.withValue(last) { try await client.session(id) }
    }

    func refresh() async {
        async let activity: Void = refreshActivity()
        await refreshList()
        await activity
    }

    func refreshSidebar() async {
        rootUnread.reset()
        taskInventory.expire()
        reloadTasks()
        for chat in [thread, shownOrigin].compactMap({ $0 }) { chat.refreshChildren(reconcile: true) }
        await refresh()
    }

    private func refreshList() async {
        guard !deactivated, !Task.isCancelled else { return }
        if let listRead {
            needsList = true
            await listRead.value
            return
        }
        let epoch = connectionEpoch
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.connectionEpoch == epoch { self.listRead = nil }
                if self.checking { self.checking = false }
            }
            await self.readDirectory(epoch: epoch)
        }
        listRead = task
        await task.value
    }

    /// The folder that holds "Projects". The main conversation is often a project folder in there itself.
    static func projectsParent(of folder: String) -> String {
        let parts = folder.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 3, parts[parts.count - 2] == "Projects", parts.last?.isEmpty == false else { return folder }
        return parts.dropLast(2).joined(separator: "/")
    }

    private func readDirectory(epoch: UInt64) async {
        repeat {
            needsList = false
            let wasArchived = showArchived
            let returning = returnToChannels
            let archived = wasArchived && !returning
            let selectionReadAt = claudeSelectionRevision
            do {
                // The connection may have been closed before this read got its turn.
                try requireConnection(epoch)
                async let place = api.get("/api/location")
                var cursor: String?
                var seen = Set<String>()
                var ids = Set<String>()
                var list: [OCSession] = []
                repeat {
                    try requireConnection(epoch)
                    let page = try await client.list(parentID: archived ? nil : "null", cursor: cursor,
                                                     limit: OCSessionClient.wholeList, archived: archived)
                    list.append(contentsOf: page.rows.filter { ids.insert($0.id).inserted })
                    cursor = page.next
                    if let cursor, !seen.insert(cursor).inserted { throw OCError("OpenCode repeated a page of conversations.") }
                } while cursor != nil
                let root = try await place
                try requireConnection(epoch)
                guard showArchived == wasArchived, returnToChannels == returning else { needsList = true; continue }
                let previous = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { current, _ in current })
                list = list.map { row in
                    let current = hasDirectorySnapshot && !awaitingSessionRefresh.contains(row.id) ? previous[row.id] : nil
                    return preservingConfirmedView(preferredSession(confirmedView(for: row), over: current))
                }
                // New projects go beside the main conversation. OpenCode's own default folder can change with how it was started.
                // The archive leaves that conversation out, so opening it keeps the folder already known.
                let main = Self.projectsParent(of: list.first { $0.archivedAt == nil && $0.isSidebarChannel && $0.appearance.primary }?.directory ?? "")
                let directory = !main.isEmpty ? main : (archived ? home : nil) ?? root["directory"].string
                if home != directory { home = directory }
                if sessions != list { sessions = list }
                directoryArchived = archived
                if returning { showArchived = false }
                if let row = list.first(where: { $0.id == activeID }) {
                    // Refresh metadata without invalidating a newer explicit selection.
                    refreshSelectedSession(with: row, fromServer: true)
                }
                if let row = list.first(where: { $0.id == taskVisit?.origin.id }) { refreshOrigin(with: row, fromServer: true) }
                awaitingSessionRefresh.subtract(list.map(\.id))
                if !unconfirmedClaudeSelections.isEmpty {
                    let pending = unconfirmedClaudeSelections.filter { id, revision in
                        revision > selectionReadAt || !ids.contains(id)
                    }
                    if pending != unconfirmedClaudeSelections { unconfirmedClaudeSelections = pending }
                }
                // Only the ordinary list can show that a saved conversation is gone.
                if !archived, !restoredIDs.isEmpty {
                    if let id = activeID, restoredIDs.contains(id), !ids.contains(id) {
                        selected = nil
                        thread = nil
                        retainedThreads.removeValue(forKey: id)?.deactivate()
                    }
                    restoredIDs = []
                }
                if !archived, let saved = launchSelection {
                    launchSelection = nil
                    if saved.generation == openGeneration, pendingOpen == nil {
                        if let row = list.first(where: { $0.id == saved.id }) {
                            select(row, readMetadata: true)
                        } else if let selected {
                            UserDefaults.ocProfile(profile).set(selected.id, forKey: selectionKey)
                        }
                    }
                }
                if selected == nil, pendingOpen == nil, !archived,
                   let row = list.first(where: { $0.id == UserDefaults.ocProfile(profile).string(forKey: selectionKey) })
                       ?? list.first(where: { $0.appearance.primary }) ?? list.first {
                    select(row, readMetadata: true)
                }
                hasDirectorySnapshot = true
                if !archived { findSavedOutbox(in: list, epoch: epoch) }
                if firstDirectoryRead == .pending, !archived {
                    firstDirectoryRead = hasChats ? .chats : .empty
                }
                refreshRootUnread()
                missed.remove(.list)
                if error != nil { error = nil }
                #if os(macOS)
                syncChromeBridge()
                #endif
            } catch {
                if !deactivated, !Task.isCancelled, epoch == connectionEpoch {
                    guard showArchived == wasArchived, returnToChannels == returning else { needsList = true; continue }
                    if (error as? URLError)?.code == .timedOut { missed.insert(.list) }
                    else { markDisconnected(reason: OCServerSelection.explain(error)) }
                }
            }
        } while needsList && !Task.isCancelled && !deactivated
    }

    func readActivity() async throws -> Set<String> {
        let epoch = connectionEpoch
        try requireConnection(epoch)
        if let activityRead {
            needsActivity = true
            let result = try await activityRead.value
            try requireConnection(epoch)
            return result
        }
        let read = Task { [weak self, client] in
            defer { if self?.connectionEpoch == epoch { self?.activityRead = nil } }
            do {
                guard let self else { throw CancellationError() }
                var result: Set<String>
                repeat {
                    try self.requireConnection(epoch)
                    self.needsActivity = false
                    result = Set(try await client.active().keys)
                    try self.requireConnection(epoch)
                } while self.needsActivity
                #if os(macOS)
                let chromeActivityChanged = self.active != result || !self.isOnline
                #endif
                if self.active != result { self.active = result }
                if !self.isOnline {
                    self.isOnline = true
                }
                self.refreshRootUnread()
                self.missed.remove(.activity)
                #if os(macOS)
                if chromeActivityChanged { self.syncChromeBridge() }
                #endif
                return result
            } catch {
                if let self, !Task.isCancelled, !self.deactivated, self.connectionEpoch == epoch {
                    if (error as? URLError)?.code == .timedOut { self.missed.insert(.activity) }
                    else { self.markDisconnected(reason: OCServerSelection.explain(error)) }
                }
                throw error
            }
        }
        activityRead = read
        let result = try await read.value
        try requireConnection(epoch)
        return result
    }

    private func refreshActivity() async {
        _ = try? await readActivity()
    }

    private func requireConnection(_ epoch: UInt64) throws {
        try Task.checkCancellation()
        guard !deactivated, epoch == connectionEpoch else { throw CancellationError() }
    }

    func acceptSession(_ row: OCSession) {
        guard !deactivated else { return }
        let row = confirmedView(for: row)
        if let index = sessions.firstIndex(where: { $0.id == row.id }) {
            let existing = awaitingSessionRefresh.contains(row.id) ? nil : sessions[index]
            let current = preservingConfirmedView(preferredSession(row, over: existing))
            if sessions[index] != current { sessions[index] = current }
        }
        refreshSelectedSession(with: row, fromServer: true)
        refreshOrigin(with: row, fromServer: true)
        let resolved = sessions.first { $0.id == row.id }
            ?? (selected?.id == row.id ? selected : nil)
            ?? (thread?.id == row.id ? thread?.session : nil)
            ?? row
        if resolved.archivedAt != nil { stopDictationForArchived(row.id) }
        awaitingSessionRefresh.remove(row.id)
        refreshRootUnread()
    }

    private func preferredSession(_ incoming: OCSession, over current: OCSession?) -> OCSession {
        guard let current else { return incoming }
        let old = current.updatedAt ?? .distantPast, new = incoming.updatedAt ?? .distantPast
        // Execution's idle projection also keeps time.updated unchanged.
        if old > new || (old == new && current.raw["revert"] == incoming.raw["revert"]
                         && (current.idleAt ?? .distantPast) > (incoming.idleAt ?? .distantPast)) { return current }
        return incoming
    }

    private func refreshOrigin(with row: OCSession, fromServer: Bool = false) {
        guard let origin = taskVisit?.origin, origin.id == row.id else { return }
        let fresh = fromServer && awaitingSessionRefresh.remove(row.id) != nil
        let current = preservingConfirmedView(preferredSession(row, over: fresh ? nil : origin.session))
        if origin.session != current { origin.session = current }
        if fromServer { origin.freshSessionRevision &+= 1 }
    }

    private func stopDictationForArchived(_ id: String) {
        if let chat = retainedThreads[id] ?? (thread?.id == id ? thread : nil), chat.dictation.busy || chat.dictation.control.canRetry {
            chat.dictation.leave()
        }
        if let draft = spokenDraft, !draft.isNewTask, draft.session.id == id { draft.dictation.leave() }
    }

    private func refreshSelectedSession(with row: OCSession, fromServer: Bool = false) {
        guard let selected, selected.id == row.id else { return }
        let fresh = fromServer && awaitingSessionRefresh.remove(row.id) != nil
        let current = preservingConfirmedView(preferredSession(row, over: fresh ? nil : selected))
        if selected != current { self.selected = current }
        if let chat = thread, chat.id == current.id {
            if chat.session != current { chat.session = current }
            if fromServer { chat.freshSessionRevision &+= 1 }
        }
        #if os(macOS)
        if chromeBridge.enabled, selected.directory != current.directory || selected.archivedAt != current.archivedAt {
            syncChromeBridge()
        }
        #endif
    }

    /// Only server evidence advances the local read position; a /view 204 can be a no-op.
    func confirmedView(for row: OCSession) -> OCSession {
        if let idle = row.raw["time"]["viewed"].int, idle > (confirmedViews[row.id] ?? 0) {
            confirmedViews[row.id] = idle
        }
        return preservingConfirmedView(row)
    }

    private func preservingConfirmedView(_ row: OCSession) -> OCSession {
        confirmedViews[row.id].map { row.viewed(through: $0) } ?? row
    }

    private func acceptViewed(_ event: OCValue) -> Bool {
        let data = event["data"]
        guard let id = data["sessionID"].string, !id.isEmpty, let idle = data["idle"].int, idle > 0,
              event["durable"]["aggregateID"].string == id, event["durable"]["seq"].int != nil else { return false }
        // The task directory can confirm a view before an equal or older
        // receipt arrives. The other copies still need the confirmed value.
        let confirmed = max(confirmedViews[id] ?? 0, idle)
        confirmedViews[id] = confirmed
        func reconcile(_ rows: [OCSession]) -> [OCSession]? {
            var result: [OCSession]?
            for index in rows.indices where rows[index].id == id {
                let updated = rows[index].viewed(through: confirmed)
                guard updated != rows[index] else { continue }
                if result == nil { result = rows }
                result?[index] = updated
            }
            return result
        }
        if let updated = reconcile(sessions) { sessions = updated }
        if let selected, selected.id == id {
            let updated = selected.viewed(through: confirmed)
            if selected != updated { self.selected = updated }
        }
        var seen = Set<ObjectIdentifier>()
        let threads = [thread, taskVisit?.origin].compactMap { $0 } + Array(retainedThreads.values)
        for thread in threads where seen.insert(ObjectIdentifier(thread)).inserted {
            if thread.id == id {
                let updated = thread.session.viewed(through: confirmed)
                if thread.session != updated { thread.session = updated }
            }
            if let children = reconcile(thread.childSessions) { thread.childSessions = children }
        }
        for index in recent.indices {
            if let children = reconcile(recent[index].children) { recent[index].children = children }
        }
        if let visit = taskVisit {
            let item = visit.item.viewed(id, through: confirmed)
            if item != visit.item { taskVisit = TaskVisit(origin: visit.origin, item: item, fromBoard: visit.fromBoard) }
        }
        if let taskDirectory, let updated = taskDirectory.viewed(id, through: confirmed) {
            self.taskDirectory = updated
        }
        refreshRootUnread()
        return true
    }

    private var selectionOutsideList: Bool {
        guard let selected else { return false }
        return selected.parentID != nil || (selected.archivedAt != nil) != showArchived
    }

    private func readSelectedSession() async {
        guard let id = activeID, !deactivated, !Task.isCancelled else { return }
        let generation = openGeneration
        let epoch = connectionEpoch
        if let row = try? await client.session(id), generation == openGeneration,
           epoch == connectionEpoch, !Task.isCancelled {
            acceptSession(row)
        }
    }

    @MainActor
    final class CreationAttempt {
        let id: String
        let directory: String
        fileprivate let home: String
        fileprivate let makesFolder: Bool
        fileprivate var prepared = false
        fileprivate var repositoriesReady = true

        fileprivate init(home: String, folder: String?) {
            let id = OCSessionClient.newSessionID()
            self.id = id
            self.home = home
            makesFolder = folder == nil
            directory = folder ?? (home as NSString).appendingPathComponent("Projects/" + String(id.dropFirst(4)))
        }
    }

    func creationAttempt(folder: String?) throws -> CreationAttempt {
        guard let home else { throw OCError("Reconnect to OpenCode and enter a project name.") }
        if let folder, !folder.hasPrefix("/") { throw OCError("Choose an absolute folder on the OpenCode computer.") }
        return CreationAttempt(home: home, folder: folder)
    }

    /// Create an ordinary OpenCode session. Each newly named project gets
    /// its own folder, even when another project has the same display name.
    func create(title: String, folder: String? = nil, instructions: String = "",
                appearance: OCSidebarPresentation = .init(), repositories: [OCRepository] = [],
                attempt: CreationAttempt? = nil) async throws {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !deactivated, !name.isEmpty, isOnline else { throw OCError("Reconnect to OpenCode and enter a project name.") }
        try Task.checkCancellation()
        let attempt = try attempt ?? creationAttempt(folder: folder)
        noteUserNavigation()
        let generation = UUID()
        openGeneration = generation
        pendingOpen = generation
        defer { if pendingOpen == generation { pendingOpen = nil } }
        if !attempt.prepared {
            if attempt.makesFolder {
                let filename = attempt.directory + "/AGENTS.md"
                var query = OCAPI.location(attempt.home)
                query["path"] = filename
                let response = try await api.upload(Data(instructions.utf8), to: "/api/experimental/fs/write", query: query)
                guard response["data"]["path"].string == filename else {
                    throw OCError("OpenCode didn’t confirm the new project folder.")
                }
                try Task.checkCancellation()
                guard !deactivated else { throw CancellationError() }
                attempt.repositoriesReady = try await addRepositories(repositories, for: attempt)
            }
            // The session may already be using these files by the time a lost reply is retried.
            attempt.prepared = true
        } else if attempt.makesFolder, !attempt.repositoriesReady {
            let project = OCProjectRepositories(api: api, directory: attempt.directory, home: attempt.home)
            await project.load()
            attempt.repositoriesReady = project.copiesReady(for: repositories)
        }
        try Task.checkCancellation()
        guard !deactivated else { throw CancellationError() }
        let item = try await client.create(directory: attempt.directory, id: attempt.id, title: name, metadata: appearance.metadata())
        try Task.checkCancellation()
        guard !deactivated else { throw CancellationError() }
        var repositoryError: Error?
        // Other chats already use this folder, so its settings change only once the new one is there.
        if !attempt.makesFolder {
            do { attempt.repositoriesReady = try await addRepositories(repositories, for: attempt) }
            catch { repositoryError = error }
            try Task.checkCancellation()
            guard !deactivated else { throw CancellationError() }
        }
        if !attempt.repositoriesReady || repositoryError != nil {
            let notice = String(localized: "The chat is ready, but adding its repositories didn’t finish. Check them in the project’s settings.")
            repositoryNotices[item.id] = repositoryError.map { notice + " " + OCServerSelection.explain($0) } ?? notice
        }
        if generation == openGeneration {
            showArchived = false
            select(item)
        }
        await refresh()
    }

    private func addRepositories(_ repositories: [OCRepository], for attempt: CreationAttempt) async throws -> Bool {
        try await OCProjectRepositories(api: api, directory: attempt.directory, home: attempt.home).add(repositories)
    }

    func update(_ session: OCSession, fields: OCValue, confirmed: ((OCSession) -> Void)? = nil) async throws {
        try Task.checkCancellation()
        guard !deactivated else { throw CancellationError() }
        if fields["archived"] == .bool(true), activeID == session.id { noteUserNavigation() }
        try await api.send("PATCH", "/api/session/" + OCAPI.segment(session.id), body: fields)
        taskInventory.changed([session.id])
        try Task.checkCancellation()
        guard !deactivated else { throw CancellationError() }
        let current = try await client.session(session.id)
        try Task.checkCancellation()
        guard !deactivated else { throw CancellationError() }
        acceptSession(current)
        confirmed?(current)
        if fields["archived"] == .bool(true), current.archivedAt != nil, activeID == current.id {
            if taskVisit?.origin.id != current.id, taskVisit != nil { closeTask(choosing: false); await refresh(); return }
            taskVisit = nil
            thread?.flushDraft()
            selected = nil
            thread = nil
            pruneThread(current.id)
        }
        // Keep the archive visible until a restored conversation has a fresh channels list.
        if fields["archived"] == .bool(false), current.archivedAt == nil, showArchived { returnToChannels = true }
        await refresh()
    }

    /// OpenCode deletes the conversation's tasks with it.
    func delete(_ session: OCSession) async throws {
        defer { reloadTasks() }
        try Task.checkCancellation()
        guard !deactivated else { throw CancellationError() }
        if isOpen(session.id) { noteUserNavigation() }
        try await api.send("DELETE", "/api/session/" + OCAPI.segment(session.id))
        taskInventory.expire()
        guard !deactivated else { throw CancellationError() }
        retire(session.id)
        await refresh()
    }

    private func retire(_ id: String) {
        requestOwners = requestOwners.filter { $0.value.sessionID != id }
        if let visit = taskVisit {
            // An open task goes with its own channel, which isn't always the one it was opened from.
            let gone = visit.item.id == id || visit.item.channel.id == id
            if visit.origin.id == id { taskVisit = nil } else if gone { closeTask(choosing: false) }
            if gone { drop(visit.item.id) }
        }
        drop(id)
    }

    /// A task goes with the conversation that started it and with its channel.
    private func endVoice(in id: String, _ reason: String) {
        guard let voice, voice.isOn else { return }
        voice.invalidatePlaces(in: id, reason: reason)
    }

    func voiceChannelID(for sessionID: String) -> String? { taskDirectory?.tasks.first { $0.id == sessionID }?.channel.id }

    /// A missing list page does not retire a session or its read state.
    private func drop(_ id: String) {
        confirmedViews[id] = nil
        awaitingSessionRefresh.remove(id)
        unconfirmedClaudeSelections.removeValue(forKey: id)
        taskContinuations[id] = nil
        continuationReads.removeValue(forKey: id)?.task.cancel()
        if confirmedTaskRun?.run.session.id == id { confirmedTaskRun = nil }
        repositoryNotices[id] = nil
        endVoice(in: id, "Live voice ended because its conversation was deleted.")
        let taskDictation = taskDictations.removeValue(forKey: id)
        taskDictation?.cancel()
        if let draft = spokenDraft, draft.session.id == id {
            if draft.dictation !== taskDictation { draft.dictation.cancel() }
            spokenDraft = nil
        }
        if activeID == id {
            selected = nil
            thread = nil
        }
        readerChats = readerChats.filter { !$0.value.threads.contains(where: { $0.id == id }) }
        retainedThreads.removeValue(forKey: id)?.deactivate()
        recent.removeAll { $0.id == id }
        OCConversationCopy.remove(id, profile: profile)
        sessions.removeAll { $0.id == id }
    }

    func synchronize(chat: OCThread? = nil, waitForDecisions: Bool = true) async {
        guard !Task.isCancelled, !deactivated else { return }
        checkPendingApprovals()
        if let thread = chat ?? self.thread {
            async let directory: Void = refreshList()
            async let selection: Void = selectionOutsideList ? readSelectedSession() : ()
            await thread.synchronize(reconcileChildren: true, waitForDecisions: waitForDecisions)
            _ = await (directory, selection)
        } else {
            await refreshList()
            if let thread {
                refreshVisibleWorkerDecisions()
                await thread.synchronize(reconcileChildren: true, waitForDecisions: waitForDecisions)
            }
            else { await refreshActivity() }
        }
    }

    /// Shells stay with the workspace, so closing a screen never ends one.
    func terminals(in directory: String) -> OCTerminalShells {
        if let open = shells[directory] { return open }
        let open = OCTerminalShells(pty: OCPty(api: api, directory: directory))
        shells[directory] = open
        return open
    }

    func deactivate() {
        guard !deactivated else { return }
        deactivated = true
        replySpeech.stop()
        for open in shells.values { open.disconnect() }
        shells.removeAll()
        proposals.close()
        pullRequests.stop()
        watch.close()
        stopEventReader()
        pendingOpen = nil
        openGeneration = UUID()
        markDisconnected()
        taskVisit = nil
        editorDictation?.cancel()
        spokenDraft?.dictation.leave()
        // The recording waits on this device. Its words must not go to a server the owner has left.
        spokenDraft?.dictation.cancel()
        let unfinishedTasks = taskDictations.values
        taskDictations.removeAll()
        for dictation in Array(trackedDictations.values) where dictation !== spokenDraft?.dictation { dictation.cancel() }
        for dictation in Array(unfinishedTasks) where dictation !== spokenDraft?.dictation { dictation.cancel() }
        trackedDictations.removeAll()
        spokenDraft = nil
        voice?.end()
        voice = nil
        for thread in retainedThreads.values { thread.deactivate() }
        retainedThreads.removeAll()
        readerChats.removeAll()
        for slot in permissionSlots.values { slot.submission.invalidate() }
        permissionSlots.removeAll()
        recent.removeAll()
        #if os(macOS)
        chromeProjectRead?.cancel()
        chromeProjectRead = nil
        chromeBridge.deactivate()
        #endif
    }

    func enterBackground(requiresVoiceStopControl: Bool) {
        #if os(iOS)
        lastBackgroundedAt = .now
        #endif
        sceneInBackground = true
        leaveAppDictations()
        voice?.enterBackground(requiresStopControl: requiresVoiceStopControl)
        // Keep the existing native stream while live so it can deliver voice
        // results. It stops driving the rest of the workspace in the background.
        if voice?.isOngoing == true {
            saveSnapshot()
            let keepsCurrentStream = streamReadReceiptEpoch == connectionEpoch
            pauseReads()
            // The same stream still supplies foreground read receipts after the call returns.
            if keepsCurrentStream { streamReadReceiptEpoch = connectionEpoch }
        } else {
            suspend()
        }
        // An approval or question from before background is not live on return.
        for chat in retainedThreads.values { chat.clearDecisionLists() }
    }

    func enterForeground() {
        let returning = sceneInBackground
        sceneInBackground = false
        #if os(iOS)
        // A connection asleep for an event heartbeat may no longer carry
        // requests. Don't make the first foreground reads wait for its timeout.
        if returning, streamOwner == nil, let left = lastBackgroundedAt, left.duration(to: .now) >= .seconds(15) {
            api.leaveConnection()
        }
        lastBackgroundedAt = nil
        #endif
        if returning {
            OCAPI.$readTimeout.withValue(reconnectTimeout) {
                thread?.refreshDecisionLists()
                shownOrigin?.refreshDecisionLists()
                refreshVisibleWorkerDecisions()
            }
            checkPendingApprovals(again: true)
        }
        returnToAppDictations()
        for chat in retainedThreads.values where chat.draftReadFailed { chat.retryOpeningDraft() }
        voice?.enterForeground()
        guard returning else { return }
        // A live voice stream stays open while other foreground events are discarded.
        mockupDeliveryRevision &+= 1
        for chat in [thread, shownOrigin].compactMap({ $0 }) { chat.messageDeletions.invalidate() }
        defer { backgroundStreamGreeting = nil }
        if streamOwner != nil {
            // If the stream survived, it won't send another initial snapshot.
            taskWaitPlanConfig &+= 1
            changed(Set(RefreshKind.allCases))
            if streamSentInitialSnapshot {
                if let backgroundStreamGreeting { visitorChanges.accept(backgroundStreamGreeting) }
                else { visitorChanges.refreshOpenInboxes() }
            }
        } else {
            // Background EOF can finish the task before the view sees its disabled state.
            eventReaderGeneration &+= 1
        }
    }

    func eventReaderID(sceneOutsideBackground: Bool) -> UInt64? {
        ((sceneOutsideBackground && !sceneInBackground) || voice?.isOngoing == true) ? eventReaderGeneration : nil
    }

    // Cancelling a reader (for example, when iOS suspends a scene) says
    // nothing about the hub. Invalidate late reads but leave the last good
    // snapshot intact until the next read succeeds or actually fails.
    func suspend() {
        saveSnapshot()
        stopEventReader()
        pauseReads()
    }

    private func pauseReads() {
        if !deactivated { keepApprovals() }
        connectionEpoch &+= 1
        savedOutboxRead?.cancel()
        savedOutboxRead = nil
        rootUnread.reset()
        catalogs.invalidateClaudeModels()
        catalogs.sidebarProjectIDs = []
        unconfirmedClaudeSelections.removeAll()
        replySpeech.forgetLiveTurn()
        confirmedViews.removeAll()
        // Another cached row can be selected before the first fresh list
        // response. Its old version must not outrank the restored server.
        awaitingSessionRefresh = Set(sessions.map(\.id))
        awaitingSessionRefresh.formUnion(retainedThreads.keys)
        awaitingSessionRefresh.formUnion([selected?.id, taskVisit?.origin.id].compactMap { $0 })
        if let taskDirectory {
            awaitingSessionRefresh.formUnion(taskDirectory.channels.map(\.id))
            awaitingSessionRefresh.formUnion(taskDirectory.tasks.map(\.id))
        }
        eventRefresh.values.forEach { $0.cancel() }
        eventRefresh.removeAll()
        dirty.removeAll()
        taskRetry?.cancel()
        taskRetry = nil
        boardRead?.task.cancel()
        boardRead = nil
        resolvedTaskDecisions.removeAll()
        // A transient list or activity error need not close the event stream.
        // Don't discard inventory changes that OpenCode already delivered.
        if deactivated { catalogs.discard() } else if !sceneInBackground { catalogs.publish() }
        listRead?.cancel()
        listRead = nil
        needsList = false
        hasDirectorySnapshot = false
        activityRead?.cancel()
        activityRead = nil
        needsActivity = false
        continuationReads.values.forEach { $0.task.cancel() }
        continuationReads.removeAll()
        confirmedTaskRun = nil
        taskLocationScope = nil
        taskLocationShutdowns.removeAll()
        verifiedTaskDecisionOwners.removeAll()
        if !earlyTaskDecisions.isEmpty { earlyTaskDecisions.removeAll() }
        cancelVisibleDecisionScan()
        taskDecisionScan?.task.cancel()
        decisionRecheck?.cancel()
        decisionRecheck = nil
        if missesDecisions { missesDecisions = false }
        recentDecisionsIncomplete = nil
        failedRecentDecisionLocations.removeAll()
        scannedTaskDecisionOwners.removeAll()
        folderDecisionReads.removeAll()
        nativeDecisionChecks.removeAll()
        decisionOwnerChanges.removeAll()
        pendingDecisionRechecks.removeAll()
        unnamedDecisionChange = 0
        for thread in retainedThreads.values { thread.cancelSnapshot() }
    }

    func markDisconnected(reason: String? = nil) {
        pauseReads()
        // A live stream survives a failed list or activity read; its frames still belong to this connection.
        if streamOwner != nil { streamReadReceiptEpoch = connectionEpoch }
        if isOnline { unsettledAtDisconnect = active.union(taskDecisionOwners) }
        requestOwners.removeAll()
        if isOnline { isOnline = false }
        #if os(macOS)
        chromeBridge.suspend()
        chromeRootBySession.removeAll()
        chromeLocationHints.removeAll()
        #endif
        if !active.isEmpty { active = [] }
        for thread in retainedThreads.values {
            thread.markDisconnected()
            if let reason { thread.error = reason }
        }
        if let reason { error = reason }
    }

    private func changed(_ kinds: Set<RefreshKind>) {
        guard !deactivated, !sceneInBackground else { return }
        dirty.formUnion(kinds)
        for kind in kinds where eventRefresh[kind] == nil {
            let epoch = connectionEpoch
            eventRefresh[kind] = Task { [weak self] in
                defer { if self?.connectionEpoch == epoch { self?.eventRefresh[kind] = nil } }
                while !Task.isCancelled {
                    try? await Task.sleep(for: self?.pause(before: kind) ?? .zero)
                    guard let self, !Task.isCancelled, self.connectionEpoch == epoch else { return }
                    // The list was read during this pause, so what came after that read waits its own.
                    if kind == .background, self.dirty.contains(kind), self.pause(before: kind) > Self.shortPause { continue }
                    guard self.dirty.remove(kind) != nil else { return }
                    switch kind {
                    case .list: await self.refreshList()
                    case .selection: await self.readSelectedSession()
                    case .activity: await self.refreshActivity()
                    case .thread: await self.thread?.synchronize(afterEvent: true, waitForDecisions: false)
                    case .decisions:
                        for chat in [self.thread].compactMap({ $0 }) + self.otherThreads {
                            chat.refreshDecisionLists(onlyMissed: true)
                        }
                    case .catalogs: self.catalogs.publish()
                    case .tasks, .background: self.taskRevision &+= 1
                    case .schedules: self.reloadTaskSchedules()
                    case .artifacts: self.artifactRevision &+= 1
                    case .proactive: self.proactiveRevision &+= 1
                    case .secrets: await self.refreshSecrets()
                    case .takeovers: await self.refreshTakeovers()
                    case .others:
                        // The open conversation is read by its own refresh.
                        for thread in self.otherThreads { await thread.synchronize(afterEvent: true, waitForDecisions: false) }
                    }
                    guard self.dirty.contains(kind) else { return }
                }
            }
        }
    }

    /// Reads the task list again after a while when it, or a conversation in it, could not be read.
    func retryTasks() {
        guard let wait = taskInventory.retryWait(backgroundPause) else {
            taskRetry?.cancel()
            taskRetry = nil
            return
        }
        guard taskRetry == nil else { return }
        taskRetry = Task { [weak self] in
            guard (try? await Task.sleep(for: wait)) != nil, let self else { return }
            taskRetry = nil
            if taskInventory.misses > 0 { reloadTasks() }
        }
    }

    /// The first background change shows at once. Those that follow wait, so many working chats don't keep the list reading.
    private func pause(before kind: RefreshKind) -> Duration {
        guard kind == .background, let tasksChangedAt else { return Self.shortPause }
        return max(Self.shortPause, tasksChangedAt + backgroundPause - .now)
    }
    private static let shortPause = Duration.milliseconds(175)

    /// Whether a change only updates a task's row: a message for it, a note from a plugin, or a job that starts beside
    /// a running turn. A start, an end, a question and the owner's own marks never are.
    private func isBackground(_ kind: String, _ data: OCValue) -> Bool {
        switch kind {
        case "session.inbox.enqueued": return true
        case "session.metadata.updated":
            guard let id = data["sessionID"].string, let known = taskInventory.row(id) else { return false }
            return OCSession.ownerKeys.allSatisfy { data["metadata"][$0] == known.raw["metadata"][$0] }
        case "experimental.job.updated":
            return OCTaskJob(data["info"]) != nil && data["info"]["sessionID"].string.map(active.contains) == true
        default: return false
        }
    }

    /// Whether an event is about a worker's task. The sidebar's own list holds none, except in the archive.
    private func isAboutTask(_ data: OCValue) -> Bool {
        guard !showArchived, directoryArchived != true else { return false }
        if data["parentID"].string != nil { return true }
        guard let id = data["sessionID"].string else { return false }
        return taskDirectory?.tasks.contains { $0.id == id && $0.session.parentID != nil } == true
    }

    /// What still needs reads offscreen: a task's origin, live voice, or an unsettled send.
    private var otherThreads: [OCThread] {
        var seen = Set([thread?.id].compactMap { $0 })
        let sending = retainedThreads.values.filter(\.needsOffscreenDeliveryReads)
        return ([shownOrigin].compactMap { $0 } + readerThreads + (voice?.threads ?? []) + sending)
            .filter { seen.insert($0.id).inserted }
    }

    /// The sidebar opens just one chat on launch. Find the others with a saved
    /// FIFO head using the same scoped filenames as the draft writer.
    private func findSavedOutbox(in known: [OCSession], epoch: UInt64) {
        guard !sceneInBackground, !readSavedOutbox, savedOutboxRead == nil else { return }
        savedOutboxRead = Task { [weak self] in
            guard let self else { return }
            defer { if connectionEpoch == epoch { savedOutboxRead = nil } }
            let scan = await OCDraftFile.savedOutboxFiles()
            do {
                try requireConnection(epoch)
                var remaining = scan.files
                @MainActor func retainWaiting(_ rows: [OCSession]) {
                    var reads: Set<RefreshKind> = []
                    for row in rows where row.archivedAt == nil {
                        let name = OCDraftFile.path(profile: profile, id: row.id).lastPathComponent
                        guard remaining.remove(name) != nil else { continue }
                        let chat = retainedThreads[row.id] ?? retainThread(row)
                        if chat.needsOffscreenDeliveryReads { reads.insert(chat === thread ? .thread : .others) }
                        else { pruneThread(row.id) }
                    }
                    if !reads.isEmpty { changed(reads) }
                }
                retainWaiting(known)
                // An older draft only has an opaque filename. Match those
                // not found in the root list against the native task rows too.
                var cursor: String?
                var seen = Set<String>()
                while !remaining.isEmpty {
                    let page = try await client.list(cursor: cursor, limit: OCSessionClient.wholeList, archived: false,
                                                     requireComplete: true)
                    try requireConnection(epoch)
                    retainWaiting(page.rows)
                    guard let next = page.next else { break }
                    guard seen.insert(next).inserted else { throw OCError("OpenCode repeated a page of conversations.") }
                    cursor = next
                }
                readSavedOutbox = scan.complete
            } catch {
                // Don't consume the launch recovery if the read was cut off.
            }
        }
    }

    func reconcileOpenChildren() {
        for chat in [thread].compactMap({ $0 }) + otherThreads {
            chat.refreshChildren(reconcile: true)
        }
    }

    func decisionChanged(for id: String, since revision: UInt64) -> Bool {
        unnamedDecisionChange > revision || decisionEvent(for: id, since: revision)
    }

    /// Opening the event stream says nothing about one request, so a read on its way then still counts.
    func decisionEvent(for id: String, since revision: UInt64) -> Bool {
        unnamedDecisionEvent > revision || (decisionOwnerChanges[id] ?? 0) > revision
    }

    func refreshSecrets() async {
        let rows = try? await secretClient?.pending()
        guard !Task.isCancelled else { return }
        guard let rows else { missed.insert(.secrets); return }
        missed.remove(.secrets)
        if secretRequests != rows { secretRequests = rows }
    }

    /// The plugin keeps one list for the whole server, so any folder can read it.
    var serverScreens: OCServerChromeClient? {
        (thread?.session.directory ?? selected?.directory ?? home).map { OCServerChromeClient(api: api, directory: $0) }
    }

    func refreshTakeovers() async {
        let rows = try? await serverScreens?.asks()
        guard !Task.isCancelled else { return }
        guard let rows else { missed.insert(.takeovers); return }
        missed.remove(.takeovers)
        if takeoverAsks != rows { takeoverAsks = rows }
    }

    func takeovers(in session: String) -> [OCTakeoverAsk] {
        isOnline ? takeoverAsks.filter { $0.belongs(to: session) } : []
    }

    private func recoverSnapshots() {
        // A snapshot request can fail while the event stream stays open.
        // Retry only the stale snapshots on the next event or heartbeat.
        var recovery = missed
        if !isOnline || !hasDirectorySnapshot {
            recovery.formUnion([.list, .tasks, .artifacts, .proactive])
            if selectionOutsideList { recovery.insert(.selection) }
        }
        if !isOnline, thread == nil { recovery.insert(.activity) }
        if !isOnline || thread?.snapshotTimedOut == true || (thread?.connected == false && thread?.error != nil) {
            recovery.insert(.thread)
        }
        let others = otherThreads
        if thread?.hasMissedDecisionLists == true || others.contains(where: \.hasMissedDecisionLists) {
            recovery.insert(.decisions)
        }
        if others.contains(where: { $0.snapshotTimedOut || (!$0.connected && (!isOnline || $0.error != nil)) }) {
            recovery.insert(.others)
        }
        changed(due(recovery))
    }

    /// Events can come many times a second. A read that keeps failing waits longer each time, up to half a minute.
    private func due(_ failed: Set<RefreshKind>) -> Set<RefreshKind> {
        let now = ContinuousClock.now
        retries = retries.filter { failed.contains($0.key) }
        return failed.filter { kind in
            let last = retries[kind]
            if let last, now < last.at { return false }
            let wait = min(last.map { $0.wait * 2 } ?? retryPause, .seconds(30))
            retries[kind] = (now + wait, wait)
            return true
        }
    }

    func acceptEvent(_ event: OCValue, readReceiptEpoch: UInt64? = nil) {
        guard !deactivated, let kind = event["type"].string else { return }
        if sceneInBackground {
            if let kind = BackgroundVoiceEvent(rawValue: kind), let id = event["data"]["sessionID"].string {
                acceptBackgroundVoiceEvent(kind, sessionID: id)
            }
            return
        }
        let currentStream = readReceiptEpoch == nil || readReceiptEpoch == connectionEpoch
        recoverSnapshots()
        // A matching durable receipt only changes the view watermark. It
        // cannot change transcript, media or pending decisions.
        if kind == "session.viewed", currentStream,
           acceptViewed(event) { return }
        if currentStream {
            visitorChanges.accept(event)
            if kind == "server.connected" {
                replySpeech.forgetLiveTurn()
            } else if isOnline, event["durable"] != .null {
                let visible = selected?.archivedAt == nil ? activeID.flatMap {
                    OCOnScreen.shared.isShowing($0, in: self) && retainedThreads[$0]?.historyVisibilityReady != false ? $0 : nil
                } : nil
                replySpeech.accept(event, in: visible, canStart: canListen)
            }
        }
        watch.accept(kind, event["data"])
        if let (id, steps) = announcedSteps.accept(kind, event["data"]) { followSteps(of: id, steps) }
        if kind == "rpc.\(OCOnScreen.pluginID).asking" { return OCOnScreen.shared.answer(event, from: self) }
        #if os(macOS)
        acceptChromeEvent(kind, event: event)
        #endif
        let data = event["data"]
        let folder = event["location"]["directory"].string
        if currentStream, ["session.moved", "session.archived", "session.deleted"].contains(kind),
           let id = data["sessionID"].string {
            decisionEventRevision &+= 1
            decisionOwnerChanges[id] = decisionEventRevision
        }
        if kind.hasPrefix("permission.") || kind.hasPrefix("form.") {
            decisionEventRevision &+= 1
            let resolved = kind == "permission.replied" || kind == "form.replied" || kind == "form.cancelled"
            let request = data["requestID"].string ?? data["id"].string
            let owner = data["sessionID"].string ?? data["form"]["sessionID"].string
                ?? request.flatMap { requestOwners[$0]?.sessionID }
            if resolved, let request, boardRead != nil {
                let decisionKind: OCTaskDecision.Kind = kind == "permission.replied" ? .permission : .form
                // Preserve the exact reply across an in-flight board read, including
                // requests that appeared in its response but have not yet been shown.
                resolvedTaskDecisions.insert(.init(kind: decisionKind, request: request, owner: owner))
            }
            if currentStream, resolved || kind == "form.created" || kind == "permission.asked" {
                refreshRootUnread(invalidating: owner.map { [$0] })
            }
            if let owner {
                decisionOwnerChanges[owner] = decisionEventRevision
                if resolved, verifiedTaskDecisionOwners.contains(owner) { verifiedTaskDecisionOwners.remove(owner) }
            } else {
                unnamedDecisionChange = decisionEventRevision
                unnamedDecisionEvent = decisionEventRevision
                if resolved, !verifiedTaskDecisionOwners.isEmpty { verifiedTaskDecisionOwners.removeAll() }
            }
            if currentStream, resolved || kind == "form.created" || kind == "permission.asked" {
                let kind: OCPushRequest.Kind = kind.hasPrefix("permission.") ? .permission : .form
                for chat in [thread, shownOrigin].compactMap({ $0 }) where owner == nil || owner == chat.id {
                    chat.nativeDecisionChanged(kind, closed: resolved ? request : nil)
                }
                if resolved {
                    if kind == .permission { settleApprovals(request: request, owner: owner) }
                    forgetEarlyTaskDecisions { waiting in
                        (owner == nil || owner == waiting.task.id) &&
                            (request == nil || waiting.decisions.contains {
                                $0.requestID == request && $0.kind.rawValue == kind.rawValue
                            })
                    }
                }
            }
        }
        if kind == OCMessageDeletions.changed {
            if currentStream {
                mockupDeliveryRevision &+= 1
                if let id = data["sessionID"].string { refreshRootUnread(invalidating: [id]) }
            }
            if currentStream, let id = data["sessionID"].string, let chat = retainedThreads[id],
               chat.session.directory == folder, chat.session.workspaceID == event["location"]["workspaceID"].string {
                let generation = chat.messageDeletions.generation
                Task { [weak chat] in
                    guard let chat, chat.messageDeletions.generation == generation else { return }
                    await chat.refreshMessageDeletions()
                }
            }
            return
        }
        if currentStream, kind == "server.connected" || kind == "config.updated" || kind.hasPrefix("plugin.") {
            rootUnread.reset()
            if kind != "server.connected" { refreshRootUnread() }
            mockupDeliveryRevision &+= 1
            for chat in [thread, shownOrigin].compactMap({ $0 }) where chat.connected {
                chat.messageDeletions.invalidate()
            }
        }
        if currentStream, kind == "pty.created", OCPty.loginMarker(in: data["info"]) != nil {
            Task { await OCProviderLoginTerminals.shared.reconcileCreation(data["info"], api: api) }
        }
        var kinds: Set<RefreshKind> = []
        if catalogs.enqueue(kind, directory: folder, data: data) {
            kinds = kind == "server.connected" ? Set(RefreshKind.allCases).subtracting([.background]) : [.catalogs]
            if kind == "plugin.updated" || kind == "config.updated" { kinds.insert(.proactive) }
            if !selectionOutsideList { kinds.remove(.selection) }
        }
        // What happened before the events arrived was never announced.
        if kind == "server.connected" {
            announcedSteps.begin()
            taskInventory.expire()
            decisionEventRevision &+= 1
            unnamedDecisionChange = decisionEventRevision
            if !verifiedTaskDecisionOwners.isEmpty { verifiedTaskDecisionOwners.removeAll() }
            folderDecisionReads.removeAll()
            nativeDecisionChecks.removeAll()
            decisionCheck &+= 1
            OCAPI.$readTimeout.withValue(reconnectTimeout) { refreshVisibleWorkerDecisions(again: true) }
            checkPendingApprovals(again: true)
            reviewConnection &+= 1
        }
        let status = kind == "session.status" || kind == "session.idle" || kind == "session.busy"
            || kind.hasPrefix("session.execution.")
        let list = Self.listEvents.contains(kind)
        let configuration = kind == "session.model.selected" || kind == "session.agent.selected"
        switch kind {
        case "location.shutdown":
            if let folder, !folder.isEmpty {
                forgetEarlyTaskDecisions { $0.task.session.directory == folder }
                catalogs.forgetClaudeModels(in: folder)
                taskLocationRevision &+= 1
                taskLocationShutdowns[folder] = taskLocationRevision
                folderDecisionReads[folder] = nil
                taskLocationScope = (taskLocationScope ?? .init(loaded: [])).excluding([folder])
                if let taskDirectory {
                    let sessions = taskDirectory.channels + taskDirectory.tasks.map(\.session)
                    let affected = Set(sessions.filter { $0.directory == folder }.map(\.id))
                    verifiedTaskDecisionOwners.subtract(affected)
                    scannedTaskDecisionOwners = scannedTaskDecisionOwners.filter { !affected.contains($0.key) }
                    requestOwners = requestOwners.filter { !affected.contains($0.value.sessionID) }
                }
                kinds.insert(.tasks)
            }
            // OpenCode cancels what waited in a folder that it closes.
            checkPendingApprovals(again: true)
        case "session.revert.committed":
            if let id = data["sessionID"].string {
                announcedSteps.forget(id)
                taskSteps[id] = nil
            }
            if let id = data["sessionID"].string, isOpen(id) || sessions.contains(where: { $0.id == id }) {
                awaitingSessionRefresh.insert(id)
            }
        case "permission.asked", "form.created":
            let item = kind == "form.created" ? data["form"] : data
            if let id = item["id"].string, let owner = item["sessionID"].string, owner != OCServiceQuestion.owner {
                requestOwners[id] = TaskDecisionHint(sessionID: owner)
            }
        case "permission.replied", "form.replied", "form.cancelled":
            if let id = data["requestID"].string ?? data["id"].string,
               data["sessionID"] == .null || requestOwners[id]?.sessionID == data["sessionID"].string { requestOwners[id] = nil }
        case "session.moved":
            if let id = data["sessionID"].string {
                openThread(id)?.clearDecisionLists()
                forgetEarlyTaskDecisions { $0.task.id == id }
                checkPendingApprovals(again: true)
                endVoice(in: id, "Live voice ended because its conversation was moved.")
            }
        case "session.archived", "session.deleted":
            if let id = data["sessionID"].string {
                openThread(id)?.clearDecisionLists()
                forgetEarlyTaskDecisions { $0.task.id == id || $0.parents.contains(id) }
                forgetApprovals(of: id)
                if kind == "session.deleted" {
                    retire(id)
                    break
                }
                requestOwners = requestOwners.filter { $0.value.sessionID != id }
                if taskVisit?.origin.id == id {
                    taskVisit = nil
                    pruneThread(id)
                } else if taskVisit?.item.id == id {
                    closeTask(choosing: false)
                }
                endVoice(in: id, "Live voice ended because its conversation was archived.")
            }
        default: break
        }
        if acceptText(kind, data) { return }
        let targets = Set([
            data["sessionID"].string, data["form"]["sessionID"].string, data["parentID"].string,
            event["durable"]["aggregateID"].string
        ].compactMap { $0 })
        if configuration, currentStream {
            // A list already in flight can still contain the previous choice.
            // Omit affected projects until the usual refresh confirms the selection.
            let roots = sessions.filter { $0.isSidebarRoot && (targets.isEmpty || targets.contains($0.id)) }
            if !roots.isEmpty {
                claudeSelectionRevision &+= 1
                for root in roots { unconfirmedClaudeSelections[root.id] = claudeSelectionRevision }
            }
        }
        // These change messages that were already complete, and what happened before the events arrived could have.
        let connecting = kind == "server.connected"
        if currentStream, kind == "session.message.content.updated" || kind.hasPrefix("session.revert."),
           let id = data["sessionID"].string { refreshRootUnread(invalidating: [id]) }
        if connecting || kind == "session.message.content.updated" || kind.hasPrefix("session.revert.") {
            for thread in Array(retainedThreads.values) + [thread, shownOrigin].compactMap({ $0 })
                where connecting || targets.contains(thread.id) { thread.needsWholePage = true }
        }
        if connecting { reconcileOpenChildren() }
        let relevant = kind.hasPrefix("session.") || kind.hasPrefix("permission.") || kind.hasPrefix("form.")
            || kind.hasPrefix("rpc.") || kind.hasPrefix("message.")
        if status || kind == "session.deleted" { kinds.insert(.activity) }
        // A fork names the conversation it came from as its parent, but stands on its own.
        if (list && (kind == "session.forked" || !isAboutTask(data))) || (configuration && (targets.isEmpty || sessions.contains { targets.contains($0.id) })) {
            kinds.insert(.list)
        }
        if let selected, targets.contains(selected.id),
           (kind == "session.archived" || kind == "session.unarchived"
            || (selectionOutsideList && (configuration || Self.metadataEvents.contains(kind)))) {
            kinds.insert(.selection)
        }
        let sessionEvent = list || status || configuration || kind == "session.viewed"
        let changedSession = data["sessionID"].string ?? (sessionEvent ? event["durable"]["aggregateID"].string : nil)
        if sessionEvent || kind.hasPrefix("permission.") || kind.hasPrefix("form.") {
            taskInventory.changed([changedSession, data["form"]["sessionID"].string].compactMap { $0 })
            kinds.insert(isBackground(kind, data) ? .background : .tasks)
        }
        if sessionEvent, let id = changedSession, kind != "session.forked" {
            let parent = data["parentID"].string ?? taskInventory.row(id)?.parentID
            for chat in [thread].compactMap({ $0 }) + otherThreads
                where chat.id == parent || chat.childIDs.contains(id) {
                chat.childChanged(id)
            }
        }
        if kind == "experimental.job.updated" {
            // Progress alone changes nothing on screen.
            let info = data["info"]
            let known = info["sessionID"].string.flatMap { taskJobs[$0] }?.contains { $0.id == info["id"].string } == true
            if known != (OCTaskJob(info) != nil) { kinds.insert(isBackground(kind, data) ? .background : .tasks) }
        }
        if kind == "artifact.updated" || kind == "session.idle" || kind == "session.moved" ||
            kind == "rpc.unbound.artifacts.revisionRecorded" {
            kinds.insert(.artifacts)
        }
        if currentStream, taskScheduleEvents.changed(kind, data) || Self.scheduleInventoryEvents.contains(kind) {
            kinds.insert(.schedules)
        }
        if kind == "rpc.unbound.artifacts.reviewChanged", let artifact = data["artifactID"].string {
            mockupReviewsChanged(artifact)
        }
        if kind == "rpc.unbound.proactive.updated" || kind == "plugin.installed" || kind == "plugin.removed" {
            kinds.insert(.proactive)
        }
        if currentStream, kind == OCPlan.changed {
            planRevision &+= 1
            if let directory = data["directory"].string { taskWaitPlanChanges[directory] = planRevision }
        }
        if currentStream, kind == "plugin.updated" || kind == "config.updated" {
            taskWaitPlanConfig &+= 1
            kinds.insert(.schedules)
        }
        if kind == "rpc.unbound.secret.changed" { kinds.insert(.secrets) }
        if kind == "rpc.unbound.server-chrome.changed" { kinds.insert(.takeovers) }
        if kind == "session.viewed" || kind == "session.idle" || Self.endEvents.contains(kind) {
            if sessions.contains(where: { targets.contains($0.id) }) { kinds.insert(.list) }
        }
        // OpenCode doesn't always send idle when a task ends, but how it ended is part of its record.
        if kind == "session.viewed" || kind == "session.idle" || Self.endEvents.contains(kind),
           let activeID, targets.contains(activeID), selectionOutsideList {
            kinds.insert(.selection)
        }
        // The steps of a task change nothing in the conversation that started it. Reading it again for
        // each one was most of what the app downloaded while tasks ran.
        let outline = list || status || configuration || kind == "session.viewed"
            || kind.hasPrefix("permission.") || kind.hasPrefix("form.")
        // A plugin's event that names no conversation has a list of its own.
        let unnamed = targets.isEmpty && !kind.hasPrefix("rpc.")
        // A connected service's question names only its folder. The conversation finds out whether it is its own.
        let service = targets.contains(OCServiceQuestion.owner)
        func concerns(_ thread: OCThread) -> Bool {
            unnamed || targets.contains(thread.id) || (service && (folder.map(thread.questionFolders.contains) ?? true))
                || (outline && thread.childSessions.contains(where: { targets.contains($0.id) }))
        }
        if relevant, let thread, concerns(thread) { kinds.insert(.thread) }
        if relevant, shownOrigin.map(concerns) == true || readerThreads.contains(where: concerns) {
            kinds.insert(.others)
        }
        if relevant, let voice, voice.threads.contains(where: { unnamed || targets.contains($0.id) }) {
            kinds.insert(.others)
        }
        if relevant, targets.contains(where: {
            guard $0 != thread?.id, let chat = retainedThreads[$0] else { return false }
            return chat.needsOffscreenDeliveryReads
        }) { kinds.insert(.others) }
        changed(kinds)
    }

    private func acceptBackgroundVoiceEvent(_ kind: BackgroundVoiceEvent, sessionID: String) {
        guard let voice, voice.isOngoing else { return }
        switch kind {
        case .archived, .deleted, .moved:
            let change = kind.rawValue.dropFirst("session.".count)
            endVoice(in: sessionID, "Live voice ended because its conversation was \(change).")
        case .succeeded, .failed, .interrupted, .idle:
            voice.refreshBackgroundAnswers(in: sessionID)
        }
    }

    /// Words go straight into the open conversation. True when nothing else has to be read for this event.
    private func acceptText(_ kind: String, _ data: OCValue) -> Bool {
        switch kind {
        // History holds no thinking until it is complete, so there is nothing new to read yet.
        case "session.reasoning.delta", "session.step.first-token":
            return data["sessionID"].string != nil
        case "session.text.started", "session.text.delta", "session.text.ended":
            guard let id = data["sessionID"].string else { return false }
            // Another conversation's words never change this one, but one that is open behind it keeps its own.
            let visible = self.thread?.id == id || shownOrigin?.id == id
            guard let thread = self.thread?.id == id ? self.thread : retainedThreads[id] else { return kind == "session.text.delta" }
            guard let message = data["assistantMessageID"].string, let ordinal = data["ordinal"].int else { return false }
            let text = OCWrittenText(messageID: message, ordinal: ordinal)
            if kind == "session.text.started" {
                thread.beginText(text)
            } else if kind == "session.text.ended" {
                if let words = data["text"].string { thread.finishText(text, words) }
            } else if let words = data["delta"].string {
                return thread.append(words, to: text) || !visible
            }
            return false
        default: return false
        }
    }

    private static let listEvents: Set<String> = [
        "session.created", "session.updated", "session.deleted", "session.archived", "session.unarchived",
        "session.renamed", "session.metadata.updated", "session.moved", "session.forked", "session.inbox.enqueued",
        "session.revert.committed"
    ]
    // A changed set of sessions can change which schedules belong in the task list.
    // Execution, streaming and metadata updates don't need another schedule read.
    private static let scheduleInventoryEvents: Set<String> = [
        "session.created", "session.deleted", "session.archived", "session.unarchived", "session.moved", "session.forked"
    ]
    private static let endEvents: Set<String> = [
        "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted"
    ]
    private static let metadataEvents: Set<String> = [
        "session.updated", "session.renamed", "session.metadata.updated", "session.moved", "session.permissions",
        "session.revert.committed"
    ]

    /// A scene can request a reader, but the workspace owns it. Another scene
    /// mounting or disappearing must not replace or cancel this connection.
    func startEventReader() {
        guard eventReader == nil, !deactivated, !sceneInBackground || voice?.isOngoing == true else { return }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await follow()
            if eventReader?.id == id { eventReader = nil }
        }
        eventReader = (id, task)
    }

    private func stopEventReader() {
        eventReader?.task.cancel()
        eventReader = nil
        streamOwner = nil
    }

    func follow() async {
        guard streamOwner == nil, !deactivated, !Task.isCancelled,
              !sceneInBackground || voice?.isOngoing == true else { return }
        let owner = UUID()
        streamOwner = owner
        streamSentInitialSnapshot = false
        announcedSteps.end()
        if !sceneInBackground {
            OCAPI.$readTimeout.withValue(reconnectTimeout) {
                thread?.refreshDecisionLists()
                refreshVisibleWorkerDecisions()
            }
        }
        defer {
            if streamOwner == owner {
                streamOwner = nil
                streamSentInitialSnapshot = false
                announcedSteps.end()
                pauseReads()
            }
        }
        var delay = 1
        // The first connection after launch or sleep can be dead. Retry it
        // soon, then allow a slow server the usual time.
        var limit = reconnectTimeout
        while streamOwner == owner && !Task.isCancelled {
            let allowed = limit
            limit = min(limit * 2, 40)
            if sceneInBackground {
                guard voice?.isOngoing == true else { return }
            } else {
                await OCAPI.$readTimeout.withValue(allowed) { await synchronize(waitForDecisions: false) }
            }
            do {
                try Task.checkCancellation()
                guard streamOwner == owner else { return }
                if !sceneInBackground {
                    if !hasDirectorySnapshot { api.leaveConnection() }
                    saveSnapshot()
                }
                streamReadReceiptEpoch = connectionEpoch
                let (bytes, response) = try await api.events(openingWithin: allowed)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw OCError("OpenCode event stream is unavailable.")
                }
                try Task.checkCancellation()
                guard streamOwner == owner else { return }
                delay = 1
                limit = reconnectTimeout
                retries.removeAll()
                voice?.recoverAfterEventStreamBreak(checkPlace: sceneInBackground)
                // The first server.connected frame also refreshes open catalogs.
                if !sceneInBackground {
                    changed([.list, .activity, .thread, .secrets, .takeovers, .others])
                    Task { await recoverDictations() }
                    Task { _ = try? await OCProviderLoginTerminals.shared.recover(api: api) }
                }
                try await OCWorkspaceEventFrame.read(bytes) { [weak self] frame in
                    guard let self, !Task.isCancelled, streamOwner == owner else { return false }
                    switch frame {
                    case .heartbeat:
                        if sceneInBackground { voice?.recoverBackgroundAnswers() }
                        else {
                            recoverSnapshots()
                            voice?.recoverForegroundAnswers()
                        }
                    case .event(let event):
                        let type = event["type"].string
                        if type == "server.connected" {
                            streamSentInitialSnapshot = true
                            backgroundStreamGreeting = sceneInBackground ? event : nil
                        }
                        if !sceneInBackground,
                           let id = event["data"]["sessionID"].string,
                           type == "session.reasoning.delta" || type == "session.step.first-token"
                            || (type == "session.text.delta" && thread?.id != id && retainedThreads[id] == nil) {
                            recoverSnapshots()
                        } else {
                            acceptEvent(event, readReceiptEpoch: streamReadReceiptEpoch)
                        }
                    }
                    return true
                }
                throw OCError("OpenCode closed the event stream.")
            } catch {
                if Task.isCancelled || streamOwner != owner { return }
                streamSentInitialSnapshot = false
                announcedSteps.end()
                // SSE carries native results, not the call. Only the voice transport decides
                // whether to replace its provider session.
                if !sceneInBackground {
                    markDisconnected(reason: self.error ?? OCServerSelection.explain(error))
                }
            }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 12)
        }
    }

}

struct OCComposeFile: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let mime: String
    let data: Data
    /// The words in a recording. Nil until it has been transcribed.
    var transcript: String?
    init(name: String, mime: String, data: Data) {
        id = UUID()
        self.name = name
        self.mime = mime
        self.data = data
    }
}

struct OCOutgoing: Codable, Equatable, Sendable {
    let id: String
    let text: String
    let files: [OCComposeFile]
    var mentionedAgents: [String]? = nil
    var selectedSkillHasDraft: Bool? = nil
    var selectedCommand: String? = nil
    // Retrying submission preserves the same metadata even after a settings change.
    var offers: OCOfferStyle?
    var replyTo: OCReplyTo?
    var pastes: [OCPastedText]?
    /// The message this one replaces, and its files.
    var correction: OCCorrection?
    var kept: [OCKeptFile]?
    var delivery: OCDelivery?
    var holdRejected: Bool?
    var stopped: Bool?
    /// An explicit refusal stays manual even if the app is closed and reopened.
    var retryBlocked: Bool?
    /// When Send was tapped during a choice, wait for that native selection before posting.
    var requiredModel: OCValue?
    /// The guarded POST may have reached OpenCode even if this device never saw a receipt.
    var modelCheckedPostStarted: Bool?
    /// A POST for this message started. If its receipt is missing, OpenCode may already have it.
    var postStarted: Bool?
    /// Native questions visible when Send was tapped, not when this item eventually transmits.
    var questionIDs: [String]?
    var visitorFeedback: OCVisitorFeedbackBatch? = nil
    var visitorPostStarted: Bool? = nil
    /// Older drafts have no date. Only a recent, explicitly submitted item can send itself.
    var submittedAt: Date? = .now
    /// One answer to whether OpenCode may already have this message, including older saved drafts.
    var postMayHaveStarted: Bool { postStarted == true || modelCheckedPostStarted == true || visitorPostStarted == true }
    var deliveryFailureHeading: String {
        postMayHaveStarted ? String(localized: "Delivery not confirmed") : String(localized: "Not sent yet")
    }
    var isCommand: Bool { correction == nil && visitorFeedback == nil && text.hasPrefix("/") }
    var automaticallyRetries: Bool { !isCommand && delivery != .queue && stopped != true && retryBlocked != true }
    var isRecentlySubmitted: Bool {
        guard let submittedAt else { return false }
        let age = Date().timeIntervalSince(submittedAt)
        return age >= 0 && age <= 24 * 60 * 60
    }
    var resumesOnConnection: Bool { automaticallyRetries && isRecentlySubmitted }
    /// The message as OpenCode stores it, with the quote it answers, the message it replaces and its long pastes.
    var sentText: String {
        visitorFeedback?.prompt ?? OCSentText.prompt(text, pastes: pastes ?? [], replyTo: replyTo, correction: correction)
    }

    enum StandaloneCommand: String { case compact, stop, skills }
    var standaloneCommand: StandaloneCommand? {
        isCommand ? Self.standaloneCommand(in: text) : nil
    }

    static func standaloneCommand(in text: String) -> StandaloneCommand? {
        guard text.hasPrefix("/") else { return nil }
        return text.dropFirst().split(whereSeparator: \.isWhitespace).first.flatMap { StandaloneCommand(rawValue: String($0)) }
    }
}

/// A local draft is scoped to one origin and one native session. It is
/// retired on server acknowledgement, never used to reconstruct chat history.
struct OCDraftFile: Codable, Equatable, Sendable {
    struct ArtifactDraft: Codable, Equatable, Sendable {
        var prompt = ""
        var format: OCArtifacts.CreationFormat = .webPage
    }

    /// Everything he writes for one message. An edit moves it aside and gives it back.
    struct Written: Codable, Equatable, Sendable {
        var text = ""
        var files: [OCComposeFile] = []
        var pastes: [OCPastedText]?
        var mentionedAgents: [String]?
        var selectedSkillHasDraft: Bool?
        var selectedCommand: String?
        var replyTo: OCReplyTo?
        var visitorFeedback: OCVisitorFeedbackBatch?
    }

    var text: String = "" {
        didSet {
            if !text.contains(where: { !$0.isWhitespace }) { mentionedAgents = nil }
            if text != oldValue { updateSelectedCommand() }
        }
    }
    var files: [OCComposeFile] = []
    var pending: OCOutgoing?
    /// Later submissions wait on this device until the head has a receipt.
    var queued: [OCOutgoing]?
    var recordingCheckpoints: [OCKeptRecording.Checkpoint]?
    /// Questions to close for messages OpenCode already has. No prompt is retried for these.
    var admittedQuestionIDs: [String]?
    var mentionedAgents: [String]?
    var selectedSkillHasDraft: Bool?
    var selectedCommand: String?
    var replyTo: OCReplyTo?
    /// A reply chosen while Send is finishing belongs to the next draft.
    var replyAfterSend: OCReplyTo?
    /// Kept until OpenCode confirms whether the owner took it back or the agent received it.
    var heldReturn: OCOutgoing?
    /// Uncertain admissions are recoverable, but neither drafts to send nor a reason to block the composer.
    var unconfirmedHolds: [OCOutgoing]?
    /// Long pastes, in the order they were made. Drafts saved by earlier versions don't have any.
    private(set) var pastes: [OCPastedText]?
    private(set) var editing: OCEditing?
    var artifactDraft: ArtifactDraft?
    var visitorFeedback: OCVisitorFeedbackBatch?

    var isEmpty: Bool { files.isEmpty && !hasWords }

    /// An edit without words says nothing, even when the message had files.
    var hasWords: Bool { visitorFeedback != nil || pastes != nil || text.contains { !$0.isWhitespace } }

    mutating func prepareVisitorFeedback(_ batch: OCVisitorFeedbackBatch) throws {
        guard isEmpty, text.isEmpty, replyTo == nil, editing == nil, heldReturn == nil else {
            throw OCError("The owning chat already has a draft. Send or clear it first.")
        }
        guard pending?.visitorFeedback == nil, queued?.contains(where: { $0.visitorFeedback != nil }) != true else {
            throw OCError("The owning chat already has a visitor review waiting to send.")
        }
        visitorFeedback = batch.forDraft
        text = batch.note
    }

    mutating func enqueue(_ item: OCOutgoing) {
        if pending == nil { pending = item }
        else { queued = (queued ?? []) + [item] }
    }

    mutating func advanceDelivery() {
        pending = queued?.first
        queued = queued.flatMap { $0.count > 1 ? Array($0.dropFirst()) : nil }
    }

    // A recording can finish in the draft underneath an edit without changing the edit being sent.
    func hasSameMessage(as other: Self) -> Bool {
        editing?.correction == other.editing?.correction && editing?.kept == other.editing?.kept && written == other.written
    }

    mutating func includeTranscript(_ transcript: String, for id: UUID) -> Bool {
        if let index = files.firstIndex(where: { $0.id == id }) {
            files[index].transcript = transcript
        } else if let index = editing?.draft.files.firstIndex(where: { $0.id == id }) {
            editing?.draft.files[index].transcript = transcript
        } else {
            return false
        }
        return true
    }

    private var written: Written {
        get {
            Written(text: text, files: files, pastes: pastes, mentionedAgents: mentionedAgents,
                    selectedSkillHasDraft: selectedSkillHasDraft, selectedCommand: selectedCommand, replyTo: replyTo,
                    visitorFeedback: visitorFeedback)
        }
        set {
            text = newValue.text
            files = newValue.files
            pastes = newValue.pastes
            mentionedAgents = newValue.mentionedAgents
            selectedCommand = newValue.selectedCommand
            selectedSkillHasDraft = newValue.selectedSkillHasDraft
            replyTo = newValue.replyTo
            visitorFeedback = newValue.visitorFeedback
        }
    }

    /// Opens a sent message. A draft that was there waits until the edit ends.
    mutating func edit(_ message: OCMessage) {
        guard let raw = message.text else { return }
        let sent = OCSentText.read(message.raw, text: raw)
        let agents = message.raw["agents"].array.compactMap { $0["name"].string }
        let draft = editing?.draft ?? written
        written = Written(text: sent.words, pastes: sent.pastes.isEmpty ? nil : sent.pastes.map { OCPastedText($0) },
                          mentionedAgents: agents.isEmpty ? nil : agents, replyTo: sent.reply)
        editing = OCEditing(correction: OCCorrection(messageID: message.id, text: sent.own, date: message.createdAt),
                            kept: message.files.compactMap(OCKeptFile.init), words: sent.words, pastes: sent.pastes, draft: draft)
    }

    /// What stays once the message is on its way. An edit gives the earlier draft back.
    var withoutMessage: Self {
        var rest = Self(pending: pending, queued: queued, recordingCheckpoints: recordingCheckpoints,
                        admittedQuestionIDs: admittedQuestionIDs, heldReturn: heldReturn,
                        unconfirmedHolds: unconfirmedHolds, artifactDraft: artifactDraft)
        if let editing { rest.written = editing.draft }
        rest.replyAfterSend = replyAfterSend
        _ = rest.activateNextReply()
        return rest
    }

    /// A restored draft can take a reply chosen for it even if the edit
    /// was cancelled rather than sent.
    private mutating func activateNextReply() -> Bool {
        guard let replyAfterSend, visitorFeedback == nil else { return false }
        self.replyAfterSend = nil
        replyTo = replyAfterSend
        return true
    }

    @discardableResult
    mutating func endEditing() -> Bool {
        guard let editing else { return false }
        self.editing = nil
        written = editing.draft
        return activateNextReply()
    }

    /// A quote belongs to the answer being written, and an edit to its changes. Without any they would only be in the way later.
    mutating func dropUnused() {
        if let editing, isEmpty || editing.isUnchanged(in: self) {
            if endEditing() { return }
        }
        if isEmpty, editing == nil { replyTo = nil }
    }

    mutating func paste(_ value: String) { pastes = (pastes ?? []) + [OCPastedText(value)] }

    mutating func removePaste(_ id: UUID) {
        let rest = (pastes ?? []).filter { $0.id != id }
        pastes = rest.isEmpty ? nil : rest
    }

    /// Turns a block back into ordinary text, in front of what is already typed.
    mutating func insertPaste(_ id: UUID) {
        guard let paste = pastes?.first(where: { $0.id == id }) else { return }
        removePaste(id)
        text = OCSentText.joined([paste.text], text)
    }

    /// A command takes its words after its name, so it can't have blocks.
    mutating func joinPastesToCommand() {
        guard editing == nil, visitorFeedback == nil, text.hasPrefix("/"), let pastes else { return }
        self.pastes = nil
        text = OCSentText.joined([text], pastes.map(\.text).joined(separator: "\n\n"))
    }

    mutating func restore(_ item: OCOutgoing) {
        text = item.text
        files = item.files
        pastes = item.pastes
        mentionedAgents = item.mentionedAgents
        selectedCommand = item.selectedCommand
        selectedSkillHasDraft = item.selectedSkillHasDraft
        replyTo = item.replyTo
        visitorFeedback = item.visitorFeedback
        editing = item.correction.map { .init(correction: $0, kept: item.kept ?? [], words: nil, pastes: [], draft: .init()) }
        pending = nil
    }

    mutating func restoreHeld(_ item: OCOutgoing) {
        if isEmpty, pending == nil, replyTo == nil {
            restore(item)
        } else {
            // The owner started a separate draft while OpenCode was confirming the take-back.
            // A block keeps both sets of words and both quotes without replacing anything.
            if !item.sentText.isEmpty { paste(item.sentText) }
            files += item.files
        }
    }

    mutating func keepUnconfirmedHold(_ item: OCOutgoing) {
        if unconfirmedHolds?.contains(where: { $0.id == item.id }) != true {
            unconfirmedHolds = (unconfirmedHolds ?? []) + [item]
        }
    }

    /// Only menu selections are mentions. Pasted email, quoted text and code stay plain text.
    var mentionsInText: [String]? {
        guard let mentionedAgents, !mentionedAgents.isEmpty else { return nil }
        let presentNames = Set(text.split(whereSeparator: \.isWhitespace).compactMap { word -> String? in
            guard word.hasPrefix("@") else { return nil }
            let token = word.dropFirst()
            return mentionedAgents.filter { name in
                token.hasPrefix(name) && token.dropFirst(name.count).allSatisfy { ",.:;!?)]}…".contains($0) }
            }.max { $0.count < $1.count }
        })
        let present = mentionedAgents.filter(presentNames.contains)
        return present.isEmpty ? nil : present
    }

    /// A creation idea is a draft. Leave existing text, attachments and pending delivery intact.
    mutating func appendIdea(_ value: String) {
        let idea = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !idea.isEmpty else { return }
        text += (text.isEmpty ? "" : "\n\n") + idea
    }

    // Standalone controls have no agent field.
    var canInsertAgent: Bool { visitorFeedback == nil && OCOutgoing.standaloneCommand(in: text) == nil }

    @discardableResult
    mutating func insert(_ item: String) -> Bool {
        guard visitorFeedback == nil else { return false }
        let entry = item.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entry.isEmpty else { return false }
        if entry.hasPrefix("@") {
            return insertAgent(entry)
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let completingCommand = trimmed.hasPrefix("/") && entry.hasPrefix(trimmed)
            && !trimmed.contains(where: \.isWhitespace)
        let suffix = selectedCommand.flatMap(draft(after:)) ?? draft(after: entry) ?? (completingCommand ? "" : text)
        let skill = entry.hasPrefix("/skills ")
        text = entry + (skill && suffix.isEmpty ? "" : " ") + suffix
        selectedCommand = entry.hasPrefix("/") ? entry : nil
        updateSelectedCommand()
        return true
    }

    private mutating func insertAgent(_ entry: String) -> Bool {
        let name = String(entry.dropFirst())
        guard !name.isEmpty, canInsertAgent else { return false }
        if !(mentionedAgents ?? []).contains(name) { mentionedAgents = (mentionedAgents ?? []) + [name] }
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == "/" {
            text = entry + " "
        } else if text.hasPrefix("/") {
            let separator = text.last?.isWhitespace == true ? "" : " "
            text += separator + entry + " "
        } else {
            text = entry + " " + text
        }
        return true
    }

    private func draft(after selected: String) -> String? {
        guard text.hasPrefix(selected) else { return nil }
        let suffix = text.dropFirst(selected.count)
        guard suffix.isEmpty || suffix.first?.isWhitespace == true else { return nil }
        return String(suffix.first == " " ? suffix.dropFirst() : suffix)
    }

    private mutating func updateSelectedCommand() {
        guard let selectedCommand, let draft = draft(after: selectedCommand) else {
            selectedCommand = nil
            selectedSkillHasDraft = nil
            return
        }
        selectedSkillHasDraft = selectedCommand.hasPrefix("/skills ") && draft.contains { !$0.isWhitespace } ? true : nil
    }

    private static let folder = URL.applicationSupportDirectory.appending(path: "\(OCBuildProfile.current.storageDirectory)/Unsent")

    static func path(profile: String, id: String) -> URL {
        let digest = SHA256.hash(data: Data((profile + "\u{0}" + id).utf8)).map { String(format: "%02x", $0) }.joined()
        return OCDemoStorage.folder(folder.appending(component: digest + ".json"), for: profile)
    }

    private struct SavedHead: Decodable { let pending: OCOutgoing? }

    /// Read only the stored head, never the unrelated words in the composer.
    static func savedOutboxFiles(in folder: URL = folder) async -> (files: Set<String>, complete: Bool) {
        await Task.detached(priority: .utility) {
            let paths: [URL]
            do {
                paths = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                                     options: .skipsHiddenFiles)
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile { return ([], true) }
            catch { return ([], false) }
            var found = Set<String>()
            var complete = true
            for path in paths where path.pathExtension == "json" && path.deletingPathExtension().lastPathComponent.count == 64 {
                do {
                    let stored = try JSONDecoder().decode(SavedHead.self, from: Data(contentsOf: path))
                    if stored.pending?.resumesOnConnection == true { found.insert(path.lastPathComponent) }
                } catch is DecodingError {
                    // An unreadable draft remains for the existing draft recovery in its chat.
                } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                    // A receipt can remove the file between listing and reading it.
                } catch { complete = false }
            }
            return (found, complete)
        }.value
    }

    func store(at path: URL) throws {
        let fm = FileManager.default
        if self == Self() {
            if fm.fileExists(atPath: path.path) { try fm.removeItem(at:path) }
            return
        }
        try fm.createDirectory(at:path.deletingLastPathComponent(), withIntermediateDirectories:true,
                               attributes:[.posixPermissions:0o700])
        let bytes = try JSONEncoder().encode(self)
        #if os(iOS)
        // Dictated words are saved while the device is locked too.
        try bytes.write(to: path, options:[.atomic,.completeFileProtectionUnlessOpen])
        #else
        try bytes.write(to: path, options:.atomic)
        try fm.setAttributes([.posixPermissions:0o600], ofItemAtPath:path.path)
        #endif
    }
}

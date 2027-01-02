import AVFoundation
import Foundation
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#endif

/// Real evidence that an alert reached this device. Recorded by the app's
/// notification delegate when one is shown or tapped.
enum OCLearnAlertEvidence {
    static let tapKey = "unbound.learn.alert.tap"
    static let shownKey = "unbound.learn.alert.shown"
    static let approvalOutcomePrefix = "unbound.approval.outcome."

    static func record(tap: Bool) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: tap ? tapKey : shownKey)
    }

    /// An alert was seen or tapped recently (30 minutes).
    static func sawRecent(within seconds: TimeInterval = 1800) -> Bool {
        let now = Date().timeIntervalSince1970
        return [tapKey, shownKey].contains { key in
            let time = UserDefaults.standard.double(forKey: key)
            return time > 0 && now - time <= seconds
        }
    }

    /// Only a push alert counts, never one of our own local notices.
    /// Approval outcome banners are ours too: when trunk's #1357 arrives,
    /// replace the prefix check with `OCApprovalNotifications.isOutcomeIdentifier(identifier)`.
    static func countsAsAlertProof(identifier: String, pushTrigger: Bool) -> Bool {
        !isApprovalOutcome(identifier) && pushTrigger
    }

    /// TODO(#1357 merge): use `OCApprovalNotifications.isOutcomeIdentifier` once it is in trunk.
    static func isApprovalOutcome(_ identifier: String) -> Bool {
        identifier.hasPrefix(approvalOutcomePrefix)
    }

    /// An alert from this app is still listed in Notification Center.
    static func anyDelivered() async -> Bool {
        #if os(iOS)
        let items = await UNUserNotificationCenter.current().deliveredNotifications()
        return items.contains { notification in
            let request = notification.request
            return countsAsAlertProof(identifier: request.identifier,
                                      pushTrigger: request.trigger is UNPushNotificationTrigger)
        }
        #else
        return false
        #endif
    }
}

enum OCLearnAlerts {
    static func isReady(_ status: OCSetupChecklistStatus.Notifications) -> Bool {
        status == .ready
    }

    #if os(iOS)
    @MainActor
    static func enable(for api: OCAPI) async {
        await OCNotificationDelegate.enableAlerts(api: api)
    }
    #endif

    static func failureMessage(for status: OCSetupChecklistStatus.Notifications,
                               delivery: OCAlertDelivery) -> String {
        switch status {
        case .denied:
            return String(localized: "Notifications are off. Allow them for Unbound in the device’s settings, then try again.")
        case .needsSecureConnection:
            return String(localized: "Alerts need a secure connection. Pair again with the server address that starts with https.")
        case .paused:
            return String(localized: "Alerts are paused on this device. Turn them back on in Notifications settings, then try again.")
        case .notAvailable(let reason):
            return OCAlertSetupCopy.unavailableSentence(reason)
        case .unavailable, .notEnabled:
            if let sentence = OCAlertSetupCopy.sentence(for: delivery) { return sentence }
            return String(localized: "Couldn’t turn on alerts on this device. Check Notifications in Settings, then try again.")
        default:
            return String(localized: "Couldn’t turn on alerts on this device. Check Notifications in Settings, then try again.")
        }
    }
}

/// The tutorial after the first reply: choosing what to try, watching each
/// guide use the real feature, and the finished screen. Shown over the normal
/// app so the real chat and its composer stay underneath.
struct OCLearnGuidesFlow: View {
    let app: OpenCodeApplication
    let visit: OCLearnVisit
    let workspace: OCWorkspace

    @Environment(\.duetPalette) private var palette
    @State private var action = OCLearnGuideActionState()
    @State private var actionTask: Task<Void, Never>?
    @State private var issue: String?
    @State private var showsHelp = false
    @State private var showsAsk = false
    @State private var askQuestion = ""
    @State private var pendingAsk: String?
    @State private var askNote: String?
    @State private var showsSample = false
    @State private var sampleConnectPending = false
    @State private var pendingHelp: PendingHelp?
    @State private var yieldingForChat = false
    @State private var sockets = OCLearnRealState()
    @State private var pageSupport: PageSupport?
    @State private var liveVoiceSeen = false
    @State private var heardSpokenReply = false

    private enum PendingHelp: Equatable {
        case ask, resume, replay, destination(OCLearnHelpDestination)
    }

    private var progress: OCLearnProgress { visit.progress }

    private var busy: Bool { action.busy }

    private var localSheetOpen: Bool { showsHelp || showsAsk || showsSample }

    private var yields: Bool { app.learnGuideYields || yieldingForChat }

    private var directory: String {
        if let dir = workspace.thread?.session.directory, !dir.isEmpty { return dir }
        if let home = workspace.home, !home.isEmpty { return home }
        return workspace.sessions.first?.directory ?? ""
    }

    private var currentID: String {
        let queue = progress.queue
        guard progress.guideStep < queue.count else { return queue.last ?? "worker" }
        return queue[progress.guideStep]
    }

    var body: some View {
        Group {
            if yields {
                Color.clear.allowsHitTesting(false)
            } else {
                switch progress.phase {
                case .goals: goals
                case .guide, .done: guide
                default: EmptyView()
                }
            }
        }
        .background {
            if !yields { palette.background.ignoresSafeArea() }
        }
        .task {
            sockets = await OCLearnRealState.read()
        }
        .task(id: pageLocation) { await checkPageSupport() }
        .onChange(of: yieldingForChat) { _, value in app.learnGuideYieldingForChat = value }
        .onChange(of: currentID) { _, _ in
            if yieldingForChat { yieldingForChat = false }
        }
        .onChange(of: progress.phase) { _, _ in
            if yieldingForChat { yieldingForChat = false }
        }
        .onChange(of: visit.guideLaunchRevision) { _, _ in
            cancelGuideAction()
            if yieldingForChat { yieldingForChat = false }
        }
        .onChange(of: localSheetOpen, initial: true) { _, open in
            app.learnSheetOpen = open
        }
        .onDisappear {
            cancelGuideAction()
            app.learnGuideYieldingForChat = false
            app.learnSheetOpen = false
        }
        .onChange(of: workspace.voice?.phase) { _, phase in voiceChanged(phase) }
        .onChange(of: workspace.voice?.transcript.revision) { _, _ in
            guard let call = workspace.voice else { return }
            if call.phase == .live { liveVoiceSeen = true }
            if call.transcript.hasSpokenReply { heardSpokenReply = true }
        }
        .onChange(of: workspace.thread?.dictation.arrivals) { _, arrivals in
            guard yieldingForChat, currentID == "mic", progress.phase == .guide, !isDone else { return }
            if (arrivals ?? 0) > 0 {
                yieldingForChat = false
                let id = currentID
                markDone(id)
                setStep(1, for: id)
            }
        }
        .alert(askNote ?? "", isPresented: Binding(get: { askNote != nil }, set: { if !$0 { askNote = nil } })) {
            Button("OK") {}
        }
        .sheet(isPresented: $showsHelp, onDismiss: { runPendingHelp() }) {
            helpSheet
        }
        .sheet(isPresented: $showsAsk, onDismiss: { runPendingAsk() }) {
            OCLearnAskSheet(question: $askQuestion) {
                let text = askQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
                pendingAsk = text.isEmpty ? nil : text
                showsAsk = false
            }
            .environment(\.duetPalette, palette)
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showsSample, onDismiss: { runPendingSampleConnect() }) {
            OCLearnHelpSamplePage(visit: visit, onConnect: sampleConnect, onClose: { showsSample = false })
        }
        #else
        .sheet(isPresented: $showsSample, onDismiss: { runPendingSampleConnect() }) {
            OCLearnHelpSamplePage(visit: visit, onConnect: sampleConnect, onClose: { showsSample = false })
        }
        #endif
    }

    private func runPendingAsk() {
        guard let text = pendingAsk else { return }
        pendingAsk = nil
        Task {
            if await OCLearnChat.ask(text, in: workspace, visit: visit, app: app) {
                cancelGuideAction()
                fail(nil)
            } else {
                askNote = String(localized: "Couldn’t send your question. Another message is still sending. Try again in a moment.")
            }
        }
    }

    private func sampleConnect() {
        sampleConnectPending = true
        showsSample = false
    }

    private func runPendingSampleConnect() {
        guard sampleConnectPending else { return }
        sampleConnectPending = false
        OCLearnHelpRouter.open(.settings(.server), app: app, workspace: workspace, visit: visit)
    }

    // MARK: Goals

    private struct PageLocation: Equatable {
        let server: UUID
        let directory: String
    }

    private struct PageSupport {
        let location: PageLocation
        let ready: Bool
    }

    private var pageLocation: PageLocation? {
        guard progress.phase == .goals, workspace.isOnline, !directory.isEmpty else { return nil }
        return PageLocation(server: workspace.api.scopeID, directory: directory)
    }

    private var canMakePage: Bool {
        pageLocation != nil && pageSupport?.location == pageLocation && pageSupport?.ready == true
    }

    private func checkPageSupport() async {
        guard let location = pageLocation else { return }
        do {
            let providers = try await workspace.api.get(OCArtifactLibrary.publishedPath + "/providers",
                                                        query: OCAPI.location(location.directory))["data"].array
            let local = providers.contains { provider in
                provider["id"].string == "local" && provider["capabilities"].array.contains("static")
                    && provider["audiences"].array.contains("local")
            }
            guard !Task.isCancelled, pageLocation == location else { return }
            pageSupport = PageSupport(location: location, ready: local)
        } catch {
            guard !Task.isCancelled, pageLocation == location else { return }
            pageSupport = nil
        }
    }

    private var alertDelivery: OCAlertDelivery { OCLearnHelpBuilder.alertDelivery(app: app) }

    private var goalItems: [OCLearnGoalItem] {
        OCLearnCatalog.goalOrder.map { id in
            let meta = OCLearnCatalog.guide(id)
            let done = progress.done.contains(id)
            let started = (id == "worker" && workerAttempt != nil) || (progress.steps[id] ?? 0) > 0
            var detail = meta.goalDetail
            if id == "worker" && canMakePage {
                detail = String(localized: "Ready now. Uses the AI you connected.")
            } else if id == "alerts", let sentence = OCAlertSetupCopy.sentence(for: alertDelivery) {
                detail = sentence
            }
            return OCLearnGoalItem(
                id: id, title: meta.title, detail: detail,
                status: done ? String(localized: "Tried") : started ? String(localized: "In progress") : nil,
                selected: effectivePicks.contains(id))
        }
    }

    private var effectivePicks: [String] {
        OCLearnCatalog.selectedGoals(progress, canMakePage: canMakePage)
    }

    private var startTitle: String {
        let picks = effectivePicks
        if picks.count < 2 { return String(localized: "Start guide") }
        return String(localized: "Start \(picks.count) guides")
    }

    private var goals: some View {
        OCLearnGoalsScreen(
            items: goalItems,
            startTitle: startTitle,
            onToggle: { id in
                let ready = canMakePage
                visit.update { OCLearnCatalog.toggleGoal(id, in: &$0, canMakePage: ready) }
            },
            onStart: {
                let queue = effectivePicks
                guard !queue.isEmpty else { return }
                visit.update { p in
                    p.queue = queue
                    p.guideStep = 0
                    p.phase = .guide
                }
                issue = nil
            },
            onLater: goToChat,
            onHelp: { showsHelp = true })
    }

    // MARK: Guide

    private var currentMeta: OCLearnGuideMeta { OCLearnCatalog.guide(currentID) }

    private var isDone: Bool {
        progress.done.contains(currentID) && (currentID != "worker" || packingList != nil)
    }

    private var currentStep: Int {
        let meta = currentMeta
        if currentID == "worker", packingList == nil { return 0 }
        return min(max(progress.steps[currentID] ?? 0, 0), meta.steps.count - 1)
    }

    private var guideContent: OCLearnGuideContent {
        let meta = currentMeta
        let step = currentStep
        let item = meta.steps[step]
        var copy = item.copy
        var actionTitle = item.actionTitle
        if currentID == "worker", step == 0, workerAttempt != nil {
            actionTitle = String(localized: "Check the packing list")
        }
        if currentID == "phone", app.server.local {
            copy = String(localized: "Your phone can’t connect to the Mac app on its own. Set up a computer that can stay on. Connecting your phone won’t move the chats saved on this Mac.")
            actionTitle = String(localized: "Open Server settings")
        }
        if currentID == "alerts", step == 0, let sentence = OCAlertSetupCopy.sentence(for: alertDelivery) {
            copy = sentence
            actionTitle = String(localized: "Open Notifications")
        }
        let note: String? = currentID == "worker" && step == 0 ? progress.sent : nil
        let checked: String? = step > 0 ? meta.steps[max(0, step - 1)].checkedNote : nil
        return OCLearnGuideContent(
            id: currentID, title: meta.title, stepIndex: step, stepCount: meta.steps.count,
            checkedNote: checked, copy: copy, actionTitle: actionTitle,
            note: note, footnote: issue ?? item.footnote)
    }

    private var guide: some View {
        Group {
            if isDone || progress.phase == .done {
                done
            } else {
                OCLearnGuideScreen(
                    content: guideContent, busy: busy,
                    onAction: guideAction, onSkip: skipGuide, onHelp: { showsHelp = true },
                    onLater: { visit.pause(label: currentMeta.title) })
            }
        }
    }

    private func skipGuide() {
        cancelGuideAction()
        fail(nil)
        yieldingForChat = false
        advance()
    }

    private func advance() {
        yieldingForChat = false
        let queue = progress.queue
        if progress.guideStep + 1 < queue.count {
            visit.update { p in p.guideStep += 1 }
        } else {
            goToChat()
        }
    }

    private func fail(_ message: String?) {
        issue = message
    }

    private func setStep(_ value: Int, for id: String) {
        visit.update { p in
            guard p.phase == .guide, p.queue.indices.contains(p.guideStep),
                  p.queue[p.guideStep] == id else { return }
            p.steps[id] = value
        }
    }

    private func markDone(_ id: String) {
        visit.update { p in
            guard p.phase == .guide, p.queue.indices.contains(p.guideStep),
                  p.queue[p.guideStep] == id else { return }
            if !p.done.contains(id) { p.done.append(id) }
        }
    }

    /// Runs one async guide action for the guide and step that started it.
    /// A second tap is ignored while it runs; Skip or leaving cancels it.
    private func startGuideAction(_ operation: @escaping @MainActor (OCLearnGuideActionTicket) async -> Void) {
        guard let ticket = action.begin(guide: currentID, step: currentStep) else { return }
        actionTask?.cancel()
        actionTask = Task { @MainActor in
            await operation(ticket)
            _ = action.finish(ticket)
        }
    }

    private func cancelGuideAction() {
        actionTask?.cancel()
        actionTask = nil
        action.cancel()
    }

    private func guideAction() {
        guard !busy else { return }
        fail(nil)
        let step = currentStep
        switch currentID {
        case "worker":
            if step == 0 { startWorker() } else { openArtifact() }
        case "voice":
            if step == 0 {
                startGuideAction { ticket in await checkOpenAI(ticket) }
            } else {
                startLiveVoice()
            }
        case "alerts":
            if case .unavailable = alertDelivery {
                fail(nil)
                app.present(.settings, settingsPage: .notifications)
            } else if step == 0 {
                startGuideAction { ticket in await allowAlerts(ticket) }
            } else {
                startGuideAction { ticket in await checkAlertDelivered(ticket) }
            }
        case "mic":
            if step == 0 {
                startGuideAction { ticket in await allowMicrophone(ticket) }
            } else {
                checkDictated()
            }
        case "phone":
            app.present(.settings, settingsPage: .server)
            fail(String(localized: "Follow the steps in Settings, then come back. You can skip this guide when you are done."))
        case "mac":
            app.present(.settings, settingsPage: .permissions)
            fail(String(localized: "This step is done on your Mac. Come back to Unbound when it is on."))
        case "share", "call", "film":
            app.openConnections()
            fail(String(localized: "You can finish setting it up now or come back from Help."))
        case "time":
            app.present(.schedules)
            fail(String(localized: "In Scheduled tasks, choose a time and write what you want Unbound to do."))
        default:
            break
        }
    }

    // MARK: Real features

    private var workerAttempt: OCLearnWorkerAttempt? {
        progress.workerAttempt(on: app.server.selectedKey)
    }

    private func startWorker() {
        guard workspace.isOnline else {
            fail(String(localized: "Your computer isn’t connected. Reconnect before asking for a packing list."))
            return
        }
        startGuideAction { ticket in await runWorker(ticket) }
    }

    private func runWorker(_ ticket: OCLearnGuideActionTicket) async {
        do {
            let attempt: OCLearnWorkerAttempt
            if let saved = workerAttempt {
                attempt = saved
            } else {
                guard let server = app.server.selectedKey, let thread = await OCLearnChat.general(in: workspace),
                      app.server.selectedKey == server, app.server.api?.scopeID == workspace.api.scopeID,
                      let folder = thread.session.directory, !folder.isEmpty else {
                    if action.isCurrent(ticket), !Task.isCancelled {
                        fail(String(localized: "Couldn’t open General, the chat for this guide. Try again."))
                    }
                    return
                }
                let starterPath = "Artifacts/.day-plan-starter.html"
                guard let starterURL = OCLearnCatalog.packingListStarterURL else {
                    if action.isCurrent(ticket), !Task.isCancelled {
                        fail(String(localized: "This version of Unbound is missing the sample page. Try the guide after updating."))
                    }
                    return
                }
                // Don't send a paid request if this computer can't keep the page.
                _ = try await workspace.api.get(OCArtifactLibrary.publishedPath, query: OCAPI.location(folder))
                let starter = try await OCFile.read(api: workspace.api, directory: folder, name: starterPath)
                try await starter.write(Data(contentsOf: starterURL), api: workspace.api)
                // The visible copy in Make is the private publication, not
                // this temporary file, which can't save its interactive state.
                let output = "Artifacts/.day-plan-\(UUID().uuidString.prefix(8)).html"
                let request = OCLearnCatalog.workerRequest(place: progress.place, people: progress.people,
                                                           custom: progress.draftEdited ? progress.sent : nil, output: output)
                attempt = OCLearnWorkerAttempt(server: server, directory: folder, output: output,
                                               launch: .init(parentID: thread.id, text: request))
                try Task.checkCancellation()
                guard action.isCurrent(ticket) else { return }
                visit.update { $0.workerAttempt = attempt }
            }

            // Give the job to a real native child chat. Keep its request and
            // output path when reopening or retrying, so a tap can't start it twice.
            let receipt: String?
            do {
                receipt = try await attempt.launch.admittedPrompt(in: workspace.client)
            } catch let error as OCError where error.status == 404 {
                receipt = nil
            }
            if let receipt {
                guard receipt == attempt.launch.text else {
                    if action.isCurrent(ticket), !Task.isCancelled {
                        fail(String(localized: "This helper has a different job. Open Tasks to see what it’s doing."))
                    }
                    return
                }
            } else {
                try await workspace.start(attempt.launch)
            }
            for _ in 0..<150 {
                try Task.checkCancellation()
                let file = try? await OCFile.read(api: workspace.api, directory: attempt.directory, name: attempt.output)
                if let data = file?.original, let html = String(data: data, encoding: .utf8),
                   !html.contains("\"one shared item\""), html.contains("PLAN"),
                   html.contains("All packed."), html.contains("messageHandlers?.unboundAnswers") {
                    let publication = try await keepPackingList(html, madeBy: attempt)
                    if !Task.isCancelled, action.isCurrent(ticket) {
                        visit.update { p in
                            guard p.phase == .guide, p.queue.indices.contains(p.guideStep),
                                  p.queue[p.guideStep] == ticket.guide else { return }
                            p.steps["worker"] = 1
                            p.artifact = publication
                            if !p.done.contains("worker") { p.done.append("worker") }
                        }
                    }
                    return
                }
                try await Task.sleep(for: .seconds(2))
            }
            if action.isCurrent(ticket), !Task.isCancelled {
                fail(String(localized: "The page hasn’t appeared yet. Check the helper in Tasks, or come back and check again."))
            }
        } catch is CancellationError {
            // Leaving the guide stops checking, not the task on the computer.
        } catch let error as OCError where error.status == 403 {
            if action.isCurrent(ticket), !Task.isCancelled {
                fail(String(localized: "This computer isn’t letting Unbound save pages. Check that Artifacts is on under Settings → Server → Advanced → Experiments."))
            }
        } catch {
            if action.isCurrent(ticket), !Task.isCancelled {
                fail(String(localized: "Couldn’t get the packing list. Check that your computer is connected, then try again."))
            }
        }
    }

    private func keepPackingList(_ html: String, madeBy attempt: OCLearnWorkerAttempt) async throws -> String {
        let path = OCArtifactLibrary.publishedPath
        let location = OCAPI.location(attempt.directory)
        let title = String(localized: "Day plan")
        func privateResult(_ row: OCValue) -> String? {
            guard row["sessionID"].string == attempt.launch.sessionID, row["entry"].string == "index.html",
                  row["provider"].string == "local", row["visibility"].string == "local" else { return nil }
            return OCArtifactItem.publicationID(row)
        }
        // A reply lost just after creation must not make another copy on retry.
        let existing = try await workspace.api.get(path, query: location)
        if let saved = existing["data"].array.lazy.compactMap(privateResult).first { return saved }
        let files = try OCLearnCatalog.packingListFiles(html)
        let response = try await workspace.api.send("POST", path, body: [
            "sessionID": .string(attempt.launch.sessionID), "title": .string(title), "visibility": "local",
            "files": .object(files.mapValues(OCValue.string)),
        ], query: location)
        guard let id = privateResult(response["data"]) else {
            throw OCError("The computer did not confirm a private page.")
        }
        return id
    }

    private var packingList: OCArtifactItem? {
        guard workerAttempt != nil, let id = progress.artifact, id.hasPrefix("art_") else { return nil }
        return OCArtifactItem(publication: id, linkTitle: visit.progress.place.pageTitle)
    }

    private func openArtifact() {
        guard let item = packingList else {
            fail(String(localized: "Couldn’t find the packing list. Open Make to look for it."))
            return
        }
        app.open(.artifact(item))
    }

    private func checkOpenAI(_ ticket: OCLearnGuideActionTicket) async {
        do {
            let entries = try await OCIntegrationAuth(api: workspace.api, directory: directory).providers()
            guard !Task.isCancelled, action.isCurrent(ticket) else { return }
            let ready = entries.contains { entry in
                entry.isModelAccount && entry.hasReadyConnection
                    && (entry.id.lowercased().contains("openai") || entry.name.lowercased().contains("openai"))
            }
            await MainActor.run {
                guard action.isCurrent(ticket) else { return }
                if ready {
                    setStep(1, for: ticket.guide)
                } else {
                    fail(String(localized: "Open Connections and look for OpenAI API, the connection that uses your pay-as-you-go account. Add it, then try again."))
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard action.isCurrent(ticket) else { return }
                fail(OCServerSelection.explain(error))
            }
        }
    }

    private func startLiveVoice() {
        guard let makePeer = app.makeVoicePeer else {
            fail(String(localized: "This version of Unbound can’t start a spoken call."))
            return
        }
        liveVoiceSeen = false
        heardSpokenReply = false
        startGuideAction { ticket in
            guard let target = await OCLearnChat.general(in: workspace) else {
                guard !Task.isCancelled, action.isCurrent(ticket) else { return }
                fail(String(localized: "Couldn’t open the chat for a spoken call. Check that your computer is connected, then try again."))
                return
            }
            guard !Task.isCancelled, action.isCurrent(ticket) else { return }
            let started = workspace.startVoice(in: target, makePeer: makePeer)
            guard action.isCurrent(ticket) else { return }
            if started == nil {
                fail(String(localized: "Couldn’t start live voice. Close any call that is open and try again."))
            }
        }
    }

    private func voiceChanged(_ phase: OCLiveCall.Phase?) {
        guard currentID == "voice", progress.phase == .guide, !isDone else { return }
        if let call = workspace.voice {
            if call.phase == .live || phase == .live { liveVoiceSeen = true }
            if call.transcript.hasSpokenReply { heardSpokenReply = true }
            let replied = OCLearnFlowDecision.liveVoiceAnswered(
                liveVoiceSeen: liveVoiceSeen, heardSpokenReply: heardSpokenReply,
                hasSpokenReply: call.transcript.hasSpokenReply)
            // A call that stops with an error stays in the workspace until it is
            // put away. Step the guide back in with the reason instead of hiding it
            // forever, unless the answer was already spoken.
            if call.phase == .unavailable || (call.phase == .ended && call.issue != nil) {
                liveVoiceSeen = false
                heardSpokenReply = false
                workspace.dismissVoice()
                if replied {
                    markDone("voice")
                    setStep(1, for: "voice")
                } else {
                    fail(String(localized: "Live voice stopped before it could answer. Check your OpenAI connection and microphone, then try again."))
                }
                return
            }
            if call.phase == .ended {
                liveVoiceSeen = false
                heardSpokenReply = false
                workspace.dismissVoice()
                if replied {
                    markDone("voice")
                    setStep(1, for: "voice")
                } else {
                    fail(String(localized: "The call ended before an answer. Tap the sound-wave button and say “What should I pack?”"))
                }
                return
            }
        } else if phase == nil, liveVoiceSeen {
            let replied = OCLearnFlowDecision.liveVoiceAnswered(
                liveVoiceSeen: liveVoiceSeen, heardSpokenReply: heardSpokenReply,
                hasSpokenReply: false)
            liveVoiceSeen = false
            heardSpokenReply = false
            if replied {
                markDone("voice")
                setStep(1, for: "voice")
            } else {
                fail(String(localized: "The call ended before an answer. Tap the sound-wave button and say “What should I pack?”"))
            }
        }
    }

    private func allowAlerts(_ ticket: OCLearnGuideActionTicket) async {
        #if os(iOS)
        await OCLearnAlerts.enable(for: workspace.api)
        guard !Task.isCancelled, action.isCurrent(ticket) else { return }
        let status = OCNotificationSummary.checklistStatus(for: workspace.api)
        let delivery = OCNotificationSummary.delivery(for: workspace.api)
        let state = await OCLearnRealState.read()
        await MainActor.run {
            guard action.isCurrent(ticket) else { return }
            sockets = state
            if OCLearnAlerts.isReady(status) {
                setStep(1, for: ticket.guide)
            } else {
                fail(OCLearnAlerts.failureMessage(for: status, delivery: delivery))
            }
        }
        #else
        await MainActor.run {
            guard action.isCurrent(ticket) else { return }
            fail(String(localized: "Alerts arrive on an iPhone or iPad. Finish this guide there."))
        }
        #endif
    }

    private func checkAlertDelivered(_ ticket: OCLearnGuideActionTicket) async {
        #if os(iOS)
        let delivered = await OCLearnAlertEvidence.anyDelivered()
        let recent = OCLearnAlertEvidence.sawRecent()
        await MainActor.run {
            guard action.isCurrent(ticket) else { return }
            if delivered || recent {
                markDone(ticket.guide)
                setStep(1, for: ticket.guide)
            } else {
                fail(String(localized: "No alert has arrived yet. Ask Unbound for something that finishes later, close the chat, and wait for one."))
            }
        }
        #else
        guard action.isCurrent(ticket) else { return }
        fail(String(localized: "Alerts arrive on an iPhone or iPad. Finish this guide there."))
        #endif
    }

    private func allowMicrophone(_ ticket: OCLearnGuideActionTicket) async {
        #if os(iOS)
        let granted: Bool
        if AVAudioApplication.shared.recordPermission == .granted {
            granted = true
        } else {
            granted = await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { ok in continuation.resume(returning: ok) }
            }
        }
        await MainActor.run {
            guard action.isCurrent(ticket) else { return }
            sockets.microphoneAllowed = granted
            if granted {
                setStep(1, for: ticket.guide)
            } else {
                fail(String(localized: "Microphone access is off. Allow it for Unbound in the device’s privacy settings."))
            }
        }
        #else
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        await MainActor.run {
            guard action.isCurrent(ticket) else { return }
            sockets.microphoneAllowed = granted
            if granted {
                setStep(1, for: ticket.guide)
            } else {
                fail(String(localized: "Microphone access is off. Allow it for Unbound in System Settings."))
            }
        }
        #endif
    }

    private func checkDictated() {
        let arrived = (workspace.thread?.dictation.arrivals ?? 0) > 0
        if arrived {
            yieldingForChat = false
            let id = currentID
            markDone(id)
            setStep(1, for: id)
        } else {
            // The next step uses the real chat. Step aside until words reach
            // the draft, then come back by ourselves with the result.
            yieldingForChat = true
            app.tab = .chat
            app.uncoverChat()
            fail(nil)
        }
    }

    // MARK: Done

    private var done: some View {
        let meta = currentMeta
        let queue = progress.queue
        let hasNext = progress.guideStep + 1 < queue.count
        let next = hasNext ? OCLearnCatalog.guide(queue[progress.guideStep + 1]) : nil
        let observed = isDone
        let extra: String? = hasNext ? String(localized: "Next: \(next?.title ?? "")")
            : (observed ? String(localized: "Choose more features") : nil)
        return OCLearnDoneScreen(
            observed: observed,
            proof: meta.proof,
            missing: meta.missing,
            primaryTitle: observed ? meta.doneTitle : "",
            onPrimary: { donePrimary() },
            secondaryTitle: String(localized: "Back to chat"),
            onSecondary: { goToChat() },
            extraTitle: extra,
            onExtra: {
                if hasNext { advance() }
                else { visit.update { p in p.phase = .goals } }
            },
            onHelp: { showsHelp = true })
    }

    /// Opens or uses the result the person just made.
    private func donePrimary() {
        fail(nil)
        switch currentID {
        case "worker": openArtifact()
        case "voice", "mic": goToChat()
        case "alerts": app.present(.settings, settingsPage: .notifications)
        case "phone": app.present(.settings, settingsPage: .server)
        case "mac": app.present(.settings, settingsPage: .permissions)
        case "time": app.present(.schedules)
        case "share", "call", "film": app.openConnections()
        default: goToChat()
        }
    }

    private func goToChat() {
        fail(nil)
        cancelGuideAction()
        yieldingForChat = false
        visit.update { p in p.phase = .goals }
        visit.pause(label: String(localized: "Try another guide"))
    }

    // MARK: Help and Ask

    private var helpSheet: some View {
        OCLearnHelpScreen(
            features: OCLearnHelpBuilder.features(app: app, sockets: sockets),
            guides: OCLearnHelpBuilder.guides(app: app, sockets: sockets),
            faq: OCLearnHelpBuilder.faq(delivery: alertDelivery),
            canResume: visit.canResume,
            resumeLabel: visit.resumeLabel,
            onAsk: { pendingHelp = .ask; showsHelp = false },
            onResume: { pendingHelp = .resume; showsHelp = false },
            onReplay: { pendingHelp = .replay; showsHelp = false },
            onStart: { id in
                pendingHelp = .destination(OCLearnHelpRouter.destination(for: id))
                showsHelp = false
            },
            onClose: { showsHelp = false })
        .environment(\.duetPalette, palette)
    }

    private func runPendingHelp() {
        guard let action = pendingHelp else { return }
        pendingHelp = nil
        switch action {
        case .ask:
            askQuestion = ""
            showsAsk = true
        case .resume:
            visit.resume()
        case .replay:
            visit.replay()
        case .destination(let destination):
            openHelpDestination(destination)
        }
    }

    private func openHelpDestination(_ destination: OCLearnHelpDestination) {
        guard visit.active, visit === app.server.learn, app.workspace === workspace else { return }
        switch destination {
        case .sample:
            showsSample = true
        case .guide(let guide):
            cancelGuideAction()
            yieldingForChat = false
            liveVoiceSeen = false
            heardSpokenReply = false
            fail(nil)
            OCLearnHelpRouter.launchGuide(guide, visit: visit)
        default:
            OCLearnHelpRouter.open(destination, app: app, workspace: workspace, visit: visit)
        }
    }
}

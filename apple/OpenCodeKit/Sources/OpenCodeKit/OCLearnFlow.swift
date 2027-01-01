import SwiftUI
import Observation
#if os(iOS)
import UIKit
#endif

/// The first-open tutorial, "Learn by doing". It shows the opening message,
/// then asks for a server and an AI provider only when the first message needs
/// them. Pairing, sign-in and sending use the app's real models; a step is only
/// marked done from what actually happened.
struct OCLearnFlow: View {
    let app: OpenCodeApplication
    let visit: OCLearnVisit

    @Environment(\.duetPalette) private var palette
    @State private var step: Step
    @State private var link = ""
    @State private var review: OCPairingReview?
    @State private var busy = false
    @State private var issue: String?
    @State private var scanning = false
    @State private var pairUsingLink = false
    @State private var draft: String
    @State private var showsLeave = false
    @State private var showsHelp = false
    @State private var pendingHelpDestination: OCLearnHelpDestination?
    @State private var stepBeforeSample: Step?
    @State private var providerList = OCLearnProviderList()
    @State private var providerReloadToken = 0
    @State private var handledScope: UUID?
    @State private var resumeFromProviderOnConnect = false
    @State private var sending = false
    @State private var sendTask: Task<Void, Never>?
    @State private var signInEntry: OCProviderEntry?
    @State private var showOtherProviders = false
    @State private var localSetup: LocalModelSetup?
    @State private var pickedLocalModel: (model: OCModelOption, scope: UUID)?
    @State private var pendingProvider: OCProviderEntry?
    @State private var localBusy = false
    @State private var scanOwner = UUID()

    private struct LocalModelSetup: Identifiable {
        let id = UUID()
        let api: OCAPI
        let directory: String
        let scope: UUID
    }

    private enum Step: String {
        case start, pair, review, newServer, whereToWork, provider, sample
    }

    @MainActor init(app: OpenCodeApplication, visit: OCLearnVisit) {
        self.app = app
        self.visit = visit
        _draft = State(initialValue: visit.currentDraft)
        #if os(macOS)
        let fallback = OCLearnFlowDecision.resumedSetupPage(
            isMac: true, local: app.server.local, serversEmpty: app.server.servers.isEmpty,
            showsWelcome: app.server.showsWelcome, isSettingUp: app.server.isSettingUp)
        #else
        let fallback = "pair"
        #endif
        let page = OCLearnFlowDecision.initialSetupPage(
            saved: visit.progress.setupPage, hasConnection: app.server.api != nil, fallback: fallback)
        let restored = Step(rawValue: page) ?? .start
        #if os(iOS)
        let saved: Step = restored == .whereToWork ? .pair : restored
        #else
        let saved = restored
        #endif
        // Invitations are not saved. Ask for the link again after a relaunch.
        _step = State(initialValue: saved == .review ? .pair : saved)
        _pairUsingLink = State(initialValue: saved == .review)
    }

    private var workspace: OCWorkspace? {
        guard let workspace = app.workspace, workspace.api.scopeID == app.server.api?.scopeID else { return nil }
        return workspace
    }

    private var directory: String {
        if let home = workspace?.home, !home.isEmpty { return home }
        #if os(macOS)
        if app.server.local { return app.server.macDirectory }
        #endif
        return ""
    }

    private var deviceLabel: String {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "iPad") : String(localized: "iPhone")
        #else
        return String(localized: "Mac")
        #endif
    }

    var body: some View {
        content
            .background(palette.background.ignoresSafeArea())
            .task(id: app.workspace?.api.scopeID) {
                guard let workspace else { return }
                await workspace.follow()
            }
            .task(id: connectionKey) {
                await connectionBecameReady()
            }
            .task(id: providerLoadKey) {
                await loadProviders()
            }
            .onChange(of: draft) { _, value in
                visit.update { progress in
                    if progress.draft != value {
                        progress.draft = value
                        progress.draftEdited = value != progress.place.draft
                    }
                }
            }
            .onChange(of: step) { _, value in
                visit.update { $0.setupPage = value.rawValue }
            }
            .onChange(of: localSheetOpen, initial: true) { _, open in
                app.learnSheetOpen = open
            }
            .onChange(of: app.server.api?.scopeID) { previous, current in
                guard OCLearnFlowDecision.clearsOpenProviderForm(shownOnServer: previous, currentServer: current) else { return }
                pickedLocalModel = nil
                signInEntry = nil
                showOtherProviders = false
                pendingProvider = nil
                localSetup = nil
                providerList.reset()
                if OCLearnFlowDecision.serverLostWhileChoosingProvider(
                    previousServer: previous, currentServer: current, step: step.rawValue) {
                    issue = app.server.error ?? String(localized: "Your computer isn’t connected. Choose how to connect again.")
                    resumeFromProviderOnConnect = true
                    step = serverStep()
                }
            }
            .onDisappear {
                sendTask?.cancel()
                providerList.cancel()
                app.learnSheetOpen = false
            }
            .confirmationDialog("Leave the tutorial?", isPresented: $showsLeave, titleVisibility: .visible) {
                Button("Leave", role: .destructive) { pause() }
                Button("Keep going", role: .cancel) {}
            } message: {
                Text("Your draft is kept. Resume from Help whenever you like.")
            }
            #if os(iOS)
            .sheet(isPresented: $scanning) {
                OCPairScanner { scanned in
                    scanning = false
                    reviewLink(scanned)
                }
            }
            #endif
            .sheet(isPresented: $showsHelp, onDismiss: { runPendingHelp() }) {
                OCLearnHelpSheet(app: app, workspace: workspace, visit: visit, onOpen: { destination in
                    pendingHelpDestination = destination
                    showsHelp = false
                }, onClose: {
                    showsHelp = false
                })
                .environment(\.duetPalette, palette)
            }
            .sheet(item: $signInEntry, onDismiss: {
                requestProviderReload()
            }) { entry in
                if let api = workspace?.api ?? app.server.api {
                    OCSignIn(api: api, directory: directory,
                             integrationID: entry.id, onChange: {
                        requestProviderReload()
                    }, provider: entry)
                    .environment(\.duetPalette, palette)
                }
            }
            .sheet(item: $localSetup, onDismiss: useLocalModel) { setup in
                OCLocalModelSetup(models: .init(api: setup.api, directory: setup.directory),
                                  canAct: hasConnection) {
                    pickedLocalModel = ($0, setup.scope)
                }
                .environment(\.duetPalette, palette)
            }
            .sheet(isPresented: $showOtherProviders, onDismiss: {
                if hasConnection, let entry = pendingProvider {
                    signInEntry = entry
                }
                pendingProvider = nil
                requestProviderReload()
            }) {
                OCLearnAllProvidersSheet(entries: allProviderEntries, directory: directory) { entry in
                    pendingProvider = entry
                }
                .environment(\.duetPalette, palette)
            }
            .modifier(OCLearnNotificationLifecycle(app: app, workspace: workspace))
    }

    private var localSheetOpen: Bool {
        scanning || showsHelp || signInEntry != nil || showOtherProviders || localSetup != nil
    }

    private var allProviderEntries: [OCProviderEntry] {
        providerList.providers.filter { $0.isModelAccount && !OCProviderName.isLocal($0.id) }
    }

    private var connectionKey: String {
        OCLearnFlowDecision.connectionKey(
            scope: workspace?.api.scopeID, step: step.rawValue,
            isOnline: workspace?.isOnline ?? false,
            hasDirectorySnapshot: workspace?.hasDirectorySnapshot ?? false,
            home: workspace?.home, isSettingUp: app.server.isSettingUp,
            isLocal: app.server.local)
    }

    /// The provider task belongs to the ready workspace and an explicit refresh
    /// request, never to the tutorial step.
    private var providerLoadKey: String {
        guard let workspace, isReady(workspace) else { return "none-\(providerReloadToken)" }
        return "\(workspace.api.scopeID.uuidString)|\(workspace.api.baseURL.absoluteString)|\(directory)|\(providerReloadToken)"
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .start:
            OCLearnStartScreen(
                place: visit.progress.place,
                draft: $draft,
                onPlace: { place in choose(place) },
                onSkip: { pause(label: "Your first message") },
                onLater: { pause(label: "Your first message") },
                onHelp: { showsHelp = true },
                onMenu: { showsLeave = true },
                onSend: { sendTapped() },
                onTools: { needsServer() },
                onMic: { needsServer() },
                onVoice: { needsServer() },
                issue: issue)
        case .pair:
            OCLearnPairScreen(
                link: $link,
                deviceLabel: deviceLabel,
                canScan: canScan,
                busy: busy,
                initiallyUsingLink: pairUsingLink,
                issue: issue,
                onScan: { scanning = true },
                onReview: { reviewLink(link) },
                onNewServer: { issue = nil; step = .newServer },
                onSample: { beginSample() },
                onLater: { pause(label: "Connect your computer") },
                onHelp: { showsHelp = true })
        case .review:
            OCLearnPairReviewScreen(
                address: review?.server.absoluteString ?? "",
                busy: busy,
                needsNewLink: review != nil && app.server.currentReview(review) == nil,
                issue: issue,
                onPair: pair,
                onChangeLink: { issue = nil; review = nil; pairUsingLink = true; step = .pair },
                onLater: { pause(label: "Connect your computer") },
                onHelp: { showsHelp = true })
        case .newServer:
            OCLearnNewServerScreen(
                onLater: { pause(label: "Set up your computer") },
                onBack: { issue = nil; step = .pair },
                onHelp: { showsHelp = true })
        case .whereToWork:
            OCLearnWhereScreen(
                busy: localBusy,
                issue: issue,
                onLocal: { startLocal() },
                onRemote: { issue = nil; step = .pair },
                onLater: { pause(label: "Where should I work?") },
                onHelp: { showsHelp = true })
        case .provider:
            OCLearnProviderScreen(
                connectedNote: connectedNote,
                providers: providerRows,
                busy: sending,
                checking: providerList.state == .loading
                    || (providerList.state == .idle && hasConnection),
                issue: issue ?? providerList.failure,
                onChoose: { id in chooseProvider(id) },
                onLocal: { startLocalModel() },
                onOther: { showOtherProviders = true },
                onLater: { pause(label: "Choose your AI") },
                onHelp: { showsHelp = true },
                failed: providerList.state == .failed,
                canChoose: hasConnection,
                onRetry: { requestProviderReload() })
        case .sample:
            OCLearnSampleChecklistScreen(
                place: visit.progress.place,
                people: Binding(get: { visit.progress.people }, set: { value in visit.update { $0.people = value } }),
                checks: Set(visit.progress.checks),
                onToggle: { index in
                    visit.update { progress in
                        if let at = progress.checks.firstIndex(of: index) { progress.checks.remove(at: at) }
                        else { progress.checks.append(index) }
                    }
                },
                onChangePeople: { _ in },
                onConnect: { leaveSample() },
                onLater: { pause(label: "Try a sample") },
                onHelp: { showsHelp = true },
                onMenu: { showsLeave = true })
        }
    }

    private func isReady(_ workspace: OCWorkspace) -> Bool {
        workspace.isOnline && workspace.hasDirectorySnapshot
            && (app.server.local || !(workspace.home ?? "").isEmpty)
    }

    private var hasConnection: Bool {
        guard let workspace else { return false }
        return isReady(workspace)
    }

    private func requestProviderReload() {
        providerReloadToken += 1
    }

    private func loadProviders() async {
        guard let workspace else {
            providerList.reset()
            return
        }
        // A short disconnect keeps the loaded rows on screen (disabled) so
        // an open provider list or sheet doesn't go blank while it reconnects.
        guard isReady(workspace) else { return }
        let api = workspace.api
        let scope = api.scopeID
        let directory = directory
        await providerList.load {
            let entries = try await OCIntegrationAuth(api: api, directory: directory).providers()
            guard !Task.isCancelled, api.scopeID == scope,
                  self.app.server.api?.scopeID == scope else { throw CancellationError() }
            return entries
        }
    }

    private func beginSample() {
        issue = nil
        if step != .sample { stepBeforeSample = step }
        step = .sample
    }

    private func leaveSample() {
        issue = nil
        let remembered = stepBeforeSample?.rawValue
        let page = OCLearnFlowDecision.sampleConnectPage(
            remembered: remembered, hasConnection: hasConnection,
            fallback: serverStep().rawValue)
        let landing = Step(rawValue: page) ?? serverStep()
        if hasConnection, landing == .provider, let workspace {
            handledScope = workspace.api.scopeID
            resumeFromProviderOnConnect = false
        } else if remembered == "provider" {
            let connectSteps: Set<Step> = [.pair, .review, .newServer, .whereToWork]
            resumeFromProviderOnConnect = connectSteps.contains(landing)
        }
        step = landing
    }

    private var canScan: Bool {
        #if os(iOS)
        true
        #else
        false
        #endif
    }

    private var connectedNote: String? {
        OCLearnFlowDecision.connectedNote(connected: hasConnection, isLocal: app.server.local)
    }

    private var providerRows: [OCLearnProviderRow] {
        let entries = allProviderEntries
        let ready = entries.filter(\.hasReadyConnection)
        let featured = entries.filter { !$0.hasReadyConnection && ["openai", "claude-agent"].contains($0.id) }
        return (ready + featured).prefix(4).map { entry in
            OCLearnProviderRow(id: entry.id, name: entry.name,
                               detail: entry.hasReadyConnection ? String(localized: "Ready to use")
                                   : (entry.needsAttention ? String(localized: "Finish signing in")
                                      : String(localized: "Sign in to use this provider")),
                               ready: entry.hasReadyConnection)
        }
    }

    // MARK: - Opening choices

    private func choose(_ place: OCLearnPlace) {
        issue = nil
        visit.update { progress in
            progress.place = place
            progress.draft = place.draft
            progress.draftEdited = false
            progress.checks = []
        }
        draft = place.draft
    }

    private func needsServer() {
        issue = nil
        if workspace == nil {
            step = serverStep()
        } else {
            sendTapped()
        }
    }

    private func serverStep() -> Step {
        #if os(macOS)
        let page = OCLearnFlowDecision.resumedSetupPage(
            isMac: true, local: app.server.local, serversEmpty: app.server.servers.isEmpty,
            showsWelcome: app.server.showsWelcome, isSettingUp: app.server.isSettingUp)
        #else
        let page = "pair"
        #endif
        return Step(rawValue: page) ?? .pair
    }

    private func sendTapped() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = text
        issue = nil
        if OCLearnFlowDecision.sendAction(hasWorkspace: workspace != nil) == .askForServer {
            step = serverStep()
            return
        }
        guard !sending else { return }
        sendTask?.cancel()
        sendTask = Task { await continueAfterServer() }
    }

    private func reviewLink(_ raw: String) {
        issue = nil
        do {
            let candidate = try OCPairingReview(raw)
            review = candidate
            link = ""
            step = .review
        } catch {
            issue = canScan
                ? String(localized: "That isn’t a pairing link. Copy the full link from Pair another device, or scan the code here.")
                : String(localized: "That isn’t a pairing link. Copy the full link from Pair another device and paste it here.")
        }
    }

    private func pair() {
        guard let review, !busy else { return }
        busy = true
        issue = nil
        Task {
            let ok = await app.server.connect(review.server, review: review, owner: scanOwner)
            busy = false
            if !ok {
                issue = app.server.currentReview(review) == nil
                    ? String(localized: "Couldn’t connect. Make sure the computer is on and both devices are on the same private network. Then get a new pairing link.")
                    : String(localized: "Couldn’t reach that computer. Make sure it’s on and both devices are on the same private network, then try again.")
            }
        }
    }

    private func startLocal() {
        #if os(macOS)
        guard !localBusy else { return }
        issue = nil
        let choice = OCLearnFlowDecision.localChoice(
            alreadyConnected: app.server.local && hasConnection,
            localRunning: app.server.local)
        if choice == .goToProvider {
            if let workspace, hasConnection { handledScope = workspace.api.scopeID }
            step = .provider
            return
        }
        localBusy = true
        Task {
            if choice == .restartMac {
                await app.server.restartMac()
            } else {
                await app.server.startMac()
            }
            // startMac returns once the engine is up; the workspace is created
            // and filled in afterwards. Wait for that separately rather than
            // showing an error while it is still arriving.
            let ready = await waitForLocalConnection()
            guard !Task.isCancelled else { return }
            localBusy = false
            if ready, app.server.local, let workspace, isReady(workspace) {
                handledScope = workspace.api.scopeID
                if step == .whereToWork { step = .provider }
                issue = nil
            } else if step == .whereToWork {
                issue = String(localized: "Couldn’t get this Mac ready. Try again, or choose Another computer.")
            }
        }
        #endif
    }

    #if os(macOS)
    private func waitForLocalConnection(seconds: Double = 20) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return false }
            if app.server.local, let workspace, isReady(workspace) { return true }
            if app.server.error != nil { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
    #endif

    private func pause(label: String? = nil) {
        if workspace != nil { app.server.setupChecklist.finish(for: app.server.selectedKey) }
        visit.update { progress in
            progress.paused = true
            progress.pausedPage = progress.phase.rawValue
            progress.pausedLabel = label ?? progress.pausedLabel
            progress.draft = draft
            progress.draftEdited = draft != progress.place.draft
        }
    }

    // MARK: - Server, provider and first message

    private func connectionBecameReady() async {
        guard let workspace, isReady(workspace) else { return }
        let result = OCLearnFlowDecision.connectionReady(
            currentStep: step.rawValue, handled: handledScope == workspace.api.scopeID,
            hasChats: workspace.hasChats, replaying: visit.progress.replaying,
            isLocal: app.server.local, resumedFromProvider: resumeFromProviderOnConnect)
        switch result {
        case .ignore:
            return
        case .finishTutorial:
            handledScope = workspace.api.scopeID
            issue = nil
            visit.finish()
            app.server.setupChecklist.finish(for: app.server.selectedKey)
        case .goToProvider:
            handledScope = workspace.api.scopeID
            resumeFromProviderOnConnect = false
            issue = nil
            step = .provider
        }
    }

    private func continueAfterServer() async {
        guard let workspace, !sending else { return }
        if isReady(workspace) { handledScope = workspace.api.scopeID }
        step = .provider
        requestProviderReload()
    }

    private func runPendingHelp() {
        guard let destination = pendingHelpDestination else { return }
        pendingHelpDestination = nil
        switch destination {
        case .sample:
            beginSample()
        case .guide(let guide):
            guard !visit.showsSetup else { return }
            OCLearnHelpRouter.launchGuide(guide, visit: visit)
        default:
            guard !visit.showsSetup else { return }
            OCLearnHelpRouter.open(destination, app: app, workspace: workspace, visit: visit)
        }
    }

    private func chooseProvider(_ id: String) {
        guard let entry = providerList.providers.first(where: { $0.id == id }) else { return }
        if entry.hasReadyConnection {
            guard let workspace, hasConnection else {
                issue = String(localized: "Your computer isn’t connected. Reconnect to choose an AI provider.")
                requestProviderReload()
                return
            }
            visit.update { $0.provider = entry.name }
            guard !sending else { return }
            sendTask?.cancel()
            sendTask = Task { await sendFirstMessage(workspace, provider: entry.name) }
        } else {
            guard (workspace?.api ?? app.server.api) != nil else {
                issue = String(localized: "Your computer isn’t connected. Reconnect to sign in.")
                requestProviderReload()
                return
            }
            signInEntry = entry
        }
    }

    private func startLocalModel() {
        issue = nil
        guard let workspace else {
            step = serverStep()
            return
        }
        guard !directory.isEmpty else {
            issue = String(localized: "Waiting for your computer to finish connecting. Check your connection and try again. Your draft is still here.")
            return
        }
        localSetup = LocalModelSetup(api: workspace.api, directory: directory, scope: workspace.api.scopeID)
    }

    private func useLocalModel() {
        guard let selection = pickedLocalModel else { return }
        pickedLocalModel = nil
        guard hasConnection, let workspace, workspace.api.scopeID == selection.scope else {
            issue = String(localized: "The connection changed. Check for local models again. Your draft is still here.")
            return
        }
        guard !sending else { return }
        sendTask?.cancel()
        sendTask = Task {
            await sendFirstMessage(workspace, provider: selection.model.providerName, model: selection.model.reference)
        }
    }

    private var sendStillActive: Bool {
        !Task.isCancelled && visit.showsSetup && !visit.progress.paused
    }

    private func sendFirstMessage(_ workspace: OCWorkspace, provider: String?, model: OCModelReference? = nil) async {
        guard !sending, sendStillActive, workspace.api.scopeID == app.server.api?.scopeID else { return }
        sending = true
        issue = nil
        defer { sending = false }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            step = .start
            return
        }
        do {
            if !workspace.sessions.contains(where: { $0.parentID == nil && $0.archivedAt == nil }) {
                try await workspace.create(title: "General", appearance: .init(icon: "house", color: "blue"))
                guard sendStillActive else { return }
            }
            let roots = workspace.sessions.filter { $0.parentID == nil && $0.archivedAt == nil }
            guard let target = roots.first(where: { $0.appearance.primary }) ?? roots.first else {
                issue = String(localized: "Couldn’t find a chat for your message. Your draft is still here. Try again.")
                return
            }
            if workspace.thread?.id != target.id { await workspace.open(target.id) }
            guard sendStillActive else { return }
            guard let thread = workspace.thread, thread.id == target.id else {
                issue = String(localized: "Couldn’t open the chat. Your draft is still here. Try again.")
                return
            }
            await thread.appear()
            guard sendStillActive, workspace.api.scopeID == app.server.api?.scopeID else { return }
            if let model, OCModelReference(native: thread.session.model) != model {
                guard let sessionDirectory = thread.session.directory ?? target.directory else {
                    throw OCError("That local model isn’t available in this workspace yet.")
                }
                let models = OCLocalModels(api: workspace.api, directory: sessionDirectory)
                guard try await models.waitFor(model) else {
                    throw OCError("That local model isn’t available in this workspace yet.")
                }
                guard sendStillActive, workspace.api.scopeID == app.server.api?.scopeID else { return }
                let updated = try await OCModelClient(api: workspace.api).setSessionModel(model, session: thread.session)
                guard sendStillActive, workspace.api.scopeID == app.server.api?.scopeID else { return }
                workspace.acceptSession(updated)
            }
            guard sendStillActive, workspace.api.scopeID == app.server.api?.scopeID else { return }
            guard let messageID = thread.submitTutorialMessage(text, requiring: model) else {
                issue = thread.hasPendingDelivery
                    ? String(localized: "Another message is waiting to send. Choose Later to check it in General, then resume from Help. Your draft is saved.")
                    : String(localized: "Couldn’t send your message. Your draft is still here. Check your connection and try again.")
                draft = text
                visit.update { progress in progress.draft = text; progress.draftEdited = true }
                return
            }
            draft = ""
            app.server.finishSetup()
            app.server.setupChecklist.finish(for: app.server.selectedKey)
            // Hand over to the app's real chat from here on.
            visit.update { progress in
                progress.phase = .firstReply
                progress.sent = text
                progress.firstMessageID = messageID
                progress.history.append(text)
                progress.draft = ""
                progress.draftEdited = true
                progress.paused = false
                progress.provider = provider
            }
        } catch {
            guard sendStillActive else { return }
            issue = model == nil
                ? String(localized: "Couldn’t open the chat. Your draft is still here. Check your connection and try again.")
                : String(localized: "Couldn’t use that local model. Your draft is still here. Check that the model is running and try again.")
        }
    }

}

/// Keeps notification taps and approval actions alive while the tutorial flow
/// (fresh setup or Replay) is on screen, using the same handlers as the app.
/// When #1357's root OCNotificationHost lands, drop this modifier and let that
/// one host cover OCLearnFlow; keep approvalSwitchFailed in the shared server
/// opener and pauseLearnForChat in the shared session opener.
private struct OCLearnNotificationLifecycle: ViewModifier {
    let app: OpenCodeApplication
    let workspace: OCWorkspace?

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if let workspace {
            content.ocNotificationLifecycle(
                api: workspace.api, isOnline: workspace.isOnline, conversationID: nil,
                canOpen: app.sheet == nil && !app.learnSheetOpen,
                makeRoom: { if app.sheet?.yieldsToNotification == true { app.dismissPanel() } },
                openServer: { app.openNotificationServer($0, from: workspace) },
                openSession: { sessionID, alert, _ in
                    await app.openNotificationSession(sessionID, alert: alert, in: workspace)
                })
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct OCLearnAllProvidersSheet: View {
    let entries: [OCProviderEntry]
    let directory: String
    let choose: (OCProviderEntry) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(entries) { entry in
                        Button {
                            choose(entry)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                                    Text(entry.status).font(.footnote).foregroundStyle(palette.muted)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                    .foregroundStyle(palette.muted)
                            }
                            .padding(.vertical, 12).frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().overlay(palette.border)
                    }
                }
                .padding(.horizontal, 20)
            }
            .background(palette.background)
            .navigationTitle("Other providers")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

/// The shared help dataset bundled with the app. It is the same features.json
/// the unbound-help skill and web tutorial are generated from.
enum OCLearnHelpData {
    struct Feature: Identifiable, Decodable, Equatable {
        let id: String
        let title: String
        /// Short plain name added by the help package; falls back to title.
        let shortTitle: String?
        let ask: [String]

        /// What rows and tabs show. Long title stays for search.
        var plainTitle: String {
            guard let shortTitle, !shortTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return title }
            return shortTitle
        }
        let summary: String
        let devices: String?
        let status: [String]?
        let statusDetail: String?
        let success: String?
        let steps: [Step]?

        struct Step: Decodable, Equatable {
            let heading: String?
            let items: [String]
        }
    }

    private struct Document: Decodable { let features: [Feature] }

    /// Decoded once for the life of the app; Help reads it on every render.
    static let cached: [Feature] = {
        guard let url = Bundle.module.url(forResource: "unbound-help-features", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let document = try? JSONDecoder().decode(Document.self, from: data) else { return [] }
        return document.features
    }()

    static func load() -> [Feature] { cached }
}

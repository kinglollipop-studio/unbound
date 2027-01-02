import Foundation
import Observation
import SwiftUI

/// The little shop the tutorial and the built-in demo share.
enum OCLearnShop {
    static let sceneAsset = "learn-shop"
    static let sceneLabel = String(localized: "Driftwood’s striped shop on the shore, with a sailboat and pines in the evening sun")

    /// The first real message. It has to work on any computer, where no shop files exist yet.
    static let draft = String(localized: "Driftwood’s shop crashes when the cart is empty. Write a small checkout function that sends people back to the shop instead, and show how you tested it.")
    static let listTitle = String(localized: "Checkout test list")
}

/// Whether the tutorial guide steps aside for a real app surface, and whether
/// it is actually painting over the chat.
enum OCLearnGuideSurface {
    static func yields(sheet: Bool, pane: Bool, artifact: Bool, hasVoice: Bool, waitingForUser: Bool,
                       pendingDecision: Bool = false, chat: Bool = false) -> Bool {
        sheet || pane || artifact || hasVoice || waitingForUser || pendingDecision || chat
    }

    static func coversChat(learnActive: Bool, phase: OCLearnPhase, yielding: Bool,
                           sheet: Bool, paneExpanded: Bool, artifact: Bool, artifactExpanded: Bool,
                           hasSideRoom: Bool, learnSheet: Bool = false) -> Bool {
        if sheet || paneExpanded || learnSheet { return true }
        if artifact && (artifactExpanded || !hasSideRoom) { return true }
        if learnActive && !yielding && [.setup, .goals, .guide, .done].contains(phase) { return true }
        return false
    }
}

/// What the tutorial's Send button does with the workspace it currently has.
enum OCLearnFlowSendAction: Equatable, Sendable {
    case askForServer, continueWithServer
}

enum OCLearnLocalChoice: Equatable, Sendable {
    case goToProvider, startMac, restartMac
}

enum OCLearnConnectionResult: Equatable, Sendable {
    case ignore, finishTutorial, goToProvider
}

/// What a connected server's first finished directory read found. It is kept
/// for that connection so a dropped stream or suspended read never decides
/// first-run setup a second time.
enum OCLearnFirstRead: Equatable, Sendable {
    case pending
    case empty
    case chats
}

/// What the first-run tutorial's setup should show in place of the normal app.
enum OCLearnSetupScreen: Equatable, Sendable {
    /// The tutorial's own setup screens cover the app.
    case tutorial
    /// The normal app is shown: opening, server list, welcome or workbench.
    case app
    /// The normal app is shown and the first directory read found chats, so
    /// setup is already behind the person and is marked done outside it.
    case finishOutsideTutorial
}

enum OCLearnFlowDecision {
    static func sendAction(hasWorkspace: Bool) -> OCLearnFlowSendAction {
        hasWorkspace ? .continueWithServer : .askForServer
    }

    /// One rule for the first-run setup screens at the app root. While a
    /// pairing link, saved server, engine start or connection is resolving,
    /// show the normal app rather than the tutorial. The first finished
    /// directory read decides once for that connected server and is held:
    /// chats finish setup outside the tutorial, none show the tutorial. A
    /// tutorial already moved through, paused, resumed or replayed stays in
    /// the tutorial.
    static func setupScreen(showsSetup: Bool, untouched: Bool, linkActive: Bool,
                            serverActive: Bool, firstRead: OCLearnFirstRead) -> OCLearnSetupScreen {
        guard showsSetup else { return .app }
        if linkActive { return .app }
        guard untouched else { return .tutorial }
        guard serverActive else { return .tutorial }
        switch firstRead {
        case .pending: return .app
        case .chats: return .finishOutsideTutorial
        case .empty: return .tutorial
        }
    }

    /// Where "Back to connecting" returns: a fresh Mac first chooses where to
    /// work, while phones and computers with a server go to the pairing step.
    static func resumedSetupPage(isMac: Bool, local: Bool, serversEmpty: Bool,
                                 showsWelcome: Bool, isSettingUp: Bool) -> String {
        if isMac && !local && ((serversEmpty && showsWelcome) || showsWelcome || isSettingUp) {
            return "whereToWork"
        }
        return local ? "provider" : "pair"
    }

    /// "Use this Mac" continues straight to Choose your AI when the Mac is
    /// already connected; otherwise it starts the local engine. If the engine
    /// is still marked local but its workspace is offline, retrying restarts it
    /// instead of letting startMac return without doing anything.
    static func localChoice(alreadyConnected: Bool, localRunning: Bool = false) -> OCLearnLocalChoice {
        if alreadyConnected { return .goToProvider }
        return localRunning ? .restartMac : .startMac
    }

    /// A saved setup page is restored only when its screen can do something:
    /// Choose your AI needs a connection, while a fresh install opens on start.
    static func initialSetupPage(saved: String?, hasConnection: Bool, fallback: String) -> String {
        guard let saved, !saved.isEmpty else { return "start" }
        if saved == "provider" {
            if hasConnection { return "provider" }
            return fallback == "provider" ? "whereToWork" : fallback
        }
        return saved
    }

    /// Where setup goes on after the demo: to connecting a computer, or to
    /// Choose your AI when one is connected. An offline local Mac goes back to
    /// "Where should I work?" rather than to an empty provider screen.
    static func demoExitPage(remembered: String?, hasConnection: Bool, fallback: String) -> String {
        if hasConnection { return "provider" }
        if let remembered, ["pair", "review", "newServer", "whereToWork"].contains(remembered) { return remembered }
        return fallback == "provider" ? "whereToWork" : fallback
    }

    /// The connection becoming ready moves setup once per server. It never
    /// moves someone who is not on a connecting step or already handled it,
    /// except when they came back to a connecting fallback
    /// while offline: the reconnected device belongs on Choose your AI, not
    /// stranded on pairing.
    static func connectionReady(currentStep: String, handled: Bool, hasChats: Bool,
                                replaying: Bool, isLocal: Bool,
                                resumedFromProvider: Bool = false) -> OCLearnConnectionResult {
        let connectSteps: Set<String> = ["pair", "review", "newServer", "whereToWork"]
        if resumedFromProvider, connectSteps.contains(currentStep) { return .goToProvider }
        guard !handled else { return .ignore }
        guard ["pair", "review", "newServer", "whereToWork", "provider"].contains(currentStep) else { return .ignore }
        if currentStep != "provider", !replaying, !isLocal, hasChats { return .finishTutorial }
        return .goToProvider
    }

    /// The success banner above Choose your AI appears only while the
    /// workspace is actually connected, never from a cached offline one.
    static func connectedNote(connected: Bool, isLocal: Bool) -> String? {
        guard connected else { return nil }
        return isLocal ? String(localized: "Running on this Mac.") : String(localized: "Your computer is connected.")
    }

    /// The connection task re-runs when the connection or the setup step
    /// changes, so going back from "Set up your computer" to pairing after a
    /// link paired the device advances instead of stranding the paired server.
    static func connectionKey(scope: UUID?, step: String, isOnline: Bool,
                              hasDirectorySnapshot: Bool, home: String?,
                              isSettingUp: Bool, isLocal: Bool) -> String {
        guard let scope else { return "none" }
        return "\(scope.uuidString)-\(step)-\(isOnline)-\(hasDirectorySnapshot)-\(home ?? "")-\(isSettingUp)-\(isLocal)"
    }

    /// An open provider form belongs to the server that opened it. Dropping
    /// the connection disables its actions but keeps the sheet and what was
    /// typed; only a different server clears it.
    static func clearsOpenProviderForm(shownOnServer: UUID?, currentServer: UUID?) -> Bool {
        shownOnServer != currentServer
    }

    /// A spoken answer already heard counts even if the call ends with an
    /// issue afterwards (for example an unconfirmed close or a remote session).
    static func liveVoiceAnswered(liveVoiceSeen: Bool, heardSpokenReply: Bool, hasSpokenReply: Bool) -> Bool {
        liveVoiceSeen && (heardSpokenReply || hasSpokenReply)
    }

    /// Losing the connected server while choosing an AI returns to the
    /// connection step with the reason, rather than leaving every row disabled.
    static func serverLostWhileChoosingProvider(previousServer: UUID?, currentServer: UUID?, step: String) -> Bool {
        previousServer != nil && currentServer == nil && step == "provider"
    }
}

/// The one owner of the provider list. A load only ever changes the list and
/// its loading/loaded/failed state, never the tutorial step. Cancellation and
/// failure always end in failed, never in loading or idle.
@MainActor @Observable
final class OCLearnProviderList {
    enum State: Equatable, Sendable { case idle, loading, loaded, failed }

    private(set) var providers: [OCProviderEntry] = []
    private(set) var state: State = .idle
    private(set) var failure: String?
    private var generation = 0

    func load(_ fetch: @escaping @MainActor () async throws -> [OCProviderEntry]) async {
        generation += 1
        let mine = generation
        state = .loading
        failure = nil
        do {
            let entries = try await fetch()
            guard mine == generation else { return }
            guard !Task.isCancelled else {
                providers = []
                state = .failed
                return
            }
            providers = entries
            state = .loaded
        } catch {
            guard mine == generation else { return }
            providers = []
            state = .failed
            if !Task.isCancelled, !(error is CancellationError) {
                failure = OCServerSelection.explain(error)
            }
        }
    }

    /// Ends an active load when the view goes away or a newer owner takes over.
    func cancel() {
        generation += 1
        if state == .loading {
            providers = []
            state = .failed
        }
    }

    func reset() {
        generation += 1
        providers = []
        failure = nil
        state = .idle
    }
}

/// One running async guide action, tied to the guide and step that started it.
struct OCLearnGuideActionTicket: Equatable, Sendable {
    let guide: String
    let step: Int
    let revision: Int
}

/// Owns the single async action of the guide screen. A second tap is ignored
/// while one runs, and cancelling (Skip, leaving, launching another guide)
/// makes any later result stale.
@MainActor @Observable
final class OCLearnGuideActionState {
    private(set) var busy = false
    private(set) var ticket: OCLearnGuideActionTicket?
    private var revision = 0

    func begin(guide: String, step: Int) -> OCLearnGuideActionTicket? {
        guard !busy else { return nil }
        revision &+= 1
        let ticket = OCLearnGuideActionTicket(guide: guide, step: step, revision: revision)
        self.ticket = ticket
        busy = true
        return ticket
    }

    func isCurrent(_ ticket: OCLearnGuideActionTicket) -> Bool {
        self.ticket == ticket
    }

    func finish(_ ticket: OCLearnGuideActionTicket) -> Bool {
        guard self.ticket == ticket else { return false }
        self.ticket = nil
        busy = false
        return true
    }

    func cancel() {
        revision &+= 1
        ticket = nil
        busy = false
    }
}

/// One choice on the "What do you want it to do?" screen.
struct OCLearnGoalItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String?
    let status: String?
    let selected: Bool
}

/// One step of a setup guide, ready to show.
struct OCLearnGuideContent: Equatable, Sendable {
    let id: String
    let title: String
    let stepIndex: Int
    let stepCount: Int
    let checkedNote: String?
    let copy: String
    let actionTitle: String
    let note: String?
    let footnote: String?
}

/// One row in Help. Status comes from the app's real state where it is known,
/// and says "Check in Settings" where it isn't.
struct OCLearnHelpFeature: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let summary: String
    let status: String
    let ready: Bool
    let actionLabel: String
    let steps: [String]
    let ask: [String]
    let devices: String?
    /// The shared feature's long title, kept for search and accessibility.
    var fullTitle: String = ""
}

/// One frequently asked question. The answer is built from the shared help record.
struct OCLearnHelpFAQ: Identifiable, Equatable, Sendable {
    let id: String
    let question: String
    let answer: String
    let featureID: String
}

/// Where the tutorial is. Setup runs in its own screens; after the first
/// message is sent the app's normal chat takes over and the tutorial adds
/// only a small coach banner until the person finishes or leaves it.
enum OCLearnPhase: String, Codable, Sendable {
    case setup, firstReply, goals, guide, done
}

struct OCLearnWorkerAttempt: Codable, Equatable {
    /// The selected computer, not the temporary URL of a Mac's local engine.
    let server: String
    let directory: String
    let output: String
    let launch: OCTaskLaunch
}

/// What the first-open tutorial remembers on this device. The absent key means
/// a fresh install; anyone with a saved server is marked finished when the
/// selection is created, so an update never brings the tutorial back.
struct OCLearnProgress: Codable, Equatable {
    var finished = false
    var replaying = false
    var phase: OCLearnPhase = .setup
    var draft: String = ""
    var draftEdited = false
    var paused = false
    var pausedPage: String?
    var pausedLabel: String?
    /// The last setup screen, never a pairing link or an invitation code.
    var setupPage: String?
    var made = false
    var sent: String?
    var firstMessageID: String?
    var history: [String] = []
    var picks: [String] = []
    var picksTouched = false
    /// Goals the app has just checked this person can finish now.
    var available: [String] = []
    var queue: [String] = []
    var guideStep = 0
    var done: [String] = []
    var steps: [String: Int] = [:]
    var provider: String?
    var proof: String?
    var artifact: String?
    var workerAttempt: OCLearnWorkerAttempt?

    func workerAttempt(on server: String?) -> OCLearnWorkerAttempt? {
        guard let workerAttempt, workerAttempt.server == server else { return nil }
        return workerAttempt
    }

    private enum CodingKeys: String, CodingKey {
        case finished, replaying, phase, draft, draftEdited, paused, pausedPage, pausedLabel, setupPage
        case made, sent, firstMessageID, history, picks, picksTouched, available, queue, guideStep, done, steps, provider, proof, artifact, workerAttempt
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        finished = try c.decodeIfPresent(Bool.self, forKey: .finished) ?? false
        replaying = try c.decodeIfPresent(Bool.self, forKey: .replaying) ?? false
        phase = try c.decodeIfPresent(OCLearnPhase.self, forKey: .phase) ?? .setup
        draft = try c.decodeIfPresent(String.self, forKey: .draft) ?? ""
        draftEdited = try c.decodeIfPresent(Bool.self, forKey: .draftEdited) ?? false
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        pausedPage = try c.decodeIfPresent(String.self, forKey: .pausedPage)
        pausedLabel = try c.decodeIfPresent(String.self, forKey: .pausedLabel)
        setupPage = try c.decodeIfPresent(String.self, forKey: .setupPage)
        made = try c.decodeIfPresent(Bool.self, forKey: .made) ?? false
        sent = try c.decodeIfPresent(String.self, forKey: .sent)
        firstMessageID = try c.decodeIfPresent(String.self, forKey: .firstMessageID)
        history = try c.decodeIfPresent([String].self, forKey: .history) ?? []
        picks = try c.decodeIfPresent([String].self, forKey: .picks) ?? []
        picksTouched = try c.decodeIfPresent(Bool.self, forKey: .picksTouched) ?? false
        available = try c.decodeIfPresent([String].self, forKey: .available) ?? []
        queue = try c.decodeIfPresent([String].self, forKey: .queue) ?? []
        guideStep = try c.decodeIfPresent(Int.self, forKey: .guideStep) ?? 0
        done = try c.decodeIfPresent([String].self, forKey: .done) ?? []
        steps = try c.decodeIfPresent([String: Int].self, forKey: .steps) ?? [:]
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        proof = try c.decodeIfPresent(String.self, forKey: .proof)
        artifact = try c.decodeIfPresent(String.self, forKey: .artifact)
        workerAttempt = try c.decodeIfPresent(OCLearnWorkerAttempt.self, forKey: .workerAttempt)
    }
}

@MainActor @Observable
final class OCLearnVisit {
    static let key = "unbound.learnByDoing.v1"
    private let defaults: UserDefaults?
    private(set) var progress: OCLearnProgress
    private(set) var revision = 0
    private(set) var guideLaunchRevision = 0
    private(set) var replayID = UUID()

    var currentDraft: String {
        if progress.draftEdited || !progress.draft.isEmpty { return progress.draft }
        return OCLearnShop.draft
    }

    init(defaults: UserDefaults? = .standard, alreadyPaired: Bool) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(OCLearnProgress.self, from: data) {
            progress = saved
        } else {
            var fresh = OCLearnProgress()
            fresh.draft = OCLearnShop.draft
            fresh.finished = alreadyPaired
            if alreadyPaired { fresh.phase = .done }
            progress = fresh
            save()
        }
    }

    func save() {
        guard let data = try? JSONEncoder().encode(progress) else { return }
        defaults?.set(data, forKey: Self.key)
    }

    func update(_ change: (inout OCLearnProgress) -> Void) {
        change(&progress)
        revision &+= 1
        save()
    }

    /// A guide launched again from Help must clear any earlier "step aside"
    /// state even when the same guide and phase are already showing.
    func noteGuideLaunch() {
        guideLaunchRevision &+= 1
    }

    /// Only someone on a fresh install who has not finished, skipped or paused
    /// the tutorial gets it opened for them.
    var showsOnLaunch: Bool { !progress.finished && !progress.paused && progress.phase == .setup }

    /// Whether the setup screens (opening message, connecting, choosing AI)
    /// should replace the app right now.
    var showsSetup: Bool { !progress.finished && !progress.paused && progress.phase == .setup }

    /// First-run setup that has not moved past its opening screen, been paused
    /// or been replayed. A live workspace with chats means the person is
    /// already using the app and must not be covered by this untouched setup.
    var isUntouchedSetup: Bool {
        showsSetup && !progress.replaying && progress.setupPage == nil
            && progress.pausedPage == nil && progress.pausedLabel == nil
    }

    /// The tutorial in progress after setup, shown over the normal app.
    var active: Bool { !progress.finished && !progress.paused && progress.phase != .setup }

    /// Whether Help should offer Resume tutorial.
    var canResume: Bool { !progress.finished && progress.paused }

    var resumeLabel: String { progress.pausedLabel ?? String(localized: "Tutorial") }

    /// Keeps the tutorial available under Help -> Replay tutorial without
    /// touching connections or pages that already exist.
    func replay() {
        progress = OCLearnProgress()
        progress.draft = OCLearnShop.draft
        progress.replaying = true
        replayID = UUID()
        revision &+= 1
        save()
    }

    func pause(label: String) {
        update {
            $0.paused = true
            $0.pausedPage = $0.phase.rawValue
            $0.pausedLabel = label
        }
    }

    func resume() {
        update { $0.paused = false }
    }

    func finish() {
        progress.finished = true
        progress.paused = false
        progress.phase = .done
        revision &+= 1
        save()
    }

    /// Pairing or finishing setup through the normal app ends a tutorial the
    /// person skipped or paused during setup, so Help isn't left locked.
    /// An active tutorial keeps going; its own send finishes setup separately.
    func setupCompletedOutsideTutorial() {
        guard !progress.finished, progress.phase == .setup, progress.paused else { return }
        finish()
    }
}

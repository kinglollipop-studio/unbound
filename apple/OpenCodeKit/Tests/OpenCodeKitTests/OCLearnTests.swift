import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
private final class OCLearnTestGate {
    private var started = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        started = true
        continuation?.resume()
        continuation = nil
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { continuation = $0 }
    }
}

@Suite(.serialized) @MainActor
struct OCLearnTests {
    private func defaults() -> UserDefaults {
        let name = "org.unbound.learn-tests." + UUID().uuidString
        let store = UserDefaults(suiteName: name)!
        store.removePersistentDomain(forName: name)
        return store
    }

    @Test func freshInstallOpensWithTheSampleDraft() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: false)
        #expect(visit.showsOnLaunch)
        #expect(visit.progress.place == .lake)
        #expect(visit.currentDraft == OCLearnPlace.lake.draft)
    }

    @Test func setupPageSurvivesRelaunchButOrdinaryEditsDoNotRestartIt() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: false)
        let replayID = visit.replayID
        visit.update {
            $0.setupPage = "pair"
            $0.draft = "A map for a day out"
        }
        #expect(visit.replayID == replayID)
        let reopened = OCLearnVisit(defaults: store, alreadyPaired: false)
        #expect(reopened.progress.setupPage == "pair")
        #expect(reopened.currentDraft == "A map for a day out")
        reopened.replay()
        #expect(reopened.progress.setupPage == nil)
    }

    @Test func workerRetryRetainsTheNativeTaskAndItsOutputPath() throws {
        let attempt = OCLearnWorkerAttempt(server: "https://example.test", directory: "/test-home", output: "Artifacts/Day plan - example.html",
                                           launch: .init(parentID: "general", text: "Pack a map"))
        var progress = OCLearnProgress()
        progress.workerAttempt = attempt
        let restored = try JSONDecoder().decode(OCLearnProgress.self, from: JSONEncoder().encode(progress))
        #expect(restored.workerAttempt?.launch.sessionID == attempt.launch.sessionID)
        #expect(restored.workerAttempt?.launch.messageID == attempt.launch.messageID)
        #expect(restored.workerAttempt?.output == attempt.output)
        #expect(restored.artifact == nil)
    }

    @Test func aLocalWorkerSurvivesAnEngineRestartButNotAServerSwitch() throws {
        var progress = OCLearnProgress()
        let key = OCServerSelection.localID
        let attempt = OCLearnWorkerAttempt(server: key, directory: "/test-home", output: "Artifacts/.day-plan-test.html",
                                           launch: .init(parentID: "general", text: "Pack a map"))
        progress.workerAttempt = attempt
        let restored = try JSONDecoder().decode(OCLearnProgress.self, from: JSONEncoder().encode(progress))
        #expect(restored.workerAttempt(on: key) == attempt)
        #expect(restored.workerAttempt(on: "http://127.0.0.1:27022") == nil)
        #expect(restored.workerAttempt(on: nil) == nil)
    }

    @Test func tutorialDoesNotQueueBehindAnUnconfirmedMessageOrReplaceTheDraft() throws {
        let url = try #require(URL(string: "http://127.0.0.1:1"))
        let api = try OCAPI(baseURL: url, token: "isolated-fixture")
        let session = try OCSession(raw: ["id": "ses_tutorial_fixture", "title": "General"])
        let profile = "tutorial-fixture-" + UUID().uuidString
        let thread = OCThread(client: OCSessionClient(api: api), session: session, profile: profile)
        let draftPath = OCDraftFile.path(profile: profile, id: session.id)
        defer {
            thread.deactivate()
            OCDraftWriter.scoped(to: draftPath).drain()
            try? FileManager.default.removeItem(at: draftPath)
        }
        thread.composer.text = "Keep my note"
        thread.composer.pending = .init(id: "msg_earlier", text: "An earlier message", files: [])
        #expect(thread.submitTutorialMessage("Plan a picnic") == nil)
        #expect(thread.composer.text == "Keep my note")
        #expect(thread.composer.pending?.id == "msg_earlier")
        #expect(thread.composer.queued?.isEmpty != false)
    }

    @Test func someoneWithASavedServerNeverGetsTheTutorialPushed() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: true)
        #expect(!visit.showsOnLaunch)
        #expect(visit.progress.finished)
        #expect(visit.progress.phase == .done)
        // A later update reads the same finished state.
        let again = OCLearnVisit(defaults: store, alreadyPaired: true)
        #expect(!again.showsOnLaunch)
    }

    @Test func skippedTutorialDoesNotLockHelpAfterSetupCompletesOutsideIt() {
        // A paused setup with a live connection is no longer "setting up".
        #expect(!OCLearnHelpRouter.isSettingUp(
            finished: false, phase: .setup, serverSettingUp: false, paused: true, connected: true))
        #expect(OCLearnHelpRouter.isSettingUp(
            finished: false, phase: .setup, serverSettingUp: false, paused: false, connected: true))
        #expect(OCLearnHelpRouter.isSettingUp(
            finished: false, phase: .setup, serverSettingUp: false, paused: true, connected: false))
        let skipped = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        skipped.pause(label: "Your first message")
        #expect(OCLearnChat.canAsk(hasWorkspace: true, visit: skipped))
        #expect(!OCLearnChat.canAsk(hasWorkspace: false, visit: skipped))
        // Finishing setup outside the tutorial ends the skipped tutorial.
        skipped.setupCompletedOutsideTutorial()
        #expect(skipped.progress.finished)
        #expect(!skipped.canResume)
        // An active tutorial stays active when its own first message saves setup.
        let active = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        active.setupCompletedOutsideTutorial()
        #expect(!active.progress.finished)
        #expect(active.showsSetup)
    }

    @Test func existingPairedUsersKeepHelpAndAskEvenWithLegacySetupPhase() {
        let legacy = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        legacy.update { $0.finished = true }
        #expect(legacy.progress.phase == .setup)
        #expect(!OCLearnHelpRouter.isSettingUp(finished: legacy.progress.finished,
                                                phase: legacy.progress.phase, serverSettingUp: false))
        #expect(OCLearnChat.canAsk(hasWorkspace: true, visit: legacy))
        #expect(!OCLearnChat.canAsk(hasWorkspace: false, visit: legacy))
        let paired = OCLearnVisit(defaults: defaults(), alreadyPaired: true)
        #expect(paired.progress.finished && paired.progress.phase == .done)
        #expect(OCLearnChat.canAsk(hasWorkspace: true, visit: paired))
    }

    @Test func relaunchingTheSameGuideNotesANewLaunch() {
        let visit = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        visit.update {
            $0.phase = .guide
            $0.queue = ["mic"]
            $0.guideStep = 0
        }
        let before = visit.guideLaunchRevision
        OCLearnHelpRouter.launchGuide("mic", visit: visit)
        #expect(visit.guideLaunchRevision == before + 1)
        OCLearnHelpRouter.launchGuide("mic", visit: visit)
        #expect(visit.guideLaunchRevision == before + 2)
        #expect(visit.progress.phase == .guide && visit.progress.queue == ["mic"])
    }

    @Test func pausingKeepsTheDraftAndResumesLater() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: false)
        visit.update {
            $0.draft = "Plan a trail for four."
            $0.draftEdited = true
            $0.paused = true
            $0.pausedLabel = "Your first message"
        }
        let again = OCLearnVisit(defaults: store, alreadyPaired: false)
        #expect(!again.showsOnLaunch)
        #expect(again.currentDraft == "Plan a trail for four.")
        #expect(again.progress.pausedLabel == "Your first message")
    }

    @Test func replayKeepsThePlaceAndClearsTheRun() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: true)
        visit.update {
            $0.place = .trail
            $0.draft = "My own message"
            $0.draftEdited = true
            $0.sent = "My own message"
            $0.history = ["My own message"]
            $0.made = true
            $0.paused = true
        }
        visit.replay()
        #expect(visit.progress.place == .trail)
        #expect(visit.progress.draft == OCLearnPlace.trail.draft)
        #expect(visit.progress.sent == nil && visit.progress.history.isEmpty && !visit.progress.made)
        #expect(visit.showsOnLaunch)
    }

    @Test func checklistAmountsFollowTheNumberOfPeople() {
        #expect(OCLearnPlace.lake.checklist(people: 1) == ["1 tomato sandwich", "1 peach", "Picnic blanket", "Walk the shoreline"])
        #expect(OCLearnPlace.lake.checklist(people: 4) == ["4 tomato sandwiches", "4 peaches", "Picnic blanket", "Walk the shoreline"])
        #expect(OCLearnPlace.trail.checklist(people: 2) == ["2 water bottles", "2 trail mix portions", "Trail map", "Check the weather"])
        #expect(OCLearnPlace.city.checklist(people: 1) == ["1 pastry", "1 coffee cup", "Market tote", "Find a sunny bench"])
        #expect(OCLearnPlace.city.checklist(people: 99).first == "12 pastries")
        #expect(OCLearnPlace.city.checklist(people: 0).first == "1 pastry")
    }

    @Test func sendingHandsOverToTheRealChat() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: false)
        visit.update {
            $0.sent = "Plan a lakeside picnic for two."
            $0.phase = .firstReply
            $0.provider = "ChatGPT"
        }
        #expect(!visit.showsSetup)
        #expect(!visit.showsOnLaunch)
        #expect(visit.active)
        let again = OCLearnVisit(defaults: store, alreadyPaired: false)
        #expect(again.progress.phase == .firstReply)
        #expect(again.progress.sent == "Plan a lakeside picnic for two.")
    }

    @Test func pauseAndResumeKeepThePhase() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: false)
        visit.update { $0.phase = .goals }
        visit.pause(label: "Choose features")
        #expect(visit.canResume)
        #expect(!visit.active)
        let again = OCLearnVisit(defaults: store, alreadyPaired: false)
        #expect(again.canResume)
        #expect(again.resumeLabel == "Choose features")
        #expect(again.progress.phase == .goals)
        again.resume()
        #expect(again.active)
    }

    @Test func replaySetsUpTheTutorialAgainButKeepsThePlace() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: true)
        visit.replay()
        #expect(visit.showsSetup)
        #expect(visit.progress.replaying)
        #expect(!visit.progress.finished)
    }

    @Test func finishLeavesTheTutorial() {
        let store = defaults()
        let visit = OCLearnVisit(defaults: store, alreadyPaired: false)
        visit.update { $0.phase = .done }
        visit.finish()
        #expect(visit.progress.finished)
        #expect(visit.progress.phase == .done)
        #expect(!visit.active && !visit.showsSetup && !visit.canResume)
    }

    @Test func workerRequestNamesTheStarterPageAndThePlan() {
        let request = OCLearnCatalog.workerRequest(place: .lake, people: 4, custom: nil)
        #expect(request.contains("Artifacts/.day-plan-starter.html"))
        #expect(request.contains("Artifacts/Day plan.html"))
        #expect(request.contains("people: 4"))
        #expect(request.contains("one: \"tomato sandwich\""))
        #expect(request.contains("many: \"tomato sandwiches\""))
        #expect(request.contains("title: \"By the lake\""))
        #expect(request.contains("All packed."))
        let custom = OCLearnCatalog.workerRequest(place: .trail, people: 2, custom: "a beach day")
        #expect(custom.contains("My plan: a beach day"))
        #expect(custom.contains("scene: \"trail\""))
    }

    @Test func packingListUsesThePrivateArtifactStateBridge() throws {
        let page = try #require(OCLearnCatalog.packingListStarterURL)
        let html = try String(contentsOf: page, encoding: .utf8)
        #expect(html.contains("messageHandlers?.unboundAnswers"))
        #expect(html.contains("stateAction: \"load\""))
        #expect(html.contains("stateAction: \"save\""))
        #expect(html.contains("version: 1"))
        let files = try OCLearnCatalog.packingListFiles(html)
        let entry = try #require(files["index.html"])
        #expect(entry.utf8.count < 64 * 1_024)
        #expect(entry.contains("<script src=\"scenes.js\">"))
        #expect(entry.contains("messageHandlers?.unboundAnswers"))
        #expect(files["scenes.js"]?.hasPrefix("const SCENES = ") == true)
        let windows = html.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(try OCLearnCatalog.packingListFiles(windows) == files)
    }

    @Test func theCoachWaitsForAReplyToTheTutorialMessage() throws {
        let previous = try OCMessage(raw: ["id": "old", "type": "assistant",
                                            "content": [["type": "text", "text": "An earlier reply"]]])
        let sent = try OCMessage(raw: ["id": "sent", "type": "user", "text": "Plan a picnic"])
        let answer = try OCMessage(raw: ["id": "reply", "type": "assistant",
                                         "content": [["type": "text", "text": "Pack a blanket."]]])
        #expect(!OCLearnCatalog.hasReply(in: [previous, sent], after: "sent"))
        #expect(!OCLearnCatalog.hasReply(in: [previous, answer], after: "sent"))
        #expect(OCLearnCatalog.hasReply(in: [previous, sent, answer], after: "sent"))
    }

    @Test func helpGuidesAreTheSevenPlainRowsFromSharedFeatures() {
        let shared = OCLearnHelpData.load()
        #expect(shared.count >= 48)
        let rows = OCLearnHelpBuilder.guides(from: shared) { _, _ in
            OCLearnHelpStatus(status: "Not set up", ready: false, action: "Start")
        }
        #expect(rows.map(\.title) == [
            "Connect a computer", "Connect an AI provider", "Make a page", "Talk live",
            "Get an alert", "Work from my phone", "Control my Mac",
        ])
        #expect(rows.map(\.id) == ["server", "ai", "worker", "voice", "alerts", "phone", "mac"])
        #expect(OCLearnHelpBuilder.guideRows.map(\.featureID) == [
            "pair-device", "provider-chatgpt", "models-workers", "live-voice",
            "notifications", "pair-device", "mac-access",
        ])
        let byID = Dictionary(uniqueKeysWithValues: shared.map { ($0.id, $0) })
        for row in rows {
            #expect(!row.summary.isEmpty || !row.fullTitle.isEmpty)
            #expect(row.summary == byID[OCLearnHelpBuilder.guideRows.first { $0.id == row.id }!.featureID]!.summary)
        }
    }

    @Test func fullFeatureSetHasAllSharedFeaturesWithShortPlainTitles() {
        let shared = OCLearnHelpData.load()
        let all = OCLearnHelpBuilder.all(from: shared) { _, _ in
            OCLearnHelpStatus(status: "Check in Settings", ready: false, action: "Start")
        }
        #expect(all.count == shared.count)
        #expect(Set(all.map(\.id)) == Set(shared.map(\.id)))
        for feature in all {
            #expect(!feature.title.isEmpty)
            #expect(feature.title.count <= 42)
            let source = shared.first { $0.id == feature.id }
            // The shared help data now carries shortTitle on all 48 features.
            #expect(source?.shortTitle?.isEmpty == false)
            #expect(feature.title == source?.shortTitle)
            #expect(feature.fullTitle == source?.title)
            #expect(!OCLearnHelpBuilder.fallbackShortTitles.isEmpty)
        }
        // The shared shortTitle wins when the help package adds it.
        let sample = OCLearnHelpData.Feature(id: "pair-device", title: "Pair an iPhone, iPad, or Mac with a server",
                                             shortTitle: "Use your iPhone", ask: ["pair"], summary: "s", devices: nil,
                                             status: nil, statusDetail: nil, success: nil, steps: nil)
        #expect(OCLearnHelpBuilder.displayTitle(sample) == "Use your iPhone")
        let plain = OCLearnHelpData.Feature(id: "pair-device", title: "Pair an iPhone, iPad, or Mac with a server",
                                            shortTitle: nil, ask: ["pair"], summary: "s", devices: nil,
                                            status: nil, statusDetail: nil, success: nil, steps: nil)
        #expect(OCLearnHelpBuilder.displayTitle(plain) == "Use it on your iPhone")
    }

    @Test func pairingQuestionsHaveSeparateAnswers() {
        let topics = OCLearnHelpBuilder.faq(from: OCLearnHelpData.load())
        #expect(Set(topics.map(\.id)).count == topics.count)
        let sample = topics.first { $0.id == "sample" }
        let phone = topics.first { $0.id == "mac-only" }
        #expect(sample?.answer.contains("without signing in") == true)
        #expect(phone?.answer.contains("can’t connect") == true)
    }

    @Test func guideRowsUseRealStatusAndOpenTheRightGuide() {
        let shared = OCLearnHelpData.load()
        let connected = OCLearnHelpBuilder.guides(from: shared) { id, _ in
            id == "server"
                ? OCLearnHelpStatus(status: "Connected", ready: true, action: "Review")
                : OCLearnHelpStatus(status: "Check in Settings", ready: false, action: "Start")
        }
        let server = connected.first { $0.id == "server" }
        #expect(server?.status == "Connected" && server?.ready == true)
        let ai = connected.first { $0.id == "ai" }
        #expect(ai?.status == "Check in Settings" && ai?.ready == false)
        #expect(connected.first { $0.id == "worker" }?.status.isEmpty == true)
        #expect(OCLearnHelpBuilder.guideID(for: "worker") == "worker")
        #expect(OCLearnHelpBuilder.guideID(for: "voice") == "voice")
        #expect(OCLearnHelpBuilder.guideID(for: "alerts") == "alerts")
        #expect(OCLearnHelpBuilder.guideID(for: "phone") == "phone")
        #expect(OCLearnHelpBuilder.guideID(for: "mac") == "mac")
        #expect(OCLearnHelpBuilder.guideID(for: "server") == nil)
        #expect(OCLearnHelpBuilder.guideID(for: "ai") == nil)
        #expect(OCLearnHelpBuilder.guideID(for: "models-workers") == "worker")
    }

    @Test func onlyMakingAPageDefaultsOnAndOnlyWhenReady() {
        // Older releases automatically persisted these choices without asking.
        var progress = OCLearnProgress()
        progress.picks = ["worker", "voice", "alerts"]
        #expect(OCLearnCatalog.selectedGoals(progress, canMakePage: false).isEmpty)
        #expect(OCLearnCatalog.selectedGoals(progress, canMakePage: true) == ["worker"])

        progress.picksTouched = true
        #expect(OCLearnCatalog.selectedGoals(progress, canMakePage: false) == ["worker", "voice", "alerts"])
        progress.picks = []
        #expect(OCLearnCatalog.selectedGoals(progress, canMakePage: true).isEmpty)
    }

    @Test func changingOneCheckboxKeepsOtherChoices() {
        var progress = OCLearnProgress()
        OCLearnCatalog.toggleGoal("alerts", in: &progress, canMakePage: true)
        #expect(OCLearnCatalog.selectedGoals(progress, canMakePage: true) == ["worker", "alerts"])
        OCLearnCatalog.toggleGoal("worker", in: &progress, canMakePage: true)
        #expect(OCLearnCatalog.selectedGoals(progress, canMakePage: true) == ["alerts"])
    }

    @Test func guideWordsArePlainAndEachHasAResultButton() {
        for id in OCLearnCatalog.goalOrder {
            let meta = OCLearnCatalog.guide(id)
            #expect(!meta.doneTitle.isEmpty)
            #expect(!meta.proof.isEmpty)
            #expect(!meta.missing.isEmpty)
            #expect(meta.proof != meta.missing)
        }
        let worker = OCLearnCatalog.guide("worker")
        #expect(worker.steps[0].copy.contains("Unbound can hand a job to a helper and keep chatting with you. Both use your AI plan."))
        #expect(!worker.steps[0].copy.lowercased().contains("coordinator"))
        #expect(worker.proof == "Your packing list is ready.")
        #expect(worker.doneTitle == "Open your packing list")
        #expect(worker.goalDetail == "Uses the AI you connected.")
        #expect(OCLearnCatalog.guide("voice").goalDetail == "Costs extra: needs an OpenAI account with pay-as-you-go.")
        #expect(OCLearnCatalog.guide("call").goalDetail == "Costs extra: needs paid Twilio and OpenAI accounts.")
        for id in OCLearnCatalog.goalOrder {
            let meta = OCLearnCatalog.guide(id)
            let detail = meta.goalDetail ?? ""
            #expect(!detail.contains("Workers & Make"))
            #expect(!detail.contains("Separate API charges"))
            #expect(!detail.contains("Pilot"))
            // What to do next, never "Not finished yet" or blame.
            #expect(!meta.missing.contains("Not finished yet"))
            #expect(!meta.missing.contains("can’t check it from here"))
            #expect(meta.missing.contains("."))
        }
        #expect(OCLearnCatalog.guide("worker").missing.contains("Wait a moment"))
    }

    // MARK: - Review fixes

    @Test func guideStepsAsideForRealAppSurfacesAndOnlyCoversChatWhenOpaque() {
        let clear = (false, false, false, false)
        #expect(!OCLearnGuideSurface.yields(sheet: clear.0, pane: clear.1, artifact: clear.2,
                                            hasVoice: clear.3, waitingForUser: false))
        #expect(OCLearnGuideSurface.yields(sheet: true, pane: false, artifact: false, hasVoice: false, waitingForUser: false))
        #expect(OCLearnGuideSurface.yields(sheet: false, pane: true, artifact: false, hasVoice: false, waitingForUser: false))
        #expect(OCLearnGuideSurface.yields(sheet: false, pane: false, artifact: true, hasVoice: false, waitingForUser: false))
        #expect(OCLearnGuideSurface.yields(sheet: false, pane: false, artifact: false, hasVoice: true, waitingForUser: false))
        #expect(OCLearnGuideSurface.yields(sheet: false, pane: false, artifact: false, hasVoice: false, waitingForUser: true))
        #expect(OCLearnGuideSurface.yields(sheet: false, pane: false, artifact: false, hasVoice: false,
                                           waitingForUser: false, pendingDecision: true))
        #expect(OCLearnGuideSurface.yields(sheet: false, pane: false, artifact: false, hasVoice: false,
                                           waitingForUser: false, chat: true))
        #expect(OCLearnGuideSurface.coversChat(
            learnActive: true, phase: .guide, yielding: false,
            sheet: false, paneExpanded: false, artifact: false, artifactExpanded: false, hasSideRoom: true))
        #expect(OCLearnGuideSurface.coversChat(
            learnActive: true, phase: .setup, yielding: false,
            sheet: false, paneExpanded: false, artifact: false, artifactExpanded: false, hasSideRoom: true))
        #expect(OCLearnGuideSurface.coversChat(
            learnActive: true, phase: .goals, yielding: false,
            sheet: false, paneExpanded: false, artifact: false, artifactExpanded: false, hasSideRoom: true))
        #expect(!OCLearnGuideSurface.coversChat(
            learnActive: true, phase: .guide, yielding: true,
            sheet: false, paneExpanded: false, artifact: false, artifactExpanded: false, hasSideRoom: true))
        #expect(!OCLearnGuideSurface.coversChat(
            learnActive: true, phase: .firstReply, yielding: false,
            sheet: false, paneExpanded: false, artifact: false, artifactExpanded: false, hasSideRoom: true))
        #expect(!OCLearnGuideSurface.coversChat(
            learnActive: false, phase: .guide, yielding: false,
            sheet: false, paneExpanded: false, artifact: false, artifactExpanded: false, hasSideRoom: true))
        #expect(OCLearnGuideSurface.coversChat(
            learnActive: false, phase: .done, yielding: false,
            sheet: false, paneExpanded: false, artifact: false, artifactExpanded: false, hasSideRoom: true,
            learnSheet: true))
    }

    @Test func askingInChatNeverTouchesTheUnsentDraftAndWaitsForSetup() throws {
        let url = try #require(URL(string: "http://127.0.0.1:1"))
        let api = try OCAPI(baseURL: url, token: "isolated-fixture")
        let session = try OCSession(raw: ["id": "ses_tutorial_fixture", "title": "General"])
        let profile = "tutorial-fixture-" + UUID().uuidString
        let thread = OCThread(client: OCSessionClient(api: api), session: session, profile: profile)
        let draftPath = OCDraftFile.path(profile: profile, id: session.id)
        defer {
            thread.deactivate()
            OCDraftWriter.scoped(to: draftPath).drain()
            try? FileManager.default.removeItem(at: draftPath)
        }
        thread.composer.text = "Keep my note"
        thread.composer.pending = .init(id: "msg_earlier", text: "An earlier message", files: [])
        #expect(!OCLearnChat.submit("Where are my pages?", to: thread))
        #expect(thread.composer.text == "Keep my note")

        let visit = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        #expect(visit.showsSetup)
        #expect(!OCLearnChat.canAsk(hasWorkspace: true, visit: visit))
        #expect(!OCLearnChat.canAsk(hasWorkspace: false, visit: visit))
        visit.update { $0.phase = .goals }
        #expect(OCLearnChat.canAsk(hasWorkspace: true, visit: visit))
        #expect(!OCLearnChat.canAsk(hasWorkspace: false, visit: visit))
    }

    @Test func alertProofOnlyCountsADeliveredPushAlert() {
        #expect(OCLearnAlertEvidence.countsAsAlertProof(identifier: "push-1", pushTrigger: true))
        #expect(!OCLearnAlertEvidence.countsAsAlertProof(identifier: "local-1", pushTrigger: false))
        #expect(!OCLearnAlertEvidence.countsAsAlertProof(
            identifier: OCApprovalNotifications.outcomeIdentifierPrefix + "1", pushTrigger: true))
        #expect(!OCLearnAlertEvidence.countsAsAlertProof(
            identifier: OCApprovalNotifications.outcomeIdentifierPrefix + "1", pushTrigger: false))
        #expect(OCLearnAlerts.isReady(.ready))
        for status in [OCSetupChecklistStatus.Notifications.checking, .notEnabled, .notOnMac,
                       .needsSecureConnection, .denied, .paused, .unavailable, .notAvailable(.server)] {
            #expect(!OCLearnAlerts.isReady(status))
        }
    }

    @Test func everyHelpRowOpensWhatItNamesAndNeverFallsBackToConnections() {
        let shared = OCLearnHelpData.load()
        for feature in shared {
            #expect(OCLearnHelpRouter.destinations[feature.id] != nil)
        }
        for row in OCLearnHelpBuilder.guideRows {
            #expect(OCLearnHelpRouter.destinations[row.id] != nil)
        }
        for item in OCLearnHelpRouter.destinations.keys {
            if OCLearnHelpRouter.showsConnections(OCLearnHelpRouter.destination(for: item)) {
                #expect(OCLearnHelpRouter.connectionFeatureIDs.contains(item))
            }
        }
        let faq = OCLearnHelpBuilder.faq(from: shared)
        for topic in faq where !topic.featureID.isEmpty {
            #expect(OCLearnHelpRouter.destinations[topic.featureID] != nil)
        }
        #expect(faq.first { $0.id == "sample" }?.featureID == "sample")
        #expect(OCLearnHelpRouter.destination(for: "sample") == .sample)
        #expect(OCLearnHelpRouter.destination(for: "server") == .settings(.server))
        #expect(OCLearnHelpRouter.destination(for: "worker") == .guide("worker"))
        #expect(OCLearnHelpRouter.destination(for: "models-workers") == .guide("worker"))
        #expect(OCLearnHelpRouter.destination(for: "usage-limits") == .settings(.usage))
        #expect(OCLearnHelpRouter.destination(for: "memory") == .settings(.advanced))
        #expect(OCLearnHelpRouter.destination(for: "public-links") == .guide("share"))
        #expect(OCLearnHelpRouter.destination(for: "lost-device") == .settings(.lostDevice))
        #expect(OCLearnHelpRouter.destination(for: "app-updates") == .settings(.server))
        // Paused setup still counts as setting up, so guides cannot open behind the welcome screen.
        #expect(OCLearnHelpRouter.isSettingUp(finished: false, phase: .setup, serverSettingUp: false))
        #expect(OCLearnHelpRouter.isSettingUp(finished: false, phase: .goals, serverSettingUp: true))
        #expect(!OCLearnHelpRouter.isSettingUp(finished: false, phase: .guide, serverSettingUp: false))
        #expect(!OCLearnHelpRouter.isSettingUp(finished: true, phase: .setup, serverSettingUp: false))
    }

    @Test func replayingOnAReadyMacContinuesAfterSending() {
        #expect(OCLearnFlowDecision.sendAction(hasWorkspace: true) == .continueWithServer)
        #expect(OCLearnFlowDecision.sendAction(hasWorkspace: false) == .askForServer)
    }

    @Test func helpFileIsDecodedOnce() {
        #expect(OCLearnHelpData.load() == OCLearnHelpData.cached)
        #expect(OCLearnHelpData.load().count == 48)
    }

    @Test func settingsHelpBackToConnectingOpensServerInEveryLayout() {
        // Fails if the stacked Settings layout only changes selection and stays on Help.
        #expect(OCSettingsHome.usesStackedLayout(iPad: false, showsSplit: nil))
        #expect(OCSettingsHome.usesStackedLayout(iPad: true, showsSplit: false))
        #expect(!OCSettingsHome.usesStackedLayout(iPad: true, showsSplit: true))
        #expect(OCSettingsHome.routedCompactPath([.help], to: .server, stacked: true) == [.server])
        #expect(OCSettingsHome.routedCompactPath([.help], to: .server, stacked: false) == [.help])
        // Help was opened from Settings already on Server, so selection already equals .server.
        let sameSelection = OCSettingsHome.helpServerFromSample(selection: .server, compactPath: [.help], stacked: true)
        #expect(sameSelection.selection == .server)
        #expect(sameSelection.compactPath == [.server])
        let split = OCSettingsHome.helpServerFromSample(selection: .server, compactPath: [.help], stacked: false)
        #expect(split.selection == .server)
        #expect(split.compactPath == [.help])
    }

    @Test func sampleBackToConnectingOnlyResumesSetupNotAnActiveGuide() {
        let fresh = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        #expect(OCLearnHelpRouter.sampleConnectResumesSetup(fresh))
        fresh.update { $0.paused = true }
        #expect(OCLearnHelpRouter.sampleConnectResumesSetup(fresh))
        let guide = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        guide.update { $0.phase = .guide; $0.paused = true; $0.queue = ["mic"] }
        #expect(!OCLearnHelpRouter.sampleConnectResumesSetup(guide))
        let done = OCLearnVisit(defaults: defaults(), alreadyPaired: true)
        #expect(!OCLearnHelpRouter.sampleConnectResumesSetup(done))
    }

    @Test func sampleBackToConnectingReturnsToTheStepItCameFrom() {
        // Returning to the step the person came from.
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "pair", hasConnection: false, fallback: "whereToWork") == "pair")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "whereToWork", hasConnection: false, fallback: "pair") == "whereToWork")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "newServer", hasConnection: false, fallback: "pair") == "newServer")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "start", hasConnection: true, fallback: "pair") == "start")
        // Mac already connected during setup: sample was opened from Choose your AI.
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "provider", hasConnection: true, fallback: "whereToWork") == "provider")
        // Paired device: the same rule returns to Choose your AI, not pairing.
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "provider", hasConnection: true, fallback: "pair") == "provider")
        // Offline: never return to an empty Choose your AI screen.
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "provider", hasConnection: false, fallback: "whereToWork") == "whereToWork")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "provider", hasConnection: false, fallback: "pair") == "pair")
        // A connect step whose connection became ready continues to Choose your AI.
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "pair", hasConnection: true, fallback: "pair") == "provider")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "newServer", hasConnection: true, fallback: "pair") == "provider")
        // No remembered step (relaunch on sample or root Help sample): use the connection
        // or the platform's connecting step; never reopen an unknown saved page.
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: nil, hasConnection: false, fallback: "pair") == "pair")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: nil, hasConnection: true, fallback: "whereToWork") == "provider")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "sample", hasConnection: true, fallback: "whereToWork") == "provider")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "goals", hasConnection: true, fallback: "pair") == "provider")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "goals", hasConnection: false, fallback: "whereToWork") == "whereToWork")
    }

    @Test func useThisMacConnectedGoesStraightToChooseYourAI() {
        #expect(OCLearnFlowDecision.localChoice(alreadyConnected: true) == .goToProvider)
        #expect(OCLearnFlowDecision.localChoice(alreadyConnected: false) == .startMac)
    }

    @Test func connectionReadyMovesSetupOnceAndOnlyFromConnectingSteps() {
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "pair", handled: false, hasChats: false,
            replaying: false, isLocal: false) == .goToProvider)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "pair", handled: true, hasChats: false,
            replaying: false, isLocal: false) == .ignore)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "sample", handled: false, hasChats: false,
            replaying: false, isLocal: false) == .ignore)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "start", handled: false, hasChats: false,
            replaying: false, isLocal: false) == .ignore)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "start", handled: false, hasChats: true,
            replaying: false, isLocal: false) == .ignore)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "newServer", handled: false, hasChats: false,
            replaying: false, isLocal: false) == .goToProvider)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "newServer", handled: false, hasChats: true,
            replaying: false, isLocal: false) == .finishTutorial)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "newServer", handled: true, hasChats: false,
            replaying: false, isLocal: false) == .ignore)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "pair", handled: false, hasChats: true,
            replaying: false, isLocal: false) == .finishTutorial)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "pair", handled: false, hasChats: true,
            replaying: true, isLocal: false) == .goToProvider)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "whereToWork", handled: false, hasChats: true,
            replaying: false, isLocal: true) == .goToProvider)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "provider", handled: false, hasChats: true,
            replaying: false, isLocal: false) == .goToProvider)
    }

    @Test func firstRunSetupShowsTheNormalAppUntilTheFirstFinishedReadDecides() {
        // A truly new person with no server, link or workspace gets the tutorial.
        #expect(OCLearnFlowDecision.setupScreen(
            showsSetup: true, untouched: true, linkActive: false, serverActive: false,
            firstRead: .pending) == .tutorial)
        // A pairing link, saved server, Mac engine start or connect still
        // resolving its first directory read never brings up the tutorial.
        #expect(OCLearnFlowDecision.setupScreen(
            showsSetup: true, untouched: true, linkActive: true, serverActive: false,
            firstRead: .pending) == .app)
        #expect(OCLearnFlowDecision.setupScreen(
            showsSetup: true, untouched: true, linkActive: false, serverActive: true,
            firstRead: .pending) == .app)
        // The first finished read decides once and is held for that server:
        // chats finish setup outside the tutorial; an empty server shows the
        // tutorial, and neither decision is recomputed from transient state.
        #expect(OCLearnFlowDecision.setupScreen(
            showsSetup: true, untouched: true, linkActive: false, serverActive: true,
            firstRead: .chats) == .finishOutsideTutorial)
        #expect(OCLearnFlowDecision.setupScreen(
            showsSetup: true, untouched: true, linkActive: false, serverActive: true,
            firstRead: .empty) == .tutorial)
        // A tutorial already moved through, paused/resumed or replayed stays,
        // even on a server whose first read found chats.
        #expect(OCLearnFlowDecision.setupScreen(
            showsSetup: true, untouched: false, linkActive: false, serverActive: true,
            firstRead: .chats) == .tutorial)
        #expect(OCLearnFlowDecision.setupScreen(
            showsSetup: true, untouched: false, linkActive: false, serverActive: true,
            firstRead: .empty) == .tutorial)
        // A finished or paused tutorial never replaces the app.
        #expect(OCLearnFlowDecision.setupScreen(
            showsSetup: false, untouched: false, linkActive: false, serverActive: false,
            firstRead: .pending) == .app)
    }

    @Test func localModelFormWithTypedAddressSurvivesADisconnect() {
        let server = UUID()
        let address = OCLocalRuntime.address("http://192.0.2.20:11434/v1")
        #expect(address == "http://192.0.2.20:11434/v1")
        // The local-model sheet belongs to the connected server. A brief
        // disconnect keeps the sheet open (and the address typed into it);
        // only a different server closes it.
        #expect(!OCLearnFlowDecision.clearsOpenProviderForm(shownOnServer: server, currentServer: server))
        #expect(OCLearnFlowDecision.clearsOpenProviderForm(shownOnServer: server, currentServer: UUID()))
        #expect(OCLearnFlowDecision.clearsOpenProviderForm(shownOnServer: server, currentServer: nil))
    }

    @Test func connectionTaskAlsoRerunsWhenGoingBackToPairing() {
        let scope = UUID()
        let onPair = OCLearnFlowDecision.connectionKey(
            scope: scope, step: "pair", isOnline: true, hasDirectorySnapshot: true,
            home: "/fixture", isSettingUp: false, isLocal: false)
        let onNewServer = OCLearnFlowDecision.connectionKey(
            scope: scope, step: "newServer", isOnline: true, hasDirectorySnapshot: true,
            home: "/fixture", isSettingUp: false, isLocal: false)
        #expect(onPair != onNewServer)
        #expect(OCLearnFlowDecision.connectionKey(
            scope: nil, step: "pair", isOnline: false, hasDirectorySnapshot: false,
            home: nil, isSettingUp: false, isLocal: false) == "none")
    }

    @Test func losingTheServerWhileChoosingAAIReturnsToConnecting() {
        let server = UUID()
        #expect(OCLearnFlowDecision.serverLostWhileChoosingProvider(
            previousServer: server, currentServer: nil, step: "provider"))
        // A short disconnect keeps the same server and its sheet; it is not a loss.
        #expect(!OCLearnFlowDecision.serverLostWhileChoosingProvider(
            previousServer: server, currentServer: server, step: "provider"))
        // Switching servers or leaving the provider step isn't a lost connection.
        #expect(!OCLearnFlowDecision.serverLostWhileChoosingProvider(
            previousServer: server, currentServer: UUID(), step: "provider"))
        #expect(!OCLearnFlowDecision.serverLostWhileChoosingProvider(
            previousServer: server, currentServer: nil, step: "pair"))
    }

    @Test func liveVoiceReplyAlreadyHeardCountsEvenIfTheCallEndsWithAnIssue() {
        #expect(OCLearnFlowDecision.liveVoiceAnswered(
            liveVoiceSeen: true, heardSpokenReply: true, hasSpokenReply: false))
        #expect(OCLearnFlowDecision.liveVoiceAnswered(
            liveVoiceSeen: true, heardSpokenReply: false, hasSpokenReply: true))
        #expect(!OCLearnFlowDecision.liveVoiceAnswered(
            liveVoiceSeen: false, heardSpokenReply: true, hasSpokenReply: true))
        #expect(!OCLearnFlowDecision.liveVoiceAnswered(
            liveVoiceSeen: true, heardSpokenReply: false, hasSpokenReply: false))
    }

    @Test func anExistingChatIsNotCoveredByAnUntouchedFirstRunTutorial() throws {
        let store = defaults()
        let server = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: store)
        let app = OpenCodeApplication(server: server)
        #expect(app.server.learn.showsSetup)
        #expect(app.server.learn.isUntouchedSetup)
        // Without a workspace, the genuine first-run setup still covers the app.
        #expect(app.learnSetupScreen == .tutorial)
        #expect(app.coversChat(in: nil))
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")),
                            token: "fixture-only", transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: "learn-fixture-" + UUID().uuidString)
        let session = try OCSession(raw: ["id": "ses_existing", "title": "Existing chat",
                                          "location": ["directory": "/fixture"]])
        workspace.thread = OCThread(client: workspace.client, session: session, profile: workspace.profile)
        app.workspace = workspace
        defer { workspace.deactivate() }
        #expect(app.hasExistingChats)
        #expect(app.learnSetupScreen == .app)
        #expect(!app.coversChat(in: nil))
        // The decision waits for the first directory read, so nothing is
        // finished or covered while that read is still pending.
        app.settleLearnSetup()
        #expect(!app.server.learn.progress.finished)
        #expect(app.server.learn.showsSetup)
        #expect(app.learnSetupScreen == .app)
    }

    @Test func anOutsideRouteWaitsForAnOpenSettingsSheetBeforePausingAGuide() throws {
        let server = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: defaults())
        let app = OpenCodeApplication(server: server)
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")),
                            token: "fixture-only", transport: URLSession(configuration: .ephemeral))
        server.resume(api, snapshot: nil)
        let workspace = OCWorkspace(api: api, profile: "learn-fixture-" + UUID().uuidString)
        app.workspace = workspace
        defer { workspace.deactivate(); api.transport.retire() }
        server.learn.update { $0.phase = .guide }
        app.present(.settings)
        try #require(app.sheet == .settings && server.learn.active)

        #expect(!app.prepareExternalNavigation(in: workspace))
        #expect(app.sheet == .settings)
        #expect(server.learn.active)

        app.dismissPanel()
        app.panelClosed(in: api.scopeID)
        #expect(app.prepareExternalNavigation(in: workspace))
        #expect(server.learn.canResume)
        #expect(!app.coversChat(in: nil))
    }

    @Test func outsideRoutesWaitForSettingsToHandOffToHelp() throws {
        let server = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: defaults())
        let app = OpenCodeApplication(server: server)
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")),
                            token: "fixture-only", transport: URLSession(configuration: .ephemeral))
        server.resume(api, snapshot: nil)
        let workspace = OCWorkspace(api: api, profile: "learn-fixture-" + UUID().uuidString)
        app.workspace = workspace
        defer { workspace.deactivate(); api.transport.retire() }

        app.present(.settings)
        app.queuedHelpOpen = (destination: .settings(.server), sceneID: nil)
        app.dismissPanel()
        #expect(!app.canOpenExternalDestination)
        #expect(!app.prepareExternalNavigation(in: workspace))
        app.panelClosed(in: api.scopeID)
        #expect(app.sheet == .settings)
        #expect(!app.canOpenExternalDestination)
    }

    @Test func pairingByLinkShowsTheNormalAppUntilTheFirstReadDecides() throws {
        let store = defaults()
        let server = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: store)
        let app = OpenCodeApplication(server: server)
        #expect(app.server.learn.showsSetup && app.server.learn.isUntouchedSetup)
        #expect(app.learnSetupScreen == .tutorial)
        app.reviewPairing(try OCPairingReview("https://fixture.invalid/#pair=fixture"))
        #expect(app.incomingLink != nil)
        #expect(app.learnSetupScreen == .app)
        #expect(!app.coversChat(in: nil))
        // The pairing link never finishes setup by itself; only the read does.
        app.settleLearnSetup()
        #expect(!app.server.learn.progress.finished)
        #expect(app.server.learn.showsSetup)
    }

    @Test func aPairedServerWithoutStoredTutorialStateIsNotCovered() {
        let store = defaults()
        store.set(["https://fixture.invalid"], forKey: "unbound.openCode.origins")
        store.set("https://fixture.invalid", forKey: "unbound.openCode.selected")
        let server = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: store)
        #expect(server.learn.progress.finished)
        #expect(!server.learn.showsSetup)
        let app = OpenCodeApplication(server: server)
        #expect(app.learnSetupScreen == .app)
        #expect(!app.coversChat(in: nil))
    }

    @Test func savedServerWithUntouchedProgressShowsTheNormalOpeningScreen() async {
        let store = defaults()
        let url = "https://fixture.invalid"
        store.set([url], forKey: "unbound.openCode.origins")
        store.set(url, forKey: "unbound.openCode.selected")
        // Progress left untouched by an earlier launch stays unfinished.
        let saved = OCLearnVisit(defaults: store, alreadyPaired: false)
        #expect(saved.showsSetup && saved.isUntouchedSetup)
        let server = OCServerSelection(loadToken: { _ in throw OCKeychain.Locked() }, transport: nil,
                                       defaults: store)
        let app = OpenCodeApplication(server: server)
        #expect(server.opening)
        #expect(server.hasKnownOrConnectingServer)
        #expect(app.learnSetupScreen == .app)
        #expect(!app.coversChat(in: nil))
        // A locked device keeps the normal opening screen and never shows the
        // tutorial over it; the untouched progress is kept for when it unlocks.
        await server.restore()
        #expect(server.opening)
        #expect(app.learnSetupScreen == .app)
        #expect(!app.coversChat(in: nil))
        #expect(!server.learn.progress.finished)
    }

    @Test func offlineSavedServerShowsTheNormalAppWithItsConnectionMessage() async {
        let store = defaults()
        let url = "https://fixture.invalid"
        store.set([url], forKey: "unbound.openCode.origins")
        store.set(url, forKey: "unbound.openCode.selected")
        _ = OCLearnVisit(defaults: store, alreadyPaired: false)
        let server = OCServerSelection(loadToken: { _ in throw URLError(.notConnectedToInternet) },
                                       transport: nil, defaults: store)
        let app = OpenCodeApplication(server: server)
        #expect(app.learnSetupScreen == .app)
        await server.restore()
        #expect(server.error != nil)
        #expect(!server.opening)
        #expect(app.learnSetupScreen == .app)
        #expect(!app.coversChat(in: nil))
        #expect(!server.learn.progress.finished)
    }

    @Test func activeTutorialConnectingFromInsideStaysWhenServerIsEmpty() async throws {
        let store = defaults()
        let server = OCServerSelection(loadToken: { _ in nil }, transport: nil, defaults: store)
        let app = OpenCodeApplication(server: server)
        server.learn.update { $0.setupPage = "pair" }
        #expect(server.learn.showsSetup && !server.learn.isUntouchedSetup)
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")),
                            token: "fixture-only", transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: "learn-fixture-" + UUID().uuidString)
        app.workspace = workspace
        defer { workspace.deactivate() }
        // The active tutorial stays in it even while the connection is being
        // resolved and once the server turns out to have no chats.
        #expect(app.learnSetupScreen == .tutorial)
        #expect(app.coversChat(in: nil))
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "pair", handled: false, hasChats: false,
            replaying: false, isLocal: false) == .goToProvider)
    }

    @Test func untouchedSetupExcludesMovedPausedAndReplayedTutorials() {
        let moved = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        #expect(moved.isUntouchedSetup)
        moved.update { $0.setupPage = "pair" }
        #expect(!moved.isUntouchedSetup)
        let paused = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        paused.pause(label: "Your first message")
        #expect(!paused.isUntouchedSetup)
        paused.resume()
        #expect(paused.showsSetup && !paused.isUntouchedSetup)
        let replay = OCLearnVisit(defaults: defaults(), alreadyPaired: true)
        replay.replay()
        #expect(replay.showsSetup && !replay.isUntouchedSetup)
    }

    @Test func existingChatsStillShowPausedResumedAndReplayedTutorial() throws {
        let app = OpenCodeApplication(server: OCServerSelection(loadToken: { _ in nil }, transport: nil,
                                                                defaults: defaults()))
        let api = try OCAPI(baseURL: #require(URL(string: "https://fixture.invalid")),
                            token: "fixture-only", transport: URLSession(configuration: .ephemeral))
        let workspace = OCWorkspace(api: api, profile: "learn-fixture-" + UUID().uuidString)
        let session = try OCSession(raw: ["id": "ses_existing", "title": "Existing chat",
                                          "location": ["directory": "/fixture"]])
        workspace.thread = OCThread(client: workspace.client, session: session, profile: workspace.profile)
        app.workspace = workspace
        defer { workspace.deactivate() }
        app.server.learn.pause(label: "Your first message")
        app.server.learn.resume()
        #expect(app.server.learn.showsSetup && !app.server.learn.isUntouchedSetup)
        #expect(app.learnSetupScreen == .tutorial)
        #expect(app.coversChat(in: nil))
        app.server.learn.replay()
        #expect(app.server.learn.showsSetup && !app.server.learn.isUntouchedSetup)
        #expect(app.learnSetupScreen == .tutorial)
        #expect(app.coversChat(in: nil))
        app.settleLearnSetup()
        #expect(!app.server.learn.progress.finished)
    }

    @Test func slowProviderReloadOnlyChangesTheListAndAlwaysEnds() async {
        let list = OCLearnProviderList()
        let gate = OCLearnTestGate()
        let entry = OCProviderEntry(id: "slow", name: "Slow", integration: nil, available: true)
        let loading = Task { @MainActor in
            await list.load {
                gate.signal()
                try await Task.sleep(for: .seconds(30))
                return [entry]
            }
        }
        await gate.waitUntilStarted()
        #expect(list.state == .loading)
        #expect(list.providers.isEmpty)
        loading.cancel()
        await loading.value
        #expect(list.state == .failed)
        #expect(list.failure == nil)
        #expect(list.providers.isEmpty)

        let secondGate = OCLearnTestGate()
        let second = Task { @MainActor in
            await list.load {
                secondGate.signal()
                try await Task.sleep(for: .milliseconds(20))
                return [entry]
            }
        }
        await secondGate.waitUntilStarted()
        #expect(list.state == .loading)
        await second.value
        #expect(list.state == .loaded)
        #expect(list.providers.map(\.id) == ["slow"])
        #expect(list.failure == nil)
    }

    @Test func staleSlowProviderResultDoesNotReplaceTheNewerList() async {
        let list = OCLearnProviderList()
        let gate = OCLearnTestGate()
        let old = OCProviderEntry(id: "old", name: "Old", integration: nil, available: true)
        let fresh = OCProviderEntry(id: "new", name: "New", integration: nil, available: true)
        let stale = Task { @MainActor in
            await list.load {
                gate.signal()
                try await Task.sleep(for: .milliseconds(80))
                return [old]
            }
        }
        await gate.waitUntilStarted()
        await list.load { [fresh] }
        #expect(list.state == .loaded)
        #expect(list.providers.map(\.id) == ["new"])
        await stale.value
        #expect(list.state == .loaded)
        #expect(list.providers.map(\.id) == ["new"])
    }

    @Test func failingProviderServerEndsFailedInsteadOfLoading() async {
        let list = OCLearnProviderList()
        await list.load { throw URLError(.cannotConnectToHost) }
        #expect(list.state == .failed)
        #expect(list.providers.isEmpty)
        #expect(list.failure?.isEmpty == false)
    }

    @Test func alertFailureUsesPlainOutageSentenceWhenDeliveryUnavailable() {
        #expect(OCLearnAlerts.failureMessage(for: .notAvailable(.build), delivery: .unavailable(.build))
                == OCAlertSetupCopy.buildUnavailable)
        #expect(OCLearnAlerts.failureMessage(for: .notAvailable(.server), delivery: .unavailable(.server))
                == OCAlertSetupCopy.serverUnavailable)
        #expect(OCLearnAlerts.failureMessage(for: .unavailable, delivery: .unavailable(.connection))
                == OCAlertSetupCopy.connectionUnavailable)
        #expect(OCLearnAlerts.failureMessage(for: .unavailable, delivery: .available)
            .localizedCaseInsensitiveContains("Couldn’t turn on alerts"))
        #expect(OCLearnAlerts.failureMessage(for: .denied, delivery: .available)
            .localizedCaseInsensitiveContains("Notifications are off"))
    }

    @Test func helpFAQExplainsUnavailableAlertsWithTheSamePlainSentence() throws {
        let unavailable = OCLearnHelpBuilder.faq(delivery: .unavailable(.server))
        let unavailableAnswer = try #require(unavailable.first { $0.id == "alerts" }).answer
        #expect(unavailableAnswer == OCAlertSetupCopy.serverUnavailable)
        let available = OCLearnHelpBuilder.faq(delivery: .available)
        let availableAnswer = try #require(available.first { $0.id == "alerts" }).answer
        #expect(availableAnswer.localizedCaseInsensitiveContains("Settings → Notifications"))
    }

    @Test func offlineRelaunchNeverRestoresChooseYourAIWithoutAConnection() {
        #expect(OCLearnFlowDecision.initialSetupPage(
            saved: "provider", hasConnection: false, fallback: "whereToWork") == "whereToWork")
        #expect(OCLearnFlowDecision.initialSetupPage(
            saved: "provider", hasConnection: false, fallback: "pair") == "pair")
        #expect(OCLearnFlowDecision.initialSetupPage(
            saved: "provider", hasConnection: true, fallback: "pair") == "provider")
        #expect(OCLearnFlowDecision.initialSetupPage(
            saved: nil, hasConnection: false, fallback: "pair") == "start")
        #expect(OCLearnFlowDecision.initialSetupPage(
            saved: "start", hasConnection: false, fallback: "pair") == "start")
    }

    @Test func guideActionStateRejectsDoubleFireAndLateResultsAfterSkip() throws {
        let state = OCLearnGuideActionState()
        let first = try #require(state.begin(guide: "alerts", step: 0))
        #expect(state.busy)
        // A second tap while the first action is still running is ignored.
        #expect(state.begin(guide: "alerts", step: 0) == nil)
        #expect(state.isCurrent(first))
        // Skip cancels the action; its late result can't touch the next guide.
        state.cancel()
        #expect(!state.busy)
        #expect(!state.isCurrent(first))
        let next = try #require(state.begin(guide: "mic", step: 0))
        #expect(!state.isCurrent(first))
        #expect(state.isCurrent(next))
        // A stale finish doesn't clear the new guide's busy state.
        #expect(!state.finish(first))
        #expect(state.busy)
        #expect(state.isCurrent(next))
        #expect(state.finish(next))
        #expect(!state.busy)
    }

    @Test func resettingTheProviderListClearsStaleRowsAndRetryLoadsFreshOnes() async {
        let list = OCLearnProviderList()
        await list.load { [OCProviderEntry(id: "old", name: "Old", integration: nil, available: true)] }
        #expect(list.state == .loaded)
        list.reset()
        #expect(list.state == .idle)
        #expect(list.providers.isEmpty)
        await list.load { [OCProviderEntry(id: "new", name: "New", integration: nil, available: true)] }
        #expect(list.state == .loaded)
        #expect(list.providers.map(\.id) == ["new"])
        await list.load { throw URLError(.cannotConnectToHost) }
        #expect(list.state == .failed)
        #expect(list.providers.isEmpty)
        await list.load { [OCProviderEntry(id: "again", name: "Again", integration: nil, available: true)] }
        #expect(list.state == .loaded)
        #expect(list.providers.map(\.id) == ["again"])
    }

    @Test func sampleBackToConnectingOnFreshMacOpensWhereToWork() {
        #expect(OCLearnFlowDecision.resumedSetupPage(
            isMac: true, local: false, serversEmpty: true, showsWelcome: true,
            isSettingUp: false) == "whereToWork")
        // Once this Mac's engine is already running, never send setup back to the
        // chooser where "Use this Mac" is a no-op.
        #expect(OCLearnFlowDecision.resumedSetupPage(
            isMac: true, local: true, serversEmpty: true, showsWelcome: false,
            isSettingUp: true) == "provider")
        #expect(OCLearnFlowDecision.resumedSetupPage(
            isMac: true, local: false, serversEmpty: true, showsWelcome: true,
            isSettingUp: true) == "whereToWork")
        #expect(OCLearnFlowDecision.resumedSetupPage(
            isMac: true, local: false, serversEmpty: false, showsWelcome: false,
            isSettingUp: false) == "pair")
        #expect(OCLearnFlowDecision.resumedSetupPage(
            isMac: false, local: false, serversEmpty: true, showsWelcome: true,
            isSettingUp: true) == "pair")
    }

    @Test func useThisMacRestartsAnOfflineLocalEngineOnRetry() {
        #expect(OCLearnFlowDecision.localChoice(alreadyConnected: false, localRunning: false) == .startMac)
        #expect(OCLearnFlowDecision.localChoice(alreadyConnected: false, localRunning: true) == .restartMac)
        #expect(OCLearnFlowDecision.localChoice(alreadyConnected: true, localRunning: true) == .goToProvider)
    }

    @Test func connectedBannerOnlyShowsWhileTheWorkspaceIsConnected() {
        #expect(OCLearnFlowDecision.connectedNote(connected: false, isLocal: false) == nil)
        #expect(OCLearnFlowDecision.connectedNote(connected: false, isLocal: true) == nil)
        #expect(OCLearnFlowDecision.connectedNote(connected: true, isLocal: false)?.isEmpty == false)
        #expect(OCLearnFlowDecision.connectedNote(connected: true, isLocal: true)?.isEmpty == false)
    }

    @Test func offlineSampleBackOnLocalMacAndReconnectDoNotStrandSetup() {
        // A disconnected local Mac goes back to Where should I work?, not to an
        // empty offline Choose your AI screen.
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: "provider", hasConnection: false, fallback: "provider") == "whereToWork")
        #expect(OCLearnFlowDecision.sampleConnectPage(
            remembered: nil, hasConnection: false, fallback: "provider") == "whereToWork")
        // On a paired device, a fallback from Choose your AI returns there when
        // the connection comes back, even though that scope was handled before.
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "pair", handled: true, hasChats: true,
            replaying: false, isLocal: false, resumedFromProvider: true) == .goToProvider)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "whereToWork", handled: true, hasChats: false,
            replaying: false, isLocal: true, resumedFromProvider: true) == .goToProvider)
        // Without that sample return, a handled connection still ignores the
        // connecting screen.
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "pair", handled: true, hasChats: false,
            replaying: false, isLocal: false) == .ignore)
        #expect(OCLearnFlowDecision.connectionReady(
            currentStep: "start", handled: true, hasChats: false,
            replaying: false, isLocal: false, resumedFromProvider: true) == .ignore)
    }

    @Test func askInChatWaitsWhileMacSignInSetupIsStillRunning() {
        let paused = OCLearnVisit(defaults: defaults(), alreadyPaired: false)
        paused.pause(label: "Your first message")
        #expect(OCLearnChat.canAsk(hasWorkspace: true, visit: paused))
        #expect(!OCLearnChat.canAsk(hasWorkspace: true, visit: paused, setupRunning: true))
        let paired = OCLearnVisit(defaults: defaults(), alreadyPaired: true)
        #expect(OCLearnChat.canAsk(hasWorkspace: true, visit: paired))
        #expect(!OCLearnChat.canAsk(hasWorkspace: true, visit: paired, setupRunning: true))
    }

    @Test func talkLiveNeedsThePersonToSpeakAndThenARealReply() {
        var greetingOnly = OCLiveTranscript(sessionID: "ses_live_fixture", title: "General")
        greetingOnly.append("Hi! How can I help?", speaker: .assistant)
        #expect(!greetingOnly.hasSpokenReply)
        greetingOnly.append("What should I pack?", speaker: .user)
        #expect(!greetingOnly.hasSpokenReply)
        // A whitespace-only first assistant delta doesn't hide the later answer.
        greetingOnly.append("   ", speaker: .assistant)
        #expect(!greetingOnly.hasSpokenReply)
        greetingOnly.append("A map and water.", speaker: .assistant)
        #expect(greetingOnly.hasSpokenReply)

        var userOnly = OCLiveTranscript(sessionID: "ses_live_fixture", title: "General")
        userOnly.append("What should I pack?", speaker: .user)
        #expect(!userOnly.hasSpokenReply)
    }

    @Test func savedLocalLaunchShowsOpeningUntilRestoreResolves() {
        #if os(macOS)
        let suite = "org.unbound.learn-tests." + UUID().uuidString
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        store.set(OCServerSelection.localID, forKey: "unbound.openCode.selected")
        let selection = OCServerSelection(defaults: store)
        #expect(selection.opening)
        #endif
    }
}


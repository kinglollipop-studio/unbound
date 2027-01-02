import AVFoundation
import Foundation
import SwiftUI
import UserNotifications

/// What the tutorial knows about each thing a person can ask it to do, and
/// what Help shows. All copy for guides, FAQ answers and the feature list comes
/// from the shared `unbound-help-features.json`; this file only maps real
/// app state onto it.
struct OCLearnGuideStep: Equatable, Sendable {
    let copy: String
    let actionTitle: String
    let checkedNote: String?
    let footnote: String?
}

struct OCLearnGuideMeta: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let goalDetail: String?
    let steps: [OCLearnGuideStep]
    /// Shown only after the app has really seen the result.
    let proof: String
    /// Said instead of proof when the result hasn't been seen yet.
    let missing: String
    /// First button on the done screen: opens or uses what was just made.
    let doneTitle: String
    let helpFeatureID: String
}

enum OCLearnCatalog {
    static let goalOrder = ["worker", "voice", "alerts", "phone", "mac", "share", "call", "film", "mic", "time"]
    static var packingListStarterURL: URL? { Bundle.module.url(forResource: "learn-plan-starter", withExtension: "html") }

    static func guide(_ id: String) -> OCLearnGuideMeta {
        guides[id] ?? guides["worker"]!
    }

    /// Make a page uses the connected AI rather than requiring another plan.
    /// Never restore extras that an older build chose automatically.
    static func selectedGoals(_ progress: OCLearnProgress, canMakePage: Bool) -> [String] {
        guard progress.picksTouched else { return canMakePage ? ["worker"] : [] }
        return goalOrder.filter { progress.picks.contains($0) }
    }

    static func toggleGoal(_ id: String, in progress: inout OCLearnProgress, canMakePage: Bool) {
        var picks = selectedGoals(progress, canMakePage: canMakePage)
        if let index = picks.firstIndex(of: id) { picks.remove(at: index) }
        else { picks.append(id) }
        progress.picks = picks
        progress.picksTouched = true
    }

    static func hasReply(in rows: [OCMessage], after messageID: String) -> Bool {
        guard let sent = rows.firstIndex(where: { $0.id == messageID && $0.type == "user" }) else { return false }
        return rows.dropFirst(sent + 1).contains { row in
            row.type == "assistant" && row.parts.contains {
                $0.type == "text" && $0.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
        }
    }

    /// The worker gets one self-contained file. Make serves the pictures in a
    /// companion script: OpenCode can then include the small entry HTML in the
    /// snapshot, which is required for Make's private saved-state bridge.
    static func packingListFiles(_ html: String) throws -> [String: String] {
        let html = html.replacingOccurrences(of: "\r\n", with: "\n")
        guard let marker = html.range(of: "\nconst SCENES = "),
              let end = html[marker.upperBound...].firstIndex(of: "\n") else {
            throw OCError("The packing list is missing its pictures.")
        }
        let declarationStart = html.index(after: marker.lowerBound)
        let declaration = html[declarationStart..<end].trimmingCharacters(in: .whitespaces)
        guard declaration.hasSuffix("};") else { throw OCError("Couldn’t read the packing list’s pictures.") }
        var entry = html
        entry.replaceSubrange(declarationStart..<end, with: "</script>\n<script src=\"scenes.js\"></script>\n<script>")
        guard entry.utf8.count < 64 * 1_024 else { throw OCError("The packing list is too large to keep its saved state.") }
        return ["index.html": entry, "scenes.js": declaration]
    }

    static let guides: [String: OCLearnGuideMeta] = {
        var table: [String: OCLearnGuideMeta] = [:]
        table["worker"] = .init(
            id: "worker", title: "Make a page", goalDetail: "Uses the AI you connected.",
            steps: [
                .init(copy: "Unbound can hand a job to a helper and keep chatting with you. Both use your AI plan. The helper starts from a ready-made page and fills in your plan.",
                      actionTitle: "Ask a helper to make a packing list", checkedNote: nil, footnote: "You can follow the helper in Tasks while you keep chatting."),
                .init(copy: "Your packing list is ready. Open it and try ticking something off.",
                      actionTitle: "Open the page", checkedNote: nil, footnote: nil),
            ],
            proof: "Your packing list is ready.",
            missing: "The page hasn’t appeared in Artifacts yet. The helper may still be working in Tasks. Wait a moment, then check Tasks again.",
            doneTitle: "Open your packing list", helpFeatureID: "models-workers")
        table["voice"] = .init(
            id: "voice", title: "Talk live", goalDetail: "Costs extra: needs an OpenAI account with pay-as-you-go.",
            steps: [
                .init(copy: "Talk with Unbound instead of typing. OpenAI receives your audio and charges your pay-as-you-go account. A ChatGPT subscription alone doesn’t cover this.",
                      actionTitle: "Check your OpenAI connection", checkedNote: "Your OpenAI account is connected.", footnote: nil),
                .init(copy: "Allow microphone access. Say “What should I pack?” I’ll answer in this chat. Tap the sound-wave button to end the call.",
                      actionTitle: "Start talking", checkedNote: nil, footnote: nil),
            ],
            proof: "You spoke and got a reply in the same chat.",
            missing: "No spoken reply has come back yet. Tap the sound-wave button, say “What should I pack?” and wait for an answer.",
            doneTitle: "Open the reply", helpFeatureID: "live-voice")
        table["alerts"] = .init(
            id: "alerts", title: "Get an alert", goalDetail: "Needs a computer set up to send alerts to your iPhone or iPad.",
            steps: [
                .init(copy: "Get a notice on your iPhone or iPad when a chat finishes or needs you. The computer doing the work must be set up to send alerts through Apple. Then allow notifications here.",
                      actionTitle: "Turn on alerts", checkedNote: "Notifications are allowed on this device.", footnote: nil),
                .init(copy: "Ask Unbound for something that finishes later, then close the chat or leave the app. When the alert arrives, come back and check.",
                      actionTitle: "Check for the alert", checkedNote: nil, footnote: nil),
            ],
            proof: "An alert arrived on this device.",
            missing: "No alert has arrived yet. Ask Unbound for something that finishes later, close the chat, wait for the alert, then come back and check.",
            doneTitle: "Open Notifications", helpFeatureID: "notifications")
        table["phone"] = .init(
            id: "phone", title: "Work from my phone", goalDetail: "Needs a separate computer that can stay on.",
            steps: [
                .init(copy: "Your phone can’t reach the Mac app on its own. Once a separate computer is set up, open Unbound’s Settings → Server → Pair another device on a connected device. Scan its code in Unbound on your phone.",
                      actionTitle: "Open Server settings", checkedNote: nil, footnote: nil),
            ],
            proof: "General opens on the paired phone.",
            missing: "Finish pairing on your phone: on your connected device open Settings → Server → Pair another device, then scan its code on this phone.",
            doneTitle: "Open Server settings", helpFeatureID: "pair-device")
        table["mac"] = .init(
            id: "mac", title: "Control my Mac", goalDetail: "Needs permission on the Mac you want to control.",
            steps: [
                .init(copy: "On your Mac, open Settings → Permissions → This Mac. Allow Mac access lets Unbound use apps on this Mac. Allow Screen Recording and Accessibility only if you want Unbound to see, click and type.",
                      actionTitle: "Open Permissions", checkedNote: nil, footnote: "This step is done on the Mac."),
            ],
            proof: "The Mac did the action.",
            missing: "On your Mac, open Settings → Permissions → This Mac and turn on Mac access.",
            doneTitle: "Open Permissions", helpFeatureID: "mac-access")
        table["share"] = .init(
            id: "share", title: "Share a page", goalDetail: "Needs a Cloudflare account to put pages online.",
            steps: [
                .init(copy: "Set up a free Cloudflare account to put pages online. In Make, open the page and choose Share → Public link. Anyone with that link can see the published copy, but not your chat.",
                      actionTitle: "Open Connections", checkedNote: nil, footnote: "Check for private details before you publish."),
            ],
            proof: "The example opens without your chat or comments.",
            missing: "In Make, open the page, choose Share → Public link, and check that the link opens without your chat.",
            doneTitle: "Open the shared page", helpFeatureID: "public-links")
        table["call"] = .init(
            id: "call", title: "Call by phone", goalDetail: "Costs extra: needs paid Twilio and OpenAI accounts.",
            steps: [
                .init(copy: "This is a limited trial. Someone who manages your Unbound computer must set up the phone line. Twilio provides the number and OpenAI handles the conversation; both charge for use.",
                      actionTitle: "Open Connections", checkedNote: nil, footnote: "You can’t set this up inside the app."),
            ],
            proof: "The greeting reached the right conversation.",
            missing: "Ask the person who manages your Unbound computer to set up the phone line. Then call it from the number they registered.",
            doneTitle: "Open the phone line guide", helpFeatureID: "phone-line")
        table["film"] = .init(
            id: "film", title: "Make films", goalDetail: "Runs on your computer",
            steps: [
                .init(copy: "To make a short animation, open Connections → Plugins and look for OpenFilm, the tool that draws the video. Ask the person who manages the computer to install any missing video tools. Your AI plan may charge.",
                      actionTitle: "Open Connections", checkedNote: nil, footnote: nil),
            ],
            proof: "The video plays with sound.",
            missing: "Ask Unbound to make a short film with OpenFilm, then play the video.",
            doneTitle: "Open the video", helpFeatureID: "film-tools")
        table["mic"] = .init(
            id: "mic", title: "Dictate a message", goalDetail: "Uses this device’s microphone",
            steps: [
                .init(copy: "The microphone writes a draft. It doesn’t send it. Allow microphone access on this device first.",
                      actionTitle: "Allow the microphone", checkedNote: "Microphone access is allowed.", footnote: nil),
                .init(copy: "Open the chat, tap the mic and say “Pack a map.” The words appear in the message box without sending.",
                      actionTitle: "Check the draft", checkedNote: nil, footnote: "Check the words before you send."),
            ],
            proof: "Your words appeared in the draft. Nothing was sent.",
            missing: "No dictated words have reached the draft yet. Tap the mic in the chat and try again.",
            doneTitle: "See your draft", helpFeatureID: "dictation")
        table["time"] = .init(
            id: "time", title: "Schedule a task", goalDetail: "Uses your AI plan when it runs",
            steps: [
                .init(copy: "Open your chat settings and choose Scheduled tasks. Leave the computer on so it can do the job at the right time. Your AI plan may charge each time it runs.",
                      actionTitle: "Open Scheduled tasks", checkedNote: nil, footnote: "Try a one-time check-in one minute from now: “Remind me to pack.”"),
            ],
            proof: "The reminder appeared in General.",
            missing: "In Scheduled tasks, create a task that runs in a minute, then wait for it to appear in General.",
            doneTitle: "Open Scheduled tasks", helpFeatureID: "schedules")
        return table
    }()

    /// The real wording for the worker's request, with the plan already chosen.
    static func workerRequest(place: OCLearnPlace, people: Int, custom: String?,
                              output: String = "Artifacts/Day plan.html") -> String {
        let count = max(1, min(12, people))
        let pair = place.countedItems
        let second = pair.count > 1 ? pair[1] : pair[0]
        let fixed = place.fixedItems
        let secondFixed = fixed.count > 1 ? fixed[1] : fixed[0]
        let plan: String
        if let custom, !custom.isEmpty {
            plan = "My plan: " + custom
        } else {
            plan = place.draft
        }
        return """
        Turn my plan into a packing list. \(plan) It is for \(count) \(count == 1 ? "person" : "people").

        The ready-made page is at Artifacts/.day-plan-starter.html. Copy it to \(output), then change only the values in the PLAN object near the top of the copied file:
        scene: "\(place.rawValue)"
        people: \(count)
        title: "\(place.pageTitle)"
        one: "\(pair[0].one)"
        many: "\(pair[0].many)"
        two: "\(second.one)"
        twos: "\(second.many)"
        fixed1: "\(fixed[0])"
        fixed2: "\(secondFixed)"

        Keep every other line exactly as it is. The people counter, the tick boxes and “All packed.” must keep working. Tell me when the page is ready.
        """
    }
}

/// One row of the Help builder's result: its words and the state read from the app.
struct OCLearnHelpStatus: Equatable, Sendable {
    let status: String
    let ready: Bool
    let action: String
}

/// Where one Help row goes. There is one table for every guide row, shared
/// feature and FAQ link, so none can fall through to Connections by accident.
enum OCLearnHelpDestination: Equatable, Sendable {
    case guide(String)
    case sample
    case connections
    case settings(OCSettingsPage)
    case schedules
    case terminal
    case chat
    case make
}

@MainActor
enum OCLearnHelpRouter {
    static let destinations: [String: OCLearnHelpDestination] = [
        // Tutorial guides and the seven plain Help rows.
        "worker": .guide("worker"),
        "voice": .guide("voice"),
        "alerts": .guide("alerts"),
        "phone": .guide("phone"),
        "mac": .guide("mac"),
        "share": .guide("share"),
        "call": .guide("call"),
        "film": .guide("film"),
        "mic": .guide("mic"),
        "time": .guide("time"),
        "server": .settings(.server),
        "ai": .connections,
        "sample": .sample,

        // Every shared feature.
        "start-mac": .settings(.server),
        "server-linux": .settings(.server),
        "pair-device": .guide("phone"),
        "setup-checklist": .settings(.setupChecklist),
        "provider-chatgpt": .connections,
        "provider-claude": .connections,
        "provider-apikey": .connections,
        "provider-local": .connections,
        "iphone-install": .settings(.server),
        "app-updates": .settings(.server),
        "channel-project": .chat,
        "models-workers": .guide("worker"),
        "instructions": .settings(.instructions),
        "memory": .settings(.advanced),
        "permissions": .settings(.permissions),
        "usage-limits": .settings(.usage),
        "fallback": .settings(.models),
        "schedules": .schedules,
        "proactive": .settings(.proactive),
        "connections": .connections,
        "skills-websearch": .connections,
        "github": .connections,
        "google-drive": .connections,
        "composio-google": .connections,
        "recap": .connections,
        "passwords": .connections,
        "imessage": .connections,
        "x": .connections,
        "device-router": .connections,
        "dictation": .guide("mic"),
        "live-voice": .guide("voice"),
        "phone-line": .guide("call"),
        "live-activity-share": .settings(.notifications),
        "widgets": .settings(.general),
        "watch": .settings(.notifications),
        "notifications": .guide("alerts"),
        "lost-device": .settings(.lostDevice),
        "artifacts": .make,
        "public-links": .guide("share"),
        "chrome-bridge": .connections,
        "computer-ssh": .terminal,
        "mac-access": .guide("mac"),
        "screen-viewer": .settings(.permissions),
        "film-tools": .guide("film"),
        "goal": .settings(.project(.goal)),
        "small-settings": .settings(.appearance),
        "backup-removal": .settings(.server),
        "message-delete": .chat,

        // FAQ row ids, in case a row passes its own id.
        "claude": .connections,
        "cost": .settings(.usage),
        "mac-only": .guide("phone"),
        "privacy": .settings(.permissions),
        "pages": .make,
    ]

    /// Features whose Help row really is about adding a connection or plugin.
    static let connectionFeatureIDs: Set<String> = [
        "connections", "provider-chatgpt", "provider-claude", "provider-apikey", "provider-local",
        "skills-websearch", "github", "google-drive", "composio-google", "recap", "passwords",
        "imessage", "x", "device-router", "chrome-bridge", "ai", "claude",
    ]

    static func destination(for id: String) -> OCLearnHelpDestination {
        destinations[id] ?? .settings(.help)
    }

    static func showsConnections(_ destination: OCLearnHelpDestination) -> Bool {
        switch destination {
        case .connections: true
        case .settings(.connections): true
        default: false
        }
    }

    static func guideID(for id: String) -> String? {
        if case .guide(let guide) = destinations[id] { return guide }
        return nil
    }

    /// Hidden guides behind the old welcome screen must not open while setup
    /// is still paused, or the overlay would have nowhere visible to appear.
    /// "Back to connecting" from the sample resumes only setup or paused setup;
    /// a paused goals/guide overlay opens Server settings instead.
    static func sampleConnectResumesSetup(_ visit: OCLearnVisit) -> Bool {
        visit.showsSetup || (visit.canResume && visit.progress.phase == .setup)
    }

    static func isSettingUp(finished: Bool, phase: OCLearnPhase, serverSettingUp: Bool,
                            paused: Bool = false, connected: Bool = false) -> Bool {
        if serverSettingUp { return true }
        guard !finished, phase == .setup else { return false }
        // Someone who paused the tutorial and already has a live connection
        // finished setup outside it; Help must not claim they still must.
        return !(paused && connected)
    }

    @MainActor
    static func isSettingUp(visit: OCLearnVisit, app: OpenCodeApplication, connected: Bool = false) -> Bool {
        isSettingUp(finished: visit.progress.finished, phase: visit.progress.phase,
                    serverSettingUp: app.server.isSettingUp, paused: visit.progress.paused,
                    connected: connected)
    }

    @MainActor
    static func launchGuide(_ guide: String, visit: OCLearnVisit) {
        visit.update { p in
            p.finished = false
            p.replaying = true
            p.paused = false
            p.phase = .guide
            p.queue = [guide]
            p.guideStep = 0
            if p.steps[guide] == nil { p.steps[guide] = 0 }
        }
        visit.noteGuideLaunch()
    }

    @MainActor
    static func open(_ destination: OCLearnHelpDestination, app: OpenCodeApplication,
                     workspace: OCWorkspace?, visit: OCLearnVisit, room: OCWindowRoom? = nil, choosing: Bool = true) {
        if choosing { app.voiceShortcutLaunch.userNavigated() }
        switch destination {
        case .guide(let guide):
            launchGuide(guide, visit: visit)
        case .sample:
            break
        case .connections:
            if app.server.isSettingUp || workspace?.thread == nil {
                app.present(.settings, settingsPage: .connections, choosing: false)
            } else {
                app.openConnections(in: room, choosing: false)
            }
        case .settings(let page):
            app.present(.settings, settingsPage: page, choosing: false)
        case .schedules:
            app.present(.schedules, choosing: false)
        case .terminal:
            app.present(.terminal, room: room, choosing: false)
        case .chat, .make:
            if visit.active, [.goals, .guide, .done].contains(visit.progress.phase) {
                visit.pause(label: destination == .chat ? String(localized: "Your chat") : String(localized: "Make"))
            }
            app.cancelArtifactReturn()
            app.closeArtifact(in: room)
            if destination == .make { app.keepReaderChat(nil, in: room) }
            app.uncoverChat(in: room)
            app.tab = destination == .chat ? .chat : .make
        }
    }
}

/// Builds the Help rows and FAQ from the shared help dataset and real app state.
@MainActor
enum OCLearnHelpBuilder {
    struct GuideRow: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let featureID: String
    }

    /// The seven plain guide rows the mockup shows under Guides. Each takes
    /// its summary and real status from the shared feature with that stable id.
    static let guideRows: [GuideRow] = [
        .init(id: "server", title: "Connect a computer", featureID: "pair-device"),
        .init(id: "ai", title: "Connect an AI provider", featureID: "provider-chatgpt"),
        .init(id: "worker", title: "Make a page", featureID: "models-workers"),
        .init(id: "voice", title: "Talk live", featureID: "live-voice"),
        .init(id: "alerts", title: "Get an alert", featureID: "notifications"),
        .init(id: "phone", title: "Work from my phone", featureID: "pair-device"),
        .init(id: "mac", title: "Control my Mac", featureID: "mac-access"),
    ]

    /// Order for the Full feature set tab; every shared feature is shown.
    static let guideOrder = [
        "start-mac", "server-linux", "pair-device", "setup-checklist", "provider-chatgpt", "provider-claude",
        "provider-apikey", "provider-local", "models-workers", "artifacts", "live-voice", "dictation",
        "notifications", "schedules", "permissions", "connections", "public-links", "phone-line", "film-tools",
    ]

    /// Which tutorial guide (if any) a Help row or feature opens.
    static func guideID(for featureID: String) -> String? {
        OCLearnHelpRouter.guideID(for: featureID)
    }

    // These questions provide a short answer for this screen and link to the
    // relevant feature in the shared guide for the full setup.
    private static let faqTopics: [(id: String, question: String, answer: String, featureID: String)] = [
        ("sample", "Can I try this without an account?",
         "Yes. On the Connect your computer screen, choose Try the sample page. You can check off items without signing in.", "sample"),
        ("claude", "Do I need Claude?",
         "No. Use a service you already pay for, a pay-as-you-go account, or an AI model you’ve set up on your computer.", "connections"),
        ("cost", "What will I pay for?",
         "Unbound itself doesn’t charge. Your AI service may charge by plan or by use. Renting a computer, using live voice or calling by phone can cost extra.", "usage-limits"),
        ("mac-only", "Can my iPhone use the Mac-only setup?",
         "No. Your phone can’t connect directly to the Mac app on its own. Set up a computer you can leave on and connect both devices to it.", "pair-device"),
        ("privacy", "Who can see my work?",
         "Pair only devices you trust: they can reach the chats and files available to Unbound on that computer. Anyone with a public link can see the copy you published.", "permissions"),
        ("worker", "What is a worker?",
         "A helper that can do a separate job, such as making your packing list. Find it under Tasks while you keep using the main chat.", "models-workers"),
        ("pages", "Where are my pages?",
         "Open Make to find your pages. You can also open a page from the link in the chat that made it.", "artifacts"),
        ("alerts", "Why didn’t I get an alert?",
         "On an iPhone or iPad, check Settings → Notifications. The computer doing the work also needs to be set up to send alerts through Apple. Try with the chat closed.", "notifications"),
        ("voice", "Is dictation the same as live voice?",
         "No. The microphone writes a draft you can edit before sending. The sound-wave button starts a spoken call and uses an OpenAI pay-as-you-go account.", "live-voice"),
        ("memory", "What does Unbound remember?",
         "On a new Mac setup, Unbound keeps notes for future chats. Recent chat text may go to the AI provider your computer uses to tidy the notes. Turn this off in Settings → Server → Advanced → Experiments → Shared home memory.", "memory"),
    ]

    /// Short plain UI names used until the shared data carries its own short titles.
    /// Shared `shortTitle` always wins when the package adds it.
    static let fallbackShortTitles: [String: String] = [
        "start-mac": "Start on your Mac",
        "server-linux": "Run your own server",
        "pair-device": "Use it on your iPhone",
        "setup-checklist": "Check what is ready",
        "provider-chatgpt": "Use ChatGPT",
        "provider-claude": "Use Claude",
        "provider-apikey": "Add an API key",
        "provider-local": "Run a model here",
        "iphone-install": "Install on iPhone or iPad",
        "app-updates": "Update the app",
        "channel-project": "Start a chat",
        "models-workers": "Hand work to a helper",
        "instructions": "Give standing instructions",
        "memory": "Remember preferences",
        "permissions": "Approve what agents do",
        "usage-limits": "Check usage and costs",
        "fallback": "Set a backup model",
        "schedules": "Schedule a task",
        "proactive": "Morning brief and check-ins",
        "connections": "Add connections and plugins",
        "skills-websearch": "Use skills and web search",
        "github": "Work with GitHub",
        "google-drive": "Save to Google Drive",
        "composio-google": "Use Gmail and Calendar",
        "recap": "Search past conversations",
        "passwords": "Fill passwords safely",
        "imessage": "Use Messages",
        "x": "Read and search X",
        "device-router": "Rent a test phone",
        "dictation": "Dictate a message",
        "live-voice": "Talk live",
        "phone-line": "Call by phone",
        "live-activity-share": "Keep a session on the Lock Screen",
        "widgets": "Add Home and Lock Screen widgets",
        "watch": "Use Apple Watch",
        "notifications": "Get an alert",
        "lost-device": "Handle a lost device",
        "artifacts": "Make pages and decks",
        "public-links": "Share a page",
        "chrome-bridge": "Use your Chrome browser",
        "computer-ssh": "See the server and terminal",
        "mac-access": "Control your Mac",
        "screen-viewer": "Watch or take over a screen",
        "film-tools": "Make films",
        "goal": "Give a chat a goal",
        "small-settings": "Other settings",
        "backup-removal": "Disconnect or remove safely",
        "message-delete": "Hide a wrong message",
    ]

    /// Short plain display title: shared shortTitle, then the UI fallback, then the long title.
    static func displayTitle(_ feature: OCLearnHelpData.Feature) -> String {
        if let short = feature.shortTitle, !short.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return short
        }
        return fallbackShortTitles[feature.id] ?? feature.title
    }

    /// Every shared feature, in Full feature set order, with its short plain title.
    static func all(from shared: [OCLearnHelpData.Feature],
                    status: (String, OCLearnHelpData.Feature) -> OCLearnHelpStatus) -> [OCLearnHelpFeature] {
        let byID = Dictionary(uniqueKeysWithValues: shared.map { ($0.id, $0) })
        let ordered = guideOrder.compactMap { byID[$0] } + shared.filter { !guideOrder.contains($0.id) }
        return ordered.map { feature in
            let state = status(feature.id, feature)
            return OCLearnHelpFeature(
                id: feature.id, title: displayTitle(feature), summary: feature.summary,
                status: state.status, ready: state.ready, actionLabel: state.action,
                steps: feature.steps?.flatMap(\.items) ?? [], ask: feature.ask, devices: feature.devices,
                fullTitle: feature.title)
        }
    }

    /// The Guides tab: the seven plain rows, each from its shared feature's stable id.
    static func guides(from shared: [OCLearnHelpData.Feature],
                       status: (String, OCLearnHelpData.Feature) -> OCLearnHelpStatus) -> [OCLearnHelpFeature] {
        let byID = Dictionary(uniqueKeysWithValues: shared.map { ($0.id, $0) })
        return guideRows.compactMap { row in
            guard let feature = byID[row.featureID] else { return nil }
            let state = row.id == "worker"
                ? OCLearnHelpStatus(status: "", ready: false, action: String(localized: "Start"))
                : status(row.id, feature)
            return OCLearnHelpFeature(
                id: row.id, title: row.title, summary: feature.summary,
                status: state.status, ready: state.ready, actionLabel: state.action,
                steps: feature.steps?.flatMap(\.items) ?? [], ask: feature.ask, devices: feature.devices,
                fullTitle: feature.title)
        }
    }

    /// Delivery for the current server, or this build's own capability when
    /// Help is opened before a server is paired.
    static func alertDelivery(app: OpenCodeApplication) -> OCAlertDelivery {
        #if os(iOS)
        let build = OCAlertBuild.current
        guard build.canDeliverAlerts else { return .unavailable(.build) }
        if let api = app.server.api { return OCNotificationSummary.delivery(for: api) }
        if let api = app.workspace?.api { return OCNotificationSummary.delivery(for: api) }
        return .available
        #else
        return .available
        #endif
    }

    static func features(app: OpenCodeApplication, sockets: OCLearnRealState) -> [OCLearnHelpFeature] {
        let shared = OCLearnHelpData.load()
        return all(from: shared) { id, _ in
            lookup(id: id, app: app, sockets: sockets)
        }
    }

    static func guides(app: OpenCodeApplication, sockets: OCLearnRealState) -> [OCLearnHelpFeature] {
        let shared = OCLearnHelpData.load()
        return guides(from: shared) { rowID, feature in
            if rowID == "server" { return lookup(id: "computer", app: app, sockets: sockets) }
            return lookup(id: feature.id, app: app, sockets: sockets)
        }
    }

    private static func lookup(id: String, app: OpenCodeApplication,
                               sockets: OCLearnRealState) -> OCLearnHelpStatus {
        let connected = app.workspace?.isOnline == true && app.workspace?.api.scopeID == app.server.api?.scopeID
        return status(for: id, connected: connected, local: app.server.local, sockets: sockets,
                      delivery: alertDelivery(app: app))
    }

    private static func status(for id: String, connected: Bool, local: Bool, sockets: OCLearnRealState,
                               delivery: OCAlertDelivery) -> OCLearnHelpStatus {
        // Show only a state the app can actually check, and don't make
        // an explanation of a feature look like a missing installation.
        switch id {
        case "computer":
            if connected { return OCLearnHelpStatus(status: String(localized: "Connected"), ready: true, action: String(localized: "Review")) }
            return OCLearnHelpStatus(status: String(localized: "Not set up"), ready: false, action: String(localized: "Start"))
        case "pair-device":
            if local { return OCLearnHelpStatus(status: String(localized: "This Mac only"), ready: false, action: String(localized: "Start")) }
            return OCLearnHelpStatus(status: "", ready: false, action: String(localized: "Start"))
        case "provider-chatgpt", "provider-claude", "provider-apikey", "live-voice", "mac-access":
            return OCLearnHelpStatus(status: String(localized: "Check in Settings"), ready: false, action: String(localized: "Start"))
        case "start-mac":
            if local && connected { return OCLearnHelpStatus(status: String(localized: "Running on this Mac"), ready: true, action: String(localized: "Review")) }
            return OCLearnHelpStatus(status: "", ready: false, action: String(localized: "Start"))
        case "notifications":
            #if os(iOS)
            switch delivery {
            case .checking:
                return OCLearnHelpStatus(status: String(localized: "Checking…"), ready: false, action: "")
            case .unavailable(let reason):
                return OCLearnHelpStatus(status: OCAlertSetupCopy.unavailableSentence(reason), ready: false, action: "")
            case .available:
                if sockets.notificationsAllowed { return OCLearnHelpStatus(status: String(localized: "Allowed on this device"), ready: false, action: String(localized: "Check delivery")) }
                return OCLearnHelpStatus(status: String(localized: "Not allowed on this device"), ready: false, action: String(localized: "Start"))
            }
            #else
            return OCLearnHelpStatus(status: String(localized: "Check in Settings"), ready: false, action: String(localized: "Start"))
            #endif
        case "dictation":
            if sockets.microphoneAllowed { return OCLearnHelpStatus(status: String(localized: "Allowed on this device"), ready: true, action: String(localized: "Review")) }
            return OCLearnHelpStatus(status: String(localized: "Check in Settings"), ready: false, action: String(localized: "Start"))
        default:
            return OCLearnHelpStatus(status: "", ready: false, action: String(localized: "Start"))
        }
    }

    static func faq(from shared: [OCLearnHelpData.Feature] = OCLearnHelpData.load(),
                    delivery: OCAlertDelivery = .available) -> [OCLearnHelpFAQ] {
        let ids = Set(shared.map(\.id))
        return faqTopics.map { topic in
            let routed = ids.contains(topic.featureID) || OCLearnHelpRouter.destinations[topic.featureID] != nil
            let answer = topic.id == "alerts" ? (OCAlertSetupCopy.sentence(for: delivery) ?? topic.answer) : topic.answer
            return OCLearnHelpFAQ(id: topic.id, question: topic.question, answer: answer,
                                  featureID: routed ? topic.featureID : "")
        }
    }
}

/// Real device state the Help and guide screens may show.
struct OCLearnRealState: Equatable, Sendable {
    var notificationsAllowed = false
    var microphoneAllowed = false

    static func read() async -> OCLearnRealState {
        var state = OCLearnRealState()
        #if os(iOS)
        state.microphoneAllowed = AVAudioApplication.shared.recordPermission == .granted
        #else
        state.microphoneAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        #endif
        #if os(iOS)
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        state.notificationsAllowed = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
        #endif
        return state
    }
}

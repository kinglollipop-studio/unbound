#if DEBUG
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Development-only host for review screenshots of the Learn by doing screens
/// with sample data. Never included in a Release build.
struct OCLearnPreviewHost: View {
    static var isRequested: Bool { ProcessInfo.processInfo.environment["OC_LEARN_PREVIEW"] != nil }

    private var screen: String { ProcessInfo.processInfo.environment["OC_LEARN_PREVIEW"] ?? "start" }
    private var pairingDevice: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        "Mac"
        #endif
    }

    @State private var place = OCLearnPlace.lake
    @State private var draft = OCLearnPlace.lake.draft
    @State private var link = ""
    @State private var empty = ""
    @State private var people = 2
    @State private var checks = Set<Int>()

    var body: some View {
        content
            #if os(macOS)
            .task { await OCLearnMacSnapshot.captureIfRequested() }
            #endif
    }

    @ViewBuilder private var content: some View {
        switch screen {
        case "pair", "pair-link":
            OCLearnPairScreen(link: $link, deviceLabel: pairingDevice, canScan: true, busy: false, initiallyUsingLink: screen == "pair-link",
                              onScan: {}, onReview: {}, onNewServer: {}, onSample: {}, onLater: {}, onHelp: {})
        case "pair-mac":
            OCLearnPairScreen(link: $link, deviceLabel: "Mac", canScan: false, busy: false,
                              onScan: nil, onReview: {}, onNewServer: {}, onSample: {}, onLater: {}, onHelp: {})
        case "review":
            OCLearnPairReviewScreen(address: "https://fern.example.test", busy: false,
                                    onPair: {}, onChangeLink: {}, onLater: {}, onHelp: {})
        case "new-server", "new-server-spare", "new-server-rent":
            OCLearnNewServerScreen(initialOption: screen == "new-server-spare" ? "spare" : screen == "new-server-rent" ? "rent" : nil,
                                   onLater: {}, onBack: {}, onHelp: {})
        #if os(macOS)
        case "where":
            OCLearnWhereScreen(busy: false, onLocal: {}, onRemote: {}, onLater: {}, onHelp: {})
        #endif
        case "provider":
            OCLearnProviderScreen(
                connectedNote: String(localized: "Your computer is connected."),
                providers: [
                    .init(id: "openai", name: "ChatGPT", detail: "Sign in to use this provider", ready: false),
                    .init(id: "claude-agent", name: "Claude", detail: "Sign in to use this provider", ready: false),
                ],
                busy: false, checking: false,
                onChoose: { _ in }, onLocal: {}, onOther: {}, onLater: {}, onHelp: {})
        case "sample":
            OCLearnSampleChecklistScreen(place: place, people: $people, checks: checks,
                                         onToggle: { index in
                if checks.contains(index) { checks.remove(index) } else { checks.insert(index) }
            }, onChangePeople: { _ in }, onConnect: {}, onLater: {}, onHelp: {}, onMenu: {})
        case "goals":
            OCLearnGoalsScreen(
                items: OCLearnCatalog.goalOrder.map { id in
                    let guide = OCLearnCatalog.guide(id)
                    return .init(id: id, title: guide.title,
                                 detail: id == "worker" ? "Ready now. Uses the AI you connected." : guide.goalDetail,
                                 status: nil, selected: id == "worker")
                },
                startTitle: "Start guide", onToggle: { _ in }, onStart: {}, onLater: {}, onHelp: {})
        case "guide":
            let meta = OCLearnCatalog.guide("worker")
            let step = meta.steps[0]
            OCLearnGuideScreen(
                content: .init(id: meta.id, title: meta.title, stepIndex: 0, stepCount: meta.steps.count, checkedNote: nil,
                               copy: step.copy, actionTitle: step.actionTitle, note: place.draft, footnote: step.footnote),
                busy: false, onAction: {}, onSkip: {}, onHelp: {})
        case "done":
            let meta = OCLearnCatalog.guide("worker")
            OCLearnDoneScreen(observed: true, proof: meta.proof, missing: meta.missing,
                              primaryTitle: meta.doneTitle, onPrimary: {},
                              secondaryTitle: "Back to chat", onSecondary: {},
                              extraTitle: "Choose more features", onExtra: {}, onHelp: {})
        case "help":
            let shared = OCLearnHelpData.load()
            OCLearnHelpScreen(
                features: OCLearnHelpBuilder.all(from: shared, status: previewHelpStatus),
                guides: OCLearnHelpBuilder.guides(from: shared, status: previewHelpStatus),
                faq: OCLearnHelpBuilder.faq(from: shared),
                canResume: true, resumeLabel: "Your first reply",
                onAsk: {}, onResume: {}, onReplay: {}, onStart: { _ in }, onClose: {})
        default:
            OCLearnStartScreen(place: place, draft: $draft, onPlace: { picked in
                place = picked
                draft = picked.draft
            }, onSkip: {}, onLater: {}, onHelp: {}, onMenu: {}, onSend: {}, onTools: {}, onMic: {}, onVoice: {})
        }
    }

    private func previewHelpStatus(_ id: String, _ feature: OCLearnHelpData.Feature) -> OCLearnHelpStatus {
        switch id {
        case "server": .init(status: "Connected", ready: true, action: "Review")
        case "ai", "voice", "mac": .init(status: "Check in Settings", ready: false, action: "Start")
        case "alerts", "notifications": .init(status: "Not allowed on this device", ready: false, action: "Start")
        default: .init(status: "", ready: false, action: "Start")
        }
    }

}

#if os(macOS)
/// Saves the preview host's own window as a PNG when OC_LEARN_SNAPSHOT_PATH is
/// set, for Mac evidence when screen capture is unavailable over SSH.
@MainActor
private enum OCLearnMacSnapshot {
    static func captureIfRequested() async {
        guard let path = ProcessInfo.processInfo.environment["OC_LEARN_SNAPSHOT_PATH"], !path.isEmpty else { return }
        if let dark = ProcessInfo.processInfo.environment["OC_LEARN_SNAPSHOT_DARK"] {
            NSApp.appearance = NSAppearance(named: dark == "1" ? .darkAqua : .aqua)
        }
        try? await Task.sleep(for: .seconds(2))
        save(to: path)
        NSApp.terminate(nil)
    }

    static func save(to path: String) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) ?? NSApp.windows.first,
              let view = window.contentView else { return }
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        view.cacheDisplay(in: bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }
}
#endif
#endif

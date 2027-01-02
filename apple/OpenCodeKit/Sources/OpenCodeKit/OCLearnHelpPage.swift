import Foundation
import SwiftUI

enum OCLearnChat {
    /// Opens (or creates) the workspace's General chat, ready to send.
    @MainActor
    static func general(in workspace: OCWorkspace) async -> OCThread? {
        let roots = workspace.sessions.filter { $0.parentID == nil && $0.archivedAt == nil }
        if roots.isEmpty {
            _ = try? await workspace.create(title: "General", appearance: .init(icon: "house", color: "blue"))
        }
        let fresh = workspace.sessions.filter { $0.parentID == nil && $0.archivedAt == nil }
        guard let target = fresh.first(where: { $0.appearance.primary }) ?? fresh.first else { return nil }
        if workspace.thread?.id != target.id { await workspace.open(target.id) }
        guard let thread = workspace.thread, thread.id == target.id else { return nil }
        await thread.appear()
        return thread
    }

    /// Sends the question beside whatever the person was typing, never over it.
    @MainActor
    static func submit(_ question: String, to thread: OCThread) -> Bool {
        thread.submitTutorialMessage(question) != nil
    }

    /// Asking only works in a normal chat, never while setup is still
    /// running or during Replay. A paused tutorial may ask only once setup is
    /// no longer running, so a hidden sign-in setup never sends to nothing.
    @MainActor
    static func canAsk(hasWorkspace: Bool, visit: OCLearnVisit, setupRunning: Bool = false) -> Bool {
        guard hasWorkspace, !setupRunning else { return false }
        return visit.progress.finished || visit.progress.phase != .setup || visit.progress.paused
    }

    /// Sends the question as a normal message in General and shows the chat.
    @MainActor
    static func ask(_ question: String, in workspace: OCWorkspace, visit: OCLearnVisit,
                    app: OpenCodeApplication? = nil, room: OCWindowRoom? = nil) async -> Bool {
        guard canAsk(hasWorkspace: true, visit: visit, setupRunning: app?.server.isSettingUp ?? false),
              let thread = await general(in: workspace) else { return false }
        guard submit(question, to: thread) else { return false }
        if let app {
            app.cancelArtifactReturn()
            app.closeArtifact(in: room)
            app.releaseReaderChat(in: room)
            app.uncoverChat(in: room)
            app.tab = .chat
        }
        if visit.active, [.goals, .guide, .done].contains(visit.progress.phase) {
            visit.pause(label: String(localized: "Your chat"))
        }
        return true
    }
}

/// The sample page opened from Help, using the same saved ticks as the tutorial.
struct OCLearnHelpSamplePage: View {
    let visit: OCLearnVisit
    let onConnect: () -> Void
    let onClose: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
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
            onConnect: onConnect,
            onLater: onClose,
            onHelp: onClose,
            onMenu: onClose)
        .environment(\.duetPalette, palette)
    }
}

/// Help inside Settings, on every device. The same screen and the same shared
/// guide data as the tutorial's Help.
struct OCSettingsHelpPage: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let visit: OCLearnVisit
    let leave: () -> Void
    let onServer: () -> Void
    let onOpen: (OCLearnHelpDestination) -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.ocWindowRoom) private var room
    @State private var sockets = OCLearnRealState()
    @State private var ask = false
    @State private var question = ""
    @State private var pendingAsk: String?
    @State private var note: String?
    @State private var showsSample = false
    @State private var sampleConnectPending = false

    private var canAsk: Bool {
        OCLearnChat.canAsk(hasWorkspace: true, visit: visit, setupRunning: app.server.isSettingUp)
    }

    var body: some View {
        OCLearnHelpScreen(
            features: OCLearnHelpBuilder.features(app: app, sockets: sockets),
            guides: OCLearnHelpBuilder.guides(app: app, sockets: sockets),
            faq: OCLearnHelpBuilder.faq(delivery: OCLearnHelpBuilder.alertDelivery(app: app)),
            canResume: visit.canResume,
            resumeLabel: visit.resumeLabel,
            onAsk: {
                if canAsk {
                    question = ""
                    ask = true
                } else {
                    note = String(localized: "Finish setting up first, then ask in chat. Your draft is kept.")
                }
            },
            onResume: {
                visit.resume()
                leave()
            },
            onReplay: {
                visit.replay()
                leave()
            },
            onStart: { id in start(id) },
            onClose: nil)
        .task { sockets = await OCLearnRealState.read() }
        .alert(note ?? "", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) {
            Button("OK") {}
        }
        .sheet(isPresented: $ask, onDismiss: { runPendingAsk() }) {
            OCLearnAskSheet(question: $question) {
                let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
                pendingAsk = text.isEmpty ? nil : text
                ask = false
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

    private func sampleConnect() {
        sampleConnectPending = true
        showsSample = false
    }

    private func runPendingAsk() {
        guard let text = pendingAsk else { return }
        pendingAsk = nil
        Task {
            if await OCLearnChat.ask(text, in: workspace, visit: visit, app: app, room: room) {
                leave()
            } else {
                note = String(localized: "Couldn’t send your question. Another message is still sending. Try again in a moment.")
            }
        }
    }

    private func runPendingSampleConnect() {
        guard sampleConnectPending else { return }
        sampleConnectPending = false
        onServer()
    }

    private func start(_ id: String) {
        let destination = OCLearnHelpRouter.destination(for: id)
        if OCLearnHelpRouter.isSettingUp(visit: visit, app: app, connected: true) {
            if destination == .sample {
                showsSample = true
            } else {
                note = String(localized: "Finish setting up first, then open this from Help. Your draft is kept.")
            }
            return
        }
        switch destination {
        case .sample:
            showsSample = true
        case .guide(let guide):
            OCLearnHelpRouter.launchGuide(guide, visit: visit)
            leave()
        default:
            onOpen(destination)
        }
    }
}

/// A plain question box that sends to the real General chat.
struct OCLearnAskSheet: View {
    @Binding var question: String
    let onSend: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                OCLearnAuthorLine()
                Text("What can I help with?")
                    .font(.system(.title, weight: .semibold)).tracking(-0.6).foregroundStyle(palette.ink)
                Text("Ask about Unbound in any chat. It checks what’s ready and points you to the next step.")
                    .font(.body).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                OCLearnComposer(text: $question, onSend: onSend)
                Text("An answer uses your AI plan. Your plan may charge.")
                    .font(.footnote).foregroundStyle(palette.muted)
            }
            .padding(20).background(palette.background.ignoresSafeArea())
            .navigationTitle("Ask in chat")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
    }
}

/// Help opened from the tutorial's top bars. Uses the same shared data, screen
/// and router as Help inside Settings; the host opens the chosen destination
/// once this sheet has finished dismissing.
struct OCLearnHelpSheet: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace?
    let visit: OCLearnVisit
    let onOpen: (OCLearnHelpDestination) -> Void
    let onClose: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.ocWindowRoom) private var room
    @State private var sockets = OCLearnRealState()
    @State private var ask = false
    @State private var question = ""
    @State private var pendingAsk: String?
    @State private var note: String?

    private var canAsk: Bool {
        OCLearnChat.canAsk(hasWorkspace: workspace != nil, visit: visit,
                           setupRunning: app.server.isSettingUp)
    }

    var body: some View {
        OCLearnHelpScreen(
            features: OCLearnHelpBuilder.features(app: app, sockets: sockets),
            guides: OCLearnHelpBuilder.guides(app: app, sockets: sockets),
            faq: OCLearnHelpBuilder.faq(delivery: OCLearnHelpBuilder.alertDelivery(app: app)),
            canResume: visit.canResume,
            resumeLabel: visit.resumeLabel,
            onAsk: {
                if canAsk {
                    question = ""
                    ask = true
                } else if OCLearnHelpRouter.isSettingUp(visit: visit, app: app, connected: workspace != nil) {
                    note = String(localized: "Finish setting up first, then ask in chat. Your draft is kept.")
                } else {
                    note = String(localized: "Connect your computer before asking in chat. Your draft is kept.")
                }
            },
            onResume: {
                visit.resume()
                onClose()
            },
            onReplay: {
                visit.replay()
                onClose()
            },
            onStart: { id in start(id) },
            onClose: onClose)
        .task { sockets = await OCLearnRealState.read() }
        .alert(note ?? "", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) {
            Button("OK") {}
        }
        .sheet(isPresented: $ask, onDismiss: { runPendingAsk() }) {
            OCLearnAskSheet(question: $question) {
                let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
                pendingAsk = text.isEmpty ? nil : text
                ask = false
            }
            .environment(\.duetPalette, palette)
        }
    }

    private func runPendingAsk() {
        guard let text = pendingAsk else { return }
        pendingAsk = nil
        Task {
            if let workspace, await OCLearnChat.ask(text, in: workspace, visit: visit, app: app, room: room) {
                onClose()
            } else {
                note = String(localized: "Couldn’t send your question. Another message is still sending. Try again in a moment.")
            }
        }
    }

    private func start(_ id: String) {
        let destination = OCLearnHelpRouter.destination(for: id)
        if destination == .sample {
            onOpen(.sample)
            return
        }
        if OCLearnHelpRouter.isSettingUp(visit: visit, app: app, connected: workspace != nil) {
            note = String(localized: "Finish setting up first, then open this from Help. Your draft is kept.")
            return
        }
        guard workspace != nil else {
            note = String(localized: "Connect your computer first, then try this guide. Your draft is kept.")
            return
        }
        onOpen(destination)
    }
}

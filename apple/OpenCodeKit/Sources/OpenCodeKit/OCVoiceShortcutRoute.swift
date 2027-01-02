#if os(iOS)
import SwiftUI
import UIKit

/// Only the foreground App Intent submits a tap. No URL can start the microphone.
@Observable @MainActor
public final class OCVoiceShortcutLaunch {
    static let shared = OCVoiceShortcutLaunch()

    struct Request: Equatable {
        let id = UUID()
        let profile: String
        let expires = ContinuousClock.now + .seconds(15)
    }

    private(set) var pending: Request?

    public static func submit() {
        guard UIApplication.shared.applicationState != .background,
              let profile = OCServerSelection.voiceShortcutProfile else { return }
        shared.pending = Request(profile: profile)
    }

    func take(_ request: Request) -> Bool {
        guard pending == request else { return false }
        pending = nil
        return .now < request.expires
    }

    func cancel() { pending = nil }
}

@MainActor
struct OCVoiceShortcutRoute: ViewModifier {
    let app: OpenCodeApplication
    let sceneID: UUID
    @Environment(\.scenePhase) private var phase
    private let launch = OCVoiceShortcutLaunch.shared

    private struct Context: Equatable {
        let active: Bool
        let scope: UUID?
        let online: Bool
        let canOpen: Bool
    }

    @State private var handling: Task<Void, Never>?

    func body(content: Content) -> some View {
        let context = Context(active: phase == .active, scope: app.workspace?.api.scopeID,
                              online: app.workspace?.isOnline == true, canOpen: app.canOpenExternalDestination)
        content
            .onChange(of: launch.pending, initial: true) { _, _ in start(context) }
            .onChange(of: context) { _, next in
                if !next.active || !next.canOpen { handling?.cancel() }
                start(next)
            }
            .onChange(of: app.appInBackground) { _, background in
                if background { launch.cancel() }
            }
            .onDisappear { handling?.cancel() }
    }

    private func start(_ context: Context) {
        guard context.active, context.online, context.canOpen,
              let request = launch.pending, launch.take(request) else { return }
        handling?.cancel()
        handling = Task { await openVoice(request) }
    }

    private func openVoice(_ request: OCVoiceShortcutLaunch.Request) async {
        guard let workspace = app.workspace, workspace.profile == request.profile,
              app.server.api?.scopeID == workspace.api.scopeID, workspace.isOnline,
              app.canOpenExternalDestination, let makePeer = app.makeVoicePeer else { return }
        if workspace.voice?.hasMicrophone == true {
            guard app.prepareExternalNavigation(in: workspace) else { return }
            let room = app.windowRoom(in: sceneID)
            if let room { app.closeArtifact(in: room) }
            app.widgetChatRequest = .init(focus: nil, sceneID: room?.sceneID)
            app.openVoice(split: false, room: room)
            return
        }
        guard let navigation = workspace.navigationGeneration else { return }
        let tab = app.tab
        let choice = workspace.voiceSettings?.startIn(api: workspace.api).flatMap(OCVoiceShortcutChoice.init(rawValue:))
            ?? OCVoiceShortcutChoice.saved()
        guard let row = try? await OCVoiceShortcutHistory.shared.resolve(
            choice, profile: workspace.profile,
            everything: { try await OCServerPage.primaryHome(using: workspace.client) },
            fetch: { try await workspace.client.session($0) }
        ) else { return }
        guard !Task.isCancelled, ContinuousClock.now < request.expires,
              UIApplication.shared.applicationState == .active,
              app.workspace === workspace, app.server.api?.scopeID == workspace.api.scopeID,
              workspace.isOnline, workspace.voice?.hasMicrophone != true,
              workspace.navigationGeneration == navigation, app.tab == tab,
              app.prepareExternalNavigation(in: workspace) else { return }
        workspace.select(row, clearingUnread: false)
        guard let thread = workspace.thread, thread.id == row.id else { return }
        let room = app.windowRoom(in: sceneID)
        if let room { app.closeArtifact(in: room) }
        app.uncoverChat(in: room)
        app.widgetChatRequest = .init(focus: nil, sceneID: room?.sceneID)
        app.showLatest()
        workspace.startVoice(in: thread, makePeer: makePeer)
    }
}
#endif

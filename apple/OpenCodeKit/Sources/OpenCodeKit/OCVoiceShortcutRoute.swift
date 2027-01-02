import Foundation
import Observation
#if os(iOS)
import SwiftUI
import UIKit
#endif

/// Only the foreground App Intent submits a tap. No URL can start the microphone.
@Observable @MainActor
public final class OCVoiceShortcutLaunch {
    static let shared = OCVoiceShortcutLaunch()

    struct Request: Equatable {
        let id = UUID()
        let profile: String
        let expires = ContinuousClock.now + .seconds(15)
    }

    struct Connection: Equatable {
        let scope: UUID
        let epoch: UInt64
        let online: Bool
        let hasDirectory: Bool
        let liveCall: Bool

        var canOpen: Bool { online && (hasDirectory || liveCall) }
    }

    enum Result { case finished, awaitReconnect }

    private(set) var pending: Request?
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var attempted: Connection?

    #if os(iOS)
    public static func submit() {
        guard UIApplication.shared.applicationState != .background,
              let profile = OCServerSelection.voiceShortcutProfile else { return }
        shared.submit(profile: profile)
    }
    #endif

    func submit(profile: String) {
        cancel()
        pending = Request(profile: profile)
    }

    /// Keep the tap across sleep and transient connection errors, but do not
    /// open the microphone twice or retry a failed read on the same connection.
    @discardableResult
    func start(in connection: Connection, open: @escaping @MainActor (Request) async -> Result) -> Task<Void, Never>? {
        guard let request = pending else { return nil }
        guard .now < request.expires else { cancel(); return nil }
        guard connection.canOpen, attempted?.scope != connection.scope || attempted?.epoch != connection.epoch else { return nil }
        opening?.cancel()
        attempted = connection
        let job = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await open(request)
            guard let self, !Task.isCancelled, pending == request else { return }
            opening = nil
            if result == .finished { cancel() }
        }
        opening = job
        return job
    }

    /// If the owner opened a sheet during a lookup, it is the newer action.
    func abandonLookup() {
        if opening != nil { cancel() }
    }

    func cancel() {
        opening?.cancel()
        opening = nil
        attempted = nil
        pending = nil
    }
}

#if os(iOS)
@MainActor
struct OCVoiceShortcutRoute: ViewModifier {
    let app: OpenCodeApplication
    var room = OCWindowRoom()
    @Environment(\.scenePhase) private var phase
    private let launch = OCVoiceShortcutLaunch.shared

    private struct Context: Equatable {
        let active: Bool
        let canOpen: Bool
        let connection: OCVoiceShortcutLaunch.Connection?
    }

    func body(content: Content) -> some View {
        let connection = app.workspace.map { workspace in
            OCVoiceShortcutLaunch.Connection(
                scope: workspace.api.scopeID, epoch: workspace.connectionEpoch,
                online: workspace.isOnline, hasDirectory: workspace.hasDirectorySnapshot,
                liveCall: workspace.voice?.hasMicrophone == true)
        }
        let context = Context(active: phase == .active, canOpen: app.canOpenExternalDestination, connection: connection)
        content
            .onChange(of: launch.pending, initial: true) { _, _ in start(context) }
            .onChange(of: context) { _, next in
                if !next.canOpen { launch.abandonLookup() }
                start(next)
            }
            .onChange(of: app.appInBackground) { _, background in
                if background { launch.cancel() }
            }
    }

    private func start(_ context: Context) {
        guard context.active, context.canOpen, let connection = context.connection,
              let workspace = app.workspace, workspace.api.scopeID == app.server.api?.scopeID else { return }
        launch.start(in: connection) { request in
            await openVoice(request, on: connection)
        }
    }

    private func openVoice(_ request: OCVoiceShortcutLaunch.Request,
                           on connection: OCVoiceShortcutLaunch.Connection) async -> OCVoiceShortcutLaunch.Result {
        guard let workspace = app.workspace, workspace.profile == request.profile,
              app.server.api?.scopeID == workspace.api.scopeID, connection.scope == workspace.api.scopeID,
              !app.appInBackground, UIApplication.shared.applicationState == .active,
              app.canOpenExternalDestination, let makePeer = app.makeVoicePeer else { return .finished }
        if workspace.voice?.hasMicrophone == true {
            guard app.prepareExternalNavigation(in: workspace) else { return .finished }
            app.closeArtifact()
            app.widgetChatRequest = .init(focus: nil)
            app.openVoice(split: false)
            return .finished
        }
        guard workspace.isOnline, workspace.hasDirectorySnapshot, workspace.connectionEpoch == connection.epoch else { return .awaitReconnect }
        guard let navigation = workspace.navigationGeneration else { return .finished }
        // The explicit tap wins over an artifact or task being restored at launch.
        // That restore is not a newer navigation by the owner.
        app.cancelArtifactReturn()
        let tab = app.tab
        let choice = workspace.voiceSettings?.startIn(api: workspace.api).flatMap(OCVoiceShortcutChoice.init(rawValue:))
            ?? OCVoiceShortcutChoice.saved()
        func stillWanted() -> Bool {
            !Task.isCancelled && ContinuousClock.now < request.expires && !app.appInBackground
                && UIApplication.shared.applicationState == .active && app.canOpenExternalDestination
                && app.workspace === workspace && app.server.api?.scopeID == workspace.api.scopeID
                && workspace.navigationGeneration == navigation && app.tab == tab
        }

        let target: OCSession?
        do {
            target = try await OCAPI.$readTimeout.withValue(workspace.reconnectTimeout) {
                try await OCVoiceShortcutHistory.shared.resolve(
                    choice, profile: workspace.profile,
                    everything: { try await OCServerPage.primaryHome(using: workspace.client) },
                    fetch: { try await workspace.client.session($0) })
            }
        } catch {
            return stillWanted() ? .awaitReconnect : .finished
        }
        guard stillWanted(), workspace.voice?.hasMicrophone != true else { return .finished }
        guard workspace.isOnline, workspace.hasDirectorySnapshot,
              workspace.connectionEpoch == connection.epoch else { return .awaitReconnect }
        guard let target, app.prepareExternalNavigation(in: workspace) else { return .finished }
        workspace.select(target, clearingUnread: false)
        guard let thread = workspace.thread, thread.id == target.id else { return .finished }
        app.closeArtifact()
        app.uncoverChat(in: room)
        app.widgetChatRequest = .init(focus: nil)
        app.showLatest()
        workspace.startVoice(in: thread, makePeer: makePeer)
        return .finished
    }
}
#endif

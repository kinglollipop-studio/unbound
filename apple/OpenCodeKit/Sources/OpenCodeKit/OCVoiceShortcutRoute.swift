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
        let navigation: UInt64
        let expires = ContinuousClock.now + .seconds(15)
    }

    struct Connection: Equatable {
        let scope: UUID
        let epoch: UInt64
        let online: Bool
        let hasDirectory: Bool
        let liveCall: Bool

        var endingCall = false

        var canOpen: Bool { !endingCall && (liveCall || (online && hasDirectory)) }
    }

    enum Result { case finished, awaitReconnect, waitForReadiness }
    private struct Attempt: Equatable {
        let scope: UUID
        let epoch: UInt64
    }

    private(set) var pending: Request?
    @ObservationIgnored private var navigation: UInt64 = 0
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var attemptedCall: Attempt?
    @ObservationIgnored private var attemptedFolder: Attempt?

    func deferredArtifactRequest(for profile: String) -> Request? {
        guard let pending, pending.profile == profile, isCurrent(pending) else { return nil }
        return pending
    }

    func expire(_ request: Request) async {
        do { try await ContinuousClock().sleep(until: request.expires) }
        catch { return }
        if pending == request { cancel() }
    }

    /// Called by an accepted navigation action, never by layout or a snapshot.
    func userNavigated() {
        navigation &+= 1
        cancel()
    }

    func isCurrent(_ request: Request) -> Bool {
        pending == request && request.navigation == navigation && .now < request.expires
    }

    #if os(iOS)
    public static func submit() {
        guard UIApplication.shared.applicationState != .background,
              let profile = OCServerSelection.voiceShortcutProfile else { return }
        shared.submit(profile: profile)
    }
    #endif

    func submit(profile: String) {
        cancel()
        pending = Request(profile: profile, navigation: navigation)
    }

    /// Keep the tap across sleep and transient connection errors, but do not
    /// open the microphone twice or retry a failed read on the same connection.
    @discardableResult
    func start(in connection: Connection, open: @escaping @MainActor (Request) async -> Result) -> Task<Void, Never>? {
        guard let request = pending else { return nil }
        guard isCurrent(request) else { cancel(); return nil }
        guard connection.canOpen else { return nil }
        let attempt = Attempt(scope: connection.scope, epoch: connection.epoch)
        if connection.liveCall {
            guard attemptedCall != attempt else { return nil }
            attemptedCall = attempt
        } else {
            guard attemptedFolder != attempt else { return nil }
            attemptedFolder = attempt
        }
        opening?.cancel()
        let job = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await open(request)
            guard let self, !Task.isCancelled, isCurrent(request) else { return }
            opening = nil
            if result == .finished { cancel() }
            if result == .waitForReadiness {
                if connection.liveCall { attemptedCall = nil } else { attemptedFolder = nil }
            }
        }
        opening = job
        return job
    }

    func cancel() {
        opening?.cancel()
        opening = nil
        attemptedCall = nil
        attemptedFolder = nil
        pending = nil
    }
}

#if os(iOS)
@MainActor
struct OCVoiceShortcutRoute: ViewModifier {
    let app: OpenCodeApplication
    let sceneID: UUID
    @Environment(\.scenePhase) private var phase
    private var launch: OCVoiceShortcutLaunch { app.voiceShortcutLaunch }

    private struct Context: Equatable {
        let active: Bool
        let canOpen: Bool
        let navigating: Bool
        let connection: OCVoiceShortcutLaunch.Connection?
    }

    func body(content: Content) -> some View {
        let connection = app.workspace.map { workspace in
            OCVoiceShortcutLaunch.Connection(
                scope: workspace.api.scopeID, epoch: workspace.connectionEpoch,
                online: workspace.isOnline, hasDirectory: workspace.hasDirectorySnapshot,
                liveCall: workspace.voice?.isOn == true, endingCall: workspace.voice?.phase == .ending)
        }
        let context = Context(active: phase == .active, canOpen: app.canOpenExternalDestination,
                              navigating: app.workspace?.navigationGeneration == nil, connection: connection)
        let pending = launch.pending
        content
            .onChange(of: pending, initial: true) { _, _ in start(context) }
            .task(id: pending) {
                if let pending { await launch.expire(pending) }
            }
            .onChange(of: context) { _, next in start(next) }
            .onChange(of: app.appInBackground) { _, background in
                if background { launch.cancel() }
            }
    }

    private func start(_ context: Context) {
        guard context.active, context.canOpen, !context.navigating, let connection = context.connection,
              let workspace = app.workspace, workspace.api.scopeID == app.server.api?.scopeID,
              launch.pending?.profile == workspace.profile else { return }
        launch.start(in: connection) { request in
            await openVoice(request, on: connection)
        }
    }

    private func openVoice(_ request: OCVoiceShortcutLaunch.Request,
                           on connection: OCVoiceShortcutLaunch.Connection) async -> OCVoiceShortcutLaunch.Result {
        guard launch.isCurrent(request), let workspace = app.workspace, workspace.profile == request.profile,
              app.server.api?.scopeID == workspace.api.scopeID, connection.scope == workspace.api.scopeID else {
            return .finished
        }
        func canShow() -> Bool {
            !app.appInBackground && UIApplication.shared.applicationState == .active
                && app.canOpenExternalDestination && workspace.navigationGeneration != nil
        }
        guard canShow() else { return .waitForReadiness }
        func reopenCall() -> OCVoiceShortcutLaunch.Result {
            guard app.prepareExternalNavigation(in: workspace) else { return .finished }
            let room = app.windowRoom(in: sceneID)
            if let room {
                app.closeArtifact(in: room)
                app.releaseReaderChat(in: room)
            }
            app.widgetChatRequest = .init(focus: nil, sceneID: room?.sceneID)
            app.openVoice(split: false, room: room, choosing: false)
            return .finished
        }
        if workspace.voice?.isOn == true { return reopenCall() }
        if workspace.voice?.phase == .ending { return .waitForReadiness }
        // An attempt to reopen a call is not a directory lookup. A new
        // directory can become usable on this epoch after the call ends.
        guard !connection.liveCall, workspace.isOnline, workspace.hasDirectorySnapshot,
              workspace.connectionEpoch == connection.epoch else { return .awaitReconnect }
        guard let makePeer = app.makeVoicePeer else { return .finished }
        let choice = workspace.voiceSettings?.startIn(api: workspace.api).flatMap(OCVoiceShortcutChoice.init(rawValue:))
            ?? OCVoiceShortcutChoice.saved()
        func stillWanted() -> Bool {
            !Task.isCancelled && launch.isCurrent(request)
                && app.workspace === workspace && app.server.api?.scopeID == workspace.api.scopeID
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
            guard stillWanted() else { return .finished }
            return canShow() ? .awaitReconnect : .waitForReadiness
        }
        guard stillWanted() else { return .finished }
        guard canShow() else { return .waitForReadiness }
        if workspace.voice?.isOn == true { return reopenCall() }
        if workspace.voice?.phase == .ending { return .waitForReadiness }
        guard workspace.isOnline, workspace.hasDirectorySnapshot,
              workspace.connectionEpoch == connection.epoch else { return .awaitReconnect }
        guard let target, app.prepareExternalNavigation(in: workspace) else { return .finished }
        workspace.select(target, clearingUnread: false, choosing: false)
        guard let thread = workspace.thread, thread.id == target.id else { return .finished }
        let room = app.windowRoom(in: sceneID)
        if let room {
            app.closeArtifact(in: room)
            app.releaseReaderChat(in: room)
        }
        app.uncoverChat(in: room)
        app.widgetChatRequest = .init(focus: nil, sceneID: room?.sceneID)
        app.showLatest()
        workspace.startVoice(in: thread, makePeer: makePeer)
        return .finished
    }
}
#endif

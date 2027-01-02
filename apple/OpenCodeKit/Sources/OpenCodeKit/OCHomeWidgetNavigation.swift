#if os(iOS)
import SwiftUI
import UIKit

struct OCHomeWidgetLaunch {
    let route: OCHomeWidgetRoute
    let id = UUID()
    let expires = ContinuousClock.now + .seconds(15)
}

/// These are normal app destinations, not actions carried out by the extension.
@MainActor
struct OCHomeWidgetNavigation: ViewModifier {
    let app: OpenCodeApplication
    @Binding var launch: OCHomeWidgetLaunch?
    let sceneID: UUID
    @Environment(\.scenePhase) private var phase
    private var widgets: OCHomeWidgets { .shared }

    private struct Connection: Equatable {
        let profile: String?
        let opening: Bool
    }

    private struct Request: Equatable {
        let id: UUID?
        let scope: UUID?
        let active: Bool
        let online: Bool
        let opening: Bool
        let hasConversation: Bool
        let canOpen: Bool
    }

    func body(content: Content) -> some View {
        if OCCompanionFeatures.included {
            routing(content.modifier(OCVoiceShortcutRoute(app: app, sceneID: sceneID)))
        } else {
            content
        }
    }

    private func routing(_ content: some View) -> some View {
        let connection = Connection(profile: app.server.selectedKey, opening: app.server.opening)
        let workspace = app.workspace
        return content
            .onChange(of: connection, initial: true) { _, current in
                guard current.profile != nil || !current.opening else { return }
                widgets.selectProfile(current.profile)
            }
            .onChange(of: widgets.revision) { _, _ in
                if widgets.enabled { app.workspace?.reloadTasks() }
            }
            .task(id: Request(id: launch?.id, scope: workspace?.api.scopeID, active: phase == .active,
                              online: workspace?.isOnline == true, opening: workspace?.checking ?? connection.opening,
                              hasConversation: workspace?.thread != nil, canOpen: app.canOpenExternalDestination)) {
                await navigate()
            }
            .onChange(of: phase) { _, phase in
                if phase == .background { launch = nil }
            }
    }

    private func navigate() async {
        guard let pending = launch, phase == .active, app.canOpenExternalDestination else { return }
        guard let workspace = app.workspace else {
            if !app.server.opening { launch = nil }
            return
        }
        guard workspace.api.scopeID == app.server.api?.scopeID else { return }
        let route = pending.route
        if route.action != .launcher, !workspace.isOnline { return }
        if workspace.thread == nil, workspace.checking { return }
        defer { if !Task.isCancelled, launch?.id == pending.id { launch = nil } }
        guard !Task.isCancelled, ContinuousClock.now < pending.expires else { return }

        switch route.action {
        case .launcher:
            if app.prepareExternalNavigation(in: workspace) { app.settings() }
        case .project, .message, .dictation:
            guard widgets.enabled, route.matches(widgets.revision),
                  let favorite = widgets.favoriteID(in: workspace.profile) else {
                if app.prepareExternalNavigation(in: workspace) { app.settings() }
                return
            }
            guard workspace.isOnline, let navigation = workspace.navigationGeneration else { return }
            guard let row = try? await workspace.client.session(favorite), row.id == favorite, OCHomeWidgets.mayOpen(row),
                  !Task.isCancelled, launch?.id == pending.id, app.workspace === workspace,
                  ContinuousClock.now < pending.expires,
                  app.server.api?.scopeID == workspace.api.scopeID, workspace.isOnline, workspace.navigationGeneration == navigation,
                  widgets.enabled, route.matches(widgets.revision),
                  app.prepareExternalNavigation(in: workspace) else { return }
            let room = app.windowRoom(in: sceneID)
            makeRoom(in: workspace, room: room)
            app.openSearchResult(row, in: workspace, room: room)
            app.showLatest()
            app.widgetChatRequest = .init(focus: route.action == .message ? favorite : nil)
        case .needs, .activity:
            let current = workspace.boardThread?.session
            guard let destination = (workspace.taskDirectory?.channels ?? workspace.sessions).first(where: {
                $0.appearance.primary && $0.archivedAt == nil
            }) ?? current.flatMap({ $0.isSidebarRoot && $0.archivedAt == nil ? $0 : nil }),
                  app.prepareExternalNavigation(in: workspace) else { return }
            let room = app.windowRoom(in: sceneID)
            makeRoom(in: workspace, room: room)
            workspace.select(destination, clearingUnread: false, choosing: false)
            app.widgetChatRequest = .init(focus: nil)
            if route.action == .needs {
                app.showLatest()
                app.widgetNeedsChannel = destination.id
            } else {
                app.openTasks(fromActivityWidget: true, room: room)
            }
        }
    }

    private func makeRoom(in workspace: OCWorkspace, room: OCWindowRoom?) {
        workspace.typing = nil
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if let room {
            app.hidePane(in: room)
            app.closeArtifact()
        }
    }
}
#endif

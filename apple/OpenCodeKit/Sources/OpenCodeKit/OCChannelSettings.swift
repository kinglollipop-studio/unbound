import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Settings that belong to one project, channel or task.
struct OCChannelSettings: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let thread: OCThread
    @State private var tab: Tab
    @State private var facts = OCProjectFacts()
    @State private var error: String?
    @State private var saving = false
    @State private var question: Question?
    @State private var showsFiles = false
    @State private var drivePicker: OCDriveFolderChoice?
    /// Counts the pages that were open on top, whose values may have changed.
    @State private var closed = 0
    @State private var quietPage = OCQuietPage()
    @State private var colorReturn = ColorReturn()
    @State private var wash: OCChannelColorWash?
    @State private var modelPreferences: OCModelPreferences?
    @State private var modelPreferencesReadAt = 0
    @State private var completedModelRead: OCCatalogRead<ModelRead>?
    @State private var modelReadError = false
    @State private var modelRetry = 0
    @State private var projectFallbacks = OCProjectFallbacks()
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?

    init(app: OpenCodeApplication, workspace: OCWorkspace, thread: OCThread, initialTab: Tab = .general) {
        self.app = app
        self.workspace = workspace
        self.thread = thread
        _tab = State(initialValue: initialTab)
    }

    enum Tab: CaseIterable {
        case general, notifications, usage

        var title: String {
            switch self {
            case .general: String(localized: "General")
            case .notifications: String(localized: "Notifications")
            case .usage: String(localized: "Usage")
            }
        }
    }

    private enum Question { case archive, delete }

    private final class ColorReturn { var receipt = OCColorWashReceipt() }

    private struct Reading: Hashable {
        let active: Bool
        let closed: Int
    }

    private struct ModelRead: Equatable {
        let server: UUID
        let directory: String
        let closed: Int
        let retry: Int
    }

    private var api: OCAPI { workspace.api }
    private var session: OCSession { thread.session }
    private var drive: OCGoogleDrive { .init(api: api, directory: thread.directory) }
    private var isTask: Bool { session.parentID != nil }
    private var isMain: Bool { session.appearance.primary }
    private var noun: String { isTask ? "task" : session.appearance.project == true ? "project" : "channel" }
    private var showsProjectModels: Bool { tab == .general && !isTask }
    private var projectBackup: OCModelSettings.ProjectBackup {
        .init(scope: .init(server: api.scopeID, directory: thread.directory, session: session.id), store: projectFallbacks)
    }
    private var modelRead: OCCatalogRead<ModelRead>? {
        guard showsProjectModels, phase == .active, workspace.isOnline, catalogs?.reloading != true else { return nil }
        return OCCatalogRead(scope: ModelRead(server: api.scopeID, directory: thread.directory, closed: closed, retry: modelRetry),
                             revision: catalogs?.revision(
            .models, in: thread.directory, including: modelPreferences?.main?.directory
        ))
    }

    var body: some View {
        let anchorReady = !showsProjectModels || readyModels != nil || modelReadError || !workspace.isOnline
        OCSettingsScroll(title: session.settingsTitle, anchorReady: anchorReady) {
            identity
            // OpenCode keeps one notification choice for a channel and its tasks.
            OCSettingsSegments(title: String(localized: "Settings section"), options: isTask ? [.general, .usage] : Tab.allCases,
                               label: \.title, selection: $tab, fillsWidth: true)
            if let error { OCSettingsProblem(text: error) }
            switch tab {
            case .general: general
            case .notifications: OCChannelNotifications(api: api, sessionID: session.id, noun: noun)
            case .usage: OCChannelUsage(app: app, workspace: workspace, thread: thread)
            }
        }
        .disabled(saving)
        .ocProjectDoneToolbar(disabled: saving)
        .environment(\.ocQuietPage, quietPage)
        .onScrollPhaseChange { _, phase in quietPage.scrolled(phase) }
        .onAppear {
            let color = session.appearance.color
            if let previous = colorReturn.receipt.take(visible: color) {
                wash = OCChannelColorWash(from: previous, to: color, mark: OCQuietMark())
            }
        }
        .ocPage($drivePicker, onClose: { closed += 1 }) { choice in
            OCDriveFolderPage(choice: choice, checkConnection: {
                await facts.readDrive(api, thread: thread)
                if !Task.isCancelled, facts.drive == nil { drivePicker = nil }
            }) {
                // A read started before the save can still return the old folder.
                facts.invalidateDriveRead()
                drivePicker = nil
            }
        }
        .task(id: Reading(active: phase == .active && workspace.isOnline, closed: closed)) {
            if phase == .active, workspace.isOnline { await facts.read(api, thread: thread) }
        }
        .task(id: modelRead) { [modelRead] in
            guard let modelRead else { return }
            let readAt = OCModelSettingsSaveQueue.readStamp()
            modelReadError = false
            do {
                let preferences = try await OCModelClient(api: api).projectPreferences(directory: modelRead.scope.directory)
                if !Task.isCancelled {
                    modelPreferences = preferences
                    modelPreferencesReadAt = readAt
                    completedModelRead = modelRead
                }
            } catch {
                if !Task.isCancelled { modelReadError = true }
            }
        }
        .task(id: modelRead) {
            guard modelRead != nil else { return }
            let backup = projectBackup
            await backup.store.load(backup.scope, using: api, refresh: true)
        }
        .onChange(of: facts.drive) { _, place in if place == nil { drivePicker = nil } }
        .confirmationDialog(question == .delete ? "Delete \(session.sidebarTitle)?" : "Archive this \(noun)?",
                            isPresented: Binding { question != nil } set: { if !$0 { question = nil } },
                            titleVisibility: .visible, presenting: question) { asked in
            switch asked {
            case .archive: Button("Archive", role: .destructive, action: archive)
            case .delete: Button("Delete", role: .destructive, action: delete).accessibilityIdentifier("channel.settings.delete.confirm")
            }
        } message: { asked in
            switch asked {
            case .archive: Text("It moves to Archived conversations. You can restore it from there.")
            case .delete: Text("The conversation and all its tasks are gone for good. Files and repositories stay.")
            }
        }
    }

    // MARK: The name

    @ViewBuilder private var identity: some View {
        if isMain {
            look { UnboundEmblemMedallion(size: 56, isWorking: thread.working) }
        } else {
            OCPageLink {
                OCEditChannelDesign(workspace: workspace, session: session) { previous, saved in
                    colorReturn.receipt.saved(from: previous, to: saved)
                }
            } label: {
                look {
                    let icon = session.settingsBadgeIcon
                    let color = session.appearance.color
                    ChannelBadge(icon: icon, color: color, size: 56)
                        .ocQuietIcon(wash?.to == color ? wash?.mark : nil) { layer, environment in
                            wash?.draw(in: layer, icon: icon, palette: palette, environment: environment)
                        }
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint(isTask ? "Changes the name" : "Changes the name and icon")
            .accessibilityIdentifier("channel.settings.design")
        }
    }

    private func look(@ViewBuilder icon: () -> some View) -> some View {
        VStack(spacing: 6) {
            icon().accessibilityHidden(true)
            Text(verbatim: session.sidebarTitle)
                .font(.title3.weight(.semibold)).foregroundStyle(palette.ink)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    // MARK: General

    @ViewBuilder private var general: some View {
        OCSessionModelPicker(api: api, thread: thread, onChange: { [weak workspace] in workspace?.acceptSession($0) },
                             online: workspace.isOnline, projectSettings: isTask ? nil : .init(
                                defaults: readyModels, coordinatorDefaults: coordinatorModels, coordinatorReadAt: modelPreferencesReadAt,
                                availability: modelAvailability, failed: modelReadError,
                                backup: projectBackup,
                                closed: { closed += 1 }, retry: retryModelSettings
                             ))
        if !isTask { workerModels }
        if let choice = thread.messageDeletions.recovery {
            OCSettingsGroup {
                action("Restore deleted message", icon: "arrow.uturn.backward", id: "restoreMessage") {
                    Task { await thread.restoreMessage(choice) }
                }
                .disabled(thread.messageDeletions.writing || !thread.connected)
            }
        }
        OCSettingsGroup {
            link(.instructions, "Instructions", icon: "text.alignleft", note: facts.instructions)
            link(.goal, "Goal", icon: "target", value: facts.goal)
            link(.schedules, "Schedules", icon: "calendar", value: facts.schedules)
        }
        filesAndRepositories
        OCSettingsGroup {
            if !isTask {
                page(String(localized: "Other models"), icon: "cpu", id: "models") {
                    OCModelSettings(api: api, directory: thread.directory, forProject: true, projectSection: .other,
                                    projectTitle: session.sidebarTitle, projectBackup: projectBackup)
                }
            }
            link(.permissions, "Permissions", icon: "hand.raised")
            page(String(localized: "Advanced"), icon: "slider.horizontal.3", id: "advanced") {
                OCChannelAdvanced(app: app, workspace: workspace, thread: thread)
            }
        }
        if !isMain { actions }
    }

    private var modelAvailability: String {
        if !workspace.isOnline { return String(localized: "Offline") }
        if modelReadError { return String(localized: "Unavailable") }
        return String(localized: "Checking…")
    }

    private var readyModels: OCModelPreferences? {
        guard !modelReadError, completedModelRead == modelRead else { return nil }
        return lastModels
    }

    private var lastModels: OCModelPreferences? {
        guard workspace.isOnline, catalogs?.reloading != true, completedModelRead?.scope.server == api.scopeID,
              modelPreferences?.file.directory == thread.directory else { return nil }
        return modelPreferences
    }

    private var coordinatorModels: OCModelPreferences? {
        if let readyModels { return readyModels }
        // Returning from a save begins a native reread. Keep the verified choice visible meanwhile.
        guard let lastModels, let queue = catalogs?.modelSettingsSaves.queue(file: lastModels.file),
              queue.verifiedProjectModel(in: lastModels, readAt: modelPreferencesReadAt) != nil
                || queue.verifiedProjectAgent(in: lastModels, readAt: modelPreferencesReadAt) != nil
                || queue.projectModelProblem != nil else { return nil }
        return lastModels
    }

    private func retryModelSettings() {
        if workspace.isOnline {
            modelRetry += 1
        } else {
            Task {
                await workspace.synchronize(chat: thread)
                modelRetry += 1
            }
        }
    }

    @ViewBuilder private var workerModels: some View {
        if let preferences = readyModels {
            let workers = preferences.projectWorkerChoices
            if !workers.isEmpty {
                OCSettingsGroup(String(localized: "Workers")) {
                    ForEach(workers) { model in
                        let agent = preferences.global.agents.first { $0.id == model.id }
                        let primary = agent.flatMap(preferences.agentModel)
                        let backup = projectFallbacks.settings(in: projectBackup.scope)?
                            .projectSummary(model.id, primary: primary, catalog: preferences.global)
                        page(model.title, id: "model." + model.id, value: model.value,
                             next: backup?.next, warning: backup?.warning) {
                            OCModelSettings(api: api, directory: thread.directory, forProject: true, only: model.id,
                                            projectTitle: session.sidebarTitle, projectBackup: projectBackup)
                        }
                        .accessibilityLabel(model.title)
                        .accessibilityValue([model.value, backup?.next, backup?.warning].compactMap { $0 }.joined(separator: ", "))
                        .id("channel.settings.model." + model.id)
                    }
                }
            }
        } else {
            OCSettingsGroup(String(localized: "Workers")) {
                ForEach(OCModelCatalog.builtInWorkerIDs, id: \.self) { id in
                    OCSettingsLine(title: OCModelAgent.displayTitle(for: id), value: modelAvailability, indicator: nil)
                }
            }
        }
    }

    private var filesAndRepositories: some View {
        OCSettingsGroup(isTask ? String(localized: "Files") : String(localized: "Files & repositories")) {
            if !isTask, workspace.home != nil {
                let count = readyModels.flatMap { try? OCProjectRepositories.rows(in: $0.file.document).count }
                link(.repositories, "Repositories", icon: "book.closed", value: count?.formatted())
            }
            files
            if let place = facts.drive {
                Button {
                    drivePicker = .init(drive: drive, owner: session.id, current: place.folder,
                                        at: .init(id: OCGoogleDrive.main, name: String(localized: "Main folder")))
                } label: {
                    OCDriveFolderLine(title: String(localized: "Google Drive folder"), icon: "externaldrive", place: place,
                                      unmade: String(localized: "Made when needed"))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("channel.settings.drive")
                .id("channel.settings.drive")
            }
            link(.changes, "File changes", icon: "plus.forwardslash.minus", value: facts.changes)
        }
    }

    // Files opens over this page, so closing it comes back here.
    private var files: some View {
        Button { showsFiles = true } label: { OCSettingsLine(title: String(localized: "Files"), icon: "folder") }
            .buttonStyle(.plain)
            .accessibilityIdentifier("channel.settings.files")
            .id("channel.settings.files")
            .ocHoldsLayout(while: showsFiles)
            .sheet(isPresented: $showsFiles) {
                OCFiles(api: api, directory: thread.directory, sessionID: thread.id, projectTitle: session.sidebarTitle)
                    #if os(macOS)
                    .frame(minWidth: 580, idealWidth: 830, minHeight: 520, idealHeight: 685)
                    #endif
            }
    }

    private var actions: some View {
        OCSettingsGroup {
            if session.archivedAt == nil {
                if session.isSidebarRoot {
                    let pinned = session.appearance.pinned
                    action(pinned ? "Unpin" : "Pin to top", icon: pinned ? "pin.slash" : "pin", id: "pin", perform: togglePin)
                }
                action("Archive", icon: "archivebox", id: "archive") { question = .archive }
            }
            if !isTask { action("Delete conversation", icon: "trash", id: "delete", destructive: true) { question = .delete } }
        }
    }

    private func action(_ title: LocalizedStringResource, icon: String, id: String, destructive: Bool = false,
                        perform: @escaping () -> Void) -> some View {
        Button(role: destructive ? .destructive : nil, action: perform) {
            OCSettingsLine(title: String(localized: title), icon: icon, indicator: nil, destructive: destructive)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("channel.settings." + id)
    }

    private func link(_ route: OCProjectRoute, _ title: LocalizedStringResource, icon: String, note: String? = nil,
                      value: String? = nil) -> some View {
        page(String(localized: title), icon: icon, id: route.rawValue, note: note, value: value) {
            OCProjectPage(app: app, workspace: workspace, thread: thread, route: route)
        }
    }

    private func page<Destination: View>(_ title: String, icon: String? = nil, id: String, note: String? = nil, value: String? = nil,
                                         next: String? = nil, warning: String? = nil,
                                         @ViewBuilder destination: () -> Destination) -> some View {
        OCPageLink {
            destination().ocEscapeGoesBack().onDisappear { closed += 1 }
        } label: { OCSettingsLine(title: title, icon: icon, note: note, value: value, next: next, warning: warning) }
            .buttonStyle(.plain)
            .accessibilityIdentifier("channel.settings." + id)
    }

    // MARK: Changes

    private func togglePin() {
        change { try await workspace.style(session, as: session.appearance.togglingPin(among: workspace.sessions.map(\.appearance))) }
    }

    private func archive() {
        change {
            try await workspace.update(session, fields: ["archived": true])
            app.dismissPanel()
        }
    }

    private func delete() {
        change {
            try await workspace.delete(session)
            app.dismissPanel()
        }
    }

    private func change(_ work: @escaping () async throws -> Void) {
        guard !saving else { return }
        saving = true
        error = nil
        Task {
            defer { saving = false }
            do { try await work() } catch { self.error = OCServerSelection.explain(error) }
        }
    }
}

/// A few short choices, with a native menu when the complete labels won't fit.
struct OCSettingsSegments<Option: Hashable>: View {
    let title: String
    let options: [Option]
    let label: (Option) -> String
    @Binding var selection: Option
    var fillsWidth = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            menu
        } else {
            ViewThatFits(in: .horizontal) {
                ZStack {
                    // Some segmented controls report a smaller size by truncating their labels.
                    HStack(spacing: 0) {
                        ForEach(options, id: \.self) { option in
                            Text(verbatim: label(option)).font(.callout).padding(.horizontal, 10)
                        }
                    }
                    .fixedSize().hidden().accessibilityHidden(true)
                    segmented
                }
                .frame(maxWidth: .infinity)
                menu
            }
        }
    }

    @ViewBuilder private var segmented: some View {
        #if os(macOS)
        if fillsWidth {
            OCFullWidthMacTabs(title: title, labels: options.map(label), selected: options.firstIndex(of: selection)) { index in
                guard options.indices.contains(index) else { return }
                selection = options[index]
            }
        } else {
            picker.pickerStyle(.segmented)
        }
        #else
        picker.pickerStyle(.segmented)
        #endif
    }

    private var menu: some View {
        picker.pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var picker: some View {
        Picker(selection: $selection) {
            ForEach(options, id: \.self) { option in
                Text(verbatim: label(option)).tag(option)
            }
        } label: { Text(verbatim: title) }
        .labelsHidden()
        .tint(palette.accentInk)
    }
}

#if os(macOS)
/// A SwiftUI segmented picker keeps its intrinsic width on macOS. The native control can fill its row.
private struct OCFullWidthMacTabs: NSViewRepresentable {
    let title: String
    let labels: [String]
    let selected: Int?
    let select: (Int) -> Void
    @Environment(\.isEnabled) private var enabled

    final class Coordinator: NSObject {
        var select: ((Int) -> Void)?
        @objc func selected(_ sender: NSSegmentedControl) { select?(sender.selectedSegment) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: labels, trackingMode: .selectOne,
                                         target: context.coordinator, action: #selector(Coordinator.selected(_:)))
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(title)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.select = select
        control.segmentCount = labels.count
        for (index, label) in labels.enumerated() where control.label(forSegment: index) != label {
            control.setLabel(label, forSegment: index)
        }
        control.selectedSegment = selected ?? -1
        control.isEnabled = enabled
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        let fit = nsView.fittingSize
        return CGSize(width: proposal.width ?? fit.width, height: fit.height)
    }
}
#endif

extension EnvironmentValues {
    /// The standalone project panel provides this; a project opened inside Settings keeps its own navigation.
    @Entry var ocProjectSettingsPanel: OpenCodeApplication?
}

extension View {
    func ocProjectDoneToolbar(disabled: Bool) -> some View {
        modifier(OCProjectDoneToolbar(disabled: disabled))
    }
}

private struct OCProjectDoneToolbar: ViewModifier {
    let disabled: Bool
    @Environment(\.ocProjectSettingsPanel) private var app

    func body(content: Content) -> some View {
        content.toolbar {
            if let app {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { app.dismissPanel() }.disabled(disabled)
                        .accessibilityIdentifier("channel.settings.done")
                }
            }
        }
    }
}

extension OCModelReference {
    /// On project and chat settings, tell the model's own name apart from the chosen effort.
    func projectSettingsName(in catalog: OCModelCatalog?) -> String {
        let name = catalog?.displayName(self) ?? title
        if let variant { return name + " · " + OCEffort.title(variant) }
        if catalog?.option(self)?.variants.isEmpty == false { return name + " · " + String(localized: "Default") }
        return name
    }
}

/// The values beside a project's rows. A value that can't be read stays blank, and its page explains why.
@MainActor @Observable
final class OCProjectFacts {
    private(set) var instructions: String?
    private(set) var goal: String?
    private(set) var schedules: String?
    private(set) var changes: String?
    /// Nil without Google Drive. A task saves to its project's folder.
    private(set) var drive: OCGoogleDrive.Place?
    @ObservationIgnored private var driveScope: DriveScope?
    @ObservationIgnored private var driveRead: Task<Void, Never>?

    private struct DriveScope: Equatable, Sendable {
        let api: UUID
        let thread: String
        let directory: String
    }

    func read(_ api: OCAPI, thread: OCThread) async {
        let id = thread.id
        let editor = OCGoalEditorState(api: api, sessionID: id, directory: thread.directory)
        async let text = OCInstructionLayer.read(api, project: thread.directory)
        async let list = try? await OCScheduleItem.read(api, sessionID: id)
        async let diff = try? await api.get("/api/session/\(OCAPI.segment(id))/diff")
        async let google: Void = readDrive(api, thread: thread)
        await editor.refresh()
        let (layer, items, files, _) = await (text, list, diff, google)
        guard !Task.isCancelled else { return }
        if case .text(let words) = layer { instructions = OCInstructionLayer.summary(of: words) }
        goal = editor.goal?.status.label ?? (editor.loaded && editor.errorMessage == nil ? String(localized: "None") : nil)
        schedules = items.flatMap { $0.isEmpty ? nil : $0.count.formatted() }
        changes = files.flatMap { try? OCDiffEngine.parse($0) }.flatMap { $0.isEmpty ? nil : $0.count.formatted() }
    }

    func readDrive(_ api: OCAPI, thread: OCThread) async {
        guard !Task.isCancelled else { return }
        let scope = thread.session.isSidebarRoot ? DriveScope(api: api.scopeID, thread: thread.id, directory: thread.directory) : nil
        if driveScope != scope {
            invalidateDriveRead()
            driveScope = scope
            drive = nil
        }
        guard let scope else { return }
        if let driveRead {
            await driveRead.value
            return
        }
        let google = OCGoogleDrive(api: api, directory: scope.directory)
        let previous = drive
        // Either page can stop waiting while the other still needs the result.
        let read = Task { [weak self] in
            let place = await google.refreshedPlace(of: scope.thread, previous: previous)
            guard let self, !Task.isCancelled else { return }
            self.drive = place
            self.driveRead = nil
        }
        driveRead = read
        await read.value
    }

    func invalidateDriveRead() {
        driveRead?.cancel()
        driveRead = nil
    }

}

/// The model one agent of a project uses.
struct OCProjectModelChoice: Identifiable, Equatable, Sendable {
    /// The agent's.
    let id: String
    let title: String
    let value: String
}

extension OCModelPreferences {
    var projectWorkerChoices: [OCProjectModelChoice] {
        global.projectWorkers(excluding: projectAgent?.id).map { agent in
            .init(id: agent.id, title: agent.displayTitle,
                  value: agentModel(agent).map { $0.projectSettingsName(in: global) } ?? String(localized: "Same as chat"))
        }
    }
}

extension OCInstructionLayer {
    /// The first words without Markdown marks, for the row that opens the instructions.
    static func summary(of text: String) -> String? {
        let line = text.split(whereSeparator: \.isNewline).lazy
            .map { $0.replacing("**", with: "").drop { "#*->".contains($0) || $0.isWhitespace } }
            .first { !$0.isEmpty }
        guard let line else { return nil }
        return line.count > 90 ? line.prefix(90).trimmingCharacters(in: .whitespaces) + "…" : String(line)
    }
}

/// One of the project's pages, opened from its settings or from a search in Settings.
struct OCProjectPage: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let thread: OCThread
    let route: OCProjectRoute
    var anchor: String?
    @State private var projectFallbacks = OCProjectFallbacks()
    @Environment(\.duetPalette) private var palette
    private var api: OCAPI { workspace.api }
    func isCurrent(serverScope: UUID?) -> Bool { serverScope == api.scopeID && app.panelThread === thread }

    var body: some View {
        switch route {
        case .channel: OCChannelSettings(app: app, workspace: workspace, thread: thread)
        case .models: OCModelSettings(api: api, directory: thread.directory, forProject: true, projectSection: .other,
                                     projectTitle: thread.session.sidebarTitle,
                                     projectBackup: thread.session.parentID == nil
                                        ? .init(scope: .init(server: api.scopeID, directory: thread.directory, session: thread.id),
                                                store: projectFallbacks) : nil)
        case .goal:
            Form {
                Section { OCGoalEditor(api: api, sessionID: thread.id, directory: thread.directory) }
            }
            .ocForm()
            .navigationTitle("Goal")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        case .schedules: OCSchedules(api: api, session: thread.session, changed: workspace.reloadTaskSchedules)
        case .usage: OCChannelSettings(app: app, workspace: workspace, thread: thread, initialTab: .usage)
        case .context: OCSessionUsage(api: api, session: thread.session)
        case .notifications: OCChannelSettings(app: app, workspace: workspace, thread: thread, initialTab: .notifications)
        case .activity: OCConversationActivity(workspace: workspace, thread: thread)
            .ocProjectDoneToolbar(disabled: false)
        case .changes:
            OCSessionChanges(api: api, sessionID: thread.id)
                .background(palette.background)
                .navigationTitle("File changes")
                .ocProjectDoneToolbar(disabled: false)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
        case .permissions: OCPermissionsPage(workspace: workspace, project: thread.session)
        case .instructions:
            OCInstructionsPage(api: api, session: thread.session, directory: thread.directory) {
                isCurrent(serverScope: app.server.api?.scopeID)
            }
        case .coordinator:
            OCEntryEditor(api: api, sessionID: thread.id) {
                isCurrent(serverScope: app.server.api?.scopeID)
            }
        case .configuration: OCChannelAdvanced(app: app, workspace: workspace, thread: thread, initialKey: anchor)
        case .repositories:
            if let home = workspace.home { OCRepositories(api: api, directory: thread.directory, home: home) }
        }
    }
}

/// What a project rarely needs.
private struct OCChannelAdvanced: View {
    @Environment(\.ocWindowRoom) private var room
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let thread: OCThread
    var initialKey: String?
    @State private var compacting = false
    @State private var copied = false
    @State private var error: String?
    private var api: OCAPI { workspace.api }

    @ViewBuilder var body: some View {
        if thread.session.parentID == nil {
            OCSettingOptions(api: api, project: thread.directory, projectName: thread.session.sidebarTitle,
                             initialKey: initialKey,
                             projectSections: .init(chatActions: AnyView(chatActions), copyFolder: AnyView(copyFolder)))
        } else {
            OCSettingsScroll(title: String(localized: "Advanced")) {
                chatActions
                copyFolder
            }
            .ocProjectDoneToolbar(disabled: compacting)
        }
    }

    private var chatActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            OCSettingsGroup("This chat") {
                link(.activity, "Activity", note: "Steps, tools and changes along the way")
                OCPageLink {
                    OCFindInProject(workspace: workspace, thread: thread) { app.openSearchResult($0, in: workspace, room: room) }
                        .navigationTitle("Search messages").ocEscapeGoesBack()
                        .ocProjectDoneToolbar(disabled: false)
                } label: { OCSettingsLine(title: "Search messages") }
                .buttonStyle(.plain)
                .accessibilityIdentifier("channel.settings.search")
                Button(action: compact) {
                    OCSettingsLine(title: compacting ? "Summarizing…" : "Summarize now",
                                   note: "OpenCode also does this when the model is nearly full", indicator: nil)
                }
                .buttonStyle(.plain).disabled(thread.working || compacting)
                .accessibilityIdentifier("channel.settings.compact")
            }
            if let error { OCSettingsProblem(text: error) }
        }
    }

    private var copyFolder: some View {
        OCSettingsGroup {
            Button {
                copyOCTranscriptText(thread.directory)
                copied = true
            } label: {
                OCSettingsLine(title: "Copy folder path", note: thread.directory,
                               indicator: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.plain)
            .accessibilityHint("Copies the path")
            .accessibilityIdentifier("channel.folder")
        }
    }

    private func link(_ route: OCProjectRoute, _ title: String, note: String) -> some View {
        OCPageLink {
            OCProjectPage(app: app, workspace: workspace, thread: thread, route: route).ocEscapeGoesBack()
        } label: { OCSettingsLine(title: title, note: note) }
        .buttonStyle(.plain)
        .accessibilityIdentifier("channel.settings." + route.rawValue)
    }

    private func compact() {
        guard !compacting, !thread.working else { return }
        compacting = true
        error = nil
        Task {
            defer { compacting = false }
            do {
                try await thread.shortenHistory()
                await thread.synchronize()
            } catch is CancellationError {
                return
            } catch { self.error = OCServerSelection.explain(error) }
        }
    }
}

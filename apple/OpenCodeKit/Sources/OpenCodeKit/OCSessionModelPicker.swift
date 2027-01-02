import SwiftUI

struct OCSessionModelPicker: View {
    let api: OCAPI
    let thread: OCThread
    let onChange: @MainActor @Sendable (OCSession) -> Void
    /// In the message box this presents the + panel. Anywhere else it is a button with its own list.
    var composer: OCComposerPanel?
    var menu = OCComposerMenu()
    var online = true
    var projectSettings: ProjectSettings?

    struct ProjectSettings {
        let defaults: OCModelPreferences?
        let coordinatorDefaults: OCModelPreferences?
        let coordinatorReadAt: Int
        let availability: String
        let failed: Bool
        let backup: OCModelSettings.ProjectBackup
        let closed: () -> Void
        let retry: () -> Void
    }

    struct ProjectAgentMatch: Equatable {
        let id: String
        let title: String
        var selection: OCModelClient.SessionSelection { .agent(id) }
    }

    /// Matching the current default is an explicit choice, never a request to clear the chat's agent.
    nonisolated static func projectAgentMatch(in catalog: OCModelCatalog?, task: Bool) -> ProjectAgentMatch? {
        guard let agent = catalog?.defaultAgent else { return nil }
        let name = agent.displayTitle
        let title = task ? String(localized: "Same as folder (\(name))") : String(localized: "Same as project (\(name))")
        return .init(id: agent.id, title: title)
    }

    /// Stock uses the latest assistant step in this session before the location fallback.
    /// Only a live history with its beginning present can prove there was no previous step.
    nonisolated static func inheritedChoice(in catalog: OCModelCatalog, rows: [OCMessage],
                                          historyIsCurrent: Bool, historyMayBeIncomplete: Bool) -> OCModelDefault? {
        OCSessionModelResolution.inheritedChoice(in: catalog, rows: rows, historyIsCurrent: historyIsCurrent,
                                                 historyMayBeIncomplete: historyMayBeIncomplete)
    }

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var catalog: OCModelCatalog?
    @State private var pickerCopy: (scope: String, catalog: OCModelCatalog)?
    @State private var activeCatalogRead: UUID?
    /// The project's main conversation, read only when this one is a task below it.
    @State private var home: OCSession?
    /// Changes with every save, so a read that began before it can't bring back the old effort.
    @State private var homeID = UUID()
    @State private var mainContextModel: (scope: [String], option: OCModelOption)?
    @State private var globalConfig: (server: UUID, directory: String)?
    @State private var loadedKey: String?
    @State private var showing = false
    @State private var saveID: UUID?
    @State private var readID = UUID()
    @State private var refreshID: UUID?
    /// Why the list couldn't be read.
    @State private var error: String?
    @State private var saveError: String?
    @State private var failedSelection: (choice: OCModelClient.SessionSelection, session: OCSession, confirmingOnly: Bool,
                                         remembersEffort: Bool, remembersRecent: Bool, projectAgentMatch: ProjectAgentMatch?)?
    /// The latest save, also after it ended.
    @State private var lastSave: UUID?
    /// The panel opened again to show a problem, so opening it must not clear that.
    @State private var showsProblem = false
    @State private var appliedProjectModel: OCModelReference?
    @State private var checkingProjectModel = false

    private var projectDefaults: OCModelPreferences? { projectSettings?.defaults }
    private var automaticallyRoutesCoordinator: Bool {
        projectSettings != nil && session.isSidebarChannel && session.archivedAt == nil
    }
    private var session: OCSession { thread.session }
    private var modelChanges: OCSessionModelChanges { thread.modelChanges }
    private var key: String { api.scopeID.uuidString + "\n" + session.id + "\n" + (session.directory ?? "") }
    private var client: OCModelClient { OCModelClient(api: api) }
    private var model: OCModelReference? { OCModelReference(native: session.model) }
    private var available: OCModelCatalog? { loadedKey == key ? catalog : nil }
    private var pickerCatalog: OCModelCatalog? { available ?? (pickerCopy?.scope == key ? pickerCopy?.catalog : nil) }
    private var pickerOpen: Bool { showing || (composer?.open == true && composer?.page == .models) }
    private var pickerDisplayOnly: Bool { available == nil || isReloading }
    private var efforts: [String: String] { (session.parentID == nil ? session : home)?.modelEfforts ?? [:] }
    private var saving: Bool { saveID != nil || modelChanges.desired != nil }
    private var pendingModel: OCModelReference? { loadedKey == key ? modelChanges.desired : nil }
    private var listIsSaving: Bool { saveID != nil }
    /// What this chat runs with, also when nobody picked a model for it.
    private var using: OCModelReference? {
        pendingModel ?? OCSessionModelResolution.using(
            session: session, catalog: available, rows: thread.contiguousHistory,
            historyIsCurrent: thread.loaded && thread.connected,
            historyMayBeIncomplete: thread.transcriptStartMayBeMissing || !thread.historyGaps.isEmpty
        )
    }
    /// Where the project keeps its own settings, for its tasks too.
    private var projectFolder: String? { (session.parentID == nil ? session : home)?.directory }
    /// A task in its own copy of the code outside the project's folder doesn't read the project's settings.
    private var readsProject: Bool {
        guard let folder = projectFolder, let own = session.directory else { return false }
        return own == folder || own.hasPrefix(folder + "/")
    }
    private var windowTrigger: [String]? {
        guard composer?.open == true, let using, let projectFolder, readsProject, available?.option(using) != nil else { return nil }
        return [key, using.key, projectFolder]
    }
    private var configDirectory: String? { globalConfig?.server == api.scopeID ? globalConfig?.directory : nil }

    private var projectWindow: OCContextWindow? {
        guard windowTrigger != nil, let option = available?.option(using),
              let settings = windowSettings(option), settings.main != nil else { return nil }
        return settings
    }

    private func windowSettings(_ option: OCModelOption) -> OCContextWindow? {
        // A task in another repository uses OpenCode's overlay, not the root's settings file.
        guard readsProject else { return nil }
        let main = mainContextModel.flatMap { $0.scope == windowTrigger && $0.option.id == option.id ? $0.option : nil }
        return catalogs?.contextWindows.settings(for: option, project: projectFolder, mainReported: main)
    }

    private func contextSize(_ option: OCModelOption) -> Int? {
        if let settings = windowSettings(option) { return settings.limit?.window }
        return option.limit?.window
    }
    private var isReloading: Bool { catalogs?.reloading == true }
    private var readTrigger: OCCatalogRead<String>? {
        guard online, !isReloading else { return nil }
        return OCCatalogRead(scope: key, revision: catalogs?.revision(
            .models, in: session.directory ?? "", including: configDirectory
        ))
    }
    private var configTrigger: OCCatalogRead<UUID>? {
        guard online, !isReloading, configDirectory == nil, catalogs != nil else { return nil }
        return OCCatalogRead(scope: api.scopeID, revision: catalogs?.revision(.models, in: session.directory ?? ""))
    }
    private var agentModel: OCModelReference? {
        guard let catalog = available else { return nil }
        return OCSessionModelResolution.agentModel(in: catalog, for: session)
    }
    private var displayedModel: OCModelReference? { pendingModel ?? model ?? agentModel }
    private var inheritedChoice: OCModelDefault? {
        guard displayedModel == nil, let catalog = available else { return nil }
        return Self.inheritedChoice(in: catalog, rows: thread.contiguousHistory,
                                    historyIsCurrent: thread.loaded && thread.connected,
                                    historyMayBeIncomplete: thread.transcriptStartMayBeMissing || !thread.historyGaps.isEmpty)
    }

    /// What a new chat here would use, before it has a model in its history.
    private var projectModel: OCModelReference? {
        if let agentModel { return agentModel }
        guard let fallback = available?.nativeDefault?.reference, available?.option(fallback) != nil else { return nil }
        return fallback
    }

    private var selectionName: String {
        if let displayedModel {
            return available?.displayName(displayedModel) ?? displayedModel.title
        }
        if let inheritedChoice { return inheritedChoice.displayName }
        if let available, available.nativeDefault == nil { return String(localized: "Model unavailable") }
        return String(localized: "OpenCode’s choice")
    }

    var body: some View {
        Group {
            if let composer {
                // This fills the + button, so the panel opens from it.
                Color.clear.accessibilityHidden(true)
                    .popover(isPresented: Bindable(composer).open) { pages(composer) }
            } else {
                settingsRow
            }
        }
        .onChange(of: summary, initial: true) { _, summary in composer?.model = summary }
        .onChange(of: projectWindow, initial: true) { _, window in composer?.window = window }
        .onChange(of: composer?.open) { _, open in if open == true { catchUp() } }
        .onChange(of: composer?.wanted) { _, wanted in
            if wanted?.isEmpty == false, !saving {
                saveError = nil
                failedSelection = nil
            }
            takeWanted()
        }
        .onChange(of: saving) { _, saving in if !saving { takeWanted() } }
        .onChange(of: isReloading) { _, _ in takeWanted() }
        .onChange(of: key) { _, _ in resetScope() }
        .task(id: readTrigger) { [readTrigger] in await read(readTrigger) }
        .task(id: pickerOpen ? key : nil) {
            if pickerOpen { await loadPickerCopy() }
        }
        .task(id: OCCatalogRead(scope: windowTrigger, revision: readTrigger?.revision)) { await loadWindow() }
        .task(id: configTrigger) { [configTrigger] in
            guard let configTrigger,
                  let directory = try? await OCGlobalConfig(api: api).globalDirectory(),
                  !Task.isCancelled else { return }
            globalConfig = (configTrigger.scope, directory)
        }
    }

    private func pages(_ composer: OCComposerPanel) -> some View {
        let wide = typeSize.isAccessibilitySize
        return ZStack {
            switch composer.page {
            case .menu:
                OCComposerPanelView(panel: composer, menu: menu) { model, name in
                    if let option = available?.models.first(where: { $0.id == model }) {
                        setEffort(option.reference.withVariant(name))
                    }
                }
            case .models: list(composer).frame(idealWidth: 340, idealHeight: 540)
            case .amount: OCComposerAmount(panel: composer)
            }
        }
        #if os(macOS)
        // An open pop-up on the Mac follows a new page only when its size is fixed.
        .fixedSize()
        #endif
        // The largest text needs the whole screen.
        .presentationCompactAdaptation(wide ? .sheet : .popover)
        .presentationBackground(palette.surface)
        .environment(\.duetPalette, palette)
        .preferredColorScheme(menu.scheme)
        .onDisappear(perform: menu.closed)
    }

    private func choose() {
        showing = true
        catchUp()
    }

    /// Back to where the choice was made. Only a problem opens the panel or the list again.
    private func finish(_ problem: String? = nil, from page: UUID? = nil) {
        if let problem { saveError = problem }
        composer?.finishModelChoice(from: page)
        if problem != nil, composer?.open == false {
            showsProblem = true
            composer?.open = true
        }
        if composer == nil { showing = false }
    }

    /// Reads what may have changed since the list or the panel was last open.
    private func catchUp() {
        guard online else { return }
        Task { await loadHome() }
        if let composer { Task { await loadSize(composer) } }
        if showsProblem { showsProblem = false } else if !saving, failedSelection == nil { saveError = nil }
        // Keep the general + menu's original refresh conditions. In particular,
        // opening it to attach a file doesn't refresh an already chosen model.
        if !pickerOpen, model == nil, available != nil, !saving, refreshID == nil { Task { await load() } }
        if !pickerOpen, !saving, refreshID == nil, error != nil {
            error = nil
            if available == nil { Task { await load() } }
        }
    }

    private var agentName: String? {
        guard let id = session.agent else { return available?.defaultAgent?.displayTitle }
        return OCModelAgent.displayTitle(for: id, in: available?.agents ?? [])
    }

    private var chatAgentNote: String {
        if session.agent != nil { return String(localized: "Agent chosen in this chat.") }
        return session.parentID == nil ? String(localized: "Agent follows this project.")
            : String(localized: "Agent follows the settings for this folder.")
    }

    private var settingsTitle: String { String(localized: "Model and agent for this chat") }
    private var settingsModelName: String {
        guard online else { return String(localized: "Offline") }
        if available == nil && model == nil {
            return error == nil ? String(localized: "Checking…") : String(localized: "Unavailable")
        }
        guard let displayedModel else {
            // Without an explicit chat or agent model, stock OpenCode may reuse a prior turn's model.
            return String(localized: "OpenCode’s choice")
        }
        return displayedModel.projectSettingsName(in: available)
    }

    private var settingsRow: some View {
        let value = [settingsModelName, online ? agentName : nil].compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 20) {
            if let projectSettings { coordinator(projectSettings) }
            settingsProblem
            OCSettingsGroup {
                OCPageLink {
                    chatSettings.ocEscapeGoesBack()
                } label: {
                    OCSettingsLine(title: settingsTitle, note: chatAgentNote, value: value)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(settingsTitle)
                .accessibilityValue(value)
                .accessibilityHint(chatAgentNote)
                .accessibilityIdentifier("channel.settings.model")
                .id("channel.settings.model")
            }
        }
    }

    private func coordinator(_ settings: ProjectSettings) -> some View {
        OCSettingsGroup(String(localized: "Coordinator")) {
            if let preferences = settings.coordinatorDefaults {
                let unavailable = String(localized: "Unavailable")
                let queue = catalogs?.modelSettingsSaves.queue(file: preferences.file)
                let savedAgent = queue?.verifiedProjectAgent(in: preferences, readAt: settings.coordinatorReadAt)
                let selectedAgent = savedAgent?.coordinatorSelection(in: preferences)
                let agent = selectedAgent.flatMap { $0.agent }.flatMap { id in preferences.global.agents.first { $0.id == id } }
                    ?? preferences.projectAgent
                let savedModel = queue.map { $0.projectModelSettingsChoice(in: preferences, readAt: settings.coordinatorReadAt) }
                    ?? preferences.projectChoice
                let model = agent?.id == preferences.projectAgent?.id ? savedModel : selectedAgent?.model
                let fallback: OCFallbackSettings.ProjectSummary? = agent.flatMap { agent in
                    guard OCFallbackSettings.covers(agent) else { return nil }
                    return settings.backup.store.settings(in: settings.backup.scope)?
                        .projectSummary(agent.id, primary: model, catalog: preferences.global)
                }
                coordinatorRow(String(localized: "Agent"), id: "agent", section: .agent, closed: settings.closed,
                               note: automaticallyRoutesCoordinator
                                ? String(localized: "Also updates this project’s main conversation.")
                                : String(localized: "Also changes open chats that follow this setting."),
                               value: agent?.displayTitle ?? unavailable, backup: settings.backup)
                    .disabled(agent == nil || thread.projectRouting.inFlight != nil)
                VStack(alignment: .leading, spacing: 0) {
                    coordinatorRow(String(localized: "Model"), id: "model", section: .model, closed: settings.closed,
                                   value: model.map { $0.projectSettingsName(in: preferences.global) } ?? unavailable,
                                   backup: settings.backup, fallback: fallback)
                        .disabled(thread.projectRouting.inFlight != nil)
                    if let problem = queue?.projectModelProblem {
                        OCSettingsProblem(text: problem).padding(.vertical, 12)
                    }
                    projectModelNotice()
                }
            } else {
                OCSettingsLine(title: String(localized: "Agent"), value: settings.availability, indicator: nil)
                OCSettingsLine(title: String(localized: "Model"), value: settings.availability, indicator: nil)
                if settings.failed || !online {
                    OCSettingsProblem(text: String(localized: "Server choices are unavailable."),
                                      retry: settings.retry)
                        .padding(.vertical, 12)
                }
            }
            if automaticallyRoutesCoordinator { OCProjectRoutingNotice(thread: thread) }
        }
    }

    private func coordinatorRow(_ title: String, id: String, section: OCModelSettings.ProjectSection, closed: @escaping () -> Void,
                                note: String? = nil, value: String, backup: OCModelSettings.ProjectBackup? = nil,
                                fallback: OCFallbackSettings.ProjectSummary? = nil) -> some View {
        OCPageLink {
            OCModelSettings(api: api, directory: thread.directory, forProject: true, projectSection: section,
                            projectTitle: session.sidebarTitle,
                            chatComparison: { preferences in AnyView(chatComparison(preferences)) },
                            coordinatorConversation: automaticallyRoutesCoordinator ? .init(thread: thread, accept: onChange) : nil,
                            projectBackup: backup)
                .ocEscapeGoesBack().onDisappear(perform: closed)
        } label: {
            OCSettingsLine(title: title, note: note, value: value, next: fallback?.next, warning: fallback?.warning)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue([value, fallback?.next, fallback?.warning].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(note ?? "")
        .accessibilityIdentifier("channel.settings.coordinator." + id)
        .id("channel.settings.coordinator." + id)
    }

    private func chatComparison(_ preferences: OCModelPreferences) -> some View {
        OCSettingsGroup(String(localized: "This chat")) {
            VStack(alignment: .leading, spacing: 0) {
                OCSettingsLine(title: String(localized: "Model"), value: settingsModelName, indicator: nil)
                projectModelNotice(using: preferences)
            }
            settingsProblem
        }
    }

    private var chatSettings: some View {
        OCSettingsScroll(title: settingsTitle) {
            settingsProblem
            OCSettingsGroup(String(localized: "This chat"),
                            note: String(localized: "Matching the default copies its current agent. It won’t follow later changes. A model chosen here takes priority. Without an agent model, OpenCode may reuse an earlier reply’s model.")) {
                settingsAgentMenu
                Button(action: choose) {
                    OCSettingsLine(title: String(localized: "Model"), value: settingsModelName)
                }
                .buttonStyle(.plain).disabled(!online || saving || !thread.canChangeModel
                                              || failedSelection?.confirmingOnly == true)
                .accessibilityIdentifier("channel.settings.chat.model")
            }
            if online, let projectDefaults {
                OCSettingsGroup(String(localized: "Coordinator in \(session.sidebarTitle)")) {
                    OCSettingsLine(title: String(localized: "Agent"), value: projectDefaults.projectAgent?.displayTitle, indicator: nil)
                    OCSettingsLine(title: String(localized: "Model"),
                                   value: projectDefaults.projectChoice.map { $0.projectSettingsName(in: projectDefaults.global) },
                                   indicator: nil)
                }
                projectModelNotice()
            }
        }
        .ocProjectDoneToolbar(disabled: saving || checkingProjectModel)
        .ocHoldsLayout(while: showing)
        .sheet(isPresented: $showing) { choices }
    }

    @ViewBuilder private var settingsProblem: some View {
        if let problem = saveError ?? (online ? error : nil) {
            VStack(alignment: .leading, spacing: 8) {
                OCSettingsProblem(text: problem)
                Button(failedSelection?.confirmingOnly == true || failedSelection == nil ? "Refresh" : "Try again") { tryAgain() }
                    .buttonStyle(.bordered).disabled(!online || saving || refreshID != nil || isReloading)
            }
        }
    }

    private var settingsAgentMenu: some View {
        Menu {
            if let match = Self.projectAgentMatch(in: available, task: session.parentID != nil) {
                Button { apply(match.selection, matchingProjectAgent: match) } label: { Text(verbatim: match.title) }
                Divider()
            }
            ForEach(available?.agents.filter(\.isPrimaryChoice) ?? []) { agent in
                Button { apply(.agent(agent.id)) } label: {
                    if agent.id == session.agent { Label(agent.displayTitle, systemImage: "checkmark") }
                    else { Text(verbatim: agent.displayTitle) }
                }
            }
        } label: {
            OCSettingsLine(title: String(localized: "Agent"), note: chatAgentNote,
                           value: online ? agentName : String(localized: "Offline"), indicator: "chevron.up.chevron.down")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(!online || available?.defaultAgent == nil || saving || isReloading || failedSelection?.confirmingOnly == true)
        .accessibilityIdentifier("channel.settings.chat.agent")
    }

    @ViewBuilder private func projectModelNotice(using preferences: OCModelPreferences? = nil) -> some View {
        if !automaticallyRoutesCoordinator, online, let defaults = preferences ?? projectDefaults,
           let project = defaults.projectChoice, let model {
            if model != project {
                let current = model.projectSettingsName(in: available ?? defaults.global)
                let destination = project.projectSettingsName(in: defaults.global)
                VStack(alignment: .leading, spacing: 0) {
                    Text("This chat uses \(current) instead.").font(.footnote).foregroundStyle(palette.muted)
                    Button { useProjectModel(project, reviewed: defaults) } label: {
                        Text("Use here too")
                            .font(.callout.weight(.semibold))
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .tint(palette.accentInk)
                    .buttonStyle(.borderless)
                    .disabled(saving || checkingProjectModel || isReloading || available?.option(project)?.allows(project) != true
                              || !thread.canChangeModel || failedSelection?.confirmingOnly == true)
                    .accessibilityHint("Sets this chat to \(destination).")
                    .accessibilityIdentifier("channel.settings.model.use-project")
                }
                .padding(.horizontal, 16)
            } else if appliedProjectModel == model {
                Text("This chat now uses \(model.projectSettingsName(in: available ?? defaults.global)).")
                    .font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
    }

    private func useProjectModel(_ reviewed: OCModelReference, reviewed defaults: OCModelPreferences) {
        guard !checkingProjectModel, !saving, online, !isReloading else { return }
        let scope = key
        let expected = session
        checkingProjectModel = true
        Task {
            defer { checkingProjectModel = false }
            do {
                let latest = try await client.projectPreferences(directory: thread.directory)
                guard !Task.isCancelled, key == scope, session.model == expected.model,
                      session.agent == expected.agent, !saving else { return }
                guard latest.projectChoice == reviewed, latest.file == defaults.file,
                      latest.main?.configured == defaults.main?.configured else {
                    saveError = String(localized: "The project model changed. Review it before choosing again.")
                    projectSettings?.retry()
                    return
                }
                chooseModel(.init(model: reviewed, remembersRecent: false))
            } catch {
                if !Task.isCancelled, key == scope { saveError = error.localizedDescription }
            }
        }
    }

    private var choices: some View {
        OCModelChoiceSheet(title:"Choose a model", models:pickerCatalog?.models ?? [],
                           selected:displayedModel, automaticTitle:nil, profile:api.baseURL.absoluteString,
                           nativeDefault:inheritedChoice, showsDefault:displayedModel == nil,
                           savesDefaultEffortOnDone:true, supportsEffort:true,
                           efforts:efforts,
                           loading:pickerCatalog == nil && error == nil,
                           saving:listIsSaving, choicesPaused:pickerDisplayOnly, error:saveError ?? error, refresh:{ await refreshSession() },
                           retry:failedSelection == nil ? nil : { tryAgain() },
                           refreshTitle:saveError == nil ? "Try again" : "Refresh") { reference in
            if let reference { apply(.model(reference)) }
        }
        .environment(\.duetPalette,palette)
    }

    private func list(_ composer: OCComposerPanel) -> some View {
        let owner = session.parentID == nil ? session : home
        return OCComposerModels(
            panel: composer, models: pickerCatalog?.models ?? [],
            used: OCModelClient.usedModels(pickerCatalog?.models ?? [], current: using?.key, recent: owner?.recentModels ?? [],
                                           project: projectModel?.key, efforts: efforts,
                                           configured: projectWindow?.configured ?? .null),
            selected: using, projectModel: projectModel?.key, efforts: efforts, profile: api.baseURL.absoluteString,
            agents: pickerCatalog?.agents.filter(\.isPrimaryChoice) ?? [], agent: session.agent ?? pickerCatalog?.defaultAgent?.id,
            loading: pickerCatalog == nil && error == nil, saving: listIsSaving, error: saveError ?? error,
            retry: { tryAgain() }, retryTitle: saveError != nil && failedSelection == nil ? "Refresh" : "Try again",
            selectAgent: { apply(.agent($0)) },
            resetEffort: { setEffort($0.reference) }, choose: { apply(.model($0)) }, contextSize: contextSize,
            choicesPaused: pickerDisplayOnly)
    }

    private func read(_ trigger: OCCatalogRead<String>?) async {
        guard trigger != nil, !Task.isCancelled else { return }
        resetScope()
        await load()
    }

    private func resetScope() {
        guard loadedKey != key else { return }
        loadedKey = key
        catalog = nil
        pickerCopy = nil
        activeCatalogRead = nil
        home = nil
        mainContextModel = nil
        composer?.reset()
        saveError = nil
        failedSelection = nil
        error = nil
        showing = false
        showsProblem = false
        appliedProjectModel = nil
        saveID = nil
        refreshID = nil
    }

    /// What the message box shows of the model.
    private var summary: OCComposerPanel.Model {
        let option = available?.option(using)
        return .init(name: selectionName, key: using?.key, effort: using?.variant, efforts: option?.variants ?? [],
                     window: option.flatMap(contextSize), ready: available != nil && !isReloading, problem: saveError ?? error)
    }

    /// Saves what was chosen in the message box, one after the other.
    private func takeWanted() {
        guard let composer else { return }
        while !saving, !isReloading, loadedKey == key, let wanted = composer.nextWanted() {
            // Each belongs to its own model, also when the chat has another one by now.
            switch wanted {
            case .window(let model, let tokens, let repairing):
                let page = composer.amountChoice == wanted ? composer.pageID : nil
                if let option = available?.models.first(where: { $0.id == model }), readsProject, let project = projectFolder {
                    setWindow(tokens, of: option, project: project, from: page, repairing: repairing)
                } else if let page {
                    composer.finishAmount(from: page, problem: String(localized: "Context settings aren’t available."))
                }
            }
            if saving { composer.saving = wanted }
        }
    }

    private func loadPickerCopy() async {
        let scope = key
        guard online, let directory = session.directory else { return }
        let key = api.settingsCopyKey(surface: "model-picker", directory: directory)
        let copies = OCSettingsDisplayCopies.shared
        let copy = await copies.load(OCModelCatalogCopy.self, for: key)
        guard !Task.isCancelled, self.key == scope, pickerOpen else { return }
        if let copy, available == nil { pickerCopy = (scope, copy.catalog) }
        if activeCatalogRead == nil, !saving, refreshID == nil { await load() }
    }

    private func load() async {
        let scope = key
        guard loadedKey == scope, !isReloading, !Task.isCancelled else { return }
        let ticket = UUID()
        readID = ticket
        activeCatalogRead = ticket
        defer { if activeCatalogRead == ticket { activeCatalogRead = nil } }
        guard let directory = session.directory else {
            error = "OpenCode didn’t provide a project for this session."
            return
        }
        if !saving { error = nil }
        let claudeRevision = catalogs?.claudeModelRevision
        let canAttribute = session.isSidebarRoot && session.workspaceID == nil
        let copies = OCSettingsDisplayCopies.shared
        let copyKey = pickerOpen ? api.settingsCopyKey(surface: "model-picker", directory: directory) : nil
        let copyTicket: OCSettingsDisplayCopies.Ticket?
        if let copyKey { copyTicket = await copies.begin(for: copyKey) }
        else { copyTicket = nil }
        defer { if let copyTicket { Task { await copies.cancel(copyTicket) } } }
        do {
            let available = try await client.catalog(directory: directory, includingProviderNames: false)
            try Task.checkCancellation()
            guard loadedKey == scope, readID == ticket, !isReloading else { return }
            catalog = available.namedProviders(catalog?.providerNames ?? [:])
            let auth = OCIntegrationAuth(api: api, directory: directory)
            async let providerInfo = auth.pickerProviders()
            await loadHome()
            let info = try? await providerInfo
            guard !Task.isCancelled, loadedKey == scope, readID == ticket, !isReloading else { return }
            if let info { catalog = available.namedProviders(info.names) }
            if canAttribute, let claudeRevision {
                catalogs?.rememberClaudeModels(available, credential: info?.claudeCredential, in: directory, readAt: claudeRevision)
            }
            if let copyKey, let copyTicket, let catalog {
                await copies.save(OCModelCatalogCopy(catalog), for: copyKey, ticket: copyTicket)
            }
        } catch is CancellationError {
            return
        } catch {
            guard loadedKey == scope, readID == ticket, !Task.isCancelled, !isReloading else { return }
            if canAttribute, let claudeRevision {
                catalogs?.removeClaudeModels(in: directory, readAt: claudeRevision)
            }
            if !saving { self.error = error.localizedDescription }
        }
    }

    /// Without it the models still work; they only start at their usual effort.
    private func loadHome() async {
        let scope = key, ticket = homeID
        guard session.parentID != nil, let found = try? await client.projectConversation(of: session),
              loadedKey == scope, homeID == ticket, !saving else { return }
        home = found
    }

    private func loadWindow() async {
        guard let scope = windowTrigger, let option = available?.option(using),
              let project = projectFolder, let windows = catalogs?.contextWindows else { return }
        await windows.refresh(using: client, project: project)
        guard !Task.isCancelled, windowTrigger == scope, let settings = windowSettings(option),
              settings.main != nil, !settings.projectOnly, let global = windows.globalDirectory else { return }
        let stamp = windows.revision
        guard let main = try? await client.reportedContextModel(option.id, in: global),
              !Task.isCancelled, windowTrigger == scope else { return }
        windows.rememberReported([main], in: global, readAt: stamp)
        mainContextModel = (scope, main)
    }

    private func loadSize(_ composer: OCComposerPanel) async {
        let scope = key, id = session.id
        let response = try? await api.get("/api/experimental/session/" + OCAPI.segment(id) + "/context/usage",
                                          query: ["includeText": "false"])
        guard loadedKey == scope else { return }
        composer.chatSize = response.flatMap { ContextUsage(sessionID: id, data: $0["data"])?.used }
    }

    /// Keeps the amount in the project, so every chat there uses it with this model.
    private func setWindow(_ tokens: Int?, of option: OCModelOption, project: String, from page: UUID?, repairing: Bool) {
        let scope = key
        refreshID = nil
        let ticket = beginSave()
        Task {
            defer { endSave(ticket, scope) }
            do {
                let windows = catalogs?.contextWindows
                let saved = try await client.setProjectContextWindow(
                    tokens, option: option, project: project, repairing: repairing
                ) { file, before in
                    windows?.saved(file, replacing: before, option: option)
                }
                guard saved != nil else {
                    if page != nil { throw OCError("Context settings aren’t available.") }
                    return
                }
                guard loadedKey == scope, saveID == ticket else { return }
                if let page { composer?.finishAmount(from: page) }
            } catch {
                guard loadedKey == scope, saveID == ticket else { return }
                Task { await catalogs?.contextWindows.refresh(using: client, project: project) }
                if repairing, error is OCContextWindowConflict {
                    finish(String(localized: "These settings changed. Choose again."))
                    return
                }
                if let page, let composer, composer.open, composer.pageID == page {
                    composer.finishAmount(from: page, problem: error.localizedDescription)
                } else {
                    finish(error.localizedDescription)
                }
            }
        }
    }

    private func refreshSession() async {
        let scope = key
        guard online, !saving, !isReloading, refreshID == nil, loadedKey == scope else { return }
        if failedSelection == nil { saveError = nil }
        let ticket = UUID()
        refreshID = ticket
        defer { if refreshID == ticket { refreshID = nil } }
        do {
            let updated = try await OCSessionClient(api: api).session(session.id)
            guard !Task.isCancelled, loadedKey == scope, refreshID == ticket else { return }
            onChange(updated)
            guard updated.directory == session.directory else { return }
            await load()
        } catch {
            if !Task.isCancelled, loadedKey == scope, refreshID == ticket { self.error = error.localizedDescription }
        }
    }

    private func tryAgain() {
        if let failedSelection {
            if case .model(let model) = failedSelection.choice {
                chooseModel(.init(model: model, retrying: failedSelection.session, confirmingOnly: failedSelection.confirmingOnly,
                                  remembersEffort: failedSelection.remembersEffort, remembersRecent: failedSelection.remembersRecent))
            } else {
                apply(failedSelection.choice, retrying: failedSelection.session, confirmingOnly: failedSelection.confirmingOnly,
                      matchingProjectAgent: failedSelection.projectAgentMatch)
            }
        } else {
            Task { await refreshSession() }
        }
    }

    /// Remembers an effort for the project and uses it at once when its model is the one in use.
    private func setEffort(_ choice: OCModelReference) {
        guard online, !pickerDisplayOnly, loadedKey == key, choice != using, failedSelection?.confirmingOnly != true else { return }
        if choice.key == using?.key {
            chooseModel(.init(model: choice, remembersEffort: true))
            return
        }
        guard !saving else { return }
        let expected = session
        let scope = key
        let page = composer?.pageID
        refreshID = nil
        let ticket = beginSave()
        thread.saveModelPreferences {
            defer { endSave(ticket, scope) }
            do {
                let saved = try await client.rememberEffort(choice, near: expected)
                guard loadedKey == scope, saveID == ticket else { return }
                homeID = UUID()
                if saved.id == expected.id { onChange(saved) } else { home = saved }
            } catch {
                guard loadedKey == scope, saveID == ticket else { return }
                finish(error.localizedDescription, from: page)
            }
        }
    }

    private func beginSave() -> UUID {
        let ticket = UUID()
        failedSelection = nil
        saveError = nil
        saveID = ticket
        lastSave = ticket
        return ticket
    }

    private func endSave(_ ticket: UUID, _ scope: String) {
        guard loadedKey == scope, saveID == ticket else { return }
        saveID = nil
        composer?.saving = nil
    }

    private func apply(_ selection: OCModelClient.SessionSelection, retrying previous: OCSession? = nil,
                       confirmingOnly: Bool = false, matchingProjectAgent match: ProjectAgentMatch? = nil) {
        if case .model(let model) = selection {
            chooseModel(.init(model: model, retrying: previous, confirmingOnly: confirmingOnly))
            return
        }
        guard online, thread.canChangeModel, !saving, !pickerDisplayOnly, loadedKey == key,
              failedSelection?.confirmingOnly != true || confirmingOnly else { return }
        saveError = nil
        failedSelection = nil
        let expected = previous ?? session
        let scope = key
        let page = composer?.pageID
        let current = expected.agent ?? (composer == nil ? nil : available?.defaultAgent?.id)
        if previous == nil, match == nil, case .agent(let choice) = selection, choice == current {
            finish(from: page)
            return
        }
        refreshID = nil
        let ticket = beginSave()
        Task {
            defer { endSave(ticket, scope) }
            do {
                let updated = if let match {
                    try await client.setSessionAgentMatchingProject(match, session: expected, retrying: previous != nil,
                                                                    confirmingOnly: confirmingOnly)
                } else {
                    try await client.setSessionSelection(selection, session: expected, retrying: previous != nil,
                                                         confirmingOnly: confirmingOnly)
                }
                guard loadedKey == scope, saveID == ticket else { return }
                onChange(updated)
                finish(from: page)
            } catch {
                guard loadedKey == scope, saveID == ticket else { return }
                if (error as? OCError)?.status != 409 {
                    failedSelection = (selection, expected, confirmingOnly || error is OCModelClient.SessionSelectionUnconfirmed,
                                       false, false, match)
                } else if match != nil {
                    projectSettings?.retry()
                }
                finish(failedSelection?.confirmingOnly == true
                       ? String(localized: "Couldn’t confirm the agent. Refresh to check whether it was saved.")
                       : error.localizedDescription, from: page)
            }
        }
    }

    private func chooseModel(_ choice: OCSessionModelChanges.Choice) {
        guard online, thread.canChangeModel, !pickerDisplayOnly, loadedKey == key, choice.remembersEffort || !listIsSaving,
              failedSelection?.confirmingOnly != true || choice.confirmingOnly else { return }
        let page = composer?.pageID
        if !saving, choice.retrying == nil, choice.model == model {
            saveError = nil
            failedSelection = nil
            finish(from: page)
            return
        }

        let changes = modelChanges
        saveError = nil
        failedSelection = nil
        changes.choose(choice)
        composer?.model = summary
        if !choice.remembersEffort { finish(from: page) }
        guard changes.inFlight == nil else { return }
        let ticket = UUID()
        lastSave = ticket
        refreshID = nil
        let scope = key
        thread.saveModelChanges { choice, expected in
            try await client.setSessionSelection(.model(choice.model), session: expected,
                                                 retrying: choice.retrying != nil, confirmingOnly: choice.confirmingOnly)
        } settled: { result in
            if let confirmed = result.confirmed {
                onChange(confirmed)
                if let choice = result.savedChoice, !choice.remembersRecent, !choice.remembersEffort {
                    appliedProjectModel = choice.model
                }
                // These preferences are useful after the native session choice, but do not hold Send.
                thread.saveModelPreferences {
                    var saved: OCSession?
                    for selection in result.savedEfforts where !Task.isCancelled {
                        if let row = try? await client.rememberEffort(selection, near: confirmed) { saved = row }
                    }
                    if !Task.isCancelled, result.failure == nil, let choice = result.savedChoice, choice.remembersRecent, !choice.remembersEffort,
                       let row = try? await client.rememberUse(of: choice.model, near: confirmed) { saved = row }
                    guard !Task.isCancelled, let saved, loadedKey == scope, lastSave == ticket else { return }
                    homeID = UUID()
                    if saved.id == confirmed.id { onChange(saved) } else { home = saved }
                }
            }
            if let failure = result.failure {
                if loadedKey == scope, lastSave == ticket {
                    if !failure.conflict {
                        failedSelection = (.model(failure.choice.model), failure.expected, failure.choice.confirmingOnly,
                                           failure.choice.remembersEffort, failure.choice.remembersRecent, nil)
                    }
                    finish(failure.conflict ? String(localized: "OpenCode changed this model. Refresh before trying again.")
                           : failure.choice.confirmingOnly ? String(localized: "Couldn’t confirm the model. Refresh to check whether it was saved.")
                           : String(localized: "Couldn’t save the model or effort."))
                }
            }
        }
    }
}

struct OCProjectRoutingNotice: View {
    let thread: OCThread
    @Environment(\.duetPalette) private var palette

    private var retry: (() -> Void)? {
        guard !thread.projectRouting.needsFileReview else { return nil }
        return { thread.retryProjectRouting() }
    }

    var body: some View {
        if let problem = thread.projectRouting.problem {
            OCSettingsProblem(text: problem, retry: retry)
                .padding(.vertical, 8)
        } else if let status = thread.projectRouting.status {
            Text(verbatim: status).font(.footnote).foregroundStyle(palette.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .accessibilityIdentifier("channel.settings.routing.status")
        }
    }
}

extension OCModelClient {
    /// The menu names the agent it reviewed; don't turn a stale menu into a different explicit choice.
    func setSessionAgentMatchingProject(_ match: OCSessionModelPicker.ProjectAgentMatch, session: OCSession,
                                        retrying: Bool, confirmingOnly: Bool = false) async throws -> OCSession {
        if !confirmingOnly {
            guard let directory = session.directory else { throw OCError("This chat’s folder is unavailable.", status: 409) }
            let current = try await catalog(directory: directory, includingProviderNames: false)
            guard OCSessionModelPicker.projectAgentMatch(in: current, task: session.parentID != nil) == match else {
                throw OCError(String(localized: "The default agent changed. Refresh and choose again."), status: 409)
            }
        }
        return try await setSessionSelection(match.selection, session: session, retrying: retrying || session.agent == match.id,
                                             confirmingOnly: confirmingOnly)
    }
}

/// A single writer drains the latest choice without making the model list wait.
@MainActor @Observable
final class OCSessionModelChanges {
    struct Choice {
        let model: OCModelReference
        var retrying: OCSession? = nil
        var confirmingOnly = false
        var remembersEffort = false
        var remembersRecent = true
    }

    struct Failure {
        let choice: Choice
        let expected: OCSession
        let conflict: Bool
    }

    struct Outcome {
        var confirmed: OCSession?
        var savedChoice: Choice?
        var savedEfforts: [OCModelReference] = []
        var failure: Failure?
    }

    private(set) var desired: OCModelReference?
    @ObservationIgnored var inFlight: Task<Bool, Never>?
    private var queued: Choice?

    func choose(_ choice: Choice) {
        guard desired != choice.model else { return }
        desired = choice.model
        queued = choice
    }

    func save(session: OCSession, isCurrent: () -> Bool,
              using write: @MainActor (Choice, OCSession) async throws -> OCSession) async -> Outcome? {
        defer {
            desired = nil
            queued = nil
        }
        var outcome = Outcome()
        while isCurrent(), let choice = queued {
            queued = nil
            let expected = choice.retrying ?? outcome.confirmed ?? session
            if choice.retrying == nil, !choice.confirmingOnly, OCModelReference(native: expected.model) == choice.model {
                continue
            }
            do {
                outcome.confirmed = try await write(choice, expected)
                outcome.savedChoice = choice
                if choice.remembersEffort {
                    outcome.savedEfforts.removeAll { $0.key == choice.model.key }
                    outcome.savedEfforts.append(choice.model)
                }
            } catch {
                let conflict = (error as? OCError)?.status == 409
                let unconfirmed = choice.confirmingOnly || error is OCModelClient.SessionSelectionUnconfirmed
                if !conflict, !unconfirmed, queued != nil { continue }
                // A changed or unconfirmed baseline isn't safe for another write.
                var retry = choice
                retry.confirmingOnly = unconfirmed
                outcome.failure = Failure(choice: retry, expected: expected, conflict: conflict)
                break
            }
        }
        return isCurrent() ? outcome : nil
    }
}

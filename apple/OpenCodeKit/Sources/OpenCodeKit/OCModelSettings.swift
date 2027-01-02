import SwiftUI

struct OCSettingsSaveReceipt: Sendable {
    let file: OCFile
    var videoGrants: [OCSavedPermission]?
}

struct OCModelSettings: View {
    let api: OCAPI
    let directory: String
    /// Changes the models of the project in `directory` alone, instead of the main settings.
    var forProject = false
    /// Shows only the choice for one worker of the project.
    var only: String?
    var projectSection: ProjectSection?
    var projectTitle: String?
    var chatComparison: ((OCModelPreferences) -> AnyView)?
    var coordinatorConversation: CoordinatorConversation?
    var projectBackup: ProjectBackup?
    var usageFacts: OCSettingsFacts?
    var offline: OCSettingsReconnect?
    var projectRoles: ProjectRoles?

    enum ProjectSection: Hashable { case agent, model, other }

    enum RoleList: Hashable, Sendable {
        case agents, additional, workers, background

        nonisolated func agents(in catalog: OCModelCatalog, excluding coordinator: String?) -> [OCModelAgent] {
            switch self {
            case .agents: catalog.settingsAgents(excluding: coordinator)
            case .additional: catalog.settingsAgents(excluding: coordinator, omittingWorkers: true)
            case .workers: catalog.projectWorkers(excluding: coordinator)
            case .background: catalog.agents.filter(\.hidden)
            }
        }

        nonisolated func canChoose(_ id: String, in preferences: OCModelPreferences, excluding coordinator: String?) -> Bool {
            !preferences.file.displayOnly && agents(in: preferences.global, excluding: coordinator).contains { $0.id == id }
        }
    }

    struct CoordinatorConversation {
        let thread: OCThread
        let accept: @MainActor @Sendable (OCSession) -> Void
    }

    struct ProjectBackup {
        let scope: OCProjectFallbacks.Scope
        let store: OCProjectFallbacks
    }

    struct ProjectRoles {
        let name: String
        let catalog: OCModelCatalog
        let open: ([OCModelAgent]) -> AnyView
    }

    var body: some View {
        OCModelSettingsForm(api: api, directory: directory, forProject: forProject, only: only,
                            projectSection: projectSection, projectTitle: projectTitle,
                            chatComparison: chatComparison, coordinatorConversation: coordinatorConversation,
                            projectBackup: projectBackup, usageFacts: usageFacts,
                            offline: offline, projectRoles: projectRoles)
            .id(Scope(server: api.scopeID, directory: directory, forProject: forProject, only: only,
                      section: projectSection, session: projectBackup?.scope.session))
    }

    private struct Scope: Hashable {
        let server: UUID
        let directory: String
        let forProject: Bool
        let only: String?
        let section: ProjectSection?
        let session: String?
    }

    /// The choice stays on this page only when no Plans and limits page can show it.
    nonisolated static func showsPlanLimitInline(hasLimits: Bool, hasSharedLimits: Bool, offersPlanLimit: Bool) -> Bool {
        !hasLimits && !hasSharedLimits && offersPlanLimit
    }

    /// The agent whose own fallback counts for new chats. Nil when they follow the fallback that everything shares.
    nonisolated static func fallbackOwner(_ starting: OCModelAgent?, in fallbacks: OCFallbackSettings) -> OCModelAgent? {
        starting.flatMap { fallbacks.choice($0.id) == .inherit && OCFallbackSettings.inherits($0.id) ? nil : $0 }
    }

    nonisolated static func fallbackWarning(_ fallback: OCModelReference?, primary: OCModelReference?,
                                            in catalog: OCModelCatalog) -> String? {
        guard let fallback else { return nil }
        if fallback.key == primary?.key { return String(localized: "Inactive. Same as the primary model.") }
        return catalog.option(fallback)?.allows(fallback) == true ? nil : String(localized: "Model or effort unavailable")
    }

    nonisolated static func newChatPickerDefault(in preferences: OCModelPreferences, read: Result<OCModelDefault?, any Error>?)
        -> (model: OCModelDefault?, loading: Bool, error: String?) {
        guard preferences.configured["model"] == .null else { return (preferences.global.nativeDefault, false, nil) }
        switch read {
        case .success(let model): return (model, false, nil)
        case .failure(let error): return (nil, false, error.localizedDescription)
        case nil: return (nil, true, nil)
        }
    }

    enum Change: Sendable, Equatable {
        case defaultModel(OCModelReference?), projectModel(OCModelReference?, agent: String?)
        case agentModel(String, OCModelReference?), defaultAgent(String?)
        case media(OCMediaSettings.Edit)

        enum Key: Hashable { case model, agent(String), defaultAgent, media }

        var key: Key {
            switch self {
            case .defaultModel, .projectModel: .model
            case .agentModel(let agent, _): .agent(agent)
            case .defaultAgent: .defaultAgent
            case .media: .media
            }
        }

        var model: OCModelReference? {
            switch self {
            case .defaultModel(let model), .projectModel(let model, _), .agentModel(_, let model): model
            case .defaultAgent, .media: nil
            }
        }

        nonisolated func coordinatorSelection(in preferences: OCModelPreferences)
            -> (agent: String?, model: OCModelReference)? {
            switch self {
            case .projectModel(let model, _):
                return (model ?? preferences.mainChoice).map { (nil, $0) }
            case .defaultAgent(let configured):
                guard let id = configured ?? preferences.main?.catalog.defaultAgent?.id,
                      let agent = preferences.global.agents.first(where: { $0.id == id && $0.isPrimaryChoice }),
                      let model = agent.model ?? OCModelReference(configured: preferences.configured["agents"][id]["model"])
                        ?? OCModelReference(configured: preferences.configured["model"])
                        ?? preferences.main?.catalog.agents.first(where: { $0.id == id })?.model
                        ?? preferences.global.defaultModel else { return nil }
                return (id, model)
            default: return nil
            }
        }

        @discardableResult
        nonisolated func save(using client: OCModelClient, reviewed file: OCFile,
                              coordinator: Bool = false) async throws -> OCSettingsSaveReceipt {
            return switch self {
            case .defaultModel(let model): try await .init(file: client.setGlobalModel(model, file: file))
            case .projectModel(let model, let agent):
                try await .init(file: client.writeProjectModel(model, agent: agent, file: file))
            case .agentModel(let agent, let model): try await .init(file: client.setRoleModel(model, agent: agent, file: file))
            case .defaultAgent(let agent):
                if coordinator { try await .init(file: client.writeDefaultAgent(agent, file: file)) }
                else { try await .init(file: client.setDefaultAgent(agent, file: file)) }
            case .media(let edit): try await edit.save(file, api: client.api)
            }
        }

        /// An ambiguous POST is only recoverable by rereading the exact attempted bytes.
        nonisolated func saveCheckingWrite(using client: OCModelClient, reviewed file: OCFile,
                                          coordinator: Bool = false) async throws -> OCSettingsSaveReceipt {
            do { return try await save(using: client, reviewed: file, coordinator: coordinator) }
            catch let unconfirmed as OCFileSaveUnconfirmed {
                guard let saved = try? await OCFile.read(api: client.api, directory: file.directory, name: file.name),
                      saved.original == unconfirmed.attempted else { throw unconfirmed }
                return try await finishVerifiedSave(saved, using: client, coordinator: coordinator)
            }
        }

        nonisolated func finishVerifiedSave(_ saved: OCFile, using client: OCModelClient,
                                           coordinator: Bool = false) async throws -> OCSettingsSaveReceipt {
            if case .media(let edit) = self { return try await edit.finish(saved, api: client.api) }
            if case .projectModel = self { return .init(file: saved) }
            if coordinator, case .defaultAgent = self { return .init(file: saved) }
            try await client.confirmFile(saved, matches: matches)
            return .init(file: saved)
        }

        nonisolated func matches(_ config: OCValue) -> Bool {
            func matchesModel(_ value: OCValue, _ model: OCModelReference?) -> Bool {
                guard let model else { return value == .null }
                return OCModelReference(configured: value) == model
            }
            return switch self {
            case .defaultModel(let model): matchesModel(config["model"], model)
            case .projectModel(let model, let agent):
                OCModelClient.matchesProjectModel(model, agent: agent, in: config)
            case .agentModel(let agent, let model): matchesModel(config["agents"][agent]["model"], model)
            case .defaultAgent(let agent): config["default_agent"].string == agent
            case .media: false // The media page uses the verified file, not separate runtime model values.
            }
        }
    }
}

/// One queue per paired server and resolved configuration file. New views can
/// join a save that started in a shortcut or in another settings page.
@MainActor @Observable
final class OCModelSettingsSaveQueue {
    typealias Change = OCModelSettings.Change

    @MainActor
    final class Registry {
        private struct Key: Hashable {
            let directory: String
            let name: String
        }
        private var queues: [Key: OCModelSettingsSaveQueue] = [:]

        func queue(file: OCFile) -> OCModelSettingsSaveQueue {
            let key = Key(directory: file.directory, name: file.name)
            if let queue = queues[key] { return queue }
            let queue = OCModelSettingsSaveQueue()
            queues[key] = queue
            return queue
        }
    }

    private static var clock = 0

    static func readStamp() -> Int {
        clock += 1
        return clock
    }

    struct Failure {
        let change: Change
        let reviewed: OCFile
        let error: any Error
        var skippedChoices = false
        var requestID: UUID?

        var uncertain: Bool { error is OCFileSaveUnconfirmed }
        var needsReview: Bool { uncertain || (error as? OCError)?.status == 409 }
        var canRetry: Bool { !needsReview && !(error is OCConfigurationPending) }
        var justWaiting: Bool {
            guard let pending = error as? OCConfigurationPending else { return false }
            return pending.savedFile != nil && pending.additionalProblem == nil
        }

        func message(pausedChoices: Bool) -> String {
            let detail = if uncertain {
                String(localized: "This choice is unverified. Refresh to check whether it was saved.")
            } else if let pending = error as? OCConfigurationPending, let problem = pending.additionalProblem {
                problem
            } else if needsReview {
                error.localizedDescription
            } else {
                String(localized: "Couldn’t save the choice. \(error.localizedDescription)")
            }
            if pausedChoices { return detail + "\n" + String(localized: "Later choices are paused.") }
            if skippedChoices { return detail + "\n" + String(localized: "Later choices were not saved. Choose them again.") }
            return detail
        }
    }

    struct ProjectAgents {
        let initial: String?
        let inherited: String?
    }

    private struct Request {
        let change: Change
        let projectAgents: ProjectAgents?
        let id: UUID
    }

    private var pending: [Request] = []
    private var earlierFiles: [OCFile] = []
    private var confirmed: [Change.Key: Change] = [:]
    private var projectModelVerifiedAt: Int?
    private var projectAgentVerifiedAt: Int?
    private var mediaGrants: [OCSavedPermission]?
    private var mediaGrantIssue: OCMediaSettings.GrantIssue?
    private var updatedAt = 0
    private(set) var failure: Failure?
    private(set) var reconciling = false
    private(set) var file: OCFile?
    private(set) var completed = 0
    private(set) var lastVerifiedRequest: UUID?
    /// A slow or unavailable runtime read isn't a failure. Only a verified replacement of the choice is.
    private(set) var projectModelProblem: String?
    @ObservationIgnored private(set) var projectModelConfirmation: Task<Void, Never>?
    @ObservationIgnored private var confirmingProjectModel: Change?

    var saving: Bool { reconciling || (!pending.isEmpty && failure?.needsReview != true) }
    var paused: Bool { reconciling || failure?.needsReview == true }
    var message: String? {
        guard let failure, !failure.justWaiting else { return nil }
        return failure.message(pausedChoices: failure.uncertain && !pending.isEmpty)
    }
    var mediaMessage: String? {
        let details = [message, mediaGrantIssue?.additionalProblem].compactMap { $0 }
        return details.isEmpty ? nil : details.joined(separator: "\n")
    }

    func reportedMediaGrants(_ settings: OCMediaSettings) -> [OCSavedPermission] {
        mediaGrants ?? settings.saved
    }

    func reviewedMediaEdit(_ change: OCMediaSettings.Change, in settings: OCMediaSettings) -> OCMediaSettings.Edit {
        var reviewed = settings
        if settings.main != nil, file?.directory == settings.file.directory, file?.name == settings.file.name {
            reviewed.saved = reportedMediaGrants(settings)
        }
        return reviewed.edit(change)
    }

    func mediaSettings(basedOn settings: OCMediaSettings) -> OCMediaSettings {
        var base = (try? settings.displaying(file ?? settings.file, after: [])) ?? settings
        base.saved = reportedMediaGrants(settings)
        if let mediaGrantIssue { base.grantsKnown = mediaGrantIssue.active != nil }
        let uncertain = failure.flatMap { $0.uncertain ? $0.change : nil }
        let visible = [uncertain].compactMap { $0 } + pending.map(\.change)
        return visible.reduce(base) { value, change in
            guard case .media(let edit) = change else { return value }
            return (try? value.projecting(edit)) ?? value
        }
    }

    func displayed(_ key: Change.Key) -> Change? {
        if let failure, failure.uncertain, failure.change.key == key { return failure.change }
        return pending.last { $0.change.key == key }?.change ?? confirmed[key]
    }

    /// Settings can show the verified choice before the runtime catches up.
    /// Chat behavior should still use the native effective model.
    func projectModelSettingsChoice(in preferences: OCModelPreferences, readAt: Int) -> OCModelReference? {
        if case .projectModel(let model, _) = verifiedProjectModel(in: preferences, readAt: readAt) {
            return model ?? preferences.mainChoice
        }
        return preferences.projectChoice
    }

    func verifiedProjectModel(in preferences: OCModelPreferences, readAt: Int) -> Change? {
        guard let file, file.directory == preferences.file.directory, file.name == preferences.file.name,
              let change = confirmed[.model], case .projectModel(_, let agent) = change,
              let verifiedAt = projectModelVerifiedAt, preferences.projectAgent?.id == agent else { return nil }
        // An older summary can display the verified file even if that summary's exact bytes
        // would no longer be accepted for a write. Never cover up a newer conflicting read.
        return readAt < verifiedAt || change.matches(preferences.configured) ? change : nil
    }

    func verifiedProjectAgent(in preferences: OCModelPreferences, readAt: Int) -> Change? {
        guard let file, file.directory == preferences.file.directory, file.name == preferences.file.name,
              let change = confirmed[.defaultAgent], let verifiedAt = projectAgentVerifiedAt else { return nil }
        return readAt < verifiedAt || change.matches(preferences.configured) ? change : nil
    }

    func accepts(_ reviewed: OCFile) -> Bool {
        !reviewed.displayOnly && (file == nil || file == reviewed || earlierFiles.contains(reviewed))
    }

    func enqueue(_ change: Change, reviewed: OCFile, projectAgents: ProjectAgents? = nil, id: UUID = UUID()) -> Bool {
        guard !paused, accepts(reviewed) else { return false }
        let start = pending.isEmpty
        if file == nil { file = reviewed }
        pending.append(Request(change: change, projectAgents: projectAgents, id: id))
        updatedAt = Self.readStamp()
        return start
    }

    func retry(_ failure: Failure, projectAgents: ProjectAgents? = nil) -> Bool {
        guard failure.canRetry, !saving else { return false }
        guard file == failure.reviewed else {
            record(Failure(change: failure.change, reviewed: failure.reviewed,
                           error: OCError("The settings changed after this attempt. Refresh and choose again.", status: 409)))
            return false
        }
        return enqueue(failure.change, reviewed: failure.reviewed, projectAgents: projectAgents, id: failure.requestID ?? UUID())
    }

    func drain(using client: OCModelClient, coordinator: Bool = false) async {
        await drain(confirmingWith: client, coordinator: coordinator) { change, file in
            try await change.saveCheckingWrite(using: client, reviewed: file, coordinator: coordinator)
        }
    }

    func drain(confirmingWith client: OCModelClient? = nil, coordinator: Bool = false,
               save: (Change, OCFile) async throws -> OCSettingsSaveReceipt) async {
        guard failure?.needsReview != true, !pending.isEmpty else { return }
        defer { completed += 1 }
        while let request = pending.first, let file {
            let change = request.change
            do {
                if case .projectModel(_, let agent) = change, let starting = request.projectAgents {
                    let current: String?
                    if case .defaultAgent(let saved) = confirmed[.defaultAgent] { current = saved ?? starting.inherited }
                    else { current = starting.initial }
                    guard current == agent else {
                        throw OCError("The starting agent changed. Refresh and choose the project model again.", status: 409)
                    }
                }
                let receipt = try await save(change, file)
                accept(change, receipt: receipt)
                if coordinator, case .defaultAgent = change { projectAgentVerifiedAt = updatedAt }
                lastVerifiedRequest = request.id
                if let client { confirmProjectModel(change, saved: receipt.file, using: client) }
            } catch let grant as OCMediaSettings.GrantIssue {
                accept(change, receipt: .init(file: grant.file))
                recordMediaGrantIssue(grant)
            } catch {
                if let saved = (error as? OCConfigurationPending)?.savedFile { accept(change, receipt: .init(file: saved)) }
                var failure = Failure(change: change, reviewed: file, error: error, requestID: request.id)
                if failure.justWaiting { lastVerifiedRequest = request.id }
                failure.skippedChoices = failure.needsReview && !failure.uncertain && pending.count > 1
                record(failure)
                if failure.needsReview {
                    if failure.uncertain { pending.removeFirst() }
                    else { pending.removeAll() }
                    return
                }
            }
            pending.removeFirst()
        }
    }

    /// Reconcile without repeating the POST. Only exact read-back can resume
    /// dependent writes; a different document must be reviewed by the owner.
    func reconcile(using client: OCModelClient, coordinator: Bool = false) async {
        guard !reconciling, let failure, let uncertain = failure.error as? OCFileSaveUnconfirmed else { return }
        reconciling = true
        defer { reconciling = false; completed += 1 }
        let file = failure.reviewed
        guard let observed = try? await OCFile.read(api: client.api, directory: file.directory, name: file.name) else { return }
        guard observed.original == uncertain.attempted else {
            let skipped = !pending.isEmpty
            pending.removeAll()
            earlierFiles.removeAll()
            adopt(observed)
            record(Failure(change: failure.change, reviewed: file, error: OCError(
                "The refreshed file didn’t match the attempted save. Choose again after reviewing the settings.", status: 409
            ), skippedChoices: skipped))
            return
        }
        accept(failure.change, receipt: .init(file: observed))
        do {
            accept(failure.change, receipt: try await failure.change.finishVerifiedSave(observed, using: client, coordinator: coordinator))
            if coordinator, case .defaultAgent = failure.change {
                projectAgentVerifiedAt = updatedAt
                lastVerifiedRequest = failure.requestID
            }
            if case .projectModel = failure.change {
                lastVerifiedRequest = failure.requestID
                confirmProjectModel(failure.change, saved: observed, using: client)
            }
        } catch let grant as OCMediaSettings.GrantIssue {
            recordMediaGrantIssue(grant)
        } catch { record(Failure(change: failure.change, reviewed: observed, error: error)) }
        await drain(using: client, coordinator: coordinator)
    }

    func saveCoordinatorRouting(_ change: Change, reviewed: OCFile, projectAgents: ProjectAgents?,
                                request: UUID, using client: OCModelClient) async throws -> OCFile? {
        let before = failure?.requestID == request ? failure?.reviewed ?? reviewed : file ?? reviewed
        if let failure, failure.requestID == request {
            if failure.uncertain { await reconcile(using: client, coordinator: true) }
            else {
                guard retry(failure, projectAgents: projectAgents) else { throw failure.error }
                await drain(using: client, coordinator: true)
            }
        } else {
            guard !saving, !paused, enqueue(change, reviewed: reviewed, projectAgents: projectAgents, id: request) else {
                throw OCError("The settings changed. Reopen the Coordinator settings and choose again.")
            }
            await drain(using: client, coordinator: true)
        }
        guard lastVerifiedRequest == request, let file else {
            throw failure?.error ?? OCError("OpenCode didn’t confirm the saved project setting.")
        }
        return file == before ? nil : file
    }

    @discardableResult
    func didRead(_ source: OCFile, since stamp: Int, reviewing: Bool = false) -> Bool {
        guard !source.displayOnly, !saving, failure?.uncertain != true, stamp >= updatedAt else { return false }
        if reviewing {
            failure = nil
            projectModelProblem = nil
        }
        if source != file { earlierFiles.removeAll() }
        adopt(source)
        return true
    }

    func didReadMedia(_ settings: OCMediaSettings, since stamp: Int, reviewing: Bool = false) {
        guard didRead(settings.file, since: stamp, reviewing: reviewing), settings.main != nil else { return }
        adoptMediaGrants(settings.saved)
    }

    private func adoptMediaGrants(_ grants: [OCSavedPermission]) {
        mediaGrants = grants
        if var issue = mediaGrantIssue {
            issue.active = grants
            mediaGrantIssue = grants.contains(where: issue.check.covers) ? issue : nil
        }
    }

    private func recordMediaGrantIssue(_ issue: OCMediaSettings.GrantIssue) {
        if let active = issue.active { mediaGrants = active }
        mediaGrantIssue = issue
    }

    private func accept(_ change: Change, receipt: OCSettingsSaveReceipt) {
        let saved = receipt.file
        if let confirmingProjectModel, let config = try? saved.document.value, !confirmingProjectModel.matches(config) {
            // A later local save that replaces this choice isn't an external failure.
            projectModelConfirmation?.cancel()
            projectModelConfirmation = nil
            self.confirmingProjectModel = nil
        }
        let alreadySaved = file == saved
        if let file, file != saved {
            earlierFiles = Array((earlierFiles + [file]).suffix(8))
        }
        adopt(saved)
        if change.key != .media { confirmed[change.key] = change }
        if case .projectModel = change { projectModelVerifiedAt = updatedAt }
        if let grants = receipt.videoGrants { adoptMediaGrants(grants) }
        if let failure, failure.change.key == change.key,
           !alreadySaved || failure.change != change || !(failure.error is OCConfigurationPending) {
            self.failure = nil
        }
    }

    private func adopt(_ source: OCFile) {
        if let file, file != source, let config = try? source.document.value {
            confirmed = confirmed.filter { $0.value.matches(config) }
            if let failure, failure.justWaiting, !failure.change.matches(config) { self.failure = nil }
        }
        file = source
        updatedAt = Self.readStamp()
    }

    private func record(_ failure: Failure) {
        self.failure = failure
        updatedAt = Self.readStamp()
    }

    private func confirmProjectModel(_ change: Change, saved: OCFile, using client: OCModelClient) {
        guard case .projectModel = change else { return }
        projectModelConfirmation?.cancel()
        projectModelProblem = nil
        confirmingProjectModel = change
        // The existing file queue owns the follow-up, not the picker that initiated it.
        projectModelConfirmation = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.projectModelConfirmation = nil
                    self?.confirmingProjectModel = nil
                }
            }
            do {
                try await OCAPI.$readTimeout.withValue(5) {
                    try await client.confirmFile(saved, matches: change.matches)
                }
            } catch is OCConfigurationPending {
                guard !Task.isCancelled, let self, let baseline = self.file else { return }
                // A stalled reload or a failed read tells us nothing about the stored choice.
                let observed = try? await OCAPI.$readTimeout.withValue(5) {
                    try await OCFile.read(api: client.api, directory: saved.directory, name: saved.name)
                }
                guard let observed, observed.original != nil,
                      !Task.isCancelled, !self.saving, self.file == baseline, observed != saved,
                      let config = try? observed.document.value, !change.matches(config) else { return }
                self.earlierFiles.removeAll()
                self.adopt(observed)
                self.projectModelProblem = String(localized: "The saved project model was replaced on the server. Refresh to review the current choice.")
            } catch { /* Cancellation does not change a verified file choice. */ }
        }
    }
}
private struct OCModelSettingsForm: View {
    let api: OCAPI
    let directory: String
    let forProject: Bool
    /// The agents OpenCode runs by itself have a page of their own, which reads and saves like this one.
    var background = false
    var only: String?
    var projectSection: OCModelSettings.ProjectSection?
    var projectTitle: String?
    var chatComparison: ((OCModelPreferences) -> AnyView)?
    var coordinatorConversation: OCModelSettings.CoordinatorConversation?
    var projectBackup: OCModelSettings.ProjectBackup?
    var usageFacts: OCSettingsFacts?
    var offline: OCSettingsReconnect?
    var projectRoles: OCModelSettings.ProjectRoles?

    private enum ModelTarget: Identifiable {
        /// `newChats` and `newChatsFallback` name the agent whose own choice decides, if one does.
        case global, newChats(OCModelAgent), newChatsFallback(OCModelAgent?), role(OCModelAgent)

        var id: String {
            switch self {
            case .global: "default"
            case .newChats: "new-chats"
            case .newChatsFallback: "fallback"
            case .role(let agent): "agent-" + agent.id
            }
        }
    }

    private enum FallbackChange {
        case standard(OCModelReference?), agent(String, OCFallbackChoice), planLimit(OCPlanLimit)
    }

    @Environment(\.duetPalette) private var palette
    @Environment(\.ocSettingsJump) private var jump
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var preferences: OCModelPreferences?
    @State private var copyChecked = false
    /// Nil until the server is known to have the fallback plugin.
    @State private var fallbacks: OCFallbackSettings?
    @State private var fallbackLocation: FallbackRead?
    @State private var fallbackConfirmed: FallbackRead?
    @State private var hasFallbackRead = false
    @State private var limits: OCUsageLimits?
    /// Until the first answer, the row keeps room for its rings.
    @State private var limitsRead = false
    @State private var limitsNow = Date.now
    /// Counts returns from Plans and limits, where the fallbacks can change too.
    @State private var returns = 0
    @State private var readID: UUID? = UUID()
    @State private var latestRead: UUID?
    @State private var reviewingRead: UUID?
    @State private var target: ModelTarget?
    @State private var newChatDefault: Result<OCModelDefault?, any Error>?
    @State private var newChatRead = 0
    @State private var saving = false
    @State private var choices = OCModelSettingsSaveQueue()
    @State private var pageID = UUID()
    @State private var closeAfterSave: (page: UUID, request: UUID, target: String?, projectModel: Bool)?
    @State private var modelSavedInsideBackupPage: UUID?
    @State private var error: String?
    @State private var fallbackError: String?
    @Environment(\.dismiss) private var dismiss

    private var client: OCModelClient { OCModelClient(api: api) }
    private var projectFallbacks: OCFallbackSettings? {
        projectBackup.flatMap { $0.store.settings(in: $0.scope) }
    }
    private var saveError: String? {
        if let routing = coordinatorConversation?.thread.projectRouting, routing.problem != nil, !routing.needsFileReview {
            return fallbackError
        }
        if projectSection != nil, choices.failure?.justWaiting == true {
            return choices.failure?.error.localizedDescription
        }
        return choices.message ?? choices.projectModelProblem ?? fallbackError
    }
    private var choicesPaused: Bool {
        choices.paused || catalogs?.reloading == true || coordinatorConversation?.thread.projectRouting.inFlight != nil
    }
    private var displayOnly: Bool { preferences?.file.displayOnly != false }
    private struct FallbackRead: Equatable {
        let ticket: UUID
        let folder: String
    }
    private var fallbackRead: FallbackRead? {
        guard !forProject, readTrigger != nil, let fallbackLocation, fallbackLocation.ticket == latestRead else { return nil }
        return fallbackLocation
    }
    private var fallbackFresh: Bool { fallbackConfirmed != nil && fallbackConfirmed == fallbackRead }
    private var readTrigger: OCCatalogRead<UUID>? {
        guard offline == nil, catalogs?.reloading != true else { return nil }
        return readID.map { OCCatalogRead(scope: $0, revision: catalogs?.revision(
            .models, in: directory, including: preferences?.main?.directory ?? preferences?.file.directory
        )) }
    }
    private var limitsTrigger: OCCatalogRead<Int>? {
        guard offline == nil, !forProject, !background, catalogs?.reloading != true else { return nil }
        let revision = catalogs.map { catalogs in
            [.plugins, .limits, .limitsAccess].map { screen in
                catalogs.revision(screen, in: directory, including: preferences?.file.directory)
            }.max() ?? 0
        }
        return OCCatalogRead(scope: returns, revision: revision)
    }
    private var pickerRefresh: (@MainActor @Sendable () async -> Void)? {
        guard only != nil || projectSection == .model else { return nil }
        return { await refreshPicker() }
    }
    private var pickerRetry: (() -> Void)? {
        if let routing = coordinatorConversation?.thread.projectRouting, routing.problem != nil, !routing.needsFileReview {
            return nil
        }
        guard !choices.saving, choices.projectModelProblem != nil
            || choices.failure.map({ $0.needsReview || $0.canRetry }) == true else { return nil }
        return { tryAgain() }
    }

    var body: some View {
        Group {
            if let preferences, let target = directTarget(in: preferences) {
                modelAndBackup(target, preferences: preferences)
                    .id(target.id)
                    .disabled(catalogs?.reloading == true)
                    .onDisappear { pageID = UUID() }
            } else if preferences != nil, only != nil {
                ContentUnavailableView("Model choice unavailable", systemImage: "cpu")
            } else {
                list
            }
        }
        .task(id: api.scopeID) { await showSavedCopies() }
        .task(id: readTrigger) { [readTrigger] in
            if let readTrigger { await load(readTrigger.scope) }
        }
        .task(id: fallbackRead) { [fallbackRead] in
            if let fallbackRead { await loadFallbacks(fallbackRead) }
        }
        .task(id: projectBackup?.scope) {
            if let projectBackup, offline == nil { await projectBackup.store.load(projectBackup.scope, using: api) }
        }
        .onChange(of: choices.lastVerifiedRequest) { _, _ in closeVerifiedPicker() }
        .onChange(of: choices.completed) { _, _ in finishedSavingChoices() }
        .ocProjectDoneToolbar(disabled: saving || choices.saving || projectBackup?.store.saving == true)
    }

    private var roleList: OCModelSettings.RoleList {
        if background { return .background }
        if only != nil { return .workers }
        return projectSection == .other ? .additional : .agents
    }

    private func roleCoordinator(in preferences: OCModelPreferences) -> String? {
        forProject ? startingAgent(in: preferences)?.id : nil
    }

    private func currentRole(_ id: String, in preferences: OCModelPreferences) -> OCModelAgent? {
        roleList.agents(in: preferences.global, excluding: roleCoordinator(in: preferences)).first { $0.id == id }
    }

    private func directTarget(in preferences: OCModelPreferences) -> ModelTarget? {
        if projectSection == .model { return .global }
        return only.flatMap { currentRole($0, in: preferences) }.map(ModelTarget.role)
    }

    private var list: some View {
        ScrollViewReader { reader in
            ScrollView {
                modelRows.ocSettingsColumn().disabled(saving)
            }
            .task(id: preferences == nil ? nil : jump) {
                if preferences != nil, let jump {
                    await Task.yield()
                    if !Task.isCancelled { reader.scrollTo(jump.row, anchor: .center) }
                }
            }
        }
        .background(palette.background)
        .foregroundStyle(palette.ink)
        .safeAreaInset(edge: .top, spacing: 0) {
            if choices.failure != nil {
                problem.padding(.vertical, 8).background(palette.background)
            }
        }
        .navigationTitle(pageTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if choices.saving {
                ToolbarItem(placement: .primaryAction) { ProgressView("Saving choices…").controlSize(.small) }
            } else if saving {
                ToolbarItem(placement: .primaryAction) { ProgressView().controlSize(.small) }
            }
        }
        .task(id: limitsTrigger) { [limitsTrigger] in
            guard limitsTrigger != nil else { return }
            let latest = await OCUsageLimitsClient(api: api).limits(directory: directory, keeping: limits)
            if !Task.isCancelled {
                limitsNow = .now
                limits = latest
                limitsRead = true
                OCUsageRings.remember(latest)
            }
        }
        .task(id: limits?.claudeAccounts.isEmpty == false) {
            guard limits?.claudeAccounts.isEmpty == false else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: OCUsagePage.interval)
                if !Task.isCancelled { limitsNow = .now }
            }
        }
        .ocPage($target, onClose: { pageID = UUID() }) { selection in
            if let preferences, let selection = currentTarget(selection, in: preferences) {
                let pickerRead = newChatReadTrigger(selection, preferences: preferences)
                modelAndBackup(selection, preferences: preferences)
                .task(id: pickerRead) { [pickerRead] in
                    if pickerRead != nil { await readNewChatDefault(in: preferences.file.directory) }
                }
                .ocEscapeGoesBack()
                .ocProjectDoneToolbar(disabled: saving || choices.saving)
            } else {
                ContentUnavailableView("Model choice unavailable", systemImage: "cpu")
            }
        }
    }

    private func currentTarget(_ target: ModelTarget, in preferences: OCModelPreferences) -> ModelTarget? {
        switch target {
        case .global:
            return forProject || newChatModelOwner(in: preferences) == nil ? target : nil
        case .newChatsFallback(let agent):
            guard let fallbacks else { return nil }
            let owner = OCModelSettings.fallbackOwner(startingAgent(in: preferences), in: fallbacks)
            return owner?.id == agent?.id ? .newChatsFallback(owner) : nil
        case .newChats(let agent):
            guard let owner = newChatModelOwner(in: preferences), owner.id == agent.id else { return nil }
            return .newChats(owner)
        case .role(let agent):
            return currentRole(agent.id, in: preferences).map(ModelTarget.role)
        }
    }

    private func newChatModelOwner(in preferences: OCModelPreferences) -> OCModelAgent? {
        let agent = startingAgent(in: preferences)
        let choice = agent.flatMap { choices.displayed(.agent($0.id)) }
        return preferences.agentDecidingNewChats(starting: agent, model: choice.map(\.model) ?? agent?.model,
                                                hasOverride: choice.map { $0.model != nil })
    }

    private var modelRows: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let offline {
                offline
            } else if let preferences {
                if background {
                    backgroundAgents(preferences)
                } else if projectSection == .agent {
                    coordinatorAgent(preferences)
                    if let coordinatorConversation { OCProjectRoutingNotice(thread: coordinatorConversation.thread) }
                } else if projectSection == .other {
                    more(preferences)
                    agents(preferences)
                } else if forProject {
                    projectModel(preferences)
                    agents(preferences)
                    more(preferences)
                } else {
                    usage
                    newChats(preferences)
                    VStack(alignment: .leading, spacing: 6) {
                        agents(preferences)
                        if let projectRoles {
                            localRoles(projectRoles, main: preferences.global)
                        }
                    }
                    contextWindow(preferences)
                }
            } else if copyChecked, error == nil {
                ProgressView("Loading models…").frame(maxWidth: .infinity).padding(.vertical, 24)
            }
            if offline == nil, choices.failure == nil { problem }
        }
    }

    private var pageTitle: LocalizedStringKey {
        if background { return "Small jobs" }
        switch projectSection {
        case .agent: return "Agent"
        case .model: return "Model"
        case .other: return "Other models"
        case nil: return forProject ? "Models" : "Models & agents"
        }
    }

    @ViewBuilder private var problem: some View {
        if let message = saveError ?? error {
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(palette.warn)
                Button(choices.failure?.canRetry == true ? "Try again" : "Refresh") { tryAgain() }
                    .disabled(choices.saving)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Plans and limits

    @ViewBuilder private var usage: some View {
        let shared = usageFacts?.usage(in: directory, server: api.scopeID)
        let now = limits?.claudeAccounts.isEmpty == false ? limitsNow : .now
        let waiting = OCUsageRings.expected()
        let names = preferences.map { OCClaudeAccountNames($0.configured) }
        let rings = if usageFacts != nil {
            OCSettingsFacts.Usage.rings(shared, online: true, expected: waiting, now: now)
        } else if let limits {
            limits.plans.isEmpty ? nil : OCUsageRings.accounts(limits.gauges(accountNames: names, now: now))
        } else { limitsRead ? nil : waiting }
        if usageFacts != nil || limits != nil || rings != nil {
            let value = usageFacts != nil
                ? OCSettingsFacts.Usage.label(shared, online: true)
                : OCSettingsFacts.Usage.label(limits)
            OCSettingsGroup {
                NavigationLink {
                    OCUsagePage(api: api, directory: directory, initialLimits: shared?.limits ?? limits).ocEscapeGoesBack()
                        // A Mac keeps this page alive under it, so coming back alone wouldn't read again.
                        .onDisappear {
                            refresh()
                            returns += 1
                            let facts = usageFacts
                            Task { await facts?.readUsage(api, directory: directory) }
                        }
                } label: {
                    if let rings {
                        OCUsageRow(rings: rings, now: now).padding(.top, 11).padding(.bottom, 8)
                    } else {
                        OCSettingsLine(title: String(localized: "Plans and limits"), value: value)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Plans and limits")
                .accessibilityValue(rings?.spoken(now: now) ?? value)
                .accessibilityIdentifier("settings.usage")
            }
        }
    }

    // MARK: New chats

    @ViewBuilder private func coordinatorAgent(_ preferences: OCModelPreferences) -> some View {
        OCSettingsGroup(String(localized: "Coordinator"),
                        note: coordinatorConversation == nil
                            ? String(localized: "Also changes open chats that follow this setting.")
                            : String(localized: "Also updates this project’s main conversation.")) {
            projectStartingAgent(preferences)
        }
        projectModel(preferences)
        if let chatComparison { chatComparison(preferences).disabled(choices.saving || choices.paused || displayOnly) }
    }

    @ViewBuilder private func projectModel(_ preferences: OCModelPreferences) -> some View {
        let standard = preferences.global.nativeDefault?.displayName ?? String(localized: "Unavailable")
        let selection = choices.displayed(.model)
        let own = (selection.map(\.model) ?? preferences.projectModel) != nil
        let value = selection.map { $0.model ?? preferences.mainChoice } ?? preferences.projectChoice
        let backup = startingAgent(in: preferences).flatMap { projectFallbacks?.projectSummary($0.id, primary: value, catalog: preferences.global) }
        let note: String? = projectSection == .agent ? nil
            : (own ? String(localized: "Only here. Chats where you picked a model yourself keep it.")
                   : String(localized: "Pick a model to use another one here."))
        OCSettingsGroup(projectTitle, note: note) {
            choice("Model", value: value.map { $0.projectSettingsName(in: preferences.global) } ?? standard,
                   note: own ? nil : String(localized: "Same as main Settings"), next: backup?.next,
                   warning: backup?.warning, id: "models.project.model") { target = .global }
        }
    }

    @ViewBuilder private func newChats(_ preferences: OCModelPreferences) -> some View {
        let catalog = preferences.global
        let starting = startingAgent(in: preferences)
        let role = starting.flatMap { choices.displayed(.agent($0.id)) }
        let standard = choices.displayed(.model)
        let defaultModel = standard.map(\.model) ?? OCModelReference(configured: preferences.configured["model"])
        let deciding = newChatModelOwner(in: preferences)
        let picked = deciding.flatMap { visibleModel(for: $0, preferences: preferences) } ?? defaultModel
        let changed = role != nil || standard != nil || choices.displayed(.defaultAgent) != nil
        let name = changed ? picked.map(catalog.nameWithEffort) ?? String(localized: "OpenCode’s choice")
            : preferences.newChatName ?? String(localized: "Unavailable")
        let missing = picked.map { catalog.option($0)?.allows($0) != true } ?? false
        let primary = catalog.agents.filter(\.isPrimaryChoice)
        // Without the limits plugin there is no page about plans, so the choice stays here.
        let sharedLimits = usageFacts?.usage(in: directory, server: api.scopeID)?.limits
        let planLimit = OCModelSettings.showsPlanLimitInline(hasLimits: limits != nil, hasSharedLimits: sharedLimits != nil,
                                                  offersPlanLimit: fallbacks?.offersPlanLimit == true)
        let scope = String(localized: "Defaults for projects that follow this server’s settings. Open chats without an agent of their own follow their project’s agent.")
        let note = [scope, planLimit ? fallbacks?.planLimit.note : nil].compactMap { $0 }.joined(separator: "\n")
        OCSettingsGroup(String(localized: "Default coordinator"), note: note) {
            if primary.isEmpty {
                OCSettingsLine(title: String(localized: "Agent"), value: String(localized: "Unavailable"), indicator: nil)
            } else {
                startingAgent(preferences, choices: primary)
            }
            choice("Model", value: name,
                   warning: missing ? String(localized: "This model or effort isn’t available") : nil,
                   id: "models.settings.default") {
                newChatDefault = nil
                target = deciding.map(ModelTarget.newChats) ?? .global
            }
            if let fallbacks {
                // The agent new chats start with uses its own fallback, also when it has no model of its own.
                let owner = OCModelSettings.fallbackOwner(starting, in: fallbacks)
                let model = owner.map { fallbacks.model(for: $0.id) } ?? fallbacks.standard
                choice("Backup model", value: model.map { fallbackName($0, in: catalog) } ?? String(localized: "None"),
                       note: String(localized: "When the model can’t answer"),
                       warning: model.map { catalog.option($0)?.allows($0) != true } == true ? String(localized: "This model or effort isn’t available") : nil,
                       id: "models.settings.fallback") { target = .newChatsFallback(owner) }
            }
            if planLimit, let fallbacks {
                OCPlanLimitMenu(choice: Binding { fallbacks.planLimit } set: { applyFallback(.planLimit($0)) })
                    .disabled(!fallbackFresh || displayOnly)
                    .disabled(choices.saving)
            }
        }
    }

    private func choice(_ title: LocalizedStringResource, value: String, note: String? = nil, next: String? = nil,
                        warning: String? = nil, id: String,
                        action: @escaping () -> Void) -> some View {
        let name = String(localized: title)
        return Button(action: action) { OCSettingsLine(title: name, note: note, value: value, next: next, warning: warning) }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            .accessibilityValue([value, note, next, warning].compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier(id)
            .id(id)
    }

    // MARK: Agents

    @ViewBuilder private func agents(_ preferences: OCModelPreferences) -> some View {
        // A project's own model is already the model of the agent its chats start with.
        let additional = projectSection == .other
        let presented = roleList.agents(in: preferences.global, excluding: roleCoordinator(in: preferences))
        let background = !forProject && (preferences.global.agents.contains(where: \.hidden) || !preferences.unavailableRoleOverrides.isEmpty)
        if !presented.isEmpty || background {
            OCSettingsGroup(additional ? String(localized: "Additional agents")
                            : forProject ? String(localized: "Agents") : String(localized: "Agent models")) {
                ForEach(presented) { agent in agentRow(agent, preferences: preferences) }
                if !forProject { smallJobs(preferences) }
            }
        }
    }

    @ViewBuilder private func localRoles(_ project: OCModelSettings.ProjectRoles, main: OCModelCatalog) -> some View {
        let roles = project.catalog.agentsNotInMain(main.agents)
        if !roles.isEmpty {
            let names = roles.map(\.displayTitle).formatted(.list(type: .and))
            let note = roles.count == 1 ? String(localized: "\(project.name) also has its own role: \(names)")
                : String(localized: "\(project.name) also has its own roles: \(names)")
            NavigationLink { project.open(roles) } label: {
                HStack(spacing: 6) {
                    Text(verbatim: note).multilineTextAlignment(.leading)
                    Image(systemName: "chevron.forward").accessibilityHidden(true)
                }
                .font(.footnote).foregroundStyle(palette.muted)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the project’s model settings")
            .accessibilityIdentifier("models.settings.projectRoles")
            .padding(.horizontal, 16)
        }
    }

    private func agentRow(_ agent: OCModelAgent, preferences: OCModelPreferences) -> some View {
        let catalog = preferences.global
        let configured = selectedModel(for: agent.id, preferences: preferences)
        let selection = visibleModel(for: agent, preferences: preferences)
        let value = selection.map(catalog.nameWithEffort) ?? automaticModel(agent)
        let unavailable = selection.map { catalog.option($0)?.allows($0) != true } ?? false
        let projectSummary = projectFallbacks?.projectSummary(agent.id, primary: selection, catalog: catalog)
        let fallback = forProject ? projectSummary?.next : agentFallback(agent, catalog: catalog)
        let warning = projectSummary?.warning ?? (unavailable ? String(localized: "This model or effort isn’t available") : nil)
        let note: String? = if forProject && configured != nil {
            String(localized: "Only here")
        } else if !forProject && agent.id == preferences.agentDecidingNewChats?.id {
            String(localized: "Supplies the default coordinator model")
        } else { agent.purpose }
        return Button { target = .role(agent) } label: {
            OCSettingsLine(title: agent.displayTitle, note: note, noteLineLimit: 2, value: value, next: fallback,
                           warning: warning)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(agent.displayTitle)
        .accessibilityValue([unavailable ? String(localized: "\(value), not available") : value, fallback, projectSummary?.warning]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(note ?? "")
        .accessibilityIdentifier("models.settings.agent." + agent.id)
        .id("models.settings.agent." + agent.id)
    }

    // MARK: The rest

    @ViewBuilder private func more(_ preferences: OCModelPreferences) -> some View {
        let primary = preferences.global.agents.filter(\.isPrimaryChoice)
        OCSettingsGroup {
            if primary.count > 1 && projectSection != .other { startingAgent(preferences, choices: primary) }
            windows(preferences)
            media(preferences)
            smallJobs(preferences)
        }
    }

    @ViewBuilder private func contextWindow(_ preferences: OCModelPreferences) -> some View {
        OCSettingsGroup {
            windows(preferences)
            media(preferences)
        }
    }

    private func media(_ preferences: OCModelPreferences) -> some View {
        NavigationLink {
            OCMediaSettingsPage(api: api, project: forProject ? directory : nil, modelAgents: preferences.global.agents).ocEscapeGoesBack()
        } label: {
            OCSettingsLine(title: String(localized: "Pictures and videos"), note: String(localized: "The models that make them"))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("models.settings.media")
    }

    @ViewBuilder private func windows(_ preferences: OCModelPreferences) -> some View {
        if !preferences.global.models.isEmpty {
            NavigationLink {
                OCContextWindowList(api: api, directory: directory, forProject: forProject, preferences: preferences).ocEscapeGoesBack()
            } label: {
                OCSettingsLine(title: String(localized: "Context window"), note: String(localized: "How much each model remembers"))
            }
            .buttonStyle(.plain)
            .disabled(choices.saving)
            .accessibilityIdentifier("models.settings.context")
        }
    }

    /// The agents OpenCode runs by itself share one row, with their model beside it when they have the same one.
    @ViewBuilder private func smallJobs(_ preferences: OCModelPreferences) -> some View {
        let agents = preferences.global.agents.filter(\.hidden)
        if !agents.isEmpty || !preferences.unavailableRoleOverrides.isEmpty {
            let models = Set(agents.map { $0.model?.key })
            let value: String? = models.count > 1 ? String(localized: "Different models")
                : agents.first?.model.map(preferences.global.displayName) ?? String(localized: "Automatic")
            NavigationLink {
                OCModelSettingsForm(api: api, directory: directory, forProject: forProject, background: true).ocEscapeGoesBack()
            } label: {
                OCSettingsLine(title: String(localized: "Small jobs"), note: String(localized: "Titles and summaries"), value: value)
            }
            .buttonStyle(.plain)
            .disabled(choices.saving)
            .accessibilityIdentifier("models.settings.background")
        }
    }

    private func configuredStartingAgent(in preferences: OCModelPreferences) -> String? {
        if case .defaultAgent(let id) = choices.displayed(.defaultAgent) { return id }
        return preferences.configured["default_agent"].string
    }

    @ViewBuilder private func projectStartingAgent(_ preferences: OCModelPreferences) -> some View {
        let agents = preferences.global.agents.filter(\.isPrimaryChoice)
        let selected = configuredStartingAgent(in: preferences)
        if agents.isEmpty {
            OCSettingsLine(title: String(localized: "Agent"), value: String(localized: "Unavailable"), indicator: nil)
        } else if let selected, !agents.contains(where: { $0.id == selected }) {
            // Keep an unavailable configured agent distinct from inheriting the main setting.
            startingAgent(preferences, choices: agents)
        } else {
            let options: [String?] = agents.map(\.id) + [nil]
            VStack(alignment: .leading, spacing: 8) {
                OCSettingsSegments(title: String(localized: "Agent"), options: options, label: { id in
                    agents.first { $0.id == id }.map(\.displayTitle) ?? String(localized: "Same as main Settings")
                }, selection: Binding(get: { selected }, set: { id in
                    guard id != selected else { return }
                    apply(.defaultAgent(id), reviewed: preferences.file)
                }))
                if selected == nil, let agent = startingAgent(in: preferences) {
                    Text("Using \(agent.displayTitle).")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            .disabled(choicesPaused || displayOnly || catalogs?.reloading == true)
            .accessibilityIdentifier("models.settings.agent")
            .id("models.settings.agent")
        }
    }

    private func startingAgent(_ preferences: OCModelPreferences, choices: [OCModelAgent]) -> some View {
        let selected = configuredStartingAgent(in: preferences)
        let effective = projectSection == .agent ? preferences.projectAgent : startingAgent(in: preferences)
        return Menu {
            defaultAgentChoice(nil, name: forProject ? String(localized: "Same as main Settings") : String(localized: "OpenCode’s choice"), selected: selected, file: preferences.file)
            ForEach(choices) { defaultAgentChoice($0.id, name: $0.displayTitle, selected: selected, file: preferences.file) }
        } label: {
            OCSettingsLine(title: forProject && projectSection != .agent ? String(localized: "Agent for new chats") : String(localized: "Agent"),
                           value: effective.map(\.displayTitle)
                               ?? (self.choices.displayed(.defaultAgent) != nil ? String(localized: "OpenCode’s choice") : String(localized: "Unavailable")),
                           indicator: "chevron.up.chevron.down")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(choicesPaused || displayOnly || catalogs?.reloading == true)
        .accessibilityIdentifier("models.settings.agent")
        .id("models.settings.agent")
    }

    private func startingAgent(in preferences: OCModelPreferences) -> OCModelAgent? {
        guard case .defaultAgent(let id) = choices.displayed(.defaultAgent) else { return preferences.global.defaultAgent }
        guard let id else { return forProject ? preferences.main?.catalog.defaultAgent : preferences.global.defaultAgent }
        return preferences.global.agents.first { $0.id == id }
    }

    private func visibleModel(for agent: OCModelAgent, preferences: OCModelPreferences) -> OCModelReference? {
        guard let selection = choices.displayed(.agent(agent.id)) else { return preferences.agentModel(agent) }
        return selection.model ?? preferences.main?.catalog.agents.first { $0.id == agent.id }?.model
    }

    private func selectedModel(for agent: String, preferences: OCModelPreferences) -> OCModelReference? {
        choices.displayed(.agent(agent)).map(\.model) ?? OCModelReference(configured: preferences.configured["agents"][agent]["model"])
    }

    @ViewBuilder private func backgroundAgents(_ preferences: OCModelPreferences) -> some View {
        let agents = roleList.agents(in: preferences.global, excluding: roleCoordinator(in: preferences))
        let gone = preferences.unavailableRoleOverrides.filter { choices.displayed(.agent($0)) == nil }
        if !agents.isEmpty {
            OCSettingsGroup(note: String(localized: "OpenCode does this work on its own, so a small, quick model is enough.")) {
                ForEach(agents) { agentRow($0, preferences: preferences) }
            }
        }
        if !gone.isEmpty {
            OCSettingsGroup(String(localized: "Unused model choices"),
                            note: String(localized: "A model is still set for these. Clearing it changes nothing else.")) {
                ForEach(gone, id: \.self) { unavailableRow($0, preferences: preferences) }
            }
        }
        if agents.isEmpty, gone.isEmpty {
            Text("Nothing to set here.").foregroundStyle(palette.muted).padding(.horizontal, 16)
        }
    }

    private func unavailableRow(_ agent: String, preferences: OCModelPreferences) -> some View {
        let reference = OCModelReference(configured: preferences.configured["agents"][agent]["model"])
        let title = OCModelAgent.displayTitle(for: agent)
        return HStack(spacing: 0) {
            OCSettingsLine(title: title, note: reference.map(preferences.global.displayName), indicator: nil)
            Button("Clear") { apply(.agentModel(agent, nil), reviewed: preferences.file) }
                .disabled(choicesPaused)
                .foregroundStyle(palette.accentInk).buttonStyle(.plain)
                .frame(minWidth: 44, minHeight: 44).padding(.trailing, 16)
                .accessibilityLabel("Clear the model for \(title)")
        }
    }

    /// The row and the picker call the same choice by the same name.
    private func automaticModel(_ agent: OCModelAgent) -> String {
        agent.hidden ? String(localized: "Automatic") : String(localized: "Same as chat")
    }

    private func automaticChoice(_ agent: OCModelAgent, preferences: OCModelPreferences) -> String {
        guard let main = preferences.main else { return automaticModel(agent) }
        let model = main.catalog.agents.first { $0.id == agent.id }?.model
        return sameAsMain(model.map { fallbackName($0, in: main.catalog) } ?? automaticModel(agent))
    }

    private func sameAsMain(_ value: String) -> String { String(localized: "Same as main Settings (\(value))") }

    private func defaultAgentChoice(_ id: String?, name: String, selected: String?, file: OCFile) -> some View {
        Button {
            let change = OCModelSettings.Change.defaultAgent(id)
            apply(change, reviewed: file)
        } label: {
            if id == selected { Label(name, systemImage: "checkmark") }
            else { Text(verbatim: name) }
        }
    }

    private func modelPage(_ target: ModelTarget, preferences: OCModelPreferences) -> OCModelChoiceSheet {
        // The page can stay open across saves, so write to the file as it is now.
        let file = preferences.file
        let retryTitle: LocalizedStringKey = choices.failure?.needsReview == true || choices.projectModelProblem != nil ? "Refresh" : "Try again"
        switch target {
        case .global where forProject:
            let main = preferences.mainChoice.flatMap { choice in preferences.main.map { fallbackName(choice, in: $0.catalog) } }
            let selection = choices.displayed(.model).map(\.model) ?? preferences.projectModel
            let agent = startingAgent(in: preferences)
            return OCModelChoiceSheet(isPage: true, title: String(localized: "Model"), models: preferences.global.models,
                                      selected: selection,
                                      automaticTitle: main.map(sameAsMain) ?? String(localized: "Same as main Settings"),
                                      profile: api.baseURL.absoluteString, showsDefault: false,
                                      supportsEffort: true, windows: choices.saving || displayOnly ? nil : api, windowsProject: directory, onWindowChange: windowChanged,
                                      saving: saving, savingChoice: choices.saving, choicesPaused: choicesPaused || displayOnly, error: saveError ?? error,
                                      refresh: { await refreshPicker() }, retry: pickerRetry,
                                      retryTitle: retryTitle,
                                      context: AnyView(projectModelContext(preferences, starting: agent))) {
                guard coordinatorConversation == nil || $0 != selection else { return }
                apply(.projectModel($0, agent: agent?.id), reviewed: file,
                      leaving: $0?.key != selection?.key)
            }
        case .global:
            let current = OCModelSettings.newChatPickerDefault(in: preferences, read: newChatDefault)
            let displayedDefault = current.model ?? (current.loading ? preferences.global.nativeDefault : nil)
            let change = choices.displayed(.model)
            let note: String? = if current.loading && displayedDefault == nil {
                String(localized: "Loading model…")
            } else if preferences.configured["model"] == .null {
                String(localized: "Nothing is picked, so new chats use the model from your latest chat.")
            } else { nil }
            return OCModelChoiceSheet(isPage: true, title: String(localized: "Model for new chats"), models: preferences.global.models,
                                      selected: change.map(\.model) ?? OCModelReference(configured: preferences.configured["model"]),
                                      automaticTitle: String(localized: "OpenCode’s choice"), profile: api.baseURL.absoluteString,
                                      nativeDefault: change == nil ? displayedDefault : nil, defaultNote: change == nil ? note : nil,
                                      windows: choices.saving || displayOnly ? nil : api, onWindowChange: windowChanged,
                                      loading: preferences.global.models.isEmpty && change == nil && current.loading,
                                      savingChoice: choices.saving, choicesPaused: choicesPaused || displayOnly,
                                      error: saveError ?? current.error,
                                      retry: pickerRetry ?? (current.error == nil ? nil : { newChatRead += 1 }),
                                      retryTitle: retryTitle) { apply(.defaultModel($0), reviewed: file) }
        case .newChatsFallback(let agent):
            // Only reachable while the server has the fallback plugin.
            return fallbackPicker(agent, model: preferences.agentDecidingNewChats?.model ?? preferences.global.defaultModel,
                                  catalog: preferences.global)
        case .newChats(let agent), .role(let agent):
            let selected = selectedModel(for: agent.id, preferences: preferences)
            let starts = if case .newChats = target { true } else { false }
            let name = agent.displayTitle
            return OCModelChoiceSheet(isPage: true,
                                      title: starts ? String(localized: "Model for new chats") : String(localized: "Model for \(name)"),
                                      models: preferences.global.models, selected: selected,
                                      automaticTitle: starts ? String(localized: "OpenCode’s choice") : automaticChoice(agent, preferences: preferences),
                                      profile: api.baseURL.absoluteString, showsDefault: false,
                                      supportsEffort: true, windows: choices.saving || displayOnly ? nil : api, windowsProject: forProject ? directory : nil,
                                      onWindowChange: windowChanged,
                                      saving: saving, savingChoice: choices.saving, choicesPaused: choicesPaused || displayOnly, error: saveError ?? error,
                                      refresh: pickerRefresh, retry: pickerRetry,
                                      retryTitle: retryTitle,
                                      context: forProject && only != nil
                                          ? AnyView(modelScope(nil, note: String(localized: "Only for \(name) in this project."))) : nil) {
                if case .role = target {
                    guard let latest = self.preferences,
                          roleList.canChoose(agent.id, in: latest, excluding: roleCoordinator(in: latest)) else { return }
                }
                apply(.agentModel(agent.id, $0), reviewed: file, leaving: $0?.key != selected?.key)
            }
        }
    }

    private func projectModelContext(_ preferences: OCModelPreferences, starting agent: OCModelAgent?) -> some View {
        let project = projectTitle ?? String(localized: "this project")
        let heading = agent.map { String(localized: "Coordinator · \($0.displayTitle)") }
        let note = if let agent {
            coordinatorConversation == nil
                ? String(localized: "Sets the model for \(project) and the \(agent.displayTitle) agent. It won’t replace a model chosen in a chat.")
                : String(localized: "Sets the model for \(project) and the \(agent.displayTitle) agent. It also updates this project’s main conversation.")
        } else if coordinatorConversation != nil {
            String(localized: "Sets the model for \(project) and updates its main conversation.")
        } else {
            String(localized: "Sets the model for \(project). It won’t replace a model chosen in a chat.")
        }
        return VStack(alignment: .leading, spacing: 16) {
            modelScope(heading, note: note)
            if let coordinatorConversation { OCProjectRoutingNotice(thread: coordinatorConversation.thread) }
            if let chatComparison { chatComparison(preferences).disabled(choices.saving || choices.paused || displayOnly) }
        }
    }

    private func modelScope(_ title: String?, note: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title {
                Text(verbatim: title).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            Text(verbatim: note).font(.footnote).foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func fallbackName(_ reference: OCModelReference, in catalog: OCModelCatalog) -> String {
        catalog.nameWithEffort(reference)
    }

    @ViewBuilder private func modelAndBackup(_ target: ModelTarget, preferences: OCModelPreferences) -> some View {
        if let projectBackup, let page = projectFallbackPage(target, preferences: preferences, backup: projectBackup) {
            page
        } else if let fallbacks, let page = fallbackPage(target, preferences: preferences, fallbacks: fallbacks) {
            page
        } else {
            modelPage(target, preferences: preferences)
        }
    }

    private func agentFallback(_ agent: OCModelAgent, catalog: OCModelCatalog) -> String? {
        guard let fallbacks, OCFallbackSettings.covers(agent) else { return nil }
        if let model = fallbacks.model(for: agent.id) { return String(localized: "Then \(fallbackName(model, in: catalog))") }
        // Nothing is switched off when there is no default to switch off.
        return fallbacks.standard == nil ? nil : String(localized: "Fallback off")
    }

    /// The model that takes over, for one agent or for everything without a choice of its own.
    private func fallbackPicker(_ agent: OCModelAgent?, model: OCModelReference?, catalog: OCModelCatalog) -> OCModelChoiceSheet {
        let choice = agent.flatMap { fallbacks?.choice($0.id) }
        let inherits = agent.map { OCFallbackSettings.inherits($0.id) } ?? false
        let shared = inherits ? fallbacks?.standard : nil
        let automatic = !inherits ? String(localized: "No fallback")
            : shared.map { String(localized: "Same as new chats, \(fallbackName($0, in: catalog))") } ?? String(localized: "Same as new chats")
        let save = { (choice: OCFallbackChoice) in
            applyFallback(agent.map { FallbackChange.agent($0.id, choice) } ?? FallbackChange.standard(choice.reference))
        }
        return OCModelChoiceSheet(
            isPage: true, title: String(localized: "Backup model"), models: catalog.models.filter { $0.id != model?.key },
            selected: agent == nil ? fallbacks?.standard : choice?.reference, automaticTitle: automatic,
            profile: api.baseURL.absoluteString, showsDefault: false, supportsEffort: true,
            offTitle: inherits ? String(localized: "No fallback") : nil, isOff: choice == .off,
            turnOff: inherits ? { save(.off) } : nil, saving: saving || choices.saving,
            choicesPaused: displayOnly || !fallbackFresh, error: saveError
        ) { save($0.map(OCFallbackChoice.model) ?? .inherit) }
    }

    private func projectFallbackPage(_ target: ModelTarget, preferences: OCModelPreferences,
                                     backup: OCModelSettings.ProjectBackup) -> OCModelFallbackPage? {
        let agent: OCModelAgent?
        let primary: OCModelReference?
        let title: String
        let automatic: String
        let context: AnyView?
        let catalog = preferences.global
        switch target {
        case .global:
            agent = startingAgent(in: preferences)
            primary = choices.displayed(.model).map { $0.model ?? preferences.mainChoice } ?? preferences.projectChoice
            title = projectSection == .model ? String(localized: "Coordinator") : String(localized: "Model")
            automatic = String(localized: "Same as main Settings")
            context = AnyView(projectModelContext(preferences, starting: agent))
        case .role(let selected):
            guard let current = catalog.agents.first(where: { $0.id == selected.id }), OCFallbackSettings.covers(current) else { return nil }
            agent = current
            primary = visibleModel(for: current, preferences: preferences)
            title = current.displayTitle
            automatic = automaticModel(current)
            context = only == nil ? nil : AnyView(modelScope(nil, note: String(localized: "Only for \(title) in this project.")))
        default:
            return nil
        }
        let status = backup.store.status(in: backup.scope)
        let settings = projectFallbacks
        let visibleAgent = agent.flatMap { OCFallbackSettings.covers($0) ? $0 : nil }
        let summary = visibleAgent.flatMap { settings?.projectSummary($0.id, primary: primary, catalog: catalog) }
        let picker = visibleAgent.flatMap { agent in
            settings.flatMap { saved in
                projectFallbackPicker(agent.id, model: primary, settings: saved, catalog: catalog, backup: backup)
            }
        }
        let statusNote: String?
        let error: String?
        switch status {
        case .loading:
            statusNote = nil
            error = nil
        case .notInstalled:
            statusNote = String(localized: "Install the Fallback plugin to set a project backup.")
            error = nil
        case .settings(let saved):
            statusNote = saved.projectSessionID == nil ? String(localized: "Update the Fallback plugin to set a project backup.") : nil
            error = nil
        case .failed(let message):
            statusNote = nil
            error = message
        }
        let phase: String = if let summary { summary.value }
            else if visibleAgent == nil || error != nil || statusNote != nil { String(localized: "Unavailable") }
            else { String(localized: "Checking…") }
        let reference = visibleAgent.flatMap { settings?.projectModel(for: $0.id) }
        let unavailable = primary.map { catalog.option($0)?.allows($0) != true } ?? false
        let policy = visibleAgent.map { agent in
            String(localized: "Backup for \(agent.displayTitle) in this project. When a plan runs out still follows the server setting.")
        }
        return OCModelFallbackPage(
            title: title,
            model: .init(value: primary.map(catalog.nameWithEffort) ?? automatic,
                         detail: primary.map { OCProviderName.title($0.providerID) },
                         warning: unavailable ? String(localized: "Model or effort unavailable") : nil,
                         picker: modelPage(target, preferences: preferences)),
            fallback: .init(value: phase, detail: reference.map { OCProviderName.title($0.providerID) },
                            warning: summary?.warning, picker: picker),
            notes: [statusNote ?? (summary == nil ? nil : policy)].compactMap { $0 },
            saving: backup.store.saving || catalogs?.reloading == true,
            error: error ?? backup.store.saveError ?? saveError,
            retry: error == nil ? nil : { Task { await backup.store.load(backup.scope, using: api, refresh: true) } },
            context: context, modelSaved: modelSavedInsideBackupPage
        )
    }

    private func projectFallbackPicker(_ agent: String, model: OCModelReference?, settings: OCFallbackSettings,
                                       catalog: OCModelCatalog, backup: OCModelSettings.ProjectBackup) -> OCModelChoiceSheet? {
        guard settings.projectSessionID == backup.scope.session else { return nil }
        let choice = settings.projectChoice(agent)
        let shared = settings.model(for: agent).map(catalog.nameWithEffort) ?? String(localized: "No backup")
        let save = { (choice: OCFallbackChoice) in
            guard !displayOnly, !choicesPaused, !choices.saving else { return }
            Task { await backup.store.save(choice, agent: agent, reviewed: settings, in: backup.scope, using: api) }
        }
        return OCModelChoiceSheet(
            isPage: true, title: String(localized: "Backup model"), models: catalog.models.filter { $0.id != model?.key },
            selected: choice.reference, automaticTitle: String(localized: "Same as everywhere, \(shared)"),
            profile: api.baseURL.absoluteString, showsDefault: false, supportsEffort: true,
            offTitle: String(localized: "No fallback"), isOff: choice == .off,
            turnOff: { save(.off) }, saving: backup.store.saving || choices.saving,
            choicesPaused: displayOnly || choicesPaused, error: backup.store.saveError
        ) { save($0.map(OCFallbackChoice.model) ?? .inherit) }
    }

    /// An agent's model and its fallback on one page.
    private func fallbackPage(_ target: ModelTarget, preferences: OCModelPreferences,
                              fallbacks: OCFallbackSettings) -> OCModelFallbackPage? {
        guard case .role(let selected) = target, OCFallbackSettings.covers(selected) else { return nil }
        let catalog = preferences.global
        // The row was tapped before a save, so read the agent again.
        let agent = catalog.agents.first { $0.id == selected.id } ?? selected
        let model = visibleModel(for: agent, preferences: preferences)
        let fallback = fallbacks.model(for: agent.id)
        let warning = String(localized: "Model or effort unavailable")
        let unavailable = { (reference: OCModelReference?) in
            reference.map { catalog.option($0)?.allows($0) != true } ?? false
        }
        var notes = choices.saving ? [String(localized: "Saving choices…")] : []
        if fallback == nil || fallback?.key != model?.key {
            notes.append(String(localized: "\(agent.displayTitle) can continue on the backup when its model can’t answer. For subscription limits, the When a plan runs out setting decides."))
            if let model {
                notes.append(String(localized: "It tries \(catalog.displayName(model)) again after 10 minutes, or after an hour if it hit a limit."))
            }
        }
        return OCModelFallbackPage(
            title: agent.displayTitle,
            model: .init(value: model.map { fallbackName($0, in: catalog) } ?? automaticModel(agent),
                         detail: model.map { OCProviderName.title($0.providerID) },
                         warning: unavailable(model) ? warning : nil, picker: modelPage(target, preferences: preferences)),
            fallback: .init(value: fallback.map { fallbackName($0, in: catalog) } ?? String(localized: "None"),
                            detail: fallback.map { OCProviderName.title($0.providerID) },
                            warning: OCModelSettings.fallbackWarning(fallback, primary: model, in: catalog),
                            picker: fallbackPicker(agent, model: model, catalog: catalog)),
            notes: notes, saving: saving, error: saveError ?? error
        )
    }

    private func applyFallback(_ change: FallbackChange) {
        guard !saving, !choices.saving, catalogs?.reloading != true, !displayOnly, fallbackFresh,
              let fallbacks, let folder = fallbackRead?.folder, folder == preferences?.file.directory else { return }
        saving = true
        // A read that is still on its way would bring back the old fallbacks.
        readID = nil
        fallbackError = nil
        let client = OCFallbackClient(api: api)
        Task {
            let copies = OCSettingsDisplayCopies.shared, key = fallbackCopyKey
            let ticket = await copies.begin(for: key)
            defer { if let ticket { Task { await copies.cancel(ticket) } } }
            do {
                let models = self.client
                switch change {
                case .standard(let model): try await models.validateBackup(model, directory: folder)
                case .agent(let agent, let choice): try await models.validateBackup(choice.reference, agent: agent, directory: folder)
                case .planLimit: break
                }
                self.fallbacks = switch change {
                case .standard(let model): try await client.setStandard(model, after: fallbacks, directory: folder)
                case .agent(let agent, let choice): try await client.set(choice, agent: agent, after: fallbacks, directory: folder)
                case .planLimit(let choice): try await client.setPlanLimit(choice, after: fallbacks, directory: folder)
                }
                if let ticket { await copies.save(OCFallbackSettingsCopy(self.fallbacks), for: key, ticket: ticket) }
            } catch {
                fallbackError = error.localizedDescription
                if let current = try? await client.settings(directory: folder) { self.fallbacks = current }
            }
            saving = false
            readID = UUID()
        }
    }

    private func load(_ id: UUID) async {
        guard readID == id, !choices.saving, !Task.isCancelled else { return }
        let ticket = UUID()
        let stamp = OCModelSettingsSaveQueue.readStamp()
        latestRead = ticket
        error = nil
        let copies = OCSettingsDisplayCopies.shared
        let key = api.modelSettingsCopyKey(directory: directory, project: forProject)
        let copyTicket = await copies.begin(for: key)
        defer { if let copyTicket { Task { await copies.cancel(copyTicket) } } }
        do {
            let updated: OCModelPreferences
            if forProject {
                updated = try await client.projectPreferences(directory: directory)
            } else {
                let file = try await OCGlobalConfig(api: api).file()
                guard readID == id, latestRead == ticket, !Task.isCancelled else { return }
                fallbackLocation = .init(ticket: ticket, folder: file.directory)
                updated = try await client.preferences(directory: directory, file: file)
            }
            guard readID == id, latestRead == ticket, !Task.isCancelled else { return }
            let queue = catalogs?.modelSettingsSaves.queue(file: updated.file) ?? choices
            let reviewing = reviewingRead == id
            let accepted = queue.didRead(updated.file, since: stamp, reviewing: reviewing)
            if accepted, reviewing {
                coordinatorConversation?.thread.projectRouting.didReviewFile()
            }
            choices = queue
            if accepted {
                reviewingRead = nil
                preferences = updated
                if let copyTicket { await copies.save(OCModelPreferencesCopy(updated), for: key, ticket: copyTicket) }
            } else if preferences == nil, queue.file == updated.file {
                preferences = updated
            }
        } catch {
            if readID == id, latestRead == ticket, !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private var fallbackCopyKey: OCSettingsDisplayCopies.Key {
        api.settingsCopyKey(surface: "main-backups", directory: directory)
    }

    private func showSavedCopies() async {
        let copies = OCSettingsDisplayCopies.shared
        if !forProject {
            let backup = await copies.load(OCFallbackSettingsCopy.self, for: fallbackCopyKey)
            if !Task.isCancelled, !hasFallbackRead, fallbacks == nil { fallbacks = backup?.settings }
        }
        let key = api.modelSettingsCopyKey(directory: directory, project: forProject)
        let copy = await copies.load(OCModelPreferencesCopy.self, for: key)
        guard !Task.isCancelled else { return }
        if preferences == nil { preferences = copy?.display }
        copyChecked = true
    }

    private func loadFallbacks(_ read: FallbackRead) async {
        fallbackConfirmed = nil
        let copies = OCSettingsDisplayCopies.shared, key = fallbackCopyKey
        let copyTicket = await copies.begin(for: key)
        do {
            let saved = try await OCFallbackClient(api: api).settings(directory: read.folder)
            if !Task.isCancelled, fallbackRead == read {
                fallbacks = saved
                hasFallbackRead = true
                fallbackConfirmed = read
                if let copyTicket { await copies.save(OCFallbackSettingsCopy(saved), for: key, ticket: copyTicket) }
                return
            }
        } catch {
            if !Task.isCancelled, fallbackRead == read { fallbackError = error.localizedDescription }
        }
        if let copyTicket { await copies.cancel(copyTicket) }
    }

    private func newChatReadTrigger(_ target: ModelTarget, preferences: OCModelPreferences) -> OCCatalogRead<Int>? {
        guard case .global = target, !forProject, !preferences.file.displayOnly, preferences.configured["model"] == .null,
              catalogs?.reloading != true else { return nil }
        return OCCatalogRead(scope: newChatRead, revision: catalogs?.revision(.models, in: preferences.file.directory))
    }

    private func readNewChatDefault(in directory: String) async {
        guard !Task.isCancelled else { return }
        // OpenCode uses the latest chat here, which can change without a catalog event.
        newChatDefault = nil
        do {
            let model = try await client.nativeDefault(directory: directory)
            if !Task.isCancelled { newChatDefault = .success(model) }
        } catch {
            if !Task.isCancelled { newChatDefault = .failure(error) }
        }
    }

    /// A context window is saved in the same file. This page doesn't read while covered, so read it here.
    private func windowChanged() {
        guard !saving, !choices.saving else { return }
        let next = UUID()
        readID = next
        Task { await load(next) }
    }

    private func refreshPicker() async {
        guard !saving, !choices.saving, catalogs?.reloading != true else { return }
        if coordinatorConversation?.thread.projectRouting.problem != nil, choices.failure?.uncertain == true { return }
        if choices.failure?.uncertain == true { await choices.reconcile(using: client) }
        else { await load(beginRead(reviewing: choicesPaused || choices.projectModelProblem != nil)) }
    }

    private func refresh(reviewing: Bool = false) {
        guard !saving, !choices.saving else { return }
        let id = beginRead(reviewing: reviewing)
        Task { await load(id) }
    }

    private func beginRead(reviewing: Bool) -> UUID {
        let id = UUID()
        fallbackError = nil
        reviewingRead = reviewing ? id : nil
        readID = id
        return id
    }

    private func tryAgain() {
        guard !choices.saving else { return }
        if let failure = choices.failure, failure.uncertain {
            let queue = choices
            Task { await queue.reconcile(using: client) }
        } else if let failure = choices.failure, failure.canRetry {
            guard choices.retry(failure, projectAgents: projectAgents) else { return }
            startSavingChoices()
        } else {
            refresh(reviewing: choicesPaused || choices.failure?.error is OCConfigurationPending || choices.projectModelProblem != nil)
        }
    }

    private var projectAgents: OCModelSettingsSaveQueue.ProjectAgents? {
        guard forProject, let preferences else { return nil }
        return .init(initial: preferences.projectAgent?.id, inherited: preferences.main?.catalog.defaultAgent?.id)
    }

    /// A page of its own closes once OpenCode has saved another model. Changing only the effort keeps it open.
    private func apply(_ change: OCModelSettings.Change, reviewed file: OCFile, leaving: Bool = false) {
        guard !file.displayOnly, !saving, !choicesPaused, catalogs?.reloading != true else { return }
        guard choices.accepts(file) else {
            fallbackError = String(localized: "The settings changed. Refresh and choose again.")
            return
        }
        let request = UUID()
        let projectModel: Bool
        if case .projectModel = change { projectModel = true } else { projectModel = false }
        let nestedTarget = projectModel ? target?.id : nil
        let closes = leaving && (only != nil || projectSection == .model || nestedTarget != nil)
        closeAfterSave = closes ? (pageID, request, nestedTarget, projectModel) : nil
        if let coordinatorConversation {
            guard let preferences, file.directory == coordinatorConversation.thread.directory,
                  preferences.main?.directory != file.directory else {
                fallbackError = String(localized: "OpenCode hasn’t confirmed a separate settings file for this project.")
                return
            }
            guard let selection = change.coordinatorSelection(in: preferences) else {
                fallbackError = String(localized: "OpenCode hasn’t reported the Coordinator’s model. Refresh before choosing again.")
                return
            }
            let queue = choices, agents = projectAgents, client = client
            fallbackError = nil
            coordinatorConversation.thread.startProjectRouting(model: selection.model, agent: selection.agent, save: {
                try await queue.saveCoordinatorRouting(change, reviewed: file, projectAgents: agents, request: request, using: client)
            }, accept: coordinatorConversation.accept)
            return
        }
        if choices.enqueue(change, reviewed: file, projectAgents: projectAgents, id: request) { startSavingChoices() }
        else { readID = nil }
    }

    private func startSavingChoices() {
        error = nil
        fallbackError = nil
        readID = nil
        let queue = choices
        Task { await queue.drain(using: client) }
    }

    private func finishedSavingChoices() {
        guard !choices.saving, choices.failure?.uncertain != true else { return }
        closeVerifiedPicker()
        // Read runtime/catalog changes without discarding verified file choices.
        refresh()
    }

    private func closeVerifiedPicker() {
        guard let closeAfterSave, closeAfterSave.page == pageID,
              closeAfterSave.request == choices.lastVerifiedRequest,
              closeAfterSave.projectModel || (!choices.saving && saveError == nil) else { return }
        self.closeAfterSave = nil
        if projectBackup != nil {
            modelSavedInsideBackupPage = closeAfterSave.request
        } else if let id = closeAfterSave.target {
            if target?.id == id { target = nil }
        } else {
            dismiss()
        }
    }
}

/// Every model with the context window it has now, those in use first.
struct OCContextWindowList: View {
    let api: OCAPI
    let directory: String
    let forProject: Bool

    @State private var preferences: OCModelPreferences?
    @State private var error: String?
    @State private var refresh = 0
    @State private var query = ""
    @State private var chosen: OCModelOption?
    @Environment(\.duetPalette) private var palette
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?

    init(api: OCAPI, directory: String, forProject: Bool, preferences: OCModelPreferences? = nil) {
        self.api = api
        self.directory = directory
        self.forProject = forProject
        _preferences = State(initialValue: preferences)
    }

    private var inUse: [OCModelOption] {
        guard let preferences else { return [] }
        let catalog = preferences.global
        let references = [catalog.defaultModel, preferences.effectiveModel] + catalog.agents.map(\.model)
        let keys = Set(references.compactMap { $0?.key })
        return catalog.models.filter { keys.contains($0.id) }
    }

    private var readTrigger: OCCatalogRead<Int>? {
        Self.readTrigger(refresh, editing: chosen != nil, catalogs: catalogs, directory: directory,
                         including: preferences?.main?.directory ?? preferences?.file.directory)
    }

    // A Mac keeps the list alive under the editor, so returning must also change the task key.
    @MainActor static func readTrigger(_ refresh: Int, editing: Bool, catalogs: OCCatalogChanges?, directory: String,
                                       including configDirectory: String?) -> OCCatalogRead<Int>? {
        guard !editing, catalogs?.reloading != true else { return nil }
        return OCCatalogRead(scope: refresh, revision: catalogs?.revision(.models, in: directory, including: configDirectory))
    }

    var body: some View {
        let groups = OCModelGroup.sections(preferences?.global.models ?? [], search: query, favorites: Set(inUse.map(\.id)))
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                Text("How much of a chat a model reads at once, in tokens. More remembers more, and can cost more or run slower.")
                    .font(.subheadline).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16)
                OCSettingsSearchField(prompt: "Search models", query: $query, id: "models.context.search")
                if let error {
                    OCSettingsProblem(text: error) { refresh += 1 }
                        .disabled(catalogs?.reloading == true)
                }
                ForEach(groups) { group in
                    OCSettingsGroup(group.provider.map { OCProviderName.title($0) } ?? String(localized: "In use")) {
                        ForEach(group.options) { option in
                            Button { chosen = option } label: {
                                OCSettingsLine(title: option.name, value: contextValue(option))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("models.context." + option.id)
                        }
                    }
                }
                if error == nil {
                    if preferences == nil {
                        ProgressView("Loading models…").frame(maxWidth: .infinity)
                    } else if groups.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .ocSettingsColumn()
        }
        .scrollDismissesKeyboard(.interactively)
        .background(palette.background)
        .navigationTitle("Context window")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: api.scopeID) {
            guard preferences == nil else { return }
            let key = api.modelSettingsCopyKey(directory: directory, project: forProject)
            let copy = await OCSettingsDisplayCopies.shared.load(OCModelPreferencesCopy.self, for: key)
            if !Task.isCancelled, preferences == nil { preferences = copy?.display }
        }
        .task(id: readTrigger) { [readTrigger] in
            if readTrigger != nil { await load() }
        }
        .navigationDestination(item: $chosen) { option in
            OCContextWindowPage(api: api, option: option, project: forProject ? directory : nil,
                                preview: contextSettings(option), requiresModelCheck: preferences?.file.displayOnly != false) { chosen = nil }
        }
    }

    private func contextSettings(_ option: OCModelOption) -> OCContextWindow? {
        catalogs?.contextWindows.settings(for: option, project: forProject ? directory : nil, fallback: preferences)
            ?? preferences.map { OCContextWindow(option: option, configured: $0.configured, main: $0.main?.configured) }
    }

    private func contextValue(_ option: OCModelOption) -> String? {
        guard let settings = contextSettings(option) else { return option.limit?.window.map(OCContextWindow.short) }
        return Self.contextValue(settings, forProject: forProject)
    }

    nonisolated static func contextValue(_ settings: OCContextWindow, forProject: Bool) -> String? {
        if let window = settings.limit?.window { return OCContextWindow.short(window) }
        guard settings.canReset, !settings.isSet else { return nil }
        return forProject ? String(localized: "Same as main Settings") : String(localized: "OpenCode’s choice")
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        let client = OCModelClient(api: api)
        let windows = catalogs?.contextWindows
        let stamp = windows?.revision
        let files: OCContextWindowFiles?
        do {
            // The current amounts come from configuration, not a reloading catalog.
            // When this is the first visit without a catalog, preferences already reads these files.
            files = preferences == nil ? nil : try await client.contextWindowFiles(project: forProject ? directory : nil)
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
            return
        }
        guard !Task.isCancelled else { return }
        if let files, let stamp { windows?.remember(files, readAt: stamp) }
        let update = await Self.read(using: client, directory: directory, forProject: forProject,
                                     keeping: preferences, reviewed: files)
        if !Task.isCancelled, update.error == nil, let updated = update.preferences, let stamp {
            windows?.remember(updated, readAt: stamp)
            windows?.rememberReported(updated.global.models, in: updated.file.directory, readAt: stamp)
            if let inherited = updated.main {
                windows?.rememberReported(inherited.catalog.models, in: inherited.directory, readAt: stamp)
            }
        }
        guard !Task.isCancelled else { return }
        preferences = update.preferences
        error = update.error
    }

    nonisolated static func read(using client: OCModelClient, directory: String, forProject: Bool,
                                 keeping cached: OCModelPreferences?,
                                 reviewed: OCContextWindowFiles? = nil) async -> (preferences: OCModelPreferences?, error: String?) {
        do {
            if let cached {
                let files: OCContextWindowFiles
                if let reviewed { files = reviewed }
                else { files = try await client.contextWindowFiles(project: forProject ? directory : nil) }
                // Read active roles and the default for "In use", but don't reread providers
                // or the complete main catalog just to get inherited model limits.
                async let current = client.catalog(directory: files.file.directory, includingProviderNames: false)
                async let inherited = inheritedModels(using: client, in: files.main?.directory)
                async let channel = forProject || directory == files.file.directory ? nil : client.nativeDefault(directory: directory)
                let (models, mainModels, channelDefault) = try await (current, inherited, channel)
                let catalog = models.namedProviders(cached.global.providerNames)
                let main: OCModelPreferences.Main?
                if let file = files.main, let configured = files.inherited, let mainModels {
                    let old = cached.main?.catalog
                    let catalog = OCModelCatalog(models: mainModels, agents: old?.agents ?? [], nativeDefault: old?.nativeDefault)
                        .namedProviders(old?.providerNames ?? [:])
                    main = .init(directory: file.directory, configured: configured, catalog: catalog)
                } else { main = nil }
                return (OCModelPreferences(file: files.file, configured: files.configured, global: catalog,
                                           channelDefault: forProject || directory == files.file.directory
                                               ? catalog.nativeDefault : channelDefault, main: main), nil)
            }
            let latest = try await forProject ? client.projectPreferences(directory: directory) : client.preferences(directory: directory)
            return (latest, nil)
        } catch {
            // An older list stays useful when the server can't be reached.
            return (cached, error.localizedDescription)
        }
    }

    private nonisolated static func inheritedModels(using client: OCModelClient, in directory: String?) async throws -> [OCModelOption]? {
        guard let directory else { return nil }
        return try await client.contextModels(in: directory)
    }
}

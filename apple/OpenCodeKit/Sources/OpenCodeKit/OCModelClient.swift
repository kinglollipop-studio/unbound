import Foundation

struct OCModelReference: Sendable, Codable, Equatable, Hashable {
    let providerID: String
    let modelID: String
    let variant: String?

    init(providerID: String, modelID: String, variant: String? = nil) {
        self.providerID = providerID
        self.modelID = modelID
        self.variant = Self.effort(variant)
    }

    init?(native: OCValue) {
        guard let provider = native["providerID"].string, !provider.isEmpty,
              let model = native["id"].string, !model.isEmpty else { return nil }
        self.init(providerID: provider, modelID: model, variant: native["variant"].string)
    }

    init?(configured: OCValue) {
        if let short = configured.string {
            guard let separator = short.firstIndex(of: "/"), separator != short.startIndex else { return nil }
            let provider = String(short[..<separator])
            let modelAndVariant = short[short.index(after: separator)...].split(separator: "#", omittingEmptySubsequences: false)
            guard (1...2).contains(modelAndVariant.count), modelAndVariant.allSatisfy({ !$0.isEmpty }),
                  !provider.contains("#") else { return nil }
            self.init(providerID: provider, modelID: String(modelAndVariant[0]),
                      variant: modelAndVariant.count == 2 ? String(modelAndVariant[1]) : nil)
        } else {
            guard let provider = configured["providerID"].string, !provider.isEmpty,
                  let model = configured["model"].string, !model.isEmpty else { return nil }
            self.init(providerID: provider, modelID: model, variant: configured["variant"].string)
        }
    }

    var key: String { "\(providerID)/\(modelID)" }

    func withVariant(_ variant: String?) -> Self {
        Self(providerID: providerID, modelID: modelID, variant: variant)
    }

    var native: OCValue { encoded(modelKey: "id") }

    func configured(preserving current: OCValue) -> OCValue {
        if case .object = current { return encoded(modelKey: "model") }
        return .string(key + (variant.map { "#\($0)" } ?? ""))
    }

    private func encoded(modelKey: String) -> OCValue {
        var fields: [String: OCValue] = ["providerID": .string(providerID), modelKey: .string(modelID)]
        fields["variant"] = variant.map(OCValue.string)
        return .object(fields)
    }

    private static func effort(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value != "default" else { return nil }
        return value
    }
}

struct OCModelOption: Identifiable, Sendable, Hashable {
    let reference: OCModelReference
    let name: String
    let variants: [String]
    let limit: OCContextLimit?
    let claudeAccountPins: [String: String]
    var providerName: String?

    var id: String { reference.key }

    init?(native: OCValue) {
        guard let ref = OCModelReference(native: native), native["enabled"].bool == true else { return nil }
        reference = ref.withVariant(nil)
        name = native["name"].string ?? ref.modelID
        limit = OCContextLimit(native: native["limit"])
        claudeAccountPins = ref.providerID == "claude-agent" ? OCClaudeAccountNames.accountPins(for: native) : [:]
        var seen = Set<String>()
        variants = native["variants"].array.compactMap { $0["id"].string }.filter {
            !$0.isEmpty && $0 != "default" && seen.insert($0).inserted
        }
    }

    func allows(_ ref: OCModelReference) -> Bool {
        id == ref.key && (ref.variant.map(variants.contains) ?? true)
    }

    /// The model as it is picked here: with the effort last chosen for it, while it still offers that one.
    func remembering(_ efforts: [String: String]) -> OCModelReference {
        let remembered = reference.withVariant(efforts[id])
        return allows(remembered) ? remembered : reference
    }

    func effortChoices(for selection: OCModelReference) -> [String]? {
        guard selection.key == id, !variants.isEmpty || selection.variant != nil else { return nil }
        return variants
    }

    func changingEffort(_ variant: String?, of selection: OCModelReference) -> OCModelReference? {
        let candidate = selection.withVariant(variant)
        guard candidate != selection, allows(candidate) else { return nil }
        return candidate
    }
}

/// Efforts and recently used models. They live on the project's main conversation,
/// so every device sees the same ones. OpenCode has no setting for this.
extension OCSession {
    static let modelEffortsKey = "unbound.modelEfforts"
    static let recentModelsKey = "unbound.recentModels"

    var modelEfforts: [String: String] { raw["metadata"][Self.modelEffortsKey].object.compactMapValues(\.string) }

    var recentModels: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in raw["metadata"][Self.recentModelsKey].array {
            guard let key = item.string, !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(key)
            if result.count == 8 { break }
        }
        return result
    }

    /// OpenCode replaces metadata whole, so everything else is carried over.
    func metadata(remembering model: OCModelReference) -> OCValue {
        var efforts = raw["metadata"][Self.modelEffortsKey].object
        efforts[model.key] = model.variant.map(OCValue.string)
        var metadata = raw["metadata"]
        metadata[Self.modelEffortsKey] = .object(efforts)
        return metadata
    }

    /// OpenCode replaces metadata whole, so everything else is carried over.
    func metadata(rememberingUseOf model: OCModelReference) -> OCValue {
        var recent = recentModels
        recent.removeAll { $0 == model.key }
        recent.insert(model.key, at: 0)
        if recent.count > 8 { recent.removeLast(recent.count - 8) }
        var metadata = raw["metadata"]
        metadata[Self.recentModelsKey] = .array(recent.map(OCValue.string))
        return metadata
    }
}

struct OCModelAgent: Identifiable, Sendable, Equatable {
    let id: String
    private let name: String
    let description: String?
    let mode: String
    let hidden: Bool
    let model: OCModelReference?

    init?(native: OCValue) {
        guard let id = native["id"].string, !id.isEmpty, let mode = native["mode"].string else { return nil }
        self.id = id
        name = native["name"].string ?? id
        description = native["description"].string
        self.mode = mode
        hidden = native["hidden"].bool == true
        model = OCModelReference(native: native["model"])
    }

    var isPrimaryChoice: Bool { !hidden && (mode == "primary" || mode == "all") }

    var displayTitle: String { Self.displayTitle(for: id, name: name) }

    /// A display copy keeps the original ID and name, not a formatted label or the native payload.
    var modelSettingsDisplayRow: OCValue {
        ["id": .string(id), "name": .string(name), "mode": .string(mode),
         "description": description.map(OCValue.string) ?? .null,
         "hidden": .bool(hidden), "model": model?.native ?? .null]
    }

    /// Only turn an identifier into words. An explicit name is displayed verbatim.
    static func displayTitle(for id: String, name: String? = nil) -> String {
        if let name, !name.utf8.elementsEqual(id.utf8) { return name }
        let words = id.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        guard let initial = words.firstIndex(where: \.isLetter) else { return words }
        return "\(words[..<initial])\(words[initial].uppercased())\(words[words.index(after: initial)...])"
    }

    static func displayTitle(for id: String, in agents: [Self]) -> String {
        agents.first { $0.id == id }?.displayTitle ?? displayTitle(for: id)
    }

    /// What the agent is for. OpenCode writes its own descriptions for models, so those get plain words; the owner's stay.
    var purpose: String? {
        guard let description else { return nil }
        switch id {
        case "build" where description.hasPrefix("The default agent."):
            return String(localized: "Writes and changes code")
        case "general" where description.hasPrefix("General-purpose agent"):
            return String(localized: "Takes on longer side jobs")
        case "explore" where description.hasPrefix("Read-only search agent"):
            return String(localized: "Searches files and reports back")
        case "plan" where description.hasPrefix("Read-only agent for exploring"):
            return String(localized: "Thinks a job through first")
        case "designer" where description.hasPrefix("Makes and checks artifacts and mockups,"):
            return String(localized: "Makes pages and mockups")
        case "reviewer" where description.hasPrefix("Independent read-only review of one finished, risky change"):
            return String(localized: "Checks risky changes")
        default: return description
        }
    }
}

struct OCModelDefault: Sendable, Equatable {
    let reference: OCModelReference
    let name: String?

    init?(native: OCValue) {
        guard let reference = OCModelReference(native: native) else { return nil }
        self.reference = reference
        name = native["name"].string
    }

    var displayName: String { name ?? reference.title }
}

struct OCModelCatalog: Sendable, Equatable {
    static let builtInWorkerIDs = ["general", "explore"]

    let models: [OCModelOption]
    let agents: [OCModelAgent]
    let nativeDefault: OCModelDefault?

    var defaultModel: OCModelReference? { nativeDefault?.reference }

    // OpenCode lists its effective default agent first.
    var defaultAgent: OCModelAgent? { agents.first(where: \.isPrimaryChoice) }

    func projectWorkers(excluding coordinator: String?) -> [OCModelAgent] {
        let first = Self.builtInWorkerIDs
        let visible = agents.filter { !$0.hidden && $0.id != coordinator && $0.id != "proactive" }
        return first.compactMap { id in visible.first { $0.id == id } }
            + visible.filter { $0.mode == "subagent" && !first.contains($0.id) }
    }

    func settingsAgents(excluding coordinator: String? = nil, omittingWorkers: Bool = false) -> [OCModelAgent] {
        let workers: Set<String> = omittingWorkers ? Set(projectWorkers(excluding: coordinator).map(\.id)) : []
        let visible = agents.filter { !$0.hidden && $0.id != coordinator && $0.id != "proactive" && !workers.contains($0.id) }
        return visible.filter(\.isPrimaryChoice) + visible.filter { !$0.isPrimaryChoice }
    }

    func agentsNotInMain(_ main: [OCModelAgent]) -> [OCModelAgent] {
        let shared = Set(main.map(\.id))
        return settingsAgents().filter { !shared.contains($0.id) }
    }

    func option(_ selection: OCModelReference?) -> OCModelOption? {
        selection.flatMap { selection in models.first { $0.id == selection.key } }
    }

    func nameWithEffort(_ reference: OCModelReference) -> String {
        displayName(reference) + (reference.variant.map { " " + $0.capitalized } ?? "")
    }

    func displayName(_ reference: OCModelReference) -> String {
        option(reference)?.name ?? (reference.key == defaultModel?.key ? nativeDefault?.name : nil) ?? reference.title
    }

    func namedProviders(_ names: [String: String]) -> Self {
        let options = models.map { model in
            var option = model
            option.providerName = names[option.reference.providerID]
            return option
        }
        return Self(models: options, agents: agents, nativeDefault: nativeDefault)
    }

    var providerNames: [String: String] {
        var names: [String: String] = [:]
        for option in models {
            if let name = option.providerName { names[option.reference.providerID] = name }
        }
        return names
    }
}

struct OCModelPreferences: Sendable {
    let file: OCFile
    let configured: OCValue
    let global: OCModelCatalog
    let channelDefault: OCModelDefault?
    /// What the main settings give this project. Nil when these are the main settings.
    var main: Main?

    struct Main: Sendable {
        let directory: String
        let configured: OCValue
        let catalog: OCModelCatalog
    }

    /// The agent that new chats in a project start with. Its model decides, whatever the default model says.
    var projectAgent: OCModelAgent? { main == nil ? nil : global.defaultAgent }

    /// The model this project has for itself.
    var projectModel: OCModelReference? {
        guard main != nil else { return nil }
        return projectAgent.flatMap { OCModelReference(configured: configured["agents"][$0.id]["model"]) }
            ?? OCModelReference(configured: configured["model"])
    }

    /// The model a new chat in the project gets, with its effort.
    var projectChoice: OCModelReference? { projectAgent?.model ?? global.defaultModel }

    /// What the project uses again when it has no model of its own.
    var mainChoice: OCModelReference? {
        guard let main else { return nil }
        return main.catalog.agents.first { $0.id == projectAgent?.id }?.model ?? main.catalog.defaultModel
    }

    var effectiveModel: OCModelReference? { channelDefault?.reference }

    func agentModel(_ agent: OCModelAgent) -> OCModelReference? {
        agent.model ?? OCModelReference(configured: configured["agents"][agent.id]["model"])
    }

    /// A chat without its own model takes its agent's before the server default, so this agent decides for new chats.
    var agentDecidingNewChats: OCModelAgent? {
        agentDecidingNewChats(starting: global.defaultAgent, model: global.defaultAgent?.model)
    }

    func agentDecidingNewChats(starting: OCModelAgent?, model: OCModelReference?, hasOverride: Bool? = nil) -> OCModelAgent? {
        guard let agent = starting, let assigned = model, global.option(assigned) != nil,
              // With a model of its own it decides, also while that is the same as the default.
              (hasOverride ?? (configured["agents"][agent.id]["model"] != .null))
                || assigned.key != OCModelReference(configured: configured["model"])?.key else { return nil }
        return agent
    }

    /// What a new chat uses when nobody picks a model for it.
    var newChatName: String? {
        agentDecidingNewChats?.model.map(global.displayName) ?? global.nativeDefault?.displayName
    }

    var unavailableRoleOverrides: [String] {
        let available = Set(global.agents.map(\.id))
        return configured["agents"].object.filter {
            !available.contains($0.key) && $0.value.object["model"] != nil
        }.keys.sorted()
    }
}

/// OpenCode replaces a conversation's metadata as a whole. This device's writes
/// take turns, so each one starts from what the one before it saved.
actor OCMetadataWrites {
    static let shared = OCMetadataWrites()
    private var busy: Set<String> = []
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    func begin(_ id: String) async {
        if busy.insert(id).inserted { return }
        await withCheckedContinuation { waiting[id, default: []].append($0) }
    }

    func end(_ id: String) {
        guard var line = waiting[id], !line.isEmpty else {
            busy.remove(id)
            return
        }
        let next = line.removeFirst()
        waiting[id] = line.isEmpty ? nil : line
        next.resume()
    }
}

struct OCModelClient: Sendable {
    let api: OCAPI

    func catalog(directory: String, includingProviderNames: Bool = true) async throws -> OCModelCatalog {
        async let models = scoped("/api/model", directory: directory)
        async let roles = scoped("/api/agent", directory: directory)
        async let chosen = nativeDefault(directory: directory)
        async let providerNames: [String: String] = readProviderNames(directory: directory, enabled: includingProviderNames)
        let (modelRows, roleRows, fallback) = try await (models, roles, chosen)
        guard case .array = modelRows, case .array = roleRows else { throw changed() }
        let catalog = OCModelCatalog(models: modelRows.array.compactMap(OCModelOption.init(native:)),
                                     agents: roleRows.array.compactMap(OCModelAgent.init(native:)), nativeDefault: fallback)
        return catalog.namedProviders((try? await providerNames) ?? [:])
    }

    private func readProviderNames(directory: String, enabled: Bool) async throws -> [String: String] {
        guard enabled else { return [:] }
        return try await OCIntegrationAuth(api: api, directory: directory).providerNames()
    }

    func renameClaudeAccount(_ id: String, to name: String, file: OCFile) async throws -> OCFile {
        let rows = try await scoped("/api/model", directory: file.directory)
        guard case .array(let models) = rows else { throw changed() }
        let updated = try OCClaudeAccountNames.edit(accountID: id, draft: name, document: file.document, models: models)
        let saved = try await file.write(updated.bytes, api: api, reportUnconfirmed: true)
        // Cached model lists still carry the old account label until their next live read.
        await OCSettingsDisplayCopies.shared.remove(surfaces: ["model-picker", "main-models", "project-models"],
                                                     for: api.settingsCopyKey(surface: "model-picker", directory: nil))
        for delay in [0, 75, 150, 300, 550, 900] {
            try Task.checkCancellation()
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            guard let rows = try? await scoped("/api/model", directory: file.directory) else { break }
            if OCClaudeAccountNames.matches(updated.titles, in: rows.array) { return saved }
        }
        throw OCConfigurationPending()
    }

    func preferences(directory: String? = nil) async throws -> OCModelPreferences {
        let file = try await OCGlobalConfig(api: api).file()
        return try await preferences(directory: directory, file: file)
    }

    func preferences(directory: String?, file: OCFile) async throws -> OCModelPreferences {
        let directory = directory ?? file.directory
        async let global = catalog(directory: file.directory)
        async let effective = directory == file.directory ? nil : nativeDefault(directory: directory)
        let catalog = try await global
        let channel = try await effective
        return try OCModelPreferences(file: file, configured: file.document.value, global: catalog,
                                      channelDefault: directory == file.directory ? catalog.nativeDefault : channel)
    }

    /// One project's own settings, with the main settings they fall back to.
    func projectPreferences(directory: String) async throws -> OCModelPreferences {
        let config = OCGlobalConfig(api: api)
        async let own = config.file(project: directory)
        async let shared = config.file()
        async let effective = catalog(directory: directory)
        let (file, main) = try await (own, shared)
        let inherited = try await catalog(directory: main.directory)
        let current = try await effective
        return try OCModelPreferences(file: file, configured: file.document.value, global: current,
                                      channelDefault: current.nativeDefault,
                                      main: .init(directory: main.directory, configured: main.document.value, catalog: inherited))
    }

    /// Sets the model for a project, or goes back to the main settings with nil. An agent that has its own model there
    /// would win over the project's default, so the agent that new chats start with gets the choice as well.
    @discardableResult
    func setProjectModel(_ model: OCModelReference?, agent: String?, file: OCFile) async throws -> OCFile {
        let saved = try await writeProjectModel(model, agent: agent, file: file)
        if saved != file {
            try await confirmFile(saved) { Self.matchesProjectModel(model, agent: agent, in: $0) }
        }
        return saved
    }

    /// Verify the exact file without waiting for OpenCode to reload its configuration.
    func writeProjectModel(_ model: OCModelReference?, agent: String?, file: OCFile) async throws -> OCFile {
        if let model { try await check(model, directory: file.directory) }
        // A change to Main Settings or the agent inventory can change the starting agent
        // without touching this project's file. Recheck the scoped native order before writing either model field.
        let rows = try await scoped("/api/agent", directory: file.directory)
        guard case let .array(agents) = rows,
              let current = agents.compactMap(OCModelAgent.init(native:)).first(where: \.isPrimaryChoice),
              current.id == agent else {
            throw OCError("The starting agent changed. Refresh and choose the project model again.", status: 409)
        }
        let updated = try Self.projectModelEdit(model, agent: agent, document: file.document)
        guard updated != file.original, !(file.original == nil && model == nil) else {
            return try await file.verifyUnchanged(api: api)
        }
        return try await file.write(updated, api: api, reportUnconfirmed: true)
    }

    static func matchesProjectModel(_ model: OCModelReference?, agent: String?, in config: OCValue) -> Bool {
        func matches(_ value: OCValue) -> Bool {
            guard let model else { return value == .null }
            return OCModelReference(configured: value) == model
        }
        return matches(config["model"]) && (agent.map { matches(config["agents"][$0]["model"]) } ?? true)
    }

    static func projectModelEdit(_ model: OCModelReference?, agent: String?, document: OCJSONDocument) throws -> Data {
        var document = document
        for path in [["model"], agent.map { ["agents", $0, "model"] }].compactMap({ $0 }) {
            let current = path.reduce(document.value) { $0[$1] }
            let edited = if let model {
                try document.editing(path, value: model.configured(preserving: current))
            } else {
                try document.editing(OCJSONDocument.removal(of: path, in: document.value), value: nil)
            }
            document = try OCJSONDocument(edited)
        }
        return document.bytes
    }

    func defaultModel(directory: String) async throws -> OCModelReference? {
        try await nativeDefault(directory: directory)?.reference
    }

    func nativeDefault(directory: String) async throws -> OCModelDefault? {
        OCModelDefault(native: try await scoped("/api/model/default", directory: directory))
    }

    enum SessionSelection: Sendable {
        case model(OCModelReference), agent(String)
    }

    struct SessionSelectionUnconfirmed: LocalizedError {
        let cause: any Error
        var errorDescription: String? { cause.localizedDescription }
    }

    func setSessionSelection(_ selection: SessionSelection, session expected: OCSession,
                             retrying: Bool, confirmingOnly: Bool = false) async throws -> OCSession {
        if retrying || confirmingOnly {
            let current = try await OCSessionClient(api: api).session(expected.id)
            guard unchangedLocation(current, expected) else { throw changed() }
            switch selection {
            case .model(let model) where OCModelReference(native: current.model) == model: return current
            case .agent(let agent) where current.agent == agent: return current
            default: break
            }
            guard !confirmingOnly else { throw changed() }
            try confirmSelection(current, expected)
        }
        return switch selection {
        case .model(let model): try await setSessionModel(model, session: expected)
        case .agent(let agent): try await setSessionAgent(agent, session: expected)
        }
    }

    func setSessionModel(_ reference: OCModelReference, session expected: OCSession) async throws -> OCSession {
        guard let directory = expected.directory else { throw changed() }
        try await check(reference, directory: directory)
        try await confirmCurrent(expected)
        try await postSessionSelection("model", value: reference.native, id: expected.id)
        let session = try await readAfterSessionSelection(expected.id)
        guard unchangedLocation(session, expected), OCModelReference(native: session.model) == reference else { throw changed() }
        return session
    }

    /// The project's main conversation, which keeps what its tasks share.
    func projectConversation(of session: OCSession) async throws -> OCSession {
        var current = session
        var seen: Set<String> = [session.id]
        while let parent = current.parentID, seen.insert(parent).inserted {
            current = try await OCSessionClient(api: api).session(parent)
        }
        return current
    }

    /// Keeps the effort for the next time this model is picked in the project. It selects nothing.
    func rememberEffort(_ model: OCModelReference, near session: OCSession) async throws -> OCSession {
        if let directory = session.directory { try await check(model, directory: directory) }
        let homeID = try await projectConversation(of: session).id
        await OCMetadataWrites.shared.begin(homeID)
        defer { Task { await OCMetadataWrites.shared.end(homeID) } }
        // Read again, because other devices and plugins write here too.
        let home = try await OCSessionClient(api: api).session(homeID)
        if home.modelEfforts[model.key] == model.variant { return home }
        try Task.checkCancellation()
        try await api.send("PATCH", sessionPath(home.id), body: ["metadata": home.metadata(remembering: model)])
        let saved = try await OCSessionClient(api: api).session(home.id)
        guard saved.modelEfforts[model.key] == model.variant else { throw changed() }
        return saved
    }

    @discardableResult
    func rememberUse(of model: OCModelReference, near session: OCSession) async throws -> OCSession {
        let homeID = try await projectConversation(of: session).id
        await OCMetadataWrites.shared.begin(homeID)
        defer { Task { await OCMetadataWrites.shared.end(homeID) } }
        // Read again, because other devices and plugins write here too.
        let home = try await OCSessionClient(api: api).session(homeID)
        if home.recentModels.first == model.key { return home }
        try Task.checkCancellation()
        try await api.send("PATCH", sessionPath(home.id), body: ["metadata": home.metadata(rememberingUseOf: model)])
        let saved = try await OCSessionClient(api: api).session(home.id)
        guard saved.recentModels.first == model.key else { throw changed() }
        return saved
    }

    static func usedModels(_ models: [OCModelOption], current: String?, recent: [String], project: String?,
                           efforts: [String: String], configured: OCValue) -> [String] {
        var available: [String: OCModelOption] = [:]
        for option in models where available[option.id] == nil {
            available[option.id] = option
        }
        var seen = Set<String>()
        var result: [String] = []
        func add(_ key: String?) {
            guard let key, available[key] != nil, seen.insert(key).inserted else { return }
            result.append(key)
        }
        add(current)
        for key in recent { add(key) }
        add(project)
        let others = available.values.filter { option in
            guard !seen.contains(option.id) else { return false }
            if let effort = efforts[option.id], !effort.isEmpty, effort != "default" { return true }
            let limit = configured["providers"][option.reference.providerID]["models"][option.reference.modelID]["limit"]
            return limit["context"] != .null || limit["input"] != .null
        }.sorted { first, second in
            let compared = first.name.localizedStandardCompare(second.name)
            return compared == .orderedSame ? first.id < second.id : compared == .orderedAscending
        }
        for option in others { add(option.id) }
        return result
    }

    func setSessionAgent(_ agent: String, session expected: OCSession) async throws -> OCSession {
        guard let directory = expected.directory else { throw changed() }
        try await checkAgent(agent, directory: directory, primary: true)
        try await confirmCurrent(expected)
        try await postSessionSelection("agent", value: .string(agent), id: expected.id)
        let session = try await readAfterSessionSelection(expected.id)
        guard unchangedLocation(session, expected), session.agent == agent else { throw changed() }
        return session
    }

    private func readAfterSessionSelection(_ id: String) async throws -> OCSession {
        do { return try await OCSessionClient(api: api).session(id) }
        catch { throw SessionSelectionUnconfirmed(cause: error) }
    }

    private func postSessionSelection(_ field: String, value: OCValue, id: String) async throws {
        try Task.checkCancellation()
        do { try await api.send("POST", sessionPath(id) + "/" + field, body: .object([field: value])) }
        catch {
            // A lost response does not tell us whether OpenCode applied this choice.
            if let status = (error as? OCError)?.status, (400..<500).contains(status), status != 408 { throw error }
            throw SessionSelectionUnconfirmed(cause: error)
        }
    }

    @discardableResult
    func setGlobalModel(_ model: OCModelReference?, file: OCFile) async throws -> OCFile {
        try await saveModel(model, path: ["model"], file: file)
    }

    @discardableResult
    func setRoleModel(_ model: OCModelReference?, agent: String, file: OCFile) async throws -> OCFile {
        if model != nil { try await checkAgent(agent, directory: file.directory, primary: false) }
        return try await saveModel(model, path: ["agents", agent, "model"], file: file)
    }

    @discardableResult
    func setDefaultAgent(_ agent: String?, file: OCFile) async throws -> OCFile {
        let saved = try await writeDefaultAgent(agent, file: file)
        if saved != file { try await confirmFile(saved) { $0["default_agent"].string == agent } }
        return saved
    }

    func writeDefaultAgent(_ agent: String?, file: OCFile) async throws -> OCFile {
        if let agent { try await checkAgent(agent, directory: file.directory, primary: true) }
        let current = try file.document.value["default_agent"].string
        guard current != agent else { return try await file.verifyUnchanged(api: api) }
        return try await file.edit(["default_agent"], value: agent.map(OCValue.string), api: api, reportUnconfirmed: true)
    }

    func contextWindowFiles(project: String?) async throws -> OCContextWindowFiles {
        let config = OCGlobalConfig(api: api)
        async let own = config.file(project: project)
        async let shared = project == nil ? nil : config.file()
        let (file, main) = try await (own, shared)
        // A project in OpenCode's own settings folder has no settings apart from the main ones.
        return try OCContextWindowFiles(file: file, main: main?.directory == file.directory ? nil : main)
    }

    func contextWindow(_ option: OCModelOption, project: String? = nil) async throws -> (OCFile, OCContextWindow) {
        let files = try await contextWindowFiles(project: project)
        return (files.file, OCContextWindow(option: option, configured: files.configured, main: files.inherited))
    }

    /// An optional update for an open editor, never a prerequisite for editing the file.
    func reportedContextModel(_ id: String, in directory: String) async throws -> OCModelOption? {
        try await contextModels(in: directory).first { $0.id == id }
    }

    func validateBackup(_ model: OCModelReference?, agent: String? = nil, directory: String) async throws {
        if let model { try await check(model, directory: directory) }
        if let agent { try await checkAgent(agent, directory: directory, primary: false) }
    }

    func contextModels(in directory: String) async throws -> [OCModelOption] {
        let rows = try await scoped("/api/model", directory: directory)
        guard case .array(let models) = rows else { throw changed() }
        return models.compactMap(OCModelOption.init(native:))
    }

    typealias ContextReceipt = @MainActor @Sendable (OCFile, OCContextWindow) -> Void

    @discardableResult
    func setContextWindow(_ window: Int?, settings: OCContextWindow, file: OCFile,
                          didSave: ContextReceipt? = nil) async throws -> OCFile {
        let saved: OCFile
        do {
            if file.original == nil, window == nil {
                saved = try await file.verifyUnchanged(api: api)
            } else {
                let edit = settings.edit(window)
                saved = try await file.edit(edit.path, value: edit.value, api: api)
            }
        } catch let error as OCError where error.status == 409 { throw OCContextWindowConflict() }
        // OCFile already verified the written bytes. Show that result before updating task copies.
        await didSave?(saved, settings)
        try await finishContextWindow(window, settings: settings, file: saved)
        return saved
    }

    func setProjectContextWindow(_ window: Int?, option: OCModelOption, project: String, repairing: Bool,
                                 didSave: ContextReceipt? = nil) async throws -> OCContextWindow? {
        let (file, settings) = try await contextWindow(option, project: project)
        guard settings.main != nil else { return nil }
        if repairing {
            // The project file can match while its task overlays still need the change.
            guard settings.matches(window, in: settings.configured) else { throw OCContextWindowConflict() }
            try await finishContextWindow(window, settings: settings, file: file)
        } else {
            try await setContextWindow(window, settings: settings, file: file, didSave: didSave)
        }
        return settings
    }

    @discardableResult
    func retryContextWindow(_ window: Int?, option: OCModelOption, project: String?, reviewed: OCFile,
                            didSave: ContextReceipt? = nil) async throws -> OCFile {
        let (file, settings) = try await contextWindow(option, project: project)
        guard file.directory == reviewed.directory, file.name == reviewed.name else { throw OCContextWindowConflict() }
        if settings.matches(window, in: settings.configured) {
            try await finishContextWindow(window, settings: settings, file: file)
            return file
        } else {
            guard file == reviewed else { throw OCContextWindowConflict() }
            return try await setContextWindow(window, settings: settings, file: file, didSave: didSave)
        }
    }

    private func finishContextWindow(_ window: Int?, settings: OCContextWindow, file: OCFile) async throws {
        if settings.main != nil { try await setTaskWindow(window, settings: settings, project: file) }
    }

    /// Tasks that work in their own copy of the code don't read the project's file. OpenCode has a personal
    /// folder for each repository that they do read, when its project_overlay setting is on.
    private func setTaskWindow(_ window: Int?, settings: OCContextWindow, project: OCFile) async throws {
        let config = OCGlobalConfig(api: api)
        let entries = try await config.entries(directory: project.directory)
        let experimental = entries.last { $0["type"] == "document" && $0["info"]["experimental"] != .null }
        guard experimental?["info"]["experimental"]["project_overlay"].bool == true else { return }
        let directory = try await config.globalDirectory()
        let folders = [project.directory] + OCProjectRepositories.rows(in: try project.document).map(\.folder)
        var done: Set<String> = ["global"]
        for folder in folders {
            let location: OCValue
            do { location = try await api.get("/api/location", query: OCAPI.location(folder)) }
            // A repository can be listed before its copy is there.
            catch let error as OCError where error.status == 404 { continue }
            guard let id = location["project"]["id"].string, !id.isEmpty, !id.contains("/"), done.insert(id).inserted else { continue }
            let file = try await OCFile.read(api: api, directory: directory, name: "project/" + id + "/opencode.jsonc")
            if file.original == nil, window == nil { continue }
            var own = settings
            own.configured = try file.document.value
            let edit = own.edit(window)
            do { _ = try await project.verifyUnchanged(api: api) }
            catch let error as OCError where error.status == 409 { throw OCContextWindowConflict() }
            try await file.edit(edit.path, value: edit.value, api: api)
        }
    }

    private func saveModel(_ reference: OCModelReference?, path: [String], file: OCFile) async throws -> OCFile {
        if let reference { try await check(reference, directory: file.directory) }
        let read = { (row: OCValue) in path.reduce(Optional(row)) { $0?.object[$1] } }
        let current = try read(file.document.value)
        if (reference != nil && current.flatMap(OCModelReference.init(configured:)) == reference)
            || (reference == nil && current == nil) {
            return try await file.verifyUnchanged(api: api)
        }
        let saved = try await file.edit(path, value: reference.map { $0.configured(preserving: current ?? .null) },
                                        api: api, reportUnconfirmed: true)
        try await confirmFile(saved) { config in
            let value = read(config)
            if let reference { return value.flatMap(OCModelReference.init(configured:)) == reference }
            return value == nil
        }
        return saved
    }

    func confirmFile(_ file: OCFile, matches: (OCValue) -> Bool) async throws {
        for delay in [0, 75, 150, 300, 550, 900] {
            try Task.checkCancellation()
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let entries: [OCValue]
            do { entries = try await OCGlobalConfig(api: api).entries(directory: file.directory) }
            catch {
                try Task.checkCancellation()
                throw OCConfigurationPending(savedFile: file)
            }
            if Self.confirmsFile(file, in: entries, matches: matches) { return }
        }
        throw OCConfigurationPending(savedFile: file)
    }

    static func confirmsFile(_ file: OCFile, in entries: [OCValue], matches: (OCValue) -> Bool) -> Bool {
        let names = file.original == nil ? OCGlobalConfig.fileNames : [file.name]
        let paths = names.map { file.directory + "/" + $0 }
        let row = entries.last { entry in
            entry["type"].string == "document" && entry["path"].string.map(paths.contains) == true
        }
        if file.original == nil { return row == nil && matches([:]) }
        return row.map { matches($0["info"]) } == true
    }

    private func check(_ reference: OCModelReference, directory: String) async throws {
        let rows = try await scoped("/api/model", directory: directory)
        guard rows.array.compactMap(OCModelOption.init(native:)).contains(where: { $0.allows(reference) }) else {
            throw OCError("That model or effort is unavailable in this OpenCode workspace.")
        }
    }

    private func checkAgent(_ agent: String, directory: String, primary: Bool) async throws {
        let rows = try await scoped("/api/agent", directory: directory)
        guard rows.array.compactMap(OCModelAgent.init(native:)).contains(where: { $0.id == agent && (!primary || $0.isPrimaryChoice) }) else {
            throw OCError("That agent is unavailable for this OpenCode selection.")
        }
    }

    private func confirmCurrent(_ expected: OCSession) async throws {
        let session = try await OCSessionClient(api: api).session(expected.id)
        try confirmSelection(session, expected)
    }

    private func confirmSelection(_ session: OCSession, _ expected: OCSession) throws {
        guard unchangedLocation(session, expected), OCModelReference(native: session.model) == OCModelReference(native: expected.model),
              session.agent == expected.agent else { throw changed() }
    }

    private func unchangedLocation(_ session: OCSession, _ expected: OCSession) -> Bool {
        session.id == expected.id && session.directory == expected.directory && session.workspaceID == expected.workspaceID
            && session.archivedAt == nil
    }

    private func scoped(_ path: String, directory: String) async throws -> OCValue {
        let response = try await api.get(path, query: OCAPI.location(directory))
        guard response["location"]["directory"].string == directory else { throw changed() }
        return response["data"]
    }

    private func sessionPath(_ id: String) -> String { "/api/session/" + OCAPI.segment(id) }
    private func changed() -> OCError { OCError("OpenCode changed this selection. Refresh before trying again.", status: 409) }
}

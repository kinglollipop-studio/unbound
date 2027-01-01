import Foundation
import Observation

/// What an agent does when its model fails. Unbound's OpenCode plugin keeps these settings and makes the switch.
enum OCFallbackChoice: Sendable, Equatable {
    case inherit, off, model(OCModelReference)

    var value: OCValue {
        switch self {
        case .inherit: .null
        case .off: "off"
        case .model(let reference): reference.configured(preserving: .null)
        }
    }

    var reference: OCModelReference? { if case .model(let reference) = self { reference } else { nil } }
}

/// What a chat does when its model's plan has nothing left.
enum OCPlanLimit: String, Sendable, CaseIterable, Identifiable {
    case ask, fallback
    case keepGoing = "continue"

    var id: Self { self }

    var title: String {
        switch self {
        case .ask: String(localized: "Ask me")
        case .fallback: String(localized: "Use the fallback")
        case .keepGoing: String(localized: "Keep going")
        }
    }

    var note: String {
        switch self {
        case .ask: String(localized: "At 100%, the chat pauses and asks you. Replies already running can still use some credits. If Unbound can’t read a plan’s usage, the chat isn’t paused.")
        case .fallback: String(localized: "At 100%, the chat moves to its fallback. Without one, it asks you.")
        case .keepGoing: String(localized: "Chats aren’t paused. OpenAI uses credits you bought once your ChatGPT plan runs out.")
        }
    }
}

struct OCFallbackSettings: Sendable, Equatable {
    let revision: Int
    let standard: OCModelReference?
    let planLimit: OCPlanLimit
    /// An older plugin ignores this choice and never lists it.
    let offersPlanLimit: Bool
    /// Whether OpenScale worker placement can spill new workers to the other plan. Nil when the plugin doesn't offer it.
    let placeOpenScaleWorkers: Bool?
    private let agents: [String: OCFallbackChoice]
    /// An old plugin can report the server choice, but can't edit a project's.
    let projectSessionID: String?
    private let projectAgents: [String: OCFallbackChoice]

    init?(_ native: OCValue, projectSessionID: String? = nil) {
        guard let revision = native["revision"].int, case .object(let settings) = native["settings"] else { return nil }
        if let projectSessionID {
            guard native["projectSessionID"].string == projectSessionID,
                  case .object = native["projectAgents"] else { return nil }
        }
        self.revision = revision
        self.projectSessionID = projectSessionID
        standard = OCModelReference(configured: settings["fallback"] ?? .null)
        planLimit = settings["planLimit"]?.string.flatMap(OCPlanLimit.init) ?? .ask
        offersPlanLimit = settings["planLimit"] != nil
        placeOpenScaleWorkers = settings["placeOpenScaleWorkers"]?.bool
        agents = Self.choices(settings["agents"]?.object)
        projectAgents = Self.choices(projectSessionID == nil ? nil : native["projectAgents"].object)
    }

    private static func choices(_ values: [String: OCValue]?) -> [String: OCFallbackChoice] {
        (values ?? [:]).compactMapValues { saved in
            saved.string == "off" ? .off : OCModelReference(configured: saved).map(OCFallbackChoice.model)
        }
    }

    func choice(_ agent: String) -> OCFallbackChoice { agents[agent] ?? .inherit }
    var roleChoices: [String: OCValue] {
        agents.mapValues { $0.reference?.configured(preserving: [:]) ?? $0.value }
    }

    /// Check-ins skip a run rather than spend money, so they never take the default.
    static func inherits(_ agent: String) -> Bool { agent != "proactive" }

    /// Titles and summaries are made beside a chat, so a chat's fallback doesn't cover them.
    static func covers(_ agent: OCModelAgent) -> Bool { !agent.hidden && agent.id != "proactive" }

    func model(for agent: String) -> OCModelReference? {
        switch choice(agent) {
        case .model(let reference): reference
        case .off: nil
        case .inherit: Self.inherits(agent) ? standard : nil
        }
    }

    func projectChoice(_ agent: String) -> OCFallbackChoice { projectAgents[agent] ?? .inherit }

    func projectModel(for agent: String) -> OCModelReference? {
        switch projectChoice(agent) {
        case .inherit: model(for: agent)
        case .off: nil
        case .model(let reference): reference
        }
    }

    struct ProjectSummary {
        let value: String
        let next: String?
        let warning: String?
    }

    func projectSummary(_ agent: String, primary: OCModelReference?, catalog: OCModelCatalog) -> ProjectSummary {
        let backup = projectModel(for: agent)
        let name = backup.map(catalog.nameWithEffort)
        let off = String(localized: "No backup")
        let shared = projectChoice(agent) == .inherit
        let value = name ?? off
        let next = name.map { String(localized: "Then \($0)") }
        return .init(value: shared ? String(localized: "Same as everywhere, \(value)") : value,
                     next: shared ? (next.map { String(localized: "\($0) · Same as everywhere") }
                                        ?? String(localized: "Same as everywhere, \(off)")) : next ?? off,
                     warning: OCModelSettings.fallbackWarning(backup, primary: primary, in: catalog))
    }
}

/// One switch the plugin made in a chat.
struct OCFallbackChange: Sendable, Equatable {
    let at: Date
    let to: OCModelReference
    let fromName: String
    let toName: String
    let reason: String

    init?(_ native: OCValue) {
        guard let at = native["at"].int, let from = OCModelReference(native: native["from"]),
              let to = OCModelReference(native: native["to"]), let reason = native["reason"].string else { return nil }
        self.at = Date(timeIntervalSince1970: Double(at) / 1000)
        self.to = to
        self.reason = reason
        fromName = native["fromName"].string ?? from.modelID
        toName = native["toName"].string ?? to.modelID
    }

    var title: String {
        reason == "recovered" ? String(localized: "Back to \(toName)") : String(localized: "Switched to \(toName)")
    }

    var detail: String? {
        switch reason {
        case "recovered": nil
        case "limit": String(localized: "\(fromName) reached its limit.")
        case "sign_in": String(localized: "\(fromName) needs you to sign in again.")
        case "unreachable": String(localized: "\(fromName) can’t be reached.")
        case "memory": String(localized: "\(fromName) ran out of memory.")
        case "resting": String(localized: "\(fromName) failed a short while ago.")
        default: String(localized: "\(fromName) couldn’t answer.")
        }
    }

    /// OpenCode's own message says that the model changed, but not why. Each change belongs to the message made with it.
    static func matched(_ changes: [Self], to rows: [OCMessage]) -> [String: Self] {
        var result: [String: Self] = [:]
        var open = rows.filter { $0.type == "model-switched" }
        for change in changes {
            let nearest = open.indices.filter { OCModelReference(native: open[$0].raw["model"])?.key == change.to.key }
                .compactMap { index in open[index].createdAt.map { (index, abs($0.timeIntervalSince(change.at))) } }
                .min { $0.1 < $1.1 }
            guard let (index, distance) = nearest, distance < 5 else { continue }
            result[open.remove(at: index).id] = change
        }
        return result
    }
}

struct OCFallbackClient: Sendable {
    static let pluginID = "unbound.fallback"
    let api: OCAPI

    /// Nil when the server doesn't have the plugin.
    func settings(directory: String) async throws -> OCFallbackSettings? {
        do {
            return try await read(directory)
        } catch let error as OCError where error.rpcUnavailable {
            // A folder's first request can arrive before its plugins have started.
            let inventory = try await api.get("/api/plugin", query: OCAPI.location(directory))
            guard inventory["data"].array.contains(where: { $0["id"].string == Self.pluginID }) else { return nil }
            return try await read(directory)
        }
    }

    func setStandard(_ model: OCModelReference?, after current: OCFallbackSettings, directory: String) async throws -> OCFallbackSettings {
        let choice = model.map(OCFallbackChoice.model) ?? .inherit
        return try await save(["fallback": choice.value], after: current, directory: directory)
    }

    func set(_ choice: OCFallbackChoice, agent: String, after current: OCFallbackSettings, directory: String) async throws -> OCFallbackSettings {
        try await save(["agents": .object([agent: choice.value])], after: current, directory: directory)
    }

    func setPlanLimit(_ choice: OCPlanLimit, after current: OCFallbackSettings, directory: String) async throws -> OCFallbackSettings {
        try await save(["planLimit": .string(choice.rawValue)], after: current, directory: directory)
    }

    func setOpenScalePlacement(_ enabled: Bool, after current: OCFallbackSettings, directory: String) async throws -> OCFallbackSettings {
        let saved = try await save(["placeOpenScaleWorkers": .bool(enabled)], after: current, directory: directory,
                                   failure: String(localized: "The worker placement setting couldn’t be saved."))
        guard saved.placeOpenScaleWorkers == enabled else {
            throw OCError("The worker placement setting couldn’t be verified.")
        }
        return saved
    }

    /// An older plugin can still tell us what this project inherits. Never send a scoped patch to it.
    func projectSettings(session: String, directory: String) async throws -> OCFallbackSettings? {
        do {
            return try await readProject(session, directory)
        } catch let error as OCError where error.rpcMethodMissing {
            return try await settings(directory: directory)
        } catch let error as OCError where error.rpcUnavailable {
            // The legacy read also wakes a folder's plugins if necessary.
            guard let legacy = try await settings(directory: directory) else { return nil }
            do { return try await readProject(session, directory) }
            catch let error as OCError where error.rpcUnavailable || error.rpcMethodMissing { return legacy }
        }
    }

    func setProject(_ choice: OCFallbackChoice, agent: String, session: String, after current: OCFallbackSettings,
                    directory: String) async throws -> OCFallbackSettings {
        guard current.projectSessionID == session else { throw OCError("Update Fallback to set a project backup.") }
        let patch: OCValue = ["agents": .object([agent: choice.value])]
        let output = try await call("updateProjectFallbacks", ["projectSessionID": .string(session), "settings": patch,
                                                            "expectedRevision": .number(Decimal(current.revision))], directory)
        if output["error"].string == "settings_conflict" {
            throw OCError("The fallback models changed on another device. Check them and try again.")
        }
        guard output["ok"].bool == true, let saved = OCFallbackSettings(output, projectSessionID: session),
              saved.projectChoice(agent) == choice else {
            throw OCError("The project backup model couldn’t be verified.")
        }
        return saved
    }

    func changes(session: String, directory: String) async throws -> [OCFallbackChange] {
        try await call("getChanges", ["sessionID": .string(session)], directory)["changes"].array.compactMap(OCFallbackChange.init)
    }

    private func read(_ directory: String) async throws -> OCFallbackSettings {
        guard let settings = OCFallbackSettings(try await call("getFallbacks", [:], directory)) else {
            throw OCError("The fallback models couldn’t be read.")
        }
        return settings
    }

    private func readProject(_ session: String, _ directory: String) async throws -> OCFallbackSettings {
        let output = try await call("getProjectFallbacks", ["projectSessionID": .string(session)], directory)
        guard let saved = OCFallbackSettings(output, projectSessionID: session) else {
            throw OCError("The project backup models couldn’t be read.")
        }
        return saved
    }

    private func save(_ patch: OCValue, after current: OCFallbackSettings, directory: String,
                      failure: String = String(localized: "The fallback model couldn’t be saved.")) async throws -> OCFallbackSettings {
        guard current.revision >= 0 else { throw OCError("Refresh the backup models before saving.", status: 409) }
        let output = try await call("updateFallbacks", ["settings": patch, "expectedRevision": .number(Decimal(current.revision))], directory)
        if output["error"].string == "settings_conflict" {
            throw OCError("The fallback models changed on another device. Check them and try again.")
        }
        guard output["ok"].bool == true, let saved = OCFallbackSettings(output) else {
            throw OCError(failure)
        }
        return saved
    }

    private func call(_ method: String, _ input: OCValue, _ directory: String) async throws -> OCValue {
        try await api.send("POST", "/api/rpc/\(Self.pluginID)/\(method)", body: ["input": input],
                           query: OCAPI.location(directory))["output"]
    }
}

/// A project and the pages it opens share the same backup snapshot. This read doesn't hold up primary models.
@MainActor @Observable
final class OCProjectFallbacks {
    struct Scope: Equatable {
        let server: UUID
        let directory: String
        let session: String
    }

    enum Status {
        case loading, notInstalled, settings(OCFallbackSettings), failed(String)
    }

    private var scope: Scope?
    private var status: Status = .loading
    private var reading: UUID?
    private(set) var saving = false
    private(set) var saveError: String?

    func status(in scope: Scope) -> Status { self.scope == scope ? status : .loading }

    func settings(in scope: Scope) -> OCFallbackSettings? {
        guard case .settings(let settings) = status(in: scope) else { return nil }
        return settings
    }

    func load(_ scope: Scope, using api: OCAPI, refresh: Bool = false) async {
        guard !saving, api.scopeID == scope.server else { return }
        if self.scope != scope {
            status = .loading
            saveError = nil
            self.scope = scope
        }
        if !refresh {
            switch status {
            case .settings, .notInstalled: return
            default: break
            }
        }
        let ticket = UUID()
        reading = ticket
        do {
            let result = try await OCFallbackClient(api: api).projectSettings(session: scope.session, directory: scope.directory)
            guard reading == ticket, !Task.isCancelled else { return }
            status = result.map(Status.settings) ?? .notInstalled
        } catch {
            guard reading == ticket, !Task.isCancelled else { return }
            status = .failed(error.localizedDescription)
        }
    }

    func save(_ choice: OCFallbackChoice, agent: String, reviewed: OCFallbackSettings, in scope: Scope, using api: OCAPI) async {
        guard !saving, api.scopeID == scope.server, let current = settings(in: scope),
              current.projectSessionID == scope.session else { return }
        guard current == reviewed else {
            saveError = String(localized: "The backup models changed. Check them and choose again.")
            return
        }
        guard current.projectChoice(agent) != choice else { return }
        saving = true
        reading = nil
        saveError = nil
        let client = OCFallbackClient(api: api)
        do {
            status = .settings(try await client.setProject(choice, agent: agent, session: scope.session,
                                                           after: current, directory: scope.directory))
            saving = false
        } catch {
            saveError = error.localizedDescription
            saving = false
            await load(scope, using: api, refresh: true)
        }
    }
}

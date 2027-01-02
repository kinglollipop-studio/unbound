import Foundation
import Observation

/// How an API key saved in OpenCode fared when Unbound checked it with the provider.
enum OCKeyCheckState: Equatable, Sendable {
    case unchecked
    case checking
    case accepted
    case refused
    case inconclusive(OCKeyCheckIssue)
}

enum OCKeyCheckIssue: String, Equatable, Sendable {
    case offline
    case noBalance
    case busy
    case overloaded
    case noModel
    case timeout
    case unavailable
    case server

    func explanation(provider: String) -> String {
        switch self {
        case .offline:
            return "\(provider) couldn’t be reached, so this key wasn’t checked."
        case .noBalance:
            return "\(provider) has no balance right now, so this key wasn’t checked."
        case .busy:
            return "\(provider) is busy right now, so this key wasn’t checked."
        case .overloaded:
            return "\(provider) is overloaded right now, so this key wasn’t checked."
        case .noModel:
            return "OpenCode lists no chat model for \(provider) to test this key with."
        case .timeout:
            return "\(provider) took too long to answer, so this key wasn’t checked."
        case .unavailable:
            return "\(provider) didn’t answer properly, so this key wasn’t checked."
        case .server:
            return "OpenCode couldn’t run the key check. The key wasn’t rejected."
        }
    }
}

struct OCProviderKeyCheckRecord: Equatable, Sendable {
    var state: OCKeyCheckState
    var prefixNote: String?
}

/// Validation results kept on this device, keyed by the paired server and stored credential.
/// The key itself is never stored, logged or put in a message.
@MainActor @Observable
final class OCProviderKeyChecks {
    static let shared = OCProviderKeyChecks()

    private static let storageKey = "unbound.providerKeyChecks.v1"

    private struct Stored: Codable {
        let state: String
        let issue: String?
        let prefixNote: String?
    }

    private(set) var records: [String: OCProviderKeyCheckRecord] = [:]
    private(set) var revision = 0

    @ObservationIgnored private var attempts: [String: UUID] = [:]
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let storageKey: String

    init(defaults: UserDefaults? = .standard, storageKey: String = OCProviderKeyChecks.storageKey) {
        self.defaults = defaults
        self.storageKey = storageKey
        load()
    }

    // OpenCode's connection data has no key fingerprint or replacement time, so a key
    // replaced outside this app under the same credential id cannot be told apart here.
    private func key(server: String, integrationID: String, credentialID: String) -> String {
        "\(server)\u{0}\(integrationID)\u{0}\(credentialID)"
    }

    func record(server: String, integrationID: String, credentialID: String) -> OCProviderKeyCheckRecord? {
        records[key(server: server, integrationID: integrationID, credentialID: credentialID)]
    }

    func isCurrent(_ attempt: UUID, server: String, integrationID: String, credentialID: String) -> Bool {
        attempts[key(server: server, integrationID: integrationID, credentialID: credentialID)] == attempt
    }

    /// Starts one check for this saved credential, also replacing an inconclusive or refused one.
    /// Returns nil while a check is running or after an accepted result.
    @discardableResult
    func begin(server: String, integrationID: String, credentialID: String) -> UUID? {
        let storageKey = key(server: server, integrationID: integrationID, credentialID: credentialID)
        if let existing = records[storageKey] {
            switch existing.state {
            case .unchecked, .inconclusive, .refused: break
            case .checking, .accepted: return nil
            }
        }
        let attempt = UUID()
        attempts[storageKey] = attempt
        records[storageKey] = OCProviderKeyCheckRecord(state: .checking, prefixNote: records[storageKey]?.prefixNote)
        revision += 1
        return attempt
    }

    func setPrefixNote(_ note: String?, server: String, integrationID: String, credentialID: String, attempt: UUID) {
        let storageKey = key(server: server, integrationID: integrationID, credentialID: credentialID)
        guard attempts[storageKey] == attempt, records[storageKey]?.state == .checking,
              records[storageKey]?.prefixNote != note else { return }
        records[storageKey] = OCProviderKeyCheckRecord(state: .checking, prefixNote: note)
        revision += 1
    }

    func finish(_ state: OCKeyCheckState, server: String, integrationID: String, credentialID: String,
                attempt: UUID, prefixNote: String? = nil) {
        let storageKey = key(server: server, integrationID: integrationID, credentialID: credentialID)
        guard attempts[storageKey] == attempt else { return }
        attempts.removeValue(forKey: storageKey)
        let note = prefixNote ?? records[storageKey]?.prefixNote
        records[storageKey] = OCProviderKeyCheckRecord(state: state, prefixNote: note)
        revision += 1
        save()
    }

    func clear(server: String, integrationID: String, credentialID: String) {
        let storageKey = key(server: server, integrationID: integrationID, credentialID: credentialID)
        attempts.removeValue(forKey: storageKey)
        records.removeValue(forKey: storageKey)
        revision += 1
        save()
    }

    private func load() {
        guard let defaults, let data = defaults.data(forKey: storageKey),
              let stored = try? JSONDecoder().decode([String: Stored].self, from: data) else { return }
        var loaded: [String: OCProviderKeyCheckRecord] = [:]
        for (key, value) in stored {
            switch value.state {
            case "accepted": loaded[key] = .init(state: .accepted, prefixNote: value.prefixNote)
            case "refused": loaded[key] = .init(state: .refused, prefixNote: value.prefixNote)
            case "inconclusive":
                let issue = value.issue.flatMap(OCKeyCheckIssue.init(rawValue:)) ?? .server
                loaded[key] = .init(state: .inconclusive(issue), prefixNote: value.prefixNote)
            default: continue
            }
        }
        records = loaded
    }

    private func save() {
        guard let defaults else { return }
        var stored: [String: Stored] = [:]
        for (key, record) in records {
            switch record.state {
            case .accepted:
                stored[key] = .init(state: "accepted", issue: nil, prefixNote: record.prefixNote)
            case .refused:
                stored[key] = .init(state: "refused", issue: nil, prefixNote: record.prefixNote)
            case .inconclusive(let issue):
                stored[key] = .init(state: "inconclusive", issue: issue.rawValue, prefixNote: record.prefixNote)
            case .unchecked, .checking:
                continue
            }
        }
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

extension OCProviderEntry {
    /// Reads the saved check for this entry's active key connection.
    @MainActor
    func applyingKeyCheck(_ checks: OCProviderKeyChecks, server: String) -> Self {
        guard let active = activeKeyConnection else { return self }
        var checked = self
        let record = checks.record(server: server, integrationID: id, credentialID: active.id)
        checked.keyCheck = record?.state ?? .unchecked
        checked.keyPrefixNote = record?.prefixNote
        return checked
    }
}

/// One small OpenCode generation with the cheapest eligible model, used after saving a key
/// and when the owner asks to check a saved key.
@MainActor
struct OCProviderKeyChecker {
    let api: OCAPI
    let directory: String
    let integrationID: String
    let credentialID: String
    let providerName: String
    let key: String?
    let checks: OCProviderKeyChecks

    private struct Timeout: Error {}
    private static let prompt = "Reply with OK."
    private static let wait: Duration = .seconds(30)
    private static let retries: [Duration] = [.zero, .milliseconds(180), .milliseconds(420)]

    func run(attempt: UUID? = nil) async {
        let server = api.pendingTaskScope
        guard let attempt = attempt ?? checks.begin(server: server, integrationID: integrationID, credentialID: credentialID),
              checks.isCurrent(attempt, server: server, integrationID: integrationID, credentialID: credentialID) else { return }
        do {
            var chosen: Model?
            var prefixNote: String?
            for (index, delay) in Self.retries.enumerated() {
                if delay > .zero { try await Task.sleep(for: delay) }
                guard checks.isCurrent(attempt, server: server, integrationID: integrationID, credentialID: credentialID) else { return }
                let location = OCAPI.location(directory)
                async let providerReply = api.get("/api/provider", query: location)
                async let modelReply = api.get("/api/model", query: location)
                async let integrationReply: OCValue? = try? await api.get("/api/integration", query: location)
                let (providerResponse, modelResponse, integrationResponse) = try await (providerReply, modelReply, integrationReply)
                guard case .array(let providerRows) = providerResponse["data"],
                      case .array(let modelRows) = modelResponse["data"] else {
                    finish(.inconclusive(.server), attempt: attempt)
                    return
                }
                let integrationRows = integrationResponse?["data"].array ?? []
                if let key, !key.isEmpty {
                    let note = OCProviderKeyPrefix.note(
                        for: key, savedID: integrationID,
                        known: OCProviderKeyPrefix.knownProviders(integrations: integrationRows, providers: providerRows)
                    )
                    if note != nil || prefixNote == nil {
                        prefixNote = note
                        checks.setPrefixNote(note, server: server, integrationID: integrationID,
                                             credentialID: credentialID, attempt: attempt)
                    }
                }
                let routeIDs = Set(providerRows.filter { row in
                    guard row["activation"].string != "disabled" else { return false }
                    return (row["integrationID"].string ?? row["id"].string) == integrationID || row["id"].string == integrationID
                }.compactMap { $0["id"].string })
                chosen = Self.cheapestModel(in: modelRows, routes: routeIDs)
                if chosen != nil || index == Self.retries.count - 1 { break }
            }
            guard let chosen else {
                finish(.inconclusive(.noModel), attempt: attempt, prefixNote: prefixNote)
                return
            }
            guard checks.isCurrent(attempt, server: server, integrationID: integrationID, credentialID: credentialID) else { return }
            let body: OCValue = [
                "prompt": .string(Self.prompt),
                "model": .object(["providerID": .string(chosen.providerID), "id": .string(chosen.id)]),
            ]
            let reply = try await withTimeout(Self.wait) {
                try await api.send("POST", "/api/experimental/generate/text", body: body)
            }
            guard reply["data"]["text"].string != nil else {
                finish(.inconclusive(.server), attempt: attempt, prefixNote: prefixNote)
                return
            }
            finish(.accepted, attempt: attempt, prefixNote: prefixNote)
        } catch {
            finish(Self.outcome(for: error), attempt: attempt, prefixNote: checks.record(
                server: server, integrationID: integrationID, credentialID: credentialID
            )?.prefixNote)
        }
    }

    private func finish(_ state: OCKeyCheckState, attempt: UUID, prefixNote: String? = nil) {
        checks.finish(state, server: api.pendingTaskScope, integrationID: integrationID, credentialID: credentialID,
                      attempt: attempt, prefixNote: prefixNote)
    }

    private func withTimeout<T: Sendable>(_ duration: Duration, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: duration)
                throw Timeout()
            }
            guard let value = try await group.next() else { throw Timeout() }
            group.cancelAll()
            return value
        }
    }

    struct Model: Equatable, Sendable {
        let providerID: String
        let id: String
    }

    /// Cheapest enabled chat model for these routes. Unknown costs sort after known ones.
    static func cheapestModel(in rows: [OCValue], routes: Set<String>) -> Model? {
        var candidates: [(known: Bool, cost: Decimal, id: String, providerID: String)] = []
        for row in rows {
            guard let providerID = row["providerID"].string, routes.contains(providerID),
                  let id = row["id"].string, !id.isEmpty,
                  row["enabled"].bool != false else { continue }
            let type = row["type"].string ?? "chat"
            guard type == "chat" else { continue }
            if row["status"].string == "deprecated" { continue }
            let cost = Self.cost(of: row)
            candidates.append((cost != nil, cost ?? 0, id, providerID))
        }
        candidates.sort { lhs, rhs in
            if lhs.known != rhs.known { return lhs.known }
            if lhs.cost != rhs.cost { return lhs.cost < rhs.cost }
            if lhs.providerID != rhs.providerID { return lhs.providerID < rhs.providerID }
            return lhs.id < rhs.id
        }
        guard let best = candidates.first else { return nil }
        return Model(providerID: best.providerID, id: best.id)
    }

    private static func cost(of row: OCValue) -> Decimal? {
        guard let entry = row["cost"].array.first(where: { $0["input"].decimal != nil && $0["output"].decimal != nil }),
              let input = entry["input"].decimal, let output = entry["output"].decimal,
              input >= 0, output >= 0 else { return nil }
        return input + output
    }

    static func outcome(for error: Error) -> OCKeyCheckState {
        if error is Timeout || error is CancellationError { return .inconclusive(.timeout) }
        if let oc = error as? OCError {
            if let failure = oc.providerRequest { return outcome(for: failure) }
            if oc.status == 404 || oc.status == 422 { return .inconclusive(.noModel) }
            if oc.status == 408 || oc.status == 504 { return .inconclusive(.timeout) }
            return .inconclusive(.server)
        }
        if let url = error as? URLError {
            return .inconclusive(url.code == .timedOut ? .timeout : .offline)
        }
        return .inconclusive(.server)
    }

    private static func outcome(for failure: OCProviderRequestFailure) -> OCKeyCheckState {
        // OpenCode classifies provider credit, balance and quota codes as QuotaExceeded
        // before it looks at a 401 or 403 status, and reports that reason as rate_limit.
        // Treat only that structured reason/status pair as noBalance, never message text.
        if failure.reason == "rate_limit", failure.status == 401 || failure.status == 403 || failure.status == 402 {
            return .inconclusive(.noBalance)
        }
        // Any other provider 401 or 403 refuses the credential whatever reason name it reports.
        if let status = failure.status, status == 401 || status == 403 { return .refused }
        switch failure.reason {
        case "authentication":
            if failure.status == nil || failure.status == 400 { return .refused }
            return .inconclusive(.unavailable)
        case "rate_limit":
            return .inconclusive(.busy)
        case "overloaded":
            return .inconclusive(.overloaded)
        case "provider", "content_filter":
            return failure.reason == "provider" && failure.status == nil ? .inconclusive(.offline) : .inconclusive(.unavailable)
        default:
            return .inconclusive(.unavailable)
        }
    }
}

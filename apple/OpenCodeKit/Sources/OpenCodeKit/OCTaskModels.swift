import Foundation
import Observation

/// A model the app already saw in a task's own assistant history. It is
/// stronger evidence than any current default.
struct OCTaskObservedModel: Sendable, Equatable {
    let model: OCModelReference
    let messageID: String?
    let at: Date?

    /// Stock looks at the newest assistant step, even when that step has no model.
    static func latestAssistant(in messages: [OCMessage]) -> Self? {
        guard let step = messages.last(where: { $0.type == "assistant" }),
              let model = OCModelReference(native: step.raw["model"]) else { return nil }
        return Self(model: model, messageID: step.id, at: step.createdAt)
    }

    /// Native history reads with `order=desc` return the newest assistant step first.
    static func latestAssistant(inNewestFirst rows: [OCValue]) -> Self? {
        guard let step = rows.first(where: { $0["type"].string == "assistant" }),
              let model = OCModelReference(native: step["model"]) else { return nil }
        let created = step["time"]["created"].int.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
        return Self(model: model, messageID: step["id"].string, at: created)
    }
}

/// Resolves task marks without a request per row. The folder's model catalog is
/// read once and shared by every task there; observed assistant models are kept
/// ahead of later catalog changes.
@MainActor @Observable
final class OCTaskModels {
    struct CatalogRequest: Equatable, Sendable {
        let directory: String
        let revision: UInt64
    }

    private struct CachedCatalog {
        let catalog: OCModelCatalog
        let revision: UInt64
    }

    private struct Load {
        let id: UUID
        let revision: UInt64
        let task: Task<Void, Never>
    }

    @ObservationIgnored private let api: OCAPI
    @ObservationIgnored private let catalogs: OCCatalogChanges
    /// Full step metadata decides which observation is newest, without
    /// telling views about every assistant step.
    @ObservationIgnored private var observed: [String: OCTaskObservedModel] = [:]
    /// Only the model reference is published, and only when it changes.
    private var observedModels: [String: OCModelReference] = [:]
    private var loadedCatalogs: [String: CachedCatalog] = [:]
    private var failedRevision: [String: UInt64] = [:]
    @ObservationIgnored private var loading: [String: Load] = [:]

    init(api: OCAPI, catalogs: OCCatalogChanges) {
        self.api = api
        self.catalogs = catalogs
    }

    func observe(_ observation: OCTaskObservedModel, for sessionID: String) {
        guard !sessionID.isEmpty else { return }
        if let current = observed[sessionID] {
            if current == observation { return }
            // A step without a timestamp cannot be proven newer than one with a timestamp.
            if let old = current.at {
                guard let new = observation.at, new >= old else { return }
            }
        }
        observed[sessionID] = observation
        if observedModels[sessionID] != observation.model {
            observedModels[sessionID] = observation.model
        }
    }

    func observe(_ messages: [OCMessage], for sessionID: String) {
        guard let observation = OCTaskObservedModel.latestAssistant(in: messages) else { return }
        observe(observation, for: sessionID)
    }

    func model(for session: OCSession) -> OCModelReference? {
        OCSessionModelResolution.taskModel(
            session: session,
            catalog: session.directory.flatMap { loadedCatalogs[$0]?.catalog },
            observed: observedModels[session.id]
        )
    }

    func maker(for session: OCSession) -> OCModelMaker? {
        guard let model = model(for: session) else { return nil }
        return OCModelMakerResolver.maker(providerID: model.providerID, modelID: model.modelID)
    }

    /// The next catalog read a session still needs, if any. Reading this also
    /// observes the catalog revision so a default change refreshes the mark.
    func catalogRequest(for session: OCSession) -> CatalogRequest? {
        guard OCModelReference(native: session.model) == nil,
              observedModels[session.id] == nil,
              let directory = session.directory, !directory.isEmpty else { return nil }
        let revision = catalogs.revision(.models, in: directory)
        if let cached = loadedCatalogs[directory], cached.revision == revision { return nil }
        if failedRevision[directory] == revision { return nil }
        return CatalogRequest(directory: directory, revision: revision)
    }

    func prepare(for session: OCSession) async {
        guard let request = catalogRequest(for: session) else { return }
        let task: Task<Void, Never>
        if let current = loading[request.directory], current.revision == request.revision {
            task = current.task
        } else {
            let id = UUID()
            let api = api
            task = Task { [weak self] in
                do {
                    let catalog = try await OCModelClient(api: api).catalog(
                        directory: request.directory, includingProviderNames: false
                    )
                    guard !Task.isCancelled else { return }
                    self?.finish(catalog, for: request, id: id)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.finish(nil, for: request, id: id)
                }
            }
            loading[request.directory] = Load(id: id, revision: request.revision, task: task)
        }
        await task.value
    }

    private func finish(_ catalog: OCModelCatalog?, for request: CatalogRequest, id: UUID) {
        guard loading[request.directory]?.id == id else { return }
        loading[request.directory] = nil
        if let catalog {
            loadedCatalogs[request.directory] = CachedCatalog(catalog: catalog, revision: request.revision)
            failedRevision[request.directory] = nil
        } else {
            failedRevision[request.directory] = request.revision
        }
    }
}

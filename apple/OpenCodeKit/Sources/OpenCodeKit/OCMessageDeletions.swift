import Foundation
import Observation

/// Optional OpenCode RPC. Native records remain intact; only confirmed visibility is projected.
@Observable @MainActor
final class OCMessageDeletions {
    static let plugin = "unbound.message-delete"
    static let changed = "rpc.\(plugin).changed"

    enum VisibilityRead: Equatable, Sendable { case confirmed, unavailable, unconfirmed }

    private struct Scope: Hashable {
        let server: String
        let directory: String?
        let workspace: String?
        let session: String

        init(api: OCAPI, session: OCSession) {
            server = api.pendingTaskScope
            directory = session.directory
            workspace = session.workspaceID
            self.session = session.id
        }
    }

    private final class Reference {
        weak var state: OCMessageDeletions?
        var recovery: OCMessageDeletions?
        init(_ state: OCMessageDeletions) { self.state = state }
    }

    // Keep only the state with outstanding recovery alive after its transcript is evicted.
    // The pairing, directory and native session all have to match to take it back.
    private static var scopes: [Scope: Reference] = [:]

    static func scoped(api: OCAPI, session: OCSession) -> OCMessageDeletions {
        let scope = Scope(api: api, session: session)
        if let current = scopes[scope]?.state { return current }
        scopes = scopes.filter { $0.value.state != nil }
        let state = OCMessageDeletions(scope: scope, registered: true)
        scopes[scope] = Reference(state)
        return state
    }

    /// A reader that keeps its own confirmed list instead of sharing the transcript's state.
    /// Watch chat and a live call read the same session at the same time, and neither may
    /// invalidate or supersede the other's check.
    static func local(api: OCAPI, session: OCSession) -> OCMessageDeletions {
        OCMessageDeletions(scope: Scope(api: api, session: session), registered: false)
    }

    struct Restoration: Equatable, Sendable {
        fileprivate enum Origin: Equatable, Sendable { case acknowledged, recovery }
        let root: String
        let revision: Int
        fileprivate let generation: UUID
        fileprivate let origin: Origin
    }

    private struct RecoveryCandidate {
        let root: String
        let attemptedAt: Int
    }

    private struct Snapshot {
        let revision: Int
        let ids: Set<String>
        let roots: Set<String>

        init?(_ output: OCValue?) {
            guard let output, output["available"] == true, let revision = output["revision"].int, revision >= 0,
                  case let .array(ids) = output["removedIDs"], case let .array(roots) = output["rootIDs"] else { return nil }
            let removed = ids.compactMap(\.string)
            let rootIDs = roots.compactMap(\.string)
            let unique = Set(removed)
            guard ids.count == removed.count, unique.allSatisfy({ $0.hasPrefix("msg_") }),
                  roots.count == rootIDs.count, Set(rootIDs).isSubset(of: unique) else { return nil }
            self.revision = revision
            self.ids = unique
            self.roots = Set(rootIDs)
        }
    }

    private let scope: Scope?
    private let registered: Bool
    private(set) var generation = UUID()
    private(set) var revision: Int?
    private(set) var removedIDs: Set<String> = [] {
        didSet {
            if oldValue != removedIDs { maskVersion = UUID() }
        }
    }
    @ObservationIgnored private(set) var maskVersion = UUID()
    private(set) var undo: Restoration?
    private(set) var issue: String?
    private(set) var writing = false
    private var candidate: RecoveryCandidate?
    @ObservationIgnored private var revisionFloor = 0
    @ObservationIgnored private var confirmedRevision: Int?
    @ObservationIgnored private var confirmedMask: Set<String> = []
    @ObservationIgnored private var roots: Set<String> = []
    @ObservationIgnored private var readSequence = 0
    @ObservationIgnored private var latestConfirmedRead = 0
    @ObservationIgnored private var unavailableGeneration: UUID?
    @ObservationIgnored private(set) var visibilityKnown = false
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored var onProjectionChanged: (() -> Void)?

    init() { scope = nil; registered = false }
    private init(scope: Scope, registered: Bool) { self.scope = scope; self.registered = registered }

    func invalidate(clear: Bool = false) {
        generation = UUID()
        disableWrites()
        if clear {
            candidate = nil
            revisionFloor = 0
            confirmedRevision = nil
            confirmedMask = []
            roots = []
            issue = nil
            visibilityKnown = false
            setMask([])
            keepRecovery()
        }
    }

    func restoreMask(_ ids: Set<String>) {
        if confirmedRevision == nil, removedIDs.isEmpty, !ids.isEmpty {
            visibilityKnown = true
            removedIDs = ids
        }
    }

    private func setMask(_ ids: Set<String>) {
        guard removedIDs != ids else { return }
        removedIDs = ids
        onProjectionChanged?()
    }

    private func keepRecovery() {
        guard registered, let scope, let reference = Self.scopes[scope] else { return }
        reference.recovery = writing || candidate != nil ? self : nil
    }

    @discardableResult
    func update(_ output: OCValue?, generation: UUID, sequence: Int? = nil) -> Bool {
        guard generation == self.generation, unavailableGeneration != generation else { return false }
        guard let snapshot = Snapshot(output) else {
            if output?["available"] == false { visibilityKnown = true }
            disableWrites()
            return false
        }
        guard snapshot.revision >= revisionFloor else { return false }
        guard confirmedRevision != snapshot.revision || (confirmedMask == snapshot.ids && roots == snapshot.roots) else { return false }
        revisionFloor = snapshot.revision
        confirmedRevision = snapshot.revision
        confirmedMask = snapshot.ids
        roots = snapshot.roots
        visibilityKnown = true
        revision = snapshot.revision
        if let undo, undo.revision != snapshot.revision { dismissUndo() }
        // At the attempted revision, absence allows a deliberate retry. Keep
        // the candidate for a late commit, without claiming who deleted it.
        if let candidate, snapshot.revision > candidate.attemptedAt, !roots.contains(candidate.root) {
            self.candidate = nil
        }
        setMask(snapshot.ids)
        keepRecovery()
        latestConfirmedRead = max(latestConfirmedRead, sequence ?? readSequence)
        return true
    }

    @discardableResult
    func refresh(api: OCAPI, session: OCSession) async -> VisibilityRead {
        let generation = generation
        guard !Task.isCancelled else { return .unconfirmed }
        if unavailableGeneration == generation { return .unavailable }
        readSequence += 1
        let sequence = readSequence
        let before = revisionFloor
        do {
            let output = try await rpc("list", api: api, session: session)
            guard !Task.isCancelled, generation == self.generation else { return .unconfirmed }
            if update(output, generation: generation, sequence: sequence) { return .confirmed }
            // A same-or-newer reader may already have applied the same list or a newer one.
            if Snapshot(output) != nil, latestConfirmedRead >= sequence, visibilityKnown { return .confirmed }
            return .unconfirmed
        } catch {
            guard !Task.isCancelled, generation == self.generation else { return .unconfirmed }
            // Only a read that started at the same time or later can confirm this failed newer read.
            // An older stale read finishing meanwhile must not hide this failure.
            if latestConfirmedRead >= sequence { return .confirmed }
            if (error as? OCError)?.rpcUnavailable == true {
                // No actions without the plugin, but a temporary absence isn't
                // an authoritative restore of this scope's last known mask.
                guard before == revisionFloor else { return .unavailable }
                unavailableGeneration = generation
                visibilityKnown = true
                disableWrites()
                return .unavailable
            }
            guard before == revisionFloor else { return .unconfirmed }
            update(nil, generation: generation)
            return .unconfirmed
        }
    }

    var recovery: Restoration? {
        guard let revision, let candidate, roots.contains(candidate.root) else { return nil }
        return Restoration(root: candidate.root, revision: revision, generation: generation, origin: .recovery)
    }

    private func remember(_ root: String, attemptedAt revision: Int) {
        candidate = RecoveryCandidate(root: root, attemptedAt: revision)
    }

    private func offerUndo(_ root: String, revision: Int) {
        let receipt = Restoration(root: root, revision: revision, generation: generation, origin: .acknowledged)
        undo = receipt
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled, self?.undo == receipt { self?.dismissUndo() }
        }
    }

    func dismissUndo() {
        expiry?.cancel()
        expiry = nil
        undo = nil
    }

    private func disableWrites() {
        revision = nil
        dismissUndo()
    }

    func delete(root: String, api: OCAPI, session: OCSession) async {
        guard !writing, let revision, !removedIDs.contains(root) else { return }
        await write(root: root, deleting: true, at: revision, api: api, session: session)
    }

    func restore(_ choice: Restoration, api: OCAPI, session: OCSession) async {
        guard !writing else { return }
        let current = choice.origin == .acknowledged ? undo : recovery
        guard current == choice, revision == choice.revision else {
            issue = String(localized: "The conversation changed. Check it before trying again.")
            return
        }
        await write(root: choice.root, deleting: false, at: choice.revision, api: api, session: session)
    }

    private func write(root: String, deleting: Bool, at revision: Int, api: OCAPI, session: OCSession) async {
        let generation = generation
        writing = true
        // A new target replaces the previous settings action, even if the
        // new delete doesn't land. A retry of the same root keeps its lead.
        if deleting, candidate?.root != root { candidate = nil }
        keepRecovery()
        dismissUndo()
        issue = nil
        defer { writing = false; keepRecovery() }
        let output = try? await rpc(deleting ? "delete" : "restore", api: api, session: session,
                                    revision: revision, root: root)
        guard !Task.isCancelled else {
            if deleting { remember(root, attemptedAt: revision) }
            if self.revision == revision { disableWrites() }
            return
        }
        let snapshot = Snapshot(output)
        let status = output?["status"].string
        if let snapshot, ["ok", "unchanged", "conflict"].contains(status ?? ""), snapshot.revision > revisionFloor {
            // Even if a receipt doesn't confirm our action, it can rule out
            // a delayed list taken before that server revision.
            revisionFloor = snapshot.revision
            disableWrites()
        }
        switch status {
        case "ok":
            if let snapshot, snapshot.revision > revision, snapshot.revision - revision == 1,
               snapshot.roots.contains(root) == deleting {
                if deleting { remember(root, attemptedAt: revision) }
                update(output, generation: generation)
                if self.generation == generation, self.revision == snapshot.revision,
                   confirmedMask == snapshot.ids, roots == snapshot.roots {
                    if deleting, roots.contains(root) { offerUndo(root, revision: snapshot.revision) }
                    return
                }
                // A receipt from an old presentation or revision cannot
                // issue Undo. Only a current list can expose explicit Restore.
            } else {
                recordUnconfirmed(root, deleting: deleting, revision: revision)
            }
        case "unchanged":
            // The server checks this before the revision. Seeing the same
            // root is only enough to offer explicit Restore after a list.
            if deleting { remember(root, attemptedAt: revision) }
        case "conflict":
            issue = String(localized: "The conversation changed. Check it before trying again.")
        case "busy":
            issue = String(localized: "Wait for OpenCode to finish before deleting a message.")
            return
        case "unsupported":
            issue = deleting
                ? String(localized: "This message is part of an earlier summary and can’t be deleted here.")
                : String(localized: "This message can’t be restored from its earlier summary.")
            return
        case "not_found":
            issue = String(localized: "OpenCode couldn’t find this message.")
            return
        default:
            recordUnconfirmed(root, deleting: deleting, revision: revision)
        }
        if self.revision == revision { disableWrites() }
        await refresh(api: api, session: session)
    }

    private func recordUnconfirmed(_ root: String, deleting: Bool, revision: Int) {
        if deleting { remember(root, attemptedAt: revision) }
        issue = deleting
            ? String(localized: "Couldn’t confirm your Delete request. Check the conversation before trying again.")
            : String(localized: "Couldn’t confirm your restore request. Check the conversation before trying again.")
    }
    func dismissIssue() { issue = nil }

    /// A reader can be open without the source transcript. Check its own native
    /// location without starting a second transcript load or disturbing a Delete recovery.
    static func readForReview(api: OCAPI, session: OCSession) async throws -> Set<String>? {
        if session.workspaceID != nil { return nil }
        do {
            let output = try await OCMessageDeletions().rpc("list", api: api, session: session)
            try Task.checkCancellation()
            guard let snapshot = Snapshot(output) else { throw OCError("Couldn’t check which messages are visible.") }
            return snapshot.ids
        } catch let error as OCError where error.rpcUnavailable {
            return nil
        }
    }

    private func rpc(_ method: String, api: OCAPI, session: OCSession, revision: Int? = nil,
                     root: String? = nil) async throws -> OCValue {
        // Stock RPC location queries can select a local directory, not a remote workspace.
        guard session.workspaceID == nil, let directory = session.directory, !directory.isEmpty,
              scope == nil || scope == Scope(api: api, session: session) else {
            throw OCError("No local OpenCode folder.")
        }
        var input: OCValue = ["sessionID": .string(session.id)]
        if let revision, let root {
            input["revision"] = .number(Decimal(revision))
            input["messageID"] = .string(root)
        }
        return try await api.send("POST", "/api/rpc/\(Self.plugin)/\(method)", body: ["input": input],
                                  query: OCAPI.location(directory))["output"]
    }
}

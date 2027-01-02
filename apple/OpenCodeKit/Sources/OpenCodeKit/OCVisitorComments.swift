import Foundation
import Observation

struct OCVisitorScope: Hashable, Sendable {
    enum Namespace: String, Hashable, Sendable {
        case publicLinks = "unbound.public-links"
        case namedLinks = "unbound.named-links"
    }

    let artifactID: String
    let directory: String
    let namespace: Namespace

    init(artifactID: String, directory: String, namespace: Namespace = .publicLinks) {
        (self.artifactID, self.directory, self.namespace) = (artifactID, directory, namespace)
    }

    func identity(for comment: OCVisitorComment) -> OCVisitorCommentIdentity {
        .init(scope: self, publicationID: comment.publicationID, release: comment.release, commentID: comment.id)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.namespace == rhs.namespace && lhs.artifactID == rhs.artifactID
            && lhs.directory.utf8.elementsEqual(rhs.directory.utf8)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(namespace)
        hasher.combine(artifactID)
        hasher.combine(Array(directory.utf8))
    }

    func matches(_ event: OCValue) -> Bool {
        event["type"].string == "rpc.\(namespace.rawValue).visitorCommentsChanged"
            && event["location"]["directory"].string?.utf8.elementsEqual(directory.utf8) == true
            && event["location"]["workspaceID"] == .null
            && event["data"]["artifactID"].string == artifactID
    }
}

struct OCVisitorCommentIdentity: Hashable, Sendable {
    let scope: OCVisitorScope
    let publicationID: String
    let release: String?
    let commentID: String

    private var wireKeys: [[UInt8]?] {
        [Array(publicationID.utf8), release.map { Array($0.utf8) }, Array(commentID.utf8)]
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scope == rhs.scope && lhs.wireKeys == rhs.wireKeys
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(scope)
        hasher.combine(wireKeys)
    }
}

struct OCVisitorCommentsAPI: Sendable {
    struct ActiveRelease: Equatable, Sendable {
        let release: UUID
        let source: SourceWitness?
    }

    struct SourceWitness: Hashable, Sendable {
        let updated: Int
        let digest: String

        init?(_ record: OCValue) {
            guard let updated = record["sourceUpdatedAt"].int, let digest = record["sourceDigest"].string,
                  digest.utf8.count == 64,
                  digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
            (self.updated, self.digest) = (updated, digest)
        }
    }

    enum ShareState: Equatable, Sendable {
        case active(Bool), closed, legacy
        case stopOnly(UUID)
    }

    struct Page: Decodable, Sendable {
        let comments: [OCVisitorComment]
        let nextCursor: String?
    }

    enum ExactRead: Sendable {
        case current(OCVisitorComment), deleted, unavailable, unsupported
    }

    struct QuoteIssue: LocalizedError {
        let identity: OCVisitorCommentIdentity
        let read: ExactRead

        var errorDescription: String? {
            switch read {
            case .current: String(localized: "A visitor comment changed. Review it before sending it to chat.")
            case .deleted: String(localized: "A visitor deleted this comment. It wasn’t sent.")
            case .unavailable, .unsupported: String(localized: "OpenCode couldn’t confirm the current comment. Refresh and try again.")
            }
        }
    }

    let api: OCAPI
    let scope: OCVisitorScope

    func scoped(to namespace: OCVisitorScope.Namespace) -> Self {
        Self(api: api, scope: .init(artifactID: scope.artifactID, directory: scope.directory, namespace: namespace))
    }

    /// Comment status is a separate capability from publishing a guarded link.
    func managesCommentState() async throws -> Bool {
        guard scope.namespace == .publicLinks else { return true }
        do {
            let output = try await publicCall("publicLinkCapabilities", [:], forArtifact: false)
            return output["managesCommentState"].bool == true
        } catch let error as OCError where Self.unavailable(error) {
            return false
        }
    }

    func guardedPublish() async throws -> Bool {
        do {
            let value = try await publicCall("publicLinkCapabilities", [:], forArtifact: false)
            guard let enabled = value["guardedPublish"].bool else { throw OCError("OpenCode didn’t confirm how this link can be published.") }
            return enabled
        } catch let error as OCError where error.rpcUnavailable { return false }
    }

    func preparePublicLink(publicationID: String?, expectedPublicationEntry: String?, sourceUpdatedAt: Int,
                           sourceDigest: String, bundleDigest: String, entry: String) async throws -> String {
        var input: OCValue = ["sourceUpdatedAt": .number(Decimal(sourceUpdatedAt)), "sourceDigest": .string(sourceDigest),
                              "bundleDigest": .string(bundleDigest), "entry": .string(entry)]
        if let publicationID { input["publicationID"] = .string(publicationID) }
        if let expectedPublicationEntry { input["expectedPublicationEntry"] = .string(expectedPublicationEntry) }
        let output = try await publicCall("preparePublicLink", input)
        guard let intent = output["intent"].string, UUID(uuidString: intent)?.uuidString.lowercased() == intent else {
            throw OCError("OpenCode didn’t issue a reviewed publish intent.")
        }
        return intent
    }

    static func forArtifact(_ item: OCArtifactItem, library: OCArtifactLibrary) async throws -> Self? {
        guard case .published(let id) = item.source else { return nil }
        return try await forArtifact(id, library: library)
    }

    static func forArtifact(_ id: String, library: OCArtifactLibrary) async throws -> Self? {
        let record = try await library.publishedContent(id)
        // The stock RPC location query names a directory, not a separate workspace.
        let info = record["data"]["info"]
        guard OCArtifactItem.publicationID(info) == id, info["provider"].string == "local", info["visibility"].string == "local",
              record["location"]["workspaceID"] == .null,
              let directory = record["location"]["directory"].string, !directory.isEmpty else { return nil }
        return Self(api: library.api, scope: OCVisitorScope(artifactID: id, directory: directory))
    }

    func shareSettings(publicationID: String, requiresGuard: Bool = false) async throws -> ShareState {
        do {
            let output = try await publicCall("shareSettings", ["publicationID": .string(publicationID)])
            guard let allowed = output["allowComments"].bool else { throw OCError("OpenCode didn’t confirm the comment setting.") }
            switch output["state"].string {
            case "active": return .active(allowed)
            case "stopOnly" where requiresGuard && !allowed:
                if let raw = output["generation"].string, let generation = UUID(uuidString: raw),
                   generation.uuidString.lowercased() == raw { return .stopOnly(generation) }
                throw OCError("OpenCode didn’t confirm which public link can be stopped.")
            case "closed" where !allowed: return .closed
            case "legacy" where !allowed && !requiresGuard: return .legacy
            default: throw OCError("OpenCode didn’t confirm whether the public link is open.")
            }
        } catch let error as OCError where error.rpcUnavailable && !requiresGuard {
            return .legacy
        }
    }

    /// Best effort for display only. Old servers don't include a confirmed active release.
    func activeRelease(publicationID: String) async -> UUID? {
        await activeShare(publicationID: publicationID)?.release
    }

    func activeShare(publicationID: String) async -> ActiveRelease? {
        let record: OCValue
        switch scope.namespace {
        case .publicLinks:
            guard let output = try? await publicCall("shareSettings", ["publicationID": .string(publicationID)]),
                  output["state"].string == "active", output["allowComments"].bool != nil else { return nil }
            record = output
        case .namedLinks:
            guard UUID(uuidString: publicationID) != nil,
                  let output = try? await call("namedLinkState", [:]), output["problem"] == .null,
                  output["stoppedVersion"] == .null else { return nil }
            // The share's id is the current visitor generation, not the artifact id or manage token.
            let share = output["share"]
            guard share["id"].string == publicationID, share["allowComments"].bool != nil else { return nil }
            record = share
        }
        guard let release = record["release"].string.flatMap(UUID.init(uuidString:)) else { return nil }
        return .init(release: release, source: SourceWitness(record))
    }

    func setShareSettings(publicationID: String, allowComments: Bool) async throws -> Bool {
        try await settings("setShareSettings", ["publicationID": .string(publicationID), "allowComments": .bool(allowComments)])
    }

    /// False means a legacy link, not a failed or unconfirmed close.
    func stopPublicLink(publicationID: String, requiresGuard: Bool = false, generation: UUID? = nil) async throws -> Bool {
        do {
            var input: OCValue = ["publicationID": .string(publicationID)]
            if let generation { input["generation"] = .string(generation.uuidString.lowercased()) }
            let output = try await publicCall("stopPublicLink", input)
            guard let stopped = output["stopped"].bool, stopped || !requiresGuard else {
                throw OCError("OpenCode didn’t confirm whether the link closed.")
            }
            return stopped
        } catch let error as OCError where error.rpcUnavailable && !requiresGuard {
            return false
        }
    }

    func list(after: String?) async throws -> Page? {
        let named = scope.namespace == .namedLinks
        var input: OCValue = [:]
        if let after { input[named ? "before" : "after"] = .string(after) }
        do {
            let output = try await call(named ? "namedLinkComments" : "listVisitorComments", input)
            if named { try checkProblem(output) }
            let cursor = output[named ? "nextBefore" : "nextCursor"]
            guard case .array(let rows) = output["comments"], cursor == .null || cursor.string != nil else {
                throw Self.unverified
            }
            return Page(comments: try rows.map(decodeComment), nextCursor: cursor.string)
        } catch let error as OCError where Self.unavailable(error) {
            return nil
        }
    }

    fileprivate func setState(_ state: OCVisitorComment.State, for comment: OCVisitorComment) async throws -> OCVisitorComment {
        guard var input = identityInput(for: comment), state != comment.effectiveState else { throw Self.unverified }
        guard try await managesCommentState() else { throw OCError("This server doesn’t support changing comment status.") }
        input["expectedState"] = .string(comment.effectiveState.rawValue)
        input["state"] = .string(state.rawValue)
        let output = try await call("setVisitorCommentState", input)
        try checkProblem(output)
        let confirmed = try decodeComment(output["comment"])
        guard scope.identity(for: confirmed) == scope.identity(for: comment), confirmed.state == state else {
            throw Self.unverified
        }
        return confirmed
    }

    func readExact(_ comment: OCVisitorComment) async -> ExactRead {
        guard let input = identityInput(for: comment) else { return .unavailable }
        do {
            let output = try await call("readVisitorComment", input)
            try checkProblem(output)
            switch output["status"].string {
            case "deleted" where output["comment"] == .null:
                return .deleted
            case "current":
                let current = try decodeComment(output["comment"])
                guard scope.identity(for: current) == scope.identity(for: comment) else { return .unavailable }
                return .current(current)
            default:
                return .unavailable
            }
        } catch let error as OCError where error.rpcUnavailable || error.rpcMethodMissing {
            // Only a typed unsupported RPC can fall back to the old destination proof.
            return .unsupported
        } catch {
            return .unavailable
        }
    }

    /// Never replace what the owner approved with unread words. The caller still verifies the destination.
    func requireCurrentQuote(_ quote: OCVisitorFeedbackBatch.Quote) async throws {
        let read = await readExact(quote.comment)
        try Task.checkCancellation()
        switch read {
        case .unsupported: return
        case .current(let current):
            let fresh = OCVisitorFeedbackBatch.Quote(comment: current, emailVerified: current.verifiedEmail != nil)
            if fresh.text.utf8.elementsEqual(quote.text.utf8), fresh.forDraft.comment == quote.forDraft.comment { return }
        case .deleted, .unavailable: break
        }
        throw QuoteIssue(identity: scope.identity(for: quote.comment), read: read)
    }

    func resolveDestination(for comment: OCVisitorComment) async throws -> String? {
        try await destinationWitness(for: comment)?.sessionID
    }

    func destinationWitness(for comment: OCVisitorComment) async throws -> (sessionID: String, sourceSessionID: String?)? {
        guard let input = identityInput(for: comment) else { return nil }
        let output = try await call("resolveVisitorCommentDestination", input)
        guard case .object = output else { throw Self.unverified }
        guard let sessionID = output["sessionID"].string, !sessionID.isEmpty else { return nil }
        guard let witness = output.object["sourceSessionID"] else { return (sessionID, nil) }
        guard let sourceSessionID = witness.string, !sourceSessionID.isEmpty else { throw Self.unverified }
        return (sessionID, sourceSessionID)
    }

    private static let unverified = OCError("OpenCode didn’t confirm the visitor comment.")

    private static func unavailable(_ error: OCError) -> Bool {
        error.rpcUnavailable || error.rpcMethodMissing || (error.status == 404 && !error.folderMissing)
    }

    private func identityInput(for comment: OCVisitorComment) -> OCValue? {
        guard let release = comment.release, comment.releaseID != nil, !comment.id.isEmpty, !comment.publicationID.isEmpty,
              scope.namespace != .namedLinks || UUID(uuidString: comment.publicationID) != nil else { return nil }
        return ["publicationID": .string(comment.publicationID), "release": .string(release), "commentID": .string(comment.id)]
    }

    func decodeComment(_ raw: OCValue) throws -> OCVisitorComment {
        guard case .object = raw else { throw Self.unverified }
        var value = raw
        if scope.namespace == .publicLinks { value["verifiedEmail"] = .null }
        guard let comment = try? JSONDecoder().decode(OCVisitorComment.self, from: JSONEncoder().encode(value)),
              !comment.id.isEmpty, !comment.publicationID.isEmpty else { throw Self.unverified }
        if scope.namespace == .namedLinks {
            guard UUID(uuidString: comment.publicationID) != nil, comment.releaseID != nil, comment.state != nil,
                  comment.verifiedEmail.map({ !$0.isEmpty && $0.utf8.elementsEqual(comment.author.utf8) }) == true else {
                throw Self.unverified
            }
        }
        return comment
    }

    private func checkProblem(_ output: OCValue) throws {
        guard case .object = output else { throw Self.unverified }
        if output["problem"] != .null {
            guard let problem = output["problem"].string, !problem.isEmpty else { throw Self.unverified }
            throw OCError(problem)
        }
    }

    private func settings(_ method: String, _ input: OCValue) async throws -> Bool {
        let output = try await publicCall(method, input)
        guard let allowed = output["allowComments"].bool else {
            throw OCError("OpenCode didn’t confirm the comment setting.")
        }
        return allowed
    }

    private func publicCall(_ method: String, _ input: OCValue, forArtifact: Bool = true) async throws -> OCValue {
        try await call(method, input, namespace: .publicLinks, forArtifact: forArtifact)
    }

    private func call(_ method: String, _ input: OCValue, namespace: OCVisitorScope.Namespace? = nil,
                      forArtifact: Bool = true) async throws -> OCValue {
        var input = input
        if forArtifact { input["artifactID"] = .string(scope.artifactID) }
        return try await api.send("POST", "/api/rpc/\((namespace ?? scope.namespace).rawValue)/\(method)", body: ["input": input],
                                  query: OCAPI.location(scope.directory))["output"]
    }
}

@MainActor @Observable final class OCVisitorInbox {
    private struct Selection: Equatable {
        let server: UUID
        let scope: OCVisitorScope
    }

    private struct Retained {
        let selection: Selection
        let receipt = UUID()
        var comment: OCVisitorComment
        var pending = true
        var unavailable = false
    }

    private(set) var available = false
    private(set) var comments: [OCVisitorComment] = []
    private(set) var nextCursor: String?
    private(set) var working = false
    private var listFailed = false
    private(set) var readRevision: UInt64 = 0
    private(set) var changingState: OCVisitorCommentIdentity?
    private var selection: Selection?
    private var visit = UUID()
    private var request: UUID?
    private var pages = 1
    private var retained: Retained?
    private var deleted: Set<OCVisitorCommentIdentity> = []

    var failed: Bool { listFailed || (retained?.selection == selection && retained?.unavailable == true) }

    /// The loaded pages, plus the comment an alert named while its own page isn't among them.
    var listed: [OCVisitorComment] {
        guard let retained, retained.selection == selection else { return comments }
        let scope = retained.selection.scope, identity = scope.identity(for: retained.comment)
        guard let index = comments.firstIndex(where: { scope.identity(for: $0) == identity }) else {
            return retained.pending ? comments : comments + [retained.comment]
        }
        // A page can finish while the exact read is pending. Don't open the alert on those words.
        var rows = comments
        if retained.pending { rows.remove(at: index) }
        else { rows[index] = retained.comment }
        return rows
    }

    func retain(_ comment: OCVisitorComment, using client: OCVisitorCommentsAPI) {
        let selected = Selection(server: client.api.scopeID, scope: client.scope)
        guard selected != selection || !deleted.contains(client.scope.identity(for: comment)) else { return }
        retained = Retained(selection: selected, comment: comment)
    }

    func isUnavailable(_ identity: OCVisitorCommentIdentity) -> Bool {
        guard let retained, retained.selection == selection, retained.unavailable else { return false }
        return identity == retained.selection.scope.identity(for: retained.comment)
    }

    func applyQuoteIssue(_ issue: OCVisitorCommentsAPI.QuoteIssue) {
        guard selection?.scope == issue.identity.scope else { return }
        if case .unavailable = issue.read {
            apply(issue.read, to: issue.identity)
            return
        }
        if working {
            // An older page request must not undo a fresher exact read.
            (request, working) = (nil, false)
            readRevision &+= 1
        }
        apply(issue.read, to: issue.identity)
    }

    func refresh(_ client: OCVisitorCommentsAPI) async {
        let selected = Selection(server: client.api.scopeID, scope: client.scope)
        if selection != selected {
            selection = selected
            visit = UUID()
            (available, comments, nextCursor, pages) = (false, [], nil, 1)
            deleted.removeAll()
            if retained?.selection == selected { retained?.pending = true }
        }
        await read(client, startingAt: nil, count: pages)
    }

    func loadMore(_ client: OCVisitorCommentsAPI) async {
        guard selection == Selection(server: client.api.scopeID, scope: client.scope),
              !working, let nextCursor else { return }
        await read(client, startingAt: nextCursor, count: 1)
    }

    func setState(_ state: OCVisitorComment.State, for comment: OCVisitorComment, using client: OCVisitorCommentsAPI) async throws {
        let identity = client.scope.identity(for: comment)
        guard selection == Selection(server: client.api.scopeID, scope: client.scope), changingState == nil else {
            throw OCError("Open the comment again before changing its status.")
        }
        changingState = identity
        defer { changingState = nil }
        let revision = readRevision, wasReading = working, selectedVisit = visit
        let confirmed: OCVisitorComment
        do {
            guard let row = comments.first(where: { client.scope.identity(for: $0) == identity }),
                  row.effectiveState == comment.effectiveState else {
                throw OCError("The comment changed. Review it before changing its status.")
            }
            confirmed = try await client.setState(state, for: row)
            try Task.checkCancellation()
            guard visit == selectedVisit else { throw CancellationError() }
        } catch {
            if visit == selectedVisit {
                // A request can fail or be cancelled after the server saves it.
                if Task.isCancelled {
                    await Task {
                        guard visit == selectedVisit else { return }
                        await refresh(client)
                    }.value
                } else {
                    await refresh(client)
                }
            }
            throw error
        }
        // If another read overlapped the write, re-read instead of overwriting a fresher snapshot.
        if wasReading || revision != readRevision {
            await refresh(client)
            try Task.checkCancellation()
            guard visit == selectedVisit else { throw CancellationError() }
            guard available, !listFailed, comments.contains(where: {
                client.scope.identity(for: $0) == identity && $0.effectiveState == state
            }) else {
                throw OCError("The status was saved, but this device couldn’t confirm the current list. Refresh comments.")
            }
        } else {
            apply(.current(confirmed), to: identity)
        }
    }

    private func read(_ client: OCVisitorCommentsAPI, startingAt start: String?, count: Int) async {
        let id = UUID()
        readRevision &+= 1
        (request, working, listFailed) = (id, true, false)
        defer { if request == id { working = false } }
        do {
            try await readPages(client, startingAt: start, count: count, request: id)
        } catch {
            guard request == id, !Task.isCancelled else { return }
            if let error = error as? OCError, error.status == 401 || error.status == 403 {
                (available, comments, nextCursor, pages) = (false, [], nil, 1)
            }
            listFailed = true
        }
        guard request == id, !Task.isCancelled, let kept = retained, kept.selection == selection else { return }
        // Read the exact row after the list so its snapshot cannot be older than the rows it replaces.
        let result = await client.readExact(kept.comment)
        guard request == id, !Task.isCancelled, retained?.receipt == kept.receipt else { return }
        apply(result, to: client.scope.identity(for: kept.comment))
    }

    private func readPages(_ client: OCVisitorCommentsAPI, startingAt start: String?, count: Int,
                           request id: UUID) async throws {
        var found = start == nil ? [] : comments
        var seen = Set(found.map { client.scope.identity(for: $0) })
        var cursor = start, cursors: Set<String> = []
        for _ in 0..<count {
            if let cursor { cursors.insert(cursor) }
            let page = try await client.list(after: cursor)
            guard request == id, !Task.isCancelled else { return }
            guard let page else {
                guard cursor == nil else { throw OCError("OpenCode didn’t load the remaining visitor comments.") }
                (available, comments, nextCursor, pages) = (false, [], nil, 1)
                return
            }
            found.append(contentsOf: page.comments.filter {
                let identity = client.scope.identity(for: $0)
                return !deleted.contains(identity) && seen.insert(identity).inserted
            })
            if let next = page.nextCursor, next.isEmpty || cursors.contains(next) {
                throw OCError("OpenCode didn’t confirm the remaining visitor comments.")
            }
            cursor = page.nextCursor
            if cursor == nil { break }
        }
        (available, comments, nextCursor) = (true, found, cursor)
        if start != nil { pages += 1 }
    }

    private func apply(_ result: OCVisitorCommentsAPI.ExactRead, to identity: OCVisitorCommentIdentity) {
        let scope = identity.scope
        let retainedMatches = retained.map {
            $0.selection == selection && $0.selection.scope.identity(for: $0.comment) == identity
        } == true
        let index = comments.firstIndex { scope.identity(for: $0) == identity }
        switch result {
        case .current(let current):
            guard !deleted.contains(identity) else { return }
            if let index { comments[index] = current }
            if retainedMatches {
                retained?.comment = current
                retained?.unavailable = false
            }
        case .deleted:
            deleted.insert(identity)
            if let index { comments.remove(at: index) }
            if retainedMatches { retained = nil }
        case .unavailable:
            if retainedMatches { retained?.unavailable = true }
        case .unsupported:
            // Older servers have the list, but not a tombstone or an exact row read.
            if retainedMatches {
                if let index { retained?.comment = comments[index] }
                retained?.unavailable = false
            }
        }
        if retainedMatches { retained?.pending = false }
    }
}

/// Follow the paired workspace's existing stream, without reading or notifying about other artifacts.
@MainActor @Observable final class OCVisitorChanges {
    private(set) var shareRevision: UInt64 = 0
    /// The event stream recovered, even if the workspace health read never went offline.
    private(set) var connectionRevision: UInt64 = 0
    @ObservationIgnored private var listeners: [UUID: (scope: OCVisitorScope, updates: AsyncStream<Void>.Continuation)] = [:]

    func updates(for scope: OCVisitorScope) -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        listeners[id] = (scope, continuation)
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.listeners[id] = nil }
        }
        return stream
    }

    func refreshOpenInboxes() {
        for listener in listeners.values { listener.updates.yield(()) }
    }

    func accept(_ event: OCValue) {
        switch event["type"].string {
        case "server.connected", "location.shutdown", "config.updated", "plugin.updated", "plugin.installed", "plugin.removed":
            shareRevision &+= 1
        default: break
        }
        if event["type"] == "server.connected" {
            connectionRevision &+= 1
            return refreshOpenInboxes()
        }
        for listener in listeners.values where listener.scope.matches(event) {
            listener.updates.yield(())
        }
    }
}

/// Independent of the comment list: the original record may not load on the first attempt.
@MainActor @Observable final class OCVisitorSource {
    private(set) var client: OCVisitorCommentsAPI?
    private(set) var failed = false
    private(set) var working = false
    private var receipt: UUID?

    func seed(_ value: OCVisitorCommentsAPI) {
        receipt = UUID()
        (client, failed, working) = (value, false, false)
    }

    func load(_ read: () async throws -> OCVisitorCommentsAPI?) async {
        let attempt = UUID()
        (receipt, client, failed, working) = (attempt, nil, false, true)
        defer { if receipt == attempt { working = false } }
        do {
            let result = try await read()
            if receipt == attempt, !Task.isCancelled { client = result }
        } catch {
            if receipt == attempt, !Task.isCancelled { failed = (error as? OCError)?.artifactMissing != true }
        }
    }
}

@MainActor final class OCVisitorVisit {
    private var current = true
    var isCurrent: Bool { current && !Task.isCancelled }

    func end() { current = false }

    func check() throws {
        guard isCurrent else { throw CancellationError() }
    }

    func commit<T>(_ perform: () throws -> T) throws -> T {
        try check()
        return try perform()
    }
}

extension OCDraftFile {
    mutating func prepareVisitorFeedback(_ draft: String) throws {
        guard isEmpty, replyTo == nil, editing == nil else { throw OCError("The owning chat already has a draft. Send or clear it first.") }
        appendIdea(draft)
    }

    static func writeVisitorFeedback(_ text: String, at path: URL) throws {
        var draft: Self
        do { draft = try JSONDecoder().decode(Self.self, from: Data(contentsOf: path)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { draft = Self() }
        try draft.prepareVisitorFeedback(text)
        try draft.store(at: path)
    }
}

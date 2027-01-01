import Foundation
import Observation

struct OCNamedLink: Equatable, Sendable {
    struct Recipient: Decodable, Equatable, Sendable, Identifiable {
        enum Role: String, Decodable, Sendable { case view, comment }
        enum State: String, Decodable, Sendable { case active, pending }

        let email: String
        let role: Role
        let scope: String
        let state: State

        var id: String { scope }
    }

    let id: String
    let url: URL
    let version: String
    let release: String
    let allowComments: Bool
    let recipients: [Recipient]

    fileprivate static let recipientLimit = 40

    fileprivate func recipient(email: String) -> Recipient? {
        recipients.first { $0.email.lowercased() == email }
    }

    fileprivate func matchesPublication(_ other: Self) -> Bool {
        id == other.id && release == other.release && url == other.url
    }

    init(_ value: OCValue) throws {
        guard let id = value["id"].string, !id.isEmpty,
              let raw = value["url"].string, let url = URL(string: raw), url.scheme == "https",
              let host = url.host(), !host.isEmpty, url.user() == nil, url.password() == nil,
              let version = value["version"].string, !version.isEmpty,
              let release = value["release"].string, !release.isEmpty,
              let allowComments = value["allowComments"].bool,
              case .array = value["recipients"] else { throw OCNamedLinksAPI.unverified }
        let recipients = try JSONDecoder().decode([Recipient].self, from: JSONEncoder().encode(value["recipients"]))
        guard recipients.allSatisfy({ !$0.email.isEmpty && !$0.scope.isEmpty }),
              Set(recipients.map(\.scope)).count == recipients.count,
              Set(recipients.map(\.email)).count == recipients.count else { throw OCNamedLinksAPI.unverified }
        (self.id, self.url, self.version, self.release) = (id, url, version, release)
        (self.allowComments, self.recipients) = (allowComments, recipients)
    }
}

@MainActor @Observable final class OCNamedInviteDraft {
    var email = "" {
        didSet { if email != oldValue { problem = nil } }
    }
    private(set) var problem: String?
    private(set) var working = false
    private var reviewedLink: OCNamedLink
    private var attempted = Set<String>()
    private var added = false

    init(link: OCNamedLink) { reviewedLink = link }

    var hasText: Bool { !email.trimmingCharacters(in: Self.emailWhitespace).isEmpty }

    func isFull(_ link: OCNamedLink?) -> Bool {
        guard let link, reviewedLink.matchesPublication(link) else { return false }
        return link.recipients.count >= OCNamedLink.recipientLimit
    }

    func submit(using sharing: OCNamedArtifactSharing) async -> OCNamedLink.Recipient? {
        guard !working, !sharing.working, !added, hasText, !Task.isCancelled else { return nil }
        guard let address = Self.canonicalEmail(email) else {
            problem = String(localized: "Enter a valid email address, like alex@example.com.")
            return nil
        }
        (working, problem) = (true, nil)
        defer { working = false }

        // Recover a missing read before offering another write, without changing the draft's destination.
        let wasUnverified = sharing.review() == nil
        if wasUnverified { await sharing.look() }
        guard let review = sharing.review(), let link = review.link, reviewedLink.matchesPublication(link),
              !Task.isCancelled else {
            problem = sharing.problem ?? Self.changed
            return nil
        }
        if let recipient = link.recipient(email: address) {
            if attempted.contains(address) {
                guard recipient.role == .view else {
                    problem = OCNamedLinksAPI.unverified.localizedDescription
                    return nil
                }
                added = true
                return recipient
            }
            problem = String(localized: "This person already has access.")
            return nil
        }
        guard !isFull(link) else { return nil }
        guard !wasUnverified, reviewedLink == link else {
            reviewedLink = link
            problem = Self.changed
            return nil
        }

        if await sharing.invite(address, on: review) { attempted.insert(address) }
        if let current = sharing.state.share, reviewedLink.matchesPublication(current) {
            reviewedLink = current
            if attempted.contains(address), let recipient = current.recipient(email: address), recipient.role == .view {
                added = true
                return recipient
            }
        }
        problem = sharing.problem ?? OCNamedLinksAPI.unverified.localizedDescription
        return nil
    }

    private static let changed = String(localized: "Sharing status changed. Review the link before trying again.")
    // Match the authority's String.trim() (ECMAScript whitespace), then its ASCII dot-atom and DNS labels.
    private nonisolated static let emailWhitespace = CharacterSet(
        charactersIn: "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}"
    )

    nonisolated static func canonicalEmail(_ input: String) -> String? {
        let email = input.trimmingCharacters(in: emailWhitespace).lowercased()
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, email.utf8.count <= 254, parts[0].utf8.count <= 64 else { return nil }
        let atom = #"[a-z0-9!#$%&'*+/=?^_`{|}~-]+"#
        let label = #"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"#
        let local = String(parts[0]), domain = String(parts[1])
        guard local.range(of: #"\A"# + atom + #"(?:\."# + atom + #")*\z"#, options: .regularExpression) != nil,
              domain.range(of: #"\A(?:"# + label + #"\.)+"# + label + #"\z"#, options: .regularExpression) != nil,
              !domain.hasSuffix(".invalid") else { return nil }
        return email
    }
}

struct OCNamedLinksAPI: Sendable {
    struct Snapshot: Equatable, Sendable {
        let share: OCNamedLink?
        let stoppedVersion: String?

        init(_ output: OCValue) throws {
            try OCNamedLinksAPI.check(output)
            if output["stoppedVersion"] != .null {
                guard output["share"] == .null, let version = output["stoppedVersion"].string, !version.isEmpty else {
                    throw OCNamedLinksAPI.unverified
                }
                (share, stoppedVersion) = (nil, version)
            } else {
                (share, stoppedVersion) = (output["share"] == .null ? nil : try OCNamedLink(output["share"]), nil)
            }
        }
    }

    enum Change: Sendable {
        case invite(String)
        case role(OCNamedLink.Recipient, OCNamedLink.Recipient.Role)
        case remove(OCNamedLink.Recipient)
        case comments(Bool)
        case stop

        fileprivate var input: OCValue {
            switch self {
            case .invite(let email): ["operation": "invite", "email": .string(email), "role": "view"]
            case .role(let recipient, let role):
                ["operation": "role", "email": .string(recipient.email), "scope": .string(recipient.scope), "role": .string(role.rawValue)]
            case .remove(let recipient): ["operation": "remove", "email": .string(recipient.email), "scope": .string(recipient.scope)]
            case .comments(let allowed): ["operation": "comments", "allowComments": .bool(allowed)]
            case .stop: ["operation": "stop"]
            }
        }

        fileprivate func fits(_ link: OCNamedLink) -> Bool {
            switch self {
            case .invite(let email):
                link.recipient(email: email) == nil && link.recipients.count < OCNamedLink.recipientLimit
            case .role(let recipient, let role): link.recipients.contains(recipient) && recipient.role != role
            case .remove(let recipient): link.recipients.contains(recipient)
            case .comments(let value): link.allowComments != value
            case .stop: true
            }
        }
    }

    let api: OCAPI
    let scope: OCVisitorScope

    static let unverified = OCError("OpenCode didn’t confirm who can open this link.")

    static func forArtifact(_ item: OCArtifactItem, library: OCArtifactLibrary) async throws -> Self? {
        // Named access is for the private artifact, never a public copy or a workspace file.
        guard let owner = try await OCVisitorCommentsAPI.forArtifact(item, library: library) else { return nil }
        let client = Self(api: library.api, scope: owner.scope)
        return try await client.available() ? client : nil
    }

    private func available() async throws -> Bool {
        do {
            let output = try await call("namedLinkCapabilities", [:], forArtifact: false)
            guard let available = output["available"].bool else { throw Self.unverified }
            return available
        } catch let error as OCError where error.rpcUnavailable || error.rpcMethodMissing || error.status == 404 {
            return false
        }
    }

    func read() async throws -> Snapshot {
        try Snapshot(await call("namedLinkState", [:]))
    }

    func prepare(_ files: OCArtifactLibrary.ReviewedArtifactFiles, sourceVersion: Int?) async throws {
        let input = try sourceInput(files, version: sourceVersion)
        do {
            let output = try await call("prepareNamedLink", input)
            try Self.check(output)
            guard output["ready"] == true else { throw Self.unverified }
        } catch let error as OCError where error.rpcMethodMissing {
            // Other named-sharing methods can be supported without this optional preflight.
        }
    }

    func publish(_ files: OCArtifactLibrary.ReviewedArtifactFiles, sourceVersion: Int?, expectedVersion: String?,
                 restoreRecipients: Bool = false) async throws {
        var input = try sourceInput(files, version: sourceVersion)
        if let expectedVersion { input["expectedVersion"] = .string(expectedVersion) }
        if restoreRecipients { input["restoreRecipients"] = true }
        guard let share = try Snapshot(await call("publishNamedLink", input)).share,
              !restoreRecipients || !share.allowComments else { throw Self.unverified }
    }

    private func sourceInput(_ files: OCArtifactLibrary.ReviewedArtifactFiles, version: Int?) throws -> OCValue {
        guard files.directory == scope.directory, let updated = files.source.updated.int else { throw Self.unverified }
        var input: OCValue = ["sourceUpdatedAt": .number(Decimal(updated)), "sourceDigest": .string(files.digest)]
        if let version { input["sourceVersion"] = .number(Decimal(version)) }
        return input
    }

    func manage(_ change: Change, version: String) async throws -> Snapshot {
        var fields = change.input
        fields["expectedVersion"] = .string(version)
        return try Snapshot(await call("manageNamedLink", fields))
    }

    @discardableResult
    func stop(version: String, retainRecipients: Bool = false) async throws -> Snapshot {
        var input: OCValue = ["operation": "stop", "expectedVersion": .string(version)]
        if retainRecipients { input["retainRecipients"] = true }
        let stopped = try Snapshot(await call("manageNamedLink", input))
        let confirmed = try await read()
        guard stopped.share == nil, confirmed.share == nil,
              stopped.stoppedVersion == nil || stopped.stoppedVersion == confirmed.stoppedVersion else { throw Self.unverified }
        return confirmed
    }

    private static func check(_ output: OCValue) throws {
        guard case .object = output else { throw unverified }
        if output["problem"] != .null {
            guard let problem = output["problem"].string else { throw unverified }
            if !problem.isEmpty { throw OCError(problem) }
        }
    }

    private func call(_ method: String, _ fields: OCValue, forArtifact: Bool = true) async throws -> OCValue {
        var input = fields
        if forArtifact { input["artifactID"] = .string(scope.artifactID) }
        return try await api.send("POST", "/api/rpc/unbound.named-links/\(method)", body: ["input": input],
                                  query: OCAPI.location(scope.directory))["output"]
    }
}

/// The ordinary Stop action still uses its existing API. Changing the audience additionally
/// requires a single guarded release and a server-side comparison against that exact release.
private struct OCPublicAudienceClient {
    struct Release: Equatable {
        let link: OCPublicLink
        let release: String
        let generation: String?
    }

    let library: OCArtifactLibrary
    let scope: OCVisitorScope

    private static let unverified = OCError("Unbound couldn’t verify the public link. Review sharing before trying again.")

    func review(_ link: OCPublicLink) async throws -> Release? {
        guard try await call("publicLinkCapabilities", [:])["comparesStopRelease"] == true else { return nil }
        let copies = try await copies()
        guard copies.count == 1, let copy = copies.first, copy.guarded, copy.provider == "cloudflare",
              copy.link == link else { return nil }
        let output = try await call("shareSettings", fields(for: link))
        guard output["state"] == "active", output["allowComments"].bool != nil,
              let release = identifier(output["release"]) else { return nil }
        let generation = identifier(output["generation"])
        guard output["generation"] == .null || generation != nil else { return nil }
        return Release(link: link, release: release, generation: generation)
    }

    func close(_ reviewed: Release) async throws {
        var input = fields(for: reviewed.link)
        input["expectedRelease"] = .string(reviewed.release)
        if let generation = reviewed.generation { input["generation"] = .string(generation) }
        guard try await call("stopPublicLink", input)["stopped"] == true else { throw Self.unverified }
        let closed = try await call("shareSettings", fields(for: reviewed.link))
        guard closed["state"] == "closed", closed["allowComments"] == false else { throw Self.unverified }

        let remaining = try await copies()
        if !remaining.isEmpty {
            guard remaining.count == 1, let copy = remaining.first, copy.link == reviewed.link,
                  copy.guarded, copy.provider == "cloudflare" else { throw Self.unverified }
            try await library.remove(reviewed.link.id)
        }
    }

    func confirmNoCopies() async throws {
        guard try await copies().isEmpty else { throw Self.unverified }
    }

    private func identifier(_ value: OCValue) -> String? {
        guard let raw = value.string, UUID(uuidString: raw)?.uuidString.lowercased() == raw else { return nil }
        return raw
    }

    private func copies() async throws -> [OCArtifactLibrary.PublicCopy] {
        try await library.publicCopies(of: scope.artifactID, directory: scope.directory)
    }

    private func fields(for link: OCPublicLink) -> OCValue {
        ["artifactID": .string(scope.artifactID), "publicationID": .string(link.id)]
    }

    private func call(_ method: String, _ input: OCValue) async throws -> OCValue {
        try await library.api.send("POST", "/api/rpc/unbound.public-links/\(method)", body: ["input": input],
                                   query: OCAPI.location(scope.directory))["output"]
    }
}

@MainActor @Observable final class OCNamedArtifactSharing {
    struct PreviewVersion: Sendable {
        let number: Int
        let entry: String
        let archive: OCMockupReview.Archive

        fileprivate func matching(_ files: OCArtifactLibrary.ReviewedArtifactFiles) async -> Int? {
            guard number > 0, entry.utf8.elementsEqual(files.entry.utf8) else { return nil }
            var bytes = archive.files.mapValues { Data($0.utf8) }
            for path in archive.binary.keys {
                guard bytes[path] == nil, let file = try? await archive.read(path) else { return nil }
                bytes[path] = file
            }
            return OCPublicCopy.bundleDigest(entry: entry, files: bytes) == files.digest ? number : nil
        }
    }

    enum State: Equatable {
        case looking, unavailable, unknown
        case off(stoppedVersion: String?)
        case active(OCNamedLink)

        var share: OCNamedLink? { if case .active(let share) = self { share } else { nil } }
        var isOff: Bool { if case .off = self { true } else { false } }
        var stoppedVersion: String? { if case .off(let version) = self { version } else { nil } }

        init(_ snapshot: OCNamedLinksAPI.Snapshot) {
            self = snapshot.share.map(Self.active) ?? .off(stoppedVersion: snapshot.stoppedVersion)
        }
    }

    struct Review: Equatable, Sendable {
        fileprivate let server: UUID
        fileprivate let scope: OCVisitorScope
        fileprivate let link: OCNamedLink?
        fileprivate let expectedVersion: String?
    }

    struct LimitReview: Equatable {
        fileprivate let named: Review
        fileprivate let publication: OCPublicAudienceClient.Release
    }

    let library: OCArtifactLibrary
    let item: OCArtifactItem
    let seen: OCPublishedSnapshot?
    let seenFiles: OCArtifactPreviewFiles?
    private let previewVersion: PreviewVersion?
    private(set) var state: State = .looking
    private(set) var working = false
    private(set) var problem: String?
    private(set) var pendingComments: Bool?
    private(set) var commentsUnverified = false
    private(set) var turningOffLink = false
    private var commentSave: Task<Bool, Never>?
    private var client: OCNamedLinksAPI?
    private var reading: UUID?

    var savingComments: Bool { commentSave != nil }
    var mutationsBusy: Bool { working || savingComments }

    var canPublish: Bool {
        guard let entry = seen?.entry else { return false }
        // The named producer accepts HTML; the public provider also supports photos and documents.
        return ["html", "htm"].contains((entry as NSString).pathExtension.lowercased())
    }

    init(library: OCArtifactLibrary, item: OCArtifactItem, seen: OCPublishedSnapshot?,
         seenFiles: OCArtifactPreviewFiles? = nil, previewVersion: PreviewVersion? = nil) {
        (self.library, self.item, self.seen, self.seenFiles) = (library, item, seen, seenFiles)
        self.previewVersion = previewVersion
    }

    func look() async {
        guard !mutationsBusy else { return }
        await refresh()
    }

    private func refresh() async {
        let receipt = UUID()
        (reading, state, problem) = (receipt, .looking, nil)
        commentsUnverified = false
        do {
            let found = try await OCNamedLinksAPI.forArtifact(item, library: library)
            let snapshot = try await found?.read()
            guard reading == receipt, !Task.isCancelled else { return }
            (client, state) = (found, snapshot.map(State.init) ?? .unavailable)
        } catch {
            guard reading == receipt, !Task.isCancelled else { return }
            (state, problem) = (.unknown, OCServerSelection.explain(error))
        }
    }

    func review() -> Review? {
        guard !working else { return nil }
        return currentReview
    }

    private var currentReview: Review? {
        guard let client, state.isOff || state.share != nil else { return nil }
        return Review(server: client.api.scopeID, scope: client.scope, link: state.share,
                      expectedVersion: state.share?.version ?? state.stoppedVersion)
    }

    /// The public publisher and named authority are separate. Recheck the same off state
    /// immediately before publishing, without using a stale cached capability or status.
    func confirmOffForPublicCreation() async throws {
        guard !mutationsBusy, let review = currentReview, review.link == nil,
              let verified = try await OCNamedLinksAPI.forArtifact(item, library: library),
              verified.scope == review.scope, verified.api.scopeID == review.server else { throw Self.stale }
        let snapshot = try await verified.read()
        guard !mutationsBusy, currentReview == review, !Task.isCancelled else { throw Self.stale }
        (state, problem) = (State(snapshot), nil)
        guard state.isOff, snapshot.stoppedVersion == review.expectedVersion else { throw Self.stale }
    }

    func create(on review: Review) async {
        guard review.link == nil else { return }
        await publish(on: review)
    }

    func publish(on review: Review) async {
        await run(review) { client in
            let reviewed = try await reviewedSource()
            let sourceVersion = await previewVersion?.matching(reviewed)
            if review.link == nil, try await !library.publicCopies(of: client.scope.artifactID, directory: client.scope.directory).isEmpty {
                throw OCError("A public link is already shared. Review it before trying again.")
            }
            guard currentReview == review, !Task.isCancelled else { throw Self.stale }
            try await client.publish(reviewed, sourceVersion: sourceVersion, expectedVersion: review.expectedVersion)
        }
    }

    func change(_ operation: OCNamedLinksAPI.Change, on review: Review) async {
        switch operation {
        case .comments(let value):
            _ = await requestComments(value, on: review)?.value
            return
        case .stop:
            await stop(on: review)
            return
        default: break
        }
        await run(review) { client in
            guard let link = review.link, operation.fits(link) else { throw Self.stale }
            let result = try await client.manage(operation, version: link.version).share
            guard result?.id == link.id, result?.release == link.release else { throw OCNamedLinksAPI.unverified }
        }
    }

    @discardableResult
    func requestComments(_ value: Bool, on review: Review) -> Task<Bool, Never>? {
        guard !working, currentReview == review, let link = review.link, let client else { return nil }
        guard value != (pendingComments ?? link.allowComments) || commentsUnverified else { return commentSave }
        pendingComments = value
        problem = nil
        if let commentSave { return commentSave }
        let save = Task { await saveComments(for: link, using: client) }
        commentSave = save
        return save
    }

    private func saveComments(for reviewed: OCNamedLink, using client: OCNamedLinksAPI) async -> Bool {
        var confirmedEveryWrite = true
        defer { (pendingComments, commentSave) = (nil, nil) }
        while let allowed = pendingComments, !working, let link = state.share, link.matchesPublication(reviewed) {
            guard allowed != link.allowComments || commentsUnverified else { break }
            problem = nil
            do {
                let result = try await client.manage(.comments(allowed), version: link.version)
                guard let receipt = result.share, receipt.matchesPublication(link), receipt.allowComments == allowed,
                      receipt.version != link.version, receipt.recipients == link.recipients else {
                    throw OCNamedLinksAPI.unverified
                }
                state = State(result)
                commentsUnverified = false
                if pendingComments == allowed { break }
            } catch {
                confirmedEveryWrite = false
                if pendingComments == allowed { pendingComments = nil }
                commentsUnverified = true
                problem = allowed ? String(localized: "Unbound couldn’t turn on comments.")
                                  : String(localized: "Unbound couldn’t turn off comments.")
                // An uncertain write is read back, never sent again automatically.
                guard let checked = try? await client.read() else { break }
                state = State(checked)
                commentsUnverified = false
            }
        }
        return confirmedEveryWrite
    }

    private func stop(on review: Review) async {
        guard !working else { return }
        guard let link = review.link, currentReview == review else {
            await look()
            if problem == nil { problem = Self.stale.localizedDescription }
            return
        }
        (working, turningOffLink, problem) = (true, true, nil)
        defer { (working, turningOffLink) = (false, false) }
        pendingComments = nil // Stop supersedes comments changes that have not been sent.
        guard await commentSave?.value ?? true, let target = state.share, target.matchesPublication(link),
              !Task.isCancelled else {
            problem = Self.stale.localizedDescription
            return
        }
        var verified: OCNamedLinksAPI?
        do {
            // Recheck the paired directory and exact share, or the revision from our own affirmative write.
            guard let client = try await OCNamedLinksAPI.forArtifact(item, library: library),
                  client.scope == review.scope, client.api.scopeID == review.server else { throw Self.stale }
            verified = client
            let snapshot = try await client.read()
            guard snapshot.share == target else {
                state = State(snapshot)
                problem = Self.stale.localizedDescription
                return
            }
            state = State(try await client.stop(version: target.version))
            commentsUnverified = false
        } catch {
            let reason = OCServerSelection.explain(error)
            if let verified, let recovered = try? await verified.read() {
                state = State(recovered)
                commentsUnverified = false
            } else { state = .unknown }
            problem = reason
        }
    }

    /// If the request was sent, a failed reply must be checked against the same publication before retrying.
    func invite(_ email: String, on review: Review) async -> Bool {
        var attempted = false
        await run(review) { client in
            let operation = OCNamedLinksAPI.Change.invite(email)
            guard let link = review.link, operation.fits(link) else { throw Self.stale }
            attempted = true
            guard let result = try await client.manage(operation, version: link.version).share,
                  result.matchesPublication(link), result.recipient(email: email)?.role == .view else {
                throw OCNamedLinksAPI.unverified
            }
        }
        return attempted
    }

    func makePublic(on review: Review, using sharing: OCArtifactSharing) async {
        await run(review) { client in
            guard let link = review.link, sharing.item.source == item.source,
                  sharing.library.api.scopeID == client.api.scopeID, let seen else { throw Self.stale }
            await sharing.look()
            guard sharing.state == .off else { throw Self.stale }
            // Don't close access for an artifact the current public provider cannot package.
            _ = try await library.publicFiles(item, channelColor: sharing.channelColor, seen: seen, seenFiles: seenFiles)
            guard currentReview == review, !Task.isCancelled else { throw Self.stale }
            try await client.stop(version: link.version, retainRecipients: true)
            try Task.checkCancellation()
            // This is a new public link, not an update or an automatic retry after an uncertain stop.
            await sharing.create()
            guard sharing.state.link != nil, sharing.problem == nil else {
                throw OCError(sharing.problem ?? "Unbound couldn’t confirm the new link.")
            }
        }
    }

    func reviewLimit(using sharing: OCArtifactSharing) async -> LimitReview? {
        guard canPublish, let named = review(), named.link == nil, let client,
              sharing.item.source == item.source, sharing.library.api.scopeID == library.api.scopeID,
              case .active(let link, _) = sharing.state,
              let publication = try? await OCPublicAudienceClient(library: library, scope: client.scope).review(link),
              review() == named, sharing.state.link == link, !Task.isCancelled else { return nil }
        return LimitReview(named: named, publication: publication)
    }

    func limitAccess(on review: LimitReview, using sharing: OCArtifactSharing) async {
        await run(review.named) { client in
            guard !sharing.working, !sharing.savingComments, sharing.item.source == item.source,
                  sharing.library.api.scopeID == client.api.scopeID else {
                throw Self.stale
            }
            let reviewed = try await reviewedSource()
            let sourceVersion = await previewVersion?.matching(reviewed)
            try await client.prepare(reviewed, sourceVersion: sourceVersion)
            let publicAudience = OCPublicAudienceClient(library: library, scope: client.scope)
            guard try await publicAudience.review(review.publication.link) == review.publication else { throw Self.stale }
            try await confirmStillOff(review.named, using: client)
            // A comments write can now outlive the tap; don't race it with an audience change.
            guard !sharing.working, !sharing.savingComments else { throw Self.stale }
            try await publicAudience.close(review.publication)
            try await confirmStillOff(review.named, using: client)
            try await publicAudience.confirmNoCopies()
            guard currentReview == review.named, !Task.isCancelled else { throw Self.stale }
            try await client.publish(reviewed, sourceVersion: sourceVersion, expectedVersion: review.named.expectedVersion,
                                     restoreRecipients: true)
        }
        await sharing.look()
    }

    private func confirmStillOff(_ review: Review, using client: OCNamedLinksAPI) async throws {
        let named = try await client.read()
        guard named.share == nil, named.stoppedVersion == review.expectedVersion, currentReview == review,
              !Task.isCancelled else { throw Self.stale }
    }

    private func reviewedSource() async throws -> OCArtifactLibrary.ReviewedArtifactFiles {
        guard let seen else { throw OCError("Open the artifact before sharing it.") }
        guard canPublish else { throw OCError("This page cannot be shared with specific people.") }
        let changed = OCError("This changed after you opened it. Close this panel, look at the new version, and share it then.")
        return try await library.reviewedArtifactFiles(item, seen: seen, seenFiles: seenFiles, changed: changed)
    }

    func verifiedURL(on review: Review) async -> URL? {
        guard !working, let client, let reviewed = review.link, currentReview == review else { return nil }
        let receipt = reading
        do {
            let snapshot = try await client.read()
            guard reading == receipt, currentReview == review, !working, !Task.isCancelled else { return nil }
            if savingComments { return snapshot.share == reviewed ? reviewed.url : nil }
            state = State(snapshot)
            problem = snapshot.share == reviewed ? nil : Self.stale.localizedDescription
            return snapshot.share == reviewed ? reviewed.url : nil
        } catch {
            guard reading == receipt, currentReview == review, !working, !Task.isCancelled else { return nil }
            if savingComments { return nil }
            (state, problem) = (.unknown, OCServerSelection.explain(error))
            return nil
        }
    }

    private func run(_ review: Review, _ write: (OCNamedLinksAPI) async throws -> Void) async {
        guard !mutationsBusy else { return }
        working = true
        defer { working = false }
        await refresh()
        guard currentReview == review, let client, !Task.isCancelled else {
            if problem == nil { problem = Self.stale.localizedDescription }
            return
        }
        do {
            try await write(client)
            await refresh()
        } catch {
            // The server may already have committed. Read it back; never replay an uncertain write.
            let reason = OCServerSelection.explain(error)
            await refresh()
            problem = reason
        }
    }

    private static let stale = OCError("Sharing status changed. Review the link before trying again.")
}

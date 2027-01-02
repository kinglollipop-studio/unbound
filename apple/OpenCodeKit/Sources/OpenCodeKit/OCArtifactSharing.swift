import Observation
import SwiftUI

/// A copy of an artifact that anyone with its link can open.
struct OCPublicLink: Equatable, Sendable {
    let id: String
    let url: URL
    let look: String
    let version: Int?
    let updated: OCValue
    let provider: String?
    let entry: String?
    let logicalEntry: String?
    let intent: String?
    private let exactEntry: Data?

    init?(_ payload: OCValue) {
        guard payload["info"]["visibility"].string == "public", let id = OCArtifactItem.publicationID(payload["info"]),
              let raw = payload["info"]["url"].string, let url = URL(string: raw), url.scheme == "https", url.host() != nil,
              let mark = OCPublicCopy.Mark(OCPublishedSnapshot(payload).files) else { return nil }
        (self.id, self.url, look, version) = (id, url, mark.look, mark.version)
        updated = payload["info"]["time"]["updated"]
        provider = payload["info"]["provider"].string
        entry = payload["info"]["entry"].string
        logicalEntry = mark.logicalEntry(entry)
        intent = mark.intent
        exactEntry = entry.map { Data($0.utf8) }
    }
}

extension OCArtifactLibrary {
    struct ReviewedPublicFiles {
        let directory: String
        let copy: OCPublicCopy
        let source: OCPublishedSnapshot
        let omittedBytes: [String: Data]

        func guarded(_ client: OCVisitorCommentsAPI, updating expected: OCPublicLink? = nil) async throws
            -> (entry: String, files: [String: String]) {
            guard let entry = source.entry, let updated = source.updated.int else {
                throw OCError("OpenCode didn’t identify the reviewed version.")
            }
            if let expected, expected.logicalEntry == nil || expected.intent == nil {
                throw OCError("OpenCode didn’t identify the previously published release.")
            }
            var sourceBytes = source.files.mapValues { Data($0.utf8) }
            for (path, bytes) in omittedBytes { sourceBytes[path] = bytes }
            let intent = try await client.preparePublicLink(publicationID: expected?.id, expectedPublicationEntry: expected?.entry,
                sourceUpdatedAt: updated,
                sourceDigest: OCPublicCopy.bundleDigest(entry: entry, files: sourceBytes),
                bundleDigest: OCPublicCopy.bundleDigest(entry: copy.entry, files: copy.files.mapValues { Data($0.utf8) }),
                entry: copy.entry)
            return copy.guarded(of: client.scope.artifactID, intent: intent)
        }
    }

    struct ReviewedArtifactFiles {
        let directory: String
        let entry: String
        let source: OCPublishedSnapshot
        let files: [String: String]
        let omittedBytes: [String: Data]

        var digest: String {
            OCPublicCopy.bundleDigest(entry: entry, files: files.mapValues { Data($0.utf8) }
                .merging(omittedBytes) { _, binary in binary })
        }
    }

    /// The service on this server that can put a page on the web, if one is set up.
    func publicProvider(directory: String) async throws -> String? {
        try await api.get(Self.publishedPath + "/providers", query: OCAPI.location(directory))["data"].array
            .first { row in row["audiences"].array.contains("public") && row["capabilities"].array.contains("static") }?["id"].string
    }

    /// What the artifact would show the world now.
    /// With `seen`, only when that is what the owner was looking at.
    func publicFiles(_ item: OCArtifactItem, channelColor: String?, seen: OCPublishedSnapshot? = nil,
                     seenFiles: OCArtifactPreviewFiles? = nil) async throws -> ReviewedPublicFiles {
        let changed = OCError("This changed after you opened it. Nothing new was made public. Close this panel, look at the new version, and share it then.")
        let reviewed = try await reviewedArtifactFiles(item, seen: seen, seenFiles: seenFiles, changed: changed)
        var files = reviewed.files, others: [String: Data] = [:]
        for (path, data) in reviewed.omittedBytes {
            // A picture can be valid text only by accident, so its type decides.
            if OCArtifactKind(filename: path) != .image || OCArtifactSandbox.isPage(path), let text = String(data: data, encoding: .utf8) {
                files[path] = text
            } else { others[path] = data }
        }
        let copy = try OCPublicCopy(title: item.title, entry: reviewed.entry, files: files, others: others,
                                   tone: .init(channelColor: channelColor))
        return ReviewedPublicFiles(directory: reviewed.directory, copy: copy, source: reviewed.source, omittedBytes: reviewed.omittedBytes)
    }

    func reviewedArtifactFiles(_ item: OCArtifactItem, seen: OCPublishedSnapshot?, seenFiles: OCArtifactPreviewFiles?,
                               changed: OCError) async throws -> ReviewedArtifactFiles {
        let opened: [String: OCMediaFile]
        if let seen, let seenFiles, seenFiles.snapshot.samePublicBytes(as: seen) { opened = await seenFiles.files }
        else { opened = [:] }
        let content = try await publishedContent(item), payload = content["data"], snapshot = OCPublishedSnapshot(payload)
        if let seen, !seen.samePublicBytes(as: snapshot) { throw changed }
        let reviewed = seen ?? snapshot
        guard let entry = reviewed.entry, let directory = content["location"]["directory"].string else {
            throw OCError("OpenCode did not return the artifact files.")
        }
        var omittedBytes: [String: Data] = [:], downloaded = false
        for path in reviewed.omitted.keys.sorted() {
            let data: Data
            if let file = opened[path] { data = try withExtendedLifetime(file) { try Data(contentsOf: file.url) } }
            else {
                data = try await self.data(item, path: path)
                downloaded = true
            }
            omittedBytes[path] = data
        }
        // A file that the preview didn't open comes from the server now, so it must still be the same version.
        if downloaded, let seen, !seen.samePublicBytes(as: OCPublishedSnapshot(try await publishedContent(item)["data"])) { throw changed }
        return ReviewedArtifactFiles(directory: directory, entry: entry, source: snapshot, files: reviewed.files, omittedBytes: omittedBytes)
    }

    /// Every device takes the same one when there are several.
    struct PublicCopy {
        let id: String
        let link: OCPublicLink?
        let provider: String?
        let mark: OCPublicCopy.Mark
        let entry: String?
        var guarded: Bool { mark.indicatesGuardedLink(entry: entry) }
    }

    func publicCopy(of item: OCArtifactItem) async throws -> OCPublicLink? {
        let copies = try await publicCopies(of: item)
        guard let copy = copies.first(where: { $0.link != nil }) ?? copies.first else { return nil }
        guard let link = copy.link else { throw OCError("The public link has no address.") }
        return link
    }

    /// Finds the copies by their mark, so a link made on one device shows on all of them. Two devices that make one
    /// at the same moment leave two.
    func publicCopies(of item: OCArtifactItem) async throws -> [PublicCopy] {
        guard case .published(let id) = item.source else { return [] }
        guard let directory = try await publishedContent(id)["location"]["directory"].string else {
            throw OCError("OpenCode did not return the artifact location.")
        }
        return try await publicCopies(of: id, directory: directory)
    }

    func publicCopies(of id: String, directory: String) async throws -> [PublicCopy] {
        let response = try await api.get(Self.publishedPath, query: OCAPI.location(directory))
        guard case .array(let rows) = response["data"] else {
            throw OCError("OpenCode did not return the artifact list.")
        }
        var copies: [PublicCopy] = []
        for row in rows {
            guard let visibility = row["visibility"].string, let copy = OCArtifactItem.publicationID(row) else {
                throw OCError("OpenCode did not return the artifact list.")
            }
            guard visibility == "public", copy != id else { continue }
            let payload: OCValue
            do { payload = try await publishedContent(copy)["data"] }
            catch let error as OCError where error.artifactMissing { continue }
            guard let mark = OCPublicCopy.Mark(OCPublishedSnapshot(payload).files), mark.of == id else { continue }
            guard OCArtifactItem.publicationID(payload["info"]) == copy,
                  payload["info"]["visibility"].string == "public" else {
                throw OCError("OpenCode did not return the artifact list.")
            }
            copies.append(.init(id: copy, link: OCPublicLink(payload), provider: payload["info"]["provider"].string,
                                mark: mark, entry: payload["info"]["entry"].string))
        }
        return copies.sorted { $0.id < $1.id }
    }

    /// The address of an artifact that is a public page itself: an agent published it that way, or it is a public copy
    /// that outlived its artifact.
    func ownAddress(_ item: OCArtifactItem) async throws -> URL? {
        let payload = try await publishedContent(item)["data"], info = payload["info"]
        guard info["visibility"].string == "public", let url = info["url"].string.flatMap(URL.init(string:)),
              url.scheme == "https", url.host() != nil else { return nil }
        let entry = info["entry"].string
        if OCPublicCopy.Mark(OCPublishedSnapshot(payload).files)?.indicatesGuardedLink(entry: entry) == true
            || entry?.utf8.starts(with: OCPublicCopy.guardedDirectory.utf8) == true {
            throw OCError("Open Share from the original artifact to verify this guarded link.")
        }
        return url
    }

    /// Create only when this is still the unshared artifact the owner reviewed.
    func createPublicLink(_ item: OCArtifactItem, version: Int?, channelColor: String?, seen: OCPublishedSnapshot? = nil,
                          seenFiles: OCArtifactPreviewFiles? = nil,
                          confirmAudience: (@Sendable () async throws -> Void)? = nil) async throws {
        guard case .published(let id) = item.source else { throw OCError("Only artifacts can have a public link.") }
        let reviewed = try await publicFiles(item, channelColor: channelColor, seen: seen, seenFiles: seenFiles)
        let (directory, copy) = (reviewed.directory, reviewed.copy)
        guard let provider = try await publicProvider(directory: directory) else { throw OCError("Public links aren’t set up on this server yet.") }
        try copy.checkAudioSize(for: provider)
        guard try await publicCopies(of: id, directory: directory).isEmpty else { throw Self.publicLinkChanged }
        let client = OCVisitorCommentsAPI(api: api, scope: .init(artifactID: id, directory: directory))
        let bundle: (entry: String, files: [String: String])
        if provider == "cloudflare", try await client.guardedPublish() {
            try await confirmAudience?()
            bundle = try await reviewed.guarded(client)
            guard try await publicCopies(of: id, directory: directory).isEmpty else { throw Self.publicLinkChanged }
        } else { bundle = (copy.entry, copy.marked(of: id, version: version)) }
        let body: OCValue = ["title": .string(item.title), "entry": .string(bundle.entry), "provider": .string(provider),
                             "visibility": "public", "files": .object(bundle.files.mapValues(OCValue.string))]
        try await confirmAudience?()
        try await api.send("POST", Self.publishedPath, body: body, query: OCAPI.location(directory))
    }

    /// Never choose a different publication or turn an update into a create.
    func updatePublicLink(_ item: OCArtifactItem, expected: OCPublicLink, guarded: Bool, version: Int?, channelColor: String?,
                          seen: OCPublishedSnapshot? = nil, seenFiles: OCArtifactPreviewFiles? = nil) async throws {
        guard case .published(let id) = item.source else { throw OCError("Only artifacts can have a public link.") }
        let reviewed = try await publicFiles(item, channelColor: channelColor, seen: seen, seenFiles: seenFiles)
        let (directory, copy) = (reviewed.directory, reviewed.copy)
        func samePublication() async throws -> OCPublishedSnapshot {
            let saved = try await publishedContent(expected.id)
            let payload = saved["data"], snapshot = OCPublishedSnapshot(payload)
            guard saved["location"]["directory"].string == directory, OCPublicLink(payload) == expected,
                  OCPublicCopy.Mark(snapshot.files)?.of == id else { throw Self.publicLinkChanged }
            return snapshot
        }
        var snapshot = try await samePublication()
        try copy.checkAudioSize(for: expected.provider)
        let bundle: (entry: String, files: [String: String])
        if guarded {
            let client = OCVisitorCommentsAPI(api: api, scope: .init(artifactID: id, directory: directory))
            bundle = try await reviewed.guarded(client, updating: expected)
            snapshot = try await samePublication()
        } else { bundle = (copy.entry, copy.marked(of: id, version: version)) }
        var files = bundle.files
        for path in snapshot.omitted.keys where files[path] == nil { files[path] = "" }
        let body: OCValue = ["title": .string(item.title), "entry": .string(bundle.entry),
                             "files": .object(files.mapValues(OCValue.string))]
        try await api.send("PATCH", Self.publishedPath + "/" + OCAPI.segment(expected.id), body: body)
    }

    private static var publicLinkChanged: OCError { OCError("The public link changed. Review it before trying again.") }
}

private extension OCPublishedSnapshot {
    /// Swift's String equality is canonically equivalent; the reviewed bytes aren't.
    func samePublicBytes(as other: Self) -> Bool {
        entry.map { Data($0.utf8) } == other.entry.map { Data($0.utf8) }
            && exactFields(files, other.files) { $0.utf8.elementsEqual($1.utf8) }
            && exactFields(omitted, other.omitted, by: ==)
            && (omitted.isEmpty || updated == other.updated)
    }

    func exactFields<T>(_ lhs: [String: T], _ rhs: [String: T], by same: (T, T) -> Bool) -> Bool {
        guard lhs.count == rhs.count else { return false }
        let indexed = Dictionary(uniqueKeysWithValues: rhs.map { (Data($0.key.utf8), $0.value) })
        return lhs.allSatisfy { pair in indexed[Data(pair.key.utf8)].map { same(pair.value, $0) } ?? false }
    }
}

@MainActor @Observable final class OCArtifactSharing {
    struct StopReview: Equatable {
        fileprivate let publicationIDs: Set<String>
        fileprivate let generations: [String: UUID]
        fileprivate let artifact: OCArtifactItem.Source
        fileprivate let server: UUID
        let guarded: Bool
    }

    struct CleanupReview: Equatable {
        fileprivate let publicationIDs: Set<String>
        fileprivate let artifact: OCArtifactItem.Source
        fileprivate let server: UUID
    }

    enum State: Equatable {
        case looking, unavailable, off, missingAddress, unknown, closedPending
        case stopOnly
        case on(OCPublicLink) // A known legacy link.
        case active(OCPublicLink, Bool)
        case own(URL)

        var link: OCPublicLink? {
            switch self {
            case .on(let link), .active(let link, _): link
            default: nil
            }
        }
    }

    let library: OCArtifactLibrary
    let item: OCArtifactItem
    let version: Int?
    let channelColor: String?
    let seen: OCPublishedSnapshot?
    let seenFiles: OCArtifactPreviewFiles?
    private(set) var state = State.looking
    private(set) var isOld = false
    private(set) var working = false
    private(set) var problem: String?
    private(set) var turningOffLink = false
    private(set) var commentsUnverified = false
    private(set) var pendingComments: Bool?
    private var commentSave: Task<Void, Never>?
    private var shownCopies: Set<String> = []
    private var verifiedOpenCopies: Set<String> = []
    private var stopGenerations: [String: UUID] = [:]
    private var closedCopies: Set<String> = []
    private var owner: OCVisitorCommentsAPI?
    private var reading: UUID?

    var savingComments: Bool { commentSave != nil }

    init(library: OCArtifactLibrary, item: OCArtifactItem, version: Int?, channelColor: String? = nil,
         seen: OCPublishedSnapshot? = nil, seenFiles: OCArtifactPreviewFiles? = nil) {
        (self.library, self.item, self.version, self.channelColor, self.seen) = (library, item, version, channelColor, seen)
        self.seenFiles = seenFiles
    }

    func look() async {
        guard !working, !savingComments else { return }
        await refresh()
    }

    private func refresh() async {
        guard !item.isWorkspaceFile else { return state = .unavailable }
        let receipt = UUID()
        reading = receipt
        verifiedOpenCopies = []
        stopGenerations = [:]
        (state, problem, isOld) = (.looking, nil, false)
        commentsUnverified = false
        do {
            if let url = try await library.ownAddress(item) {
                guard current(receipt) else { return }
                (state, shownCopies) = (.own(url), [])
                return
            }
            let copies = try await library.publicCopies(of: item)
            guard current(receipt) else { return }
            let ids = Set(copies.map { $0.id })
            let scope = copies.contains { $0.provider == "cloudflare" && !closedCopies.contains($0.id) }
                ? try await OCVisitorCommentsAPI.forArtifact(item, library: library) : nil
            var open: [(OCArtifactLibrary.PublicCopy, OCVisitorCommentsAPI.ShareState)] = []
            var closed = closedCopies
            var problem: String?
            var generations: [String: UUID] = [:]
            for copy in copies where !closed.contains(copy.id) {
                do {
                    let access: OCVisitorCommentsAPI.ShareState
                    guard let provider = copy.provider, !provider.isEmpty else { throw OCError("OpenCode didn’t identify the sharing provider.") }
                    if provider == "cloudflare" {
                        guard let scope else { throw OCError("OpenCode couldn’t verify where this public link belongs.") }
                        access = try await scope.shareSettings(publicationID: copy.id, requiresGuard: copy.guarded)
                    } else {
                        guard !copy.guarded else { throw OCError("OpenCode couldn’t verify the guarded link.") }
                        access = .legacy
                    }
                    if case .active = access, copy.mark.logicalEntry(copy.entry) == nil || !copy.guarded {
                        throw OCError("OpenCode couldn’t identify the guarded release.")
                    }
                    if case .stopOnly(let generation) = access { generations[copy.id] = generation }
                    if access == .closed { closed.insert(copy.id) }
                    else { open.append((copy, access)) }
                } catch {
                    // An unverified copy must not hide Stop for a separately verified copy.
                    problem = OCServerSelection.explain(error)
                }
            }
            guard current(receipt) else { return }
            let visible = open.first(where: { $0.0.link != nil }) ?? open.first
            let next: State
            var outdated = false
            if let (copy, access) = visible {
                if case .stopOnly = access { next = .stopOnly }
                else if let link = copy.link {
                    if case .active(let allowed) = access { next = .active(link, allowed) }
                    else { next = .on(link) }
                    let reviewed = try? await library.publicFiles(item, channelColor: channelColor, seen: seen, seenFiles: seenFiles).copy
                    outdated = reviewed.map { copy in
                        copy.look != link.look || link.logicalEntry.map { !$0.utf8.elementsEqual(copy.entry.utf8) } == true
                    } ?? false
                } else { next = .missingAddress }
            } else if problem != nil { next = .unknown }
            else if !copies.isEmpty { next = .closedPending }
            else {
                let place = try await library.publishedContent(item)["location"]["directory"].string ?? ""
                var provider = try await library.publicProvider(directory: place)
                if provider == nil {
                    // A project that was just opened is still loading its plugins.
                    try await Task.sleep(for: .seconds(2))
                    provider = try await library.publicProvider(directory: place)
                }
                next = provider == nil ? .unavailable : .off
            }
            guard current(receipt) else { return }
            (owner, shownCopies, closedCopies, state, isOld) = (scope, ids, closed.intersection(ids), next, outdated)
            (self.problem, stopGenerations) = (problem, generations)
            verifiedOpenCopies = Set(open.map { $0.0.id })
        } catch {
            guard current(receipt) else { return }
            (state, problem) = (.unknown, OCServerSelection.explain(error))
        }
    }

    private func current(_ receipt: UUID) -> Bool { reading == receipt && !Task.isCancelled }

    func create(checkingNamed named: OCNamedArtifactSharing? = nil) async {
        guard state == .off, !savingComments else { return }
        let confirmAudience: (@Sendable () async throws -> Void)?
        if let named {
            guard named.item.source == item.source, named.library.api.scopeID == library.api.scopeID else { return }
            confirmAudience = { try await named.confirmOffForPublicCreation() }
        } else { confirmAudience = nil }
        await run {
            try await library.createPublicLink(item, version: version, channelColor: channelColor, seen: seen,
                                               seenFiles: seenFiles, confirmAudience: confirmAudience)
        }
    }

    func update(_ expected: OCPublicLink) async {
        guard state.link == expected, isOld, !savingComments else { return }
        let guarded = if case .active = state { true } else { false }
        await run {
            try await library.updatePublicLink(item, expected: expected, guarded: guarded, version: version, channelColor: channelColor,
                                               seen: seen, seenFiles: seenFiles)
        }
    }

    func setAllowComments(_ value: Bool, on expected: OCPublicLink) async {
        await requestAllowComments(value, on: expected)?.value
    }

    @discardableResult
    func requestAllowComments(_ value: Bool, on expected: OCPublicLink) -> Task<Void, Never>? {
        guard !working, case .active(let link, let allowed) = state, link == expected, let owner else { return nil }
        guard value != (pendingComments ?? allowed) || commentsUnverified else { return commentSave }
        pendingComments = value
        problem = nil
        if let commentSave { return commentSave }
        let save = Task { await saveComments(on: link, using: owner) }
        commentSave = save
        return save
    }

    private func saveComments(on link: OCPublicLink, using owner: OCVisitorCommentsAPI) async {
        defer { (pendingComments, commentSave) = (nil, nil) }
        while let allowed = pendingComments, !working, case .active(let current, let confirmed) = state, current == link {
            guard allowed != confirmed || commentsUnverified else { return }
            problem = nil
            do {
                guard try await owner.setShareSettings(publicationID: link.id, allowComments: allowed) == allowed else {
                    throw OCError("OpenCode didn’t save the comment setting.")
                }
                // This acknowledgement is for this mutation and this exact publication. Don't rebuild its source.
                state = .active(link, allowed)
                commentsUnverified = false
                if pendingComments == allowed { return }
            } catch {
                if working { return } // Stop supersedes unsent changes and verifies closure separately.
                if pendingComments == allowed { pendingComments = nil }
                commentsUnverified = true
                let reason = allowed ? String(localized: "Unbound couldn’t turn on comments.")
                                     : String(localized: "Unbound couldn’t turn off comments.")
                problem = reason
                // Only an ambiguous/failed write needs a readback, and only for this publication.
                switch try? await owner.shareSettings(publicationID: link.id, requiresGuard: true) {
                case .active(let actual):
                    state = .active(link, actual)
                    commentsUnverified = false
                case .closed, .stopOnly, .legacy:
                    if !working { await refresh(); problem = reason }
                    return
                case nil:
                    return
                }
            }
        }
    }

    func reviewStop() -> StopReview? {
        let reviewed = shownCopies.intersection(verifiedOpenCopies.union(closedCopies))
        guard !working, !verifiedOpenCopies.isEmpty, !reviewed.isEmpty else { return nil }
        let guarded: Bool
        switch state {
        case .active, .stopOnly: guarded = true
        case .on, .missingAddress: guarded = false
        default: return nil
        }
        return StopReview(publicationIDs: reviewed, generations: stopGenerations,
                          artifact: item.source, server: library.api.scopeID, guarded: guarded)
    }

    func stop(_ review: StopReview) async {
        guard !working else { return }
        guard reviewStop() == review else {
            await refreshAfterStaleReview(review.publicationIDs)
            return
        }
        (working, problem) = (true, nil)
        turningOffLink = review.guarded
        defer { (working, turningOffLink) = (false, false) }
        // Let the in-flight exact write finish, but don't issue any further comment changes after Stop.
        pendingComments = nil
        await commentSave?.value
        let shown = review.publicationIDs
        let owner = self.owner
        var unconfirmed: String?
        var cleanupPending = false
        do {
            let copies = try await library.publicCopies(of: item)
            let targets = copies.filter { shown.contains($0.id) }
            // A failed cleanup must not keep another reviewed guarded copy open.
            var removals: [OCArtifactLibrary.PublicCopy] = []
            for copy in targets {
                do {
                    if copy.provider == "cloudflare", !closedCopies.contains(copy.id) {
                        guard let owner else { throw OCError("OpenCode couldn’t verify where this public link belongs.") }
                        if try await owner.stopPublicLink(publicationID: copy.id, requiresGuard: copy.guarded,
                                                          generation: review.generations[copy.id]) { closedCopies.insert(copy.id) }
                    } else if copy.guarded, !closedCopies.contains(copy.id) {
                        throw OCError("OpenCode couldn’t verify the guarded link.")
                    }
                    removals.append(copy)
                } catch { unconfirmed = OCServerSelection.explain(error) }
            }
            for copy in removals {
                do { try await library.remove(copy.id) }
                catch {
                    if closedCopies.contains(copy.id) { cleanupPending = true }
                    else { unconfirmed = OCServerSelection.explain(error) }
                }
            }
            await refresh()
            if let unconfirmed { problem = unconfirmed }
            else if !verifiedOpenCopies.subtracting(shown).isEmpty {
                problem = "A newer link was not closed. Review it before stopping it."
            } else if cleanupPending, state == .unknown {
                problem = "The reviewed link is closed, but Unbound couldn’t verify other links or finish cleanup."
            } else if cleanupPending, state != .closedPending { problem = "A closed link still needs cleanup." }
        } catch {
            let reason = OCServerSelection.explain(error)
            if state != .closedPending { state = .unknown }
            problem = reason
        }
    }

    func reviewCleanup() -> CleanupReview? {
        guard !working, state == .closedPending, !shownCopies.isEmpty, shownCopies.isSubset(of: closedCopies) else { return nil }
        return CleanupReview(publicationIDs: shownCopies, artifact: item.source, server: library.api.scopeID)
    }

    func retryCleanup(_ review: CleanupReview) async {
        guard !working else { return }
        guard reviewCleanup() == review else {
            await refreshAfterStaleReview(review.publicationIDs)
            return
        }
        (working, problem) = (true, nil)
        defer { working = false }
        // These IDs already have a confirmed, irreversible close. Never stop a link here.
        var failure: String?
        for id in review.publicationIDs.sorted() {
            do { try await library.remove(id) }
            catch { failure = OCServerSelection.explain(error) }
        }
        await refresh()
        if let failure { problem = failure }
    }

    private func refreshAfterStaleReview(_ reviewedIDs: Set<String>) async {
        working = true
        defer { working = false }
        await refresh()
        if !verifiedOpenCopies.subtracting(reviewedIDs).isEmpty {
            problem = "A newer link was not closed. Review it before stopping it."
        } else {
            problem = "Sharing status changed. Review the link before trying again."
        }
    }

    private func run(_ change: () async throws -> Void) async {
        guard !working else { return }
        (working, problem) = (true, nil)
        defer { working = false }
        do {
            try await change()
            await refresh()
        } catch {
            let reason = OCServerSelection.explain(error)
            await refresh()
            problem = reason
        }
    }
}

/// Who can open an artifact, and ways to hand it to someone.
struct OCSharePanel: View {
    @Environment(\.ocDemo) private var demo
    @State var sharing: OCArtifactSharing
    @State private var named: OCNamedArtifactSharing
    let file: URL
    @State private var stopping: OCArtifactSharing.StopReview?
    @State private var namedStop: OCNamedArtifactSharing.Review?
    @State private var openingToAnyone: OCNamedArtifactSharing.Review?
    @State private var creatingFirstLink = false
    @State private var limitReview: OCNamedArtifactSharing.LimitReview?
    @State private var limiting: OCNamedArtifactSharing.LimitReview?
    @State private var removing: NamedRemoval?
    private let inviteDraft: Binding<OCNamedInviteDraft?>?
    @State private var localInvite: OCNamedInviteDraft?
    private var invite: OCNamedInviteDraft? {
        get { (inviteDraft ?? $localInvite).wrappedValue }
        nonmutating set { (inviteDraft ?? $localInvite).wrappedValue = newValue }
    }
    @FocusState private var shareFocus: InviteReturnFocus?
    @AccessibilityFocusState private var shareAccessibilityFocus: InviteReturnFocus?
    @State private var copied: URL?
    @State private var copying = UUID()
    @Environment(\.duetPalette) private var palette
    @Environment(OCVisitorChanges.self) private var visitorChanges: OCVisitorChanges?

    init(sharing: OCArtifactSharing, file: URL, previewVersion: OCNamedArtifactSharing.PreviewVersion? = nil,
         namedModel: OCNamedArtifactSharing? = nil, inviteDraft: Binding<OCNamedInviteDraft?>? = nil) {
        _sharing = State(initialValue: sharing)
        _named = State(initialValue: namedModel ?? OCNamedArtifactSharing(library: sharing.library, item: sharing.item,
                                                                         seen: sharing.seen, seenFiles: sharing.seenFiles,
                                                                         previewVersion: previewVersion))
        self.file = file
        self.inviteDraft = inviteDraft
    }

    static func namedCommentsToggle(for named: OCNamedArtifactSharing, confirmed: Bool) -> Binding<Bool> {
        Binding { named.pendingComments ?? confirmed } set: { value in
            if let review = named.review() { named.requestComments(value, on: review) }
        }
    }

    static func commentsToggle(for sharing: OCArtifactSharing, link: OCPublicLink, confirmed: Bool) -> Binding<Bool> {
        Binding { sharing.pendingComments ?? confirmed } set: { value in
            sharing.requestAllowComments(value, on: link)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Share").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let stopping { confirmation(stopping) } else {
                if let namedStop { namedStopConfirmation(namedStop) }
                else {
                    if demo != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Public link").font(.subheadline.weight(.semibold))
                            note(LocalizedStringKey(OCDemoServer.needsServer))
                        }
                    } else if !sharing.item.isWorkspaceFile { access }
                    sendCopy
                }
            }
        }
        .disabled(invite != nil)
        .accessibilityHidden(invite != nil)
        .foregroundStyle(palette.ink)
        .padding(20)
        .frame(minWidth: 300, idealWidth: 360, maxWidth: 480, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: invite == nil ? nil : 360, alignment: .topLeading)
        .modifier(OCFittedSheet(scrolls: showsNamedAccess || invite != nil))
        .background(palette.surface)
        .overlay {
            if let invite {
                OCAddPersonDialog(draft: invite, sharing: named, canInvite: canShowNamed && !sharing.working,
                                  cancel: { finishInvite() }, added: { finishInvite(added: $0) })
            }
        }
        .interactiveDismissDisabled(invite != nil)
        .task(id: visitorChanges?.shareRevision) {
            guard demo == nil, !sharing.working, !sharing.savingComments, !named.mutationsBusy else { return }
            async let publicRead: Void = sharing.look()
            async let namedRead: Void = named.look()
            _ = await (publicRead, namedRead)
        }
        .task(id: limitLookup) {
            limitReview = nil
            guard let lookup = limitLookup else { return }
            let checked = await named.reviewLimit(using: sharing)
            guard !Task.isCancelled, limitLookup == lookup else { return }
            limitReview = checked
        }
        .alert("Remove access?", isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } },
               presenting: removing) { removal in
            Button("Keep access", role: .cancel) {}
            Button("Remove access", role: .destructive) {
                Task { await named.change(.remove(removal.recipient), on: removal.review) }
            }
        } message: { removal in
            Text("The link will stop working for \(removal.recipient.email). Others keep their access. You can’t take back what they’ve seen or copied.")
        }
        .alert("Allow anyone with the link?",
               isPresented: Binding { openingToAnyone != nil } set: { if !$0 { openingToAnyone = nil } },
               presenting: openingToAnyone) { review in
            Button("Cancel", role: .cancel) {}
            Button("Create new link") { Task { await named.makePublic(on: review, using: sharing) } }
        } message: { _ in
            Text("The current link will stop working. Anyone with the new link can open this page without an email code. Comments will be off.")
        }
        .alert("Limit access?",
               isPresented: Binding { limiting != nil } set: { if !$0 { limiting = nil } },
               presenting: limiting) { review in
            Button("Cancel", role: .cancel) {}
            Button("Create new link") { Task { await named.limitAccess(on: review, using: sharing) } }
        } message: { _ in
            Text("The public link will stop working. Only people you list can open the new link with an email code. Comments will be off.")
        }
        .accessibilityIdentifier("artifacts.share")
    }

    private enum InviteReturnFocus: Hashable { case add, recipient(String) }

    private func finishInvite(added recipient: OCNamedLink.Recipient? = nil) {
        invite = nil
        let destination = recipient.map { InviteReturnFocus.recipient($0.id) } ?? .add
        shareFocus = destination
        shareAccessibilityFocus = destination
        if let recipient {
            AccessibilityNotification.Announcement(String(localized: "\(recipient.email) can view.")).post()
        }
    }

    private struct LimitLookup: Equatable {
        let named: OCNamedArtifactSharing.Review
        let link: OCPublicLink
        let shareRevision: UInt64?
    }

    private var limitLookup: LimitLookup? {
        guard !sharing.working, named.canPublish, named.state.isOff, let reviewed = named.review(),
              case .active(let link, _) = sharing.state else { return nil }
        return LimitLookup(named: reviewed, link: link, shareRevision: visitorChanges?.shareRevision)
    }

    @ViewBuilder private var access: some View {
        switch named.state {
        case .unavailable: link
        case .looking:
            if !named.working { ProgressView().frame(maxWidth: .infinity, minHeight: 44) }
            else { namedAccess }
        case .off, .active, .unknown:
            if named.state.isOff, !named.canPublish {
                link
            } else if named.state.isOff, let publicLink = sharing.state.link {
                VStack(alignment: .leading, spacing: 12) {
                    audienceRow(isPublic: true)
                    let allowed: Bool? = if case .active(_, let allowed) = sharing.state { allowed } else { nil }
                    shared(publicLink, allowComments: allowed)
                    if let problem = sharing.problem ?? named.problem {
                        Text(verbatim: problem).font(.subheadline).foregroundStyle(palette.warn)
                    }
                }
                .disabled(named.working)
            } else if named.state.isOff, !canShowNamed {
                link
            } else { namedAccess }
        }
    }

    private var showsNamedAccess: Bool { named.state.share != nil || namedStop != nil }
    private var canShowNamed: Bool { sharing.state == .off || sharing.state == .unavailable || sharing.state == .looking }

    @ViewBuilder private var namedAccess: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch named.state {
            case .active(let share):
                if sharing.state == .looking { ProgressView().frame(maxWidth: .infinity, minHeight: 44) }
                else if canShowNamed { namedShared(share) }
                else {
                    whoCanOpen
                    note("Unbound couldn’t confirm that this is the only link to the page.")
                    namedButton("Try again") { Task { await sharing.look(); await named.look() } }
                    namedStopButton
                }
            case .off:
                whoCanOpen
                switch sharing.state {
                case .off, .unavailable:
                    firstLinkChoices(publicAvailable: sharing.state == .off)
                case .looking: ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                default:
                    note("Unbound couldn’t verify whether this link is open.")
                    namedButton("Try again") { Task { await sharing.look(); await named.look() } }
                }
            case .unknown:
                whoCanOpen
                note("Unbound couldn’t verify whether this link is open.")
                namedButton("Try again") { Task { await named.look() } }
            case .looking: ProgressView().frame(maxWidth: .infinity, minHeight: 44)
            case .unavailable: EmptyView()
            }
            if let problem = named.problem {
                Text(verbatim: problem).font(.subheadline).foregroundStyle(palette.warn)
                if named.state.isOff, sharing.state == .off {
                    note("You can still choose Anyone with the link.")
                }
            }
            if let problem = sharing.problem, problem != named.problem {
                Text(verbatim: problem).font(.subheadline).foregroundStyle(palette.warn)
            }
        }
    }

    private enum FirstLinkAudience { case specificPeople, anyone }

    @ViewBuilder private func firstLinkChoices(publicAvailable: Bool) -> some View {
        note(publicAvailable ? publicLinkExplanation : "Off. Only you can open this page.")
        VStack(spacing: 8) {
            namedButton("Specific people", main: true) { createFirstLink(.specificPeople) }
                .accessibilityIdentifier("artifacts.share.create")
            if publicAvailable {
                button("Anyone with the link") { createFirstLink(.anyone) }
                    .accessibilityIdentifier("artifacts.share.create-public")
            }
        }
        .disabled(creatingFirstLink || named.mutationsBusy || sharing.working || sharing.savingComments)
    }

    private func createFirstLink(_ audience: FirstLinkAudience) {
        guard !creatingFirstLink, !sharing.working, !sharing.savingComments, !named.mutationsBusy,
              named.state.isOff, sharing.state == .off || sharing.state == .unavailable,
              let review = named.review() else { return }
        if audience == .anyone, sharing.state != .off { return }

        // A second tap can arrive before the first task reaches either model.
        creatingFirstLink = true
        Task {
            defer { creatingFirstLink = false }
            switch audience {
            case .specificPeople: await named.create(on: review)
            case .anyone: await sharing.create(checkingNamed: named)
            }
        }
    }

    @ViewBuilder private func namedShared(_ share: OCNamedLink) -> some View {
        audienceRow(isPublic: false)
        note(share.recipients.isEmpty ? "Only you can open this page. Add someone to give them access."
             : "Only people listed here can open this page. They get an email code when they open the link.")
        VStack(alignment: .leading, spacing: 0) {
            ForEach(share.recipients) { recipient in
                recipientRow(recipient)
                Divider().accessibilityHidden(true)
            }
            Button {
                guard named.review() != nil else { return }
                invite = OCNamedInviteDraft(link: share)
            } label: { Label("Add person", systemImage: "plus").ocTarget() }
            .buttonStyle(.plain).font(.subheadline.weight(.semibold)).foregroundStyle(palette.accentInk)
            .disabled(named.mutationsBusy || sharing.working)
            .focused($shareFocus, equals: .add)
            .accessibilityFocused($shareAccessibilityFocus, equals: .add)
            .accessibilityIdentifier("artifacts.share.add-person")
        }
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Allow comments", isOn: Self.namedCommentsToggle(for: named, confirmed: share.allowComments))
            .toggleStyle(.switch).tint(palette.accent).ocTarget()
            .disabled(named.working)
            .accessibilityIdentifier("artifacts.share.allow-comments")
            let turningOff = named.pendingComments == false || named.turningOffLink
            let status: LocalizedStringKey = share.allowComments ? "Only you can see visitors’ comments."
                                                               : "No one can comment while this is off."
            if turningOff || named.commentsUnverified {
                ZStack(alignment: .topLeading) {
                    note(status).hidden().accessibilityHidden(true)
                    if turningOff { note("Turning off…") }
                    else { note("Unbound couldn’t verify whether people can comment.") }
                }
            } else { note(status) }
        }
        if let review = named.review() {
            address(share.url) {
                Task {
                    if let url = await named.verifiedURL(on: review), named.review() == review { copyLink(url) }
                }
            }
            ShareLink(item: OCVerifiedNamedLink(read: { [named] in await named.verifiedURL(on: review) }),
                      preview: SharePreview("Send link")) { label("Send link", main: true) }
                .buttonStyle(.plain)
        }
        namedStopButton
    }

    @ViewBuilder private var namedStopButton: some View {
        if let review = named.review() {
            namedButton("Stop sharing", color: .red) { namedStop = review }
                .accessibilityIdentifier("artifacts.share.stop")
        }
    }

    private var whoCanOpen: some View {
        Text("Who can open").font(.headline).accessibilityAddTraits(.isHeader)
    }

    private func audienceRow(isPublic: Bool) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { whoCanOpen; Spacer(minLength: 4); audienceMenu(isPublic: isPublic) }
            VStack(alignment: .leading, spacing: 0) { whoCanOpen; audienceMenu(isPublic: isPublic) }
        }
    }

    private func audienceMenu(isPublic: Bool) -> some View {
        let current: LocalizedStringKey = isPublic ? "Anyone with the link" : "Specific people"
        return Menu {
            if isPublic {
                Button("Specific people") { limiting = limitReview }
                    .disabled(limitReview == nil || limitLookup == nil)
                Button {} label: { Label("Anyone with the link", systemImage: "checkmark") }
            } else {
                Button {} label: { Label("Specific people", systemImage: "checkmark") }
                Button("Anyone with the link") { openingToAnyone = named.review() }
                    .disabled(sharing.state != .off)
            }
        } label: { namedChoice(current) }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("Who can open")
        .accessibilityValue(Text(current))
        .disabled(named.mutationsBusy || sharing.working || sharing.savingComments)
    }

    private struct NamedRemoval {
        let recipient: OCNamedLink.Recipient
        let review: OCNamedArtifactSharing.Review
    }

    private func recipientRow(_ recipient: OCNamedLink.Recipient) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(verbatim: recipient.email).fixedSize()
                Spacer(minLength: 4)
                recipientMenu(recipient)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: recipient.email).fixedSize(horizontal: false, vertical: true)
                recipientMenu(recipient)
            }
        }
        .font(.subheadline)
    }

    private func recipientMenu(_ recipient: OCNamedLink.Recipient) -> some View {
        let title: LocalizedStringKey = recipient.role == .comment ? "Can comment" : "Can view"
        return Menu {
            roleChoice("Can view", role: .view, recipient: recipient)
            roleChoice("Can comment", role: .comment, recipient: recipient)
            Button("Remove access", systemImage: "trash", role: .destructive) {
                if let review = named.review() { removing = NamedRemoval(recipient: recipient, review: review) }
            }
        } label: { namedChoice(title) }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel(Text(verbatim: recipient.email))
        .accessibilityValue(Text(title))
        .focused($shareFocus, equals: .recipient(recipient.id))
        .accessibilityFocused($shareAccessibilityFocus, equals: .recipient(recipient.id))
        .disabled(named.mutationsBusy)
    }

    private func roleChoice(_ title: LocalizedStringKey, role: OCNamedLink.Recipient.Role,
                            recipient: OCNamedLink.Recipient) -> some View {
        Button {
            if recipient.role != role { changeNamed(.role(recipient, role)) }
        } label: {
            if recipient.role == role { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    private func namedChoice(_ title: LocalizedStringKey) -> some View {
        HStack(spacing: 5) {
            Text(title)
            Image(systemName: "chevron.up.chevron.down").accessibilityHidden(true)
        }
        .font(.subheadline.weight(.semibold)).foregroundStyle(palette.accent).ocTarget()
    }

    private func namedStopConfirmation(_ review: OCNamedArtifactSharing.Review) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stop sharing?").font(.headline).accessibilityAddTraits(.isHeader)
            if !named.working, named.review() != review {
                note("The sharing status changed. Review the link before trying again.")
                namedButton("Review link") { namedStop = nil }
            } else {
                note("No one can use this link again. Your page stays in Unbound. You can’t take back what people have already seen or copied.")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { keepNamed; stopNamed(review) }
                    VStack(spacing: 10) { keepNamed; stopNamed(review) }
                }
            }
        }
    }

    private var keepNamed: some View { namedButton("Keep it") { namedStop = nil } }

    private func stopNamed(_ review: OCNamedArtifactSharing.Review) -> some View {
        namedButton(named.turningOffLink ? "Turning off…" : "Stop sharing", color: .red) {
            Task { await named.change(.stop, on: review); namedStop = nil }
        }
    }

    private func changeNamed(_ change: OCNamedLinksAPI.Change) {
        guard let review = named.review() else { return }
        Task { await named.change(change, on: review) }
    }

    private func namedButton(_ title: LocalizedStringKey, main: Bool = false, color: Color? = nil,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) { label(title, main: main, color: color).opacity(named.working ? 0.5 : 1) }
            .buttonStyle(.plain).disabled(named.working)
    }

    private var publicLinkExplanation: LocalizedStringKey {
        "Off. Only you can open this page. With a public link, anyone who has it can open it without signing in. Your chat and comments stay private."
    }

    @ViewBuilder private var link: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Public link").font(.headline).accessibilityAddTraits(.isHeader)
            switch sharing.state {
            case .looking:
                if sharing.problem == nil { ProgressView().frame(maxWidth: .infinity, minHeight: 44) }
                else { button("Try again") { Task { await sharing.look() } } }
            case .unavailable:
                note("Public links aren’t set up on this server yet. They need a free Cloudflare account.")
            case .off:
                note(publicLinkExplanation)
                button("Create public link", main: true) { Task { await sharing.create() } }
                    .accessibilityIdentifier("artifacts.share.create")
            case .missingAddress:
                note("Public. Address unavailable.")
                stopButton
            case .closedPending:
                note("The link is closed, but Unbound couldn’t finish removing it.")
                if let review = sharing.reviewCleanup() {
                    button("Retry cleanup") { Task { await sharing.retryCleanup(review) } }
                }
            case .unknown:
                note("Unbound couldn’t verify whether this link is open.")
                button("Try again") { Task { await sharing.look() } }
            case .stopOnly:
                note("This public link can be stopped, but Unbound couldn’t verify which version it shows.")
                stopButton
            case .on(let link): shared(link, allowComments: nil)
            case .active(let link, let allowed): shared(link, allowComments: allowed)
            case .own(let url):
                note("Anyone with the link can open this page, because it was published on the web. To take it down, delete it.")
                address(url)
                ShareLink(item: url) { label("Send link", main: true) }.buttonStyle(.plain)
            }
            if let problem = sharing.problem { Text(verbatim: problem).font(.subheadline).foregroundStyle(palette.warn) }
        }
    }

    @ViewBuilder private func shared(_ link: OCPublicLink, allowComments: Bool?) -> some View {
        note("Anyone with the link can open this page.")
        if sharing.isOld {
            VStack(alignment: .leading, spacing: 10) {
                if let old = link.version, let new = sharing.version, old != new {
                    Text("People still see version \(old). You have version \(new).")
                    button("Show them version \(new)", main: true) { Task { await sharing.update(link) } }
                        .disabled(sharing.savingComments)
                } else {
                    Text("People still see an older version.")
                    button("Show them this version", main: true) { Task { await sharing.update(link) } }
                        .disabled(sharing.savingComments)
                }
            }
            .font(.subheadline).padding(14)
            .background(palette.accentSoft, in: .rect(cornerRadius: 18))
        }
        if let allowed = allowComments {
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Allow comments", isOn: Self.commentsToggle(for: sharing, link: link, confirmed: allowed))
                .toggleStyle(.switch).tint(palette.accent).ocTarget()
                .disabled(sharing.working)
                .accessibilityIdentifier("artifacts.share.allow-comments")
                let current: LocalizedStringKey = allowed ? "Anyone with the link can comment. Only you can see their comments."
                                                          : "No one can comment while this is off."
                if sharing.turningOffLink || sharing.pendingComments == false || sharing.commentsUnverified {
                    ZStack(alignment: .topLeading) {
                        note(current).hidden().accessibilityHidden(true)
                        if sharing.turningOffLink || sharing.pendingComments == false { note("Turning off…") }
                        else { note("Unbound couldn’t verify whether people can comment.") }
                    }
                } else { note(current) }
            }
        }
        address(link.url)
        ShareLink(item: link.url) { label("Send link", main: !sharing.isOld) }
            .buttonStyle(.plain).disabled(sharing.working)
        stopButton
    }

    private var stopButton: some View {
        button("Stop sharing", color: .red) { stopping = sharing.reviewStop() }
            .accessibilityIdentifier("artifacts.share.stop")
    }

    private func address(_ url: URL, copy: (() -> Void)? = nil) -> some View {
        HStack(spacing: 8) {
            let value = Text(verbatim: url.absoluteString.replacingOccurrences(of: "https://", with: "")).font(.subheadline)
            if copy == nil { value.lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
            else { value.fixedSize(horizontal: false, vertical: true) }
            Spacer(minLength: 4)
            Button(copied == url ? "Copied" : "Copy") {
                if let copy { copy() } else { copyLink(url) }
            }
                .buttonStyle(.plain).font(.subheadline.weight(.semibold)).foregroundStyle(palette.accent)
                .frame(minWidth: 44, minHeight: 44)
        }
        .padding(.leading, 14).padding(.trailing, 12)
        .background(palette.subtle, in: .rect(cornerRadius: 16))
    }

    private func confirmation(_ review: OCArtifactSharing.StopReview) -> some View {
        let changed = !sharing.working && sharing.reviewStop() != review
        return VStack(alignment: .leading, spacing: 12) {
            Text("Stop sharing?").font(.headline).accessibilityAddTraits(.isHeader)
            if changed {
                note("The sharing status changed. Review the link before trying again.")
            } else if review.guarded {
                note("No one can use this link again. Your page stays in Unbound. You can’t take back what people have already seen or copied.")
            } else {
                note("Your page stays in Unbound. You can’t take back what people have already seen or copied.")
            }
            if changed {
                button("Review link") { stopping = nil }
            } else {
                HStack(spacing: 10) {
                    button("Keep it") { stopping = nil }
                    button(sharing.turningOffLink ? "Turning off…" : "Stop sharing", color: .red) {
                        Task {
                            await sharing.stop(review)
                            stopping = nil
                        }
                    }
                }
            }
        }
    }

    private var sendCopy: some View {
        ShareLink(item: file) {
            HStack(spacing: 12) {
                Image(systemName: "doc").font(.title3).foregroundStyle(palette.muted).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Send a copy").fontWeight(.medium)
                    Text("As a file, with Messages, Mail or AirDrop").font(.footnote).foregroundStyle(palette.muted)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.top, sharing.item.isWorkspaceFile ? 0 : 14)
        .overlay(alignment: .top) {
            if !sharing.item.isWorkspaceFile { Rectangle().fill(palette.border).frame(height: 1).accessibilityHidden(true) }
        }
        .accessibilityIdentifier("artifacts.share.file")
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.subheadline).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func label(_ title: LocalizedStringKey, main: Bool = false, color: Color? = nil) -> some View {
        Text(title).fontWeight(.semibold)
            .foregroundStyle(main ? palette.primaryButtonForeground : color ?? palette.ink)
            .padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 44)
            .background(main ? palette.primaryButtonBackground : palette.subtle, in: .capsule)
            .contentShape(.capsule)
    }

    private func button(_ title: LocalizedStringKey, main: Bool = false, color: Color? = nil,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) { label(title, main: main, color: color).opacity(sharing.working ? 0.5 : 1) }
            .buttonStyle(.plain).disabled(sharing.working)
    }

    private func copyLink(_ url: URL) {
        #if os(iOS)
        UIPasteboard.general.url = url
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        #endif
        let receipt = UUID()
        (copied, copying) = (url, receipt)
        AccessibilityNotification.Announcement(String(localized: "Link copied")).post()
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copying == receipt { copied = nil }
        }
    }
}

private struct OCVerifiedNamedLink: Transferable {
    let read: @Sendable () async -> URL?

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .url) { link in
            guard let url = await link.read() else { throw OCError("The link changed before it could be shared.") }
            return url.dataRepresentation
        }
    }
}

struct OCAddPersonDialog: View {
    @Bindable var draft: OCNamedInviteDraft
    let sharing: OCNamedArtifactSharing
    let canInvite: Bool
    let cancel: () -> Void
    let added: (OCNamedLink.Recipient) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @FocusState private var keyboard: Focus?
    @AccessibilityFocusState private var accessibility: Focus?
    @State private var height: CGFloat = 270
    @State private var submitting = false

    private enum Focus: Hashable { case email, cancel }
    private var full: Bool { draft.isFull(sharing.state.share) }
    private var canSubmit: Bool { canInvite && !sharing.working && !submitting && !full && draft.hasText }
    private var errorColor: Color { Color(duetHex: scheme == .dark ? 0xFF847C : 0xC62324) }

    var body: some View {
        GeometryReader { space in
            ZStack {
                Color.black.opacity(scheme == .dark ? 0.52 : 0.30).accessibilityHidden(true)
                ScrollView {
                    form.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                }
                .frame(height: min(height, space.size.height * 0.92))
                .frame(maxWidth: 438)
                .background(palette.surface, in: .rect(cornerRadius: 26))
                .clipShape(.rect(cornerRadius: 26))
                .overlay {
                    if scheme == .dark {
                        RoundedRectangle(cornerRadius: 26).strokeBorder(palette.border).allowsHitTesting(false)
                    }
                }
                .shadow(color: .black.opacity(0.20), radius: 18, y: 4)
                .padding(.horizontal, 21)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add person")
        .accessibilityIdentifier("artifacts.share.invite")
        .task {
            keyboard = full ? .cancel : .email
            accessibility = keyboard
        }
        .task(id: draft.problem) {
            if let problem = draft.problem {
                keyboard = full ? .cancel : .email
                AccessibilityNotification.Announcement(problem).post()
            }
        }
    }

    private var form: some View {
        VStack(spacing: 0) {
            Text("Add person").font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 7) {
                Text("Email address").font(.subheadline.weight(.medium)).accessibilityHidden(true)
                emailField
                if let problem = draft.problem {
                    Text(verbatim: problem).font(.subheadline).foregroundStyle(errorColor)
                        .accessibilityIdentifier("artifacts.share.invite.error")
                }
                if full {
                    Text("You’ve reached the 40-person limit across all artifacts. Removing someone ends their access, but doesn’t free a place right now.")
                        .font(.subheadline).foregroundStyle(palette.muted)
                } else {
                    Text("Access: **Can view**").font(.subheadline).foregroundStyle(palette.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 18)
            VStack(spacing: 3) {
                Button(action: submit) {
                    Text(draft.working ? "Adding…" : "Add person")
                        .fontWeight(.semibold)
                        .foregroundStyle(canSubmit ? palette.primaryButtonForeground : palette.muted)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(canSubmit ? palette.primaryButtonBackground : palette.subtle, in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
                .accessibilityIdentifier("artifacts.share.invite.submit")
                Button {
                    if !submitting { cancel() }
                } label: {
                    Text("Cancel").font(.subheadline.weight(.semibold)).foregroundStyle(palette.accentInk)
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(submitting)
                .ocCancelKey { if !submitting { cancel() } }
                .focused($keyboard, equals: .cancel)
                .accessibilityFocused($accessibility, equals: .cancel)
                .accessibilityIdentifier("artifacts.share.invite.cancel")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 22)
        .padding(.bottom, 14)
        .foregroundStyle(palette.ink)
    }

    private var emailField: some View {
        TextField("Email address", text: $draft.email, prompt: Text("name@example.com").foregroundStyle(palette.muted))
            .textFieldStyle(.plain)
            .textContentType(.emailAddress)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.emailAddress)
            #endif
            .submitLabel(.done)
            .onSubmit(submit)
            .focused($keyboard, equals: .email)
            .accessibilityFocused($accessibility, equals: .email)
            .padding(.horizontal, 12)
            .frame(minHeight: 46)
            .background(palette.background, in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(draft.problem != nil ? errorColor : keyboard == .email ? palette.info : palette.muted,
                                  lineWidth: keyboard == .email ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .disabled(full || submitting)
            .accessibilityLabel("Email address")
            .accessibilityIdentifier("artifacts.share.invite.email")
    }

    private func submit() {
        guard canSubmit else { return }
        // Return can reach both the text field and the default button before the task starts.
        submitting = true
        Task {
            defer { submitting = false }
            if let recipient = await draft.submit(using: sharing) { added(recipient) }
        }
    }
}

/// On a phone the panel is a sheet that is only as tall as what is in it.
private struct OCFittedSheet: ViewModifier {
    var scrolls = false
    @State private var height: CGFloat = 320
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        Group {
            if typeSize.isAccessibilitySize || verticalSizeClass == .compact {
                ScrollView { content.frame(maxWidth: .infinity, alignment: .top) }
                    .presentationDetents([.large])
            } else if scrolls {
                scrollable(content).presentationDetents([.height(min(height, 560))])
            } else {
                content
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                    .frame(maxWidth: .infinity, alignment: .top)
                    .presentationDetents([.height(height)])
            }
        }
        .presentationDragIndicator(.visible)
        #else
        if scrolls { scrollable(content) } else { content }
        #endif
    }

    private func scrollable(_ content: Content) -> some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .frame(height: min(height, 560), alignment: .top)
        .defaultScrollAnchor(.topLeading)
    }
}

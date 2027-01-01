import CryptoKit
import Foundation
import Synchronization
import UniformTypeIdentifiers

enum OCArtifactKind: String, CaseIterable, Identifiable, Sendable {
    case webPage = "Web page"
    case document = "Document"
    case image = "Image"
    case spreadsheet = "Spreadsheet"
    case code = "Code"
    case file = "File"

    var id: Self { self }
    var symbol: String {
        switch self {
        case .webPage: "globe"
        case .document: "doc.text"
        case .image: "photo"
        case .spreadsheet: "tablecells"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .file: "doc"
        }
    }

    init(filename: String) {
        let ext = (filename as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        switch ext {
        case "html", "htm": self = .webPage
        case "csv", "tsv", "xlsx", "numbers", "ods": self = .spreadsheet
        case "md", "markdown", "pdf", "rtf", "doc", "docx", "txt": self = .document
        case "json", "yaml", "yml": self = .code
        default:
            if type?.conforms(to: .image) == true { self = .image }
            else if type?.conforms(to: .sourceCode) == true { self = .code }
            else if type?.conforms(to: .text) == true { self = .document }
            else { self = .file }
        }
    }
}

struct OCArtifactWorkspace: Identifiable, Hashable, Sendable {
    let directory: String
    let title: String
    var id: String { directory }

    /// Every channel's place, starting with the open one.
    static func library(sessions: [OCSession], selected: OCSession?, directory: String) -> [Self] {
        let open = available(sessions: sessions, selected: selected, directory: directory)
        guard let selected, !open.isEmpty, !selected.appearance.primary else { return open }
        let channels = sessions.filter { $0.archivedAt == nil && $0.isSidebarChannel && $0.id != selected.id }
        let rows = channels.filter(\.appearance.primary) + OCSidebarSections(channels).channels
        var seen = Set(open.map(\.directory))
        return open + rows.compactMap { session in
            guard let path = session.directory, !path.isEmpty, seen.insert(path).inserted else { return nil }
            return Self(directory: path, title: session.sidebarTitle)
        }
    }

    static func available(sessions: [OCSession], selected: OCSession?, directory: String) -> [Self] {
        guard let selected, selected.archivedAt == nil, selected.isSidebarRoot else { return [] }
        var roots = [selected]
        if selected.appearance.primary {
            let active = sessions.filter { $0.archivedAt == nil && $0.isSidebarChannel && !$0.appearance.primary }
            roots += OCSidebarSections(active).channels
        }
        var seen = Set<String>()
        return roots.compactMap { session in
            let path = session.id == selected.id ? directory : session.directory ?? ""
            guard !path.isEmpty, seen.insert(path).inserted else { return nil }
            return Self(directory: path, title: session.sidebarTitle)
        }
    }
}

struct OCArtifactItem: Identifiable, Hashable, Codable, Sendable {
    enum Source: Hashable, Codable, Sendable {
        case published(String)
        case file(directory: String, path: String)
    }

    let source: Source
    let title: String
    let filename: String
    let workspace: String?
    let updated: Date?
    let link: URL?
    /// The conversation that made it.
    let session: String?
    /// The channel that conversation belongs to, where the list has looked it up.
    var root: String?
    /// The chat that opened this copy, when it was opened from a reply.
    private(set) var presentingChat: String? = nil
    /// The exact message behind this entrance, when it came from the timeline.
    private(set) var delivery: Delivery? = nil
    /// An explicit "Change approval" link opens the existing dock in editing mode.
    private(set) var changingReview: Bool? = nil
    /// A version-specific native question must not open a newer artifact by accident.
    private(set) var reviewFromQuestion: OCMockupReview.Target? = nil
    /// The native question still has to match the current archived review.
    private(set) var openingQuestion: OCMockupReview.Question.Opening? = nil

    struct Delivery: Codable, Hashable, Sendable {
        let session: String
        let message: String
    }

    var id: Source { source }
    var kind: OCArtifactKind { OCArtifactKind(filename: filename) }
    var pinID: String {
        switch source {
        case .published(let id): "published:" + id
        case .file(let directory, let path): "file:\(directory.utf8.count):\(directory)\(path)"
        }
    }

    var accessibilityID: String {
        switch source {
        case .published(let id): "artifacts.item." + id
        case .file(_, let path): "artifacts.item." + path
        }
    }

    /// The same artifact after its owner renamed it.
    func named(_ title: String) -> Self {
        var renamed = Self(source: source, title: title, filename: filename, workspace: workspace,
                           updated: updated, link: link, session: session, root: root)
        renamed.presentingChat = presentingChat
        renamed.delivery = delivery
        renamed.changingReview = changingReview
        renamed.reviewFromQuestion = reviewFromQuestion
        renamed.openingQuestion = openingQuestion
        return renamed
    }

    func shown(in chat: String) -> Self {
        var shown = self
        shown.presentingChat = chat
        return shown
    }

    func delivered(in session: String, by message: String) -> Self {
        var shown = self
        shown.delivery = Delivery(session: session, message: message)
        return shown
    }

    func revisingApproval() -> Self {
        var shown = self
        shown.changingReview = true
        return shown
    }

    func answeringReview(_ target: OCMockupReview.Target) -> Self {
        var shown = self
        shown.reviewFromQuestion = target
        return shown
    }

    func openingReview(_ question: OCMockupReview.Question.Opening) -> Self {
        var shown = self
        shown.openingQuestion = question
        return shown
    }

    init(publication id: String, linkTitle: String?) {
        let label = linkTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(source: .published(id), title: label.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Artifact"),
                  filename: "", workspace: nil, updated: nil, link: nil, session: nil, root: nil)
    }

    func updatingPublication(_ row: OCValue) -> Self? {
        guard var updated = Self(published: row, workspace: workspace), updated.id == id else { return nil }
        updated.root = root
        updated.presentingChat = presentingChat
        updated.delivery = delivery
        updated.changingReview = changingReview
        updated.reviewFromQuestion = reviewFromQuestion
        updated.openingQuestion = openingQuestion
        return updated
    }

    private init(source: Source, title: String, filename: String, workspace: String?, updated: Date?, link: URL?,
                 session: String?, root: String?) {
        (self.source, self.title, self.filename) = (source, title, filename)
        (self.workspace, self.updated, self.link, self.session) = (workspace, updated, link, session)
        self.root = root
    }

    init(location: OCArtifactWorkspace, file: OCFileEntry) {
        source = .file(directory: location.directory, path: file.path)
        let stem = (file.name as NSString).deletingPathExtension
        title = stem.replacingOccurrences(of: #" - [0-9a-f]{10}$"#, with: "", options: .regularExpression)
        filename = file.name
        workspace = location.title
        updated = nil
        link = nil
        session = nil
    }

    /// Nil when the linked file isn't one of the project's artifacts.
    init?(link path: String, directory: String, title: String) {
        // An ordinary sound file uses the file reader, even when saved under Make's folder.
        guard !OCFileOriginal.hasAudioExtension(path) else { return nil }
        guard let parts = OCArtifactPath.components(path), parts.count == 2, parts[0] == "Artifacts", !parts[1].hasPrefix(".") else { return nil }
        self.init(location: .init(directory: directory, title: title), file: .init(path: path, isDirectory: false))
    }

    static func publicationID(_ row: OCValue) -> String? {
        guard let id = row["id"].string, id.hasPrefix("art_"), id.count > 4,
              id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }) else { return nil }
        return id
    }

    init?(published row: OCValue, workspace: String?) {
        guard let id = Self.publicationID(row),
              let entry = row["entry"].string, let path = OCArtifactPath.components(entry),
              let filename = path.last, let title = row["title"].string else { return nil }
        self.source = .published(id)
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = name.isEmpty ? filename : name
        self.filename = filename
        self.workspace = workspace
        session = row["sessionID"].string
        self.updated = row["time"]["updated"].int.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
        if let raw = row["url"].string, let url = URL(string: raw),
           url.scheme == "https", url.host != nil, url.user == nil, url.password == nil {
            link = url
        } else { link = nil }
    }
}

extension [OCArtifactItem] {
    /// What an earlier list may still show while OpenCode answers: nothing from a channel that is archived or gone by now.
    func still(in directories: Set<String>, of channels: Set<String>) -> Self {
        filter { item in
            if let root = item.root { return channels.contains(root) }
            if case .file(let directory, _) = item.source { return directories.contains(directory) }
            return true
        }
    }
}

/// What only an artifact's full content tells: its folder, and which artifact a public copy was made from.
/// OpenCode never changes the folder, and gives new files a new update time, so each version is read once.
final class OCArtifactOrigins: Sendable {
    struct Origin: Codable, Hashable, Sendable {
        let updated: Int
        let directory: String
        let copyOf: String?
    }

    private let known = Mutex<[String: Origin]>([:])

    var all: [String: Origin] { known.withLock { $0 } }

    func add(_ origins: [String: Origin]) { known.withLock { $0.merge(origins) { current, _ in current } } }

    func origin(of row: OCValue) -> Origin? {
        guard let id = row["id"].string, let updated = row["time"]["updated"].int else { return nil }
        return known.withLock { $0[id] }.flatMap { $0.updated == updated ? $0 : nil }
    }

    func note(_ origin: Origin, for id: String) { known.withLock { $0[id] = origin } }
}

enum OCArtifactPath {
    static func components(_ raw: String) -> [String]? {
        guard !raw.contains("\\"), !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let path = raw.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return path.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." } ? path : nil
    }

    static func route(_ root: String, path: String) -> String? {
        components(path).map { root + $0.map(OCAPI.segment).joined(separator: "/") }
    }
}

struct OCArtifactLibrary: Sendable {
    struct Result: Sendable {
        var items: [OCArtifactItem] = []
        var failed = false

        // A failed folder request says nothing about a successful publication
        // lookup. A confirmed deletion or archived owner must stay out of Make.
        var checkedFolders = Set<String>()
        var checkedPublications = Set<String>()
        var unavailableDetails = Set<String>()
        var completeCatalog = false

        func retaining(_ previous: [OCArtifactItem]) -> Self {
            guard failed else { return self }
            let found = Set(items.map(\.id))
            var next = self
            next.items += previous.filter { old in
                guard !found.contains(old.id) else { return false }
                switch old.source {
                case .file(let directory, _):
                    return !checkedFolders.contains(directory)
                case .published(let id):
                    return unavailableDetails.contains(id) || (!completeCatalog && !checkedPublications.contains(id))
                }
            }
            return next
        }
    }

    /// Decides which channel an artifact is listed under.
    struct Places: Sendable {
        let titles: [String: String]
        let only: String?

        init(scopes: [OCArtifactWorkspace], only: String?) {
            titles = Dictionary(scopes.map { ($0.directory, $0.title) }, uniquingKeysWith: { first, _ in first })
            self.only = only
        }

        func shows(_ directory: String) -> Bool { only == nil || only == directory }

        /// A task can publish from a folder of its own. That work belongs to the channel that started the task.
        /// Work that fits no channel is only in the list of all of them, under the name of its folder.
        func title(directory: String, channel: String?) -> String? {
            if let place = [directory, channel].compactMap({ $0 }).first(where: { titles[$0] != nil }) {
                return shows(place) ? titles[place] : nil
            }
            return only == nil ? (directory as NSString).lastPathComponent : nil
        }
    }

    private enum Read: Sendable {
        case folder(OCArtifactWorkspace)
        case catalog(OCArtifactWorkspace)
        /// A row of a publication list, and every ID that list has.
        case detail(OCValue, listed: Set<String>)
    }

    private enum Page: Sendable {
        case result(Result)
        case catalog([OCValue]?)
    }

    let api: OCAPI
    static let publishedPath = "/api/experimental/artifacts"

    /// With `origins`, only new and changed publications are read in full.
    func read(scopes: [OCArtifactWorkspace], selected: OCArtifactWorkspace?, sessions: [OCSession],
              origins: OCArtifactOrigins = .init(),
              onItems: (@MainActor @Sendable ([OCArtifactItem]) -> Void)? = nil) async -> Result {
        let targets = selected.map { selection in
            scopes.first { $0.directory == selection.directory }.map { [$0] } ?? []
        } ?? scopes
        let places = Places(scopes: scopes, only: selected?.directory)
        let owners = PublishedOwners(api: api, sessions: sessions)
        // One request window covers file lists, publication lists and canonical detail reads.
        return await withTaskCancellationHandler {
            await withTaskGroup(of: Page.self) { group in
                var result = Result(completeCatalog: true)
                var listed = Set<String>()
                var queue = targets.flatMap { [Read.folder($0), .catalog($0)] }[...]
                var pending = 0

                func fill() {
                    while pending < 8, !Task.isCancelled, let read = queue.popFirst() {
                        pending += 1
                        group.addTask { await self.fetch(read, places: places, owners: owners, origins: origins) }
                    }
                }

                fill()
                while let page = await group.next() {
                    guard !Task.isCancelled else { group.cancelAll(); break }
                    pending -= 1
                    switch page {
                    case .catalog(nil):
                        result.failed = true
                        result.completeCatalog = false
                        fill()
                    case .catalog(.some(let rows)):
                        let ids = Set(rows.compactMap(OCArtifactItem.publicationID))
                        for row in rows {
                            if let id = OCArtifactItem.publicationID(row), listed.insert(id).inserted {
                                queue.append(.detail(row, listed: ids))
                            }
                        }
                        fill()
                    case .result(let completed):
                        result.items += completed.items
                        result.failed = result.failed || completed.failed
                        result.checkedFolders.formUnion(completed.checkedFolders)
                        result.checkedPublications.formUnion(completed.checkedPublications)
                        result.unavailableDetails.formUnion(completed.unavailableDetails)
                        fill()
                        if !completed.items.isEmpty { await onItems?(result.items) }
                    }
                }
                return result
            }
        } onCancel: {
            Task { await owners.cancel() }
        }
    }

    private func fetch(_ read: Read, places: Places, owners: PublishedOwners, origins: OCArtifactOrigins) async -> Page {
        switch read {
        case .folder(let scope):
            var result = await projectFiles(scope)
            if !result.failed { result.checkedFolders.insert(scope.directory) }
            return .result(result)
        case .catalog(let scope): return await catalog(scope)
        case .detail(let row, let listed):
            guard let id = OCArtifactItem.publicationID(row) else { return .result(.init()) }
            var result = await publication(id, row: row, listed: listed, places: places, owners: owners, origins: origins)
            if result.failed { result.unavailableDetails.insert(id) }
            else { result.checkedPublications.insert(id) }
            return .result(result)
        }
    }

    private func projectFiles(_ scope: OCArtifactWorkspace) async -> Result {
        do {
            let files = try await listFiles(directory: scope.directory, folder: "Artifacts")
            return Result(items: files.filter { !$0.isDirectory && !$0.name.hasPrefix(".") }
                .map { .init(location: scope, file: $0) })
        } catch let error as OCError where error.status == 404 {
            // The native file API returns 404 until the workspace has an Artifacts directory.
            return Result()
        } catch {
            return Result(failed: !Task.isCancelled)
        }
    }

    private func catalog(_ scope: OCArtifactWorkspace) async -> Page {
        do {
            let response = try await api.get(Self.publishedPath, query: OCAPI.location(scope.directory))
            guard case .array(let rows) = response["data"] else { return .catalog(nil) }
            return .catalog(rows)
        } catch let error as OCError where error.status == 403 {
            // Stock OpenCode gates the experimental resource per location.
            return .catalog([])
        } catch {
            return .catalog(nil)
        }
    }

    private func publication(_ id: String, row: OCValue, listed: Set<String>, places: Places,
                             owners: PublishedOwners, origins: OCArtifactOrigins) async -> Result {
        do {
            var info = row
            let origin: OCArtifactOrigins.Origin
            if let known = origins.origin(of: row) {
                origin = known
            } else {
                // Lists cover the native Git project. A location-free detail read uses the recorded directory
                // even when the publishing session or its parent has moved to a different workspace.
                let detail = try await publishedContent(id)
                guard let directory = detail["location"]["directory"].string else { return .init(failed: true) }
                info = detail["data"]["info"]
                origin = .init(updated: info["time"]["updated"].int ?? 0, directory: directory,
                               copyOf: OCPublicCopy.Mark(OCPublishedSnapshot(detail["data"]).files)?.of)
                origins.note(origin, for: id)
            }
            let directory = origin.directory
            // Known to belong to another channel, so its owner needs no lookup.
            if places.titles[directory] != nil, !places.shows(directory) { return .init() }
            // The page behind a public link belongs to its artifact. It only shows by itself when that one is gone.
            if let original = origin.copyOf {
                if listed.contains(original) { return .init() }
                if try await exists(original) { return .init() }
            }
            var channel: OCSession?
            if let id = info["sessionID"].string {
                guard let root = try await owners.activeRoot(of: id) else { return .init() }
                channel = root
            } else if info["sessionID"] != .null {
                return .init(failed: true)
            }
            guard let title = places.title(directory: directory, channel: channel?.directory) else { return .init() }
            guard var confirmed = OCArtifactItem(published: info, workspace: title), confirmed.id == .published(id) else {
                return .init(failed: true)
            }
            confirmed.root = channel?.id
            return .init(items: [confirmed])
        } catch let error as OCError where error.status == 403 || error.status == 404 {
            return .init()
        } catch {
            return Result(failed: !Task.isCancelled)
        }
    }

    private func exists(_ id: String) async throws -> Bool {
        do { return try await publishedContent(id) != .null }
        catch let error as OCError where error.status == 404 { return false }
    }

    func publishedContent(_ item: OCArtifactItem) async throws -> OCValue {
        guard case .published(let id) = item.source else { throw OCError("OpenCode could not open this artifact.") }
        return try await publishedContent(id)
    }

    func publishedContent(_ id: String) async throws -> OCValue {
        return try await api.get(Self.publishedPath + "/" + OCAPI.segment(id))
    }

    /// The conversation behind a session, or nothing once it is archived or deleted.
    func activeRoot(of session: String, sessions: [OCSession]) async throws -> OCSession? {
        try await PublishedOwners(api: api, sessions: sessions).activeRoot(of: session)
    }

    func publishedItems(sessionID: String) async throws -> [OCArtifactItem] {
        do {
            let response = try await api.get(Self.publishedPath, query: ["sessionID": sessionID])
            guard case .array(let rows) = response["data"] else {
                throw OCError("OpenCode did not return the session artifacts.")
            }
            return rows.filter { $0["sessionID"].string == sessionID }
                .compactMap { OCArtifactItem(published: $0, workspace: nil) }
        } catch let error as OCError where error.status == 403 {
            return []
        }
    }

    /// How many versions the Artifacts plugin has saved. It keeps them in the project, in a folder named after the artifact.
    func versionCount(_ id: String, directory: String) async -> Int? {
        let mark = " - " + SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined().prefix(10)
        let folder = "Artifacts/Versions"
        guard let archive = try? await listFiles(directory: directory, folder: folder)
                .first(where: { $0.isDirectory && $0.name.hasSuffix(mark) }),
              let saved = try? await listFiles(directory: directory, folder: folder + "/" + archive.name) else { return nil }
        return saved.compactMap { $0.name.hasPrefix("Revision ") ? Int($0.name.dropFirst("Revision ".count)) : nil }.max()
    }

    func versions(_ item: OCArtifactItem) async throws -> [OCFileEntry] {
        guard case .file(let directory, let path) = item.source else { return [] }
        let stem = (item.filename as NSString).deletingPathExtension
        guard path == "Artifacts/" + item.filename,
              stem.range(of: #" - [0-9a-f]{10}$"#, options: .regularExpression) != nil else { return [] }
        do {
            return try await listFiles(directory: directory, folder: "Artifacts/Versions/" + stem)
                .filter { !$0.isDirectory && $0.name.hasPrefix("Revision ") }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedDescending }
        } catch let error as OCError where error.status == 404 {
            return []
        }
    }

    func fileForReturn(directory: String, path: String, folder: String) async throws -> OCFileEntry? {
        try await listFiles(directory: directory, folder: folder).first { !$0.isDirectory && $0.path == path }
    }

    private func listFiles(directory: String, folder: String) async throws -> [OCFileEntry] {
        var query = OCAPI.location(directory)
        query["path"] = folder
        let response = try await api.get("/api/fs/list", query: query)
        guard case .array = response["data"] else { throw OCError("OpenCode did not return the project files.") }
        return OCFileEntry.parse(response, inside: folder)
    }

    func request(for item: OCArtifactItem, path: String) throws -> URLRequest {
        let route: String?
        let query: [String: String]
        switch item.source {
        case .file(let directory, _):
            route = OCArtifactPath.route("/api/fs/read/", path: path)
            query = OCAPI.location(directory)
        case .published(let id):
            route = OCArtifactPath.route(Self.publishedPath + "/" + OCAPI.segment(id) + "/view/", path: path)
            query = [:]
        }
        guard let route else { throw OCError("OpenCode returned an invalid artifact file path.") }
        return try api.request(route, query: query)
    }
}

private actor PublishedOwners {
    private let client: OCSessionClient
    private let sessions: [String: OCSession]
    private var reads: [String: Task<OCSession?, any Error>] = [:]
    private var cancelled = false

    init(api: OCAPI, sessions: [OCSession]) {
        client = OCSessionClient(api: api)
        self.sessions = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, second in
            (first.updatedAt ?? .distantPast) > (second.updatedAt ?? .distantPast) ? first : second
        })
    }

    /// The conversation an artifact comes from, or nothing once it is archived or deleted.
    func activeRoot(of sessionID: String) async throws -> OCSession? {
        var id = sessionID
        var visited = Set<String>()
        while visited.insert(id).inserted {
            guard let session = try await session(id), session.id == id, session.archivedAt == nil else { return nil }
            guard let parent = session.parentID else { return session.isSidebarRoot ? session : nil }
            id = parent
        }
        return nil
    }

    private func session(_ id: String) async throws -> OCSession? {
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }
        if let known = sessions[id] { return known }
        if let read = reads[id] { return try await read.value }
        let read = Task<OCSession?, any Error> { [client] in
            do { return try await client.session(id) }
            catch let error as OCError where error.status == 404 { return nil }
        }
        reads[id] = read
        return try await read.value
    }

    func cancel() {
        cancelled = true
        for read in reads.values { read.cancel() }
    }
}

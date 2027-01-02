import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import OpenCodeKit

private let fixtureEast = OCArtifactWorkspace(directory: "/Projects/east", title: "East")
private let fixtureWest = OCArtifactWorkspace(directory: "/Projects/west", title: "West")
private let fixtureFile = "Artifacts/Project plan - 123456789a.md"

@Test func migratedArtifactUsesHumanTitleAndKeepsOriginalIdentity() throws {
    let file = OCFileEntry(path: fixtureFile, isDirectory: false)
    let row = OCArtifactItem(location: fixtureEast, file: file)
    #expect(row.title == "Project plan")
    #expect(row.filename == "Project plan - 123456789a.md")
    #expect(row.kind == .document)
    #expect(row.workspace == "East")
    #expect(row.updated == nil)
    #expect(row.id != OCArtifactItem(location: fixtureWest, file: file).id)
    #expect(OCArtifactItem(location: fixtureEast,
                           file: .init(path: "Artifacts/Costs - comparison.csv", isDirectory: false)).title == "Costs - comparison")
}

@Test func publishedArtifactUsesNativeEntryAndRejectsUnsafePaths() throws {
    var record = ArtifactProtocol.east
    let item = try #require(OCArtifactItem(published: record, workspace: "East"))
    #expect(item.title == "Release dashboard")
    #expect(item.filename == "index.html")
    #expect(item.kind == .webPage)
    #expect(item.updated == Date(timeIntervalSince1970: 1_712_345_678))
    #expect(item.link == nil)
    record["entry"] = "../index.html"
    #expect(OCArtifactItem(published: record, workspace: nil) == nil)
    #expect(OCArtifactPath.components("index.html\\other") == nil)
    #expect(OCArtifactPath.components("/tmp/index.html") == nil)
}

@Test func artifactPinIdentityUsesNativeSourceAndFolderInsteadOfPresentation() throws {
    let file = OCFileEntry(path: fixtureFile, isDirectory: false)
    let original = OCArtifactItem(location: fixtureEast, file: file)
    let renamed = OCArtifactWorkspace(directory: fixtureEast.directory, title: "Renamed")
    #expect(OCArtifactItem(location: renamed, file: file).pinID == original.pinID)
    #expect(OCArtifactItem(location: fixtureWest, file: file).pinID != original.pinID)
    let east = try #require(OCArtifactItem(published: ArtifactProtocol.east, workspace: fixtureEast.title))
    let relabeled = try #require(OCArtifactItem(published: ArtifactProtocol.east, workspace: nil))
    let west = try #require(OCArtifactItem(published: ArtifactProtocol.west, workspace: fixtureWest.title))
    #expect(east.pinID == relabeled.pinID)
    #expect(east.pinID != west.pinID)
}

@Test @MainActor func artifactLibraryScopesSharedNativeProjectsAndPreservesVersions() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ArtifactProtocol.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://artifact-fixture.invalid")),
                        token: "fixture-only", transport: URLSession(configuration: config))
    let library = OCArtifactLibrary(api: api)
    let session = try OCSession(raw: ArtifactProtocol.session("ses_east", directory: fixtureEast.directory))
    let west = try OCSession(raw: ArtifactProtocol.session("ses_west", directory: fixtureWest.directory))
    #expect(session.projectID == west.projectID)
    var readCounts = [Int]()
    let all = await library.read(scopes: [fixtureEast, fixtureWest], selected: nil, sessions: [session, west]) {
        readCounts.append($0.count)
    }
    #expect(!all.failed)
    #expect(Set(all.items.map(\.title)) == ["Release dashboard", "Roadmap", "West summary",
                                           "Child report", "Child handoff", "Project plan", "Moved owner", "Moved child",
                                           "Task report", "Outside both channels"])
    #expect(all.items.filter { $0.workspace == "East" }.count == 6)
    #expect(all.items.filter { $0.workspace == "West" }.count == 3)
    // Work that fits no channel is still there, under the name of its folder.
    #expect(all.items.first { $0.title == "Outside both channels" }?.workspace == "other")
    #expect(readCounts.last == 10 && readCounts.count > 1)
    let reads = ArtifactProtocol.reads.withLock { $0 }
    #expect(reads["/api/experimental/artifacts/art_east"] == 1)
    #expect(reads["/api/experimental/artifacts/art_west"] == 1)
    #expect(reads["/api/experimental/artifacts/art_child"] == 1)
    #expect(reads["/api/session/ses_child"] == 1)
    #expect(reads["/api/session/ses_parent"] == 1)
    #expect(reads["/api/experimental/artifacts/art_archived"] == 1)
    #expect(reads["/api/experimental/artifacts/art_moved_child"] == 1)
    #expect(reads["/api/experimental/artifacts/art_fork"] == 1)
    let single = await library.read(scopes: [fixtureEast, fixtureWest], selected: fixtureEast, sessions: [session, west])
    #expect(!single.failed)
    #expect(Set(single.items.map(\.title)) == ["Release dashboard", "Child report", "Child handoff", "Project plan", "Moved owner", "Task report"])
    let file = try #require(single.items.first { $0.title == "Project plan" })
    let versions = try await library.versions(file)
    #expect(versions.map(\.name) == ["Revision 12.md", "Revision 2.md"])
    let req = try library.request(for: file, path: fixtureFile)
    let location = req.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
    #expect(location?.path == "/api/fs/read/" + fixtureFile)
    #expect(location?.queryItems?.first?.value == fixtureEast.directory)
    let dates = await library.fileModificationDates(all.items + [OCArtifactItem(location: fixtureWest,
                                                file: .init(path: fixtureFile, isDirectory: false))])
    #expect(dates == [file.id: Date(timeIntervalSince1970: 1_712_345_678)])
    let sessionArtifacts = try await library.publishedItems(sessionID: session.id)
    #expect(sessionArtifacts.map(\.title) == ["Release dashboard"])
    let empty = OCArtifactWorkspace(directory: "/Projects/empty", title: "Empty")
    let emptyResult = await library.read(scopes: [empty], selected: empty, sessions: [])
    #expect(emptyResult.items.isEmpty && !emptyResult.failed)
}

@Test func artifactsGoToTheChannelTheyWereMadeIn() {
    let scopes = [fixtureEast, fixtureWest]
    let east = OCArtifactLibrary.Places(scopes: scopes, only: fixtureEast.directory)
    #expect(east.title(directory: fixtureEast.directory, channel: nil) == "East")
    #expect(east.title(directory: "/Projects/east-worktree", channel: fixtureEast.directory) == "East")
    // The folder it was made in wins over a conversation that has moved since.
    #expect(east.title(directory: fixtureWest.directory, channel: fixtureEast.directory) == nil)
    #expect(east.title(directory: "/Projects/other", channel: nil) == nil)
    let all = OCArtifactLibrary.Places(scopes: scopes, only: nil)
    #expect(all.title(directory: fixtureWest.directory, channel: nil) == "West")
    #expect(all.title(directory: "/Projects/other", channel: "/Projects/gone") == "other")
}

@Test func archivedSelectionDoesNotAddAnArtifactScope() throws {
    var raw = ArtifactProtocol.session("ses_archived", directory: fixtureEast.directory)
    raw["time"] = ["archived": 1_712_345_678_000]
    let archived = try OCSession(raw: raw)
    #expect(OCArtifactWorkspace.available(sessions: [archived], selected: archived, directory: fixtureEast.directory).isEmpty)
    let active = try OCSession(raw: ArtifactProtocol.session("ses_active", directory: fixtureEast.directory))
    #expect(OCArtifactWorkspace.available(sessions: [active], selected: archived, directory: fixtureEast.directory).isEmpty)
}

@Test func onlyEverythingAddsActiveSidebarRootsToItsArtifactScopes() throws {
    func marked(_ id: String, _ directory: String, title: String, primary: Bool = false,
                archived: Bool = false, parent: String? = nil, fork: Bool = false) throws -> OCSession {
        var row = ArtifactProtocol.session(id, directory: directory, parent: parent)
        row["title"] = .string(title)
        row["metadata"] = [OCSidebarPresentation.key: ["primary": .bool(primary), "icon": "folder"]]
        if archived { row["time"] = ["archived": 1_712_345_678_000] }
        if fork { row["fork"] = ["sessionID": "ses_east"] }
        return try OCSession(raw: row)
    }
    let everything = try marked("ses_main", "/Projects/home", title: "Main", primary: true)
    let east = try marked("ses_east", fixtureEast.directory, title: "East")
    let west = try marked("ses_west", fixtureWest.directory, title: "West")
    let archived = try marked("ses_old", "/Projects/old", title: "Old", archived: true)
    let child = try marked("ses_child", "/Projects/worktree", title: "Child", parent: east.id)
    let fork = try marked("ses_fork", "/Projects/fork", title: "Fork", fork: true)
    let other = try OCSession(raw: ArtifactProtocol.session("ses_other", directory: "/Projects/other"))
    let sessions = [everything, east, west, archived, child, fork, other]

    #expect(OCArtifactWorkspace.available(sessions: sessions, selected: east, directory: fixtureEast.directory) == [fixtureEast])
    let all = OCArtifactWorkspace.available(sessions: sessions, selected: everything, directory: "/Projects/home")
    #expect(all.first == .init(directory: "/Projects/home", title: "Everything"))
    #expect(Set(all.dropFirst()) == [fixtureEast, fixtureWest])
    #expect(OCArtifactWorkspace.available(sessions: sessions, selected: fork, directory: "/Projects/fork").isEmpty)

    // The channel menu offers every channel from any of them, the open one first.
    let library = OCArtifactWorkspace.library(sessions: sessions, selected: east, directory: fixtureEast.directory)
    #expect(library.first == fixtureEast)
    #expect(Set(library) == [fixtureEast, fixtureWest, .init(directory: "/Projects/home", title: "Everything")])
    #expect(OCArtifactWorkspace.library(sessions: sessions, selected: everything, directory: "/Projects/home") == all)
    #expect(OCArtifactWorkspace.library(sessions: sessions, selected: fork, directory: "/Projects/fork").isEmpty)
}

@Test func readingViewSeparatesListItemsFromParagraphs() {
    let lines = OCReadingLine.parse("Before the list.\nSame paragraph.\n\n• First\n  wrapped\n  • Nested\n2. Second\n\nAfter.")
    #expect(lines == [
        .init(text: "Before the list.\nSame paragraph."),
        .init(marker: "•", text: "First\nwrapped"),
        .init(marker: "•", depth: 1, text: "Nested"),
        .init(marker: "2.", text: "Second"),
        .init(text: "After."),
    ])
}

@Test func onlyFailedArtifactReadsRetainMissingPreviousItems() throws {
    let previous = try #require(OCArtifactItem(published: ArtifactProtocol.east, workspace: "East"))
    let absent = try #require(OCArtifactItem(published: ArtifactProtocol.west, workspace: "West"))
    var updated = ArtifactProtocol.east
    updated["title"] = "Updated dashboard"
    let current = try #require(OCArtifactItem(published: updated, workspace: "East"))
    let snapshot = [previous, absent]
    #expect(OCArtifactLibrary.Result(items: [current], failed: true).retaining(snapshot).items == [current, absent])
    #expect(OCArtifactLibrary.Result(items: [current]).retaining(snapshot).items == [current])
}

@Test func partialMakeRefreshPreservesOnlyUnconfirmedWork() throws {
    let archived = try #require(OCArtifactItem(published: ArtifactProtocol.east, workspace: "East"))
    let unresolved = try #require(OCArtifactItem(published: ArtifactProtocol.west, workspace: "West"))
    let file = OCArtifactItem(location: fixtureEast, file: .init(path: fixtureFile, isDirectory: false))
    let prior = [archived, unresolved, file]
    // The owner check succeeded while an unrelated catalog failed.
    var result = OCArtifactLibrary.Result(failed: true)
    result.checkedPublications = ["art_east"]
    result.checkedFolders = [fixtureEast.directory]
    #expect(result.retaining(prior).items == [unresolved])
    // A successful catalog removes a missing item, even if a folder failed.
    result.checkedFolders = []
    result.completeCatalog = true
    #expect(result.retaining(prior).items == [file])
    result.unavailableDetails = ["art_west"]
    #expect(result.retaining(prior).items == [unresolved, file])
}

@Test func artifactThumbnailReadsCompleteRasterAndBoundsText() async throws {
    let library = try thumbnailFixtureLibrary()
    let path = "Artifacts/preview.png"
    let item = OCArtifactItem(location: fixtureEast, file: .init(path: path, isDirectory: false))
    let raster = try await library.thumbnailBytes(item, path: path, rasterImage: true)
    #expect(raster.count > OCArtifactLibrary.textThumbnailLimit)
    let image = try #require(await OCArtifactLibrary.rasterThumbnail(raster))
    #expect(image.width == 420 && image.height == 420)
    let text = try await library.thumbnailBytes(item, path: path, rasterImage: false)
    #expect(text.count == OCArtifactLibrary.textThumbnailLimit)
    #expect(text == raster.prefix(OCArtifactLibrary.textThumbnailLimit))
}

@Test func aPublishedPictureChoiceReadsAnOmittedRasterFromItsEntry() async throws {
    let library = try thumbnailFixtureLibrary()
    let pictures = OCDecisionPictures(api: library.api, directory: "/fixture")
    let result = try await pictures.load("/api/experimental/artifacts/art_choice/view/", name: "Cover")
    guard case .image(let image)? = result else {
        Issue.record("The published raster did not load.")
        return
    }
    #expect(image.width == 420 && image.height == 420)
}

@Test func artifactThumbnailRejectsPartialAndOversizedRasters() async throws {
    let library = try thumbnailFixtureLibrary()
    for filename in ["partial.png", "short.png", "known-oversized.png", "streamed-oversized.png"] {
        let path = "Artifacts/" + filename
        let item = OCArtifactItem(location: fixtureEast, file: .init(path: path, isDirectory: false))
        await #expect(throws: OCError.self) {
            try await library.thumbnailBytes(item, path: path, rasterImage: true)
        }
    }
}

private func thumbnailFixtureLibrary() throws -> OCArtifactLibrary {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ThumbnailProtocol.self]
    return OCArtifactLibrary(api: try OCAPI(baseURL: #require(URL(string: "https://thumbnail-fixture.invalid")),
                                           token: "fixture-only", transport: URLSession(configuration: config)))
}

private final class ThumbnailProtocol: URLProtocol {
    private static let png: Data? = {
        let width = 440
        var sample: UInt32 = 42
        let pixels = Data((0..<(width * width * 4)).map { _ -> UInt8 in
            sample = sample &* 1_664_525 &+ 1_013_904_223
            return UInt8(truncatingIfNeeded: sample >> 24)
        })
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: width, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        let storage = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(storage, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(encoder, image, nil)
        return CGImageDestinationFinalize(encoder) ? storage as Data : nil
    }()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "thumbnail-fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let png = Self.png else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotDecodeContentData))
            return
        }
        let limit = OCArtifactLibrary.rasterThumbnailLimit
        let result: (code: Int, headers: [String: String], body: Data)
        switch (url.lastPathComponent, request.value(forHTTPHeaderField: "Range")) {
        case ("art_choice", nil) where url.path == "/api/experimental/artifacts/art_choice":
            let response: OCValue = ["data": [
                "info": ["id": "art_choice", "entry": "cover.png", "title": "Cover", "provider": "local"],
                "files": [:], "omitted": ["cover.png": ["reason": "binary"]],
            ]]
            do {
                result = (200, ["Content-Type": "application/json"], Data(try response.json().utf8))
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
        case ("cover.png", nil) where url.path == "/api/experimental/artifacts/art_choice/view/cover.png":
            result = (200, ["Content-Length": String(png.count)], png)
        case ("partial.png", nil):
            result = (206, [:], png.prefix(OCArtifactLibrary.textThumbnailLimit))
        case ("short.png", nil):
            result = (200, ["Content-Length": String(png.count)], png.prefix(OCArtifactLibrary.textThumbnailLimit))
        case ("known-oversized.png", nil):
            result = (200, ["Content-Length": String(limit + 1)], Data())
        case ("streamed-oversized.png", nil):
            result = (200, [:], Data(count: limit + 1))
        case ("preview.png", nil):
            result = (200, ["Content-Length": String(png.count)], png)
        case ("preview.png", "bytes=0-131071"):
            // A server may ignore Range and send the original file.
            result = (200, ["Content-Length": String(png.count)], png)
        default:
            result = (404, [:], Data())
        }
        guard let response = HTTPURLResponse(url: url, statusCode: result.code, httpVersion: "HTTP/1.1",
                                             headerFields: result.headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class ArtifactProtocol: URLProtocol {
    static let reads = Mutex([String: Int]())
    static let east: OCValue = ["id": "art_east", "sessionID": "ses_east",
                                "title": "Release dashboard", "provider": "local",
                                "entry": "public/index.html", "url": "/api/experimental/artifacts/art_east/view/",
                                "time": ["updated": 1_712_345_678_000]]
    static let west: OCValue = ["id": "art_west", "title": "Roadmap", "provider": "local",
                                "entry": "index.html", "url": "/api/experimental/artifacts/art_west/view/"]
    static let publications: [(OCValue, String)] = [
        (east, fixtureEast.directory),
        (west, fixtureWest.directory),
        (publication("art_west_owner", "West summary", owner: "ses_west"), fixtureWest.directory),
        (publication("art_child", "Child report", owner: "ses_child"), fixtureEast.directory),
        (publication("art_child_handoff", "Child handoff", owner: "ses_child"), fixtureEast.directory),
        (publication("art_moved", "Moved owner", owner: "ses_moved"), fixtureEast.directory),
        (publication("art_moved_child", "Moved child", owner: "ses_moved_child"), fixtureWest.directory),
        (publication("art_archived", "Archived owner", owner: "ses_archived"), fixtureEast.directory),
        (publication("art_fork", "Forked owner", owner: "ses_fork"), fixtureEast.directory),
        (publication("art_orphan", "Deleted owner", owner: "ses_deleted"), fixtureEast.directory),
        (publication("art_task", "Task report", owner: "ses_child"), "/Projects/east-worktree"),
        (publication("art_other", "Outside both channels"), "/Projects/other")
    ]

    static func session(_ id: String, directory: String, parent: String? = nil) -> OCValue {
        var session: OCValue = ["id": .string(id), "projectID": "git_shared", "location": ["directory": .string(directory)]]
        if let parent { session["parentID"] = .string(parent) }
        return session
    }

    private static func publication(_ id: String, _ title: String, owner: String? = nil) -> OCValue {
        var artifact: OCValue = ["id": .string(id), "title": .string(title), "provider": "local", "entry": "index.html"]
        if let owner { artifact["sessionID"] = .string(owner) }
        return artifact
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "artifact-fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        Self.reads.withLock { $0[url.path, default: 0] += 1 }
        let query = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { a, _ in a })
        if request.httpMethod == "HEAD", url.path == "/api/fs/read/" + fixtureFile,
           query["location[directory]"] == fixtureEast.directory,
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                          headerFields: ["Last-Modified": "Fri, 05 Apr 2024 19:34:38 GMT"]) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let result: (Int, OCValue)
        switch (url.path, query["location[directory]"], query["path"]) {
        case ("/api/experimental/artifacts", "/Projects/empty", nil):
            result = (403, .null)
        case ("/api/experimental/artifacts", _, nil):
            let rows = Self.publications.map(\.0)
            result = (200, ["data": .array(query["sessionID"] == nil ? rows.map { ["id": $0["id"]] } : rows)])
        case ("/api/session/ses_child", nil, nil):
            result = (200, ["data": Self.session("ses_child", directory: fixtureEast.directory, parent: "ses_parent")])
        case ("/api/session/ses_parent", nil, nil):
            result = (200, ["data": Self.session("ses_parent", directory: fixtureEast.directory, parent: "ses_east")])
        case ("/api/session/ses_moved", nil, nil):
            result = (200, ["data": Self.session("ses_moved", directory: fixtureWest.directory)])
        case ("/api/session/ses_moved_child", nil, nil):
            result = (200, ["data": Self.session("ses_moved_child", directory: fixtureWest.directory, parent: "ses_east")])
        case ("/api/session/ses_archived", nil, nil):
            var session = Self.session("ses_archived", directory: fixtureEast.directory)
            session["time"] = ["archived": 1_712_345_678_000]
            result = (200, ["data": session])
        case ("/api/session/ses_fork", nil, nil):
            var session = Self.session("ses_fork", directory: fixtureEast.directory)
            session["fork"] = ["sessionID": "ses_east"]
            result = (200, ["data": session])
        case let (path, nil, nil) where path.hasPrefix("/api/experimental/artifacts/art_"):
            if let (item, directory) = Self.publications.first(where: { $0.0["id"].string == url.lastPathComponent }) {
                result = (200, ["data": ["info": item], "location": ["directory": .string(directory)]])
            } else { result = (404, .null) }
        case ("/api/fs/list", fixtureEast.directory, "Artifacts"):
            result = (200, ["data": [["path": .string(fixtureFile), "type": "file"],
                                     ["path": "Artifacts/Versions/", "type": "directory"],
                                     ["path": "Archive/unrelated.md", "type": "file"]]])
        case ("/api/fs/list", fixtureEast.directory, "Artifacts/Versions/Project plan - 123456789a"):
            result = (200, ["data": [
                ["path": "Artifacts/Versions/Project plan - 123456789a/Revision 2.md", "type": "file"],
                ["path": "Artifacts/Versions/Project plan - 123456789a/Revision 12.md", "type": "file"]
            ]])
        default: result = (404, .null)
        }
        guard let response = HTTPURLResponse(url: url, statusCode: result.0, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONEncoder().encode(result.1) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Beside the chat an artifact takes the place of the tasks, so opening those has to put it away.
@Test @MainActor func openingATaskPutsAwayTheArtifactThatCoversTheTasks() {
    let app = OpenCodeApplication()
    let item = OCArtifactItem(location: fixtureEast, file: .init(path: fixtureFile, isDirectory: false))
    let wide = OCWindowRoom(hasSideRoom: true, hasPaneRoom: true, split: true)
    app.tab = .tasks
    app.open(.artifact(item), room: wide)
    #expect(!app.showsTasks(in: wide))
    app.showTask("task", room: wide)
    #expect(app.windowPresentation(in: wide)?.artifact == nil)
    #expect(app.showsTasks(in: wide))
    #expect(app.taskPage == "task")

    // With no room beside the chat the artifact fills the window, so the tasks would open under it.
    let compact = OCWindowRoom()
    app.open(.artifact(item), room: compact)
    app.openTasks(room: compact)
    #expect(app.windowPresentation(in: compact)?.artifact == nil && app.showsTasks(in: compact))
}

/// A server whose artifacts can change between two visits. It counts what each visit reads.
private final class ShelfProtocol: URLProtocol {
    struct Shelf {
        var rows: [String: OCValue] = [:]
        var copies: [String: String] = [:]
        var archived: Set<String> = []
        var broken = false
        var reads: [String: Int] = [:]

        mutating func publish(_ id: String, _ title: String, updated: Int, owner: String = "ses_east", copyOf: String? = nil) {
            rows[id] = ["id": .string(id), "sessionID": .string(owner), "title": .string(title), "provider": "local",
                        "entry": "index.html", "url": .string("/api/experimental/artifacts/\(id)/view/"),
                        "time": ["created": 1, "updated": .number(Decimal(updated))]]
            copies[id] = copyOf
        }

        mutating func takeReads() -> (full: Int, all: Int) {
            defer { reads = [:] }
            return (reads.filter { $0.key.contains("/artifacts/") }.values.reduce(0, +), reads.values.reduce(0, +))
        }
    }

    static let shelf = Mutex(Shelf())

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "shelf-fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let answer: (Int, OCValue) = Self.shelf.withLock { shelf in
            shelf.reads[url.path, default: 0] += 1
            let id = url.lastPathComponent
            switch url.path {
            case "/api/experimental/artifacts":
                return shelf.broken ? (500, .null) : (200, ["data": .array(shelf.rows.keys.sorted().compactMap { shelf.rows[$0] })])
            case "/api/fs/list": return (404, .null)
            case let path where path.hasPrefix("/api/session/"):
                var session = ArtifactProtocol.session(id, directory: id == "ses_west" ? fixtureWest.directory : fixtureEast.directory)
                if shelf.archived.contains(id) { session["time"] = ["archived": 5] }
                return (200, ["data": session])
            default:
                guard let row = shelf.rows[id] else { return (404, .null) }
                var files: OCValue = ["index.html": "<p>Page</p>"]
                if let original = shelf.copies[id] {
                    files[OCPublicCopy.Mark.file] = .string(#"{"of":"\#(original)","look":"plain"}"#)
                }
                return (200, ["data": ["info": row, "files": files], "location": ["directory": .string(fixtureEast.directory)]])
            }
        }
        guard let response = HTTPURLResponse(url: url, statusCode: answer.0, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]),
              let data = try? JSONEncoder().encode(answer.1) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Test func theNextVisitReadsOnlyWhatChangedAndEndsUpRight() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ShelfProtocol.self]
    let library = OCArtifactLibrary(api: try OCAPI(baseURL: #require(URL(string: "https://shelf-fixture.invalid")),
                                                   token: "fixture-only", transport: URLSession(configuration: config)))
    ShelfProtocol.shelf.withLock { shelf in
        for index in 0..<20 { shelf.publish("art_\(index)", "Page \(index)", updated: 10) }
        shelf.publish("art_link", "Page behind a link", updated: 10, copyOf: "art_3")
        shelf.publish("art_away", "Made in another channel", updated: 10, owner: "ses_other")
    }
    let origins = OCArtifactOrigins()
    func visit() async -> OCArtifactLibrary.Result {
        await library.read(scopes: [fixtureEast, fixtureWest], selected: fixtureEast, sessions: [], origins: origins)
    }
    let first = await visit()
    let firstReads = ShelfProtocol.shelf.withLock { $0.takeReads() }
    #expect(!first.failed && first.items.count == 21 && !first.items.contains { $0.title == "Page behind a link" })
    #expect(first.items.allSatisfy { $0.root == $0.session })
    #expect(firstReads.full >= 22)

    // Nothing changed: the same list, without a single artifact's content.
    let second = await visit()
    let secondReads = ShelfProtocol.shelf.withLock { $0.takeReads() }
    #expect(Set(second.items) == Set(first.items) && !second.failed)
    #expect(secondReads.full == 0 && secondReads.all <= 4)

    // Renamed, deleted, new and archived elsewhere. The page behind a link shows once its artifact is gone.
    ShelfProtocol.shelf.withLock { shelf in
        shelf.publish("art_1", "Renamed", updated: 11)
        shelf.rows["art_2"] = nil
        shelf.rows["art_3"] = nil
        shelf.publish("art_new", "New page", updated: 12)
        shelf.archived = ["ses_other"]
    }
    let third = await visit()
    let thirdReads = ShelfProtocol.shelf.withLock { $0.takeReads() }
    #expect(!third.failed)
    #expect(Set(third.items.map(\.title)) == Set((0..<20).filter { ![1, 2, 3].contains($0) }.map { "Page \($0)" }
        + ["Renamed", "New page", "Page behind a link"]))
    #expect(thirdReads.full == 3)

    // A failed list says nothing about what was there.
    ShelfProtocol.shelf.withLock { $0.broken = true }
    let failed = await visit()
    #expect(failed.failed && Set(failed.retaining(third.items).items) == Set(third.items))
}

@Test func anEarlierListLeavesOutChannelsThatAreGone() throws {
    var kept = try #require(OCArtifactItem(published: ArtifactProtocol.east, workspace: "East"))
    kept.root = "ses_east"
    var archived = try #require(OCArtifactItem(published: ArtifactProtocol.west, workspace: "West"))
    archived.root = "ses_west"
    let file = OCArtifactItem(location: fixtureEast, file: .init(path: fixtureFile, isDirectory: false))
    let gone = OCArtifactItem(location: fixtureWest, file: .init(path: fixtureFile, isDirectory: false))
    #expect([kept, archived, file, gone].still(in: [fixtureEast.directory], of: ["ses_east"]) == [kept, file])
    #expect(kept.named("New name").root == "ses_east")
}

@Test @MainActor func artifactChangesDoNotRestartAnInFlightRead() async {
    let queue = OCArtifactReadQueue()
    let (starts, started) = AsyncStream<Int>.makeStream()
    let (releases, release) = AsyncStream<Void>.makeStream()
    let (finishes, finished) = AsyncStream<Int>.makeStream()
    var nextStart = starts.makeAsyncIterator()
    var nextFinish = finishes.makeAsyncIterator()
    var calls = 0
    let read = Task {
        await queue.run {
            calls += 1
            let call = calls
            started.yield(call)
            for await _ in releases { break }
            if !Task.isCancelled { finished.yield(call) }
        }
    }
    defer { read.cancel() }

    #expect(await nextStart.next() == 1)
    for _ in 0..<20 { queue.request() }
    #expect(calls == 1)
    release.yield(())
    #expect(await nextFinish.next() == 1)
    #expect(await nextStart.next() == 2)
    // After serving the buffered change, the next release should not launch a third read.
    release.yield(())
    #expect(await nextFinish.next() == 2)
    read.cancel()
    await read.value
    #expect(calls == 2)
}

@Test func anOnlineArtifactOpeningCanReadTheLastListBeforeRefreshing() throws {
    let scope = UUID()
    let file = OCArtifactItem(location: fixtureEast, file: .init(path: fixtureFile, isDirectory: false))
    let date = Date(timeIntervalSince1970: 1_712_345_678)
    let copy = OCArtifactCopy(lists: [.init(directory: fixtureEast.directory, items: [file], dates: [file.id: date])],
                              origins: [:])
    var cache = OCArtifactListCache<String>()
    cache.prepare(server: scope, using: { copy }) { _ in "saved" }
    #expect(cache.entry(server: scope, directory: fixtureEast.directory)?.result.items == [file])
    #expect(cache.entry(server: scope, directory: fixtureEast.directory)?.dates[file.id] == date)
    #expect(cache.entry(server: scope, directory: fixtureWest.directory) == nil)
    #expect(cache.entry(server: UUID(), directory: fixtureEast.directory) == nil)
    cache.prepare(server: scope, using: { Issue.record("A warm opening must not read disk again."); return nil }) { _ in "saved" }

    // A failed first refresh on a different server must never save the previous
    // server's list, even if both servers use the same project directory.
    let other = UUID()
    cache.prepare(server: other, using: { nil }) { _ in "other" }
    cache.store(.init(failed: true), dates: [:], scope: "other", server: other, directory: fixtureEast.directory)
    #expect(cache.unsaved(server: scope, places: [fixtureEast.directory]) == nil)
    #expect(cache.unsaved(server: other, places: [fixtureEast.directory])?.lists.isEmpty == true)
}

@Test func theArtifactListOpensAgainAfterTheAppWasClosed() async throws {
    let profile = "https://artifact-copy-\(UUID().uuidString).invalid", other = "https://artifact-copy-\(UUID().uuidString).invalid"
    defer { for profile in [profile, other] { OCLaunchSnapshot.remove(profile: profile) } }
    let server = UUID()
    var item = try #require(OCArtifactItem(published: ArtifactProtocol.east, workspace: "East"))
    item.root = "ses_east"
    let file = OCArtifactItem(location: fixtureEast, file: .init(path: fixtureFile, isDirectory: false))
    let modified = Date(timeIntervalSince1970: 1_712_345_678)

    // Nothing saved yet is an ordinary first visit.
    var cache = OCArtifactListCache<String>()
    let firstVisits = [cache.opens(server), cache.opens(server)]
    #expect(firstVisits == [true, false])
    #expect(OCArtifactCopy.load(profile: profile) == nil)
    cache.origins.note(.init(updated: 10, directory: fixtureEast.directory, copyOf: nil), for: "art_east")
    cache.store(.init(items: [item, file]), dates: [file.id: modified], scope: "now", server: server, directory: fixtureEast.directory)
    cache.store(.init(items: [item]), dates: [:], scope: "now", server: server, directory: fixtureWest.directory)
    cache.store(.init(items: [item, file]), dates: [file.id: modified], scope: "now", server: server, directory: nil)
    let unsaved = cache.unsaved(server: server, places: [fixtureEast.directory])
    let again = cache.unsaved(server: server, places: [fixtureEast.directory])
    let copy = try #require(unsaved)
    #expect(copy.lists.map(\.directory) == [nil, fixtureEast.directory])
    #expect(again == nil)
    copy.save(profile: profile)

    // The next start: the same rows, dates and origins, and never as the finished list of now.
    let saved = try #require(OCArtifactCopy.load(profile: profile))
    #expect(saved == copy)
    var next = OCArtifactListCache<String>()
    let starts = next.opens(server)
    #expect(starts)
    next.adopt(saved, server: server) { _ in "before" }
    let entry = try #require(next.entry(server: server, directory: fixtureEast.directory))
    #expect(entry.result.items == [item, file] && entry.dates == [file.id: modified] && entry.scope == "before")
    #expect(next.origins.all == cache.origins.all)
    let changed = next.unsaved(server: server, places: [fixtureEast.directory])
    #expect(changed == nil)

    // Another server has its own, and doesn't inherit what was read for this one.
    #expect(OCArtifactCopy.load(profile: other) == nil)
    let opensOther = next.opens(UUID())
    #expect(opensOther && next.origins.all.isEmpty)

    // Forgetting a server takes its list along. A damaged or older file is no list at all.
    let place = OCLaunchSnapshot.path(profile: profile).deletingPathExtension().appendingPathExtension("artifacts.json")
    #expect(FileManager.default.fileExists(atPath: place.path))
    OCLaunchSnapshot.remove(profile: profile)
    #expect(OCArtifactCopy.load(profile: profile) == nil && !FileManager.default.fileExists(atPath: place.path))
    try FileManager.default.createDirectory(at: place.deletingLastPathComponent(), withIntermediateDirectories: true)
    for text in ["", "{\"format\":1,\"lists\":[{", "{\"format\":0,\"lists\":[],\"origins\":{}}", "[]"] {
        try Data(text.utf8).write(to: place)
        #expect(OCArtifactCopy.load(profile: profile) == nil)
    }
}

@Test func offlineArtifactCacheKeepsLastKnownListAcrossFailedLoads() throws {
    let serverA = UUID()
    let serverB = UUID()
    let item = OCArtifactItem(location: fixtureEast, file: .init(path: fixtureFile, isDirectory: false))
    let modified = Date(timeIntervalSince1970: 1_712_345_678)
    var cache = OCArtifactListCache<String>()

    // Persisting right after library.read succeeds before file dates arrive.
    cache.store(OCArtifactLibrary.Result(items: [item]), dates: [:], scope: "east", server: serverA, directory: fixtureEast.directory)
    #expect(cache.entry(server: serverA, directory: fixtureEast.directory)?.result.items == [item])

    // Updating with HEAD file dates keeps the list and adds dates.
    cache.store(OCArtifactLibrary.Result(items: [item]), dates: [item.id: modified], scope: "east", server: serverA, directory: fixtureEast.directory)
    #expect(cache.entry(server: serverA, directory: fixtureEast.directory)?.dates[item.id] == modified)

    // A failed empty read must not overwrite the cached list.
    cache.store(OCArtifactLibrary.Result(items: [], failed: true), dates: [:], scope: "east", server: serverA, directory: fixtureEast.directory)
    let kept = try #require(cache.entry(server: serverA, directory: fixtureEast.directory))
    #expect(kept.result.items == [item])
    #expect(!kept.result.failed)
    #expect(kept.dates[item.id] == modified)

    // A partial failure with items clears `failed` so offline restore never shows the retry error state.
    cache.store(OCArtifactLibrary.Result(items: [item], failed: true), dates: [:], scope: "east", server: serverA, directory: fixtureEast.directory)
    #expect(cache.entry(server: serverA, directory: fixtureEast.directory)?.result.failed == false)

    // Restore runs when going offline on an unloaded/different scope or after a failed empty load.
    #expect(cache.restore(server: serverA, directory: fixtureEast.directory,
                          currentServer: serverA, currentDirectory: fixtureEast.directory, failedEmpty: false) == nil)
    #expect(cache.restore(server: serverA, directory: fixtureEast.directory,
                          currentServer: nil, currentDirectory: nil, failedEmpty: false)?.result.items == [item])
    #expect(cache.restore(server: serverA, directory: fixtureEast.directory,
                          currentServer: serverA, currentDirectory: fixtureEast.directory, failedEmpty: true)?.result.items == [item])

    // Storing for another server prunes entries from the previous server.
    cache.store(OCArtifactLibrary.Result(items: [item]), dates: [:], scope: "west", server: serverB, directory: fixtureWest.directory)
    #expect(cache.entry(server: serverA, directory: fixtureEast.directory) == nil)
    #expect(cache.entry(server: serverB, directory: fixtureWest.directory)?.result.items == [item])
}

@Test @MainActor func aConfirmedArtifactDeletionClearsThePinAndHidesRetainedRows() throws {
    let profile = "artifact-delete-fixture-" + UUID().uuidString
    let workspace = OCWorkspace(api: try thumbnailFixtureLibrary().api, profile: profile)
    let deleted = try #require(OCArtifactItem(published: ArtifactProtocol.east, workspace: fixtureEast.title))
    let other = try #require(OCArtifactItem(published: ArtifactProtocol.west, workspace: fixtureWest.title))
    defer { UserDefaults.standard.removeObject(forKey: OCArtifactPins.key(profile)) }
    OCArtifactPins.set(true, deleted, profile: profile)
    OCArtifactPins.set(true, other, profile: profile)

    workspace.artifactsChanged(deleting: deleted)
    let failed = OCArtifactLibrary.Result(failed: true).retaining([deleted, other])
    #expect(workspace.availableArtifacts(failed.items) == [other])
    #expect(!OCArtifactPins.contains(deleted, profile: profile))
    #expect(OCArtifactPins.contains(other, profile: profile))
}

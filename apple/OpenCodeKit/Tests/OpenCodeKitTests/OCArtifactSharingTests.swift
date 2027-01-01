import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit
#if os(macOS)
import AppKit
import SwiftUI
#endif

@Test @MainActor func sharingCopiesOnlyFilesAtTheExactPathsUsedByThePage() async throws {
    let host = "exact-asset-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", [
        "index.html": "<link href=\"public/data.json?next=draft/data.json\">",
        "public/data.json": "{}", "draft/data.json": "[]",
    ])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    try await library.createPublicLink(item, version: nil, channelColor: nil)
    let files = SharingProtocol.server(host) { $0.artifacts["art_2"]?["files"].object.keys.sorted() ?? [] }
    #expect(Set(files) == ["index.html", "public/data.json", OCPublicCopy.Mark.file])
}

@Test func sharingRefusesAReferenceThatDoesNotResolveToAnExactFile() throws {
    #expect(throws: OCError.self) {
        try OCPublicCopy(title: "Plan", entry: "index.html", files: [
            "index.html": "<script>fetch('data.json')</script>",
            "public/data.json": "{}", "draft/data.json": "[]",
        ])
    }
}

@Test func sharingKeepsAnExactEncodedLinkEvenWithNoRemainingCollision() throws {
    let copy = try OCPublicCopy(title: "Plan", entry: "index.html", files: [
        "index.html": #"<link href="public/%64ata.json">"#,
        "public/data.json": "{}",
    ])
    #expect(Set(copy.files.keys) == ["index.html", "public/data.json"])
}

@Test func sharingResolvesACollidingFileInAStyleAttributeURL() throws {
    let copy = try OCPublicCopy(title: "Plan", entry: "index.html", files: [
        "index.html": #"<main title="1 > 0" style="background:url('public/tile.svg')"></main>"#,
        "public/tile.svg": "<svg/>", "draft/tile.svg": "<svg></svg>",
    ])
    #expect(Set(copy.files.keys) == ["index.html", "public/tile.svg"])
}

@Test func sharingDoesNotTreatAnInlineCSSCommentAsAnotherURL() throws {
    let copy = try OCPublicCopy(title: "Plan", entry: "index.html", files: [
        "index.html": #"<main style="/* url('draft/tile.svg') */ background:url('public/tile.svg')"></main>"#,
        "public/tile.svg": "<svg/>", "draft/tile.svg": "<svg></svg>",
    ])
    #expect(Set(copy.files.keys) == ["index.html", "public/tile.svg"])
}

@Test func sharingTreatsAScriptStyleVariableAsAnOrdinaryPath() throws {
    let copy = try OCPublicCopy(title: "Plan", entry: "index.html", files: [
        "index.html": #"<script>const style = "public/theme.css"</script>"#,
        "public/theme.css": "body { color: black }", "draft/theme.css": "body { color: red }",
    ])
    #expect(Set(copy.files.keys) == ["index.html", "public/theme.css"])

    let external = try OCPublicCopy(title: "Plan", entry: "index.html", files: [
        "index.html": #"<script src="theme.js"></script>"#,
        "theme.js": #"const style = "public/theme.css""#,
        "public/theme.css": "body { color: black }", "draft/theme.css": "body { color: red }",
    ])
    #expect(Set(external.files.keys) == ["index.html", "theme.js", "public/theme.css"])
}

@Test func sharingDoesNotReadNestedCSSURLsFromRawScriptText() throws {
    let copy = try OCPublicCopy(title: "Plan", entry: "index.html", files: [
        "index.html": #"<script>/* <div style="background:url('draft/tile.svg')"> is only script text. */</script>"#,
        "public/tile.svg": "<svg/>", "draft/tile.svg": "<svg></svg>",
    ])
    #expect(Set(copy.files.keys) == ["index.html"])
}

@Test func onlyCollidingNamesNeedAnExactPathForPublicSharing() throws {
    let copy = try OCPublicCopy(title: "Plan", entry: "page/index.html", files: [
        "page/index.html": """
        <link href="theme.css"><script>for (const preview of ["first", "second"]) image.src = "assets/" + preview + ".webp"</script>
        """,
        "page/theme.css": "body { background: url('./hero.png') }",
    ], others: ["page/hero.png": Data([1]), "discard/hero.png": Data([2])])
    #expect(copy.files["page/theme.css"]?.contains("base64,AQ==") == true)
    #expect(copy.files["page/theme.css"]?.contains("base64,Ag==") == false)

    let dynamic = try OCPublicCopy(title: "Plan", entry: "index.html", files: [
        "index.html": #"<script>for (const n of ["first", "second"]) image.src = "assets/" + n + ".svg"</script>"#,
        "assets/first.svg": "<svg></svg>", "assets/second.svg": "<svg></svg>",
    ])
    #expect(Set(dynamic.files.keys) == ["index.html", "assets/first.svg", "assets/second.svg"])

    let explicit = try OCPublicCopy(title: "Plan", entry: "index.html", files: [
        "index.html": #"<link href="./menu.css"><script src="./menu.js"></script>"#,
        "menu.css": "", "menu.js": #"document.getElementById("menu")"#,
    ])
    #expect(Set(explicit.files.keys) == ["index.html", "menu.css", "menu.js"])
}

@Test func aPublicPageKeepsTheAppsRules() throws {
    let copy = try OCPublicCopy(title: "Plan", entry: "index.html",
                                files: ["index.html": "<link href=\"look.css\"><h1>Plan</h1><img src=\"./map.png\">", "look.css": "body { background: url(map.png) }"],
                                others: ["map.png": Data([1, 2, 3])])
    let page = try #require(copy.files["index.html"])
    #expect(page.contains("default-src 'none'"))
    #expect(page.contains("connect-src 'self' data: blob:"))
    #expect(!page.contains(OCArtifactSandbox.scheme))
    #expect(page.contains("noindex"))
    #expect(page.contains("<img src=\"data:image/png;base64,AQID\">"))
    #expect(copy.files["look.css"] == "body { background: url(data:image/png;base64,AQID) }")
    // Every page of it has the rules, not only the first.
    let two = try OCPublicCopy(title: "Plan", entry: "index.html",
                              files: ["index.html": "<a href=\"more/next.html\">Next</a>", "more/next.html": "<p>2</p>"])
    #expect(two.files["more/next.html"]?.contains("default-src 'none'") == true)
    // A page that asks for a file in some other way would be broken for everyone else.
    #expect(throws: OCError.self) {
        try OCPublicCopy(title: "Plan", entry: "index.html", files: ["index.html": "<p>map.png</p>"], others: ["map.png": Data([1])])
    }
}

@Test func publicCopyLabelsBundledWAVWithTheBrowserMediaType() throws {
    let copy = try OCPublicCopy(title: "Audio", entry: "index.html",
                                files: ["index.html": #"<audio controls src="clips/tone.WAV"></audio>"#],
                                others: ["clips/tone.WAV": Data([1, 2, 3])])
    let html = try #require(copy.files["index.html"])
    #expect(html.contains(#"src="data:audio/wav;base64,AQID""#))
    #expect(!html.contains("clips/tone.WAV"))
}

@Test func aCloudflarePublicCopyExplainsWhenInlinedAudioIsTooLarge() throws {
    let wav = #"<audio src="clip.wav"></audio>"#
    let exactRawCap = 25 * 1_024 * 1_024 * 3 / 4
    let over = try OCPublicCopy(title: "Audio", entry: "index.html", files: ["index.html": wav],
                               others: ["clip.wav": Data(repeating: 0xff, count: exactRawCap)])
    do {
        try over.checkAudioSize(for: "cloudflare")
        Issue.record("The oversized audio must not be sent to Cloudflare.")
    } catch let error as OCError {
        #expect(error.localizedDescription.contains("Shorten or compress"))
    }
    try over.checkAudioSize(for: "another-provider")

    let short = try OCPublicCopy(title: "Audio", entry: "index.html", files: ["index.html": wav],
                                 others: ["clip.wav": Data([0xff])])
    try short.checkAudioSize(for: "cloudflare")
}

@Test func aDeckIsAsWideAsItsSlides() {
    #expect(OCArtifactSandbox.published("<section class=\"slide\">1</section><section class=\"slide\">2</section>").contains("content=\"width=1280\""))
    #expect(OCArtifactSandbox.published("<p>Hi</p>").contains("content=\"width=device-width,initial-scale=1\""))
}

@Test func documentsAndTablesBecomeAPage() throws {
    let note = try #require(try OCPublicCopy(title: "Rules", entry: "rules.md", files: ["rules.md": """
    Be **kind** & <b>quiet</b>, see [the site](https://example.com/?a=1&b=2) or [this](javascript:alert(1)).

    ## Tools

    - Clean them

    | Item | Price |
    | --- | ---: |
    | Rake | 12 |
    """]).files["index.html"])
    #expect(note.contains("<h1>Rules</h1>"))
    #expect(note.contains("<strong>kind</strong>"))
    #expect(note.contains("&lt;b&gt;quiet"))
    #expect(note.contains("href=\"https://example.com/?a=1&amp;b=2\""))
    #expect(!note.contains("javascript:"))
    #expect(note.contains("<h2>Tools</h2>"))
    #expect(note.contains("<td class=\"end\">12</td>"))

    let table = try OCPublicCopy(title: "Seeds", entry: "seeds.csv", files: ["seeds.csv": "Plant,Packets\nTomato,3\nBean,5\nTotal,8\n"])
    #expect(table.entry == "index.html")
    #expect(table.files["index.html"]?.contains("<td>Tomato</td><td class=\"end\">3</td>") == true)
    #expect(table.files["index.html"]?.contains("<tfoot><tr><td>Total</td>") == true)
}

@Test func theLookChangesWithTheContentOnly() throws {
    let one = try OCPublicCopy(title: "A", entry: "index.html", files: ["index.html": "<p>1</p>"])
    let same = try OCPublicCopy(title: "B", entry: "index.html", files: ["index.html": "<p>1</p>"])
    let other = try OCPublicCopy(title: "A", entry: "index.html", files: ["index.html": "<p>2</p>"])
    #expect(one.look == same.look)
    #expect(one.look != other.look)
    let mark = try #require(OCPublicCopy.Mark(one.marked(of: "art_1", version: 3)))
    #expect(mark == .init(of: "art_1", look: one.look, version: 3))
    #expect(OCPublicCopy.Mark(["index.html": "<p>1</p>"]) == nil)
}

@Test func aStatefulPreviewCanReadItsListedAssetsButCannotRequestOtherPaths() async throws {
    let host = "workspace-assets-sharing-fixture.invalid"
    var source = SharingProtocol.artifact("art_1", ["index.html": "<h1>Plan</h1>", "view.js": "const view = 'cards';"])
    source["omitted"] = ["diagram.png": 3]
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let snapshot = OCPublishedSnapshot(source)
    let files = OCArtifactPreviewFiles(snapshot)
    let listed = Data([1, 2, 3]), unlisted = Data([4, 5, 6])
    SharingProtocol.server(host) { $0.viewFiles = ["diagram.png": listed, "unlisted.png": unlisted] }

    let stateful = library.pageReader(item, snapshot: snapshot, previewFiles: files, assets: .listedAssets)
    #expect(try await stateful("view.js") == Data("const view = 'cards';".utf8))
    await #expect(throws: URLError.self) { try await stateful("unlisted.png") }
    #expect(SharingProtocol.server(host) { $0.viewReads } == 0)
    #expect(try await stateful("diagram.png") == listed)
    #expect(SharingProtocol.server(host) { $0.viewReads } == 1)

    let standard = library.pageReader(item, snapshot: snapshot, previewFiles: files, assets: .providerFiles)
    #expect(try await standard("unlisted.png") == unlisted)
    let answers = library.pageReader(item, snapshot: snapshot, previewFiles: files, assets: .inlineSnapshot)
    await #expect(throws: URLError.self) { try await answers("diagram.png") }
    #expect(SharingProtocol.server(host) { $0.viewReads } == 2)
}

@Test @MainActor func aPublicLinkIsMadeUpdatedAndTakenDown() async throws {
    let host = "sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>1</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: "Home"))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await sharing.look()
    #expect(sharing.state == .off)
    // Looking makes nothing public.
    #expect(SharingProtocol.server(host) { $0.artifacts.count } == 1)

    await createAfterReview(sharing)
    guard case .on(let link) = sharing.state else { Issue.record("no link"); return }
    #expect(link.url.absoluteString == "https://art-2.example.com/")
    #expect(!sharing.isOld)
    #expect(sharing.problem == nil)
    #expect(SharingProtocol.server(host) { $0.artifacts["art_1"]?["info"]["visibility"] } == "local")
    #expect(link.entry == "index.html")
    #expect(SharingProtocol.server(host) {
        OCPublicCopy.Mark($0.artifacts["art_2"]?["files"].object.compactMapValues(\.string) ?? [:])?.intent
    } == nil)
    // The copy names no chat, so it never shows as something a chat made.
    #expect(SharingProtocol.server(host) { $0.artifacts["art_2"]?["info"]["sessionID"] } == .null)

    SharingProtocol.server(host) { $0.artifacts["art_1"] = SharingProtocol.artifact("art_1", ["index.html": "<p>2</p>"]) }
    let later = OCArtifactSharing(library: library, item: item, version: 2)
    await later.look()
    #expect(later.isOld)
    await later.update(try #require(later.state.link))
    #expect(later.state == .on(try #require(try await library.publicCopy(of: item))))
    #expect(!later.isOld)
    #expect(SharingProtocol.server(host) { $0.artifacts.count } == 2)

    await stopAfterReview(later)
    #expect(later.state == .off)
    #expect(SharingProtocol.server(host) { Set($0.artifacts.keys) } == ["art_1"])

    // What the agent changed after the owner looked doesn't go public by itself.
    let seen = OCPublishedSnapshot(SharingProtocol.artifact("art_1", ["index.html": "<p>1</p>"]))
    let unseen = OCArtifactSharing(library: library, item: item, version: 1, seen: seen)
    await createAfterReview(unseen)
    #expect(unseen.state == .off && unseen.problem != nil)
    #expect(SharingProtocol.server(host) { $0.artifacts.count } == 1)

    // Two devices can make a link at the same moment. Updating keeps both, and stopping takes both down.
    await createAfterReview(later)
    SharingProtocol.server(host) {
        $0.artifacts["art_3"] = SharingProtocol.artifact("art_3", $0.artifacts["art_2"]?["files"] ?? .null, isPublic: true)
    }
    let copies = try await library.publicCopies(of: item)
    #expect(copies.map { $0.id } == ["art_2", "art_3"])
    let other = SharingProtocol.server(host) { $0.artifacts["art_3"] }
    SharingProtocol.server(host) { $0.artifacts["art_1"] = SharingProtocol.artifact("art_1", ["index.html": "<p>3</p>"]) }
    await later.look()
    #expect(later.isOld)
    await later.update(try #require(later.state.link))
    #expect(later.problem == nil && !later.isOld)
    #expect(SharingProtocol.server(host) { $0.artifacts["art_3"] } == other)
    await stopAfterReview(later)
    #expect(SharingProtocol.server(host) { Set($0.artifacts.keys) } == ["art_1"])

    // A page that is public itself never says that only its owner can open it.
    let publicPage = SharingProtocol.artifact("art_4", ["index.html": "<p>4</p>"], isPublic: true)
    SharingProtocol.server(host) { $0.artifacts["art_4"] = publicPage }
    let open = try #require(OCArtifactItem(published: publicPage["info"], workspace: "Home"))
    let own = OCArtifactSharing(library: library, item: open, version: 1)
    await own.look()
    #expect(own.state == .own(try #require(URL(string: "https://art-4.example.com/"))))
    try await library.delete(open)

    // Deleting the artifact takes its public page along.
    await createAfterReview(later)
    try await library.delete(item)
    #expect(SharingProtocol.server(host) { $0.artifacts.isEmpty })
}

@Test @MainActor func aFailedPreviewRefreshKeepsSharingTiedToTheOpenFile() async throws {
    let host = "preview-sharing-fixture.invalid", path = "index.html"
    let source = SharingProtocol.artifact("art_1", [path: "<p>1</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: "Home"))
    let seen = OCPublishedSnapshot(source)
    var preview = try await library.previewFile(item, path: path, snapshot: seen, localProvider: true)

    var replacement = SharingProtocol.artifact("art_1", [:])
    replacement["omitted"] = [path: 70_000]
    SharingProtocol.server(host) { $0.artifacts["art_1"] = replacement }
    let fetched = OCPublishedSnapshot(try await library.publishedContent(item)["data"])
    do {
        preview = try await library.previewFile(item, path: path, snapshot: fetched, localProvider: true)
        Issue.record("The replacement should fail to open")
    } catch {}

    #expect(try String(contentsOf: preview.file.url, encoding: .utf8) == "<p>1</p>")
    #expect(preview.snapshot == seen)
    let sharing = OCArtifactSharing(library: library, item: item, version: 1, seen: preview.snapshot)
    await createAfterReview(sharing)
    #expect(sharing.problem?.hasPrefix("This changed after you opened it.") == true)
    #expect(SharingProtocol.server(host) { Set($0.artifacts.keys) } == ["art_1"])
}

@Test @MainActor func stoppingSharingRequiresAValidArtifactList() async throws {
    let host = "stop-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>1</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: "Home"))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await createAfterReview(sharing)
    let link = try #require(try await library.publicCopy(of: item))
    try #require(sharing.state == .on(link))

    let place = SharingProtocol.server(host) { $0.location }
    let invalid: [(OCValue, OCValue?)] = [
        (place, [:]), (place, ["data": "bad"]), (.null, nil),
        (place, ["data": ["bad"]]),
        (place, ["data": [["id": .string(link.id)]]]),
        (place, ["data": [["id": "bad", "visibility": "public"]]]),
        (place, ["data": [["visibility": "local"]]]),
    ]
    for (location, response) in invalid {
        SharingProtocol.server(host) { ($0.location, $0.listResponse) = (location, response) }
        await stopAfterReview(sharing)
        #expect(sharing.state == .unknown && sharing.problem != nil)
        #expect(SharingProtocol.server(host) { $0.artifacts[link.id] != nil })

        SharingProtocol.server(host) { ($0.location, $0.listResponse) = (place, nil) }
        await sharing.look()
        try #require(sharing.state == .on(link))
    }

    await stopAfterReview(sharing)
    #expect(sharing.state == .off)
}

@Test @MainActor func publicSharingNeverUsesAnOmittedFileFromANewerVersion() async throws {
    let host = "omitted-sharing-fixture.invalid", path = "look.css"
    var source = SharingProtocol.artifact("art_1", ["index.html": "<link href=\"look.css\" rel=\"stylesheet\">"])
    source["omitted"] = [path: 70_000]
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let seen = OCPublishedSnapshot(source)
    let seenFiles = OCArtifactPreviewFiles(seen)
    let original = "body { color: blue }" + String(repeating: " ", count: 69_980)
    let replacement = "body { color: pink }" + String(repeating: " ", count: 69_980)
    SharingProtocol.server(host) { $0.viewFiles[path] = Data(original.utf8) }
    var newer = source
    newer["info"]["time"] = ["updated": 200]
    SharingProtocol.server(host) { $0.changesWhileReading = newer }
    await #expect(throws: OCError.self) {
        try await library.createPublicLink(item, version: 1, channelColor: nil, seen: seen, seenFiles: seenFiles)
    }
    #expect(SharingProtocol.server(host) { $0.artifacts["art_2"] } == nil)
    SharingProtocol.server(host) { ($0.artifacts["art_1"], $0.viewReads) = (source, 0) }
    // Without a change in between, a file that the preview never opened doesn't stop sharing.
    let unopened = try await library.publicFiles(item, channelColor: nil, seen: seen, seenFiles: seenFiles)
    #expect(unopened.copy.files[path] == original)
    SharingProtocol.server(host) { $0.viewReads = 0 }

    let preview = try await library.previewFile(item, path: path, snapshot: seen, localProvider: true, previewFiles: seenFiles)
    #expect(try String(contentsOf: preview.file.url, encoding: .utf8) == original)
    SharingProtocol.server(host) { $0.viewFiles[path] = Data(replacement.utf8) }
    try await library.createPublicLink(item, version: 1, channelColor: nil, seen: preview.snapshot, seenFiles: seenFiles)
    #expect(SharingProtocol.server(host) { $0.artifacts["art_2"]?["files"][path].string } == original)
    let panel = OCArtifactSharing(library: library, item: item, version: 1, seen: preview.snapshot, seenFiles: seenFiles)
    await panel.look()
    guard case .on = panel.state else { Issue.record("Missing published link"); return }
    #expect(!panel.isOld)
    #expect(SharingProtocol.server(host) { $0.viewReads } == 1)
}

@Test func renamingAnInlinePublicationDoesNotCountAsNewReaderContent() async throws {
    let host = "rename-sharing-fixture.invalid"
    var source = SharingProtocol.artifact("art_1", ["index.html": "<input type=\"range\">"])
    source["info"]["time"] = ["updated": 100]
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let seen = OCPublishedSnapshot(source)
    source["info"]["time"] = ["updated": 200]
    source["info"]["title"] = "New title"
    SharingProtocol.server(host) { $0.artifacts["art_1"] = source }
    #expect(try await library.publicationChanged(item, since: seen) == false)
    source["files"]["index.html"] = "<input type=\"checkbox\">"
    SharingProtocol.server(host) { $0.artifacts["art_1"] = source }
    #expect(try await library.publicationChanged(item, since: seen))
}

@Test @MainActor func stopSharingRemovesAKnownCopyWithoutAUsableURL() async throws {
    let host = "address-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>1</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await createAfterReview(sharing)
    let link = try #require(try await library.publicCopy(of: item))
    try #require(sharing.state == .on(link))
    SharingProtocol.server(host) {
        guard var copy = $0.artifacts[link.id] else { return }
        copy["info"]["url"] = ""
        $0.artifacts[link.id] = copy
    }
    let reopened = OCArtifactSharing(library: library, item: item, version: 1)
    await reopened.look()
    #expect(reopened.state == .missingAddress && reopened.problem == nil)
    await stopAfterReview(reopened)
    #expect(reopened.state == .off && reopened.problem == nil)
    #expect(SharingProtocol.server(host) { Set($0.artifacts.keys) } == ["art_1"])
}

@Test func aMissingCatalogOrProviderDoesNotConfirmDeletionOfAnExistingArtifact() async throws {
    let host = "delete-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>1</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    SharingProtocol.server(host) { $0.listStatus = 404 }
    await #expect(throws: OCError.self) { try await library.delete(item) }
    #expect(SharingProtocol.server(host) { $0.artifacts["art_1"] } == source)
    SharingProtocol.server(host) { ($0.listStatus, $0.providerMissing) = (200, true) }
    await #expect(throws: OCError.self) { try await library.delete(item) }
    #expect(SharingProtocol.server(host) { $0.artifacts["art_1"] } == source)
    SharingProtocol.server(host) { $0.providerMissing = false }
    try await library.delete(item)
    try await library.delete(item)
    #expect(SharingProtocol.server(host) { $0.artifacts.isEmpty })
}

@MainActor private func createAfterReview(_ sharing: OCArtifactSharing) async {
    await sharing.look()
    await sharing.create()
}

@MainActor private func stopAfterReview(_ sharing: OCArtifactSharing) async {
    if let review = sharing.reviewStop() { await sharing.stop(review) }
}

#if os(macOS)
@Suite(.serialized) @MainActor
struct ShareAudienceHostedTests {
    enum PublicState: CaseIterable { case off, unavailable, legacy, active, missingAddress, stopOnly, closedPending, unknown }
    enum NamedState: CaseIterable { case off, unavailable, active, unknown }

    @Test(arguments: PublicState.allCases, NamedState.allCases)
    func actionsMatchBothSharingStates(publicState: PublicState, namedState: NamedState) async throws {
        let fixture = try namedSharingFixture("audience-\(publicState)-\(namedState)")
        let copy = try OCPublicCopy(title: "Plan", entry: "index.html", files: ["index.html": "<p>Plan</p>"])
        let installsCopy = [PublicState.legacy, .active, .missingAddress, .stopOnly, .closedPending].contains(publicState)
        SharingProtocol.server(fixture.host) {
            $0.publicProviderAvailable = publicState != .unavailable
            if publicState == .unknown { $0.listStatus = 503 }
            if installsCopy {
                var publication: OCValue? = SharingProtocol.artifact(
                    "art_2", .object(copy.marked(of: "art_1", version: nil).mapValues(OCValue.string)), isPublic: true
                )
                switch publicState {
                case .missingAddress: publication?["info"]["url"] = .null
                case .active, .stopOnly, .closedPending:
                    SharingProtocol.makeGuarded(&publication)
                    $0.settings = switch publicState {
                    case .active: ["state": "active", "allowComments": false]
                    case .stopOnly: ["state": "stopOnly", "allowComments": false, "generation": .string(publicSwitchGeneration)]
                    default: ["state": "closed", "allowComments": false]
                    }
                default: break
                }
                $0.artifacts["art_2"] = publication
            }
            $0.namedAvailable = namedState != .unavailable
            if namedState == .active { $0.namedShare = namedShare() }
            if namedState == .unknown { $0.namedReadStatus = 503 }
        }
        let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil, seen: fixture.sharing.seen)
        try await withPanel(sharing, named: fixture.sharing) { find in
            try #require(await namedLatencyWait(timeout: .seconds(6)) {
                sharing.state != .looking && fixture.sharing.state != .looking && find("Share") != nil
            })
            #expect((find("Specific people") != nil) == (namedState == .off && [.off, .unavailable].contains(publicState)))
            #expect((find("Anyone with the link") != nil) == (namedState == .off && publicState == .off))
            #expect((find("Create public link") != nil) == (namedState == .unavailable && publicState == .off))
            #expect((find("Try again") != nil) == (namedState == .unknown || publicState == .unknown
                                                 || (namedState == .active && installsCopy)))
            #expect((find("Stop sharing") != nil) == (namedState == .active || (installsCopy && publicState != .closedPending && namedState != .unknown)))
            #expect((find("Retry cleanup") != nil) == (publicState == .closedPending && [.off, .unavailable].contains(namedState)))
        }
    }

    @Test(arguments: [false, true])
    func privateFailureKeepsThePublicChoiceWhenAvailable(publicAvailable: Bool) async throws {
        let fixture = try namedSharingFixture("audience-failed-private-\(publicAvailable)")
        let reason = "This page uses files or interactions that can’t be shared with specific people yet."
        SharingProtocol.server(fixture.host) {
            ($0.namedAvailable, $0.namedPublishProblem, $0.publicProviderAvailable) = (true, reason, publicAvailable)
        }
        let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil, seen: fixture.sharing.seen)
        try await withPanel(sharing, named: fixture.sharing) { find in
            try #require(await namedLatencyWait(timeout: .seconds(6)) {
                sharing.state == (publicAvailable ? .off : .unavailable) && fixture.sharing.state.isOff
            })
            let people = try #require(find("Specific people"))
            #expect(people.accessibilityPerformPress?() == true)
            try #require(await namedLatencyWait { fixture.sharing.problem == reason && find(reason) != nil })
            #expect((find("You can still choose Anyone with the link.") != nil) == publicAvailable)
            guard publicAvailable else {
                #expect(find("Anyone with the link") == nil)
                return
            }
            let anyone = try #require(find("Anyone with the link"))
            #expect(anyone.accessibilityPerformPress?() == true)
            try #require(await namedLatencyWait { sharing.state.link != nil })
            #expect(fixture.sharing.state.share == nil)
            #expect(find(reason) == nil)
            #expect(SharingProtocol.server(fixture.host) {
                ($0.writes == ["create"]) && ($0.namedRequests.filter { $0["method"] == "publishNamedLink" }.count == 1)
            })
        }
    }

    @Test func publicFallbackStillExplainsIfThePageChangedBeforePublishing() async throws {
        let fixture = try namedSharingFixture("audience-fallback-changed")
        let reason = "This page cannot be shared with specific people."
        let changed = "This changed after you opened it. Nothing new was made public. Close this panel, look at the new version, and share it then."
        SharingProtocol.server(fixture.host) { ($0.namedAvailable, $0.namedPublishProblem) = (true, reason) }
        let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil, seen: fixture.sharing.seen)
        try await withPanel(sharing, named: fixture.sharing) { find in
            try #require(await namedLatencyWait { find("Specific people") != nil })
            let specific = try #require(find("Specific people"))
            #expect(specific.accessibilityPerformPress?() == true)
            try #require(await namedLatencyWait { fixture.sharing.problem == reason })
            SharingProtocol.server(fixture.host) { $0.artifacts["art_1"]?["files"]["index.html"] = "<p>Changed</p>" }
            let anyone = try #require(find("Anyone with the link"))
            #expect(anyone.accessibilityPerformPress?() == true)
            try #require(await namedLatencyWait { sharing.problem == changed && find(changed) != nil })
            #expect(SharingProtocol.server(fixture.host) { $0.writes.isEmpty })
        }
    }

    @Test(arguments: ["namedLinkState", "providers"])
    func firstChoicesWaitUntilBothAudiencesAreKnown(held: String) async throws {
        let fixture = try namedSharingFixture("audience-loading-\(held)")
        let timing = ShareTiming(holding: [held])
        SharingProtocol.server(fixture.host) { ($0.namedAvailable, $0.timing) = (true, timing) }
        defer { timing.release(held) }
        let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil, seen: fixture.sharing.seen)
        try await withPanel(sharing, named: fixture.sharing) { find in
            try #require(await namedLatencyWait {
                timing.events.contains(held) && (sharing.state == .off || fixture.sharing.state.isOff)
            })
            #expect(find("Specific people") == nil)
            #expect(find("Anyone with the link") == nil)
            #expect(find("Create public link") == nil)
            timing.release(held)
            try #require(await namedLatencyWait { find("Specific people") != nil && find("Anyone with the link") != nil })
        }
    }
    @Test func publicCreationDoesNotOpenASecondAudienceWhenPrivateAccessChanged() async throws {
        let fixture = try namedSharingFixture("audience-stale-private")
        SharingProtocol.server(fixture.host) { $0.namedAvailable = true }
        let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil, seen: fixture.sharing.seen)
        try await withPanel(sharing, named: fixture.sharing) { find in
            try #require(await namedLatencyWait { find("Anyone with the link") != nil })
            let anyone = try #require(find("Anyone with the link"))
            let timing = ShareTiming(holding: ["providers"])
            SharingProtocol.server(fixture.host) { $0.timing = timing }
            defer { timing.release("providers") }
            #expect(anyone.accessibilityPerformPress?() == true)
            try #require(await namedLatencyWait { timing.events.contains("providers") })
            SharingProtocol.server(fixture.host) { $0.namedShare = namedShare() }
            timing.release("providers")
            try #require(await namedLatencyWait { fixture.sharing.state.share != nil && !sharing.working })
            #expect(sharing.state == .off)
            #expect(SharingProtocol.server(fixture.host) { $0.writes.isEmpty })
            #expect(find("Stop sharing") != nil)
        }
    }

    @Test func twoRapidAudienceTapsOnlyStartTheFirstCreation() async throws {
        let fixture = try namedSharingFixture("audience-two-taps")
        SharingProtocol.server(fixture.host) { $0.namedAvailable = true }
        let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil, seen: fixture.sharing.seen)
        try await withPanel(sharing, named: fixture.sharing) { find in
            try #require(await namedLatencyWait { find("Anyone with the link") != nil })
            let specific = try #require(find("Specific people"))
            let anyone = try #require(find("Anyone with the link"))
            #expect(specific.accessibilityPerformPress?() == true)
            _ = anyone.accessibilityPerformPress?()
            try #require(await namedLatencyWait { fixture.sharing.state.share != nil && !fixture.sharing.working })
            #expect(sharing.state == .off)
            #expect(SharingProtocol.server(fixture.host) { $0.writes.isEmpty })
        }
    }
    @Test func anAlreadyPublishedArtifactKeepsItsOwnLink() async throws {
        let fixture = try namedSharingFixture("audience-own")
        SharingProtocol.server(fixture.host) {
            $0.artifacts["art_1"] = SharingProtocol.artifact("art_1", ["index.html": "<p>Plan</p>"], isPublic: true)
        }
        let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil, seen: fixture.sharing.seen)
        try await withPanel(sharing, named: fixture.sharing) { find in
            try #require(await namedLatencyWait { find("Send link") != nil })
            #expect(find("Anyone with the link") == nil)
            #expect(find("Specific people") == nil)
            #expect(find("Create public link") == nil)
            #expect(find("Stop sharing") == nil)
        }
    }
    private func withPanel(_ sharing: OCArtifactSharing, named: OCNamedArtifactSharing,
                           check: @MainActor (@MainActor (String) -> AnyObject?) async throws -> Void) async rethrows {
        _ = NSApplication.shared
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let size = CGSize(width: 390, height: 560)
        let host = NSHostingView(rootView: OCSharePanel(sharing: sharing, file: URL(fileURLWithPath: "/fixture/index.html"),
                                                      namedModel: named).frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        func find(_ target: String, in value: Any) -> AnyObject? {
            let element = value as AnyObject
            if element.accessibilityLabel?() == target { return element }
            let selector = NSSelectorFromString("accessibilityValue")
            if element.accessibilityRole?()?.rawValue == "AXStaticText",
               let object = element as? NSObject, object.responds(to: selector),
               object.perform(selector)?.takeUnretainedValue() as? String == target { return element }
            for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                if let match = find(target, in: child) { return match }
            }
            return nil
        }
        try await check { text in
            // Other hosted suites can turn AX off while this test awaits a server reply.
            _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
            host.layoutSubtreeIfNeeded()
            return find(text, in: window)
        }
    }
}
#endif

@Test @MainActor func anOldServerKeepsPublicSharingWithoutNamedControls() async throws {
    let fixture = try namedSharingFixture("old-named")
    await fixture.sharing.look()
    #expect(fixture.sharing.state == .unavailable)
    #expect(SharingProtocol.server(fixture.host) { $0.namedRequests.map { $0["method"] } } == ["namedLinkCapabilities"])

    let publicSharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil)
    await createAfterReview(publicSharing)
    #expect(publicSharing.state.link != nil)
}

@Test @MainActor func aNamedCapableServerDoesNotReplacePublicSharingForAPhoto() async throws {
    let host = "photo-named-sharing-fixture.invalid"
    var source = SharingProtocol.artifact("art_1", [:])
    source["info"]["entry"] = "photo.png"
    source["omitted"] = ["photo.png": 3]
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let seen = OCPublishedSnapshot(source)
    SharingProtocol.server(host) {
        $0.namedAvailable = true
        $0.viewFiles["photo.png"] = Data([1, 2, 3])
    }
    let named = OCNamedArtifactSharing(library: library, item: item, seen: seen)
    await named.look()
    #expect(named.state.isOff)
    #expect(!named.canPublish)
    let publicSharing = OCArtifactSharing(library: library, item: item, version: nil, seen: seen)
    await createAfterReview(publicSharing)
    #expect(publicSharing.state.link != nil)
    #expect(SharingProtocol.server(host) { $0.artifacts["art_2"]?["files"]["index.html"].string }?
        .contains("data:image/png;base64,AQID") == true)
}

@Test @MainActor func namedPublishSendsOnlyTheScopedDigestOfRawReviewedBytes() async throws {
    let fixture = try namedSharingFixture("raw-named")
    SharingProtocol.server(fixture.host) { server in
        server.namedAvailable = true
        // The same inline input would be filtered and rewritten for a public copy.
        server.artifacts["art_1"]?["files"]["unused.txt"] = "untouched"
    }
    let current = try #require(SharingProtocol.server(fixture.host) { $0.artifacts["art_1"] })
    let sharing = OCNamedArtifactSharing(library: fixture.library, item: fixture.item, seen: OCPublishedSnapshot(current))
    await sharing.look()
    #expect(sharing.state == .off(stoppedVersion: nil))
    let off = try #require(sharing.review())
    await sharing.create(on: off)
    let sent = try #require(SharingProtocol.server(fixture.host) {
        $0.namedRequests.first { $0["method"] == "publishNamedLink" }
    })
    #expect(sent["directory"] == "/Projects/home")
    #expect(sent["input"] == [
        "artifactID": "art_1", "sourceUpdatedAt": 123,
        "sourceDigest": .string(OCPublicCopy.bundleDigest(entry: "index.html", files: [
            "index.html": Data("<p>Plan</p>".utf8), "unused.txt": Data("untouched".utf8),
        ])),
    ])
    #expect(sharing.state.share?.allowComments == false)
    #expect(sharing.state.share?.url.absoluteString == "https://share.example.com/private")
}

@Test(arguments: [true, false])
@MainActor func namedPublishNumbersOnlyTheExactDisplayedMakeArchive(archiveMatches: Bool) async throws {
    let fixture = try namedSharingFixture("numbered-named-\(archiveMatches)")
    SharingProtocol.server(fixture.host) {
        $0.namedAvailable = true
        $0.artifacts["art_1"]?["files"]["other.html"] = "<p>Also in the bundle</p>"
    }
    let current = try #require(SharingProtocol.server(fixture.host) { $0.artifacts["art_1"] })
    let archive = try #require(OCMockupReview.Archive(
        ["found": true, "artifactID": "art_1", "revision": 7,
         "files": ["index.html": "<p>Plan</p>", "other.html": archiveMatches ? "<p>Also in the bundle</p>" : "<p>Older</p>"]],
        artifact: "art_1", version: 7
    ))
    let preview = OCNamedArtifactSharing.PreviewVersion(number: 7, entry: "index.html", archive: archive)
    let sharing = OCNamedArtifactSharing(library: fixture.library, item: fixture.item,
                                         seen: OCPublishedSnapshot(current), previewVersion: preview)
    await sharing.look()
    await sharing.create(on: try #require(sharing.review()))
    let published = try #require(SharingProtocol.server(fixture.host) {
        $0.namedRequests.first { $0["method"] == "publishNamedLink" }
    })
    #expect(published["input"]["sourceVersion"] == (archiveMatches ? 7 : .null))
    #expect(sharing.state.share != nil)
}

@Test @MainActor func aNamedLinkIsNotExposedWhenTheServerCannotVerifyItOnReconnect() async throws {
    let fixture = try namedSharingFixture("verify-named")
    SharingProtocol.server(fixture.host) { ($0.namedAvailable, $0.namedShare) = (true, namedShare()) }
    await fixture.sharing.look()
    let review = try #require(fixture.sharing.review())
    SharingProtocol.server(fixture.host) { $0.namedReadStatus = 503 }
    #expect(await fixture.sharing.verifiedURL(on: review) == nil)
    #expect(fixture.sharing.state.share == nil)

    SharingProtocol.server(fixture.host) {
        $0.namedReadStatus = 200
        $0.namedShare = namedShare(version: "v2", url: "https://share.example.com/replacement")
    }
    await fixture.sharing.look()
    #expect(await fixture.sharing.verifiedURL(on: review) == nil)
    #expect(fixture.sharing.state.share?.version == "v2")
}

@Test @MainActor func aLostNamedMutationIsReadBackAndNeverReplayedForAReplacementRecipient() async throws {
    let fixture = try namedSharingFixture("retry-named")
    SharingProtocol.server(fixture.host) {
        ($0.namedAvailable, $0.namedShare, $0.namedLoseReply) = (true, namedShare(), true)
    }
    await fixture.sharing.look()
    let original = try #require(fixture.sharing.review())
    let recipient = try #require(fixture.sharing.state.share?.recipients.first)
    await fixture.sharing.change(.role(recipient, .comment), on: original)
    #expect(fixture.sharing.state.share?.recipients.first?.role == .comment)
    SharingProtocol.server(fixture.host) {
        $0.namedShare = namedShare(version: "v3", scope: "replacement-recipient")
    }
    await fixture.sharing.change(.role(recipient, .comment), on: original)
    let current = try #require(fixture.sharing.review())
    await fixture.sharing.change(.remove(recipient), on: current)
    let writes = SharingProtocol.server(fixture.host) { $0.namedRequests.filter { $0["method"] == "manageNamedLink" } }
    #expect(writes.map { $0["input"] } == [[
        "artifactID": "art_1", "expectedVersion": "v1", "operation": "role", "email": "sam@example.com",
        "scope": "recipient-1", "role": "comment",
    ]])
    #expect(fixture.sharing.state.share?.recipients.first?.scope == "replacement-recipient")
}

@MainActor private func namedSharingFixture(_ name: String) throws -> (
    host: String, library: OCArtifactLibrary, item: OCArtifactItem, sharing: OCNamedArtifactSharing
) {
    let host = name + "-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Plan</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    return (host, library, item, OCNamedArtifactSharing(library: library, item: item, seen: OCPublishedSnapshot(source)))
}

private final class NamedLatencyTrace: Sendable {
    private struct State {
        var held = true
        var callbacks: [@Sendable () -> Void] = []
        var requests: [String] = []
    }
    private let state = Mutex(State())
    var requests: [String] { state.withLock { $0.requests } }

    func receive(_ name: String, reply: @escaping @Sendable () -> Void) {
        let deferred = state.withLock {
            $0.requests.append(name)
            guard $0.held, name == "comments" else { return false }
            $0.callbacks.append(reply)
            return true
        }
        if !deferred { reply() }
    }

    func release() {
        let callbacks = state.withLock {
            $0.held = false
            let callbacks = $0.callbacks
            $0.callbacks.removeAll()
            return callbacks
        }
        for reply in callbacks { reply() }
    }
}

@MainActor private func namedLatencyFixture(_ name: String) async throws -> (
    host: String, sharing: OCNamedArtifactSharing, review: OCNamedArtifactSharing.Review, trace: NamedLatencyTrace
) {
    let fixture = try namedSharingFixture("latency-" + name)
    SharingProtocol.server(fixture.host) {
        ($0.namedAvailable, $0.namedShare, $0.namedStopVersion) = (true, namedShare(), "closed-v3")
    }
    await fixture.sharing.look()
    let review = try #require(fixture.sharing.review())
    let trace = NamedLatencyTrace()
    SharingProtocol.server(fixture.host) { $0.namedLatency = trace }
    return (fixture.host, fixture.sharing, review, trace)
}

@MainActor private func namedLatencyWait(timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    repeat {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(5))
    } while ContinuousClock.now < deadline
    return false
}

@Test @MainActor func namedLatencyAnAffirmativeCommentsSaveNeedsOnlyItsCASWrite() async throws {
    let (host, sharing, review, trace) = try await namedLatencyFixture("one-write")
    defer { trace.release() }
    let clock = ContinuousClock(), start = clock.now
    let save = Task { await sharing.change(.comments(true), on: review) }
    try #require(await namedLatencyWait { trace.requests.contains("comments") })
    #expect(sharing.state.share?.allowComments == false)
    try await Task.sleep(for: .milliseconds(180))
    let reply = clock.now
    trace.release()
    await save.value
    print("NAMED-SHARE-LAB held-to-reply=\(start.duration(to: reply)) reply-to-settled=\(reply.duration(to: clock.now)) total=\(start.duration(to: clock.now)) requests=\(trace.requests)")
    #expect(trace.requests == ["comments"])
    #expect(sharing.state.share?.allowComments == true)
    #expect(sharing.state.share?.recipients.first?.role == .view)
    #expect(sharing.state.share?.version == "v2")
    #expect(SharingProtocol.server(host) { $0.namedRequests.last?["input"]["expectedVersion"] } == "v1")
}

@Test(arguments: [false, true])
@MainActor func namedLatencySerializesRapidCommentsUsingTheLastCASReceipt(last: Bool) async throws {
    let (host, sharing, review, trace) = try await namedLatencyFixture("rapid-\(last)")
    defer { trace.release() }
    let first = Task { await sharing.change(.comments(true), on: review) }
    try #require(await namedLatencyWait { trace.requests.contains("comments") })
    var requests = 1
    let second = Task { requests += 1; await sharing.change(.comments(false), on: review) }
    try #require(await namedLatencyWait { requests == 2 })
    let third: Task<Void, Never>? = last ? Task { requests += 1; await sharing.change(.comments(true), on: review) } : nil
    if last { try #require(await namedLatencyWait { requests == 3 }) }
    #expect(trace.requests.filter { $0 == "comments" }.count == 1)
    trace.release()
    await first.value
    await second.value
    await third?.value
    let versions = SharingProtocol.server(host) {
        $0.namedRequests.filter { $0["input"]["operation"] == "comments" }.map { $0["input"]["expectedVersion"] }
    }
    #expect(versions == (last ? ["v1"] : ["v1", "v2"]))
    #expect(sharing.state.share?.allowComments == last)
}

@Test @MainActor func namedLatencyStopWaitsForTheSameLinksCommentsReceipt() async throws {
    let (host, sharing, review, trace) = try await namedLatencyFixture("stop-race")
    defer { trace.release() }
    let save = Task { await sharing.change(.comments(true), on: review) }
    try #require(await namedLatencyWait { trace.requests.contains("comments") })
    var requested = false
    let stop = Task { requested = true; await sharing.change(.stop, on: review) }
    try #require(await namedLatencyWait { requested })
    #expect(sharing.state.share != nil)
    #expect(!trace.requests.contains("stop"))
    trace.release()
    await save.value
    await stop.value
    #expect(SharingProtocol.server(host) { $0.stopCalls } == ["named stop v2"])
    #expect(sharing.state == .off(stoppedVersion: "closed-v3"))
}

@Test @MainActor func namedLatencyReopeningDoesNotReadThroughAPendingCommentsSave() async throws {
    let (_, sharing, review, trace) = try await namedLatencyFixture("reopen")
    defer { trace.release() }
    let save = Task { await sharing.change(.comments(true), on: review) }
    try #require(await namedLatencyWait { trace.requests.contains("comments") })
    let before = trace.requests
    await sharing.look()
    #expect(sharing.state.share?.allowComments == false)
    #expect(trace.requests == before)
    trace.release()
    await save.value
    #expect(sharing.state.share?.allowComments == true)
}

@Test(arguments: [false, true])
@MainActor func namedLatencyLostCommentsReplyIsReadBackOnceAndNeverReplayed(canRead: Bool) async throws {
    let (host, sharing, review, trace) = try await namedLatencyFixture("lost-\(canRead)")
    SharingProtocol.server(host) {
        $0.namedLoseReply = true
        $0.namedReadStatus = canRead ? 200 : 503
    }
    let save = try #require(sharing.requestComments(true, on: review))
    #expect(sharing.pendingComments == true)
    #expect(sharing.state.share?.allowComments == false)
    trace.release()
    let acknowledged = await save.value
    #expect(!acknowledged)
    #expect(trace.requests == ["comments", "namedLinkState"])
    #expect(sharing.pendingComments == nil)
    #expect(sharing.state.share?.allowComments == canRead)
    #expect(sharing.commentsUnverified == !canRead)
    #expect(sharing.problem == "Unbound couldn’t turn on comments.")
}

@Test @MainActor func namedLatencyAQueuedStopNeverRetargetsAfterALostCAS() async throws {
    let (host, sharing, review, trace) = try await namedLatencyFixture("replaced")
    defer { trace.release() }
    let save = try #require(sharing.requestComments(true, on: review))
    try #require(await namedLatencyWait { trace.requests == ["comments"] })
    let stop = Task { await sharing.change(.stop, on: review) }
    try #require(await namedLatencyWait { sharing.turningOffLink })
    SharingProtocol.server(host) {
        $0.namedShare = namedShare(version: "different")
        $0.namedShare?["release"] = "different"
    }
    trace.release()
    _ = await save.value
    await stop.value
    #expect(!trace.requests.contains("stop"))
    #expect(sharing.state.share?.release == "different")
    #expect(sharing.problem != nil)
}

#if os(macOS)
@Suite(.serialized) @MainActor
struct NamedLatencyHostedTests {
    @Test(arguments: [300, 480])
    func namedLatencyRendersBeforeConfirmation(width: Int) async throws {
        let fixture = try namedSharingFixture("latency-hosted-\(width)")
        SharingProtocol.server(fixture.host) {
            ($0.namedAvailable, $0.namedShare) = (true, namedShare())
            $0.namedShare?["allowComments"] = true
        }
        let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil, seen: fixture.sharing.seen)
        _ = NSApplication.shared
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let host = NSHostingView(rootView: OCSharePanel(sharing: sharing, file: URL(fileURLWithPath: "/fixture/index.html"),
                                                      namedModel: fixture.sharing).frame(width: CGFloat(width), height: 560))
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: CGFloat(width), height: 560),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        func value(_ element: AnyObject) -> AnyObject? {
            let selector = NSSelectorFromString("accessibilityValue")
            guard let object = element as? NSObject, object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }
        func node(_ view: Any, matching matches: (AnyObject) -> Bool) -> AnyObject? {
            let element = view as AnyObject
            if matches(element) { return element }
            for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                if let found = node(child, matching: matches) { return found }
            }
            return nil
        }
        func displayed() -> Bool? {
            host.layoutSubtreeIfNeeded()
            let toggle = node(window) { $0.accessibilityRole?()?.rawValue == "AXCheckBox" }
            return toggle.flatMap { (value($0) as? NSNumber)?.boolValue }
        }
        try #require(await namedLatencyWait { displayed() == true })
        let trace = NamedLatencyTrace()
        SharingProtocol.server(fixture.host) { $0.namedLatency = trace }
        defer { trace.release() }
        let binding = OCSharePanel.namedCommentsToggle(for: fixture.sharing, confirmed: true)
        let clock = ContinuousClock(), tap = clock.now
        binding.wrappedValue = false
        #expect(!binding.wrappedValue)
        try #require(await namedLatencyWait { displayed() == false && trace.requests.contains("comments") })
        let render = clock.now
        #expect(fixture.sharing.state.share?.allowComments == true)
        #expect(node(window) { $0.accessibilityLabel?() == "Turning off…" || value($0) as? String == "Turning off…" } != nil)
        #expect(node(window) { $0.accessibilityLabel?() == "Send link" } != nil)
        trace.release()
        try #require(await namedLatencyWait { fixture.sharing.state.share?.allowComments == false })
        print("NAMED-SHARE-HOSTED width=\(width) binding-to-render=\(tap.duration(to: render)) requests=\(trace.requests)")
    }
}
#endif

@Test func namedInviteValidationMatchesTheDedicatedSeatPolicy() {
    #expect(OCNamedInviteDraft.canonicalEmail(" \tSam+Trail@Example.COM\n") == "sam+trail@example.com")
    #expect(OCNamedInviteDraft.canonicalEmail("s'a_m@some-site.example.org") == "s'a_m@some-site.example.org")
    #expect(OCNamedInviteDraft.canonicalEmail("\u{FEFF}name@example.com\u{00A0}") == "name@example.com")
    let boundary = String(repeating: "a", count: 64) + "@" +
        [63, 63, 61].map { String(repeating: "b", count: $0) }.joined(separator: ".")
    #expect(boundary.utf8.count == 254)
    #expect(OCNamedInviteDraft.canonicalEmail(boundary) == boundary)
    for address in ["alex@", "a..b@example.com", ".a@example.com", "a.@example.com", "a@localhost",
                    "a@-site.com", "a@site-.com", "a@x..com", "a@x.invalid", "a@x.com@other.com", "é@x.test",
                    "\u{0085}a@x.test", boundary + "b",
                    "a@" + String(repeating: "a", count: 64) + ".com",
                    String(repeating: "a", count: 65) + "@example.com"] {
        #expect(OCNamedInviteDraft.canonicalEmail(address) == nil, "Accepted \(address)")
    }
}

@Test @MainActor func namedInviteReturnAndAddPersonShareOneDefaultViewRequest() async throws {
    let (host, sharing, draft) = try await inviteFixture("double-submit")
    draft.email = "  ALEX+walk@Example.COM "
    async let fromReturn = draft.submit(using: sharing)
    async let fromButton = draft.submit(using: sharing)
    let added = await [fromReturn, fromButton].compactMap { $0 }
    #expect(added.count == 1)
    #expect(added.first?.email == "alex+walk@example.com")
    #expect(added.first?.role == .view)
    #expect(added.first?.state == .pending)
    #expect(inviteRequests(host) == [[
        "artifactID": "art_1", "expectedVersion": "v1", "operation": "invite",
        "email": "alex+walk@example.com", "role": "view",
    ]])
}

@Test @MainActor func namedInviteRejectsInvalidAndAlreadyPendingAddressesBeforeWriting() async throws {
    let (host, sharing, draft) = try await inviteFixture("invalid-duplicate")
    draft.email = "alex@domain.invalid"
    #expect(await draft.submit(using: sharing) == nil)
    #expect(draft.problem == "Enter a valid email address, like alex@example.com.")
    #expect(draft.email == "alex@domain.invalid")
    draft.email = " SAM@EXAMPLE.COM "
    #expect(draft.problem == nil)
    #expect(await draft.submit(using: sharing) == nil)
    #expect(draft.problem == "This person already has access.")
    #expect(inviteRequests(host).isEmpty)
}

@Test @MainActor func namedInviteAtFortyCannotSubmit() async throws {
    let (host, sharing, _) = try await inviteFixture("limit")
    SharingProtocol.server(host) { $0.namedShare?["recipients"] = namedInviteFortyRecipients() }
    await sharing.look()
    let link = try #require(sharing.state.share)
    let draft = OCNamedInviteDraft(link: link)
    draft.email = "alex@example.com"
    #expect(draft.isFull(link))
    #expect(await draft.submit(using: sharing) == nil)
    #expect(inviteRequests(host).isEmpty)
}

private let namedInviteAccountCapMessage =
    "You’ve reached the 40-person limit across all artifacts. Removing someone ends their access, but doesn’t free a place right now."

private func namedInviteFortyRecipients() -> OCValue {
    .array((1...40).map { index in
        ["email": .string("guest\(index)@example.com"), "scope": .string("recipient-\(index)"),
         "role": "view", "state": "active"]
    })
}

@Test @MainActor func namedInvitePreservesTheAuthorityAccountCapMessageBelowTheLocalLimit() async throws {
    let (host, sharing, draft) = try await inviteFixture("authority-limit")
    SharingProtocol.server(host) { $0.namedInviteProblem = namedInviteAccountCapMessage }
    #expect(!draft.isFull(sharing.state.share))
    draft.email = "Alex@Example.com"
    #expect(await draft.submit(using: sharing) == nil)
    #expect(sharing.problem == namedInviteAccountCapMessage)
    #expect(draft.problem == namedInviteAccountCapMessage)
    #expect(draft.email == "Alex@Example.com")
    #expect(inviteRequests(host).map { $0["email"] } == ["alex@example.com"])
}

@Test @MainActor func namedInviteKeepsTheTextAndRetriesOnlyAfterAnotherExplicitSubmit() async throws {
    let (host, sharing, draft) = try await inviteFixture("failure")
    SharingProtocol.server(host) { $0.namedInviteProblem = "Couldn’t add this person. Try again." }
    draft.email = "  Alex@Example.com  "
    #expect(await draft.submit(using: sharing) == nil)
    #expect(draft.email == "  Alex@Example.com  ")
    #expect(draft.problem == "Couldn’t add this person. Try again.")
    #expect(inviteRequests(host).count == 1)

    SharingProtocol.server(host) { $0.namedInviteProblem = nil }
    #expect(inviteRequests(host).count == 1)
    #expect(await draft.submit(using: sharing)?.email == "alex@example.com")
    #expect(inviteRequests(host).count == 2)
}

@Test @MainActor func namedInviteDoesNotAcceptMoreAccessThanTheOwnerApproved() async throws {
    let (host, sharing, draft) = try await inviteFixture("wrong-role")
    SharingProtocol.server(host) { $0.namedInviteRole = "comment" }
    draft.email = "alex@example.com"
    #expect(await draft.submit(using: sharing) == nil)
    #expect(draft.email == "alex@example.com")
    #expect(draft.problem != nil)
    #expect(await draft.submit(using: sharing) == nil)
    #expect(inviteRequests(host).map { $0["role"] } == ["view"])
}

@Test(arguments: [false, true])
@MainActor func namedInviteStaleReviewNeverWritesOrRetargetsTheDraft(replacement: Bool) async throws {
    let (host, sharing, draft) = try await inviteFixture("stale-\(replacement)")
    SharingProtocol.server(host) {
        $0.namedShare?["version"] = "v2"
        if replacement {
            $0.namedShare?["id"] = "different-link"
            $0.namedShare?["release"] = "different-release"
        }
    }
    draft.email = "alex@example.com"
    #expect(await draft.submit(using: sharing) == nil)
    #expect(draft.email == "alex@example.com")
    #expect(draft.problem != nil)
    #expect(inviteRequests(host).isEmpty)

    let retry = await draft.submit(using: sharing)
    if replacement {
        #expect(retry == nil)
        #expect(inviteRequests(host).isEmpty)
    } else {
        #expect(retry?.email == "alex@example.com")
        #expect(inviteRequests(host).map { $0["expectedVersion"] } == ["v2"])
    }
}

@Test @MainActor func namedInviteReadsBackALostReplyWithoutSubmittingTheRecipientAgain() async throws {
    let (host, sharing, draft) = try await inviteFixture("lost-reply")
    SharingProtocol.server(host) {
        $0.namedInviteReadFailureAfterGrant = true
        $0.namedLoseReply = true
    }
    draft.email = "Alex@Example.com"
    #expect(await draft.submit(using: sharing) == nil)
    #expect(draft.email == "Alex@Example.com")
    #expect(inviteRequests(host).count == 1)
    SharingProtocol.server(host) { $0.namedReadStatus = 200 }
    #expect(await draft.submit(using: sharing)?.email == "alex@example.com")
    #expect(inviteRequests(host).count == 1)
}

@MainActor private func inviteFixture(_ name: String) async throws -> (String, OCNamedArtifactSharing, OCNamedInviteDraft) {
    let (host, _, _, sharing) = try namedSharingFixture("invite-" + name)
    SharingProtocol.server(host) { ($0.namedAvailable, $0.namedShare) = (true, namedShare()) }
    await sharing.look()
    return (host, sharing, OCNamedInviteDraft(link: try #require(sharing.state.share)))
}

private func inviteRequests(_ host: String) -> [OCValue] {
    SharingProtocol.server(host) {
        $0.namedRequests.map { $0["input"] }.filter { $0["operation"] == "invite" }
    }
}

#if os(macOS)
@Test(arguments: [300, 480], ["available", "local", "authority"])
@MainActor func namedInviteKeepsTheEmailAndCancelAccessibleAtBothWidths(width: Int, limit: String) async throws {
    let fixture = try namedSharingFixture("invite-layout-\(width)-\(limit)")
    SharingProtocol.server(fixture.host) {
        ($0.namedAvailable, $0.namedShare) = (true, namedShare())
        if limit == "local" { $0.namedShare?["recipients"] = namedInviteFortyRecipients() }
        if limit == "authority" { $0.namedInviteProblem = namedInviteAccountCapMessage }
    }
    let sharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil,
                                    seen: fixture.sharing.seen)
    _ = NSApplication.shared
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
    let panel: AnyView
    let authorityDraft: OCNamedInviteDraft?
    if limit == "authority" {
        await fixture.sharing.look()
        let draft = OCNamedInviteDraft(link: try #require(fixture.sharing.state.share))
        authorityDraft = draft
        panel = AnyView(OCAddPersonDialog(draft: draft, sharing: fixture.sharing, canInvite: true,
                                         cancel: {}, added: { _ in Issue.record("The authority declined this invite.") }))
    } else {
        authorityDraft = nil
        panel = AnyView(OCSharePanel(sharing: sharing, file: URL(fileURLWithPath: "/fixture/index.html")))
    }
    let size = CGSize(width: CGFloat(width), height: 560)
    let host = NSHostingView(rootView: panel.frame(width: size.width, height: size.height))
    let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -6_000, y: 0), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    window.orderFrontRegardless() // The fixture stays offscreen and never becomes the key window.
    defer { window.close() }

    func node(_ value: Any, matching target: String, text: Bool = false) -> AnyObject? {
        let element = value as AnyObject
        if text {
            if element.accessibilityLabel?() == target { return element }
            let selector = NSSelectorFromString("accessibilityValue")
            if let object = element as? NSObject, object.responds(to: selector),
               object.perform(selector)?.takeUnretainedValue() as? String == target { return element }
        } else if element.accessibilityIdentifier?() == target { return element }
        for child in (element.accessibilityChildren?() ?? nil) ?? [] {
            if let found = node(child, matching: target, text: text) { return found }
        }
        return nil
    }
    func waitFor(_ target: String, text: Bool = false) async throws -> AnyObject? {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            host.layoutSubtreeIfNeeded()
            if let found = node(window, matching: target, text: text) { return found }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        return nil
    }
    if authorityDraft == nil {
        let add = try #require(await waitFor("artifacts.share.add-person"))
        try #require(add.accessibilityPerformPress?() == true)
    }
    let email = try #require(await waitFor("artifacts.share.invite.email"))
    let cancel = try #require(await waitFor("artifacts.share.invite.cancel"))
    #expect(email.accessibilityRole?() == .textField)
    let emailLabel = email.accessibilityLabel?()
    #expect(emailLabel == "Email address")
    #expect(node(window, matching: "artifacts.share.add-person") == nil)
    let bounds = window.contentRect(forFrameRect: window.frame)
    #expect(bounds.insetBy(dx: -1, dy: -1).contains(try #require(email.accessibilityFrame?())))
    #expect(bounds.insetBy(dx: -1, dy: -1).contains(try #require(cancel.accessibilityFrame?())))
    if let authorityDraft {
        // The non-key host cannot enter text through the platform field editor.
        authorityDraft.email = "Alex@Example.com"
        #expect(await authorityDraft.submit(using: fixture.sharing) == nil)
    }
    if limit != "available" {
        let message = try #require(await waitFor(namedInviteAccountCapMessage, text: true))
        #expect(bounds.insetBy(dx: -1, dy: -1).contains(try #require(message.accessibilityFrame?())))
    }
    if authorityDraft == nil {
        try #require(cancel.accessibilityPerformPress?() == true)
        try #require(await waitFor("artifacts.share.add-person") != nil)
        #expect(node(window, matching: "artifacts.share.invite.email") == nil)
    }
    #expect(inviteRequests(fixture.host).count == (limit == "authority" ? 1 : 0))
}
#endif

@Test @MainActor func namedSharingClosesBeforeTheOriginalArtifactIsDeleted() async throws {
    let fixture = try namedSharingFixture("delete-named")
    SharingProtocol.server(fixture.host) { ($0.namedAvailable, $0.namedShare) = (true, namedShare()) }
    try await fixture.library.delete(fixture.item)
    #expect(SharingProtocol.server(fixture.host) { $0.stopCalls } == ["named stop v1", "delete"])
}

@Test @MainActor func anUnverifiedNamedStopLeavesTheOriginalArtifactInPlace() async throws {
    let fixture = try namedSharingFixture("delete-uncertain-named")
    SharingProtocol.server(fixture.host) {
        ($0.namedAvailable, $0.namedShare, $0.namedLoseReply) = (true, namedShare(), true)
    }
    await #expect(throws: OCError.self) { try await fixture.library.delete(fixture.item) }
    #expect(SharingProtocol.server(fixture.host) { $0.artifacts["art_1"] } != nil)
    #expect(SharingProtocol.server(fixture.host) { $0.stopCalls } == ["named stop v1"])
}

@Test @MainActor func aNamedStopProblemInASuccessEnvelopeDoesNotAuthorizeDeletion() async throws {
    let fixture = try namedSharingFixture("delete-problem-named")
    SharingProtocol.server(fixture.host) {
        ($0.namedAvailable, $0.namedShare) = (true, namedShare())
        $0.namedStopProblem = "Couldn’t confirm that the named link closed."
    }
    do {
        try await fixture.library.delete(fixture.item)
        Issue.record("Deleted while OpenCode reported a stop problem.")
    } catch {
        #expect(error.localizedDescription == "Couldn’t confirm that the named link closed.")
    }
    #expect(SharingProtocol.server(fixture.host) { $0.artifacts["art_1"] } != nil)
}

@Test @MainActor func aNamedStateProblemDoesNotLookLikeSharingIsOff() async throws {
    let fixture = try namedSharingFixture("read-problem-named")
    SharingProtocol.server(fixture.host) {
        $0.namedAvailable = true
        $0.namedReadProblem = "Couldn’t read named sharing."
    }
    await fixture.sharing.look()
    #expect(fixture.sharing.state == .unknown)
    #expect(fixture.sharing.problem == "Couldn’t read named sharing.")
}

@Test @MainActor func restartingNamedSharingUsesTheExactConfirmedStoppedVersion() async throws {
    let fixture = try namedSharingFixture("restart-named")
    SharingProtocol.server(fixture.host) {
        ($0.namedAvailable, $0.namedShare) = (true, namedShare())
        $0.namedStopVersion = "closed-v2"
    }
    await fixture.sharing.look()
    await fixture.sharing.change(.stop, on: try #require(fixture.sharing.review()))
    #expect(fixture.sharing.state == .off(stoppedVersion: "closed-v2"))
    #expect(SharingProtocol.server(fixture.host) {
        $0.namedRequests.first { $0["input"]["operation"] == "stop" }?["input"].object["retainRecipients"]
    } == nil)
    let stopped = try #require(fixture.sharing.review())

    SharingProtocol.server(fixture.host) { $0.namedStopVersion = "closed-v3" }
    await fixture.sharing.create(on: stopped)
    #expect(SharingProtocol.server(fixture.host) { $0.namedRequests.filter { $0["method"] == "publishNamedLink" } }.isEmpty)

    await fixture.sharing.create(on: try #require(fixture.sharing.review()))
    let requests = SharingProtocol.server(fixture.host) { $0.namedRequests.filter { $0["method"] == "publishNamedLink" } }
    #expect(requests.map { $0["input"]["expectedVersion"] } == ["closed-v3"])
    #expect(fixture.sharing.state.share?.version == "v1")
}

@Test @MainActor func switchingToAnyoneRequiresTheReviewedNamedLinkToBeClosedFirst() async throws {
    let fixture = try namedSharingFixture("public-after-named")
    SharingProtocol.server(fixture.host) { ($0.namedAvailable, $0.namedShare) = (true, namedShare()) }
    let publicSharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil,
                                          seen: fixture.sharing.seen)
    await fixture.sharing.look()
    await publicSharing.look()
    await fixture.sharing.makePublic(on: try #require(fixture.sharing.review()), using: publicSharing)
    #expect(fixture.sharing.state == .off(stoppedVersion: nil))
    #expect(publicSharing.state.link != nil)
    #expect(SharingProtocol.server(fixture.host) { $0.stopCalls } == ["named stop v1", "public create"])
    #expect(SharingProtocol.server(fixture.host) {
        $0.namedRequests.first { $0["input"]["operation"] == "stop" }?["input"]["retainRecipients"]
    } == true)
}

@Test @MainActor func losingTheNamedStopReplyDoesNotSilentlyPublishAnAnyoneLink() async throws {
    let fixture = try namedSharingFixture("lost-stop-named")
    SharingProtocol.server(fixture.host) {
        ($0.namedAvailable, $0.namedShare, $0.namedLoseReply) = (true, namedShare(), true)
    }
    let publicSharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil,
                                          seen: fixture.sharing.seen)
    await fixture.sharing.look()
    await publicSharing.look()
    await fixture.sharing.makePublic(on: try #require(fixture.sharing.review()), using: publicSharing)
    #expect(fixture.sharing.state == .off(stoppedVersion: nil))
    #expect(fixture.sharing.problem != nil)
    #expect(publicSharing.state == .off)
    #expect(SharingProtocol.server(fixture.host) { $0.stopCalls } == ["named stop v1"])
}

@Test @MainActor func limitingPublicAccessClosesOnlyTheReviewedReleaseAndRestoresRecipients() async throws {
    let (host, named, publicSharing) = try await publicSwitchFixture("public-to-specific")
    let review = try #require(await named.reviewLimit(using: publicSharing))
    await named.limitAccess(on: review, using: publicSharing)
    #expect(SharingProtocol.server(host) { $0.stopCalls } == ["named prepare", "guard", "delete", "named publish"])
    let stop = try #require(SharingProtocol.server(host) { $0.publicStopInputs.first })
    #expect(stop == ["artifactID": "art_1", "publicationID": "art_2",
                     "expectedRelease": .string(publicSwitchRelease), "generation": .string(publicSwitchGeneration)])
    let publish = try #require(SharingProtocol.server(host) {
        $0.namedRequests.first { $0["method"] == "publishNamedLink" }?["input"]
    })
    #expect(publish["expectedVersion"] == "paused-v2")
    #expect(publish["restoreRecipients"] == true)
    #expect(named.state.share?.allowComments == false)
    #expect(publicSharing.state.link == nil)
}

@Test(arguments: [false, true])
@MainActor func limitingAccessRequiresCapabilityAndExactlyOnePublicCopy(extraCopy: Bool) async throws {
    let (host, named, publicSharing) = try await publicSwitchFixture("unsupported-switch-\(extraCopy)",
                                                                   comparesRelease: extraCopy)
    if extraCopy {
        SharingProtocol.server(host) { server in
            server.artifacts["art_3"] = server.artifacts["art_2"]
            server.artifacts["art_3"]?["info"]["id"] = "art_3"
        }
    }
    #expect(await named.reviewLimit(using: publicSharing) == nil)
    #expect(SharingProtocol.server(host) { $0.publicStopInputs.isEmpty })
    #expect(publicSharing.reviewStop() != nil)
}

@Test @MainActor func ordinaryPublicStopDoesNotUseTheAudienceSwitchContract() async throws {
    let (host, _, publicSharing) = try await publicSwitchFixture("ordinary-public-stop")
    SharingProtocol.server(host) { $0.guardedStop = true }
    await publicSharing.stop(try #require(publicSharing.reviewStop()))
    let request = try #require(SharingProtocol.server(host) { $0.publicStopInputs.first })
    #expect(request["expectedRelease"] == .null)
    #expect(SharingProtocol.server(host) { $0.stopCalls } == ["guard", "delete"])
    #expect(publicSharing.state == .off)
}

@Test(arguments: ["release-at-stop", "named-revision", "preflight", "new-copy", "unconfirmed-close", "lost-close"])
@MainActor func limitingPublicAccessNeverPublishesAfterAnUncertainOrStaleClosure(failure: String) async throws {
    let (host, named, publicSharing) = try await publicSwitchFixture("uncertain-switch-\(failure)")
    let review = try #require(await named.reviewLimit(using: publicSharing))
    SharingProtocol.server(host) { server in
        switch failure {
        case "release-at-stop": server.releaseChangesOnStop = true
        case "named-revision": server.namedStopVersion = "paused-v3"
        case "preflight": server.namedPrepareProblem = "Review the current artifact before sharing."
        case "lost-close": server.losePublicStopReply = true
        case "new-copy":
            server.newCopyOnClosedNamedRead = server.artifacts["art_2"]
            server.newCopyOnClosedNamedRead?["info"]["id"] = "art_3"
        default: server.acknowledgePublicStopWithoutClosing = true
        }
    }
    await named.limitAccess(on: review, using: publicSharing)
    #expect(named.state.share == nil)
    #expect(named.problem != nil)
    #expect(SharingProtocol.server(host) { $0.namedRequests.allSatisfy { $0["method"] != "publishNamedLink" } })
    if failure != "new-copy" {
        #expect(SharingProtocol.server(host) { $0.artifacts["art_2"] } != nil)
    } else {
        #expect(SharingProtocol.server(host) { $0.artifacts["art_3"] } != nil)
    }
    if failure == "lost-close" {
        await named.limitAccess(on: review, using: publicSharing)
        #expect(SharingProtocol.server(host) { $0.publicStopInputs.count } == 1)
        #expect(named.state.share == nil)
    }
}

private let publicSwitchRelease = "6e27a825-0e03-4570-96bb-56598877d2f1"
private let publicSwitchGeneration = "85eb03b7-c6c7-4b32-b700-b4e794527f19"

@MainActor private func publicSwitchFixture(_ name: String, comparesRelease: Bool = true) async throws -> (
    String, OCNamedArtifactSharing, OCArtifactSharing
) {
    let fixture = try namedSharingFixture(name)
    let copy = try OCPublicCopy(title: "Plan", entry: "index.html", files: ["index.html": "<p>Plan</p>"])
    SharingProtocol.server(fixture.host) { server in
        server.namedAvailable = true
        server.namedStopVersion = "paused-v2"
        server.guardCapability = true
        server.comparesStopRelease = comparesRelease
        server.provider = "cloudflare"
        server.settings = ["state": "active", "allowComments": true, "release": .string(publicSwitchRelease),
                           "generation": .string(publicSwitchGeneration)]
        server.artifacts["art_2"] = SharingProtocol.artifact(
            "art_2", .object(copy.marked(of: "art_1", version: nil).mapValues(OCValue.string)), isPublic: true
        )
        SharingProtocol.makeGuarded(&server.artifacts["art_2"])
    }
    let publicSharing = OCArtifactSharing(library: fixture.library, item: fixture.item, version: nil,
                                          seen: fixture.sharing.seen)
    await fixture.sharing.look()
    await publicSharing.look()
    return (fixture.host, fixture.sharing, publicSharing)
}

private func namedShare(version: String = "v1", url: String = "https://share.example.com/private",
                        scope: String = "recipient-1") -> OCValue {
    ["id": "share-1", "url": .string(url), "version": .string(version), "release": "release-1",
     "allowComments": false,
     "recipients": [["email": "sam@example.com", "role": "view", "scope": .string(scope), "state": "pending"]]]
}

private final class ShareTiming: Sendable {
    private struct Trace {
        var held: Set<String>
        var waiting: [String: [@Sendable () -> Void]] = [:]
        var events: [String] = []
    }
    private let trace: Mutex<Trace>

    init(holding: Set<String>) { trace = Mutex(Trace(held: holding)) }

    var events: [String] { trace.withLock { $0.events } }

    func admit(_ name: String, respond: @escaping @Sendable () -> Void) {
        let held = trace.withLock { trace in
            trace.events.append(name)
            guard trace.held.contains(name) else { return false }
            trace.waiting[name, default: []].append(respond)
            return true
        }
        if !held { respond() }
    }

    func release(_ name: String) {
        let pending = trace.withLock {
            $0.held.remove(name)
            return $0.waiting.removeValue(forKey: name) ?? []
        }
        for respond in pending { respond() }
    }
}

private final class SharingProtocol: URLProtocol {
    struct Server: Sendable {
        var artifacts: [String: OCValue] = [:]
        var location: OCValue = ["directory": "/Projects/home"]
        var listResponse: OCValue?
        var listStatus = 200
        var providerMissing = false
        var publicProviderAvailable = true
        var viewFiles: [String: Data] = [:]
        var viewReads = 0
        var changesWhileReading: OCValue?
        var guardedStop: Bool?
        var expectedStopGeneration: String?
        var stopRPCFails = false
        var stopCalls = [String]()
        var publicStopInputs: [OCValue] = []
        var comparesStopRelease = false
        var releaseChangesOnStop = false
        var acknowledgePublicStopWithoutClosing = false
        var losePublicStopReply = false
        var settings: OCValue?
        var settingsReads = 0
        var settingsStatus = 200
        var settingsWriteStatus = 200
        var timing: ShareTiming?
        var writes = [String]()
        var newCopyOnDelete: OCValue?
        var provider = "web"
        var guardCapability = false
        var intentSequence = 0
        var prepared: OCValue?
        var changeLinkOnPrepare = false
        var namedAvailable = false
        var namedShare: OCValue?
        var namedReadStatus = 200
        var namedReadProblem: String?
        var namedLoseReply = false
        var namedInviteProblem: String?
        var namedInviteRole: OCValue = "view"
        var namedInviteReadFailureAfterGrant = false
        var namedStopProblem: String?
        var namedStopVersion: String?
        var namedPrepareProblem: String?
        var namedPublishProblem: String?
        var newCopyOnClosedNamedRead: OCValue?
        var namedRequests: [OCValue] = []
        var namedLatency: NamedLatencyTrace?
    }

    private static let servers = Mutex<[String: Server]>([:])
    private let stopped = Mutex(false)

    static func server<Result: Sendable>(_ host: String, _ use: (inout Server) -> Result) -> Result {
        servers.withLock { use(&$0[host, default: Server()]) }
    }

    static func library(_ host: String, source: OCValue) throws -> OCArtifactLibrary {
        server(host) { $0 = Server(artifacts: ["art_1": source]) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SharingProtocol.self]
        let api = try OCAPI(baseURL: #require(URL(string: "https://" + host)), token: "fixture-only",
                            transport: URLSession(configuration: config))
        return OCArtifactLibrary(api: api)
    }

    static func artifact(_ id: String, _ files: OCValue, isPublic: Bool = false) -> OCValue {
        ["info": ["id": .string(id), "title": "Plan", "provider": isPublic ? "web" : "local", "entry": "index.html", "time": ["updated": 123],
                  "visibility": isPublic ? "public" : "local",
                  "url": .string(isPublic ? "https://\(id.replacingOccurrences(of: "_", with: "-")).example.com/" : "/api/\(id)/view/")],
         "files": files, "omitted": [:]]
    }

    static func makeGuarded(_ artifact: inout OCValue?) {
        guard let value = artifact, let entry = value["info"]["entry"].string,
              let mark = OCPublicCopy.Mark(value["files"].object.compactMapValues(\.string)) else { return }
        let intent = "5ccf5366-a866-44c3-bbf7-19fc25981872"
        artifact?["info"]["provider"] = "cloudflare"
        artifact?["info"]["entry"] = .string("__unbound_release/" + intent + "/" + entry)
        artifact?["files"][OCPublicCopy.Mark.file] = .string(OCPageMarks.json(
            OCPublicCopy.Mark(of: mark.of, look: mark.look, version: nil, intent: intent)
        ))
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix("sharing-fixture.invalid") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let payload = body()
        if let trace = Self.server(host, { $0.namedLatency }) {
            let name = payload["input"]["operation"].string ?? url.lastPathComponent
            // Only this fixture's single deferred response crosses queues.
            nonisolated(unsafe) let source = self
            trace.receive(name) { source.reply(url, host: host, body: payload) }
        } else if let timing = Self.server(host, { $0.timing }) {
            let event = url.path.contains("/view/") ? "source asset" : url.lastPathComponent
            nonisolated(unsafe) let source = self
            timing.admit(event) { source.reply(url, host: host, body: payload) }
        } else { reply(url, host: host, body: payload) }
    }

    private func reply(_ url: URL, host: String, body: OCValue) {
        guard !stopped.withLock({ $0 }) else { return }
        if url.path.contains("/view/") {
            let data = Self.server(host) {
                $0.viewReads += 1
                if let newer = $0.changesWhileReading { ($0.artifacts["art_1"], $0.changesWhileReading) = (newer, nil) }
                return $0.viewFiles[url.lastPathComponent]
            }
            respond(url, status: data == nil ? 404 : 200, data: data ?? Data())
            return
        }
        let id = url.lastPathComponent
        let (status, answer): (Int, OCValue) = Self.server(host) { server in
            if url.path.hasPrefix("/api/rpc/unbound.named-links/") {
                let directory = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "location[directory]" }?.value
                let input = body["input"]
                server.namedRequests.append(["method": .string(id), "input": input, "directory": directory.map(OCValue.string) ?? .null])
                guard directory == "/Projects/home", request.value(forHTTPHeaderField: "Authorization") != nil else {
                    return (403, .null)
                }
                switch id {
                case "namedLinkCapabilities":
                    return server.namedAvailable ? (200, ["output": ["available": true]])
                        : (400, ["_tag": "RpcError", "type": "rpc.unavailable"])
                case "namedLinkState":
                    if let problem = server.namedReadProblem { return (200, ["output": ["problem": .string(problem)]]) }
                    if server.settings?["state"] == "closed", server.artifacts["art_2"] == nil,
                       let replacement = server.newCopyOnClosedNamedRead {
                        server.artifacts["art_3"] = replacement
                        server.newCopyOnClosedNamedRead = nil
                    }
                    let result: OCValue = server.namedShare.map { ["share": $0] }
                        ?? server.namedStopVersion.map { ["stoppedVersion": .string($0)] } ?? [:]
                    return (server.namedReadStatus, ["output": result])
                case "prepareNamedLink":
                    server.stopCalls.append("named prepare")
                    if let problem = server.namedPrepareProblem { return (200, ["output": ["problem": .string(problem)]]) }
                    return (200, ["output": ["ready": true]])
                case "publishNamedLink":
                    if let problem = server.namedPublishProblem { return (200, ["output": ["problem": .string(problem)]]) }
                    guard server.namedShare == nil,
                          input["expectedVersion"].string == server.namedStopVersion else { return (409, .null) }
                    if input["restoreRecipients"] == true { server.stopCalls.append("named publish") }
                    server.namedShare = namedShare()
                case "manageNamedLink":
                    guard input["expectedVersion"] == server.namedShare?["version"] else { return (409, .null) }
                    if input["operation"] == "invite" {
                        if let problem = server.namedInviteProblem { return (200, ["output": ["problem": .string(problem)]]) }
                        guard let email = input["email"].string, input["role"] == "view" else { return (400, .null) }
                        var recipients = server.namedShare?["recipients"].array ?? []
                        recipients.append(["email": .string(email), "scope": "new-recipient",
                                           "role": server.namedInviteRole, "state": "pending"])
                        server.namedShare?["recipients"] = .array(recipients)
                        server.namedShare?["version"] = "v3"
                        if server.namedInviteReadFailureAfterGrant { server.namedReadStatus = 503 }
                        return server.namedLoseReply ? (503, .null) : (200, ["output": ["share": server.namedShare ?? .null]])
                    }
                    if input["operation"] == "stop" {
                        server.stopCalls.append("named stop " + (input["expectedVersion"].string ?? ""))
                        server.namedShare = nil
                        if let problem = server.namedStopProblem { return (200, ["output": ["problem": .string(problem)]]) }
                        let result: OCValue = server.namedStopVersion.map { ["stoppedVersion": .string($0)] } ?? [:]
                        return server.namedLoseReply ? (503, .null) : (200, ["output": result])
                    }
                    if input["operation"] == "comments" {
                        guard let allowed = input["allowComments"].bool else { return (400, .null) }
                        let version = input["expectedVersion"] == "v1" ? "v2" : "v3"
                        server.namedShare?["version"] = .string(version)
                        server.namedShare?["allowComments"] = .bool(allowed)
                        return server.namedLoseReply ? (503, .null) : (200, ["output": ["share": server.namedShare ?? .null]])
                    }
                    server.namedShare?["version"] = "v2"
                    let recipients = server.namedShare?["recipients"].array ?? []
                    server.namedShare?["recipients"] = .array(recipients.map { recipient in
                        var person = recipient
                        if person["scope"] == input["scope"] { person["role"] = input["role"] }
                        return person
                    })
                default: return (400, .null)
                }
                return server.namedLoseReply ? (503, .null) : (200, ["output": ["share": server.namedShare ?? .null]])
            }
            switch (request.httpMethod ?? "GET", id) {
            case ("GET", "providers"):
                let local: OCValue = ["id": "local", "audiences": ["local"], "capabilities": ["static"]]
                let publicProvider: OCValue = ["id": .string(server.provider), "audiences": ["public"], "capabilities": ["static"]]
                return (200, ["data": .array(server.publicProviderAvailable ? [local, publicProvider] : [local])])
            case ("GET", "artifacts"):
                return (server.listStatus, server.listResponse ?? ["data": .array(server.artifacts.values.map { $0["info"] })])
            case ("POST", "artifacts"):
                server.writes.append("create")
                if server.namedAvailable { server.stopCalls.append("public create") }
                guard body["provider"].string == server.provider, body["visibility"] == "public",
                      !server.guardCapability || Self.validReviewed(body, server: server) else { return (400, .null) }
                var published = Self.artifact("art_2", body["files"], isPublic: true)
                published["info"]["provider"] = .string(server.provider)
                published["info"]["entry"] = body["entry"]
                server.artifacts["art_2"] = published
                return (200, ["data": published["info"]])
            case ("PATCH", _):
                server.writes.append(id)
                if server.guardCapability && !Self.validReviewed(body, server: server) { return (400, .null) }
                var published = Self.artifact(id, body["files"], isPublic: true)
                published["info"]["provider"] = .string(server.provider)
                published["info"]["entry"] = body["entry"]
                server.artifacts[id] = published
                return (200, .null)
            case ("POST", "publicLinkCapabilities"):
                if server.guardCapability {
                    var caps: OCValue = ["guardedPublish": true]
                    if server.comparesStopRelease { caps["comparesStopRelease"] = true }
                    return (200, ["output": caps])
                }
                return (400, ["_tag": "RpcError", "type": "rpc.unavailable"])
            case ("POST", "preparePublicLink"):
                server.writes.append("prepare")
                let input = body["input"]
                guard server.guardCapability, input["artifactID"] == "art_1", input["sourceUpdatedAt"] == 123,
                      input["version"] == .null, input["sourceDigest"].string?.count == 64,
                      input["bundleDigest"].string?.count == 64 else { return (400, .null) }
                guard let original = server.artifacts["art_1"], let entry = original["info"]["entry"].string else {
                    return (404, .null)
                }
                var raw = original["files"].object.compactMapValues(\.string).mapValues { Data($0.utf8) }
                for path in original["omitted"].object.keys { raw[path] = server.viewFiles[path] }
                guard input["sourceDigest"].string == OCPublicCopy.bundleDigest(entry: entry, files: raw) else { return (409, .null) }
                if server.artifacts["art_2"] != nil {
                    guard input["publicationID"] == "art_2",
                          input["expectedPublicationEntry"] == server.artifacts["art_2"]?["info"]["entry"] else { return (400, .null) }
                } else if input["publicationID"] != .null || input["expectedPublicationEntry"] != .null { return (400, .null) }
                server.intentSequence += 1
                let intent = String(format: "00000000-0000-4000-8000-%012d", server.intentSequence)
                server.prepared = input
                server.prepared?["intent"] = .string(intent)
                if server.changeLinkOnPrepare { server.artifacts["art_2"]?["info"]["time"]["updated"] = 124 }
                return (200, ["output": ["intent": .string(intent)]])
            case ("POST", "shareSettings"):
                server.settingsReads += 1
                if server.settingsStatus != 200 { return (server.settingsStatus, [:]) }
                guard let settings = server.settings else { return (400, ["_tag": "RpcError", "type": "rpc.unavailable"]) }
                return (200, ["output": settings])
            case ("POST", "setShareSettings"):
                if server.settingsWriteStatus != 200 { return (server.settingsWriteStatus, [:]) }
                guard server.settings?["state"] == "active", let allowed = body["input"]["allowComments"].bool else {
                    return (503, [:])
                }
                server.settings?["allowComments"] = .bool(allowed)
                return (200, ["output": ["allowComments": .bool(allowed)]])
            case ("POST", "stopPublicLink"):
                let target = body["input"]["publicationID"].string
                server.publicStopInputs.append(body["input"])
                server.stopCalls.append(target == "art_2" ? "guard" : "guard " + (target ?? "unidentified"))
                guard body["input"]["artifactID"] == "art_1", target == "art_2",
                      URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "/Projects/home"
                else { return (403, .null) }
                if let generation = server.expectedStopGeneration, body["input"]["generation"].string != generation { return (409, .null) }
                if server.stopRPCFails { return (503, .null) }
                if let release = body["input"]["expectedRelease"].string {
                    if server.releaseChangesOnStop { server.settings?["release"] = "92ea86ce-66bc-4548-bd2a-1a6cb1f3fd48" }
                    guard server.comparesStopRelease, server.settings?["release"].string == release,
                          server.settings?["generation"] == body["input"]["generation"] else { return (409, .null) }
                    if !server.acknowledgePublicStopWithoutClosing {
                        server.settings = ["state": "closed", "allowComments": false]
                    }
                    return server.losePublicStopReply ? (503, .null) : (200, ["output": ["stopped": true]])
                }
                guard let stopped = server.guardedStop else { return (400, ["_tag": "RpcError", "type": "rpc.unavailable"]) }
                return (200, ["output": ["stopped": .bool(stopped)]])
            case ("DELETE", _):
                server.stopCalls.append("delete")
                if server.providerMissing { return (404, ["_tag": "ProviderNotFoundError"]) }
                if let next = server.newCopyOnDelete { server.artifacts["art_3"] = next }
                return server.artifacts.removeValue(forKey: id) == nil ? (404, Self.missing(id)) : (200, .null)
            default:
                return server.artifacts[id].map { (200, ["data": $0, "location": server.location]) } ?? (404, Self.missing(id))
            }
        }
        guard let data = try? JSONEncoder().encode(answer) else { return }
        respond(url, status: status, data: data)
    }

    private func respond(_ url: URL, status: Int, data: Data) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Length": String(data.count)]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { stopped.withLock { $0 = true } }

    private static func missing(_ id: String) -> OCValue {
        ["_tag": "ArtifactNotFoundError", "artifactID": .string(id), "message": "Artifact not found"]
    }

    private static func validReviewed(_ body: OCValue, server: Server) -> Bool {
        guard let prepared = server.prepared, let intent = prepared["intent"].string, let entry = prepared["entry"].string,
              let mark = OCPublicCopy.Mark(body["files"].object.compactMapValues(\.string)), mark.intent == intent else { return false }
        let prefix = "__unbound_release/\(intent)/"
        guard body["entry"].string == prefix + entry else { return false }
        var bytes: [String: Data] = [:]
        for (path, value) in body["files"].object where path.hasPrefix(prefix) {
            guard let text = value.string else { return false }
            bytes[String(path.dropFirst(prefix.count))] = Data(text.utf8)
        }
        return OCPublicCopy.bundleDigest(entry: entry, files: bytes) == prepared["bundleDigest"].string
    }

    private func body() -> OCValue {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return (try? JSONDecoder().decode(OCValue.self, from: data)) ?? .null
    }
}

@MainActor private func timingFixture(_ name: String, allowed: Bool, guarded: Bool = true) async throws
    -> (host: String, sharing: OCArtifactSharing, link: OCPublicLink) {
    let host = name + "-share-latency-sharing-fixture.invalid"
    var source = SharingProtocol.artifact("art_1", ["index.html": "<link rel=\"stylesheet\" href=\"look.css\"><p>Plan</p>"])
    source["omitted"] = ["look.css": 16]
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    SharingProtocol.server(host) { $0.viewFiles["look.css"] = Data("p {color:blue}".utf8) }
    let sharing = OCArtifactSharing(library: library, item: item, version: 1, seen: OCPublishedSnapshot(source))
    await createAfterReview(sharing)
    if guarded {
        SharingProtocol.server(host) {
            SharingProtocol.makeGuarded(&$0.artifacts["art_2"])
            $0.settings = ["state": "active", "allowComments": .bool(allowed)]
            $0.guardedStop = true
        }
        await sharing.look()
    }
    return (host, sharing, try #require(sharing.state.link))
}

@MainActor private func timingWait(_ condition: () -> Bool) async throws -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    repeat {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(5))
    } while ContinuousClock.now < deadline
    return false
}

@Test @MainActor func publicShareLatencyDoesNotAllowAnAudienceChangeDuringACommentWrite() async throws {
    let (host, named, sharing) = try await publicSwitchFixture("public-comments-audience")
    let link = try #require(sharing.state.link)
    let reviewed = try #require(await named.reviewLimit(using: sharing))
    let timing = ShareTiming(holding: ["setShareSettings"])
    SharingProtocol.server(host) { $0.timing = timing }
    defer { timing.release("setShareSettings") }
    let save = try #require(sharing.requestAllowComments(false, on: link))
    try #require(await timingWait { timing.events == ["setShareSettings"] })

    // A read-only review is still valid, but confirming it cannot close or replace the link mid-write.
    await named.limitAccess(on: reviewed, using: sharing)
    #expect(SharingProtocol.server(host) { $0.publicStopInputs.isEmpty })
    #expect(named.state.share == nil)
    #expect(SharingProtocol.server(host) { $0.namedRequests.allSatisfy { $0["method"] != "publishNamedLink" } })

    timing.release("setShareSettings")
    await save.value
    #expect(sharing.state == .active(link, false))
    let newReview = await named.reviewLimit(using: sharing)
    #expect(newReview != nil)
}

@Test @MainActor func publicShareLatencyAffirmativeSaveDoesNotReadTheArtifactAgain() async throws {
    let (host, sharing, link) = try await timingFixture("counts", allowed: true)
    let timing = ShareTiming(holding: ["setShareSettings", "source asset"])
    SharingProtocol.server(host) { $0.timing = timing }
    defer { timing.release("setShareSettings"); timing.release("source asset") }
    let clock = ContinuousClock()
    let tap = clock.now
    let save = Task { await sharing.setAllowComments(false, on: link) }
    try #require(await timingWait { timing.events.contains("setShareSettings") })
    // Controlled delays are observation, not timing assertions. Gates drive the correctness checks.
    try await Task.sleep(for: .milliseconds(180))
    let reply = clock.now
    timing.release("setShareSettings")
    try #require(await timingWait { timing.events.contains("source asset") || sharing.state == .active(link, false) })
    let updateCheck = clock.now
    let keptSheet = sharing.state.link == link
    if timing.events.contains("source asset") { try await Task.sleep(for: .milliseconds(180)) }
    timing.release("source asset")
    await save.value
    print("PUBLIC-SHARE-LAB tap-to-save-release=\(tap.duration(to: reply)) save-release-to-rebuild-or-settled=\(reply.duration(to: updateCheck)) tap-to-settled=\(tap.duration(to: clock.now)) kept-link=\(keptSheet) requests=\(timing.events)")
    #expect(keptSheet)
    #expect(timing.events == ["setShareSettings"])
    #expect(sharing.state == .active(link, false))
}

@Test @MainActor func publicShareLatencyLegacyNeverSendsCommentSettings() async throws {
    let (host, sharing, link) = try await timingFixture("legacy", allowed: true, guarded: false)
    let timing = ShareTiming(holding: [])
    SharingProtocol.server(host) { $0.timing = timing }
    await sharing.setAllowComments(false, on: link)
    #expect(timing.events.isEmpty)
    #expect(sharing.state == .on(link))
}

@Test @MainActor func publicShareLatencyStopWinsTheExactLinkDuringASave() async throws {
    let (host, sharing, link) = try await timingFixture("stop", allowed: false)
    let reviewed = try #require(sharing.reviewStop())
    let timing = ShareTiming(holding: ["setShareSettings"])
    SharingProtocol.server(host) { $0.timing = timing }
    defer { timing.release("setShareSettings") }
    let save = Task { await sharing.setAllowComments(true, on: link) }
    try #require(await timingWait { timing.events.contains("setShareSettings") })
    var requestedStop = false
    let stop = Task {
        requestedStop = true
        await sharing.stop(reviewed)
    }
    try #require(await timingWait { requestedStop })
    await sharing.look() // Reopening the panel must not overwrite a pending Stop.
    #expect(sharing.turningOffLink)
    #expect(sharing.state.link == link)
    #expect(timing.events == ["setShareSettings"])
    #expect(SharingProtocol.server(host) { $0.stopCalls.isEmpty })
    timing.release("setShareSettings")
    await save.value
    await stop.value
    #expect(SharingProtocol.server(host) { $0.stopCalls } == ["guard", "delete"])
    #expect(sharing.state == .off)
}

@Test @MainActor func publicShareLatencyAnUnconfirmedWriteRevertsWithoutClaimingPrivacy() async throws {
    let (host, sharing, link) = try await timingFixture("unknown-save", allowed: false)
    let timing = ShareTiming(holding: ["setShareSettings", "shareSettings"])
    SharingProtocol.server(host) {
        $0.timing = timing
        $0.settingsWriteStatus = 503
        $0.settingsStatus = 503
    }
    defer { timing.release("setShareSettings"); timing.release("shareSettings") }
    let save = try #require(sharing.requestAllowComments(true, on: link))
    #expect(sharing.pendingComments == true)
    #expect(sharing.state == .active(link, false))
    try #require(await timingWait { timing.events.contains("setShareSettings") })
    timing.release("setShareSettings")
    try #require(await timingWait { timing.events.contains("shareSettings") })
    #expect(sharing.pendingComments == nil)
    #expect(sharing.commentsUnverified)
    #expect(sharing.problem == "Unbound couldn’t turn on comments.")
    timing.release("shareSettings")
    await save.value
    #expect(sharing.state == .active(link, false) && sharing.commentsUnverified)
    #expect(timing.events == ["setShareSettings", "shareSettings"])
}

@Test(arguments: [false, true])
@MainActor func publicShareLatencySerializesRapidTapsAndKeepsTheLastIntent(last: Bool) async throws {
    let (host, sharing, link) = try await timingFixture("rapid-\(last)", allowed: false)
    let timing = ShareTiming(holding: ["setShareSettings"])
    SharingProtocol.server(host) { $0.timing = timing }
    defer { timing.release("setShareSettings") }
    let first = Task { await sharing.setAllowComments(true, on: link) }
    try #require(await timingWait { timing.events.contains("setShareSettings") })
    var taps = 1
    let second = Task { taps += 1; await sharing.setAllowComments(false, on: link) }
    try #require(await timingWait { taps == 2 })
    let third: Task<Void, Never>? = last ? Task { taps += 1; await sharing.setAllowComments(true, on: link) } : nil
    if last { try #require(await timingWait { taps == 3 }) }
    #expect(timing.events == ["setShareSettings"])
    timing.release("setShareSettings")
    await first.value
    await second.value
    await third?.value
    #expect(timing.events == Array(repeating: "setShareSettings", count: last ? 1 : 2))
    #expect(sharing.state == .active(link, last))
    #expect(SharingProtocol.server(host) { $0.settings?["allowComments"].bool } == last)
}

@Test @MainActor func publicShareLatencyAReopenedPanelDoesNotRefreshThroughAnInFlightSave() async throws {
    let (host, sharing, link) = try await timingFixture("reopen", allowed: true)
    let timing = ShareTiming(holding: ["setShareSettings"])
    SharingProtocol.server(host) { $0.timing = timing }
    defer { timing.release("setShareSettings") }
    let save = Task { await sharing.setAllowComments(false, on: link) }
    try #require(await timingWait { timing.events.contains("setShareSettings") })
    await sharing.look() // The Share panel's appearance task on the retained model.
    #expect(sharing.state.link == link)
    #expect(timing.events == ["setShareSettings"])
    timing.release("setShareSettings")
    await save.value
    #expect(sharing.state == .active(link, false))
    #expect(timing.events == ["setShareSettings"])
}

#if os(macOS)
@Suite(.serialized) @MainActor
struct PublicShareLatencyHostedTests {
    @Test(arguments: [300, 480], [false, true])
    func publicShareLatencyShowsTheTapBeforeTheReply(width: Int, enablingFails: Bool) async throws {
        let (fixtureHost, sharing, link) = try await timingFixture("hosted-\(width)-\(enablingFails)", allowed: !enablingFails)
        _ = NSApplication.shared
        let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
        defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }
        let host = NSHostingView(rootView: OCSharePanel(sharing: sharing, file: URL(fileURLWithPath: "/fixture/index.html"))
            .frame(width: CGFloat(width), height: 560))
        let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: CGFloat(width), height: 560),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }

        func attribute(_ name: String, of element: AnyObject) -> AnyObject? {
            let selector = NSSelectorFromString(name)
            guard let object = element as? NSObject, object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue()
        }
        func value(_ element: AnyObject) -> AnyObject? { attribute("accessibilityValue", of: element) }
        func node(_ view: Any, matching matches: (AnyObject) -> Bool) -> AnyObject? {
            let element = view as AnyObject
            if matches(element) { return element }
            for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                if let found = node(child, matching: matches) { return found }
            }
            return nil
        }
        func find(matching matches: (AnyObject) -> Bool) -> AnyObject? {
            host.layoutSubtreeIfNeeded()
            return node(window, matching: matches)
        }
        func hasText(_ text: String) -> Bool {
            find { $0.accessibilityLabel?() == text || value($0) as? String == text } != nil
        }
        func findToggle() -> AnyObject? {
            // In this hosted panel macOS gives the switch the sheet's identifier, not the row's.
            find { $0.accessibilityRole?()?.rawValue == "AXCheckBox" }
        }
        func displayed() -> Bool? {
            guard let toggle = findToggle() else { return nil }
            if let number = value(toggle) as? NSNumber { return number.boolValue }
            switch (value(toggle) as? String)?.lowercased() {
            case "on", "1", "true": return true
            case "off", "0", "false": return false
            default: return nil
            }
        }
        let initiallyReadable = try await timingWait { displayed() == !enablingFails && !sharing.working }
        let toggle = try #require(findToggle())
        try #require(initiallyReadable, "Offscreen switch value: \(String(describing: value(toggle)))")
        let timing = ShareTiming(holding: ["setShareSettings"])
        SharingProtocol.server(fixtureHost) {
            $0.timing = timing
            $0.settingsWriteStatus = enablingFails ? 503 : 200
        }
        defer { timing.release("setShareSettings") }
        // The non-key window exposes the rendered switch, but doesn't accept an AX press on it.
        // Invoke the exact binding used by the native switch without activating a desktop window.
        let binding = OCSharePanel.commentsToggle(for: sharing, link: link, confirmed: !enablingFails)
        let clock = ContinuousClock(), tap = clock.now
        binding.wrappedValue = enablingFails
        #expect(binding.wrappedValue == enablingFails)
        try #require(await timingWait { timing.events.contains("setShareSettings") })
        let moved = try await timingWait { displayed() == enablingFails }
        let firstPendingRender = clock.now
        #expect(moved)
        #expect(!sharing.working)
        #expect(hasText("Copy"))
        #expect(hasText("Send link"))
        #expect(hasText("Send a copy, As a file, with Messages, Mail or AirDrop"))
        if !enablingFails { #expect(hasText("Turning off…")) }
        timing.release("setShareSettings")
        try #require(await timingWait {
            sharing.state == .active(link, false) && (enablingFails ? sharing.problem != nil : displayed() == false)
        })
        if enablingFails {
            #expect(displayed() == false)
            let errorRendered = try await timingWait { hasText("Unbound couldn’t turn on comments.") }
            #expect(errorRendered)
        }
        print("PUBLIC-SHARE-HOSTED width=\(width) failure=\(enablingFails) binding-to-render=\(tap.duration(to: firstPendingRender)) moved-before-reply=\(moved) binding-to-settled=\(tap.duration(to: clock.now)) requests=\(timing.events)")
    }
}
#endif

@Test @MainActor func guardedPublicLinkClosesBeforeCleanupAndDoesNotLookOpenWhenCleanupFails() async throws {
    let host = "guarded-stop-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Original</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await createAfterReview(sharing)
    SharingProtocol.server(host) {
        SharingProtocol.makeGuarded(&$0.artifacts["art_2"])
        $0.guardedStop = true
        $0.providerMissing = true
        $0.settings = ["state": "active", "allowComments": false]
    }
    await sharing.look()
    await stopAfterReview(sharing)
    #expect(SharingProtocol.server(host) { $0.stopCalls } == ["guard", "delete"])
    #expect(SharingProtocol.server(host) { $0.artifacts["art_2"] != nil })
    #expect(sharing.state == .closedPending)

    SharingProtocol.server(host) { $0.providerMissing = false }
    await sharing.retryCleanup(try #require(sharing.reviewCleanup()))
    #expect(SharingProtocol.server(host) { $0.stopCalls } == ["guard", "delete", "delete"])
    #expect(sharing.state == .off && sharing.problem == nil)
}

@Test @MainActor func anOwnedGuardedLinkCanBeStoppedWithoutVerifiedCurrentContent() async throws {
    let host = "guarded-stop-only-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Plan</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let original = OCArtifactSharing(library: library, item: item, version: nil)
    await createAfterReview(original)
    let generation = "6e15bd9a-a687-4230-ae97-7a08c2ad752a"
    SharingProtocol.server(host) {
        SharingProtocol.makeGuarded(&$0.artifacts["art_2"])
        $0.settings = ["state": "stopOnly", "allowComments": false, "generation": .string(generation)]
        $0.guardedStop = true
        $0.expectedStopGeneration = generation
    }
    let reopened = OCArtifactSharing(library: library, item: item, version: nil)
    await reopened.look()
    #expect(reopened.state.link == nil)
    let stop = try #require(reopened.reviewStop())
    #expect(stop.guarded)
    await reopened.stop(stop)
    #expect(SharingProtocol.server(host) { $0.stopCalls } == ["guard", "delete"])
    #expect(reopened.state == .off)
}

@Test(arguments: ["legacy", "missing", "failed"]) @MainActor
func legacyPublicLinkUsesNativeDeleteButAnUnconfirmedGuardDoesNot(mode: String) async throws {
    let failGuard = mode == "failed"
    let host = "guard-fallback-\(mode)-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Original</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await createAfterReview(sharing)
    SharingProtocol.server(host) {
        $0.artifacts["art_2"]?["info"]["provider"] = "cloudflare"
        $0.guardedStop = mode == "missing" ? nil : false
        $0.stopRPCFails = failGuard
        if mode == "legacy" { $0.settings = ["state": "legacy", "allowComments": false] }
    }
    await sharing.look()
    await stopAfterReview(sharing)
    #expect(SharingProtocol.server(host) { $0.stopCalls } == (failGuard ? ["guard"] : ["guard", "delete"]))
    #expect(SharingProtocol.server(host) { $0.artifacts["art_2"] != nil } == failGuard)
}

@Test @MainActor func stoppingTheShownLinkDoesNotCloseANewUnseenPublication() async throws {
    let host = "new-link-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Original</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await createAfterReview(sharing)
    SharingProtocol.server(host) {
        let marked = $0.artifacts["art_2"]?["files"] ?? .null
        $0.artifacts["art_3"] = SharingProtocol.artifact("art_3", marked, isPublic: true)
    }
    await stopAfterReview(sharing)
    #expect(SharingProtocol.server(host) { Set($0.artifacts.keys) } == ["art_1", "art_3"])
}

@Test func publicDocumentHasItsColors() throws {
    func page(_ entry: String, _ text: String) throws -> String {
        try #require(try OCPublicCopy(title: "Rules", entry: entry, files: [entry: text], tone: .init(channelColor: "green")).files["index.html"])
    }
    let note = try page("rules.md", "Be kind.")
    #expect(note.contains("--paper:#f8f9f5;--accent:#3b6b43;"))
    #expect(try !page("seeds.csv", "Plant,Packets\nTomato,3\nBean,5\n").contains("--paper:#f8f9f5"))
}

@Test @MainActor func shareActionsComeFromThePairedPublicationState() async throws {
    let host = "typed-state-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Original</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await sharing.look()
    await sharing.create()
    #expect(SharingProtocol.server(host) { $0.settingsReads } == 0)

    SharingProtocol.server(host) {
        SharingProtocol.makeGuarded(&$0.artifacts["art_2"])
        $0.settings = ["state": "active", "allowComments": true]
        $0.writes.removeAll()
    }
    await sharing.look()
    guard case .active(let expected, true) = sharing.state else { Issue.record("Expected confirmed settings"); return }
    await sharing.setAllowComments(false, on: expected)
    #expect(sharing.state == .active(expected, false))

    SharingProtocol.server(host) { $0.settings = ["state": "closed", "allowComments": false] }
    let reopened = OCArtifactSharing(library: library, item: item, version: 1)
    await reopened.look()
    #expect(reopened.state == .closedPending)
    await reopened.update(expected)
    #expect(SharingProtocol.server(host) { $0.writes.isEmpty })

    SharingProtocol.server(host) { $0.settingsStatus = 500 }
    let unverified = OCArtifactSharing(library: library, item: item, version: 1)
    await unverified.look()
    #expect(unverified.state == .unknown)
    await unverified.update(expected)
    await unverified.create()
    await stopAfterReview(unverified)
    #expect(SharingProtocol.server(host) { $0.writes.isEmpty && $0.stopCalls.isEmpty })
}

@Test @MainActor func updatingTheReviewedPublicationNeverRetargetsOrCreates() async throws {
    let host = "reviewed-update-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Original</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await sharing.look()
    await sharing.create()

    SharingProtocol.server(host) { $0.artifacts["art_1"] = SharingProtocol.artifact("art_1", ["index.html": "<p>New</p>"]) }
    await sharing.look()
    let expected = try #require(try await library.publicCopy(of: item))
    try #require(sharing.isOld)
    SharingProtocol.server(host) {
        let marked = $0.artifacts["art_2"]?["files"] ?? .null
        $0.artifacts["art_2"] = nil
        $0.artifacts["art_3"] = SharingProtocol.artifact("art_3", marked, isPublic: true)
        $0.writes.removeAll()
    }
    await sharing.update(expected)
    #expect(SharingProtocol.server(host) { $0.writes.isEmpty })
    #expect(sharing.problem != nil)
    await sharing.update(expected)
    #expect(SharingProtocol.server(host) { $0.writes.isEmpty })
}

@Test @MainActor func stopReportsAPublicationThatAppearedDuringCleanup() async throws {
    let host = "during-stop-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Original</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: 1)
    await sharing.look()
    await sharing.create()
    SharingProtocol.server(host) {
        let marked = $0.artifacts["art_2"]?["files"] ?? .null
        $0.newCopyOnDelete = SharingProtocol.artifact("art_3", marked, isPublic: true)
    }
    await stopAfterReview(sharing)
    #expect(sharing.state == .on(try #require(try await library.publicCopy(of: item))))
    #expect(sharing.problem != nil)
    #expect(SharingProtocol.server(host) { $0.stopCalls } == ["delete"])
}

@Test @MainActor func guardedSharePreparesExactBytesBeforeTheNativeCreateAndUpdate() async throws {
    let host = "prepare-sharing-fixture.invalid"
    let first = SharingProtocol.artifact("art_1", ["index.html": "<p>Original</p>"])
    let library = try SharingProtocol.library(host, source: first)
    let item = try #require(OCArtifactItem(published: first["info"], workspace: nil))
    SharingProtocol.server(host) {
        $0.provider = "cloudflare"
        $0.guardCapability = true
        $0.settings = ["state": "active", "allowComments": false]
    }
    let sharing = OCArtifactSharing(library: library, item: item, version: 99)
    await sharing.look()
    await sharing.create()
    let firstLink = try #require(sharing.state.link)
    #expect(firstLink.version == nil) // A folder count isn't a verified published revision.
    #expect(SharingProtocol.server(host) { $0.writes } == ["prepare", "create"])
    SharingProtocol.server(host) {
        let second = SharingProtocol.artifact("art_1", ["index.html": "<p>New bytes</p>"])
        $0.artifacts["art_1"] = second
        $0.writes.removeAll()
    }
    await sharing.look()
    try #require(sharing.isOld)
    SharingProtocol.server(host) { $0.changeLinkOnPrepare = true }
    await sharing.update(firstLink)
    #expect(SharingProtocol.server(host) { $0.writes } == ["prepare"])
    #expect(sharing.problem != nil)
    let refreshed = try #require(sharing.state.link)
    SharingProtocol.server(host) { ($0.changeLinkOnPrepare, $0.writes) = (false, []) }
    await sharing.update(refreshed)
    #expect(SharingProtocol.server(host) { $0.writes } == ["prepare", "art_2"])
    #expect(sharing.state.link?.id == firstLink.id)
    #expect(sharing.state.link?.entry != firstLink.entry)
}

@Test func publicIntentDigestMatchesServerByteFraming() {
    let files = ["index.html": Data("é\n".utf8), "a.png": Data([0, 255, 17])]
    #expect(OCPublicCopy.bundleDigest(entry: "index.html", files: files) ==
            "a50c5fd9774a11667c1036d7986dab7ba50f7901ff4a04fe536995b6d206221c")
}

@Test @MainActor func guardedShareHashesTheExactOmittedBytesFromTheReview() async throws {
    for changed in [false, true] {
        let host = "guarded-blob-\(changed)-sharing-fixture.invalid"
        var source = SharingProtocol.artifact("art_1", ["index.html": "<img src=\"./map.png\">"])
        source["omitted"] = ["map.png": 3]
        let library = try SharingProtocol.library(host, source: source)
        let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
        SharingProtocol.server(host) {
            $0.provider = "cloudflare"
            $0.guardCapability = true
            $0.settings = ["state": "active", "allowComments": false]
            $0.viewFiles["map.png"] = Data([0, 127, 255])
        }
        let snapshot = OCPublishedSnapshot(source)
        let displayed = OCArtifactPreviewFiles(snapshot)
        _ = try await displayed.open("map.png", in: item, library: library)
        if changed { SharingProtocol.server(host) { $0.viewFiles["map.png"] = Data([0, 127, 254]) } }
        let sharing = OCArtifactSharing(library: library, item: item, version: nil, seen: snapshot, seenFiles: displayed)
        await sharing.look()
        await sharing.create()
        #expect(SharingProtocol.server(host) { $0.writes } == (changed ? ["prepare"] : ["prepare", "create"]))
        #expect((sharing.state.link != nil) == !changed)
    }
}

@Test @MainActor func guardedCopyNeverBecomesLegacyAfterLosingThePrivateMethod() async throws {
    let host = "lost-guard-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Original</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let first = OCArtifactSharing(library: library, item: item, version: nil)
    SharingProtocol.server(host) {
        $0.provider = "cloudflare"
        $0.guardCapability = true
        $0.settings = ["state": "active", "allowComments": false]
    }
    await first.look()
    await first.create()
    let reviewed = try #require(first.state.link)
    let unverifiedStates: [OCValue?] = [nil, ["state": "legacy", "allowComments": false]]
    for unverified in unverifiedStates {
        SharingProtocol.server(host) { $0.settings = unverified; $0.writes = [] }
        let reopened = OCArtifactSharing(library: library, item: item, version: nil)
        await reopened.look()
        #expect(reopened.state == .unknown && reopened.state.link == nil)
        await reopened.update(reviewed)
        await stopAfterReview(reopened)
        #expect(SharingProtocol.server(host) { $0.writes.isEmpty && $0.stopCalls.isEmpty })
    }
    SharingProtocol.server(host) { $0.settings = ["state": "closed", "allowComments": false] }
    let closed = OCArtifactSharing(library: library, item: item, version: nil)
    await closed.look()
    #expect(closed.state == .closedPending && closed.state.link == nil)
}

@Test(arguments: [false, true]) @MainActor
func sharingOffersAnUpdateWhenOnlyTheLandingPageChanges(guarded: Bool) async throws {
    let host = "landing-\(guarded)-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>First</p>", "after.html": "<p>Second</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    SharingProtocol.server(host) {
        if guarded {
            $0.provider = "cloudflare"
            $0.guardCapability = true
            $0.settings = ["state": "active", "allowComments": false]
        }
    }
    let sharing = OCArtifactSharing(library: library, item: item, version: nil)
    await sharing.look()
    await sharing.create()
    #expect(!sharing.isOld)
    let previous = try #require(sharing.state.link)
    SharingProtocol.server(host) { $0.artifacts["art_1"]?["info"]["entry"] = "after.html" }
    await sharing.look()
    #expect(sharing.isOld)
    #expect(sharing.state.link == previous)
}

@Test(arguments: [false, true]) @MainActor
func sharingDoesNotPublishCanonicallyEquivalentButByteDifferentSource(guarded: Bool) async throws {
    let host = "different-unicode-bytes-\(guarded)-sharing-fixture.invalid"
    let rendered = "<p>e\u{301}</p>", changed = "<p>\u{e9}</p>"
    #expect(rendered == changed)
    #expect(Data(rendered.utf8) != Data(changed.utf8))
    let reviewed = SharingProtocol.artifact("art_1", ["index.html": .string(rendered)])
    let now = SharingProtocol.artifact("art_1", ["index.html": .string(changed)])
    let library = try SharingProtocol.library(host, source: now)
    let item = try #require(OCArtifactItem(published: now["info"], workspace: nil))
    SharingProtocol.server(host) {
        if guarded { $0.provider = "cloudflare"; $0.guardCapability = true }
    }
    let sharing = OCArtifactSharing(library: library, item: item, version: nil, seen: OCPublishedSnapshot(reviewed))
    await sharing.look()
    await sharing.create()
    #expect(sharing.problem != nil)
    #expect(SharingProtocol.server(host) { $0.writes.isEmpty })
}

@Test @MainActor func openingAGuardedCopyDirectlyDoesNotBypassTheOriginalShareState() async throws {
    let host = "guarded-copy-direct-sharing-fixture.invalid"
    let copy = try OCPublicCopy(title: "Plan", entry: "index.html", files: ["index.html": "<p>Original</p>"])
    var published: OCValue? = SharingProtocol.artifact("art_1",
        .object(copy.marked(of: "art_source", version: nil).mapValues(OCValue.string)), isPublic: true)
    SharingProtocol.makeGuarded(&published)
    let source = try #require(published)
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: nil)
    await sharing.look()
    #expect(sharing.state == .unknown && sharing.state.link == nil)
}

@Test(arguments: [false, true]) @MainActor
func confirmingStopAfterRefreshDoesNotTouchTheReplacement(cleanupRetry: Bool) async throws {
    let host = "confirmation-membership-\(cleanupRetry)-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Review A</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: nil)
    await createAfterReview(sharing)
    if cleanupRetry {
        SharingProtocol.server(host) {
            SharingProtocol.makeGuarded(&$0.artifacts["art_2"])
            $0.guardedStop = true
            $0.settings = ["state": "active", "allowComments": false]
            $0.providerMissing = true
        }
        await sharing.look()
        await stopAfterReview(sharing)
        try #require(sharing.state == .closedPending)
    }
    let stop = sharing.reviewStop()
    let cleanup = sharing.reviewCleanup()
    SharingProtocol.server(host) {
        let files = $0.artifacts["art_2"]?["files"] ?? .null
        $0.artifacts["art_2"] = nil
        $0.artifacts["art_3"] = SharingProtocol.artifact("art_3", files, isPublic: true)
        SharingProtocol.makeGuarded(&$0.artifacts["art_3"])
        $0.settings = ["state": "active", "allowComments": false]
        $0.providerMissing = false
        $0.stopCalls = []
    }
    await sharing.look()
    try #require(sharing.state.link?.id == "art_3")
    if cleanupRetry {
        await sharing.retryCleanup(try #require(cleanup))
    } else {
        await sharing.stop(try #require(stop))
    }
    #expect(SharingProtocol.server(host) { $0.stopCalls.isEmpty && $0.artifacts["art_3"] != nil })
    #expect(sharing.state.link?.id == "art_3")
    #expect(sharing.problem == "A newer link was not closed. Review it before stopping it.")
}

@Test(arguments: ["catalog-offline", "settings-timeout", "already-closed"]) @MainActor
func staleCleanupWithoutVerifiedReplacementReportsOnlyAStatusChange(mode: String) async throws {
    let host = "cleanup-unknown-\(mode)-sharing-fixture.invalid"
    let source = SharingProtocol.artifact("art_1", ["index.html": "<p>Review A</p>"])
    let library = try SharingProtocol.library(host, source: source)
    let item = try #require(OCArtifactItem(published: source["info"], workspace: nil))
    let sharing = OCArtifactSharing(library: library, item: item, version: nil)
    await createAfterReview(sharing)
    SharingProtocol.server(host) {
        SharingProtocol.makeGuarded(&$0.artifacts["art_2"])
        $0.settings = ["state": "closed", "allowComments": false]
    }
    await sharing.look()
    let cleanup = try #require(sharing.reviewCleanup())
    let reads = SharingProtocol.server(host) { $0.settingsReads }
    SharingProtocol.server(host) {
        if mode == "catalog-offline" {
            $0.listStatus = 503
        } else {
            let files = $0.artifacts["art_2"]?["files"] ?? .null
            $0.artifacts["art_2"] = nil
            $0.artifacts["art_3"] = SharingProtocol.artifact("art_3", files, isPublic: true)
            SharingProtocol.makeGuarded(&$0.artifacts["art_3"])
            if mode == "settings-timeout" { $0.settingsStatus = 504 }
        }
    }
    await sharing.look()
    await sharing.retryCleanup(cleanup)
    #expect(SharingProtocol.server(host) { $0.stopCalls.isEmpty })
    if mode == "catalog-offline" {
        #expect(SharingProtocol.server(host) { $0.artifacts["art_2"] != nil })
    } else {
        #expect(SharingProtocol.server(host) { $0.artifacts["art_3"] != nil && $0.settingsReads > reads })
    }
    #expect(sharing.state == (mode == "already-closed" ? .closedPending : .unknown))
    #expect(sharing.problem == "Sharing status changed. Review the link before trying again.")
}

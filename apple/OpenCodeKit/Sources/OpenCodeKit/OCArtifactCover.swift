import SwiftUI
import WebKit

/// The colors of a document, from its channel. Pages made with the artifacts plugin have the same ones.
enum OCArtifactTone: String, CaseIterable, Sendable {
    // The names in packages/opencode-artifacts-plugin/scenes.mjs.
    case clay, sage, lake, dusk, ochre, slate

    init(channelColor: String?) {
        self = switch channelColor {
        case "red", "orange": .clay
        case "yellow": .ochre
        case "green", "teal": .sage
        case "blue": .lake
        case "indigo", "purple", "pink": .dusk
        default: .slate
        }
    }

    /// The page and the color on it.
    func colors(night: Bool) -> (paper: UInt32, accent: UInt32) {
        switch self {
        case .clay: night ? (0x1A1512, 0xED906A) : (0xF9F8F5, 0xA73F1A)
        case .sage: night ? (0x131814, 0x9FCB98) : (0xF8F9F5, 0x3B6B43)
        case .lake: night ? (0x12181B, 0x8CC4DD) : (0xF7F9F9, 0x1F5F80)
        case .dusk: night ? (0x19151A, 0xDBA3CC) : (0xF9F7F8, 0x7A3F6B)
        case .ochre: night ? (0x1A1711, 0xE3B565) : (0xFAF8F3, 0x85560C)
        case .slate: night ? (0x15171A, 0xB3BFD0) : (0xF8F8F8, 0x4A5568)
        }
    }
}

/// What the Artifacts page knows about the pages and decks it has shown, so a tile doesn't open its page again.
@MainActor @Observable final class OCDeckCovers {
    static let shared = OCDeckCovers()

    struct Key: Hashable {
        let server: UUID
        let item: OCArtifactItem.Source
        let updated: Date?
        let night: Bool
        let revision: Int
    }
    private struct Deck: Hashable {
        let server: UUID
        let item: OCArtifactItem.Source
    }

    private var counts: [Deck: Int] = [:]
    @ObservationIgnored private var pictures: [Key: Image] = [:]
    private(set) var revision = 0

    func refresh() {
        pictures.removeAll(keepingCapacity: true)
        revision &+= 1
    }

    func count(_ item: OCArtifactItem, server: UUID) -> Int? { counts[Deck(server: server, item: item.source)] }

    /// Nil when it isn't a deck, or stopped being one.
    func note(_ count: Int?, for key: Key) {
        guard key.revision == revision else { return }
        let deck = Deck(server: key.server, item: key.item)
        if counts[deck] != count { counts[deck] = count }
    }

    func picture(_ key: Key) -> Image? { pictures[key] }

    /// The pages that wait to be photographed. A few at a time, because each of them runs.
    private var waiting: [UUID] = []

    func wait(_ id: UUID) { waiting.append(id) }

    func leave(_ id: UUID) {
        if let place = waiting.firstIndex(of: id) { waiting.remove(at: place) }
    }

    func isTurn(_ id: UUID) -> Bool { waiting.prefix(3).contains(id) }

    func keep(_ picture: Image, for key: Key) {
        guard key.revision == revision else { return }
        if pictures.count >= 60 { pictures.removeAll() }
        pictures[key] = picture
    }
}

/// An artifact's picture on the Artifacts page: the page itself, a deck's first slide, or what is in the file.
struct OCArtifactCover: View {
    let library: OCArtifactLibrary
    let item: OCArtifactItem
    let channelColor: String?
    let updated: Date?
    let revision: Int
    @Environment(\.colorScheme) private var scheme
    @State private var taken: (key: OCDeckCovers.Key, image: Image)?
    /// A page that still has to be photographed.
    @State private var page: Page?
    /// The page has no picture, so its words stand in for it.
    @State private var failed: OCDeckCovers.Key?

    private struct Page {
        let id = UUID()
        let key: OCDeckCovers.Key
        let start: OCArtifactStart
        let isDeck: Bool
    }

    var body: some View {
        let key = OCDeckCovers.Key(server: library.api.scopeID, item: item.source, updated: updated,
                                   night: scheme == .dark, revision: revision)
        if item.kind != .webPage || failed == key {
            OCArtifactThumbnail(library: library, item: item, updated: updated, revision: revision)
        } else {
            let picture = taken?.key == key ? taken?.image : nil
            let isDeck = OCDeckCovers.shared.count(item, server: key.server) != nil
            // The color takes the size it is given, so the picture can't stretch its tile. It also hides the page until its picture is taken.
            Color(duetHex: OCArtifactTone(channelColor: channelColor).colors(night: key.night).paper)
                .overlay(alignment: .top) {
                    if let picture {
                        if isDeck {
                            // The whole slide shows, so its title is never cut. Its own colors fill what is left of the tile.
                            picture.resizable().scaledToFill().blur(radius: 18, opaque: true)
                        } else {
                            picture.resizable().scaledToFill()
                        }
                    }
                }
                .overlay { if isDeck { picture?.resizable().scaledToFit() } }
                .background(alignment: .topLeading) { pendingPage(for: key) }
                .clipped()
                .task(id: key) { await load(key) }
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func pendingPage(for key: OCDeckCovers.Key) -> some View {
        if let page, page.key == key, OCDeckCovers.shared.isTurn(page.id) {
            // Wide enough that a page isn't squeezed into the tile.
            OCArtifactPage(path: page.start.path, html: Data(page.start.html.utf8), read: page.start.read, slide: page.isDeck ? 0 : nil,
                           onReady: { view in Task { await photograph(view, page) } })
                .frame(width: 440, height: page.isDeck ? 247.5 : 300)
                .allowsHitTesting(false)
                .id(page.id)
        }
    }

    private func load(_ key: OCDeckCovers.Key) async {
        let covers = OCDeckCovers.shared
        guard !Task.isCancelled, key.revision == covers.revision else { return }
        page = nil
        if let ready = covers.picture(key) { return taken = (key, ready) }
        guard let start = try? await library.pageStart(item) else {
            if !Task.isCancelled { failed = key }
            return
        }
        let count = await Task.detached(priority: .userInitiated) { OCSlideDeck.count(start.html) }.value
        guard !Task.isCancelled, key.revision == covers.revision else { return }
        covers.note(count, for: key)
        let pending = Page(key: key, start: start, isDeck: count != nil)
        page = pending
        covers.wait(pending.id)
        // Also when the tile scrolls away, which ends this task.
        defer { covers.leave(pending.id) }
        var tries = 0
        while page?.id == pending.id, tries < 40 {
            guard (try? await Task.sleep(for: .milliseconds(250))) != nil else { return }
            if covers.isTurn(pending.id) { tries += 1 }
        }
        guard page?.id == pending.id else { return }
        page = nil
        if taken?.key != key { failed = key }
    }

    private func photograph(_ view: WKWebView, _ pending: Page) async {
        // Its pictures are there when the page is ready, but not yet drawn. Charts can come a moment later.
        let covers = OCDeckCovers.shared
        let key = pending.key
        for wait in [400, 1_200, 3_000] {
            try? await Task.sleep(for: .milliseconds(wait))
            guard page?.id == pending.id, key.revision == covers.revision, view.window != nil,
                  let snapshot = try? await view.takeSnapshot(configuration: nil),
                  page?.id == pending.id, key.revision == covers.revision, view.window != nil else { return }
            #if os(macOS)
            let (image, pixels) = (Image(nsImage: snapshot), snapshot.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #else
            let (image, pixels) = (Image(uiImage: snapshot), snapshot.cgImage)
            #endif
            if let pixels, OCArtifactPicture.isBlank(pixels) { continue }
            covers.keep(image, for: key)
            (taken, page) = ((key, image), nil)
            return
        }
    }
}

/// A web page as far as its cover needs it.
struct OCArtifactStart: Sendable {
    let path: String
    let html: String
    let read: OCArtifactRead
}

private extension OCArtifactLibrary {
    func pageStart(_ item: OCArtifactItem) async throws -> OCArtifactStart? {
        let bytes: Data, entry: String
        var files: [String: String] = [:], local = false
        switch item.source {
        case .file(_, let path):
            entry = path
            bytes = try await thumbnailBytes(item, path: path, rasterImage: false)
        case .published:
            let payload = try await publishedContent(item)["data"], snapshot = OCPublishedSnapshot(payload)
            guard let name = snapshot.entry else { return nil }
            (entry, files, local) = (name, snapshot.files, payload["info"]["provider"].string == "local")
            if let text = files[entry] { return start(item, entry, text, files, local) }
            guard local else { return nil }
            bytes = try await thumbnailBytes(item, path: entry, rasterImage: false)
        }
        guard let text = OCUTF8Preview.decode(bytes, limit: Self.textThumbnailLimit)?.text else { return nil }
        guard local, let whole = String(data: try await data(item, path: entry), encoding: .utf8) else {
            return start(item, entry, text, files, local)
        }
        return start(item, entry, whole, files, local)
    }

    private func start(_ item: OCArtifactItem, _ entry: String, _ html: String, _ files: [String: String], _ local: Bool) -> OCArtifactStart {
        OCArtifactStart(path: entry, html: html) { path in
            if let text = files[path] { return Data(text.utf8) }
            guard local else { throw URLError(.fileDoesNotExist) }
            return try await data(item, path: path)
        }
    }
}

import CryptoKit
import SwiftUI
import WebKit

/// An artifact with a native tool receipt in this turn.
struct OCTranscriptArtifact: Hashable, Identifiable {
    let publication: String
    let title: String?

    var id: String { publication }

    struct Placement: Equatable {
        fileprivate var primary: [String: String] = [:]
        fileprivate(set) var cards: [String: [OCTranscriptArtifact]] = [:]

        init() {}
    }

    private struct Delivery {
        var row: String
        var artifact: OCTranscriptArtifact
        var kept: Bool
        var hasReaderLink = false
    }

    static func placed(in rows: [OCMessage], on server: URL? = nil) -> [String: [Self]] {
        reconcile(rows, on: server, keeping: .init()).cards
    }

    /// A first local receipt is a delivery, even if the child published it elsewhere.
    /// Later runs need both a receipt and a visible exact reader link to share it again.
    static func reconcile(_ rows: [OCMessage], on server: URL?, keeping previous: Placement) -> Placement {
        var deliveries: [Delivery] = []
        var run: [Delivery] = []
        var awaitingReply = Set<String>()

        func finish() {
            deliveries.append(contentsOf: run)
            run.removeAll(keepingCapacity: true)
            awaitingReply.removeAll(keepingCapacity: true)
        }

        for row in rows {
            if row.type == "user" || row.type == "idle" { finish() }
            guard row.type == "assistant" else { continue }
            let parts = row.raw["content"].array
            for part in parts where part["type"] == "tool" {
                for call in calls(part) {
                    let artifact = call.artifact
                    if call.deleted { awaitingReply.remove(artifact.id) }
                    else { awaitingReply.insert(artifact.id) }
                    let kept = previous.cards[row.id]?.contains { $0.id == artifact.id } == true
                    if let index = run.firstIndex(where: { $0.artifact.id == artifact.id }) {
                        if call.deleted {
                            run.remove(at: index)
                            continue
                        }
                        if kept && !run[index].kept {
                            run[index].row = row.id
                            run[index].kept = true
                        }
                        if artifact.title != nil { run[index].artifact = artifact }
                    } else if !call.deleted {
                        run.append(.init(row: row.id, artifact: artifact, kept: kept))
                    }
                }
            }
            // A tool-call step can have a preamble and a finish reason, but it isn't the final reply.
            let failed = row.raw["error"] != .null
            guard !awaitingReply.isEmpty, failed || (row.finish != nil && row.finish != "tool-calls") else { continue }
            if row.finish == "stop", !failed {
                // Stock can continue an empty stop in the same run. Reasoning and whitespace aren't output;
                // tools and any nonblank text count even when the app hides them.
                guard parts.contains(where: {
                    $0["type"] == "tool" ||
                        ($0["type"] == "text" && $0["text"].string?.contains(where: { !$0.isWhitespace }) == true)
                }) else { continue }
                // Text before a tool is a preamble, even if the final answer is recorded in the same row.
                let start = (parts.lastIndex { $0["type"] == "tool" } ?? -1) + 1
                if let server, start < parts.count {
                    let linked = awaitingReply.intersection(visibleLinks(in: row, startingAt: start, on: server))
                    for index in run.indices where linked.contains(run[index].artifact.id) {
                        run[index].hasReaderLink = true
                    }
                }
            }
            // A quiet final answer or unsuccessful finish also closes the opportunity to re-share.
            awaitingReply.removeAll(keepingCapacity: true)
        }
        finish()

        var first: [String: String] = [:]
        for delivery in deliveries where first[delivery.artifact.id] == nil {
            first[delivery.artifact.id] = delivery.row
        }
        var next = Placement()
        next.primary = first
        for delivery in deliveries where !delivery.hasReaderLink && previous.primary[delivery.artifact.id] == delivery.row {
            // If paging finds a receipt before this provisional one, keep the card the reader
            // already has. Only retain it while the exact supporting native receipt is still present.
            next.primary[delivery.artifact.id] = delivery.row
        }
        for delivery in deliveries {
            let id = delivery.artifact.id
            if delivery.row == next.primary[id] || (delivery.hasReaderLink && delivery.row != first[id]) {
                next.cards[delivery.row, default: []].append(delivery.artifact)
            }
        }
        return next
    }

    private static func visibleLinks(in row: OCMessage, startingAt start: Int, on server: URL) -> [String] {
        let parts = row.parts
        let joined = parts.filter { $0.type == "text" }.compactMap(\.text).joined()
        guard joined.contains("/api/experimental/artifacts/") else { return [] }
        let final = parts.dropFirst(start).filter { $0.type == "text" }
        let finalText = final.compactMap(\.text).joined()
        // A quiet wrapper can span several native parts. Links must also be
        // visible in their own displayed part, not in removed action markup.
        guard !OCReplyFollowUpText.isQuiet(joined, streaming: false),
              !OCReplyFollowUpText.isQuiet(finalText, streaming: false) else { return [] }
        let visible = final.flatMap { part in
            row.words(in: part).map { links(in: $0, on: server) } ?? []
        }
        // If a native part splits a control line, stitching it back together
        // can rule out a URL without promoting anything that isn't in a bubble.
        guard !visible.isEmpty, final.count > 1,
              let markup = OCReplyMarkup.actions(in: finalText, streaming: false) else { return visible }
        let allowed = Set(links(in: markup.display, on: server))
        return visible.filter(allowed.contains)
    }

    private static func links(in text: String, on server: URL) -> [String] {
        OCTranscriptBlock.parse(text).flatMap { block -> [AttributedString] in
            switch block {
            case .prose(let line), .item(_, _, let line), .heading(_, let line), .quote(let line):
                return [OCTranscriptBlock.styled(line, files: true, detectBareLinks: false)]
            case .table(let table):
                return ([table.header] + table.rows).flatMap { $0 }.map {
                    OCTranscriptBlock.styled($0, files: true, detectBareLinks: false)
                }
            default:
                return []
            }
        }.flatMap { words -> [String] in
            words.runs.compactMap { run -> String? in
                guard run.inlinePresentationIntent?.contains(.code) != true,
                      run.inlinePresentationIntent?.contains(.strikethrough) != true,
                      let link = run.link else { return nil }
                return OCArtifactViewLink.publication(link, on: server)
            }
        }
    }

    private static func calls(_ part: OCValue) -> [(artifact: Self, deleted: Bool)] {
        guard part["type"].string == "tool", let name = part["name"].string else { return [] }
        let state = part["state"]
        if name == "execute" {
            return state["metadata"]["toolCalls"].array.compactMap { call in
                Self.call(call["tool"].string ?? "", state: call, text: nil)
            }
        }
        return [call(name, state: state, text: state["content"].array.first?["text"].string)].compactMap { $0 }
    }

    private static func call(_ name: String, state: OCValue, text: String?) -> (artifact: Self, deleted: Bool)? {
        let action = name.replacingOccurrences(of: "opencode.", with: "").replacingOccurrences(of: "opencode_", with: "")
        guard ["artifact_create", "artifact_update", "artifact_delete"].contains(action),
              state["status"].string == "completed" else { return nil }
        let receipt = state["metadata"]["unboundArtifact"]
        // Older direct receipts have an immutable reader route at the end of their output.
        let said: OCValue? = if let match = text?.firstMatch(of: /\((art_[A-Za-z0-9_-]+) via [^()\n]+\): (\/api\/experimental\/artifacts\/[A-Za-z0-9_-]+\/view\/)\s*$/),
                                OCArtifactViewLink.publication(inPath: String(match.2)) == String(match.1) {
            .string(String(match.1))
        } else { nil }
        guard let publication = [receipt["id"], state["input"]["id"], said ?? .null].lazy
            .compactMap({ OCArtifactItem.publicationID(["id": $0]) }).first else { return nil }
        let title = receipt["title"].string ?? state["input"]["title"].string
        return (Self(publication: publication, title: title), action == "artifact_delete")
    }
}

/// What a card shows of its artifact.
struct OCArtifactGlance {
    enum Picture {
        case page(path: String, html: Data, slides: Int?, read: OCArtifactRead)
        case table(OCTable)
        /// The Make list's own picture: an image, the first words, or the file's symbol.
        case plain
    }

    let item: OCArtifactItem
    let picture: Picture
    let kind: String
    let symbol: String
    /// Changes with any of the artifact's files, so a picture never outlives what it shows.
    let version: String

    init?(_ data: OCValue, library: OCArtifactLibrary) {
        guard let item = OCArtifactItem(published: data["info"], workspace: nil),
              let entry = data["info"]["entry"].string else { return nil }
        self.item = item
        let files = data["files"].object.compactMapValues(\.string)
        let local = data["info"]["provider"].string == "local"
        let text = files[entry]
        var digest = SHA256()
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            digest.update(data: Data("\(path)\n\(text.utf8.count)\n\(text)".utf8))
        }
        version = Data(digest.finalize()).base64EncodedString() + "\(item.updated?.timeIntervalSince1970 ?? 0)"
        if let text, OCArtifactSandbox.isPage(entry) {
            let slides = OCSlideDeck.count(text)
            let read: OCArtifactRead = { path in
                if let text = files[path] { return Data(text.utf8) }
                guard local else { throw URLError(.fileDoesNotExist) }
                return try await library.data(item, path: path)
            }
            picture = .page(path: entry, html: Data(text.utf8), slides: slides, read: read)
            let works = text.range(of: #"<(script|input|button|select)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            kind = slides.map { "\($0) slides" } ?? (works ? "Interactive page" : "Web page")
            symbol = slides == nil ? item.kind.symbol : "rectangle.on.rectangle"
        } else if let text, OCTable.covers(entry), let table = OCTable(text) {
            picture = .table(table)
            let count = table.rows.count + (table.total == nil ? 0 : 1)
            kind = count == 1 ? "Table, 1 row" : "Table, \(count) rows"
            symbol = item.kind.symbol
        } else {
            picture = .plain
            kind = item.kind.rawValue
            symbol = item.kind.symbol
        }
    }
}

/// An artifact in the conversation: a picture of what is in it, its name, and what it is.
struct OCArtifactCard: View {
    let artifact: OCTranscriptArtifact
    let workspace: OCWorkspace
    let delivery: OCArtifactItem.Delivery
    let isVisible: Bool
    let open: (OCArtifactItem) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @State private var glance: OCArtifactGlance?
    @State private var gone = false
    @State private var failed = false
    @State private var onScreen = false
    @State private var attempt = 0
    /// What the card already shows, so scrolling back to it reads nothing again.
    @State private var loaded: Reading?
    @State private var pictureFailure: PictureReading?
    @State private var retriedPicture: String?
    @State private var reviewLocation: OCMockupReview.Location?
    @State private var review: OCMockupReview.Version?
    @State private var loadedReview: ReviewReading?

    private struct Reading: Equatable {
        let server: UUID
        let revision: UInt64
        let attempt: Int
    }

    private struct PictureReading: Hashable {
        let name: String
        let attempt: Int
        let dark: Bool
    }

    private var pictureReading: PictureReading? {
        guard let loaded, let glance, case .page(let path, _, _, _) = glance.picture else { return nil }
        let name = [loaded.server.uuidString, glance.item.pinID, glance.version, path].joined(separator: ".")
        return .init(name: name, attempt: loaded.attempt, dark: scheme == .dark)
    }

    // A picture is worth one more try. If that fails too, a tap opens the artifact instead.
    private var pictureFailed: Bool {
        guard let pictureFailure, pictureFailure == pictureReading else { return false }
        return retriedPicture != pictureFailure.name
    }
    private var canRetry: Bool { failed || pictureFailed }

    private var reading: Reading? {
        guard isVisible, onScreen, workspace.isOnline else { return nil }
        return .init(server: workspace.api.scopeID, revision: workspace.artifactRevision, attempt: attempt)
    }

    private var title: String { glance?.item.title ?? artifact.title ?? "Artifact" }
    private var cardItem: OCArtifactItem {
        glance?.item ?? .init(publication: artifact.publication, linkTitle: title)
    }
    private var shownReview: OCMockupReview.Version? {
        guard !gone, review?.updated == reviewLocation?.updated else { return nil }
        return review
    }
    private var detail: String {
        if gone { return "Deleted" }
        if canRetry { return "Couldn’t load. Tap to try again." }
        if let shownReview { return shownReview.label }
        if let glance { return glance.kind }
        return workspace.isOnline ? "Opening…" : "Offline"
    }

    private struct ReviewReading: Equatable {
        let location: OCMockupReview.Location
        let revision: UInt64
    }

    private var reviewReading: ReviewReading? {
        guard reading != nil, let reviewLocation else { return nil }
        return .init(location: reviewLocation, revision: workspace.mockupReviewRevision(for: artifact.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            card
            if shownReview?.status == .approved, let item = glance?.item {
                Button("Change approval") { open(item.revisingApproval()) }
                    .buttonStyle(.plain)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accentInk)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                    .accessibilityIdentifier("message.artifact.change-approval." + artifact.id)
            }
        }
    }

    private func activate() {
        guard !gone else { return }
        if canRetry {
            if pictureFailed { retriedPicture = pictureFailure?.name }
            attempt += 1
        } else {
            open(cardItem)
        }
    }

    private var card: some View {
        Button(action: activate) {
            VStack(spacing: 0) {
                if !gone {
                    // Always the same height, so the conversation doesn't move when the picture arrives.
                    picture
                        .frame(maxWidth: .infinity).frame(height: 190, alignment: .top)
                        .background(palette.subtle)
                        .clipped()
                        // Behind another page the card stays, and that page can have a picture of the same artifact.
                        .ocArtifactGrowSource(cardItem.delivered(in: delivery.session, by: delivery.message).growSourceID,
                                              visible: isVisible)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    Rectangle().fill(palette.border).frame(height: 1)
                }
                HStack(spacing: 12) {
                    Image(systemName: glance?.symbol ?? "doc").font(.title3).foregroundStyle(palette.muted)
                        .frame(minWidth: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title).font(.callout.weight(.semibold)).foregroundStyle(palette.ink)
                        if !canRetry, shownReview?.status == .approved {
                            Label(detail, systemImage: "checkmark").font(.subheadline.weight(.semibold)).foregroundStyle(palette.ok)
                        } else {
                            Text(verbatim: detail).font(.subheadline)
                                .foregroundStyle(!canRetry && shownReview?.status == .pending ? palette.accentInk : palette.muted)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if !gone {
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(palette.faint)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .background(palette.surface)
            .clipShape(.rect(cornerRadius: 20))
            .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(palette.border, lineWidth: 1))
            .contentShape(.rect(cornerRadius: 20))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onScrollVisibilityChange(threshold: 0.05) { onScreen = $0 }
        .task(id: reading) { if let reading, reading != loaded { await load(reading) } }
        .task(id: reviewReading) { if let reviewReading, reviewReading != loadedReview { await loadReview(reviewReading) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(detail)
        .accessibilityHint(gone ? "" : canRetry ? "Tries to load the artifact again" : "Opens the artifact")
        .accessibilityAddTraits(.isButton)
        // The grouped accessibility element needs its own default action.
        .accessibilityAction { activate() }
        .accessibilityIdentifier("message.artifact." + artifact.id)
        .disabled(gone)
    }

    @ViewBuilder private var picture: some View {
        if let glance {
            switch glance.picture {
            case let .page(path, html, slides, read):
                if let pictureReading {
                    OCArtifactPicture(name: pictureReading.name, path: path, html: html, slides: slides, read: read,
                                      isVisible: isVisible && onScreen, onFailure: {
                                          guard self.pictureReading == pictureReading else { return }
                                          pictureFailure = pictureReading
                                      })
                        // A retry must start a new web view even if OpenCode returns the same files.
                        .id(pictureReading)
                }
            case .table(let table):
                OCArtifactTableGlance(table: table)
            case .plain:
                OCArtifactThumbnail(library: OCArtifactLibrary(api: workspace.api), item: glance.item,
                                    updated: glance.item.updated, revision: attempt)
            }
        } else if !failed, workspace.isOnline {
            ProgressView().frame(maxHeight: .infinity)
        }
    }

    private func load(_ reading: Reading) async {
        let library = OCArtifactLibrary(api: workspace.api)
        failed = false
        do {
            let content = try await library.publishedContent(artifact.publication)
            let next = OCArtifactGlance(content["data"], library: library)
            try Task.checkCancellation()
            glance = next
            if content["data"]["info"]["entry"].string.map(OCArtifactSandbox.isPage) == true {
                reviewLocation = .init(content, artifact: artifact.publication)
            } else { reviewLocation = nil }
            (gone, failed, loaded) = (false, next == nil, reading)
        } catch let error as OCError where error.status == 404 {
            guard !Task.isCancelled else { return }
            glance = nil
            (gone, loaded) = (true, reading)
        } catch {
            if !Task.isCancelled { failed = glance == nil }
        }
    }

    private func loadReview(_ reading: ReviewReading) async {
        let library = OCArtifactLibrary(api: workspace.api)
        guard let next = try? await library.mockupReviews(at: reading.location), !Task.isCancelled,
              reviewReading == reading else { return }
        review = next.current(updated: reading.location.updated)
        loadedReview = reading
    }
}

/// The top of a page or a deck's first slide. The page itself shows until its picture is taken, and goes away then or
/// when it leaves the screen, so a long conversation doesn't keep running pages.
struct OCArtifactPicture: View {
    /// Names one version of one artifact.
    let name: String
    let path: String
    let html: Data
    let slides: Int?
    let read: OCArtifactRead
    let isVisible: Bool
    var style: OCPageStyle?
    var fits = false
    var cropsPortrait = false
    var onFailure: (() -> Void)?
    @Environment(\.colorScheme) private var scheme
    @State private var taken: (key: String, picture: OCPictureBox)?
    @State private var room: CGSize?
    /// The page whose picture was taken for another shape of card, as on the open iPhone before it was folded.
    @State private var outgrown: String?
    /// The page, once it can be photographed.
    @State private var ready: WKWebView?
    @State private var cannotFit = false
    @State private var failedKey: String?

    static let store = NSCache<NSString, OCPictureBox>()

    static func key(_ name: String, dark: Bool) -> String { "\(name).\(dark)" }
    private var key: String { Self.key(name, dark: scheme == .dark) + (fits ? ".fitted" : "") }

    struct Fitting: Equatable, Sendable {
        let key: String
        let room: CGSize

        init?(key: String, room: CGSize?, isVisible: Bool) {
            guard isVisible, let room else { return nil }
            (self.key, self.room) = (key, room)
        }
    }

    private var fitting: Fitting? { Fitting(key: key, room: room, isVisible: isVisible) }

    var body: some View {
        let key = key
        let fitting = fitting
        // The overlay takes the room it is given. A wider picture in the layout itself would widen the whole conversation.
        Color.clear
            .overlay(alignment: fits ? .center : .topLeading) {
                if outgrown != key, let picture = picture(key) {
                    if fits {
                        OCDecisionPreviewRaster(image: picture.image, size: picture.size, cropsPortrait: cropsPortrait)
                    } else {
                        picture.image.resizable().aspectRatio(contentMode: .fill)
                    }
                } else if failedKey == key {
                    Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if isVisible {
                    OCArtifactPage(path: path, html: html, read: read, slide: slides == nil ? nil : 0,
                                   onReady: { ready = $0 }, onFailure: {
                                       ready = nil
                                       failedKey = key
                                       onFailure?()
                                   }, style: style)
                        .id(key)
                        .opacity(ready == nil || fits ? 0 : 1)
                        .overlay {
                            if fits && cannotFit { Image(systemName: "photo") }
                            else if style == nil, ready == nil || fits { ProgressView() }
                        }
                        .task(id: ready.map { ObjectIdentifier($0) }) {
                            if let ready { await take(ready, key: key) }
                        }
                        .onChange(of: key) { ready = nil; cannotFit = false }
                        .onDisappear { ready = nil }
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { room = $0 }
            .task(id: fitting) { await refit(fitting) }
    }

    private func refit(_ fitting: Fitting?) async {
        guard !fits, let fitting else { return }
        // Folding, turning and dragging a window pass through many widths.
        guard (try? await Task.sleep(for: .milliseconds(300))) != nil, !Task.isCancelled,
              self.fitting == fitting, let picture = picture(fitting.key), !Self.fits(picture.size, in: fitting.room) else { return }
        outgrown = fitting.key
    }

    private func picture(_ key: String) -> OCPictureBox? {
        taken?.key == key ? taken?.picture : Self.store.object(forKey: key as NSString)
    }

    /// A picture of the same shape only gets larger or smaller. Any other would lose a side of the page.
    nonisolated static func fits(_ picture: CGSize, in room: CGSize) -> Bool {
        guard picture.width > 0, picture.height > 0, room.width > 0, room.height > 0 else { return true }
        let ratio = (picture.width / picture.height) / (room.width / room.height)
        return abs(ratio - 1) < 0.02
    }

    private func take(_ view: WKWebView, key: String) async {
        // Pages often draw their charts a moment after they load. One that is still empty gets more time, and if it stays
        // empty the page itself keeps showing, so a card never holds on to a blank picture.
        for wait in [700, 1_500, 4_000] {
            try? await Task.sleep(for: .milliseconds(wait))
            guard !Task.isCancelled, ready === view, self.key == key, view.window != nil else { return }
            let box: OCPictureBox
            if fits {
                guard let fitted = await Self.fullPage(view), !Self.isBlank(fitted, acceptsSolidColor: true) else { continue }
                let size = CGSize(width: fitted.width, height: fitted.height)
                box = OCPictureBox(Image(decorative: fitted, scale: 1), size: size)
            } else {
                guard let picture = try? await view.takeSnapshot(configuration: nil) else { return }
                #if os(macOS)
                let (image, pixels) = (Image(nsImage: picture), picture.cgImage(forProposedRect: nil, context: nil, hints: nil))
                #else
                let (image, pixels) = (Image(uiImage: picture), picture.cgImage)
                #endif
                if let pixels, Self.isBlank(pixels) { continue }
                box = OCPictureBox(image, size: picture.size)
            }
            guard !Task.isCancelled, ready === view, self.key == key else { return }
            Self.store.countLimit = 60
            Self.store.setObject(box, forKey: key as NSString)
            (taken, ready, outgrown) = ((key, box), nil, nil)
            return
        }
        if fits, !Task.isCancelled, self.key == key { cannotFit = true }
    }

    /// A fixed-size mockup can extend below a small WebView. Capture the canvas, not just its viewport.
    static func fullPage(_ view: WKWebView) async -> CGImage? {
        let dimensions = try? await view.callAsyncJavaScript("""
        const root = document.documentElement, body = document.body;
        return [Math.max(root.scrollWidth, body?.scrollWidth ?? 0), Math.max(root.scrollHeight, body?.scrollHeight ?? 0)];
        """, arguments: [:], in: nil, contentWorld: .defaultClient)
        guard let size = dimensions as? [NSNumber], size.count == 2,
              (1...4096).contains(size[0].doubleValue), (1...4096).contains(size[1].doubleValue), !Task.isCancelled else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: size[0].doubleValue, height: size[1].doubleValue)
        let config = WKPDFConfiguration()
        config.rect = bounds
        guard let data = try? await view.pdf(configuration: config), !Task.isCancelled,
              let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider), let page = document.page(at: 1) else { return nil }
        let scale = min(2, 1_200 / max(bounds.width, bounds.height))
        let width = max(1, Int((bounds.width * scale).rounded()))
        let height = max(1, Int((bounds.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // The PDF transform centers a smaller page without enlarging it. Scale the canvas explicitly
        // so the 2× raster is all picture, not a 1× picture surrounded by transparent padding.
        context.scaleBy(x: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
        context.concatenate(page.getDrawingTransform(.mediaBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    /// One color all over. A fitted design can deliberately paint the whole canvas one color.
    nonisolated static func isBlank(_ image: CGImage, acceptsSolidColor: Bool = false) -> Bool {
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        let uniform = (0..<3).allSatisfy { part in
            let values = stride(from: part, to: pixels.count, by: 4).lazy.map { pixels[$0] }
            return (values.max() ?? 0) - (values.min() ?? 0) < 4
        }
        guard uniform else { return false }
        guard acceptsSolidColor else { return true }
        let color = pixels.prefix(3)
        return pixels[3] < 4 || color.allSatisfy { $0 < 4 } || color.allSatisfy { $0 > 251 }
    }
}

final class OCPictureBox {
    let image: Image
    let size: CGSize
    init(_ image: Image, size: CGSize) { (self.image, self.size) = (image, size) }
}

private struct OCArtifactTableGlance: View {
    let table: OCTable
    @Environment(\.duetPalette) private var palette

    var body: some View {
        // The first column names the row, and the first column of numbers says the most about it.
        let numbers = table.header.indices.dropFirst().first(where: table.isNumeric) ?? min(1, table.header.count - 1)
        VStack(spacing: 0) {
            line(table.header, numbers).font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
            ForEach(Array(table.rows.prefix(4).enumerated()), id: \.offset) { _, row in
                Divider()
                line(row, numbers).font(.subheadline).foregroundStyle(palette.ink)
            }
        }
        .padding(.horizontal, 18).padding(.top, 4)
    }

    private func line(_ row: [String], _ column: Int) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: row.first ?? "")
            Spacer(minLength: 0)
            Text(verbatim: column < row.count ? row[column] : "").monospacedDigit()
        }
        .lineLimit(1)
        .frame(minHeight: 38)
    }
}

/// Where an artifact is open: on the right, or in the whole window.
struct OCArtifactPane {
    /// Only where there is room beside it. Without that, the artifact always has the whole window.
    var expanded: Binding<Bool>?
    var showEmbeddedConversation: (() -> Void)? = nil
    let close: () -> Void

    /// Escape leaves the current presentation, not necessarily the artifact.
    func leave() {
        if let expanded, expanded.wrappedValue { expanded.wrappedValue = false }
        else { close() }
    }
}

/// Whatever is open on the right.
struct OCOpenedItem: View {
    @Environment(\.ocWindowRoom) private var room
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let opening: OCArtifactWindowPresentation
    let beside: Bool

    var body: some View {
        let pane = OCArtifactPane(expanded: beside ? Bindable(opening).expanded : nil) {
            // A delete can finish after another one was opened in this window.
            if app.workspace === workspace, app.windowPresentation(in: room)?.artifact === opening {
                app.closeArtifact(in: room)
            }
        }
        Group {
            switch opening.item {
            case .artifact(let item):
                OCOpenedArtifact(app: app, workspace: workspace, opening: opening, item: item, pane: pane)
                    .ocOnEscape { app.leaveArtifact(in: room) }
            case .pictures(let items, let start):
                NavigationStack { OCOpenedPictures(api: workspace.api, items: items, start: start, pane: pane) }
            case .drawing(let drawing):
                NavigationStack { OCOpenedDrawing(drawing: drawing, pane: pane) }
                    .ocOnEscape { app.leaveArtifact(in: room) }
            }
        }
        .environment(\.ocArtifactReading, opening.reading)
        .environment(\.ocArtifactBack, opening.back)
    }
}

struct OCOpenedArtifact: View {
    @Environment(\.ocWindowRoom) private var sceneRoom
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let opening: OCArtifactWindowPresentation
    let item: OCArtifactItem
    let pane: OCArtifactPane
    @State private var pinned: Bool
    @State private var publication: OCArtifactItem?

    init(app: OpenCodeApplication, workspace: OCWorkspace, opening: OCArtifactWindowPresentation,
         item: OCArtifactItem, pane: OCArtifactPane) {
        (self.app, self.workspace, self.opening, self.item, self.pane) = (app, workspace, opening, item, pane)
        _pinned = State(initialValue: OCArtifactPins.contains(item, profile: workspace.profile))
    }

    var body: some View {
        let current = publication ?? item
        NavigationStack {
            OCArtifactDetail(library: OCArtifactLibrary(api: workspace.api), item: item,
                             pinned: Binding { pinned } set: { value in
                                 pinned = value
                                 OCArtifactPins.set(value, item, profile: workspace.profile)
                             },
                             actions: OCArtifactActions(workspace: workspace, item: current, arrive: showChat,
                                                        reviewArrived: { showChat(); pane.close() },
                                                        changed: { name in workspace.artifactsChanged(deleting: name == nil ? current : nil) }),
                             changes: workspace.artifactRevision,
                             reviewChanges: reviewChanges,
                             showsDelivery: { workspace.showsArtifactDelivery(item.delivery) },
                             resolvedPublication: { publication = $0 },
                             pane: pane)
                .id(item.reviewFromQuestion)
                .modifier(OCVisitorFeedback(workspace: workspace, item: current, showChat: showChat,
                                            focus: Bindable(opening).visitorFocus, knownScope: opening.visitorScope, folded: folded,
                                            sharedSession: opening.visitorReview))
                #if os(iOS)
                .modifier(OCArtifactKeyboardSpace())
                #endif
        }
    }

    private var folded: Bool {
        #if os(iOS)
        pane.expanded == nil
        #else
        false
        #endif
    }

    private func showChat() {
        if let show = pane.showEmbeddedConversation { show() }
        else { app.showConversation(for: opening, in: sceneRoom) }
        // A modal covers chat even when the window would have room for a side pane.
        if pane.expanded == nil { pane.close() }
    }

    private var reviewChanges: UInt64 {
        if case .published(let id) = item.source { return workspace.mockupReviewRevision(for: id) }
        return 0
    }
}

/// The artifacts this device keeps at the top of Make.
enum OCArtifactPins {
    static func key(_ profile: String) -> String { "unbound.artifactPins." + profile }

    static func contains(_ item: OCArtifactItem, profile: String) -> Bool {
        UserDefaults.ocProfile(profile).stringArray(forKey: key(profile))?.contains(item.pinID) == true
    }

    static func set(_ pinned: Bool, _ item: OCArtifactItem, profile: String) {
        var stored = Set(UserDefaults.ocProfile(profile).stringArray(forKey: key(profile)) ?? [])
        if pinned { stored.insert(item.pinID) } else { stored.remove(item.pinID) }
        UserDefaults.ocProfile(profile).set(stored.sorted(), forKey: key(profile))
    }
}

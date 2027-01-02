import Foundation
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// The page on screen and the visitor pin evidence its own reader reported.
struct OCVisitorPageEvidence: Equatable {
    private(set) var path: String?
    private(set) var locations: [String: Bool] = [:]
    private(set) var paper: UInt32?

    mutating func show(_ path: String?) {
        guard self.path != path else { return }
        locations = [:]
        paper = nil
        self.path = path
    }

    mutating func received(path: String, locations: [String: Bool], paper: UInt32?) {
        guard self.path == path else { return }
        self.locations = locations
        self.paper = paper
    }

    mutating func navigated(failed: Bool) {
        // A navigation that fails leaves the previous page on screen. A successful
        // one reports its page through show when it is ready.
    }
}

extension OCArtifactLibrary {
    enum PageAssets: Sendable {
        case inlineSnapshot, listedAssets, providerFiles
    }

    static let textThumbnailLimit = 128 * 1_024
    static let rasterThumbnailLimit = 8 * 1_024 * 1_024

    private static let lastModifiedDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    func fileModificationDates(_ items: [OCArtifactItem]) async -> [OCArtifactItem.Source: Date] {
        await withTaskGroup(of: (OCArtifactItem.Source, Date?).self) { group in
            var files = items.lazy.filter(\.isWorkspaceFile).makeIterator()
            func enqueue(_ item: OCArtifactItem) {
                group.addTask {
                    (item.id, try? await fileModificationDate(item))
                }
            }
            for _ in 0..<6 {
                guard let item = files.next() else { break }
                enqueue(item)
            }
            var updates: [OCArtifactItem.Source: Date] = [:]
            while let (id, date) = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                updates[id] = date
                if let item = files.next() { enqueue(item) }
            }
            return updates
        }
    }

    private func fileModificationDate(_ item: OCArtifactItem) async throws -> Date? {
        guard case .file(_, let path) = item.source else { return nil }
        var request = try request(for: item, path: path)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 12
        let (_, response) = try await api.transport.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let modified = http.value(forHTTPHeaderField: "Last-Modified") else { return nil }
        return Self.lastModifiedDate.date(from: modified)
    }

    func download(_ item: OCArtifactItem, path: String) async throws -> OCMediaFile {
        let request = try request(for: item, path: path)
        let (url, response) = try await api.transport.download(for: request)
        defer { try? FileManager.default.removeItem(at: url) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              let filename = OCArtifactPath.components(path)?.last else {
            throw OCError("OpenCode did not provide the original file.")
        }
        return try OCMediaFile(filename: filename, downloaded: url)
    }

    func data(_ item: OCArtifactItem, path: String) async throws -> Data {
        let file = try await download(item, path: path)
        // The file is removed with its last reference.
        return try withExtendedLifetime(file) { try Data(contentsOf: file.url) }
    }

    /// The stock root view serves the entry directly, without the publication's file listing.
    /// Only a normal HTML document is eligible before the authoritative metadata arrives.
    func openingPage(_ item: OCArtifactItem) async throws -> OCMediaFile? {
        guard case .published(let id) = item.source else { return nil }
        var request = try api.request(Self.publishedPath + "/" + OCAPI.segment(id) + "/view/")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        let (temporary, response) = try await api.transport.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, response.mimeType == "text/html",
              let size = try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 2 * 1_024 * 1_024 else { return nil }
        return try OCMediaFile(filename: "index.html", downloaded: temporary)
    }

    func pageReader(_ item: OCArtifactItem, snapshot: OCPublishedSnapshot?,
                    previewFiles: OCArtifactPreviewFiles?, assets: PageAssets) -> OCArtifactRead {
        { path in
            if let text = snapshot?.files[path] { return Data(text.utf8) }
            guard assets != .inlineSnapshot else { throw URLError(.fileDoesNotExist) }
            if snapshot?.omitted[path] != nil, let previewFiles {
                let file = try await previewFiles.open(path, in: item, library: self)
                return try withExtendedLifetime(file) { try Data(contentsOf: file.url) }
            }
            // A page with private state can't send arbitrary path text to the paired server.
            guard assets == .providerFiles else { throw URLError(.fileDoesNotExist) }
            return try await data(item, path: path)
        }
    }

    func previewFile(_ item: OCArtifactItem, path: String, snapshot: OCPublishedSnapshot?,
                     localProvider: Bool,
                     previewFiles: OCArtifactPreviewFiles? = nil) async throws -> (file: OCMediaFile, snapshot: OCPublishedSnapshot?) {
        guard let filename = OCArtifactPath.components(path)?.last else {
            throw OCError("OpenCode returned an invalid artifact file path.")
        }
        if let text = snapshot?.files[path] {
            return (try OCMediaFile(filename: filename, bytes: Data(text.utf8)), snapshot)
        }
        if case .published = item.source, !localProvider {
            throw OCError("OpenCode omitted this file from the artifact snapshot. Open the published link to view it.")
        }
        if snapshot?.omitted[path] != nil, let previewFiles {
            return (try await previewFiles.open(path, in: item, library: self), snapshot)
        }
        return (try await download(item, path: path), snapshot)
    }

    func publicationChanged(_ item: OCArtifactItem, since snapshot: OCPublishedSnapshot) async throws -> Bool {
        let current = OCPublishedSnapshot(try await publishedContent(item)["data"])
        return !snapshot.shows(current)
    }

    func thumbnailBytes(_ item: OCArtifactItem, path: String, rasterImage: Bool) async throws -> Data {
        var request = try request(for: item, path: path)
        request.timeoutInterval = 12
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if !rasterImage {
            request.setValue("bytes=0-\(Self.textThumbnailLimit - 1)", forHTTPHeaderField: "Range")
        }
        let (bytes, response) = try await api.transport.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let response = response as? HTTPURLResponse,
              response.statusCode == 200 || (!rasterImage && response.statusCode == 206) else {
            throw OCError("OpenCode did not provide a thumbnail.")
        }
        var preview = Data()
        if !rasterImage {
            for try await byte in bytes.prefix(Self.textThumbnailLimit) {
                preview.append(byte)
            }
            return preview
        }
        let length = response.expectedContentLength
        guard length <= Self.rasterThumbnailLimit else { throw OCError("Image is too large for an inline thumbnail.") }
        for try await byte in bytes {
            guard preview.count < Self.rasterThumbnailLimit else {
                throw OCError("Image is too large for an inline thumbnail.")
            }
            preview.append(byte)
        }
        guard length < 0 || Int64(preview.count) == length else {
            throw OCError("OpenCode did not provide a complete image.")
        }
        return preview
    }

    static func rasterThumbnail(_ bytes: Data) async -> CGImage? {
        guard !Task.isCancelled, bytes.count <= rasterThumbnailLimit else { return nil }
        let decode = Task.detached(priority: .utility) {
            guard !Task.isCancelled, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  CGImageSourceGetStatus(source) == .statusComplete,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil as CGImage? }
            return artifactImage(source, size: 420)
        }
        return await withTaskCancellationHandler {
            await decode.value
        } onCancel: {
            decode.cancel()
        }
    }
}

extension OCArtifactItem {
    var isWorkspaceFile: Bool {
        if case .file = source { return true }
        return false
    }
}

private func artifactImage(_ source: CGImageSource, size: Int) -> CGImage? {
    CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: size
    ] as CFDictionary)
}

struct OCArtifactThumbnail: View {
    let library: OCArtifactLibrary
    let item: OCArtifactItem
    let updated: Date?
    let revision: Int
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @State private var loadedKey: ThumbnailKey?
    @State private var image: CGImage?
    @State private var excerpt: String?

    var body: some View {
        let key = ThumbnailKey(item: item, server: library.api.scopeID, updated: updated,
                               revision: revision)
        let excerpt = loadedKey == key ? self.excerpt : nil
        // The clear view takes the size it is given, so a filled picture can't stretch its tile.
        Color.clear
            .overlay {
                if loadedKey == key, let image {
                    Image(decorative: image, scale: 1)
                        .resizable().scaledToFill()
                } else if let excerpt {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.title)
                            .font(.system(.caption2, design: .serif, weight: .semibold))
                            .foregroundStyle(Color(duetHex: scheme == .dark ? 0xE9E4DB : 0x272420))
                            .lineLimit(1)
                        Text(verbatim: excerpt)
                            .font(.system(size: 8))
                            .foregroundStyle(Color(duetHex: scheme == .dark ? 0xA8A196 : 0x635D55))
                            .lineLimit(4)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
                } else {
                    Image(systemName: item.kind.symbol)
                        .font(.title3)
                        .foregroundStyle(palette.muted)
                }
            }
            .background(excerpt == nil ? palette.subtle : Color(duetHex: scheme == .dark ? 0x2B2824 : 0xFAF8F4))
            .clipped()
            .task(id: key) { await load(key) }
            .accessibilityHidden(true)
    }

    private func load(_ key: ThumbnailKey) async {
        guard !Task.isCancelled else { return }
        image = nil
        excerpt = nil
        defer { if !Task.isCancelled { loadedKey = key } }
        let ext = (item.filename as NSString).pathExtension.lowercased()
        let rasterImage = item.kind == .image && ext != "svg"
        let text = [OCArtifactKind.document, .webPage, .code, .spreadsheet].contains(item.kind)
            && !["pdf", "rtf", "doc", "docx", "xlsx", "ods", "numbers"].contains(ext)
        guard rasterImage || text else { return }
        do {
            let bytes: Data
            switch item.source {
            case .file(_, let path):
                bytes = try await library.thumbnailBytes(item, path: path, rasterImage: rasterImage)
            case .published:
                let payload = try await library.publishedContent(item)["data"]
                guard let entry = payload["info"]["entry"].string else { return }
                if let content = payload["files"][entry].string {
                    let limit = rasterImage ? OCArtifactLibrary.rasterThumbnailLimit : OCArtifactLibrary.textThumbnailLimit
                    guard !rasterImage || content.utf8.count <= limit else { return }
                    bytes = Data(content.utf8.prefix(limit))
                } else if payload["info"]["provider"].string == "local" {
                    bytes = try await library.thumbnailBytes(item, path: entry, rasterImage: rasterImage)
                } else { return }
            }
            try Task.checkCancellation()
            if rasterImage {
                let thumbnail = await OCArtifactLibrary.rasterThumbnail(bytes)
                try Task.checkCancellation()
                image = thumbnail
            } else if text, let preview = OCUTF8Preview.decode(bytes, limit: 4_096)?.text {
                excerpt = Self.excerpt(preview, kind: item.kind, title: item.title)
            }
        } catch {
            // The type icon stays visible while the full preview can be opened.
        }
    }

    private struct ThumbnailKey: Hashable {
        let item: OCArtifactItem
        let server: UUID
        let updated: Date?
        let revision: Int
    }

    private static func excerpt(_ text: String, kind: OCArtifactKind, title: String) -> String? {
        let source = if kind == .webPage {
            text.replacingOccurrences(of: #"(?is)<(head|style|script)\b.*?</\1>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        } else {
            text
        }
        let lines = source.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "#"))) }
            .filter { !$0.isEmpty && $0 != title }
        let summary = String(lines.prefix(4).joined(separator: " ").prefix(240))
        return summary.isEmpty ? nil : summary
    }
}

/// The original file, read from OpenCode only once a place to send it is chosen.
struct OCArtifactShare: Transferable {
    let library: OCArtifactLibrary
    let item: OCArtifactItem

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { share in
            guard case .file(_, let path) = share.item.source else {
                throw OCError("OpenCode did not provide the original file.")
            }
            let file = try await share.library.download(share.item, path: path)
            return SentTransferredFile(try OCSharedCopy.make(of: file.url, named: file.url.lastPathComponent))
        }
    }
}

/// What identifies one version of a published artifact, including omitted binary or large files.
struct OCPublishedSnapshot: Equatable, Sendable {
    let updated: OCValue
    let entry: String?
    let files: [String: String]
    let omitted: [String: OCValue]

    init(_ payload: OCValue) {
        updated = payload["info"]["time"]["updated"]
        entry = payload["info"]["entry"].string
        files = payload["files"].object.compactMapValues(\.string)
        omitted = payload["omitted"].object
    }

    /// The same pages, whatever the artifact is called by now. Of a file that OpenCode left out only the size is known,
    /// so then the time counts too.
    func shows(_ other: Self) -> Bool {
        entry == other.entry && files == other.files && omitted == other.omitted && (omitted.isEmpty || updated == other.updated)
    }
}

/// Bind a visitor release to the bytes this reader can actually show, not
/// merely the latest version reported by the sharing service.
struct OCVisitorRenderedSource: Sendable {
    let snapshot: OCPublishedSnapshot
    var archive: OCMockupReview.Archive? = nil

    nonisolated func digest(for path: String, showing page: Data, read: OCArtifactRead) async -> String? {
        guard let entry = snapshot.entry else { return nil }
        var files = (archive?.files ?? snapshot.files).mapValues { Data($0.utf8) }
        let omitted = archive?.binary ?? snapshot.omitted
        do {
            for path in omitted.keys {
                try Task.checkCancellation()
                files[path] = try await read(path)
            }
            try Task.checkCancellation()
            guard files[path] == page, files[entry] != nil else { return nil }
            return OCPublicCopy.bundleDigest(entry: entry, files: files)
        } catch { return nil }
    }
}

/// Keeps the exact versions of omitted files that reached this preview.
actor OCArtifactPreviewFiles {
    nonisolated let snapshot: OCPublishedSnapshot
    private(set) var files: [String: OCMediaFile] = [:]

    init(_ snapshot: OCPublishedSnapshot) { self.snapshot = snapshot }

    func open(_ path: String, in item: OCArtifactItem, library: OCArtifactLibrary) async throws -> OCMediaFile {
        if let file = files[path] { return file }
        let downloaded = try await library.download(item, path: path)
        try Task.checkCancellation()
        let file = files[path] ?? downloaded
        files[path] = file
        return file
    }
}

extension EnvironmentValues {
    /// The status column beside the chat belongs to the app dock, not the artifact's toolbar.
    @Entry var ocArtifactToolbarInHeader = false
}

/// A transcript entrance needs positive proof for the current deletion event.
/// Independent Make and library entrances do not inherit the message mask.
struct OCArtifactReviewDelivery: Equatable {
    let delivery: OCArtifactItem.Delivery?
    private var confirmedAt: UInt64?

    init(_ delivery: OCArtifactItem.Delivery?) { self.delivery = delivery }

    mutating func confirm(visible: Bool, at revision: UInt64) { confirmedAt = visible ? revision : nil }

    func allowsReview(at revision: UInt64) -> Bool { delivery == nil || confirmedAt == revision }
}

struct OCArtifactDetail: View {
    let library: OCArtifactLibrary
    let item: OCArtifactItem
    var pinned: Binding<Bool>? = nil
    /// Missing where an artifact can only be read.
    var actions: OCArtifactActions? = nil
    /// Counts OpenCode's artifact events, so an open artifact follows the agent's changes.
    var changes: UInt64 = 0
    var reviewChanges: UInt64 = 0
    var showsDelivery: (() -> Bool)? = nil
    var resolvedPublication: ((OCArtifactItem) -> Void)? = nil
    let pane: OCArtifactPane
    @Environment(\.ocArtifactReading) private var reading
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocArtifactToolbarInHeader) private var toolbarInHeader
    @Environment(\.ocArtifactCommentCovered) private var commentCovered
    @Environment(\.ocVisitorPage) private var visitorComments
    @State private var paths = [String]()
    @State private var localProvider = false
    @State private var publishedSnapshot: OCPublishedSnapshot?
    @State private var versions = [OCFileEntry]()
    @State private var versionsFailed = false
    @State private var selected: String?
    @State private var original: (file: OCMediaFile, snapshot: OCPublishedSnapshot?, read: UUID)?
    @State private var openingPage: OCMediaFile?
    @State private var openedQuestion: OCMockupReview.Target?
    @State private var publicationItem: OCArtifactItem?
    @State private var nextPublication: OCValue?
    @State private var coveredChanges: UInt64?
    @State private var previewFiles: OCArtifactPreviewFiles?
    @State private var shareSession: (publicAccess: OCArtifactSharing, namedAccess: OCNamedArtifactSharing)?
    @State private var loading = true
    @State private var problem: String?
    @State private var unavailablePublication: String?
    @State private var publicationAccessEpoch = UUID()
    @State private var revision = 0
    @State private var fileProblem: String?
    @State private var fileLoadID = UUID()
    @State private var showSource = false
    @State private var comments: OCArtifactComments?
    @State private var answers: OCArtifactAnswers?
    @State private var pageState: OCArtifactPageState?
    @State private var confirmResetState = false
    @State private var resetStateFailed = false
    @State private var place = OCPagePlace()
    @State private var edit: OCArtifactEdit?
    @State private var newTitle: String?
    @State private var version: Int?
    /// The text of the open file, to tell what an update changed.
    @State private var shown: String?
    /// How many slides the open file has, when it is a deck.
    @State private var slides: Int?
    /// The showing of the share panel, built from the session itself so the first tap has its content.
    @State private var sharePanel: OCSharePresentation?
    // UIKit can adapt a popover to another presentation as its size class changes.
    @State private var shareInvite: OCNamedInviteDraft?
    /// The agent changed the artifact while it was open, so the old one stays until the new one is here.
    @State private var quiet = false
    @State private var newerVersionAvailable = false
    @State private var reviewLocation: OCMockupReview.Location?
    @State private var checkedReviewDelivery: OCArtifactReviewDelivery?
    @State private var reviews = OCMockupReview.Index()
    @State private var earlierVersion: Int?
    @State private var earlierFile: (version: Int, file: OCMediaFile, path: String, archive: OCMockupReview.Archive)?
    @State private var earlierProblem: String?
    @State private var earlierAttempt = 0
    @State private var failedDeck: DeckReading?
    @State private var confirmEarlierComment = false
    @State private var confirmMoveReviewDraft = false
    @State private var leftQuestionVersion = false
    @State private var questionVersionMismatch = false
    @State private var earlierPlace = OCPagePlace()
    @State private var reviewChoice: String?
    @State private var changingApproval = false
    @State private var checkingCommentReview = false
    @State private var checkedReviewLocation: OCMockupReview.Location?
    @State private var questionLookupProblem: String?
    @State private var approvalProblem: String?
    @State private var reviewAssetProblem: String?
    @State private var reviewRenderProblem: String?
    @State private var reviewEpoch = UUID()
    @State private var reviewAssets: (version: Int, file: URL, archive: OCMockupReview.Archive)?
    @State private var renderedReview: (file: URL, archive: Int, generation: UUID?, path: String)?
    /// Measured height of the floating answers bar, so the page can keep its own bottom clear.
    @State private var answerBarHeight: CGFloat = 0

    var body: some View {
        let cached = original == nil ? savedOpeningCopy : nil
        return VStack(spacing: 0) {
            if unavailablePublication == nil, let selected, !finished || showSource {
                Group {
                    let path = earlierFile?.path ?? selected
                    if reviews.versions.count > 1 {
                        ViewThatFits(in: .horizontal) {
                            horizontalInfo(path)
                            VStack(alignment: .leading, spacing: 4) {
                                artifactMetadata
                                previewMode(path)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else {
                        horizontalInfo(path)
                    }
                }
                .padding(.leading, 20).padding(.trailing, 10).frame(minHeight: 46)
                Divider()
            }
            if showsDelivery?() == false {
                ContentUnavailableView("This artifact’s message is no longer visible.", systemImage: "doc")
            } else if let unavailablePublication {
                retryProblem(unavailablePublication) { revision += 1 }
            } else if let questionLookupProblem {
                ContentUnavailableView {
                    Label("Couldn’t verify this mockup review", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(questionLookupProblem)
                } actions: {
                    Button("Try again") { Task { await readReviews() } }.buttonStyle(.bordered)
                }
            } else if questionVersionMismatch {
                ContentUnavailableView("This review opened a different version", systemImage: "clock.arrow.circlepath",
                                       description: Text("Open the mockup’s card to see the current version."))
            } else if let earlierVersion {
                if deckFailed {
                    retryProblem(deckProblem) { earlierAttempt += 1 }
                } else if let earlierFile, earlierFile.version == earlierVersion {
                    OCArtifactFileBody(file: earlierFile.file, path: earlierFile.path, title: title, showSource: showSource,
                                       tables: [], read: earlierFile.archive.read, place: earlierPlace,
                                       answers: nil, pageState: nil, showDockSpace: true, onDeckFailure: deckFailure, onSelect: { _ in })
                        .environment(\.ocVisitorPage, nil)
                        .id(earlierFile.file.url)
                } else if let earlierProblem {
                    ContentUnavailableView("Couldn’t open this version", systemImage: "exclamationmark.triangle",
                                           description: Text(earlierProblem))
                } else {
                    ProgressView("Opening…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if deckFailed {
                retryProblem(deckProblem) { revision += 1 }
            } else if let problem, cached == nil {
                retryProblem(problem) { revision += 1 }
            } else if let fileProblem {
                ContentUnavailableView("Couldn’t open this file", systemImage: "doc", description: Text(fileProblem))
                    .accessibilityIdentifier("artifacts.detail.file-problem")
            } else if loading || problem != nil, let copy = cached ?? openingCopy {
                if let problem { savedPreviewProblem(problem) }
                // Before verification, the page can neither use private state nor make review actions.
                OCArtifactFileBody(file: copy.file, path: copy.path, title: title, showSource: false, tables: [],
                                   read: library.pageReader(item, snapshot: copy.snapshot, previewFiles: nil, assets: .inlineSnapshot),
                                   place: place, answers: nil, pageState: nil, onSelect: { _ in })
                    .environment(OCArtifactComments?.none)
                    .environment(\.ocVisitorPage, nil)
                    .id(copy.file.url)
            } else if loading {
                ProgressView("Opening…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let original {
                OCArtifactFileBody(file: original.file, path: selected ?? "", title: title, tone: finished ? OCArtifactTone(channelColor: actions?.channelColor) : nil,
                                   showSource: showSource,
                                   tables: paths.filter(OCTable.covers), read: fileReader,
                                   place: place, answers: answers, pageState: pageState, showDockSpace: reviewVersion != nil,
                                   answerBarShowing: answerDockShowing, bottomInset: answerDockShowing ? answerBarHeight : 0,
                                   prepareReviewMarks: exactReviewView,
                                   visitorSource: visitorSource(original.snapshot),
                                   onPage: reviewPageReporter(file: original.file.url, archive: reviewAssets?.version,
                                                              generation: pageState?.previewGeneration),
                                   onDeckFailure: deckFailure,
                                   onSelect: selectFile)
                    .id(pageState?.previewGeneration)
                    .id(original.file.url)
                    .id(reviewAssets?.version)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        .safeAreaInset(edge: .bottom, spacing: 0) { if !commentCovered { artifactDock } }
        .environment(earlierVersion == nil && (reviewVersion == nil || comments?.picking == true) ? comments : nil)
        .confirmationDialog("Earlier version", isPresented: $confirmEarlierComment, titleVisibility: .visible) {
            if let latest = reviews.latest { Button("Open version \(latest)") { selectReviewVersion(latest) } }
            Button("Done", role: .cancel) {}
        } message: {
            Text("Add comments to the latest version.")
        }
        .confirmationDialog("Review comments on this version?", isPresented: $confirmMoveReviewDraft, titleVisibility: .visible) {
            if let currentReviewTarget {
                Button("Review on version \(currentReviewTarget.version)") { comments?.beginReview(currentReviewTarget, movingDraft: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let prior = comments?.draftReview { Text("Your unsent comments were written on version \(prior.version).") }
            else { Text("Your unsent comments may have been written on an earlier version.") }
        }
        .confirmationDialog("Reset saved state?", isPresented: $confirmResetState, titleVisibility: .visible) {
            Button("Reset saved state", role: .destructive) {
                guard let pageState else { return }
                Task {
                    do { try await pageState.reset() }
                    catch { resetStateFailed = true }
                }
            }
        } message: {
            Text("This page will reopen from its defaults. This only clears its workspace on this device.")
        }
        .alert("Couldn’t reset saved state", isPresented: $resetStateFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Your saved workspace wasn’t cleared. Try again from File options.")
        }
        .onAppear { if comments == nil, let actions { comments = OCArtifactComments.open(item, profile: actions.profile) } }
        .onChange(of: canComment) { if !canComment, earlierVersion == nil { comments?.picking = false } }
        .modifier(OCArtifactEditing(library: library, edit: $edit) { _, name in
            if let name { newTitle = name } else { pane.close() }
            actions?.changed(name)
        })
        #if os(macOS)
        .modifier(OCMacPage(title: title) {} actions: {
            commentButton
            shareButton
            options
            OCPaneButtons(pane: pane)
        })
        #else
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        // A document opens with its title.
        .toolbar(removing: finished && !showSource ? .title : nil)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) { OCPaneButtons(pane: pane).expand }
                .ocArtifactHeaderAxis(toolbarInHeader)
            ToolbarItemGroup(placement: .primaryAction) {
                commentButton
                shareButton
                options
            }
            .ocArtifactHeaderAxis(toolbarInHeader)
            OCFinishToolbarItem { OCPaneButtons(pane: pane).close }
                .ocArtifactHeaderAxis(toolbarInHeader)
        }
        #endif
        .task(id: revision) { await load() }
        .onChange(of: openingConnection) { _, connection in
            // Retry an unverified opening, not an already interactive reader.
            guard connection?.online == true, original == nil, unavailablePublication == nil,
                  case .published = item.source else { return }
            revision += 1
        }
        .task(id: needsOpeningPage) {
            let access = publicationAccessEpoch
            guard needsOpeningPage, showsDelivery?() != false,
                  let file = try? await library.openingPage(item), !Task.isCancelled,
                  access == publicationAccessEpoch, showsDelivery?() != false, unavailablePublication == nil, problem == nil,
                  original == nil, matchesOpeningPath("index.html") else { return }
            openingPage = file
        }
        .task(id: FollowRead(change: changes, ready: original != nil, resume: newerVersionAvailable && !protectsOpenWork)) {
            await follow()
        }
        .task(id: ReviewRead(location: reviewLocation, change: reviewChanges)) { await readReviews() }
        .task(id: reviewDeliveryRead) { [read = reviewDeliveryRead] in
            guard read.delivery != nil, read.location != nil, let actions else { return }
            let visible = (try? await actions.confirmsReviewDelivery()) == true
            guard !Task.isCancelled, read == reviewDeliveryRead else { return }
            var check = OCArtifactReviewDelivery(read.delivery)
            check.confirm(visible: visible, at: read.change)
            checkedReviewDelivery = check
        }
        .task(id: EarlierReading(version: earlierVersion, attempt: earlierAttempt)) {
            if let earlierVersion { await openEarlier(earlierVersion) }
        }
        .task(id: ReviewAssetRead(version: reviewVersion?.number, file: original?.file.url)) { await readReviewAssets() }
        .onChange(of: item.changingReview, initial: true) { _, editing in changingApproval = editing == true }
        .onChange(of: reviews.latest) { _, _ in reviewChoice = nil }
        .task(id: selected) { [path = selected] in if let path { await openFile(path) } }
        .onChange(of: showSource) { _, source in
            if source { renderedReview = nil; visitorComments?.dismiss() }
            guard earlierVersion == nil, let reading, reading.path == selected, reading.source != source else { return }
            reading.source = source
            reading.changed?()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("artifacts.detail")
        .ocHiddenInAppSwitcher()
    }

    private func savedPreviewProblem(_ message: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { savedPreviewMessage(message); Spacer(minLength: 0); retryOpening }
            VStack(alignment: .leading, spacing: 8) { savedPreviewMessage(message); retryOpening }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(palette.surface)
    }

    private func savedPreviewMessage(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Showing a saved preview").font(.subheadline.weight(.semibold))
            Text(message).font(.footnote).foregroundStyle(palette.muted)
        }
    }

    private var retryOpening: some View {
        Button("Try again") { revision += 1 }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("artifacts.preview.retry")
    }

    private func retryProblem(_ message: String, retry: @escaping () -> Void) -> some View {
        ContentUnavailableView {
            Label("Couldn’t open this", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try again", action: retry)
                .buttonStyle(.bordered)
                .accessibilityIdentifier("artifacts.preview.retry")
        }
    }

    private struct EarlierReading: Equatable {
        let version: Int?
        let attempt: Int
    }

    private struct OpeningConnection: Equatable {
        let online: Bool
        let epoch: UInt64
        let greeting: UInt64
    }

    private var openingConnection: OpeningConnection? {
        actions.map {
            .init(online: $0.workspace.isOnline, epoch: $0.workspace.connectionEpoch,
                  greeting: $0.workspace.visitorChanges.connectionRevision)
        }
    }

    private struct FollowRead: Equatable {
        let change: UInt64
        let ready: Bool
        let resume: Bool
    }

    private struct DeckReading: Equatable {
        let file: URL
        let path: String
        let archive: Int?
        let generation: UUID?
        let read: UUID?
    }

    /// Use the file actually mounted in the reader, not just the publication or its selected filename.
    private var deckReading: DeckReading? {
        guard !showSource else { return nil }
        if let earlierVersion {
            guard let earlierFile, earlierFile.version == earlierVersion else { return nil }
            return .init(file: earlierFile.file.url, path: earlierFile.path, archive: earlierVersion, generation: nil, read: nil)
        }
        guard !loading, problem == nil, let original, let selected else { return nil }
        return .init(file: original.file.url, path: selected, archive: reviewAssets?.version,
                     generation: pageState?.previewGeneration, read: original.read)
    }

    private var deckProblem: String { String(localized: "The preview didn’t load.") }
    private var deckFailed: Bool { failedDeck != nil && failedDeck == deckReading }

    private var deckFailure: (() -> Void)? {
        guard let reading = deckReading else { return nil }
        return {
            guard deckReading == reading else { return }
            failedDeck = reading
        }
    }

    private var dockReady: Bool {
        original != nil && problem == nil && unavailablePublication == nil
            && !questionVersionMismatch && questionLookupProblem == nil
    }

    private var approvalDockShowing: Bool {
        dockReady && canOfferReview && comments?.pendingApproval != nil && earlierVersion == nil && !showSource
    }

    private var commentsDockShowing: Bool {
        guard dockReady, !approvalDockShowing, let comments else { return false }
        return (canOfferReview && comments.pendingReview != nil && earlierVersion == nil && !showSource)
            || (canComment && (comments.picking
                || (reviewVersion == nil && (comments.part != nil || !comments.notes.isEmpty))))
    }

    private var reviewDockShowing: Bool {
        dockReady && !approvalDockShowing && !commentsDockShowing
            && canOfferReview && reviewVersion != nil && !showSource && reviews.latest != nil
    }

    private var answerDockShowing: Bool {
        guard dockReady, !approvalDockShowing, !commentsDockShowing, !reviewDockShowing,
              earlierVersion == nil, !showSource, original != nil, let answers, answers.isVisible,
              actions != nil else { return false }
        if case .published(_) = item.source { return true }
        return false
    }

    @ViewBuilder private var artifactDock: some View {
        if approvalDockShowing, let comments, let approval = comments.pendingApproval {
            approvalReceipt(approval)
        } else if commentsDockShowing, let comments {
            let reviewing = reviewVersion
            OCCommentDock(comments: comments, reviewPath: reviewing == nil ? nil : (place.webPath ?? selected),
                          workspace: actions?.workspace, directory: actions?.workspace.artifactDictationDirectory(knownItem),
                          editorAvailable: !commentCovered && sharePanel == nil) {
                Task { await sendComments(reviewing: reviewing) }
            }
        } else if reviewDockShowing, let reviewVersion, let newest = reviews.latest {
            reviewDock(reviewVersion, newest: newest)
        } else if answerDockShowing, let answers, let actions, case .published(let id) = item.source {
            let reviewed = answers.toSend
            OCArtifactAnswerDock(answers: answers, send: {
                Task {
                    await answers.send(title: title, publication: id, rows: reviewed, chat: actions.answerChat,
                                       questions: actions.questions, actions.sendAnswers)
                }
            }, onHeightChange: { height in
                if abs(answerBarHeight - height) > 0.25 { answerBarHeight = height }
            })
        }
    }

    private func approvalReceipt(_ approval: OCMockupReview.Approval) -> some View {
        OCArtifactDock {
            if sendingApproval {
                ProgressView("Sending approval…").font(.subheadline)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Couldn’t confirm approval for version \(approval.target.version). Retry to check if it reached the chat.")
                        .foregroundStyle(palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                    OCMockupDockButton("Retry", style: .main) { Task { await sendApproval(approval) } }
                        .accessibilityIdentifier("artifacts.review.approve")
                }
            }
        }
        .accessibilityIdentifier("artifacts.mockup.review")
    }

    private var knownItem: OCArtifactItem { publicationItem ?? item }
    private var title: String { newTitle ?? knownItem.title }
    private var questionTarget: OCMockupReview.Target? { openedQuestion ?? item.reviewFromQuestion }
    private var startsEarlyPage: Bool {
        guard case .published = item.source else { return false }
        return item.openingQuestion == nil && item.reviewFromQuestion == nil && item.changingReview != true
            && (item.filename.isEmpty || ["html", "htm"].contains((item.filename as NSString).pathExtension.lowercased()))
    }
    private var needsOpeningPage: Bool {
        startsEarlyPage && original == nil && unavailablePublication == nil
            && matchesOpeningPath("index.html") && openingCopy == nil
    }
    private var openingCopy: OCArtifactOpeningCopy? {
        if let savedOpeningCopy { return savedOpeningCopy }
        guard matchesOpeningPath("index.html"), let openingPage else { return nil }
        return .init(path: "index.html", file: openingPage, snapshot: nil)
    }
    private var savedOpeningCopy: OCArtifactOpeningCopy? {
        guard unavailablePublication == nil, case .published = item.source, item.reviewFromQuestion == nil,
              item.openingQuestion == nil, item.changingReview != true,
              let copy = OCArtifactOpeningCopy.read(item, api: library.api), matchesOpeningPath(copy.path)
        else { return nil }
        return copy
    }
    private func matchesOpeningPath(_ path: String) -> Bool {
        (selected ?? reading?.path).map { $0 == path } ?? true
    }
    /// A finished document has its channel's colors. An earlier version keeps the line that says so.
    private var finished: Bool {
        guard let selected, original != nil, knownItem.kind == .document else { return false }
        return OCMarkdownPage.covers(selected) && !versions.contains { $0.path == selected }
    }
    private var renamed: OCArtifactItem { newTitle.map(knownItem.named) ?? knownItem }
    private var canOfferReview: Bool {
        guard showsDelivery?() != false else { return false }
        guard let delivery = item.delivery else { return true }
        return checkedReviewDelivery?.delivery == delivery
            && checkedReviewDelivery?.allowsReview(at: reviewDeliveryRead.change) == true
            && actions?.canOfferReview() == true
    }

    private var reviewDeliveryRead: ReviewDeliveryRead {
        let hasReview = !reviews.versions.isEmpty || questionTarget != nil
            || comments?.pendingReview != nil || comments?.pendingApproval != nil
        guard hasReview, let delivery = item.delivery, let location = reviewLocation else {
            return .init(delivery: nil, location: nil, change: 0)
        }
        return .init(delivery: delivery, location: location, change: actions?.reviewDeliveryRevision() ?? 0)
    }

    private struct ReviewDeliveryRead: Equatable {
        let delivery: OCArtifactItem.Delivery?
        let location: OCMockupReview.Location?
        let change: UInt64
    }

    private func requireVisibleDelivery(_ actions: OCArtifactActions) async throws {
        guard try await actions.confirmsReviewDelivery() else {
            throw OCError("This review is no longer available from this message.")
        }
    }

    @ViewBuilder private var artifactMetadata: some View {
        if reviews.versions.count > 1 { reviewVersions }
        else {
            Label(metadata, systemImage: knownItem.kind.symbol)
                .font(.subheadline).foregroundStyle(palette.muted).lineLimit(2)
        }
    }

    private func horizontalInfo(_ path: String) -> some View {
        HStack(spacing: 12) {
            artifactMetadata
            Spacer(minLength: 0)
            previewMode(path)
        }
    }

    @ViewBuilder private func previewMode(_ path: String) -> some View {
        if showSourceButton(path) {
            Picker("View", selection: $showSource) {
                Text("Preview").tag(false)
                Text("Source").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("artifacts.detail.source")
        }
    }

    /// Parts can be pointed at in pages, slides, tables, documents and pictures.
    private var canComment: Bool {
        guard unavailablePublication == nil, showsDelivery?() != false, actions != nil, earlierVersion == nil, !showSource, original != nil, let selected,
              comments?.pendingApproval == nil else { return false }
        if questionTarget != nil, !choseAnotherReviewVersion, !isCurrentReview { return false }
        if reviewVersion != nil, !isCurrentReview { return false }
        if !canOfferReview, reviewVersion != nil || comments?.pendingReview != nil { return false }
        let ext = (selected as NSString).pathExtension.lowercased()
        return OCArtifactSandbox.isPage(selected) || OCTable.covers(selected) || OCMarkdownPage.covers(selected)
            || (OCArtifactKind(filename: selected) == .image && ext != "svg")
    }

    @ViewBuilder private var commentButton: some View {
        if unavailablePublication == nil, showsDelivery?() != false, earlierVersion != nil, !showSource, actions != nil {
            Button("Comment", systemImage: "text.bubble") { confirmEarlierComment = true }
                .accessibilityIdentifier("artifacts.detail.comment")
        } else if canComment, let comments {
            Button(comments.picking ? "Stop choosing" : "Comment", systemImage: comments.picking ? "text.bubble.fill" : "text.bubble") {
                if comments.picking { comments.picking = false }
                else { startPickingComments() }
            }
            .tint(comments.picking ? palette.accent : nil)
            .accessibilityAddTraits(comments.picking ? .isSelected : [])
            .accessibilityIdentifier("artifacts.detail.comment")
        }
    }

    /// A share panel that is on screen, identified so each tap presents it with its session already set.
    private struct OCSharePresentation: Identifiable {
        let id = UUID()
        let publicAccess: OCArtifactSharing
        let namedAccess: OCNamedArtifactSharing
        let file: URL
    }

    @ViewBuilder private var shareButton: some View {
        if unavailablePublication == nil, showsDelivery?() != false, let earlierFile, earlierFile.version == earlierVersion {
            ShareLink(item: earlierFile.file.url) { Label("Share", systemImage: "square.and.arrow.up") }
                .accessibilityIdentifier("artifacts.detail.share")
        } else if unavailablePublication == nil, showsDelivery?() != false, earlierVersion == nil, let original, problem == nil, !loading {
            Button("Share", systemImage: "square.and.arrow.up") { openShare(snapshot: original.snapshot, file: original.file.url) }
                .accessibilityIdentifier("artifacts.detail.share")
                .popover(item: $sharePanel, arrowEdge: .bottom) { panel in
                    OCSharePanel(sharing: panel.publicAccess, file: panel.file, namedModel: panel.namedAccess, inviteDraft: $shareInvite)
                }
        }
    }

    private func openShare(snapshot: OCPublishedSnapshot?, file: URL) {
        // A dismissed panel still owns its in-flight work for this artifact and server.
        let session: (publicAccess: OCArtifactSharing, namedAccess: OCNamedArtifactSharing)
        if let existing = shareSession, existing.publicAccess.item.source == item.source,
           existing.publicAccess.library.api.scopeID == library.api.scopeID,
           shareInvite != nil || existing.publicAccess.working || existing.publicAccess.savingComments || existing.namedAccess.mutationsBusy {
            session = existing
        } else {
            let sharing = OCArtifactSharing(library: library, item: renamed, version: version, channelColor: actions?.channelColor,
                                            seen: snapshot, seenFiles: previewFiles)
            let previewVersion: OCNamedArtifactSharing.PreviewVersion?
            if exactReviewView, !showSource, let selected, selected == shownReviewPath,
               let reviewAssets, let reviewVersion {
                previewVersion = .init(number: reviewAssets.version, entry: reviewVersion.entry, archive: reviewAssets.archive)
            } else { previewVersion = nil }
            let named = OCNamedArtifactSharing(library: library, item: renamed, seen: snapshot, seenFiles: previewFiles,
                                               previewVersion: previewVersion)
            shareSession = (sharing, named)
            session = (sharing, named)
        }
        sharePanel = OCSharePresentation(publicAccess: session.publicAccess, namedAccess: session.namedAccess, file: file)
    }

    private func sendComments(reviewing: OCMockupReview.Version?) async {
        guard let comments, let actions else { return }
        guard (reviewing == nil && comments.pendingReview == nil) || canOfferReview else { return }
        if let pending = comments.pendingReview {
            let confirmed = await comments.send(title: title, files: [:], review: pending, chat: {
                throw OCError("The saved review could not be retried.")
            }) { submission in
                try await requireVisibleDelivery(actions)
                let next = try await library.decideMockup(pending, session: submission.sessionID, feedback: submission.comments)
                reviewEpoch = UUID()
                reviews = next
                await actions.arriveAtReview(submission.sessionID)
            }
            if confirmed { changingApproval = false }
            return
        }
        guard canComment, reviewing == reviewVersion else { return }
        if reviewing == nil, let location = reviewLocation, location != checkedReviewLocation {
            guard !checkingCommentReview else { return }
            checkingCommentReview = true
            defer { checkingCommentReview = false }
            do {
                let result = try await library.mockupReviews(at: location)
                guard reviewLocation == location, !Task.isCancelled else { return }
                acceptReviews(result, at: location)
                if !result.versions.isEmpty {
                    comments.cannotSendReview(String(localized: "This mockup has a review. Check your comments on the version shown, then send them."))
                    return
                }
            } catch {
                comments.cannotSendReview(OCServerSelection.explain(error))
                return
            }
        }
        var files = original?.snapshot?.files ?? [:]
        if let path = selected, files[path] == nil, let original,
           OCArtifactSandbox.isPage(path) || OCMarkdownPage.covers(path) || OCTable.covers(path),
           let text = try? String(contentsOf: original.file.url, encoding: .utf8) {
            files[path] = text
        }
        if let version = reviewing, let reviewLocation {
            guard isCurrentReview else { return }
            let ok = await comments.send(title: version.title + " · v\(version.number)", files: files,
                                         review: reviewLocation.target(version), chat: { version.session }) { submission in
                guard let target = submission.review else {
                    // A normal comment already in flight must still finish in the chat it was sent to.
                    return try await actions.send(submission)
                }
                try await requireVisibleDelivery(actions)
                let next = try await library.decideMockup(target, session: submission.sessionID, feedback: submission.comments)
                reviewEpoch = UUID()
                reviews = next
                await actions.arriveAtReview(submission.sessionID)
            }
            if ok { changingApproval = false }
        } else {
            _ = await comments.send(title: title, files: files, questions: actions.questions, chat: actions.chat) { submission in
                guard let target = submission.review else { return try await actions.send(submission) }
                try await requireVisibleDelivery(actions)
                _ = try await library.decideMockup(target, session: submission.sessionID, feedback: submission.comments)
                await actions.arriveAtReview(submission.sessionID)
            }
        }
    }

    private struct ReviewRead: Equatable {
        let location: OCMockupReview.Location?
        let change: UInt64
    }

    private struct ReviewAssetRead: Equatable {
        let version: Int?
        let file: URL?
    }

    private var reviewVersion: OCMockupReview.Version? {
        if let earlierVersion { return reviews.versions.first { $0.number == earlierVersion } }
        return reviews.versions.last { $0.updated == original?.snapshot?.updated.int }
    }

    private var isCurrentReview: Bool {
        earlierVersion == nil && reviews.current(updated: original?.snapshot?.updated.int) != nil
    }

    private var choseAnotherReviewVersion: Bool { leftQuestionVersion || reading?.leftQuestionVersion == true }

    private var currentReviewTarget: OCMockupReview.Target? {
        guard isCurrentReview, let reviewLocation, let reviewVersion else { return nil }
        return reviewLocation.target(reviewVersion)
    }

    private func startPickingComments() {
        visitorComments?.dismiss()
        guard let comments else { return }
        guard let currentReviewTarget else {
            comments.beginPicking(publicationUpdated: original?.snapshot?.updated.int)
            return
        }
        if comments.needsVersionConfirmation(currentReviewTarget) {
            confirmMoveReviewDraft = true
        } else {
            comments.beginReview(currentReviewTarget)
        }
    }

    private var exactReviewView: Bool {
        reviewAssets != nil && reviewAssets?.version == reviewVersion?.number && reviewAssets?.file == original?.file.url
    }

    private var shownReviewPath: String? {
        guard let renderedReview, renderedReview.file == original?.file.url,
              renderedReview.archive == reviewAssets?.version,
              renderedReview.generation == pageState?.previewGeneration else { return nil }
        return renderedReview.path
    }

    private func reviewPageReporter(file: URL, archive: Int?, generation: UUID?) -> ((String?, Bool) -> Void)? {
        guard let archive, archive == reviewVersion?.number, reviewAssets?.file == file else { return nil }
        return { path, failed in
            guard original?.file.url == file, reviewAssets?.version == archive,
                  generation == pageState?.previewGeneration, earlierVersion == nil, !showSource else { return }
            renderedReview = path.map { (file, archive, generation, $0) }
            if failed, reviewVersion != nil {
                reviewRenderProblem = String(localized: "Couldn’t show this version. Refresh the mockup before approving.")
            } else if let path, path != selected, reviewVersion != nil {
                reviewRenderProblem = String(localized: "Open the layout you want to approve.")
            } else { reviewRenderProblem = nil }
        }
    }

    private func readReviews() async {
        guard let location = reviewLocation else { return }
        let epoch = reviewEpoch
        do {
            let result = try await library.mockupReviews(at: location)
            guard !Task.isCancelled, reviewLocation == location, reviewEpoch == epoch else { return }
            acceptReviews(result, at: location)
        } catch {
            if !Task.isCancelled, reviewLocation == location, questionTarget != nil, !choseAnotherReviewVersion {
                questionLookupProblem = OCServerSelection.explain(error)
            }
        }
    }

    private func acceptReviews(_ result: OCMockupReview.Index, at location: OCMockupReview.Location) {
        checkedReviewLocation = location
        questionLookupProblem = nil
        let initial = reviews.versions.isEmpty
        if initial, !choseAnotherReviewVersion, let pinned = questionTarget,
           result.current(updated: location.updated)?.number != pinned.version {
            questionVersionMismatch = true
            return
        }
        reviews = result
        if initial, let current = result.current(updated: location.updated), current.status == .approved,
           let option = current.options.first(where: { $0.label == current.choice }) {
            selectFile(option.path)
        }
        if initial, let comments, comments.part != nil || !comments.notes.isEmpty,
           let current = result.current(updated: location.updated) {
            let target = location.target(current)
            if !comments.needsVersionConfirmation(target) { comments.beginReview(target) }
            else { comments.picking = false }
        }
    }

    private var sendingApproval: Bool { comments?.sendingApproval == true }

    private func reviewDock(_ version: OCMockupReview.Version, newest: Int) -> some View {
        let choice = reviewChoice ?? version.choice
        return OCMockupReviewDock(version: version, latest: newest, current: isCurrentReview,
                                  changing: changingApproval, choice: choice,
                                  verified: exactReviewView && selected == shownReviewPath &&
                                      version.canApprove(choice: choice, path: shownReviewPath),
                                  sending: sendingApproval, problem: approvalProblem ?? reviewAssetProblem ?? reviewRenderProblem,
                                  hasComments: comments?.notes.isEmpty == false || comments?.canAdd == true,
                                  change: {
                                      changingApproval = true
                                      reviewChoice = version.choice
                                      selectFile(version.options.first { $0.label == version.choice }?.path ?? version.entry)
                                  },
                                  requestChanges: startPickingComments,
                                  approve: { Task { await approve(version, choice: choice) } },
                                  backToLatest: { selectReviewVersion(newest) },
                                  select: { option in
                                      approvalProblem = nil
                                      reviewChoice = option.label
                                      if selected == option.path, place.webPath != nil {
                                          place.webPath = nil
                                          Task { await openFile(option.path) }
                                      } else { selectFile(option.path) }
                                  })
    }

    private func approve(_ version: OCMockupReview.Version, choice: String?) async {
        guard canOfferReview, !sendingApproval, isCurrentReview, exactReviewView, !showSource,
              version == reviewVersion, selected == shownReviewPath,
              version.canApprove(choice: choice, path: shownReviewPath),
              comments?.notes.isEmpty != false, comments?.part == nil,
              let reviewLocation, let comments, comments.pendingApproval == nil else { return }
        let approval = OCMockupReview.Approval(target: reviewLocation.target(version), session: version.session, choice: choice)
        do { try comments.saveApproval(approval) }
        catch { approvalProblem = OCServerSelection.explain(error); return }
        await sendApproval(approval)
    }

    private func sendApproval(_ approval: OCMockupReview.Approval) async {
        guard canOfferReview, let actions, let comments, comments.beginApprovalSend(approval) else { return }
        approvalProblem = nil
        defer { comments.endApprovalSend() }
        do {
            try await requireVisibleDelivery(actions)
            let next = try await library.decideMockup(approval.target, session: approval.session, choice: approval.choice)
            try comments.clearApproval(approval)
            reviewEpoch = UUID()
            reviews = next
            changingApproval = false
            await actions.arriveAtReview(approval.session)
        } catch {
            if error is OCMockupReview.NotAdmitted { try? comments.clearApproval(approval) }
            approvalProblem = (error as? OCMockupReview.NotAdmitted)?.localizedDescription ?? OCServerSelection.explain(error)
        }
    }

    private var reviewVersions: some View {
        HStack(spacing: 6) {
            Image(systemName: knownItem.kind.symbol).foregroundStyle(palette.muted).accessibilityHidden(true)
            if reviews.versions.count == 2, let latest = reviews.latest, reviews.versions.last?.number == latest {
                Picker("Compare versions", selection: Binding(get: { earlierVersion ?? reviewVersion?.number ?? latest },
                                                             set: selectReviewVersion)) {
                    ForEach(reviews.versions) { Text("v\($0.number)").tag($0.number) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityIdentifier("artifacts.review.versions")
            } else {
                Menu {
                    reviewVersionRows
                } label: {
                    Text("Version \(earlierVersion ?? reviewVersion?.number ?? reviews.latest ?? 1)")
                        .font(.subheadline.weight(.semibold))
                }
                .accessibilityIdentifier("artifacts.review.versions")
            }
        }
    }

    private var reviewVersionRows: some View {
        ForEach(reviews.versions.reversed()) { version in
            Button { selectReviewVersion(version.number) } label: {
                if version.number == (earlierVersion ?? reviewVersion?.number) {
                    Label(reviewVersionTitle(version), systemImage: "checkmark")
                } else { Text(reviewVersionTitle(version)) }
            }
        }
    }

    private func reviewVersionTitle(_ version: OCMockupReview.Version) -> String {
        if version.status == .approved { return version.label }
        if version.number == reviews.latest { return String(localized: "Version \(version.number) · Current") }
        return String(localized: "Version \(version.number)")
    }

    private func selectReviewVersion(_ number: Int) {
        guard !sendingApproval, comments?.sending != true else { return }
        showSource = false
        if number != (earlierVersion ?? reviewVersion?.number) { renderedReview = nil }
        if let pin = questionTarget, number == reviews.latest, number != pin.version {
            leftQuestionVersion = true
            reading?.leftQuestionVersion = true
            reading?.changed?()
        }
        approvalProblem = nil
        changingApproval = false
        if number == reviews.latest {
            earlierVersion = nil
            earlierFile = nil
            if !isCurrentReview { revision += 1 }
        } else {
            earlierVersion = number
        }
    }

    private func openEarlier(_ number: Int) async {
        guard let version = reviews.versions.first(where: { $0.number == number }), let reviewLocation else { return }
        earlierFile = nil
        earlierProblem = nil
        // Show the layout that was actually approved, not a more recent choice in the editor.
        let path = version.options.first { $0.label == version.choice }?.path ?? version.entry
        do {
            let archive = try await library.mockupRevision(at: reviewLocation, version: number)
            let file = try await OCMediaFile(filename: (path as NSString).lastPathComponent, bytes: archive.read(path))
            guard !Task.isCancelled, earlierVersion == number else { return }
            earlierPlace = OCPagePlace()
            earlierFile = (number, file, path, archive)
        } catch {
            if !Task.isCancelled, earlierVersion == number { earlierProblem = OCServerSelection.explain(error) }
        }
    }

    private func readReviewAssets() async {
        guard earlierVersion == nil, let version = reviewVersion, let reviewLocation,
              let original, original.snapshot != nil, let selected else { return }
        if reviewAssets?.version == version.number, reviewAssets?.file == original.file.url { return }
        reviewAssetProblem = nil
        do {
            let archive: OCMockupReview.Archive
            if let reviewAssets, reviewAssets.version == version.number { archive = reviewAssets.archive }
            else { archive = try await library.mockupRevision(at: reviewLocation, version: version.number) }
            let bytes = try await archive.read(selected)
            guard !Task.isCancelled, version.number == reviewVersion?.number, version.updated == reviewVersion?.updated,
                  self.original?.file == original.file else { return }
            guard try Data(contentsOf: original.file.url) == bytes else {
                throw OCError("These files changed while the mockup was opening. Refresh it before approving.")
            }
            reviewAssets = (version.number, original.file.url, archive)
        } catch {
            if !Task.isCancelled, version.number == reviewVersion?.number, version.updated == reviewVersion?.updated {
                reviewAssetProblem = OCServerSelection.explain(error)
            }
        }
    }

    private var options: some View {
        Menu {
            if finished, !showSource {
                Section(metadata) {
                    Button("Show source", systemImage: "chevron.left.forwardslash.chevron.right") { showSource = true }
                        .accessibilityIdentifier("artifacts.detail.source.show")
                }
            }
            if let pinned {
                Button(pinned.wrappedValue ? "Unpin" : "Pin",
                       systemImage: pinned.wrappedValue ? "pin.slash" : "pin") { pinned.wrappedValue.toggle() }
                    .accessibilityIdentifier("artifacts.detail.pin")
            }
            if let open = actions?.openChat { Button("Open its chat", systemImage: "bubble.left", action: open) }
            if let url = knownItem.link { Link("Open published link", destination: url) }
            if versionsFailed {
                Section("Couldn’t load earlier versions") {
                    Button("Try again", systemImage: "arrow.clockwise") { revision += 1 }
                }
            } else {
                Button(newerVersionAvailable ? "Open newer version" : "Refresh", systemImage: "arrow.clockwise") {
                    revision += 1
                }
            }
            if let pageState, pageState.hasSavedState {
                Button("Reset saved state…", systemImage: "arrow.counterclockwise", role: .destructive) { confirmResetState = true }
                    .disabled(pageState.isResetting)
                    .accessibilityIdentifier("artifacts.detail.state.reset")
            }
            if actions != nil, original != nil, showsDelivery?() != false { OCArtifactEditItems(item: renamed, edit: $edit) }
            if paths.count > 1 {
                Section("Files") {
                    ForEach(paths, id: \.self) { path in
                        Button(path) { selectFile(path) }
                    }
                }
            }
            if !versions.isEmpty {
                Section("Versions") {
                    if case .file(_, let path) = item.source {
                        Button("Current version") { selectFile(path) }
                    }
                    ForEach(versions) { version in
                        Button((version.name as NSString).deletingPathExtension) { selectFile(version.path) }
                    }
                }
            }
            if reviews.versions.count > 1 {
                Section("Versions") { reviewVersionRows }
            }
        } label: {
            Label("File options", systemImage: "ellipsis.circle")
        }
        .disabled(unavailablePublication != nil || showsDelivery?() == false)
        .accessibilityIdentifier("artifacts.detail.options")
    }

    private var metadata: String {
        if let reviewVersion { return "\(knownItem.kind.rawValue), version \(reviewVersion.number)" }
        let earlier = versions.first { $0.path == selected }.map { ($0.name as NSString).deletingPathExtension }
        let name = slides.map { "Slides · \($0)" } ?? knownItem.kind.rawValue
        let kind = version.map { $0 > 1 ? "\(name), version \($0)" : name } ?? name
        return [kind, knownItem.workspace, earlier].compactMap { $0 }.joined(separator: " · ")
    }

    private func showSourceButton(_ path: String) -> Bool {
        ["html", "htm", "svg", "md", "markdown", "csv", "tsv"].contains((path as NSString).pathExtension.lowercased())
    }

    /// A page asks for its other files here, so it never needs the server's address or credential.
    private var fileReader: OCArtifactRead {
        if let shownArchive { return shownArchive.read }
        return library.pageReader(item, snapshot: original?.snapshot, previewFiles: previewFiles, assets: pageAssets)
    }

    private var pageAssets: OCArtifactLibrary.PageAssets {
        // A page that sits directly in Artifacts shares that folder with every other artifact.
        let onlyItself = item.isWorkspaceFile && (selected.flatMap(OCArtifactPath.components)?.count ?? 0) <= 2
        let mayReadRelated = item.isWorkspaceFile ? !onlyItself : localProvider
        if answers != nil || !mayReadRelated || (reviewVersion != nil && original?.snapshot?.omitted.isEmpty == true) {
            return .inlineSnapshot
        }
        return pageState == nil ? .providerFiles : .listedAssets
    }

    private func visitorSource(_ snapshot: OCPublishedSnapshot?) -> OCVisitorRenderedSource? {
        // Some readers can request a path absent from native metadata. Those
        // pages still work, but a digest of listed files cannot verify them.
        guard let snapshot, shownArchive != nil || pageAssets != .providerFiles else { return nil }
        return .init(snapshot: snapshot, archive: shownArchive)
    }

    private var shownArchive: OCMockupReview.Archive? {
        guard let reviewAssets, reviewAssets.version == reviewVersion?.number else { return nil }
        return reviewAssets.archive
    }

    /// Reloads only when this artifact changed, because a reload starts its page over.
    private func follow() async {
        guard coveredChanges != changes, case .published = item.source, let snapshot = original?.snapshot,
              showsDelivery?() != false else { return }
        let opened = original?.file
        let startingRevision = revision
        let access = publicationAccessEpoch
        do {
            let content = try await library.publishedContent(item)
            guard !Task.isCancelled, access == publicationAccessEpoch, startingRevision == revision,
                  original?.file == opened, showsDelivery?() != false else { return }
            if snapshot.shows(OCPublishedSnapshot(content["data"])) {
                coveredChanges = changes
                newerVersionAvailable = false
                return
            }
            guard questionTarget == nil || choseAnotherReviewVersion, !keepOpenWorkspace() else { return }
            nextPublication = content
            quiet = true
            revision += 1
        } catch let error as OCError where [401, 403, 404, 410].contains(error.status ?? 0) {
            if !Task.isCancelled, access == publicationAccessEpoch, startingRevision == revision,
               original?.file == opened { publicationUnavailable(error) }
        } catch {
            // An interrupted refresh does not replace a page that is already open.
        }
    }

    private func publicationUnavailable(_ error: OCError) {
        OCArtifactOpeningCopy.forget(item, api: library.api)
        // A successful reply already in flight is not a fresh authorization check.
        publicationAccessEpoch = UUID()
        unavailablePublication = [404, 410].contains(error.status ?? 0)
            ? String(localized: "This artifact was deleted.") : OCServerSelection.explain(error)
        fileLoadID = UUID()
        openingPage = nil
        original = nil
        publishedSnapshot = nil
        nextPublication = nil
        previewFiles = nil
        earlierVersion = nil
        earlierFile = nil
        earlierProblem = nil
        reviewAssets = nil
        renderedReview = nil
        reviewLocation = nil
        sharePanel = nil
        shareInvite = nil
        shareSession = nil
        loading = false
    }

    private var protectsOpenWork: Bool {
        pageState?.isInUse == true || comments?.hasDraft == true || comments?.picking == true
            || comments?.part != nil || sharePanel != nil || shareInvite != nil || answers?.isVisible == true
            || commentCovered
    }

    private func keepOpenWorkspace() -> Bool {
        // Replacing an editor without notice could overtake a save still on its way from WebKit.
        guard protectsOpenWork else { return false }
        newerVersionAvailable = true
        return true
    }

    private func load() async {
        guard showsDelivery?() != false else { return }
        let startingFileLoad = fileLoadID
        let access = publicationAccessEpoch
        let quiet = quiet && original != nil
        self.quiet = false
        problem = nil
        if !quiet {
            newerVersionAvailable = false
            loading = true
        }
        do {
            let path: String
            switch item.source {
            case .file(_, let file):
                do {
                    let available = try await library.versions(item)
                    try Task.checkCancellation()
                    versions = available
                    versionsFailed = false
                } catch {
                    try Task.checkCancellation()
                    versionsFailed = true
                }
                let requested = selected ?? reading?.path
                path = requested.flatMap { target in target == file || versionsFailed || versions.contains { $0.path == target } ? target : nil } ?? file
            case .published(let id):
                let content: OCValue
                if let next = nextPublication {
                    nextPublication = nil
                    content = next
                } else if let first = reading?.firstPublication {
                    reading?.firstPublication = nil
                    content = first
                } else { content = try await library.publishedContent(item) }
                let payload = content["data"]
                try Task.checkCancellation()
                guard access == publicationAccessEpoch, showsDelivery?() != false else { return }
                if quiet, keepOpenWorkspace() { return }
                guard let entry = payload["info"]["entry"].string, var resolved = item.updatingPublication(payload["info"]) else {
                    throw OCError("OpenCode did not return the artifact files.")
                }
                let snapshot = OCPublishedSnapshot(payload)
                let location = OCMockupReview.Location(content, artifact: id)
                if let question = item.openingQuestion, questionTarget == nil {
                    guard let location, location.session == question.author else {
                        throw OCError("This review is no longer waiting. Open the mockup’s card to see the current version.")
                    }
                    let index = try await library.mockupReviews(at: location)
                    try Task.checkCancellation()
                    guard access == publicationAccessEpoch, showsDelivery?() != false else { return }
                    guard let target = question.target(in: index, at: location) else {
                        throw OCError("This review is no longer waiting. Open the mockup’s card to see the current version.")
                    }
                    openedQuestion = target
                    reading?.questionTarget = target
                    reading?.changed?()
                    acceptReviews(index, at: location)
                }
                if !choseAnotherReviewVersion, let pinned = questionTarget,
                   snapshot.updated.int != pinned.updated || item.source != .published(pinned.artifact) ||
                    content["location"]["directory"].string != pinned.directory {
                    throw OCError("This review opened a different version. Open the mockup’s card to see the current version.")
                }
                if let questionTarget { resolved = resolved.answeringReview(questionTarget) }
                unavailablePublication = nil
                publicationItem = resolved
                resolvedPublication?(resolved)
                if !quiet { coveredChanges = changes }
                if quiet, let original, original.snapshot?.shows(snapshot) == true {
                    coveredChanges = changes
                    newerVersionAvailable = false
                    return
                }
                publishedSnapshot = snapshot
                paths = Set(snapshot.files.keys).union(snapshot.omitted.keys)
                    .filter { OCArtifactPath.components($0) != nil }.sorted()
                localProvider = payload["info"]["provider"].string == "local"
                path = (selected ?? reading?.path).flatMap { paths.contains($0) ? $0 : nil } ?? entry
                if let directory = content["location"]["directory"].string {
                    reviewLocation = actions == nil ? nil : location
                    Task {
                        let count = await library.versionCount(id, directory: directory)
                        if !Task.isCancelled, access == publicationAccessEpoch,
                           publishedSnapshot?.updated == snapshot.updated { version = count }
                    }
                }
            }
            try Task.checkCancellation()
            if selected == path { await openFile(path, quiet: quiet, reusePreview: false) }
            else { selectFile(path) }
        } catch let error as OCError where [401, 403, 404, 410].contains(error.status ?? 0) {
            guard !Task.isCancelled, access == publicationAccessEpoch, showsDelivery?() != false else { return }
            publicationUnavailable(error)
        } catch {
            // What is on the screen stays when only its update failed.
            if !Task.isCancelled, fileLoadID == startingFileLoad, !quiet {
                problem = OCServerSelection.explain(error)
                loading = false
            }
        }
    }

    private func selectFile(_ path: String) {
        if path == selected {
            if problem != nil || fileProblem != nil { revision += 1 }
            return
        }
        fileLoadID = UUID()
        loading = true
        problem = nil
        fileProblem = nil
        sharePanel = nil
        shareInvite = nil
        original = nil
        answers = nil
        pageState = nil
        place = OCPagePlace()
        selected = path
        reading?.select(path)
        if let reading { place = reading.place }
        showSource = reading?.source ?? false
    }

    private func openFile(_ path: String, quiet: Bool = false, reusePreview: Bool = true) async {
        guard !Task.isCancelled, unavailablePublication == nil, selected == path else { return }
        let id = UUID()
        fileLoadID = id
        problem = nil
        let previous = quiet ? shown : nil
        if !quiet {
            loading = true
            fileProblem = nil
            sharePanel = nil
            shareInvite = nil
            original = nil
        }
        do {
            let files = publishedSnapshot.map { snapshot in
                if reusePreview, let previewFiles, previewFiles.snapshot == snapshot { return previewFiles }
                return OCArtifactPreviewFiles(snapshot)
            }
            let opened = try await library.previewFile(item, path: path, snapshot: publishedSnapshot,
                                                       localProvider: localProvider, previewFiles: files)
            try Task.checkCancellation()
            if fileLoadID == id, showsDelivery?() != false {
                if quiet, keepOpenWorkspace() { return }
                shown = opened.snapshot?.files[path]
                place.before = shown.flatMap { now in
                    let sent = comments?.before(path, now: now)
                    return quiet ? (previous == now ? nil : previous) : sent
                }
                slides = OCArtifactSandbox.isPage(path) ? shown.flatMap(OCSlideDeck.count) : nil
                if let answerRevision = opened.snapshot?.answerRevision(for: path), localProvider,
                   ["htm", "html"].contains((path as NSString).pathExtension.lowercased()),
                   let actions, knownItem.session != nil || item.presentingChat != nil {
                    answers = OCArtifactAnswers.open(item, profile: actions.profile, revision: answerRevision)
                } else {
                    answers = nil
                }
                if case .published = item.source, localProvider, opened.snapshot?.entry == path,
                   opened.snapshot?.files[path] != nil, let actions,
                   ["htm", "html"].contains((path as NSString).pathExtension.lowercased()) {
                    pageState = OCArtifactPageState.open(item, profile: actions.profile)
                } else {
                    pageState = nil
                }
                if original?.file != opened.file { sharePanel = nil }
                previewFiles = files
                (original, loading, fileProblem) = ((opened.file, opened.snapshot, id), false, nil)
                if quiet {
                    coveredChanges = changes
                    newerVersionAvailable = false
                }
                if item.openingQuestion == nil, item.reviewFromQuestion == nil {
                    OCArtifactOpeningCopy(path: path, file: opened.file, snapshot: opened.snapshot).save(item, api: library.api)
                }
            }
        } catch {
            if !Task.isCancelled, fileLoadID == id, !quiet {
                fileProblem = OCServerSelection.explain(error)
                loading = false
            }
        }
    }
}

#if os(iOS)
private extension ToolbarContent {
    @ToolbarContentBuilder
    func ocArtifactHeaderAxis(_ inHeader: Bool) -> some ToolbarContent {
        if #available(iOS 27.1, *) {
            axisBehavior(inHeader ? .horizontalOnly : .automatic)
        } else {
            self
        }
    }
}
#endif

private struct OCArtifactFileBody: View {
    let file: OCMediaFile
    /// Where the file is in the artifact.
    let path: String
    let title: String
    /// Only over a finished document.
    var tone: OCArtifactTone?
    let showSource: Bool
    let tables: [String]
    let read: OCArtifactRead
    let place: OCPagePlace
    let answers: OCArtifactAnswers?
    let pageState: OCArtifactPageState?
    var showDockSpace = false
    /// True only while the floating answers bar is the active dock.
    var answerBarShowing = false
    /// Room reserved at the end of the page for that bar.
    var bottomInset: CGFloat = 0
    var prepareReviewMarks = false
    var visitorSource: OCVisitorRenderedSource?
    var onPage: ((String?, Bool) -> Void)? = nil
    var onDeckFailure: (() -> Void)? = nil
    let onSelect: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(OCArtifactComments.self) private var comments: OCArtifactComments?
    @Environment(\.ocVisitorPage) private var visitorPage
    @Environment(\.duetPalette) private var palette
    @State private var image: CGImage?
    @State private var text: String?
    @State private var markdown: OCMarkdownLayout?
    @State private var truncated = false
    @State private var page: Data?
    @State private var slides: Int?
    @State private var table: OCTable?
    @State private var loaded = false
    @State private var link: URL?
    @State private var verifiedVisitorDigest: (read: VisitorRead, digest: String?)?
    @State private var visitorReader = UUID()
    @State private var visitorReading = OCVisitorPageEvidence()
    /// The page has begun to show. Its view is empty before that, for seconds when the device is busy.
    @State private var started = false
    @Environment(\.openURL) private var openURL

    private nonisolated static let pageLimit = 16 * 1_024 * 1_024
    private var ext: String { file.url.pathExtension.lowercased() }

    /// WebKit installs the mark bridge at creation. Leave it dormant on the
    /// verified archive until the owner starts choosing, without reloading it.
    private var inactiveReviewMarks: OCPageMarks? {
        guard prepareReviewMarks else { return nil }
        return .init(picking: false, marks: [], line: Color.ocMark(scheme).ocHex, ink: Color.ocMarkInk(scheme).ocHex)
    }

    private struct VisitorRead: Equatable {
        let update: Int
        let digests: Set<String>
        let fromArchive: Bool
    }

    private var visitorRead: VisitorRead? {
        guard let pins = visitorPage?.pins, !pins.isEmpty, page != nil, !showSource,
              let source = visitorSource, let update = source.snapshot.updated.int else { return nil }
        let digests = Set(pins.lazy.filter { $0.source.updated == update }.map(\.source.digest))
        guard !digests.isEmpty else { return nil }
        return .init(update: update, digests: digests, fromArchive: source.archive != nil)
    }

    private var verifiedVisitorPins: [OCPageMarks.Visitor] {
        guard let proof = verifiedVisitorDigest, let current = visitorRead, proof.read == current,
              let pins = visitorPage?.pins else { return [] }
        return pins.compactMap { $0.source.updated == current.update && $0.source.digest == proof.digest ? $0.mark : nil }
    }

    private func verifyVisitorSource(_ candidate: VisitorRead?) async {
        guard let candidate, let visitorSource, let page else { verifiedVisitorDigest = nil; return }
        let reader = read, shownPath = path
        let job = Task.detached(priority: .utility) {
            await visitorSource.digest(for: shownPath, showing: page, read: reader)
        }
        let digest = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled else { return }
        verifiedVisitorDigest = (candidate, digest)
    }

    private var renderedMarks: OCPageMarks? {
        let feedback = verifiedVisitorPins
        var layer = comments?.marks(line: .ocMark(scheme), ink: .ocMarkInk(scheme)) ?? inactiveReviewMarks
        guard !feedback.isEmpty else { return layer }
        if layer == nil { layer = .init(picking: false, marks: [], line: Color.ocMark(scheme).ocHex, ink: Color.ocMarkInk(scheme).ocHex) }
        layer?.visitors = feedback
        layer?.visitorReveal = visitorPage?.reveal
        let paint = OCVisitorCardPaint(scheme)
        layer?.visitorSurface = paint.surface.ocHex
        layer?.visitorInk = paint.ink.ocHex
        return layer
    }

    private struct VisitorEvidence: Equatable {
        let locations: [String: Bool]
        let paper: UInt32?
    }

    private var visitorEvidence: VisitorEvidence? {
        guard let visitorPage, !showSource, let visitorPath = visitorReading.path else { return nil }
        let waiting = visitorRead != nil && verifiedVisitorDigest?.read != visitorRead
        let verified = Set(verifiedVisitorPins.map(\.key))
        var locations: [String: Bool] = [:]
        for pin in visitorPage.pins {
            if pin.mark.path != visitorPath {
                locations[pin.mark.key] = false
            } else if verified.contains(pin.mark.key) {
                locations[pin.mark.key] = visitorReading.locations[pin.mark.key]
            } else if !waiting {
                // A different file or unpublished version is not a witness for the visitor's tap.
                locations[pin.mark.key] = false
            }
        }
        return .init(locations: locations, paper: visitorReading.paper)
    }

    private func openVisitorPin(_ key: String, on path: String) {
        if !showSource, verifiedVisitorPins.contains(where: { $0.key == key && $0.path == path }) { visitorPage?.open(key) }
    }

    private func noteVisitorPlacements(_ mark: OCPageMark, on path: String) {
        guard case .visitorPlacements(let locations, let paper) = mark, !showSource else { return }
        visitorReading.received(path: path, locations: locations,
                                paper: paper.flatMap { UInt32($0.dropFirst(), radix: 16) })
    }

    private func setVisitorPath(_ path: String?) {
        visitorReading.show(path)
    }

    private func resume(_ page: Data) -> OCPageResume? {
        guard place.scroll != nil || place.before != nil else { return nil }
        let before = place.webPath == nil ? place.before : nil
        return .init(scroll: place.scroll, before: before,
                     after: before == nil ? nil : String(decoding: page, as: UTF8.self), tint: palette.accentSoft.ocHex)
    }

    var body: some View {
        Group {
            if ext == "pdf" {
                OCArtifactPDF(url: file.url, place: place)
            } else if let image {
                ScrollView {
                    Image(image, scale: 1, label: Text(verbatim: file.url.lastPathComponent))
                        .resizable().scaledToFit()
                        .modifier(OCCommentableSpots(path: path))
                        .frame(maxWidth: max(1_020, CGFloat(image.width)))
                        .padding(16)
                        .frame(maxWidth: .infinity)
                }
                .modifier(OCArtifactScroll(place: place))
            } else if let page, !showSource {
                if let slides {
                    OCArtifactSlides(path: path, html: page, count: slides, read: read, place: place,
                                     answers: answers, pageState: pageState, bottomInset: bottomInset,
                                     onPage: { path, failed in
                                         setVisitorPath(failed ? nil : path)
                                         onPage?(path, failed)
                                     }, onFailure: onDeckFailure,
                                     marks: renderedMarks, onVisitor: openVisitorPin, onPlacements: noteVisitorPlacements)
                } else {
                    OCArtifactPage(path: path, html: page, read: read, startAt: place.webPath, onLink: { link = $0 },
                                   onReady: { view in
                                       let linked = view.url.flatMap { OCArtifactSandbox.path($0, entry: path) }
                                       setVisitorPath(linked ?? path)
                                       onPage?(linked, false)
                                       let next = linked == path ? nil : linked
                                       if place.webPath != next { place.scroll = nil; place.webPath = next }
                                       #if os(iOS)
                                       place.readWebScroll = { [weak view] in
                                           guard let scroll = view?.scrollView, scroll.contentSize.height > 0, scroll.zoomScale > 0 else { return nil }
                                           return max(0, (scroll.contentOffset.y + scroll.adjustedContentInset.top) / scroll.zoomScale)
                                       }
                                       #endif
                                   },
                                   // What is in the file shows in place of a page that can't open.
                                   onFailure: { setVisitorPath(nil); self.page = nil; onPage?(nil, true) },
                                   onStart: { started = true },
                                   onNavigating: { failed in
                                       visitorReading.navigated(failed: failed)
                                       onPage?(nil, failed)
                                   },
                                   marks: renderedMarks,
                                   onMark: { mark, file in
                                       if case .scroll(let y) = mark { if file == (place.webPath ?? path) { place.scroll = y } }
                                       else if case .openVisitor(let key) = mark {
                                           openVisitorPin(key, on: file)
                                       } else if case .visitorPlacements = mark {
                                           noteVisitorPlacements(mark, on: file)
                                       } else if case .showSlide = mark {}
                                       else { comments?.take(mark, path: file) }
                                   },
                                   resume: resume(page), answers: answers, pageState: pageState, bottomInset: bottomInset)
                        .opacity(started ? 1 : 0)
                        .overlay { if !started { ProgressView("Opening…") } }
                        // The floating answers bar sits over the page without resizing it.
                        .ignoresSafeArea(edges: !showDockSpace && visitorPage == nil && comments?.part == nil
                                         && (answers?.isVisible != true || answerBarShowing) ? .bottom : [])
                }
            } else if let table, !showSource {
                OCArtifactTable(table: table, title: title, tables: tables, selected: path, onSelect: onSelect, place: place)
            } else if let markdown, !showSource {
                OCArtifactMarkdownReader(layout: markdown, title: title, path: path, tone: tone, truncated: truncated, place: place)
            } else if let text, showSource {
                OCArtifactSourceReader(text: text, truncated: truncated, place: place)
            } else if let text {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if truncated {
                            Text("Showing the first 512 KiB").font(.caption).foregroundStyle(palette.muted)
                        }
                        Text(verbatim: text)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    .frame(maxWidth: 660, alignment: .leading)
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
                .modifier(OCArtifactScroll(place: place))
            } else if loaded {
                ContentUnavailableView("No preview for this file", systemImage: "doc",
                                       description: Text("Use Share in File options to open the file in another app."))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .accessibilityIdentifier("artifacts.preview")
        .task(id: visitorRead) { [candidate = visitorRead] in await verifyVisitorSource(candidate) }
        .onChange(of: showSource) { _, source in if source { setVisitorPath(nil) } }
        .onChange(of: visitorEvidence, initial: true) { _, evidence in
            if let evidence { visitorPage?.state.show(visitorReader, locations: evidence.locations, paper: evidence.paper) }
            else { visitorPage?.state.clear(visitorReader) }
        }
        .onDisappear { visitorPage?.state.clear(visitorReader) }
        .confirmationDialog("Open this link?", isPresented: Binding { link != nil } set: { if !$0 { link = nil } },
                            titleVisibility: .visible, presenting: link) { link in
            Button("Open") { openURL(link) }
        } message: { Text(verbatim: $0.absoluteString) }
        .task {
            let url = file.url
            if OCArtifactSandbox.isPage(path) {
                let opened = await Task.detached(priority: .userInitiated) { () -> (Data, Int?)? in
                    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.pageLimit,
                          let data = try? Data(contentsOf: url) else { return nil }
                    return (data, String(data: data, encoding: .utf8).flatMap(OCSlideDeck.count))
                }.value
                guard !Task.isCancelled else { return }
                page = opened?.0
                slides = opened?.1
            }
            let result = await Task.detached(priority: .userInitiated) {
                let type = UTType(filenameExtension: url.pathExtension)
                if type?.conforms(to: .image) == true, url.pathExtension.lowercased() != "svg",
                   let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    return (artifactImage(source, size: 2_500), nil as String?, false)
                }
                if let preview = try? OCUTF8Preview.read(url, limit: 512 * 1_024),
                   !preview.text.utf8.contains(0) {
                    return (nil, preview.text, preview.truncated)
                }
                return (nil, nil, false)
            }.value
            guard !Task.isCancelled else { return }
            if OCTable.covers(path), let text = result.1, !result.2 {
                table = await Task.detached(priority: .userInitiated) { OCTable(text) }.value
                guard !Task.isCancelled else { return }
            }
            if let text = result.1, OCMarkdownPage.covers(path) {
                let parsed = await Task.detached(priority: .userInitiated) { OCMarkdownLayout(text) }.value
                guard !Task.isCancelled else { return }
                markdown = parsed
            }
            (image, text, truncated) = result
            loaded = true
            if let markdown, let comments, comments.needsSettlement(path) {
                let path = path
                let parts = await Task.detached(priority: .utility) { markdown.rows.compactMap { $0.part(path: path) } }.value
                if !Task.isCancelled { comments.settle(path, parts: parts) }
            }
        }
    }
}

/// The last native offset is not observed; only a scene checkpoint writes it to disk.
struct OCArtifactScroll: ViewModifier {
    let place: OCPagePlace?
    @State private var position = ScrollPosition()

    @ViewBuilder func body(content: Content) -> some View {
        if let place {
            content.scrollPosition($position)
            .onAppear {
                if let offset = place.nativeScroll { position.scrollTo(y: offset) }
            }
            .onScrollGeometryChange(for: Double.self) { geometry in
                Double(max(0, geometry.contentOffset.y + geometry.contentInsets.top).rounded())
            } action: { _, offset in
                place.nativeScroll = offset
            }
        } else { content }
    }
}

/// A Markdown note as a reading page. Make and Files both use it.
struct OCMarkdownPage: View {
    let text: String
    /// Shown when the note has no title of its own.
    let title: String
    var path = ""
    /// The look of a finished document. Without it, the page is a plain note.
    var tone: OCArtifactTone?
    var prepared: OCMarkdownLayout?
    var width: CGFloat = 660
    var measure: ((String, OCArtifactMarkdownReader.Frame?) -> Void)?
    @State private var tablePans = OCMarkdownTablePans()
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    #if os(macOS)
    @ScaledMetric(relativeTo: .body) private var lead = 15.0
    #else
    @ScaledMetric(relativeTo: .body) private var lead = 19.0
    #endif

    private var link: Color { accent ?? palette.info }
    private var accent: Color? { tone.map { Color(duetHex: $0.colors(night: scheme == .dark).accent) } }
    private var words: Font { tone == nil ? .system(.body, design: .serif) : .body }

    nonisolated static func covers(_ filename: String) -> Bool {
        ["md", "markdown"].contains((filename as NSString).pathExtension.lowercased())
    }

    static func readingWidth(_ viewport: CGFloat) -> CGFloat { min(660, max(1, viewport - 48)) }

    var body: some View {
        let rows = (prepared ?? OCMarkdownLayout(text)).rows
        ForEach(rows) { row in
            let part = row.part(path: path)
            measured(row.id) {
                line(row).modifier(OCCommentable(part: part ?? row.inTable?.part(path: path),
                                                 gap: row.inTable == nil ? 6 : 0, showsPin: part != nil))
            }
            .padding(.bottom, row.endsBlock && row.id != rows.last?.id ? 12 : 0)
        }
    }

    @ViewBuilder private func line(_ row: OCMarkdownLayout.Row) -> some View {
        switch row.content {
        case .title:
            Text(verbatim: title)
                .font(.system(.largeTitle, design: .serif, weight: .semibold))
                .foregroundStyle(palette.ink)
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
        case .block(let block):
            markdown(block)
        case .tableRow(let table, let index):
            OCMarkdownTableRow(table: table, bodyIndex: index, width: width, open: tone != nil,
                               pan: tablePans.table(table.anchor))
                .tint(link).foregroundStyle(palette.ink)
        case .line(let line, let opens):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if let marker = line.marker {
                    Text(verbatim: marker).monospacedDigit().foregroundStyle(accent ?? palette.muted)
                        .padding(.leading, CGFloat(line.depth) * 18)
                }
                Text(OCTranscriptBlock.styled(line.text)).lineSpacing(5).textSelection(.enabled)
            }
            .font(tone != nil && opens && line.marker == nil ? .system(size: lead) : words)
            .tint(link).foregroundStyle(palette.ink)
        }
    }

    @ViewBuilder private func measured<Content: View>(_ id: String, @ViewBuilder content: () -> Content) -> some View {
        if let measure {
            content()
                .onGeometryChange(for: OCArtifactMarkdownReader.Frame.self) { proxy in
                    let viewport = NamedCoordinateSpace.named(OCArtifactMarkdownReader.viewportSpace)
                    let content = NamedCoordinateSpace.named(OCArtifactMarkdownReader.contentSpace)
                    return .init(viewport: proxy.frame(in: viewport),
                                 viewportSize: proxy.bounds(of: viewport)?.size ?? .zero,
                                 contentY: proxy.frame(in: content).minY,
                                 contentHeight: proxy.bounds(of: content)?.height ?? 0)
                } action: { measure(id, $0) }
                .onDisappear { measure(id, nil) }
        } else {
            content()
        }
    }

    /// The paragraph right under the title, which is a little larger.
    nonisolated static func opening(_ blocks: [OCTranscriptBlock]) -> Int? {
        let start = blocks.firstIndex { if case .heading(1, _) = $0 { true } else { false } }.map { $0 + 1 } ?? 0
        guard blocks.indices.contains(start), case .prose = blocks[start] else { return nil }
        return start
    }

    /// Everything that can have a comment, in the order of the page.
    var parts: [OCArtifactPart] {
        (prepared ?? OCMarkdownLayout(text)).rows.compactMap { $0.part(path: path) }
    }

    @ViewBuilder private func markdown(_ block: OCTranscriptBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(OCTranscriptBlock.styled(text))
                .font(.system(level == 1 ? .largeTitle : level == 2 ? .title2 : .title3, design: .serif, weight: .semibold))
                .padding(.top, level == 1 ? 0 : tone == nil ? 6 : 14)
                .tint(link).foregroundStyle(palette.ink).textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
        case .pictures(let pictures):
            Text(verbatim: pictures.map { $0.name.isEmpty ? $0.path : $0.name }.joined(separator: "\n"))
                .foregroundStyle(palette.muted).textSelection(.enabled)
        case .drawing(let drawing):
            OCDrawingPanel(drawing: drawing, key: "page.\(drawing.hashValue)")
        case .code(_, let text):
            ScrollView(.horizontal) {
                Text(verbatim: text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true).padding(12)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12))
        case .item(let marker, let depth, let text):
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Text(verbatim: marker).monospacedDigit().foregroundStyle(accent ?? palette.muted)
                Text(OCTranscriptBlock.styled(text)).lineSpacing(5).textSelection(.enabled)
            }
            .font(words)
            .tint(link).foregroundStyle(palette.ink)
            .padding(.leading, CGFloat(depth) * 18)
        case .quote(let text) where tone != nil:
            Text(OCTranscriptBlock.styled(text)).lineSpacing(3).textSelection(.enabled)
                .font(.system(.title3, design: .serif, weight: .medium))
                .tint(link).foregroundStyle(palette.ink)
                .padding(.vertical, 6)
        case .quote(let text):
            Text(OCTranscriptBlock.styled(text)).lineSpacing(5).textSelection(.enabled)
                .font(.system(.body, design: .serif).italic())
                .tint(palette.info).foregroundStyle(palette.muted)
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Capsule().fill(palette.border).frame(width: 3).accessibilityHidden(true) }
        case .table(let table):
            OCTranscriptTableView(table: table, open: tone != nil).tint(link).foregroundStyle(palette.ink).textSelection(.enabled)
        case .rule:
            Divider().padding(.vertical, 6).accessibilityHidden(true)
        case .prose: EmptyView() // The layout emits each reading line separately.
        }
    }
}

/// Paragraphs and list items of a Markdown note, so a wrapped item lines up under its own text.
struct OCReadingLine: Equatable, Sendable {
    var marker: String?
    var depth = 0
    var text: String

    static func parse(_ prose: String) -> [Self] {
        var lines: [Self] = []
        var open = false
        for raw in prose.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let indent = raw.prefix { $0 == " " }.count
            let body = raw.dropFirst(indent)
            if body.allSatisfy(\.isWhitespace) { open = false; continue }
            let digits = body.prefix(while: \.isNumber)
            if body.hasPrefix("• ") {
                lines.append(.init(marker: "•", depth: min(indent / 2, 4), text: String(body.dropFirst(2))))
            } else if !digits.isEmpty, digits.count <= 3, body.dropFirst(digits.count).hasPrefix(". ") {
                lines.append(.init(marker: String(digits) + ".", depth: min(indent / 2, 4), text: String(body.dropFirst(digits.count + 2))))
            } else if open, !lines.isEmpty {
                lines[lines.count - 1].text += "\n" + String(body)
            } else {
                lines.append(.init(text: String(body)))
            }
            open = true
        }
        return lines
    }
}

private struct OCArtifactPDF: OCArtifactRepresentable {
    let url: URL
    let place: OCPagePlace

    private func makePDF() -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = PDFDocument(url: url)
        if let saved = place.readPDF?() ?? place.pdf, let document = view.document,
           (0..<document.pageCount).contains(saved.page), let page = document.page(at: saved.page) {
            place.pdf = saved
            view.go(to: PDFDestination(page: page, at: CGPoint(x: saved.x, y: saved.y)))
        }
        place.readPDF = { [weak view] in
            guard let view, let document = view.document, let destination = view.currentDestination, let page = destination.page,
                  destination.point.x.isFinite, destination.point.y.isFinite else { return nil }
            return .init(page: document.index(for: page), x: destination.point.x, y: destination.point.y)
        }
        return view
    }

    #if os(macOS)
    func makeNSView(context: Context) -> PDFView { makePDF() }
    func updateNSView(_ view: PDFView, context: Context) {}
    #else
    func makeUIView(context: Context) -> PDFView { makePDF() }
    func updateUIView(_ view: PDFView, context: Context) {}
    #endif
}

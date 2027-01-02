import AVKit
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// A picture that is a file in the project.
struct OCProjectPicture: Identifiable, Equatable, Sendable {
    /// Names its place in the conversation, because the file can change later.
    let id: String
    let name: String
    let path: String
    let directory: String
    var original: OCMediaFile?
}

enum OCMediaItem: Identifiable, Equatable, Sendable {
    case attachment(OCMessageAttachment)
    case asset(OCSessionAsset)
    case project(OCProjectPicture)

    var id: String {
        switch self {
        case .attachment(let item): item.id
        case .asset(let item): item.id
        case .project(let item): "project.\(item.directory.utf8.count).\(item.directory).\(item.id).\(item.path)"
        }
    }

    var mimeType: String {
        switch self {
        case .attachment(let item): item.mimeType
        case .asset(let item): item.mimeType
        case .project(let item):
            UTType(filenameExtension: OCPath.fileExtension(of: item.path))?.preferredMIMEType ?? "image/png"
        }
    }

    var canDownload: Bool {
        switch self {
        case .attachment(let item): item.canRead
        case .asset(let item): item.blobID != nil
        case .project: true
        }
    }

    /// Shows as a picture. An SVG file can hold code, so it stays a file.
    var isPicture: Bool {
        canDownload && contentType.conforms(to: .image) && mimeType.lowercased() != "image/svg+xml"
    }

    var contentType: UTType { UTType(mimeType: mimeType) ?? .data }

    var filename: String {
        let name: String? = switch self {
        case .attachment(let item): item.name
        case .asset(let item): item.name
        case .project(let item): OCPath.name(of: item.path)
        }
        let leaf = name?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last
        let clean = leaf.map { String($0.filter { !$0.isNewline && !$0.isASCIIControl }.prefix(180)) } ?? ""
        if !clean.isEmpty && clean != "." && clean != ".." { return clean }
        return "Attachment" + (contentType.preferredFilenameExtension.map { "." + $0 } ?? "")
    }

    var symbol: String {
        if contentType.conforms(to: .image) { return "photo" }
        if contentType.conforms(to: .movie) { return "film" }
        if contentType.conforms(to: .audio) { return "waveform" }
        if case .asset(let asset) = self {
            switch asset.type {
            case "image": return "photo"
            case "video": return "film"
            case "audio": return "waveform"
            default: break
            }
        }
        return "doc"
    }

    func load(api: OCAPI) async throws -> OCMediaFile {
        let client = OCSessionClient(api: api)
        switch self {
        case .attachment(let item):
            if let bytes = item.inlineData { return try OCMediaFile(filename: filename, bytes: bytes) }
            return try await OCMediaFile(filename: filename, downloaded: client.downloadAttachment(item))
        case .asset(let item):
            return try await OCMediaFile(filename: filename, downloaded: client.downloadAsset(item))
        case .project(let item):
            if let original = item.original { return original }
            // Straight to a file, because a video can be large.
            return try await OCFileOriginal.download(api: api, directory: item.directory, path: item.path).file
        }
    }
}

private extension Character {
    var isASCIIControl: Bool { asciiValue.map { $0 < 32 || $0 == 127 } ?? false }
}

/// This temporary copy exists for as long as a preview or export needs it.
final class OCMediaFile: Equatable, Sendable {
    let directory: URL
    let url: URL
    private let removesDirectory: Bool

    /// A copy in a cache that outlives this value.
    init(cachedURL: URL) {
        directory = cachedURL.deletingLastPathComponent()
        url = cachedURL
        removesDirectory = false
        OCDriveActiveFiles.retain(cachedURL)
    }

    init(filename: String, bytes: Data? = nil, downloaded: URL? = nil) throws {
        removesDirectory = true
        defer { if let downloaded { try? FileManager.default.removeItem(at: downloaded) } }
        try Task.checkCancellation()
        let fm = FileManager.default
        directory = fm.temporaryDirectory.appending(path: "unbound-attachment-" + UUID().uuidString, directoryHint: .isDirectory)
        url = directory.appending(component: filename)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            if let bytes { try bytes.write(to: url, options: .atomic) }
            else if let downloaded { try fm.moveItem(at: downloaded, to: url) }
            else { throw OCError("OpenCode did not provide attachment bytes.") }
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    deinit {
        if removesDirectory { try? FileManager.default.removeItem(at: directory) }
        else { OCDriveActiveFiles.release(url) }
    }

    static func == (lhs: OCMediaFile, rhs: OCMediaFile) -> Bool { lhs === rhs }
}

/// A picture shows itself, whole. Its shape is kept, so the conversation moves
/// only the first time it arrives. Every other file shows its name.
struct OCMediaButton: View {
    struct LoadKey: Equatable, Sendable {
        let itemID: String
        let attempt: UInt64

        nonisolated init(itemID: String, hasPicture: Bool, revision: UInt64) {
            self.itemID = itemID
            attempt = hasPicture ? 0 : revision
        }
    }

    let api: OCAPI
    let item: OCMediaItem
    /// Takes the size it is given, among other pictures.
    var fills = false
    var position: Text?
    var onPicture: ((OCMediaItem, CGFloat) -> Void)?
    let action: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var picture: CGImage?
    @State private var failed = false
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    private var side: CGFloat { width == .compact ? 280 : 307 }
    #else
    private let side: CGFloat = 307
    #endif

    private var box: CGSize? {
        if fills { return nil }
        let shape = picture.map { CGFloat($0.width) / CGFloat($0.height) } ?? OCPictureShapes.known(item.id) ?? 4 / 3
        return OCPictureShape.size(shape, inside: side)
    }

    var body: some View {
        Button(action: action) {
            if item.isPicture && (!failed || position != nil) {
                palette.subtle.overlay {
                    if let picture {
                        Image(decorative: picture, scale: 1).resizable().scaledToFill()
                    } else if failed {
                        Label(item.filename, systemImage: "exclamationmark.triangle")
                            .font(.caption).lineLimit(2).padding(6).foregroundStyle(palette.muted)
                    } else {
                        Image(systemName: "photo").font(.title2).foregroundStyle(palette.muted)
                    }
                }
                .frame(width: box?.width, height: box?.height)
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            } else {
                Label(item.filename, systemImage: item.symbol)
                    .lineLimit(2).padding(10)
                    .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(position ?? Text(verbatim: label))
        .accessibilityValue(spokenValue)
        .task(id: LoadKey(itemID: item.id, hasPicture: picture != nil,
                          revision: catalogs?.revision(.plugins, in: "") ?? 0)) {
            guard item.isPicture, picture == nil else { return }
            do {
                let (image, opened) = try await OCMediaThumbnails.load(api, item)
                try Task.checkCancellation()
                let shape = CGFloat(image.width) / CGFloat(max(1, image.height))
                OCPictureShapes.keep(shape, for: item.id)
                onPicture?(opened, shape)
                picture = image
                failed = false
            }
            catch { if !Task.isCancelled { failed = true } }
        }
    }
}

private extension OCMediaButton {
    var corner: CGFloat { position != nil ? 4 : fills ? 18 : 20 }
    var spokenValue: Text {
        guard position != nil else { return Text(verbatim: "") }
        return failed ? Text("\(label), thumbnail unavailable") : Text(verbatim: label)
    }

    /// The words the model wrote for the picture say more than its file name.
    var label: String {
        if case .project(let picture) = item, !picture.name.isEmpty { return picture.name }
        return item.filename
    }
}

/// Small copies kept in memory, so scrolling back does not download a picture again.
@MainActor
enum OCMediaThumbnails {
    /// A project file can change at the same path, so a small copy stays with the original it came from.
    private final class Kept {
        let image: CGImage
        let original: OCMediaItem?
        init(image: CGImage, original: OCMediaItem?) {
            self.image = image
            self.original = original
        }
    }

    private static let kept: NSCache<NSString, Kept> = {
        let cache = NSCache<NSString, Kept>()
        cache.countLimit = 60
        return cache
    }()

    static func load(_ api: OCAPI, _ item: OCMediaItem) async throws -> (CGImage, OCMediaItem) {
        let key = "\(api.scopeID) \(item.id)" as NSString
        if let found = kept.object(forKey: key) { return (found.image, found.original ?? item) }
        let file = try await item.load(api: api)
        guard let image = await read(file, longest: 900) else { throw OCError("Couldn’t read this picture.") }
        var original: OCMediaItem?
        if case .project(var project) = item {
            project.original = file
            original = .project(project)
        }
        kept.setObject(Kept(image: image, original: original), forKey: key)
        return (image, original ?? item)
    }

    /// Decoded away from the screen's own work.
    static func read(_ file: OCMediaFile, longest: Int) async -> CGImage? {
        await Task.detached(priority: .utility) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: longest
            ] as CFDictionary)
        }.value
    }
}

struct OCSessionAssets: View {
    enum Failure: Equatable {
        case disabled
        case request(String, more: Bool)

        @MainActor init(_ error: Error, more: Bool) {
            if (error as? OCError)?.unavailableService == "session_asset" {
                self = .disabled
            } else {
                self = .request(OCServerSelection.explain(error), more: more)
            }
        }
    }

    let api: OCAPI
    let sessionID: String

    @Environment(\.duetPalette) private var palette
    @State private var rows: [OCSessionAsset] = []
    @State private var cursor: String?
    @State private var selected: OCMediaItem?
    @State private var loading = true
    @State private var busy = false
    @State private var failure: Failure?

    var body: some View {
        Group {
            if loading {
                ProgressView("Loading…")
            } else if failure == .disabled {
                ContentUnavailableView {
                    Label("This list is off", systemImage: "photo.on.rectangle")
                } description: {
                    Text("Turn on session assets in OpenCode settings to see files shared in a chat.")
                } actions: {
                    refreshButton
                }
            } else if rows.isEmpty && failure == nil {
                ContentUnavailableView {
                    Label("Nothing shared yet", systemImage: "photo.on.rectangle")
                } description: {
                    Text("Pictures, audio, video and documents from this chat appear here.")
                } actions: {
                    refreshButton
                }
            } else {
                List {
                    ForEach(rows) { asset in
                        let item = OCMediaItem.asset(asset)
                        Button { selected = item } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.filename).lineLimit(2)
                                    if !item.canDownload {
                                        Text("OpenCode did not provide a downloadable copy.").font(.caption).foregroundStyle(.secondary)
                                    } else if let bytes = asset.bytes, bytes >= 0 {
                                        Text(bytes.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            } icon: { Image(systemName: item.symbol) }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if case let .request(message, more) = failure {
                        Text(verbatim: message).font(.footnote).foregroundStyle(.secondary)
                        Button("Try again") { Task { await load(more: more) } }.disabled(busy)
                    } else if cursor != nil {
                        Button("Show more") { Task { await load(more: true) } }.disabled(busy)
                    }
                }
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        .navigationTitle("Shared in this chat")
        .refreshable { await load() }
        .sheet(item: $selected) { OCMediaPreview(api: api, item: $0) }
        .task { await load() }
    }

    private var refreshButton: some View {
        Button("Refresh") { Task { await load() } }.buttonStyle(.bordered).disabled(busy)
            .accessibilityIdentifier("session.assets.refresh")
    }

    private func load(more: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false; loading = false }
        do {
            let previous = more ? cursor : nil
            let page = try await OCSessionClient(api: api).assets(sessionID, cursor: previous)
            try Task.checkCancellation()
            var existing = more ? rows : []
            var ids = Set(existing.map(\.id))
            existing += page.rows.filter { ids.insert($0.id).inserted }
            rows = existing
            cursor = page.next == previous ? nil : page.next
            failure = nil
        } catch {
            if !Task.isCancelled { failure = Failure(error, more: more) }
        }
    }
}

enum OCMediaPreviewContent: Sendable {
    case pdf
    case image(CGImage)
    case text(String, truncated: Bool)
    case unavailable

    static let textLimit = 256 * 1_024

    static func decode(_ file: OCMediaFile, item: OCMediaItem) async -> Self {
        if item.contentType.conforms(to: .pdf) { return .pdf }
        let isSVG = item.mimeType.lowercased() == "image/svg+xml"
        if item.contentType.conforms(to: .image), !isSVG,
           let image = await OCMediaThumbnails.read(file, longest: 1_800) {
            return .image(image)
        }
        if item.contentType.conforms(to: .text), !isSVG {
            let preview = await Task.detached(priority: .utility) {
                try? OCUTF8Preview.read(file.url, limit: textLimit)
            }.value
            if let preview { return .text(preview.text, truncated: preview.truncated) }
        }
        return .unavailable
    }
}

struct OCMediaPreview: View {
    let api: OCAPI
    let item: OCMediaItem
    @Environment(\.dismiss) private var dismiss
    @State private var file: OCMediaFile?
    @State private var content: OCMediaPreviewContent?
    @State private var player: AVPlayer?
    @State private var message: String?
    @State private var export = false
    @State private var fullscreen = false
    @State private var loadID = 0

    private var fullScreenMedia: OCFullScreenMedia? {
        if let player, player.currentItem != nil { return .video(player) }
        guard let file else { return nil }
        switch content {
        case .pdf:
            return .pdf(file.url)
        case .image(let image):
            return .picture(image, CGSize(width: image.width, height: image.height), label: item.filename)
        default:
            return nil
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let file {
                    preview(file)
                        .overlay(alignment: .topTrailing) {
                            #if os(macOS)
                            if fullScreenMedia != nil {
                                Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullscreen = true }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .accessibilityIdentifier("files.preview.fullscreen")
                                    .help("Full Screen")
                                    .padding(12)
                            }
                            #endif
                        }
                } else if let message {
                    ContentUnavailableView {
                        Label("Attachment unavailable", systemImage: "doc.questionmark")
                    } description: {
                        Text(message)
                    } actions: {
                        if item.canDownload { Button("Try again") { loadID += 1 } }
                    }
                } else {
                    ProgressView("Opening attachment…")
                }
            }
            .navigationTitle(item.filename)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .ocEscapeGoesBack()
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if fullScreenMedia != nil {
                        Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullscreen = true }
                            .accessibilityIdentifier("files.preview.fullscreen")
                            .help("Full Screen")
                    }
                    Button("Save original", systemImage: "square.and.arrow.down") { export = true }.disabled(file == nil)
                }
                OCFinishToolbarItem {
                    Button("Done") { dismiss() }
                        #if os(macOS)
                        .ocCancelKey { dismiss() }
                        #endif
                }
            }
            .task(id: loadID) { await load() }
            .ocFullScreenMedia(isPresented: $fullscreen, media: fullScreenMedia)
            .onDisappear { if !fullscreen { player?.pause() } }
            .fileExporter(isPresented: $export, document: file.map(OCMediaDocument.init),
                          contentType: item.contentType, defaultFilename: item.filename) { result in
                if case .failure = result { message = "Couldn’t save this attachment." }
            }
            .alert("Couldn’t save this attachment", isPresented: Binding(
                get: { file != nil && message != nil },
                set: { if !$0 { message = nil } }
            )) { Button("OK") { message = nil } }
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 440)
        #endif
    }

    @ViewBuilder private func preview(_ file: OCMediaFile) -> some View {
        if let player, player.currentItem != nil {
            OCVideoPlayerView(player: player, onFailure: playbackFailed, pausesOnDisappear: !fullscreen)
                .frame(minHeight: 210).padding()
        } else {
            switch content {
            case .pdf:
                OCPDFPages(url: file.url)
            case .image(let image):
                OCWholePicture(image: image, size: CGSize(width: image.width, height: image.height), label: item.filename)
            case .text(let text, let truncated):
                if text.isEmpty {
                    ContentUnavailableView("Empty file", systemImage: "doc")
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if truncated { Text("Showing the first 256 KiB").font(.caption).foregroundStyle(.secondary) }
                            Text(verbatim: text).textSelection(.enabled)
                        }
                        .padding().frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            case .unavailable, nil:
                ContentUnavailableView("Preview unavailable", systemImage: item.symbol,
                                       description: Text("Save the original to use it in another app."))
            }
        }
    }

    private func playbackFailed(_ item: AVPlayerItem) {
        guard player?.currentItem === item else { return }
        player?.pause()
        player = nil
    }

    static func playbackItem(_ file: OCMediaFile) async -> AVPlayerItem? {
        let asset = AVURLAsset(url: file.url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        guard (try? await asset.load(.isPlayable)) == true else { return nil }
        return AVPlayerItem(asset: asset)
    }

    private func load() async {
        guard file == nil else { return }
        message = nil
        player = nil
        content = nil
        guard item.canDownload else {
            message = "OpenCode did not provide a downloadable copy."
            return
        }
        do {
            let result = try await item.load(api: api)
            try Task.checkCancellation()
            if item.contentType.conforms(to: .movie) || item.contentType.conforms(to: .audio) {
                let playable = await Self.playbackItem(result)
                try Task.checkCancellation()
                if let playable { player = AVPlayer(playerItem: playable) }
                content = .unavailable
            } else {
                let decoded = await OCMediaPreviewContent.decode(result, item: item)
                try Task.checkCancellation()
                content = decoded
            }
            file = result
        } catch {
            if !Task.isCancelled { message = OCServerSelection.explain(error) }
        }
    }
}

struct OCMediaDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let file: OCMediaFile

    init(_ file: OCMediaFile) { self.file = file }

    init(configuration: ReadConfiguration) throws {
        file = try OCMediaFile(filename: "Attachment", bytes: configuration.file.regularFileContents ?? Data())
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: file.url, options: [])
    }
}

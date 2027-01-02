import AVFoundation
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct OCFileOriginal: Sendable {
    let file: OCMediaFile
    let byteCount: Int
    let kind: UTType

    var filename: String { file.url.lastPathComponent }
    var exportKind: UTType { OCPath.fileExtension(of: filename).isEmpty ? .data : kind }

    static func hasAudioExtension(_ path: String) -> Bool {
        UTType(filenameExtension: OCPath.fileExtension(of: path))?.conforms(to: .audio) == true
    }

    static func download(api: OCAPI, directory: String, path: String) async throws -> Self {
        guard let route = OCPath.readRoute(for: path), let clean = OCPath.relative(path) else {
            throw OCError("Invalid file path.")
        }
        var request = try api.request(route, query: OCAPI.location(directory))
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (temporary, response): (URL, URLResponse)
        do {
            (temporary, response) = try await api.transport.download(for: request)
        } catch let error as URLError where error.code == .networkConnectionLost && hasAudioExtension(clean) {
            // An unreadable file can end the response after OpenCode has sent its headers.
            throw OCError(String(localized: "OpenCode couldn’t finish reading this audio file. Try again."))
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode
            switch status {
            case 401: throw OCError("Pair with OpenCode again to read this file.", status: status)
            case 403: throw OCError("OpenCode denied access to this file.", status: status)
            case 404: throw OCError("OpenCode couldn’t find this file in the selected workspace.", status: status)
            default: throw OCError("OpenCode did not return a complete file.", status: status)
            }
        }
        guard let length = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              response.expectedContentLength < 0 || response.expectedContentLength == Int64(length) else {
            throw OCError("OpenCode did not return a complete file.")
        }
        let name = OCPath.name(of: clean)
        let file = try OCMediaFile(filename: name, downloaded: temporary)
        let kind = UTType(filenameExtension: OCPath.fileExtension(of: name))
            ?? response.mimeType.flatMap { UTType(mimeType: $0) } ?? .data
        return Self(file: file, byteCount: length, kind: kind)
    }

    enum Preview: Sendable {
        case image(CGImage, CGSize)
        case pdf
        case video
        case audio
        case text(String, lines: Int, truncated: Bool)
        case binary

        var findTitle: String? {
            guard case .text(let text, _, let truncated) = self, !text.isEmpty else { return nil }
            return truncated ? String(localized: "Find in preview") : String(localized: "Find in file")
        }
    }

    static let textLimit = 512 * 1_024

    func preview() throws -> Preview {
        if kind.conforms(to: .pdf) { return .pdf }
        if kind.conforms(to: .movie) || kind.conforms(to: .video) {
            guard byteCount > 0 else { throw OCError(String(localized: "This video file is empty or couldn’t be read.")) }
            return .video
        }
        if kind.conforms(to: .audio) {
            // Some stock hosts return an empty 200 when opening an unreadable file fails.
            guard byteCount > 0 else { throw OCError(String(localized: "This audio file is empty or OpenCode couldn’t read it.")) }
            return .audio
        }
        // ImageIO identifies extensionless images and decodes only a screen-sized preview.
        if kind != .svg, let source = CGImageSourceCreateWithURL(file.url as CFURL, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
           let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 2_600
           ] as CFDictionary) {
            // Match the thumbnail dimensions after ImageIO applies EXIF rotation.
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let size = (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
            return .image(image, size)
        }
        if let (text, truncated) = try OCUTF8Preview.read(file.url, limit: Self.textLimit),
           !text.utf8.prefix(8_192).contains(0) {
            let lines = text.isEmpty ? 0 : text.utf8.count(where: { $0 == 0x0A }) + (text.utf8.last == 0x0A ? 0 : 1)
            return .text(text, lines: lines, truncated: truncated)
        }
        return .binary
    }
}

struct OCFileDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let file: OCMediaFile

    init(_ file: OCMediaFile) { self.file = file }

    init(configuration: ReadConfiguration) throws {
        file = try OCMediaFile(filename: "File", bytes: configuration.file.regularFileContents ?? Data())
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: file.url, options: [])
    }
}

/// The copy of a file that the system reads after a share. The downloaded one goes away with its owner before that.
enum OCSharedCopy {
    private static let prefix = OCBuildProfile.current.sharedCopyPrefix

    static func make(of file: URL, named name: String, in place: URL = FileManager.default.temporaryDirectory,
                     lasting: Duration = .seconds(600)) throws -> URL {
        clear(place, before: .now.addingTimeInterval(-3_600))
        let folder = place.appending(path: prefix + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // Nothing says when the system is done with it.
        Task.detached {
            try? await Task.sleep(for: lasting)
            try? FileManager.default.removeItem(at: folder)
        }
        let copy = folder.appending(component: name)
        try FileManager.default.copyItem(at: file, to: copy)
        return copy
    }

    /// Copies from a time when the app closed before it could remove them.
    static func clear(_ place: URL, before date: Date) {
        let found = (try? FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for folder in found where folder.lastPathComponent.hasPrefix(prefix) {
            guard let made = try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate, made < date else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

/// A file in the list, read from OpenCode only once a place to send it is chosen.
struct OCFileShare: Transferable {
    let api: OCAPI
    let directory: String
    let path: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .data) { share in
            let original = try await OCFileOriginal.download(api: share.api, directory: share.directory,
                                                             path: share.path)
            return SentTransferredFile(try OCSharedCopy.make(of: original.file.url, named: original.filename))
        }
    }
}

struct OCFilePreview: View {
    enum Source: Sendable {
        case project(api: OCAPI, directory: String, filePath: String)
        case drive(drive: OCGoogleDrive, info: OCDriveInfo, url: URL?)
    }

    let source: Source

    @Environment(\.duetPalette) private var palette
    @Environment(\.openURL) private var openURL
    @AppStorage("duet.code.fontSize") private var fontSize: Double = 12.5
    @AppStorage("duet.code.fontFamily") private var fontFamily = "SF Mono"
    @AppStorage("duet.code.wrapLines") private var wrapLines = false
    @State private var state: LoadState = .loading
    @State private var loadedKey: PreviewKey?
    @State private var reloadToken = 0
    @State private var requestedPreview = false
    @State private var fullscreen = false
    @State private var videoPlayer: AVPlayer?
    @State private var showSource = false
    @State private var finder = OCFileTextFinder()
    @State private var exporting = false
    @State private var exportOriginal: OCFileOriginal?
    @State private var exportError: String?

    init(api: OCAPI, directory: String, filePath: String) {
        source = .project(api: api, directory: directory, filePath: filePath)
    }

    init(drive: OCGoogleDrive, info: OCDriveInfo, url: URL?) {
        source = .drive(drive: drive, info: info, url: url)
    }

    private enum LoadState {
        case loading
        case waiting(OCDriveInfo)
        case failed(String, retry: Bool)
        case ready(OCFileOriginal, OCFileOriginal.Preview, markdown: OCMarkdownLayout?)
    }

    private struct PreviewKey: Equatable {
        let sourceID: String
        let revision: Int
    }

    private var fullScreenMedia: OCFullScreenMedia? {
        guard case .ready(let original, let preview, _) = state else { return nil }
        switch preview {
        case .image(let image, let size):
            return .picture(image, size, label: original.filename)
        case .pdf:
            return .pdf(original.file.url)
        case .video:
            return videoPlayer.map { .video($0) }
        default:
            return nil
        }
    }

    private var isDrive: Bool {
        if case .drive = source { return true }
        return false
    }

    private var fileName: String {
        switch source {
        case .project(_, _, let filePath): OCPath.name(of: filePath)
        case .drive(_, let info, _): info.name
        }
    }

    private var folder: String? {
        switch source {
        case .project(_, _, let filePath):
            let parent = (filePath as NSString).deletingLastPathComponent
            return parent.isEmpty ? nil : parent
        case .drive:
            return String(localized: "Google Drive")
        }
    }

    private var driveURL: URL? {
        guard case .drive(_, let info, let url) = source else { return nil }
        return url ?? info.url
    }

    private var formatted: Bool { OCMarkdownPage.covers(fileName) && !showSource }

    private var key: PreviewKey {
        switch source {
        case .project(let api, let directory, let filePath):
            return .init(sourceID: "\(api.scopeID) \(directory) \(filePath)", revision: reloadToken)
        case .drive(let drive, let info, let url):
            return .init(sourceID: "\(drive.api.scopeID) drive \(info.id) \(info.modifiedTime ?? "") \(info.size ?? -1) \(url?.absoluteString ?? "")",
                         revision: reloadToken)
        }
    }

    var body: some View {
        Group {
            switch state {
            case .loading:
                ProgressView("Loading file")
            case .waiting(let info):
                ContentUnavailableView {
                    Label(info.name, systemImage: info.isVideoPreview ? "film" : info.isImagePreview ? "photo" : "doc")
                } description: {
                    Text(waitingDescription(info))
                } actions: {
                    Button("Load preview") {
                        requestedPreview = true
                        reloadToken += 1
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("files.preview.load")
                    if let url = driveURL {
                        Button("Open in Drive", systemImage: "arrow.up.right.square") { openURL(url) }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("files.preview.open-drive")
                    }
                }
                .accessibilityIdentifier("files.preview.waiting")
            case .failed(let message, let retry):
                ContentUnavailableView {
                    Label(isDrive ? "Couldn’t show this file here" : "Couldn’t load file",
                          systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: message)
                } actions: {
                    if retry {
                        Button("Try again") { reloadToken += 1 }
                            .buttonStyle(.bordered)
                    }
                    if let url = driveURL {
                        Button("Open in Drive", systemImage: "arrow.up.right.square") { openURL(url) }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("files.preview.open-drive")
                    }
                }
            case .ready(let original, let preview, let markdown):
                VStack(spacing: 0) {
                    details(original, preview)
                    Divider()
                    reader(original, preview, markdown: markdown)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        .navigationTitle(fileName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if case .ready(let original, let preview, _) = state {
                ToolbarItemGroup(placement: .primaryAction) {
                    if fullScreenMedia != nil {
                        Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullscreen = true }
                            .accessibilityIdentifier("files.preview.fullscreen")
                            .help("Full Screen")
                    }
                    if !formatted, let title = preview.findTitle {
                        Button(title, systemImage: "magnifyingglass") { finder.show() }
                            .accessibilityIdentifier("files.preview.find")
                            .help(title)
                    }
                    if let url = driveURL {
                        Button("Open in Drive", systemImage: "arrow.up.right.square") { openURL(url) }
                            .accessibilityIdentifier("files.preview.open-drive")
                            .help("Open in Drive")
                    }
                    Menu {
                        Button("Save original…", systemImage: "square.and.arrow.down") {
                            exportOriginal = original
                            exporting = true
                        }
                        .accessibilityIdentifier("files.preview.save")
                        ShareLink(item: original.file.url,
                                  preview: SharePreview(original.filename, image: Image(systemName: "doc"))) {
                            Label("Share original", systemImage: "square.and.arrow.up")
                        }
                        .accessibilityIdentifier("files.preview.share")
                        if case .text = preview, !formatted {
                            Toggle("Wrap lines", isOn: $wrapLines)
                                .accessibilityIdentifier("files.preview.wrap")
                        }
                        Button("Refresh", systemImage: "arrow.clockwise") { reloadToken += 1 }
                            .accessibilityIdentifier("files.preview.refresh")
                    } label: {
                        Label("File options", systemImage: "ellipsis.circle")
                    }
                    .accessibilityIdentifier("files.preview.options")
                }
            }
        }
        .task(id: key) { await load(force: requestedPreview || reloadToken > 0) }
        .ocFullScreenMedia(isPresented: $fullscreen, media: fullScreenMedia)
        .fileExporter(isPresented: $exporting, document: exportOriginal.map { OCFileDocument($0.file) },
                      contentTypes: [exportOriginal?.exportKind ?? .data],
                      defaultFilename: exportOriginal?.filename) { result in
            if case .failure(let error) = result { exportError = error.localizedDescription }
            exportOriginal = nil
        } onCancellation: {
            exportOriginal = nil
        }
        .alert("Couldn’t save the original", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } }
        )) {
            Button("OK") { exportError = nil }
        } message: { Text(exportError ?? "") }
        .ocHiddenInAppSwitcher()
        .accessibilityIdentifier("files.preview")
    }

    private func waitingDescription(_ info: OCDriveInfo) -> String {
        let size = info.size?.formatted(.byteCount(style: .file)) ?? String(localized: "Unknown size")
        let type = info.contentType.localizedDescription ?? String(localized: "File")
        return "\(size) · \(type). " + String(localized: "This file is large, so it hasn’t been loaded yet.")
    }

    private func details(_ original: OCFileOriginal, _ preview: OCFileOriginal.Preview) -> some View {
        let summary = switch preview {
        case .image(_, let size): "\(Int(size.width)) × \(Int(size.height))"
        case .text(_, _, true): "Showing first 512 KiB"
        case .text(_, let lines, false): lines == 1 ? "1 line" : "\(lines) lines"
        case .pdf, .video, .audio, .binary: original.kind.localizedDescription ?? "File"
        }
        let readable = if case .text(let text, _, _) = preview { !text.isEmpty } else { false }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if let folder {
                    Text(verbatim: folder).foregroundStyle(palette.ink)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text(verbatim: Int64(original.byteCount).formatted(.byteCount(style: .file)) + " · " + summary)
                    .foregroundStyle(palette.muted)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("files.preview.details")
            #if os(macOS)
            if fullScreenMedia != nil {
                Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullscreen = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("files.preview.fullscreen")
                    .help("Full Screen")
            }
            #endif
            if readable, OCMarkdownPage.covers(fileName) {
                Spacer(minLength: 0)
                Picker("View", selection: $showSource) {
                    Text("Preview").tag(false)
                    Text("Source").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .accessibilityIdentifier("files.preview.source")
            }
        }
        .font(.caption)
        .frame(maxWidth: 940, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    @ViewBuilder
    private func reader(_ original: OCFileOriginal, _ preview: OCFileOriginal.Preview, markdown: OCMarkdownLayout?) -> some View {
        switch preview {
        case .image(let image, let size):
            OCWholePicture(image: image, size: size,
                           label: "\(original.filename), image, \(Int(size.width)) by \(Int(size.height))")
            .background(palette.subtle)
            .accessibilityIdentifier("files.preview.image")
        case .text(let content, _, _):
            if content.isEmpty {
                ContentUnavailableView("Empty file", systemImage: "doc", description: Text("This file has no content."))
            } else if formatted {
                GeometryReader { space in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            OCMarkdownPage(text: content, title: (fileName as NSString).deletingPathExtension,
                                           prepared: markdown, width: OCMarkdownPage.readingWidth(space.size.width))
                        }
                        .frame(maxWidth: 660, alignment: .leading)
                        .padding(24)
                        .frame(maxWidth: .infinity)
                    }
                }
                .accessibilityIdentifier("files.preview.markdown")
            } else {
                OCFileTextView(text: content, finder: finder, typeface: CodeTypeface.resolve(fontFamily),
                               size: min(22, max(9.5, fontSize.isFinite ? fontSize : 12.5)), wraps: wrapLines)
                    .id(original.file.url)
            }
        case .pdf:
            OCPDFPages(url: original.file.url)
        case .video:
            OCFileVideoPreview(file: original.file, player: $videoPlayer, fullscreen: $fullscreen)
                .id(original.file.url)
        case .audio:
            OCFileAudioPreview(file: original.file)
                .id(original.file.url)
        case .binary:
            ContentUnavailableView("Preview unavailable", systemImage: "doc",
                                   description: Text("Use File options to save or share the original."))
                .accessibilityIdentifier("files.preview.binary")
        }
    }

    private func load(force: Bool = false) async {
        let currentKey = key
        if !force, loadedKey == currentKey, case .ready = state { return }
        loadedKey = nil
        state = .loading
        do {
            switch source {
            case .project(let api, let directory, let filePath):
                let original = try await OCFileOriginal.download(api: api, directory: directory, path: filePath)
                let formatted = OCMarkdownPage.covers(fileName)
                let loaded = try await Task.detached(priority: .userInitiated) { () -> (OCFileOriginal.Preview, OCMarkdownLayout?) in
                    let preview = try original.preview()
                    if formatted, case .text(let text, _, _) = preview {
                        return (preview, OCMarkdownLayout(text))
                    }
                    return (preview, nil)
                }.value
                try Task.checkCancellation()
                loadedKey = currentKey
                state = .ready(original, loaded.0, markdown: loaded.1)
            case .drive(let drive, let info, _):
                if !force, !requestedPreview, let size = info.size, size > OCDrivePreviewLimits.automaticBytes {
                    state = .waiting(info)
                    return
                }
                let media = try await OCDriveFiles.load(info, from: drive)
                try Task.checkCancellation()
                let actual = (try? media.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int(info.size ?? 0)
                let original = OCFileOriginal(file: media, byteCount: actual, kind: info.contentType)
                let formatted = OCMarkdownPage.covers(info.filename)
                let loaded = try await Task.detached(priority: .userInitiated) { () -> (OCFileOriginal.Preview, OCMarkdownLayout?) in
                    let preview = try original.preview()
                    if formatted, case .text(let text, _, _) = preview {
                        return (preview, OCMarkdownLayout(text))
                    }
                    return (preview, nil)
                }.value
                try Task.checkCancellation()
                loadedKey = currentKey
                state = .ready(original, loaded.0, markdown: loaded.1)
            }
        } catch {
            guard !Task.isCancelled else { return }
            if let error = error as? OCError, error.rpcMethodMissing {
                state = .failed(String(localized: "This Google Drive add-on on the server is older and can’t show files here. Update it, or open the file in Google Drive."),
                                retry: false)
            } else {
                state = .failed(OCServerSelection.explain(error), retry: true)
            }
        }
    }
}

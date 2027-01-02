import AVFoundation
import CoreGraphics
import CoreTransferable
import Foundation
import Synchronization

import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import OpenCodeKit

@Test func filePreviewLimitDoesNotTruncateTheExportOriginal() throws {
    let tail = "🙂 that remains in the original file"
    var body = Data(repeating: 65, count: OCFileOriginal.textLimit - 2)
    body.append(Data(tail.utf8))
    let stored = try OCMediaFile(filename: "Notes & Plans.txt", bytes: body)
    let original = OCFileOriginal(file: stored, byteCount: body.count, kind: .plainText)
    guard case .text(let preview, let lines, let truncated) = try original.preview() else {
        Issue.record("Expected a text preview")
        return
    }
    #expect(truncated)
    #expect(lines == 1)
    #expect(preview.utf8.count == OCFileOriginal.textLimit - 2)
    #expect(!preview.contains(tail))
    #expect(original.filename == "Notes & Plans.txt")
    let document = OCFileDocument(original.file)
    #expect(try Data(contentsOf: document.file.url) == body)
}

@Test func findTitleReflectsHowMuchTextThePreviewContains() {
    #expect(OCFileOriginal.Preview.text("Notes", lines: 1, truncated: true).findTitle == "Find in preview")
    #expect(OCFileOriginal.Preview.text("Notes", lines: 1, truncated: false).findTitle == "Find in file")
    #expect(OCFileOriginal.Preview.text("", lines: 0, truncated: false).findTitle == nil)
    #expect(OCFileOriginal.Preview.binary.findTitle == nil)
}

@Test func driveShareKeepsOriginalBytesAndFilenameAfterPreviewReleasesIt() async throws {
    let bytes = Data("Synthetic Drive share fixture".utf8)
    let filename = "Drive fixture note.txt"
    var preview: OCFileOriginal? = OCFileOriginal(
        file: try OCMediaFile(filename: filename, bytes: bytes), byteCount: bytes.count, kind: .plainText)
    let previewURL = try #require(preview?.file.url)
    var share: OCFileOriginalShare? = OCFileOriginalShare(original: try #require(preview))
    preview = nil
    #expect(FileManager.default.fileExists(atPath: previewURL.path))

    let destination = FileManager.default.temporaryDirectory
        .appending(path: "drive-share-destination-" + UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: destination) }
    let exported: URL
    do {
        let item = try #require(share)
        exported = try await item.export(to: destination, contentType: .data)
    }
    share = nil
    #expect(!FileManager.default.fileExists(atPath: previewURL.path))
    #expect(exported.lastPathComponent == filename)
    #expect(try Data(contentsOf: exported) == bytes)
}

@Test func nonTextFilesKeepTheirOriginalBytesForExport() throws {
    let bytes = Data([0, 253, 254, 255])
    let file = try OCMediaFile(filename: "Fixture.bin", bytes: bytes)
    let original = OCFileOriginal(file: file, byteCount: bytes.count, kind: .data)
    guard case .binary = try original.preview() else {
        Issue.record("Expected a binary file")
        return
    }
    #expect(try Data(contentsOf: OCFileDocument(original.file).file.url) == bytes)
}

@Test @MainActor func chatLinkedAudioHasAPlayableFilePreview() async throws {
    let directory = "/Projects/Fixture"
    let markdown = "[Listen](<clips/Synthetic tone - sample.wav>)"
    let link = try #require(OCReplyLayout(markdown).pieces.first?.words?.runs.compactMap(\.link).first)
    let raw = try #require(OCFileLink.path(of: link))
    let path = try #require(OCFileLink.inProject(raw, directory: directory))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FileReadProtocol.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://files-fixture.invalid")),
                        token: "fixture-only", transport: URLSession(configuration: configuration))
    let original = try await OCFileOriginal.download(api: api, directory: directory, path: path)
    #expect(original.kind.conforms(to: .audio))
    #expect(await OCMediaPreview.playbackItem(original.file) != nil)
    guard case .audio = try original.preview() else {
        Issue.record("The playable audio reached the file reader, but it did not offer playback.")
        return
    }
}

@Test func emptyAudioReadDoesNotLookLikeAReadyPreview() throws {
    let file = try OCMediaFile(filename: "Unreadable.m4a", bytes: Data())
    let original = OCFileOriginal(file: file, byteCount: 0, kind: .mpeg4Audio)
    #expect(throws: OCError.self) { try original.preview() }
}

#if os(macOS)
@Test @MainActor func fileAudioFollowsPlayerPausesAndYieldsTheMicrophone() async throws {
    let file = try OCMediaFile(filename: "Synthetic sample.wav", bytes: OCVoiceWAV.file(Data(count: 320_000)))
    let playback = OCFileAudioPlayback()
    await playback.load(file)
    let player = try #require(playback.player)
    playback.play()
    let clock = ContinuousClock()
    let started = clock.now + .seconds(3)
    while player.timeControlStatus != .playing, clock.now < started {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(player.timeControlStatus == .playing)
    player.pause()
    let stopped = clock.now + .seconds(2)
    while playback.playing, clock.now < stopped {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(!playback.playing)
    playback.play()
    #expect(playback.playing)
    await OCVoiceRecorder.stopForVoice()
    #expect(!playback.playing)
    #expect(player.rate == 0)
    playback.play()
    playback.close()
    #expect(playback.player == nil)
    #expect(player.rate == 0)
}
#endif

@Test func droppedAudioReadNamesTheFileReadFailure() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FileReadProtocol.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://files-fixture.invalid")),
                        token: "fixture-only", transport: URLSession(configuration: configuration))
    do {
        _ = try await OCFileOriginal.download(api: api, directory: "/Projects/Fixture", path: "Dropped.m4a")
        Issue.record("The audio read that stopped partway should fail.")
    } catch let error as OCError {
        #expect(error.localizedDescription == "OpenCode couldn’t finish reading this audio file. Try again.")
    }
}

@Test func extensionlessExportKeepsItsFilenameDespiteThePreviewType() throws {
    let bytes = Data("all:\n\ttrue\n".utf8)
    let file = try OCMediaFile(filename: "Makefile", bytes: bytes)
    let original = OCFileOriginal(file: file, byteCount: bytes.count, kind: .plainText)
    #expect(original.filename == "Makefile")
    #expect(original.exportKind == .data)
    guard case .text = try original.preview() else {
        Issue.record("Expected an extensionless text preview")
        return
    }
}

@Test func rasterPreviewKeepsItsOriginalDimensionsAndBytes() throws {
    let bytes = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
    let file = try OCMediaFile(filename: "Fixture.png", bytes: bytes)
    let original = OCFileOriginal(file: file, byteCount: bytes.count, kind: .png)
    guard case .image(_, let size) = try original.preview() else {
        Issue.record("Expected a raster preview")
        return
    }
    #expect(size.width == 1)
    #expect(size.height == 1)
    #expect(original.exportKind == .png)
    #expect(try Data(contentsOf: OCFileDocument(original.file).file.url) == bytes)
}

@Test(arguments: [(1, 4, 2), (6, 2, 4), (8, 2, 4)])
func rasterPreviewSwapsDimensionsForRotatedPhotos(orientation: Int, width: Int, height: Int) throws {
    let context = try #require(CGContext(
        data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    let cgImage = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, cgImage, [kCGImagePropertyOrientation: orientation] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    let file = try OCMediaFile(filename: "Photo.jpg", bytes: data as Data)
    let original = OCFileOriginal(file: file, byteCount: data.length, kind: .jpeg)
    guard case .image(let preview, let size) = try original.preview() else {
        Issue.record("Expected a raster preview")
        return
    }
    #expect(size == CGSize(width: width, height: height))
    #expect(preview.width == width && preview.height == height)
}

#if os(macOS)
@Test @MainActor func macWrappedTextPreviewSubtractsHorizontalInsets() {
    #expect(OCFileTextView.containerWidth(contentWidth: 300, insetWidth: 13, wraps: true) == 274)
    #expect(OCFileTextView.containerWidth(contentWidth: 10, insetWidth: 13, wraps: true) == 1)
    #expect(OCFileTextView.containerWidth(contentWidth: 0, insetWidth: 13, wraps: true) == nil)
    #expect(OCFileTextView.containerWidth(contentWidth: 0, insetWidth: 13, wraps: false) == 1_000_000)
}
#endif

@Test func scopedFileSearchKeepsNativeOrderAndMergesVisibleHitsWithoutDuplicates() {
    let response: OCValue = ["data": [
        ["path": "Docs/Reports/Plan.txt", "type": "file"],
        ["path": "Outside/Plan.txt", "type": "file"],
        ["path": "Docs/../Plan.txt", "type": "file"]
    ]]
    let native = OCFileEntry.parse(response, inside: "Docs")
    let local: [OCFileEntry] = [
        .init(path: "Docs/Reports/Plan.txt", isDirectory: false),
        .init(path: "Docs/Plán notes.txt", isDirectory: false),
        .init(path: "Docs/Guide.txt", isDirectory: false)
    ]
    #expect(OCFileEntry.matching("plan", native: native, current: local, folderPath: "Docs").map(\.path)
        == ["Docs/Reports/Plan.txt", "Docs/Plán notes.txt"])
    #expect(OCPath.readRoute(for: "Docs/Notes & Plans.txt") == "/api/fs/read/Docs/Notes%20%26%20Plans.txt")
}

@Test func cappedFileSearchMayBeIncompleteEvenWhenNoResultsAreInTheFolder() throws {
    let outside: [OCValue] = (1...200).map { ["path": .string("Other/Plan \($0).txt"), "type": "file"] }
    let capped = try OCFileEntry.parseSearch(["data": .array(outside)], inside: "Docs")
    #expect(capped.entries.isEmpty)
    #expect(capped.mayBeIncomplete)

    let underLimit = try OCFileEntry.parseSearch(["data": .array(Array(outside.dropLast()))], inside: "Docs")
    #expect(underLimit.entries.isEmpty)
    #expect(!underLimit.mayBeIncomplete)
}

@Test func workspaceOriginalUsesAFullNativeReadAndRejectsPartialResponses() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FileReadProtocol.self]
    let api = try OCAPI(baseURL: #require(URL(string: "https://files-fixture.invalid")),
                        token: "fixture-only", transport: URLSession(configuration: configuration))
    let original = try await OCFileOriginal.download(api: api, directory: "/Projects/Fixture",
                                                     path: "Docs/Notes & Plans.txt")
    #expect(original.filename == "Notes & Plans.txt")
    #expect(try Data(contentsOf: original.file.url) == FileReadProtocol.payload)
    await #expect(throws: OCError.self) {
        _ = try await OCFileOriginal.download(api: api, directory: "/Projects/Fixture",
                                              path: "Docs/Partial.txt")
    }
}

@Test @MainActor func folderExportSerializesSavesAndCancelsOnLeave() async throws {
    let export = OCFolderExport()
    let gate = ExportGate()
    let started = Mutex(0)

    export.start {
        started.withLock { $0 += 1 }
        await gate.wait()
        let file = try OCMediaFile(filename: "First.txt", bytes: Data("one".utf8))
        return OCFileOriginal(file: file, byteCount: 3, kind: .plainText)
    }
    #expect(export.saving)

    // Overlapping save while downloading is ignored.
    export.start {
        started.withLock { $0 += 1 }
        let file = try OCMediaFile(filename: "Second.txt", bytes: Data("two".utf8))
        return OCFileOriginal(file: file, byteCount: 3, kind: .plainText)
    }

    await gate.open()
    for _ in 0..<200 where export.saving { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!export.saving)
    #expect(started.withLock { $0 } == 1)
    #expect(export.original?.filename == "First.txt")
    #expect(export.exporting)

    // Overlapping save while exporter sheet is open is ignored.
    export.start {
        started.withLock { $0 += 1 }
        let file = try OCMediaFile(filename: "Third.txt", bytes: Data("three".utf8))
        return OCFileOriginal(file: file, byteCount: 5, kind: .plainText)
    }
    #expect(started.withLock { $0 } == 1)
    export.cancelExport()
    #expect(export.original == nil && !export.exporting)

    // Leaving the folder cancels an in-flight download without presenting export or error.
    export.start {
        try await Task.sleep(for: .seconds(5))
        let file = try OCMediaFile(filename: "Late.txt", bytes: Data("late".utf8))
        return OCFileOriginal(file: file, byteCount: 4, kind: .plainText)
    }
    #expect(export.saving)
    export.cancel()
    #expect(!export.saving)
    try await Task.sleep(for: .milliseconds(25))
    #expect(export.original == nil && !export.exporting && export.error == nil)

    // Non-cancellation failures surface an error.
    export.start { throw OCError("File missing.") }
    for _ in 0..<200 where export.saving { try await Task.sleep(for: .milliseconds(5)) }
    #expect(!export.saving && !export.exporting && export.original == nil)
    #expect(export.error != nil)
}

private actor ExportGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var opened = false

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiting = $0 }
    }

    func open() {
        opened = true
        waiting?.resume()
        waiting = nil
    }
}

private final class FileReadProtocol: URLProtocol {
    static let payload = Data(repeating: 42, count: OCFileOriginal.textLimit + 240)
    private static let audio = OCVoiceWAV.file(Data(count: 32_000))

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "files-fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return }
        if url.path == "/api/fs/read/Dropped.m4a" {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let status: Int
        let bytes: Data
        if request.httpMethod == "GET", request.value(forHTTPHeaderField: "Range") == nil,
           query.contains(URLQueryItem(name: "location[directory]", value: "/Projects/Fixture")),
           url.path == "/api/fs/read/Docs/Notes & Plans.txt" {
            status = 200
            bytes = Self.payload
        } else if request.httpMethod == "GET",
                  query.contains(URLQueryItem(name: "location[directory]", value: "/Projects/Fixture")),
                  url.path == "/api/fs/read/clips/Synthetic tone - sample.wav" {
            status = 200
            bytes = Self.audio
        } else if url.path == "/api/fs/read/Docs/Partial.txt" {
            status = 206
            bytes = Self.payload.prefix(32)
        } else {
            status = 404
            bytes = Data()
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Length": String(bytes.count)]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

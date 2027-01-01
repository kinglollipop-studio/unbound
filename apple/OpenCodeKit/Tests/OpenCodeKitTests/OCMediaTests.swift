import Foundation
import ImageIO
import Synchronization
import Testing
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
import SwiftUI
#endif
@testable import OpenCodeKit

private let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

@Test func nativeFileOnlyInboxAndToolResultsExposeMediaWithoutFollowingPaths() throws {
    let hash = String(repeating: "9", count: 64)
    let item = try #require(OCQueuedPrompt(raw: [
        "id": "msg_queued", "type": "user", "payload": ["text": "  ", "files": [
            ["name": "image.png", "mime": "image/png", "uri": .string("media:" + hash)],
            ["uri": "data:text/plain,%FF%20"],
            ["mime": "application/pdf", "name": "paper.pdf", "uri": "file:///remote/paper.pdf"]
        ]]
    ]))
    #expect(item.text == nil)
    #expect(item.files.count == 3)
    #expect(item.files[0].mediaHash == hash)
    #expect(item.files[1].mimeType == "text/plain" && item.files[1].inlineData == Data([255, 32]))
    #expect(!item.files[2].canRead)
    let tool = try #require(OCToolCard(raw: [
        "id": "fixture", "name": "read", "state": ["status": "completed", "content": [
            ["type": "text", "text": "Fixture result"],
            ["type": "file", "mime": "image/png", "uri": .string("data:image/png;base64," + pixel)],
            ["type": "file", "mime": "image/png", "uri": "https://example.invalid/never-fetch"]
        ]]
    ]))
    #expect(tool.files.count == 2)
    #expect(tool.files[0].inlineData == Data(base64Encoded: pixel))
    #expect(!tool.files[1].canRead)
}

@Test func nativeAssetRequiresItsOwnSessionAndExactBlobIdentifier() throws {
    let id = "blob_123456abcdefabcdeABCD01234"
    let asset: OCValue = [
        "id": "msg_a:file:0", "sessionID": "ses_here", "type": "image", "mime": "image/png",
        "source": "tool", "name": "/machine/fixture.png", "path": "/machine/fixture.png", "blobID": .string(id)
    ]
    let row = try OCSessionAsset(raw: asset, sessionID: "ses_here")
    #expect(row.blobID == id)
    #expect(OCMediaItem.asset(row).filename == "fixture.png")
    #expect(throws: OCError.self) { try OCSessionAsset(raw: asset, sessionID: "ses_elsewhere") }
    var invalid = asset
    invalid["blobID"] = "/file/other/path"
    let invalidRow = try OCSessionAsset(raw: invalid, sessionID: "ses_here")
    #expect(!OCMediaItem.asset(invalidRow).canDownload)
}

@Test @MainActor func sharedAssetsDistinguishDisabledFromConnectionFailures() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SharedAssetsWire.self]
    let url = try #require(URL(string: "https://shared-assets.invalid"))
    let api = try OCAPI(baseURL: url, token: "fixture-token", transport: URLSession(configuration: configuration))
    let client = OCSessionClient(api: api)
    let expected: [(String, OCSessionAssets.Failure)] = [
        ("ses_disabled", .disabled),
        ("ses_proxy", .request("OpenCode returned HTTP 503.", more: false)),
        ("ses_other_service", .request("OpenCode returned HTTP 503.", more: false)),
        ("ses_offline", .request("Couldn’t reach OpenCode. Check that the server and your private network are available.", more: false)),
    ]
    for (id, failure) in expected {
        do {
            _ = try await client.assets(id)
            Issue.record("Expected the asset request to fail")
        } catch {
            #expect(OCSessionAssets.Failure(error, more: false) == failure)
        }
    }
}

#if os(macOS)
@Test @MainActor func emptySharedAssetsCanRefreshInPlace() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SharedAssetsWire.self]
    SharedAssetsWire.reads.withLock { $0 = 0 }
    let url = try #require(URL(string: "https://shared-assets.invalid"))
    let api = try OCAPI(baseURL: url, token: "fixture-token", transport: URLSession(configuration: configuration))
    let window = NSWindow(contentRect: CGRect(x: -6_000, y: 0, width: 480, height: 400),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: OCSessionAssets(api: api, sessionID: "ses_here"))
    window.contentView = host
    window.orderFrontRegardless()
    defer { window.close() }

    // SwiftUI describes a view to accessibility only while an assistive app is on, so this process says one is.
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    _ = NSApplication.shared.perform(assistive, with: true as NSNumber, with: "AXEnhancedUserInterface")
    defer { _ = NSApplication.shared.perform(assistive, with: false as NSNumber, with: "AXEnhancedUserInterface") }

    // SwiftUI's own elements answer these calls without declaring NSAccessibilityProtocol.
    func refreshButton(_ value: Any) -> AnyObject? {
        let element = value as AnyObject
        if element.accessibilityIdentifier?() == "session.assets.refresh" { return element }
        for child in (element.accessibilityChildren?() ?? nil) ?? [] {
            if let found = refreshButton(child) { return found }
        }
        return nil
    }

    @MainActor func settle(until condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < end {
            host.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
    try await settle { refreshButton(window) != nil }
    let button = try #require(refreshButton(window))
    try #require(button.accessibilityPerformPress?() == true)
    try await settle { refreshButton(window) == nil }
    #expect(SharedAssetsWire.reads.withLock { $0 } == 2 && refreshButton(window) == nil)
}
#endif

private final class SharedAssetsWire: URLProtocol {
    static let reads = Mutex(0)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.path.hasPrefix("/api/experimental/session/"), url.lastPathComponent == "asset" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        switch url.deletingLastPathComponent().lastPathComponent {
        case "ses_here":
            let count = Self.reads.withLock { $0 += 1; return $0 }
            let asset: OCValue = ["id": "msg_a:file:0", "sessionID": "ses_here", "type": "image", "mime": "image/png",
                                  "name": "fixture.png", "source": "tool", "blobID": "blob_123456abcdefabcdeABCD01234"]
            respond(url, ["data": .array(count == 1 ? [] : [asset])], status: 200)
        case "ses_disabled":
            respond(url, ["_tag": "ServiceUnavailableError", "service": "session_asset", "message": "Session assets are off."], status: 503)
        case "ses_other_service":
            respond(url, ["_tag": "ServiceUnavailableError", "service": "storage", "message": "Storage is offline."], status: 503)
        case "ses_proxy":
            respond(url, .null, status: 503)
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }

    private func respond(_ url: URL, _ payload: OCValue, status: Int) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil),
              let bytes = try? JSONEncoder().encode(payload) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test @MainActor func projectPictureOpensTheOriginalUsedForItsThumbnail() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ProjectPictureWire.self]
    ProjectPictureWire.replaced.withLock { $0 = false }
    let url = try #require(URL(string: "https://project-picture.invalid"))
    let api = try OCAPI(baseURL: url, token: "fixture-token", transport: URLSession(configuration: configuration))
    let item = OCMediaItem.project(.init(id: "msg_1.0", name: "Chart", path: "chart.png", directory: "/fixture"))

    let (thumbnail, opened) = try await OCMediaThumbnails.load(api, item)
    #expect(thumbnail.width == 1)
    ProjectPictureWire.replaced.withLock { $0 = true }
    // Scrolling back shows what this reply showed. A newer reply reads the file again.
    let (again, _) = try await OCMediaThumbnails.load(api, item)
    #expect(again.width == 1)
    let newer = OCMediaItem.project(.init(id: "msg_2.0", name: "Chart", path: "chart.png", directory: "/fixture"))
    let (replacement, _) = try await OCMediaThumbnails.load(api, newer)
    #expect(replacement.width == 2)

    let file = try await opened.load(api: api)
    let preview = try #require(await OCMediaThumbnails.read(file, longest: 2_400))
    #expect(preview.width == thumbnail.width)
    #expect(try Data(contentsOf: file.url) == Data(base64Encoded: pixel))
}

@Test @MainActor func movingAReplyPictureUsesTheThumbnailAndOriginalFromTheNewFolder() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ProjectPictureWire.self]
    let url = try #require(URL(string: "https://project-picture.invalid"))
    let api = try OCAPI(baseURL: url, token: "fixture-token", transport: URLSession(configuration: configuration))
    let pictures = [OCReplyPicture(name: "Chart", path: "chart.png")]
    let before = try #require(OCReplyPictures.split(pictures, key: "msg_1", directory: "/fixture/before").shown.first?.item)
    let after = try #require(OCReplyPictures.split(pictures, key: "msg_1", directory: "/fixture/after").shown.first?.item)
    #expect(before.id != after.id)

    let (original, _) = try await OCMediaThumbnails.load(api, before)
    let (replacement, opened) = try await OCMediaThumbnails.load(api, after)
    #expect(original.width == 1 && replacement.width == 2)
    let file = try await opened.load(api: api)
    let preview = try #require(await OCMediaThumbnails.read(file, longest: 2_400))
    #expect(preview.width == 2 && opened.id == after.id)
}

@Test @MainActor func aMovedTaskReadsTheSameRelativeChoicePreviewFromItsNewFolder() async throws {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ProjectPictureWire.self]
    let url = try #require(URL(string: "https://project-picture.invalid"))
    let api = try OCAPI(baseURL: url, token: "fixture-token", transport: URLSession(configuration: configuration))
    let before = OCDecisionPictures(api: api, directory: "/fixture/before")
    let after = OCDecisionPictures(api: api, directory: "/fixture/after")
    #expect(before.key(for: "chart.png") != after.key(for: "chart.png"))
    let previous = try await before.load("chart.png", name: "Chart")
    let current = try await after.load("chart.png", name: "Chart")
    guard case .image(let previousImage)? = previous, case .image(let currentImage)? = current else {
        Issue.record("The project rasters did not load.")
        return
    }
    #expect(previousImage.width == 1 && currentImage.width == 2)
}

private final class ProjectPictureWire: URLProtocol {
    static let replaced = Mutex(false)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let changed = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAADUlEQVR4nGP4zwAE/wEHAAH/4iOeWQAAAABJRU5ErkJggg=="
        guard let url = request.url, url.path == "/api/fs/read/chart.png" else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let folder = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "location[directory]" }?.value
        let replaced = folder == "/fixture/after" || (folder == "/fixture" && Self.replaced.withLock { $0 })
        guard let bytes = Data(base64Encoded: replaced ? changed : pixel),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Length": String(bytes.count)]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Test func importUsesActualPhotoTypeAndRejectsOverLimitFiles() throws {
    let data = try #require(Data(base64Encoded: pixel))
    let photo = try OCAttachmentImport.photo(data, index: 1)
    #expect(photo.mime == "image/png" && photo.name == "Photo 1.png" && photo.data == data)

    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }

    let image = try fixturePhoto()
    let heic = NSMutableData()
    let writer = try #require(CGImageDestinationCreateWithData(heic, UTType.heic.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(writer, image, nil)
    if CGImageDestinationFinalize(writer) {
        let selected = try OCAttachmentImport.photo(heic as Data, index: 2)
        #expect(selected.mime == "image/jpeg" && selected.name == "Photo 2.jpeg")
        let url = directory.appending(component: "Trail 1.2.heic")
        try (heic as Data).write(to: url)
        let file = try OCAttachmentImport.pickedFile(url)
        #expect(file.mime == selected.mime && file.name == "Trail 1.2.jpeg" && file.data != (heic as Data))
    }

    let located = try locatedPhoto(image)
    #expect(try hasLocation(located))
    #expect(try !hasLocation(OCAttachmentImport.photo(located, index: 3).data))

    let oversized = directory.appending(component: "large.dat")
    try Data().write(to: oversized)
    let handle = try FileHandle(forWritingTo: oversized)
    try handle.truncate(atOffset: UInt64(OCPromptFile.maximumBytes + 1))
    try handle.close()
    #expect(throws: OCError.self) { try OCAttachmentImport.file(oversized) }
    #expect(throws: OCError.self) { try OCAttachmentImport.pickedFile(oversized) }
}

@Test func filesPickerRemovesPhotoLocationAndKeepsOtherFiles() throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }

    let located = try locatedPhoto(fixturePhoto())
    try #require(try hasLocation(located))
    let url = directory.appending(component: "Trail 1.2.jpg")
    try located.write(to: url)
    let file = try OCAttachmentImport.pickedFile(url)
    #expect(file.name == "Trail 1.2.jpg" && file.mime == "image/jpeg")
    #expect(try !hasLocation(file.data))

    let unnamedFormat = directory.appending(component: "Another trail")
    try located.write(to: unnamedFormat)
    let detected = try OCAttachmentImport.pickedFile(unnamedFormat)
    #expect(detected.name == "Another trail.jpeg" && detected.mime == "image/jpeg")
    #expect(try !hasLocation(detected.data))

    let bytes = Data([0, 42, 255])
    let ordinary = directory.appending(component: "Notes.bin")
    try bytes.write(to: ordinary)
    let plainFile = try OCAttachmentImport.pickedFile(ordinary)
    #expect(plainFile.name == "Notes.bin" && plainFile.data == bytes)

    let drawing = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"/>"#.utf8)
    let vector = directory.appending(component: "Logo.svg")
    try drawing.write(to: vector)
    let logo = try OCAttachmentImport.pickedFile(vector)
    #expect(logo.name == "Logo.svg" && logo.data == drawing)

    let scan = try locatedPhoto(fixturePhoto(), type: .tiff, count: 2)
    let source = try #require(CGImageSourceCreateWithData(scan as CFData, nil))
    try #require(CGImageSourceGetCount(source) == 2)
    try #require(try hasLocation(scan))
    let multiPage = directory.appending(component: "Two pages.tiff")
    try scan.write(to: multiPage)
    do {
        _ = try OCAttachmentImport.pickedFile(multiPage)
        Issue.record("The importer accepted a scan it could only convert one page at a time.")
    } catch let error as OCError {
        #expect(error.errorDescription == "This file has multiple images. Attach them separately.")
    }
}

private func fixturePhoto() throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    return try #require(context.makeImage())
}

private func locatedPhoto(_ image: CGImage, type: UTType = .jpeg, count: Int = 1) throws -> Data {
    let located = NSMutableData()
    let camera = try #require(CGImageDestinationCreateWithData(located, type.identifier as CFString, count, nil))
    CGImageDestinationAddImage(camera, image, [kCGImagePropertyGPSDictionary: [
        kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 34.5, kCGImagePropertyGPSLongitudeRef: "E"
    ]] as CFDictionary)
    for _ in 1..<count { CGImageDestinationAddImage(camera, image, nil) }
    try #require(CGImageDestinationFinalize(camera))
    return located as Data
}

private func hasLocation(_ data: Data) throws -> Bool {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    return properties?[kCGImagePropertyGPSDictionary] != nil
}

@Test func mediaPreviewDecodesImagesAndTextOffMainThreadAndSkipsSVG() async throws {
    let pngBytes = try #require(Data(base64Encoded: pixel))
    let pngFile = try OCMediaFile(filename: "dot.png", bytes: pngBytes)
    let pngItem = OCMediaItem.attachment(try #require(OCMessageAttachment(id: "att_png", raw: ["mime": "image/png", "name": "dot.png"])))
    guard case .image(let image) = await OCMediaPreviewContent.decode(pngFile, item: pngItem) else {
        Issue.record("Expected decoded image preview")
        return
    }
    #expect(image.width == 1 && image.height == 1)

    let shortFile = try OCMediaFile(filename: "note.txt", bytes: Data("hello".utf8))
    let textItem = OCMediaItem.attachment(try #require(OCMessageAttachment(id: "att_txt", raw: ["mime": "text/plain", "name": "note.txt"])))
    guard case .text(let shortText, let shortTruncated) = await OCMediaPreviewContent.decode(shortFile, item: textItem) else {
        Issue.record("Expected short text preview")
        return
    }
    #expect(shortText == "hello" && !shortTruncated)

    let longBytes = Data(repeating: 65, count: OCMediaPreviewContent.textLimit + 32)
    let longFile = try OCMediaFile(filename: "big.txt", bytes: longBytes)
    guard case .text(let longText, let longTruncated) = await OCMediaPreviewContent.decode(longFile, item: textItem) else {
        Issue.record("Expected truncated text preview")
        return
    }
    #expect(longTruncated && longText.utf8.count == OCMediaPreviewContent.textLimit)

    let svgFile = try OCMediaFile(filename: "icon.svg", bytes: Data("<svg></svg>".utf8))
    let svgItem = OCMediaItem.attachment(try #require(OCMessageAttachment(id: "att_svg", raw: ["mime": "image/svg+xml", "name": "icon.svg"])))
    guard case .unavailable = await OCMediaPreviewContent.decode(svgFile, item: svgItem) else {
        Issue.record("Expected SVG preview to stay unavailable")
        return
    }

    let pdfFile = try OCMediaFile(filename: "doc.pdf", bytes: Data("%PDF-1.4".utf8))
    let pdfItem = OCMediaItem.attachment(try #require(OCMessageAttachment(id: "att_pdf", raw: ["mime": "application/pdf", "name": "doc.pdf"])))
    guard case .pdf = await OCMediaPreviewContent.decode(pdfFile, item: pdfItem) else {
        Issue.record("Expected PDF preview")
        return
    }

    let binFile = try OCMediaFile(filename: "data.bin", bytes: Data([0, 1, 2]))
    let binItem = OCMediaItem.attachment(try #require(OCMessageAttachment(id: "att_bin", raw: ["mime": "application/octet-stream", "name": "data.bin"])))
    guard case .unavailable = await OCMediaPreviewContent.decode(binFile, item: binItem) else {
        Issue.record("Expected binary preview to be unavailable")
        return
    }
}

@Test @MainActor func aBrokenMovieKeepsItsOriginalWithoutOfferingPlayback() async throws {
    let bytes = Data("Incomplete video".utf8)
    let movie = try OCMediaFile(filename: "clip.mp4", bytes: bytes)
    #expect(await OCMediaPreview.playbackItem(movie) == nil)
    #expect(try Data(contentsOf: movie.url) == bytes)

    let audio = try OCMediaFile(filename: "clip.wav", bytes: OCVoiceWAV.file(Data(count: 32_000)))
    #expect(await OCMediaPreview.playbackItem(audio) != nil)
}

@MainActor
@Test func mediaButtonLoadKeyRetriesOnReconnectOnlyBeforeLoaded() {
    let catalogs = OCCatalogChanges()
    let rev0 = catalogs.revision(.plugins, in: "")
    let pendingBefore = OCMediaButton.LoadKey(itemID: "att_1", hasPicture: false, revision: rev0)
    let loadedBefore = OCMediaButton.LoadKey(itemID: "att_1", hasPicture: true, revision: rev0)

    #expect(catalogs.enqueue("server.connected", directory: nil))
    catalogs.publish()
    let rev1 = catalogs.revision(.plugins, in: "")
    let pendingAfter = OCMediaButton.LoadKey(itemID: "att_1", hasPicture: false, revision: rev1)
    let loadedAfter = OCMediaButton.LoadKey(itemID: "att_1", hasPicture: true, revision: rev1)

    #expect(pendingAfter != pendingBefore)
    #expect(loadedAfter == loadedBefore)
}

private let stockMediaFixture = "OC_DIRECT_MEDIA_FIXTURE"

private struct MediaFixture: Decodable {
    let port: Int
    let pairingCode: String
    let directory: String
}

@Test(.enabled(if: ProcessInfo.processInfo.environment[stockMediaFixture] != nil))
func nativeStockMediaReferencesQueueToolBytesAndOriginalAsset() async throws {
    let manifest = try #require(ProcessInfo.processInfo.environment[stockMediaFixture])
    let fixture = try JSONDecoder().decode(MediaFixture.self, from: Data(contentsOf: URL(fileURLWithPath: manifest)))
    guard (1...65535).contains(fixture.port), let origin = URL(string: "http://127.0.0.1:\(fixture.port)") else {
        throw OCError("The synthetic media fixture address was invalid.")
    }
    let api = try await OCAPI(baseURL: origin, token: OCAPI.redeem(fixture.pairingCode, at: origin))
    #expect(try await api.get("/api/info")["version"] == "2.6.6")
    let client = OCSessionClient(api: api)
    let busy = try await client.create(directory: fixture.directory)
    let png = try #require(Data(base64Encoded: pixel))
    let file = try OCPromptFile(data: png, name: "queued.png", mimeType: "image/png")
    let other = try await client.create(directory: fixture.directory)
    let ref = try OCPromptFile(data: png, name: "fixture.png", mimeType: "image/png")
    let fileID = OCSessionClient.newMessageID()
    try await client.send(other.id, messageID: fileID, text: "Synthetic attachment turn.", files: [ref])
    let history = try await eventually("Delivered native reference was unavailable.") {
        try await client.history(other.id).rows.first(where: { $0.id == fileID })
    }
    let historyFile = try #require(history.files.first)
    #expect(historyFile.mediaHash != nil && historyFile.inlineData == nil && historyFile.mimeType == "image/png")
    #expect(try await client.attachmentData(historyFile) == png)
    let single = try await client.message(other.id, messageID: fileID)
    #expect(single.files.first?.mediaHash == historyFile.mediaHash)
    let inline = try await api.get("/api/session/" + OCAPI.segment(other.id) + "/message/" + OCAPI.segment(fileID))
    let inlineFile = try #require(OCMessage(raw: inline["data"]).files.first)
    #expect(inlineFile.mediaHash == nil && inlineFile.inlineData == png)

    let asset = try await eventually("Session asset index omitted the original blob.") {
        try await client.assets(other.id).rows.first(where: { $0.name == "fixture.png" && $0.blobID != nil })
    }
    let original = try await OCMediaItem.asset(asset).load(api: api)
    #expect(try Data(contentsOf: original.url) == png)
    #expect(try await client.assets(busy.id).rows.isEmpty)

    let mediaPath = URL(fileURLWithPath: fixture.directory).appending(component: "tool.png")
    try png.write(to: mediaPath)
    try await client.send(other.id, messageID: OCSessionClient.newMessageID(), text: "Read the synthetic media.")
    let toolFile = try await eventually("Native read did not expose its output file.") {
        try await client.history(other.id).rows.flatMap(\.parts).compactMap(\.tool)
            .flatMap(\.files).first
    }
    #expect(try await client.attachmentData(toolFile) == png)

    try await client.send(busy.id, messageID: OCSessionClient.newMessageID(), text: "Hold the synthetic native run for interruption.")
    _ = try await eventually("Synthetic run did not go active.") { try await client.active()[busy.id] }
    let queuedID = OCSessionClient.newMessageID()
    try await client.send(busy.id, messageID: queuedID, text: "", files: [file], delivery: .queue)
    let queued = try await eventually("Native inbox did not preserve the queued file-only message.") {
        try await client.inbox(busy.id).compactMap(OCQueuedPrompt.init(raw:)).first { $0.id == queuedID }
    }
    let queuedFile = try #require(queued.files.first)
    #expect(queued.text == nil && queuedFile.name == "queued.png" && queuedFile.mediaHash != nil)
    #expect(try await client.attachmentData(queuedFile) == png)
}

private func eventually<T: Sendable>(_ error: String, _ read: () async throws -> T?) async throws -> T {
    let clock = ContinuousClock()
    let finish = clock.now.advanced(by: .seconds(8))
    while clock.now < finish {
        if let result = try await read() { return result }
        try await clock.sleep(for: .milliseconds(50))
    }
    throw OCError(error)
}

import Foundation
#if os(macOS)
import AppKit
import ImageIO
import PDFKit
import SwiftUI
#endif
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import OpenCodeKit

@Suite(.serialized)
struct OCDriveInlineTests {
    private func makeAPI() throws -> OCAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DriveWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://drive-fixture.invalid")),
                         token: "fixture-only", transport: URLSession(configuration: configuration))
    }

    private func makeInfo(_ id: String, filename: String = "Fixture.bin",
                          mime: String = "application/octet-stream", size: Int? = nil,
                          modified: String? = nil) throws -> OCDriveInfo {
        var value: OCValue = ["id": .string(id), "name": .string(filename),
                              "filename": .string(filename), "mimeType": .string(mime)]
        if let size { value["size"] = .number(Decimal(size)) }
        if let modified { value["modifiedTime"] = .string(modified) }
        return try #require(OCDriveInfo(value))
    }

    private func temporary(_ bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "drive-source-" + UUID().uuidString)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    @Test func driveLinksKnowTheirFileOrFolder() throws {
        let hosts = [
            "https://drive.google.com/file/d/abc_123/view?usp=sharing",
            "https://drive.google.com/file/u/0/d/abc_123/view",
            "https://drive.google.com/open?id=abc_123",
            "https://docs.google.com/document/d/abc_123/edit",
            "https://docs.google.com/document/u/0/d/abc_123/edit",
            "https://docs.google.com/spreadsheets/d/abc_123/edit",
            "https://docs.google.com/presentation/d/abc_123/edit",
            "https://drive.google.com/drive/folders/abc_123",
        ]
        for address in hosts {
            let url = try #require(URL(string: address))
            let link = try #require(OCDriveLink(url))
            #expect(link.fileID == "abc_123", "\(address)")
        }
        let publishedURL = try #require(URL(string: "https://docs.google.com/document/d/e/2PACX/pub"))
        let published = try #require(OCDriveLink(publishedURL))
        #expect(published.fileID == nil)
        let outside = try #require(URL(string: "https://example.com/file/d/abc/view"))
        #expect(OCDriveLink(outside) == nil)
        let search = try #require(URL(string: "https://www.google.com/search?q=drive"))
        #expect(OCDriveLink(search) == nil)
    }

    @Test func infoReadsTypeSizeAndAddress() throws {
        let document = try #require(OCDriveInfo([
            "id": "d1", "name": "Plan notes", "filename": "Plan notes.pdf",
            "mimeType": "application/pdf", "size": 2048,
            "url": "https://docs.google.com/document/d/d1/edit", "modifiedTime": "2026-01-01T00:00:00Z"
        ]))
        #expect(document.contentType.conforms(to: .pdf))
        #expect(document.size == 2048)
        #expect(document.url?.host() == "docs.google.com")
        #expect(document.modifiedTime == "2026-01-01T00:00:00Z")
        let scoped = try #require(OCDriveInfo(["id": "d1", "name": "Plan", "filename": "Plan.pdf",
                                               "mimeType": "application/pdf", "account": "abc"]))
        #expect(scoped.account == "abc")
        #expect(!document.isImagePreview && !document.isVideoPreview)

        let picture = try makeInfo("p1", filename: "Photo.jpg", mime: "image/jpeg")
        #expect(picture.isImagePreview && !picture.isVideoPreview)
        let video = try makeInfo("v1", filename: "Clip.mp4", mime: "video/mp4")
        #expect(video.isVideoPreview && !video.isImagePreview)
        let empty = try makeInfo("s1", filename: "Small.txt", mime: "text/plain")
        #expect(empty.size == nil)
        #expect(OCDriveInfo(["id": .string("x"), "name": .string("x")]) == nil)
    }

    @Test func videoPreviewIsRecognizedAndEmptyVideoExplainsItself() throws {
        let file = try OCMediaFile(filename: "Clip.mp4", bytes: Data([1, 2, 3]))
        let original = OCFileOriginal(file: file, byteCount: 3, kind: .mpeg4Movie)
        guard case .video = try original.preview() else {
            Issue.record("Expected a video preview")
            return
        }
        #expect(OCFileOriginal.Preview.video.findTitle == nil)
        let empty = OCFileOriginal(file: file, byteCount: 0, kind: .mpeg4Movie)
        #expect(throws: OCError.self) { try empty.preview() }
    }

    @Test func anOlderPluginHasNoFileInfoMethod() async throws {
        DriveWire.reset(methodMissing: true)
        let api = try makeAPI()
        let drive = OCGoogleDrive(api: api, directory: "/fixture")
        await #expect(throws: OCError.self) {
            _ = try await drive.fileInfo("f1")
        }
        do {
            _ = try await drive.fileInfo("f1")
            Issue.record("Expected the old plugin to be recognized")
        } catch let error as OCError {
            #expect(error.rpcMethodMissing)
        }
    }

    @Test func driveFileStreamsChunksIntoTheCacheAndCleansUp() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "drive-cache-" + UUID().uuidString,
                                                                    directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data((0..<1_100_000).map { UInt8(truncatingIfNeeded: $0) })
        DriveWire.reset(payload: payload)
        let api = try makeAPI()
        let drive = OCGoogleDrive(api: api, directory: "/fixture")
        let cache = OCDriveCache(root: root, limit: 2_000_000)
        let info = try makeInfo("f1", filename: "Fixture.bin", size: payload.count)

        let first = try await OCDriveFiles.load(info, from: drive, cache: cache)
        #expect(try Data(contentsOf: first.url) == payload)
        #expect(first.url.path.hasPrefix(root.path))
        let calls = DriveWire.calls()
        #expect(calls.filter { $0 == "fileStart:f1" }.count == 1)
        #expect(calls.filter { $0 == "fileFinish:inline-1-AAAAAA" }.count == 1)
        #expect(calls.filter { $0.hasPrefix("fileChunk:") }.count == 3)

        let second = try await OCDriveFiles.load(info, from: drive, cache: cache)
        #expect(try Data(contentsOf: second.url) == payload)
        #expect(DriveWire.calls().filter { $0 == "fileStart:f1" }.count == 1)
    }

    @Test func aFailedChunkRemovesItsServerCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "drive-cache-" + UUID().uuidString,
                                                                    directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        DriveWire.reset(payload: Data(repeating: 9, count: 600_000), failAt: 524_288)
        let api = try makeAPI()
        let drive = OCGoogleDrive(api: api, directory: "/fixture")
        let cache = OCDriveCache(root: root, limit: 2_000_000)
        let info = try makeInfo("f2", size: 600_000)
        await #expect(throws: OCError.self) {
            _ = try await OCDriveFiles.load(info, from: drive, cache: cache)
        }
        #expect(DriveWire.calls().filter { $0 == "fileFinish:inline-1-AAAAAA" }.count == 1)
    }

    @Test func cacheRemovesTheOldestCopiesOnceItIsFull() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "drive-cache-" + UUID().uuidString,
                                                                    directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = OCDriveCache(root: root, limit: 10)
        let a = try makeInfo("a", filename: "a.txt", size: 4, modified: "1")
        let b = try makeInfo("b", filename: "b.txt", size: 4, modified: "1")
        let c = try makeInfo("c", filename: "c.txt", size: 4, modified: "1")
        let aStored = await cache.store(try temporary(4), for: a, filename: a.filename)
        let storedA = try #require(aStored)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)],
                                              ofItemAtPath: storedA.path)
        let bStored = await cache.store(try temporary(4), for: b, filename: b.filename)
        let storedB = try #require(bStored)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1800)],
                                              ofItemAtPath: storedB.path)
        let cStored = await cache.store(try temporary(4), for: c, filename: c.filename)
        let storedC = try #require(cStored)
        let aURL = await cache.cachedURL(for: a)
        #expect(aURL == nil)
        let bOptional = await cache.cachedURL(for: b)
        let bURL = try #require(bOptional)
        #expect(try Data(contentsOf: bURL) == Data(repeating: 7, count: 4))
        let cURL = await cache.cachedURL(for: c)
        #expect(cURL?.path == storedC.path)
        #expect(try Data(contentsOf: storedC) == Data(repeating: 7, count: 4))

        let big = try makeInfo("big", filename: "big.txt", size: 20, modified: "1")
        let bigSource = try temporary(20)
        let bigStored = await cache.store(bigSource, for: big, filename: big.filename)
        #expect(bigStored == nil)
        try? FileManager.default.removeItem(at: bigSource)
        try Data(repeating: 1, count: 3).write(to: storedC)
        let damaged = await cache.cachedURL(for: c)
        #expect(damaged == nil)
    }
    @Test func anUnavailablePluginFallsBackToTheBrowser() async throws {
        DriveWire.reset(unavailable: true)
        let api = try makeAPI()
        let drive = OCGoogleDrive(api: api, directory: "/fixture")
        do {
            _ = try await drive.fileInfo("f1")
            Issue.record("Expected the unavailable plugin to be recognized")
        } catch let error as OCError {
            #expect(error.rpcUnavailable)
            #expect(error.driveInlineUnavailable)
        }
        #expect(OCError("older", rpcMethodMissing: true).driveInlineUnavailable)
        #expect(!OCError("other").driveInlineUnavailable)
    }

    @Test func cardsOnlyAskForPreviewsWhenTheyAreOnScreen() throws {
        let media = try #require(OCDriveMediaKind(filename: "Photo.png"))
        #expect(OCDriveFileCard.previewKey(isVisible: true, onScreen: true, isWaiting: false, id: "f1", name: "Photo.png",
                                           mediaKind: media, supportsPreview: nil) == "f1 Photo.png")
        #expect(OCDriveFileCard.previewKey(isVisible: false, onScreen: true, isWaiting: false, id: "f1", name: "Photo.png",
                                           mediaKind: media, supportsPreview: true) == nil)
        #expect(OCDriveFileCard.previewKey(isVisible: true, onScreen: false, isWaiting: false, id: "f1", name: "Photo.png",
                                           mediaKind: media, supportsPreview: true) == nil)
        #expect(OCDriveFileCard.previewKey(isVisible: true, onScreen: true, isWaiting: false, id: "f1", name: "Photo.png",
                                           mediaKind: media, supportsPreview: false) == nil)
        #expect(OCDriveFileCard.previewKey(isVisible: true, onScreen: true, isWaiting: false, id: "f1", name: "Plan.pdf",
                                           mediaKind: nil, supportsPreview: true) == nil)
        #expect(OCDriveFileCard.previewKey(isVisible: true, onScreen: true, isWaiting: true, id: "w1", name: "Photo.png",
                                           mediaKind: media, supportsPreview: true) == nil)
        #expect(!OCDriveFileCard.showsPreview(mediaKind: media, supportsPreview: nil),
                "No preview box appears before the server says it supports previews.")
        #expect(!OCDriveFileCard.showsPreview(mediaKind: media, supportsPreview: false))
        #expect(OCDriveFileCard.showsPreview(mediaKind: media, supportsPreview: true))
        #expect(!OCDriveFileCard.showsPreview(mediaKind: nil, supportsPreview: true))
    }

    @Test func cacheIsSeparatedByServerAndAccountAndClearedOnDisconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "drive-cache-" + UUID().uuidString,
                                                                    directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = OCDriveCache(root: root, limit: 100)
        let info = try makeInfo("same", filename: "same.txt", size: 4, modified: "1")
        let stored = await cache.store(try temporary(4), for: info, filename: info.filename, scope: "server-a|account-1")
        let serverA = try #require(stored)
        #expect(await cache.cachedURL(for: info, scope: "server-a|account-1") != nil)
        #expect(await cache.cachedURL(for: info, scope: "server-b|account-1") == nil)
        #expect(await cache.cachedURL(for: info, scope: "server-a|account-2") == nil)
        let active = OCMediaFile(cachedURL: serverA)
        let otherStored = await cache.store(try temporary(4), for: try makeInfo("other", filename: "other.txt", size: 4, modified: "1"),
                                            filename: "other.txt", scope: "server-a|account-1")
        let other = try #require(otherStored)
        await cache.clear()
        #expect(active.url == serverA)
        #expect(FileManager.default.fileExists(atPath: serverA.path))
        #expect(!FileManager.default.fileExists(atPath: other.path))
    }

    @Test func anActiveCachedCopyIsNotEvicted() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "drive-cache-" + UUID().uuidString,
                                                                    directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = OCDriveCache(root: root, limit: 10)
        let a = try makeInfo("a", filename: "a.txt", size: 4, modified: "1")
        let b = try makeInfo("b", filename: "b.txt", size: 4, modified: "1")
        let c = try makeInfo("c", filename: "c.txt", size: 4, modified: "1")
        let aValue = await cache.store(try temporary(4), for: a, filename: a.filename)
        let aStored = try #require(aValue)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: aStored.path)
        let active = OCMediaFile(cachedURL: aStored)
        let bValue = await cache.store(try temporary(4), for: b, filename: b.filename)
        let bStored = try #require(bValue)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -1800)], ofItemAtPath: bStored.path)
        let cValue = await cache.store(try temporary(4), for: c, filename: c.filename)
        _ = try #require(cValue)
        #expect(active.url == aStored)
        #expect(FileManager.default.fileExists(atPath: aStored.path))
        #expect(!FileManager.default.fileExists(atPath: bStored.path))
    }

    @Test func concurrentLoadsShareOneServerDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "drive-cache-" + UUID().uuidString,
                                                                    directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data(repeating: 5, count: 700_000)
        DriveWire.reset(payload: payload)
        let api = try makeAPI()
        let drive = OCGoogleDrive(api: api, directory: "/fixture")
        let cache = OCDriveCache(root: root, limit: 2_000_000)
        let info = try makeInfo("f1", filename: "Fixture.bin", size: payload.count)
        async let one = OCDriveFiles.load(info, from: drive, cache: cache)
        async let two = OCDriveFiles.load(info, from: drive, cache: cache)
        let (first, second) = try await (one, two)
        #expect(try Data(contentsOf: first.url) == payload)
        #expect(try Data(contentsOf: second.url) == payload)
        #expect(DriveWire.calls().filter { $0 == "fileStart:f1" }.count == 1)
    }

}

private final class DriveWire: URLProtocol {
    struct Item {
        let info: OCValue
        let data: Data
    }
    struct State {
        var payload = Data()
        var items: [String: Item] = [:]
        var active: Data?
        var methodMissing = false
        var unavailable = false
        var failAt: Int?
        var calls: [String] = []
    }

    static let state = Mutex<State>(State())

    static func reset(payload: Data = Data(), methodMissing: Bool = false, unavailable: Bool = false, failAt: Int? = nil) {
        state.withLock { $0 = State(payload: payload, methodMissing: methodMissing, unavailable: unavailable, failAt: failAt, calls: []) }
    }

    static func reset(items: [String: Item]) {
        state.withLock { $0 = State(items: items, calls: []) }
    }

    static func calls() -> [String] { state.withLock { $0.calls } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "drive-fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let method = url.pathComponents.last,
              url.path.hasPrefix("/api/rpc/unbound.drive/") else {
            fail()
            return
        }
        let input = body()?["input"] ?? .null
        let missing = Self.state.withLock { ($0.methodMissing, $0.unavailable) }
        if missing.0 {
            send(400, ["_tag": "RpcError", "type": "rpc.method_not_found"])
            return
        }
        if missing.1 {
            send(400, ["_tag": "RpcError", "type": "rpc.unavailable"])
            return
        }
        switch method {
        case "fileInfo":
            let id = input["id"].string ?? ""
            let found = Self.state.withLock { $0.items[id] }
            if let found {
                send(200, ["output": found.info])
            } else {
                send(200, ["output": ["ok": true, "id": "f1", "name": "Fixture.bin", "filename": "Fixture.bin",
                                      "mimeType": "application/octet-stream", "size": 3]])
            }
        case "fileStart":
            let id = input["id"].string ?? ""
            let started = Self.state.withLock { state -> (Data, OCValue) in
                state.calls.append("fileStart:" + id)
                let item = state.items[id]
                let data = item?.data ?? state.payload
                state.active = data
                return (data, item?.info ?? ["ok": true, "id": .string(id), "name": "Fixture.bin", "filename": "Fixture.bin",
                                              "mimeType": "application/octet-stream"])
            }
            let info = started.1
            send(200, ["output": ["ok": true, "token": "inline-1-AAAAAA", "size": .number(Decimal(started.0.count)),
                                  "filename": .string(info["filename"].string ?? "Fixture.bin"),
                                  "mimeType": .string(info["mimeType"].string ?? "application/octet-stream")]])
        case "fileChunk":
            let offset = input["offset"].int ?? 0
            let length = input["length"].int ?? 0
            let result = Self.state.withLock { state -> (Data, Int?) in
                state.calls.append("fileChunk:\(offset)")
                let data = state.active ?? state.payload
                if let failAt = state.failAt, offset == failAt { return (Data(), failAt) }
                let start = min(offset, data.count)
                let end = min(start + length, data.count)
                return (data.subdata(in: start..<end), nil)
            }
            if result.1 != nil {
                send(200, ["output": ["ok": false, "message": "Google Drive didn’t send a part of this file."]])
            } else {
                send(200, ["output": ["ok": true, "base64": .string(result.0.base64EncodedString()),
                                      "length": .number(Decimal(result.0.count))]])
            }
        case "fileFinish":
            let token = input["token"].string ?? ""
            Self.state.withLock { state in
                state.calls.append("fileFinish:" + token)
                state.active = nil
            }
            send(200, ["output": ["ok": true, "done": true]])
        default:
            send(200, ["output": ["ok": true]])
        }
    }

    override func stopLoading() {}

    private func fail() {
        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
    }

    private func body() -> OCValue? {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(contentsOf: buffer[0..<read])
            }
        }
        return try? JSONDecoder().decode(OCValue.self, from: data)
    }

    private func send(_ status: Int, _ value: OCValue) {
        guard let url = request.url, let data = try? JSONEncoder().encode(value),
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json",
                                                            "Content-Length": String(data.count)]) else {
            fail()
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

#if os(macOS)
extension OCDriveInlineTests {
    @Test @MainActor func macDrivePicturesLookRightInLightAndDark() async throws {
        guard let directory = ProcessInfo.processInfo.environment["OC_DRIVE_SCREENSHOTS_DIR"],
              let assets = ProcessInfo.processInfo.environment["OC_DRIVE_SCREENSHOTS_ASSETS"] else { return }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        let source = URL(fileURLWithPath: assets, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let photo = try Data(contentsOf: source.appending(path: "Photo.png"))
        let clip = try Data(contentsOf: source.appending(path: "Clip.mp4"))
        let plan = try Data(contentsOf: source.appending(path: "Plan.pdf"))
        let photoSource = try #require(CGImageSourceCreateWithData(photo as CFData, nil))
        let photoImage = try #require(CGImageSourceCreateImageAtIndex(photoSource, 0, nil))
        let planURL = FileManager.default.temporaryDirectory.appending(path: "drive-fullscreen-\(UUID().uuidString).pdf")
        try plan.write(to: planURL)
        defer { try? FileManager.default.removeItem(at: planURL) }
        func info(_ id: String, _ name: String, _ mime: String, _ size: Int, _ url: String) -> OCValue {
            ["ok": true, "id": .string(id), "name": .string(name), "filename": .string(name),
             "mimeType": .string(mime), "size": .number(Decimal(size)), "url": .string(url),
             "modifiedTime": "2026-01-01T00:00:00Z"]
        }
        let photoInfo = info("shot-photo", "Photo.png", "image/png", photo.count, "https://drive.google.com/file/d/shot-photo/view")
        let clipInfo = info("shot-clip", "Clip.mp4", "video/mp4", clip.count, "https://drive.google.com/file/d/shot-clip/view")
        let planInfo = info("shot-plan", "Plan notes.pdf", "application/pdf", plan.count, "https://drive.google.com/file/d/shot-plan/view")
        let api = try makeAPI()
        let drive = OCGoogleDrive(api: api, directory: "/fixture")
        let items: [String: DriveWire.Item] = [
            "shot-photo": .init(info: photoInfo, data: photo),
            "shot-clip": .init(info: clipInfo, data: clip),
            "shot-plan": .init(info: planInfo, data: plan),
        ]

        func render<V: View>(_ view: V, width: CGFloat, height: CGFloat, settle: TimeInterval) async throws -> Data {
            let size = CGSize(width: width, height: height)
            let host = NSHostingView(rootView: view.frame(width: width, height: height))
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 80, y: 80), size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.contentView = nil; window.close() }
            let deadline = ContinuousClock.now + .seconds(settle)
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
            }
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        }

        func renderLayer<V: View>(_ view: V, width: CGFloat, height: CGFloat, settle: TimeInterval) async throws -> Data {
            let size = CGSize(width: width, height: height)
            let host = NSHostingView(rootView: view.frame(width: width, height: height))
            host.wantsLayer = true
            let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: 80, y: 80), size: size),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderFrontRegardless()
            defer { window.contentView = nil; window.close() }
            let deadline = ContinuousClock.now + .seconds(settle)
            while ContinuousClock.now < deadline {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
            }
            let scale = window.backingScaleFactor
            let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale),
                                                    pixelsHigh: Int(height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                    bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            let graphics = try #require(NSGraphicsContext(bitmapImageRep: rep))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            let context = graphics.cgContext
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: 0, y: height)
            context.scaleBy(x: 1, y: -1)
            host.layer?.render(in: context)
            NSGraphicsContext.restoreGraphicsState()
            return try #require(rep.representation(using: .png, properties: [:]))
        }

        for dark in [false, true] {
            let name = dark ? "dark" : "light"
            let palette: DuetPalette = dark ? .dark : .light
            let scheme: ColorScheme = dark ? .dark : .light
            DriveWire.reset(items: items)
            let card = try #require(OCDriveFile(["action": "saved", "id": "shot-photo", "name": "Photo.png",
                                                 "size": .number(Decimal(photo.count)), "folder": "Website",
                                                 "url": "https://drive.google.com/file/d/shot-photo/view"]))
            let cardView = ScrollView {
                OCDriveFileCard(file: card, drive: drive, isVisible: true, onOpen: { _ in })
                    .padding(20)
            }
            .background(palette.background)
            .environment(\.duetPalette, palette)
            .environment(\.colorScheme, scheme)
            let cardImage = try await render(cardView, width: 380, height: 300, settle: 2.5)
            try cardImage.write(to: output.appending(path: "mac-\(name)-card.png"))

            let picture = OCFilePreview(drive: drive, info: try #require(OCDriveInfo(photoInfo)),
                                        url: URL(string: "https://drive.google.com/file/d/shot-photo/view"))
                .background(palette.background)
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
                .environment(\.scenePhase, .active)
            let pictureImage = try await render(picture, width: 760, height: 560, settle: 3)
            try pictureImage.write(to: output.appending(path: "mac-\(name)-picture.png"))

            let video = OCFilePreview(drive: drive, info: try #require(OCDriveInfo(clipInfo)),
                                      url: URL(string: "https://drive.google.com/file/d/shot-clip/view"))
                .background(palette.background)
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
                .environment(\.scenePhase, .active)
            let videoImage = try await render(video, width: 760, height: 560, settle: 4)
            try videoImage.write(to: output.appending(path: "mac-\(name)-video.png"))

            let document = OCFilePreview(drive: drive, info: try #require(OCDriveInfo(planInfo)),
                                         url: URL(string: "https://drive.google.com/file/d/shot-plan/view"))
                .background(palette.background)
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
                .environment(\.scenePhase, .active)
            let documentImage = try await render(document, width: 760, height: 560, settle: 3)
            try documentImage.write(to: output.appending(path: "mac-\(name)-document.png"))
            let documentLayer = try await renderLayer(document, width: 760, height: 560, settle: 3)
            try documentLayer.write(to: output.appending(path: "mac-\(name)-document-layer.png"))

            let fullPicture = OCFullScreenFrame(media: .picture(photoImage,
                CGSize(width: photoImage.width, height: photoImage.height), label: "Photo.png"), close: {})
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
            let fullPictureImage = try await render(fullPicture, width: 960, height: 540, settle: 1.5)
            try fullPictureImage.write(to: output.appending(path: "mac-\(name)-fullscreen-picture.png"))

            let fullDocument = OCFullScreenFrame(media: .pdf(planURL), close: {})
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
            let fullDocumentImage = try await render(fullDocument, width: 960, height: 540, settle: 2)
            try fullDocumentImage.write(to: output.appending(path: "mac-\(name)-fullscreen-document.png"))
            if let pdf = PDFDocument(data: plan), let page = pdf.page(at: 0),
               let tiff = page.thumbnail(of: CGSize(width: 728, height: 520), for: .mediaBox).tiffRepresentation,
               let pageRep = NSBitmapImageRep(data: tiff),
               let pagePNG = pageRep.representation(using: .png, properties: [:]) {
                try pagePNG.write(to: output.appending(path: "mac-\(name)-document-page.png"))
            }
        }
    }
}
#endif
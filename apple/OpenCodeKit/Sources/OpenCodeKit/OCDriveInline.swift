import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

/// Limits for Google Drive files opened inside Unbound.
enum OCDrivePreviewLimits {
    /// Files larger than this show their size and wait for a tap before they load.
    static let automaticBytes: Int64 = 24 * 1_024 * 1_024
    /// Copies kept on the device for the next time a file is opened.
    static let cacheBytes: Int64 = 200 * 1_024 * 1_024
    static let chunkBytes = 512 * 1_024
}

/// A link to Google Drive or a Google document in a conversation.
struct OCDriveLink: Hashable, Sendable {
    let url: URL
    let fileID: String?

    init?(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host()?.lowercased(),
              ["drive.google.com", "docs.google.com", "sheets.google.com", "slides.google.com"].contains(host) else {
            return nil
        }
        let parts = url.pathComponents.filter { $0 != "/" }
        func valid(_ value: String) -> Bool {
            !value.isEmpty && value != "e" && value.count <= 200
                && value.unicodeScalars.allSatisfy {
                    CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-"
                }
        }
        var found: String?
        let marks = [parts.firstIndex(of: "folders"), parts.firstIndex(of: "d")].compactMap { $0 }.sorted()
        for mark in marks where mark + 1 < parts.count {
            let candidate = parts[mark + 1]
            if valid(candidate) { found = candidate; break }
        }
        if found == nil, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let value = items.first(where: { $0.name == "id" })?.value, valid(value) {
            found = value
        }
        self.url = url
        fileID = found
    }
}

/// What Google Drive says about a file: its name, type, size and where its Drive page is.
struct OCDriveInfo: Equatable, Sendable {
    let id: String
    let name: String
    let filename: String
    let mimeType: String
    let size: Int64?
    let url: URL?
    let modifiedTime: String?
    let account: String?

    init?(_ value: OCValue) {
        guard let id = value["id"].string, !id.isEmpty,
              let name = OCIntegrationAuth.display(value["name"].string, limit: 1000),
              let mimeType = value["mimeType"].string, !mimeType.isEmpty else { return nil }
        let rawFilename = value["filename"].string ?? name
        self.id = id
        self.name = name
        filename = OCDriveFiles.safeFilename(rawFilename)
        self.mimeType = mimeType
        size = value["size"].int.flatMap { $0 >= 0 ? Int64($0) : nil }
        url = OCIntegrationAuth.httpsURL(value["url"].string).flatMap {
            ["drive.google.com", "docs.google.com", "sheets.google.com", "slides.google.com"].contains($0.host()?.lowercased() ?? "") ? $0 : nil
        }
        modifiedTime = OCIntegrationAuth.display(value["modifiedTime"].string, limit: 200)
        account = OCIntegrationAuth.display(value["account"].string, limit: 200)
    }

    var contentType: UTType {
        UTType(mimeType: mimeType) ?? UTType(filenameExtension: OCPath.fileExtension(of: filename)) ?? .data
    }
    var isImagePreview: Bool { contentType.conforms(to: .image) && mimeType.lowercased() != "image/svg+xml" }
    var isVideoPreview: Bool { contentType.conforms(to: .movie) || contentType.conforms(to: .video) }
}

extension OCError {
    /// A missing or unavailable Drive plugin leaves links to the browser, as before.
    var driveInlineUnavailable: Bool { rpcMethodMissing || rpcUnavailable }
}

/// A Google Drive file to open in the reader, or the reason it can't be shown there.
struct OCDriveOpen: Identifiable, Sendable {
    let url: URL?
    let name: String?
    let fileID: String?
    let info: OCDriveInfo?
    let failure: String?

    var id: String { fileID ?? url?.absoluteString ?? name ?? "drive" }

    var driveURL: URL? {
        if let url { return url }
        if let url = info?.url { return url }
        if let fileID { return URL(string: "https://drive.google.com/file/d/\(fileID)/view") }
        return nil
    }
}

/// The info the server gives before a file starts to download.
struct OCDriveStart: Sendable {
    let token: String
    let size: Int64
    let mimeType: String?
    let filename: String?

    init?(_ value: OCValue) {
        guard let token = value["token"].string, !token.isEmpty, token.count <= 100,
              let size = value["size"].int, size >= 0 else { return nil }
        self.token = token
        self.size = Int64(size)
        mimeType = value["mimeType"].string
        filename = value["filename"].string
    }
}

/// A picture or video recognized by its name, so a card can keep a fixed preview height.
enum OCDriveMediaKind: Sendable {
    case image, video

    init?(filename: String) {
        let ext = OCPath.fileExtension(of: filename)
        guard let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .movie) || type.conforms(to: .video) {
            self = .video
        } else if type.conforms(to: .image) && type.preferredMIMEType?.lowercased() != "image/svg+xml" {
            self = .image
        } else {
            return nil
        }
    }
}

/// Keeps a cached copy alive while a view, player or share holds it.
enum OCDriveActiveFiles {
    private static let counts = Mutex<[String: Int]>([:])

    /// Folder listings may return a symlinked temporary path differently from the one we stored.
    private static func path(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func retain(_ url: URL) {
        let key = path(url)
        counts.withLock { $0[key, default: 0] += 1 }
    }

    static func release(_ url: URL) {
        let key = path(url)
        counts.withLock { counts in
            let next = (counts[key] ?? 0) - 1
            counts[key] = next > 0 ? next : nil
        }
    }

    static func hasActiveItem(in directory: URL) -> Bool {
        let folder = path(directory)
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"
        return counts.withLock { $0.keys.contains { $0.hasPrefix(prefix) } }
    }
}

/// Two views asking for the same file share one download.
actor OCDriveLoads {
    static let shared = OCDriveLoads()
    private var running: [String: Task<OCMediaFile, Error>] = [:]

    func load(key: String, _ work: @escaping @Sendable () async throws -> OCMediaFile) async throws -> OCMediaFile {
        if let task = running[key] { return try await task.value }
        let task = Task { try await work() }
        running[key] = task
        defer { running[key] = nil }
        return try await task.value
    }
}

/// Reads a Drive file in chunks into a file on this device, and keeps a bounded cache of them.
enum OCDriveFiles {
    static func safeFilename(_ raw: String) -> String {
        var text = ""
        for scalar in raw.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" || scalar.value < 32 || scalar.value == 127 {
                text.append(" ")
            } else {
                text.unicodeScalars.append(scalar)
            }
        }
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > 120 {
            let ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            let room = max(1, 120 - ext.count - (ext.isEmpty ? 0 : 1))
            name = String(base.prefix(room)) + (ext.isEmpty ? "" : "." + ext)
        }
        return name.isEmpty || name == "." || name == ".." ? "File" : name
    }

    static func scope(for info: OCDriveInfo, from drive: OCGoogleDrive) -> String {
        drive.api.pendingTaskScope + "\u{0}" + (info.account ?? "")
    }

    static func load(_ info: OCDriveInfo, from drive: OCGoogleDrive, cache: OCDriveCache = .shared) async throws -> OCMediaFile {
        let scope = scope(for: info, from: drive)
        let key = [scope, info.id, info.modifiedTime ?? "", info.size.map { String($0) } ?? "", info.mimeType, info.filename]
            .joined(separator: "\u{0}")
        return try await OCDriveLoads.shared.load(key: key) {
            try await loadUnshared(info, from: drive, cache: cache, scope: scope)
        }
    }

    private static func loadUnshared(_ info: OCDriveInfo, from drive: OCGoogleDrive,
                                     cache: OCDriveCache, scope: String) async throws -> OCMediaFile {
        if let cached = await cache.cachedURL(for: info, scope: scope) {
            return OCMediaFile(cachedURL: cached)
        }
        let started = try await drive.startFile(info.id)
        let filename = safeFilename(started.filename ?? info.filename)
        clearOldTemporaryCopies()
        let folder = FileManager.default.temporaryDirectory
            .appending(path: "unbound-drive-" + UUID().uuidString, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            await drive.finishFile(started.token)
            throw error
        }
        let temporary = folder.appending(component: filename)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil) else {
            try? FileManager.default.removeItem(at: folder)
            await drive.finishFile(started.token)
            throw OCError(String(localized: "Couldn’t keep a copy of this Google Drive file on this device."))
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                var offset: Int64 = 0
                while offset < started.size {
                    try Task.checkCancellation()
                    let wanted = Int(min(Int64(OCDrivePreviewLimits.chunkBytes), started.size - offset))
                    let data = try await drive.readChunk(token: started.token, offset: offset, length: wanted)
                    try Task.checkCancellation()
                    guard !data.isEmpty, data.count <= wanted else {
                        throw OCError(String(localized: "Google Drive didn’t send the whole file. Try again."))
                    }
                    try handle.write(contentsOf: data)
                    offset += Int64(data.count)
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
        } catch {
            await drive.finishFile(started.token)
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        await drive.finishFile(started.token)
        if started.size <= OCDrivePreviewLimits.cacheBytes,
           let cached = await cache.store(temporary, for: info, filename: filename, scope: scope) {
            try? FileManager.default.removeItem(at: folder)
            return OCMediaFile(cachedURL: cached)
        }
        do {
            let file = try OCMediaFile(filename: filename, downloaded: temporary)
            try? FileManager.default.removeItem(at: folder)
            return file
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private static func clearOldTemporaryCopies() {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .contentModificationDateKey]
        guard let items = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: Array(keys),
                                                      options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-86_400)
        for item in items where item.lastPathComponent.hasPrefix("unbound-drive-") {
            guard let values = try? item.resourceValues(forKeys: keys), values.isDirectory == true,
                  let date = values.contentModificationDate, date < cutoff else { continue }
            try? fm.removeItem(at: item)
        }
    }
}

/// Small decoded copies of Drive pictures and videos, loaded only when a card is on screen.
@MainActor
enum OCDriveThumbnails {
    private final class Cached: NSObject { let image: CGImage; init(_ image: CGImage) { self.image = image } }
    private static let kept: NSCache<NSString, Cached> = {
        let cache = NSCache<NSString, Cached>()
        cache.countLimit = 80
        return cache
    }()

    private static func key(_ info: OCDriveInfo, from drive: OCGoogleDrive) -> NSString {
        "\(OCDriveFiles.scope(for: info, from: drive)) \(info.id) \(info.modifiedTime ?? "") \(info.size ?? -1) \(info.mimeType) \(info.filename)" as NSString
    }

    static func load(_ info: OCDriveInfo, from drive: OCGoogleDrive) async throws -> CGImage {
        let key = key(info, from: drive)
        if let found = kept.object(forKey: key) { return found.image }
        let file = try await OCDriveFiles.load(info, from: drive)
        if info.isVideoPreview {
            let asset = AVURLAsset(url: file.url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 900, height: 900)
            let image = try await generator.image(at: .zero).image
            let value = withExtendedLifetime(file) { image }
            kept.setObject(Cached(value), forKey: key)
            return value
        }
        guard info.isImagePreview else { throw OCError(String(localized: "This file has no picture preview.")) }
        let image = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 900
            ] as CFDictionary)
        }.value
        guard let image else { throw OCError(String(localized: "Couldn’t read this picture.")) }
        let value = withExtendedLifetime(file) { image }
        kept.setObject(Cached(value), forKey: key)
        return value
    }
}

/// Copies of Drive files kept on this device, removed oldest first once they exceed the limit.
actor OCDriveCache {
    static let shared = OCDriveCache()
    private let root: URL?
    private let limit: Int64

    init(root: URL? = nil, limit: Int64 = OCDrivePreviewLimits.cacheBytes) {
        self.limit = max(1, limit)
        if let root {
            self.root = root
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.root = base.appending(path: "Unbound/DrivePreview", directoryHint: .isDirectory)
        }
    }

    private func key(for info: OCDriveInfo, scope: String) -> String {
        let raw = [scope, info.id, info.modifiedTime ?? "", info.size.map { String($0) } ?? "", info.mimeType]
            .joined(separator: "\u{0}")
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func entry(for info: OCDriveInfo, filename: String, scope: String) -> URL? {
        root?.appending(path: key(for: info, scope: scope), directoryHint: .isDirectory)
            .appending(component: OCDriveFiles.safeFilename(filename))
    }

    func cachedURL(for info: OCDriveInfo, scope: String = "") -> URL? {
        guard let path = entry(for: info, filename: info.filename, scope: scope) else { return nil }
        let fm = FileManager.default
        var directory: ObjCBool = false
        guard fm.fileExists(atPath: path.path, isDirectory: &directory), !directory.boolValue else { return nil }
        if let size = info.size {
            let attributes = try? fm.attributesOfItem(atPath: path.path)
            guard (attributes?[.size] as? NSNumber)?.int64Value == size else {
                let folder = path.deletingLastPathComponent()
                if !OCDriveActiveFiles.hasActiveItem(in: folder) { try? fm.removeItem(at: folder) }
                return nil
            }
        }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
        return path
    }

    func store(_ temporary: URL, for info: OCDriveInfo, filename: String, scope: String = "") async -> URL? {
        guard let root, let target = entry(for: info, filename: filename, scope: scope) else { return nil }
        let fm = FileManager.default
        do {
            let attributes = try? fm.attributesOfItem(atPath: temporary.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            guard size <= limit else { return nil }
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let folder = target.deletingLastPathComponent()
            if OCDriveActiveFiles.hasActiveItem(in: folder) { return nil }
            try? fm.removeItem(at: folder)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.moveItem(at: temporary, to: target)
            evict()
            return target
        } catch {
            return nil
        }
    }

    func clear() {
        guard let root else { return }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey]
        guard let folders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys,
                                                        options: [.skipsHiddenFiles]) else { return }
        for folder in folders where !OCDriveActiveFiles.hasActiveItem(in: folder) {
            try? fm.removeItem(at: folder)
        }
    }

    private func evict() {
        guard let root else { return }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)
        guard let folders = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys,
                                                        options: [.skipsHiddenFiles]) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = []
        for folder in folders {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys) else { continue }
            var size: Int64 = 0
            var newest = Date.distantPast
            for file in files {
                guard let values = try? file.resourceValues(forKeys: keySet), values.isRegularFile == true else { continue }
                size += Int64(values.fileSize ?? 0)
                if let date = values.contentModificationDate { newest = max(newest, date) }
            }
            entries.append((folder, size, newest))
        }
        var used = entries.reduce(Int64(0)) { $0 + $1.size }
        for entry in entries.sorted(by: { $0.date < $1.date }) where used > limit {
            guard !OCDriveActiveFiles.hasActiveItem(in: entry.url) else { continue }
            try? fm.removeItem(at: entry.url)
            used -= entry.size
        }
    }
}

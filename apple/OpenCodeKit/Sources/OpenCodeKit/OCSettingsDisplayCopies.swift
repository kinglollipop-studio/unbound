import CryptoKit
import Foundation

/// Only display data safe to keep in the app cache should conform.
protocol OCSettingsDisplaySnapshot: Codable, Sendable {}

/// An optional display copy, never the source of truth for a setting.
actor OCSettingsDisplayCopies {
    static let shared = OCSettingsDisplayCopies(directory: URL.cachesDirectory.appending(path: "\(OCBuildProfile.current.storageDirectory)/Settings"))
    private static let format = 2
    private static let maximumFileBytes = 1_000_000
    private static let maximumFiles = 48
    private static let maximumBytes = 12_000_000

    struct Key: Sendable, Hashable {
        fileprivate let serverDigest: String
        fileprivate let copyDigest: String
        fileprivate let surface: String
        /// The demo leaves no copies behind.
        fileprivate let isDemo: Bool

        /// Use opaque scope identifiers, never credentials.
        init(server: String, pairing: String, surface: String, directory: String?) {
            serverDigest = OCSettingsDisplayCopies.digest([server])
            copyDigest = OCSettingsDisplayCopies.digest([pairing, surface, directory])
            self.surface = surface
            isDemo = OCDemoStorage.owns(server)
        }
    }

    struct Ticket: Sendable {
        fileprivate let key: Key
        fileprivate let id: UUID
    }

    private struct Copy<T: OCSettingsDisplaySnapshot>: Codable {
        let format: Int
        let surface: String
        let snapshot: T
    }

    private struct Entry {
        let file: URL
        let folder: URL
        let bytes: Int
        let modified: Date
    }

    private let directory: URL
    private let files = FileManager.default
    private var pending: [Key: UUID] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    func load<T: OCSettingsDisplaySnapshot>(_ type: T.Type, for key: Key) -> T? {
        let file = path(for: key)
        guard let metadata = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              metadata.isRegularFile == true, let size = metadata.fileSize, size <= Self.maximumFileBytes,
              let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }

        guard let bytes = try? handle.read(upToCount: Self.maximumFileBytes + 1), bytes.count <= Self.maximumFileBytes,
              let copy = try? JSONDecoder().decode(Copy<T>.self, from: bytes), copy.format == Self.format,
              copy.surface == key.surface else { return nil }
        return copy.snapshot
    }

    /// Start before the live read. A newer refresh, direct save, or purge invalidates this one.
    func begin<T: OCSettingsDisplaySnapshot>(_ type: T.Type, for key: Key) -> (snapshot: T?, ticket: Ticket?) {
        guard let ticket = begin(for: key) else { return (nil, nil) }
        return (load(type, for: key), ticket)
    }

    func begin(for key: Key) -> Ticket? {
        guard !Task.isCancelled else { return nil }
        let ticket = Ticket(key: key, id: UUID())
        pending[key] = ticket.id
        return ticket
    }

    /// Release the ticket on failure or abandonment. This cannot cancel a newer refresh.
    func cancel(_ ticket: Ticket) {
        if pending[ticket.key] == ticket.id { pending.removeValue(forKey: ticket.key) }
    }

    func save<T: OCSettingsDisplaySnapshot>(_ value: T, for key: Key, ticket: Ticket) {
        guard ticket.key == key, pending[key] == ticket.id else { return }
        pending.removeValue(forKey: key)
        store(value, for: key)
    }

    /// A confirmed value that did not come from a read started with `begin`.
    func save<T: OCSettingsDisplaySnapshot>(_ value: T, for key: Key) {
        guard !Task.isCancelled else { return }
        pending.removeValue(forKey: key)
        store(value, for: key)
    }

    func remove(server: String) {
        let digest = Self.digest([server])
        pending = pending.filter { $0.key.serverDigest != digest }
        try? files.removeItem(at: folder(for: digest))
    }

    /// Calls that changed a display surface (such as renamed Claude account labels and model titles)
    /// drop those copies for every folder and pairing of this server, so the next open waits for live data.
    func remove(surfaces: Set<String>, for key: Key) {
        let digest = key.serverDigest
        pending = pending.filter { !($0.key.serverDigest == digest && surfaces.contains($0.key.surface)) }
        let folder = folder(for: digest)
        guard let contents = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                             options: [.skipsHiddenFiles]) else { return }
        for file in contents where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let copy = try? JSONDecoder().decode(CopyEnvelope.self, from: data),
                  copy.format == Self.format, surfaces.contains(copy.surface) else { continue }
            try? files.removeItem(at: file)
        }
        if let rest = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
           rest.isEmpty { try? files.removeItem(at: folder) }
    }

    private struct CopyEnvelope: Codable {
        let format: Int
        let surface: String
    }

    private func store<T: OCSettingsDisplaySnapshot>(_ value: T, for key: Key) {
        guard !key.isDemo, !Task.isCancelled,
              let bytes = try? JSONEncoder().encode(Copy(format: Self.format, surface: key.surface, snapshot: value)),
              bytes.count <= Self.maximumFileBytes, !Task.isCancelled else { return }
        let file = path(for: key)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            try files.createDirectory(at: folder(for: key.serverDigest), withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            #if os(iOS)
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
            #else
            try bytes.write(to: file, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            #endif
            prune(keeping: file)
        } catch {
            // Losing the copy just means waiting for the next live read.
        }
    }

    /// Bound the device-wide cache on writes only; loading a copy never walks the cache.
    private func prune(keeping newest: URL) {
        let folders = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey],
                                                       options: [.skipsHiddenFiles])) ?? []
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var entries: [Entry] = []
        var counts: [URL: Int] = [:]
        for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard let contents = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                                options: [.skipsHiddenFiles]) else { continue }
            if contents.isEmpty {
                try? files.removeItem(at: folder)
                continue
            }
            counts[folder] = contents.count
            for file in contents where file.pathExtension == "json" {
                guard let metadata = try? file.resourceValues(forKeys: keys), metadata.isRegularFile == true,
                      let size = metadata.fileSize else { continue }
                entries.append(Entry(file: file, folder: folder, bytes: size, modified: metadata.contentModificationDate ?? .distantPast))
            }
        }

        var count = entries.count
        var bytes = entries.reduce(0) { $0 + $1.bytes }
        guard count > Self.maximumFiles || bytes > Self.maximumBytes else { return }
        for entry in entries.sorted(by: { $0.modified < $1.modified }) where entry.file.path != newest.path {
            guard count > Self.maximumFiles || bytes > Self.maximumBytes else { break }
            guard (try? files.removeItem(at: entry.file)) != nil else { continue }
            count -= 1
            bytes -= entry.bytes
            counts[entry.folder, default: 0] -= 1
            if counts[entry.folder] == 0 { try? files.removeItem(at: entry.folder) }
        }
    }

    private func folder(for serverDigest: String) -> URL {
        directory.appending(component: serverDigest, directoryHint: .isDirectory)
    }

    private func path(for key: Key) -> URL {
        folder(for: key.serverDigest).appending(component: key.copyDigest + ".json")
    }

    private static func digest(_ parts: [String?]) -> String {
        var bytes = Data()
        for part in parts {
            // Length-prefix each exact byte sequence; nil is distinct from an empty string.
            if let part {
                bytes.append(contentsOf: "\(part.utf8.count):".utf8)
                bytes.append(contentsOf: part.utf8)
            } else {
                bytes.append(0x2d)
            }
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

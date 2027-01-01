import CryptoKit
import Foundation

/// Only already-visible lines and the small fields needed to reopen a chat.
/// Never save tools, queued prompts, activity or permission decisions.
struct OCWatchSnapshot: Codable, Sendable {
    private struct Chat: Codable, Sendable {
        let id: String
        let directory: String?
        let workspaceID: String?
        let lines: [WatchLine]

        func matches(_ session: OCSession) -> Bool {
            guard directory != nil || workspaceID != nil else { return false }
            return id == session.id && directory == session.directory && workspaceID == session.workspaceID
        }
    }

    var version = 1
    private var chats: [OCValue] = []
    private var recent: [Chat] = []
    private(set) var deleteFolders: Set<String>?

    var sessions: [OCSession] { chats.compactMap { try? OCSession(raw: $0) } }

    mutating func rememberDelete(in directory: String) -> Bool {
        var folders = deleteFolders ?? []
        guard folders.insert(directory).inserted else { return false }
        deleteFolders = folders
        return true
    }

    @discardableResult
    mutating func save(chats: [OCSession]) -> Bool {
        let saved: [OCValue] = chats.prefix(100).map { row in
            ["id": .string(row.id), "title": .string(Self.clipped(row.title)),
             "time": ["updated": row.raw["time"]["updated"]], "location": row.raw["location"], "fork": row.raw["fork"],
             "metadata": ["unbound.sidebar": row.raw["metadata"]["unbound.sidebar"]]]
        }
        guard self.chats != saved else { return false }
        self.chats = saved
        let ids = Set(chats.map(\.id))
        recent.removeAll { !ids.contains($0.id) }
        return true
    }

    func lines(in session: OCSession) -> [WatchLine] { recent.first(where: { $0.matches(session) })?.lines ?? [] }

    @discardableResult
    mutating func save(lines: [WatchLine], in session: OCSession) -> Bool {
        let bounded = lines.suffix(WatchTranscript.lineLimit).map {
            let text = Self.clipped($0.text)
            let quote = $0.quoteDigest ?? ($0.mine && text != $0.text ? Self.digest(OCReplyTo.shortened($0.text)) : nil)
            return WatchLine(id: $0.id, mine: $0.mine, text: text, normalized: $0.normalized, edited: $0.edited,
                             versionID: $0.versionID, createdAt: $0.createdAt, versionAt: $0.versionAt, quoteDigest: quote)
        }
        guard self.lines(in: session) != bounded ||
              (bounded.isEmpty && recent.contains { $0.id == session.id }) else { return false }
        recent.removeAll { $0.id == session.id }
        if !bounded.isEmpty {
            recent.insert(Chat(id: session.id, directory: session.directory, workspaceID: session.workspaceID, lines: bounded), at: 0)
        }
        recent = Array(recent.prefix(8))
        return true
    }

    func encoded(upTo limit: Int) throws -> Data? {
        var value = self
        while true {
            let bytes = try JSONEncoder().encode(value)
            if bytes.count <= limit { return bytes }
            guard !value.recent.isEmpty else { return nil }
            value.recent.removeLast()
        }
    }

    private static func clipped(_ text: String) -> String {
        let prefix = text.utf8.prefix(1_200)
        return prefix.count == text.utf8.count ? text : String(decoding: prefix, as: UTF8.self) + "…"
    }

    static func matches(_ edit: OCCorrection.DisplayEdit, _ line: WatchLine) -> Bool {
        if let quote = line.quoteDigest { return digest(edit.quote) == quote }
        return edit.matches(line.text)
    }

    private static func digest(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }
}

struct OCWatchCache: Sendable {
    private static let queue = DispatchQueue(label: "unbound.watch-cache", qos: .utility)
    private static let limit = 192 * 1024
    private let file: URL

    init(link: OCWatchLink, directory: URL = .cachesDirectory.appending(path: "\(OCBuildProfile.current.storageDirectory)/Watch")) {
        // A relink to the same URL cannot show another account's cache.
        let key = "\(link.address.absoluteString)\n\(link.token)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        file = directory.appending(component: digest + ".json")
    }

    func load() -> OCWatchSnapshot? {
        Self.queue.sync {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.limit,
                  let bytes = try? Data(contentsOf: file),
                  let value = try? JSONDecoder().decode(OCWatchSnapshot.self, from: bytes), value.version == 1 else { return nil }
            return value
        }
    }

    func save(_ snapshot: OCWatchSnapshot) {
        Self.queue.async {
            guard let bytes = try? snapshot.encoded(upTo: Self.limit) else { return }
            do {
                let files = FileManager.default
                try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
                #if os(watchOS) || os(iOS)
                try bytes.write(to: file, options: [.atomic, .completeFileProtection])
                #else
                try bytes.write(to: file, options: .atomic)
                #endif
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                // An earlier sign-in's copy goes once this one has its own.
                for old in try files.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                where old.lastPathComponent != file.lastPathComponent {
                    try files.removeItem(at: old)
                }
            } catch {} // Cache loss only costs a slower opening.
        }
    }

    func clear() {
        // Drain earlier writes so they cannot restore the file after disconnect.
        Self.queue.sync { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }
}

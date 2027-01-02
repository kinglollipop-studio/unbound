import CryptoKit
import Foundation

/// A last confirmed display mask, cached beside (not instead of) native history.
struct OCMessageDeletionCopy: Codable, Equatable, Sendable {
    let sessionID: String?
    let directory: String?
    let workspaceID: String?
    let removedIDs: Set<String>

    init?(session: OCSession, removedIDs: Set<String>) {
        guard !removedIDs.isEmpty else { return nil }
        sessionID = session.id
        directory = session.directory
        workspaceID = session.workspaceID
        self.removedIDs = removedIDs
    }

    func matches(_ session: OCSession) -> Bool {
        sessionID == session.id && directory == session.directory && workspaceID == session.workspaceID
    }
}

/// The last conversation this device displayed, so the app can open on it
/// while OpenCode answers. Native history can keep an adjoining cached prefix.
/// Activity, queued prompts and permission requests are never saved.
struct OCLaunchSnapshot: Codable, Equatable, Sendable {
    /// Discard files from an earlier layout instead of migrating a cache.
    static let currentFormat = 1
    static let maximumTranscriptBytes = 1_000_000
    /// For someone who was further up. With less, the end would show first and the line they left only later.
    static let maximumPlaceBytes = 8_000_000
    private static let minimumRows = 60
    static let readableTarget = 20
    static let maximumTranscriptRows = 1_800

    var format = currentFormat
    let home: String?
    let sessions: [OCValue]
    let conversationID: String?
    let messages: [OCValue]
    let children: [OCValue]
    var artifact: OCArtifactReturn?
    var deletedMessages: OCMessageDeletionCopy?
    var transcriptEndMessage: String?
    var readingPlace: OCReadingPlace?

    init(home: String?, sessions: [OCSession], conversationID: String?, messages: [OCMessage], children: [OCSession],
         deletedMessages: OCMessageDeletionCopy? = nil, readingPlace: OCReadingPlace? = nil) {
        self.home = home
        self.sessions = sessions.map(\.raw)
        self.conversationID = conversationID
        self.messages = Self.recent(messages, removedIDs: deletedMessages?.removedIDs ?? [], from: readingPlace?.message).map(\.raw)
        self.children = children.map(\.raw)
        self.deletedMessages = deletedMessages
        self.readingPlace = readingPlace
    }

    /// Retain a contiguous suffix with a useful number of readable rows, back to a little before `place`, the message being read.
    /// Disk copies also respect the byte budget. The in-memory cache shares the native rows.
    static func recent(_ messages: [OCMessage], maximumBytes: Int? = maximumTranscriptBytes,
                       minimumRows: Int = OCLaunchSnapshot.minimumRows, removedIDs: Set<String> = [],
                       from place: String? = nil) -> [OCMessage] {
        let place = place.flatMap { id in messages.lastIndex { $0.id == id } }.map { messages.count - $0 + readableTarget } ?? 0
        let maximumBytes = maximumBytes.map { place > minimumRows ? max($0, maximumPlaceBytes) : $0 }
        let minimumRows = max(minimumRows, place)
        var kept = 0, bytes = 0, readable = 0
        let encoder = JSONEncoder()
        for message in messages.suffix(maximumTranscriptRows).reversed() {
            if kept >= minimumRows, readable >= readableTarget { break }
            if let maximumBytes {
                guard let size = try? encoder.encode(message.raw).count, size <= maximumBytes - bytes else { break }
                bytes += size
            }
            kept += 1
            if !removedIDs.contains(message.id), message.isReadableBackfillMessage { readable += 1 }
        }
        return Array(messages.suffix(kept))
    }

    // One queue keeps a late save from restoring a file that Forget removed.
    fileprivate static let queue = DispatchQueue(label: "unbound.launch-snapshot", qos: .userInitiated)

    static func path(profile: String) -> URL {
        let digest = SHA256.hash(data: Data(profile.utf8)).map { String(format: "%02x", $0) }.joined()
        let usual = URL.cachesDirectory.appending(path: "\(OCBuildProfile.current.storageDirectory)/Launch")
            .appending(component: digest + ".json")
        return OCDemoStorage.folder(usual, for: profile)
    }

    static func load(profile: String) async -> Self? {
        await withCheckedContinuation { result in
            queue.async { result.resume(returning: read(profile: profile)) }
        }
    }

    private static func read(profile: String) -> Self? {
        guard let bytes = try? Data(contentsOf: path(profile: profile)),
              let saved = try? JSONDecoder().decode(Self.self, from: bytes), saved.format == currentFormat else { return nil }
        return saved
    }

    static func remove(profile: String) {
        queue.sync {
            try? FileManager.default.removeItem(at: path(profile: profile))
            try? FileManager.default.removeItem(at: OCConversationCopy.folder(profile: profile))
            try? FileManager.default.removeItem(at: OCArtifactCopy.path(profile: profile))
        }
        Task { await OCSettingsDisplayCopies.shared.remove(server: profile) }
    }

    /// Losing this file only costs a slower launch, so a failed write is not reported.
    static func save(profile: String, waiting: Bool = false, _ snapshot: @escaping @Sendable () -> Self) {
        let write: @Sendable () -> Void = { try? store(snapshot(), at: path(profile: profile)) }
        if waiting { queue.sync(execute: write) } else { queue.async(execute: write) }
    }

    /// Change only the reader's bookmark, even before chat has confirmed its first live page.
    static func saveArtifact(_ artifact: OCArtifactReturn?, profile: String) {
        save(profile: profile) {
            var snapshot = read(profile: profile) ?? Self(home: nil, sessions: [], conversationID: nil, messages: [], children: [])
            snapshot.artifact = artifact
            return snapshot
        }
    }

    static func finishWrites() { queue.sync {} }

    fileprivate static func store(_ value: some Encodable, at path: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let bytes = try JSONEncoder().encode(value)
        #if os(iOS)
        try bytes.write(to: path, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: path, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        #endif
    }
}

/// The last page of a conversation opened on this device, so it opens on its words after the app was closed.
/// It follows the launch snapshot's rules: only what OpenCode confirmed, replaced by the first live read.
struct OCConversationCopy: Codable, Sendable {
    static let limit = 40
    private var format = OCLaunchSnapshot.currentFormat
    let id: String
    let messages: [OCValue]
    let children: [OCValue]
    let deletedMessages: OCMessageDeletionCopy?
    let readingPlace: OCReadingPlace?
    let transcriptEndMessage: String?

    fileprivate static func folder(profile: String) -> URL {
        OCLaunchSnapshot.path(profile: profile).deletingPathExtension()
    }

    private static func path(_ id: String, profile: String) -> URL {
        let digest = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder(profile: profile).appending(component: digest + ".json")
    }

    static func load(_ id: String, profile: String) async -> Self? {
        await withCheckedContinuation { result in
            OCLaunchSnapshot.queue.async {
                let saved = (try? Data(contentsOf: path(id, profile: profile))).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
                result.resume(returning: saved.flatMap { $0.format == OCLaunchSnapshot.currentFormat && $0.id == id ? $0 : nil })
            }
        }
    }

    static func save(_ id: String, profile: String, messages: [OCMessage], children: [OCSession],
                     deletedMessages: OCMessageDeletionCopy? = nil, readingPlace: OCReadingPlace? = nil,
                     transcriptEndMessage: String? = nil) {
        OCLaunchSnapshot.queue.async {
            let copy = Self(id: id, messages: OCLaunchSnapshot.recent(messages, removedIDs: deletedMessages?.removedIDs ?? [],
                                                                      from: readingPlace?.message).map(\.raw),
                            children: children.map(\.raw), deletedMessages: deletedMessages, readingPlace: readingPlace,
                            transcriptEndMessage: transcriptEndMessage)
            try? OCLaunchSnapshot.store(copy, at: path(id, profile: profile))
            prune(folder(profile: profile))
        }
    }

    static func remove(_ id: String, profile: String) {
        OCLaunchSnapshot.queue.async { try? FileManager.default.removeItem(at: path(id, profile: profile)) }
    }

    /// Drops the copies of conversations that OpenCode no longer lists. They can be deleted while this app is closed.
    static func keepOnly(_ ids: Set<String>, profile: String) {
        OCLaunchSnapshot.queue.async {
            let files = FileManager.default
            guard let copies = try? files.contentsOfDirectory(at: folder(profile: profile), includingPropertiesForKeys: nil),
                  !copies.isEmpty else { return }
            let known = Set(ids.map { path($0, profile: profile).lastPathComponent })
            for file in copies where !known.contains(file.lastPathComponent) { try? files.removeItem(at: file) }
        }
    }

    /// Keeps the conversations left most recently.
    private static func prune(_ folder: URL) {
        let files = FileManager.default
        guard let copies = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]),
              copies.count > limit else { return }
        func saved(_ file: URL) -> Date {
            (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        }
        for file in copies.map({ ($0, saved($0)) }).sorted(by: { $0.1 > $1.1 }).dropFirst(limit) { try? files.removeItem(at: file.0) }
    }

    private init(id: String, messages: [OCValue], children: [OCValue], deletedMessages: OCMessageDeletionCopy?,
                 readingPlace: OCReadingPlace?, transcriptEndMessage: String?) {
        self.id = id
        self.messages = messages
        self.children = children
        self.deletedMessages = deletedMessages
        self.readingPlace = readingPlace
        self.transcriptEndMessage = transcriptEndMessage
    }
}

/// The last lists of the Artifacts page, so it opens on them after the app was closed. Names and dates, no contents.
/// OpenCode's answer replaces them each time the page opens.
struct OCArtifactCopy: Codable, Equatable, Sendable {
    struct List: Codable, Equatable, Sendable {
        /// Nothing means every channel.
        let directory: String?
        let items: [OCArtifactItem]
        let dates: [OCArtifactItem.Source: Date]
    }

    private var format = OCLaunchSnapshot.currentFormat
    let lists: [List]
    let origins: [String: OCArtifactOrigins.Origin]

    init(lists: [List], origins: [String: OCArtifactOrigins.Origin]) {
        self.lists = lists
        self.origins = origins
    }

    fileprivate static func path(profile: String) -> URL {
        OCLaunchSnapshot.path(profile: profile).deletingPathExtension().appendingPathExtension("artifacts.json")
    }

    /// Small enough to read before the page draws for the first time.
    static func load(profile: String) -> Self? {
        OCLaunchSnapshot.queue.sync {
            guard let bytes = try? Data(contentsOf: path(profile: profile)),
                  let saved = try? JSONDecoder().decode(Self.self, from: bytes),
                  saved.format == OCLaunchSnapshot.currentFormat else { return nil }
            return saved
        }
    }

    func save(profile: String) {
        OCLaunchSnapshot.queue.async { try? OCLaunchSnapshot.store(self, at: Self.path(profile: profile)) }
    }
}

import Foundation

/// A dictation on this device until its words are in the draft, so nothing is lost if the app is closed first.
struct OCKeptRecording: Sendable {
    /// The draft the words belong to.
    struct Place: Codable, Equatable, Sendable {
        let profile: String
        /// The chat with the draft, or the channel a new task is for.
        let sessionID: String
        /// The chat a task was opened from.
        var originID: String?
        var isNewTask = false
        /// Older recordings had only a chat ID. Treat them as ordinary drafts,
        /// never as whatever edit or visitor review happens to be open later.
        var correctionID: String?
        var visitorReview: [String]?
    }

    private struct Note: Codable {
        let place: Place
        /// Where the audio behind the words in the draft ends.
        var shown = 0
        /// The model picked when recording started, so finishing it later doesn't follow a newer pick.
        var dictation: OCDictationChoice?
        var replay: Replay?
    }

    struct Replay: Codable, Equatable, Sendable {
        let offset: Int
        let tail: OCLiveDraft?
    }

    /// Stored with the words it describes, so a crash between saving the
    /// draft/outbox and updating or deleting the audio cannot replay those words.
    struct Checkpoint: Codable, Equatable, Sendable {
        let recording: UUID
        let shown: Int
        let replay: Replay?
        var finished = false
    }

    static func checkpoints(_ existing: [Checkpoint]?, adding checkpoint: Checkpoint?,
                            in folder: URL = folder) -> [Checkpoint]? {
        var kept = (existing ?? []).filter { old in
            if old.recording == checkpoint?.recording { return false }
            let path = folder.appending(component: old.recording.uuidString + ".pcm")
            do {
                _ = try FileManager.default.attributesOfItem(atPath: path.path)
                return true
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                return false
            } catch {
                return true
            }
        }
        if let checkpoint { kept.append(checkpoint) }
        return kept.isEmpty ? nil : kept
    }

    static let folder = URL.applicationSupportDirectory.appending(path: "\(OCBuildProfile.current.storageDirectory)/Dictations")
    #if os(iOS)
    // A new version of the note is written while the device is locked too.
    private static let options: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]
    #else
    private static let options: Data.WritingOptions = .atomic
    #endif
    /// Recordings a dictation in this run of the app still takes care of.
    @MainActor private static var inUse: Set<UUID> = []

    let id: UUID
    let place: Place
    let dictation: OCDictationChoice?
    private let folder: URL
    private var audio: URL { folder.appending(component: id.uuidString + ".pcm") }
    private var note: URL { folder.appending(component: id.uuidString + ".json") }
    var isKnownEmpty: Bool { (try? audio.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 }

    /// Nil if this device can't store it. Dictation works without it.
    @MainActor static func create(for place: Place, dictation: OCDictationChoice? = nil, in folder: URL = folder) -> Self? {
        let recording = Self(id: UUID(), place: place, dictation: dictation, folder: folder)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            #if !os(Linux)
            var folder = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            #endif
            try recording.write(Data(), to: recording.audio)
            try recording.write(JSONEncoder().encode(Note(place: place, dictation: dictation)), to: recording.note)
        } catch {
            recording.remove()
            return nil
        }
        inUse.insert(recording.id)
        return recording
    }

    /// What an earlier run of the app, or a closed connection, left unfinished. Oldest first.
    @MainActor static func waiting(profile: String, in folder: URL = folder) -> [Self] {
        stored(profile: profile, in: folder).filter { !inUse.contains($0.id) }
    }

    @MainActor static func hasRecordings(profile: String, in folder: URL = folder) -> Bool {
        !stored(profile: profile, in: folder).isEmpty
    }

    @MainActor static func hasChatRecording(profile: String, sessionID: String, in folder: URL = folder) -> Bool {
        stored(profile: profile, in: folder).contains { !$0.place.isNewTask && $0.place.sessionID == sessionID }
    }

    @MainActor private static func stored(profile: String, in folder: URL) -> [Self] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var found: [(recording: Self, date: Date)] = []
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  // The note can't be read while the device is locked.
                  let note = try? JSONDecoder().decode(Note.self, from: Data(contentsOf: file)) else { continue }
            let recording = Self(id: id, place: note.place, dictation: note.dictation, folder: folder)
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .now
            if note.place.profile == profile {
                found.append((recording, date))
            }
        }
        return found.sorted { $0.date < $1.date }.map(\.recording)
    }

    /// The owner forgot this server.
    @MainActor static func removeAll(profile: String, in folder: URL = folder) {
        for recording in stored(profile: profile, in: folder) { recording.remove() }
    }

    @MainActor func claim() { Self.inUse.insert(id) }

    /// Leaves it for another try, after the next connection.
    @MainActor func letGo() { Self.inUse.remove(id) }

    @MainActor func remove() {
        letGo()
        try? FileManager.default.removeItem(at: audio)
        try? FileManager.default.removeItem(at: note)
    }

    /// Call once the draft with the words up to here is saved.
    func mark(shown: Int, replay: Replay? = nil) {
        guard let data = try? JSONEncoder().encode(Note(place: place, shown: shown, dictation: dictation, replay: replay)) else { return }
        try? write(data, to: note)
    }

    /// Once the owner chooses on-device transcription, recovery must not upload this recording.
    func choosingDeviceDictation() throws -> Self {
        var saved = try JSONDecoder().decode(Note.self, from: Data(contentsOf: note))
        saved.dictation = .apple
        try write(JSONEncoder().encode(saved), to: note)
        return Self(id: id, place: place, dictation: .apple, folder: folder)
    }

    /// The audio, and where the part that isn't in the draft starts.
    func read() -> (pcm: Data, shown: Int, replay: Replay?)? {
        guard let pcm = try? Data(contentsOf: audio),
              let note = try? JSONDecoder().decode(Note.self, from: Data(contentsOf: note)) else { return nil }
        // Closing the app can cut the last sample in half.
        let shown = min(max(note.shown, 0), pcm.count) / 2 * 2
        let replay = note.replay.flatMap { (0..<shown).contains($0.offset) && $0.offset.isMultiple(of: 2) ? $0 : nil }
        return (pcm.prefix(pcm.count / 2 * 2), shown, replay)
    }

    /// Opens the audio for the whole recording, because it can't be opened again while the device is locked.
    func writer() -> Writer? { (try? FileHandle(forWritingTo: audio)).map(Writer.init) }

    private func write(_ data: Data, to file: URL) throws {
        try data.write(to: file, options: Self.options)
        #if os(macOS)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #endif
    }

    /// Belongs to one queue at a time.
    final class Writer: @unchecked Sendable {
        private var file: FileHandle?

        fileprivate init(_ file: FileHandle) { self.file = file }

        /// The recording in memory goes on if the device is full.
        func append(_ pcm: Data) {
            do { try file?.write(contentsOf: pcm) } catch { close() }
        }

        func close() {
            try? file?.close()
            file = nil
        }
    }
}

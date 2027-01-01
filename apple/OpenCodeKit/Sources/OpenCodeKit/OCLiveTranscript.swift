import CryptoKit
import Foundation
import Observation

struct OCLiveTranscript: Identifiable, Sendable {
    static let folder = "History/Voice"
    private static let dateFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    enum Speaker: Sendable {
        case user
        case assistant

        var name: String { self == .user ? "You" : "GPT Live" }
    }

    struct Line: Identifiable, Sendable {
        let id: UUID
        let speaker: Speaker
        var text: String
    }

    let sessionID: String
    let path: String
    private let title: String
    let started: Date
    var id: String { path }
    private(set) var lines: [Line] = []
    private(set) var revision = 0

    init(sessionID: String, title: String, started: Date = .now) {
        self.sessionID = sessionID
        self.title = title
        self.started = started
        path = Self.folder + "/" + Self.sessionPrefix(sessionID) + UUID().uuidString.lowercased() + ".md"
    }

    private static func sessionPrefix(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined() + "-"
    }

    static func owns(path: String, sessionID: String) -> Bool {
        let prefix = folder + "/" + sessionPrefix(sessionID)
        guard path.hasPrefix(prefix), path.hasSuffix(".md") else { return false }
        let filename = String(path.dropFirst(prefix.count).dropLast(3))
        return UUID(uuidString: filename)?.uuidString.lowercased() == filename
    }

    init?(data: Data, path: String, sessionID: String) {
        guard Self.owns(path: path, sessionID: sessionID),
              let markdown = String(data: data, encoding: .utf8), markdown.hasSuffix("\n") else { return nil }
        let blocks = markdown.dropLast().components(separatedBy: "\n\n")
        guard blocks.count >= 5, blocks[0] == "# Voice transcript",
              blocks[2] == "Automated captions may be incomplete or inaccurate.",
              (blocks.count - 3).isMultiple(of: 2) else { return nil }
        let fields = blocks[1].components(separatedBy: "\n")
        let titlePrefix = "**Conversation** · "
        let datePrefix = "**Started** · "
        guard fields.count == 3, fields[0].hasPrefix(titlePrefix), fields[0].hasSuffix("  "),
              fields[1] == "**Session** · " + Self.literal(sessionID) + "  ",
              fields[2].hasPrefix(datePrefix),
              let started = try? Self.dateFormat.parse(String(fields[2].dropFirst(datePrefix.count))) else { return nil }
        self.path = path
        self.sessionID = sessionID
        self.started = started
        title = Self.plain(String(fields[0].dropFirst(titlePrefix.count).dropLast(2)))
        for index in stride(from: 3, to: blocks.count, by: 2) {
            let speaker: Speaker
            switch blocks[index] {
            case "## You": speaker = .user
            case "## GPT Live": speaker = .assistant
            default: return nil
            }
            let quote = blocks[index + 1].components(separatedBy: "\n")
            guard quote.allSatisfy({ $0.hasPrefix("> ") }) else { return nil }
            append(quote.map { Self.plain(String($0.dropFirst(2))) }.joined(separator: "\n"), speaker: speaker)
        }
        guard hasCaptions else { return nil }
    }

    private static func plain(_ escaped: String) -> String {
        var result = ""
        var afterSlash = false
        for character in escaped {
            if !afterSlash && character == "\\" {
                afterSlash = true
            } else {
                result.append(character)
                afterSlash = false
            }
        }
        if afterSlash { result.append("\\") }
        return result.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    mutating func append(_ delta: String, speaker: Speaker) {
        guard !delta.isEmpty else { return }
        if let last = lines.indices.last, lines[last].speaker == speaker {
            lines[last].text += delta
        } else {
            lines.append(Line(id: UUID(), speaker: speaker, text: delta))
        }
        revision += 1
    }

    var markdown: String {
        let heading = title.components(separatedBy: .newlines).joined(separator: " ")
        let blocks = lines.map { line in
            let caption = line.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            let quoted = caption.components(separatedBy: "\n").map {
                "> " + Self.literal($0)
            }.joined(separator: "\n")
            return "## \(line.speaker.name)\n\n\(quoted)"
        }
        return ([
            "# Voice transcript",
            "**Conversation** · \(Self.literal(heading))  \n**Session** · \(Self.literal(sessionID))  \n**Started** · \(started.formatted(Self.dateFormat))",
            "Automated captions may be incomplete or inaccurate."
        ] + blocks).joined(separator: "\n\n") + "\n"
    }

    var hasCaptions: Bool {
        lines.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The person spoke and a non-empty assistant reply came afterwards. A
    /// greeting before the person speaks doesn't count as an answer.
    var hasSpokenReply: Bool {
        var spoke = false
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            switch line.speaker {
            case .user: spoke = true
            case .assistant: if spoke { return true }
            }
        }
        return false
    }

    private static func literal(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\\", "`", "*", "_", "[", "]", "~", "|": result += "\\" + String(character)
            default: result.append(character)
            }
        }
        return result
    }
}

struct OCLiveCaptionPlacement {
    var before: [String: [OCLiveTranscript]] = [:]
    var tail: [OCLiveTranscript] = []

    init(captions: [OCLiveTranscript], messages: [OCMessage], hasEarlier: Bool) {
        let ordered = captions.sorted {
            $0.started == $1.started ? $0.path < $1.path : $0.started < $1.started
        }
        var next = ordered[...]
        if hasEarlier, let start = messages.lazy.compactMap(\.createdAt).first {
            while let first = next.first, first.started < start { next = next.dropFirst() }
        }
        for message in messages {
            guard let date = message.createdAt else { continue }
            while let first = next.first, first.started <= date {
                before[message.id, default: []].append(first)
                next = next.dropFirst()
            }
        }
        tail = Array(next)
    }
}

@MainActor @Observable
final class OCLiveTranscriptWriter {
    enum Status: Equatable { case saving, saved, failed }

    private(set) var captions: [String: OCLiveTranscript] = [:]
    private(set) var status: [String: Status] = [:]
    @ObservationIgnored private var pending: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var listGeneration = 0

    private struct WriteState {
        var revision = 0
        var committed: Data?
        var attempted: Data?
        var task: Task<Void, Error>?
    }

    private static var writing: Set<String> = []
    private let api: OCAPI
    private let directory: String
    @ObservationIgnored private var transcripts: [String: WriteState] = [:]

    init(api: OCAPI, directory: String) {
        self.api = api
        self.directory = directory
    }

    func load(sessionID: String, refresh: Bool = false) async {
        listGeneration &+= 1
        let generation = listGeneration
        var query = OCAPI.location(directory)
        query["path"] = OCLiveTranscript.folder
        guard let response = try? await api.get("/api/fs/list", query: query),
              case .array = response["data"],
              response["location"].object.isEmpty || response["location"]["directory"].string == directory else { return }

        for entry in OCFileEntry.parse(response, inside: OCLiveTranscript.folder) where !entry.isDirectory {
            guard !Task.isCancelled, generation == listGeneration else { return }
            let path = entry.path
            guard (refresh || captions[path] == nil), isRemoteCaption(path),
                  OCLiveTranscript.owns(path: path, sessionID: sessionID),
                  let route = OCPath.readRoute(for: path),
                  let data = try? await api.data(route, query: OCAPI.location(directory)),
                  !Task.isCancelled, generation == listGeneration, isRemoteCaption(path),
                  let transcript = OCLiveTranscript(data: data, path: path, sessionID: sessionID) else { continue }
            captions[path] = transcript
        }
    }

    private func isRemoteCaption(_ path: String) -> Bool {
        // Keep local checkpoints and failed saves separate from the files this client only reads.
        transcripts[path] == nil && status[path] == nil
    }

    @discardableResult
    func saveFinal(_ snapshot: OCLiveTranscript) -> Task<Void, Never>? {
        guard snapshot.hasCaptions else { return nil }
        let path = snapshot.path
        if let current = captions[path], let state = status[path] {
            guard snapshot.revision >= current.revision else { return pending[path] }
            if snapshot.revision == current.revision, state != .failed { return pending[path] }
        }
        captions[path] = snapshot
        status[path] = .saving
        let task = Task {
            guard captions[path]?.revision == snapshot.revision else { return }
            let result: Status
            do {
                do {
                    try await save(snapshot)
                } catch let error as URLError where [.networkConnectionLost, .timedOut].contains(error.code) {
                    // Re-read through the writer to resolve an upload whose response may have been lost.
                    try await save(snapshot)
                }
                result = .saved
            } catch {
                result = .failed
            }
            guard captions[path]?.revision == snapshot.revision else { return }
            status[path] = result
            pending.removeValue(forKey: path)
        }
        pending[path] = task
        return task
    }

    func retry(_ path: String) {
        guard status[path] == .failed, let snapshot = captions[path] else { return }
        saveFinal(snapshot)
    }

    func save(_ snapshot: OCLiveTranscript) async throws {
        guard snapshot.hasCaptions else { return }
        try Task.checkCancellation()
        let path = snapshot.path
        var state = transcripts[path] ?? WriteState()
        guard snapshot.revision >= state.revision else { return }
        if snapshot.revision == state.revision, let task = state.task {
            return try await task.value
        }
        let previous = state.task
        let task = Task {
            // A failed request may have written bytes. The next save reads them before retrying.
            if let previous { _ = await previous.result }
            guard self.transcripts[path]?.revision == snapshot.revision else { return }
            defer {
                if self.transcripts[path]?.revision == snapshot.revision { self.transcripts[path]?.task = nil }
            }
            try await self.write(snapshot)
        }
        state.revision = snapshot.revision
        state.task = task
        transcripts[path] = state
        try await task.value
    }

    private func write(_ snapshot: OCLiveTranscript) async throws {
        let path = snapshot.path
        let parts = directory.split(separator: "/", omittingEmptySubsequences: false)
        guard directory.hasPrefix("/"), !parts.dropFirst().contains(where: { $0 == "." || $0 == ".." }),
              !directory.contains("\\"), !directory.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let readRoute = OCPath.readRoute(for: path) else {
            throw OCError("OpenCode didn’t provide a usable project directory.")
        }
        let resource = api.baseURL.absoluteString + "\n" + directory + "/" + path
        guard Self.writing.insert(resource).inserted else { throw OCError("A transcript save is already in progress.") }
        defer { Self.writing.remove(resource) }
        let session = try await OCSessionClient(api: api).session(snapshot.sessionID)
        // The stock filesystem API accepts only a directory, with no workspace routing.
        guard session.directory == directory, session.workspaceID == nil else {
            throw OCError("The voice transcript belongs to another OpenCode project.", status: 409)
        }
        let location = OCAPI.location(directory)
        let existing: Data?
        do {
            existing = try await api.data(readRoute, query: location)
        } catch let error as OCError where error.status == 404 {
            existing = nil
        }
        let data = Data(snapshot.markdown.utf8)
        guard let state = transcripts[path], state.revision == snapshot.revision else { return }
        guard existing == state.committed || (existing != nil && existing == state.attempted) else {
            throw OCError("The transcript file changed on the server.", status: 409)
        }
        if existing == data {
            transcripts[path]?.committed = data
            transcripts[path]?.attempted = nil
            return
        }
        transcripts[path]?.committed = existing
        transcripts[path]?.attempted = data
        let query = location.merging(["path": path]) { _, new in new }
        let receipt = try await api.upload(data, to: "/api/experimental/fs/write", query: query)
        let absolute = (directory as NSString).appendingPathComponent(path)
        guard receipt["data"]["path"].string == absolute, receipt["location"]["directory"].string == directory else {
            throw OCError("OpenCode didn’t confirm the transcript file.")
        }
        transcripts[path]?.committed = data
        transcripts[path]?.attempted = nil
    }
}

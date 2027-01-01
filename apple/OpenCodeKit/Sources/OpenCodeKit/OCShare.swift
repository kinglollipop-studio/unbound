import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers

/// One share from another app: the files it offered, a message and a chat.
/// OpenCode receives it as an ordinary prompt.
@MainActor @Observable
final class OCShare {
    /// iOS stops a share sheet that uses too much memory. Sending needs about
    /// eight times the size of the files, and preparing a photo depends on its size.
    static let maximumBytes = 8 * 1024 * 1024
    nonisolated static let maximumPixels = 2_048
    static let maximumItems = 10

    var text = ""
    var destination: OCSession? {
        didSet {
            if !loading, oldValue == nil, destination != nil { transcribeRecordings() }
        }
    }
    var issue: String?
    private var importWarning: String?
    private(set) var files: [OCComposeFile] = []
    /// The length and size shown with each file.
    private(set) var details: [UUID: String] = [:]
    private(set) var channels: [OCSession] = []
    private(set) var otherChats: [OCSession] = []
    private(set) var tasks: [OCSession] = []
    private var chatListIssue: String?
    private(set) var loading = true
    private(set) var sending = false
    private(set) var sent = false
    private(set) var transcribing: Set<UUID> = []

    @ObservationIgnored private let api: OCAPI?
    @ObservationIgnored private var transcriptions: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var attempt: Attempt?
    @ObservationIgnored private var transcriptFailed = false
    @ObservationIgnored private var cancelled = false

    /// A repeated send keeps its message ID, so OpenCode never receives it twice.
    private struct Attempt {
        let id: String
        let text: String
        let session: String
        let questions: [String]
    }

    init(api: OCAPI?) { self.api = api }

    /// The server the app has open. Nil until this device is paired.
    static func pairedAPI() -> OCAPI? {
        guard let server = OCKeychain.selectedServer, let token = try? OCKeychain.load(server) else { return nil }
        return try? OCAPI(baseURL: server, token: token)
    }

    var paired: Bool { api != nil }
    var warning: String? {
        let warnings = [importWarning, chatListIssue, issue].compactMap { $0 }
        return warnings.isEmpty ? nil : warnings.joined(separator: "\n")
    }

    var canRetryChats: Bool { !loading && (channels.isEmpty || chatListIssue != nil) }
    var hasChats: Bool { !channels.isEmpty || !otherChats.isEmpty || !tasks.isEmpty }

    var canSend: Bool {
        !loading && !sending && !sent && destination != nil
            && (!files.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Everything first, then the channels used last. A chat chosen from the full
    /// list takes the second place, and one already shown keeps its own.
    var suggestions: [OCSession] {
        let recent = channels.filter { !$0.appearance.primary }
            .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        var shown = Array((channels.filter(\.appearance.primary) + recent).prefix(3))
        if let destination, !shown.contains(where: { $0.id == destination.id }) {
            shown = Array(shown.prefix(1) + [destination] + shown.dropFirst().prefix(1))
        }
        return shown
    }

    func parent(of task: OCSession) -> OCSession? {
        guard let parent = task.parentID else { return nil }
        return channels.first { $0.id == parent } ?? otherChats.first { $0.id == parent }
    }

    func open(_ providers: [NSItemProvider]) async {
        guard api != nil else { loading = false; return }
        async let chats: Void = loadChats()
        var problems: [String] = []
        for provider in providers.prefix(Self.maximumItems) {
            do { try await add(provider) } catch { problems.append((error as? OCError ?? Self.unreadable).localizedDescription) }
        }
        let extra = max(0, providers.count - Self.maximumItems)
        if problems.count + extra > 1 {
            importWarning = "\(problems.count + extra) items couldn’t be added. Open Unbound and attach them in the chat."
        } else if extra == 1 {
            importWarning = "Only the first \(Self.maximumItems) items were added. Share the last one separately."
        } else {
            importWarning = problems.first
        }
        await chats
        loading = false
        transcribeRecordings()
    }

    /// Reads the chats again after a failed connection.
    func retry() async {
        guard !loading else { return }
        issue = nil
        loading = true
        await loadChats()
        loading = false
        transcribeRecordings()
    }

    private func transcribeRecordings() { for file in files { transcribe(file.id) } }

    private func loadChats() async {
        guard let api else { return }
        let client = OCSessionClient(api: api)
        chatListIssue = nil
        async let latest = client.list(limit: 50, archived: false)
        var roots: [OCSession] = []
        var cursor: String?
        var seen = Set<String>()
        var ids = Set<String>()
        do {
            repeat {
                try Task.checkCancellation()
                let page = try await client.list(parentID: "null", cursor: cursor, limit: 100, archived: false)
                roots += page.rows.filter { ids.insert($0.id).inserted }
                cursor = page.next
                if let cursor, !seen.insert(cursor).inserted { throw OCError("OpenCode repeated a page of conversations.") }
            } while cursor != nil
        } catch {
            guard !Task.isCancelled else { return }
            chatListIssue = OCServerSelection.explain(error)
        }
        let sections = OCSidebarSections(roots)
        channels = (sections.primary.map { [$0] } ?? []) + sections.channels
        otherChats = sections.others
        do {
            let recent = try await latest
            try Task.checkCancellation()
            tasks = recent.rows.filter { $0.parentID != nil }
            // An unread page may contain the default destination. Let the owner choose from the available chats.
            if chatListIssue == nil, destination == nil { destination = channels.first }
        } catch {
            if !Task.isCancelled, chatListIssue == nil { chatListIssue = OCServerSelection.explain(error) }
        }
    }

    func transcribe(_ id: UUID) {
        guard !cancelled, let api, transcriptions[id] == nil, let directory = destination?.directory,
              let file = files.first(where: { $0.id == id }), file.isRecording, file.transcript == nil else { return }
        let transcriber = OCRecordingTranscriber(client: OCTranscriptionClient(api: api))
        transcriptFailed = false
        transcribing.insert(id)
        transcriptions[id] = Task {
            defer {
                transcriptions[id] = nil
                transcribing.remove(id)
            }
            do {
                let transcript = try await transcriber.transcript(of: file, directory: directory)
                guard let index = files.firstIndex(where: { $0.id == id }) else { return }
                files[index].transcript = transcript
            } catch {
                guard !Task.isCancelled else { return }
                transcriptFailed = true
                issue = (error as? LocalizedError)?.errorDescription ?? "Couldn’t transcribe \(file.name)."
            }
        }
    }

    func send() async {
        guard canSend, let api, let destination else { return }
        sending = true
        defer { sending = false }
        let running = Array(transcriptions.values)
        // While others are running, a failed transcript may not have been noticed yet.
        if running.isEmpty { transcriptFailed = false }
        if !transcriptFailed { issue = nil }
        for transcription in running { await transcription.value }
        // Say that a transcript is missing before sending without it.
        guard !transcriptFailed else {
            transcriptFailed = false
            return
        }

        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let client = OCSessionClient(api: api)
        do {
            let inputs = try files.flatMap { try $0.inputs() }
            let current: Attempt
            if let attempt, attempt.text == message, attempt.session == destination.id { current = attempt }
            else {
                current = Attempt(id: OCSessionClient.newMessageID(), text: message, session: destination.id,
                                  questions: try await client.openAgentQuestions(in: destination.id))
                attempt = current
            }
            // The share sheet can't read the app's settings. The app shows no buttons where they are off.
            try await client.send(destination.id, messageID: current.id, text: message, files: inputs,
                                  offers: destination.isSidebarChannel ? .standard : .off, leavingQuestions: .only(current.questions))
            attempt = nil
            sent = true
        } catch { issue = OCServerSelection.explain(error) }
    }

    /// A recording or the chats may still be loading, so nothing starts after this either.
    func cancel() {
        cancelled = true
        for transcription in transcriptions.values { transcription.cancel() }
    }

    private func add(_ provider: NSItemProvider) async throws {
        let types = provider.registeredContentTypes
        let image = types.first { $0.conforms(to: .image) }
        // A Live Photo offers its video too.
        var type = types.contains { $0.conforms(to: .movie) } ? image : nil
        type = type ?? OCPasteContent.fileType(in: provider.registeredTypeIdentifiers)
        var link: URL?
        if types.contains(where: { $0.conforms(to: .fileURL) }) { link = try? await Self.url(in: provider) }
        if type == nil, link == nil {
            // Text with a file's name is a file. A web page's title can look like one.
            let named = provider.suggestedName.map { !($0 as NSString).pathExtension.isEmpty } ?? false
            if !named || types.contains(where: { $0.conforms(to: .url) }),
               let words = try await Self.words(in: provider, types: types) {
                text += (text.isEmpty ? "" : "\n") + words
                return
            }
            type = types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) }
        }

        let index = files.count + 1
        let file: OCComposeFile
        if let type, type.conforms(to: .image), !type.conforms(to: .svg) {
            file = try await Self.read(type, from: provider) {
                try OCAttachmentImport.photo(Data(contentsOf: $0, options: .mappedIfSafe), index: index,
                                             maximumPixels: Self.maximumPixels)
            }
        } else if let type {
            let name = link?.lastPathComponent ?? provider.suggestedName
            file = try await Self.read(type, from: provider) { try OCAttachmentImport.offered($0, as: type, name: name) }
        } else if let link {
            file = try await Task.detached { try OCAttachmentImport.file(link) }.value
        } else {
            throw Self.unreadable
        }
        guard files.reduce(file.data.count, { $0 + $1.data.count }) <= Self.maximumBytes else {
            throw OCError("\(file.name) is too large to share here. Open Unbound and attach it in the chat.")
        }
        details[file.id] = file.detail
        files.append(file)
    }

    /// A web link or selected text belongs in the message.
    private static func words(in provider: NSItemProvider, types: [UTType]) async throws -> String? {
        if types.contains(where: { $0.conforms(to: .url) }) { return try await url(in: provider).absoluteString }
        guard types.contains(where: { $0.conforms(to: .plainText) }) else { return nil }
        return try await withCheckedThrowingContinuation { result in
            _ = provider.loadObject(ofClass: String.self) { text, error in
                result.resume(with: Result { try value(text, error) })
            }
        }
    }

    private static func url(in provider: NSItemProvider) async throws -> URL {
        try await withCheckedThrowingContinuation { result in
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                result.resume(with: Result { try value(url, error) })
            }
        }
    }

    /// The offered file exists only until `load` returns.
    private static func read(_ type: UTType, from provider: NSItemProvider,
                             load: @escaping @Sendable (URL) throws -> OCComposeFile) async throws -> OCComposeFile {
        try await withCheckedThrowingContinuation { result in
            _ = provider.loadFileRepresentation(for: type) { url, _, error in
                result.resume(with: Result { try load(value(url, error)) })
            }
        }
    }

    nonisolated private static let unreadable = OCError("One of the shared items couldn’t be read.")

    nonisolated private static func value<Value>(_ value: Value?, _ error: Error?) throws -> Value {
        guard let value else { throw error ?? unreadable }
        return value
    }
}

extension OCComposeFile {
    /// "2 min 41 sec, 1.9 MB" for a recording, and the size alone for other files.
    var detail: String {
        let size = Int64(data.count).formatted(.byteCount(style: .file))
        guard isRecording, let seconds = try? AVAudioPlayer(data: data).duration, seconds >= 1 else { return size }
        let length = Duration.seconds(seconds.rounded())
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
        return length + ", " + size
    }
}

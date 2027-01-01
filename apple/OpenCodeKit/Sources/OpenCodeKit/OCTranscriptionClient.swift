import Foundation

enum OCTranscriptionError: LocalizedError, Equatable {
    case modelUnavailable
    case noDictationModel
    case openAIKeyRequired
    case appleLanguageUnavailable
    case appleUnavailable
    /// The server has the model in its settings, but its catalog doesn't list it yet.
    case modelLoading
    case multipleModels
    case invalidAudio
    case audioTooLarge
    case invalidLanguage
    case noSpeech
    case invalidResponse
    case connection
    case timedOut
    case server(Int)

    var errorDescription: String? {
        switch self {
        case .modelUnavailable:
            "The selected dictation model isn’t available on this OpenCode server. Check its connection or choose a different model."
        case .noDictationModel:
            "This server doesn’t have a dictation model. Choose Apple or connect a transcription provider in Dictation settings."
        case .openAIKeyRequired:
            "OpenAI dictation needs an API key. Connect it in Dictation settings."
        case .appleLanguageUnavailable:
            "Apple doesn’t offer on-device dictation for this device’s language. Choose a different dictation model."
        case .appleUnavailable:
            "Apple dictation couldn’t get its on-device language ready. Try again with an internet connection or choose a different model."
        case .modelLoading:
            "OpenCode is still getting the dictation model ready. Try again in a few minutes."
        case .multipleModels:
            "OpenCode has more than one dictation model. Choose the one you want to use in Dictation settings."
        case .invalidAudio:
            "The recording couldn’t be read. Try again."
        case .audioTooLarge:
            "The recording is too large. Try a shorter recording."
        case .invalidLanguage:
            "The dictation language is invalid."
        case .noSpeech:
            "The dictation model didn’t detect any speech."
        case .invalidResponse:
            "OpenCode returned an unexpected transcription response."
        case .connection:
            "Couldn’t reach the transcription server. Check your connection, then try again."
        case .timedOut:
            "The transcription server took too long to answer. Try again."
        case .server(401):
            "Pair with OpenCode again to transcribe audio."
        case .server(403):
            "OpenCode denied this transcription request. Check the server’s access policy."
        case .server(429):
            "OpenCode reported a rate limit. Try again later."
        case .server(502), .server(503):
            "OpenCode couldn’t transcribe this recording. Check the chosen dictation provider’s connection."
        case .server:
            "OpenCode couldn’t complete this transcription request."
        }
    }
}

/// A private model can never become a cloud selection just by gaining the same ID.
enum OCDictationChoice: Codable, Hashable, Sendable {
    case apple
    case server(OCModelReference)
    case cloud(OCModelReference)

    var reference: OCModelReference? {
        switch self {
        case .apple: nil
        case .server(let model), .cloud(let model): model
        }
    }
}

struct OCDictationCatalog: Sendable {
    struct Model: Identifiable, Sendable {
        let choice: OCDictationChoice
        let name: String
        let openAI: Bool
        let legacy: Bool
        let usesAutoLanguage: Bool
        var id: OCDictationChoice { choice }
    }

    let models: [Model]
    let directory: String
    let legacyLoading: Bool
    let configuredProviders: Set<String>

    func cloudModels(connectedProviders: Set<String>, openAIConnected: Bool,
                     chosen: OCDictationChoice?) -> [Model] {
        models.filter { model in
            guard case .cloud(let reference) = model.choice else { return false }
            if model.openAI { return openAIConnected }
            return model.choice == chosen || connectedProviders.contains(reference.providerID)
                || configuredProviders.contains(reference.providerID)
        }
    }

    func resolve(_ chosen: OCDictationChoice?) throws -> OCDictationChoice {
        if chosen == .apple { return .apple }
        if let chosen {
            if models.contains(where: { $0.choice == chosen }) { return chosen }
            if chosen.reference.map(OCTranscriptionClient.isCohere) == true, legacyLoading {
                throw OCTranscriptionError.modelLoading
            }
            throw OCTranscriptionError.modelUnavailable
        }
        // Keep the existing default even if a new private provider appears beside it.
        let legacy = models.filter(\.legacy)
        if legacy.count == 1, let first = legacy.first { return first.choice }
        if legacyLoading { throw OCTranscriptionError.modelLoading }
        if legacy.count > 1 { throw OCTranscriptionError.multipleModels }
        // Don't replace a removed Cohere route with a different provider.
        // Apple is explicit too until it has passed long and locked-device dictation checks.
        throw OCTranscriptionError.noDictationModel
    }
}

struct OCTranscriptionClient: Sendable {
    let api: OCAPI
    private let timeout: Duration

    private static let modelIDs: Set<String> = [
        "cohere-transcribe-2.0", "cohere-transcribe-2.0-8bit", "mlx-community/cohere-transcribe-2.0-8bit",
    ]
    private static let packages: Set<String> = [
        "@opencode/ai/providers/openai-compatible/transcriptions", "@opencode/ai/protocols/openai-transcription",
    ]

    init(api: OCAPI, timeout: Duration = .seconds(55)) {
        self.api = api
        self.timeout = timeout
    }

    func resolveModel(directory: String, preferred: OCModelReference? = nil) async throws -> OCModelReference {
        try await request {
            let (rows, entries, _) = try await readCatalog(directory: directory)
            let models = rows.compactMap(Self.transcriptionModel)
            if let preferred {
                guard models.filter({ $0 == preferred }).count == 1 else { throw Self.missing(from: rows, settings: entries) }
                return preferred
            }
            guard let model = models.first else { throw Self.missing(from: rows, settings: entries) }
            guard models.count == 1 else { throw OCTranscriptionError.multipleModels }
            return model
        }
    }

    func dictationCatalog(directory: String) async throws -> OCDictationCatalog {
        try await request {
            let (rows, entries, base) = try await readCatalog(directory: directory)
            let models = rows.compactMap(Self.dictationModel)
            let counts = Dictionary(grouping: models, by: \.choice.reference)
            return .init(models: models.filter { counts[$0.choice.reference]?.count == 1 },
                         directory: base,
                         legacyLoading: Self.missing(from: rows, settings: entries) == .modelLoading,
                         configuredProviders: Set(entries.flatMap { $0["info"]["providers"].object.keys }))
        }
    }

    private func readCatalog(directory: String) async throws -> (rows: [OCValue], entries: [OCValue], base: String) {
        guard directory.hasPrefix("/") else { throw OCTranscriptionError.invalidResponse }
        // Generation uses the base configuration, not the project's model overrides.
        let entries = try await OCGlobalConfig(api: api).entries(directory: directory)
        guard let base = entries.first(where: { $0["type"].string == "directory" })?["path"].string,
              base.hasPrefix("/") else { throw OCTranscriptionError.invalidResponse }
        var query = OCAPI.location(base)
        query["types"] = "transcription"
        let response = try await api.get("/api/model", query: query)
        guard response["location"]["directory"].string == base,
              case let .array(rows) = response["data"] else { throw OCTranscriptionError.invalidResponse }
        return (rows, entries, base)
    }

    func hasOpenAIKey(directory: String) async throws -> Bool {
        try await request {
            let integration: OCIntegration
            do { integration = try await OCIntegrationAuth(api: api, directory: directory).integration("openai") }
            catch let error as OCError where error.status == 404 { return false }
            guard let active = integration.connections.first, !active.needsSignIn else { return false }
            return ["key", "env"].contains(active.kind)
        }
    }

    func transcribeDictation(wav: Data, directory: String, choice: OCDictationChoice,
                            usesAutoLanguage: Bool? = nil) async throws -> String {
        try Task.checkCancellation()
        guard let model = choice.reference else { throw OCTranscriptionError.invalidResponse }
        guard wav.count <= 10 * 1024 * 1024 else { throw OCTranscriptionError.audioTooLarge }
        guard Self.isRecording(wav) else { throw OCTranscriptionError.invalidAudio }
        // Check explicit selections again after a reload. Never retry a missing choice with a substitute.
        let auto = usesAutoLanguage ?? (choice == .server(model) && Self.isCohere(model))
        do {
            return try await send(wav, language: auto ? "auto" : nil, to: model)
        } catch OCTranscriptionError.modelLoading {
            _ = try await dictationCatalog(directory: directory).resolve(choice)
            throw OCTranscriptionError.modelLoading
        }
    }

    /// Uses `model` without looking it up again, because a reload empties the server's model list for a while.
    func transcribe(wav: Data, directory: String, language: String? = nil,
                    model: OCModelReference? = nil) async throws -> String {
        try Task.checkCancellation()
        guard wav.count <= 10 * 1024 * 1024 else { throw OCTranscriptionError.audioTooLarge }
        guard Self.isRecording(wav) else { throw OCTranscriptionError.invalidAudio }
        if let language, !Self.isLanguageCode(language) { throw OCTranscriptionError.invalidLanguage }
        let selected = if let model { model } else { try await resolveModel(directory: directory) }
        do {
            return try await send(wav, language: language, to: selected)
        } catch OCTranscriptionError.modelLoading {
            // The server doesn't know the model now. Find out if it was removed.
            _ = try await resolveModel(directory: directory, preferred: selected)
            throw OCTranscriptionError.modelLoading
        }
    }

    private func send(_ wav: Data, language: String?, to model: OCModelReference) async throws -> String {
        try await request {
            var fields: [String: OCValue] = [
                "model": model.native,
                "audio": ["data": .string(wav.base64EncodedString()), "mime": "audio/wav", "name": "dictation.wav"],
            ]
            fields["language"] = language.map(OCValue.string)
            try Task.checkCancellation()
            let response: OCValue
            do {
                response = try await api.send("POST", "/api/experimental/generate/transcription", body: .object(fields))
            } catch let error as OCError where error.status == 404 {
                throw OCTranscriptionError.modelLoading
            }
            guard let text = response["data"]["text"].string else { throw OCTranscriptionError.invalidResponse }
            let transcript = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else { throw OCTranscriptionError.noSpeech }
            return transcript
        }
    }

    /// Only checks the OpenCode connection. It does not ask the model or upload audio.
    func checkDictationConnection() async throws {
        do { _ = try await api.get("/api/info") }
        catch is CancellationError { throw CancellationError() }
        catch let error as OCError where error.status != nil {
            // A server replied, even if it won't serve this request.
            if [502, 503, 504].contains(error.status ?? 0) { throw OCTranscriptionError.connection }
        } catch {
            try Task.checkCancellation()
            throw OCTranscriptionError.connection
        }
    }

    private func request<T: Sendable>(_ perform: @escaping @Sendable () async throws -> T) async throws -> T {
        do {
            try Task.checkCancellation()
            let result = try await withThrowingTaskGroup(of: T.self) { requests in
                requests.addTask(operation: perform)
                requests.addTask {
                    try await Task.sleep(for: timeout)
                    throw OCTranscriptionError.timedOut
                }
                defer { requests.cancelAll() }
                guard let result = try await requests.next() else { throw OCTranscriptionError.invalidResponse }
                return result
            }
            try Task.checkCancellation()
            return result
        } catch {
            try Task.checkCancellation()
            if let failure = error as? OCTranscriptionError { throw failure }
            if let response = error as? OCError {
                switch response.status {
                case 404, 422: throw OCTranscriptionError.modelUnavailable
                case 413: throw OCTranscriptionError.audioTooLarge
                case let status?: throw OCTranscriptionError.server(status)
                case nil: throw OCTranscriptionError.invalidResponse
                }
            }
            switch (error as? URLError)?.code {
            case .cancelled: throw CancellationError()
            case .timedOut: throw OCTranscriptionError.timedOut
            default: throw OCTranscriptionError.connection
            }
        }
    }

    /// A reload lists the settings at once, but the models in them only when its providers are ready.
    private static func missing(from rows: [OCValue], settings entries: [OCValue]) -> OCTranscriptionError {
        func isModel(_ id: String?, _ model: OCValue) -> Bool {
            [id, model["modelID"].string].contains { $0.map(modelIDs.contains) == true }
        }
        let listed = rows.contains { isModel($0["id"].string, $0) }
        let configured = entries.contains { entry in
            entry["info"]["providers"].object.values.contains { provider in
                provider["models"].object.contains { $0.value["type"].string == "transcription" && isModel($0.key, $0.value) }
            }
        }
        return configured && !listed ? .modelLoading : .modelUnavailable
    }

    private static func transcriptionModel(_ row: OCValue) -> OCModelReference? {
        guard row["enabled"].bool == true, row["type"].string == "transcription",
              let package = row["package"].string, packages.contains(package),
              let reference = OCModelReference(native: row), reference.variant == nil,
              modelIDs.contains(reference.modelID),
              let wireModel = row["modelID"].string, modelIDs.contains(wireModel),
              let endpoint = row["settings"]["baseURL"].string, isPrivateEndpoint(endpoint) else { return nil }
        return reference
    }

    static func isCohere(_ model: OCModelReference) -> Bool { modelIDs.contains(model.modelID) }

    private static func dictationModel(_ row: OCValue) -> OCDictationCatalog.Model? {
        guard row["enabled"].bool == true, row["type"].string == "transcription",
              let reference = OCModelReference(native: row), reference.variant == nil else { return nil }
        let endpoint = row["settings"]["baseURL"].string
        let openAI = row["package"].string == "@opencode/ai/providers/openai/transcriptions"
            && reference.providerID == "openai"
        let choice: OCDictationChoice
        if let endpoint, isPrivateEndpoint(endpoint), !openAI {
            choice = .server(reference)
        } else if endpoint == nil || OCIntegrationAuth.httpsURL(endpoint) != nil || (openAI && endpoint.map(isPrivateEndpoint) == true) {
            // An unknown endpoint is never trusted with the private/default route.
            choice = .cloud(reference)
        } else {
            return nil
        }
        return .init(choice: choice, name: OCIntegrationAuth.display(row["name"].string) ?? reference.modelID,
                     openAI: openAI, legacy: transcriptionModel(row) != nil,
                     usesAutoLanguage: choice == .server(reference) && row["modelID"].string.map(modelIDs.contains) == true)
    }

    private static func isPrivateEndpoint(_ endpoint: String) -> Bool {
        guard let url = URLComponents(string: endpoint), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, url.port.map({ (1...65535).contains($0) }) ?? true,
              let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        if ["localhost", "127.0.0.1", "::1"].contains(host) { return true }
        if host.hasPrefix("fd7a:115c:a1e0:") { return true }
        let address = host.split(separator: ".", omittingEmptySubsequences: false)
        let octets = address.compactMap { UInt8($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
            && octets.map { String($0) }.joined(separator: ".") == host
    }

    private static func isLanguageCode(_ code: String) -> Bool {
        if code == "auto" { return true } // Cohere Transcribe 2 language detection
        let parts = code.utf8.split(separator: 45, omittingEmptySubsequences: false)
        guard let language = parts.first, (2...3).contains(language.count), code.utf8.count <= 35,
              language.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return false }
        return parts.dropFirst().allSatisfy { part in
            (1...8).contains(part.count) && part.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }
        }
    }

    private static func isRecording(_ wav: Data) -> Bool {
        guard wav.count > 44 else { return false }
        return wav.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            func integer(at index: Int) -> Int {
                Int(bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self).littleEndian)
            }
            guard bytes[0..<4].elementsEqual("RIFF".utf8), bytes[8..<12].elementsEqual("WAVE".utf8),
                  integer(at: 4) == bytes.count - 8 else { return false }
            var offset = 12
            var hasFormat = false
            var hasAudio = false
            while offset <= bytes.count - 8 {
                let size = integer(at: offset + 4)
                let start = offset + 8
                let paddedSize = size + size % 2
                guard paddedSize <= bytes.count - start else { return false }
                let tag = bytes[offset..<offset + 4]
                if tag.elementsEqual("fmt ".utf8) {
                    // The recorder produces mono, signed 16-bit PCM at 16 kHz.
                    guard !hasFormat, size >= 16, integer(at: start) == 0x0001_0001,
                          integer(at: start + 4) == 16_000, integer(at: start + 8) == 32_000,
                          integer(at: start + 12) == 0x0010_0002 else { return false }
                    hasFormat = true
                } else if tag.elementsEqual("data".utf8) {
                    guard hasFormat, !hasAudio, size >= 2, size % 2 == 0 else { return false }
                    hasAudio = true
                }
                offset = start + paddedSize
            }
            return offset == bytes.count && hasAudio
        }
    }
}

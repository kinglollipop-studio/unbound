import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite("OpenCode native transcription")
struct OCTranscriptionClientTests {
    private static let model = OCModelReference(providerID: "cohere-local", modelID: "cohere-transcribe-2.0")
    private static let wav = Data([
        82, 73, 70, 70, 40, 0, 0, 0, 87, 65, 86, 69,
        102, 109, 116, 32, 16, 0, 0, 0, 1, 0, 1, 0, 128, 62, 0, 0, 0, 125, 0, 0, 2, 0, 16, 0,
        100, 97, 116, 97, 4, 0, 0, 0, 3, 0, 250, 255,
    ])

    @Test(arguments: ["en", "auto"]) func resolvesOnlyDedicatedCohereAndPostsWAVToGlobalGeneration(language: String) async throws {
        let fixture = TranscriptionFixture(models: [
            Self.row(), Self.row(provider: "wrong-wire", wire: "whisper-1"),
            Self.row(provider: "chat", type: "chat"),
            Self.row(provider: "disabled", enabled: false),
            Self.row(provider: "generic", package: "@opencode/ai/providers/openai-compatible"),
            Self.row(provider: "public", baseURL: "https://api.example.test/v1"),
        ])
        try await fixture.withClient { client in
            let model = try await client.resolveModel(directory: fixture.directory)
            #expect(model == Self.model)
            let text = try await client.transcribe(wav: Self.wav, directory: fixture.directory, language: language, model: model)
            #expect(text == "A native transcript.")

            let requests = fixture.requests.withLock { $0 }
            #expect(requests.map(\.url.path) == [
                "/api/config", "/api/model", "/api/experimental/generate/transcription",
            ])
            #expect(requests[0].query == ["location[directory]": fixture.directory])
            #expect(requests[1].query == ["location[directory]": fixture.base, "types": "transcription"])
            let post = try #require(requests.last)
            #expect(post.method == "POST")
            #expect(post.url.query == nil)
            #expect(post.authorization == "Basic " + Data("opencode:fixture-token".utf8).base64EncodedString())
            let body = try JSONDecoder().decode(OCValue.self, from: #require(post.body))
            #expect(body == [
                "model": Self.model.native, "language": .string(language),
                "audio": ["mime": "audio/wav", "name": "dictation.wav", "data": .string(Self.wav.base64EncodedString())],
            ])
        }
    }

    @Test func honorsAnExactPreferredModelAndRequiresASelectionForAmbiguity() async throws {
        let studio = OCModelReference(providerID: "cohere-studio", modelID: "cohere-transcribe-2.0-8bit")
        let fixture = TranscriptionFixture(models: [Self.row(), Self.row(
            provider: studio.providerID, id: studio.modelID, package: "@opencode/ai/protocols/openai-transcription",
            baseURL: "http://100.100.100.100:8001/v1"
        )])
        try await fixture.withClient { client in
            await #expect(throws: OCTranscriptionError.multipleModels) {
                try await client.resolveModel(directory: fixture.directory)
            }
            let preferredStudio = try await client.resolveModel(directory: fixture.directory, preferred: studio)
            let preferredLocal = try await client.resolveModel(directory: fixture.directory, preferred: Self.model)
            #expect(preferredStudio == studio)
            #expect(preferredLocal == Self.model)
            await #expect(throws: OCTranscriptionError.modelUnavailable) {
                try await client.resolveModel(directory: fixture.directory, preferred: studio.withVariant("other"))
            }
        }
    }

    @Test func missingPinnedModelAvoidsSendingAudioToAnotherProvider() async throws {
        let fixture = TranscriptionFixture(models: [Self.row(provider: "cohere-other")], postStatus: 404)
        try await fixture.withClient { client in
            await #expect(throws: OCTranscriptionError.modelUnavailable) {
                try await client.transcribe(wav: Self.wav, directory: fixture.directory, model: Self.model)
            }
            // The server gets only the chosen model's name, and refuses it.
            let requests = fixture.requests.withLock { $0 }
            #expect(requests.map(\.method) == ["POST", "GET", "GET"])
            let body = try JSONDecoder().decode(OCValue.self, from: #require(requests.first?.body))
            #expect(body["model"] == Self.model.native)
        }
    }

    @Test func discoversDedicatedModelsWithoutChoosingCloudAutomatically() async throws {
        let local = OCModelReference(providerID: "local", modelID: "my-whisper")
        let cloud = OCModelReference(providerID: "openai", modelID: "gpt-4o-mini-transcribe")
        let other = OCModelReference(providerID: "other-cloud", modelID: "whisper")
        let fixture = TranscriptionFixture(models: [
            Self.row(),
            Self.row(provider: local.providerID, id: local.modelID, wire: "whisper", baseURL: "http://127.0.0.1:9000/v1"),
            Self.row(provider: cloud.providerID, id: cloud.modelID, wire: cloud.modelID,
                     package: "@opencode/ai/providers/openai/transcriptions", baseURL: "https://api.openai.com/v1"),
            Self.row(provider: other.providerID, id: other.modelID, wire: other.modelID,
                     baseURL: "https://speech.example.test/v1"),
        ])
        try await fixture.withClient { client in
            let catalog = try await client.dictationCatalog(directory: fixture.directory)
            #expect(Set(catalog.models.map(\.choice)) == [.server(Self.model), .server(local), .cloud(cloud), .cloud(other)])
            #expect(try catalog.resolve(nil) == .server(Self.model))
            #expect(try catalog.resolve(.server(local)) == .server(local))
            #expect(try catalog.resolve(.cloud(cloud)) == .cloud(cloud))
            #expect(throws: OCTranscriptionError.modelUnavailable) { try catalog.resolve(.server(cloud)) }
            #expect(catalog.cloudModels(connectedProviders: [], openAIConnected: false, chosen: nil).isEmpty)
            #expect(catalog.cloudModels(connectedProviders: [other.providerID], openAIConnected: true, chosen: nil)
                .map(\.choice) == [.cloud(cloud), .cloud(other)])
            #expect(catalog.cloudModels(connectedProviders: [], openAIConnected: false, chosen: .cloud(other))
                .map(\.choice) == [.cloud(other)])
            #expect(fixture.requests.withLock { !$0.contains { $0.method == "POST" } })
        }
    }

    @Test @MainActor func chosenCloudForwardsTheExactReferenceAndDoesNotUseCohereAutoLanguage() async throws {
        let cloud = OCModelReference(providerID: "openai", modelID: "gpt-4o-mini-transcribe")
        let fixture = TranscriptionFixture(models: [
            Self.row(),
            Self.row(provider: cloud.providerID, id: cloud.modelID, wire: cloud.modelID,
                     package: "@opencode/ai/providers/openai/transcriptions", baseURL: "https://api.openai.com/v1"),
        ], openAIConnection: "key")
        try await fixture.withClient { client in
            let service = client.dictation(directory: fixture.directory, preference: .success(.cloud(cloud)))
            let model = try await service.resolve()
            #expect(model == cloud)
            #expect(try await service.transcribe(Self.wav, model) == "A native transcript.")
            let requests = fixture.requests.withLock { $0.filter { $0.method == "POST" } }
            #expect(requests.count == 1)
            let post = try #require(requests.first)
            let body = try JSONDecoder().decode(OCValue.self, from: #require(post.body))
            #expect(body["model"] == cloud.native)
            #expect(body["language"] == .null)
        }
    }

    @Test @MainActor func openAIChatSignInIsNotADictationKey() async throws {
        let cloud = OCModelReference(providerID: "openai", modelID: "gpt-transcribe")
        let fixture = TranscriptionFixture(models: [
            Self.row(),
            Self.row(provider: cloud.providerID, id: cloud.modelID, wire: cloud.modelID,
                     package: "@opencode/ai/providers/openai/transcriptions", baseURL: "https://api.openai.com/v1"),
        ], openAIConnection: "oauth")
        try await fixture.withClient { client in
            let service = client.dictation(directory: fixture.directory, preference: .success(.cloud(cloud)))
            await #expect(throws: OCTranscriptionError.openAIKeyRequired) { try await service.resolve() }
            #expect(fixture.requests.withLock { !$0.contains { $0.method == "POST" } })
        }
    }

    @Test @MainActor func aFailedOpenAIKeyCheckIsReportedAsATranscriptionProblem() async throws {
        let fixture = TranscriptionFixture(models: [Self.row()], openAIStatus: 500)
        try await fixture.withClient { client in
            await #expect(throws: OCTranscriptionError.server(500)) {
                _ = try await client.hasOpenAIKey(directory: fixture.directory)
            }
        }
    }

    @Test func noPrivateModelDoesNotSelectAnAvailableCloudModel() async throws {
        let fixture = TranscriptionFixture(models: [
            Self.row(provider: "openai", id: "gpt-4o-mini-transcribe", wire: "gpt-4o-mini-transcribe",
                     package: "@opencode/ai/providers/openai/transcriptions", baseURL: "https://api.openai.com/v1"),
        ], hasLegacyCohere: false)
        try await fixture.withClient { client in
            let catalog = try await client.dictationCatalog(directory: fixture.directory)
            #expect(catalog.models.count == 1)
            #expect(throws: OCTranscriptionError.noDictationModel) { try catalog.resolve(nil) }
            #expect(fixture.requests.withLock { !$0.contains { $0.method == "POST" } })
        }
    }

    @Test func aReloadingServerIsToldApartFromARemovedModel() async throws {
        let fixture = TranscriptionFixture(models: [Self.row()])
        try await fixture.withClient { client in
            func expect(_ error: OCTranscriptionError) async {
                await #expect(throws: error) { try await client.resolveModel(directory: fixture.directory) }
                await #expect(throws: error) {
                    try await client.transcribe(wav: Self.wav, directory: fixture.directory, model: Self.model)
                }
            }
            fixture.reloading.withLock { $0 = true }
            await expect(.modelLoading)
            fixture.configured.withLock { $0 = false }
            await expect(.modelUnavailable)
        }
    }

    @Test func invalidAudioAndLanguageStayOnDevice() async throws {
        let fixture = TranscriptionFixture(models: [Self.row()])
        try await fixture.withClient { client in
            var invalidFormat = Self.wav
            invalidFormat[22] = 2
            for badWAV in [Data(), Data(Self.wav.dropLast()), invalidFormat, Data(repeating: 0, count: Self.wav.count)] {
                await #expect(throws: OCTranscriptionError.invalidAudio) {
                    try await client.transcribe(wav: badWAV, directory: fixture.directory)
                }
            }
            await #expect(throws: OCTranscriptionError.audioTooLarge) {
                try await client.transcribe(wav: Data(count: 10 * 1024 * 1024 + 1), directory: fixture.directory)
            }
            await #expect(throws: OCTranscriptionError.invalidLanguage) {
                try await client.transcribe(wav: Self.wav, directory: fixture.directory, language: "en\n")
            }
            #expect(fixture.requests.withLock { $0.isEmpty })
        }
    }

    @Test func acceptsPaddedAncillaryChunksAndOmitsUnspecifiedLanguage() async throws {
        var wav = Self.wav
        wav.insert(contentsOf: [74, 85, 78, 75, 1, 0, 0, 0, 99, 0], at: 12)
        wav[4] = 50
        let fixture = TranscriptionFixture(models: [Self.row()])
        try await fixture.withClient { client in
            _ = try await client.transcribe(wav: wav, directory: fixture.directory)
            let post = try #require(fixture.requests.withLock { $0.last })
            let body = try JSONDecoder().decode(OCValue.self, from: #require(post.body))
            #expect(Set(body.object.keys) == ["audio", "model"])
            let data = try #require(body["audio"]["data"].string)
            #expect(Data(base64Encoded: data) == wav)
        }
    }

    @Test func rejectsAnUnexpectedLocation() async throws {
        let fixture = TranscriptionFixture(models: [Self.row()], responseLocation: "/not-the-base")
        try await fixture.withClient { client in
            await #expect(throws: OCTranscriptionError.invalidResponse) {
                try await client.resolveModel(directory: fixture.directory)
            }
        }
    }

    @Test func surfacesNoSpeechMalformedResultsAndPrivateProviderFailures() async throws {
        let cases: [(Int, OCValue, OCTranscriptionError)] = [
            (200, ["data": ["text": " \n\t"]], .noSpeech),
            (200, ["data": ["transcript": "wrong shape"]], .invalidResponse),
            (404, ["message": "private fixture body"], .modelLoading),
            (422, ["message": "private fixture body"], .modelUnavailable),
            (502, ["message": "private fixture body"], .server(502)),
        ]
        for (status, result, expected) in cases {
            let fixture = TranscriptionFixture(models: [Self.row()], postStatus: status, postResult: result)
            try await fixture.withClient { client in
                await #expect(throws: expected) {
                    try await client.transcribe(wav: Self.wav, directory: fixture.directory)
                }
                #expect(fixture.requests.withLock { $0.filter { $0.method == "POST" }.count } == 1)
            }
        }
    }

    @Test func timesOutAndCancelsTheInFlightUpload() async throws {
        let fixture = TranscriptionFixture(models: [Self.row()], holdUpload: true)
        // The fixture never finishes the upload. Leave time for the lookups before it on a busy Mac.
        try await fixture.withClient(timeout: .seconds(3)) { client in
            await #expect(throws: OCTranscriptionError.timedOut) {
                try await client.transcribe(wav: Self.wav, directory: fixture.directory)
            }
            #expect(fixture.requests.withLock { $0.filter { $0.method == "POST" }.count } == 1)
            let deadline = ContinuousClock.now + .seconds(2)
            while fixture.cancelledUploads.withLock({ $0 }) == 0 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(fixture.cancelledUploads.withLock { $0 } == 1)
        }
    }

    static func row(provider: String = "cohere-local", id: String = "cohere-transcribe-2.0",
                            wire: String = "mlx-community/cohere-transcribe-2.0-8bit", type: String = "transcription",
                            enabled: Bool = true, package: String = "@opencode/ai/providers/openai-compatible/transcriptions",
                            baseURL: String = "http://127.0.0.1:8001/v1") -> OCValue {
        [
            "providerID": .string(provider), "id": .string(id), "modelID": .string(wire), "type": .string(type),
            "enabled": .bool(enabled), "package": .string(package), "settings": ["baseURL": .string(baseURL)],
        ]
    }
}

final class TranscriptionFixture: Sendable {
    struct Request: Sendable {
        let url: URL
        let method: String?
        let authorization: String?
        let body: Data?

        var query: [String: String] {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        }
    }

    let directory = "/fixture/Project with spaces & symbols"
    let base = "/fixture/xdg/opencode"
    let requests = Mutex<[Request]>([])
    let cancelledUploads = Mutex(0)
    let holdInfo = Mutex(false)
    /// The server reloads: its settings list the model, but its catalog and its transcription route don't know it.
    let reloading = Mutex(false)
    /// Whether the server's settings list the model.
    let configured = Mutex(true)
    /// Writes out the WAV file it gets. Nil answers with `postResult`.
    let hear: (@Sendable (Data) throws -> String)?
    private let models: [OCValue]
    private let responseLocation: String?
    private let postStatus: Int
    private let postResult: OCValue
    private let openAIConnection: String?
    private let openAIStatus: Int?
    private let hasLegacyCohere: Bool
    let holdUpload: Bool

    init(models: [OCValue], responseLocation: String? = nil, postStatus: Int = 200,
         postResult: OCValue = ["data": ["text": " A native transcript.\n"]], holdUpload: Bool = false,
         openAIConnection: String? = nil, openAIStatus: Int? = nil, hasLegacyCohere: Bool = true,
         hear: (@Sendable (Data) throws -> String)? = nil) {
        self.models = models
        self.responseLocation = responseLocation
        self.postStatus = postStatus
        self.postResult = postResult
        self.holdUpload = holdUpload
        self.openAIConnection = openAIConnection
        self.openAIStatus = openAIStatus
        self.hasLegacyCohere = hasLegacyCohere
        self.hear = hear
    }

    func withClient(timeout: Duration = .seconds(55), isolation: isolated (any Actor)? = #isolation, test: (OCTranscriptionClient) async throws -> Void) async throws {
        let host = UUID().uuidString.lowercased() + ".example.test"
        let url = try #require(URL(string: "https://" + host))
        TranscriptionProtocol.fixtures.withLock { $0[host] = self }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TranscriptionProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.retire()
            _ = TranscriptionProtocol.fixtures.withLock { $0.removeValue(forKey: host) }
        }
        let api = try OCAPI(baseURL: url, token: "fixture-token", transport: session)
        try await test(OCTranscriptionClient(api: api, timeout: timeout))
    }

    private var info: OCValue {
        guard hasLegacyCohere, configured.withLock({ $0 }) else { return ["share": "disabled"] }
        return ["providers": ["cohere-local": ["models": ["cohere-transcribe-2.0": ["type": "transcription"]]]]]
    }

    fileprivate func reply(for path: String, body: Data?) -> (Int, OCValue) {
        let known = configured.withLock { $0 } && !reloading.withLock { $0 }
        return switch path {
        case "/api/info": (200, ["version": "fixture"])
        case "/api/config":
            (200, [
                ["type": "document", "path": "/etc/opencode/opencode.json", "info": info],
                ["type": "directory", "path": .string(base)],
                ["type": "directory", "path": .string(directory + "/.opencode")],
            ])
        case "/api/model":
            (200, ["location": ["directory": .string(responseLocation ?? base)], "data": .array(known ? models : [])])
        case "/api/integration/openai":
            if let openAIStatus { (openAIStatus, ["message": "fixture failure"]) }
            else if let openAIConnection {
                (200, ["data": ["id": "openai", "connections": [
                    ["type": "credential", "id": "cred_fixture", "method": .string(openAIConnection)],
                ]]])
            } else { (404, .null) }
        case "/api/experimental/generate/transcription":
            if !known { (404, ["_tag": "ModelNotFoundError"]) }
            else if let hear { (200, ["data": ["text": .string(Self.words(in: body, hear))]]) }
            else { (postStatus, postResult) }
        default:
            (404, .null)
        }
    }

    private static func words(in body: Data?, _ hear: (Data) throws -> String) -> String {
        guard let body, let request = try? JSONDecoder().decode(OCValue.self, from: body),
              let wav = request["audio"]["data"].string.flatMap({ Data(base64Encoded: $0) }) else { return "" }
        return (try? hear(wav)) ?? "" // No speech.
    }
}

private final class TranscriptionProtocol: URLProtocol {
    static let fixtures = Mutex<[String: TranscriptionFixture]>([:])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let client, let url = request.url, let fixture = fixture() else { return }
        let captured = TranscriptionFixture.Request(url: url, method: request.httpMethod,
                                                    authorization: request.value(forHTTPHeaderField: "Authorization"),
                                                    body: Self.body(for: request))
        fixture.requests.withLock { $0.append(captured) }
        if (fixture.holdUpload && request.httpMethod == "POST")
            || (url.path == "/api/info" && fixture.holdInfo.withLock({ $0 })) { return }
        let (status, result) = fixture.reply(for: url.path, body: captured.body)
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]),
              let body = try? JSONEncoder().encode(result) else {
            client.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        guard let fixture = fixture(), fixture.holdUpload, request.httpMethod == "POST" else { return }
        fixture.cancelledUploads.withLock { $0 += 1 }
    }

    private func fixture() -> TranscriptionFixture? {
        guard let host = request.url?.host else { return nil }
        return Self.fixtures.withLock { $0[host] }
    }

    private static func body(for request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { break }
            bytes.append(buffer, count: count)
        }
        return bytes
    }
}

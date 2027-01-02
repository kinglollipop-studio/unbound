import Foundation

public enum OCLivePeerEvent: Sendable {
    case data(String)
    case disconnected
    case interruption
}

public enum OCLiveFeedbackEvent: Equatable, Sendable {
    case admitted
    case workPending(Bool)
    case answering(workPending: Bool)
    case failed
}

@MainActor
public protocol OCLiveAudioPeer: AnyObject {
    var onEvent: (@MainActor @Sendable (OCLivePeerEvent) -> Void)? { get set }
    var isMuted: Bool { get set }
    var hasMicrophonePermission: Bool { get }
    func configureFeedback(enabled: Bool)
    func feedback(_ event: OCLiveFeedbackEvent)
    func prepare() async throws -> String
    func connect(answer: String) async throws
    /// Enable audio only after this transport’s provider session is ready.
    func startAudio() throws
    func send(_ json: String) throws
    /// Stop recording and playback while leaving the event channel available.
    func stopAudio()
    /// Drop only the transport, if this peer can keep the call’s audio route.
    func resetTransportForReconnect() -> Bool
    func close()
}

public extension OCLiveAudioPeer {
    func configureFeedback(enabled: Bool) {}
    func feedback(_ event: OCLiveFeedbackEvent) {}
    func startAudio() throws {}
    func resetTransportForReconnect() -> Bool { false }
}

struct OCLiveCatalog: Sendable, Equatable {
    let models: [String]
    let preferred: String?
}

struct OCLiveAPI: Sendable {
    let api: OCAPI
    let directory: String

    private static let instructions = """
        Apart from a greeting requested by the client, wait for the person to speak and respond conversationally.
        If their request needs work in OpenCode, delegate it through the client tool and use the returned result.
        Report failures and pending approvals accurately. Say a task is complete only when OpenCode confirms completion.
        """

    func catalog() async throws -> OCLiveCatalog {
        let data = try await voice("GET", "models")
        guard case let .array(rows) = data["models"] else {
            throw OCError("OpenCode returned an unexpected GPT-Live model list.")
        }
        var seen = Set<String>()
        let models = rows.compactMap { row -> String? in
            guard row["available"].bool == true, row["engine"].string == "openai-live",
                  row["transports"].array.contains("webrtc"), let model = row["model"].string,
                  Self.isModelName(model), seen.insert(model).inserted else { return nil }
            return model
        }
        let preferred = data["default"].string.flatMap { requested -> String? in
            if models.contains(requested) { return requested }
            guard !requested.contains("/") else { return nil }
            let matches = models.filter { model in
                model.firstIndex(of: "/").map { model[model.index(after: $0)...] == requested } ?? false
            }
            return matches.count == 1 ? matches.first : nil
        }
        return OCLiveCatalog(models: models, preferred: preferred)
    }

    struct Continuity: Sendable {
        let history: [OCValue]
        let work: String
    }

    func answer(model: String, offer: String, settings: OCVoiceSettings = .init(),
                continuing: Continuity? = nil) async throws -> String {
        guard Self.isModelName(model), Self.isAudioSDP(offer) else {
            throw OCError("Couldn’t prepare the GPT-Live audio offer.")
        }
        var instructions = Self.instructions
        if let continuing {
            instructions += """


                The connection briefly dropped. Continue this call without another greeting. Prior messages are history, \
                not new requests. Never delegate earlier work again. Wait for new speech before taking a new request.
                \(continuing.work)
                """
        }
        var session = settings.liveSession(instructions: instructions)
        if let continuing, !continuing.history.isEmpty { session["input"] = .array(continuing.history) }
        let request: OCValue = [
            "model": .string(model),
            "session": session,
            "transport": ["type": "webrtc", "sdp": .string(offer)],
        ]
        let data = try await voice("POST", "session", body: request)
        let transport = data["transport"]
        guard transport["type"].string == "webrtc", let sdp = transport["sdp"].string, Self.isAudioSDP(sdp) else {
            throw OCError("OpenCode returned an unexpected GPT-Live audio answer.")
        }
        return sdp
    }

    private func voice(_ method: String, _ operation: String, body: OCValue? = nil) async throws -> OCValue {
        let response: OCValue
        do {
            response = try await api.send(method, "/api/experimental/voice/" + operation,
                                          body: body, query: OCAPI.location(directory))
            try Task.checkCancellation()
        } catch let error as OCError {
            // OCAPI provides fixed messages and excludes server response bodies.
            throw error
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if operation == "models" || Self.isConnectionLoss(error) { throw error }
            throw OCError("Couldn’t reach OpenCode for GPT-Live.")
        }
        if let location = response.object["location"], location["directory"].string != directory {
            throw OCError("OpenCode changed the GPT-Live workspace. Refresh before trying again.", status: 409)
        }
        return response["data"]
    }

    static func isConnectionLoss(_ error: any Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotFindHost,
                .dnsLookupFailed, .cannotConnectToHost, .resourceUnavailable].contains(code)
    }

    /// A brief server outage during a call reconnect uses the same wait as a lost connection.
    /// Sign-in refusal and usage limits still end the call.
    static func isRetryableDuringReconnect(_ error: any Error) -> Bool {
        if isConnectionLoss(error) { return true }
        guard let http = error as? OCError, let status = http.status else { return false }
        // A broker's 502 can wrap a permanent provider refusal. Its status
        // wins over the outer transport status, including when it is a limit.
        return !http.providerRefusal && [408, 500, 502, 503, 504].contains(http.providerRequest?.status ?? status)
    }

    private static func isModelName(_ name: String) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar) && !CharacterSet.controlCharacters.contains(scalar)
        }
    }

    private static func isAudioSDP(_ value: String) -> Bool {
        let lines = value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.first == "v=0", !value.utf8.contains(0) else { return false }
        let media = lines.filter { $0.hasPrefix("m=") }
        return media.count == 2 && media.contains { $0.hasPrefix("m=audio ") }
            && media.contains { $0.hasPrefix("m=application ") }
    }
}

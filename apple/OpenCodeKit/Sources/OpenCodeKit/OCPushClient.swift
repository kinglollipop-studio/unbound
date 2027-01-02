import CryptoKit
import Foundation

enum OCPushLevel: String, CaseIterable, Sendable {
    case all, attention, none
}

struct OCPushDevice: Equatable, Sendable {
    let id: String
    let name: String
    let paused: Bool
    let level: OCPushLevel
    let expiresAt: Date

    fileprivate init(_ value: OCValue, id: String) throws {
        guard value["id"].string == id, value["platform"].string == "ios",
              let name = value["name"].string, let paused = value["paused"].bool,
              let rawLevel = value["settings"]["default"].string, let level = OCPushLevel(rawValue: rawLevel),
              let expires = value["expiresAt"].int, expires > 0 else {
            throw OCError("OpenCode returned an invalid notification registration.")
        }
        self.id = id
        self.name = name
        self.paused = paused
        self.level = level
        expiresAt = Date(timeIntervalSince1970: Double(expires) / 1000)
    }
}

/// The level chosen for one conversation, and what applies without one.
struct OCPushChoice: Equatable, Sendable {
    let own: OCPushLevel?
    /// Nil while the phones differ.
    let standard: OCPushLevel?
    let hasPhones: Bool

    init(_ data: OCValue, sessionID: String) throws {
        guard case .array(let devices) = data["devices"], case .object(let sessions) = data["sessions"] else {
            throw OCError("OpenCode returned invalid notification settings.")
        }
        own = sessions[sessionID]?["level"].string.flatMap(OCPushLevel.init)
        hasPhones = !devices.isEmpty
        let levels = Set(devices.map { $0["settings"]["default"].string.flatMap(OCPushLevel.init) ?? .all })
        standard = levels.count > 1 ? nil : levels.first ?? .all
    }

    var isOn: Bool { (own ?? standard) != OCPushLevel.none }
    /// The checked answer. Nil while it differs between phones.
    var level: OCPushLevel? { own ?? standard }
    /// What switching notifications back on asks for.
    var levelWhenOn: OCPushLevel { standard.flatMap { $0 == .none ? nil : $0 } ?? .attention }
}

struct OCPushRelayInfo: Decodable, Sendable {
    let version: Int
    let topic: String
    let environment: String
}

/// Whether the paired server has a production relay for this signed app.
enum OCPushRelayState: Equatable, Sendable {
    case unknown, compatible, incompatible, unreachable

    /// The latest check replaces an earlier compatibility result, including a
    /// transient failure replacing a previously good check. An absent check
    /// keeps the earlier state.
    func merged(with checked: OCPushRelayState) -> OCPushRelayState {
        checked == .unknown ? self : checked
    }
}

struct OCPushClient: Sendable {
    let api: OCAPI
    private let store: any OCPushIdentityStore
    private let relayTransport: URLSession
    private let topic: String?
    private static let path = "/api/experimental/push"
    private static let environment = "production"
    private static let mutations = OCPushMutations()
    private static let relaySession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        OCTailnetRoute.shared?.apply(to: config)
        return URLSession(configuration: config, delegate: OCSessionDelegate(), delegateQueue: nil)
    }()

    init(api: OCAPI) {
        self.init(api: api, store: OCPushKeychain(), relayTransport: Self.relaySession,
                  topic: OCBuildProfile.current.pushTopic)
    }

    init(api: OCAPI, store: any OCPushIdentityStore, relayTransport: URLSession, topic: String?) {
        self.api = api
        self.store = store
        self.relayTransport = relayTransport
        self.topic = topic
    }

    func info() async throws -> OCPushRelayInfo {
        guard let topic else { throw OCError("Apple notifications aren’t configured for this build.") }
        let info: OCPushRelayInfo = try await relay("info")
        guard info.version == 1, info.topic == topic, info.environment == Self.environment else {
            throw OCError("This server’s Apple notification relay is incompatible.")
        }
        return info
    }

    func hasEnrollment() throws -> Bool {
        guard api.baseURL.scheme == "https" else { return false }
        return try store.load(origin())?.serverPublicKey != nil
    }

    /// The server's record for this device, even after its relay registration has expired.
    func registration() async throws -> OCPushDevice? {
        guard api.baseURL.scheme == "https",
              let identity = try store.load(origin()), identity.serverPublicKey != nil else { return nil }
        return try await readDevice(id: identity.id)
    }

    func current() async throws -> OCPushDevice? {
        guard let device = try await registration(), device.expiresAt > Date() else { return nil }
        return device
    }

    /// Whether Settings should report this device's notifications as on.
    /// Until the server's record has been read (`checked` is false), an enrolled device stays on as before.
    static func reportsOn(enrolled: Bool, device: OCPushDevice?, checked: Bool = false) -> Bool {
        guard enrolled else { return false }
        if let device {
            return device.expiresAt > Date() && !device.paused && device.level != OCPushLevel.none
        }
        return !checked
    }

    func register(token: Data, name: String) async throws -> OCPushDevice {
        let origin = try origin()
        guard (1...512).contains(token.count) else { throw OCError("Apple returned an invalid device token.") }
        return try await Self.mutations.withOrigin(origin) {
            let info = try await info()
            var identity: OCPushIdentity
            if let saved = try store.load(origin) {
                identity = saved
            } else {
                identity = OCPushIdentity()
                try store.save(identity, for: origin)
            }
            let receipt: RelayRegistration = try await relay("register", body: [
                "deviceID": .string(identity.id),
                "token": .string(token.map { String(format: "%02x", $0) }.joined()),
                "topic": .string(info.topic),
                "environment": .string(info.environment)
            ])
            let route = receipt.route.utf8
            guard (32...2048).contains(route.count),
                  route.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || $0 == 45 || $0 == 95 }),
                  receipt.expiresAt <= 9_007_199_254_740_991,
                  Date(timeIntervalSince1970: Double(receipt.expiresAt) / 1000) > Date() else {
                throw OCError("The Apple notification relay returned an invalid registration.")
            }
            let callback = try relayURL("v2/notify/" + receipt.route)
            let result = try await api.send("PUT", devicePath(identity.id), body: [
                "callbackURL": .string(callback.absoluteString),
                "expiresAt": .number(Decimal(receipt.expiresAt)),
                "publicKey": .string(try identity.privateKey().publicKey.x963Representation.base64EncodedString()),
                "platform": "ios",
                "name": .string(name)
            ])
            guard let publicKey = result["data"]["publicKey"].string,
                  let key = Data(base64Encoded: publicKey), key.base64EncodedString() == publicKey,
                  key.count == 65, key.first == 4,
                  (try? P256.KeyAgreement.PublicKey(x963Representation: key)) != nil,
                  let device = try await readDevice(id: identity.id),
                  device.name == name,
                  device.expiresAt == Date(timeIntervalSince1970: Double(receipt.expiresAt) / 1000) else {
                throw OCError("OpenCode didn’t confirm this device’s notification registration.")
            }
            identity.serverPublicKey = key
            try store.save(identity, for: origin)
            return device
        }
    }

    func setLevel(_ level: OCPushLevel) async throws -> OCPushDevice {
        try await update(["settings": ["default": .string(level.rawValue)]])
    }

    func setPaused(_ paused: Bool) async throws -> OCPushDevice {
        try await update(["paused": .bool(paused)])
    }

    func unregister() async throws {
        let origin = try origin()
        try await Self.mutations.withOrigin(origin) {
            guard var identity = try store.load(origin) else { return }
            try await api.send("DELETE", devicePath(identity.id))
            identity.serverPublicKey = nil
            try store.save(identity, for: origin)
        }
    }

    /// What every phone gets for one conversation and its tasks.
    func choice(for sessionID: String) async throws -> OCPushChoice {
        try OCPushChoice(try await api.get(Self.path)["data"], sessionID: sessionID)
    }

    func choose(_ level: OCPushLevel, for sessionID: String) async throws {
        try await api.send("PUT", Self.path + "/session/" + OCAPI.segment(sessionID), body: ["level": .string(level.rawValue)])
    }

    func open(deviceID: String, box: String) throws -> OCPushMessage {
        guard let identity = try store.load(origin()), identity.id == deviceID,
              let serverKey = identity.serverPublicKey else {
            throw OCError("This notification belongs to another device or connection.")
        }
        return try OCPushMessage.open(box: box, identity: identity, serverKey: serverKey)
    }

    private struct RelayRegistration: Decodable {
        let route: String
        let expiresAt: Int
    }

    private func origin() throws -> String { try Self.origin(of: api.baseURL) }

    static func origin(of server: URL) throws -> String {
        guard OCAPI.valid(server), server.scheme == "https",
              var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
            throw OCError("Apple notifications require a paired HTTPS server.")
        }
        parts.host = parts.host?.lowercased()
        parts.path = ""
        if parts.port == 443 { parts.port = nil }
        guard let origin = parts.string else { throw OCError("The Apple notification relay address is invalid.") }
        return origin
    }

    private func relayURL(_ path: String) throws -> URL {
        _ = try origin()
        return api.baseURL.appending(path: "apple-delivery/" + path)
    }

    private enum RelayFailure: Error, Sendable {
        case unreachable
        case refused
        case unavailable(status: Int?)
        case invalidResponse

        var error: OCError {
            switch self {
            case .unreachable: OCError("Couldn’t reach this server’s Apple notification relay.")
            case .refused: OCError("This server didn’t accept this device for notifications. Check that it’s using the Tailscale account this server expects, then try again.")
            case .unavailable(_): OCError("This server’s Apple notification relay is unavailable.")
            case .invalidResponse: OCError("The Apple notification relay returned an invalid response.")
            }
        }
    }

    private func relay<T: Decodable>(_ path: String, body: OCValue? = nil) async throws -> T {
        do {
            return try await rawRelay(path, body: body)
        } catch let failure as RelayFailure {
            throw failure.error
        }
    }

    private func rawRelay<T: Decodable>(_ path: String, body: OCValue? = nil) async throws -> T {
        let url = try relayURL(path)
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let (bytes, response): (Data, URLResponse)
        do { (bytes, response) = try await relayTransport.data(for: request) }
        catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw RelayFailure.unreachable
        }
        guard let http = response as? HTTPURLResponse, http.url == url else {
            throw RelayFailure.unavailable(status: nil)
        }
        if path == "register", http.statusCode == 403 { throw RelayFailure.refused }
        guard http.statusCode == 200 else { throw RelayFailure.unavailable(status: http.statusCode) }
        guard let result = try? JSONDecoder().decode(T.self, from: bytes) else {
            throw RelayFailure.invalidResponse
        }
        return result
    }

    /// Checks this build's paired server for a relay that can deliver to it,
    /// without storing an identity or asking Apple for a token.
    func relayState() async throws -> OCPushRelayState {
        try Task.checkCancellation()
        guard topic != nil else { return .incompatible }
        do {
            let info: OCPushRelayInfo = try await rawRelay("info")
            try Task.checkCancellation()
            guard info.version == 1, info.topic == topic, info.environment == Self.environment else {
                return .incompatible
            }
            return .compatible
        } catch is CancellationError {
            throw CancellationError()
        } catch RelayFailure.unreachable {
            return .unreachable
        } catch RelayFailure.unavailable(let status) {
            if let status, status == 408 || status == 425 || status == 429 || status >= 500 {
                return .unreachable
            }
            return .incompatible
        } catch {
            return .incompatible
        }
    }

    private func readDevice(id: String) async throws -> OCPushDevice? {
        let response = try await api.get(Self.path)["data"]["devices"]
        guard case let .array(devices) = response else {
            throw OCError("OpenCode returned invalid notification settings.")
        }
        let own = devices.filter { $0["id"].string == id }
        guard own.count < 2 else { throw OCError("OpenCode returned duplicate notification registrations.") }
        return try own.first.map { try OCPushDevice($0, id: id) }
    }

    private func devicePath(_ id: String) -> String { Self.path + "/device/" + id }

    private func update(_ patch: OCValue) async throws -> OCPushDevice {
        let origin = try origin()
        return try await Self.mutations.withOrigin(origin) {
            guard let identity = try store.load(origin), identity.serverPublicKey != nil else {
                throw OCError("Turn on alerts for this device first.")
            }
            let result = try await api.send("PATCH", devicePath(identity.id), body: patch)
            return try OCPushDevice(result["data"], id: identity.id)
        }
    }
}

/// The actor remains reentrant during a network request, so keep the origin reserved until the mutation ends.
private actor OCPushMutations {
    private var pending: [String: [CheckedContinuation<Void, Never>]] = [:]

    func withOrigin<T: Sendable>(_ origin: String, operation: @Sendable () async throws -> T) async throws -> T {
        if pending[origin] == nil {
            pending[origin] = []
        } else {
            await withCheckedContinuation { pending[origin, default: []].append($0) }
        }
        defer {
            if pending[origin]?.isEmpty == false {
                pending[origin]?.removeFirst().resume()
            } else {
                pending.removeValue(forKey: origin)
            }
        }
        try Task.checkCancellation()
        return try await operation()
    }
}

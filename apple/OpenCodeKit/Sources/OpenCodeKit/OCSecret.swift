import Foundation

/// A password or code that a conversation needs. The value goes to Unbound's OpenCode plugin, never into the chat.
struct OCSecretRequest: Identifiable, Hashable, Sendable {
    enum Kind: String, Sendable {
        case password, code
        case newPassword = "new_password"
        case vaultKey = "vault_key"
        case macPassword = "mac_password"
    }

    let id: String
    let sessionID: String
    /// The conversation the owner sees when one of its workers asked.
    let rootID: String
    let kind: Kind
    let service: String
    let reason: String
    let account: String?
    let site: String?
    let browser: String?
    /// For a Mac password: what to seal it for, whether the window that asked is gone, and whether there were too many wrong ones.
    let key: String?
    let closed, stopped: Bool

    init?(_ native: OCValue) {
        guard let id = native["id"].string, let sessionID = native["sessionID"].string,
              let kind = native["kind"].string.flatMap(Kind.init), let service = native["service"].string else { return nil }
        self.id = id
        self.sessionID = sessionID
        self.kind = kind
        self.service = service
        rootID = native["rootID"].string ?? sessionID
        reason = native["reason"].string ?? ""
        account = native["account"].string
        site = native["site"].string
        browser = native["browser"].string
        key = native["key"].string
        closed = native["closed"].bool ?? false
        stopped = native["stopped"].bool ?? false
        if kind == .macPassword, key == nil { return nil }
    }

    var host: String { site.flatMap(URLComponents.init(string:))?.host ?? service }

    func belongs(to session: String) -> Bool { rootID == session || sessionID == session }
}

struct OCSecretClient: Sendable {
    static let pluginID = "unbound.secret"
    let api: OCAPI
    let directory: String

    /// Empty when the server doesn't have the plugin.
    func pending() async throws -> [OCSecretRequest] {
        do {
            return try await call("pending")["items"].array.compactMap(OCSecretRequest.init)
        } catch let error as OCError where error.rpcUnavailable {
            return []
        }
    }

    /// Returns once the value is in the page or the window. A failure leaves the request open.
    func answer(_ request: OCSecretRequest, value: String) async throws {
        var value = value
        if request.kind == .macPassword {
            guard let key = request.key,
                  let sealed = try? OCMacPasswordSeal.seal(value, key: key, app: request.service, text: request.reason) else {
                throw OCError("This password can’t be sent. Check it and try again.")
            }
            value = sealed
        }
        let output = try await call("answer", ["id": .string(request.id), "value": .string(value)])
        switch output["status"].string {
        case "filled": return
        case "gone": throw OCError("This was already answered or stopped.")
        default: throw OCError(output["message"].string ?? "That didn’t work. Try again.")
        }
    }

    func decline(_ request: OCSecretRequest) async throws {
        _ = try await call("decline", ["id": .string(request.id)])
    }

    /// The window closed too early. The conversation opens it again, which brings a new card.
    func again(_ request: OCSecretRequest) async throws {
        _ = try await call("again", ["id": .string(request.id)])
    }

    private func call(_ method: String, _ input: OCValue = [:]) async throws -> OCValue {
        try await api.send("POST", "/api/rpc/\(Self.pluginID)/\(method)", body: ["input": input],
                           query: OCAPI.location(directory))["output"]
    }
}

enum OCPasswordMaker {
    /// Letters that look alike are left out, so the password can also be typed by hand.
    private static let groups = ["ABCDEFGHJKLMNPQRSTUVWXYZ", "abcdefghijkmnopqrstuvwxyz", "23456789", "-_!.@"].map(Array.init)

    static func make(length: Int = 20) -> String {
        var generator = SystemRandomNumberGenerator()
        let all = groups.flatMap { $0 }
        // One of each kind, because many sites insist on it.
        var characters = groups.compactMap { $0.randomElement(using: &generator) }
        while characters.count < length { characters.append(all.randomElement(using: &generator)!) }
        return String(characters.shuffled(using: &generator))
    }
}

extension OCWorkspace {
    /// The plugin keeps one list for the whole server, so any folder can read it.
    var secretClient: OCSecretClient? {
        (thread?.session.directory ?? selected?.directory ?? home).map { OCSecretClient(api: api, directory: $0) }
    }

    /// Without a connection the card stays too, or what is already typed in it would be lost.
    func secrets(in session: String) -> [OCSecretRequest] {
        secretRequests.filter { $0.belongs(to: session) }
    }
}

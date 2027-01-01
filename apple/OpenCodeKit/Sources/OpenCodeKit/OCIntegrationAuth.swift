import Foundation

struct OCIntegration: Identifiable, Equatable, Sendable {
    /// Integration services that are apps rather than model providers, shown under Connections → Apps.
    /// Add an app's integration ID here; every other integration is treated as a model account.
    static let appServiceIDs: Set<String> = ["device-router"]

    let id: String
    let name: String
    let isMCP: Bool
    let methods: [OCAuthMethod]
    let connections: [OCConnection]
    let needsSignIn: Bool

    /// Used only in response to the owner tapping Sign in on an MCP server.
    var singleSignInMethod: OCAuthMethod? {
        guard isMCP, methods.count == 1, let method = methods.first, method.kind == .oauth,
              method.fields.isEmpty, connections.allSatisfy(\.needsSignIn) else { return nil }
        return method
    }

    func directRemoteKey(browserOnServer: Bool) -> OCAuthMethod? {
        // Stock DigitalOcean's browser method returns a token fragment to the
        // server's own localhost and has no native redirect submission.
        guard !browserOnServer, !isMCP, id == "digitalocean",
              methods.contains(where: \.isBrowserOAuth) else { return nil }
        return methods.first(where: { $0.kind == .key })
    }

    func signInMethods(browserOnServer: Bool) -> [OCAuthMethod] {
        guard directRemoteKey(browserOnServer: browserOnServer) != nil else { return methods }
        return methods.filter { !$0.isBrowserOAuth }
    }

    init?(_ value: OCValue) {
        guard let id = value["id"].string, OCIntegrationAuth.validID(id) else { return nil }
        self.id = id
        name = OCIntegrationAuth.display(value["name"].string) ?? id
        isMCP = value["metadata"]["source"].string == "mcp"
        var seen = Set<String>()
        methods = value["methods"].array.compactMap(OCAuthMethod.init).filter { seen.insert($0.id).inserted }
        var connectionsSeen = Set<String>()
        connections = value["connections"].array.compactMap(OCConnection.init)
            .filter { connectionsSeen.insert($0.id).inserted }
        needsSignIn = value["experimental"]["status"]["status"].string == "needs_auth"
    }
}

struct OCAuthMethod: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable { case key, oauth, external }
    let id: String
    let methodID: String?
    let kind: Kind
    let name: String
    let fields: [OCValue]

    init?(_ value: OCValue) {
        guard let kind = value["type"].string.flatMap(Kind.init(rawValue:)) else { return nil }
        let methodID = value["id"].string
        if kind != .key {
            guard let methodID, OCIntegrationAuth.validID(methodID) else { return nil }
        }
        self.kind = kind
        self.methodID = methodID
        id = "\(kind.rawValue):\(methodID ?? "")"
        name = OCIntegrationAuth.display(value["label"].string) ?? (kind == .key ? "API key" : "Sign in")
        fields = value["form"].array
    }

    var isChatGPT: Bool { kind == .oauth && methodID == "chatgpt-token-sharing" }
    var isClaudeAgent: Bool { kind == .external && methodID == "claude-login" }
    fileprivate var isBrowserOAuth: Bool { kind == .oauth && methodID == "browser" }
}

struct OCConnection: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let kind: String
    let needsSignIn: Bool
    let shared: Bool

    init?(_ value: OCValue) {
        switch value["type"].string {
        case "credential":
            guard let id = value["id"].string, id.hasPrefix("cred_"), OCIntegrationAuth.validID(id),
                  let method = value["method"].string, ["oauth", "key", "external"].contains(method)
            else { return nil }
            self.id = id
            label = OCIntegrationAuth.display(value["label"].string) ?? "Saved connection"
            kind = method
        case "env":
            guard let name = value["name"].string, OCIntegrationAuth.validID(name) else { return nil }
            id = "env:" + name
            label = "Configured on host"
            kind = "env"
        default:
            return nil
        }
        needsSignIn = value["status"]["status"].string == "needs_auth"
        shared = value["experimental"]["identity"].string != nil
    }

    var canManage: Bool { kind != "env" }
}

struct OCProviderEntry: Identifiable, Sendable {
    let id: String
    let name: String
    let integration: OCIntegration?
    let available: Bool
    var keyCheck: OCKeyCheckState = .unchecked
    var keyPrefixNote: String? = nil
    var webAddress: String? = nil
    var hasLocalModels = false

    /// Everything is a model account unless its integration is a known app service.
    var isModelAccount: Bool { !OCIntegration.appServiceIDs.contains(id) }

    var activeKeyConnection: OCConnection? {
        guard let active = integration?.connections.first, active.kind == "key" else { return nil }
        return active
    }

    var installed: Bool {
        available || integration?.connections.isEmpty == false || integration?.needsSignIn == true
    }

    var claudeMeterCredentialID: String? {
        // Stock orders the selected connection first. An inactive external
        // connection or an offered method doesn't make an active subscription.
        guard id == "claude-agent", available, let integration, !integration.isMCP, !integration.needsSignIn,
              let active = integration.connections.first, active.kind == "external", !active.needsSignIn else { return nil }
        return active.id
    }

    var status: String {
        guard let integration else { return "Ready" }
        if integration.needsSignIn || integration.connections.first?.needsSignIn == true {
            return "Sign-in needed"
        }
        if let current = integration.connections.first, !current.needsSignIn {
            switch current.kind {
            case "key":
                switch keyCheck {
                case .accepted: return "Connected"
                case .checking: return "Checking API key…"
                case .refused: return "API key not accepted"
                case .inconclusive, .unchecked: return "API key saved"
                }
            case "external": return "Linked on OpenCode host"
            case "env": return "Configured on OpenCode host"
            default: return "Signed in"
            }
        }
        return available ? "Ready" : "Not connected"
    }

    static func directory(integrations: [OCValue], providers: [OCValue]) -> [Self] {
        let integrations = integrations.compactMap(OCIntegration.init)
        let integrationIDs = Set(integrations.map(\.id))
        let available = providers.filter { $0["activation"].string != "disabled" }
        let availableIDs = Set(available.compactMap { $0["integrationID"].string ?? $0["id"].string })
        var seen = Set<String>()
        let candidates = integrations.compactMap { row -> Self? in
            guard !row.isMCP, (!row.methods.isEmpty || !row.connections.isEmpty || availableIDs.contains(row.id)),
                  seen.insert(row.id).inserted else { return nil }
            return Self(id: row.id, name: OCProviderName.title(row.id, reported: row.name), integration: row,
                        available: availableIDs.contains(row.id),
                        webAddress: OCProviderAddress.display(for: row.id, in: available))
        }
        let standalone = available.compactMap { row -> Self? in
            guard let id = row["id"].string, OCIntegrationAuth.validID(id),
                  !integrationIDs.contains(row["integrationID"].string ?? id), seen.insert(id).inserted else { return nil }
            return Self(id: id, name: OCProviderName.title(id, reported: OCIntegrationAuth.display(row["name"].string)),
                        integration: nil, available: true,
                        webAddress: OCProviderAddress.host(in: row.object))
        }
        let featured = ["openai", "anthropic", "claude-agent"]
        return (candidates + standalone).sorted { lhs, rhs in
            let left = featured.firstIndex(of: lhs.id) ?? featured.count
            let right = featured.firstIndex(of: rhs.id) ?? featured.count
            if left != right { return left < right }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

extension OCProviderEntry {
    static func payPerUse(integrations: [OCValue], providers: [OCValue]) -> Set<String> {
        let accounts = Dictionary(integrations.compactMap(OCIntegration.init).map { ($0.id, $0) }) { first, _ in first }
        return Set(providers.compactMap { row in
            guard let id = row["id"].string, !OCProviderName.isLocal(id),
                  let current = accounts[row["integrationID"].string ?? id]?.connections.first,
                  ["key", "env"].contains(current.kind) else { return nil }
            return id
        })
    }
}

struct OCOAuthAttempt: Identifiable, Equatable, Sendable {
    let id: String
    let url: URL
    let instructions: String
    let notice: String?
    let needsCode: Bool
    let allowsRedirect: Bool
    let expires: Date?
    let callback: URLComponents?

    init?(_ value: OCValue) {
        guard let id = value["attemptID"].string, id.hasPrefix("con_"), OCIntegrationAuth.validID(id),
              let url = OCIntegrationAuth.httpsURL(value["url"].string),
              let mode = value["mode"].string, ["auto", "code"].contains(mode) else { return nil }
        self.id = id
        self.url = url
        instructions = OCIntegrationAuth.display(value["instructions"].string, limit: 1000) ?? "Continue in your browser."
        notice = OCIntegrationAuth.display(value["notice"].string, limit: 1000)
        needsCode = mode == "code"
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        callback = OCIntegrationAuth.unique("redirect_uri", in: parts).flatMap { URLComponents(string: $0) }
        allowsRedirect = mode == "auto" && value["paste"].bool == true
            && callback?.url != nil && OCIntegrationAuth.unique("state", in: parts) != nil
        expires = value["time"]["expires"].int.map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    /// The code to type on the sign-in page, when the instructions carry one such as "ABCD-1234".
    var deviceCode: String? {
        guard let range = instructions.range(of: "\\b[A-Z0-9]{3,8}(-[A-Z0-9]{3,8})+\\b", options: .regularExpression)
        else { return nil }
        return String(instructions[range])
    }

    var isLoopbackCallback: Bool { OCIntegrationAuth.isLoopback(callback?.host) }

    var requiresHostBrowser: Bool {
        guard !needsCode, !allowsRedirect, let host = callback?.host else { return false }
        if isLoopbackCallback { return true }
        // The whole IPv4 loopback range stays on the browser's device, even
        // though Unbound's own listener supports only the canonical address.
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127" && octets.allSatisfy {
            $0.utf8.allSatisfy { (48...57).contains($0) } && UInt8($0) != nil
        }
    }

    func redirectMatches(_ text: String) -> Bool {
        guard allowsRedirect, let expected = callback,
              let redirect = URLComponents(string: text),
              redirect.scheme == expected.scheme, redirect.host == expected.host,
              redirect.port == expected.port, redirect.percentEncodedPath == expected.percentEncodedPath,
              redirect.user == nil, redirect.password == nil, redirect.fragment == nil,
              let requiredState = OCIntegrationAuth.unique("state", in: URLComponents(url: url, resolvingAgainstBaseURL: false)),
              OCIntegrationAuth.unique("state", in: redirect) == requiredState else { return false }
        if let parameters = expected.queryItems {
            guard parameters.allSatisfy({ OCIntegrationAuth.unique($0.name, in: redirect) == $0.value }) else { return false }
        }
        let outcomes = redirect.queryItems?.filter { $0.name == "code" || $0.name == "error" } ?? []
        return outcomes.count == 1 && outcomes.first?.value?.isEmpty == false
    }
}

struct OCHostBrowserRequired: LocalizedError {
    let cleanupUnconfirmed: Bool

    var errorDescription: String? {
        let reason = "Browser sign-in only works on the computer running OpenCode."
        return cleanupUnconfirmed ? reason + " The unused attempt will expire." : reason
    }
}

struct OCIntegrationAuth: Sendable {
    let api: OCAPI
    let directory: String

    @MainActor
    func providers() async throws -> [OCProviderEntry] {
        for delay in [0, 180, 420] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let rows = try await providerRows()
            if !rows.isEmpty || delay == 420 { return rows }
        }
        return []
    }

    /// Providers reached with a key, which is billed for each use. A plan, a computer of the owner's
    /// or a provider without an account isn't one of them.
    func payPerUseProviders() async throws -> Set<String> {
        async let integrations = api.get("/api/integration", query: location)
        async let providers = api.get("/api/provider", query: location)
        let reply = try await (integrations, providers)
        return OCProviderEntry.payPerUse(integrations: reply.0["data"].array, providers: reply.1["data"].array)
    }

    @MainActor
    private func providerRows() async throws -> [OCProviderEntry] {
        let inventory = try await providerInventory()
        let (accounts, available) = (inventory.accounts, inventory.providers)
        let entries = OCProviderEntry.directory(integrations: accounts, providers: available)
        let localIDs: Set<String>
        if inventory.scoped, entries.contains(where: { $0.available && OCProviderName.isLocal($0.id) }),
           let reply = try? await OCAPI.$readTimeout.withValue(6, operation: {
               try await api.get("/api/model", query: location)
           }),
           reply["location"]["directory"].string == directory {
            localIDs = Set(OCLocalModels.options(reply["data"].array, providers: available).map(\.reference.providerID))
        } else {
            localIDs = []
        }
        let server = api.pendingTaskScope
        return entries.map { entry in
            var checked = entry
            checked.hasLocalModels = localIDs.contains(entry.id)
            guard let active = entry.activeKeyConnection else { return checked }
            let record = OCProviderKeyChecks.shared.record(server: server, integrationID: entry.id, credentialID: active.id)
            checked.keyCheck = record?.state ?? .unchecked
            checked.keyPrefixNote = record?.prefixNote
            return checked
        }
    }

    func providerNames() async throws -> [String: String] {
        try await pickerProviders().names
    }

    /// Use the same completed inventory for the picker and for proving that
    /// an effective Claude model belongs to the account on the host.
    func pickerProviders() async throws -> (names: [String: String], claudeCredential: String?) {
        let inventory = try await providerInventory()
        let (accounts, available) = (inventory.accounts, inventory.providers)
        let entries = OCProviderEntry.directory(integrations: accounts, providers: available)
        let names = Dictionary(entries.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var byProvider = names
        for row in available {
            if let id = row["id"].string, let integration = row["integrationID"].string,
               let name = names[integration] {
                byProvider[id] = name
            }
        }
        let claude = available.first { $0["id"].string == "claude-agent" && $0["activation"].string != "disabled" }
        let credential: String? = claude.flatMap { route in
            guard inventory.scoped, route["integrationID"].string.map({ $0 == "claude-agent" }) ?? true,
                  OCClaudeAccountNames.hostSubscriptionRoute(route) else { return nil }
            return entries.first { $0.id == "claude-agent" }?.claudeMeterCredentialID
        }
        return (byProvider, credential)
    }

    private func providerInventory() async throws -> (accounts: [OCValue], providers: [OCValue], scoped: Bool) {
        async let integrations = api.get("/api/integration", query: location)
        async let providers = api.get("/api/provider", query: location)
        let reply = try await (integrations, providers)
        guard case .array(let accounts) = reply.0["data"], case .array(let available) = reply.1["data"] else {
            throw OCError("OpenCode didn’t return a provider directory.")
        }
        return (accounts, available, reply.0["location"]["directory"].string == directory
                && reply.1["location"]["directory"].string == directory)
    }

    func integration(_ id: String) async throws -> OCIntegration {
        let value = try await api.get(path(id), query: location)
        guard let row = OCIntegration(value["data"]), row.id == id else {
            throw OCError("OpenCode didn’t recognize this connection.")
        }
        return row
    }

    func connect(_ id: String, method: OCAuthMethod, key: String, answers: [String: OCValue],
                 browserOnServer: Bool = false) async throws -> OCOAuthAttempt? {
        var body: [String: OCValue] = method.kind == .key ? ["key": .string(key)] : [:]
        if method.kind != .key, let methodID = method.methodID { body["methodID"] = .string(methodID) }
        if !answers.isEmpty { body["answer"] = .object(answers) }
        let secrets = answers.values.flatMap { value -> [String] in
            if let text = value.string { return [text] }
            if let number = value.decimal { return [NSDecimalNumber(decimal: number).stringValue] }
            return value.array.compactMap(\.string)
        } + (method.kind == .key ? [key] : [])
        let reply = try await api.send("POST", path(id, "/connect/\(method.kind.rawValue)"),
                                       body: .object(body), query: location, authSecrets: secrets)
        guard method.kind == .oauth else { return nil }
        guard let attempt = OCOAuthAttempt(reply["data"]) else {
            if let attemptID = reply["data"]["attemptID"].string, Self.validID(attemptID), attemptID.hasPrefix("con_") {
                try? await cancel(id, attemptID: attemptID)
            }
            throw OCError("OpenCode didn’t return a browser sign-in link.")
        }
        if !browserOnServer, attempt.requiresHostBrowser {
            // Opening this on another device sends the response to that device, not to OpenCode.
            do {
                try await cancel(id, attemptID: attempt.id)
            } catch {
                throw OCHostBrowserRequired(cleanupUnconfirmed: true)
            }
            throw OCHostBrowserRequired(cleanupUnconfirmed: false)
        }
        return attempt
    }

    func status(_ id: String, attemptID: String) async throws -> String {
        let result = try await api.get(attemptPath(id, attemptID), query: location)
        guard let status = result["data"]["status"].string, ["pending", "complete", "failed", "expired"].contains(status) else {
            throw OCError("OpenCode didn’t confirm the sign-in status.")
        }
        return status
    }

    func complete(_ id: String, attemptID: String, code: String) async throws {
        let callback = URLComponents(string: code)
        let decoded = callback?.queryItems?.compactMap(\.value) ?? []
        let encoded = callback?.percentEncodedQueryItems?.compactMap(\.value) ?? []
        let secrets = [code, attemptID] + decoded + encoded
        try await api.send("POST", attemptPath(id, attemptID) + "/complete", body: ["code": .string(code)],
                           query: location, authSecrets: secrets)
    }

    func cancel(_ id: String, attemptID: String) async throws {
        try await api.send("DELETE", attemptPath(id, attemptID), query: location)
    }

    func changeCredential(_ connection: OCConnection, remove: Bool) async throws {
        guard connection.canManage else { return }
        let url = "/api/credential/" + OCAPI.segment(connection.id)
        try await api.send(remove ? "DELETE" : "POST", url + (remove ? "" : "/activate"))
    }

    private var location: [String: String] { OCAPI.location(directory) }

    private func path(_ id: String, _ suffix: String = "") -> String {
        "/api/integration/" + OCAPI.segment(id) + suffix
    }

    private func attemptPath(_ id: String, _ attemptID: String) -> String {
        path(id, "/connect/oauth/" + OCAPI.segment(attemptID))
    }

    static func display(_ value: String?, limit: Int = 180) -> String? {
        OCSignInReason.display(value, limit: limit)
    }

    static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 512
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func httpsURL(_ value: String?) -> URL? {
        guard let value, value.utf8.count <= 16384, let parts = URLComponents(string: value),
              parts.scheme == "https", parts.host?.isEmpty == false,
              parts.user == nil, parts.password == nil else { return nil }
        return parts.url
    }

    static func isLoopback(_ host: String?) -> Bool {
        ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host?.lowercased() ?? "")
    }

    static func unique(_ name: String, in url: URLComponents?) -> String? {
        let values = url?.queryItems?.filter { $0.name == name } ?? []
        guard values.count == 1, let value = values[0].value, !value.isEmpty else { return nil }
        return value
    }
}

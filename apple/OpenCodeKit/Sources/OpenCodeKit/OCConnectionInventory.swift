import Foundation
import Network

struct OCMCPServer: Equatable, Identifiable, Sendable {
    enum State: String, Sendable {
        case connected, pending, disabled, failed
        case needsAuth = "needs_auth"
        case unknown

        var label: String {
            switch self {
            case .connected: "Connected"
            case .pending: "Connecting…"
            case .disabled: "Off"
            case .failed: "Connection failed"
            case .needsAuth: "Sign-in required"
            case .unknown: "Status unavailable"
            }
        }
    }

    let name: String
    let title: String?
    let integrationID: String?
    let state: State
    /// OpenCode’s reason when the connection needs sign-in or failed.
    let error: String?

    var id: String { name }
    var displayName: String { title ?? name }

    func displayName(verifiedPreset: OpenCodeMCPPreset?) -> String {
        verifiedPreset?.title ?? displayName
    }

    init(_ value: OCValue) throws {
        guard let name = value["name"].string, !name.isEmpty, name != ".", name != "..",
              name.utf8.count <= 512, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let status = value["status"]["status"].string else {
            throw OCError("OpenCode returned an invalid connection.")
        }
        self.name = name
        title = value["title"].string.flatMap { $0.isEmpty ? nil : $0 }
        integrationID = value["integrationID"].string.flatMap { $0.isEmpty ? nil : $0 }
        state = State(rawValue: status) ?? .unknown
        error = value["status"]["error"].string
    }

    var action: OCMCPAction? {
        switch state {
        case .connected: .disconnect
        case .disabled, .failed: .connect
        case .pending, .unknown, .needsAuth: nil
        }
    }
}

enum OCMCPAction: String, Sendable {
    case connect, disconnect, remove

    var label: String {
        switch self {
        case .connect: "Turn on"
        case .disconnect: "Turn off"
        case .remove: "Remove"
        }
    }
}

struct OCProjectSkill: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let description: String

    init(_ value: OCValue) throws {
        guard let id = value["id"].string, !id.isEmpty,
              let name = value["name"].string, !name.isEmpty else {
            throw OCError("OpenCode returned an invalid project skill.")
        }
        self.id = id
        self.name = name
        description = value["description"].string ?? ""
    }
}

struct OCGlobalMCPEntry: Equatable, Sendable {
    let name: String
    let url: String
    let path: String
}

struct OCConfiguredMCP: Equatable, Identifiable, Sendable {
    enum Source: String, Sendable {
        case global = "Global OpenCode configuration"
        case project = "Project OpenCode configuration"
        case managed = "OpenCode configuration"
    }

    let name: String
    let scope: Source
    let remoteURL: String?
    let transport: String?
    let negotiatedProtocol: String?
    let authorization: String?
    let removal: OCGlobalMCPEntry?

    var id: String { name }
    var endpointHost: String? {
        remoteURL.flatMap { URLComponents(string: $0)?.host }
    }
    var verifiedPreset: OpenCodeMCPPreset? { .verified(address: remoteURL) }
    /// A connection named after a preset that asks for its own server still shows that preset’s name and guide.
    var displayPreset: OpenCodeMCPPreset? {
        if let verifiedPreset { return verifiedPreset }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return OpenCodeMCPPreset.all.first {
            $0.requiresAddress && $0.id.caseInsensitiveCompare(label) == .orderedSame
        }
    }
    var displayName: String { verifiedPreset?.title ?? name }

    init(name: String, scope: Source, value: OCValue, removal: OCGlobalMCPEntry?) {
        self.name = name
        self.scope = scope
        remoteURL = OCGlobalConfig.endpoint(value)
        transport = switch value["type"].string {
        case "remote": "Remote"
        case "local": "Local process"
        default: nil
        }
        negotiatedProtocol = value["protocol"].string
        let headers = value["headers"].object
        if value["identity"].string != nil { authorization = "OpenCode identity" }
        else if headers.keys.contains(where: { $0.caseInsensitiveCompare("X-API-Key") == .orderedSame }) {
            authorization = "API key header"
        } else if !headers.isEmpty { authorization = "Request headers" }
        else if value["oauth"].bool == false { authorization = "OAuth disabled" }
        else if !value["oauth"].object.isEmpty { authorization = "OAuth" }
        else { authorization = nil }
        self.removal = removal
    }
}

struct OCMCPConfiguration: Equatable, Sendable {
    let definitions: [String: OCConfiguredMCP]
    let canSaveGlobally: Bool
    var configDirectory: String?

    func absentFromRuntime(_ runtime: [OCMCPServer]) -> [OCConfiguredMCP] {
        let running = Set(runtime.map(\.name))
        return definitions.values.filter { !running.contains($0.name) }.sorted { $0.name < $1.name }
    }
}

struct OCMCPResourceInventory: Equatable, Sendable {
    struct Entry: Hashable, Sendable {
        let name: String
        let description: String?
        let mimeType: String?
    }

    let resources: [Entry]
    let templates: [Entry]
}

struct OCMCPRemote: Equatable, Sendable {
    let name: String
    let url: String
    let headers: [String: String]

    var endpointHost: String? { URLComponents(string: url)?.host }

    init?(name: String, address: String, preset: OpenCodeMCPPreset? = nil, key: String? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPresetAddress = preset?.requiresAddress == false && preset?.address == trimmed
        let address: String
        if preset?.id == "recap", !isPresetAddress {
            address = Self.recapAddress(trimmed)
        } else if preset?.id == "graphban", !isPresetAddress {
            address = Self.graphbanAddress(trimmed)
        } else {
            address = trimmed
        }
        guard Self.validName(name),
              let url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty,
              scheme == "https" || (scheme == "http" && preset?.allowsHTTP == true && Self.allowsPlainHTTP(host)),
              url.user == nil, url.password == nil,
              url.fragment == nil, let validated = url.url,
              !Self.usesExampleAddress(address, preset: preset) else { return nil }
        var headers: [String: String] = [:]
        if let header = preset?.apiKeyHeader, let key {
            let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                guard value.utf8.count <= 4096,
                      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
                headers[header] = value
            }
        }
        self.name = name
        self.url = validated.absoluteString
        self.headers = headers
    }

    static func validName(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,63}/) != nil
    }

    /// A host that refers to the computer OpenCode is running on.
    static func isLocalHost(_ host: String?) -> Bool {
        guard let host else { return false }
        let value = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return value == "localhost" || value == "::1" || value.hasPrefix("127.")
    }

    /// A host where plain http never leaves this computer, a private network or Tailscale.
    static func allowsPlainHTTP(_ host: String?) -> Bool {
        guard let raw = host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !raw.isEmpty else { return false }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        let ordinaryIPv4 = parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && (part.count == 1 || !part.hasPrefix("0"))
                && part.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
        }
        if ordinaryIPv4, let address = IPv4Address(raw) {
            let octets = [UInt8](address.rawValue)
            guard octets.count == 4 else { return false }
            let a = octets[0], b = octets[1]
            return a == 127 || a == 10 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b))
                || (a == 169 && b == 254) || (a == 100 && (64...127).contains(b))
        }
        if let address = IPv6Address(raw) {
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 16 else { return false }
            if address.rawValue == IPv6Address.loopback.rawValue { return true }
            if bytes[0] == 0xfe, (bytes[1] & 0xc0) == 0x80 { return true }
            return (bytes[0] & 0xfe) == 0xfc
        }
        if raw.contains(":") { return false }
        if raw == "localhost" || raw.hasSuffix(".localhost") || raw.hasSuffix(".local") || raw.hasSuffix(".lan")
            || raw.hasSuffix(".home.arpa") || raw.hasSuffix(".ts.net") || raw.hasSuffix(".tailscale.net") {
            return true
        }
        guard !raw.contains(".") else { return false }
        let numeric = raw.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
            || (raw.hasPrefix("0x") && raw.count > 2 && raw.dropFirst(2).allSatisfy(\.isHexDigit))
        return !numeric && raw.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    static func usesExampleAddress(_ address: String, preset: OpenCodeMCPPreset?) -> Bool {
        guard let example = preset?.addressPlaceholder, let placeholder = URLComponents(string: example)?.host,
              let host = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines))?.host else {
            return false
        }
        return host.caseInsensitiveCompare(placeholder) == .orderedSame
    }

    /// A user may enter a Recap server base URL or its full /mcp endpoint.
    private static func recapAddress(_ address: String) -> String {
        guard var url = URLComponents(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil else { return address }
        if url.path.isEmpty || url.path == "/" {
            url.path = "/mcp"
        }
        url.scheme = "https"
        return url.url?.absoluteString ?? address
    }

    /// Graphban serves MCP at /api/mcp. A base address is completed with it; a full address is kept.
    private static func graphbanAddress(_ address: String) -> String {
        guard var url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil else { return address }
        if url.path.isEmpty || url.path == "/" {
            url.path = "/api/mcp"
        }
        url.scheme = scheme
        return url.url?.absoluteString ?? address
    }
}

struct OCConnectionInventory: Sendable {
    let api: OCAPI
    let directory: String

    func mcpServers() async throws -> [OCMCPServer] {
        try await mcpServers(directory: directory)
    }

    func mcpServers(directory target: String) async throws -> [OCMCPServer] {
        let payload = try await api.get("/api/mcp", query: OCAPI.location(target))
        let servers = try Self.rows(payload, directory: target).map(OCMCPServer.init)
        guard Set(servers.map(\.id)).count == servers.count else {
            throw OCError("OpenCode returned duplicate connection names.")
        }
        return servers
    }

    func resources(for server: OCMCPServer) async throws -> OCMCPResourceInventory {
        let response = try await api.get("/api/mcp/resource", query: OCAPI.location(directory))
        guard response["location"]["directory"].string == directory,
              case let .array(resources) = response["data"]["resources"],
              case let .array(templates) = response["data"]["templates"] else {
            throw OCError("OpenCode did not verify this project’s connection resources.")
        }
        func entries(_ rows: [OCValue]) -> [OCMCPResourceInventory.Entry] {
            let scoped = rows.compactMap { row -> OCMCPResourceInventory.Entry? in
                guard row["server"].string == server.name, let name = row["name"].string, !name.isEmpty else { return nil }
                return .init(name: name, description: row["description"].string, mimeType: row["mimeType"].string)
            }
            return Set(scoped).sorted {
                ($0.name, $0.description ?? "", $0.mimeType ?? "") < ($1.name, $1.description ?? "", $1.mimeType ?? "")
            }
        }
        return .init(resources: entries(resources), templates: entries(templates))
    }

    func skills() async throws -> [OCProjectSkill] {
        let payload = try await api.get("/api/skill", query: OCAPI.location(directory))
        let skills = try Self.rows(payload, directory: directory).map(OCProjectSkill.init)
        guard Set(skills.map(\.id)).count == skills.count else {
            throw OCError("OpenCode returned duplicate skill identifiers.")
        }
        return skills
    }

    func ensureNew(_ server: OCMCPRemote) async throws {
        let current = try await mcpServers()
        guard !current.contains(where: { $0.name.caseInsensitiveCompare(server.name) == .orderedSame }) else {
            throw OCError("A connection already uses that name.")
        }
        try Task.checkCancellation()
    }

    func addForRuntime(_ server: OCMCPRemote) async throws {
        try await ensureNew(server)
        var config: [String: OCValue] = ["type": "remote", "url": .string(server.url)]
        if !server.headers.isEmpty {
            config["headers"] = .object(server.headers.mapValues { .string($0) })
        }
        try await api.send("PUT", Self.path(server.name), body: ["config": .object(config)],
                           query: OCAPI.location(directory))
    }

    func change(_ server: OCMCPServer, action: OCMCPAction) async throws {
        let current = try await mcpServers()
        guard current.contains(server), action == .remove || action == server.action else {
            throw OCError("The connection changed. Check its current status and try again.")
        }
        try Task.checkCancellation()
        let path = Self.path(server.name)
        if action == .remove {
            try await api.send("DELETE", path, query: OCAPI.location(directory))
        } else {
            try await api.send("POST", path + "/" + action.rawValue, query: OCAPI.location(directory))
        }
    }

    private static func path(_ name: String) -> String {
        "/api/experimental/mcp/" + OCAPI.segment(name)
    }

    static func rows(_ response: OCValue, directory: String) throws -> [OCValue] {
        guard response["location"]["directory"].string == directory, case .array(let rows) = response["data"] else {
            throw OCError("OpenCode did not verify this project’s connection inventory.")
        }
        return rows
    }
}

struct OCConnectionMark: Identifiable, Equatable {
    let id: String
    let title: String
    let logo: String?

    static func connected(servers: [OCMCPServer], providers: [OCProviderEntry],
                          configuration: OCMCPConfiguration?) -> [Self] {
        let services = servers.filter { $0.state == .connected }.map { server in
            let preset = configuration?.definitions[server.name]?.displayPreset
            return Self(id: "mcp:" + server.name, title: server.displayName(verifiedPreset: preset), logo: preset?.id)
        }
        let accounts = providers.filter(\.hasReadyConnection).map { provider in
            Self(id: "provider:" + provider.id, title: provider.name, logo: provider.id)
        }
        let all = services + accounts
        return all.filter { ConnectionLogo.asset(for: $0.logo) != nil }
            + all.filter { ConnectionLogo.asset(for: $0.logo) == nil }
    }
}

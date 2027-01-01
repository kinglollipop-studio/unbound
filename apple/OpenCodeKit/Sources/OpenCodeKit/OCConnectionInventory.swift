import Foundation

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
        if value["identity"].string != nil { authorization = "OpenCode identity" }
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

    var endpointHost: String? { URLComponents(string: url)?.host }

    init?(name: String, address: String, preset: OpenCodeMCPPreset? = nil) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let isRecapSetup = preset?.id == "recap"
        let isPresetAddress = preset?.requiresAddress == false && preset?.address == trimmed
        let address = isRecapSetup && !isPresetAddress ? Self.recapAddress(trimmed) : trimmed
        guard Self.validName(name),
              let url = URLComponents(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.fragment == nil, let validated = url.url,
              !Self.usesExampleAddress(address, preset: preset) else { return nil }
        self.name = name
        self.url = validated.absoluteString
    }

    static func validName(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_-]{0,63}/) != nil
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
}

struct OCConnectionInventory: Sendable {
    let api: OCAPI
    let directory: String

    func mcpServers() async throws -> [OCMCPServer] {
        let payload = try await api.get("/api/mcp", query: OCAPI.location(directory))
        let servers = try Self.rows(payload, directory: directory).map(OCMCPServer.init)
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
        try await api.send("PUT", Self.path(server.name), body: [
            "config": ["type": "remote", "url": .string(server.url)]
        ], query: OCAPI.location(directory))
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
            let preset = configuration?.definitions[server.name]?.verifiedPreset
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

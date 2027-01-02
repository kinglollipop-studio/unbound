import Foundation

/// The MCP servers in OpenCode's configuration.
extension OCGlobalConfig {
    static func endpoint(_ row: OCValue) -> String? {
        guard row["type"] == "remote", let string = row["url"].string else { return nil }
        return string
    }

    func mcpConfiguration(directory: String) async throws -> OCMCPConfiguration {
        async let global = entries()
        async let scoped = entries(directory: directory)
        let (globalDocuments, scopedDocuments) = try await (global, scoped)
        let root = try? Self.globalDirectory(in: globalDocuments)
        let candidates = Self.mcpDefinitions(in: scopedDocuments)
        let globalRows = Self.mcpDefinitions(in: globalDocuments)
        let source = if root != nil { try await file() } else { nil as OCFile? }
        let sourcePath = source.map { $0.directory + "/" + $0.name }
        let literal = try source?.document.value["mcp"].object ?? [:]
        let nativeRows = literal["servers"]?.object ?? [:]
        let visible = candidates.merging(globalRows) { scoped, _ in scoped }
        var definitions: [String: OCConfiguredMCP] = [:]
        for (name, occurrences) in visible {
            guard let active = occurrences.last else { continue }
            let scope: OCConfiguredMCP.Source
            if let root, active.path.map({ ($0 as NSString).deletingLastPathComponent == root }) == true {
                scope = .global
            } else if active.path != nil, globalRows[name]?.contains(active) != true {
                scope = .project
            } else {
                scope = .managed
            }
            let unique = Self.uniqueGlobal(name, path: sourcePath, scoped: candidates, global: globalRows)
            let removal = if unique, name == "servers" || literal[name] == nil, let path = sourcePath,
                             let url = nativeRows[name].flatMap(Self.simpleEndpoint) {
                OCGlobalMCPEntry(name: name, url: url, path: path)
            } else { nil as OCGlobalMCPEntry? }
            definitions[name] = .init(name: name, scope: scope, value: active.value, removal: removal)
        }
        // A new server may be present on disk before the runtime notices it.
        // Reserve its name without granting removal based only on a file.
        for (name, value) in nativeRows where definitions[name] == nil && Self.simpleEndpoint(value) != nil {
            definitions[name] = .init(name: name, scope: .global, value: value, removal: nil)
        }
        return OCMCPConfiguration(definitions: definitions, canSaveGlobally: source != nil, configDirectory: root)
    }

    @discardableResult
    func addServer(name: String, url: String, headers: [String: String] = [:], allowsHTTP: Bool = false,
                   skillSource: URL? = nil, directory: String) async throws -> Bool {
        guard OCMCPRemote.validName(name), let parts = URLComponents(string: url),
              let scheme = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty,
              scheme == "https" || (scheme == "http" && allowsHTTP && OCMCPRemote.allowsPlainHTTP(host)),
              parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.url?.absoluteString == url else {
            throw OCError("Enter a name and a valid HTTPS address for this server.")
        }
        guard headers.allSatisfy({ !$0.key.isEmpty && !$0.value.isEmpty
            && !$0.key.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && !$0.value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
            throw OCError("Enter a valid request header for this server.")
        }
        let source = try await file()
        async let global = entries()
        async let scoped = entries(directory: directory)
        let occurrences = try await global + scoped
        let occupied = Self.mcpDefinitions(in: occurrences).keys
        let literal = try source.document.value["mcp"].object
        guard !literal.keys.contains(where: { $0 != "servers" && Self.sameName($0, name) }),
              !(literal["servers"]?.object.keys.contains(where: { Self.sameName($0, name) }) ?? false),
              !occupied.contains(where: { Self.sameName($0, name) }) else {
            throw OCError("An OpenCode configuration already uses this server name.", status: 409)
        }
        var value: OCValue = ["type": "remote", "url": .string(url)]
        if !headers.isEmpty { value["headers"] = .object(headers.mapValues { .string($0) }) }
        let document = try source.document
        var updated = try document.editing(["mcp", "servers", name], value: value)
        var insertedSkill = false
        if let skillSource, let skills = try Self.skillsAfterAdding(skillSource.absoluteString, to: document.value) {
            updated = try OCJSONDocument(updated).editing(["skills"], value: skills)
            insertedSkill = true
        }
        try await source.write(updated, api: api)
        do {
            try await confirm(source, name: name, url: url, headers: headers, directory: directory)
        } catch let pending as OCConfigurationPending {
            var pending = pending
            pending.insertedSkillSource = insertedSkill
            throw pending
        }
        return insertedSkill
    }

    /// Removes every marked skill source of this preset, including older pinned commits; hand-added links stay.
    @discardableResult
    func removeOwnedSkillSources(for preset: OpenCodeMCPPreset, profile: OCBuildProfile) async throws -> Bool {
        let file = try await file()
        let document = try file.document
        let skills = document.value["skills"].array
        let remaining = skills.filter { entry in
            guard let raw = entry.string, let url = URL(string: raw) else { return true }
            return preset.skillConnection(in: url, profile: profile) == nil
        }
        guard remaining.count != skills.count else { return false }
        let updated = try document.editing(["skills"], value: remaining.isEmpty ? nil : OCValue.array(remaining))
        try await file.write(updated, api: api)
        return true
    }

    private static func skillsAfterAdding(_ source: String, to document: OCValue) throws -> OCValue? {
        let current = document["skills"]
        let list: [OCValue]
        switch current {
        case .null: list = []
        case .array(let values): list = values
        default: throw OCError("OpenCode’s skill sources setting is not a list, so the skill could not be added.")
        }
        let entry: OCValue = .string(source)
        guard !list.contains(entry) else { return nil }
        return .array(list + [entry])
    }

    func removeServer(_ expected: OCGlobalMCPEntry, directory: String) async throws {
        let source = try await file()
        let path = source.directory + "/" + source.name
        async let global = entries()
        async let scoped = entries(directory: directory)
        let (globalRows, projectRows) = try await (Self.mcpDefinitions(in: global), Self.mcpDefinitions(in: scoped))
        let literal = try source.document.value["mcp"].object
        guard path == expected.path, expected.name == "servers" || literal[expected.name] == nil,
              literal["servers"]?.object[expected.name].flatMap(Self.simpleEndpoint) == expected.url,
              Self.uniqueGlobal(expected.name, path: path, scoped: projectRows, global: globalRows) else {
            throw OCError("The server definition or its scope changed. Refresh before removing it.", status: 409)
        }
        try await source.edit(["mcp", "servers", expected.name], value: nil, api: api)
        try await confirm(source, name: expected.name, url: nil, headers: [:], directory: directory)
    }

    private struct MCPDefinition: Equatable {
        let path: String?
        let value: OCValue
    }

    private static func mcpDefinitions(in entries: [OCValue]) -> [String: [MCPDefinition]] {
        var definitions: [String: [MCPDefinition]] = [:]
        for entry in entries where entry["type"] == "document" {
            for (name, config) in entry["info"]["mcp"]["servers"].object {
                definitions[name, default: []].append(.init(path: entry["path"].string, value: config))
            }
        }
        return definitions
    }

    private static func sameName(_ first: String, _ second: String) -> Bool {
        first.caseInsensitiveCompare(second) == .orderedSame
    }

    private static func uniqueGlobal(_ name: String, path: String?,
                                     scoped: [String: [MCPDefinition]], global: [String: [MCPDefinition]]) -> Bool {
        guard let path, let source = global[name], source.count == 1, source.first?.path == path,
              let found = scoped[name], found == source else { return false }
        return !scoped.keys.contains { $0 != name && sameName($0, name) }
            && !global.keys.contains { $0 != name && sameName($0, name) }
    }

    private static func simpleEndpoint(_ row: OCValue) -> String? {
        let keys = Set(row.object.keys)
        guard keys == ["type", "url"] || keys == ["type", "url", "headers"] else { return nil }
        if keys.contains("headers") {
            let headers = row["headers"].object
            guard !headers.isEmpty, headers.values.allSatisfy({ $0.string != nil }) else { return nil }
        }
        return endpoint(row)
    }

    private func confirm(_ source: OCFile, name: String, url: String?, headers: [String: String],
                         directory: String) async throws {
        let path = source.directory + "/" + source.name
        for delay in [80, 200, 400, 700, 1_000] {
            try await Task.sleep(for: .milliseconds(delay))
            do {
                // The scoped and unscoped configuration views can refresh independently.
                // Settings uses both to display definitions and authorize their removal.
                async let global = entries()
                async let scoped = entries(directory: directory)
                let (globalRows, scopedRows) = try await (Self.mcpDefinitions(in: global), Self.mcpDefinitions(in: scoped))
                if let url {
                    let saved = globalRows[name]?.first?.value
                    let expectedHeaders = headers.mapValues { OCValue.string($0) }
                    guard Self.uniqueGlobal(name, path: path, scoped: scopedRows, global: globalRows),
                          saved.flatMap(Self.endpoint) == url,
                          (saved?["headers"].object ?? [:]) == expectedHeaders else { continue }
                } else {
                    guard globalRows[name] == nil, scopedRows[name] == nil else { continue }
                }
                let servers = try await OCConnectionInventory(api: api, directory: directory).mcpServers()
                if servers.contains(where: { $0.name == name }) == (url != nil) { return }
            } catch {
                // The file readback already succeeded. Never prompt to repeat the edit.
                try Task.checkCancellation()
                throw OCConfigurationPending()
            }
        }
        throw OCConfigurationPending()
    }
}

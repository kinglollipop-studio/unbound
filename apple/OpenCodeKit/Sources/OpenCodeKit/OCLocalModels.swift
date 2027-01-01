import Foundation

enum OCLocalRuntime: String, CaseIterable, Identifiable, Sendable {
    case ollama, lmstudio, omlx

    var id: String { rawValue }
    var title: String { OCProviderName.title(id) }

    var defaultAddress: String {
        switch self {
        case .ollama: "http://127.0.0.1:11434/v1"
        case .lmstudio: "http://127.0.0.1:1234/v1"
        case .omlx: "http://127.0.0.1:8000/v1"
        }
    }

    /// The address is relative to the computer running OpenCode, not this device.
    static func address(_ input: String) -> String? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.utf8.count <= 1024,
              !raw.contains(where: { $0.isWhitespace || $0 == "\\" }),
              var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true,
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        parts.scheme = scheme
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        if parts.percentEncodedPath.isEmpty { parts.path = "/v1" }
        return parts.url?.absoluteString
    }

    func configuration(address: String) -> OCValue {
        var row: OCValue = ["settings": ["baseURL": .string(address)]]
        if self == .omlx {
            row["name"] = .string(title)
            row["package"] = "@opencode/ai/providers/openai-compatible"
            row["discovery"] = ["format": "openai"]
        }
        return row
    }
}

/// OpenCode performs discovery on its own host. The app never probes the phone's
/// loopback, asks the runtime to load a model, or sends a prompt for discovery.
struct OCLocalModels: Sendable {
    let api: OCAPI
    let directory: String

    func list(runtime: OCLocalRuntime? = nil, address: String? = nil) async throws -> [OCModelOption] {
        let scope = OCAPI.location(directory)
        let (models, providers) = try await OCAPI.$readTimeout.withValue(6) {
            async let models = api.get("/api/model", query: scope)
            async let providers = api.get("/api/provider", query: scope)
            return try await (models, providers)
        }
        guard models["location"]["directory"].string == directory, providers["location"]["directory"].string == directory,
              case .array(let modelRows) = models["data"], case .array(let providerRows) = providers["data"] else {
            throw OCError("Couldn’t check models for this workspace.")
        }
        return Self.options(modelRows, providers: providerRows, runtime: runtime, address: address)
    }

    static func options(_ models: [OCValue], providers: [OCValue], runtime: OCLocalRuntime? = nil,
                        address: String? = nil) -> [OCModelOption] {
        var endpoints: [String: String] = [:]
        for provider in providers {
            guard let id = provider["id"].string, provider["activation"] == "enabled",
                  runtime.map({ $0.id == id }) ?? OCProviderName.isLocal(id),
                  let raw = provider["settings"]["baseURL"].string, let endpoint = OCLocalRuntime.address(raw),
                  address == nil || endpoint == address else { continue }
            endpoints[id] = endpoint
        }
        var seen = Set<String>()
        return models.compactMap { model in
            guard model["type"].string.map({ $0 == "chat" }) ?? true,
                  var option = OCModelOption(native: model), let endpoint = endpoints[option.reference.providerID],
                  model["settings"]["baseURL"].string.map({ OCLocalRuntime.address($0) == endpoint }) ?? true,
                  seen.insert(option.id).inserted else { return nil }
            option.providerName = OCProviderName.title(option.reference.providerID)
            return option
        }
        .sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    static func configured(_ runtime: OCLocalRuntime, in documents: [OCValue]) -> Bool {
        documents.contains { $0["type"] == "document" && $0["info"]["providers"].object.keys.contains(runtime.id) }
    }

    func checkAddress(_ address: String, runtime: OCLocalRuntime) async throws -> [OCModelOption] {
        let existing = try await list(runtime: runtime, address: address)
        if !existing.isEmpty { return existing }
        let write = try await save(runtime, address: address)
        let result: [OCModelOption]
        do {
            result = try await check(runtime: runtime, address: address)
        } catch {
            try await restore(write, runtime: runtime)
            throw error
        }
        if result.isEmpty { try await restore(write, runtime: runtime) }
        return result
    }

    private static let saveUnconfirmed = OCError("No model was confirmed. The address may still be saved. Check Model providers under Server settings before trying again.")

    private func restore(_ change: (before: OCFile, after: OCFile)?, runtime: OCLocalRuntime) async throws {
        guard let change else { return }
        do {
            if let original = change.before.original {
                try await change.after.write(original, api: api)
            } else {
                let path = OCJSONDocument.removal(of: ["providers", runtime.id], in: try change.after.document.value)
                try await change.after.edit(path, value: nil, api: api)
            }
        } catch {
            // OCFile verifies the exact saved contents before making any change.
            throw Self.saveUnconfirmed
        }
    }

    // Don't overwrite anything the owner already set, including an incomplete
    // or managed provider. This adds a single native config entry.
    private func save(_ runtime: OCLocalRuntime, address: String) async throws -> (before: OCFile, after: OCFile)? {
        let config = OCGlobalConfig(api: api)
        let file = try await config.file()
        async let global = config.entries()
        async let project = config.entries(directory: directory)
        let documents = try await global + project
        let path = ["providers", runtime.id]
        let entry = runtime.configuration(address: address)
        let literal = try file.document.value["providers"][runtime.id]
        if OCLocalRuntime.address(literal["settings"]["baseURL"].string ?? "") == address && !documents.contains(where: {
            $0["path"].string != file.directory + "/" + file.name && Self.configured(runtime, in: [$0])
        }) { return nil }
        guard literal == .null, !Self.configured(runtime, in: documents) else {
            throw OCError("This model app already has settings on your server. Nothing was changed.")
        }
        do {
            let saved = try await file.edit(path, value: entry, api: api, reportUnconfirmed: true)
            return (file, saved)
        } catch is OCFileSaveUnconfirmed {
            throw Self.saveUnconfirmed
        }
    }

    /// Native discovery is asynchronous, especially on a new workspace. Recheck
    /// briefly on explicit request without reloading the server or interrupting work.
    func check(runtime: OCLocalRuntime? = nil, address: String? = nil) async throws -> [OCModelOption] {
        for delay in [0, 350, 750, 1_500, 2_500] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let result = try await list(runtime: runtime, address: address)
            if !result.isEmpty { return result }
        }
        return []
    }

    /// Waits briefly for discovery to list a chosen model, such as in a
    /// workspace folder that was just created.
    func waitFor(_ model: OCModelReference, delays: [Int] = [0, 350, 750, 1_500, 2_500]) async throws -> Bool {
        for delay in delays {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            if try await list().contains(where: { $0.allows(model) }) { return true }
        }
        return false
    }
}

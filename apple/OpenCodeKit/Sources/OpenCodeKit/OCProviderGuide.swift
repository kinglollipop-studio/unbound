import Foundation

struct OCProviderGuide: Decodable, Sendable {
    enum Kind: String, Decodable, Sendable {
        case gateway, host, model, runtime, access

        var symbol: String {
            switch self {
            case .gateway: "arrow.triangle.branch"
            case .host: "server.rack"
            case .model: "cpu"
            case .runtime: "desktopcomputer"
            case .access: "person.badge.key"
            }
        }
    }

    let name: String
    let kind: Kind
    let summary: String
    let documentation: URL
    let hosts: [String]
    let access: String?

    static let catalog: [String: Self] = {
        guard let url = Bundle.module.url(forResource: "stock-provider-guides", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let guides = try? JSONDecoder().decode([String: Self].self, from: data) else { return [:] }
        return guides
    }()

    static func candidate(for entry: OCProviderEntry) -> Self? {
        guard let guide = catalog[entry.id], equals(entry.name, guide.name, id: entry.id) else { return nil }
        return guide
    }

    /// A known ID can still be redirected to a different provider. Match both the
    /// native name and an expected endpoint before showing public branding.
    func identifies(_ native: OCValue, id: String) -> Bool {
        guard native["id"].string == id, let name = native["name"].string,
              Self.equals(name, self.name, id: id) else { return false }
        return acceptsEndpoint(in: native, id: id)
    }

    func acceptsEndpoint(in native: OCValue, id: String) -> Bool {
        guard let endpoint = native["settings"].object["baseURL"] else { return true }
        guard let url = endpoint.string.flatMap({ URLComponents(string: $0) }),
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        if kind == .runtime, ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) {
            return ["http", "https"].contains(url.scheme?.lowercased() ?? "")
        }
        guard url.scheme?.lowercased() == "https" else { return false }
        if hosts.contains(host) { return true }
        switch id {
        case "amazon-bedrock": return host.hasPrefix("bedrock") && host.hasSuffix(".amazonaws.com")
        case "azure": return [".openai.azure.com", ".cognitiveservices.azure.com", ".services.ai.azure.com"]
            .contains { host.hasSuffix($0) }
        case "google-vertex": return host.hasSuffix("-aiplatform.googleapis.com")
        default: return false
        }
    }

    private static func equals(_ candidate: String, _ published: String, id: String) -> Bool {
        if candidate.caseInsensitiveCompare(published) == .orderedSame { return true }
        switch id {
        case "google": return candidate == "Gemini API key"
        case "google-ai-plan": return candidate == "Google AI Ultra plan"
        case "google-vertex": return candidate == "Google Vertex AI"
        case "lmstudio": return candidate == "LM Studio"
        case "opencode": return candidate == "OpenCode Models" || candidate == "OpenCode Zen"
        case "xai": return candidate == "xAI"
        default: return false
        }
    }

    // Exact public IDs whose openly licensed monochrome provider marks are bundled.
    // Every ID here has a provider-<id> imageset in ProviderLogos.xcassets.
    static let providerMarks: Set<String> = [
        "aihubmix", "aimlapi", "alibaba", "alibaba-cn", "alibaba-coding-plan", "alibaba-coding-plan-cn", "amd", "arcee",
        "baseten", "cerebras", "chutes", "cohere", "commandcode", "crusoe", "databricks", "deepinfra",
        "deepseek", "digitalocean", "dothoosh", "empiriolabs", "fireworks-ai", "friendli", "github-copilot", "gmicloud",
        "google-vertex", "greenpt", "groq", "hetzner", "inception", "inceptron", "inference", "infomaniak",
        "io-net", "kilo", "kong", "llmgateway", "lmstudio", "longcat", "meta", "minimax",
        "minimax-cn", "mistral", "modal", "modelscope", "moonshotai", "moonshotai-cn", "morph", "nebius",
        "nvidia", "ollama", "ollama-cloud", "openrouter", "ovhcloud", "perplexity", "perplexity-agent", "phala",
        "poe", "qiniu-ai", "reflection", "sakana", "sambanova", "scaleway", "sensenova", "siliconflow",
        "siliconflow-cn", "stepfun", "submodel", "tencent-coding-plan", "togetherai", "upstage", "venice", "vllm",
        "volcengine", "vultr", "xiaomi", "zai", "zai-coding-plan", "zenmux", "zhipuai"
    ]

    static func logo(for id: String) -> String? {
        let mark: String
        switch id {
        case "elevenlabs": return nil // The bundled symbol identifies the MCP connection, not the model provider.
        case "amazon-bedrock": mark = "aws"
        case "azure": mark = "microsoft"
        case "github-models": mark = "github"
        case "google-ai-plan", "google-vertex-anthropic": mark = "google"
        case "openai-chatgpt", "openai-codex": mark = "openai"
        case "opencode-go": mark = "opencode"
        case "xai": mark = "grok"
        case "cloudflare-ai-gateway", "cloudflare-workers-ai": mark = "cloudflare"
        default: mark = id
        }
        return ConnectionLogo.asset(for: mark) == nil ? nil : mark
    }
}

struct OCProviderModel: Identifiable, Sendable, Equatable {
    let option: OCModelOption
    let status: String?

    var id: String { option.id }
    var label: String? {
        switch status {
        case "alpha": "Alpha"
        case "beta": "Beta"
        case "deprecated": "Deprecated"
        default: nil
        }
    }

    init?(native: OCValue) {
        guard let option = OCModelOption(native: native) else { return nil }
        self.option = option
        status = native["status"].string
    }
}

struct OCProviderFacts: Sendable {
    let guide: OCProviderGuide?
    let available: Bool
    let models: [OCProviderModel]
    let address: String?
    let knownProviders: [OCProviderKeyPrefix.Known]

    func keyPrefixNote(for key: String, savedID: String) -> String? {
        OCProviderKeyPrefix.note(for: key, savedID: savedID, known: knownProviders)
    }

    /// Associate every native route using this integration, including alternate
    /// provider IDs, without reading models from similarly named providers.
    static func routes(for entry: OCProviderEntry, in providers: [OCValue]) -> [OCValue] {
        providers.filter {
            guard $0["activation"].string != "disabled" else { return false }
            if entry.integration == nil { return $0["id"].string == entry.id }
            return ($0["integrationID"].string ?? $0["id"].string) == entry.id
        }
    }

    static func models(from rows: [OCValue], routes: [OCValue]) -> [OCProviderModel] {
        let ids = Set(routes.compactMap { $0["id"].string })
        var seen = Set<String>()
        return rows.compactMap(OCProviderModel.init(native:)).filter {
            ids.contains($0.option.reference.providerID) && seen.insert($0.id).inserted
        }
    }

    static func read(api: OCAPI, directory: String, entry: OCProviderEntry) async throws -> Self {
        let query = OCAPI.location(directory)
        async let providerReply = api.get("/api/provider", query: query)
        async let modelReply = api.get("/api/model", query: query)
        async let integrationReply = api.get("/api/integration", query: query)
        let (providers, models) = try await (providerReply, modelReply)
        let integrationRows = (try? await integrationReply)?["data"].array ?? []
        guard providers["location"]["directory"].string == directory,
              models["location"]["directory"].string == directory,
              case .array(let providerRows) = providers["data"],
              case .array(let modelRows) = models["data"] else {
            throw OCError("OpenCode didn’t return a model list for this workspace.")
        }
        let routes = routes(for: entry, in: providerRows)
        var guide = OCProviderGuide.candidate(for: entry)
        var native = routes.first { $0["id"].string == entry.id }
        if native == nil, guide != nil || entry.webAddress == nil {
            // The active directory omits providers that still need a credential.
            let reply = try? await api.get("/api/provider/" + OCAPI.segment(entry.id), query: query)
            if reply?["location"]["directory"].string == directory { native = reply?["data"] }
        }
        if let candidate = guide, let native {
            let modelsUseExpectedEndpoint = modelRows
                .filter { $0["providerID"].string == entry.id && $0["enabled"].bool == true }
                .allSatisfy { candidate.acceptsEndpoint(in: $0, id: entry.id) }
            if !candidate.identifies(native, id: entry.id) || !modelsUseExpectedEndpoint { guide = nil }
        } else if guide != nil, native == nil,
                  entry.id != "claude-agent" || entry.integration?.methods.contains(where: \.isClaudeAgent) != true {
            guide = nil
        }
        let routeIDs = Set(routes.compactMap { $0["id"].string } + (native?["id"].string.map { [$0] } ?? []))
        var address = routes.compactMap { OCProviderAddress.host(in: $0.object) }.first
        if address == nil {
            address = modelRows
                .filter { routeIDs.contains($0["providerID"].string ?? "") }
                .compactMap { OCProviderAddress.host(in: $0.object) }.first
        }
        if address == nil, let native { address = OCProviderAddress.host(in: native.object) }
        let enabled = self.models(from: modelRows, routes: routes)
        let known = OCProviderKeyPrefix.knownProviders(integrations: integrationRows, providers: providerRows)
        return Self(guide: guide, available: !routes.isEmpty, models: enabled, address: address, knownProviders: known)
    }
}

import Foundation

/// A provider's web address as OpenCode's provider or model data gives it.
enum OCProviderAddress {
    static func host(from value: OCValue?) -> String? {
        guard let string = value?.string, string.utf8.count <= 2048,
              let parts = URLComponents(string: string), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let shownHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        guard let port = parts.port, !((scheme == "https" && port == 443) || (scheme == "http" && port == 80))
        else { return shownHost }
        return "\(shownHost):\(port)"
    }

    static func host(in provider: [String: OCValue]) -> String? {
        host(from: provider["settings"]?.object["baseURL"])
    }

    static func display(for id: String, in providers: [OCValue]) -> String? {
        let matches = providers.filter {
            $0["activation"].string != "disabled"
                && (($0["integrationID"].string ?? $0["id"].string) == id || $0["id"].string == id)
        }
        let ordered = matches.sorted { lhs, rhs in
            if lhs["id"].string == id && rhs["id"].string != id { return true }
            if rhs["id"].string == id && lhs["id"].string != id { return false }
            return (lhs["id"].string ?? "") < (rhs["id"].string ?? "")
        }
        for row in ordered {
            if let address = host(in: row.object) { return address }
        }
        return nil
    }
}

/// Key beginnings published by providers. A hint is shown only for a prefix listed here
/// and only when the paired OpenCode server knows that other provider.
enum OCProviderKeyPrefix {
    struct Known: Sendable, Equatable {
        let id: String
        let integrationID: String?
        let name: String
        let host: String?
    }

    private struct Rule: Sendable {
        let prefix: String
        let name: String
        let ids: Set<String>
        let hosts: Set<String>
        let names: Set<String>
    }

    // Only prefixes the providers publish themselves. Ambiguous prefixes such as "sk-" stay out.
    private static let rules: [Rule] = [
        Rule(prefix: "ou-", name: "OpenUncensored", ids: ["openuncensored"],
             hosts: ["openuncensored.com", "www.openuncensored.com", "api.openuncensored.com"], names: ["openuncensored"]),
        Rule(prefix: "sk-ant-", name: "Anthropic", ids: ["anthropic"],
             hosts: ["anthropic.com", "www.anthropic.com", "api.anthropic.com", "claude.ai"], names: ["anthropic"]),
        Rule(prefix: "sk-or-v1-", name: "OpenRouter", ids: ["openrouter"],
             hosts: ["openrouter.ai", "www.openrouter.ai"], names: ["openrouter"]),
        Rule(prefix: "sk-proj-", name: "OpenAI", ids: ["openai"],
             hosts: ["openai.com", "www.openai.com", "api.openai.com", "platform.openai.com"], names: ["openai"]),
        Rule(prefix: "sk-svcacct-", name: "OpenAI", ids: ["openai"],
             hosts: ["openai.com", "www.openai.com", "api.openai.com", "platform.openai.com"], names: ["openai"]),
        Rule(prefix: "xai-", name: "xAI", ids: ["xai"],
             hosts: ["x.ai", "www.x.ai", "api.x.ai", "console.x.ai"], names: ["xai", "x.ai"]),
        Rule(prefix: "gsk_", name: "Groq", ids: ["groq"],
             hosts: ["groq.com", "www.groq.com", "api.groq.com", "console.groq.com"], names: ["groq"]),
        Rule(prefix: "pplx-", name: "Perplexity", ids: ["perplexity"],
             hosts: ["perplexity.ai", "www.perplexity.ai", "api.perplexity.ai"], names: ["perplexity"]),
        Rule(prefix: "AIza", name: "Google", ids: ["google"],
             hosts: ["ai.google.dev", "generativelanguage.googleapis.com", "aistudio.google.com"], names: ["google"]),
    ]

    static func knownProviders(integrations: [OCValue], providers: [OCValue]) -> [Known] {
        var known: [Known] = []
        var seen = Set<String>()
        for row in integrations {
            guard let id = row["id"].string, !id.isEmpty else { continue }
            let name = OCIntegrationAuth.display(row["name"].string) ?? ""
            let key = "integration:\(id.lowercased())"
            guard seen.insert(key).inserted else { continue }
            known.append(.init(id: id, integrationID: id, name: name, host: nil))
        }
        for row in providers {
            guard let id = row["id"].string, !id.isEmpty else { continue }
            let integrationID = row["integrationID"].string
            let name = OCIntegrationAuth.display(row["name"].string) ?? ""
            let host = OCProviderAddress.host(in: row.object)
            let key = "provider:\(id.lowercased()):\(integrationID?.lowercased() ?? "")"
            guard seen.insert(key).inserted else { continue }
            known.append(.init(id: id, integrationID: integrationID, name: name, host: host))
        }
        return known
    }

    static func note(for key: String, savedID: String, known: [Known]) -> String? {
        let saved = savedID.lowercased()
        for rule in rules where key.hasPrefix(rule.prefix) {
            guard let target = known.first(where: { provider in
                let id = provider.id.lowercased()
                let integration = provider.integrationID?.lowercased()
                guard id != saved, integration != saved else { return false }
                return rule.ids.contains(id) || integration.map(rule.ids.contains) == true
                    || rule.hosts.contains(provider.host ?? "")
                    || rule.names.contains(provider.name.lowercased())
            }) else { continue }
            let reported = OCProviderName.title(target.id, reported: target.name)
            let name = reported.isEmpty || reported.lowercased() == target.id.lowercased() ? rule.name : reported
            return "Keys starting with \(rule.prefix) are for \(name)."
        }
        return nil
    }
}

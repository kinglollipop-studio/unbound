import Foundation

/// Checks and links a Claude Code subscription on the paired OpenCode host.
struct OCClaudeHostAuth: Sendable {
    let api: OCAPI
    let directory: String
    private static let providerID = "claude-agent"
    private static let packageID = "@opencode/claude-agent"

    struct Account: Equatable, Sendable {
        let email: String?
    }

    enum DefaultSignInError: LocalizedError, Equatable {
        case scoped, unconfirmed

        var errorDescription: String? {
            switch self {
            case .scoped: "This host uses specific Claude profiles. Sign in to the intended account on the host."
            case .unconfirmed: "OpenCode couldn’t confirm which Claude profile this sign-in would replace."
            }
        }
    }

    /// The native external reference has no profile field. Configured folders
    /// can rule out the default login, but aliases and usage slots cannot pick one.
    func requireDefaultSignIn() async throws {
        let entries: [OCValue]
        do { entries = try await OCGlobalConfig(api: api).entries(directory: directory) }
        catch { throw DefaultSignInError.unconfirmed }
        var claudeProviders: Set<String> = [Self.providerID]
        var claudeModels: [String: Set<String>] = [:]
        var canonicalProviders: [String: Set<String>] = [:]
        var providerProfiles: Set<String> = []
        var modelProfiles: [String: Set<String>] = [:]
        var providersWithModelAliases: Set<String> = []
        for entry in entries where entry["type"].string != "directory" {
            guard entry["type"].string == "document", case .object = entry["info"] else {
                throw DefaultSignInError.unconfirmed
            }
            let info = entry["info"]
            if info["plugins"].array.contains(where: { $0["options"]["claudeAccounts"] != .null }) {
                throw DefaultSignInError.scoped
            }
            for (id, provider) in info["providers"].object {
                if let canonical = provider["canonical"].string { canonicalProviders[id, default: []].insert(canonical) }
                if Self.isClaudePackage(provider["package"]) { claudeProviders.insert(id) }
                if provider["settings"]["configDir"] != .null { providerProfiles.insert(id) }
                for (modelID, model) in provider["models"].object {
                    if Self.isClaudePackage(model["package"]) { claudeModels[id, default: []].insert(modelID) }
                    if Self.hasProfile(model) { modelProfiles[id, default: []].insert(modelID) }
                    if let baseID = model["modelID"].string, baseID != modelID { providersWithModelAliases.insert(id) }
                }
            }
        }

        // Provider aliases, model packages and profile settings can be in different files.
        // This only identifies where a default sign-in is unsafe, not which folder to use.
        func providerLineage(_ providerID: String) -> Set<String> {
            var pending = [providerID]
            var visited: Set<String> = []
            while let id = pending.popLast() {
                guard visited.insert(id).inserted else { continue }
                pending.append(contentsOf: canonicalProviders[id] ?? [])
            }
            return visited
        }

        func usesClaude(_ lineage: Set<String>, modelID: String? = nil) -> Bool {
            lineage.contains { id in
                if claudeProviders.contains(id) { return true }
                guard let models = claudeModels[id] else { return false }
                return modelID.map(models.contains) ?? !models.isEmpty
            }
        }

        for id in providerProfiles.union(modelProfiles.keys).union(canonicalProviders.keys) {
            let lineage = providerLineage(id)
            guard usesClaude(lineage) else { continue }
            if !lineage.isDisjoint(with: providerProfiles) { throw DefaultSignInError.scoped }
            let pinnedModels = lineage.flatMap { modelProfiles[$0] ?? [] }
            // An alias can inherit a profile under a different model name.
            if !pinnedModels.isEmpty, lineage.count > 1 || !lineage.isDisjoint(with: providersWithModelAliases) {
                throw DefaultSignInError.scoped
            }
            if pinnedModels.contains(where: { usesClaude(lineage, modelID: $0) }) {
                throw DefaultSignInError.scoped
            }
        }
        // A provider extension can add routes that are not present in the config documents.
        let catalog: OCValue
        do { catalog = try await api.get("/api/model", query: OCAPI.location(directory)) }
        catch { throw DefaultSignInError.unconfirmed }
        guard catalog["location"]["directory"].string == directory,
              case .array(let models) = catalog["data"] else { throw DefaultSignInError.unconfirmed }
        if models.contains(where: { model in
            guard Self.hasProfile(model) else { return false }
            if Self.isClaudePackage(model["package"]) { return true }
            return model["providerID"].string.map { usesClaude(providerLineage($0), modelID: model["id"].string) } == true
        }) { throw DefaultSignInError.scoped }
    }

    private static func isClaudePackage(_ value: OCValue) -> Bool {
        value.string == packageID || value.string == "aisdk:" + packageID
    }

    private static func hasProfile(_ model: OCValue) -> Bool {
        model["settings"]["configDir"] != .null
            || model["variants"].array.contains(where: { $0["settings"]["configDir"] != .null })
    }

    enum StatusError: LocalizedError, Equatable {
        case missingExecutable, unexpectedStatus, notSubscription

        var errorDescription: String? {
            switch self {
            case .missingExecutable: "Claude Code couldn’t be found on this OpenCode host."
            case .unexpectedStatus: "Claude Code didn’t report a usable sign-in status on this OpenCode host."
            case .notSubscription: "Claude Code is using a different sign-in method, not a Claude subscription."
            }
        }
    }

    private struct Status: Decodable {
        let loggedIn: Bool
        let authMethod: String
        let email: String?
    }

    /// Shared with the login terminal. Leave HOME and CLAUDE_CONFIG_DIR as the host supplied them.
    static let executablePrelude = #"""
    claude="${OPENCODE_CLAUDE_PATH:-$(command -v claude 2>/dev/null || :)}"
    [ -f "$claude" ] && [ -x "$claude" ] || exit 127
    """#

    func status() async throws -> Account? {
        let script = Self.executablePrelude + "\n" + #"exec "$claude" auth status 2>/dev/null"#
        // A server's configured shell need not understand POSIX syntax.
        let command = "/bin/sh -c " + OCServerCommand.quote(script)
        let result = try await OCServerCommand(api: api, directory: directory)
            .run(command, timeout: .seconds(20), keepsOutput: false)
        if result.exit == 127 { throw StatusError.missingExecutable }
        guard let status = try? JSONDecoder().decode(Status.self, from: Data(result.output.utf8)) else {
            throw StatusError.unexpectedStatus
        }
        if result.exit == 1, !status.loggedIn, status.authMethod == "none" { return nil }
        guard result.exit == 0, status.loggedIn, status.authMethod != "none", !status.authMethod.isEmpty else {
            throw StatusError.unexpectedStatus
        }
        guard status.authMethod == "claude.ai" else { throw StatusError.notSubscription }
        return Account(email: Self.displayableEmail(status.email))
    }

    private static func displayableEmail(_ value: String?) -> String? {
        guard let value, value.utf8.count <= 254,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let email = value.trimmingCharacters(in: .whitespaces)
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
              !parts[1].hasPrefix("."), !parts[1].hasSuffix("."), !email.contains(where: \.isWhitespace) else { return nil }
        return email
    }

    /// Call only after `status()` verifies the host subscription.
    func ensureExternalLink() async throws -> OCIntegration {
        let auth = OCIntegrationAuth(api: api, directory: directory)
        let before = try await auth.integration("claude-agent")
        guard !before.isMCP, before.methods.contains(where: \.isClaudeAgent) else {
            throw OCError("This OpenCode host doesn’t offer the Claude Agent sign-in method.")
        }
        if Self.hasLink(before) { return before }

        // The stable native ID handles races and lost responses. An existing
        // selected credential, including a key, keeps its place on the server.
        do {
            try await api.send("POST", "/api/credential", body: [
                "id": "cred_unbound_claude_host",
                "integrationID": "claude-agent",
                "label": "Claude Agent",
                "activate": false,
                "value": ["type": "external", "methodID": "claude-login"],
            ])
        } catch {
            try Task.checkCancellation()
            // The write might already have succeeded, including on another device.
            if let current = try? await auth.integration("claude-agent"), Self.hasLink(current) { return current }
            try Task.checkCancellation()
            throw error
        }

        let current = try await auth.integration("claude-agent")
        guard Self.hasLink(current) else { throw OCError("OpenCode didn’t confirm the Claude Agent connection.") }
        return current
    }

    private static func hasLink(_ integration: OCIntegration) -> Bool {
        integration.connections.contains { $0.kind == "external" }
    }
}

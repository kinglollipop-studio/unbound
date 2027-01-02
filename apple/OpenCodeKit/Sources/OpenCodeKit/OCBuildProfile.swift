import CryptoKit
import Foundation

/// Settings for this executable, not the Swift package or its containing app.
/// A release may give the app and its extensions the same storage namespace.
struct OCBuildProfile: Sendable {
    static let current = Self(info: Bundle.main.infoDictionary ?? [:], bundleIdentifier: Bundle.main.bundleIdentifier)

    private let storageNamespace: String
    let isPortable: Bool
    let usesIsolatedMacStorage: Bool
    let allowsMacChromeBridge: Bool
    let pushTopic: String?
    let macToolsAgentPlist: String?
    let macToolsStoragePath: String?
    let publicRepoURL: URL?
    let recap: Recap?
    let recapDocumentationURL: URL?
    let customTheme: CustomTheme?

    struct Recap: Sendable {
        let address: String
        let documentation: URL?
    }

    struct CustomTheme: Sendable {
        let storageAlias: String
        let title: String
    }

    var storageDirectory: String {
        #if os(macOS)
        if usesIsolatedMacStorage {
            // Keep Darwin's short AF_UNIX paths usable under a long user home.
            let digest = SHA256.hash(data: Data(storageNamespace.lowercased().utf8)).prefix(5)
            return "UB-" + digest.map { String(format: "%02x", $0) }.joined()
        }
        guard isPortable else { return "Unbound" }
        let safe = String(storageNamespace.map { character -> Character in
            guard let ascii = character.asciiValue,
                  (48...57).contains(ascii) || (65...90).contains(ascii) || (97...122).contains(ascii)
                  || ascii == 45 || ascii == 46 else {
                return "-"
            }
            return character
        })
        return "Unbound-" + (safe.isEmpty ? "portable" : safe)
        #else
        return "Unbound"
        #endif
    }

    var sharedCopyPrefix: String {
        #if os(macOS)
        // Do not nest under "unbound-share-": existing builds would sweep it.
        if usesIsolatedMacStorage { return "unbound-" + storageNamespace.lowercased() + "-share-" }
        #endif
        return "unbound-share-"
    }

    var pairingURLScheme: String {
        #if os(macOS)
        if usesIsolatedMacStorage { return "unbound-" + storageNamespace.lowercased() }
        #endif
        return "unbound"
    }

    #if os(macOS)
    func macOpenCodeRoot(under home: URL) -> URL {
        home.appending(path: "Library/Application Support/\(storageDirectory)/Personal Hub", directoryHint: .isDirectory)
    }

    func macOpenCodeHome(under home: URL) -> URL {
        if isPortable || usesIsolatedMacStorage {
            return macOpenCodeRoot(under: home).appending(path: "state/opencode/home", directoryHint: .isDirectory)
        }
        return home
    }
    #endif

    var pairingKeychainService: String { storageNamespace + ".stock-opencode" }
    var selectedServerKeychainService: String { pairingKeychainService + ".selected" }
    var pushKeychainService: String { pairingKeychainService + ".push" }
    var watchKeychainService: String { storageNamespace + ".watch" }

    func queueLabel(_ name: String) -> String { storageNamespace + "." + name }

    func publicRepoFileURL(_ path: String) -> URL? {
        guard let publicRepoURL else { return nil }
        return Self.publicRepoFileURL(path, base: publicRepoURL)
    }

    /// A raw file or folder URL at one commit of the public GitHub repository.
    func publicRepoRawURL(_ path: String, revision: String) -> URL? {
        guard let publicRepoURL, publicRepoURL.host()?.lowercased() == "github.com" else { return nil }
        let repo = publicRepoURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relative = String(path.drop(while: { $0 == "/" }))
        guard !repo.isEmpty, !relative.isEmpty,
              !repo.contains(where: \.isWhitespace), !relative.contains(where: \.isWhitespace),
              revision.count >= 7, revision.count <= 40, revision.allSatisfy(\.isHexDigit) else { return nil }
        return URL(string: "https://raw.githubusercontent.com/\(repo)/\(revision)/\(relative)")
    }

    /// True when a URL is a commit-pinned file or folder under one skill path in our public repository.
    func ownsPinnedSkillSource(_ url: URL, path: String) -> Bool {
        guard let publicRepoURL, publicRepoURL.host()?.lowercased() == "github.com",
              url.scheme?.lowercased() == "https", url.host()?.lowercased() == "raw.githubusercontent.com",
              url.fragment == nil else { return false }
        let repoParts = publicRepoURL.path.split(separator: "/").map(String.init)
        let pathParts = String(path.drop(while: { $0 == "/" })).split(separator: "/").map(String.init)
        let parts = url.path.split(separator: "/").map(String.init)
        guard !repoParts.isEmpty, !pathParts.isEmpty,
              parts.count == repoParts.count + 1 + pathParts.count,
              Array(parts.prefix(repoParts.count)) == repoParts,
              Array(parts.suffix(pathParts.count)) == pathParts else { return false }
        let revision = parts[repoParts.count]
        return revision.count >= 7 && revision.count <= 40 && revision.allSatisfy(\.isHexDigit)
    }

    var issuesURL: URL? {
        guard let publicRepoURL else { return nil }
        return URL(string: publicRepoURL.absoluteString + "/issues")
    }

    var updateFeedURL: URL? {
        guard let publicRepoURL else { return nil }
        return URL(string: publicRepoURL.absoluteString + "/releases/latest/download/appcast.xml")
    }

    private static func publicRepoFileURL(_ path: String, base: URL) -> URL? {
        let relative = String(path.drop(while: { $0 == "/" }))
        guard !relative.isEmpty, !relative.contains(where: \.isWhitespace) else { return nil }
        return URL(string: base.absoluteString + "/blob/main/" + relative)
    }

    init(info: [String: Any], bundleIdentifier: String?) {
        isPortable = (info["UnboundPortableBuild"] as? Bool) == true
        usesIsolatedMacStorage = (info["UnboundIsolatedMacStorage"] as? Bool) == true
        allowsMacChromeBridge = !isPortable && (info["UnboundDisableMacChromeBridge"] as? Bool) != true
        func text(_ key: String) -> String? {
            guard let value = info[key] as? String, !value.isEmpty,
                  value == value.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.contains("$("), !value.contains("${") else { return nil }
            return value
        }
        func identifier(_ key: String) -> String? {
            guard let value = text(key), value.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46
            }) else { return nil }
            return value
        }
        storageNamespace = identifier("UnboundStorageNamespace")
            ?? "unbound.client." + (bundleIdentifier ?? "unbundled")
        let topic = identifier("UnboundPushTopic")
        // An APNs token belongs to this executable. The topic cannot select another one.
        pushTopic = topic == bundleIdentifier ? topic : nil

        let agent = identifier("UnboundMacToolsAgentPlist")
        let path = text("UnboundMacToolsStoragePath")
        if let agent, agent.hasSuffix(".plist"), let path, !path.contains("\u{0}"),
           path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) {
            macToolsAgentPlist = agent
            macToolsStoragePath = path
        } else {
            macToolsAgentPlist = nil
            macToolsStoragePath = nil
        }

        func https(_ value: String) -> URLComponents? {
            guard let url = URLComponents(string: value), url.scheme == "https",
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
            return url
        }
        func repository(_ value: String) -> URL? {
            guard !value.contains(where: \.isWhitespace),
                  var components = URLComponents(string: value),
                  components.scheme?.lowercased() == "https",
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil,
                  components.query == nil, components.fragment == nil else { return nil }
            var path = components.path
            while path.hasSuffix("/") { path.removeLast() }
            components.path = path
            return components.url
        }
        let repositoryURL = text("UnboundPublicRepoURL").flatMap(repository)
        publicRepoURL = repositoryURL
        let documentation = text("UnboundRecapDocumentationURL").flatMap(https)?.url
            ?? repositoryURL.flatMap { Self.publicRepoFileURL("docs/recap.md", base: $0) }
        recapDocumentationURL = documentation
        if let address = text("UnboundRecapMCPAddress"), let endpoint = https(address), endpoint.fragment == nil,
           let docs = documentation {
            recap = Recap(address: address, documentation: docs)
        } else {
            recap = nil
        }

        if let alias = identifier("UnboundCustomThemeStorageAlias"), alias != "unbound", alias != "classic",
           let title = text("UnboundCustomThemeTitle") {
            customTheme = CustomTheme(storageAlias: alias, title: title)
        } else {
            customTheme = nil
        }
    }
}

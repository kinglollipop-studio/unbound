import Foundation

/// The stock OpenCode reader URL, not a project file path or an arbitrary artifact ID in prose.
enum OCArtifactViewLink {
    static let scheme = "unbound-artifact"

    static func mockupReviewReader(in text: String) -> (words: String, url: URL, artifact: String)? {
        guard let marker = text.range(of: "\n\nOpen mockup: ", options: .backwards),
              let relative = URL(string: String(text[marker.upperBound...])),
              let artifact = publication(inPath: relative.relativeString),
              let url = transcriptURL(for: relative) else { return nil }
        return (String(text[..<marker.lowerBound]), url, artifact)
    }

    /// SwiftUI needs an absolute URL to dispatch a root-relative reader link.
    static func transcriptURL(for link: URL) -> URL? {
        guard link.scheme == nil, publication(inPath: link.relativeString) != nil else { return nil }
        return URL(string: scheme + "://open" + link.relativeString)
    }

    static func publication(inPath path: String) -> String? {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 7, path.hasPrefix("/api/experimental/artifacts/"),
              components[5] == "view", components[6].isEmpty else { return nil }
        let id = components[4]
        guard id.hasPrefix("art_"), id.count > 4,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return String(id)
    }

    static func publication(_ link: URL, on server: URL) -> String? {
        guard let address = URLComponents(string: link.relativeString),
              address.percentEncodedQuery == nil, address.percentEncodedFragment == nil,
              address.user == nil, address.password == nil else { return nil }
        if address.scheme == scheme {
            guard address.host == "open", address.port == nil else { return nil }
        } else if let scheme = address.scheme {
            guard let host = address.host, !host.isEmpty, ["http", "https"].contains(scheme.lowercased()) else { return nil }
            let defaultPort = scheme.lowercased() == "https" ? 443 : 80
            guard scheme.lowercased() == server.scheme?.lowercased(),
                  host.lowercased() == URLComponents(url: server, resolvingAgainstBaseURL: false)?.host?.lowercased(),
                  (address.port ?? defaultPort) == (server.port ?? defaultPort) else { return nil }
        } else {
            guard address.host == nil, address.port == nil else { return nil }
        }
        return publication(inPath: address.percentEncodedPath)
    }
}

import Foundation

/// What the owner's Watch needs to reach OpenCode by itself: an address that works
/// anywhere, and a sign-in that OpenCode can take back without signing out the iPhone.
struct OCWatchLink: Codable, Equatable, Sendable {
    let address: URL
    let token: String
    /// What the server calls itself.
    let name: String

    func api() throws -> OCAPI { try OCAPI(baseURL: address, token: token) }

    /// A server address on the internet. The sign-in goes there, so it takes nothing but OpenTunnel's own names.
    static func address(_ text: String?) -> URL? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), let url = URL(string: text),
              url.scheme == "https", OCAPI.valid(url), url.host()?.hasSuffix(".opentunnel.xyz") == true else { return nil }
        return url
    }
}

/// The iPhone's answer when the Watch asks to be linked.
struct OCWatchReply: Codable, Sendable {
    var link: OCWatchLink?
    var problem: String?
}

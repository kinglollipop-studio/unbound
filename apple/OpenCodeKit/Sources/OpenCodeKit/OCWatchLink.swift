import Foundation

/// What the owner's Watch needs to reach OpenCode by itself: an address that works
/// anywhere, and a sign-in that OpenCode can take back without signing out the iPhone.
struct OCWatchLink: Codable, Equatable, Sendable {
    let address: URL
    let token: String
    /// What the server calls itself.
    let name: String
    /// The iPhone's paired server origin, when it differs from the Watch's address
    /// (a private Tailscale origin beside an OpenTunnel address).
    let origin: String?

    init(address: URL, token: String, name: String, origin: String? = nil) {
        self.address = address
        self.token = token
        self.name = name
        self.origin = origin
    }

    func api() throws -> OCAPI { try OCAPI(baseURL: address, token: token) }

    /// Loopback HTTP reaches the local stock fixture only in a simulator debug build.
    #if targetEnvironment(simulator) && DEBUG
    private static let allowsLocalTestServer = true
    #else
    private static let allowsLocalTestServer = false
    #endif

    /// A server address on the internet. The sign-in goes there, so it takes nothing but OpenTunnel's own names.
    static func address(_ text: String?) -> URL? {
        address(text, allowingLocalTestServer: allowsLocalTestServer)
    }

    static func address(_ text: String?, allowingLocalTestServer: Bool) -> URL? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), let url = URL(string: text),
              OCAPI.valid(url) else { return nil }
        if url.scheme == "https", url.host()?.hasSuffix(".opentunnel.xyz") == true { return url }
        if allowingLocalTestServer, url.scheme == "http",
           ["127.0.0.1", "::1", "[::1]", "localhost"].contains(url.host() ?? "") { return url }
        return nil
    }
}

/// The iPhone's current server, handed over WatchConnectivity so that a link saved before
/// origins were carried learns its own without linking again.
struct OCWatchOriginHandoff: Codable, Equatable, Sendable {
    static let contextKey = "unboundWatchOrigin"
    let address: String
    let origin: String
}

extension OCWatchLink {
    /// Takes the iPhone's paired origin only for the same server address, so a switched
    /// iPhone server can never vouch for this Watch's link to another server.
    func adopting(_ handoff: OCWatchOriginHandoff) -> OCWatchLink? {
        guard !handoff.origin.isEmpty, origin != handoff.origin, isAddress(handoff.address) else { return nil }
        return OCWatchLink(address: address, token: token, name: name, origin: handoff.origin)
    }

    /// Which server an alert names. This only explains a request the Watch's own server doesn't
    /// have; it never keeps the Watch from asking that server first.
    func server(for target: OCApprovalTarget, handoff: OCWatchOriginHandoff? = nil) -> OCApprovalServer {
        guard let carried = target.origin, carried != origin,
              carried != (try? OCApprovalTarget.serverOrigin(of: address)) else { return .here }
        // The iPhone uses the alert's server now, and this Watch is linked elsewhere.
        if let handoff, handoff.origin == carried, !isAddress(handoff.address) { return .other(carried) }
        return origin == nil ? .unknown : .other(carried)
    }

    private func isAddress(_ other: String) -> Bool {
        guard let other = URL(string: other) else { return false }
        return address.scheme == other.scheme && address.port == other.port
            && address.host()?.lowercased() == other.host()?.lowercased()
    }
}

/// The iPhone's answer when the Watch asks to be linked.
struct OCWatchReply: Codable, Sendable {
    var link: OCWatchLink?
    var problem: String?
}

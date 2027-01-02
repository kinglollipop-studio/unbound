import Foundation

/// The saved connection an alert's answer goes through. The push key an alert was sent to names its
/// server, and this device's pairing with that server is in Keychain. So an answer needs no window, and
/// it can't reach a server that didn't send the alert.
@MainActor
enum OCApprovalConnection {
    /// Nil when this device can't tell which server sent the alert, or isn't paired with it anymore.
    /// Throws while the saved pairing can't be read yet, such as just before the device unlocks.
    static func saved(
        for envelope: OCPushEnvelope?,
        owner: (String) throws -> String? = { try OCPushKeychain().enrolledOrigin(deviceID: $0) },
        servers: [URL] = OCServerSelection.savedServers(),
        token: (URL) throws -> String? = { try OCKeychain.load($0) },
        transport: URLSession? = nil
    ) throws -> OCAPI? {
        guard let envelope else { return nil }
        let named: String?
        // The push keys become readable with the first unlock after a restart.
        do { named = try owner(envelope.deviceID) } catch { throw OCKeychain.Locked() }
        guard let origin = named else { return nil }
        for server in servers where (try? OCPushClient.origin(of: server)) == origin {
            if let token = try token(server) {
                return try OCAPI(baseURL: server, token: token, transport: transport)
            }
        }
        return nil
    }
}

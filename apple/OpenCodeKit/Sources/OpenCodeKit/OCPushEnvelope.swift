import Foundation

/// OpenCode's encrypted box, as the Apple delivery relay places it in a notification.
struct OCPushEnvelope: Sendable {
    let deviceID: String
    let box: String

    init?(userInfo: [AnyHashable: Any]) {
        guard let payload = userInfo["oc"] as? [String: String],
              let id = payload["deviceID"], !id.isEmpty, id.utf8.count <= 128,
              let box = payload["box"], !box.isEmpty, box.utf8.count <= 4096 else { return nil }
        deviceID = id
        self.box = box
    }

    func open(identity: OCPushIdentity) -> OCPushMessage? {
        guard identity.id == deviceID, let key = identity.serverPublicKey else { return nil }
        return try? OCPushMessage.open(box: box, identity: identity, serverKey: key)
    }
}

/// Selects a retired registration's alerts without needing their retired key.
struct OCPushAlertRemoval {
    let deviceID: String
    let through: Date

    func includes(_ envelope: OCPushEnvelope, deliveredAt: Date) -> Bool {
        envelope.deviceID == deviceID && deliveredAt <= through
    }
}

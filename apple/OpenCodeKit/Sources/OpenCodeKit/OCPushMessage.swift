import CryptoKit
import Foundation

struct OCPushMessage: Sendable, Equatable {
    let version: Int
    let type: String
    let id: String?
    let sessionID: String?
    let directory: String?
    let time: Date?
    let ids: [String]
    let title: String?
    let body: String?
    let attention: Bool
    let data: OCValue

    static func open(box: String, identity: OCPushIdentity, serverKey: Data) throws -> Self {
        // OpenCode limits plaintext to 2,600 bytes; the combined box adds a 12-byte nonce and a 16-byte tag.
        guard box.utf8.count <= 3504, let combined = Data(base64Encoded: box),
              combined.base64EncodedString() == box else {
            throw OCError("This notification is invalid.")
        }
        let value: OCValue
        do {
            let server = try P256.KeyAgreement.PublicKey(x963Representation: serverKey)
            let secret = try identity.privateKey().sharedSecretFromKeyAgreement(with: server)
            let context = "OpenCode mobile notifications v2"
            let key = secret.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: Data(identity.id.utf8), sharedInfo: Data(context.utf8), outputByteCount: 32)
            let plaintext = try AES.GCM.open(
                AES.GCM.SealedBox(combined: combined), using: key, authenticating: Data((context + ":" + identity.id).utf8))
            value = try JSONDecoder().decode(OCValue.self, from: plaintext)
        } catch {
            throw OCError("Couldn’t open this notification on this device.")
        }
        guard let version = value["v"].int, let type = value["type"].string else {
            throw OCError("This notification is invalid.")
        }
        return Self(
            version: version, type: type, id: value["id"].string, sessionID: value["sessionID"].string,
            directory: value["directory"].string,
            time: value["time"].int.flatMap { $0 >= 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil },
            ids: value["ids"].array.compactMap(\.string),
            title: value["title"].string, body: value["body"].string, attention: value["attention"].bool ?? false,
            data: value["data"])
    }

    /// A finished reply or a plugin reply for this chat, which opening the chat clears from Notification Center.
    func clearsWhenChatOpens(_ chat: String) -> Bool {
        version == 1 && sessionID == chat && (type == "turn" || (type == "plugin" && id == chat))
    }
}

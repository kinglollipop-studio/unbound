import CryptoKit
import Foundation

/// A password on its way to one window on a Mac. The app seals it for a key that Unbound's background part there made for
/// that window alone, so the server in between passes on something it can't read. Both sides share this file.
enum OCMacPasswordSeal {
    struct Damaged: Error {}

    private static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
    /// Every sealed password has the same length, so its own length doesn't show.
    private static let room = 1024

    /// What the owner read on the card. If it isn't what the Mac read in the window, the seal doesn't open.
    private static func info(app: String, text: String) -> Data {
        Data(["unbound-mac-password-v1", app, text].map { "\($0.utf8.count):\($0)" }.joined().utf8)
    }

    static func seal(_ value: String, key: String, app: String, text: String) throws -> String {
        var bytes = Data(value.utf8)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        guard !bytes.isEmpty, bytes.count <= room, !bytes.contains(0), let key = Data(base64Encoded: key) else { throw Damaged() }
        bytes.append(Data(count: room - bytes.count))
        var sender = try HPKE.Sender(recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: key),
                                     ciphersuite: suite, info: info(app: app, text: text))
        return (sender.encapsulatedKey + (try sender.seal(bytes))).base64EncodedString()
    }

    static func open(_ sealed: String, key: Curve25519.KeyAgreement.PrivateKey, app: String, text: String) throws -> String {
        guard let data = Data(base64Encoded: sealed), data.count > 32 else { throw Damaged() }
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: suite, info: info(app: app, text: text),
                                           encapsulatedKey: data.prefix(32))
        var bytes = try recipient.open(data.dropFirst(32))
        defer { bytes.resetBytes(in: bytes.startIndex..<bytes.endIndex) }
        guard bytes.count == room, let value = String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8), !value.isEmpty else { throw Damaged() }
        return value
    }
}

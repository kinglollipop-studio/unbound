import Foundation
import Security
import WatchConnectivity

enum WatchKeychain {
    private static var item: [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: OCBuildProfile.current.watchKeychainService,
        kSecAttrAccount as String: "link",
        kSecAttrSynchronizable as String: false,
    ] }

    static func load() -> OCWatchLink? {
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(OCWatchLink.self, from: data)
    }

    static func save(_ link: OCWatchLink) throws {
        let data = try JSONEncoder().encode(link)
        // Change a saved link in place. Removing it first could leave this Watch without one.
        if SecItemUpdate(item as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return }
        var values = item
        values[kSecValueData as String] = data
        // A call goes on with the wrist down, when the Watch can lock.
        values[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(values as CFDictionary, nil) == errSecSuccess else {
            throw OCError("Couldn’t save the connection on this Watch.")
        }
    }

    static func remove() { SecItemDelete(item as CFDictionary) }
}

/// Asks Unbound on the iPhone for the Watch's own connection. Needed once.
@MainActor
final class WatchPhone: NSObject, WCSessionDelegate {
    static let shared = WatchPhone()
    private var activating: [CheckedContinuation<Void, Never>] = []
    private var onHandoff: (@MainActor (OCWatchOriginHandoff) -> Void)?

    /// Connects to the iPhone at launch, so an older link receives the origin it was saved without.
    func start(onHandoff: @escaping @MainActor (OCWatchOriginHandoff) -> Void) {
        self.onHandoff = onHandoff
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func askForLink() async throws -> OCWatchLink {
        let session = WCSession.default
        if session.activationState != .activated {
            await withCheckedContinuation { continuation in
                activating.append(continuation)
                session.activate()
            }
        }
        guard session.isCompanionAppInstalled else { throw OCError("Install Unbound on your iPhone first.") }
        let data = try await Self.ask()
        let reply = try JSONDecoder().decode(OCWatchReply.self, from: data)
        guard let link = reply.link else { throw OCError(reply.problem ?? "Your iPhone couldn’t connect this Watch.") }
        return link
    }

    private nonisolated static func ask() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            WCSession.default.sendMessageData(Data("link".utf8), replyHandler: { continuation.resume(returning: $0) }, errorHandler: { _ in
                continuation.resume(throwing: OCError("Bring your iPhone near and unlock it, then try again."))
            })
        }
    }

    private nonisolated func receive(_ context: [String: Any], activated: Bool = false) {
        let handoff = (context[OCWatchOriginHandoff.contextKey] as? Data)
            .flatMap { try? JSONDecoder().decode(OCWatchOriginHandoff.self, from: $0) }
        Task { @MainActor in
            if activated {
                for waiting in activating { waiting.resume() }
                activating = []
            }
            if let handoff { onHandoff?(handoff) }
        }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: (any Error)?) {
        receive(session.receivedApplicationContext, activated: true)
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        receive(applicationContext)
    }
}

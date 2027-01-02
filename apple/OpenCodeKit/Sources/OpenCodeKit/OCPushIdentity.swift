import CryptoKit
import Foundation
import Security

struct OCPushIdentity: Codable, Sendable {
    let id: String
    private let privateKeyBytes: Data
    var serverPublicKey: Data?

    init() {
        id = UUID().uuidString.lowercased()
        privateKeyBytes = P256.KeyAgreement.PrivateKey(compactRepresentable: false).rawRepresentation
    }

    func privateKey() throws -> P256.KeyAgreement.PrivateKey {
        try P256.KeyAgreement.PrivateKey(rawRepresentation: privateKeyBytes)
    }
}

protocol OCPushIdentityStore: Sendable {
    func load(_ origin: String) throws -> OCPushIdentity?
    func save(_ identity: OCPushIdentity, for origin: String) throws
}

protocol OCPushLocalRegistrationLookup: Sendable {
    func localRegistrationIDs(matching candidates: Set<String>) throws -> Set<String>
}

struct OCPushKeychain: OCPushIdentityStore, OCPushLocalRegistrationLookup {
    private let service = OCBuildProfile.current.pushKeychainService

    private func query(_ origin: String? = nil) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        if let origin { attributes[kSecAttrAccount as String] = origin }
        #if os(macOS)
        attributes[kSecUseDataProtectionKeychain as String] = true
        #endif
        return attributes
    }

    func load(_ origin: String) throws -> OCPushIdentity? {
        try load(matching: query(origin))
    }

    private func load(matching query: [String: Any]) throws -> OCPushIdentity? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = result as? Data,
              let identity = try? JSONDecoder().decode(OCPushIdentity.self, from: bytes),
              UUID(uuidString: identity.id)?.uuidString.lowercased() == identity.id else {
            throw OCError("Couldn’t read this device’s notification identity from Keychain.")
        }
        return identity
    }

    func localRegistrationIDs(matching candidates: Set<String>) throws -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        // An alias (including loopback HTTP) can serve the same list as a saved HTTPS
        // origin. Match against the UUID attributes only; don't load another origin's keys.
        var attributes = query()
        attributes[kSecReturnAttributes as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        let failure = OCError("Couldn’t verify this device’s notification registrations.")
        guard status == errSecSuccess, let records = result as? [[String: Any]] else { throw failure }
        var matches: Set<String> = []
        for record in records {
            guard let bytes = record[kSecAttrGeneric as String] as? Data, let id = String(data: bytes, encoding: .utf8),
                  UUID(uuidString: id)?.uuidString.lowercased() == id else { throw failure }
            if candidates.contains(id) { matches.insert(id) }
        }
        return matches
    }

    /// A push can arrive before the paired workspace loads, and the notification
    /// extension never loads one. Select its exact device UUID within the push
    /// service before requesting any key material.
    func loadEnrolled(deviceID: String) throws -> OCPushIdentity? {
        guard let identity = try loadLocalIdentity(deviceID: deviceID), identity.serverPublicKey != nil else { return nil }
        return identity
    }

    /// Includes registrations whose notifications were removed or whose server was forgotten.
    func loadLocalIdentity(deviceID: String) throws -> OCPushIdentity? {
        guard let origin = try enrolledOrigin(deviceID: deviceID) else { return nil }
        var exact = query(origin)
        exact[kSecAttrGeneric as String] = Data(deviceID.utf8)
        guard let identity = try load(matching: exact), identity.id == deviceID else { return nil }
        return identity
    }

    /// The server a notification belongs to, which may not be the one in view.
    func enrolledOrigin(deviceID: String) throws -> String? {
        guard UUID(uuidString: deviceID)?.uuidString.lowercased() == deviceID else { return nil }
        var attributes = query()
        attributes[kSecAttrGeneric as String] = Data(deviceID.utf8)
        // Keychain Services supports returning password data for an individual match.
        attributes[kSecReturnAttributes as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let records = result as? [[String: Any]], records.count == 1,
              let origin = records.first?[kSecAttrAccount as String] as? String else {
            throw OCError("Couldn’t read this device’s notification identity from Keychain.")
        }
        return origin
    }

    /// Notifications from a forgotten server keep only the relay's generic text.
    @discardableResult
    func forget(_ origin: String) throws -> String? {
        guard var identity = try load(origin) else { return nil }
        identity.serverPublicKey = nil
        try save(identity, for: origin)
        return identity.id
    }

    func save(_ identity: OCPushIdentity, for origin: String) throws {
        let attributes = query(origin)
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(identity),
            kSecAttrGeneric as String: Data(identity.id.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updated = SecItemUpdate(attributes as CFDictionary, values as CFDictionary)
        let status = updated == errSecItemNotFound
            ? SecItemAdd(attributes.merging(values, uniquingKeysWith: { _, value in value }) as CFDictionary, nil)
            : updated
        guard status == errSecSuccess else {
            throw OCError("Couldn’t save this device’s notification identity in Keychain.")
        }
    }
}

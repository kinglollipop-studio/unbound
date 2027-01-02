import CryptoKit
import Foundation
import Observation
import Security

/// Only the server origin and the last selection are preferences. Bearer
/// material from OpenCode is kept in this device's Keychain.
struct OCPairing: Equatable, Sendable {
    let server: URL
    let code: String

    init(link: String) throws {
        let invalid = OCError("Use the single-use pairing link from the OpenCode server.")
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = URLComponents(string: text), url.query == nil, url.user == nil, url.password == nil else { throw invalid }
        let code: String
        if url.path.hasPrefix("/auth/connect/"), url.fragment == nil {
            code = String(url.path.dropFirst("/auth/connect/".count))
        } else if ["", "/"].contains(url.path), let fragment = url.fragment, fragment.hasPrefix("pair=") {
            code = String(fragment.dropFirst(5))
        } else { throw invalid }
        url.path = ""
        url.fragment = nil
        guard let server = url.url, OCAPI.valid(server), !code.isEmpty, code.utf8.count <= 128,
              code.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 })
        else { throw invalid }
        self.server = server
        self.code = code
    }

    /// Hand the existing, short-lived OpenCode invitation to the other copy of
    /// Unbound. The recipient reviews the origin before the code is redeemed.
    var appLink: URL? {
        var url = URLComponents()
        url.scheme = "unbound"
        url.host = "pair"
        url.fragment = server.appending(path:"auth/connect").appending(component:code).absoluteString
        return url.url
    }

    /// What the owner pastes can be the server's own link or the one another copy of Unbound shared.
    static func pasted(_ text: String) throws -> Self {
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: link) {
            if let pairing = invitationLink(from: url) { return pairing }
            if let pairing = invitationLink(from: url, scheme: OCBuildProfile.current.pairingURLScheme) { return pairing }
        }
        return try Self(link: link)
    }

    static func invitationLink(from url: URL, scheme: String = "unbound") -> Self? {
        guard url.scheme?.lowercased() == scheme, url.host == "pair", url.user == nil, url.password == nil,
              url.port == nil, url.query == nil, url.path.isEmpty || url.path == "/",
              let value = URLComponents(url:url,resolvingAgainstBaseURL:false)?.fragment else { return nil }
        return try? Self(link:value)
    }

    static func invitation(_ api: OCAPI) async throws -> (link: String, expiry: Date) {
        let reply = try await api.send("POST", "/api/pair")
        guard let code = reply["code"].string, let ttl = reply["expires_in"].int, ttl > 0 else {
            throw OCError("OpenCode didn’t issue a pairing link.")
        }
        let base = api.baseURL.appending(path: "auth/connect").appending(component: code)
        _ = try OCPairing(link: base.absoluteString)
        return (base.absoluteString, Date().addingTimeInterval(TimeInterval(ttl)))
    }
}

/// The confirmation can outlive its single-use code while the server opens.
@MainActor @Observable
final class OCPairingReview {
    let server: URL
    fileprivate(set) var code: String?
    fileprivate var saved: (id: UUID, digest: SHA256.Digest)?

    convenience init(_ link: String) throws { try self.init(OCPairing.pasted(link)) }

    init(_ pairing: OCPairing) {
        server = pairing.server
        code = pairing.code
    }

    func discard() { code = nil; saved = nil }
}

enum OCKeychain {
    /// The device is locked, so the saved connection can't be read yet.
    struct Locked: LocalizedError {
        var errorDescription: String? { "Unlock this device to use its saved OpenCode connection." }
    }

    private static let service = OCBuildProfile.current.pairingKeychainService
    private static let selectionService = OCBuildProfile.current.selectedServerKeychainService

    /// The server the app has open. App extensions share this Keychain but not
    /// the app's preferences.
    static var selectedServer: URL? {
        get {
            var attributes = selection
            attributes[kSecReturnData as String] = true
            var result: CFTypeRef?
            guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
                  let server = URL(string: String(decoding: data, as: UTF8.self)), OCAPI.valid(server) else { return nil }
            return server
        }
        set {
            guard newValue != selectedServer else { return }
            SecItemDelete(selection as CFDictionary)
            guard let newValue else { return }
            var attributes = selection
            attributes[kSecValueData as String] = Data(newValue.absoluteString.utf8)
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            SecItemAdd(attributes as CFDictionary, nil)
        }
    }

    private static var selection: [String:Any] {
        [
            kSecClass as String:kSecClassGenericPassword,
            kSecAttrAccount as String:"server",
            kSecAttrService as String:selectionService,
            kSecAttrSynchronizable as String:false
        ]
    }

    private static func query(_ server: URL) -> [String:Any] {
        var attributes: [String:Any] = [
            kSecClass as String:kSecClassGenericPassword,
            kSecAttrAccount as String:server.absoluteString,
            kSecAttrService as String:service,
            kSecAttrSynchronizable as String:false
        ]
        #if os(macOS)
        #if DEBUG
        if ProcessInfo.processInfo.environment["OC_TEST_FILE_KEYCHAIN"] == nil {
            attributes[kSecUseDataProtectionKeychain as String] = true
        }
        #else
        attributes[kSecUseDataProtectionKeychain as String] = true
        #endif
        #endif
        return attributes
    }
    static func load(_ server: URL) throws -> String? {
        var attributes = query(server)
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if status == errSecInteractionNotAllowed { throw Locked() }
        guard status == errSecSuccess, let data = result as? Data, let token = String(data:data, encoding:.utf8) else {
            throw OCError("Couldn’t read this device’s saved OpenCode connection.")
        }
        return token
    }

    static func save(_ token: String, at server: URL) throws {
        let attributes = query(server)
        let values: [String:Any] = [kSecValueData as String:Data(token.utf8),
                                  kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let updated = SecItemUpdate(attributes as CFDictionary, values as CFDictionary)
        let status = updated == errSecItemNotFound
            ? SecItemAdd(attributes.merging(values, uniquingKeysWith: { _,v in v }) as CFDictionary, nil)
            : updated
        guard status == errSecSuccess else { throw OCError("Couldn’t save the pairing in this device’s Keychain.") }
    }

    static func remove(_ server: URL) throws {
        let status = SecItemDelete(query(server) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw OCError("Couldn’t remove this connection from Keychain.")
        }
    }
}

@MainActor @Observable
final class OCServerSelection {
    private static let recentKey = "unbound.openCode.origins"
    private static let lastKey = "unbound.openCode.selected"
    #if os(iOS)
    static var voiceShortcutProfile: String? { UserDefaults.standard.string(forKey: lastKey) }
    #endif
    private static let knownKey = "unbound.openCode.known"
    private static let setupKey = "unbound.openCode.settingUp"
    static let localID = "local"
    private static let unsupported = "This server didn’t report OpenCode 2."
    private(set) var api: OCAPI? {
        // Connecting from a link skips restore, so any connection ends opening.
        didSet {
            opening = false
            #if os(iOS)
            selectServer(api?.baseURL)
            #endif
        }
    }
    /// What the server calls itself.
    private var reported = ""
    var name: String { local ? reported : api.flatMap { known[$0.baseURL.absoluteString]?.given } ?? reported }
    private(set) var local = false
    /// A fast failure can end a connection before a window observes loading.
    private(set) var connectionEnds: UInt64 = 0
    private(set) var loading = false {
        didSet { if oldValue && !loading { connectionEnds &+= 1 } }
    }
    /// The server being opened. Leaving the list gives it up.
    @ObservationIgnored private var attempt = UUID()
    @ObservationIgnored private var pairingOwner: UUID?
    @ObservationIgnored private var startingMac = false
    @ObservationIgnored private var redeeming = false
    private(set) var servers: [URL]
    /// The servers this device is paired with, readable without opening one.
    static func savedServers(_ defaults: UserDefaults? = .standard) -> [URL] {
        (defaults?.stringArray(forKey: recentKey) ?? []).compactMap { URL(string:$0) }.filter(OCAPI.valid)
    }
    let setupChecklist: OCSetupChecklistVisit
    /// The first-open tutorial's own progress on this device.
    let learn: OCLearnVisit
    /// What each saved server called itself, and when this device last used it.
    private(set) var known: [String: Known]
    var error: String?
    /// A new workspace on this Mac whose owner hasn't finished signing in to
    /// an AI plan. Saved, so quitting halfway doesn't skip the rest.
    private(set) var settingUp: Bool {
        didSet { defaults?.set(settingUp, forKey: Self.setupKey) }
    }
    /// Only this Mac's own workspace has a setup to finish.
    var isSettingUp: Bool { local && settingUp }
    private var restored = false

    struct Known: Codable, Equatable {
        var name: String?
        var used: Date?
        /// The owner's own name for it, on this device only.
        var given: String?
    }
    private(set) var restoredScope: UUID?
    /// True until a saved remote pairing has been read. The app is opening,
    /// so the pairing form must not appear first.
    private(set) var opening = false
    @ObservationIgnored private var launchSnapshot: OCLaunchSnapshot?
    @ObservationIgnored private let loadToken: (URL) throws -> String?
    @ObservationIgnored var writeToken: (String, URL) throws -> Void = OCKeychain.save
    @ObservationIgnored var removeToken: (URL) throws -> Void = OCKeychain.remove
    @ObservationIgnored var removeSnapshot: (String) -> Void = OCLaunchSnapshot.remove
    private var credentialIDs: [String: UUID] = [:]
    @ObservationIgnored var selectServer: (URL?) -> Void = { OCKeychain.selectedServer = $0 }
    @ObservationIgnored private let transport: URLSession?
    @ObservationIgnored private let defaults: UserDefaults?
    #if os(macOS)
    @ObservationIgnored private var host = OCMacServer()

    convenience init(host: OCMacServer, loadToken: @escaping (URL) throws -> String?,
                     transport: URLSession, defaults: UserDefaults) {
        self.init(loadToken: loadToken, transport: transport, defaults: defaults)
        self.host = host
    }
    #endif

    init(loadToken: @escaping (URL) throws -> String? = OCKeychain.load,
         transport: URLSession? = nil, defaults: UserDefaults? = .standard) {
        self.loadToken = loadToken
        self.transport = transport
        self.defaults = defaults
        let savedServers = Self.savedServers(defaults)
        let savedKnown = defaults?.data(forKey: Self.knownKey)
            .flatMap { try? JSONDecoder().decode([String: Known].self, from: $0) } ?? [:]
        let last = defaults?.string(forKey: Self.lastKey)
        let savedSettingUp = defaults?.bool(forKey: Self.setupKey) ?? false
        settingUp = savedSettingUp
        servers = savedServers
        known = savedKnown
        let alreadyPaired = !savedServers.isEmpty || !savedKnown.isEmpty
            || (last == Self.localID && !savedSettingUp)
        setupChecklist = OCSetupChecklistVisit(defaults: defaults, alreadyPaired: alreadyPaired)
        learn = OCLearnVisit(defaults: defaults, alreadyPaired: alreadyPaired)
        #if os(macOS)
        let savedLocal = last == Self.localID
        #else
        let savedLocal = false
        #endif
        opening = savedServer != nil || savedLocal
    }
    var selectedKey: String? {
        guard let api else { return nil }
        return local ? Self.localID : api.baseURL.absoluteString
    }

    /// A saved, selected or connecting server, or one whose last connection
    /// failed with a message. First-run setup waits for it rather than covering it.
    var hasKnownOrConnectingServer: Bool {
        api != nil || loading || opening || isSettingUp
            || defaults?.string(forKey: Self.lastKey) != nil || !servers.isEmpty || !known.isEmpty
    }

    private var savedServer: URL? {
        let previous = defaults?.string(forKey: Self.lastKey)
        return servers.first { $0.absoluteString == previous }
    }

    func takeLaunchSnapshot() -> OCLaunchSnapshot? {
        defer { launchSnapshot = nil }
        return api?.scopeID == restoredScope ? launchSnapshot : nil
    }

    /// Opens the last server. The system can start the app while the device is
    /// locked, so a locked Keychain keeps the app opening until the next call.
    func restore() async {
        guard !restored, api == nil, !loading else { return }
        restored = true
        defer { if restored { opening = false } }
        guard let previous = defaults?.string(forKey: Self.lastKey) else { return }
        #if os(macOS)
        if previous == Self.localID {
            if host.hasOpenCodeProfile {
                await startMac(restoring: true)
            }
            return
        }
        #endif
        guard let url = savedServer else { return }
        let mine = attempt
        do {
            guard let token = try loadToken(url) else { throw OCError("Pair this device with OpenCode again.") }
            let candidate = try OCAPI(baseURL: url, token: token, transport: transport)
            let snapshot = await OCLaunchSnapshot.load(profile: url.absoluteString)
            // The pairing can be forgotten while its saved copy is read.
            guard attempt == mine, api == nil, !loading, savedServer == url else { return }
            resume(candidate, snapshot: snapshot)
            await confirm(candidate)
        } catch is OCKeychain.Locked {
            restored = false
        } catch { self.error = Self.explain(error) }
    }

    /// This device already paired with this server. Open the workspace now and
    /// let its own reads report whether OpenCode is reachable.
    func resume(_ candidate: OCAPI, snapshot: OCLaunchSnapshot?) {
        launchSnapshot = snapshot
        restoredScope = candidate.scopeID
        local = false
        reported = candidate.baseURL.host ?? "OpenCode"
        api = candidate
    }

    /// Repeat the version check made when pairing. An unreachable server is not
    /// a version mismatch and leaves the workspace to reconnect.
    func confirm(_ candidate: OCAPI) async {
        guard let info = try? await candidate.get("/api/info"), api?.scopeID == candidate.scopeID else { return }
        guard info["version"].string?.hasPrefix("2.") == true else {
            api = nil
            reported = ""
            error = Self.unsupported
            return
        }
        if let hostname = info["hostname"].string { reported = hostname }
        remember(candidate.baseURL, name: info["hostname"].string)
    }

    private func remember(_ server: URL, name: String?) {
        let key = server.absoluteString
        known[key] = Known(name: name ?? known[key]?.name, used: .now, given: known[key]?.given)
        persistKnown()
    }

    func title(of server: URL) -> String {
        let saved = known[server.absoluteString]
        return saved?.given ?? saved?.name ?? server.host ?? "Server"
    }

    /// Read AI service names only when this device already holds a token for
    /// the server. A new pairing has no token until the person allows it.
    func aiServiceNames(for server: URL) async -> [String] {
        guard let token = try? loadToken(server),
              let api = try? OCAPI(baseURL: server, token: token, transport: transport) else { return [] }
        do {
            let entries = try await OCIntegrationAuth(api: api, directory: "").providers()
            return OCAIConsent.serviceNames(from: entries)
        } catch {
            return []
        }
    }

    /// An empty name brings back the server's own.
    func rename(_ server: URL, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        known[server.absoluteString, default: Known()].given = name.isEmpty ? nil : name
        persistKnown()
    }

    private func persistKnown() {
        guard let data = try? JSONEncoder().encode(known) else { return }
        defaults?.set(data, forKey: Self.knownKey)
    }

    func currentReview(_ review: OCPairingReview?) -> OCPairingReview? {
        guard let review else { return nil }
        if review.code != nil { return review }
        guard let id = review.saved?.id, credentialIDs[review.server.absoluteString] == id else { return nil }
        return review
    }

    @discardableResult
    func connect(_ server: URL, review: OCPairingReview? = nil, owner: UUID? = nil) async -> Bool {
        guard !loading else { return false }
        if let review {
            guard review.server.absoluteString == server.absoluteString, currentReview(review) != nil else { return false }
        }
        let mine = UUID()
        pairingOwner = owner
        attempt = mine
        loading = true
        defer { if attempt == mine { loading = false; pairingOwner = nil } }
        error = nil
        // Bound both requests while the server controls are disabled.
        let pairing = review == nil ? nil : OCAPI.pairingSession(using: transport)
        defer { pairing?.finishTasksAndInvalidate() }
        do {
            let candidate: OCAPI
            if let review, let code = review.code {
                redeeming = true
                defer {
                    redeeming = false
                    if attempt != mine { loading = false }
                }
                let token = try await OCAPI.redeem(code, at: server, transport: pairing)
                let discarded = review.code == nil
                review.code = nil
                candidate = try OCAPI(baseURL: server, token: token, transport: transport)
                // The code is single-use. Finish saving even if the owner left.
                try writeToken(token, server)
                credentialIDs[server.absoluteString] = mine
                if !servers.contains(server) { servers.append(server); persist() }
                guard !discarded else { return false }
                review.saved = (mine, SHA256.hash(data: Data(token.utf8)))
            } else {
                guard let stored = try loadToken(server),
                      review == nil || review?.saved?.digest == SHA256.hash(data: Data(stored.utf8)) else {
                    review?.discard()
                    throw OCError("Pair this device with OpenCode again.")
                }
                candidate = try OCAPI(baseURL: server, token: stored, transport: transport)
            }
            try await activate(candidate, onMac:false, attempt: mine, review: review, pairing: pairing)
            if review != nil {
                #if os(macOS)
                if isNewMacProfile { setupChecklist.begin(for: server.absoluteString) }
                #else
                setupChecklist.begin(for: server.absoluteString)
                #endif
            }
            review?.discard()
            learn.setupCompletedOutsideTutorial()
            return true
        } catch {
            // Even a lost or malformed reply can follow a consumed code.
            review?.code = nil
            guard attempt == mine, !(error is CancellationError) else { return false }
            if (error as? OCError)?.status == 401 { review?.discard() }
            self.error = Self.explain(error)
            if let review, currentReview(review) == nil { self.error?.append(" Get a new pairing link.") }
            return false
        }
    }

    /// Only the list that submitted a pairing can abandon it.
    func stay(in list: UUID) {
        guard loading, pairingOwner.map({ $0 == list }) ?? (api != nil) else { return }
        cancelOpening()
    }

    private func cancelOpening() {
        pairingOwner = nil
        attempt = UUID()
        // The included server has to stop, or the redeemed pairing has to be saved.
        if !startingMac && !redeeming { loading = false }
    }

    func forget(_ server: URL, deletingDictation: Bool) {
        guard !loading else { return }
        do {
            if let origin = try? OCPushClient.origin(of: server) {
                if let token = try? loadToken(server), let api = try? OCAPI(baseURL: server, token: token),
                   (try? OCPushClient(api: api).hasEnrollment()) == true {
                    // The server would go on sending this device notifications that it can't open anymore.
                    Task { try? await OCPushClient(api: api).unregister() }
                }
                #if os(iOS)
                let forgottenAt = Date()
                if let deviceID = try? OCPushKeychain().forget(origin) {
                    OCNotificationDelegate.forgetAlerts(deviceID: deviceID, through: forgottenAt)
                }
                #else
                _ = try? OCPushKeychain().forget(origin)
                #endif
            }
            try removeToken(server)
            #if os(iOS)
            // Forget local choices even in a build that cannot publish them.
            OCHomeWidgets.shared.forget(server.absoluteString)
            OCVoiceShortcutHistory.shared.forget(server.absoluteString)
            #endif
            credentialIDs[server.absoluteString] = nil
            removeSnapshot(server.absoluteString)
            // A recording may have appeared after opening a confirmation without the warning.
            if deletingDictation { OCKeptRecording.removeAll(profile: server.absoluteString) }
            if api?.baseURL == server || defaults?.string(forKey: Self.lastKey) == server.absoluteString {
                disconnect()
            }
            servers.removeAll { $0 == server }
            known[server.absoluteString] = nil
            persistKnown()
            persist()
        } catch { self.error = Self.explain(error) }
    }

    private func persist() {
        defaults?.set(servers.map(\.absoluteString), forKey: Self.recentKey)
    }

    func finishSetup() {
        if isSettingUp { setupChecklist.begin(for: Self.localID) }
        settingUp = false
        learn.setupCompletedOutsideTutorial()
    }

    /// A setup left halfway stays unfinished, so running on this Mac again goes back to it.
    func disconnect() {
        cancelOpening()
        if let selectedKey { removeSnapshot(selectedKey) }
        self.api = nil
        reported = ""
        local = false
        error = nil
        defaults?.removeObject(forKey: Self.lastKey)
        #if os(macOS)
        host.stop()
        #endif
    }

    func activate(_ candidate: OCAPI, onMac: Bool, attempt mine: UUID? = nil,
                  review: OCPairingReview? = nil, pairing: URLSession? = nil) async throws {
        guard mine == nil || attempt == mine else { throw CancellationError() }
        let info: OCValue
        if let pairing { info = try await candidate.pairingInfo(using: pairing) }
        else { info = try await candidate.get("/api/info") }
        guard mine == nil || attempt == mine else { throw CancellationError() }
        if let review, currentReview(review) == nil { throw CancellationError() }
        guard let version = info["version"].string, version.hasPrefix("2.") else {
            throw OCError(Self.unsupported)
        }
        #if os(macOS)
        if !onMac && local { host.stop() }
        #endif
        local = onMac
        api = candidate
        reported = onMac ? "This Mac" : (info["hostname"].string ?? candidate.baseURL.host ?? "OpenCode")
        if !onMac { remember(candidate.baseURL, name: info["hostname"].string) }
        defaults?.set(selectedKey, forKey: Self.lastKey)
    }

    #if os(macOS)
    var isNewMacProfile: Bool { !host.hasOpenCodeProfile }
    var hasExecutableMacHelper: Bool { host.hasExecutableHelper }
    var macDirectory: String { host.directory }
    var showsWelcome: Bool { api == nil && servers.isEmpty && (settingUp || isNewMacProfile) }

    func startMac(restoring: Bool = false) async {
        guard !loading, !local else { return }
        error = nil
        let mine = UUID()
        attempt = mine
        (loading, startingMac) = (true, true)
        defer { (loading, startingMac) = (false, false) }
        if isNewMacProfile { settingUp = true }
        host.onFailure = { [weak self] message in
            guard let self, self.local else { return }
            self.local = false
            self.api = nil
            self.error = message
        }
        do {
            async let snapshot = restoring ? OCLaunchSnapshot.load(profile: Self.localID) : nil
            let candidate = try await host.start()
            if restoring {
                launchSnapshot = await snapshot
                restoredScope = candidate.scopeID
            }
            try await activate(candidate, onMac: true, attempt: mine)
        } catch {
            host.stop()
            if attempt == mine { self.error = Self.explain(error) }
        }
    }
    /// Starts this Mac's engine again when it is marked local but its
    /// workspace never became connected, so Use this Mac / Retry is not a no-op.
    func restartMac() async {
        guard !loading else { return }
        host.stop()
        local = false
        api = nil
        error = nil
        await startMac()
    }
    func stopMac() { host.stop() }
    #endif

    static func explain(_ error: Error) -> String {
        if let error = error as? OCError { return error.localizedDescription }
        if let error = error as? OCKeychain.Locked { return error.localizedDescription }
        if let error = error as? URLError, error.code == .timedOut { return "OpenCode isn’t answering. Check that its computer is awake." }
        return "Couldn’t reach OpenCode. Check that the server and your private network are available."
    }
}

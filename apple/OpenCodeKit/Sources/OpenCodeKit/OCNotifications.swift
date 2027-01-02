import Foundation

/// What this signed build declares it can receive. The build generates the
/// environment from its signed push entitlement and verifies the archived
/// signed entitlements; runtime reads only public Info.plist values. The app
/// supports delivery only through a production APNs environment.
struct OCAlertBuild: Equatable, Sendable {
    let pushTopic: String?
    let pushEnvironment: OCPushBuildEnvironment?

    init(pushTopic: String?, pushEnvironment: OCPushBuildEnvironment?) {
        self.pushTopic = pushTopic
        self.pushEnvironment = pushEnvironment
    }

    var canDeliverAlerts: Bool { pushTopic != nil && pushEnvironment == .production }

    static let current: OCAlertBuild = {
        #if targetEnvironment(simulator)
        return OCAlertBuild(pushTopic: OCBuildProfile.current.pushTopic, pushEnvironment: nil)
        #else
        let profile = OCBuildProfile.current
        return OCAlertBuild(pushTopic: profile.pushTopic, pushEnvironment: profile.pushEnvironment)
        #endif
    }()
}

/// Why this build cannot offer alert enrollment for the paired server.
enum OCAlertUnavailableReason: Equatable, Sendable {
    case insecure
    case build
    case server
    case connection
}

enum OCAlertDelivery: Equatable, Sendable {
    case checking
    case available
    case unavailable(OCAlertUnavailableReason)
}

/// Copy for alerts that depends on this build and the paired server, never on
/// a beta flag.
enum OCAlertSetupCopy {
    static let friendly = String(localized: "Get a notification when a task finishes or asks a question.")
    static let otherDevices = String(localized: "Unbound push notifications are available on iPhone and iPad.")
    static let notOnMac = String(localized: "Push alerts are available on iPhone and iPad.")
    static let insecure = String(localized: "Notifications need a secure connection. Pair again with the server address that starts with https.")
    static let buildUnavailable = String(localized: "This build can’t receive background alerts, so open Unbound to check for replies and approvals.")
    static let serverUnavailable = String(localized: "This server can’t deliver background alerts to this app, so open Unbound to check for replies and approvals.")
    static let connectionUnavailable = String(localized: "Couldn’t check background alerts for this server, so open Unbound to check for replies and approvals.")

    enum Device { case phone, pad, mac }

    static func unavailableSentence(_ reason: OCAlertUnavailableReason) -> String {
        switch reason {
        case .insecure: insecure
        case .build: buildUnavailable
        case .server: serverUnavailable
        case .connection: connectionUnavailable
        }
    }

    static func sentence(for delivery: OCAlertDelivery) -> String? {
        if case .unavailable(let reason) = delivery { return unavailableSentence(reason) }
        return nil
    }

    /// Decides from the signed build and the paired server's latest relay
    /// check. Only a confirmed compatible relay counts as verified
    /// availability; enrolled recovery is handled privately in Settings.
    static func delivery(build: OCAlertBuild, server: OCPushRelayState) -> OCAlertDelivery {
        guard build.canDeliverAlerts else { return .unavailable(.build) }
        switch server {
        case .unknown: return .checking
        case .compatible: return .available
        case .incompatible: return .unavailable(.server)
        case .unreachable: return .unavailable(.connection)
        }
    }

    static func notEnabledDetails(device: Device) -> [String] {
        switch device {
        case .phone: [String(localized: "Alerts aren’t enabled on this iPhone.")]
        case .pad: [String(localized: "Alerts aren’t enabled on this iPad.")]
        case .mac: [String(localized: "Alerts aren’t enabled.")]
        }
    }
}

/// A pending tap only waits for a connection that is really under way.
struct OCPushTapRoute {
    enum Route: Equatable {
        case open
        case connect(String)
        case waiting
        case expired
    }

    let destination: String?
    let expires: ContinuousClock.Instant

    func route(current: String?, connecting: Bool, now: ContinuousClock.Instant = .now) -> Route {
        guard now < expires else { return .expired }
        guard !connecting else { return .waiting }
        guard let destination, destination != current else { return .open }
        return .connect(destination)
    }
}

#if os(iOS)
import CryptoKit
import Observation
import SwiftUI
import UIKit
import UserNotifications

enum OCNotificationOpenResult: Equatable {
    case opened, failed, notReady
}

@MainActor
public final class OCNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var hasPendingNavigation: Bool { OCNotificationState.shared.tap?.isCurrent == true }

    static func isCurrentTap(_ id: UUID) -> Bool { OCNotificationState.shared.isCurrentTap(id) }
    public override init() { super.init() }

    /// Turns alerts on for a workspace through the app's own enrollment path.
    static func enableAlerts(api: OCAPI) async {
        await OCNotificationState.shared.perform(.enable, api: api)
    }

    public func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        OCApprovalNotifications.register()
        if OCCompanionFeatures.included { OCWatchHost.shared.start() }
        return true
    }

    public func application(
        _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        OCNotificationState.shared.finishAPNs(.success(deviceToken))
    }

    public func application(
        _ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        OCNotificationState.shared.finishAPNs(.failure(OCNotificationError.registration))
    }

    public func application(
        _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        guard let envelope = OCPushEnvelope(userInfo: userInfo) else { return .noData }
        return await OCNotificationState.shared.receiveClear(envelope) ? .newData : .noData
    }

    // UIKit asserts that these completion handlers run on the main thread. The async
    // forms of both methods call them from a background thread and crash the app.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        let request = notification.request
        if OCApprovalNotifications.isOutcomeIdentifier(request.identifier) {
            return completionHandler([.banner, .list])
        }
        let envelope = request.trigger is UNPushNotificationTrigger
            ? OCPushEnvelope(userInfo: request.content.userInfo) : nil
        Task { @MainActor in
            guard let envelope else { return completionHandler([]) }
            let options = await OCNotificationState.shared.present(envelope)
            if !options.isEmpty { OCLearnAlertEvidence.record(tap: false) }
            completionHandler(options)
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let request = response.notification.request
        let requestID = request.identifier
        let action = OCApprovalAction(notificationActionIdentifier: response.actionIdentifier)
        let envelope = request.trigger is UNPushNotificationTrigger
            ? OCPushEnvelope(userInfo: request.content.userInfo) : nil
        let target = OCApprovalTarget(userInfo: request.content.userInfo) ?? envelope.flatMap { envelope -> OCApprovalTarget? in
            guard let identity = try? OCPushKeychain().loadEnrolled(deviceID: envelope.deviceID),
                  let message = envelope.open(identity: identity) else { return nil }
            return message.approvalTarget
        }
        let isDefault = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        Task { @MainActor in
            if envelope != nil { OCLearnAlertEvidence.record(tap: true) }
            if let action {
                OCNotificationState.shared.receiveApprovalAction(
                    target: target, action: action, requestID: requestID, envelope: envelope)
            } else if isDefault, let envelope {
                OCNotificationState.shared.receiveTap(envelope, requestID: requestID)
            }
            completionHandler()
        }
    }

    static func forgetAlerts(deviceID: String, through time: Date) {
        OCNotificationState.shared.forgetAlerts(deviceID: deviceID, through: time)
    }

    static func clear(api: OCAPI, sessionID: String) async {
        await OCNotificationState.shared.clearSeenTurn(api: api, sessionID: sessionID)
    }

    static func decisionHint(api: OCAPI, conversationID: String) -> OCNotificationDecisionHint? {
        guard let hint = OCNotificationState.shared.decisionHint, hint.scope == api.scopeID,
              hint.request.conversationID == conversationID, hint.isCurrent else { return nil }
        return hint
    }

    /// The open chat goes to this request's card once it has one.
    static func point(at request: OCPushRequest, api: OCAPI) { OCNotificationState.shared.point(at: request, api: api) }

    static func consumeDecisionHint(_ hint: OCNotificationDecisionHint) -> Bool {
        OCNotificationState.shared.consumeDecisionHint(hint)
    }

    static var decisionRefresh: UInt64 { OCNotificationState.shared.decisionRefresh }

    static func refreshDecisionHint(_ hint: OCNotificationDecisionHint) {
        OCNotificationState.shared.refreshDecisionHint(hint)
    }

    static func checkDecisionHint(_ hint: OCNotificationDecisionHint, stage: OCPushRequestAttempts.Stage,
                                  connection: UInt64, refresh: UInt64, recording: Bool = false) -> Bool {
        OCNotificationState.shared.checkDecisionHint(hint, stage: stage, connection: connection,
                                                      refresh: refresh, recording: recording)
    }

    @discardableResult
    static func failedServerSwitch(for tap: UUID) -> Bool { OCNotificationState.shared.clearTap(if: tap) }

    /// Takes the alert of a settled approval out of Notification Center, so it can't show the request again.
    static func forgetApproval(_ requestID: String, api: OCAPI) {
        Task { await OCNotificationState.shared.forgetApproval(requestID, api: api) }
    }
}

/// A decrypted routing hint, not proof that the request can still be answered.
struct OCNotificationDecisionHint: Equatable, Sendable {
    let id: UUID
    let scope: UUID
    let request: OCPushRequest
    let receivedAt: Date

    var isCurrent: Bool { Date().timeIntervalSince(receivedAt) < 300 }
}

/// Brings a tapped request into view. The tap is done only once the card is on screen.
struct OCRevealNotificationDecision: ViewModifier {
    let hint: OCNotificationDecisionHint?
    let cards: [OCPushRequest.Anchor]
    /// The IDs of the cards on screen now.
    let shown: Set<String>
    let client: OCSessionClient
    let connection: UInt64
    let refresh: UInt64
    let timeout: TimeInterval
    let stillHere: @MainActor () -> Bool
    /// The last time the reader moved the conversation themselves.
    let moved: @MainActor () -> Date?
    let decisionRevision: @MainActor () -> UInt64
    let decisionChanged: @MainActor (String, UInt64) -> Bool
    /// False when the card couldn't be made, although the request can still wait.
    let refreshCards: @MainActor (OCPushRequest, [OCValue], UInt64) async -> Bool
    let reveal: @MainActor (OCPushRequest.Anchor) -> Bool
    @State private var revealed: UUID?
    private struct Check: Hashable {
        let tap: UUID
        let stage: OCPushRequestAttempts.Stage
        let shown: Bool
        let connection: UInt64
        let refresh: UInt64
    }

    func body(content: Content) -> some View {
        let check = hint.map {
            // A card that is here needs nothing more from the server to come into view.
            let here = cards.contains($0.request.anchor)
            return Check(tap: $0.id, stage: here ? .reveal : .locate, shown: here && shown.contains($0.request.requestID),
                         connection: here ? 0 : connection, refresh: here ? 0 : refresh)
        }
        content.task(id: check) { @MainActor in
            guard let hint, let check, isTapped(hint) else { return }
            if check.stage == .reveal { await bringIntoView(hint, shown: check.shown) }
            else if isCurrent(hint) { await locate(hint, check) }
        }
    }

    @MainActor private func bringIntoView(_ hint: OCNotificationDecisionHint, shown: Bool) async {
        // History that arrives or a rotation can move the conversation while it is on its way.
        for _ in 0..<5 {
            guard isTapped(hint) else { return }
            if let moved = moved(), moved > hint.receivedAt {
                // The reader went somewhere else, so the card doesn't pull them back.
                _ = OCNotificationDelegate.consumeDecisionHint(hint)
                return
            }
            if shown {
                // Only its edge can be showing, if nothing went there yet.
                if revealed != hint.id { _ = reveal(hint.request.anchor) }
                _ = OCNotificationDelegate.consumeDecisionHint(hint)
                return
            }
            guard reveal(hint.request.anchor) else { return }
            revealed = hint.id
            guard (try? await Task.sleep(for: .milliseconds(700))) != nil else { return }
        }
    }

    /// A failed read waits for a real refresh, rather than dropping the target or starting its own retry timer.
    @MainActor private func locate(_ hint: OCNotificationDecisionHint, _ check: Check) async {
        func mayCheck(recording: Bool = false) -> Bool {
            OCNotificationDelegate.checkDecisionHint(hint, stage: .locate, connection: check.connection,
                                                     refresh: check.refresh, recording: recording)
        }
        guard mayCheck() else { return }
        for attempt in 0..<4 {
            if attempt > 0 {
                guard (try? await Task.sleep(for: .seconds(1))) != nil, isCurrent(hint) else { return }
            }
            let revision = decisionRevision()
            let rows = await OCAPI.$readTimeout.withValue(timeout) {
                try? await client.pendingDecisions(hint.request.sessionID, kind: hint.request.kind)
            }
            // Ignore late results after navigation, another tap, or a change of server.
            guard isCurrent(hint), mayCheck() else { return }
            if decisionChanged(hint.request.sessionID, revision) {
                OCNotificationDelegate.refreshDecisionHint(hint)
                return
            }
            guard let rows else { break }
            let made = await OCAPI.$readTimeout.withValue(timeout) { await refreshCards(hint.request, rows, revision) }
            guard isCurrent(hint) else { return }
            if !hint.request.isPending(in: rows) {
                _ = OCNotificationDelegate.consumeDecisionHint(hint)
                return
            }
            if made { break }
            // It waits, but something changed before its card was made. The tap still stands.
        }
        _ = mayCheck(recording: true)
    }

    @MainActor private func isCurrent(_ hint: OCNotificationDecisionHint) -> Bool {
        stillHere() && isTapped(hint)
    }

    @MainActor private func isTapped(_ hint: OCNotificationDecisionHint) -> Bool {
        !Task.isCancelled && OCNotificationDelegate.decisionHint(api: client.api, conversationID: hint.request.conversationID) == hint
    }
}

private extension OCPushEnvelope {
    func open(api: OCAPI) -> OCPushMessage? {
        try? OCPushClient(api: api).open(deviceID: deviceID, box: box)
    }
}

private enum OCNotificationError: LocalizedError {
    case registration, relay

    var errorDescription: String? {
        switch self {
        case .registration: "This device couldn’t reach Apple Push. Try again in a moment."
        case .relay: "This server doesn’t have Apple notification delivery configured."
        }
    }
}

@Observable @MainActor
private final class OCNotificationState {
    static let shared = OCNotificationState()

    enum Action {
        case enable, resume, level(OCPushLevel), remove
    }

    enum Renewal {
        case foreground, reconnect
    }

    struct Status {
        var authorization: UNAuthorizationStatus?
        var device: OCPushDevice?
        /// Whether the paired server has a relay for this build's production push topic.
        var relay: OCPushRelayState = .unknown
        /// True once the server's record for this device has been read; false before then or after a failed read.
        var checked = false
        var enrolled = false
        var busy = false
        var issue: String?
    }

    struct Tap {
        let id = UUID()
        let receivedAt = Date()
        let requestID: String
        let envelope: OCPushEnvelope
        let routing: OCPushTapRoute
        var isCurrent: Bool { ContinuousClock.now < routing.expires }
    }

    /// The window that shows a request after its alert was answered.
    struct ApprovalWindow {
        let id: UUID
        let api: OCAPI
        let canOpen: Bool
        let openSession: @MainActor (String, OCVisitorAlert?, OCPushRequest?) async -> OCNotificationOpenResult
    }

    private let center = UNUserNotificationCenter.current()
    private var attachments: [UUID: UUID] = [:]
    private var statuses: [UUID: Status] = [:]
    private var renewalAfterBusy: [UUID: Renewal] = [:]
    private var renewed: (scope: UUID, time: Date)?
    private var tokenWaiters: [UUID: CheckedContinuation<Data, any Error>] = [:]
    private var tokenTimeout: Task<Void, Never>?
    private var queuedClears: [OCPushEnvelope] = []
    private var openingTap: UUID?
    // A tap may close a yielding panel once.
    private var roomMadeFor: UUID?
    @ObservationIgnored private var tapExpiry: Task<Void, Never>?
    private let approvals = OCApprovalQueue()
    @ObservationIgnored private var unfinishedApprovals = 0
    /// Answers on their way from an alert. The cards of their requests follow them.
    private(set) var alertAnswers: [OCAlertAnswer] = []
    @ObservationIgnored private var approvalWindow: ApprovalWindow?
    /// The last alert answer, until something else is tapped. Only that one may change what is on screen.
    @ObservationIgnored private var newestApproval: UUID?
    private(set) var tap: Tap?
    private(set) var tapRetry = 0
    private(set) var decisionHint: OCNotificationDecisionHint?
    private(set) var decisionRefresh: UInt64 = 0
    @ObservationIgnored private var decisionAttempts = OCPushRequestAttempts()

    func status(for api: OCAPI) -> Status {
        statuses[api.scopeID, default: Status()]
    }

    func attach(_ api: OCAPI, window: UUID) {
        let previous = attachments.updateValue(api.scopeID, forKey: window)
        if let previous, previous != api.scopeID { discardDecisionHint(from: previous) }
    }

    func detach(_ api: OCAPI, window: UUID) {
        if attachments[window] == api.scopeID {
            attachments.removeValue(forKey: window)
            discardDecisionHint(from: api.scopeID)
        }
    }

    private func discardDecisionHint(from scope: UUID) {
        if decisionHint?.scope == scope, !attachments.values.contains(scope) { decisionHint = nil }
    }

    private func isAttached(_ api: OCAPI) -> Bool {
        attachments.values.contains(api.scopeID)
    }

    func renew(_ api: OCAPI, reason: Renewal = .foreground) async {
        guard !Task.isCancelled else { return }
        if reason == .reconnect, !isAttached(api) { return }
        let previous = status(for: api)
        if previous.busy {
            if renewalAfterBusy[api.scopeID] != .foreground { renewalAfterBusy[api.scopeID] = reason }
            return
        }
        if reason == .reconnect, previous.relay == .compatible, !previous.enrolled || previous.issue == nil { return }
        guard var state = start(api) else { return }
        defer { finish(state, api: api) }
        let client = OCPushClient(api: api)
        do {
            state.authorization = await center.notificationSettings().authorizationStatus
            try Task.checkCancellation()
            state.enrolled = try client.hasEnrollment()
            let build = OCAlertBuild.current
            guard build.canDeliverAlerts else {
                state.checked = true
                state.device = nil
                return
            }
            if api.baseURL.scheme == "https" {
                let relay = try await client.relayState()
                try Task.checkCancellation()
                state.relay = state.relay.merged(with: relay)
            }
            guard state.enrolled else {
                state.device = nil
                return
            }
            if state.relay == .unreachable {
                // Keep the last-known enrolled state so the device stays On
                // and can still be turned off during a transient relay failure.
                return
            }
            guard state.relay == .compatible else {
                state.device = nil
                state.checked = true
                return
            }
            // A registration whose relay expiry passed is still worth renewing; only a removed one is not.
            guard let registered = try await client.registration() else {
                state.device = nil
                state.checked = true
                return
            }
            state.device = registered.expiresAt > Date() ? registered : nil
            state.checked = true
            try Task.checkCancellation()
            guard Self.allowed(state.authorization), isAttached(api) else { return }
            if let renewed, renewed.scope == api.scopeID, Date().timeIntervalSince(renewed.time) < 6 * 3600,
               registered.expiresAt.timeIntervalSinceNow > 7 * 86_400 {
                return
            }
            let token = try await apnsToken()
            try Task.checkCancellation()
            guard isAttached(api) else { return }
            state.device = try await client.register(token: token, name: deviceName)
            renewed = (api.scopeID, Date())
        } catch is CancellationError {
            state = previous
        } catch {
            if Task.isCancelled { state = previous }
            else { state.issue = error.localizedDescription }
        }
    }

    /// Rechecks permission and relay compatibility without enabling alerts,
    /// asking Apple for a token, or registering a device.
    func refreshRelay(_ api: OCAPI) async {
        guard !Task.isCancelled, isAttached(api) else { return }
        let previous = status(for: api)
        guard !previous.busy, var state = start(api) else { return }
        defer { finish(state, api: api) }
        let client = OCPushClient(api: api)
        do {
            state.authorization = await center.notificationSettings().authorizationStatus
            try Task.checkCancellation()
            guard OCAlertBuild.current.canDeliverAlerts, api.baseURL.scheme == "https" else { return }
            let relay = try await client.relayState()
            try Task.checkCancellation()
            state.relay = state.relay.merged(with: relay)
            guard state.enrolled, state.relay == .compatible else { return }
            guard let registered = try await client.registration() else {
                state.device = nil
                state.checked = true
                return
            }
            state.device = registered.expiresAt > Date() ? registered : nil
            state.checked = true
        } catch is CancellationError {
            state = previous
        } catch {
            if Task.isCancelled { state = previous } else { state.issue = error.localizedDescription }
        }
    }

    func perform(_ action: Action, api: OCAPI) async {
        let previous = status(for: api)
        guard isAttached(api), var state = start(api) else { return }
        defer { finish(state, api: api) }
        let client = OCPushClient(api: api)
        do {
            switch action {
            case .enable:
                guard OCAlertBuild.current.canDeliverAlerts else {
                    state.enrolled = (try? client.hasEnrollment()) ?? state.enrolled
                    return
                }
                state.authorization = await center.notificationSettings().authorizationStatus
                try Task.checkCancellation()
                guard state.authorization != .denied else { return }
                let info = try await client.info()
                try Task.checkCancellation()
                guard info.environment == "production", info.topic == Bundle.main.bundleIdentifier else {
                    throw OCNotificationError.relay
                }
                state.relay = .compatible
                guard isAttached(api) else { return }
                if state.authorization == .notDetermined || state.authorization == .provisional {
                    try Task.checkCancellation()
                    _ = try await center.requestAuthorization(options: [.alert, .sound])
                    try Task.checkCancellation()
                    state.authorization = await center.notificationSettings().authorizationStatus
                    try Task.checkCancellation()
                }
                guard Self.allowed(state.authorization), isAttached(api) else { return }
                try Task.checkCancellation()
                let token = try await apnsToken()
                try Task.checkCancellation()
                guard isAttached(api) else { return }
                state.device = try await client.register(token: token, name: deviceName)
                state.enrolled = true
                state.checked = true
                renewed = (api.scopeID, Date())
            case .level(let level):
                state.device = try await client.setLevel(level)
            case .resume:
                // Alerts paused or muted earlier come back with the one switch.
                if state.device?.paused == true { state.device = try await client.setPaused(false) }
                if state.device?.level == OCPushLevel.none { state.device = try await client.setLevel(.all) }
            case .remove:
                let delivered = await delivered(api: api)
                try await client.unregister()
                remove(delivered.map(\.requestID))
                state.device = nil
                state.enrolled = false
                state.checked = true
                if renewed?.scope == api.scopeID { renewed = nil }
            }
        } catch is CancellationError {
            state = previous
        } catch {
            if Task.isCancelled {
                state = previous
            } else {
                state.issue = error.localizedDescription
                state.enrolled = (try? client.hasEnrollment()) ?? state.enrolled
                if case .enable = action, api.baseURL.scheme == "https" {
                    do {
                        let relay = try await client.relayState()
                        if Task.isCancelled { state = previous; return }
                        if relay == .incompatible || relay == .unreachable { state.relay = relay }
                    } catch is CancellationError {
                        state = previous
                    } catch {
                        // Keep the failed enable issue without changing relay state.
                    }
                }
            }
        }
    }

    private var deviceName: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    private static func allowed(_ authorization: UNAuthorizationStatus?) -> Bool {
        authorization == .authorized || authorization == .provisional || authorization == .ephemeral
    }

    private func start(_ api: OCAPI) -> Status? {
        var state = status(for: api)
        guard !state.busy else { return nil }
        state.busy = true
        state.issue = nil
        statuses[api.scopeID] = state
        return state
    }

    private func finish(_ state: Status, api: OCAPI) {
        var state = state
        state.busy = false
        statuses[api.scopeID] = state
        if let reason = renewalAfterBusy.removeValue(forKey: api.scopeID) {
            Task {
                guard isAttached(api), UIApplication.shared.applicationState == .active else { return }
                await renew(api, reason: reason)
            }
        }
    }

    private func apnsToken() async throws -> Data {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                tokenWaiters[id] = continuation
                // The Apple request can still complete after its original waiter cancels.
                guard tokenTimeout == nil else { return }
                tokenTimeout = Task {
                    try? await Task.sleep(for: .seconds(15))
                    if !Task.isCancelled { finishAPNs(.failure(OCNotificationError.registration)) }
                }
                UIApplication.shared.registerForRemoteNotifications()
            }
        } onCancel: {
            Task { @MainActor in
                self.tokenWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    func finishAPNs(_ result: Result<Data, any Error>) {
        let waiters = tokenWaiters.values
        tokenWaiters.removeAll()
        tokenTimeout?.cancel()
        tokenTimeout = nil
        for waiter in waiters { waiter.resume(with: result) }
    }

    func receiveTap(_ envelope: OCPushEnvelope, requestID: String) {
        OCVoiceShortcutLaunch.shared.userNavigated()
        decisionHint = nil
        newestApproval = nil
        let origin = try? OCPushKeychain().enrolledOrigin(deviceID: envelope.deviceID)
        setTap(Tap(requestID: requestID, envelope: envelope,
                   routing: .init(destination: origin, expires: .now + .seconds(300))))
    }

    /// Sends the answer to the server the alert came from, over the saved pairing. It needs no window, and
    /// goes on for a while if the owner leaves right after tapping. The alert stays until its request is settled.
    func receiveApprovalAction(target: OCApprovalTarget?, action: OCApprovalAction,
                               requestID: String, envelope: OCPushEnvelope?) {
        decisionHint = nil
        setTap(nil)
        guard let target else {
            let unreadable = OCApprovalOutcome.failed(String(localized: "Couldn’t read the request in this alert."))
            Task { await OCApprovalNotifications.postOutcome(unreadable) }
            return
        }
        let id = UUID()
        newestApproval = id
        let time = OCBackgroundTime("Answer an approval")
        let tapped = ContinuousClock.now
        let delay = OCApprovalNotifications.longestAnswer(queued: unfinishedApprovals > 0)
        unfinishedApprovals += 1
        let reminding = Task { await OCApprovalNotifications.postUnconfirmed(id, after: delay) }
        let answer = approvals.answer(target, action) {
            try OCApprovalConnection.saved(for: envelope).map { OCApprovalResponder(client: OCSessionClient(api: $0)) }
        } finish: { [weak self] outcome in
            if !outcome.stillOpen { self?.remove([requestID]) }
            self?.unfinishedApprovals -= 1
            self?.alertAnswers.removeAll { $0.id == id }
            await reminding.value
            switch OCApprovalNotifications.ending(outcome, afterNotice: ContinuousClock.now - tapped >= .seconds(delay)) {
            case .show: await OCApprovalNotifications.postOutcome(outcome, id: id)
            case .withdrawNotice: self?.remove([OCApprovalNotifications.identifier(id)])
            case .keepNotice: break
            }
        }
        alertAnswers.append(OCAlertAnswer(id: id, target: target, action: action, outcome: answer))
        Task {
            let outcome = await answer.value
            time.end()
            // Later, the app was opened for something else.
            guard ContinuousClock.now - tapped < .seconds(delay) else { return }
            await showAnswered(id, target: target, envelope: envelope, outcome: outcome)
        }
    }

    func attachApprovals(_ window: ApprovalWindow) { approvalWindow = window }

    func detachApprovals(window: UUID) {
        if approvalWindow?.id == window { approvalWindow = nil }
    }

    /// Opens the chat of an answered request, unless the owner has tapped something else since. An app that is
    /// still starting gets a moment to open its server. An alert from another server changes nothing on screen.
    private func showAnswered(_ id: UUID, target: OCApprovalTarget, envelope: OCPushEnvelope?,
                              outcome: OCApprovalOutcome) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while approvalWindow == nil, newestApproval == id, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard newestApproval == id, let window = approvalWindow, window.canOpen,
              let server = try? OCApprovalConnection.saved(for: envelope)?.baseURL, server == window.api.baseURL else { return }
        let request = OCPushRequest(
            conversationID: target.conversationID, sessionID: target.sessionID,
            requestID: target.requestID, kind: target.kind == .permission ? .permission : .form)
        guard await window.openSession(target.conversationID, nil, request) == .opened,
              outcome.stillOpen, newestApproval == id else { return }
        // Point the chat at this exact request, so an answer that didn't arrive can be given there.
        point(at: request, api: window.api, id: id)
    }

    func point(at request: OCPushRequest, api: OCAPI, id: UUID = UUID(), receivedAt: Date = Date()) {
        decisionAttempts = OCPushRequestAttempts()
        decisionHint = OCNotificationDecisionHint(id: id, scope: api.scopeID, request: request, receivedAt: receivedAt)
    }

    private func openTap(api: OCAPI, _ openSession: @MainActor (String, OCVisitorAlert?, OCPushRequest?) async -> OCNotificationOpenResult) async {
        guard !Task.isCancelled, let tap, openingTap != tap.id else { return }
        guard tap.isCurrent else {
            clearTap(if: tap.id)
            return
        }
        guard let message = tap.envelope.open(api: api) else {
            // This tap can't be opened by the connected server (its key or device belongs elsewhere).
            clearTap(if: tap.id)
            return
        }
        openingTap = tap.id
        defer {
            if openingTap == tap.id {
                openingTap = nil
                // An eligible window may already have seen this tap while it was claimed.
                if Task.isCancelled, self.tap?.id == tap.id { tapRetry &+= 1 }
            }
        }
        if let sessionID = message.sessionID, !sessionID.isEmpty {
            let result = await openSession(sessionID, OCVisitorAlert(message), message.requestTarget)
            guard !Task.isCancelled, isCurrentTap(tap.id), result != .notReady else { return }
            guard result == .opened else {
                // A failed or superseded navigation is done; don't leave it armed to fire again later.
                remove([tap.requestID])
                clearTap(if: tap.id)
                return
            }
        }
        remove([tap.requestID])
        guard clearTap(if: tap.id) else { return }
        if let request = message.requestTarget {
            point(at: request, api: api, id: tap.id, receivedAt: tap.receivedAt)
        }
    }

    /// What the alerts on this device still ask for. The chat shows these before the server has answered anything.
    func approvals(api: OCAPI) async -> [OCPendingApproval] {
        await delivered(api: api).compactMap { alert in
            // The server has listed everything older by the time anyone looks for it.
            guard alert.receivedAt.timeIntervalSinceNow > -86_400, !wasCleared(alert.message, deviceID: alert.deviceID) else { return nil }
            return OCPendingApproval(alert.message)
        }
    }

    /// iOS takes a tapped alert out of Notification Center by itself.
    func tappedApproval(api: OCAPI) -> OCPendingApproval? {
        guard let tap, tap.isCurrent, let message = tap.envelope.open(api: api) else { return nil }
        return OCPendingApproval(message, tapped: true, cleared: wasCleared(message, deviceID: tap.envelope.deviceID))
    }

    func forgetApproval(_ requestID: String, api: OCAPI) async {
        let alerts = await delivered(api: api).filter { $0.message.approvalTarget?.requestID == requestID }
        for alert in alerts where alert.message.id != nil {
            rememberClear(ids: [requestID], time: alert.message.time ?? .now, deviceID: alert.deviceID)
        }
        remove(alerts.map(\.requestID))
    }

    func checkDecisionHint(_ hint: OCNotificationDecisionHint, stage: OCPushRequestAttempts.Stage,
                           connection: UInt64, refresh: UInt64, recording: Bool) -> Bool {
        guard decisionHint == hint, hint.isCurrent, decisionRefresh == refresh,
              decisionAttempts.canCheck(stage, connection: connection, refresh: refresh) else { return false }
        if recording { decisionAttempts.checked(stage, connection: connection, refresh: refresh) }
        return true
    }

    func refreshDecisionHint(_ hint: OCNotificationDecisionHint) {
        if decisionHint == hint, hint.isCurrent { decisionRefresh &+= 1 }
    }

    func consumeDecisionHint(_ hint: OCNotificationDecisionHint) -> Bool {
        guard decisionHint == hint else { return false }
        decisionHint = nil
        return hint.isCurrent
    }

    func moved(api: OCAPI, conversationID: String?) {
        guard let hint = decisionHint, hint.scope == api.scopeID,
              hint.request.conversationID != conversationID else { return }
        decisionHint = nil
    }

    func shouldMakeRoom() -> Bool {
        guard let tap, tap.isCurrent, roomMadeFor != tap.id else { return false }
        roomMadeFor = tap.id
        return true
    }

    func isCurrentTap(_ id: UUID) -> Bool { tap?.id == id && tap?.isCurrent == true }

    private func setTap(_ next: Tap?) {
        tapExpiry?.cancel()
        tapExpiry = nil
        openingTap = nil
        roomMadeFor = nil
        tap = next
        guard let next else { return }
        tapExpiry = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: next.routing.expires) }
            catch { return }
            self?.clearTap(if: next.id)
        }
    }

    @discardableResult
    func clearTap(if id: UUID) -> Bool {
        guard tap?.id == id else { return false }
        setTap(nil)
        return true
    }

    func routeTap(api: OCAPI, connecting: Bool, openServer: @MainActor (String, UUID) -> Bool,
                  openSession: @MainActor (String, OCVisitorAlert?, OCPushRequest?) async -> OCNotificationOpenResult) async {
        guard !Task.isCancelled, let tap else { return }
        switch tap.routing.route(current: try? OCPushClient.origin(of: api.baseURL), connecting: connecting) {
        case .expired: clearTap(if: tap.id)
        case .waiting: return
        case .connect(let origin):
            if !openServer(origin, tap.id) { clearTap(if: tap.id) }
        case .open:
            await openTap(api: api, openSession)
        }
    }

    func present(_ envelope: OCPushEnvelope) async -> UNNotificationPresentationOptions {
        guard let identity = try? OCPushKeychain().loadEnrolled(deviceID: envelope.deviceID),
              let message = envelope.open(identity: identity) else { return [] }
        if message.version == 1, message.type == "clear" {
            _ = await applyClear(message, deviceID: envelope.deviceID) { $0.open(identity: identity) }
            return []
        }
        guard message.body?.isEmpty == false, !wasCleared(message, deviceID: envelope.deviceID) else { return [] }
        if let id = message.id, let time = message.time {
            let matching = await delivered { $0.open(identity: identity) }.filter { $0.message.id == id }
            guard !matching.contains(where: { $0.message.time.map { $0 > time } == true }) else { return [] }
            remove(matching.map(\.requestID))
        }
        guard !wasCleared(message, deviceID: envelope.deviceID) else { return [] }
        let subject = OCAlertSubject(id: message.id, type: message.type, sessionID: message.sessionID,
                                     openID: message.data["replySessionID"].string)
        let origin = subject.isChatKeyedPluginReply
            ? (try? OCPushKeychain().enrolledOrigin(deviceID: envelope.deviceID)) : nil
        guard OCOnScreen.shared.showsForegroundAlert(subject, serverOrigin: origin) else { return [.banner, .list, .sound] }
        // A question stays in Notification Center until it is answered, without a banner or sound.
        return subject.needsAnswer ? [.list] : []
    }

    func forgetAlerts(deviceID: String, through time: Date) {
        if let tap, tap.envelope.deviceID == deviceID { clearTap(if: tap.id) }
        queuedClears.removeAll { $0.deviceID == deviceID }
        Task { await removeRetiredAlerts(.init(deviceID: deviceID, through: time)) }
    }

    private func removeRetiredAlerts(_ retirement: OCPushAlertRemoval) async -> Bool {
        let ids = await center.deliveredNotifications().compactMap { notification -> String? in
            let request = notification.request
            guard request.trigger is UNPushNotificationTrigger,
                  let envelope = OCPushEnvelope(userInfo: request.content.userInfo),
                  retirement.includes(envelope, deliveredAt: notification.date) else { return nil }
            return request.identifier
        }
        remove(ids)
        return !ids.isEmpty
    }

    func receiveClear(_ envelope: OCPushEnvelope) async -> Bool {
        do {
            guard let identity = try OCPushKeychain().loadLocalIdentity(deviceID: envelope.deviceID) else { return false }
            if identity.serverPublicKey == nil {
                // This local registration no longer wants alerts. Only its own
                // delivered alerts may be removed without a verified clear.
                return await removeRetiredAlerts(.init(deviceID: identity.id, through: .now))
            }
            guard let message = envelope.open(identity: identity) else { return false }
            return await applyClear(message, deviceID: envelope.deviceID) { $0.open(identity: identity) }
        } catch {
            // Data Protection can temporarily lock Keychain after a reboot.
            queuedClears = Array((queuedClears + [envelope]).suffix(32))
            return false
        }
    }

    func reconcile(api: OCAPI) async {
        let clears = queuedClears
        queuedClears.removeAll()
        for envelope in clears {
            _ = await receiveClear(envelope)
        }
        let alerts = await delivered(api: api)
        var latest: [String: Delivered] = [:]
        var removals: [String] = []
        for alert in alerts {
            if wasCleared(alert.message, deviceID: alert.deviceID) {
                removals.append(alert.requestID)
            } else if let id = alert.message.id, let time = alert.message.time {
                if let previous = latest[id], let previousTime = previous.message.time {
                    if previousTime > time || (previousTime == time && previous.receivedAt >= alert.receivedAt) {
                        removals.append(alert.requestID)
                        continue
                    }
                    removals.append(previous.requestID)
                }
                latest[id] = alert
            }
        }
        remove(removals)
    }

    func clearSeenTurn(api: OCAPI, sessionID: String) async {
        let viewedAt = Date()
        let alerts = await delivered(api: api).filter {
            $0.message.clearsWhenChatOpens(sessionID) && $0.receivedAt <= viewedAt
        }
        guard !Task.isCancelled, isAttached(api) else { return }
        for alert in alerts {
            if let id = alert.message.id, let time = alert.message.time {
                rememberClear(ids: [id], time: time, deviceID: alert.deviceID)
            }
        }
        remove(alerts.map(\.requestID))
    }

    private func applyClear(
        _ message: OCPushMessage, deviceID: String, open: (OCPushEnvelope) -> OCPushMessage?
    ) async -> Bool {
        guard message.version == 1, message.type == "clear", let time = message.time, !message.ids.isEmpty else { return false }
        let ids = Set(message.ids)
        rememberClear(ids: message.ids, time: time, deviceID: deviceID)
        let alerts = await delivered { envelope in
            envelope.deviceID == deviceID ? open(envelope) : nil
        }.filter {
            $0.message.time.map { $0 <= time } == true && $0.message.id.map(ids.contains) == true
        }
        remove(alerts.map(\.requestID))
        return true
    }

    private struct Delivered {
        let requestID: String
        let deviceID: String
        let receivedAt: Date
        let message: OCPushMessage
    }

    private func delivered(api: OCAPI) async -> [Delivered] {
        await delivered { $0.open(api: api) }
    }

    private func delivered(open: (OCPushEnvelope) -> OCPushMessage?) async -> [Delivered] {
        await center.deliveredNotifications().compactMap { notification in
            let request = notification.request
            guard request.trigger is UNPushNotificationTrigger,
                  let envelope = OCPushEnvelope(userInfo: request.content.userInfo),
                  let message = open(envelope) else { return nil }
            return Delivered(requestID: request.identifier, deviceID: envelope.deviceID,
                             receivedAt: notification.date, message: message)
        }
    }

    private func remove(_ ids: [String]) {
        if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
    }

    private func wasCleared(_ message: OCPushMessage, deviceID: String) -> Bool {
        guard let id = message.id, let time = message.time,
              let marker = Self.markers[Self.markerKey(deviceID: deviceID, id: id)] else { return false }
        return time <= marker.time
    }

    private func rememberClear(ids: [String], time: Date, deviceID: String) {
        var markers = Self.markers
        let expiresAt = Date().addingTimeInterval(3600)
        for id in ids {
            let key = Self.markerKey(deviceID: deviceID, id: id)
            markers[key] = Marker(time: max(time, markers[key]?.time ?? time), expiresAt: expiresAt)
        }
        if let data = try? JSONEncoder().encode(markers) { UserDefaults.standard.set(data, forKey: Self.markerStore) }
    }

    private struct Marker: Codable {
        let time: Date
        let expiresAt: Date
    }

    private static let markerStore = "opencode.notifications.cleared"

    private static var markers: [String: Marker] {
        guard let data = UserDefaults.standard.data(forKey: markerStore),
              let markers = try? JSONDecoder().decode([String: Marker].self, from: data) else { return [:] }
        let now = Date()
        return markers.filter { $0.value.expiresAt > now }
    }

    private static func markerKey(deviceID: String, id: String) -> String {
        SHA256.hash(data: Data((deviceID + "\n" + id).utf8)).description
    }
}

private struct OCNotificationLifecycle: ViewModifier {
    let api: OCAPI
    let isOnline: Bool
    let conversationID: String?
    let canOpen: Bool
    let connecting: Bool
    let connectionEnds: UInt64
    let makeRoom: @MainActor () -> Void
    let showApprovals: @MainActor ([OCPendingApproval]) -> Void
    let followAnswer: @MainActor (OCAlertAnswer) -> Void
    let openServer: @MainActor (String, UUID) -> Bool
    let openSession: @MainActor (String, OCVisitorAlert?, OCPushRequest?) async -> OCNotificationOpenResult
    @Environment(\.scenePhase) private var phase
    @State private var window = UUID()
    private let state = OCNotificationState.shared

    private struct TapTask: Hashable {
        let scope: UUID
        let phase: ScenePhase
        let isOnline: Bool
        let canOpen: Bool
        let connecting: Bool
        let connectionEnds: UInt64
        let tapID: UUID?
        let retry: Int
    }

    private struct ApprovalRoute: Equatable {
        let scope: UUID
        let canOpen: Bool
        let phase: ScenePhase
    }

    private struct ActiveScope: Hashable {
        let scope: UUID
        let phase: ScenePhase
    }

    func body(content: Content) -> some View {
        content
            .onAppear { state.attach(api, window: window) }
            .onChange(of: api.scopeID) { _, _ in state.attach(api, window: window) }
            .onChange(of: conversationID) { _, id in state.moved(api: api, conversationID: id) }
            .onDisappear {
                state.detach(api, window: window)
                state.detachApprovals(window: window)
            }
            .onChange(of: [api.scopeID] + state.alertAnswers.map(\.id), initial: true) { _, _ in
                state.alertAnswers.forEach(followAnswer)
            }
            .onChange(of: isOnline) { _, online in
                if online, phase == .active { Task { await state.renew(api, reason: .reconnect) } }
            }
            .task(id: ActiveScope(scope: api.scopeID, phase: phase)) {
                guard phase != .background else { return }
                // Before anything that waits for the server.
                if let tapped = state.tappedApproval(api: api) { showApprovals([tapped]) }
                let approvals = await state.approvals(api: api)
                guard !Task.isCancelled else { return }
                showApprovals(approvals)
                guard phase == .active else { return }
                await state.reconcile(api: api)
                await state.renew(api)
            }
            .task(id: TapTask(scope: api.scopeID, phase: phase, isOnline: isOnline, canOpen: canOpen,
                              connecting: connecting, connectionEnds: connectionEnds, tapID: state.tap?.id, retry: state.tapRetry)) {
                guard phase == .active, state.tap != nil else { return }
                if let tapped = state.tappedApproval(api: api) { showApprovals([tapped]) }
                guard canOpen else {
                    if state.shouldMakeRoom() {
                        makeRoom()
                    }
                    return
                }
                await state.routeTap(api: api, connecting: connecting, openServer: openServer, openSession: openSession)
            }
            .onChange(of: ApprovalRoute(scope: api.scopeID, canOpen: canOpen, phase: phase), initial: true) { _, route in
                if route.phase == .active {
                    state.attachApprovals(.init(id: window, api: api, canOpen: canOpen, openSession: openSession))
                } else { state.detachApprovals(window: window) }
            }
    }
}

extension View {
    func ocNotificationLifecycle(
        api: OCAPI, isOnline: Bool, conversationID: String?, canOpen: Bool, connecting: Bool, connectionEnds: UInt64,
        makeRoom: @escaping @MainActor () -> Void,
        showApprovals: @escaping @MainActor ([OCPendingApproval]) -> Void,
        followAnswer: @escaping @MainActor (OCAlertAnswer) -> Void,
        openServer: @escaping @MainActor (String, UUID) -> Bool,
        openSession: @escaping @MainActor (String, OCVisitorAlert?, OCPushRequest?) async -> OCNotificationOpenResult
    ) -> some View {
        modifier(OCNotificationLifecycle(api: api, isOnline: isOnline, conversationID: conversationID,
                                         canOpen: canOpen, connecting: connecting, connectionEnds: connectionEnds,
                                         makeRoom: makeRoom, showApprovals: showApprovals, followAnswer: followAnswer,
                                         openServer: openServer, openSession: openSession))
    }

    func ocClearNotifications(api: OCAPI, sessionID: String?) -> some View {
        task(id: sessionID) {
            if let sessionID { await OCNotificationDelegate.clear(api: api, sessionID: sessionID) }
        }
    }
}

/// Whether this device gets notifications, for the row in Settings.
@MainActor
enum OCNotificationSummary {
    /// What the signed build and this paired server can actually do together.
    static func delivery(for api: OCAPI) -> OCAlertDelivery {
        if api.baseURL.scheme != "https" { return .unavailable(.insecure) }
        let status = OCNotificationState.shared.status(for: api)
        return OCAlertSetupCopy.delivery(build: .current, server: status.relay)
    }

    /// Rechecks permission, relay compatibility and enrollment for this server.
    static func refresh(for api: OCAPI) async {
        await OCNotificationState.shared.renew(api)
    }

    /// Rechecks only the server relay and registration readback.
    static func refreshRelay(for api: OCAPI) async {
        await OCNotificationState.shared.refreshRelay(api)
    }

    static func checklistStatus(for api: OCAPI) -> OCSetupChecklistStatus.Notifications {
        switch delivery(for: api) {
        case .unavailable(.insecure): return .needsSecureConnection
        case .unavailable(let reason): return .notAvailable(reason)
        case .checking: return .checking
        case .available: break
        }
        let status = OCNotificationState.shared.status(for: api)
        guard !status.busy else { return .checking }
        guard let authorization = status.authorization else { return .checking }
        if authorization == .denied { return .denied }
        if status.issue != nil { return .unavailable }
        guard status.enrolled else { return .notEnabled }
        guard let device = status.device else { return .unavailable }
        if device.paused || device.level == OCPushLevel.none { return .paused }
        return authorization == .notDetermined ? .notEnabled : .ready
    }

    static func value(for api: OCAPI) -> String? {
        guard delivery(for: api) == .available else { return nil }
        let status = OCNotificationState.shared.status(for: api)
        guard let authorization = status.authorization else { return nil }
        return authorization != .denied && OCPushClient.reportsOn(enrolled: status.enrolled, device: status.device,
                                                                   checked: status.checked)
            ? String(localized: "On") : String(localized: "Off")
    }
}

/// Asks once, in the main chat, on a device that has never been asked.
/// When this build or the server cannot deliver alerts, it says so plainly
/// instead of offering a switch that would fail.
struct OCNotificationOffer: View {
    let api: OCAPI
    let chatID: String
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("unbound.notifications.declined") private var declined = false
    @AppStorage("unbound.notifications.unavailableDismissed") private var unavailableDismissed = false
    private let state = OCNotificationState.shared

    var body: some View {
        let status = state.status(for: api)
        let delivery = OCNotificationSummary.delivery(for: api)
        if api.baseURL.scheme == "https", !status.enrolled {
            switch delivery {
            case .available:
                if !declined, status.authorization == .notDetermined { offer(status) }
            case .unavailable(let reason):
                if !declined, !unavailableDismissed { unavailable(reason) }
            case .checking:
                EmptyView()
            }
        }
    }

    private func offer(_ status: OCNotificationState.Status) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: "bell").foregroundStyle(palette.muted).accessibilityHidden(true)
                }
                Text("Know when something needs you").font(.headline).accessibilityAddTraits(.isHeader)
            }
            Text(verbatim: OCAlertSetupCopy.friendly)
                .font(.subheadline).foregroundStyle(palette.muted)
            if let issue = status.issue {
                Text(verbatim: issue).font(.footnote).foregroundStyle(palette.warn)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { notNow; allow(busy: status.busy) }
                VStack(spacing: 8) { allow(busy: status.busy); notNow }
            }
            .disabled(status.busy)
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(palette.ink)
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .duetCard(cornerRadius: 22)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("notifications.offer")
        .ocWatchBounds(.notificationOffer, in: chatID)
    }

    private func unavailable(_ reason: OCAlertUnavailableReason) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: OCAlertSetupCopy.unavailableSentence(reason))
                .font(.subheadline)
                .foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            OCCardButton("Got it", .quiet) { unavailableDismissed = true }
                .accessibilityIdentifier("notifications.offer.dismiss")
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(palette.ink)
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .duetCard(cornerRadius: 22)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("notifications.offer")
        .ocWatchBounds(.notificationOffer, in: chatID)
    }

    private var notNow: some View {
        OCCardButton("Not now", .quiet) { declined = true }
            .accessibilityHint("You can turn on alerts later in Settings")
    }

    private func allow(busy: Bool) -> some View {
        OCCardButton("Turn on alerts", .main, busy: busy) { Task { await state.perform(.enable, api: api) } }
            .accessibilityIdentifier("notifications.offer.allow")
    }
}

struct OCNotifications: View {
    let api: OCAPI
    @Environment(\.duetPalette) private var palette
    @Environment(\.openURL) private var openURL
    @Environment(\.ocSettingsJump) private var jump
    private let state = OCNotificationState.shared
    private var status: OCNotificationState.Status { state.status(for: api) }

    var body: some View {
        let delivery = OCNotificationSummary.delivery(for: api)
        OCSettingsScroll(title: String(localized: "Notifications"), anchorReady: anchorReady) {
            if api.baseURL.scheme != "https" {
                words("Notifications need a secure connection. Pair again with the server address that starts with https.")
                    .accessibilityIdentifier("notifications.requires-https")
                    .id("notifications.switch")
            } else {
                switch delivery {
                case .unavailable(let reason):
                    if reason == .connection, status.enrolled {
                        connectionRecovery()
                    } else {
                        outage(OCAlertSetupCopy.unavailableSentence(reason))
                    }
                case .checking:
                    ProgressView("Checking notifications…").frame(maxWidth: .infinity).padding(.vertical, 24)
                case .available:
                    if status.authorization == nil {
                        ProgressView("Checking notifications…").frame(maxWidth: .infinity).padding(.vertical, 24)
                    } else if status.authorization == .denied {
                        deniedRepair
                    } else {
                        preferences
                    }
                    if let issue = status.issue { problem(issue) } else if status.enrolled, status.checked, status.device == nil, !status.busy, status.authorization != .denied {
                        problem(String(localized: "The server doesn’t know this device yet."))
                    }
                }
            }
        }
        .disabled(status.busy)
    }

    private var anchorReady: Bool {
        let delivery = OCNotificationSummary.delivery(for: api)
        if jump?.row == "notifications.delivery" { return delivery == .available && isOn && status.device != nil }
        if case .unavailable = delivery { return true }
        return api.baseURL.scheme != "https" || status.authorization != nil
    }

    @ViewBuilder private func outage(_ text: String) -> some View {
        Text(verbatim: text)
            .foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .accessibilityIdentifier("notifications.unavailable")
            .id("notifications.unavailable")
    }

    @ViewBuilder private var deniedRepair: some View {
        OCSettingsGroup(note: String(localized: "They’re turned off for Unbound in the Settings app.")) {
            Button {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            } label: {
                OCSettingsLine(title: String(localized: "Open Settings"), value: String(localized: "Off"), indicator: "arrow.up.forward")
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the Settings app")
            .accessibilityIdentifier("notifications.system")
        }
        .id("notifications.switch")
    }

    /// Enrolled recovery only for Settings. Shared search, Help, offer and the
    /// summary still see the unconfirmed relay as unavailable.
    @ViewBuilder private func connectionRecovery() -> some View {
        outage(OCAlertSetupCopy.connectionUnavailable)
        if status.authorization == .denied { deniedRepair }
        OCSettingsGroup {
            OCSettingsSwitch(title: String(localized: "On this device"),
                             isOn: Binding { isOn } set: { on in
                                 perform(on ? (status.device == nil ? .enable : .resume) : .remove)
                             },
                             id: "notifications.switch")
                .disabled(!isOn)
                .id("notifications.switch")
        }
        OCSettingsProblem(text: String(localized: "This device is still enrolled."), retry: { refreshRelay() })
    }

    /// Trying again only helps a device that is meant to get them.
    @ViewBuilder private func problem(_ text: String) -> some View {
        OCSettingsProblem(text: text, retry: status.enrolled && status.authorization != .denied ? { perform(.enable) } : nil)
    }

    private func words(_ text: LocalizedStringKey) -> some View {
        Text(text).foregroundStyle(palette.muted).padding(.horizontal, 16)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// On this device and not silenced by an older pause or mute.
    private var isOn: Bool {
        OCPushClient.reportsOn(enrolled: status.enrolled, device: status.device, checked: status.checked)
    }

    private var preferences: some View {
        OCSettingsGroup(note: String(localized: "To quiet one project, use its Notifications tab.")) {
            OCSettingsSwitch(title: String(localized: "On this device"),
                             isOn: Binding { isOn } set: { on in perform(on ? (status.device == nil ? .enable : .resume) : .remove) },
                             id: "notifications.switch")
                .id("notifications.switch")
            if isOn, let device = status.device {
                Menu {
                    Picker("Send me", selection: Binding { device.level } set: { perform(.level($0)) }) {
                        ForEach([OCPushLevel.all, .attention], id: \.rawValue) { Text(levelTitle($0)).tag($0) }
                    }
                } label: {
                    OCSettingsLine(title: String(localized: "Send me"), value: levelTitle(device.level), indicator: "chevron.up.chevron.down")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("notifications.delivery")
                .id("notifications.delivery")
            }
        }
    }

    private func perform(_ action: OCNotificationState.Action) {
        Task { await state.perform(action, api: api) }
    }

    private func refreshRelay() {
        Task { await state.refreshRelay(api) }
    }

    private func levelTitle(_ level: OCPushLevel) -> String {
        switch level {
        case .all: String(localized: "Everything")
        case .attention: String(localized: "Only what needs me")
        case .none: String(localized: "Off")
        }
    }
}
#endif

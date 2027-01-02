import Foundation
import Observation
import SwiftUI

/// Where a managed server update is, as the app shows it.
enum OCServerUpdatePhase: Equatable, Sendable {
    /// This server cannot offer updates from the app (an older server, or this build has no release key).
    case unsupported
    /// A server set up by hand. The app explains how to update it; it never changes it.
    case unmanaged
    /// Nothing to install: the server is on the newest tested release, or that could not be checked.
    case current
    /// A newer tested release is ready.
    case available
    /// Waiting for the owner to confirm that the listed running work can wait.
    case busy
    /// The update request is sent; the server is checking the release.
    case requesting
    /// The server accepted the request and waits for its work and live calls to finish.
    case waiting
    /// The server is installing the verified update.
    case staging
    /// The server is restarting OpenCode.
    case restarting
    /// The server is unreachable after the restart; the app is checking again.
    case reconnecting
    /// OpenCode is back on the new release.
    case installed
    /// OpenCode confirmed the previous release is running again.
    case rolledBack
    /// The update did not finish. This does not say the server rolled back.
    case failed

    /// The update is underway on the server or the app is checking it.
    var isUpdating: Bool {
        switch self {
        case .requesting, .waiting, .staging, .restarting, .reconnecting: true
        default: false
        }
    }

    /// A finished outcome that stays visible until the owner leaves it.
    var isOutcome: Bool { self == .installed || self == .rolledBack || self == .failed }
}

/// Which screen opened the update sheet. Each host binds only its own place, so the
/// chat and Settings never try to present the same sheet at once.
enum OCServerUpdateSheetPlace: Equatable, Sendable {
    case none, chat, server, servers
}

/// What the app needs from the update client. The concrete client is the only production conformance.
protocol OCServerUpdateTransport: Sendable {
    func release(minimumKeyGeneration: Int) async throws -> OCServerUpdateRelease
    func status(api: OCAPI) async throws -> OCServerUpdateStatus
    func request(api: OCAPI) async throws -> Bool
    func cancel(api: OCAPI) async throws -> Bool
    func preflight(api: OCAPI) async throws -> [String: Int]
    func holdCall(api: OCAPI, id: UUID, active: Bool) async throws -> Bool
}

extension OCServerUpdateClient: OCServerUpdateTransport {}

/// Waits used while checking and updating. Tests shorten them.
struct OCServerUpdateTiming: Sendable {
    var poll: Duration = .seconds(1)
    var reconnectPoll: Duration = .seconds(2)
    var holdInterval: Duration = .seconds(8)
    /// How long to look for the server picking up a request whose response was lost.
    var ambiguousWait: Duration = .seconds(10)
    /// How long an idle status right after a request can mean the server has not picked it up yet.
    var idleGrace: Duration = .seconds(15)
    /// How long to keep checking after the server drops for its restart. OpenCode waits up to 240 seconds to start.
    var reconnectBudget: Duration = .seconds(300)
    /// The longest a single update can run before the app stops watching it. The server can wait 30 minutes for work.
    var updateBudget: Duration = .seconds(45 * 60)
    /// How long to try resolving interrupted chat titles before using a generic one.
    var titleResolveBudget: Duration = .seconds(6)
    /// How long to wait for a plugin that is still starting on a fresh server.
    var rpcActivationWait: Duration = .seconds(6)
}

/// The row Settings shows for server updates.
struct OCServerUpdateSettingsRowModel: Equatable {
    let title: String
    let detail: String?
    let version: String?
    let icon: String
    let opensUpdate: Bool
    let retriesCheck: Bool
}

/// Checks for a tested server release, runs a managed update and keeps its state across screens.
///
/// Everything starts from the workspace's ordinary online lifecycle and never blocks
/// startup, a chat send or a live call.
@MainActor @Observable
final class OCServerUpdateController {
    let api: OCAPI
    let serverKey: String
    let isLocal: Bool
    let hasProductionKey: Bool
    /// The app's short version, checked against the release's minimum app version.
    let appVersion: String?
    let timing: OCServerUpdateTiming
    @ObservationIgnored let transport: any OCServerUpdateTransport
    @ObservationIgnored private let defaults: UserDefaults?

    /// What the sheet and Settings row read.
    private(set) var phase: OCServerUpdatePhase
    private(set) var release: OCServerUpdateRelease?
    private(set) var status: OCServerUpdateStatus?
    private(set) var message: String?
    private(set) var interruptedTitles: [String] = []
    private(set) var activity: [String: Int] = [:]
    /// The running chats and tasks by name while the app is waiting for work.
    private(set) var runningTasks: [OCServerUpdateTaskRow] = []
    private(set) var installedVersion: String?
    private(set) var targetSequence: Int?
    private(set) var checked = false
    private(set) var checkFailed = false
    /// The release sequence whose chat notice the owner dismissed or reviewed on this server.
    private(set) var dismissedSequence: Int?
    private(set) var sheetPlace: OCServerUpdateSheetPlace = .none
    private(set) var online = false
    private(set) var callActive = false

    /// Titles for the chats an update interrupted: from the workspace's local cache or a native session read.
    @ObservationIgnored var resolveTitles: (@MainActor @Sendable ([String]) async -> [String])?
    /// Named rows for the workspace's active chats and tasks. Supplied by the workspace.
    @ObservationIgnored var runningTasksFor: (@MainActor () -> [OCServerUpdateTaskRow])?
    /// Whether this app has a live voice call that should count as running work.
    @ObservationIgnored var hasLiveCall: (() -> Bool)?

    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var deactivated = false
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    @ObservationIgnored private var cancelTask: Task<Void, Never>?
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    @ObservationIgnored private var callLeaseID: UUID?

    init(api: OCAPI, serverKey: String, isLocal: Bool, transport: any OCServerUpdateTransport,
         hasProductionKey: Bool, appVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
         timing: OCServerUpdateTiming = .init(), defaults: UserDefaults? = .standard) {
        self.api = api
        self.serverKey = serverKey
        self.isLocal = isLocal
        self.transport = transport
        self.hasProductionKey = hasProductionKey
        self.appVersion = appVersion
        self.timing = timing
        self.defaults = defaults
        phase = hasProductionKey && !isLocal ? .current : .unsupported
        let key = "unbound.serverUpdate.dismissed." + serverKey
        let saved = defaults?.integer(forKey: key) ?? 0
        dismissedSequence = saved > 0 ? saved : nil
    }

    /// This build can offer updates for this server. A local server or a build without the release key has no actions.
    var canOfferUpdates: Bool { hasProductionKey && !isLocal }

    private var dismissalKey: String { "unbound.serverUpdate.dismissed." + serverKey }

    // MARK: What the app shows

    /// The one-line notice above the chat's message box, once per target release.
    var showsNotice: Bool {
        canOfferUpdates && phase == .available && release != nil && dismissedSequence != release?.sequence
    }

    /// The small Update mark beside the connected server.
    var showsUpdateBadge: Bool { canOfferUpdates && phase == .available }

    var settingsRow: OCServerUpdateSettingsRowModel? {
        guard canOfferUpdates, checked else { return nil }
        switch phase {
        case .unsupported:
            return .init(title: String(localized: "Server updates"),
                         detail: String(localized: "Updates aren’t available for this server."),
                         version: nil, icon: "server.rack", opensUpdate: false, retriesCheck: false)
        case .unmanaged:
            return .init(title: String(localized: "Server updates"),
                         detail: String(localized: "Update this server the way you installed it."),
                         version: nil, icon: "server.rack", opensUpdate: false, retriesCheck: false)
        case .current where checkFailed:
            return .init(title: String(localized: "Server updates"),
                         detail: message ?? String(localized: "Couldn’t check for updates."),
                         version: installedVersion, icon: "exclamationmark.triangle",
                         opensUpdate: false, retriesCheck: true)
        case .current:
            return .init(title: String(localized: "Up to date"), detail: nil,
                         version: installedVersion, icon: "checkmark.circle",
                         opensUpdate: false, retriesCheck: false)
        case .available:
            return .init(title: String(localized: "Server update available"), detail: nil,
                         version: release?.opencode ?? installedVersion, icon: "arrow.down.circle",
                         opensUpdate: true, retriesCheck: false)
        case .busy:
            return .init(title: String(localized: "Tasks are still running"),
                         detail: String(localized: "The update can wait until they finish."),
                         version: release?.opencode ?? installedVersion, icon: "clock",
                         opensUpdate: true, retriesCheck: false)
        case .requesting:
            return .init(title: String(localized: "Updating server…"),
                         detail: String(localized: "Preparing the update…"),
                         version: release?.opencode ?? installedVersion, icon: "arrow.triangle.2.circlepath",
                         opensUpdate: true, retriesCheck: false)
        case .waiting:
            return .init(title: String(localized: "Waiting for tasks"),
                         detail: String(localized: "The update will start when all work is done."),
                         version: release?.opencode ?? installedVersion, icon: "clock",
                         opensUpdate: true, retriesCheck: false)
        case .staging:
            return .init(title: String(localized: "Updating server…"),
                         detail: release.map { String(localized: "Installing version \($0.opencode)…") }
                            ?? String(localized: "Installing the update…"),
                         version: release?.opencode ?? installedVersion, icon: "arrow.triangle.2.circlepath",
                         opensUpdate: true, retriesCheck: false)
        case .restarting:
            return .init(title: String(localized: "Updating server…"),
                         detail: String(localized: "Restarting OpenCode…"),
                         version: release?.opencode ?? installedVersion, icon: "arrow.triangle.2.circlepath",
                         opensUpdate: true, retriesCheck: false)
        case .reconnecting:
            return .init(title: String(localized: "Updating server…"),
                         detail: String(localized: "Reconnecting to the server…"),
                         version: release?.opencode ?? installedVersion, icon: "arrow.triangle.2.circlepath",
                         opensUpdate: true, retriesCheck: false)
        case .installed:
            return .init(title: String(localized: "Up to date"), detail: nil,
                         version: installedVersion ?? release?.opencode, icon: "checkmark.circle",
                         opensUpdate: true, retriesCheck: false)
        case .rolledBack:
            return .init(title: String(localized: "Update didn’t finish"),
                         detail: message, version: installedVersion, icon: "arrow.uturn.backward",
                         opensUpdate: true, retriesCheck: false)
        case .failed:
            return .init(title: String(localized: "Update didn’t finish"),
                         detail: message, version: installedVersion, icon: "exclamationmark.triangle",
                         opensUpdate: true, retriesCheck: false)
        }
    }

    // MARK: Lifecycle

    /// Called when the workspace's ordinary reads start working. Checks in the background.
    func setOnline(_ value: Bool) {
        guard !deactivated else { return }
        online = value
        if value { scheduleRefresh() }
    }

    /// Called when the app returns to the foreground. Reconciles a stale status, never blocks.
    func enterForeground() {
        guard !deactivated else { return }
        scheduleRefresh()
    }

    func deactivate() {
        guard !deactivated else { return }
        deactivated = true
        generation &+= 1
        refreshTask?.cancel(); refreshTask = nil
        updateTask?.cancel(); updateTask = nil
        cancelTask?.cancel(); cancelTask = nil
        stopHold(release: true)
    }

    /// A fresh check, for a retry after a failed check.
    func refreshSoon() { scheduleRefresh() }

    private func scheduleRefresh() {
        guard canOfferUpdates, !deactivated, !phase.isUpdating, phase != .installed else { return }
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refresh()
            self.refreshTask = nil
        }
    }

    /// Reads the server status and the newest tested release. Kept off every startup and send path.
    func refresh() async {
        guard canOfferUpdates, !deactivated, !phase.isUpdating, phase != .installed, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let token = generation
        var read: OCServerUpdateStatus
        do {
            read = try await transport.status(api: api)
        } catch {
            if deactivated || token != generation { return }
            guard let failure = error as? OCError else { return }
            if failure.rpcMethodMissing {
                markManual()
                return
            }
            // An old or just-started server may not have loaded the plugin yet.
            guard failure.rpcUnavailable else { return }
            let deadline = ContinuousClock.now + timing.rpcActivationWait
            var resolved: OCServerUpdateStatus?
            while ContinuousClock.now < deadline, !Task.isCancelled, !deactivated {
                do { resolved = try await transport.status(api: api); break } catch {
                    guard let again = error as? OCError else { return }
                    if again.rpcMethodMissing { markManual(); return }
                    guard again.rpcUnavailable else { return }
                }
                do { try await Task.sleep(for: timing.poll) } catch { return }
            }
            guard !deactivated, token == generation else { return }
            if let resolved { read = resolved } else { markManual(); return }
        }
        guard !deactivated, token == generation, !phase.isUpdating, phase != .installed else { return }
        checked = true
        status = read
        if let version = read.opencode { installedVersion = version }
        guard read.managed else {
            markManual()
            return
        }
        // A managed server without its verification key can only be updated by hand.
        guard read.canUpdate == true else {
            markManual()
            return
        }
        // Hold a live call as soon as the server can take updates, before the release check can wait on the network.
        syncCallHold()
        switch read.phase ?? "idle" {
        case "checking", "waiting", "staging", "restarting":
            adoptBusy(read)
        case "rolled_back", "failed":
            let fetched = await loadRelease(minimumKeyGeneration: max(1, read.keyGeneration ?? 1))
            guard !deactivated, token == generation, !phase.isUpdating else { return }
            if let fetched { release = fetched; targetSequence = fetched.sequence }
            activity = [:]
            let decision = release.map { offer(for: $0, installed: read) }
            switch decision {
            case .available?:
                phase = read.phase == "rolled_back" ? .rolledBack : .failed
                message = Self.outcomeMessage(read)
                checkFailed = false
            case .appTooOld?:
                applyAppMinimum(read)
            case .current?:
                if fetched != nil || release != nil { phase = .current; message = nil; checkFailed = false }
            case nil:
                phase = read.phase == "rolled_back" ? .rolledBack : .failed
                message = Self.outcomeMessage(read)
                checkFailed = false
            }
        default:
            let fetched = await loadRelease(minimumKeyGeneration: max(1, read.keyGeneration ?? 1))
            guard !deactivated, token == generation, !phase.isUpdating else { return }
            if let fetched { release = fetched; targetSequence = fetched.sequence }
            activity = [:]
            runningTasks = []
            guard let candidate = release else {
                phase = .current
                message = String(localized: "Couldn’t check for a server update. Try again.")
                checkFailed = true
                syncCallHold()
                return
            }
            switch offer(for: candidate, installed: read) {
            case .available:
                phase = .available
                message = nil
                checkFailed = false
            case .appTooOld:
                applyAppMinimum(read)
            case .current:
                if fetched == nil {
                    phase = .current
                    message = String(localized: "Couldn’t check for a server update. Try again.")
                    checkFailed = true
                } else {
                    phase = .current
                    message = nil
                    checkFailed = false
                }
            }
        }
        syncCallHold()
    }

    private enum Offer: Equatable {
        case available, current, appTooOld
    }

    /// Whether a release is a valid upgrade, following the server's own verifier: a newer sequence,
    /// an engine and listed add-ons that do not go backwards, and an app new enough for the release.
    private func offer(for candidate: OCServerUpdateRelease, installed read: OCServerUpdateStatus) -> Offer {
        guard candidate.sequence > (read.sequence ?? 0) else { return .current }
        if let app = appVersion, !Self.versions(app, atLeast: candidate.appVersion) { return .appTooOld }
        if let engine = read.opencode, !Self.versions(candidate.opencode, atLeast: engine) { return .current }
        let installedAddons = read.addons ?? [:]
        for (id, version) in candidate.addons {
            if let before = installedAddons[id], !Self.versions(version, atLeast: before) { return .current }
        }
        return .available
    }

    /// Dotted numeric versions, missing parts counted as zero. Sequence-only releases still pass when the engine stays the same.
    static func versions(_ lhs: String, atLeast rhs: String) -> Bool {
        let left = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let right = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            if a != b { return a > b }
        }
        return true
    }

    /// The release needs a newer Unbound app than this one. Say so instead of offering an update that cannot install.
    private func applyAppMinimum(_ read: OCServerUpdateStatus) {
        activity = [:]
        checkFailed = true
        if let candidate = release {
            message = String(localized: "Update Unbound to install server version \(candidate.opencode). It needs Unbound \(candidate.appVersion) or later.")
        } else {
            message = String(localized: "Update Unbound to install the newest server version.")
        }
        phase = .current
    }

    /// The server has no managed update plugin (a stock or hand-set-up server): explain manual updates.
    private func markManual() {
        guard !deactivated, !phase.isUpdating, phase != .installed else { return }
        checked = true
        phase = .unmanaged
        release = nil
        targetSequence = nil
        interruptedTitles = []
        activity = [:]
        runningTasks = []
        message = nil
        checkFailed = false
        syncCallHold()
    }

    private func adoptBusy(_ read: OCServerUpdateStatus) {
        switch read.phase {
        case "checking": phase = .requesting
        case "waiting": phase = .waiting
        case "staging": phase = .staging
        case "restarting": phase = .restarting
        default: break
        }
        activity = Self.positive(read.active)
        runningTasks = runningTasksFor?() ?? []
        message = nil
        if targetSequence == nil { targetSequence = release?.sequence }
        if updateTask == nil {
            updateTask = Task { [weak self] in
                guard let self else { return }
                let baseline = self.status
                if self.release == nil {
                    let minimum = max(1, self.status?.keyGeneration ?? 1)
                    if let fetched = await self.loadRelease(minimumKeyGeneration: minimum), !Task.isCancelled {
                        self.release = fetched
                        self.targetSequence = fetched.sequence
                    }
                }
                await self.followUpdate(startedByUs: false, baseline: baseline)
                self.updateTask = nil
            }
        }
    }

    // MARK: Owner actions

    /// The chat notice was dismissed for this release.
    func dismissNotice() {
        guard let sequence = release?.sequence ?? targetSequence else { return }
        dismissedSequence = sequence
        defaults?.set(sequence, forKey: dismissalKey)
    }

    /// Opens the sheet in the given host. Choosing Review in the chat also retires the chat notice.
    func review(from place: OCServerUpdateSheetPlace) {
        guard canOfferUpdates, !deactivated else { return }
        switch phase {
        case .available, .busy, .requesting, .waiting, .staging, .restarting, .reconnecting,
             .installed, .rolledBack, .failed:
            if place == .chat, phase == .available { dismissNotice() }
            sheetPlace = place
        default:
            break
        }
    }

    func sheetClosed(from place: OCServerUpdateSheetPlace) {
        guard sheetPlace == place else { return }
        sheetPlace = .none
        finishSuccessIfNeeded()
    }

    /// Done or Back to chat. A confirmed success becomes the ordinary up-to-date state.
    func done() {
        sheetPlace = .none
        finishSuccessIfNeeded()
    }

    private func finishSuccessIfNeeded() {
        guard phase == .installed else { return }
        phase = .current
        message = nil
        interruptedTitles = []
        checkFailed = false
    }

    /// Update now in the release sheet, Update when they’re done while busy, or Try again after a failure.
    func update() {
        guard canOfferUpdates, !deactivated, updateTask == nil else { return }
        switch phase {
        case .busy:
            startUserUpdate(skipPreflight: true)
        case .available, .failed, .rolledBack:
            guard release != nil else {
                scheduleRefresh()
                return
            }
            startUserUpdate(skipPreflight: false)
        default:
            break
        }
    }

    private func startUserUpdate(skipPreflight: Bool) {
        message = nil
        interruptedTitles = []
        updateTask = Task { [weak self] in
            guard let self else { return }
            await self.runUserUpdate(skipPreflight: skipPreflight)
            self.updateTask = nil
        }
    }

    /// Cancel in the busy sheet leaves the server alone. Cancel while queued asks the server to cancel
    /// and waits for its status to confirm, so a refused or lost cancel never claims success.
    func cancel() {
        guard canOfferUpdates, !deactivated else { return }
        switch phase {
        case .busy:
            activity = [:]
            runningTasks = []
            message = nil
            let installedSequence = status?.sequence ?? 0
            phase = (release.map { $0.sequence > installedSequence } ?? true) ? .available : .current
        case .requesting, .waiting, .staging:
            guard cancelTask == nil else { return }
            cancelTask = Task { [weak self] in
                guard let self else { return }
                _ = try? await self.transport.cancel(api: self.api)
                self.cancelTask = nil
                if self.updateTask == nil, !self.deactivated {
                    await self.refresh()
                }
            }
        default:
            break
        }
    }

    // MARK: The update flow

    private func runUserUpdate(skipPreflight: Bool) async {
        if !skipPreflight {
            var preview: [String: Int]?
            do { preview = mergedActivity(try await transport.preflight(api: api)) } catch { preview = nil }
            if Task.isCancelled || deactivated { return }
            if let preview, !preview.isEmpty {
                // Work is running: show it and send nothing until the owner chooses to wait for it.
                activity = preview
                runningTasks = runningTasksFor?() ?? []
                phase = .busy
                return
            }
        }
        activity = [:]
        runningTasks = []
        // The last outcome from before this request. An unchanged copy of it is not this update's result.
        let baseline = status
        phase = .requesting
        let accepted = await requestAccepted(baseline: baseline)
        if Task.isCancelled || deactivated { return }
        guard accepted else {
            phase = .failed
            message = String(localized: "Unbound couldn’t confirm the server received the update request. Check Settings before trying again.")
            return
        }
        await followUpdate(startedByUs: true, baseline: baseline)
    }

    /// Sends the fixed request with no version or command. If the connection drops before the
    /// answer, checks the server status before repeating; the server coalesces a repeated marker.
    private func requestAccepted(baseline: OCServerUpdateStatus?) async -> Bool {
        for _ in 0..<2 {
            if Task.isCancelled || deactivated { return false }
            do {
                let requested = try await transport.request(api: api)
                if deactivated { return false }
                if requested { return true }
                // The server answered that it did not take the request. Look before deciding.
                if let read = try? await transport.status(api: api), read.managed, moved(read, from: baseline) {
                    status = read
                    return true
                }
                return false
            } catch {
                if deactivated { return false }
                if await statusMovedAfterLostRequest(baseline: baseline) { return true }
            }
        }
        return false
    }

    /// Whether a status shows a change since the baseline. A copied old outcome is not a change.
    private func moved(_ read: OCServerUpdateStatus, from baseline: OCServerUpdateStatus?) -> Bool {
        guard read.managed else { return false }
        switch read.phase ?? "idle" {
        case "checking", "waiting", "staging", "restarting":
            return true
        case "installed":
            return reachedTarget(read)
        case "rolled_back", "failed":
            return !sameOutcome(read, as: baseline)
        default:
            return false
        }
    }

    /// An installed status counts only once it carries the release sequence being installed.
    private func reachedTarget(_ read: OCServerUpdateStatus) -> Bool {
        guard let target = release?.sequence ?? targetSequence else { return true }
        return (read.sequence ?? 0) >= target
    }

    /// Whether the read is the same old terminal status captured before this request.
    private func sameOutcome(_ read: OCServerUpdateStatus, as baseline: OCServerUpdateStatus?) -> Bool {
        guard let baseline, let phase = baseline.phase, ["installed", "rolled_back", "failed"].contains(phase) else { return false }
        return read.phase == baseline.phase && read.message == baseline.message && read.sequence == baseline.sequence
    }

    private func statusMovedAfterLostRequest(baseline: OCServerUpdateStatus?) async -> Bool {
        let deadline = ContinuousClock.now + timing.ambiguousWait
        while ContinuousClock.now < deadline, !Task.isCancelled, !deactivated {
            if let read = try? await transport.status(api: api), moved(read, from: baseline) {
                status = read
                if read.phase == "checking" { phase = .requesting }
                return true
            }
            do { try await Task.sleep(for: timing.poll) } catch { return false }
        }
        return false
    }

    private func followUpdate(startedByUs: Bool, baseline: OCServerUpdateStatus?) async {
        let began = ContinuousClock.now
        var droppedAt: ContinuousClock.Instant?
        var failures = 0
        var sawStarted = false
        var idleSince: ContinuousClock.Instant?
        let baselineIsOutcome = baseline.map { ["installed", "rolled_back", "failed"].contains($0.phase ?? "") } ?? false
        while !Task.isCancelled, !deactivated {
            do {
                let read = try await transport.status(api: api)
                if deactivated || Task.isCancelled { return }
                if !read.managed {
                    // The plugin may not answer for a moment while OpenCode restarts.
                    failures += 1
                    if droppedAt == nil { droppedAt = .now }
                    if failures >= 2 || phase == .restarting { phase = .reconnecting }
                } else {
                    droppedAt = nil
                    failures = 0
                    checked = true
                    status = read
                    if let version = read.opencode { installedVersion = version }
                    syncCallHold()
                    switch read.phase ?? "idle" {
                    case "checking":
                        sawStarted = true
                        idleSince = nil
                        phase = .requesting
                    case "waiting":
                        sawStarted = true
                        idleSince = nil
                        phase = .waiting
                        activity = Self.positive(read.active)
                        runningTasks = runningTasksFor?() ?? []
                    case "staging":
                        sawStarted = true
                        idleSince = nil
                        phase = .staging
                        activity = Self.positive(read.active)
                        runningTasks = []
                    case "restarting":
                        sawStarted = true
                        idleSince = nil
                        phase = .restarting
                    case "installed" where reachedTarget(read):
                        await finishInstalled(read)
                        return
                    case "rolled_back" where sawStarted || !sameOutcome(read, as: baseline):
                        phase = .rolledBack
                        message = Self.outcomeMessage(read)
                        activity = [:]
                        runningTasks = []
                        return
                    case "failed" where sawStarted || !sameOutcome(read, as: baseline):
                        phase = .failed
                        message = Self.outcomeMessage(read)
                        activity = [:]
                        runningTasks = []
                        return
                    default:
                        // Idle, or an installed/failed/rolled-back status left over from before this request.
                        if sawStarted || !startedByUs {
                            resolveIdleAfterUpdate(read)
                            return
                        }
                        // The server may not have picked up the request yet.
                        if idleSince == nil { idleSince = .now }
                        if let idleSince, ContinuousClock.now - idleSince >= timing.idleGrace {
                            if baselineIsOutcome {
                                // Still showing the old outcome: say it could not be confirmed, never that it succeeded.
                                phase = .failed
                                message = String(localized: "Unbound couldn’t confirm the server started the update. Check Settings before trying again.")
                                activity = [:]
                                runningTasks = []
                            } else {
                                resolveIdleAfterUpdate(read)
                            }
                            return
                        }
                    }
                }
            } catch {
                if deactivated || Task.isCancelled { return }
                failures += 1
                if droppedAt == nil { droppedAt = .now }
                if failures >= 2 || phase == .restarting { phase = .reconnecting }
                if let droppedAt, ContinuousClock.now - droppedAt >= timing.reconnectBudget {
                    phase = .failed
                    message = String(localized: "Unbound couldn’t reconnect to the server after the update restarted. Check the server, then try again.")
                    activity = [:]
                    runningTasks = []
                    return
                }
            }
            if ContinuousClock.now - began >= timing.updateBudget {
                phase = .failed
                message = String(localized: "The update is taking longer than expected. Check Settings again.")
                activity = [:]
                runningTasks = []
                return
            }
            let wait = failures > 0 || phase == .reconnecting ? timing.reconnectPoll : timing.poll
            do { try await Task.sleep(for: wait) } catch { return }
        }
    }

    private func finishInstalled(_ read: OCServerUpdateStatus) async {
        status = read
        checked = true
        installedVersion = read.opencode ?? release?.opencode ?? installedVersion
        targetSequence = release?.sequence ?? read.sequence ?? targetSequence
        activity = [:]
        runningTasks = []
        if let ids = read.interrupted {
            if ids.isEmpty {
                // Confirmed: the server claimed no conversation was interrupted.
                interruptedTitles = []
                message = nil
            } else {
                // Resolve every claimed session, including ones that resumed after the restart, before saying it is done.
                interruptedTitles = await resolvedTitles(ids)
                message = nil
            }
        } else {
            // The server could not check. Never say every chat was safe.
            interruptedTitles = []
            message = String(localized: "Unbound couldn’t check whether any work was interrupted during the restart. Look for anything that didn’t finish.")
        }
        phase = .installed
    }

    private func resolvedTitles(_ ids: [String]) async -> [String] {
        let fallback = ids.map { _ in String(localized: "A conversation") }
        guard let resolve = resolveTitles else { return fallback }
        let budget = timing.titleResolveBudget
        let resolved: [String] = await withTaskGroup(of: [String]?.self) { group in
            group.addTask { await resolve(ids) }
            group.addTask {
                try? await Task.sleep(for: budget)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? []
        }
        return resolved.count == ids.count ? resolved : fallback
    }

    private func resolveIdleAfterUpdate(_ read: OCServerUpdateStatus) {
        status = read
        checked = true
        activity = [:]
        runningTasks = []
        message = nil
        if let version = read.opencode { installedVersion = version }
        if let candidate = release {
            switch offer(for: candidate, installed: read) {
            case .available:
                phase = .available
                checkFailed = false
            case .appTooOld:
                applyAppMinimum(read)
            case .current:
                phase = .current
                checkFailed = false
            }
            return
        }
        let installedSequence = read.sequence ?? 0
        if let target = targetSequence, target > installedSequence {
            phase = .available
        } else {
            phase = .current
        }
    }

    private func loadRelease(minimumKeyGeneration: Int) async -> OCServerUpdateRelease? {
        try? await transport.release(minimumKeyGeneration: max(1, minimumKeyGeneration))
    }

    private func mergedActivity(_ counts: [String: Int]) -> [String: Int] {
        var result = Self.positive(counts)
        if hasLiveCall?() == true { result["calls"] = max(result["calls"] ?? 0, 1) }
        return result
    }

    private static func positive(_ counts: [String: Int]?) -> [String: Int] {
        (counts ?? [:]).filter { $0.value > 0 }
    }

    private static func outcomeMessage(_ read: OCServerUpdateStatus) -> String {
        let server = read.message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !server.isEmpty { return server }
        // Rollback is only ever shown here, when the server's status says it confirmed the rollback.
        return read.phase == "rolled_back"
            ? String(localized: "The update didn’t start. OpenCode is back on the previous version.")
            : String(localized: "The update didn’t finish.")
    }

    // MARK: Live-call hold lease

    /// A live voice call starts or ends. Never awaited by the call, so voice is never delayed.
    func setCallActive(_ active: Bool) {
        guard !deactivated else { return }
        callActive = active
        syncCallHold()
    }

    private func syncCallHold() {
        guard !deactivated else { return }
        let shouldHold = callActive && status?.managed == true && status?.canUpdate == true && !isLocal
        if shouldHold {
            guard holdTask == nil else { return }
            let id = UUID()
            callLeaseID = id
            holdTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled, !self.deactivated {
                    _ = try? await self.transport.holdCall(api: self.api, id: id, active: true)
                    do { try await Task.sleep(for: self.timing.holdInterval) } catch { return }
                }
            }
        } else {
            stopHold(release: true)
        }
    }

    private func stopHold(release: Bool) {
        let id = callLeaseID
        holdTask?.cancel()
        holdTask = nil
        callLeaseID = nil
        guard release, let id else { return }
        let transport = self.transport
        let api = self.api
        Task { _ = try? await transport.holdCall(api: api, id: id, active: false) }
    }
}

/// Reads the controller inside the sheet so every phase and running row redraws in place.
private struct OCServerUpdateSheetContent: View {
    let controller: OCServerUpdateController
    let serverName: String

    var body: some View {
        OCServerUpdateSheet(phase: controller.phase,
                            serverName: serverName,
                            installedVersion: controller.installedVersion,
                            release: controller.release,
                            activity: controller.activity,
                            runningTasks: controller.runningTasks,
                            interruptedTitles: controller.interruptedTitles,
                            message: controller.message,
                            update: { controller.update() },
                            cancel: { controller.cancel() },
                            done: { controller.done() })
    }
}

/// Presents the update sheet for one host, bound to that host's place only.
private struct OCServerUpdateSheetHost: ViewModifier {
    let controller: OCServerUpdateController?
    let serverName: String
    let place: OCServerUpdateSheetPlace

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { controller?.sheetPlace == place },
                                        set: { shown in if !shown { controller?.sheetClosed(from: place) } }),
                   onDismiss: { controller?.sheetClosed(from: place) }) {
                if let controller {
                    OCServerUpdateSheetContent(controller: controller, serverName: serverName)
                }
            }
    }
}

extension View {
    /// Hosts the server update sheet for this screen's place.
    func ocServerUpdateSheet(_ controller: OCServerUpdateController?, serverName: String,
                             place: OCServerUpdateSheetPlace) -> some View {
        modifier(OCServerUpdateSheetHost(controller: controller, serverName: serverName, place: place))
    }
}

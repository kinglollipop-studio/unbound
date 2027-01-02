import Foundation
import Observation

/// What the floating window shows. It is a model of its own, so a new picture never redraws the conversation behind it.
@MainActor @Observable
final class OCWatch {
    struct Owner: Equatable, Sendable {
        /// The conversation the owner knows. A worker's window carries its conversation's name.
        let rootID: String
        let name: String
        /// Distinguishes two screen-using workers in the same conversation.
        let sessionName: String
        /// The worker's own conversation and those above it, nearest first.
        let line: [String]
        /// The Watch label needs a real title, not a directory or placeholder.
        let watchTitle: String?
        let watchTask: String?
    }

    private(set) var log = OCWatchLog()
    private(set) var owners: [String: Owner] = [:]
    /// The conversation whose larger view is open.
    var opened: String? { didSet { schedule() } }
    var screenPickerRequests = 0
    var picker: OCWatchPickerPresentation?
    private(set) var foregroundRequests = 0
    /// The owner has the server's Chrome, from Take over until Done.
    private(set) var turn: OCServerChromeTurn?
    @ObservationIgnored private var takesOverNext: (screen: OCServerScreen, ask: OCTakeoverAsk?)?

    @ObservationIgnored private let client: OCSessionClient
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var reads: Set<String> = []
    /// Stopping a worker wakes the conversation above it, which could try again.
    @ObservationIgnored private var keepStopped: [String: Date] = [:]

    /// Which buttons a message to a conversation asks for.
    @ObservationIgnored var offers: @MainActor (String) -> OCOfferStyle = { _ in .off }
    @ObservationIgnored var pendingTakeovers: @MainActor () -> [OCTakeoverAsk] = { [] }

    init(client: OCSessionClient) { self.client = client }

    var current: OCWatchUse? { log.current }

    func accept(_ kind: String, _ data: OCValue, now: Date = .now) {
        if kind == "server.connected" {
            log.reconnected()
            return schedule()
        }
        guard OCWatchLog.follows(kind) else { return }
        if kind == "session.execution.started", let id = data["sessionID"].string,
           let until = keepStopped.removeValue(forKey: id), until > now {
            Task { _ = try? await client.abort(id) }
        }
        var next = log
        next.accept(kind, data, now: now)
        guard next != log else { return }
        log = next
        if let id = data["sessionID"].string, let use = next[id] {
            readOwner(id)
            if use.place == .serverChrome, case .paused = use.phase { tellTurn(id) }
        }
        schedule()
    }

    func hide(_ use: OCWatchUse) { log.hidePicture(use.id) }

    func hideShared(_ screen: String, sessions: [String]) { log.hideShared(screen, sessions: sessions) }

    func stop(_ use: OCWatchUse) async {
        guard use.phase != .stopping, !use.isOver else { return }
        log.markStopping(use.id)
        let above = (owners[use.id]?.line ?? []).filter { $0 != use.id }
        for id in above { keepStopped[id] = .now.addingTimeInterval(4) }
        do {
            // OpenCode reports the end with an event. Only that event says "Stopped".
            let interrupted = try await client.abort(use.id)
            for id in above { _ = try await client.abort(id) }
            if !interrupted { log.end(use.id, .finished, .now) }
            schedule()
        } catch {
            log.stopFailed(use.id, "Couldn’t stop it. Check the connection and try again.")
            schedule()
        }
    }

    /// Asks the server, because the event that ends a conversation can be missed. Its window ends here too then.
    func stillWorks(_ id: String) async throws -> Bool { try await stillWorks([id]) }

    func stillWorks(_ ids: [String]) async throws -> Bool {
        let observing = ids.compactMap { log[$0] }.filter { !$0.isOver }
        guard !observing.isEmpty else { return false }
        let active = try await client.active()
        var working = false
        var ended = false
        for use in observing {
            guard let current = log[use.id], !current.isOver else { continue }
            if active[use.id] != nil || current.changedAt != use.changedAt { working = true }
            else {
                log.end(use.id, current.phase == .stopping ? .stopped("Stopped") : .finished, .now)
                ended = true
            }
        }
        if ended { schedule() }
        return working
    }

    func close() {
        clock?.cancel()
        clock = nil
        opened = nil
        endTurn()
        log = OCWatchLog()
    }

    func readOwner(_ id: String) {
        guard owners[id] == nil, reads.insert(id).inserted else { return }
        Task { [weak self] in
            _ = await self?.owner(of: id)
            self?.reads.remove(id)
        }
    }

    /// The conversation that a session belongs to. Nil when the server doesn't answer.
    func owner(of id: String) async -> Owner? {
        if let known = owners[id] { return known }
        var line: [String] = []
        var next: String? = id
        var top: OCSession?
        var sessionName: String?
        var taskTitle: String?
        while let current = next, !line.contains(current), line.count < 6 {
            // A name read halfway up would be the wrong one, so ask again next time.
            guard let session = try? await client.session(current) else { return nil }
            if line.isEmpty {
                sessionName = session.displayName
                taskTitle = Self.named(session)
            }
            line.append(current)
            top = session
            next = session.parentID
        }
        guard let top else { return nil }
        // Keep the bounded ancestry for existing controls, but don't name a root we haven't reached.
        let owner = Owner(rootID: top.id, name: top.displayName, sessionName: sessionName ?? top.displayName, line: line,
                          watchTitle: next == nil ? Self.named(top) : nil,
                          watchTask: next == nil && top.id != id ? taskTitle : nil)
        owners[id] = owner
        return owner
    }

    private static func named(_ session: OCSession) -> String? {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? nil : title
    }

    // MARK: The server's Chrome and desktop

    /// Take over from the Computer page or from the window. The larger view has to close before the screen can open.
    /// With `ask`, a conversation is waiting for the owner, and hears from Done that they are finished.
    func takeOver(_ screen: OCServerScreen = .chrome, in directory: String, ask: OCTakeoverAsk? = nil) {
        guard turn == nil else { return }
        let server = OCServerChromeClient(api: client.api, directory: directory)
        if opened != nil {
            takesOverNext = (screen, ask)
            opened = nil
        } else if screen == .desktop || ask != nil {
            turn = OCServerChromeTurn(screen: screen, client: server, sessions: client, ask: ask)
        } else {
            turn = OCServerChromeTurn(client: server, sessions: client, offers: offers) { [weak self] in
                guard let self, let user = await serverChromeUser(in: directory),
                      !hasPendingChromeRequest(from: user) else { return nil }
                return user
            }
        }
    }

    func largerViewClosed(directory: String?) {
        guard let next = takesOverNext else { return }
        takesOverNext = nil
        if let directory { takeOver(next.screen, in: directory, ask: next.ask) }
    }

    /// A genuine end (Done, an explicit dismissal, navigation away or a disconnect).
    /// Layout changes such as folding, unfolding or rotating never call this.
    /// Leaving is idempotent, so a repeated end never releases Chrome twice.
    func endTurn(_ ending: OCServerChromeTurn? = nil) {
        if let ending, turn !== ending { return }
        guard let ending = turn else { return }
        turn = nil
        Task { await ending.leave() }
    }

    /// A notification opened its request at the front of the app, over any floating
    /// detail sheet, picker or takeover cover.
    func bringToFront() {
        takesOverNext = nil
        opened = nil
        picker = nil
        endTurn()
        foregroundRequests += 1
    }

    private func tellTurn(_ id: String) {
        guard let turn else { return }
        Task {
            let user = await chromeUser(id)
            guard !hasPendingChromeRequest(from: user) else { return }
            turn.turnedAway(user)
        }
    }

    private func hasPendingChromeRequest(from user: OCServerChromeTurn.Paused) -> Bool {
        pendingTakeovers().contains { $0.screen == .chrome && ($0.belongs(to: user.sessionID) || $0.belongs(to: user.rootID)) }
    }

    /// The conversation that is in the server's Chrome now, or was a moment ago.
    func serverChromeUser(in directory: String) async -> OCServerChromeTurn.Paused? {
        if let use = log.uses.last(where: { $0.place == .serverChrome && !$0.isOver }) {
            return await chromeUser(use.id, inStep: use.running)
        }
        // This app may have started after the conversation did.
        if let status = try? await OCServerChromeClient(api: client.api, directory: directory).status(),
           let last = status.lastSession, let at = status.lastUse, at > .now.addingTimeInterval(-90),
           let active = try? await client.active(), active[last] != nil {
            return await chromeUser(last)
        }
        return nil
    }

    private func chromeUser(_ id: String, inStep: Bool = false) async -> OCServerChromeTurn.Paused {
        let owner = await owner(of: id)
        return .init(sessionID: id, rootID: owner?.rootID ?? id, name: owner?.name ?? "The conversation", inStep: inStep)
    }

    private func schedule() {
        clock?.cancel()
        guard let next = log.nextChange(keeping: opened) else { return }
        clock = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.1, next.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            log.expire(now: .now, keeping: opened)
            schedule()
        }
    }
}

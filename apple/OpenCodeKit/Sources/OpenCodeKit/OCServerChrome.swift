import Foundation
import Observation

/// What the owner can take over on the server.
enum OCServerScreen: Sendable {
    /// The Chrome that conversations use.
    case chrome
    /// Everything else. Conversations have no tool for it, so nobody has to be kept out or stopped.
    case desktop

    var name: String { self == .chrome ? "Chrome" : "the desktop" }
}

/// A step on the server's screen that a conversation needs the owner for. It waits until they are done.
struct OCTakeoverAsk: Identifiable, Hashable, Sendable {
    let id: String
    let sessionID: String
    /// The conversation the owner sees when one of its workers asked.
    let rootID: String
    let screen: OCServerScreen
    let title: String
    let reason: String

    init?(_ native: OCValue) {
        guard let id = native["id"].string, let sessionID = native["sessionID"].string, let title = native["title"].string else { return nil }
        switch native["screen"].string {
        case "chrome": screen = .chrome
        case "desktop": screen = .desktop
        default: return nil
        }
        self.id = id
        self.sessionID = sessionID
        self.title = title
        rootID = native["rootID"].string ?? sessionID
        reason = native["reason"].string ?? ""
    }

    func belongs(to session: String) -> Bool { rootID == session || sessionID == session }
}

/// A Mac whose screen the server can pass on.
struct OCMacScreen: Equatable, Sendable {
    let token: String
    let name: String?

    /// Whether this is the Mac that a conversation uses. When only one of them has a name, it could be another one.
    func shows(_ place: String?) -> Bool {
        func plain(_ name: String?) -> String? { name?.lowercased().filter { $0.isLetter || $0.isNumber } }
        return plain(place) == plain(name)
    }
}

/// The Chrome that runs on the server. Unbound's plugin there keeps conversations out while the owner has it.
struct OCServerChromeClient: Sendable {
    static let pluginID = "unbound.server-chrome"
    /// The view has an address of its own beside OpenCode's.
    static let port = 17423

    struct Status: Equatable, Sendable {
        var running = false
        /// The server's own desktop can be opened too.
        var desktop = false
        var heldUntil: Date?
        var lastSession: String?
        var lastUse: Date?
    }

    struct Hold: Equatable, Sendable {
        let token: String
        let until: Date
    }

    let api: OCAPI
    let directory: String

    /// Nil when this server has no Chrome for conversations.
    func status() async throws -> Status? {
        do {
            let output = try await call("status")
            return Status(running: output["running"].bool == true, desktop: output["desktop"].bool == true, heldUntil: Self.date(output["heldUntil"]),
                          lastSession: output["lastUse"]["sessionID"].string, lastUse: Self.date(output["lastUse"]["at"]))
        } catch let error as OCError where error.rpcUnavailable {
            return nil
        }
    }

    /// Keeps conversations out for 15 minutes. Repeat it while the owner is there, with the same turn.
    func take(turn: String) async throws -> Hold {
        let output = try await call("take", ["turn": .string(turn)])
        guard let token = output["token"].string, let until = Self.date(output["heldUntil"]) else { throw Self.closed(.chrome) }
        return Hold(token: token, until: until)
    }

    func watch() async throws -> String {
        guard let token = try await call("watch")["token"].string else { throw Self.closed(.chrome) }
        return token
    }

    /// Empty when the server's plugin can't ask, or isn't there.
    func asks() async throws -> [OCTakeoverAsk] {
        do {
            return try await call("asks")["items"].array.compactMap(OCTakeoverAsk.init)
        } catch let error as OCError where error.rpcUnavailable {
            return []
        }
    }

    /// The conversation already heard Done (or was stopped), so a retry has nothing left to tell it.
    static let noLongerWaiting = "The conversation isn’t waiting for this anymore."

    /// Tells the conversation that the owner is done, or that they won't do it now.
    func answer(_ ask: OCTakeoverAsk, done: Bool) async throws {
        guard try await call("answer", ["id": .string(ask.id), "done": .bool(done)])["found"].bool == true else {
            throw OCError(Self.noLongerWaiting)
        }
    }

    func desktop() async throws -> String {
        guard let token = try await call("desktop")["token"].string else { throw Self.closed(.desktop) }
        return token
    }

    /// The live picture of the Mac that conversations use. Nil while the server can't reach that Mac.
    func mac() async throws -> OCMacScreen? {
        let output = try await call("mac")
        return output["token"].string.map { OCMacScreen(token: $0, name: output["name"].string) }
    }

    /// Leaves a newer turn alone.
    func release(turn: String) async throws {
        guard try await call("release", ["turn": .string(turn)])["released"].bool == true else { throw OCError("Chrome wasn’t handed back. Try again.") }
    }

    /// The key stays in the part of the address that a browser never sends.
    static func page(on server: URL, token: String, control: Bool, screen: OCServerScreen = .chrome) -> URL? {
        guard var parts = address(on: server, token: token) else { return nil }
        parts.path = "/server-chrome/index.html"
        parts.fragment = "token=\(token)" + (control ? "&control=1" : "") + (screen == .desktop ? "&desktop=1" : "")
        return parts.url
    }

    /// Where a Mac's screen arrives. The view's own page connects the same way.
    static func stream(on server: URL, token: String) -> URL? {
        guard var parts = address(on: server, token: token) else { return nil }
        parts.scheme = "wss"
        parts.path = "/server-chrome/websockify"
        parts.query = "token=\(token)"
        return parts.url
    }

    private static func address(on server: URL, token: String) -> URLComponents? {
        guard token.utf8.count >= 16, token.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) }),
              var parts = URLComponents(url: server, resolvingAgainstBaseURL: false), parts.scheme == "https",
              parts.host?.isEmpty == false else { return nil }
        parts.port = port
        parts.query = nil
        parts.fragment = nil
        return parts
    }

    private static func closed(_ screen: OCServerScreen) -> OCError {
        OCError(screen == .chrome ? "Chrome isn’t running on the server." : "The desktop isn’t running on the server.")
    }

    private static func date(_ value: OCValue) -> Date? {
        value.int.map { Date(timeIntervalSince1970: Double($0) / 1_000) }
    }

    private func call(_ method: String, _ input: OCValue = [:]) async throws -> OCValue {
        try await api.send("POST", "/api/rpc/\(Self.pluginID)/\(method)", body: ["input": input],
                           query: OCAPI.location(directory))["output"]
    }
}

/// The owner's turn at the server's Chrome or desktop, from Take over to Done.
@MainActor @Observable
final class OCServerChromeTurn: Identifiable {
    /// A conversation that was using Chrome when the owner took over.
    struct Paused: Equatable, Sendable {
        /// The conversation or worker that was in Chrome.
        let sessionID: String
        /// The conversation the owner knows. It is told when it can carry on, and starts its worker again itself.
        let rootID: String
        let name: String
        /// A step of it runs in Chrome right now. Between two steps it may be busy with something else.
        var inStep = false
    }

    /// What that conversation does while the owner has Chrome.
    enum Standing: Equatable, Sendable {
        /// The owner's turn stopped it.
        case stopped
        /// It works on, only without Chrome.
        case working
        /// It wanted Chrome, was turned away and waits to hear that it can come back.
        case waiting
    }

    enum Phase: Equatable { case starting, using, ending, over, failed(String) }

    private(set) var phase = Phase.starting
    private(set) var page: URL?
    private(set) var paused: Paused?
    private(set) var standing = Standing.stopped
    /// The last try to keep or hand back Chrome failed. Chrome is still the owner's.
    private(set) var issue: String?
    /// The conversation that asked still hasn't heard the owner is done, so Done can be tried again.
    private(set) var unansweredAsk: OCTakeoverAsk?
    /// A carry-on message that failed after Chrome was freed, kept so an ask retry doesn't hide it.
    private(set) var carryOnIssue: String?
    /// A Done retry is on its way, so a second tap waits.
    private(set) var retryingAnswer = false

    let screen: OCServerScreen
    /// The conversation that asked for this turn. It waits by itself, so it is never stopped.
    let ask: OCTakeoverAsk?

    @ObservationIgnored private var renewal: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var closingTask: Task<Void, Never>?
    @ObservationIgnored private var releaseTask: Task<Bool, Never>?
    @ObservationIgnored private let client: OCServerChromeClient
    /// A screen that was left early can say goodbye after the next one opened. The server tells them apart by this.
    @ObservationIgnored private let turn = UUID().uuidString
    @ObservationIgnored private let sessions: OCSessionClient
    @ObservationIgnored private let using: @MainActor () async -> Paused?
    @ObservationIgnored private let every: Duration
    @ObservationIgnored private let offers: @MainActor (String) -> OCOfferStyle

    static let carryOn = "I’m done with Chrome, so you can use it again. Look at the page first, because I may have changed it, then carry on with what you were doing."

    init(screen: OCServerScreen = .chrome, client: OCServerChromeClient, sessions: OCSessionClient,
         ask: OCTakeoverAsk? = nil, every: Duration = .seconds(300),
         offers: @escaping @MainActor (String) -> OCOfferStyle = { _ in .off }, using: @escaping @MainActor () async -> Paused? = { nil }) {
        self.screen = screen
        self.ask = ask
        self.client = client
        self.sessions = sessions
        self.every = every
        self.offers = offers
        self.using = using
    }

    func run() async {
        if phase == .ending { await closingTask?.value; return }
        guard phase != .over else { return }
        // The owner can leave this screen and come back to it. The hold may have run out meanwhile.
        if page == nil { await ensureStart() } else { await renew() }
        while !Task.isCancelled, phase != .over, phase != .ending {
            do { try await Task.sleep(for: every) } catch { return }
            await renew()
        }
    }

    private func ensureStart() async {
        guard phase == .starting else { return }
        if startTask == nil {
            startTask = Task { @MainActor [self] in await performStart() }
        }
        let work = startTask
        await work?.value
    }

    /// Keeps Chrome the owner's. Also gets the new key when the server's view restarted.
    func renew() async {
        if renewal == nil {
            guard phase == .using else { return }
            renewal = Task {
                await hold()
                renewal = nil
            }
        }
        await renewal?.value
    }

    private func hold() async {
        do {
            let address = try await open()
            // Done was pressed meanwhile. It waits for this before it gives Chrome back.
            guard phase == .using else { return }
            if let address, address != page { page = address }
            issue = nil
        } catch {
            guard phase == .using else { return }
            issue = screen == .chrome ? "Couldn’t reach the server to keep Chrome yours." : "Couldn’t reach the server."
        }
    }

    /// Gets the key to the picture, and keeps conversations out of Chrome.
    private func open() async throws -> URL? {
        let token = switch screen {
        case .chrome: try await client.take(turn: turn).token
        case .desktop: try await client.desktop()
        }
        return OCServerChromeClient.page(on: client.api.baseURL, token: token, control: true, screen: screen)
    }

    private func release() async throws {
        if screen == .chrome { try await client.release(turn: turn) }
    }

    func retry() async {
        guard phase != .ending, phase != .over else { return }
        phase = .starting
        issue = nil
        await ensureStart()
    }

    private func performStart() async {
        defer { startTask = nil }
        do {
            // Ask first who is using Chrome, keep everyone out, and then stop that conversation.
            let user = await using()
            guard phase == .starting else { return }
            guard let address = try await open() else {
                throw OCError("The server’s screen opens over your private network only. Connect with the server’s own address.")
            }
            guard phase == .starting else { return }
            if let user, paused == nil { await makeRoom(user) }
            guard phase == .starting else { return }
            page = address
            phase = .using
        } catch {
            if Task.isCancelled || phase != .starting { return }
            phase = .failed((error as? OCError)?.errorDescription ?? "Couldn’t open \(screen.name) on the server.")
        }
    }

    /// Stops the conversation only in the middle of a step in Chrome. Its other work isn't in the owner's way.
    private func makeRoom(_ user: Paused) async {
        guard user.inStep else {
            standing = .working
            paused = user
            return
        }
        do {
            // One that had already finished has nothing to carry on with.
            guard try await sessions.abort(user.sessionID) else { return }
            standing = .stopped
        } catch {
            standing = .working
        }
        paused = user
    }

    /// The server turned a conversation away from Chrome. It waits now, so it has to hear when the owner is done.
    func turnedAway(_ user: Paused) {
        guard screen == .chrome, phase == .using, ask?.belongs(to: user.rootID) != true,
              paused == nil || (paused?.rootID == user.rootID && standing == .working) else { return }
        paused = user
        standing = .waiting
    }

    private enum CloseReason {
        case done(carryOn: Bool)
        case leave(fromStart: Bool)
    }

    /// The owner left the screen without pressing Done. Keeps the wrappers that only start the shared close.
    func abandon() {
        Task { _ = await leave() }
    }

    /// Waits for Done if it came first, otherwise releases Chrome and ends the turn.
    /// Returns true only when the screen may close: finished cleanly, or abandoned.
    @discardableResult
    func leave() async -> Bool {
        if let closingTask {
            await closingTask.value
            return phase == .over && issue == nil && unansweredAsk == nil
        }
        switch phase {
        case .over:
            return issue == nil && unansweredAsk == nil
        case .ending:
            return false
        case .starting, .failed, .using:
            let fromStart = phase != .using
            phase = .ending
            let task = Task { @MainActor [self] in await performClose(.leave(fromStart: fromStart)) }
            closingTask = task
            await task.value
            if fromStart { return phase == .over }
            return phase == .over && issue == nil && unansweredAsk == nil
        }
    }

    /// Gives Chrome back, and lets the conversation that was using it carry on when the owner wants that.
    func finish(carryOn: Bool) async {
        if let closingTask {
            await closingTask.value
            return
        }
        guard phase == .using else { return }
        phase = .ending
        issue = nil
        let task = Task { @MainActor [self] in await performClose(.done(carryOn: carryOn)) }
        closingTask = task
        await task.value
    }

    /// One release for Done and leaving together. The first caller decides what happens after it.
    private func sharedRelease() async -> Bool {
        if let releaseTask { return await releaseTask.value }
        let task = Task { @MainActor [self] in
            // A renewal that reaches the server after the release would lock the conversation out again.
            await renewal?.value
            do {
                try await release()
                return true
            } catch {
                return false
            }
        }
        releaseTask = task
        let released = await task.value
        if !released { releaseTask = nil }
        return released
    }

    private func performClose(_ reason: CloseReason) async {
        defer { if phase == .using { closingTask = nil } }
        switch reason {
        case .leave(let fromStart):
            // Leaving while Chrome is opening waits for the take to finish before releasing it.
            let opening = startTask
            await opening?.value
            let released = await sharedRelease()
            if fromStart {
                phase = .over
                if !released { issue = "Couldn’t give Chrome back." }
                return
            }
            if released {
                phase = .over
            } else {
                phase = .using
                issue = "Couldn’t hand Chrome back. Try again."
            }
        case .done(let carryOn):
            guard await sharedRelease() else {
                phase = .using
                issue = "Couldn’t hand Chrome back. Try again."
                return
            }
            if let ask {
                do {
                    try await client.answer(ask, done: true)
                    unansweredAsk = nil
                } catch {
                    unansweredAsk = ask
                    issue = (error as? OCError)?.errorDescription ?? "The conversation didn’t hear that you’re done."
                }
            }
            if carryOn, let paused {
                do {
                    _ = try await sessions.send(paused.rootID, messageID: OCSessionClient.newMessageID(), text: Self.carryOn,
                                                offers: offers(paused.rootID))
                } catch {
                    let message = "Chrome is free again, but \(paused.name) didn’t get the message to carry on. Send it one yourself."
                    carryOnIssue = message
                    issue = [issue, message].compactMap { $0 }.joined(separator: "\n")
                    phase = .over
                    return
                }
            }
            phase = .over
        }
    }

    /// Tells the conversation that asked again after Done couldn't reach it.
    func retryAnswer() async {
        guard let ask = unansweredAsk, !retryingAnswer else { return }
        retryingAnswer = true
        defer { retryingAnswer = false }
        do {
            try await client.answer(ask, done: true)
            unansweredAsk = nil
            issue = carryOnIssue
        } catch {
            let message = (error as? OCError)?.errorDescription ?? "The conversation didn’t hear that you’re done."
            if message == OCServerChromeClient.noLongerWaiting {
                // The first answer reached the server even though its reply was lost.
                unansweredAsk = nil
                issue = carryOnIssue
            } else {
                issue = [carryOnIssue, message].compactMap { $0 }.joined(separator: "\n")
            }
        }
    }
}

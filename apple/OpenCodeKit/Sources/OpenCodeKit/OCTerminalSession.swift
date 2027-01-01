import Foundation
import Observation

@MainActor
protocol OCTerminalSocket: AnyObject {
    func resume()
    func receive() async throws -> URLSessionWebSocketTask.Message
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: OCTerminalSocket {}

@MainActor
protocol OCTerminalBackend {
    func running() async throws -> [OCPty.Shell]
    func create(connectingTo destination: OCPty.SSHDestination?, title: String) async throws -> String
    func connect(_ id: String, after cursor: Int?) throws -> any OCTerminalSocket
    func resize(_ id: String, to size: OCPty.Size) async throws
    func status(_ id: String) async throws -> OCPty.Status
    func remove(_ id: String) async throws
}

extension OCPty: OCTerminalBackend {
    func connect(_ id: String, after cursor: Int?) throws -> any OCTerminalSocket { try socket(id, after: cursor) }
}

/// One OpenCode shell. Leaving the screen or the app only drops the connection;
/// the shell runs until it exits or the owner ends it.
@MainActor @Observable
final class OCTerminalSession: Identifiable {
    private static let transcriptLimit = 512 * 1024
    private static let interruptedInput = "The connection dropped. Check your last command before repeating it."

    enum State: Equatable {
        case starting
        /// The shell runs, but this device is not connected to it.
        case paused
        case attaching
        case live
        /// The connection closed. Asking OpenCode what became of the shell.
        case checking
        case unconfirmed
        case ended(String)
    }

    let id = UUID()
    let destination: OCPty.SSHDestination?
    let display = TerminalDisplay()
    private let pty: any OCTerminalBackend
    private let retryDelay: Duration
    private let onLoginExit: ((OCPty.Status) -> Void)?
    private(set) var state: State
    private(set) var hasTranscript = false
    private(set) var busy = false
    /// Something the owner should know that does not stop the shell.
    var notice: String?
    /// The view that shows the shell. A second one takes over instead of sharing it.
    private(set) var viewer: UUID?

    private(set) var ptyID: String?
    fileprivate var onCreated: ((String) -> Void)?
    @ObservationIgnored private weak var shells: OCTerminalShells?
    private var creationTitle: String { "Unbound \(id.uuidString)" }
    private var awaitingCreation: Bool
    private var removalFailed = false
    private var displayReady = false
    private var cursor: Int?
    @ObservationIgnored private var recentOutput: [UInt8] = []
    private var replacingTranscript = false
    private var announcesReturn = false
    private var failures = 0
    private var socket: (any OCTerminalSocket)?
    private var attachTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var resizeTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var inputQueue: [String] = []
    private var queuedBytes = 0
    private var desiredSize: OCPty.Size?
    private var lastSize: OCPty.Size?
    private var replaySize: OCPty.Size?
    private var liveSince: ContinuousClock.Instant?
    private var takesFocus = false
    private var whenRemoved: (() -> Void)?

    init(pty: any OCTerminalBackend, destination: OCPty.SSHDestination? = nil, running id: String? = nil,
         retryDelay: Duration = .seconds(1), shells: OCTerminalShells? = nil,
         onLoginExit: ((OCPty.Status) -> Void)? = nil) {
        self.pty = pty
        self.destination = destination
        self.retryDelay = retryDelay
        self.shells = shells
        self.onLoginExit = onLoginExit
        ptyID = id
        awaitingCreation = id == nil
        state = id == nil ? .starting : .paused
        display.ready = { [weak self] in
            guard let self else { return }
            // A new display starts empty, even if the server has already removed this shell.
            self.displayReady = true
            self.cursor = nil
            if self.isRunning { self.attach() }
            else { self.restoreTranscript() }
        }
        display.resize = { [weak self] rows, cols in
            self?.desiredSize = .init(rows: rows, cols: cols)
            self?.resize()
        }
        display.input = { [weak self] in self?.input($0) }
        display.emptied = { [weak self] in
            guard let self else { return }
            self.displayReady = false
            self.cursor = nil
            self.release()
        }
        if id == nil { create() }
    }

    var isRunning: Bool {
        switch state {
        case .unconfirmed, .ended: false
        default: true
        }
    }
    var hasPendingRemoval: Bool {
        if case .ended = state { return awaitingCreation || ptyID != nil }
        return false
    }
    var needsReconnect: Bool { state == .paused && viewer != nil && failures > 0 }
    var statusMessage: String? {
        if !isRunning, busy { return "Closing shell" }
        if hasPendingRemoval, removalFailed { return "OpenCode did not confirm that the terminal closed." }
        if state == .unconfirmed { return "OpenCode did not confirm the shell. It may still be running." }
        if case .ended(let reason) = state { return reason }
        return needsReconnect ? "Can’t reach OpenCode. The shell may still be running." : nil
    }

    // MARK: Showing and leaving

    func show(in viewer: UUID) {
        if let current = self.viewer, current != viewer {
            release()
            cursor = nil
        }
        self.viewer = viewer
        failures = 0
        takesFocus = true
        attach()
    }

    /// `returning` marks a trip out of the app, which the owner should see did no harm.
    func hide(from viewer: UUID, returning: Bool = false) {
        guard self.viewer == viewer else { return }
        self.viewer = nil
        announcesReturn = returning && state == .live
        release()
    }

    /// The server connection is over. The shell itself keeps running there.
    func leave() {
        viewer = nil
        release()
    }

    private func release() {
        guard isRunning, state != .starting else { return }
        disconnect()
        state = .paused
    }

    /// The hosting view's display is gone, so the next one starts empty.
    func displayClosed(for viewer: UUID) {
        guard self.viewer == nil || self.viewer == viewer else { return }
        displayReady = false
        cursor = nil
    }

    func reconnect() {
        guard state == .paused || state == .checking else { return }
        if state == .checking { release() }
        failures = 0
        attach()
    }

    // MARK: Connecting

    private func create() {
        busy = true
        // Let create resolve after dismissal, so its shell is kept or removed rather than lost.
        Task { [self] in
            do {
                let id = try await pty.create(connectingTo: destination, title: creationTitle)
                busy = false
                created(id)
            } catch let error as OCError where (400..<500).contains(error.status ?? 0) {
                busy = false
                if let ptyID {
                    created(ptyID)
                } else {
                    awaitingCreation = false
                    if state == .starting { state = .ended("OpenCode could not open a terminal in this project.") }
                    whenRemoved?()
                }
            } catch {
                await recoverCreation()
            }
        }
    }

    private func recoverCreation() async {
        if let shells {
            await shells.readInventory { recoverCreation(in: try? $0.get()) }
        } else {
            recoverCreation(in: try? await pty.running())
        }
    }

    private func recoverCreation(in running: [OCPty.Shell]?) {
        busy = false
        if state == .starting { state = .unconfirmed }
        if let ptyID {
            created(ptyID)
        } else if running == nil, case .ended = state {
            removalFailed = true
        }
        if let shells {
            shells.recoveredCreation(in: running)
        } else if let running {
            confirmCreation(in: running)
        }
    }

    fileprivate func confirmCreation(in running: [OCPty.Shell]) {
        guard awaitingCreation else { return }
        if let id = ptyID ?? matchingCreation(in: running)?.id {
            created(id)
        } else if !busy, case .ended = state {
            awaitingCreation = false
            remove()
        }
    }

    private func matchingCreation(in running: [OCPty.Shell]) -> OCPty.Shell? {
        // Another client may start the same kind of shell while this request is in flight.
        let matches = running.filter { $0.title == creationTitle }
        guard matches.count == 1, let match = matches.first, match.destination == destination else { return nil }
        return match
    }

    private func created(_ id: String) {
        ptyID = id
        onCreated?(id)
        // Keep the ID from the inventory while the create or recovery request is in flight.
        guard !busy else { return }
        awaitingCreation = false
        if case .ended = state {
            remove()
            return
        }
        state = .paused
        attach()
    }

    private func attach() {
        guard state == .paused, viewer != nil, displayReady, let ptyID else { return }
        state = .attaching
        let previous = receiveTask
        attachTask = Task {
            // Output that was already on its way into the display still moves the cursor.
            await previous?.value
            guard !Task.isCancelled, state == .attaching else { return }
            attachTask = nil
            connect(ptyID)
        }
    }

    private func connect(_ ptyID: String) {
        if cursor == nil {
            // Replay wraps lines at the width that the shell had.
            display.reset(size: replaySize)
            hasTranscript = false
            replacingTranscript = true
        }
        do {
            let stream = try pty.connect(ptyID, after: cursor)
            socket = stream
            stream.resume()
            receiveTask = Task { await receive(stream) }
            deadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(25)) } catch { return }
                if self?.state == .attaching { self?.lost(stream) }
            }
        } catch {
            end(because: "The terminal connection address is invalid.")
        }
    }

    private func receive(_ stream: any OCTerminalSocket) async {
        do {
            while !Task.isCancelled {
                let frame = try OCPty.Frame(await stream.receive())
                try Task.checkCancellation()
                if replacingTranscript {
                    // Keep the last output if a reconnect fails before the server can replay it.
                    recentOutput.removeAll(keepingCapacity: true)
                    replacingTranscript = false
                }
                switch frame {
                case .output(let text):
                    // Until the replay finishes, the display may hold only part of it.
                    if state == .attaching { cursor = nil }
                    if onLoginExit == nil { keepOutput(text) }
                    try await display.output(text)
                    // OpenCode counts output in UTF-16 units.
                    cursor = cursor.map { $0 + text.utf16.count }
                case .replayComplete(let position):
                    guard state == .attaching else { continue }
                    deadline?.cancel()
                    cursor = position
                    state = .live
                    liveSince = .now
                    hasTranscript = true
                    if announcesReturn, notice != Self.interruptedInput { notice = "Reconnected, still running" }
                    announcesReturn = false
                    display.enable(true, focus: takesFocus)
                    takesFocus = false
                    resize()
                }
            }
        } catch {
            if !Task.isCancelled { lost(stream) }
        }
    }

    private func keepOutput(_ text: String) {
        let bytes = text.utf8.suffix(Self.transcriptLimit)
        let overflow = recentOutput.count + bytes.count - Self.transcriptLimit
        if overflow > 0 {
            // Make room for small writes without shifting the buffer for each one.
            recentOutput.removeFirst(min(recentOutput.count, max(overflow, 64 * 1024)))
        }
        recentOutput.append(contentsOf: bytes)
    }

    private func restoreTranscript() {
        guard !recentOutput.isEmpty else { return }
        let bytes = recentOutput.drop(while: { $0 & 0xc0 == 0x80 })
        display.restore(String(decoding: bytes, as: UTF8.self), size: replaySize)
        hasTranscript = true
    }

    private func lost(_ stream: any OCTerminalSocket) {
        guard stream === socket, let ptyID else { return }
        if state == .live { announcesReturn = true }
        // A connection that keeps dropping counts toward the limit; one that worked for a while starts over.
        let steady = liveSince.map { ContinuousClock.now - $0 > .seconds(10) } ?? false
        disconnect()
        state = .checking
        failures = steady ? 1 : failures + 1
        let attempt = failures
        checkTask = Task { [weak self, pty, retryDelay] in
            if attempt > 1 {
                do { try await Task.sleep(for: retryDelay * attempt) } catch { return }
            }
            let status = try? await pty.status(ptyID)
            guard let self, !Task.isCancelled, self.state == .checking else { return }
            self.checkTask = nil
            if let status, status != .running, let onLoginExit = self.onLoginExit {
                self.retireLogin()
                onLoginExit(status)
                return
            }
            switch status {
            case .exited(let code):
                self.end(because: code.map { "Shell exited (\($0))." } ?? "Shell exited.")
            case .gone:
                self.ptyID = nil
                self.end(because: "This shell is no longer running.")
            case .running, nil:
                self.state = .paused
                if attempt < 4 { self.attach() }
            }
        }
    }

    // MARK: Input and size

    private func resize() {
        guard state == .live, resizeTask == nil, let ptyID, let socket else { return }
        resizeTask = Task {
            defer { if !Task.isCancelled { resizeTask = nil } }
            do {
                while let size = desiredSize, size != lastSize {
                    try await Task.sleep(for: .milliseconds(75))
                    guard let latest = desiredSize else { return }
                    try await display.setSize(latest)
                    try Task.checkCancellation()
                    try await pty.resize(ptyID, to: latest)
                    try Task.checkCancellation()
                    lastSize = latest
                    replaySize = latest
                }
            } catch {
                if !Task.isCancelled { lost(socket) }
            }
        }
    }

    func input(_ text: String) {
        guard state == .live, let socket, !text.isEmpty else { return }
        let bytes = text.utf8.count
        guard bytes <= 64 * 1024, queuedBytes + bytes <= 256 * 1024, inputQueue.count < 512 else {
            notice = "That was too much text to send at once. Nothing was sent."
            return
        }
        queuedBytes += bytes
        inputQueue.append(text)
        guard sendTask == nil else { return }
        sendTask = Task {
            defer { if !Task.isCancelled { sendTask = nil } }
            do {
                while !inputQueue.isEmpty {
                    try Task.checkCancellation()
                    let frame = inputQueue.removeFirst()
                    queuedBytes -= frame.utf8.count
                    try await socket.send(.string(frame))
                }
            } catch {
                if !Task.isCancelled { lost(socket) }
            }
        }
    }

    // MARK: Ending

    /// Stops the shell on the server.
    func end(whenRemoved: (() -> Void)? = nil) {
        self.whenRemoved = whenRemoved
        end(because: "Terminal closed.")
    }

    private func end(because reason: String) {
        if let onLoginExit {
            retireLogin()
            onLoginExit(.gone)
            return
        }
        if isRunning || state == .unconfirmed { state = .ended(reason) }
        disconnect()
        display.enable(false)
        if displayReady, !hasTranscript { restoreTranscript() }
        remove()
    }

    /// Drop the login display. Its receipt owner handles server removal.
    func retireLogin() {
        guard onLoginExit != nil, ptyID != nil else { return }
        state = .ended("Sign-in terminal closed.")
        disconnect()
        ptyID = nil
        hasTranscript = false
        display.enable(false)
        display.reset(size: nil)
    }

    private func disconnect() {
        attachTask?.cancel()
        attachTask = nil
        deadline?.cancel()
        deadline = nil
        checkTask?.cancel()
        checkTask = nil
        receiveTask?.cancel()
        liveSince = nil
        resizeTask?.cancel()
        resizeTask = nil
        // A send may have reached the shell before it was cancelled.
        if state == .live, sendTask != nil || !inputQueue.isEmpty {
            notice = Self.interruptedInput
            announcesReturn = false
        }
        sendTask?.cancel()
        sendTask = nil
        inputQueue.removeAll()
        queuedBytes = 0
        lastSize = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        display.pause()
    }

    func remove() {
        guard !busy, !isRunning else { return }
        if awaitingCreation {
            busy = true
            Task { [self] in await recoverCreation() }
            return
        }
        guard let ptyID else {
            whenRemoved?()
            return
        }
        busy = true
        Task { [self] in
            do {
                try await pty.remove(ptyID)
                shells?.didRemove(ptyID)
                self.ptyID = nil
                removalFailed = false
                whenRemoved?()
            } catch {
                removalFailed = true
            }
            busy = false
        }
    }
}

/// The shells open in one project folder. They outlive the screen that shows them.
@MainActor @Observable
final class OCTerminalShells {
    enum Opening: Equatable, Sendable { case opened, unmatched, failed }

    private(set) var sessions: [OCTerminalSession] = []
    var selectedID: UUID?
    private(set) var opening = false
    private(set) var listFailed = false
    private let pty: any OCTerminalBackend
    private var loaded = false
    @ObservationIgnored private var inventoryReads = 0
    @ObservationIgnored private var removedDuringReads: Set<String> = []

    init(pty: any OCTerminalBackend) { self.pty = pty }

    var selected: OCTerminalSession? { sessions.first { $0.id == selectedID } }

    /// A failed lookup cannot tell us whether OpenCode still has a shell to reuse.
    @discardableResult
    func open(startingShell: Bool = true, matching destination: OCPty.SSHDestination? = nil) async -> Opening {
        guard !opening, !Task.isCancelled else { return .failed }
        opening = true
        defer { opening = false }
        listFailed = false
        var runningIDs: Set<String> = []
        if destination != nil || !loaded || sessions.isEmpty || sessions.contains(where: { $0.state == .unconfirmed }) {
            do {
                runningIDs = try await refreshInventory()
            } catch {
                if !Task.isCancelled { listFailed = sessions.isEmpty }
                return .failed
            }
        }
        if let destination {
            let candidates = sessions.filter { $0.destination == destination }
            let running = candidates.last { session in
                guard let id = session.ptyID else { return false }
                return session.isRunning && runningIDs.contains(id)
            }
            let unresolved = candidates.last {
                $0.ptyID == nil && ($0.state == .starting || $0.state == .unconfirmed)
            }
            guard let match = running ?? unresolved else { return .unmatched }
            selectedID = match.id
        } else if selected == nil {
            selectedID = sessions.last?.id
            if sessions.isEmpty, startingShell { start() }
        }
        return .opened
    }

    /// Filter confirmed removals and consume the snapshot in the same turn on the main actor.
    fileprivate func readInventory<Value>(
        _ consume: (Result<[OCPty.Shell], any Error>) throws -> Value
    ) async rethrows -> Value {
        inventoryReads += 1
        defer {
            inventoryReads -= 1
            if inventoryReads == 0 { removedDuringReads.removeAll() }
        }
        let snapshot: Result<[OCPty.Shell], any Error>
        do {
            let running = try await pty.running()
            snapshot = .success(running.filter { !removedDuringReads.contains($0.id) })
        } catch {
            snapshot = .failure(error)
        }
        return try consume(snapshot)
    }

    fileprivate func didRemove(_ id: String) {
        if inventoryReads > 0 { removedDuringReads.insert(id) }
    }

    fileprivate func recoveredCreation(in running: [OCPty.Shell]?) {
        if let running { mergeInventory(running) }
        loaded = false
    }

    @discardableResult
    private func refreshInventory() async throws -> Set<String> {
        try await readInventory { snapshot in
            let running = try snapshot.get()
            try Task.checkCancellation()
            mergeInventory(running)
            loaded = true
            return Set(running.map(\.id))
        }
    }

    private func mergeInventory(_ running: [OCPty.Shell]) {
        for session in sessions { session.confirmCreation(in: running) }
        var known = Set(sessions.compactMap(\.ptyID))
        sessions = running
            .filter { known.insert($0.id).inserted }
            .map { OCTerminalSession(pty: pty, destination: $0.destination, running: $0.id, shells: self) } + sessions
    }

    func start(connectingTo destination: OCPty.SSHDestination? = nil) {
        if let selected, selected.state == .unconfirmed, selected.destination == destination {
            guard !opening else { return }
            opening = true
            Task {
                defer { opening = false }
                do { try await refreshInventory() } catch { return }
                guard self.selected === selected, selected.state == .unconfirmed else { return }
                discard(selected)
                addShell(connectingTo: destination)
            }
        } else {
            addShell(connectingTo: destination)
        }
    }

    private func addShell(connectingTo destination: OCPty.SSHDestination?) {
        listFailed = false
        // Keep a closing shell listed while its creation or removal is still pending.
        if let selected, case .ended = selected.state, !selected.busy, !selected.hasPendingRemoval { discard(selected) }
        let session = OCTerminalSession(pty: pty, destination: destination, shells: self)
        session.onCreated = { [weak self, weak session] id in
            guard let self, let session else { return }
            for duplicate in self.sessions.filter({ $0 !== session && $0.ptyID == id }) {
                if self.selectedID == duplicate.id { self.selectedID = session.id }
                duplicate.leave()
                self.discard(duplicate)
            }
        }
        sessions.append(session)
        selectedID = session.id
    }

    /// Ends the shell and moves to its neighbor.
    func close(_ session: OCTerminalSession) {
        // It stays listed until OpenCode confirms, so a failed close can be retried.
        session.end { [weak self, weak session] in
            if let session { self?.discard(session) }
        }
    }

    func discard(_ session: OCTerminalSession) {
        guard let index = sessions.firstIndex(where: { $0 === session }) else { return }
        if session.state == .unconfirmed { loaded = false }
        sessions.remove(at: index)
        guard selectedID == session.id else { return }
        selectedID = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id
    }

    func disconnect() {
        for session in sessions { session.leave() }
    }

    /// A Mac reports its Bonjour name. The owner knows it without the suffix.
    static func hostName(_ reported: String?, or address: String?) -> String {
        let name = reported?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let known = name.isEmpty ? address ?? "OpenCode" : name
        return known.count > 6 && known.lowercased().hasSuffix(".local") ? String(known.dropLast(6)) : known
    }

    func name(of session: OCTerminalSession, host: String) -> String {
        let name = session.destination?.name ?? host
        let same = sessions.filter { $0.destination == session.destination }
        guard same.count > 1, let index = same.firstIndex(where: { $0 === session }) else { return name }
        return "\(name) \(index + 1)"
    }
}

#if os(macOS)
import Darwin
import Foundation
import Observation

enum OCChromeLinkError: LocalizedError, Sendable {
    case unavailable, registration, busy, identity, invalid, uncertain, notIncluded

    var errorDescription: String? {
        switch self {
        case .registration: "Unbound couldn’t register its Chrome connection on this Mac."
        case .busy: "Another Unbound connection is already using Chrome."
        case .identity: "This Chrome profile isn’t linked to the current account."
        case .invalid: "Chrome rejected an invalid request."
        case .unavailable: "Connect Chrome on this Mac in Computer."
        case .uncertain: "Chrome didn’t confirm the action. Check the tab before continuing."
        case .notIncluded: "Chrome Bridge isn’t included in this build."
        }
    }
}

/// Async notification emitted by `Unbound for Chrome` when the owner clicks
/// Return to Unbound or closes/unlinks a paused tab.
public struct OCChromeHandoff: Sendable, Equatable {
    public enum Status: String, Sendable, Decodable { case returned, closed }
    public let id: UUID
    public let status: Status

    static func parse(_ frame: Data) throws -> OCChromeHandoff? {
        guard let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
              object["type"] as? String == "tab_handoff" else { return nil }
        struct Wire: Decodable { let version: Int; let id: UUID; let status: Status }
        guard frame.count <= 512, Set(object.keys) == ["type", "version", "id", "status"],
              let wire = try? JSONDecoder().decode(Wire.self, from: frame),
              wire.version == 1 else { throw OCChromeLinkError.invalid }
        return OCChromeHandoff(id: wire.id, status: wire.status)
    }
}

/// Tracks paused request nonces for the lifetime of a single native port.
struct OCChromePausedTab {
    static let capacity = 128
    let id: UUID
    let sessionID: String
    let handle: String
    let origin: String
}

/// One end of a local AF_UNIX stream speaking Chrome Native Messaging frames.
final class OCChromeStream: @unchecked Sendable {
    let fd: Int32
    static let limit = 65_536

    init(_ descriptor: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)) throws {
        guard descriptor >= 0 else { throw OCChromeLinkError.unavailable }
        fd = descriptor
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var enabled: Int32 = 1
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { Darwin.close(fd) }
    func stop() { _ = shutdown(fd, SHUT_RDWR) }

    func address(_ url: URL, operation: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
        var address = sockaddr_un()
        let length = MemoryLayout<sockaddr_un>.size
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(length)
        let bytes = url.path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw OCChromeLinkError.registration
        }
        withUnsafeMutableBytes(of: &address.sun_path) { dst in
            bytes.withUnsafeBytes { src in dst.copyBytes(from: src) }
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation(fd, $0, socklen_t(length)) }
        }
        guard result == 0 else { throw OCChromeLinkError.unavailable }
    }

    /// Both processes must be the same macOS executable owned by the current user.
    func verifyPeer() throws {
        var user: uid_t = 0, group: gid_t = 0
        var pid: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &user, &group) == 0, user == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else {
            throw OCChromeLinkError.identity
        }
        func executablePath(_ process: pid_t) throws -> Data {
            var data = Data(count: 4096)
            let count = data.withUnsafeMutableBytes { proc_pidpath(process, $0.baseAddress, UInt32($0.count)) }
            guard count > 0 else { throw OCChromeLinkError.identity }
            return data.prefix(Int(count))
        }
        guard try executablePath(pid) == executablePath(getpid()) else {
            throw OCChromeLinkError.identity
        }
    }

    var hasInput: Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) > 0
    }

    var open: Bool {
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return n > 0 || (n < 0 && (errno == EAGAIN || errno == EINTR))
    }

    private static func copy(_ buffer: UnsafeRawBufferPointer, to target: Int32) throws {
        var written = 0
        while written < buffer.count {
            let count = Darwin.write(target, buffer.baseAddress!.advanced(by: written), buffer.count - written)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw OCChromeLinkError.uncertain }
            written += count
        }
    }

    private func receive(_ length: Int) throws -> Data {
        guard length > 0, length <= Self.limit else { throw OCChromeLinkError.invalid }
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { bytes in
            var used = 0
            while used < length {
                let n = Darwin.read(fd, bytes.baseAddress!.advanced(by: used), length - used)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw OCChromeLinkError.uncertain }
                used += n
            }
        }
        return data
    }

    func receiveFrame() throws -> Data {
        let header = try receive(4)
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return try receive(Int(length))
    }

    func sendFrame(_ data: Data) throws {
        guard !data.isEmpty, data.count <= Self.limit else { throw OCChromeLinkError.invalid }
        var length = UInt32(data.count)
        try withUnsafeBytes(of: &length) { try Self.copy($0, to: fd) }
        try data.withUnsafeBytes { try Self.copy($0, to: fd) }
    }

    struct Exchange: Sendable {
        let response: Data
        let notices: [OCChromeHandoff]
    }

    func exchange(_ request: Data) throws -> Exchange {
        try sendFrame(request)
        var notices: [OCChromeHandoff] = []
        while true {
            let frame = try receiveFrame()
            guard let handoff = try OCChromeHandoff.parse(frame) else {
                return Exchange(response: frame, notices: notices)
            }
            guard notices.count < OCChromePausedTab.capacity else { throw OCChromeLinkError.uncertain }
            notices.append(handoff)
        }
    }

    func relay(input: Int32, output: Int32) throws {
        var fds = [pollfd(fd: input, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let available = poll(&fds, 2, -1)
            if available < 0, errno == EINTR { continue }
            guard available > 0 else { return }
            for i in fds.indices where fds[i].revents != 0 {
                guard fds[i].revents & Int16(POLLIN) != 0 else { return }
                let n = bytes.withUnsafeMutableBytes { Darwin.read(fds[i].fd, $0.baseAddress, $0.count) }
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return }
                try bytes.withUnsafeBytes {
                    try Self.copy(UnsafeRawBufferPointer(rebasing: $0.prefix(n)), to: i == 0 ? fd : output)
                }
            }
        }
    }
}

public enum OCChromeNativeMessaging {
    public static let name = "org.unbound.chrome"
    public static let origin = "chrome-extension://oeblfimhilkbbhlndhmjlfjjcmjlflal/"

    static func socketURL(home: URL) -> URL {
        home.appending(path: "Library/Application Support/\(OCBuildProfile.current.storageDirectory)/Chrome/link.sock")
    }

    static func install(home: URL, executable: URL) throws {
        let files = FileManager.default
        let directory = home.appending(path: "Library/Application Support/Google/Chrome/NativeMessagingHosts")
        let manifest = directory.appending(path: "\(name).json")
        let object: [String: Any] = [
            "name": name,
            "description": "Unbound for Chrome",
            "type": "stdio",
            "allowed_origins": [origin],
            "path": executable.path
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        if files.fileExists(atPath: manifest.path) {
            guard try manifest.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isSymbolicLink != true,
                  let existing = try? Data(contentsOf: manifest),
                  let json = try? JSONSerialization.jsonObject(with: existing) as? [String: Any],
                  json["name"] as? String == name,
                  json["allowed_origins"] as? [String] == [origin] else {
                throw OCChromeLinkError.registration
            }
            if existing == data { return }
        }
        try data.write(to: manifest, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifest.path)
    }

    /// Resolves the home directory for Chrome Native Messaging state.
    /// Honors `UNBOUND_CHROME_HOME` ONLY when it is an existing absolute non-symlink
    /// directory owned by the current effective UID (for isolated disposable-profile tests).
    static func resolvedHomeDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let raw = environment["UNBOUND_CHROME_HOME"], !raw.isEmpty, raw.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: raw, isDirectory: true)
            let fm = FileManager.default
            if let values = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
               values.isDirectory == true,
               values.isSymbolicLink != true,
               let attrs = try? fm.attributesOfItem(atPath: candidate.path),
               (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid() {
                return candidate
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Detects Chrome Native Messaging launches before SwiftUI initializes.
    public static func handleLaunch() -> Bool {
        let args = CommandLine.arguments
        guard args.count > 1, args[1].hasPrefix("chrome-extension://") else { return false }
        guard args[1] == origin, OCBuildProfile.current.allowsMacChromeBridge else { return true }
        signal(SIGPIPE, SIG_IGN)
        do {
            let socket = try OCChromeStream()
            try socket.address(socketURL(home: resolvedHomeDirectory()), operation: Darwin.connect)
            try socket.verifyPeer()
            try socket.relay(input: STDIN_FILENO, output: STDOUT_FILENO)
        } catch {
            // Do not write local paths or diagnostics to stdout/stderr.
        }
        return true
    }
}

/// Public entry point invoked from `@main` before SwiftUI starts on macOS.
public enum OCChromeNativeHost {
    public static func handleLaunch() -> Bool { OCChromeNativeMessaging.handleLaunch() }
}

private final class OCChromeListener {
    let stream: OCChromeStream
    let source: any DispatchSourceRead
    let url: URL
    let lock: Int32

    init(url: URL, accept: @escaping @MainActor @Sendable (OCChromeStream) -> Void) throws {
        let folder = url.deletingLastPathComponent()
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try files.attributesOfItem(atPath: folder.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid() else {
            throw OCChromeLinkError.registration
        }
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let lock = Darwin.open(folder.appending(path: "link.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw OCChromeLinkError.registration }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(lock)
            throw OCChromeLinkError.busy
        }
        do {
            if let existing = try? files.attributesOfItem(atPath: url.path) {
                guard existing[.type] as? FileAttributeType == .typeSocket else {
                    throw OCChromeLinkError.registration
                }
                try files.removeItem(at: url)
            }
            let stream = try OCChromeStream()
            try stream.address(url, operation: Darwin.bind)
            guard Darwin.chmod(url.path, 0o600) == 0,
                  listen(stream.fd, 2) == 0,
                  fcntl(stream.fd, F_SETFL, O_NONBLOCK) == 0 else {
                throw OCChromeLinkError.registration
            }
            self.stream = stream
            self.lock = lock
            self.url = url
            let source = DispatchSource.makeReadSource(fileDescriptor: stream.fd, queue: .main)
            self.source = source
            source.setEventHandler {
                let descriptor = Darwin.accept(stream.fd, nil, nil)
                guard descriptor >= 0, let incoming = try? OCChromeStream(descriptor),
                      fcntl(descriptor, F_SETFL, 0) == 0 else { return }
                MainActor.assumeIsolated { accept(incoming) }
            }
            source.resume()
        } catch {
            Darwin.close(lock)
            throw error
        }
    }

    deinit {
        source.cancel()
        stream.stop()
        _ = unlink(url.path)
        Darwin.close(lock)
    }
}

/// Manages the single local Unix-socket connection to `Unbound for Chrome` on this Mac.
@MainActor @Observable
final class OCPairedChrome {
    private(set) var connected = false
    private(set) var enabled = false
    private(set) var issue: String?
    var onConnectionChanged: (@MainActor (Bool) -> Void)?
    var onHandoff: (@MainActor (OCChromeHandoff, OCChromePausedTab) -> Void)?

    @ObservationIgnored private var listener: OCChromeListener?
    @ObservationIgnored private var connection: OCChromeStream?
    @ObservationIgnored private var opening: OCChromeStream?
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var profile: UUID?
    @ObservationIgnored private var pin: (@MainActor (UUID) -> Void)?
    @ObservationIgnored private var active: OCChromeStream?
    @ObservationIgnored private var idleRead: Task<Void, Never>?
    @ObservationIgnored private var pausedTabs: [OCChromePausedTab] = []
    @ObservationIgnored private var performing = false
    @ObservationIgnored private var nextWaiterID: UInt64 = 0
    @ObservationIgnored private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []

    func enable(profile: UUID?, pin: @escaping @MainActor (UUID) -> Void) throws {
        guard let executable = Bundle.main.executableURL else { throw OCChromeLinkError.registration }
        try start(home: OCChromeNativeMessaging.resolvedHomeDirectory(), executable: executable, profile: profile, pin: pin)
    }

    func start(home: URL, executable: URL, profile: UUID?, socketURL: URL? = nil,
               pin: @escaping @MainActor (UUID) -> Void) throws {
        guard OCBuildProfile.current.allowsMacChromeBridge else { throw OCChromeLinkError.notIncluded }
        if enabled && self.profile == profile { return }
        stop()
        do {
            let address = socketURL ?? OCChromeNativeMessaging.socketURL(home: home)
            // Acquire link.lock before rewriting Chrome's manifest so a second copy cannot break the running app.
            listener = try OCChromeListener(url: address) { [weak self] socket in self?.accept(socket) }
            try OCChromeNativeMessaging.install(home: home, executable: executable)
            self.profile = profile
            self.pin = pin
            enabled = true
        } catch {
            stop()
            issue = (error as? OCChromeLinkError ?? .registration).localizedDescription
            throw error
        }
    }

    func stop() {
        enabled = false
        listener = nil
        opening?.stop()
        opening = nil
        dropProfile()
        pin = nil
        profile = nil
        issue = nil
    }

    private func dropProfile() {
        let wasConnected = connected
        watcher?.cancel()
        watcher = nil
        idleRead?.cancel()
        idleRead = nil
        pausedTabs.removeAll()
        connection?.stop()
        connection = nil
        active = nil
        connected = false
        while !waiters.isEmpty {
            waiters.removeFirst().continuation.resume(throwing: OCChromeLinkError.unavailable)
        }
        if wasConnected { onConnectionChanged?(false) }
    }

    private struct Greeting: Decodable {
        let type: String
        let version: Int
        let profileID: UUID
        let ownerInitiated: Bool?

        enum CodingKeys: String, CodingKey {
            case type, version
            case profileID = "profile_id"
            case ownerInitiated = "owner_initiated"
        }
    }

    private func accept(_ socket: OCChromeStream) {
        if connection?.open == false { dropProfile() }
        guard enabled, connection == nil, opening == nil else { socket.stop(); return }
        opening = socket
        Task { [weak self] in
            let hello = await Task.detached { () -> (UUID, Bool)? in
                guard (try? socket.verifyPeer()) != nil,
                      let frame = try? socket.receiveFrame(),
                      let hello = try? JSONDecoder().decode(Greeting.self, from: frame),
                      hello.type == "hello", hello.version == 1 else { return nil }
                return (hello.profileID, hello.ownerInitiated == true)
            }.value
            guard let self, self.opening === socket, self.enabled else { socket.stop(); return }
            self.opening = nil
            guard let (candidate, ownerInitiated) = hello else { socket.stop(); return }
            guard self.profile != nil || ownerInitiated else { socket.stop(); return }
            guard self.profile == nil || candidate == self.profile else {
                self.issue = OCChromeLinkError.identity.localizedDescription
                socket.stop()
                return
            }
            do {
                try socket.sendFrame(Data(#"{"type":"ready","version":1,"handoff_receipts":true}"#.utf8))
            } catch { socket.stop(); return }
            if self.profile == nil {
                self.profile = candidate
                self.pin?(candidate)
            }
            self.issue = nil
            self.connection = socket
            self.connected = true
            self.onConnectionChanged?(true)
            self.watcher = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, self.connection === socket else { return }
                    if !socket.open { self.dropProfile(); return }
                    if self.active == nil && !self.performing && socket.hasInput {
                        let drain = Task { @MainActor [weak self] in
                            do {
                                let frame = try await Task.detached { try socket.receiveFrame() }.value
                                guard let self, self.connection === socket, !Task.isCancelled else { return }
                                guard let event = try OCChromeHandoff.parse(frame) else { throw OCChromeLinkError.invalid }
                                self.receiveHandoff(event)
                            } catch {
                                if let self, self.connection === socket { self.dropProfile() }
                            }
                        }
                        self.idleRead = drain
                        await drain.value
                        if self.connection === socket { self.idleRead = nil }
                    }
                }
            }
        }
    }

    private struct Receipt: Decodable {
        let type: String
        let id: String
        let ok: Bool
        let result: Outcome?
        let error: Failure?

        struct Outcome: Decodable {
            let handle: String
            let status: String
            let observation: String?
            let origin: String?
        }
        struct Failure: Decodable { let code: String }
    }

    private func receiveHandoff(_ event: OCChromeHandoff) {
        guard let index = pausedTabs.firstIndex(where: { $0.id == event.id }) else { return }
        onHandoff?(event, pausedTabs.remove(at: index))
    }

    nonisolated static func confirmed(_ data: Data, matching request: [String: Any]) throws -> Bool {
        guard data.count <= 48_000, let reply = try? JSONDecoder().decode(Receipt.self, from: data),
              reply.type == "response", reply.id == request["id"] as? String,
              let op = request["op"] as? String else { throw OCChromeLinkError.uncertain }
        if !reply.ok {
            guard reply.result == nil, let error = reply.error, !error.code.isEmpty else {
                throw OCChromeLinkError.uncertain
            }
            return false
        }
        guard reply.error == nil, let result = reply.result, !result.handle.isEmpty,
              op == "open" || op == "claim" || result.handle == request["handle"] as? String else {
            throw OCChromeLinkError.uncertain
        }
        let valid = switch op {
        case "handoff": result.status == "paused"
        case "close": result.status == "closed"
        case "release": result.status == "released"
        case "observe": result.status == "ready" && result.observation?.isEmpty == false && result.origin?.isEmpty == false
        case "open", "claim": (result.status == "ready" || result.status == "paused") && result.origin?.isEmpty == false
        case "click", "fill": result.status == "ready" || result.status == "paused"
        default: false
        }
        guard valid else { throw OCChromeLinkError.uncertain }
        return true
    }

    private func acquireTurn() async throws {
        try Task.checkCancellation()
        if !performing {
            performing = true
            return
        }
        nextWaiterID &+= 1
        let id = nextWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if !performing {
                    performing = true
                    continuation.resume()
                    return
                }
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id)
            }
        }
    }

    private func cancelWaiter(_ id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func releaseTurn() {
        if waiters.isEmpty {
            performing = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    func perform(_ raw: String) async throws -> String {
        guard connection != nil else { throw OCChromeLinkError.unavailable }
        try await acquireTurn()
        defer { releaseTurn() }
        try Task.checkCancellation()
        guard let socket = connection else { throw OCChromeLinkError.unavailable }
        if let idleRead { await idleRead.value }
        try Task.checkCancellation()
        guard socket === connection, socket.open else { throw OCChromeLinkError.unavailable }
        let request = Data(raw.utf8)
        guard request.count <= 32_768,
              let object = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              object["type"] as? String == "request", let id = object["id"] as? String, let nonce = UUID(uuidString: id),
              let op = object["op"] as? String,
              ["open", "observe", "claim", "click", "fill", "handoff", "close", "release"].contains(op),
              let channel = object["channel_id"] as? String, !channel.isEmpty,
              let thread = object["thread_id"] as? String, !thread.isEmpty else {
            throw OCChromeLinkError.invalid
        }
        try Task.checkCancellation()
        active = socket
        defer { if active === socket { active = nil } }
        do {
            let exchange = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    try socket.exchange(request)
                }.value
            } onCancel: {
                socket.stop()
            }
            let response = exchange.response
            guard connection === socket, !Task.isCancelled,
                  let body = String(data: response, encoding: .utf8) else { throw OCChromeLinkError.uncertain }
            _ = try Self.confirmed(response, matching: object)
            let packet = try JSONDecoder().decode(Receipt.self, from: response)
            for notice in exchange.notices where notice.id != nonce {
                receiveHandoff(notice)
            }
            if op != "claim", let handle = packet.result?.handle ?? (object["handle"] as? String), !handle.isEmpty {
                if packet.result?.status == "paused" || packet.error?.code == "owner_active" {
                    pausedTabs.removeAll { $0.sessionID == thread && $0.handle == handle }
                    if pausedTabs.count >= OCChromePausedTab.capacity { pausedTabs.removeFirst() }
                    let origin = packet.result?.origin ?? (object["origin"] as? String) ?? ""
                    pausedTabs.append(OCChromePausedTab(id: nonce, sessionID: thread, handle: handle, origin: origin))
                    if let early = exchange.notices.first(where: { $0.id == nonce }) {
                        receiveHandoff(early)
                    }
                } else if packet.ok {
                    pausedTabs.removeAll { $0.sessionID == thread && $0.handle == handle }
                }
            }
            return body
        } catch {
            if connection === socket { dropProfile() }
            throw OCChromeLinkError.uncertain
        }
    }
}
#endif

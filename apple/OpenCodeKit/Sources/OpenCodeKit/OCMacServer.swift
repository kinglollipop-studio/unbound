#if os(macOS)
import Darwin
import Foundation
import Security

/// Runs the bundled OpenCode server with the same stdin lease as its standalone client.
@MainActor
final class OCMacServer {
    let directory: String
    private let root: URL
    private let executable: URL
    private let port: UInt16
    private let loginHome: URL?
    private let isolatesProviderConfig: Bool
    private var startup: Task<OCAPI, Error>?
    private var generation: UUID?
    private var run: Run?
    private var client: OCAPI?
    var onFailure: ((String) -> Void)?

    convenience init() {
        let profile = OCBuildProfile.current
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(
            root: profile.macOpenCodeRoot(under: home),
            executable: Bundle.main.bundleURL.appending(path: "Contents/Helpers/opencode"),
            loginHome: profile.isPortable || profile.usesIsolatedMacStorage ? nil : home,
            isolatesProviderConfig: profile.usesIsolatedMacStorage
        )
    }

    init(root: URL, executable: URL, port: UInt16 = 0, loginHome: URL? = nil,
         isolatesProviderConfig: Bool = false) {
        self.loginHome = loginHome
        self.isolatesProviderConfig = isolatesProviderConfig
        self.root = root
        self.executable = executable
        self.port = port
        directory = root.appending(path: "Files").path
    }

    isolated deinit { run?.stop() }

    private var openCodeState: URL { root.appending(path: "state/opencode", directoryHint: .isDirectory) }

    /// Where OpenCode looks for programs such as Claude Code. Its installer writes to ~/.local/bin, which comes before
    /// Homebrew's folders so that an update wins over an older copy there.
    nonisolated static let sharedExecutableDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    nonisolated static func searchPath(home: URL, shared: [String] = sharedExecutableDirectories) -> String {
        (["/usr/bin", "/bin", "/usr/sbin", "/sbin", home.appending(path: ".local/bin").path] + shared)
            .joined(separator: ":")
    }

    nonisolated static func claudeConfigDirectory(under home: URL) -> String {
        home.appending(path: ".claude").path
    }

    var hasOpenCodeProfile: Bool { Self.entryExists(openCodeState) }
    var hasExecutableHelper: Bool { Self.isExecutableHelper(executable) }

    func start() async throws -> OCAPI {
        if let startup { return try await startup.value }
        if let client, let run, let port = client.baseURL.port, Self.ownsListener(run.pid, port: port) {
            return client
        }
        stop()
        let id = UUID()
        generation = id
        let task = Task { @MainActor in
            do {
                let ready = try await launch(id: id)
                if generation == id { startup = nil }
                return ready
            } catch {
                if generation == id { stop() }
                throw error
            }
        }
        startup = task
        return try await task.value
    }

    func stop() {
        generation = nil
        startup?.cancel()
        startup = nil
        client = nil
        guard let run else { return }
        run.stop()
    }

    private func launch(id: UUID) async throws -> OCAPI {
        let previous = ContinuousClock.now + .seconds(7)
        while run != nil {
            guard ContinuousClock.now < previous else { throw OCError("OpenCode is still shutting down.") }
            try await Task.sleep(for: .milliseconds(80))
        }
        try Task.checkCancellation()
        try Self.checkExecutable(executable)
        try Self.privateDirectory(root, parents: true, privateOnly: true)
        let lock = try await Self.acquireLock(root)
        var handedOff = false
        defer { if !handedOff { close(lock) } }
        try Task.checkCancellation()

        let profile = try prepareWorkspace()
        let password = UUID().uuidString + UUID().uuidString
        let lease = Pipe()
        let output = Pipe()
        let handoff = Pipe()
        let pid: pid_t
        do {
            pid = try spawn(profile: profile, password: password, lease: lease, output: output, handoff: handoff, lock: lock)
        } catch {
            try? handoff.fileHandleForWriting.close()
            throw error
        }
        let run = Run(pid: pid, lease: lease, output: output, handoff: handoff.fileHandleForWriting, lock: lock)
        handedOff = true
        self.run = run
        run.watch { [weak self, weak run] in
            guard let self, let run, self.run === run else { return }
            let unexpected = self.client != nil && !run.stopping
            self.run = nil
            self.client = nil
            if unexpected { self.onFailure?("OpenCode stopped unexpectedly.") }
        }

        let (addresses, report) = AsyncStream<URL>.makeStream(bufferingPolicy: .bufferingOldest(1))
        Self.drain(run.output, report: report)
        let limit = Task {
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            report.finish()
        }
        defer { limit.cancel() }

        guard let address = await addresses.first(where: { @Sendable _ in true }), let port = address.port else {
            try Task.checkCancellation()
            throw OCError("OpenCode didn’t report a loopback address.")
        }
        let deadline = ContinuousClock.now + .seconds(12)
        let probe = Self.session(timeout: 1)
        defer { probe.invalidateAndCancel() }
        let credentials = try OCAPI(baseURL: address, token: password, transport: probe)
        let endpoint = address.appending(path: "api/info")
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard generation == id, self.run === run else { throw OCError("OpenCode exited during startup.") }
            if Self.ownsListener(pid, port: port) {
                let answer = try? await probe.data(for: URLRequest(url: endpoint))
                let response = answer?.1 as? HTTPURLResponse
                if let response, response.statusCode == 200 {
                    throw OCError("OpenCode did not protect its local connection.")
                }
                if let status = response?.statusCode, [401, 403].contains(status),
                   Self.ownsListener(pid, port: port),
                   let info = try? await credentials.get("/api/info") {
                    guard OCPlugin.isTested(info["version"].string) else {
                        throw OCError("This workspace requires OpenCode \(OCPlugin.testedReleases).")
                    }
                    try Task.checkCancellation()
                    guard self.run === run, generation == id, Self.ownsListener(pid, port: port) else {
                        throw OCError("OpenCode exited during startup.")
                    }
                    let transport = Self.session(timeout: 40)
                    let client = try OCAPI(baseURL: address, token: password, transport: transport,
                                           localSettingsProfile: OCServerSelection.localID)
                    run.transport = transport
                    self.client = client
                    // The leased server owns the listener and password. Once both are proved,
                    // optionally give the bundled fallback plugin the same endpoint on a one-shot pipe.
                    if info["pid"].int == Int(pid) {
                        run.offerHandoff(url: address, password: password)
                    } else {
                        run.closeHandoff()
                    }
                    return client
                }
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        throw OCError("OpenCode’s authenticated connection didn’t become ready.")
    }

    // Startup holds the profile lock while creating the initial native document.
    func prepareWorkspace() throws -> URL {
        let state = root.appending(path: "state", directoryHint: .isDirectory)
        for directory in [state, root.appending(path: "Files"), root.appending(path: "repos"), root.appending(path: "tmp")] {
            try Self.privateDirectory(directory)
        }
        let home = openCodeState.appending(path: "home", directoryHint: .isDirectory)
        let isNewProfile = !hasOpenCodeProfile
        // A failed first run must leave setup available on retry. Only publish
        // a brand-new profile once its configuration is complete.
        let work = isNewProfile ? state.appending(path: "setup-" + UUID().uuidString) : openCodeState
        if isNewProfile {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        defer { if isNewProfile && Self.entryExists(work) { try? FileManager.default.removeItem(at: work) } }
        let stagedHome = work.appending(path: "home", directoryHint: .isDirectory)
        let config = stagedHome.appending(path: ".config", directoryHint: .isDirectory)
        let profile = config.appending(path: "opencode", directoryHint: .isDirectory)
        for directory in [work, stagedHome, config, profile] { try Self.privateDirectory(directory) }
        // Existing native documents and credentials remain where OpenCode saved them.
        guard !["opencode.json", "opencode.jsonc"].contains(where: { Self.entryExists(profile.appending(path: $0)) }) else {
            // The updated app carries newer bundled archives. Move the owner's existing declarations to
            // them, keeping their settings and choices. A config that can't be read stays untouched.
            _ = try? OCNewWorkspace.upgradeBundledPlugins(in: profile, for: profile.path)
            return home
        }
        var settings = ["experimental": try OCNewWorkspace.experiments(fresh: isNewProfile)]
        do {
            // Only a brand-new workspace gets the starting plugins. In any other, a missing one was removed.
            if isNewProfile {
                let directory = home.appending(path: ".config/opencode").path
                let start = try OCNewWorkspace.prepare(profile, for: directory)
                settings.merge(start) { _, new in new }
            }
            let data = try Data((OCValue.object(settings).json(pretty: true) + "\n").utf8)
            try Self.writeNewPrivateFile(data, at: profile.appending(path: "opencode.jsonc"))
            if isNewProfile { try FileManager.default.moveItem(at: work, to: openCodeState) }
        } catch let error as OCError {
            throw error
        } catch {
            throw OCError("Couldn’t save the initial OpenCode settings.")
        }
        return home
    }

    private static func entryExists(_ path: URL) -> Bool {
        var metadata = stat()
        return lstat(path.path, &metadata) == 0 || errno != ENOENT
    }

    static func writeNewPrivateFile(_ data: Data, at url: URL) throws {
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
        } catch {
            try? file.close()
            unlink(url.path)
            throw error
        }
    }

    private func spawn(profile: URL, password: String, lease: Pipe, output: Pipe, handoff: Pipe, lock: Int32) throws -> pid_t {
        let input = lease.fileHandleForReading.fileDescriptor
        let outputFD = output.fileHandleForWriting.fileDescriptor
        let handoffInput = handoff.fileHandleForReading.fileDescriptor
        let handoffWriter = handoff.fileHandleForWriting.fileDescriptor
        let lockFD: Int32 = lock == 42 ? 43 : 42
        let endpointFD = Self.handoffDescriptor(avoiding: [input, outputFD, lock, lockFD, handoffInput, handoffWriter])
        defer { try? handoff.fileHandleForReading.close() }
        let targets: Set<Int32> = [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO, lockFD, endpointFD]
        var copies: [Int32] = []
        defer { for descriptor in copies { close(descriptor) } }
        func keepSource(_ descriptor: Int32) throws -> Int32 {
            let source = try Self.sourceForSpawn(descriptor, avoiding: targets)
            if source != descriptor { copies.append(source) }
            return source
        }
        let stdinSource = try keepSource(input)
        let stdoutSource = try keepSource(outputFD)
        let lockSource = try keepSource(lock)
        let endpointSource = try keepSource(handoffInput)
        var fileActions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        let problem = OCError("Couldn’t start the bundled OpenCode server.")
        guard posix_spawn_file_actions_init(&fileActions) == 0 else { throw problem }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw problem }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_addchdir(&fileActions, directory) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, stdinSource, STDIN_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, stdoutSource, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, lockSource, lockFD) == 0,
              posix_spawn_file_actions_adddup2(&fileActions, endpointSource, endpointFD) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0 else {
            throw problem
        }
        // The child retains the profile lock until it exits. The parent's pipe writer is never inherited.
        // OpenCode owns its data in the workspace XDG directories. Older
        // non-portable builds still resolve provider sign-ins through the login home.
        let home = loginHome ?? profile
        var environment = [
            "HOME": home.path,
            "PATH": Self.searchPath(home: home),
            "LANG": "en_US.UTF-8",
            "TMPDIR": root.appending(path: "tmp").path,
            "XDG_CONFIG_HOME": profile.appending(path: ".config").path,
            "XDG_DATA_HOME": profile.appending(path: ".local/share").path,
            "XDG_STATE_HOME": profile.appending(path: ".local/state").path,
            "XDG_CACHE_HOME": profile.appending(path: ".cache").path,
            "OPENCODE_PASSWORD": password,
            Self.fallbackEndpointEnvironment: String(endpointFD),
            // The signed app updates the bundled executable as a unit.
            "OPENCODE_DISABLE_AUTOUPDATE": "1",
        ]
        if isolatesProviderConfig {
            environment["CLAUDE_CONFIG_DIR"] = Self.claudeConfigDirectory(under: home)
        }
        var argv = [executable.path, "serve", "--stdio", "--hostname", "127.0.0.1", "--port", String(port)].map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else { throw problem }
        argv.append(nil)
        envp.append(nil)
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable.path, &fileActions, &attributes, &argv, &envp) == 0 else { throw problem }
        try? lease.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        return pid
    }

    // The receiver only accepts decimal descriptors 44...63; 42 and 43 belong to the profile lock.
    nonisolated static let fallbackEndpointEnvironment = "UNBOUND_FALLBACK_ENDPOINT_FD"
    nonisolated static let handoffDescriptors: ClosedRange<Int32> = 44...63
    nonisolated static let handoffByteLimit = 4096

    // A spawn target can be an input to a later action (for example, the
    // handoff pipe can get fd 42, the lock target). Preserve just those sources
    // above every target; the scratch copy is closed in both processes.
    nonisolated static func sourceForSpawn(_ descriptor: Int32, avoiding targets: Set<Int32>) throws -> Int32 {
        guard targets.contains(descriptor) else { return descriptor }
        let firstSafe = (targets.max() ?? handoffDescriptors.upperBound) + 1
        let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, firstSafe)
        guard copy >= 0 else { throw OCError("Couldn’t start the bundled OpenCode server.") }
        return copy
    }

    // Prefer a descriptor not already open in this process.
    nonisolated static func handoffDescriptor(avoiding used: Set<Int32>) -> Int32 {
        for descriptor in handoffDescriptors where !used.contains(descriptor) {
            if fcntl(descriptor, F_GETFD) == -1 && errno == EBADF { return descriptor }
        }
        return handoffDescriptors.first { !used.contains($0) } ?? handoffDescriptors.upperBound
    }

    nonisolated static func handoffPayload(pid: pid_t, url: URL, password: String) -> Data? {
        guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil, url.path.isEmpty || url.path == "/",
              url.query == nil, url.fragment == nil, !password.isEmpty else { return nil }
        let record = Handoff(pid: pid, url: url.absoluteString, password: password)
        guard let data = try? JSONEncoder().encode(record), data.count <= handoffByteLimit else { return nil }
        return data
    }

    // Suppress SIGPIPE and stay non-blocking so an old plugin that never reads cannot stall or kill startup.
    nonisolated static func writeHandoff(_ data: Data, to descriptor: Int32) -> Bool {
        guard !data.isEmpty, data.count <= handoffByteLimit else { return false }
        guard fcntl(descriptor, F_SETNOSIGPIPE, Int32(1)) == 0 else { return false }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
        var written = 0
        while written < data.count {
            let count = data.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return Darwin.write(descriptor, base.advanced(by: written), data.count - written)
            }
            if count > 0 {
                written += count
            } else if count < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private struct Handoff: Encodable {
        let pid: pid_t
        let url: String
        let password: String
    }

    private static func isExecutableHelper(_ file: URL) -> Bool {
        var metadata = stat()
        return lstat(file.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG &&
            FileManager.default.isExecutableFile(atPath: file.path)
    }

    private static func checkExecutable(_ file: URL) throws {
        guard isExecutableHelper(file) else {
            throw OCError("This copy of Unbound is missing its bundled OpenCode server.")
        }
        var code: SecStaticCode?
        let flags = SecCSFlags()
        guard SecStaticCodeCreateWithPath(file as CFURL, flags, &code) == errSecSuccess,
              let code, SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw OCError("The bundled OpenCode server’s signature couldn’t be verified.")
        }
    }

    static func privateDirectory(_ path: URL, parents: Bool = false, privateOnly: Bool = false) throws {
        var metadata = stat()
        if lstat(path.path, &metadata) != 0 && errno == ENOENT {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: parents,
                                                    attributes: [.posixPermissions: 0o700])
        }
        guard lstat(path.path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == geteuid(), metadata.st_mode & (privateOnly ? 0o077 : 0o022) == 0 else {
            throw OCError("OpenCode’s workspace must be owned by this user and protected from other users’ changes.")
        }
    }

    private static func acquireLock(_ root: URL) async throws -> Int32 {
        let path = root.appending(path: "runtime.lock").path
        let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw OCError("Couldn’t lock the local OpenCode workspace.") }
        var acquired = false
        defer { if !acquired { close(descriptor) } }
        guard isPrivateLock(descriptor, at: path) else {
            throw OCError("OpenCode’s workspace lock isn’t private.")
        }

        // On a quick reopen, the previous helper may still be closing its stdin lease.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while true {
            try Task.checkCancellation()
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                guard isPrivateLock(descriptor, at: path) else {
                    throw OCError("OpenCode’s workspace lock changed while waiting.")
                }
                acquired = true
                return descriptor
            }
            guard errno == EWOULDBLOCK else { throw OCError("Couldn’t lock the local OpenCode workspace.") }
            let now = clock.now
            guard now < deadline else { throw OCError("This workspace is already in use.") }
            try await Task.sleep(until: min(deadline, now + .milliseconds(80)), clock: clock)
        }
    }

    private static func isPrivateLock(_ descriptor: Int32, at path: String) -> Bool {
        var file = stat()
        var entry = stat()
        return fstat(descriptor, &file) == 0 && file.st_mode & S_IFMT == S_IFREG
            && file.st_uid == geteuid() && file.st_nlink == 1 && file.st_mode & 0o077 == 0
            && lstat(path, &entry) == 0 && entry.st_dev == file.st_dev && entry.st_ino == file.st_ino
    }

    nonisolated private static func isChild(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size
            && info.pbi_ppid == UInt32(getpid()) && info.pbi_pgid == UInt32(pid)
    }

    nonisolated private static func ownsListener(_ pid: pid_t, port: Int) -> Bool {
        guard isChild(pid), (1...65535).contains(port) else { return false }
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0, size <= 2 * 1024 * 1024 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let read = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard read > 0 else { return false }
        return descriptors.prefix(Int(read) / stride).contains { fd in
            guard fd.proc_fdtype == PROX_FDTYPE_SOCKET else { return false }
            var socket = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &socket, size) == size,
                  socket.psi.soi_family == AF_INET, socket.psi.soi_protocol == IPPROTO_TCP else { return false }
            let tcp = socket.psi.soi_proto.pri_tcp
            return tcp.tcpsi_state == TSI_S_LISTEN
                && tcp.tcpsi_ini.insi_lport == Int32(UInt16(port).bigEndian)
                && tcp.tcpsi_ini.insi_laddr.ina_46.i46a_addr4.s_addr == INADDR_LOOPBACK.bigEndian
        }
    }

    private static func session(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        // The event stream stays open for as long as the app does, so only the startup probe has a limit.
        if timeout == 1 { config.timeoutIntervalForResource = 1 }
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.connectionProxyDictionary = ["HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0]
        return URLSession(configuration: config, delegate: OCMacNoRedirects(), delegateQueue: nil)
    }

    private static func drain(_ output: FileHandle, report: AsyncStream<URL>.Continuation) {
        Task.detached {
            defer {
                try? output.close()
                report.finish()
            }
            var ready = Data()
            var first = true
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let length = buffer.withUnsafeMutableBytes {
                    Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count)
                }
                if length < 0 && errno == EINTR { continue }
                guard length > 0 else { return }
                if first {
                    let chunk = buffer.prefix(length)
                    let end = chunk.firstIndex(of: 10) ?? chunk.endIndex
                    ready.append(contentsOf: chunk[..<end])
                    guard ready.count <= 4096 else {
                        report.finish()
                        first = false
                        continue
                    }
                    if end != chunk.endIndex {
                        first = false
                        if let result = try? JSONDecoder().decode(Ready.self, from: ready),
                           result.url.scheme == "http", result.url.host == "127.0.0.1",
                           OCAPI.valid(result.url), result.url.port != nil {
                            report.yield(result.url)
                        }
                        report.finish()
                    }
                }
            }
        }
    }

    private struct Ready: Decodable { let url: URL }

    @MainActor
    private final class Run {
        let pid: pid_t
        let output: FileHandle
        private let lease: FileHandle
        private var handoff: FileHandle?
        private let lock: Int32
        private var watcher: (any DispatchSourceProcess)?
        private var escalation: Task<Void, Never>?
        private(set) var stopping = false
        var transport: URLSession?

        init(pid: pid_t, lease: Pipe, output: Pipe, handoff: FileHandle, lock: Int32) {
            self.pid = pid
            self.lease = lease.fileHandleForWriting
            self.output = output.fileHandleForReading
            self.handoff = handoff
            self.lock = lock
        }

        func watch(_ exited: @escaping @MainActor () -> Void) {
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            watcher = source
            // Keep the monitor until the child is reaped, even if the SwiftUI view has gone away.
            source.setEventHandler {
                Task { @MainActor in
                    self.watcher?.cancel()
                    self.watcher = nil
                    self.escalation?.cancel()
                    self.escalation = nil
                    self.transport?.retire()
                    self.transport = nil
                    self.closeHandoff()
                    try? self.lease.close()
                    // The exited child is still unreaped and owns this process group.
                    if OCMacServer.isChild(self.pid) { kill(-self.pid, SIGKILL) }
                    _ = waitpid(self.pid, nil, 0)
                    close(self.lock)
                    exited()
                }
            }
            source.resume()
        }

        func offerHandoff(url: URL, password: String) {
            guard let handoff else { return }
            if !stopping, let data = OCMacServer.handoffPayload(pid: pid, url: url, password: password) {
                _ = OCMacServer.writeHandoff(data, to: handoff.fileDescriptor)
            }
            closeHandoff()
        }

        func closeHandoff() {
            guard let handoff else { return }
            self.handoff = nil
            try? handoff.close()
        }

        func stop() {
            guard !stopping else { return }
            stopping = true
            transport?.retire()
            transport = nil
            closeHandoff()
            try? lease.close()
            escalation = Task {
                for signal in [SIGTERM, SIGKILL] {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard OCMacServer.isChild(pid) else { return }
                    kill(-pid, signal)
                }
            }
        }
    }
}

private final class OCMacNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif

import Foundation
import Security

// Unbound's background part on the Mac. launchd keeps it running while the app is closed. It starts tools as its own
// children, so macOS asks for their permissions in Unbound's name. It runs only the tools listed here.

struct Tool: Sendable {
    let name: String
    let arguments: [String]
    let environment: [String: String]
    /// Who must have signed the program. It runs with Unbound's permissions, so a swapped one must not start.
    /// Without a signer, this same program does the work, and must be signed as this one is.
    let signer: (identifier: String, team: String)?

    /// Checks the started program itself: a file could be swapped between a check and the start.
    func isGenuine(_ pid: pid_t) -> Bool {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess, let code,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private var requirement: SecRequirement? {
        var requirement: SecRequirement?
        if let (identifier, team) = signer {
            let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
            SecRequirementCreateWithString(rule as CFString, [], &requirement)
        } else {
            var own: SecCode?
            var file: SecStaticCode?
            guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
                  SecCodeCopyStaticCode(own, [], &file) == errSecSuccess, let file else { return nil }
            SecCodeCopyDesignatedRequirement(file, [], &requirement)
        }
        return requirement
    }
}

let tools = [
    Tool(name: "imsg", arguments: ["rpc"], environment: ["IMSG_CONTACTS_SOURCE": "addressbook"],
         signer: (identifier: "com.steipete.imsg", team: "Y5PE65HELJ")),
    // A live picture of the main screen, for as long as the owner's app is connected.
    Tool(name: "screen", arguments: ["screen"], environment: [:], signer: nil),
    // Fills in the macOS password window that is open, from the private card in the chat.
    Tool(name: "password", arguments: ["password"], environment: [:], signer: nil),
]

// The app always supplies UnboundMacToolsStoragePath; standalone test builds omit it and fall back to "Unbound/Tools".
let storagePath: String = {
    guard let value = Bundle.main.object(forInfoDictionaryKey: "UnboundMacToolsStoragePath") as? String,
          !value.isEmpty,
          value == value.trimmingCharacters(in: .whitespacesAndNewlines),
          !value.contains("\u{0}"),
          value.split(separator: "/", omittingEmptySubsequences: false)
              .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        return "Unbound/Tools"
    }
    return value
}()
let folder = URL.applicationSupportDirectory.appending(path: storagePath)

// Checks and requests run in a short child: macOS can keep telling a running program its old answer.
if let command = CommandLine.arguments.dropFirst().first {
    switch command {
    case "check":
        let arguments = CommandLine.arguments
        let build = arguments.count > 2 ? arguments[2] : ""
        let path = arguments.count > 3 ? arguments[3] : Permission.executablePath()
        let pid = arguments.count > 4 ? Int32(arguments[4]) ?? getpid() : getpid()
        print(Permission.report(build: build, folder: folder, path: path, pid: pid))
    case "screen-check":
        exit(ScreenCheck.run(arguments: Array(CommandLine.arguments.dropFirst(2))))
    case "request": Permission(rawValue: CommandLine.arguments.last ?? "")?.request()
    case "state":
        guard CommandLine.arguments.count == 3, let permission = Permission(rawValue: CommandLine.arguments[2]) else { exit(64) }
        print(permission.state(folder: folder).rawValue)
    case "screen":
        let share = ScreenShare()
        share.run()
        withExtendedLifetime(share) { dispatchMain() }
    case "password":
        let password = MacPassword()
        password.run()
        withExtendedLifetime(password) { dispatchMain() }
    default: exit(64)
    }
    exit(0)
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("unbound-tools: \(message): \(String(cString: strerror(errno)))\n".utf8))
    exit(1)
}

/// A socket that only the owner can open.
func listen(at path: String) -> Int32 {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let room = MemoryLayout.size(ofValue: address.sun_path)
    guard path.utf8.count < room else { fail("the socket path is too long") }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    guard listener >= 0 else { fail("socket") }
    guard fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else { fail("nonblocking socket") }
    let active = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard active < 0, errno == ENOENT || errno == ECONNREFUSED else { fail("a listener already owns this socket") }
    guard fcntl(listener, F_SETFL, 0) == 0 else { fail("blocking socket") }
    unlink(path)
    umask(0o177)
    let bound = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, Darwin.listen(listener, 16) == 0 else { fail("listen") }
    umask(0o077)
    _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
    return listener
}

/// Starts the tool with the connection as its input and output. It waits, not yet running, until its signature is checked.
func start(_ tool: Tool, in folder: URL, connection: Int32) -> pid_t? {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_adddup2(&actions, connection, 0)
    posix_spawn_file_actions_adddup2(&actions, connection, 1)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    // The child must not inherit an ignored or blocked SIGTERM, or it could outlive this process.
    var defaults = sigset_t()
    sigemptyset(&defaults)
    sigaddset(&defaults, SIGTERM)
    posix_spawnattr_setsigdefault(&attributes, &defaults)
    var unblocked = sigset_t()
    sigemptyset(&unblocked)
    posix_spawnattr_setsigmask(&attributes, &unblocked)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_START_SUSPENDED))
    guard let program = tool.signer == nil ? Bundle.main.executableURL?.deletingLastPathComponent().appending(path: "unbound-tools")
        : folder.appending(path: tool.name) else { return nil }
    let path = program.path(percentEncoded: false)
    var arguments: [UnsafeMutablePointer<CChar>?] = ([path] + tool.arguments).map { strdup($0) } + [nil]
    let values = ProcessInfo.processInfo.environment.merging(tool.environment) { $1 }
    var environment: [UnsafeMutablePointer<CChar>?] = values.map { strdup("\($0)=\($1)") } + [nil]
    defer { (arguments + environment).forEach { free($0) } }
    var pid: pid_t = 0
    guard posix_spawn(&pid, path, &actions, &attributes, &arguments, &environment) == 0 else { return nil }
    guard tool.isGenuine(pid) else {
        kill(pid, SIGKILL)
        waitpid(pid, nil, 0)
        return nil
    }
    kill(pid, SIGCONT)
    return pid
}

do {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path(percentEncoded: false))
} catch { fail("can't prepare \(folder.lastPathComponent)") }

// Serialize startup before touching sockets. Check status first: a running older version won't hold this lock.
let listenerLock = open(folder.appending(path: "listener.lock").path, O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
guard listenerLock >= 0, flock(listenerLock, LOCK_EX | LOCK_NB) == 0 else { fail("another tools listener is starting or running") }
let status = StatusServer(listener: listen(at: folder.appending(path: "status.sock").path(percentEncoded: false)))
let programs = folder.appending(path: "Programs")

signal(SIGTERM, SIG_IGN)
signal(SIGPIPE, SIG_IGN)
// Everything below runs on the main queue, so the list of children needs no lock.
var children: [pid_t: DispatchSourceProcess] = [:]
var stopping = false
var sources: [any DispatchSourceProtocol] = []

for tool in tools {
    let listener = listen(at: folder.appending(path: "\(tool.name).sock").path(percentEncoded: false))
    let source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
    source.setEventHandler {
        let connection = accept(listener, nil, nil)
        guard connection >= 0 else { return }
        defer { close(connection) }
        guard !stopping, let pid = start(tool, in: programs, connection: connection) else { return }
        let exited = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        exited.setEventHandler {
            var status: Int32 = 0
            waitpid(pid, &status, 0)
            children.removeValue(forKey: pid)?.cancel()
            if stopping, children.isEmpty { exit(0) }
        }
        children[pid] = exited
        exited.resume()
    }
    source.resume()
    sources.append(source)
}

status.start()

let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
terminate.setEventHandler {
    stopping = true
    if children.isEmpty { exit(0) }
    children.keys.forEach { kill($0, SIGTERM) }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
        children.keys.forEach { kill($0, SIGKILL) }
        exit(0)
    }
}
terminate.resume()
dispatchMain()

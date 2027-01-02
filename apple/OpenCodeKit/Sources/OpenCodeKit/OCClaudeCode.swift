#if os(macOS)
import Darwin
import Foundation

/// Finds, installs and signs in to Claude Code, which OpenCode uses to reach a Claude plan.
struct OCClaudeCode: Sendable {
    enum State: Equatable, Sendable { case ready, signedOut, missing, outdated }

    var state: @Sendable () async throws -> State
    var install: @Sendable () async throws -> Void
    var signIn: @Sendable () async throws -> Void

    static let downloadPage = URL(string: "https://code.claude.com/docs/en/setup")!
    /// The oldest release OpenCode accepts.
    private static let oldest = [2, 1, 248]
    /// Bash reads the whole script before it runs any of it, so a dropped download installs nothing.
    private static let installer = """
    script=$(/usr/bin/curl --proto '=https' --tlsv1.2 --max-time 60 -fsSL https://claude.ai/install.sh) && exec /bin/bash -c "$script"
    """

    static func onThisMac() -> Self {
        let profile = OCBuildProfile.current
        let loginHome = FileManager.default.homeDirectoryForCurrentUser
        let home = profile.usesIsolatedMacStorage ? profile.macOpenCodeHome(under: loginHome) : loginHome
        let isolated = profile.usesIsolatedMacStorage
        return Self(state: { try await state(home: home, isolated: isolated) }, install: {
            let bash = URL(fileURLWithPath: "/bin/bash")
            let path = installerPath(home: home, isolated: isolated)
            let result = try await run(bash, ["-c", installer], home: home, isolated: isolated,
                                       path: path, limit: .seconds(600))
            guard result.status == 0 else {
                throw OCError("Claude Code’s installer didn’t finish.")
            }
        }, signIn: {
            guard let program = find(home: home) else { throw OCError("Claude Code isn’t on this Mac.") }
            guard try await run(program, ["auth", "login", "--claudeai"], home: home, isolated: isolated, limit: .seconds(600)).status == 0 else {
                throw OCError("Claude Code didn’t finish signing in.")
            }
        })
    }

    static func installerPath(home: URL, isolated: Bool,
                              shared: [String] = OCMacServer.sharedExecutableDirectories) -> String {
        // The vendor installer may remove old global npm installs when it finds npm.
        // Keep Homebrew and other shared programs out of an isolated install.
        OCMacServer.searchPath(home: home, shared: isolated ? [] : shared)
    }

    static func state(home: URL, isolated: Bool = false) async throws -> State {
        guard let program = find(home: home) else { return .missing }
        let version = try await run(program, ["--version"], home: home, isolated: isolated, limit: .seconds(20))
        guard version.status == 0, let current = isCurrent(version.output) else {
            throw OCError("Claude Code didn’t start.")
        }
        guard current else { return .outdated }
        return try await run(program, ["auth", "status"], home: home, isolated: isolated, limit: .seconds(20)).status == 0 ? .ready : .signedOut
    }

    /// Looks where OpenCode looks, in the same order, so both use the same copy.
    static func find(home: URL) -> URL? {
        OCMacServer.searchPath(home: home).split(separator: ":").lazy
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appending(path: "claude") }
            .first { url in
                var folder: ObjCBool = false
                return FileManager.default.fileExists(atPath: url.path, isDirectory: &folder)
                    && !folder.boolValue && FileManager.default.isExecutableFile(atPath: url.path)
            }
    }

    static func isCurrent(_ output: String) -> Bool? {
        guard let word = output.split(whereSeparator: \.isWhitespace).first,
              let release = word.split(whereSeparator: { $0 == "-" || $0 == "+" }).first else { return nil }
        let parts = release.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard parts.count == 3, numbers.count == 3 else { return nil }
        return !numbers.lexicographicallyPrecedes(oldest)
    }

    @concurrent
    private static func run(_ program: URL, _ arguments: [String], home: URL, isolated: Bool,
                            path: String? = nil, limit: Duration) async throws -> (status: Int32, output: String) {
        let process = Process()
        let wantsOutput = arguments == ["--version"]
        let output = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.currentDirectoryURL = home
        var environment = [
            "HOME": home.path,
            "PATH": path ?? OCMacServer.searchPath(home: home),
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "SHELL": "/bin/zsh",
            "LANG": "en_US.UTF-8",
            "TMPDIR": NSTemporaryDirectory(),
        ]
        if isolated { environment["CLAUDE_CONFIG_DIR"] = OCMacServer.claudeConfigDirectory(under: home) }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        // Only the version is read. A sign-in can print a private link.
        process.standardOutput = wantsOutput ? output : FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now + limit
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard process.terminationReason == .exit else { throw OCError("Claude Code stopped unexpectedly.") }
        guard wantsOutput else { return (process.terminationStatus, "") }
        // A helper it started could hold the pipe open, so never wait for the end of it.
        let reader = output.fileHandleForReading.fileDescriptor
        _ = fcntl(reader, F_SETFL, O_NONBLOCK)
        var bytes = [UInt8](repeating: 0, count: 128)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(reader, $0.baseAddress, $0.count) }
        return (process.terminationStatus, String(decoding: bytes.prefix(max(count, 0)), as: UTF8.self))
    }
}
#endif

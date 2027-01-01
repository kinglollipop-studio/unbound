import Foundation
import Observation

/// Device-local receipts for the native login terminals Unbound starts. They contain
/// no terminal input or output, and are separate from the ordinary shell inventory.
@Observable @MainActor
final class OCProviderLoginTerminals {
    static let shared = OCProviderLoginTerminals()
    static let loginSeconds = 600
    private static let title = "Unbound Claude Code sign-in"
    static var cleanupError: OCError { OCError("OpenCode didn’t confirm that the sign-in terminal closed.") }

    private struct Receipt: Codable {
        let id: UUID
        let directory: String
        let created: Date
        var terminalID: String?

        var marker: String { OCPty.loginMarkerPrefix + id.uuidString }
        var filename: String { id.uuidString + ".json" }
    }

    struct Attempt {
        fileprivate let receiptID: UUID
        fileprivate let scope: String
        let directory: String
        let terminalID: String
    }

    private let folder: URL
    @ObservationIgnored private var active: Set<UUID> = []
    @ObservationIgnored private var operations: Set<String> = []
    @ObservationIgnored private var requestedRecovery: [String: OCAPI] = [:]
    private var failedScopes: Set<String> = []

    init(folder: URL = .applicationSupportDirectory.appending(path: "\(OCBuildProfile.current.storageDirectory)/SignInTerminals")) {
        self.folder = folder
    }

    func open(api: OCAPI, directory: String, stillRequested: () -> Bool = { true }) async throws -> Attempt {
        let scope = api.pendingTaskScope
        guard operations.insert(scope).inserted else {
            throw OCError("A sign-in terminal is already being opened or closed.")
        }
        defer { endOperation(scope) }
        let failures = try await recoverReceipts(api: api, scope: scope)
        markCleanup(!failures.isEmpty, scope: scope)
        guard failures.isEmpty else { throw Self.cleanupError }
        guard try !receipts(in: scope).contains(where: { active.contains($0.id) }) else {
            throw OCError("A sign-in terminal is already open on this device.")
        }
        guard stillRequested() else { throw CancellationError() }
        try await OCClaudeHostAuth(api: api, directory: directory).requireDefaultSignIn()
        try Task.checkCancellation()
        guard stillRequested() else { throw CancellationError() }
        var receipt = Receipt(id: UUID(), directory: directory, created: .now)
        let scopeFolder = folder.appending(path: scope, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scopeFolder, withIntermediateDirectories: true)
        try JSONEncoder().encode(receipt).write(to: url(for: receipt, scope: scope), options: .atomic)

        let pty = OCPty(api: api, directory: directory)
        let id: String
        do {
            id = try await pty.createLogin(arguments: Self.arguments(marker: receipt.marker), title: Self.title)
        } catch {
            markCleanup(true, scope: scope)
            try Task.checkCancellation()
            // A retry could run Claude twice. Find the exact marker, never by the title or by newest shell.
            guard let recovered = try await pty.loginTerminal(marked: receipt.marker) else { throw Self.cleanupError }
            id = recovered
            markCleanup(false, scope: scope)
        }
        receipt.terminalID = id
        // The initial, durable marker is sufficient to recover even if recording
        // the acknowledged ID fails. The ID distinguishes a vanished terminal from a late create.
        try? JSONEncoder().encode(receipt).write(to: url(for: receipt, scope: scope), options: .atomic)
        active.insert(receipt.id)
        return Attempt(receiptID: receipt.id, scope: scope, directory: directory, terminalID: id)
    }

    func close(_ attempt: Attempt, api: OCAPI) async throws {
        let scope = api.pendingTaskScope
        guard attempt.scope == scope else { throw Self.cleanupError }
        active.remove(attempt.receiptID)
        guard operations.insert(scope).inserted else {
            requestedRecovery[scope] = api
            markCleanup(true, scope: scope)
            throw Self.cleanupError
        }
        defer { endOperation(scope) }
        do {
            guard let receipt = try receipts(in: scope).first(where: { $0.id == attempt.receiptID }) else { return }
            try await OCPty(api: api, directory: receipt.directory).remove(attempt.terminalID)
            try FileManager.default.removeItem(at: url(for: receipt, scope: scope))
        } catch {
            markCleanup(true, scope: scope)
            throw error
        }
    }

    /// At launch and after a lost connection, clean up only receipts from the
    /// same pairing that no visible sign-in is still using.
    func recover(api: OCAPI) async throws -> [UUID] {
        let scope = api.pendingTaskScope
        guard operations.insert(scope).inserted else {
            requestedRecovery[scope] = api
            return []
        }
        defer { endOperation(scope) }
        do {
            let failures = try await recoverReceipts(api: api, scope: scope)
            markCleanup(!failures.isEmpty, scope: scope)
            return failures
        } catch {
            if !Task.isCancelled { markCleanup(true, scope: scope) }
            throw error
        }
    }

    func cleanupNeeded(for api: OCAPI) -> Bool {
        failedScopes.contains(api.pendingTaskScope)
    }

    /// Resolve a create that reached the server after an empty recovery scan.
    /// The event is a cue to read the exact native row again, not authority to delete it.
    func reconcileCreation(_ row: OCValue, api: OCAPI) async {
        guard let marker = OCPty.loginMarker(in: row), let directory = row["cwd"].string,
              let receipts = try? receipts(in: api.pendingTaskScope),
              receipts.contains(where: { $0.marker == marker && $0.directory == directory && !active.contains($0.id) }) else { return }
        _ = try? await recover(api: api)
    }

    private func markCleanup(_ needed: Bool, scope: String) {
        if needed { failedScopes.insert(scope) } else { failedScopes.remove(scope) }
    }

    private func endOperation(_ scope: String) {
        operations.remove(scope)
        if let api = requestedRecovery.removeValue(forKey: scope) {
            Task { _ = try? await recover(api: api) }
        }
    }

    private func recoverReceipts(api: OCAPI, scope: String) async throws -> [UUID] {
        var failures: [UUID] = []
        for saved in try receipts(in: scope) where !active.contains(saved.id) {
            try Task.checkCancellation()
            var receipt = saved
            let pty = OCPty(api: api, directory: receipt.directory)
            do {
                if let id = try await pty.loginTerminal(marked: receipt.marker) {
                    guard receipt.terminalID == nil || receipt.terminalID == id else {
                        failures.append(receipt.id)
                        continue
                    }
                    if receipt.terminalID == nil {
                        receipt.terminalID = id
                        try? JSONEncoder().encode(receipt).write(to: url(for: receipt, scope: scope), options: .atomic)
                    }
                    try await pty.remove(id)
                } else if receipt.terminalID == nil {
                    // An empty inventory can't disprove a create still in flight.
                    // Keep its marker for later reconciliation even after the normal request window.
                    if Date.now.timeIntervalSince(receipt.created) < 60 { failures.append(receipt.id) }
                    continue
                }
                try FileManager.default.removeItem(at: url(for: receipt, scope: scope))
            } catch {
                failures.append(receipt.id)
            }
        }
        return failures
    }

    private func url(for receipt: Receipt, scope: String) -> URL {
        folder.appending(path: scope, directoryHint: .isDirectory).appending(path: receipt.filename)
    }

    private func receipts(in scope: String) throws -> [Receipt] {
        let scopeFolder = folder.appending(path: scope, directoryHint: .isDirectory)
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: scopeFolder, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        return try files.filter { $0.pathExtension == "json" }.map { file in
            let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: file))
            guard receipt.filename == file.lastPathComponent else { throw Self.cleanupError }
            return receipt
        }
    }

    private static func arguments(marker: String) -> [String] {
        let script = OCClaudeHostAuth.executablePrelude + "\n" + #"""
        if [ -x /usr/bin/timeout ]; then
            exec /usr/bin/timeout --foreground --kill-after=2s \#(loginSeconds)s "$claude" auth login --claudeai
        fi
        if [ -x /usr/bin/perl ]; then
            exec /usr/bin/perl -e '
                my $seconds = shift;
                my $stop;
                $SIG{ALRM} = sub { $stop = 124 };
                $SIG{HUP} = $SIG{TERM} = $SIG{INT} = sub { $stop = 130 };
                my $child = fork;
                defined $child or exit 125;
                if (!$child) {
                    $SIG{ALRM} = $SIG{HUP} = $SIG{TERM} = $SIG{INT} = "DEFAULT";
                    exec @ARGV or exit 127;
                }
                alarm $seconds;
                while (1) {
                    my $finished = waitpid($child, 1);
                    if ($finished == $child) { exit(($? & 127) ? 128 + ($? & 127) : $? >> 8); }
                    $finished == -1 and exit 125;
                    if ($stop) { kill "KILL", $child; waitpid($child, 0); exit $stop; }
                    select undef, undef, undef, 0.25;
                }
            ' \#(loginSeconds) "$claude" auth login --claudeai
        fi
        exit 125
        """#
        // Using env avoids the login-shell flag stock OpenCode adds to sh.
        return ["/bin/sh", "-c", script, marker]
    }
}

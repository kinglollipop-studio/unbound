import Foundation
import Observation

/// The GitHub repositories one project uses. The project's own opencode.jsonc is the list,
/// so OpenCode tells every agent in the project about them without a restart.
@MainActor @Observable
final class OCProjectRepositories {
    enum Copy: Equatable {
        case checking, copying(Double?), ready(updated: Date?), missing(String?)
    }
    fileprivate struct Destination: Hashable {
        let repository: String
        let folder: String
    }
    struct Row: Identifiable, Equatable {
        let alias: String
        let folder: String
        var repository: OCRepository
        var copy = Copy.checking
        var copyMark = OCRepositoryCopyMark()
        var copyFinishedAt: ContinuousClock.Instant?
        var id: String { repository.id }
        fileprivate var destination: Destination { Destination(repository: id, folder: folder) }
    }

    let api: OCAPI
    let directory: String
    let home: String
    private(set) var rows: [Row] = []
    private(set) var account: OCGitHub.Account?
    private(set) var loaded = false
    private(set) var saving = false
    private(set) var issue: String?
    private(set) var copyStatusIssue: String?
    private(set) var accountIssue: String?

    @MainActor @Observable
    final class Revisions {
        static let shared = Revisions()
        private struct Scope: Hashable {
            let server: UUID
            let directory: String
        }
        private var counts: [Scope: UInt64] = [:]

        func current(server: UUID, directory: String) -> UInt64 {
            counts[Scope(server: server, directory: directory)] ?? 0
        }

        func note(server: UUID, directory: String) {
            counts[Scope(server: server, directory: directory), default: 0] &+= 1
        }
    }

    @ObservationIgnored private var copies: [Destination: Progress] = [:]
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var version = 0
    @ObservationIgnored private var accountReadID: UUID?
    /// Only the visible Repositories page opts into the motion. It never changes how copies are read.
    @ObservationIgnored var showsCopyFinishing: (() -> Bool)?
    private struct Progress {
        let run: String
        var hasPath = true
        var cursor = 0
        /// Only the end matters: the latest percentage, or why Git stopped.
        var tail = ""
    }

    init(api: OCAPI, directory: String, home: String) {
        self.api = api
        self.directory = directory
        self.home = home
    }

    /// OpenCode lists running commands by folder. Sharing one lets every project see a copy that is already under way.
    private var command: OCServerCommand { OCServerCommand(api: api, directory: home) }
    var github: OCGitHub { OCGitHub(command: command) }
    /// Some copies are still running, or haven't been looked at yet.
    var isUnsettled: Bool {
        rows.contains {
            switch $0.copy {
            case .checking, .copying: true
            case .ready, .missing: false
            }
        }
    }

    func load() async {
        version &+= 1
        let current = version
        do {
            let document = try await OCGlobalConfig(api: api).file(project: directory).document
            guard version == current, !saving else { return }
            adopt(document)
            loaded = true
            issue = nil
            await refreshCopies()
        } catch {
            if version == current { report(error) }
        }
    }

    func checkAccount() async {
        let ticket = UUID()
        accountReadID = ticket
        defer { if accountReadID == ticket { accountReadID = nil } }
        accountIssue = nil
        do {
            let found = try await github.account()
            if !Task.isCancelled, accountReadID == ticket { account = found }
        } catch {
            if !Task.isCancelled, accountReadID == ticket, account == nil {
                accountIssue = OCServerSelection.explain(error)
            }
        }
    }

    func checkAccountIfUnknown() async {
        guard account == nil, accountReadID == nil else { return }
        await checkAccount()
    }

    func replaceAccount(_ current: OCGitHub.Account?) {
        accountReadID = nil
        account = current
        accountIssue = nil
    }

    private func report(_ error: Error) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        issue = OCServerSelection.explain(error)
    }

    private func adopt(_ document: OCJSONDocument) {
        let known = Dictionary(rows.map { ($0.destination, $0) }) { first, _ in first }
        rows = Self.rows(in: document).map { row in
            var row = row
            if let existing = known[row.destination] {
                row.copy = existing.copy
                row.copyMark = existing.copyMark
                row.copyFinishedAt = existing.copyFinishedAt
            }
            return row
        }
        let destinations = Set(rows.map(\.destination))
        copies = copies.filter { destinations.contains($0.key) }
        if rows.isEmpty { copyStatusIssue = nil }
    }

    nonisolated static func rows(in document: OCJSONDocument) -> [Row] {
        var seen: Set<String> = []
        return document.value["references"].object.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
            .compactMap { alias, value in
                guard let repository = OCRepository(reference: value), let folder = value["path"].string,
                      seen.insert(repository.id).inserted else { return nil }
                return Row(alias: alias, folder: folder, repository: repository)
            }
    }

    // MARK: - Changing the project

    nonisolated static func adding(_ repositories: [OCRepository], to source: Data, home: String) throws -> Data {
        var document = try OCJSONDocument(source)
        for repository in repositories where !rows(in: document).contains(where: { $0.id == repository.id }) {
            let alias = repository.alias(avoiding: document.value["references"].object.keys)
            document = try OCJSONDocument(document.editing(["references", alias], value: repository.reference(folder: repository.folder(home: home))))
        }
        return document.bytes
    }

    /// Returns whether every saved repository is ready or has a copy under way.
    @discardableResult
    func add(_ repositories: [OCRepository]) async throws -> Bool {
        guard !repositories.isEmpty else { return true }
        try await save { try Self.adding(repositories, to: $0.original ?? Data(), home: home) }
        return await copyAdded(repositories)
    }

    func copyAdded(_ repositories: [OCRepository]) async -> Bool {
        await refreshCopies()
        guard copyStatusIssue == nil else { return false }
        for repository in repositories {
            guard let row = rows.first(where: { $0.id == repository.id }) else { continue }
            if case .missing = row.copy { await copy(row) }
        }
        return copiesReady(for: repositories)
    }

    func copiesReady(for repositories: [OCRepository]) -> Bool {
        guard copyStatusIssue == nil else { return false }
        return repositories.allSatisfy { repository in
            guard let row = rows.first(where: { $0.id == repository.id }) else { return false }
            switch row.copy {
            case .ready: return true
            case .copying: return copies[row.destination]?.hasPath == true
            case .checking, .missing: return false
            }
        }
    }

    nonisolated static func removing(_ row: Row, from source: Data) throws -> Data {
        let document = try OCJSONDocument(source)
        guard matching(row, in: document) != nil else { throw changedError }
        return try document.editing(["references", row.alias], value: nil)
    }

    nonisolated static func settingBranch(_ branch: String, for row: Row, in source: Data) throws -> Data {
        let document = try OCJSONDocument(source)
        guard var repository = matching(row, in: document) else { throw changedError }
        repository.branch = branch
        return try document.editing(["references", row.alias], value: repository.reference(folder: row.folder))
    }

    private nonisolated static var changedError: OCError {
        OCError("This repository changed on the server. Refresh before trying again.", status: 409)
    }

    private nonisolated static func matching(_ row: Row, in document: OCJSONDocument) -> OCRepository? {
        let current = document.value["references"][row.alias]
        guard let repository = OCRepository(reference: current),
              repository.id == row.id, current["path"].string == row.folder else { return nil }
        return repository
    }

    func remove(_ row: Row) async throws {
        try await save { try Self.removing(row, from: $0.original ?? Data()) }
    }

    func startWork(on branch: String, in row: Row) async throws {
        try await save { try Self.settingBranch(branch, for: row, in: $0.original ?? Data()) }
    }

    private func save(_ edit: (OCFile) throws -> Data) async throws {
        guard !saving else { throw OCError("A save is already in progress.") }
        saving = true
        defer { saving = false }
        let file = try await OCGlobalConfig(api: api).file(project: directory)
        let saved = try await file.write(edit(file), api: api)
        version &+= 1
        adopt(try saved.document)
        loaded = true
        Revisions.shared.note(server: api.scopeID, directory: directory)
    }

    // MARK: - Copies on the server

    func copy(_ row: Row) async {
        // Another project or device may already be copying it.
        await refreshCopies()
        guard copyStatusIssue == nil, let now = rows.first(where: { $0.id == row.id }),
              case .missing = now.copy else { return }
        let destination = now.destination
        do {
            let run = try await command.start(OCRepository.copyCommand(now.repository.slug, to: now.folder),
                                              metadata: now.repository.copyMetadata(to: now.folder))
            if run.running {
                if set(destination, .copying(nil)) { copies[destination] = Progress(run: run.id) }
                return
            }
            // The shell record can disappear before Git's output has been read.
            await readCopiesInOrder { [self] in
                guard set(destination, .checking) else { return }
                copies[destination] = Progress(run: run.id)
                do {
                    try await follow(destination, state: run)
                    if run.exit == 0 { await readCopies(onlyChecking: true) }
                } catch { set(destination, .missing(OCServerSelection.explain(error))) }
            }
        } catch { set(destination, .missing(OCServerSelection.explain(error))) }
    }

    @discardableResult
    private func set(_ destination: Destination, _ copy: Copy) -> Bool {
        guard let index = rows.firstIndex(where: { $0.destination == destination }) else { return false }
        if rows[index].copy != copy {
            var row = rows[index]
            row.copy = copy
            row.copyFinishedAt = row.copyMark.received(copy) && showsCopyFinishing?() == true ? .now : nil
            rows[index] = row
        }
        return true
    }

    func refreshCopies(onlyChecking: Bool = false) async {
        await readCopiesInOrder { await self.readCopies(onlyChecking: onlyChecking) }
    }

    /// One look at a time, in order, and each one finishes even if the page that asked has closed.
    /// Overlapping looks would write older answers over newer ones.
    private func readCopiesInOrder(_ read: @escaping @MainActor () async -> Void) async {
        let task = Task { [previous = refreshing] in
            await previous?.value
            await read()
        }
        refreshing = task
        await task.value
    }

    private func readCopies(onlyChecking: Bool) async {
        guard !rows.isEmpty else { copyStatusIssue = nil; return }
        do {
            let runs = try await command.running().filter { $0.running && $0.metadata["unbound"] == OCRepository.copyKind }
            for row in rows {
                let destination = row.destination
                let matching = runs.filter { run in
                    guard run.metadata["repository"].string == row.id else { return false }
                    // Older apps only recorded the repository, so any destination may still be in use.
                    return run.metadata["path"].string.map { $0 == row.folder } ?? true
                }
                if matching.isEmpty { try await follow(destination) }
                let exact = matching.filter { $0.metadata["path"].string != nil }
                let legacy = matching.filter { $0.metadata["path"].string == nil }
                for run in exact + legacy {
                    guard rows.contains(where: { $0.destination == destination }) else { break }
                    if copies[destination]?.run != run.id {
                        copies[destination] = Progress(run: run.id, hasPath: run.metadata["path"].string != nil)
                    }
                    try await follow(destination)
                    if copies[destination] != nil { break }
                }
            }
            let waiting = rows.filter {
                switch $0.copy {
                case .checking: true
                case .copying: false
                case .ready, .missing: !onlyChecking
                }
            }
            guard !waiting.isEmpty else { copyStatusIssue = nil; return }
            let result = try await command.run(Self.checkCommand(waiting.map { $0.folder }),
                                               timeout: .seconds(20), keepsOutput: false)
            guard result.succeeded else { throw OCError("The server couldn’t check these repositories.") }
            copyStatusIssue = nil
            let found = Self.updates(result.output)
            // A copy can start while the server answers. Its own progress is newer than this.
            for row in waiting where copies[row.destination] == nil {
                if let updated = found[row.folder] { set(row.destination, .ready(updated: updated)) }
                else if case .missing(.some) = rows.first(where: { $0.destination == row.destination })?.copy { continue }
                else { set(row.destination, .missing(nil)) }
            }
        } catch {
            if !Task.isCancelled, !(error is CancellationError) { copyStatusIssue = OCServerSelection.explain(error) }
        }
    }

    private func follow(_ destination: Destination, state: OCServerCommand.Run? = nil) async throws {
        guard var progress = copies[destination] else { return }
        do {
            let run: OCServerCommand.Run
            if let state { run = state } else { run = try await command.state(progress.run) }
            let checkFolder = !run.running && (run.exit == 0 || !progress.hasPath)
            if !checkFolder {
                let page = try await command.output(progress.run, after: progress.cursor)
                progress.cursor = page.cursor
                progress.tail = String((progress.tail + page.text).suffix(4_000))
            }
            guard copies[destination]?.run == progress.run else { return }
            guard run.running else {
                copies[destination] = nil
                set(destination, checkFolder ? .checking : .missing(OCRepository.failure(progress.tail)))
                return
            }
            copies[destination] = progress
            set(destination, .copying(OCRepository.progress(progress.tail)))
        } catch let error as OCError where error.status == 404 && !error.folderMissing {
            // The server pruned or lost the shell record; check the folder to settle its state.
            guard copies[destination]?.run == progress.run else { return }
            copies[destination] = nil
            set(destination, .checking)
        }
    }

    /// Prints the last fetch, in seconds, before each folder that holds a finished copy.
    nonisolated static func checkCommand(_ folders: [String]) -> String {
        """
        if stat -c %Y / >/dev/null 2>&1; then set -- -c %Y; else set -- -f %m; fi
        for p in \(folders.map(OCServerCommand.quote).joined(separator: " ")); do
        [ -e "$p/.git" ] || continue
        t="$(find "$p/.git" -maxdepth 3 \\( -name objects -o -name refs \\) -prune -o \\( -name FETCH_HEAD -o -name description \\) \
        -exec stat "$@" {} + 2>/dev/null | sort -n | tail -n 1)"
        printf '%s %s\\n' "${t:-0}" "$p"
        done
        """
    }

    nonisolated static func updates(_ output: String) -> [String: Date?] {
        var found: [String: Date?] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let space = line.firstIndex(of: " "), let seconds = TimeInterval(line[..<space]) else { continue }
            found.updateValue(seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil,
                              forKey: String(line[line.index(after: space)...]))
        }
        return found
    }

    func branches(of row: Row) async throws -> [String] {
        let folder = OCServerCommand.quote(row.folder)
        let result = try await command.run(
            "git -C \(folder) ls-remote --refs origin 'refs/heads/*' 2>/dev/null",
            timeout: .seconds(20), keepsOutput: false)
        guard result.succeeded else { throw OCError("The server couldn’t read this repository’s branches.") }
        let prefix = "refs/heads/"
        return result.output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", maxSplits: 1)
            guard fields.count == 2, fields[1].hasPrefix(prefix), fields[1].count > prefix.count else { return nil }
            return String(fields[1].dropFirst(prefix.count))
        }
    }
}

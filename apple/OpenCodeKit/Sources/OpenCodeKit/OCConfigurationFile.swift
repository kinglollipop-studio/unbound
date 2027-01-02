import Foundation

/// Stock OpenCode is the only copy of a setting. Keep the exact source that
/// was opened, including its comments, until the editor closes.
struct OCFile: Sendable, Equatable {
    let directory: String
    let name: String
    let original: Data?
    let displayOnly: Bool

    init(directory: String, name: String, original: Data?, displayOnly: Bool = false) {
        self.directory = directory
        self.name = name
        self.original = original
        self.displayOnly = displayOnly
    }

    static func read(api: OCAPI, directory: String, name: String) async throws -> Self {
        guard directory.hasPrefix("/"), !name.split(separator: "/", omittingEmptySubsequences: false).contains(where: { ["", ".", ".."].contains($0) }) else {
            throw OCError("OpenCode didn’t provide a usable directory.")
        }
        let content: Data?
        do {
            content = try await api.data("/api/fs/read/" + OCAPI.segment(name), query: OCAPI.location(directory))
        } catch let error as OCError where error.status == 404 { content = nil }
        return Self(directory: directory, name: name, original: content)
    }

    var document: OCJSONDocument { get throws { try OCJSONDocument(original ?? Data()) } }

    func verifyUnchanged(api: OCAPI) async throws -> Self {
        guard !displayOnly else { throw OCError("Refresh the settings before making a change.", status: 409) }
        let latest = try await Self.read(api: api, directory: directory, name: name)
        guard latest == self else { throw OCError("This file changed on the server. Refresh before saving.", status: 409) }
        return latest
    }

    @discardableResult
    func write(_ data: Data, api: OCAPI, reportUnconfirmed: Bool = false) async throws -> Self {
        do { return try await OCFileWriter.shared.save(self, data: data, api: api) }
        catch let error as OCFileSaveUnconfirmed where !reportUnconfirmed { throw error.cause }
    }

    @discardableResult
    func edit(_ path: [String], value: OCValue?, api: OCAPI, reportUnconfirmed: Bool = false) async throws -> Self {
        let updated = try document.editing(path, value: value)
        return try await write(updated, api: api, reportUnconfirmed: reportUnconfirmed)
    }
}

private actor OCFileWriter {
    static let shared = OCFileWriter()
    private var writing: Set<String> = []

    func save(_ file: OCFile, data: Data, api: OCAPI) async throws -> OCFile {
        let resource = api.baseURL.absoluteString + "\n" + file.directory + "/" + file.name
        guard writing.insert(resource).inserted else { throw OCError("A save is already in progress.") }
        defer { writing.remove(resource) }
        _ = try await file.verifyUnchanged(api: api)
        if data == file.original { return file }
        let query = OCAPI.location(file.directory).merging(["path":file.name]) { _, new in new }
        try Task.checkCancellation()
        do { try await api.upload(data, to: "/api/experimental/fs/write", query: query) }
        catch {
            // A missing response or server error doesn't prove the upload was rejected.
            if let status = (error as? OCError)?.status, (400..<500).contains(status), status != 408 { throw error }
            throw OCFileSaveUnconfirmed(cause: error, attempted: data)
        }
        let saved: OCFile
        do { saved = try await OCFile.read(api: api, directory: file.directory, name: file.name) }
        catch { throw OCFileSaveUnconfirmed(cause: error, attempted: data) }
        guard saved.original == data else {
            throw OCFileSaveUnconfirmed(cause: OCError("OpenCode could not confirm the saved file. Refresh to check it."), attempted: data)
        }
        return saved
    }
}

struct OCFileSaveUnconfirmed: LocalizedError {
    let cause: any Error
    let attempted: Data
    var errorDescription: String? { cause.localizedDescription }
}

struct OCConfigurationPending: LocalizedError {
    var additionalProblem: String?
    var savedFile: OCFile?
    /// Set by addServer so a rollback knows whether this call added the connection’s skill source.
    var insertedSkillSource: Bool? = nil
    var errorDescription: String? {
        let pending = "The file was saved. OpenCode hasn’t confirmed the change is active yet."
        return additionalProblem.map { $0 + "\n" + pending } ?? pending
    }
}

struct OCGlobalConfig: Sendable {
    let api: OCAPI
    static let fileNames = ["opencode.jsonc", "opencode.json"]

    /// The same server-wide action as OpenCode's /reload. It cancels open
    /// approvals and forms, so only issue it on an explicit user action.
    func reload() async throws {
        try await api.send("POST", "/api/location/reload")
    }

    func entries(directory: String? = nil) async throws -> [OCValue] {
        let result = try await api.get("/api/config", query: directory.map(OCAPI.location) ?? [:])
        guard case let .array(entries) = result else { throw OCError("OpenCode couldn’t read its configuration.") }
        return entries
    }

    func globalDirectory() async throws -> String {
        try Self.globalDirectory(in: await entries())
    }

    static func globalDirectory(in documents: [OCValue]) throws -> String {
        let unavailable = OCError("OpenCode hasn’t reported a unique global configuration folder.")
        let markers = documents.filter { $0["type"] == "directory" }
        if markers.isEmpty {
            // Keep recognizing conventional config files in responses without directory entries.
            let directories = Set(documents.compactMap { row -> String? in
                guard row["type"] == "document", let path = row["path"].string, isConfigPath(path),
                      let name = path.split(separator: "/").last, fileNames.contains(String(name)) else { return nil }
                let directory = (path as NSString).deletingLastPathComponent
                return directory.hasSuffix("/.config/opencode") ? directory : nil
            })
            guard directories.count == 1, let directory = directories.first else { throw unavailable }
            return directory
        }

        // Stock OpenCode lists the global directory first, even if it has no config file.
        // Project directories and overlays follow it; system-managed config comes last.
        let systemDirectories = ["/etc/opencode", "/Library/Application Support/opencode"]
        let paths = markers.compactMap { $0["path"].string }.filter(isConfigPath)
        guard paths.count == markers.count, let directory = paths.first,
              !directory.hasSuffix("/.opencode"), !systemDirectories.contains(directory) else { throw unavailable }
        let overlayPrefix = directory + "/project/"
        guard paths.dropFirst().allSatisfy({ path in
            path.hasSuffix("/.opencode") || systemDirectories.contains(path)
                || (path.hasPrefix(overlayPrefix) && !path.dropFirst(overlayPrefix.count).contains("/"))
        }) else { throw unavailable }
        return directory
    }

    private static func isConfigPath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let relative = String(path.dropFirst())
        return OCPath.relative(relative) == relative
    }

    func file(project: String? = nil) async throws -> OCFile {
        let all = try await entries(directory: project)
        let directory = try project ?? Self.globalDirectory(in: all)
        let names = Self.fileNames
        let selected = all.compactMap { entry -> String? in
            guard entry["type"] == "document", let path = entry["path"].string else { return nil }
            return names.first { path == directory + "/" + $0 }
        }.last
        if let selected { return try await .read(api: api, directory: directory, name: selected) }
        let jsonc = try await OCFile.read(api: api, directory: directory, name: names[0])
        if jsonc.original != nil { return jsonc }
        let json = try await OCFile.read(api: api, directory: directory, name: names[1])
        return json.original == nil ? jsonc : json
    }
}

enum OCPath {
    static func relative(_ raw: String) -> String? {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.contains("\\"),
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let trimmed = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return parts.joined(separator: "/")
    }

    static func readRoute(for path: String) -> String? {
        guard let clean = relative(path) else { return nil }
        return "/api/fs/read/" + clean.split(separator: "/").map { OCAPI.segment(String($0)) }.joined(separator: "/")
    }

    static func name(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    static func fileExtension(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...])
    }
}

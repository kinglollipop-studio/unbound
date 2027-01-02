#if os(macOS)
import Darwin
import Foundation

/// What a brand-new workspace on this Mac starts with, so nobody has to install or configure anything first.
/// It is written once. After that the plugins, instructions and permissions belong to the owner.
@MainActor enum OCNewWorkspace {
    /// Proactive checks the quiet-hours boundary after Quiet Alerts finishes an on-screen wait.
    static let plugins = ["unbound.coordinator", "unbound.artifacts", "unbound.fallback", "unbound.limits",
                          "unbound.onscreen", "unbound.proactive", "unbound.help"]

    static func experiments(fresh: Bool) throws -> OCValue {
        guard let data = resource("new-workspace-experiments", "json") else {
            throw OCError("This copy of Unbound is missing its OpenCode defaults.")
        }
        var experiments = try JSONDecoder().decode([String: OCValue].self, from: data)
        // Recreating a missing config is not consent to turn memory on in an existing workspace.
        if !fresh { experiments.removeValue(forKey: "home_memory") }
        return .object(experiments)
    }

    /// Writes the plugins and instructions into `staging` and returns the settings that go with them.
    /// The profile moves to `directory` once it is complete, so the settings name the plugins there.
    static func prepare(_ staging: URL, for directory: String) throws -> [String: OCValue] {
        let problem = OCError("This copy of Unbound is missing part of its workspace setup.")
        guard let instructions = resource("new-workspace-instructions", "md"),
              let permissions = resource("new-workspace-permissions", "json") else { throw problem }
        var targets: [OCValue] = []
        for id in plugins {
            guard let bundle = OCPlugin.catalog.first(where: { $0.id == id })?.bundle,
                  let archive = bundle.archive, let target = bundle.target(in: directory) else { throw problem }
            let file = staging.appending(path: bundle.relativePath)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try OCMacServer.writeNewPrivateFile(archive, at: file)
            targets.append(.string(target))
        }
        try OCMacServer.writeNewPrivateFile(instructions, at: staging.appending(path: "AGENTS.md"))
        return ["plugins": .array(targets), "permissions": try JSONDecoder().decode(OCValue.self, from: permissions)]
    }

    /// Replaces the app's own older bundled plugin archives with the versions in this app.
    /// Only each changed package string is spliced, keeping the owner's other settings, comments,
    /// plugin options and removed add-ons exactly as they were.
    @discardableResult
    static func upgradeBundledPlugins(in profile: URL, for directory: String) throws -> Bool {
        var changed = false
        var failure: Error?
        for name in ["opencode.json", "opencode.jsonc"] {
            let config = profile.appending(path: name)
            guard FileManager.default.fileExists(atPath: config.path) else { continue }
            do {
                if try upgradeConfig(at: config, profile: profile, directory: directory) { changed = true }
            } catch {
                if failure == nil { failure = error }
            }
        }
        if let failure { throw failure }
        return changed
    }

    private static func upgradeConfig(at config: URL, profile: URL, directory: String) throws -> Bool {
        var document = try OCJSONDocument(Data(contentsOf: config))
        let count = document.value["plugins"].array.count
        guard count > 0 else { return false }
        let managed = directory + "/private-packages/"
        var changed = false
        for index in 0..<count {
            let entry = document.value["plugins"].array[index]
            guard let raw = entry.string ?? entry["package"].string,
                  raw.hasPrefix("file:"),
                  let item = OCPlugin.catalog.first(where: { $0.isBundled && $0.related(.string(raw)) }),
                  let bundle = item.bundle, let target = bundle.target(in: directory),
                  let archive = bundle.archive,
                  (String(raw.dropFirst("file:".count)).removingPercentEncoding ?? "").hasPrefix(managed)
            else { continue }
            try ensureBundledArchive(archive, in: profile, relativePath: bundle.relativePath)
            guard raw != target else { continue }
            if entry.string != nil {
                document = try OCJSONDocument(document.replacingString(target, at: index, in: ["plugins"]))
                changed = true
            } else if entry["package"].string != nil, case .object = entry {
                document = try OCJSONDocument(document.replacingPackage(target, at: index, in: ["plugins"]))
                changed = true
            }
        }
        guard changed else { return false }
        try replacePrivateFile(document.bytes, at: config)
        return true
    }

    private static func ensureBundledArchive(_ archive: Data, in profile: URL, relativePath: String) throws {
        let file = profile.appending(path: relativePath)
        try OCMacServer.privateDirectory(file.deletingLastPathComponent(), parents: true)
        var metadata = stat()
        if lstat(file.path, &metadata) == 0 {
            guard metadata.st_mode & S_IFMT == S_IFREG else {
                throw OCError("A bundled plugin file was replaced by something else.")
            }
            if try Data(contentsOf: file) == archive { return }
            try FileManager.default.removeItem(at: file)
        }
        try OCMacServer.writeNewPrivateFile(archive, at: file)
    }

    private static func replacePrivateFile(_ data: Data, at file: URL) throws {
        let temporary = file.deletingLastPathComponent().appending(path: ".opencode-" + UUID().uuidString)
        try OCMacServer.writeNewPrivateFile(data, at: temporary)
        guard rename(temporary.path, file.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw OCError("Couldn’t save the updated plugin settings.")
        }
    }

    private static func resource(_ name: String, _ type: String) -> Data? {
        Bundle.module.url(forResource: name, withExtension: type).flatMap { try? Data(contentsOf: $0) }
    }
}
#endif

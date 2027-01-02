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
    /// The owner's other settings, plugin options and removed add-ons are left as they are.
    @discardableResult
    static func upgradeBundledPlugins(in profile: URL, for directory: String) throws -> Bool {
        let json = profile.appending(path: "opencode.json")
        let jsonc = profile.appending(path: "opencode.jsonc")
        let config = FileManager.default.fileExists(atPath: json.path) ? json : jsonc
        guard FileManager.default.fileExists(atPath: config.path) else { return false }
        let document = try OCJSONDocument(Data(contentsOf: config))
        let declared = document.value["plugins"].array
        guard !declared.isEmpty else { return false }
        let managed = directory + "/private-packages/"
        var plugins: [OCValue] = []
        var replaced = Set<String>()
        var changed = false
        for entry in declared {
            guard let raw = entry.string ?? entry["package"].string,
                  raw.hasPrefix("file:"),
                  let item = OCPlugin.catalog.first(where: { $0.isBundled && $0.related(.string(raw)) }),
                  let bundle = item.bundle, let target = bundle.target(in: directory),
                  let archive = bundle.archive,
                  (String(raw.dropFirst("file:".count)).removingPercentEncoding ?? "").hasPrefix(managed)
            else {
                plugins.append(entry)
                continue
            }
            try ensureBundledArchive(archive, in: profile, relativePath: bundle.relativePath)
            if replaced.contains(target) {
                changed = true
                continue
            }
            replaced.insert(target)
            if raw == target {
                plugins.append(entry)
            } else if case .object(var object) = entry {
                object["package"] = .string(target)
                let replacement = OCValue.object(object)
                if replacement != entry { changed = true }
                plugins.append(replacement)
            } else {
                changed = true
                plugins.append(.string(target))
            }
        }
        guard changed else { return false }
        let edited = try document.editing(["plugins"], value: .array(plugins))
        try replacePrivateFile(edited, at: config)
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

#if os(macOS)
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

    private static func resource(_ name: String, _ type: String) -> Data? {
        Bundle.module.url(forResource: name, withExtension: type).flatMap { try? Data(contentsOf: $0) }
    }
}
#endif

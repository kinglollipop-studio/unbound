import Foundation

/// The tested version is a different package target. OpenCode's package
/// updater refreshes an existing target (and can't select this new pin).
/// Change just the declaration and let stock OpenCode's watcher activate it.
struct OCPluginUpdate: Sendable {
    enum Outcome: Equatable {
        case updated, restored, savedPrevious
    }

    private static let changed = OCError("The plugin settings changed. Refresh and check its status.", status: 409)
    private static let notConfirmed = OCError("Unbound couldn’t confirm that the previous version was restored. Refresh to check its status.")
    private static let delays: [Duration] = [.milliseconds(400), .seconds(1), .seconds(2), .seconds(4),
                                             .seconds(8), .seconds(12), .seconds(15), .seconds(20),
                                             .seconds(20), .seconds(20)]

    private let item: OCPlugin
    private let original: OCFile
    private let oldEntry: OCValue
    private let oldTarget: String
    private let oldPin: String
    private let newEntry: OCValue
    private let newTarget: String
    private let proposed: Data

    init(item: OCPlugin, prior: OCPluginSnapshot) throws {
        guard prior.status(item) == .updateAvailable, let oldEntry = prior.configuredEntry(item),
              case .previous(let previous) = item.configuredVersion(of: oldEntry, directory: prior.file.directory),
              let oldTarget = OCPlugin.packageTarget(oldEntry),
              let newTarget = item.declaration(in: prior.file.directory)?.string else { throw Self.changed }
        self.item = item
        original = prior.file
        self.oldEntry = oldEntry
        self.oldTarget = oldTarget
        oldPin = previous.pin
        self.newTarget = newTarget
        if oldEntry.string != nil {
            newEntry = .string(newTarget)
        } else {
            var entry = oldEntry
            entry["package"] = .string(newTarget)
            newEntry = entry
        }
        proposed = try prior.file.document.replacingPluginPackage(in: oldEntry, with: newTarget)
    }

    func apply(api: OCAPI, directory: String) async throws -> Outcome {
        // Use the same optimistic source-file guard and native API as Connections.
        try await apply(delays: Self.delays,
                        read: { try await OCPluginSnapshot.read(api, directory: directory) },
                        readFile: { try await OCFile.read(api: api, directory: original.directory, name: original.name) },
                        write: { file, data in
                            try await file.write(data, api: api, reportUnconfirmed: true)
                        })
    }

    func apply(delays: [Duration],
               read: () async throws -> OCPluginSnapshot,
               readFile: () async throws -> OCFile,
               write: (OCFile, Data) async throws -> Void) async throws -> Outcome {
        var initialWriteUnconfirmed = false
        do {
            try await write(original, proposed)
        } catch is OCFileSaveUnconfirmed {
            // Do not submit the same upload again after a lost response.
            initialWriteUnconfirmed = true
        }

        let candidate = await observe(target: newTarget, pin: item.pin, entry: newEntry, delays: delays, read: read)
        if candidate == .active { return .updated }

        guard let current = try? await readFile(), let config = try? current.document else { throw Self.notConfirmed }
        let claims = config.value["plugins"].array.filter(item.related)
        if claims == [oldEntry], initialWriteUnconfirmed {
            // A timed-out upload may still be handled by OpenCode. An old
            // read doesn't prove it was rejected or that it is safe to retry.
            throw Self.notConfirmed
        }
        // Never overwrite newer edits to this declaration, a second claim, or
        // a removed plugin. If only unrelated settings changed, preserve them.
        guard claims == [newEntry] else { throw Self.changed }
        let restoration: Data
        if current.original == proposed, let previous = original.original {
            restoration = previous
        } else {
            restoration = try config.replacingPluginPackage(in: newEntry, with: oldTarget)
        }
        do {
            try await write(current, restoration)
        } catch is OCFileSaveUnconfirmed {
            guard let check = try? await readFile(), let document = try? check.document,
                  document.value["plugins"].array.filter(item.related) == [oldEntry] else { throw Self.notConfirmed }
        } catch {
            throw Self.notConfirmed
        }
        let restored = await observe(target: oldTarget, pin: oldPin, entry: oldEntry, delays: delays, read: read)
        return restored == .active ? .restored : .savedPrevious
    }

    private enum Observation { case active, failed, pending }

    private func observe(target: String, pin: String, entry: OCValue, delays: [Duration],
                         read: () async throws -> OCPluginSnapshot) async -> Observation {
        for delay in [.zero] + delays {
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { break }
            }
            guard let snapshot = try? await read(), snapshot.file.directory == original.directory,
                  snapshot.file.name == original.name, snapshot.configuredEntry(item) == entry,
                  !snapshot.otherDeclarations.contains(where: item.related) else { continue }
            let rows = snapshot.rows.filter(item.matchesRuntime)
            guard rows.count == 1, let live = rows.first, live["source"]["type"] == "package",
                  live["source"]["target"].string == target else { continue }
            if live["state"]["status"] == "failed" { return .failed }
            if live["state"]["status"] == "active", live["id"].string == item.id,
               live["source"]["version"].string == pin { return .active }
        }
        return .pending
    }
}

/// One update at a time per native settings file, across Connections views.
actor OCPluginUpdater {
    static let shared = OCPluginUpdater()
    private var updating: Set<String> = []

    func update(_ item: OCPlugin, from initial: OCPluginSnapshot, api: OCAPI, directory: String) async throws -> OCPluginUpdate.Outcome {
        let key = api.baseURL.absoluteString + "\n" + initial.file.directory + "/" + initial.file.name
        guard updating.insert(key).inserted else { throw OCError("A plugin update is already in progress.") }
        defer { updating.remove(key) }

        var latest = try await OCPluginSnapshot.read(api, directory: directory)
        guard latest.file == initial.file, latest.canUpdate(item) else {
            throw OCError("The plugin settings changed. Refresh and check its status.", status: 409)
        }
        if item.isBundled {
            guard let bundle = item.bundle else { throw OCError("Unbound couldn’t verify the bundled plugin.") }
            try await OCArtifactPlugin.shared.stage(api: api, directory: latest.file.directory, bundle: bundle)
            latest = try await OCPluginSnapshot.read(api, directory: directory)
            guard latest.file == initial.file, latest.canUpdate(item) else {
                throw OCError("The plugin settings changed. Refresh and check its status.", status: 409)
            }
        }
        return try await OCPluginUpdate(item: item, prior: latest).apply(api: api, directory: directory)
    }
}
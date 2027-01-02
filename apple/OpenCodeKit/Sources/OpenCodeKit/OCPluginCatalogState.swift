import Foundation
import Observation

struct OCPluginGuide: Decodable, Sendable {
    enum ExampleKind: String, Decodable, Sendable {
        case command
    }

    let author, overview, activation, example, considerations, documentation: String
    let exampleKind: ExampleKind?
    let artwork: OCPluginArtwork

    var link: URL? {
        guard let url = URL(string: documentation), url.scheme == "https", url.host != nil else { return nil }
        return url
    }

    static let all: [String: OCPluginGuide] = {
        guard let url = Bundle.module.url(forResource: "stock-plugin-guides", withExtension: "json"),
              let guides = try? JSONDecoder().decode([String: Self].self, from: Data(contentsOf: url)) else { return [:] }
        return guides
    }()
}

extension OCPlugin {
    var guide: OCPluginGuide? {
        guard OCPlugin.catalog.contains(self) else { return nil }
        return OCPluginGuide.all[id]
    }
}

/// The list and the presented detail read the same server-scoped state. It
/// lives in Connections so filtering or recycling a grid can't lose a save.
@MainActor @Observable
final class OCPluginCatalogState {
    struct Change: Equatable {
        let id: String
        let install: Bool
        var verifying = false
        var updating = false
        var title: String {
            if verifying { return "Checking status…" }
            if updating { return "Updating…" }
            return install ? "Installing…" : "Removing…"
        }
    }

    private struct Unconfirmed {
        let change: Change
        let failure: String
        var awaitingCheck: Bool
    }

    private static let unconfirmedMessage = "OpenCode couldn’t confirm the change. Check its status before trying again."

    private(set) var snapshot: OCPluginSnapshot?
    private(set) var change: Change?
    private(set) var checking = false
    private(set) var actionIssue: String?
    private(set) var readIssue: String?
    @ObservationIgnored private var unconfirmed: Unconfirmed?
    @ObservationIgnored private var readID = UUID()
    var issue: String? { actionIssue ?? readIssue }

    func clearIssue() { actionIssue = nil; unconfirmed = nil }

    /// Config writes and activation are separate. Never resubmit a write
    /// while waiting for the server to register or unload a package.
    func start(_ item: OCPlugin, install: Bool, api: OCAPI, directory: String) {
        guard change == nil, readIssue == nil, let initial = snapshot,
              install ? (initial.canOffer(item) && initial.status(item) == .available) : initial.canRemove(item) else { return }
        beginChange(item, install: install)
        Task {
            await finishChange(item, install: install,
                               write: { try await initial.change(item, api: api, directory: directory, install: install) },
                               read: { try await OCPluginSnapshot.read(api, directory: directory) })
        }
    }

    func startUpdate(_ item: OCPlugin, api: OCAPI, directory: String) {
        guard change == nil, readIssue == nil, let initial = snapshot, initial.canUpdate(item) else { return }
        beginChange(item, install: false)
        change?.updating = true
        Task {
            do {
                let result = try await OCPluginUpdater.shared.update(item, from: initial, api: api, directory: directory)
                switch result {
                case .updated: break
                case .restored: actionIssue = "The update didn’t load, so Unbound restored the previous version."
                case .savedPrevious: actionIssue = "The update didn’t load. Unbound restored the previous setting, but couldn’t confirm the plugin started."
                }
            } catch {
                actionIssue = error.localizedDescription
            }
            change = nil
            await refresh(api, directory: directory, force: true)
        }
    }

    func applyChange(_ item: OCPlugin, install: Bool, delays: [Duration] = [],
                     write: () async throws -> OCPluginSnapshot,
                     read: () async throws -> OCPluginSnapshot) async {
        guard change == nil, readIssue == nil, let initial = snapshot,
              install ? initial.status(item) == .available : initial.canRemove(item) else { return }
        beginChange(item, install: install)
        await finishChange(item, install: install, delays: delays, write: write, read: read)
    }

    private func beginChange(_ item: OCPlugin, install: Bool) {
        change = Change(id: item.id, install: install)
        clearIssue()
        readIssue = nil
        readID = UUID()
        checking = false
    }

    private func finishChange(_ item: OCPlugin, install: Bool,
                              delays: [Duration] = [.milliseconds(400), .seconds(1), .seconds(2), .seconds(4),
                                                    .seconds(8), .seconds(12), .seconds(15)],
                              write: () async throws -> OCPluginSnapshot,
                              read: () async throws -> OCPluginSnapshot) async {
        do {
            snapshot = try await write()
        } catch {
            // A lost response can follow a successful write. Keep the action
            // locked until a read tells us whether it actually took effect.
            let failure = error.localizedDescription
            unconfirmed = Unconfirmed(change: Change(id: item.id, install: install), failure: failure, awaitingCheck: false)
            change?.verifying = true
            do {
                let current = try await read()
                snapshot = current
                reconcile(current)
            } catch {
                unconfirmed?.awaitingCheck = true
                readIssue = Self.unconfirmedMessage
            }
        }
        change = nil
        // Do this even when SwiftUI coalesces start and finish in one pass.
        if unconfirmed?.awaitingCheck != true {
            await refresh(delays: delays, read: read)
        }
    }

    private func reconcile(_ next: OCPluginSnapshot) {
        guard let pending = unconfirmed, let item = OCPlugin.catalog.first(where: { $0.id == pending.change.id }) else { return }
        let status = next.status(item)
        let saved = pending.change.install ? status.canRemove : status == .available || status == .removing
        if saved {
            clearIssue()
        } else {
            unconfirmed?.awaitingCheck = false
            actionIssue = pending.failure
        }
    }

    func refresh(_ api: OCAPI, directory: String, force: Bool = false) async {
        await refresh(force: force) { try await OCPluginSnapshot.read(api, directory: directory) }
    }

    func refresh(delays: [Duration] = [.milliseconds(400), .seconds(1), .seconds(2), .seconds(4),
                                        .seconds(8), .seconds(12), .seconds(15)],
                 force: Bool = false,
                 read: () async throws -> OCPluginSnapshot) async {
        guard change == nil, !Task.isCancelled else { return }
        // Keep the confirmation warning until the user asks to check status again.
        guard force || unconfirmed?.awaitingCheck != true else { return }
        let id = UUID()
        readID = id
        checking = true
        defer { if readID == id { checking = false } }
        for delay in [Duration.zero] + delays {
            do {
                if delay > .zero { try await Task.sleep(for: delay) }
                guard readID == id, !Task.isCancelled else { return }
                let next = try await read()
                guard readID == id, !Task.isCancelled else { return }
                reconcile(next)
                snapshot = next
                readIssue = nil
                guard next.hasPendingChanges else { return }
            } catch {
                guard readID == id, !Task.isCancelled else { return }
                readIssue = unconfirmed?.awaitingCheck == true
                    ? Self.unconfirmedMessage
                    : "Couldn’t verify the current plugin status. Refresh to check again."
                // Retain the verified file and never present an unconfirmed
                // change as a fresh Install action on a network interruption.
                guard snapshot?.hasPendingChanges == true else { return }
            }
        }
    }
}

extension OCPluginSnapshot {
    var hasPendingChanges: Bool {
        OCPlugin.catalog.contains { item in
            let value = status(item)
            return value == .waiting || value == .removing
        }
    }
}

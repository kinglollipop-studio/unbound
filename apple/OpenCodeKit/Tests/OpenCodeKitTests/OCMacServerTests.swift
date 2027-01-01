#if os(macOS)
import Foundation
import Testing
@testable import OpenCodeKit

@MainActor @Suite("Mac OpenCode profile initialization")
struct OCMacServerTests {
    private static let stockExecutable = ProcessInfo.processInfo.environment["OC_TEST_MAC_OPENCODE"]

    @Test func onlyRegularExecutableFilesCountAsAvailableHelpers() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = root.appending(path: "opencode")
        let host = OCMacServer(root: root, executable: helper)
        #expect(!host.hasExecutableHelper)
        #expect(!OCMacServer(root: root, executable: root).hasExecutableHelper)

        try Data().write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: helper.path)
        #expect(!host.hasExecutableHelper)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        #expect(host.hasExecutableHelper)
        let link = root.appending(path: "linked-opencode")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: helper)
        #expect(!OCMacServer(root: root, executable: link).hasExecutableHelper)
    }

    @Test func missingHelperStillReportsTheExistingStartupError() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = OCMacServer(root: root, executable: root.appending(path: "opencode"))

        do {
            _ = try await host.start()
            Issue.record("An absent helper started")
        } catch {
            #expect(error.localizedDescription == "This copy of Unbound is missing its bundled OpenCode server.")
        }
        #expect(!host.hasOpenCodeProfile)
    }

    @Test func firstRunSetsUpPluginsInstructionsAndPermissions() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = OCMacServer(root: root, executable: root)
        #expect(!host.hasOpenCodeProfile)
        let home = try host.prepareWorkspace()
        let profile = home.appending(path: ".config/opencode")
        let config = profile.appending(path: "opencode.jsonc")
        let value = try OCJSONDocument(Data(contentsOf: config)).value
        #expect(Set(value.object.keys) == ["experimental", "permissions", "plugins"])
        #expect(value["experimental"]["artifacts"].bool == true)
        #expect(value["experimental"]["home_memory"].bool == true)
        #expect(value["experimental"]["sqlite_fts"].bool == true)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: profile.path)) ==
                ["AGENTS.md", "opencode.jsonc", "private-packages"])
        #expect(try permissions(config) == 0o600)
        #expect(try permissions(profile) == 0o700)

        // The settings name the finished profile, not the staging folder it was written in.
        let targets = value["plugins"].array.compactMap(\.string)
        #expect(targets.count == OCNewWorkspace.plugins.count)
        let onscreen = try #require(targets.firstIndex { $0.contains("/unbound-opencode-onscreen-") })
        let proactive = try #require(targets.firstIndex { $0.contains("/unbound-opencode-proactive-") })
        #expect(onscreen < proactive, "Quiet hours must run after on-screen waits")
        for (id, target) in zip(OCNewWorkspace.plugins, targets) {
            let plugin = try #require(OCPlugin.catalog.first { $0.id == id })
            #expect(plugin.declaration(in: profile.path) == .string(target))
            let archive = URL(filePath: String(target.dropFirst("file:".count)))
            #expect(try OCPluginBundle.sha256(Data(contentsOf: archive)) == plugin.bundleSHA256)
            #expect(try permissions(archive) == 0o600)
        }
        let rules = value["permissions"].array
        #expect(!rules.isEmpty && rules.allSatisfy { $0["effect"] == "ask" && $0["action"].string != nil })
        // Without this rule, a sender the owner adds later would send texts without asking.
        #expect(rules.contains { $0["action"] == "imessage-send_*" && $0["resource"] == "*" })
        let instructions = try String(contentsOf: profile.appending(path: "AGENTS.md"), encoding: .utf8)
        // Its text comes from the repository's shared instructions, which change on their own.
        #expect(instructions.hasPrefix("## "))
    }

    @Test func reopeningAWorkspaceKeepsTheOwnersChoices() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = OCMacServer(root: root, executable: root)
        let home = try host.prepareWorkspace()
        let profile = home.appending(path: ".config/opencode")
        let config = profile.appending(path: "opencode.jsonc")
        let previous = Data("""
            // existing settings
            {"plugins": [], "model": "fixture/default", "experimental": {"home_memory": false, "sqlite_fts": false}}

            """.utf8)
        try previous.write(to: config)
        try FileManager.default.removeItem(at: profile.appending(path: "AGENTS.md"))
        _ = try host.prepareWorkspace()
        #expect(try Data(contentsOf: config) == previous)
        #expect(!FileManager.default.fileExists(atPath: profile.appending(path: "AGENTS.md").path))

        try FileManager.default.removeItem(at: profile)
        #expect(host.hasOpenCodeProfile)
        _ = try host.prepareWorkspace()
        #expect(try OCJSONDocument(Data(contentsOf: config)).value["plugins"] == .null)
        #expect(try OCJSONDocument(Data(contentsOf: config)).value["experimental"]["home_memory"] == .null)
        #expect(!FileManager.default.fileExists(atPath: profile.appending(path: "private-packages").path))
    }

    @Test func failedSetupLeavesNoPartialPluginConfiguration() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = OCMacServer(root: root, executable: root)
        let files = root.appending(path: "Files")
        try Data("occupied".utf8).write(to: files)
        #expect(throws: (any Error).self) { try host.prepareWorkspace() }
        #expect(!host.hasOpenCodeProfile)
        try FileManager.default.removeItem(at: files)
        let home = try host.prepareWorkspace()
        let settings = try Data(contentsOf: home.appending(path: ".config/opencode/opencode.jsonc"))
        #expect(try JSONDecoder().decode(OCValue.self, from: settings)["plugins"].array.count == OCNewWorkspace.plugins.count)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "state").path) == ["opencode"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["OC_TEST_MAC_OPENCODE"] != nil))
    func stockMacRuntimeStartsReadyAndKeepsRemovalsAcrossRestart() async throws {
        let executable = URL(filePath: try #require(Self.stockExecutable))
        let root = try scratch()
        let host = OCMacServer(root: root, executable: executable)
        defer { host.stop(); try? FileManager.default.removeItem(at: root) }
        let api = try await host.start()
        let bundled = OCPlugin.catalog.filter(\.isBundled)
        let starters = bundled.filter { OCNewWorkspace.plugins.contains($0.id) }
        #expect(bundled.count == 9 && starters.count == 7)
        var snapshot = try await OCPluginSnapshot.read(api, directory: host.directory)
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline && !starters.allSatisfy({ snapshot.status($0) == .installed }) {
            try await Task.sleep(for: .milliseconds(100))
            snapshot = try await OCPluginSnapshot.read(api, directory: host.directory)
        }
        for plugin in bundled {
            #expect(snapshot.status(plugin) == (starters.contains(plugin) ? .installed : .available), "\(plugin.id)")
        }

        let removed = try #require(starters.first { $0.id == "unbound.proactive" })
        snapshot = try await snapshot.change(removed, api: api, directory: host.directory, install: false)
        #expect(snapshot.declared.count == starters.count - 1)
        host.stop()
        let restarted = try await host.start()
        let after = try await OCPluginSnapshot.read(restarted, directory: host.directory)
        #expect(after.declared.count == starters.count - 1)
        #expect(after.status(removed) == .available)
    }

    private func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: "Mac OpenCode " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return root
    }

    private func permissions(_ path: URL) throws -> Int {
        let metadata = try FileManager.default.attributesOfItem(atPath: path.path)
        return try #require(metadata[.posixPermissions] as? Int)
    }
}
#endif

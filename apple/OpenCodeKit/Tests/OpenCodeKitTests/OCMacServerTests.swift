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

    private static let firstRelease: [(id: String, version: String, digest: String)] = [
        ("unbound.coordinator", "0.1.3", "0c6070631d8039e4d8194763412c7b62f49478a268e46e648e916fc4f51aeb24"),
        ("unbound.artifacts", "0.3.11", "f5b88b0f07b4f17f82c651a35c51185934ccf45aaf9960541c31097d670f97ce"),
        ("unbound.fallback", "0.2.16", "6c2f88f5125831ad36d33ebcf9ceb1a0def1769307748cc0cee1fed8ffa54eb2"),
        ("unbound.limits", "0.2.4", "3bd06b1d3b3aa8d6fb3248a68e682ced5c8e016e25751c103b3338b58454ff33"),
        ("unbound.onscreen", "0.2.30", "009629f66626e2b9724b697033c593da44036407849ddc31f13479513563d89c"),
        ("unbound.proactive", "0.7.10", "23bdc51520c0c212c22016eb8b514258ecb48d252bd24cad98d23063c996692e"),
        ("unbound.help", "0.1.16", "74a420f4e7d0c3a909b156795104875621f4e3595c86e34e7efd298696e8432a"),
    ]

    private func firstReleaseTarget(_ package: (id: String, version: String, digest: String), in profile: URL) -> String {
        let slug = package.id.dropFirst("unbound.".count)
        return "file:\(profile.path)/private-packages/\(package.version)-\(package.digest)/unbound-opencode-\(slug)-\(package.version).tgz"
    }

    private func makeFirstReleaseProfile(_ root: URL) throws -> (home: URL, profile: URL) {
        let home = root.appending(path: "state/opencode/home")
        let profile = home.appending(path: ".config/opencode")
        for directory in [root.appending(path: "state"), root.appending(path: "state/opencode"), home,
                          home.appending(path: ".config"), profile] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        return (home, profile)
    }

    @Test func updatingFromVersionOneReplacesBundledAddOnsAndKeepsSettings() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = OCMacServer(root: root, executable: root)
        let (_, profile) = try makeFirstReleaseProfile(root)
        let coordinatorOptions: OCValue = ["memory": false]
        var oldTargets: [OCValue] = []
        for package in Self.firstRelease {
            let target = firstReleaseTarget(package, in: profile)
            let path = URL(filePath: String(target.dropFirst("file:".count)))
            try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try OCMacServer.writeNewPrivateFile(Data("first release archive".utf8), at: path)
            if package.id == "unbound.coordinator" {
                oldTargets.append(["package": .string(target), "options": coordinatorOptions])
            } else {
                oldTargets.append(.string(target))
            }
        }
        let custom: OCValue = ["package": "file:/fixture owner/plugins/custom", "options": ["keep": true]]
        let permissionRules: OCValue = [["effect": "ask", "action": "shell", "resource": "*"]]
        let original: OCValue = [
            "model": "fixture/default",
            "plugins": .array(oldTargets + [custom]),
            "experimental": ["home_memory": false],
            "permissions": permissionRules,
        ]
        let text = "// owner's comment\n" + (try original.json(pretty: true)) + "\n"
        let config = profile.appending(path: "opencode.jsonc")
        try OCMacServer.writeNewPrivateFile(Data(text.utf8), at: config)
        try OCMacServer.writeNewPrivateFile(Data("owner instructions".utf8), at: profile.appending(path: "AGENTS.md"))

        let prepared = try host.prepareWorkspace()
        #expect(prepared.path.hasPrefix(root.path))

        let bytes = try Data(contentsOf: config)
        let value = try OCJSONDocument(bytes).value
        #expect(String(decoding: bytes.prefix(18), as: UTF8.self) == "// owner's comment")
        #expect(value["model"].string == "fixture/default")
        #expect(value["experimental"]["home_memory"].bool == false)
        #expect(value["permissions"] == permissionRules)
        let plugins = value["plugins"].array
        #expect(plugins.count == Self.firstRelease.count + 1)
        #expect(plugins.last == custom)
        for (index, package) in Self.firstRelease.enumerated() {
            let item = try #require(OCPlugin.catalog.first { $0.id == package.id })
            let bundle = try #require(item.bundle)
            let archive = try #require(bundle.archive)
            let target = try #require(item.declaration(in: profile.path)?.string)
            if package.id == "unbound.coordinator" {
                #expect(plugins[index] == ["package": .string(target), "options": coordinatorOptions], "\(package.id)")
            } else {
                #expect(plugins[index] == .string(target), "\(package.id)")
            }
            let saved = profile.appending(path: bundle.relativePath)
            #expect(try Data(contentsOf: saved) == archive, "\(package.id)")
            #expect(try permissions(saved) == 0o600, "\(package.id)")
        }
        #expect(try String(contentsOf: profile.appending(path: "AGENTS.md"), encoding: .utf8) == "owner instructions")
    }

    @Test func updatingKeepsRemovedAddOnsOutAndPreservesPluginOptions() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = OCMacServer(root: root, executable: root)
        let (_, profile) = try makeFirstReleaseProfile(root)
        let fallbackPackage = try #require(Self.firstRelease.first { $0.id == "unbound.fallback" })
        let entry: OCValue = ["package": .string(firstReleaseTarget(fallbackPackage, in: profile)),
                              "options": ["followModelSettings": false]]
        let original: OCValue = ["plugins": [entry]]
        let config = profile.appending(path: "opencode.json")
        try OCMacServer.writeNewPrivateFile(Data((try original.json(pretty: true) + "\n").utf8), at: config)

        _ = try host.prepareWorkspace()

        let value = try OCJSONDocument(Data(contentsOf: config)).value
        let plugins = value["plugins"].array
        #expect(plugins.count == 1)
        let item = try #require(OCPlugin.catalog.first { $0.id == "unbound.fallback" })
        #expect(plugins[0]["package"].string == item.declaration(in: profile.path)?.string)
        #expect(plugins[0]["options"]["followModelSettings"].bool == false)
    }

    @Test func updatingPreservesCommentsFormattingAndPluginOptionsByteForByte() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = OCMacServer(root: root, executable: root)
        let (_, profile) = try makeFirstReleaseProfile(root)
        let package = Dictionary(uniqueKeysWithValues: Self.firstRelease.map { ($0.id, $0) })
        let fallbackOld = firstReleaseTarget(package["unbound.fallback"]!, in: profile)
        let proactiveOld = firstReleaseTarget(package["unbound.proactive"]!, in: profile)
        let limitsOld = firstReleaseTarget(package["unbound.limits"]!, in: profile)
        let onscreenOld = firstReleaseTarget(package["unbound.onscreen"]!, in: profile)
        let artifactsOld = firstReleaseTarget(package["unbound.artifacts"]!, in: profile)
        let fallbackNew = try #require(OCPlugin.catalog.first { $0.id == "unbound.fallback" }?.declaration(in: profile.path)?.string)
        let proactiveNew = try #require(OCPlugin.catalog.first { $0.id == "unbound.proactive" }?.declaration(in: profile.path)?.string)
        let limitsNew = try #require(OCPlugin.catalog.first { $0.id == "unbound.limits" }?.declaration(in: profile.path)?.string)
        let artifactsNew = try #require(OCPlugin.catalog.first { $0.id == "unbound.artifacts" }?.declaration(in: profile.path)?.string)
        #expect(artifactsOld == artifactsNew)
        func text(_ fallback: String, _ proactive: String, _ limits: String) -> String {
            return """
            {
              // header comment stays
              "plugins": [
                "\(fallback)", // after fallback
                // "\(onscreenOld)" commented-out add-on stays
                {
                  "package": "\(proactive)", // before options
                  "options": {
                    // keep option comment
                    "planLimit": "continue"
                  }
                },
                /* between entries */ "\(limits)",
                {
                  "package": "\(artifactsOld)",
                  "options": { "keep": true } // unchanged entry
                }
              ],
              "model": "fixture/default" // trailing comment
            }
            """
        }
        let config = profile.appending(path: "opencode.jsonc")
        try OCMacServer.writeNewPrivateFile(Data(text(fallbackOld, proactiveOld, limitsOld).utf8), at: config)

        _ = try host.prepareWorkspace()

        let saved = try Data(contentsOf: config)
        let expected = Data(text(fallbackNew, proactiveNew, limitsNew).utf8)
        #expect(saved == expected)
        let value = try OCJSONDocument(saved).value
        #expect(value["plugins"].array[1]["options"]["planLimit"].string == "continue")
        #expect(value["plugins"].array.count == 4)
    }

    @Test func updatingRunsOnEveryConfigurationFileThatExists() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = OCMacServer(root: root, executable: root)
        let (_, profile) = try makeFirstReleaseProfile(root)
        let fallback = try #require(Self.firstRelease.first { $0.id == "unbound.fallback" })
        let old = firstReleaseTarget(fallback, in: profile)
        let target = try #require(OCPlugin.catalog.first { $0.id == "unbound.fallback" }?.declaration(in: profile.path)?.string)
        let json = profile.appending(path: "opencode.json")
        let jsonc = profile.appending(path: "opencode.jsonc")
        try OCMacServer.writeNewPrivateFile(Data("{ \"plugins\": [\"\(old)\"] }\n".utf8), at: json)
        try OCMacServer.writeNewPrivateFile(Data("// keep\n{ \"plugins\": [\"\(old)\"] }\n".utf8), at: jsonc)

        _ = try host.prepareWorkspace()

        let jsonValue = try OCJSONDocument(Data(contentsOf: json)).value
        let jsoncBytes = try Data(contentsOf: jsonc)
        let jsoncValue = try OCJSONDocument(jsoncBytes).value
        #expect(jsonValue["plugins"].array == [.string(target)])
        #expect(jsoncValue["plugins"].array == [.string(target)])
        #expect(String(decoding: jsoncBytes.prefix(8), as: UTF8.self) == "// keep\n")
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

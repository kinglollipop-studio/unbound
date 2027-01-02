import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

@Suite("Bundled OpenCode plugin install", .serialized)
struct OCArtifactPluginTests {
    private func item(_ id: String = "unbound.artifacts") throws -> OCPlugin {
        try #require(OCPlugin.catalog.first { $0.id == id })
    }

    @Test func bundledClaimsMatchOnlyTheirOwnPackageAcrossArchiveVersions() {
        let directory = BundleWire.configDirectory
        let packages = OCPluginBundle.Package.allCases.map { package in
            (package.id, "@unbound/opencode-" + package.rawValue, package.version, "unbound-opencode-" + package.rawValue)
        }
        for (id, name, version, archive) in packages {
            let digest = id == "unbound.artifacts" ? OCArtifactPlugin.digest : String(repeating: "a", count: 64)
            let plugin = fixture(id: id, target: name + "@" + version, version: version, pin: version, digest: digest)
            let expected = "file:\(directory)/private-packages/\(version)-\(digest)/\(archive)-\(version).tgz"
            #expect(plugin.declaration(in: directory) == .string(expected))
            for (candidateID, candidateName, candidateVersion, candidateArchive) in packages {
                let belongsToPlugin = candidateID == id
                let targets = [candidateName + "@" + candidateVersion,
                               "file:/other/\(candidateArchive)-0.0.9.tgz"]
                for target in targets {
                    let managed: OCValue = ["package": .string("-" + target), "options": ["keep": true]]
                    #expect(plugin.related(managed) == belongsToPlugin)
                    #expect(plugin.status(declared: [managed], runtime: [], directory: directory) ==
                            (belongsToPlugin ? .other : .available))
                    #expect(plugin.matchesRuntime(["source": ["target": .string(target)]]) == belongsToPlugin)
                    #expect(plugin.matchesRuntime(["source": ["path": .string(target)]]) == belongsToPlugin)
                }
                #expect(plugin.matchesRuntime(["id": .string(candidateID)]) == belongsToPlugin)
            }
        }
    }

    @Test func invalidBundleMetadataCannotDeclareOrOfferAPackage() throws {
        let plugin = try item()
        let file = OCFile(directory: BundleWire.configDirectory, name: "opencode.jsonc", original: nil)
        let snapshot = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [],
                                        serverVersion: OCPlugin.testedVersions.last)
        let digest = try #require(plugin.bundleSHA256)
        for candidate in [
            fixture(id: "unbound.unknown", target: plugin.target, version: plugin.version, pin: plugin.pin, digest: digest),
            fixture(id: plugin.id, target: plugin.target + "-other", version: plugin.version, pin: plugin.pin, digest: digest),
            fixture(id: plugin.id, target: plugin.target, version: "0.1.0", pin: plugin.pin, digest: digest),
            fixture(id: plugin.id, target: plugin.target, version: plugin.version, pin: "0.1.0", digest: digest),
            fixture(id: plugin.id, target: plugin.target, version: plugin.version, pin: plugin.pin, digest: nil),
            fixture(id: plugin.id, target: plugin.target, version: plugin.version, pin: plugin.pin,
                    digest: String(repeating: "a", count: 64)),
            fixture(id: "unbound.chrome", target: "@unbound/opencode-chrome@0.1.0", version: "0.1.0", pin: "0.1.0",
                    digest: String(repeating: "/", count: 64)),
        ] {
            #expect(candidate.isBundled)
            #expect(candidate.declaration(in: file.directory) == nil)
            #expect(!snapshot.canOffer(candidate))
        }
        let chrome = fixture(id: "unbound.chrome", target: "@unbound/opencode-chrome@0.1.0",
                             version: "0.1.0", pin: "0.1.0", digest: digest)
        let mismatched = try #require(chrome.bundle)
        #expect(mismatched.archive == nil)
    }

    @Test func installDoesNotReplaceAnExistingArtifacts036Declaration() throws {
        let plugin = try item()
        let file = OCFile(directory: BundleWire.configDirectory, name: "opencode.jsonc", original: nil)
        let older: OCValue = [
            "package": "file:/fixture owner/.config/opencode/private-packages/0.3.6-1c49917b2f4a13c68c7e26d824f490a45fbc36f937e2dad570af9d918006c4f0/unbound-opencode-artifacts-0.3.6.tgz",
            "options": ["keep": true]
        ]
        let existing = OCPluginSnapshot(file: file, rows: [], declared: [older], otherDeclarations: [],
                                        serverVersion: "2.6.7", loadedGlobal: [older])
        #expect(plugin.related(older))
        #expect(existing.status(plugin) == .other)
        #expect(!existing.status(plugin).canRemove)
    }

    @Test func coordinatorRecognizesBothGenerationsWithoutOfferingASecondInstall() throws {
        let plugin = try item("unbound.coordinator")
        let file = OCFile(directory: BundleWire.configDirectory, name: "opencode.jsonc", original: nil)
        let legacy: OCValue = ["package": "@unbound/opencode-coordinator@0.1.3",
                               "options": ["base": "edits", "memory": false]]
        let renamed: OCValue = ["id": "unbound-role-selector",
                                "source": ["type": "local", "path": "/plugins/renamed"],
                                "state": ["status": "active"]]
        let pins: [OCValue] = [
            legacy, "unbound-role-selector@1.5.96",
            "file:///plugins/unbound-role-selector/current",
            "file:/plugins/unbound-role-selector-1.5.95.tgz",
            "file:/plugins/node_modules/@unbound/opencode-coordinator/index.mjs",
            ["@unbound/opencode-coordinator@0.1.3", ["memory": false]],
        ]
        #expect(pins.allSatisfy(plugin.related))
        #expect(!plugin.related("unbound-role-selector-helper@1"))
        #expect(plugin.matchesRuntime(renamed))

        for (declarations, runtime) in [([legacy], []), ([], [renamed]), ([legacy], [renamed])] {
            let snapshot = OCPluginSnapshot(file: file, rows: runtime, declared: declarations,
                                            otherDeclarations: [], serverVersion: "2.6.7")
            #expect(snapshot.status(plugin) == .other)
            #expect(!snapshot.canOffer(plugin))
            #expect(snapshot.listings(installedOnly: true).contains(plugin))
            #expect(snapshot.unlisted.isEmpty)
        }

        let scoped = OCPluginSnapshot(file: file, rows: [], declared: [],
                                      otherDeclarations: ["../unbound-role-selector"], serverVersion: "2.6.7")
        #expect(scoped.status(plugin) == .other)
        #expect(!scoped.canOffer(plugin))

        // A location without a visible Coordinator isn't proof that a paired server is new.
        let paired = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [],
                                      serverVersion: "2.6.7")
        #expect(!paired.canOffer(plugin))

        let packaged: OCValue = ["id": "unbound-role-selector",
                                 "source": ["type": "package", "target": "unbound-role-selector@1.5.96",
                                            "version": "1.5.96"],
                                 "state": ["status": "active"]]
        let known = OCPluginSnapshot(file: file, rows: [packaged], declared: [],
                                     otherDeclarations: [], serverVersion: "2.6.7")
        #expect(known.installedVersion(plugin) == "1.5.96")
    }

    @Test func aPairedCoordinatorOnTheOriginalMacBundleIsStillRecognized() throws {
        let plugin = try item("unbound.coordinator")
        let directory = BundleWire.configDirectory
        let file = OCFile(directory: directory, name: "opencode.jsonc", original: nil)
        let previousVersion = "0.1.3"
        let digest = "0c6070631d8039e4d8194763412c7b62f49478a268e46e648e916fc4f51aeb24"
        let target = OCValue.string("file:\(directory)/private-packages/\(previousVersion)-\(digest)/unbound-opencode-coordinator-\(previousVersion).tgz")
        let row: OCValue = ["id": .string(plugin.id),
                            "source": ["type": "package", "target": target, "version": .string(previousVersion)],
                            "state": ["status": "active"]]
        let snapshot = OCPluginSnapshot(file: file, rows: [row], declared: [target],
                                        otherDeclarations: [], serverVersion: "2.7.0", loadedGlobal: [target])
        #expect(plugin.related(target))
        #expect(snapshot.status(plugin) == .other)
        #expect(snapshot.installedVersion(plugin) == previousVersion)
        #expect(snapshot.runs(plugin))
        #expect(snapshot.listings(installedOnly: true).contains(plugin))
        #expect(snapshot.unlisted.isEmpty)
        #expect(!snapshot.canOffer(plugin))
        #expect(!snapshot.canRemove(plugin))
    }

    @Test @MainActor func coordinatorNeverWritesPairedSettingsWhenTheirScopeOrContentsAreUnknown() async throws {
        let plugin = try item("unbound.coordinator")
        BundleWire.state.withLock { $0 = .init() }
        let api = try BundleWire.api()
        let initial = try await OCPluginSnapshot.read(api, directory: BundleWire.project)
        await #expect(throws: OCError.self) {
            try await initial.change(plugin, api: api, directory: BundleWire.project, install: true)
        }
        let state = OCPluginCatalogState()
        await state.refresh(delays: []) { initial }
        BundleWire.state.withLock { $0.config = Data("{ unreadable".utf8) }
        await state.refresh(delays: []) { try await OCPluginSnapshot.read(api, directory: BundleWire.project) }
        #expect(state.readIssue != nil)
        state.start(plugin, install: true, api: api, directory: BundleWire.project)
        #expect(state.change == nil)
        #expect(BundleWire.state.withLock { $0.writes }.isEmpty)
    }

    @Test @MainActor func aPairedCoordinatorCannotBeRemovedWhenAnotherSourceHasAnOpaqueIdentity() async throws {
        let plugin = try item("unbound.coordinator")
        let bundled = try #require(plugin.declaration(in: BundleWire.configDirectory))
        let opaque: OCValue = "file:/fixture owner/plugins/site-extension"
        let entries = [bundled, opaque]
        let configuration = Data(try OCValue.object(["plugins": .array(entries)]).json().utf8)
        BundleWire.state.withLock {
            $0 = .init(config: configuration, loaded: entries, rows: [
                ["id": "unbound.coordinator", "source": ["type": "package", "target": bundled, "version": .string(plugin.pin)],
                 "state": ["status": "active"]],
                ["id": "site-extension", "source": ["type": "local", "path": "/fixture owner/plugins/site-extension"],
                 "state": ["status": "active"]],
            ])
        }
        let api = try BundleWire.api()
        let snapshot = try await OCPluginSnapshot.read(api, directory: BundleWire.project)
        #expect(snapshot.status(plugin) == .installed)
        #expect(!snapshot.canRemove(plugin))
        let state = OCPluginCatalogState()
        await state.refresh(delays: []) { snapshot }
        state.start(plugin, install: false, api: api, directory: BundleWire.project)
        #expect(state.change == nil)
        await #expect(throws: OCError.self) {
            try await snapshot.change(plugin, api: api, directory: BundleWire.project, install: false)
        }
        BundleWire.state.withLock {
            #expect($0.writes.isEmpty)
            #expect($0.config == configuration)
        }
    }

    @Test(arguments: ["unbound.coordinator", "unbound.artifacts"])
    func pendingCoordinatorDoesNotOfferReload(id: String) throws {
        let plugin = try item(id)
        let file = OCFile(directory: BundleWire.configDirectory, name: "opencode.jsonc", original: nil)
        let target = try #require(plugin.declaration(in: file.directory))
        let waiting = OCPluginSnapshot(file: file, rows: [], declared: [target], otherDeclarations: [])
        let removing = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [],
                                        loadedGlobal: [target])
        #expect(waiting.status(plugin) == .waiting)
        #expect(removing.status(plugin) == .removing)
        #expect(waiting.canReload(plugin) == (id == "unbound.artifacts"))
        #expect(removing.canReload(plugin) == (id == "unbound.artifacts"))
    }

    @Test func freshQuietPluginCatalogNamesTheSealedArchives() throws {
        for (id, version, digest) in [
            ("unbound.onscreen", "0.2.31", "ae6ea78a3a7be141385fda774fda71990a8ef36d74abf5cd2b123f2013c69998"),
            ("unbound.proactive", "0.7.15", "f9e316dff7487eedce7d2172f493e90b658d7d91dc30f26971e1a1ec54d2a75c"),
            ("unbound.bloodshot", "0.1.0", "3d5c7c1f242c9065249d258afb0c094ec16c238d48a4e10f743a25715f4c62b9"),
            ("unbound.openfilm", "0.1.0", "a9a8169fd0fc96495812f57d63b88cee37f5d2f1debc44ec85bb797b65910a17"),
            ("unbound.help", "0.1.16", "74a420f4e7d0c3a909b156795104875621f4e3595c86e34e7efd298696e8432a"),
        ] {
            let plugin = try item(id)
            let bundle = try #require(plugin.bundle)
            let archive = try #require(bundle.archive)
            let name = id.dropFirst("unbound.".count)
            #expect(OCPluginBundle.sha256(archive) == digest)
            #expect(bundle.relativePath == "private-packages/\(version)-\(digest)/unbound-opencode-\(name)-\(version).tgz")
        }
    }

    @Test func freshQuietPluginInstallDoesNotReplaceOlderOrUnrelatedDeclarations() throws {
        let onscreen = try item("unbound.onscreen"), proactive = try item("unbound.proactive")
        let root = BundleWire.configDirectory
        let screen = try #require(onscreen.declaration(in: root))
        let brief = try #require(proactive.declaration(in: root))
        let unrelated: OCValue = ["package": "last@1", "options": ["preserve": true]]
        let declared: [OCValue] = ["other@1", brief, unrelated]
        let config: OCValue = ["plugins": .array(declared)]
        let file = OCFile(directory: root, name: "opencode.jsonc", original: Data(try config.json().utf8))
        let snapshot = OCPluginSnapshot(file: file, rows: [], declared: declared, otherDeclarations: [])
        let edited = try snapshot.insertingPlugin(onscreen, target: screen, in: file.document)
        #expect(try OCJSONDocument(edited).value["plugins"].array == [declared[0], screen, brief, unrelated])

        let prior: OCValue = .string("file:" + root + "/private-packages/0.7.0-0e7e423040494a215580e33967d4a835cb013954b61139cf7f2327c2c15e89b3/unbound-opencode-proactive-0.7.0.tgz")
        let existing: [OCValue] = ["other@1", prior, unrelated]
        let old = OCPluginSnapshot(file: file, rows: [], declared: existing, otherDeclarations: [],
                                   serverVersion: "2.6.7", loadedGlobal: existing)
        #expect(old.status(proactive) == .other)
        #expect(!old.status(proactive).canRemove)
        let legacyDocument = try OCJSONDocument(Data(OCValue.object(["plugins": .array(existing)]).json().utf8))
        let inserted = try old.insertingPlugin(onscreen, target: screen, in: legacyDocument)
        #expect(try OCJSONDocument(inserted).value["plugins"].array == [existing[0], screen, prior, unrelated])
    }

    private func fixture(id: String, target: String, version: String, pin: String, digest: String?) -> OCPlugin {
        OCPlugin(id: id, title: id, summary: "", source: "Bundled with Unbound",
                 version: version, target: target, pin: pin, publisher: "Unbound", notice: "", bundleSHA256: digest)
    }

    @Test func bundledArchivesCanBePreparedAwayFromTheList() async throws {
        await OCPluginBundle.prepare()
        let bundle = try #require(try item().bundle)
        #expect(bundle.archive != nil)
    }

    @Test func bundledBytesAndExactPackageSource() throws {
        let plugin = try item()
        let archive = try #require(OCArtifactPlugin.bundledArchive)
        #expect(archive.count == 62_594)
        #expect(OCArtifactPlugin.verifies(archive))
        #expect(!OCArtifactPlugin.verifies(archive + Data([0])))
        #expect(plugin.bundleSHA256 == "f5b88b0f07b4f17f82c651a35c51185934ccf45aaf9960541c31097d670f97ce")
        #expect(plugin.declaration(in: BundleWire.configDirectory) == .string(BundleWire.target))
        for directory in ["", "relative", "//profile/.config/opencode", "/profile/../opencode", "/profile/.config/opencode/"] {
            #expect(plugin.declaration(in: directory) == nil)
        }
    }

    @Test func managedOtherSourcesCannotBeInstalledOrRemoved() throws {
        let plugin = try item()
        let root = BundleWire.configDirectory
        let file = OCFile(directory: root, name: "opencode.jsonc", original: nil)
        let exact = OCValue.string(BundleWire.target)
        let clean = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [], serverVersion: "2.6.6")
        #expect(clean.canOffer(plugin))
        #expect(clean.status(plugin) == .available)
        for declared: [OCValue] in [
            [.string(plugin.target)], [.string("-" + BundleWire.target)], [exact, exact],
            [["package": exact]], [["package": exact, "options": ["keep": true]]],
            [.string("file:" + root + "/private-packages/0.1.5-d016f2a95671e98191a9ae57c76e7e85dd203d3478c0cf57cb760bb16f0f750e/unbound-opencode-artifacts-0.1.5.tgz")],
        ] {
            #expect(plugin.status(declared: declared, runtime: [], directory: root) == .other)
            let previouslyLoaded = OCPluginSnapshot(file: file, rows: [], declared: [],
                                                     otherDeclarations: [], loadedGlobal: declared)
            #expect(previouslyLoaded.status(plugin) == .other)
        }
        for rows: [OCValue] in [
            [BundleWire.row, BundleWire.row],
            [["id": "unbound.artifacts", "source": ["type": "file", "path": "/existing/plugin.mjs"]]],
            [["id": "unbound.artifacts", "source": BundleWire.row["source"], "state": ["status": "disabled"]]],
        ] {
            #expect(plugin.status(declared: [exact], runtime: rows, directory: root) == .other)
        }
        let external = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [exact])
        #expect(external.status(plugin) == .other)
        #expect(!external.status(plugin).canRemove)
        let failed: OCValue = ["source": BundleWire.row["source"], "state": ["status": "failed"]]
        #expect(plugin.status(declared: [exact], runtime: [failed], directory: root) == .failed)
    }

    @Test func aNewerVersionOnTheServerIsLeftAloneAndStillWorks() throws {
        let plugin = try item()
        let file = OCFile(directory: BundleWire.configDirectory, name: "opencode.jsonc", original: nil)
        let target: OCValue = "file:/alternate/unbound-opencode-artifacts-9.0.0.tgz"
        func snapshot(_ status: OCValue, version: OCValue) -> OCPluginSnapshot {
            let row: OCValue = ["id": "unbound.artifacts", "state": ["status": status],
                                "source": ["type": "package", "target": target, "version": version]]
            return OCPluginSnapshot(file: file, rows: [row], declared: [target], otherDeclarations: [], serverVersion: "2.6.6")
        }
        let newer = snapshot("active", version: "9.0.0")
        #expect(newer.status(plugin) == .other && !newer.status(plugin).canRemove)
        #expect(newer.otherVersion(plugin) == "9.0.0" && newer.runs(plugin))
        #expect(!snapshot("failed", version: "9.0.0").runs(plugin))
        #expect(snapshot("active", version: .string(plugin.version)).otherVersion(plugin) == nil)
    }

    @Test(arguments: ["unbound.artifacts", "unbound.proactive", "unbound.fallback", "unbound.limits",
                      "unbound.onscreen", "unbound.chrome", "unbound.nanolize", "unbound.bloodshot", "unbound.openfilm",
                      "unbound.help"])
    func installAndRemoveEditOnlyGlobalConfigWithoutReload(id: String) async throws {
        let plugin = try item(id)
        let bundle = try #require(plugin.bundle)
        let archive = try #require(bundle.archive)
        let target = try #require(plugin.declaration(in: BundleWire.configDirectory)?.string)
        let row: OCValue = [
            "id": .string(id),
            "source": ["type": "package", "target": .string(target), "version": .string(plugin.pin)],
            "state": ["status": "active"],
        ]
        BundleWire.state.withLock { $0 = .init(target: target, relativePath: bundle.relativePath) }
        let api = try BundleWire.api()
        let initial = try await OCPluginSnapshot.read(api, directory: BundleWire.project)
        let expected = try initial.file.document.appending(.string(target), to: ["plugins"])
        try await initial.change(plugin, api: api, directory: BundleWire.project, install: true)
        let configured = try await OCPluginSnapshot.read(api, directory: BundleWire.project)
        #expect(configured.file.original == expected)
        #expect(configured.status(plugin) == .waiting)
        #expect(BundleWire.state.withLock { $0.archive } == archive)

        BundleWire.state.withLock {
            $0.rows = [row]
            $0.loaded = ["other-plugin@1.0.0", .string(target)]
        }
        let active = try await OCPluginSnapshot.read(api, directory: BundleWire.project)
        #expect(active.status(plugin) == .installed)
        #expect(active.canRemove(plugin))
        let removedConfig = try active.file.document.removing(.string(target), from: ["plugins"])
        try await active.change(plugin, api: api, directory: BundleWire.project, install: false)
        let pending = try await OCPluginSnapshot.read(api, directory: BundleWire.project)
        #expect(pending.status(plugin) == .removing)
        #expect(pending.file.original == removedConfig)
        #expect(try pending.file.document.value["plugins"] == ["other-plugin@1.0.0"])
        let receipt = BundleWire.state.withLock { ($0.writes, $0.archive, $0.unexpected) }
        #expect(receipt.0 == [String(target.dropFirst("file:".count)), "opencode.jsonc", "opencode.jsonc"])
        #expect(receipt.1 == archive)
        #expect(receipt.2.isEmpty)
    }

    @Test(arguments: [false, true])
    @MainActor func installTapsShowProgressAndPollWithoutResubmitting(losesSaveReceipt: Bool) async throws {
        BundleWire.state.withLock { $0 = .init(losesSaveReceipt: losesSaveReceipt) }
        let api = try BundleWire.api()
        let plugin = try item()
        let catalog = OCPluginCatalogState()
        await catalog.refresh(api, directory: BundleWire.project)
        #expect(catalog.snapshot?.status(plugin) == .available)

        catalog.start(plugin, install: true, api: api, directory: BundleWire.project)
        #expect(catalog.change == .init(id: plugin.id, install: true))
        #expect(catalog.change?.title == "Installing…")
        catalog.start(plugin, install: true, api: api, directory: BundleWire.project)
        catalog.start(plugin, install: true, api: api, directory: BundleWire.project)

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline,
              catalog.snapshot?.status(plugin) != .waiting || !BundleWire.state.withLock({ $0.reportedPending }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(catalog.change == nil)
        #expect(catalog.snapshot?.status(plugin) == .waiting)
        #expect(catalog.checking)
        #expect(catalog.issue == nil)
        catalog.start(plugin, install: true, api: api, directory: BundleWire.project)
        #expect(catalog.change == nil)

        BundleWire.state.withLock {
            $0.rows = [BundleWire.row]
            $0.loaded = ["other-plugin@1.0.0", .string(BundleWire.target)]
        }
        while catalog.checking && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!catalog.checking)
        #expect(catalog.snapshot?.status(plugin) == .installed)
        #expect(catalog.issue == nil)
        let receipt = BundleWire.state.withLock { ($0.writes, $0.reportedPending, $0.unexpected) }
        #expect(receipt.0 == [String(BundleWire.target.dropFirst("file:".count)), "opencode.jsonc"])
        #expect(receipt.1)
        #expect(receipt.2.isEmpty)
    }

    @Test(arguments: ["unbound.artifacts", "unbound.proactive", "unbound.fallback", "unbound.limits",
                      "unbound.onscreen", "unbound.chrome", "unbound.nanolize", "unbound.bloodshot", "unbound.openfilm",
                      "unbound.help"])
    func reusesEqualFilesAndRefusesConflictsOrUnconfirmedUploads(id: String) async throws {
        let plugin = try item(id)
        let bundle = try #require(plugin.bundle)
        let archive = try #require(bundle.archive)
        let target = try #require(plugin.declaration(in: BundleWire.configDirectory)?.string)
        let api = try BundleWire.api()
        BundleWire.state.withLock { $0 = .init(target: target, relativePath: bundle.relativePath, archive: archive) }
        let reused = try await OCPluginSnapshot.read(api, directory: BundleWire.project)
        try await reused.change(plugin, api: api, directory: BundleWire.project, install: true)
        #expect(BundleWire.state.withLock { $0.writes } == ["opencode.jsonc"])

        for rejected in [
            BundleWire.State(archive: Data([0])),
            BundleWire.State(archiveReadFailure: 403),
            BundleWire.State(invalidReceipt: true),
            BundleWire.State(invalidReadback: true),
            BundleWire.State(conflictingProjectAfterUpload: true),
        ] {
            BundleWire.state.withLock {
                $0 = rejected
                $0.target = target
                $0.relativePath = bundle.relativePath
            }
            let initial = try await OCPluginSnapshot.read(api, directory: BundleWire.project)
            await #expect(throws: OCError.self) {
                try await initial.change(plugin, api: api, directory: BundleWire.project, install: true)
            }
            let result = BundleWire.state.withLock { $0 }
            #expect(result.config == BundleWire.originalConfig)
            #expect(result.unexpected.isEmpty)
            if rejected.archive != nil || rejected.archiveReadFailure != nil {
                #expect(result.writes.isEmpty)
                #expect(result.archive == rejected.archive)
            }
        }
    }
}

private final class BundleWire: URLProtocol {
    static let configDirectory = "/fixture owner/.config/opencode"
    static let project = "/fixture owner/projects/Example"
    static let target = "file:/fixture owner/.config/opencode/private-packages/0.3.11-f5b88b0f07b4f17f82c651a35c51185934ccf45aaf9960541c31097d670f97ce/unbound-opencode-artifacts-0.3.11.tgz"
    static let originalConfig = Data("// Keep this comment\n{\n  \"plugins\": [\"other-plugin@1.0.0\"],\n  \"experimental\": { \"artifacts\": true }\n}\n".utf8)
    static let row: OCValue = [
        "id": "unbound.artifacts",
        "source": ["type": "package", "target": .string(target), "version": "0.3.11"],
        "state": ["status": "active"],
    ]

    struct State: Sendable {
        var target = BundleWire.target
        var relativePath = OCArtifactPlugin.relativePath
        var config = originalConfig
        var archive: Data?
        var archiveReadFailure: Int?
        var invalidReceipt = false
        var invalidReadback = false
        var conflictingProjectAfterUpload = false
        var reportedPending = false
        var losesSaveReceipt = false
        var loaded: [OCValue] = ["other-plugin@1.0.0"]
        var rows: [OCValue] = []
        var writes: [String] = []
        var unexpected: [String] = []
    }
    static let state = Mutex(State())

    static func api() throws -> OCAPI {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BundleWire.self]
        return try OCAPI(baseURL: #require(URL(string: "https://artifact-bundle.invalid")), token: "fixture",
                         transport: URLSession(configuration: configuration))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "artifact-bundle.invalid",
              let method = request.httpMethod else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let scope = items.first { $0.name == "location[directory]" }?.value
        let path = items.first { $0.name == "path" }?.value
        let body = uploadBody()
        let (status, bytes) = Self.state.withLock { state in
            Self.reply(method, url.path, scope, path, body, state: &state)
        }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func reply(_ method: String, _ route: String, _ scope: String?, _ path: String?,
                              _ body: Data?, state: inout State) -> (Int, Data) {
        let target = state.target
        let destination = String(target.dropFirst("file:".count))
        switch (method, route, scope) {
        case ("GET", "/api/info", nil): return json(["version": "2.6.6"])
        case ("GET", "/api/config", nil), ("GET", "/api/config", project):
            var documents: [OCValue] = [["type": "document", "path": .string(configDirectory + "/opencode.jsonc"),
                                         "info": ["plugins": .array(state.loaded)]]]
            if scope == project, state.conflictingProjectAfterUpload, state.archive != nil {
                documents.append(["type": "document", "path": .string(project + "/opencode.jsonc"),
                                  "info": ["plugins": [.string(target)]]])
            }
            return json(.array(documents))
        case ("GET", "/api/plugin", project):
            if state.config != originalConfig, state.rows.isEmpty { state.reportedPending = true }
            return json(["location": ["directory": .string(project)], "data": .array(state.rows)])
        case ("GET", "/api/fs/read/opencode.jsonc", configDirectory): return (200, state.config)
        case ("GET", "/api/fs/read/" + state.relativePath, configDirectory):
            if let failure = state.archiveReadFailure { return (failure, Data()) }
            if let archive = state.archive { return (200, state.invalidReadback ? Data([0]) : archive) }
            return (404, Data())
        case ("POST", "/api/experimental/fs/write", configDirectory):
            if let body, let path {
                if path == destination {
                    state.archive = body
                    state.writes.append(path)
                    let receipt = state.invalidReceipt ? "unexpected archive" : path
                    return json(["location": ["directory": .string(configDirectory)], "data": ["path": .string(receipt)]])
                }
                if path == "opencode.jsonc" {
                    state.config = body
                    state.writes.append(path)
                    return state.losesSaveReceipt ? (503, Data()) : json(.null)
                }
            }
        default: break
        }
        state.unexpected.append(method + " " + route)
        return (500, Data())
    }

    private static func json(_ value: OCValue) -> (Int, Data) {
        (200, (try? JSONEncoder().encode(value)) ?? Data())
    }

    private func uploadBody() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

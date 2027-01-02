import Foundation
import Testing
@testable import OpenCodeKit

@Suite("OCPlugin pure matching, status and catalog specs")
struct OCPluginTests {
    private func catalogPlugin(_ id: String) throws -> OCPlugin {
        try #require(OCPlugin.catalog.first { $0.id == id })
    }

    private func runtimeRow(
        for plugin: OCPlugin,
        id: String? = nil,
        target: String? = nil,
        version: String? = nil,
        type: String = "package",
        status: String = "active"
    ) -> OCValue {
        [
            "id": .string(id ?? plugin.id),
            "source": [
                "type": .string(type),
                "target": .string(target ?? plugin.target),
                "version": .string(version ?? plugin.pin),
            ],
            "state": ["status": .string(status)],
        ]
    }

    @Test("Catalog has 41 unique sorted pins with aligned targets and sources")
    func catalogIntegrity() {
        let catalog = OCPlugin.catalog
        #expect(catalog.count == 41)
        #expect(Set(catalog.map(\.id)).count == catalog.count)
        #expect(Set(catalog.map(\.target)).count == catalog.count)
        let bundledPins = Dictionary(uniqueKeysWithValues: catalog.filter(\.isBundled).map { ($0.id, $0.target) })
        #expect(bundledPins == [
            "unbound.artifacts": "@unbound/opencode-artifacts@0.3.11",
            "unbound.coordinator": "@unbound/opencode-coordinator@0.1.3",
            "unbound.proactive": "@unbound/opencode-proactive@0.7.15",
            "unbound.fallback": "@unbound/opencode-fallback@0.2.22",
            "unbound.limits": "@unbound/opencode-limits@0.2.7",
            "unbound.onscreen": "@unbound/opencode-onscreen@0.2.31",
            "unbound.chrome": "@unbound/opencode-chrome@0.1.0",
            "unbound.nanolize": "@unbound/opencode-nanolize@0.1.0",
            "unbound.bloodshot": "@unbound/opencode-bloodshot@0.1.0",
            "unbound.openfilm": "@unbound/opencode-openfilm@0.1.0",
            "unbound.help": "@unbound/opencode-help@0.1.16",
        ])
        #expect(zip(catalog, catalog.dropFirst()).allSatisfy {
            $0.title.localizedStandardCompare($1.title) != .orderedDescending
        })
        for plugin in catalog {
            #expect(!plugin.id.isEmpty)
            #expect(!plugin.title.isEmpty)
            #expect(!plugin.pin.isEmpty)
            #expect(plugin.target.contains(plugin.pin), "Target for \(plugin.id) must contain pin \(plugin.pin)")
            if plugin.isBundled {
                #expect(plugin.bundle?.archive != nil, "Missing verified archive for \(plugin.id)")
            } else {
                #expect(plugin.source.contains(plugin.pin), "Source for \(plugin.id) must contain pin \(plugin.pin)")
            }
        }
    }

    @Test func everyPinnedCatalogEntryHasAGuide() throws {
        let catalog = OCPlugin.catalog
        #expect(OCPluginGuide.all.count == 41)
        #expect(Set(OCPluginGuide.all.keys) == Set(catalog.map(\.id)))
        for item in catalog {
            let guide = try #require(item.guide)
            for text in [guide.author, guide.overview, guide.activation, guide.example, guide.considerations] {
                #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Missing guide text for \(item.id)")
            }
            if item.isBundled {
                if item.id == "unbound.nanolize" {
                    #expect(guide.link?.absoluteString == "https://github.com/NVlabs/nanolize/tree/b184db3dbd47c0a0b7ee6bf2fb9164c314239319/nano-skill")
                } else if item.id == "unbound.bloodshot" {
                    #expect(guide.link?.absoluteString == "https://github.com/anomalyco/bloodshot")
                } else if item.id == "unbound.openfilm" {
                    #expect(guide.link?.absoluteString == "https://github.com/openfilm/openfilm")
                } else {
                    #expect(guide.link == nil)
                }
            } else {
                #expect(guide.link?.scheme == "https")
                #expect(guide.link?.host != nil)
                #expect(URL(string: item.source)?.scheme == "https")
                #expect(URL(string: item.source)?.host != nil)
            }
        }
        let superpowers = try catalogPlugin("superpowers")
        #expect(superpowers.matches("Jesse Vincent CSV export"))
        #expect(!superpowers.matches("Jesse Vincent ultraviolet"))
    }

    @Test("Catalog pins do not collide across declared forms or runtime rows")
    func catalogPinsNeverCollide() {
        let catalog = OCPlugin.catalog
        #expect(catalog.count == 41)
        let directory = "/fixture/.config/opencode"
        let allTargets = catalog.map { $0.declaration(in: directory) ?? .null }
        let allRows = zip(catalog, allTargets).map { runtimeRow(for: $0.0, target: $0.1.string) }

        for (index, plugin) in catalog.enumerated() {
            #expect(plugin.status(declared: allTargets, runtime: allRows, directory: directory) == .installed)

            let otherTargets = allTargets.enumerated().compactMap { $0.offset == index ? nil : $0.element }
            let otherRows = allRows.enumerated().compactMap { $0.offset == index ? nil : $0.element }
            #expect(plugin.status(declared: otherTargets, runtime: otherRows, directory: directory) == .available)

            for other in catalog where other.id != plugin.id {
                #expect(!plugin.related(.string(other.target)), "\(plugin.id) collided with target \(other.target)")
                #expect(!plugin.related(.string(other.id)), "\(plugin.id) collided with id \(other.id)")
                #expect(!plugin.related(.string("-" + other.target)), "\(plugin.id) collided with disabled \(other.id)")
                #expect(!plugin.related(["package": .string(other.target), "options": ["enabled": true]]))
            }
        }
    }

    @Test("Removal remains pending across views until OpenCode releases the global declaration")
    func removalUsesLoadedConfiguration() throws {
        let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
        let item = try catalogPlugin("ponytail")
        let target = OCValue.string(item.target)
        let snapshot = OCPluginSnapshot(file: file, rows: [runtimeRow(for: item)], declared: [],
                                        otherDeclarations: [], serverVersion: OCPlugin.testedVersions.last, loadedGlobal: [target])
        #expect(snapshot.status(item) == .removing)
        #expect(!snapshot.status(item).canRemove)
        #expect(snapshot.listings(installedOnly: true) == [item])
        let external = OCPluginSnapshot(file: file, rows: [runtimeRow(for: item)], declared: [],
                                        otherDeclarations: [target], loadedGlobal: [target])
        #expect(external.status(item) == .other)
        let removed = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [])
        #expect(removed.status(item) == .available)
        #expect(removed.listings(installedOnly: true).isEmpty)
    }

    @Test("Exact lifecycle statuses and removal guards")
    func exactLifecycleAndCanRemove() throws {
        let _: (OCPluginSnapshot) -> (OCPlugin) -> OCPlugin.Status = OCPluginSnapshot.status
        let plugin = try catalogPlugin("envsitter-guard")
        let exact: [OCValue] = [.string(plugin.target)]

        #expect(plugin.status(declared: [], runtime: []) == .available)
        #expect(!OCPlugin.Status.available.canRemove)

        #expect(plugin.status(declared: exact, runtime: []) == .waiting)
        #expect(plugin.status(declared: exact, runtime: [runtimeRow(for: plugin, status: "loading")]) == .waiting)
        #expect(OCPlugin.Status.waiting.canRemove)

        #expect(plugin.status(declared: exact, runtime: [runtimeRow(for: plugin)]) == .installed)
        #expect(OCPlugin.Status.installed.canRemove)

        #expect(plugin.status(declared: exact, runtime: [runtimeRow(for: plugin, id: "", version: "", status: "failed")]) == .failed)
        #expect(OCPlugin.Status.failed.canRemove)
        #expect(!OCPlugin.Status.other.canRemove)
    }

    @Test("Ambiguous npm, git alias and github subpath declarations are managed elsewhere")
    func refusesAmbiguousDeclarations() throws {
        let npm = try catalogPlugin("opencode-dcp")
        for entry in [
            "@tarquinen/opencode-dcp",
            "opencode-dcp",
            "-\(npm.target)",
        ] {
            #expect(npm.related(.string(entry)))
            #expect(npm.status(declared: [.string(entry)], runtime: []) == .other)
        }
        #expect(!npm.related(.string("@tarquinen/opencode-dcp-extra@3.2.2")))
        #expect(!npm.related(.string("@other/opencode-dcp@3.2.2")))

        let git = try catalogPlugin("superpowers")
        for entry in [
            "superpowers",
            "superpowers@7.1.0",
            "github:obra/superpowers#522986dabe61efd8bee711a6ffe30df679cf6195",
            "custom-alias@git+https://github.com/OBRA/Superpowers.git#v7",
            "-\(git.target)",
        ] {
            #expect(git.related(.string(entry)))
            #expect(git.status(declared: [.string(entry)], runtime: []) == .other)
        }

        let figma = try catalogPlugin("opencode.figma")
        for entry in [
            "opencode.figma",
            "-\(figma.target)",
        ] {
            #expect(figma.related(.string(entry)))
            #expect(figma.status(declared: [.string(entry)], runtime: []) == .other)
        }
        #expect(!figma.related(.string("github:anomalyco/opencode#main::path:packages/plugins/s3-artifacts")))

        let unavailable: Set<String> = ["opencode-notifier","plannotator","supermemory",
                                        "opencode.wakatime","wakatime","opencode-vim"]
        #expect(unavailable.isDisjoint(with: OCPlugin.catalog.map(\.id)))
        #expect(try catalogPlugin("ensemble").target == "@hueyexe/opencode-ensemble@0.23.0")
    }

    @Test("A single plugin with options can be removed; duplicate claims cannot")
    func preservesExistingOptionsAndRefusesDuplicates() throws {
        let plugin = try catalogPlugin("cc-safety-net")
        let withOptions: OCValue = ["package": .string(plugin.target), "options": ["strict": true]]
        let bareObject: OCValue = ["package": .string(plugin.target)]
        let active = [runtimeRow(for: plugin)]

        for entry in [withOptions, bareObject] {
            #expect(plugin.status(declared: [entry], runtime: active) == .installed)
        }

        for declared: [OCValue] in [
            [.string(plugin.target), withOptions],
            [.string(plugin.target), .string(plugin.target)],
            [.string(plugin.target), .string(plugin.id)],
        ] {
            let state = plugin.status(declared: declared, runtime: active)
            #expect(state == .other)
            #expect(!state.canRemove)
        }

        for unrelated: OCValue in [.null, .bool(true), 42, [.string(plugin.target)], ["name": .string(plugin.target)], ["package": 1]] {
            #expect(!plugin.related(unrelated))
        }
        #expect(plugin.status(declared: [.null, ["name": .string(plugin.target)]], runtime: []) == .available)
    }

    @Test func knownPriorPinsOfferUpdatesAndExplicitAlternatePinsOnlyOfferRemoval() throws {
        let examples = [
            ("cc-safety-net", "cc-safety-net@2.10.2", "2.10.2", "cc-safety-net@1.0.0"),
            ("chrisbanes-skills",
             "chrisbanes-skills@git+https://github.com/chrisbanes/skills.git#336d64c170d5edbe8e09f1dd1b063828c229c5d6",
             "336d64c170d5edbe8e09f1dd1b063828c229c5d6",
             "chrisbanes-skills@git+https://github.com/chrisbanes/skills.git#example"),
            ("opencode.figma",
             "github:anomalyco/opencode#bd15a6c20e7fc1af357e209f5627f184e644c40c::path:packages/plugins/figma",
             "bd15a6c20e7fc1af357e209f5627f184e644c40c",
             "github:anomalyco/opencode#example::path:packages/plugins/figma"),
        ]
        let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
        for (id, prior, pin, alternate) in examples {
            let item = try catalogPlugin(id)
            let hasNewPin = item.target != prior
            #expect((item.previousVersions?.contains(where: { $0.target == prior && $0.pin == pin }) == true) == hasNewPin)
            let entry: OCValue = ["package": .string(prior), "options": ["behavior": true]]
            let row = runtimeRow(for: item, target: prior, version: pin)
            var snapshot = OCPluginSnapshot(file: file, rows: [row], declared: [entry], otherDeclarations: [],
                                            serverVersion: "2.7.0", loadedGlobal: [.string(prior)])
            #expect(snapshot.status(item) == (hasNewPin ? .updateAvailable : .installed))
            #expect(snapshot.canUpdate(item) == hasNewPin)
            #expect(snapshot.canRemove(item))
            #expect(snapshot.runs(item))
            snapshot.serverVersion = "2.7.1"
            #expect(!snapshot.canUpdate(item))
            #expect(snapshot.canRemove(item))

            let custom: OCValue = ["package": .string(alternate), "options": ["behavior": true]]
            let alternateSnapshot = OCPluginSnapshot(file: file, rows: [], declared: [custom], otherDeclarations: [],
                                                     serverVersion: "2.7.0")
            #expect(alternateSnapshot.status(item) == .differentVersion)
            #expect(alternateSnapshot.canRemove(item))
            #expect(!alternateSnapshot.canUpdate(item))

            let shadowed = OCPluginSnapshot(file: file, rows: [row], declared: [entry], otherDeclarations: [entry],
                                            serverVersion: "2.7.0")
            #expect(!shadowed.canUpdate(item))
            #expect(!shadowed.canRemove(item))
        }
    }

    @MainActor
    @Test func updateAvailableShowsOnlyAPlainNewLineWhenOneIsKnown() throws {
        let figma = try catalogPlugin("opencode.figma")
        let note = try #require(figma.whatsNew)
        #expect(note.hasPrefix("New: "))
        #expect(!note.contains("\n"))
        #expect(OCPluginDetail.updateNote(for: figma, status: .updateAvailable, canUpdate: true) == note)
        #expect(OCPluginDetail.updateNote(for: figma, status: .installed, canUpdate: false) == nil)
        #expect(OCPluginDetail.updateNote(for: figma, status: .available, canUpdate: false) == nil)
        #expect(OCPluginDetail.updateNote(for: figma, status: .updateAvailable, canUpdate: false) == nil)

        var withoutNote = try catalogPlugin("unbound.onscreen")
        withoutNote.whatsNew = nil
        #expect(OCPluginDetail.updateNote(for: withoutNote, status: .updateAvailable, canUpdate: true) == nil)
        withoutNote.whatsNew = "  \n"
        #expect(OCPluginDetail.updateNote(for: withoutNote, status: .updateAvailable, canUpdate: true) == nil)

        for id in ["nax-spec-kit", "tartinerlabs.quality", "tartinerlabs.business",
                   "opencode.figma", "opencode.s3-artifacts", "opencode.cloudflare-artifacts",
                   "opencode.vercel-artifacts"] {
            let item = try catalogPlugin(id)
            #expect(OCPluginDetail.updateNote(for: item, status: .updateAvailable, canUpdate: true) != nil)
        }
    }

    @Test func bundledHistoryOnlyMatchesTheExactDigestBoundArchive() throws {
        var item = try catalogPlugin("unbound.bloodshot")
        let digest = String(repeating: "a", count: 64)
        let archive = "private-packages/0.0.9-\(digest)/unbound-opencode-bloodshot-0.0.9.tgz"
        item.previousVersions = [.init(target: archive, pin: "0.0.9", version: "0.0.9")]
        let dir = "/fixture/.config/opencode"
        let old = "file:\(dir)/\(archive)"
        let row = runtimeRow(for: item, target: old, version: "0.0.9")
        let entry: OCValue = ["package": .string(old), "options": ["example": true]]
        #expect(item.status(declared: [entry], runtime: [row], directory: dir) == .updateAvailable)
        let external = "file:/elsewhere/\(archive)"
        #expect(item.status(declared: [.string(external)], runtime: [], directory: dir) == .other)
        let different = old.replacingOccurrences(of: digest, with: String(repeating: "b", count: 64))
        #expect(item.status(declared: [.string(different)], runtime: [], directory: dir) == .differentVersion)
        #expect(item.status(declared: [entry], runtime: [row], directory: "/elsewhere") == .differentVersion)
    }

    @Test("Ambiguous runtime rows are treated as managed elsewhere")
    func refusesAmbiguousRuntimeRows() throws {
        let plugin = try catalogPlugin("opencode.figma")
        let exact: [OCValue] = [.string(plugin.target)]
        let active = runtimeRow(for: plugin)

        #expect(plugin.status(declared: [], runtime: [active]) == .other)
        #expect(plugin.status(declared: exact, runtime: [active, active]) == .other)
        #expect(plugin.status(declared: exact, runtime: [runtimeRow(for: plugin, type: "file")]) == .other)
        #expect(plugin.status(declared: exact, runtime: [runtimeRow(for: plugin, type: "file", status: "failed")]) == .other)
        #expect(plugin.status(declared: exact, runtime: [runtimeRow(for: plugin, target: "github:anomalyco/opencode#main::path:packages/plugins/figma")]) == .other)
        #expect(plugin.status(declared: exact, runtime: [runtimeRow(for: plugin, version: "0000000")]) == .other)
        #expect(plugin.status(declared: exact, runtime: [runtimeRow(for: plugin, id: "unexpected.figma")]) == .other)
    }

    @Test("matches() searches bundled skill titles and drops skills when pin drifts")
    func matchesBundledSkillTerms() throws {
        let bundledIDs = [
            "superpowers", "chrisbanes-skills",
            "tartinerlabs.design", "tartinerlabs.workflow", "tartinerlabs.quality", "tartinerlabs.tooling", "tartinerlabs.business",
            "nax-spec-kit",
            "monkey-skills-deconstruct-toolkit", "monkey-skills-four-dx-coach", "monkey-skills-philosophers-toolkit",
            "srobroek.debate", "srobroek.eli5", "srobroek.lang-go", "srobroek.lang-python", "srobroek.lang-rust", "srobroek.lang-typescript",
        ]
        for id in bundledIDs {
            let plugin = try catalogPlugin(id)
            #expect(!OpenCodeBundledSkill.included(in: plugin).isEmpty, "Expected bundled skills for \(id)")
        }

        let superpowers = try catalogPlugin("superpowers")
        #expect(OpenCodeBundledSkill.included(in: superpowers).count == 15)
        #expect(superpowers.matches(""))
        #expect(superpowers.matches("   \t\n "))
        #expect(superpowers.matches("worktrees"))
        #expect(superpowers.matches("WORKTREES community"))
        #expect(superpowers.matches("subagent-driven verification"))
        #expect(!superpowers.matches("worktrees gradle"))

        let chrisBanes = try catalogPlugin("chrisbanes-skills")
        #expect(OpenCodeBundledSkill.included(in: chrisBanes).count == 22)
        #expect(chrisBanes.matches("shepherd"))
        #expect(chrisBanes.matches("gradle focus navigation"))
        #expect(!chrisBanes.matches("recomposition"))

        let drifted = OCPlugin(
            id: superpowers.id, title: superpowers.title, summary: superpowers.summary,
            source: superpowers.source, version: "7.1.1", target: superpowers.target,
            pin: superpowers.pin, publisher: superpowers.publisher, notice: superpowers.notice,
            logo: superpowers.logo
        )
        #expect(OpenCodeBundledSkill.included(in: drifted).isEmpty)
        #expect(drifted.guide == nil)
        #expect(!drifted.matches("worktrees"))
        #expect(!drifted.matches("Jesse Vincent CSV export"))
    }
}

@MainActor
@Test func removalConfirmationExplainsTheGlobalScope() {
    #expect(OCPluginDetail.removalMessage ==
            "This removes the plugin from the server’s global settings. Projects that add it themselves can still use it.")
}

@Test func pluginSnapshotProtectsAProjectDeclarationBeforeRuntimeLoads() throws {
    let item = try #require(OCPlugin.catalog.first(where: { $0.id == "ponytail" }))
    let source = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
    let projectOnly = OCPluginSnapshot(file: source, rows: [], declared: [], otherDeclarations: [.string(item.target)])
    #expect(projectOnly.status(item) == .other)
    let shadowed = OCPluginSnapshot(file: source, rows: [], declared: [.string(item.target)],
                                    otherDeclarations: [["package": .string(item.target), "options": ["fixture": true]]])
    #expect(shadowed.status(item) == .other)
    #expect(!shadowed.status(item).canRemove)
}

@Test func managedRuntimeEntryIsVisibleButCannotBeRemoved() throws {
    let item = try #require(OCPlugin.catalog.first { $0.id == "ponytail" })
    let source = OCFile(directory:"/fixture",name:"opencode.jsonc",original:nil)
    let snapshot = OCPluginSnapshot(file:source,
        rows:[["id":.string(item.id),"state":["status":"active"]]],declared:[],
        otherDeclarations:[.string(item.target)])
    #expect(snapshot.status(item) == .other)
    #expect(snapshot.listedAsInstalled(item))
    #expect(!snapshot.status(item).canRemove)
}

@Test func repoRootPinsRemainDistinctFromSubdirectoriesAndSimilarlyNamedRepos() {
    let plugin = OCPlugin(id:"example", title:"Example", summary:"Test", source:"", version:"v1",
                          target:"github:owner/repo#v1", pin:"v1", publisher:"Example", notice:"")
    #expect(plugin.related("github:OWNER/Repo#v2"))
    #expect(plugin.related("git+https://github.com/owner/repo.git#stable"))
    #expect(!plugin.related("github:owner/repo#v2::path:extra"))
    #expect(!plugin.related("github:owner/repo-extra#v1"))
}

@Test func catalogOffersOnlyExercisedPairsAndKeepsRemovalAvailable() throws {
    let known = try #require(OCPlugin.catalog.first { $0.id == "superpowers" })
    let changed = OCPlugin(id: known.id, title: known.title, summary: known.summary, source: known.source,
                           version: "latest", target: "github:owner/other#main", pin: "main",
                           publisher: known.publisher, notice: known.notice)
    let source = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
    for version: String? in [nil, "", "2.5.1", "2.6.5", "2.6.6-preview", "2.6.8", "2.7.1", "3.0.0"] {
        let empty = OCPluginSnapshot(file: source, rows: [], declared: [], otherDeclarations: [], serverVersion: version)
        #expect(empty.listings(installedOnly: false).isEmpty)
        #expect(!empty.canOffer(known))
        let installed = OCPluginSnapshot(file: source, rows: [], declared: [.string(known.target)],
                                         otherDeclarations: [], serverVersion: version)
        #expect(installed.listings(installedOnly: false) == [known])
        #expect(installed.listings(installedOnly: true) == [known])
        #expect(installed.status(known).canRemove)
        #expect(!installed.canOffer(known))
    }
    for version in ["2.6.6", "2.6.7", "2.7.0"] {
        let checked = OCPluginSnapshot(file: source, rows: [], declared: [], otherDeclarations: [], serverVersion: version)
        #expect(checked.listings(installedOnly: false) == OCPlugin.catalog.filter { !$0.isCoordinator })
        #expect(checked.listings(installedOnly: true).isEmpty)
        #expect(checked.canOffer(known))
        #expect(!checked.canOffer(changed))
    }
}

@Test func acceptsOpenCode270AndRejectsUnknownNewerReleases() throws {
    let known = try #require(OCPlugin.catalog.first { $0.id == "unbound.bloodshot" })
    let external = try #require(OCPlugin.catalog.first { $0.id == "superpowers" })
    let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
    #expect(OCPlugin.testedVersions == ["2.6.6", "2.6.7", "2.7.0"])
    for version in ["2.6.6", "2.6.7", "2.7.0"] {
        #expect(OCPlugin.isTested(version))
        let snapshot = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [], serverVersion: version)
        #expect(snapshot.canOffer(known))
        #expect(snapshot.canOffer(external))
        #expect(snapshot.unavailableReason(for: known) == nil)
        #expect(snapshot.listings(installedOnly: false).contains(known))
        #expect(snapshot.listings(installedOnly: false).contains(external))
    }
    for version: String? in [nil, "", "2.6.5", "2.7.0-preview", "2.7.1", "2.8.0", "3.0.0"] {
        #expect(!OCPlugin.isTested(version))
        let snapshot = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [], serverVersion: version)
        #expect(!snapshot.canOffer(external))
        #expect(!snapshot.listings(installedOnly: false).contains(external))
        #expect(snapshot.unavailableReason(for: external) == "New plugins are available on OpenCode \(OCPlugin.testedReleases).")
        #expect(OCPlugin.testedReleases.contains("2.7.0"))
        let installed = OCPluginSnapshot(file: file, rows: [], declared: [.string(external.target)],
                                         otherDeclarations: [], serverVersion: version)
        #expect(installed.status(external).canRemove)
    }
}

@MainActor
@Test func openServerPluginStopsShowingInstalledWhenRefreshOmitsIt() async throws {
    let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
    let row: OCValue = ["id": "fixture-plugin", "source": ["type": "local"], "state": ["status": "active"]]
    let installed = OCPluginSnapshot(file: file, rows: [row], declared: [], otherDeclarations: [])
    let removed = OCPluginSnapshot(file: file, rows: [], declared: [], otherDeclarations: [])
    let state = OCPluginCatalogState()
    await state.refresh(delays: []) { installed }
    let opened = try #require(state.snapshot?.unlisted.first)
    #expect(opened.current(in: nil)?.status == "Installed")

    await state.refresh(delays: [], force: true) { throw OCError("Fixture transport failure.") }
    #expect(opened.current(in: state.snapshot?.unlisted)?.status == "Installed")
    #expect(state.readIssue != nil)

    await state.refresh(delays: [], force: true) { removed }
    #expect(opened.current(in: state.snapshot?.unlisted) == nil)
    #expect(state.readIssue == nil)
}

@MainActor
@Test func pluginRefreshPreservesAConfiguredSnapshotOnReadFailure() async throws {
    let item = try #require(OCPlugin.catalog.first { $0.id == "ponytail" })
    let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
    let configured = OCPluginSnapshot(file: file, rows: [], declared: [.string(item.target)],
                                      otherDeclarations: [], serverVersion: OCPlugin.testedVersions.last)
    let state = OCPluginCatalogState()
    await state.refresh(delays: []) { configured }
    #expect(state.snapshot?.status(item) == .waiting)

    await state.refresh(delays: []) { throw OCError("Fixture transport failure.") }
    #expect(state.snapshot?.status(item) == .waiting)
    #expect(state.readIssue != nil)
    #expect(!state.checking)

    await state.refresh(delays: []) { configured }
    #expect(state.snapshot?.status(item) == .waiting)
    #expect(state.readIssue == nil)
}

@MainActor
@Test func supersededPluginRefreshCannotRestoreStaleAvailability() async throws {
    let item = try #require(OCPlugin.catalog.first { $0.id == "ponytail" })
    let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
    let stale = OCPluginSnapshot(file: file, rows: [], declared: [],
                                 otherDeclarations: [], serverVersion: OCPlugin.testedVersions.last)
    let configured = OCPluginSnapshot(file: file, rows: [], declared: [.string(item.target)],
                                      otherDeclarations: [], serverVersion: OCPlugin.testedVersions.last)
    let state = OCPluginCatalogState()
    await state.refresh(delays: []) {
        #expect(state.checking)
        await state.refresh(delays: []) { configured }
        #expect(state.snapshot?.status(item) == .waiting)
        return stale
    }
    #expect(state.snapshot?.status(item) == .waiting)
    #expect(state.readIssue == nil)
    #expect(!state.checking)
}

@MainActor
@Test func unconfirmedPluginChangeKeepsWarningUntilManualCheck() async throws {
    let item = try #require(OCPlugin.catalog.first { $0.id == "ponytail" })
    let file = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
    let available = OCPluginSnapshot(file: file, rows: [], declared: [],
                                     otherDeclarations: [], serverVersion: OCPlugin.testedVersions.last)
    let configured = OCPluginSnapshot(file: file, rows: [], declared: [.string(item.target)],
                                      otherDeclarations: [], serverVersion: OCPlugin.testedVersions.last)
    let state = OCPluginCatalogState()
    await state.refresh(delays: []) { available }

    await state.applyChange(item, install: true, write: {
        throw OCError("Connection dropped.")
    }, read: {
        throw OCError("Still offline.")
    })
    let warning = "OpenCode couldn’t confirm the change. Check its status before trying again."
    #expect(state.change == nil)
    #expect(state.actionIssue == nil)
    #expect(state.readIssue == warning)

    // Automatic refreshes must not overwrite the confirmation warning or swallow the original failure.
    var autoReads = 0
    await state.refresh(delays: []) {
        autoReads += 1
        return available
    }
    #expect(autoReads == 0)
    #expect(state.readIssue == warning)
    #expect(state.actionIssue == nil)

    // Manual retry that fails again keeps the confirmation warning.
    await state.refresh(delays: [], force: true) { throw OCError("Still offline.") }
    #expect(state.readIssue == warning)

    // Manual retry that succeeds without the write restores the original action error.
    await state.refresh(delays: [], force: true) { available }
    #expect(state.readIssue == nil)
    #expect(state.actionIssue == "Connection dropped.")

    // A later unconfirmed write that actually landed clears both issues once confirmed.
    await state.applyChange(item, install: true, write: {
        throw OCError("Lost reply.")
    }, read: {
        throw OCError("Still offline.")
    })
    #expect(state.readIssue == warning)
    await state.refresh(delays: [], force: true) { configured }
    #expect(state.readIssue == nil)
    #expect(state.actionIssue == nil)
    #expect(state.snapshot?.status(item) == .waiting)
}

@Test func unavailableReasonExplainsUntestedVersionAndUnsupportedConfigDirectory() throws {
    let external = try #require(OCPlugin.catalog.first { $0.id == "ponytail" })
    let bundled = try #require(OCPlugin.catalog.first { $0.id == "unbound.proactive" })
    let normalFile = OCFile(directory: "/fixture", name: "opencode.jsonc", original: nil)
    let badFile = OCFile(directory: "/fixture/#bad", name: "opencode.jsonc", original: nil)

    let untested = OCPluginSnapshot(file: normalFile, rows: [], declared: [], otherDeclarations: [], serverVersion: "2.7.1")
    #expect(untested.unavailableReason(for: external) == "New plugins are available on OpenCode \(OCPlugin.testedReleases).")
    let untestedInstalled = OCPluginSnapshot(file: normalFile, rows: [], declared: [.string(external.target)],
                                             otherDeclarations: [], serverVersion: "2.7.1")
    #expect(untestedInstalled.unavailableReason(for: external) == nil)

    let testedBadDir = OCPluginSnapshot(file: badFile, rows: [], declared: [], otherDeclarations: [], serverVersion: OCPlugin.testedVersions.last)
    #expect(!testedBadDir.canOffer(bundled))
    #expect(testedBadDir.unavailableReason(for: bundled) == "This plugin can’t be installed with this OpenCode configuration.")

    let testedNormal = OCPluginSnapshot(file: normalFile, rows: [], declared: [], otherDeclarations: [], serverVersion: OCPlugin.testedVersions.last)
    #expect(testedNormal.unavailableReason(for: external) == nil)
    #expect(testedNormal.unavailableReason(for: bundled) == nil)
}

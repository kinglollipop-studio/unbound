import Testing
@testable import OpenCodeKit

#if os(macOS)
import AppKit
#else
import UIKit
#endif

@Suite("Pinned plugin artwork and skill inventories")
struct OCPluginGuideTests {
    @MainActor
    @Test func eachPluginHasDistinctRenderableArtwork() throws {
        let items = OCPlugin.catalog
        let art = try items.map { item in
            try #require(item.guide?.artwork, "Missing artwork for \(item.id)")
        }
        #expect(Set(art.map(\.symbol)).count == items.count)
        for name in Set(art.flatMap { [$0.symbol, $0.detail] }) {
            #if os(macOS)
            #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "Unknown image \(name)")
            #else
            #expect(UIImage(systemName: name) != nil, "Unknown image \(name)")
            #endif
        }
    }

    @Test func bundledSkillInventoryMatchesCurrentPins() throws {
        let expected = [
            "unbound.artifacts": ["Make Artifacts", "Draw in Replies", "Animate Video"],
            "unbound.chrome": ["Chrome Bridge"],
            "unbound.nanolize": ["Nano Code to Video", "Nano Coding"],
            "unbound.proactive": ["Proactive Workflows"],
            "unbound.bloodshot": ["Bloodshot"],
            "unbound.openfilm": ["OpenFilm"],
            "unbound.bloodmotion": ["Bloodmotion"],
            "unbound.help": ["Unbound Help"],
        ]
        for (id, titles) in expected {
            let item = try #require(OCPlugin.catalog.first { $0.id == id })
            #expect(OpenCodeBundledSkill.included(in: item).map(\.title) == titles)
            let untested = OCPlugin(id: id, title: item.title, summary: item.summary, source: item.source,
                                    version: "future-version", target: item.target, pin: item.pin,
                                    publisher: item.publisher, notice: item.notice,
                                    logo: item.logo, bundleSHA256: item.bundleSHA256)
            #expect(OpenCodeBundledSkill.included(in: untested).isEmpty)
        }
    }

    @Test func figmaShowsThePinnedSkillInventory() throws {
        let figma = try #require(OCPlugin.catalog.first { $0.id == "opencode.figma" })
        let titles = OpenCodeBundledSkill.included(in: figma).map(\.title)
        #expect(titles.count == 14)
        #expect(titles.contains("Figma Design to Code"))
        #expect(titles.contains("Figma Use Motion"))
    }

    @MainActor
    @Test func filmPluginsAreListedUnderDesignAndMedia() throws {
        for id in ["unbound.bloodshot", "unbound.openfilm", "unbound.bloodmotion"] {
            let item = try #require(OCPlugin.catalog.first { $0.id == id })
            #expect(item.category == OCConnectionCategory.design.rawValue)
            #expect(item.visible(in: .design))
            #expect(!item.visible(in: .developer))
            #expect(item.visible(in: .plugins))
            #expect(item.visible(in: .all))
        }
        let artifacts = try #require(OCPlugin.catalog.first { $0.id == "unbound.artifacts" })
        #expect(artifacts.category == nil)
        #expect(!artifacts.visible(in: .design))
        #expect(artifacts.visible(in: .plugins))
        #expect(artifacts.visible(in: .all))
    }

    @Test func commandsAreCopyableWithoutInstructions() {
        let guides = OCPluginGuide.all.values.filter { $0.exampleKind == .command }
        #expect(!guides.isEmpty)
        for guide in guides {
            #expect(guide.example.hasPrefix("/"))
            #expect(!guide.example.contains("\n"))
        }
    }
}

@Test func builtInsHaveDistinctGuidesAndCustomPluginsKeepTheirIdentity() throws {
    let guides = OCServerComponent.Guide.catalog
    #expect(guides.count == 118)
    #expect(Set(guides.values.map(\.title)).count == guides.count)
    #expect(Set(guides.values.map(\.summary)).count == guides.count)
    #expect(guides.allSatisfy { key, value in
        key.hasPrefix("opencode.") && !value.title.isEmpty && !value.summary.isEmpty
    })
    let native = OCServerComponent(["id": "opencode.provider.nvidia", "source": ["type": "builtin"],
                                    "state": ["status": "active"]])
    #expect(native.provider == "nvidia" && native.matches("NVIDIA"))
    let custom = OCServerComponent(["id": "opencode.provider.nvidia", "source": ["type": "local", "path": "/private/server"],
                                    "state": ["status": "failed", "error": "Private path"]])
    #expect(!custom.builtIn && custom.provider == nil && custom.failed)
    #expect(!custom.matches("private"))
    #expect(custom.guide.summary != native.guide.summary)
    let role = OCServerComponent(["id": "unbound-role-selector", "source": ["type": "local"]])
    #expect(role.matches("coordinator worker"))
}

/// A plugin the app doesn't ship gets its name, description and skills from the server.
@Test func aPluginOutsideTheListIsDescribedByWhatTheServerSays() throws {
    func skill(_ id: String, _ name: String, _ description: String, _ path: String) throws -> OCConnectionSkill {
        try OCConnectionSkill(["id": .string(id), "name": .string(name), "description": .string(description), "path": .string(path)])
    }
    func plugin(_ id: String, _ source: OCValue) -> OCServerComponent {
        OCServerComponent(["id": .string(id), "source": source, "state": ["status": "active"]])
    }
    let target = "file:/srv/plugins/garden.tgz"
    let folder = "/home/x/.cache/opencode/npm/" + target + "/17/node_modules/garden"
    let own = try skill("garden-layout", "Garden Layout", "Garden Layout: plan beds and paths.", folder + "/index.mjs")
    let other = try skill("soil-check", "soil-check", "Read a soil report.", folder + "/skills/soil/SKILL.md")
    let stranger = try skill("pdf", "PDF", "Read a PDF.", "/srv/plugins/garden-other/SKILL.md")

    let packaged = plugin("garden-layout", ["type": "package", "target": .string(target), "version": "1.2.0"])
    let added = packaged.skills(in: [own, other, stranger])
    #expect(added.map(\.id) == ["garden-layout", "soil-check"])
    #expect(packaged.title(adding: added) == "Garden Layout")
    #expect(packaged.summary(adding: added) == "Plan beds and paths.")
    #expect(packaged.status == "Installed" && packaged.active && packaged.version == "1.2.0")
    #expect(packaged.matches("soil", skills: [own, other]) && !packaged.matches("pdf", skills: [stranger]))

    let local = plugin("my_mcp-tools", ["type": "local", "path": "/srv/plugins/garden"])
    #expect(local.skills(in: [own, stranger]).isEmpty)
    #expect(local.title(adding: []) == "My MCP Tools")
    #expect(local.shownPackage == nil)
    #expect(plugin("@author/seed-tools", ["type": "package", "target": "@author/seed-tools@1.0.0"]).title(adding: []) == "Seed Tools")
    #expect(plugin("/srv/private/tools", ["type": "local"]).title(adding: []) == "Server plugin")

    let secret = plugin("a", ["type": "package", "target": "git+https://me:key@example.com/a.git"])
    #expect(secret.shownPackage == nil && !secret.matches("key"))
    #expect(plugin("a", ["type": "package", "target": "https://me:k[ey@exa mple.com:x/a.git"]).shownPackage == nil)

    // Both names are paths, so neither is shown, and only the folder tells them apart.
    let first = plugin("/srv/one", ["type": "local", "path": "/srv/one"])
    #expect(!first.isSame(as: plugin("/srv/two", ["type": "local", "path": "/srv/two"])))
    #expect(first.isSame(as: plugin("/srv/one", ["type": "local", "path": "/srv/one"])))
}

@Test func settingsNameTheirOwnPluginsAndFiles() {
    let own: OCValue = "file:/Users/me/Library/Application%20Support/Unbound/unbound-opencode-fallback-0.2.7.tgz"
    #expect(OCSettingSummary.title(own) == "Unbound Fallback")
    #expect(OCSettingSummary.note(own) == "Comes with Unbound")
    #expect(OCSettingSummary.title(["package": own]) == "Unbound Fallback")
    #expect(OCSettingSummary.title("file:/opt/plugins/my%20tools.mjs") == "my tools.mjs")
    #expect(OCSettingSummary.title("opencode-notes@1.0.0") == "opencode-notes@1.0.0")
}

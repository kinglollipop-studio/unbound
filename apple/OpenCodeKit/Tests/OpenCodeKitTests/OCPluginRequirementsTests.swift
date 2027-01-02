import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Plugin setup facts shown before Install")
struct OCPluginRequirementsTests {
    private func requirements(_ id: String) throws -> OCPluginRequirements {
        try #require(OCPlugin.catalog.first { $0.id == id }?.requirements, "Missing requirements for \(id)")
    }

    @Test func everyCatalogEntryHasSetupFacts() throws {
        let catalog = OCPlugin.catalog
        #expect(!catalog.isEmpty)
        #expect(Set(OCPluginRequirements.all.keys) == Set(catalog.map(\.id)))
        for item in catalog {
            let facts = try requirements(item.id)
            #expect(!facts.runsOn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        let outside = OCPlugin(id: "outside.catalog", title: "Outside", summary: "", source: "", version: "1",
                               target: "outside@1", pin: "1", publisher: "", notice: "",
                               logo: nil, bundleSHA256: nil)
        #expect(outside.requirements == nil)
    }

    @Test func builtInPluginsListTheirSetupFacts() throws {
        let artifacts = try requirements("unbound.artifacts")
        #expect(artifacts.cost == "No extra fee. Making one uses your AI plan as usual.")
        #expect(artifacts.account == nil && artifacts.key == nil)

        let coordinator = try requirements("unbound.coordinator")
        #expect(coordinator.cost == "No extra fee. Each worker uses your AI plan too, so big jobs use more of it.")

        let proactive = try requirements("unbound.proactive")
        #expect(proactive.account == "Optional: your mail, calendar or messages, if you connect them.")
        #expect(proactive.cost == "No extra fee. Its checks use your AI plan, and what it reads goes to the AI you chose. Connected services may bill on their own.")

        let fallback = try requirements("unbound.fallback")
        #expect(fallback.cost == "The backup AI may charge for what it does. It gets the same conversation as the first one.")

        let limits = try requirements("unbound.limits")
        #expect(limits.account == "An AI account you’re already signed in to.")
        #expect(limits.cost == "No fee. It only shows your usage and never buys credits.")
        #expect(limits.key == nil)

        let chrome = try requirements("unbound.chrome")
        #expect(chrome.cost == "No extra fee. Your AI plan and the websites you use have their own costs.")
        #expect(chrome.account == nil && chrome.key == nil)
        #expect(chrome.runsOn == "Your OpenCode server, plus Chrome on a Mac you connect.")

        let nanolize = try requirements("unbound.nanolize")
        #expect(nanolize.runsOn == "Your OpenCode server")
    }

    @Test func figmaUsesSignInRatherThanAnAPIKey() throws {
        let figma = try requirements("opencode.figma")
        #expect(figma.account?.contains("Sign in to Figma after installing") == true)
        #expect(figma.key?.contains("not an API key") == true)
        #expect(figma.cost?.contains("plan and seat") == true)
    }

    @Test func paidPluginsNameTheirAccountKeyAndCost() throws {
        let cloudflare = try requirements("opencode.cloudflare-artifacts")
        #expect(cloudflare.account?.contains("Cloudflare account") == true)
        #expect(cloudflare.key?.contains("API token") == true)
        #expect(cloudflare.cost?.contains("billable") == true)

        let vercel = try requirements("opencode.vercel-artifacts")
        #expect(vercel.account?.contains("Vercel account") == true)
        #expect(vercel.key?.contains("access token") == true)
        #expect(vercel.cost?.contains("Vercel charges") == true)

        let s3 = try requirements("opencode.s3-artifacts")
        #expect(s3.key?.contains("Credentials") == true)
        #expect(s3.cost?.contains("Storage provider charges") == true)
    }

    @Test func renderPluginsSeparateToolFeesFromOtherCosts() throws {
        for id in ["unbound.openfilm", "unbound.bloodshot", "unbound.bloodmotion"] {
            let facts = try requirements(id)
            #expect(facts.account == "No account needed.")
            #expect(facts.key == nil)
            #expect(facts.cost == "No fee for making films. Paid voices, footage or AI video stay off unless you turn them on.")
        }
        let limits = try requirements("unbound.limits")
        #expect(limits.account == "An AI account you’re already signed in to.")
        #expect(limits.key == nil)
        #expect(limits.cost == "No fee. It only shows your usage and never buys credits.")
    }

    @Test func delegatedAndRememberingPluginsNameTheirModelUse() throws {
        #expect(try requirements("ensemble").cost == "Each teammate uses your AI plan or API credit.")
        #expect(try requirements("oh-my-opencode-slim").cost == "Its helper agents use your AI plan or API credit too.")
        #expect(try requirements("opencode-mem").cost == "Saving memories can use your AI plan. It also downloads a model to your server.")
        #expect(try requirements("opencode-magic-context").cost == "It makes extra AI requests and keeps notes on your server.")
    }

    @Test func unknownAccountKeyAndCostMakeNoClaims() throws {
        for id in ["srobroek.eli5", "tartinerlabs.quality", "unbound.onscreen", "unbound.nanolize"] {
            let facts = try requirements(id)
            #expect(facts.runsOn.hasPrefix("Your OpenCode server"))
            #expect(facts.account == nil)
            #expect(facts.key == nil)
            #expect(facts.cost == nil)
        }
    }

    @Test func optionalUseRequirementsAreMarkedOptional() throws {
        let proactive = try requirements("unbound.proactive")
        #expect(proactive.account == "Optional: your mail, calendar or messages, if you connect them.")
        for id in ["tartinerlabs.design", "tartinerlabs.workflow"] {
            let facts = try requirements(id)
            #expect(facts.account?.hasPrefix("Optional:") == true, "Optional use must not read as required to install for \(id)")
        }
    }

    @Test @MainActor func requirementsHeadingMatchesWhetherInstallIsOffered() {
        #expect(OCPluginDetail.requirementsHeading(status: .available, canOffer: true) == "Before you install")
        #expect(OCPluginDetail.requirementsHeading(status: .available, canOffer: false) == "Requirements")
        #expect(OCPluginDetail.requirementsHeading(status: .installed, canOffer: true) == "Requirements")
        #expect(OCPluginDetail.requirementsHeading(status: .other, canOffer: false) == "Requirements")
        #expect(OCPluginDetail.requirementsHeading(status: nil, canOffer: true) == "Requirements")
    }
}

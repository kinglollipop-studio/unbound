import Foundation
import Testing
@testable import OpenCodeKit

@Test func rootSettingsSearchMatchesAllWordsAcrossLocalAliases() {
    #expect(OCSettingsSearch.matches("  CODE   monospace ", ["Appearance & Code", "Monospace"]))
    #expect(OCSettingsSearch.matches("appearance", ["Appearance & Code"]))
    #expect(!OCSettingsSearch.matches("code microphone", ["Appearance & Code", "Monospace"]))
    #expect(OCSettingsSearch.matches("  ", ["Appearance & Code"]))
}

@Test func optionalCoordinatorInstructionsSearchOpensTheSectionNotAnUnavailableRow() {
    for query in ["built-in coordinator", "built-in worker", "base prompt"] {
        let hits = OCSettingsSearch.hits(query, usage: false).filter { $0.page == .instructions }
        #expect(hits.map(\.title) == ["Built-in instructions"], "\(query)")
    }
    #expect(OCSettingsSearch.hits("AGENTS.md", usage: false).contains {
        $0.page == .instructions && $0.title == "All projects"
    })
}

@Test func callSoundsAndHapticsAreFoundUnderVoice() {
    for query in ["call feedback", "call sounds", "haptics"] {
        #expect(OCSettingsSearch.hits(query, usage: true).contains {
            $0.page == .voice && $0.title == "Call feedback"
        }, "\(query)")
    }
}

@Test func advancedSearchCanOpenANewQueryOnTheSamePage() {
    #expect(OCSettingsSearch.changesPage(.advanced, from: .advanced, query: "worktree", openQuery: "tool_output"))
    #expect(!OCSettingsSearch.changesPage(.advanced, from: .advanced, query: "worktree", openQuery: "worktree"))
    #expect(OCSettingsSearch.changesPage(.advanced, from: .advanced, query: "", openQuery: "worktree"))
    #expect(!OCSettingsSearch.changesPage(.server, from: .server, query: "worktree", openQuery: "tool_output"))
}

@Test func rootSettingsSearchUsesTheBundledNativeSchema() async throws {
    let index = try #require(await OCSettingIndex.bundledSearchIndex.value)
    for key in ["skills", "skill sources", "worktree", "permissions", "mcp", "username", "display name"] {
        #expect(index.containsMatch(for: key))
    }
    #expect(!index.containsMatch(for: "fixture-no-such-setting"))
    #expect(!index.containsMatch(for: "   "))
}

@Test func nativeSettingsIndexSearchesReferencedFieldDescriptions() {
    let schema = OCSettingsSchema(root: [
        "properties": ["fixture": ["$ref": "#/$defs/settings"]],
        "$defs": ["settings": ["properties": ["child": ["description": "Review gate"]]]],
    ])
    let index = OCSettingIndex.SearchIndex(schema)
    #expect(index.keys(matching: "child review gate") == ["fixture"])
    #expect(index.keys(matching: " ") == ["fixture"])
}

@Test func settingsAreFoundByTheirOwnNamesAndOrdinaryWords() throws {
    func pages(_ query: String) -> Set<OCSettingsPage> { Set(OCSettingsSearch.hits(query, usage: true).map(\.page)) }
    for (query, page) in [("dark", OCSettingsPage.appearance), ("credits", .usage), ("version", .server), ("privacy", .permissions),
                          ("delete", .permissions), ("quiet hours", .proactive), ("fallback", .models), ("undo", .advanced),
                          ("github", .connections), ("slash", .instructions)] {
        #expect(pages(query).contains(page), "\(query)")
    }
    #expect(OCSettingsSearch.hits("credits", usage: false).map(\.page) == [.usage])
    #expect(OCSettingsSearch.hits("  ", usage: true).isEmpty)
    let time = try #require(OCSettingsSearch.hits("time brief", usage: true).first)
    #expect(time.place == "Proactive, Morning brief")
    #expect(OCSettingsSearch.hits("plans and limits", usage: true).first?.place == "Plans and limits")
    let ids = OCSettingsSearch.all().map(\.id)
    #expect(Set(ids).count == ids.count)
}

@Test func oldFileSettingsOpenTheExactServerAdvancedControl() {
    for (query, anchor) in [
        ("chats and files", nil), ("earlier versions of artifacts", OCSettingIndex.artifactHistoryKey),
        ("long output", "tool_output"), ("undo", "snapshots"), ("tidy files after changes", "formatter"),
        ("large pictures", "media"), ("separate copies", "worktree")
    ] {
        #expect(OCSettingsSearch.hits(query, usage: false).contains { $0.page == .advanced && $0.anchor == anchor }, "\(query)")
    }
}

@MainActor @Test func projectSearchDistinguishesProjectOptionsAndChatChoices() {
    let keys: Set<String> = ["snapshots", "formatter", "default_agent", "update", "$schema"]
    func hits(_ query: String, task: Bool = false) -> [OCSettingsHit] {
        OCSettingsSearch.projectHits(query, name: "Orchard", task: task, nativeKeys: keys)
    }
    #expect(hits("undo").contains {
        $0.page == .project(.configuration) && $0.anchor == "snapshots" && $0.place == "Orchard, Advanced"
    })
    #expect(hits("agent for new chats").first?.anchor == "channel.settings.coordinator.agent")
    #expect(hits("model for this chat", task: true).first?.anchor == "channel.settings.model")
    #expect(hits("undo", task: true).isEmpty)
    #expect(hits("server updates").isEmpty)
    #expect(!OCProjectRoute.usage.keywords.contains("How full this chat is"))
    #expect(OCProjectRoute.context.keywords.contains("How full this chat is"))
}

@Test func serverModelSearchTargetsTheEffectiveDefaultCoordinatorRows() {
    for (query, anchor) in [("default model", "models.settings.default"), ("default agent", "models.settings.agent"),
                            ("fallback", "models.settings.fallback")] {
        #expect(OCSettingsSearch.hits(query, usage: true).contains { $0.page == .models && $0.anchor == anchor })
    }
}

@MainActor @Test func agentSearchShowsTheChosenNameAndFindsTheOriginalID() throws {
    let designer = try #require(OCModelAgent(native: ["id": "design_worker", "name": "my Design Desk", "mode": "subagent"]))
    let reviewer = try #require(OCModelAgent(native: ["id": "code-review", "mode": "subagent"]))
    let catalog = OCModelCatalog(models: [], agents: [designer, reviewer], nativeDefault: nil)
    let mainHit = try #require(OCSettingsSearch.hits("my design desk", usage: true, catalog: catalog).first)
    #expect(mainHit.title == "my Design Desk")
    #expect(mainHit.anchor == "models.settings.agent.design_worker")
    #expect(OCSettingsSearch.hits("design_worker", usage: true, catalog: catalog) == [mainHit])

    let localHit = try #require(OCSettingsSearch.projectHits(
        "code review", name: "Orchard", task: false, nativeKeys: [], catalog: catalog
    ).first)
    #expect(localHit.title == "Code review")
    #expect(localHit.anchor == "channel.settings.model.code-review")
    #expect(localHit.place == "Orchard, Workers")
}

@Test func oldSettingNamesGoStraightToTheirMovedControls() {
    let moves = [
        ("greeting", OCSettingsPage.general, "Your name", "settings.ownerName"),
        ("appearance default tab", .general, "Open Unbound to", "settings.defaultTab"),
        ("theme", .appearance, "Color mode", "settings.appearance"),
        ("classic", .appearance, "App style", "settings.appStyle"),
        ("text size", .appearance, "Code size", "settings.codeSize"),
        ("code monospace", .appearance, "Font", "settings.codeFont"),
        ("diff signs", .appearance, "Show + and − in changes", "settings.codeDiffSigns"),
        ("alerts at 95% and 100%", .usage, "Usage alerts", "usage.alerts"),
    ]
    for (query, page, title, anchor) in moves {
        #expect(OCSettingsSearch.hits(query, usage: true).contains {
            $0.page == page && $0.title == title && $0.anchor == anchor
        }, "\(query)")
    }
    #expect(OCSettingsSearch.hits("security find my", usage: false).first?.page == .lostDevice)
    #expect(OCSettingsSearch.hits("usage alerts", usage: false).allSatisfy { $0.anchor == nil })
    #expect(OCSettingsSearch.hits("when a plan runs out", usage: true, planLimit: true).first?.anchor == "models.fallback.planLimit")
    #expect(OCSettingsSearch.hits("when a plan runs out", usage: false, planLimit: true).first?.page == .models)
    #expect(OCSettingsSearch.hits("when a plan runs out", usage: true).isEmpty)
}

@Test func planLimitStaysInlineOnlyWhenNoPlansPageShowsIt() {
    #expect(OCModelSettings.showsPlanLimitInline(hasLimits: false, hasSharedLimits: false, offersPlanLimit: true))
    #expect(!OCModelSettings.showsPlanLimitInline(hasLimits: true, hasSharedLimits: false, offersPlanLimit: true))
    #expect(!OCModelSettings.showsPlanLimitInline(hasLimits: false, hasSharedLimits: true, offersPlanLimit: true))
    #expect(!OCModelSettings.showsPlanLimitInline(hasLimits: false, hasSharedLimits: false, offersPlanLimit: false))
}

@Test func quietHourExceptionsAreFoundInProactiveSettings() {
    for query in ["quiet hours questions", "allow approval requests", "quiet hours approvals"] {
        let hits = OCSettingsSearch.hits(query, usage: true)
        #expect(hits.contains { $0.page == .proactive && $0.place == "Proactive, Quiet hours" }, "\(query)")
    }
    #expect(OCSettingsSearch.hits("approvals", usage: true).contains { $0.page == .proactive && $0.title == "Quiet hours" })
    #expect(OCSettingsSearch.hits("notifications", usage: true).contains { $0.page == .proactive && $0.title == "Quiet hours" })
    #expect(OCSettingsSearch.hits("quiet hours approvals", usage: true).contains {
        $0.page == .proactive && $0.title == "Approval requests" && $0.place == "Proactive, Quiet hours"
    })
}

@Test func voiceControlsAreFoundOnTheVoicePage() {
    for title in ["Talking speed", "Reply timing", "Style"] {
        #expect(OCSettingsSearch.hits(title, usage: false).contains {
            $0.title == title && $0.page == .voice && $0.place == "Voice, Live calls"
        })
    }
    let widgetHits = OCSettingsSearch.hits("Start voice in", usage: false)
    #if os(iOS)
    if OCCompanionFeatures.included {
        #expect(widgetHits.map(\.place) == ["Voice, Widgets"])
    } else {
        #expect(widgetHits.isEmpty)
    }
    #else
    #expect(widgetHits.map(\.place) == ["Voice, Widgets"])
    #endif
}

@Test func voiceSettingsStayVisibleAndSearchable() {
    #expect(OCSettingsSearch.all().contains { $0.page == .voice })
    #expect(OCSettingsSearch.all().contains { $0.page == .permissions })
    for query in ["Live calls", "Talking speed", "Reply timing", "Style", "Call feedback"] {
        #expect(OCSettingsSearch.hits(query, usage: false).contains { $0.page == .voice }, "\(query)")
    }
    #expect(OCSettingsSearch.hits("worktree", usage: false).contains { $0.page == .advanced })

    #if os(macOS)
    func findsMicrophone(_ query: String) -> Bool {
        OCSettingsSearch.hits(query, usage: false).contains {
            $0.page == .permissions && $0.title == "Microphone"
        }
    }
    #expect(findsMicrophone("dictation"))
    #expect(findsMicrophone("calls"))
    #endif
}

@Test func nativeSettingsIncludeTheRealtimeModelControl() throws {
    let schema = try #require(OCSettingsSchema.bundled)
    let index = OCSettingIndex.SearchIndex(schema)
    #expect(index.keys(matching: "realtime").contains("providers"))
    #expect(index.keys(matching: "model providers").contains("providers"))
}

@Test func unavailableAlertsSearchOffersOnePlainSentenceInsteadOfEnrollmentRows() {
    #if os(iOS)
    let sentence = OCAlertSetupCopy.serverUnavailable
    for query in ["On this device", "Send me", "push alerts", "notifications"] {
        let hits = OCSettingsSearch.hits(query, usage: false, alerts: .unavailable(.server))
            .filter { $0.page == .notifications }
        #expect(hits.map(\.title) == [sentence], "\(query)")
        #expect(hits.allSatisfy { $0.anchor == nil })
    }
    let working = OCSettingsSearch.hits("On this device", usage: false, alerts: .available)
        .filter { $0.page == .notifications }
    #expect(working.contains { $0.anchor == "notifications.switch" })
    let checking = OCSettingsSearch.hits("Send me", usage: false, alerts: .checking)
        .filter { $0.page == .notifications }
    #expect(checking.contains { $0.anchor == "notifications.delivery" })
    #endif
}

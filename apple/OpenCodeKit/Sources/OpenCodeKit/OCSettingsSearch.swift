import Foundation

/// One setting that search finds by its own name, and the page that holds it.
struct OCSettingsHit: Identifiable, Equatable, Sendable {
    let title: String
    /// Where it is, as the person reads it on the way there.
    let place: String
    let page: OCSettingsPage
    /// The row to reveal when this result opens its page.
    let anchor: String?
    /// Other words people use for it.
    var terms: [String] = []
    private let key: String?

    var id: String { place + "/" + (key ?? title) }

    init(_ title: String, _ page: OCSettingsPage, under heading: String? = nil, _ terms: [String] = [],
         anchor: String? = nil, scope: String? = nil, key: String? = nil) {
        self.title = title
        self.page = page
        self.terms = terms
        self.anchor = anchor
        self.key = key
        place = [scope ?? page.title, heading].compactMap { $0 }.joined(separator: ", ")
    }
}

enum OCSettingsSearch {
    static func changesPage(_ page: OCSettingsPage, from open: OCSettingsPage, query: String, openQuery: String) -> Bool {
        page != open || (page == .advanced && query != openQuery)
    }

    static func matches(_ query: String, _ terms: [String]) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            terms.contains { $0.localizedStandardContains(word) }
        }
    }

    static func hits(_ query: String, usage: Bool, planLimit: Bool = false, catalog: OCModelCatalog? = nil,
                     alerts: OCAlertDelivery = .available) -> [OCSettingsHit] {
        guard !query.allSatisfy(\.isWhitespace) else { return [] }
        var rows = all(alerts: alerts).filter { usage || $0.page != .usage || $0.anchor == nil }
        let agents: [(String, String, String?)] = catalog?.settingsAgents().map { ($0.id, $0.displayTitle, $0.purpose) }
            ?? (["build", "plan"] + OCModelCatalog.builtInWorkerIDs).map { ($0, OCModelAgent.displayTitle(for: $0), nil) }
        rows += agents.map { id, title, purpose in
            .init(title, .models, under: String(localized: "Agent models"),
                  [id, "Role", "Subagent"] + [purpose].compactMap { $0 },
                  anchor: "models.settings.agent." + id, key: id)
        }
        if planLimit {
            rows.append(.init(String(localized: "When a plan runs out"), usage ? .usage : .models,
                              ["Credits", "Limit", "Pause"], anchor: usage ? "models.fallback.planLimit" : nil))
        }
        return rows.filter { matches(query, [$0.title, $0.place] + $0.terms) }
    }

    static func all(alerts: OCAlertDelivery = .available) -> [OCSettingsHit] {
        models + voice + proactive + instructions + permissions + connections + files + device + notificationHits(alerts) + server
    }

    /// Enrollment rows only when this build and server can deliver; otherwise
    /// search offers the same one plain sentence as the Notifications page.
    private static func notificationHits(_ alerts: OCAlertDelivery) -> [OCSettingsHit] {
        #if os(iOS)
        switch alerts {
        case .available, .checking:
            return [
                .init(String(localized: "On this device"), .notifications, ["Push", "Alerts"], anchor: "notifications.switch"),
                .init(String(localized: "Send me"), .notifications, ["Push", "Alerts", "Only what needs me"],
                      anchor: "notifications.delivery")
            ]
        case .unavailable(let reason):
            return [
                .init(OCAlertSetupCopy.unavailableSentence(reason), .notifications,
                      ["Push", "Alerts", "Background alerts", "Notifications", "On this device", "Send me"])
            ]
        }
        #else
        return []
        #endif
    }

    @MainActor static func projectHits(_ query: String, name: String, task: Bool, nativeKeys: Set<String>,
                                       catalog: OCModelCatalog? = nil) -> [OCSettingsHit] {
        guard !query.allSatisfy(\.isWhitespace) else { return [] }
        func row(_ title: String, _ route: OCProjectRoute, _ heading: String, _ terms: [String], _ anchor: String? = nil) -> OCSettingsHit {
            .init(title, .project(route), under: heading, terms, anchor: anchor, scope: name)
        }
        var rows = [
            row("Model and agent for this chat", .channel, "General", ["Model for this chat", "Reasoning"], "channel.settings.model"),
            row("Files", .channel, "Files & repositories", ["Browse files"], "channel.settings.files"),
        ]
        if !task {
            let coordinator = catalog?.defaultAgent
            let workers = catalog?.projectWorkers(excluding: coordinator?.id).map { ($0.id, $0.displayTitle) }
                ?? OCModelCatalog.builtInWorkerIDs.map { ($0, OCModelAgent.displayTitle(for: $0)) }
            let agentTerms = coordinator.map { [$0.id, $0.displayTitle] } ?? []
            rows += [
                row("Agent", .channel, "Coordinator", ["Default agent", "Agent for new chats"] + agentTerms, "channel.settings.coordinator.agent"),
                row("Model", .channel, "Coordinator", ["Default model", "Project model"], "channel.settings.coordinator.model"),
                row("Google Drive folder", .channel, "Files & repositories", ["Drive"], "channel.settings.drive"),
            ]
            rows += workers.map { id, title in
                .init(title, .project(.channel), under: String(localized: "Workers"), [id, "Model"],
                      anchor: "channel.settings.model." + id, scope: name, key: id)
            }
            rows += (catalog?.settingsAgents(excluding: coordinator?.id, omittingWorkers: true) ?? []).map { agent in
                .init(agent.displayTitle, .project(.models), under: String(localized: "Additional agents"), [agent.id, "Model"],
                      anchor: "models.settings.agent." + agent.id, scope: name, key: agent.id)
            }
            let keys = OCSettingOptions.offered(project: true, all: nativeKeys)
            rows += OCSettingOptions.advancedKeys(keys.intersection(nativeKeys)).map { key in
                row(OCSettingIndex.label(key).1, .configuration, "Advanced", OCSettingIndex.aliases(key) + [key], key)
            }
        }
        return rows.filter { matches(query, [$0.title, $0.place] + $0.terms) }
    }

    private static func file(_ key: String, _ page: OCSettingsPage, under heading: String? = nil, _ terms: [String] = []) -> OCSettingsHit {
        .init(OCSettingIndex.label(key).1, page, under: heading, terms)
    }

    private static let models: [OCSettingsHit] = {
        let chats = String(localized: "Default coordinator"), agents = String(localized: "Agent models")
        return [
            .init(String(localized: "Plans and limits"), .usage, ["Usage", "Credits", "Allowance", "Subscriptions", "Week"]),
            .init(String(localized: "Usage alerts"), .usage, ["Alerts at 95% and 100%", "Limit"], anchor: "usage.alerts"),
            .init(String(localized: "Model"), .models, under: chats, ["Default model", "Reasoning", "Effort", "New chats"], anchor: "models.settings.default"),
            .init(String(localized: "Backup model"), .models, under: chats, ["Fallback", "New chats"], anchor: "models.settings.fallback"),
            .init(String(localized: "Agent"), .models, under: chats, ["Default agent", "Role", "New chats"], anchor: "models.settings.agent"),
            .init(String(localized: "Small jobs"), .models, under: agents, ["Background work", "Titles", "Summaries"]),
            .init(String(localized: "Context window"), .models, ["Memory", "Tokens"]),
            .init(String(localized: "Pictures and videos"), .models, ["Image generation", "Video generation", "Photos", "Film", "Grok Imagine"])
        ]
    }()

    private static let voice: [OCSettingsHit] = {
        let calls = String(localized: "Live calls")
        var rows: [OCSettingsHit] = [
            .init(String(localized: "Talking speed"), .voice, under: calls),
            .init(String(localized: "Reply timing"), .voice, under: calls),
            .init(String(localized: "Style"), .voice, under: calls),
            .init(String(localized: "Call feedback"), .voice, under: calls, ["Call sounds", "Haptics"],
                  anchor: "settings.voice.feedback")
        ]
        if OCVoiceOption.showsWidgetDestination {
            rows.append(.init(String(localized: "Start voice in"), .voice, under: String(localized: "Widgets"),
                              ["Starting", "Everything", "Last used for voice"]))
        }
        return rows
    }()

    private static let proactive: [OCSettingsHit] = {
        let brief = String(localized: "Morning brief"), checks = String(localized: "Check-ins")
        let quiet = String(localized: "Quiet hours"), chats = String(localized: "On this device")
        return [
            .init(String(localized: "Model"), .proactive),
            .init(String(localized: "Backup model"), .proactive, ["Fallback"]),
            .init(brief, .proactive, ["Daily brief", "News"]),
            .init(String(localized: "Time"), .proactive, under: brief),
            .init(checks, .proactive),
            .init(String(localized: "Times"), .proactive, under: checks),
            .init(String(localized: "Suggestions for new texts"), .proactive, ["New texts", "iMessage", "Messages"]),
            .init(String(localized: "Flag stuck work"), .proactive, ["Stuck work", "Forgotten", "Failed", "Quiet tasks"]),
            .init(quiet, .proactive, ["Night", "Do not disturb", "Approvals", "Notifications", "Alerts"]),
            .init(String(localized: "Questions"), .proactive, under: quiet, ["Allow questions"]),
            .init(String(localized: "Approval requests"), .proactive, under: quiet, ["Allow approval requests", "Approvals", "Permissions"]),
            .init(String(localized: "Suggest next steps"), .proactive, under: chats, ["In chats", "Follow-up suggestions"]),
            .init(String(localized: "Suggest more often"), .proactive, under: chats, ["In chats", "More proactive"])
        ]
    }()

    private static let instructions: [OCSettingsHit] = [
        .init(String(localized: "All projects"), .instructions, ["Every project", "Edit for every project", "AGENTS.md", "Rules", "Guidance"]),
        .init(String(localized: "Slash commands"), .instructions, ["Your own commands"]),
        .init(String(localized: "Additional instruction files"), .instructions, ["More files to read first", "Sources"]),
        .init(String(localized: "Built-in instructions"), .instructions,
              ["Every chat", "Base prompt", "Coordinator", "System prompt", "Tasks", "Worker"])
    ]

    private static var permissions: [OCSettingsHit] {
        let rows: [OCSettingsHit] = [
            .init(String(localized: "Ask first"), .permissions, ["Asks you first", "Ask me first", "Approvals", "Delete"]),
            .init(String(localized: "Always allow"), .permissions, ["Always allowed", "Saved permissions"]),
            .init(String(localized: "Never allow"), .permissions, ["Never allowed", "Block it there too", "Also block there", "Deny"]),
            .init(String(localized: "Add a rule"), .permissions, ["Action", "What"]),
            .init(String(localized: "Chat links"), .permissions, under: String(localized: "Sharing"), ["Privacy", "Links that let others read a chat", "Public"])
        ]
        #if os(macOS)
        let mac = String(localized: "This Mac")
        return rows + [
            .init(String(localized: "Allow Mac access"), .permissions, under: mac, ["Let Unbound use this Mac", "Background", "Privacy"]),
            .init(String(localized: "Contacts"), .permissions, under: mac, ["Privacy"]),
            .init(String(localized: "Messages"), .permissions, under: mac, ["iMessage", "Automation", "Full Disk Access", "Privacy"]),
            .init(String(localized: "Microphone"), .permissions, under: mac, ["Dictation", "Calls", "Privacy"]),
            .init(String(localized: "Screen and other apps"), .permissions, under: mac, ["Screen Recording", "Accessibility", "Computer use", "Privacy"])
        ]
        #else
        return rows
        #endif
    }

    private static let connections: [OCSettingsHit] = {
        let apps = String(localized: "Apps")
        return [
            .init(String(localized: "Models"), .connections, ["Sign in", "Providers", "Accounts", "API key", "ChatGPT", "Claude", "Google"]),
            .init("GitHub", .connections, under: apps, ["Repositories", "Code"]),
            .init("Chrome", .connections, under: apps, ["Browser", "Tabs", "Chrome Bridge"]),
            .init(OCSettingIndex.label("websearch").1, .connections, under: apps, ["Internet"]),
            .init(String(localized: "Your skills"), .connections, ["Nanolize"]),
            .init(String(localized: "Add a connection or skill"), .connections, ["MCP", "Plugins", "Integrations", "Connectors"])
        ]
    }()

    private static let files: [OCSettingsHit] = {
        let chats = String(localized: "Chats"), documents = String(localized: "Files"), code = String(localized: "Code")
        func control(_ key: String, _ heading: String, _ terms: [String] = []) -> OCSettingsHit {
            .init(OCSettingIndex.label(key).1, .advanced, under: heading, OCSettingIndex.aliases(key) + terms, anchor: key)
        }
        return [
            .init(String(localized: "Chats and files"), .advanced),
            control("compaction", chats, ["Compaction", "Context"]),
            control("warming", chats, ["Cache", "Speed"]),
            control("tool_output", chats, ["Tools"]),
            control("media", chats, ["Images", "Photos"]),
            control("snapshots", documents, ["Snapshots", "Revert"]),
            control(OCSettingIndex.artifactHistoryKey, documents, ["Revisions", "History"]),
            control("formatter", code, ["Formatter"]),
            control("lsp", code, ["LSP", "Language server"]),
            control("watcher", code, ["Watcher", "Ignore"]),
            control("worktree", code, ["Worktrees", "Git"])
        ]
    }()

    private static let device: [OCSettingsHit] = {
        let code = String(localized: "Code")
        var rows: [OCSettingsHit] = [
            .init(String(localized: "Your name"), .general, ["Greeting", "Initials"], anchor: "settings.ownerName"),
            .init(String(localized: "Open Unbound to"), .general, ["Appearance", "Default tab", "Start"],
                  anchor: "settings.defaultTab"),
            .init(String(localized: "Color mode"), .appearance, ["Theme", "System", "Light", "Dark", "Mode"],
                  anchor: "settings.appearance"),
            .init(String(localized: "App style"), .appearance,
                  ["Classic", "Colors", "Look"] + (OCBuildProfile.current.customTheme.map { [$0.title] } ?? []),
                  anchor: "settings.appStyle"),
            .init(String(localized: "Code size"), .appearance, under: code, ["Text size", "Font size"], anchor: "settings.codeSize"),
            .init(String(localized: "Font"), .appearance, under: code, ["Monospace"], anchor: "settings.codeFont"),
            .init(String(localized: "Wrap long lines"), .appearance, under: code, anchor: "settings.codeWrap"),
            .init(String(localized: "Show + and − in changes"), .appearance, under: code, ["Diff signs"],
                  anchor: "settings.codeDiffSigns"),
            .init(String(localized: "Find My"), .lostDevice, ["Security", "Open Find My"], anchor: "lost-device.find-my"),
            .init(String(localized: "Network access"), .lostDevice, ["Security", "Tailscale"], anchor: "lost-device.network"),
            .init(String(localized: "Stop alerts to a device"), .lostDevice, ["Notifications", "Stop alerts", "Refresh devices"], anchor: "lost-device.alerts"),
            .init(String(localized: "How to reset all sign-ins"), .lostDevice, ["Secure all sign-ins"], anchor: "lost-device.sign-ins"),
        ]
        #if os(iOS)
        if OCCompanionFeatures.included {
            rows.append(.init(String(localized: "Share widget details"), .general, under: String(localized: "Home Screen widgets"),
                              ["Launcher", "Needs you", "Activity"], anchor: "settings.homeWidgets.details"))
        }
        #else
        rows.append(.init(String(localized: "Push notifications"), .notifications, ["Alerts", "Send me"],
                          anchor: "notifications.availability"))
        #endif
        return rows
    }()

    private static let server: [OCSettingsHit] = [
        .init(String(localized: "Switch server"), .server, ["Connect", "Disconnect", "Host"]),
        .init(String(localized: "Pair another device"), .server, ["Code", "Phone"]),
        file("timezone", .server, ["Clock"]),
        file("update", .server, ["Version"]),
        .init(String(localized: "Reload server settings"), .server, ["Restart chats", "Reload configuration", "Refresh settings", "Maintenance"]),
        .init(String(localized: "About"), .server, ["Version", "Build", "Unbound", "OpenCode"])
    ]
}

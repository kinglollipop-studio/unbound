import Foundation

/// A destination opened by a `unbound://settings/...` link.
///
/// This is the one place that maps link paths to settings pages and connection
/// destinations. Every route only navigates; nothing here or in its callers
/// connects, disconnects or saves anything.
///
/// Settings pages (`OCSettingsPage`):
///   unbound://settings                     Settings list
///   unbound://settings/general             General
///   unbound://settings/models              Models & agents
///   unbound://settings/voice               Voice
///   unbound://settings/dictation           Dictation
///   unbound://settings/usage               Plans and limits
///   unbound://settings/proactive           Proactive
///   unbound://settings/instructions        Instructions
///   unbound://settings/permissions         Permissions
///   unbound://settings/connections         Connections
///   unbound://settings/appearance          Appearance
///   unbound://settings/notifications       Notifications
///   unbound://settings/lost-device         Lost device
///   unbound://settings/server              Server
///   unbound://settings/setup-checklist     Setup checklist
///   unbound://settings/help                Help
///   unbound://settings/advanced            Advanced
///
/// Project pages (`OCProjectRoute`):
///   unbound://settings/project/<route>     channel, models, goal, schedules,
///                                          usage, context, notifications,
///                                          activity, changes, permissions,
///                                          instructions, coordinator,
///                                          repositories, configuration
///
/// Connections (`OCConnectionsPage` and `OCConnections`):
///   unbound://settings/connections                 Connections overview
///   unbound://settings/connections/all             Directory: all
///   unbound://settings/connections/models          Directory: Models (providers)
///   unbound://settings/connections/plugins         Directory: Plugins
///   unbound://settings/connections/skills          Directory: Skills
///   unbound://settings/connections/design          Directory: Design & media
///   unbound://settings/connections/developer       Directory: Developer
///   unbound://settings/connections/productivity    Directory: Productivity
///   unbound://settings/connections/search          Directory: Search & research
///   unbound://settings/connections/github          GitHub connection page
///   unbound://settings/connections/google-drive    Google Drive page
///   unbound://settings/connections/chrome          Chrome page
///   unbound://settings/connections/x               Named service when available
///   unbound://settings/connections/composio        Named service when available
///   unbound://settings/connections/recap           Named service when available
///   unbound://settings/connections/device-router   Named service when available
///   unbound://settings/connections/provider/<id>   Model provider details (exact ID)
///   unbound://settings/connections/service/<id>    App/service details (exact ID)
///   unbound://settings/connections/server/<name>   MCP/server details
///
/// Any other single `<name>` under `connections/` opens Connections and opens
/// the matching provider, service or server when one exists. Unknown top-level
/// pages and links with unexpected parts are ignored without changing anything.
enum OCSettingsLink: Hashable, Sendable {
    case root
    case page(OCSettingsPage)
    case connection(OCConnectionRoute)

    /// Settings links stay tappable in chat even when their path is unknown, so the
    /// router can ignore them; other non-web links are still cleared.
    static func isSettingsURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "unbound" && url.host?.lowercased() == "settings"
    }

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "unbound",
              components.host?.lowercased() == "settings",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil else { return nil }
        let parts = url.path(percentEncoded: false)
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        guard let first = parts.first else {
            self = .root
            return
        }
        let rest = Array(parts.dropFirst())
        switch first.lowercased() {
        case "project":
            guard rest.count == 1, let route = OCProjectRoute(rawValue: rest[0].lowercased()) else { return nil }
            self = .page(.project(route))
        case "connections":
            if rest.isEmpty {
                self = .page(.connections)
            } else if let route = OCConnectionRoute(parts: rest) {
                self = .connection(route)
            } else {
                return nil
            }
        default:
            guard rest.isEmpty, let page = Self.page(slug: first.lowercased()) else { return nil }
            self = .page(page)
        }
    }

    init?(url string: String) {
        guard let url = URL(string: string) else { return nil }
        self.init(url: url)
    }

    /// The canonical link for this destination, useful for tests and guides.
    var url: URL {
        let suffix: String
        switch self {
        case .root:
            suffix = ""
        case .page(let page):
            suffix = "/" + Self.slug(page)
        case .connection(let route):
            suffix = "/connections" + route.pathSegments.map { "/" + Self.encode($0) }.joined()
        }
        return URL(string: "unbound://settings" + suffix)!
    }

    private static func page(slug: String) -> OCSettingsPage? {
        switch slug {
        case "general": .general
        case "models": .models
        case "voice": .voice
        case "dictation": .dictation
        case "usage": .usage
        case "proactive": .proactive
        case "instructions": .instructions
        case "permissions": .permissions
        case "connections": .connections
        case "appearance": .appearance
        case "notifications": .notifications
        case "lost-device", "lostdevice", "lost_device": .lostDevice
        case "server": .server
        case "setup-checklist", "setupchecklist", "setup_checklist": .setupChecklist
        case "help": .help
        case "advanced": .advanced
        default: nil
        }
    }

    private static func slug(_ page: OCSettingsPage) -> String {
        switch page {
        case .general: "general"
        case .models: "models"
        case .voice: "voice"
        case .dictation: "dictation"
        case .usage: "usage"
        case .proactive: "proactive"
        case .instructions: "instructions"
        case .permissions: "permissions"
        case .connections: "connections"
        case .appearance: "appearance"
        case .notifications: "notifications"
        case .lostDevice: "lost-device"
        case .server: "server"
        case .setupChecklist: "setup-checklist"
        case .help: "help"
        case .advanced: "advanced"
        case .project(let route): "project/" + route.rawValue
        }
    }

    private static func encode(_ segment: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }
}

/// A destination inside Connections. `.named` is the flexible form used by
/// links such as `connections/composio`: it resolves to whichever real
/// provider, service or server has that name, and otherwise stays on the
/// Connections overview.
enum OCConnectionRoute: Hashable, Sendable {
    case category(OCConnectionCategory)
    case provider(String)
    case service(String)
    case server(String)
    case named(String)
    case googleDrive
    case github
    case chrome

    init?(parts: [String]) {
        guard let first = parts.first else { return nil }
        let head = first.lowercased()
        if parts.count == 1 {
            switch head {
            case "all": self = .category(.all)
            case "models", "providers": self = .category(.providers)
            case "plugins": self = .category(.plugins)
            case "skills": self = .category(.skills)
            case "design", "design-media": self = .category(.design)
            case "developer": self = .category(.developer)
            case "productivity": self = .category(.productivity)
            case "search": self = .category(.search)
            case "github": self = .github
            case "google-drive", "googledrive", "drive": self = .googleDrive
            case "chrome": self = .chrome
            default:
                guard !first.isEmpty else { return nil }
                self = .named(first)
            }
            return
        }
        guard parts.count == 2, !parts[1].isEmpty else { return nil }
        switch head {
        case "provider", "providers": self = .provider(parts[1])
        case "service", "services": self = .service(parts[1])
        case "server", "servers", "mcp": self = .server(parts[1])
        default: return nil
        }
    }

    func typedEntry(in entries: [OCProviderEntry]) -> OCProviderEntry? {
        switch self {
        case .provider(let id): entries.first { $0.id == id && $0.isModelAccount }
        case .service(let id): entries.first { $0.id == id && !$0.isModelAccount }
        default: nil
        }
    }

    var pathSegments: [String] {
        switch self {
        case .category(let category): [Self.slug(category)]
        case .provider(let id): ["provider", id]
        case .service(let id): ["service", id]
        case .server(let name): ["server", name]
        case .named(let name): [name]
        case .googleDrive: ["google-drive"]
        case .github: ["github"]
        case .chrome: ["chrome"]
        }
    }

    private static func slug(_ category: OCConnectionCategory) -> String {
        switch category {
        case .all: "all"
        case .providers: "models"
        case .plugins: "plugins"
        case .skills: "skills"
        case .design: "design"
        case .developer: "developer"
        case .productivity: "productivity"
        case .search: "search"
        }
    }
}

/// The settings screen's selected page, compact navigation stack and pending
/// connection destination. Keeping them together lets initial links and later
/// requests land alike in both the compact stack and the split layout.
struct OCSettingsNavigation: Equatable {
    var selection: OCSettingsPage = .models
    var compactPath: [OCSettingsPage] = []
    var connectionRoute: OCConnectionRoute?

    init(link: OCSettingsLink? = nil) {
        if let link { open(link) }
    }

    mutating func select(_ page: OCSettingsPage) {
        selection = page
        connectionRoute = nil
    }

    mutating func open(_ link: OCSettingsLink) {
        switch link {
        case .root:
            selection = .models
            compactPath = []
            connectionRoute = nil
        case .page(let page):
            selection = page
            compactPath = [page]
            connectionRoute = nil
        case .connection(let route):
            selection = .connections
            compactPath = [.connections]
            connectionRoute = route
        }
    }

    /// Keeps the split selection and the compact stack on the same page when
    /// the window changes between the two layouts. A direct connection subroute
    /// already selected stays pending for its page.
    mutating func syncForLayout(showsSplit: Bool) {
        if showsSplit {
            if let page = compactPath.last, page != selection {
                select(page)
            }
        } else {
            compactPath = [selection]
        }
    }
}

import Foundation

/// Where a conversation is working, as far as the names of its tools tell.
enum OCWatchPlace: Equatable, Sendable {
    /// The whole screen of a Mac, with its name when the connection carries one.
    case mac(String?)
    case macChrome
    case serverChrome
}

/// One call to a tool that sees or controls a screen. Any other tool gives nil.
struct OCWatchCall: Equatable, Sendable {
    let place: OCWatchPlace
    let action: String
    /// These calls may provide a tool screenshot, but don't request a live capture.
    let stillOnly: Bool

    var macLiveEligible: Bool {
        guard case .mac = place else { return false }
        return !stillOnly
    }

    var canSupplyScriptScreenshot: Bool {
        switch place {
        case .serverChrome: action == "take_screenshot"
        case .macChrome: action == "screenshot" || action == "execute"
        case .mac: ["look", "see", "image", "act"].contains(action)
        }
    }

    /// Conversations call `server_action`, and scripts call `server.action`.
    init?(_ tool: String, input: OCValue = .null) {
        if let action = Self.action(tool, after: "server-chrome") ?? Self.action(tool, after: "server_chrome") {
            guard action.hasPrefix("browser_"), !Self.unseen.contains(where: action.hasPrefix) else { return nil }
            let onlyReads = action == "browser_snapshot" || (action == "browser_tabs" && input["action"].string == "list")
            self.init(.serverChrome, String(action.dropFirst("browser_".count)), stillOnly: onlyReads)
        } else if let action = Self.action(tool, after: "browse") {
            guard Self.browseActions.contains(action) else { return nil }
            self.init(.macChrome, action, stillOnly: action != "execute")
        } else if tool.hasPrefix("chrome_") {
            guard let (_, action) = Self.split(tool, actions: Self.bridgeActions) else { return nil }
            self.init(.macChrome, action)
        } else if let action = Self.action(tool, after: "mac-studio"), Self.macProgressActions.contains(action) {
            self.init(.mac("Mac Studio"), action, stillOnly: true)
        } else {
            guard let (server, action) = Self.split(tool, actions: Self.macActions) else { return nil }
            let words = server.lowercased().split { "-_".contains($0) }
            let tools = ["noca", "peekaboo", "mcp"], names = ["imac": "iMac", "macbook": "MacBook"]
            guard words.contains("noca") || words.contains("peekaboo")
                    || words.contains(where: ["mac", "imac", "macbook"].contains) else { return nil }
            // What is left names the Mac, as in `noca-macbook`.
            let name = words.filter { !tools.contains(String($0)) }.map { names[String($0)] ?? $0.capitalized }.joined(separator: " ")
            // Listing windows (or a window call with no known on-screen action) doesn't need a feed.
            let stillOnly = action == "windows" || (action == "window" && !Self.macWindowChanges.contains(input["action"].string ?? ""))
            self.init(.mac(name.isEmpty ? nil : name), action, stillOnly: stillOnly)
        }
    }

    private init(_ place: OCWatchPlace, _ action: String, stillOnly: Bool = false) {
        self.place = place
        self.action = action
        self.stillOnly = stillOnly
    }

    /// These read or change what a page stores. Nothing on the screen moves.
    private static let unseen = ["browser_console", "browser_cookie", "browser_localstorage", "browser_sessionstorage",
                                 "browser_network", "browser_route", "browser_get_config", "browser_storage"]
    // Allow listed page actions only, not console, network, settings, script evaluation or recording.
    private static let browseActions = ["execute", "click", "drag", "fill", "hover", "navigate", "press",
                                        "screenshot", "scroll", "select", "snapshot", "type"]
    private static let bridgeActions = ["open", "observe", "click", "fill", "handoff"]
    private static let macWindowChanges = ["close", "minimize", "restore", "maximize", "move", "resize", "set-bounds", "focus"]
    private static let macProgressActions = ["action", "inspect_ui", "select_text", "verify_state"]
    private static let macActions = ["windows", "look", "act", "done", "see", "image", "click", "type", "press", "hotkey",
                                     "scroll", "drag", "swipe", "move", "set_value", "perform_action", "paste", "app",
                                     "window", "menu", "dialog", "dock", "space"]

    private static func action(_ tool: String, after server: String) -> String? {
        guard tool.hasPrefix(server), let mark = tool.dropFirst(server.count).first, "._".contains(mark) else { return nil }
        return String(tool.dropFirst(server.count + 1))
    }

    private static func split(_ tool: String, actions: [String]) -> (server: String, action: String)? {
        guard let action = actions.filter({ tool.hasSuffix("_" + $0) || tool.hasSuffix("." + $0) })
            .max(by: { $0.count < $1.count }) else { return nil }
        return (String(tool.dropLast(action.count + 1)), action)
    }
}

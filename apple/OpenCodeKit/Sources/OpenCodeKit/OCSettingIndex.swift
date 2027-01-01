import Foundation

enum OCSettingIndex {
    static let artifactHistoryKey = "artifact-version-history"

    struct Group {
        let title: String
        let keys: [String]
    }

    struct SearchIndex: Sendable {
        private let entries: [String: [String]]

        init(_ schema: OCSettingsSchema) {
            entries = Dictionary(uniqueKeysWithValues: schema.properties.map { key, field in
                (key, OCSettingIndex.searchTerms(key: key, field: field, definitions: schema.definitions))
            })
        }

        func keys(matching query: String) -> Set<String> {
            let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else { return Set(entries.keys) }
            return Set(entries.lazy.filter { OCSettingIndex.contains(words, in: $0.value) }.map(\.key))
        }

        func containsMatch(for query: String) -> Bool {
            let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
            return !words.isEmpty && entries.values.contains { OCSettingIndex.contains(words, in: $0) }
        }
    }

    /// Build once from the pinned bundled schema, off the UI actor.
    static let bundledSearchIndex = Task.detached(priority: .utility) {
        OCSettingsSchema.bundled.map { SearchIndex($0) }
    }

    static func groups(keys: Set<String>) -> [Group] {
        let ordered = [
            Group(title: "Models & agents", keys: ["model", "default_agent", "agents", "providers", "identities"]),
            Group(title: "Instructions & tools", keys: ["instructions", "skills", "commands", "plugins", "mcp", "websearch", "media"]),
            Group(title: "Context & activity", keys: ["compaction", "tool_output", "warming", "snapshots", "automations", "timezone"]),
            Group(title: "Access", keys: ["permissions", "policies", "share", "enterprise"]),
            Group(title: "Development", keys: ["shell", "worktree", "references", "watcher", "formatter", "lsp"]),
            Group(title: "Runtime", keys: ["username", "update", "experimental", "$schema"])
        ]
        var remaining = keys
        var result = ordered.map { group in
            Group(title: group.title, keys: group.keys.filter { remaining.remove($0) != nil })
        }
        if !remaining.isEmpty { result.append(Group(title: "Other settings", keys: remaining.sorted())) }
        return result.filter { !$0.keys.isEmpty }
    }

    static func label(_ key: String) -> (String, String) {
        switch key {
        case "model": ("cpu", "Default model")
        case "default_agent": ("person.crop.circle", "Default agent")
        case "agents": ("person.2", "Agent definitions")
        case "providers": ("cloud", "Model providers")
        case "identities": ("person.badge.key", "Company sign-ins")
        case "instructions": ("doc.text", "Additional instruction files")
        case "skills": ("books.vertical", "Skill sources")
        case "commands": ("command", "Slash commands")
        case "plugins": ("puzzlepiece.extension", "Plugin settings")
        case "mcp": ("point.3.connected.trianglepath.dotted", "Tool connections")
        case "websearch": ("globe", "Web search")
        case "media": ("photo.on.rectangle", "Resize large pictures")
        case "compaction": ("text.alignleft", "Summarize long chats")
        case "tool_output": ("terminal", "Tool result limits")
        case "warming": ("bolt", "Keep recent chats ready")
        case "snapshots": ("clock.arrow.circlepath", "Keep copies for undo")
        case "automations": ("calendar", "Allow automations")
        case "timezone": ("clock", "Time zone")
        case "permissions": ("hand.raised", "Permissions")
        case "policies": ("list.bullet.rectangle", "Access policies")
        case "share": ("square.and.arrow.up", "Chat links")
        case "enterprise": ("building.2", "Company sharing service")
        case "shell": ("terminal", "Command shell")
        case "worktree": ("arrow.triangle.branch", "Working copies folder")
        case "references": ("folder", "Reference folders and repositories")
        case "watcher": ("eye", "Ignore file changes in")
        case "formatter": ("textformat", "Format code after changes")
        case "lsp": ("chevron.left.forwardslash.chevron.right", "Check code while writing")
        case "username": ("person", "Name in chats")
        case "update": ("arrow.down.circle", "Server updates")
        case "experimental": ("flask", "Experiments")
        case artifactHistoryKey: ("clock.arrow.circlepath", "Artifact version history")
        case "$schema": ("doc.badge.gearshape", "Configuration schema")
        default: ("slider.horizontal.3", key.replacingOccurrences(of: "_", with: " ").capitalized)
        }
    }

    /// Earlier labels still lead to the same native setting or plugin.
    static func aliases(_ key: String) -> [String] {
        switch key {
        case "agents": ["Agents & roles"]
        case "providers": ["Providers"]
        case "identities": ["Identities"]
        case "instructions": ["Instruction sources"]
        case "plugins": ["Plugins"]
        case "mcp": ["Connections"]
        case "media": ["Pictures", "Large pictures"]
        case "compaction": ["Shorten earlier messages"]
        case "tool_output": ["Long output"]
        case "warming": ["Keep chats warm"]
        case "snapshots": ["Undo"]
        case "automations": ["Automations"]
        case "policies": ["Policies"]
        case "share": ["Sharing"]
        case "enterprise": ["Enterprise"]
        case "shell": ["Shell"]
        case "worktree": ["Separate copies"]
        case "references": ["References"]
        case "watcher": ["Folders to ignore"]
        case "formatter": ["Tidy files after changes"]
        case "username": ["Display name"]
        case "update": ["OpenCode updates"]
        case artifactHistoryKey: ["Earlier versions of artifacts"]
        default: []
        }
    }

    /// What the setting is for, in plain words.
    static func summary(_ key: String) -> String? {
        let text: LocalizedStringResource? = switch key {
        case "model": "The model new chats start with"
        case "default_agent": "The agent new chats start with"
        case "agents": "Define roles, instructions and limits"
        case "providers": "Models, capabilities and pricing"
        case "identities": "Sign-in methods for services"
        case "instructions": "Files or links chats read first"
        case "skills": "More places to look for skills"
        case "commands": "Your own slash commands"
        case "plugins": "Which packages OpenCode loads"
        case "mcp": "Tools and services agents can use"
        case "websearch": "Service agents use to search"
        case "media": "Incoming pictures, not image generation"
        case "compaction": "When the model is nearly full"
        case "tool_output": "How much tool output agents read"
        case "warming": "Faster replies use model capacity"
        case "snapshots": "Save copies to revert changes"
        case "automations": "Lets schedules run"
        case "timezone": "The clock that schedules follow"
        case "permissions": "What agents ask about, and what they may always do"
        case "policies": "Limits on tools and services"
        case "share": "When OpenCode creates chat links"
        case "enterprise": "Where shared chats are published"
        case "shell": "The program that runs commands"
        case "worktree": "Where OpenCode keeps working copies"
        case "references": "Folders and repositories agents can read"
        case "watcher": "Only changes what OpenCode watches"
        case "formatter": "Enable or configure formatters"
        case "lsp": "Set up language services"
        case "username": "Separate from this device’s greeting"
        case "update": "Updates OpenCode, not this app"
        case "experimental": "Features OpenCode is still trying out"
        case artifactHistoryKey: "Manage this server’s history plugin"
        case "$schema": "Helps code editors check the file"
        default: nil
        }
        return text.map { String(localized: $0) }
    }

    /// What the file says, short enough for the end of a row.
    static func value(_ key: String, _ value: OCValue?) -> String {
        guard let value else {
            return switch key {
            case "formatter", "lsp", "warming": String(localized: "Off")
            case "automations", "snapshots": String(localized: "On")
            case "compaction": String(localized: "By itself")
            case "mcp", "commands", "agents", "references", "skills", "instructions", "plugins", "watcher", "identities", "policies",
                 "experimental": String(localized: "None")
            default: String(localized: "Default")
            }
        }
        switch (key, value) {
        case ("share", "manual"): return String(localized: "When you ask")
        case ("share", "auto"): return String(localized: "Every chat")
        case ("share", "disabled"), ("update", "disable"): return String(localized: "Off")
        case ("update", "auto"): return String(localized: "Automatic")
        case ("update", "notify"): return String(localized: "Tell me")
        case ("shell", .string(let path)): return (path as NSString).lastPathComponent
        case ("timezone", .string(let zone)): return zone.replacingOccurrences(of: "_", with: " ")
        case (_, .bool(let on)): return on ? String(localized: "On") : String(localized: "Off")
        case ("compaction", .object(let map)): return map["auto"] == false ? String(localized: "Off") : String(localized: "By itself")
        case ("tool_output", .object(let map)):
            guard let lines = map["max_lines"]?.int else { return String(localized: "Custom") }
            return String(localized: "\(lines.formatted()) lines")
        case ("mcp", .object(let map)): return count(map["servers"]?.object.count { $0.value["disabled"] != true })
        case ("watcher", .object(let map)): return count(map["ignore"]?.array.count)
        case ("websearch", .object(let map)): return map["provider"]?.string.map(OCSettingWords.plain) ?? String(localized: "On")
        case ("model", _), ("default_agent", _), ("username", _):
            return OCModelReference(configured: value)?.title ?? value.string ?? String(localized: "Custom")
        case ("commands", .object(let map)), ("agents", .object(let map)), ("references", .object(let map)),
             ("providers", .object(let map)), ("identities", .object(let map)), ("experimental", .object(let map)): return count(map.count)
        case (_, .array(let items)): return count(items.count)
        default: return String(localized: "My choice")
        }
    }

    /// OpenCode's own choice counts when the file says nothing.
    static func isOn(_ key: String, _ value: OCValue?) -> Bool {
        switch value {
        case .bool(let on): on
        case .object(let map) where key == "compaction": map["auto"] != false
        case .object: true
        default: ["compaction", "snapshots"].contains(key)
        }
    }

    /// A setting with rules of its own needs its page. A plain yes or no fits a switch.
    static func isSwitch(_ key: String, _ value: OCValue?) -> Bool {
        guard case .object = value else { return true }
        return key == "compaction"
    }

    private static func count(_ number: Int?) -> String {
        guard let number, number > 0 else { return String(localized: "None") }
        return number.formatted()
    }

    /// What a project ends up with, the way OpenCode puts the two files together.
    static func together(_ key: String, own: OCValue?, main: OCValue?) -> OCValue? {
        guard let own else { return main }
        guard let main else { return own }
        switch (own, main) {
        case (.object(let new), .object(let old)):
            return .object(old.merging(new) { left, right in key == "mcp" ? together("servers", own: right, main: left) ?? right : right })
        case (.array(let new), .array(let old)) where ["instructions", "skills", "plugins"].contains(key): return .array(old + new)
        default: return own
        }
    }

    static func matches(_ query: String, key: String, field: OCValue?,
                        definitions: OCValue? = nil) -> Bool {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return true }
        return contains(words, in: searchTerms(key: key, field: field, definitions: definitions))
    }

    private static func contains(_ words: [String], in terms: [String]) -> Bool {
        words.allSatisfy { word in terms.contains { $0.localizedStandardContains(word) } }
    }

    private static func searchTerms(key: String, field: OCValue?, definitions: OCValue?) -> [String] {
        var terms = [key, label(key).1] + aliases(key) + (summary(key).map { [$0] } ?? [])
        var visited = Set<String>()
        func collect(_ item: OCValue?, depth: Int, reference: String? = nil) {
            guard let item, case .object = item, depth < 12 else { return }
            for name in ["title", "description", "type"] {
                if let term = item[name].string { terms.append(term) }
            }
            if let ref = item["$ref"].string, ref.hasPrefix("#/$defs/"), visited.insert(ref).inserted {
                let definition = String(ref.dropFirst("#/$defs/".count))
                collect(definitions?[definition], depth: depth + 1, reference: ref)
            }
            do {
                let properties = item["properties"].object
                for (name, child) in properties {
                    terms.append(name)
                    collect(child, depth: depth + 1)
                }
            }
            for kind in ["anyOf", "allOf", "oneOf"] {
                if case .array(let items) = item[kind] {
                    for child in items { collect(child, depth: depth + 1) }
                }
            }
            for kind in ["items", "additionalProperties"] { collect(item[kind], depth: depth + 1) }
        }
        collect(field, depth: 0)
        return terms
    }
}

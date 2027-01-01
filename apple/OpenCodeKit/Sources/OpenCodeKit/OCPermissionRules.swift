import Foundation

/// What an agent does when a request matches.
enum OCPermissionEffect: String, CaseIterable, Identifiable, Sendable {
    case ask, allow, deny
    var id: Self { self }

    var strictness: Int {
        switch self {
        case .allow: 0
        case .ask: 1
        case .deny: 2
        }
    }

    var title: String {
        switch self {
        case .ask: String(localized: "Ask first")
        case .allow: String(localized: "Always allow")
        case .deny: String(localized: "Never allow")
        }
    }
}

/// One entry of OpenCode's `permissions` list.
struct OCPermissionRule: Equatable, Sendable {
    let raw: OCValue
    let action: String
    let resource: String
    let effect: OCPermissionEffect

    init?(_ raw: OCValue) {
        guard let action = raw["action"].string, let resource = raw["resource"].string,
              let effect = raw["effect"].string.flatMap(OCPermissionEffect.init(rawValue:)) else { return nil }
        self.raw = raw
        self.action = action
        self.resource = resource
        self.effect = effect
    }

    init(action: String, resource: String, effect: OCPermissionEffect) {
        raw = ["action": .string(action), "resource": .string(resource), "effect": .string(effect.rawValue)]
        self.action = action
        self.resource = resource
        self.effect = effect
    }

    func changing(_ effect: OCPermissionEffect) -> OCValue {
        var fields = raw.object
        fields["effect"] = .string(effect.rawValue)
        return .object(fields)
    }

    /// OpenCode uses the last rule that matches, so one with the same or a wider reach replaces those before it.
    func replaces(_ earlier: Self) -> Bool {
        (action == "*" || action == earlier.action) && (resource == "*" || resource == earlier.resource)
    }

    /// The rules that still count, each with its place in the list.
    static func inForce(_ rows: [OCValue]) -> [(offset: Int, rule: Self)] {
        let rules = rows.enumerated().compactMap { index, row in Self(row).map { (offset: index, rule: $0) } }
        return rules.filter { item in !rules.contains { $0.offset > item.offset && $0.rule.replaces(item.rule) } }
    }

    /// Adds a rule without silencing narrower ones: a rule for everything goes ahead of the exceptions to it.
    static func adding(_ rule: Self, to document: OCJSONDocument) throws -> Data {
        guard OCSavedPermissionClient.valid(rule.action), OCSavedPermissionClient.valid(rule.resource),
              ![rule.action, rule.resource].contains(where: { $0.contains("{env:") || $0.contains("{file:") }) else {
            throw OCError("This can’t be written as a safe rule.")
        }
        let path = ["permissions"]
        let saved = document.value["permissions"].array
        // Nothing before a rule with the same or a wider reach counts, so the new one has to come after it.
        let covering = saved.lastIndex { Self($0)?.replaces(rule) == true }
        if let row = covering.map({ saved[$0] }), let same = Self(row), same.action == rule.action, same.resource == rule.resource {
            return try document.changing(row, to: same.changing(rule.effect), at: path)
        }
        let exception = saved.indices.dropFirst(covering.map { $0 + 1 } ?? 0).first { index in
            Self(saved[index]).map { rule.replaces($0) } == true
        }
        guard let exception else { return try document.appending(rule.raw, to: path) }
        return try document.inserting(rule.raw, at: exception, in: path)
    }

    /// OpenCode reads a project's rules after the shared ones, so a wide rule there would undo what is never
    /// allowed anywhere. Those denials are repeated after it, except where the project has its own answer.
    static func keepingDenials(of shared: OCJSONDocument, after rule: Self, in data: Data) throws -> Data {
        guard rule.effect != .deny else { return data }
        var document = try OCJSONDocument(data)
        for denied in inForce(shared.value["permissions"].array).map(\.rule) where denied.effect == .deny {
            let wider = OCWildcard.covers(denied.action, rule.action) && OCWildcard.covers(denied.resource, rule.resource)
            guard !wider, OCWildcard.overlaps(denied.action, rule.action), OCWildcard.overlaps(denied.resource, rule.resource),
                  !inForce(document.value["permissions"].array).contains(where: {
                      $0.rule.action == denied.action && $0.rule.resource == denied.resource
                  }) else { continue }
            document = try OCJSONDocument(document.appending(denied.raw, to: ["permissions"]))
        }
        return document.bytes
    }

    /// The last project rule that lets through what is never allowed anywhere. A narrower rule is only an
    /// exception, and the project's own denial after it blocks the action again.
    static func undoing(_ denied: Self, in rows: [OCValue]) -> (offset: Int, rule: Self)? {
        for (index, row) in rows.enumerated().reversed() {
            guard let rule = Self(row), OCWildcard.overlaps(rule.action, denied.action),
                  OCWildcard.overlaps(rule.resource, denied.resource) else { continue }
            let covers = OCWildcard.covers(rule.action, denied.action) && OCWildcard.covers(rule.resource, denied.resource)
            let narrower = !covers && OCWildcard.covers(denied.action, rule.action) && OCWildcard.covers(denied.resource, rule.resource)
            if rule.effect == .deny {
                if covers { return nil }
            } else if !narrower {
                return (index, rule)
            }
        }
        return nil
    }

    /// Repeats a shared denial right after the rule that undoes it, so later exceptions stay.
    static func blocking(_ denied: Self, in document: OCJSONDocument) throws -> Data {
        guard let (offset, rule) = undoing(denied, in: document.value["permissions"].array) else { return document.bytes }
        if rule.action == denied.action, rule.resource == denied.resource {
            return try document.changing(rule.raw, to: rule.changing(.deny), at: ["permissions"])
        }
        return try document.inserting(denied.raw, at: offset + 1, in: ["permissions"])
    }
}

/// A project where a shared denial doesn't hold, because OpenCode reads the project's own rules last.
struct OCUndoneDenial: Identifiable, Equatable, Sendable {
    let projectID: String?
    let place: String
    var folders: [String]
    let rule: OCPermissionRule
    var id: String { folders.joined(separator: "\n") }

    var text: String {
        let words = OCPermissionWords(action: rule.action, resource: rule.resource)
        let asks = rule.effect == .ask
        return switch (rule.action.lowercased(), rule.resource) {
        case ("*", "*"):
            asks ? String(localized: "Not blocked in \(place), which asks first for everything.")
                : String(localized: "Not blocked in \(place), which allows everything.")
        case ("shell", "*"), ("bash", "*"):
            asks ? String(localized: "Not blocked in \(place), which asks first for all commands.")
                : String(localized: "Not blocked in \(place), which allows all commands.")
        default:
            String(localized: "Not blocked in \(place), which has its own rule: \(words.title), \(rule.effect.title.lowercased()).")
        }
    }
}

/// The plain name of what a rule covers, with a second line when the name alone doesn't say it.
struct OCPermissionWords: Equatable, Sendable {
    let title: String
    let detail: String?

    init(action: String, resource: String) {
        let every = resource == "*"
        func words(_ all: LocalizedStringResource, _ some: LocalizedStringResource) -> (String, String?) {
            (String(localized: every ? all : some), every ? nil : resource)
        }
        (title, detail) = switch action.lowercased() {
        case "*": words("Everything", "Anything that matches")
        case "shell", "bash": Self.command(resource)
        case "read":
            ["*.env", "*.env.*"].contains(resource) ? (String(localized: "Reading secret files"), String(localized: "Such as .env"))
                : words("Reading files", "Reading some files")
        case "edit", "write", "patch": words("Changing files", "Changing some files")
        case "glob", "grep", "list": words("Searching files", "Searching some files")
        case "webfetch": words("Opening web pages", "Opening some web pages")
        case "websearch": words("Searching the web", "Some web searches")
        case "external_directory": words("Working outside the project folder", "Working in another folder")
        case "subagent", "task": words("Handing work to agents", "Handing work to an agent")
        case "generate_image": words("Making pictures", "Making pictures with one model")
        case "generate_video": words("Making videos", "Making videos with one model")
        case "artifact_publish": words("Putting artifacts on the web", "Putting artifacts on the web")
        case "question": words("Asking you questions", "Asking you some questions")
        case "skill": words("Using skills", "Using a skill")
        case "execute": words("Running tools from a script", "Running some tools from a script")
        case "doom_loop": words("Repeating the same step", "Repeating the same step")
        default: Self.tool(action, resource: every ? nil : resource)
        }
    }

    private static func command(_ pattern: String) -> (String, String?) {
        let open = pattern.hasSuffix("*")
        let command = (open ? String(pattern.dropLast()) : pattern).trimmingCharacters(in: .whitespaces)
        guard !command.isEmpty else { return (String(localized: "Running commands"), nil) }
        let known: LocalizedStringResource? = switch command {
        case "rm", "rm -r", "rm -rf", "rm -f", "rmdir": "Deleting files"
        case "git push --force", "git push -f", "git push --force-with-lease": "Overwriting history on GitHub"
        case "git push": "Pushing code"
        case "git commit": "Committing code"
        case "git reset --hard": "Throwing away code changes"
        case "git clean": "Deleting files Git doesn’t track"
        case "sudo": "Running commands as the administrator"
        default: nil
        }
        let reach = open ? String(localized: "Commands that start with \(command)") : command
        if let known { return (String(localized: known), reach) }
        return open ? (String(localized: "Running \(command)"), reach) : (String(localized: "Running one command"), command)
    }

    /// A connected server's tools are named after the server first, such as `notion_search`.
    private static func tool(_ action: String, resource: String?) -> (String, String?) {
        let parts = action.split(separator: "_", maxSplits: 1).map(String.init)
        guard parts.count == 2, let server = parts.first else {
            return (String(localized: "Using \(action)"), resource)
        }
        let name = server.replacingOccurrences(of: "-", with: " ")
        let service = String(localized: "Using \(name.prefix(1).uppercased() + name.dropFirst())")
        let tool = parts[1] == "*" ? nil : parts[1].replacingOccurrences(of: "_", with: " ")
        let details = [tool, resource].compactMap { $0 }
        return (service, details.isEmpty ? nil : details.joined(separator: "\n"))
    }
}

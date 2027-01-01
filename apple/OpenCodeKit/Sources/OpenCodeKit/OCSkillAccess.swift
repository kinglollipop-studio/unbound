import Foundation

enum OCSkillAccess: String, CaseIterable, Identifiable, Sendable {
    case inherit
    case ask
    case block = "deny"

    var id: Self { self }
    var title: String {
        switch self {
        case .inherit: "Same as other skills"
        case .ask: "Ask me first"
        case .block: "Never"
        }
    }

    var symbol: String {
        switch self {
        case .inherit: "arrow.turn.down.right"
        case .ask: "hand.raised"
        case .block: "nosign"
        }
    }

    func rule(for skillID: String) -> OCValue {
        ["action": "skill", "resource": .string(skillID), "effect": .string(rawValue)]
    }
}

/// Edits a stock OpenCode project permission, whose scope is the selected configuration file.
struct OCSkillAccessEditor: Sendable {
    let inventory: OCConnectionInventory
    let skillID: String

    struct Snapshot: Equatable, Sendable {
        let file: OCFile
        let skillID: String
        let access: OCSkillAccess
        let permissions: [OCValue]
        let mayAsk: Bool
        let shadowed: Bool
        let hasBaseFile: Bool

        var path: String { file.directory + "/" + file.name }
        var createsFile: Bool { file.original == nil }
        var choices: [OCSkillAccess] {
            OCSkillAccess.allCases.filter { choice in
                if choice == .inherit || choice == access { return true }
                return !shadowed && (choice != .ask || mayAsk) && !permissions.contains(choice.rule(for: skillID))
            }
        }

        private static let field = ["permissions"]
        private static let marker = "Unbound skill access"

        init(file: OCFile, skillID: String, entries: [OCValue]) throws {
            self.file = file
            self.skillID = skillID
            let document = try file.document
            let path = file.directory + "/" + file.name
            let matchingEntries = entries.indices.filter {
                entries[$0]["type"] == "document" && entries[$0]["path"].string == path
            }
            guard matchingEntries.count == (file.original == nil ? 0 : 1),
                  document.value.object["permissions"] == nil || document.value["permissions"].isArray else {
                throw OCError("OpenCode hasn’t confirmed this project’s JSONC configuration.")
            }
            let configured = matchingEntries.first.map { entries[$0]["info"]["permissions"].array } ?? []
            let owned = try OCSkillAccess.allCases.filter { access in
                let rule = access.rule(for: skillID)
                guard access != .inherit, configured.filter({ $0 == rule }).count == 1 else { return false }
                return try document.containsMarked(rule, at: Self.field, marker: Self.marker)
            }
            guard owned.count <= 1 else { throw OCError("This skill has more than one Unbound rule.") }
            let existing = owned.first ?? .inherit
            access = existing
            permissions = configured
            let baseIndex = entries.lastIndex {
                $0["type"] == "document" && $0["path"].string == file.directory + "/opencode.json"
            }
            hasBaseFile = baseIndex != nil

            // Top-level permissions load in document order. Keep a shadowed authored rule
            // identifiable for removal, but do not offer edits that a later rule overrides.
            let trailingLocal: ArraySlice<OCValue> = if let index = configured.firstIndex(of: existing.rule(for: skillID)) {
                configured.suffix(from: index + 1)
            } else { [] }
            let trailingDocuments = if let index = matchingEntries.first ?? baseIndex {
                entries.suffix(from: index + 1)
            } else if let index = Self.firstSupplementaryEntry(entries, in: file.directory) {
                entries.suffix(from: index)
            } else {
                ArraySlice<OCValue>()
            }
            shadowed = (Array(trailingLocal) + trailingDocuments.flatMap { $0["info"]["permissions"].array })
                .contains { Self.couldMatch($0, skillID: skillID) }

            // Ask can be settled by saved approvals. Never place it above a configured denial.
            let allRules = entries.flatMap { $0["info"]["permissions"].array }
            mayAsk = !allRules.contains { rule in
                rule["effect"] == "deny" && Self.couldMatch(rule, skillID: skillID)
                    && !(existing == .block && rule == existing.rule(for: skillID)
                         && allRules.filter { $0 == rule }.count == 1)
            }
        }

        func editing(_ selection: OCSkillAccess) throws -> Data {
            guard choices.contains(selection), selection != access else {
                throw OCError("Choose an available permission for this skill.")
            }
            let document = try file.document
            let rule = selection.rule(for: skillID)
            if access == .inherit {
                return try document.appending(rule, to: Self.field, marker: Self.marker)
            }
            return try document.replacingMarked(access.rule(for: skillID), with: selection == .inherit ? nil : rule,
                                                at: Self.field, marker: Self.marker)
        }

        // OpenCode loads direct files before supplementary .opencode directories. For a new
        // direct file, a known supplementary source (or sibling JSON) establishes that boundary.
        private static func firstSupplementaryEntry(_ entries: [OCValue], in directory: String) -> Int? {
            let directories = Set(entries.compactMap { entry -> String? in
                guard entry["type"] == "directory", let path = entry["path"].string, path.hasSuffix("/.opencode") else {
                    return nil
                }
                let parent = String(path.dropLast("/.opencode".count))
                return directory == parent || directory.hasPrefix(parent + "/") ? path : nil
            })
            return entries.firstIndex { entry in
                guard let path = entry["path"].string else { return false }
                if entry["type"] == "directory" { return directories.contains(path) }
                return directories.contains((path as NSString).deletingLastPathComponent)
            }
        }

        private static func couldMatch(_ rule: OCValue, skillID: String) -> Bool {
            func potentialMatch(_ pattern: String?, _ text: String) -> Bool {
                guard let pattern else { return true }
                let normalized = pattern.replacingOccurrences(of: "\\", with: "/")
                // JavaScript wildcards work on UTF-16 code units. Treat non-ASCII wildcard
                // matches conservatively rather than missing a server-side restriction.
                if (normalized.contains("*") || normalized.contains("?"))
                    && (!normalized.utf8.allSatisfy { $0 < 128 } || !text.utf8.allSatisfy { $0 < 128 }) {
                    return true
                }
                // Allow for case-insensitive Windows hosts.
                var expression = NSRegularExpression.escapedPattern(for: normalized)
                    .replacingOccurrences(of: "\\*", with: ".*")
                    .replacingOccurrences(of: "\\?", with: ".")
                if expression.hasSuffix(" .*") {
                    expression = expression.dropLast(3) + "( .*)?"
                }
                guard let matcher = try? NSRegularExpression(
                    pattern: "^" + expression + "$", options: [.caseInsensitive, .dotMatchesLineSeparators]
                ) else { return true }
                return matcher.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            }
            return potentialMatch(rule["action"].string, "skill") && potentialMatch(rule["resource"].string, skillID)
        }
    }

    func load() async throws -> Snapshot {
        guard Self.canTarget(skillID) else {
            throw OCError("This skill ID cannot be represented as an exact OpenCode permission.")
        }
        let api = inventory.api
        let directory = inventory.directory
        let fileName = "opencode.jsonc"
        async let server = api.get("/api/info")
        async let location = api.get("/api/location", query: OCAPI.location(directory))
        async let files = api.get("/api/fs/list", query: OCAPI.location(directory))
        let config = OCGlobalConfig(api: api)
        async let entries = config.entries(directory: directory)
        let (info, scope, listing, documents) = try await (server, location, files, entries)
        guard OCPlugin.isTested(info["version"].string) else {
            throw OCError("Skill permission editing requires OpenCode \(OCPlugin.testedReleases).")
        }
        guard scope["directory"].string == directory, directory.hasPrefix("/"), directory != "/",
              !documents.contains(where: { $0["type"] == "directory" && $0["path"].string == directory }) else {
            throw OCError("Choose a project folder to manage its skill permissions.")
        }
        guard listing["location"]["directory"].string == directory, case let .array(children) = listing["data"] else {
            throw OCError("OpenCode couldn’t confirm the contents of this project folder.")
        }
        let file = try await OCFile.read(api: api, directory: directory, name: fileName)
        let matches = children.filter {
            let path = $0["path"].string?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return path?.caseInsensitiveCompare(fileName) == .orderedSame
        }
        let confirmed = file.original == nil
            ? matches.isEmpty
            : matches.count == 1 && matches.first?["type"] == "file" && matches.first?["path"] == .string(fileName)
        guard confirmed else { throw OCError("OpenCode couldn’t confirm this project’s configuration file.") }
        return try Snapshot(file: file, skillID: skillID, entries: documents)
    }

    func save(_ selection: OCSkillAccess, from expected: Snapshot) async throws {
        if selection != .inherit {
            let skills = try await OCConnectionSkill.list(in: inventory)
            guard Self.hasUniqueResource(skillID, in: skills.map(\.id)) else {
                throw OCError("OpenCode no longer reports a unique exact resource for this skill.", status: 409)
            }
        }
        let latest = try await load()
        guard latest == expected else {
            throw OCError("The OpenCode configuration changed. Refresh before saving.", status: 409)
        }
        let data = try latest.editing(selection)
        let savedFile = try await latest.file.write(data, api: inventory.api)
        var permissions = latest.permissions
        if latest.access == .inherit {
            permissions.append(selection.rule(for: skillID))
        } else {
            guard let index = permissions.lastIndex(of: latest.access.rule(for: skillID)) else {
                throw OCConfigurationPending()
            }
            if selection == .inherit {
                permissions.remove(at: index)
            } else {
                permissions[index] = selection.rule(for: skillID)
            }
        }
        // Watching a config file is native OpenCode behavior. Never initiate a server-wide reload here.
        let config = OCGlobalConfig(api: inventory.api)
        for delay in [80, 200, 400, 700, 1_000] {
            try await Task.sleep(for: .milliseconds(delay))
            do {
                let entries = try await config.entries(directory: inventory.directory)
                let saved = try Snapshot(file: savedFile, skillID: skillID, entries: entries)
                if saved.permissions == permissions, saved.access == selection { return }
            } catch {
                try Task.checkCancellation()
            }
        }
        throw OCConfigurationPending()
    }

    static func hasUniqueResource(_ id: String, in ids: [String]) -> Bool {
        let matches = ids.filter { $0.caseInsensitiveCompare(id) == .orderedSame }
        return canTarget(id) && matches.count == 1 && matches[0].utf8.elementsEqual(id.utf8)
    }

    static func canTarget(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 512 && !id.contains(where: { "*?\\{}@".contains($0) })
            && !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

private extension OCValue {
    var isArray: Bool {
        if case .array = self { return true }
        return false
    }
}

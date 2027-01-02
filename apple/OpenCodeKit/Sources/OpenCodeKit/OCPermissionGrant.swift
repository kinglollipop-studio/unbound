import Foundation

/// Stock OpenCode saves an Always answer only when the request includes a save
/// pattern. For other requests, the project's own `permissions` list holds the
/// same choice, so every request can offer Always allow.
struct OCPermissionGrant: Equatable, Sendable {
    let sessionID: String
    let requestID: String
    let action: String
    let resources: [String]

    /// A request that names no resource can only be remembered by its action.
    init(sessionID: String, requestID: String, action: String, resources: [String]) {
        self.sessionID = sessionID
        self.requestID = requestID
        self.action = action
        var seen = Set<String>()
        self.resources = resources.isEmpty ? ["*"] : resources.map(Self.literal).filter { seen.insert($0).inserted }
    }

    /// OpenCode fills in `{env:` and `{file:` references when it reads a configuration file.
    /// A `?` stands for any one character, so the rule still matches the same request.
    private static func literal(_ resource: String) -> String {
        resource.replacingOccurrences(of: "{env:", with: "?env:").replacingOccurrences(of: "{file:", with: "?file:")
    }

    var rules: [OCValue] { resources.map { Self.rule(action, $0, "allow") } }

    private static func rule(_ action: String, _ resource: String, _ effect: String) -> OCValue {
        ["action": .string(action), "resource": .string(resource), "effect": .string(effect)]
    }

    /// The rules to put at the end of the file, or none when they are in force already. The last matching
    /// rule wins in OpenCode, so a broad allowance is followed by the denials that it would otherwise undo.
    func additions(to file: OCFile, entries: [OCValue]) throws -> [OCValue] {
        guard !action.isEmpty, !action.contains("{env:"), !action.contains("{file:") else {
            throw OCError("This request doesn’t name an action to remember.")
        }
        let saved = try file.document.value["permissions"].array
        let path = file.directory + "/" + file.name
        let inherited = entries.filter { $0["path"].string != path }.flatMap { $0["info"]["permissions"].array }
        let relevant = (inherited + saved).filter {
            OCWildcard.overlaps($0["action"].string ?? "", action) && $0["resource"].string != nil
        }
        // Everything before a rule for all resources no longer counts.
        let start = relevant.lastIndex { $0["resource"] == "*" }.map { $0 + 1 } ?? 0
        let tail = Array(relevant[start...])
        let active = tail.enumerated().filter { index, row in
            let resource = row["resource"].string ?? ""
            return !tail[(index + 1)...].contains { OCWildcard.covers($0["resource"].string ?? "", resource) }
        }.map(\.element)
        let broad = resources.filter { $0.contains(where: { "*?".contains($0) }) }
        // Keep narrower or partially overlapping denials, never a broader one that would override the grant.
        let exceptions = active.filter { row in
            let resource = row["resource"].string ?? ""
            return broad.contains { OCWildcard.overlaps($0, resource) }
                && !resources.contains { OCWildcard.covers(resource, $0) }
        }
        guard exceptions.contains(where: { $0["effect"] == "deny" }) else {
            return rules.filter { !Self.inForce($0, relevant) }
        }
        let kept = exceptions.compactMap { row -> OCValue? in
            let resource = row["resource"].string ?? "*"
            // Keep the rule's own action, such as a wildcard that covers this action too.
            let keptAction = row["action"].string ?? action
            guard row["effect"] == "ask" else { return Self.rule(keptAction, resource, row["effect"].string ?? "deny") }
            // An ask rule that overlaps what was granted is overridden by the allowance appended last.
            // Keeping it after the allowance would make it ask again inside the granted range.
            if broad.contains(where: { OCWildcard.overlaps($0, resource) }) { return nil }
            return Self.rule(keptAction, resource, "ask")
        }
        let added = rules + kept
        return saved.suffix(added.count) == added[...] ? [] : added
    }

    private static func inForce(_ rule: OCValue, _ configured: [OCValue]) -> Bool {
        let resource = rule["resource"].string ?? "*"
        let last = configured.last { OCWildcard.overlaps($0["resource"].string ?? "", resource) }
        return last?["effect"] == "allow" && (last?["resource"] == "*" || last?["resource"] == rule["resource"])
    }

    /// Returns nil when the file already has every rule.
    func editing(_ file: OCFile, entries: [OCValue]) throws -> Data? {
        let added = try additions(to: file, entries: entries)
        return added.isEmpty ? nil : try Self.appending(added, to: file)
    }

    private static func appending(_ rules: [OCValue], to file: OCFile) throws -> Data {
        var document = try file.document
        for rule in rules { document = try OCJSONDocument(document.appending(rule, to: ["permissions"])) }
        return document.bytes
    }

    /// What Always allow added to a project's file, so that it can be taken back.
    struct Written: Equatable, Sendable {
        let directory: String
        let rules: [OCValue]
        fileprivate let before: Data?
        fileprivate let after: Data?

        func removed(from file: OCFile) throws -> Data {
            if let before, file.original == after { return before }
            let document = try file.document
            let saved = document.value["permissions"].array
            guard saved.suffix(rules.count) == rules[...] else {
                throw OCError("This project’s permissions changed since then. You can remove the rule in its settings.")
            }
            let rest = Array(saved.dropLast(rules.count))
            return try document.editing(["permissions"], value: rest.isEmpty ? nil : .array(rest))
        }

        func undo(api: OCAPI) async throws {
            let file = try await OCGlobalConfig(api: api).file(project: directory)
            try await file.write(removed(from: file), api: api)
        }
    }

    /// OpenCode watches this file. Never ask for a reload here, because that
    /// cancels other open requests.
    func save(api: OCAPI) async throws -> Written {
        let session = try await OCSessionClient(api: api).session(sessionID)
        guard let directory = session.directory, directory.hasPrefix("/"), directory != "/" else {
            throw OCError("OpenCode didn’t report a project folder for this rule.")
        }
        let config = OCGlobalConfig(api: api)
        async let source = config.file(project: directory)
        async let documents = config.entries(directory: directory)
        let (file, entries) = try await (source, documents)
        let added = try additions(to: file, entries: entries)
        guard !added.isEmpty else {
            throw OCError("OpenCode already has this rule. A managed policy or plugin is asking anyway.")
        }
        let data = try Self.appending(added, to: file)
        try await file.write(data, api: api)
        return Written(directory: directory, rules: added, before: file.original, after: data)
    }
}

/// The `*` and `?` patterns in OpenCode's permission rules.
enum OCWildcard {
    /// Whether some text matches both patterns. Plain text is a pattern that matches only itself.
    static func overlaps(_ first: String, _ second: String) -> Bool {
        // `git *` also matches `git` alone.
        let left = first.hasSuffix(" *") ? [first, String(first.dropLast(2))] : [first]
        let right = second.hasSuffix(" *") ? [second, String(second.dropLast(2))] : [second]
        return left.contains { a in right.contains { b in meet(Array(a.lowercased()), Array(b.lowercased())) } }
    }

    /// Whether every text matched by `candidate` is also matched by `pattern`.
    static func covers(_ pattern: String, _ candidate: String) -> Bool {
        let left = pattern.hasSuffix(" *") ? [pattern, String(pattern.dropLast(2))] : [pattern]
        let right = candidate.hasSuffix(" *") ? [candidate, String(candidate.dropLast(2))] : [candidate]
        return right.allSatisfy { b in left.contains { a in encloses(Array(a.lowercased()), Array(b.lowercased())) } }
    }

    private static func encloses(_ a: [Character], _ b: [Character]) -> Bool {
        var next = [Bool](repeating: false, count: b.count + 1)
        for i in stride(from: a.count, through: 0, by: -1) {
            var row = [Bool](repeating: false, count: b.count + 1)
            for j in stride(from: b.count, through: 0, by: -1) {
                if i == a.count, j == b.count {
                    row[j] = true
                } else if i < a.count, a[i] == "*" {
                    row[j] = next[j] || (j < b.count && row[j + 1])
                } else if i < a.count, j < b.count, b[j] != "*" {
                    row[j] = (a[i] == b[j] || a[i] == "?") && next[j + 1]
                }
            }
            next = row
        }
        return next[0]
    }

    private static func meet(_ a: [Character], _ b: [Character]) -> Bool {
        // Whether the rest of `a` and the rest of `b` can match the same text, worked out from the end.
        var next = [Bool](repeating: false, count: b.count + 1)
        for i in stride(from: a.count, through: 0, by: -1) {
            var row = [Bool](repeating: false, count: b.count + 1)
            for j in stride(from: b.count, through: 0, by: -1) {
                if i == a.count, j == b.count {
                    row[j] = true
                } else if i < a.count, a[i] == "*" {
                    row[j] = next[j] || (j < b.count && row[j + 1])
                } else if j < b.count, b[j] == "*" {
                    row[j] = row[j + 1] || (i < a.count && next[j])
                } else if i < a.count, j < b.count {
                    row[j] = (a[i] == b[j] || a[i] == "?" || b[j] == "?") && next[j + 1]
                }
            }
            next = row
        }
        return next[0]
    }
}

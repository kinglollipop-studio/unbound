import Foundation

/// Labels are keyed by the Limits slots, never by a login, display title or model ID.
struct OCClaudeAccountNames {
    private static let providerID = "claude-agent"
    private static let provider = ["providers", providerID]
    private static let labels = provider + ["settings", "unboundAccountNames"]
    private static let slots = ["claude-1": "~/.claude", "claude-2": "~/.claude-1"]

    private let configured: OCValue

    struct Edit {
        let bytes: Data
        let titles: [String: String]
    }

    init(_ configured: OCValue) { self.configured = configured }

    func name(for accountID: String) -> String? {
        guard Self.slots[accountID] != nil else { return nil }
        return Self.labels.reduce(configured) { $0[$1] }[accountID].string.flatMap(Self.validName)
    }

    static func canRename(_ id: String) -> Bool { slots[id] != nil }

    static func hostSubscriptionRoute(_ native: OCValue) -> Bool {
        let settings = native["settings"]
        return ["apiKey", "authToken", "accessToken", "baseURL", "extraBody"].allSatisfy { settings[$0] == .null }
            && native["headers"].object.isEmpty && native["body"].object.isEmpty && native["experimental"]["identity"] == .null
    }

    static func accountPins(for model: OCValue) -> [String: String] {
        guard model["package"].string == "aisdk:@opencode/claude-agent", hostSubscriptionRoute(model) else { return [:] }
        let pin = model["settings"]["configDir"]
        func account(_ pin: OCValue) -> String? {
            // An unpinned Claude model can inherit the host’s current directory; an array can rotate.
            guard let directory = pin.string else { return nil }
            return slots.first { $0.value == directory }?.key
        }
        var pins: [String: String] = [:]
        for variant in model["variants"].array {
            guard let id = variant["id"].string, !id.isEmpty, hostSubscriptionRoute(variant) else { continue }
            pins[id] = account(variant["settings"].object["configDir"] ?? pin)
        }
        // Stock applies route overlays only when the request selects an effort.
        pins[""] = account(pin)
        return pins
    }

    static func validName(_ draft: String) -> String? {
        guard draft.rangeOfCharacter(from: .newlines.union(.controlCharacters)) == nil else { return nil }
        let name = draft.trimmingCharacters(in: .whitespaces)
        return (1...40).contains(name.count) ? name : nil
    }

    static func edit(accountID: String, draft: String, document: OCJSONDocument, models: [OCValue]) throws -> Edit {
        guard let directory = slots[accountID], let name = validName(draft) else {
            throw OCError("Enter a name with 1 to 40 characters.")
        }

        let configured = document.value
        let names = Self(configured)
        let other = accountID == "claude-1" ? "claude-2" : "claude-1"
        let otherName = names.name(for: other) ?? (other == "claude-1" ? String(localized: "Account 1") : String(localized: "Account 2"))
        guard name.caseInsensitiveCompare(otherName) != .orderedSame else {
            throw OCError("The other Claude account already uses that name.")
        }

        let claude = provider.reduce(configured) { $0[$1] }
        let inventory = claude["models"]
        let inherited = claude["settings"]["configDir"]
        let oldName = names.name(for: accountID)
        let suffix = oldName.map { " (\($0))" } ?? (accountID == "claude-2" ? " (Claude 2)" : nil)
        // Unpinned stock models use the first account. A rotation array isn't a pin.
        func belongsToAccount(_ pin: OCValue) -> Bool {
            pin.string == directory || (pin == .null && accountID == "claude-1")
        }
        var titles: [String: String] = [:]
        for model in models {
            guard let option = OCModelOption(native: model), option.reference.providerID == providerID else { continue }
            let id = option.reference.modelID
            let entry = inventory[id]
            let configuredMatch = belongsToAccount(entry["settings"].object["configDir"] ?? inherited)
            let nativeMatch = belongsToAccount(model["settings"]["configDir"])
            guard configuredMatch == nativeMatch else {
                throw OCError("OpenCode’s model settings don’t match this file. No names were changed.", status: 409)
            }
            guard configuredMatch else { continue }
            let currentTitle = entry["name"].string ?? option.name
            let title = if let suffix, currentTitle.hasSuffix(suffix) {
                String(currentTitle.dropLast(suffix.count))
            } else { currentTitle }
            titles[id] = "\(title) (\(name))"
        }
        guard !titles.isEmpty else {
            throw OCError("OpenCode doesn’t list any models pinned to this account.")
        }

        var edited = try OCJSONDocument(document.editing(labels + [accountID], value: .string(name)))
        for id in titles.keys.sorted() {
            guard let title = titles[id] else { continue }
            edited = try OCJSONDocument(edited.editing(provider + ["models", id, "name"], value: .string(title)))
        }
        return Edit(bytes: edited.bytes, titles: titles)
    }

    static func matches(_ titles: [String: String], in models: [OCValue]) -> Bool {
        let claude = models.compactMap(OCModelOption.init(native:)).filter { $0.reference.providerID == providerID }
        return titles.allSatisfy { id, title in
            claude.contains { $0.reference.modelID == id && $0.name == title }
        }
    }
}

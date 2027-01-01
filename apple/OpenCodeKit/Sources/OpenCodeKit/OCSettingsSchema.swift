import Foundation

/// The configuration contract shipped with the supported OpenCode version.
struct OCSettingsSchema: Sendable {
    static let bundled: Self? = {
        guard let url = Bundle.module.url(forResource: "opencode-schema", withExtension: "json"),
              let bytes = try? Data(contentsOf: url),
              let root = try? JSONDecoder().decode(OCValue.self, from: bytes),
              !root["properties"].object.isEmpty else { return nil }
        return Self(root: root)
    }()

    let root: OCValue
    var properties: [String: OCValue] { root["properties"].object }
    var definitions: OCValue { root["$defs"] }

    func resolving(_ schema: OCValue) -> OCValue {
        guard let reference = schema["$ref"].string, reference.hasPrefix("#/$defs/") else { return schema }
        return definitions[String(reference.dropFirst("#/$defs/".count))]
    }

    func accepts(_ value: OCValue, at schema: OCValue) -> Bool {
        accepts(value, at: schema, depth: 0)
    }

    func format(for key: String) -> OCValue {
        guard let entry = properties[key] else { return .null }
        var references: [String: OCValue] = [:]
        func collect(_ item: OCValue) {
            if let reference = item["$ref"].string, reference.hasPrefix("#/$defs/") {
                let name = String(reference.dropFirst("#/$defs/".count))
                if references[name] == nil, let target = definitions.object[name] {
                    references[name] = target
                    collect(target)
                }
            }
            for child in item.object.values { collect(child) }
            for child in item.array { collect(child) }
        }
        collect(entry)
        guard !references.isEmpty else { return entry }
        return .object(entry.object.merging(["$defs": .object(references)]) { current, _ in current })
    }

    private func accepts(_ value: OCValue, at schema: OCValue, depth: Int) -> Bool {
        guard depth < 128 else { return false }
        if let boolean = schema.bool { return boolean }
        if schema["$ref"].string != nil {
            let definition = resolving(schema)
            guard definition != .null, accepts(value, at: definition, depth: depth + 1) else { return false }
        }
        if let type = schema["type"].string, !matches(type, value) { return false }
        if let constant = schema.object["const"], value != constant { return false }
        if case let .array(allowed) = schema["enum"], !allowed.contains(value) { return false }
        if case let .array(branches) = schema["anyOf"],
           !branches.contains(where: { accepts(value, at: $0, depth: depth + 1) }) { return false }
        if !schema["allOf"].array.allSatisfy({ accepts(value, at: $0, depth: depth + 1) }) { return false }

        switch value {
        case let .object(map):
            guard schema["required"].array.allSatisfy({ $0.string.map { map[$0] != nil } ?? false }) else { return false }
            let properties = schema["properties"].object
            let additional = schema.object["additionalProperties"] ?? .bool(true)
            return map.allSatisfy { key, child in
                accepts(child, at: properties[key] ?? additional, depth: depth + 1)
            }
        case .array, .settingRows:
            guard let itemSchema = schema.object["items"] else { return true }
            return value.array.allSatisfy { accepts($0, at: itemSchema, depth: depth + 1) }
        case let .string(text):
            if let pattern = schema["pattern"].string,
               text.range(of: pattern, options: .regularExpression) == nil { return false }
            if schema["format"] == "uri" {
                guard let url = URL(string: text, encodingInvalidCharacters: false), url.scheme != nil else { return false }
            }
        case let .number(number):
            if case let .number(minimum) = schema["minimum"], number < minimum { return false }
            if case let .number(maximum) = schema["maximum"], number > maximum { return false }
            if case let .number(minimum) = schema["exclusiveMinimum"], number <= minimum { return false }
            if case let .number(maximum) = schema["exclusiveMaximum"], number >= maximum { return false }
        default:
            break
        }
        return true
    }

    private func matches(_ type: String, _ value: OCValue) -> Bool {
        switch (type, value) {
        case ("integer", let .number(number)):
            var input = number
            var rounded = Decimal()
            NSDecimalRound(&rounded, &input, 0, .down)
            return number == rounded
        case ("object", .object), ("array", .array), ("array", .settingRows), ("string", .string),
             ("number", .number), ("boolean", .bool), ("null", .null):
            return true
        default:
            return false
        }
    }
}

/// A field editor proposes a sparse change against the bytes originally read
/// from OpenCode. Existing secrets are projected out of its SwiftUI controls.
struct OCSettingsEdit: Sendable {
    let file: OCFile
    let key: String
    let original: OCValue?

    init(file: OCFile, key: String) throws {
        self.file = file
        self.key = key
        original = try file.document.value.object[key]
    }

    var visibleValue: OCValue? { original.map { Self.mask($0, at: [key]) } }
    var hasProtectedValues: Bool { original != visibleValue }
    /// The controls show each row of a list, with only the secret parts of a row hidden.
    var controlValue: OCValue? { original.map { Self.mask($0, at: [key], rows: true) } }

    /// The owner changed each value in a control of its own, so a hidden one may be replaced or removed.
    /// Text edits don't get that: a placeholder is too easily lost there.
    enum Source { case text, controls }

    /// Whether a value typed at this place is kept out of sight.
    static func isSecret(at path: [String]) -> Bool { protected("value", at: path) }

    /// The entry without anything secret, only to say that a project doesn't use it.
    static func switchedOff(_ entry: OCValue) -> OCValue? {
        var off: [String: OCValue] = ["disabled": true]
        off["type"] = entry.object["type"]
        if let address = entry["url"].string {
            guard var url = URLComponents(string: address), url.host != nil else { return nil }
            url.user = nil
            url.password = nil
            url.query = nil
            url.fragment = nil
            off["url"] = url.string.map(OCValue.string)
        }
        off["command"] = entry["command"].array.first.map { .array([$0]) }
        return .object(off)
    }

    func updatedBytes(_ draft: OCValue?, schema: OCSettingsSchema, from source: Source = .text) throws -> Data? {
        guard let definition = schema.properties[key] else { throw OCError("OpenCode does not define this setting.") }
        let value = switch source {
        case .text: try Self.restore(draft, original: original, at: [key])
        case .controls: try draft.map { try Self.filling($0, from: original, at: [key]) }
        }
        guard original != value else { return nil }
        if key == "experimental" {
            for (name, metadata) in OCExperimentMeta.catalog where metadata.isReadOnly &&
                original?.object[name] != value?.object[name] {
                throw OCError("Leave release-managed experiments unchanged.")
            }
        }
        if let value, !schema.accepts(value, at: definition) {
            throw OCError("This value does not match the OpenCode schema. Check the value format.")
        }
        guard definition["readOnly"].bool != true else { throw OCError("This setting is read only.") }
        var bytes = file.original ?? Data()
        for (path, replacement) in Self.changes(from: original, to: value, at: [key]) {
            bytes = try OCJSONDocument(bytes).editing(path, value: replacement)
        }
        return bytes
    }

    func save(_ bytes: Data, api: OCAPI, project: String?) async throws -> OCFile {
        // Check the selected document as well as its bytes. A new JSONC file
        // can take precedence over an unchanged JSON document.
        let current = try await OCGlobalConfig(api: api).file(project: project)
        guard current == file else { throw OCError("The file changed on the host.", status: 409) }
        return try await file.write(bytes, api: api)
    }

    private static func changes(from before: OCValue?, to after: OCValue?, at path: [String]) -> [([String], OCValue?)] {
        guard before != after else { return [] }
        guard case let .object(previous) = before, case let .object(next) = after else { return [(path, after)] }
        return Set(previous.keys).union(next.keys).sorted().flatMap { key in
            changes(from: previous[key], to: next[key], at: path + [key])
        }
    }

    private static let secretError = OCError("Protected values are hidden. Keep their entries and leave their null placeholders in place.")
    private static let secretNames: Set<String> = [
        "authorization", "proxyauthorization", "apikey", "accesskey", "accesskeyid",
        "secretaccesskey", "clientsecret", "password", "passwd", "passphrase", "privatekey", "secret",
        "token", "authtoken", "accesstoken", "refreshtoken", "idtoken", "sessiontoken",
        "bearertoken", "credential", "credentials", "secretkey", "cookie", "setcookie",
        "signature", "xamzsignature", "xamzcredential", "xgoogsignature", "xgoogcredential"
    ]

    private static func normalized(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func credentialName(_ value: String) -> Bool {
        let name = normalized(value)
        return secretNames.contains(name) || ["apikey", "apisecret", "accesstoken", "authtoken", "password", "passphrase",
            "clientsecret", "privatekey", "refreshtoken", "secretkey"].contains { name.hasSuffix($0) }
    }

    private static func containsCredential(_ value: OCValue, at path: [String]) -> Bool {
        if protected(value, at: path) { return true }
        switch value {
        case let .object(children):
            return children.contains { name, child in containsCredential(child, at: path + [name]) }
        case let .array(items):
            return items.contains { containsCredential($0, at: path + ["[]"]) }
        default: return false
        }
    }

    /// identities.<name>.token says which token to use. Anything else there stays hidden.
    private static func isIdentityTokenSelector(_ value: OCValue, at path: [String]) -> Bool {
        path.count == 3 && path.first == "identities" && path.last == "token" && ["access", "id"].contains(value.string)
    }

    private static func protected(_ value: OCValue, at path: [String]) -> Bool {
        guard let name = path.last else { return false }
        let leaf = normalized(name)
        let parent = path.dropLast().last.map(normalized)
        if path.count > 1, !isIdentityTokenSelector(value, at: path),
           credentialName(name) || leaf == "key" && (path.first == "providers" || parent == "auth") {
            return true
        }
        // The names stay visible, so an owner can tell which value to replace.
        if let parent, name != "[]", ["headers", "environment", "env"].contains(parent), value.string != nil { return true }
        if let text = value.string {
            if text.lowercased().hasPrefix("bearer ") { return true }
            if let url = URLComponents(string: text), url.scheme != nil, url.host != nil,
               url.user != nil || url.password != nil
               || url.queryItems?.contains(where: { credentialName($0.name) || normalized($0.name) == "key" }) == true { return true }
        }
        if path.first == "mcp", leaf == "command", case let .array(args) = value {
            return args.contains {
                guard let argument = $0.string, argument.hasPrefix("-") || argument.contains("="),
                      let name = argument.split(separator: "=", maxSplits: 1).first else { return false }
                return credentialName(String(name))
            }
        }
        return false
    }

    private static func mask(_ value: OCValue, at path: [String], rows: Bool = false) -> OCValue {
        if protected(value, at: path) { return .null }
        switch value {
        case let .object(map):
            return .object(Dictionary(uniqueKeysWithValues: map.map { name, child in
                (name, mask(child, at: path + [name], rows: rows))
            }))
        case .array(let items) where containsCredential(value, at: path):
            guard rows, items.allSatisfy({ if case .object = $0 { true } else { false } }) else { return .null }
            return .settingRows(items.enumerated().map { index, item in
                let origin = path + [String(index)]
                return OCValue.SettingRow(value: mask(item, at: origin, rows: true), originalPath: origin)
            })
        default:
            return value
        }
    }

    /// Puts the hidden values back that are still marked as hidden.
    private static func filling(_ draft: OCValue, from original: OCValue?, at path: [String]) throws -> OCValue {
        switch draft {
        case .null: return original ?? .null
        case .object(let next):
            let previous = original?.object ?? [:]
            return .object(Dictionary(uniqueKeysWithValues: try next.map { name, child in
                (name, try filling(child, from: previous[name], at: path + [name]))
            }))
        case .settingRows(let rows):
            let originals = original?.array ?? []
            var used = Set<Int>()
            return .array(try rows.map { row in
                guard let origin = row.originalPath else {
                    guard !hides(row.value) else { throw unclearError }
                    return try filling(row.value, from: nil, at: path + ["[]"])
                }
                guard origin.dropLast().elementsEqual(path), let name = origin.last, let index = Int(name),
                      originals.indices.contains(index), used.insert(index).inserted else { throw unclearError }
                return try filling(row.value, from: originals[index], at: origin)
            })
        case .array(let rows):
            if let original, case .array = original, containsCredential(original, at: path), rows.contains(where: hides) {
                throw unclearError
            }
            return .array(try rows.map { try filling($0, from: nil, at: path + ["[]"]) })
        default: return draft
        }
    }

    private static func hides(_ value: OCValue) -> Bool {
        value == .null || value.object.values.contains(where: hides) || value.array.contains(where: hides)
    }

    private static let unclearError = OCError("Can’t match a hidden key to its row. Reopen the setting or enter the key again.")

    private static func restore(_ draft: OCValue?, original: OCValue?, at path: [String]) throws -> OCValue? {
        if let original, mask(original, at: path) == .null, original != .null {
            guard draft == .null else { throw secretError }
            return original
        }
        guard let draft else {
            if let original, containsCredential(original, at: path) { throw secretError }
            return nil
        }
        guard !protected(draft, at: path) else {
            if draft == .null, original == .null { return original }
            throw secretError
        }
        if case let .object(next) = draft {
            let previous = original?.object ?? [:]
            var result: [String: OCValue] = [:]
            for name in Set(next.keys).union(previous.keys) {
                result[name] = try restore(next[name], original: previous[name], at: path + [name])
            }
            return .object(result)
        }
        if containsCredential(draft, at: path) || (original.map { containsCredential($0, at: path) } ?? false) {
            throw secretError
        }
        return draft
    }
}

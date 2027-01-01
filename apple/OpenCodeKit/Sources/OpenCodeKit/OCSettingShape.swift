import Foundation

/// What a setting can hold, read from OpenCode's own schema, so that each one gets a fitting control.
enum OCSettingShape {
    case flag
    case choice([String])
    /// Any number of a fixed set.
    case choices([String])
    case model
    case number
    case text(suggestions: [String])
    case texts
    case fields([OCSettingField])
    /// Named entries that all look the same.
    case entries(OCValue)
    /// An ordered list whose rows all look the same.
    case items(OCValue)
    case oneOf([OCSettingBranch])
    /// OpenCode passes these values on without describing them.
    case anything

    /// One row on a page. The others need a page or a section.
    var isLeaf: Bool {
        switch self {
        case .flag, .choice, .model, .number, .text: true
        default: false
        }
    }
}

struct OCSettingField: Identifiable {
    let name: String
    let schema: OCValue
    let required: Bool
    var id: String { name }
}

struct OCSettingBranch: Identifiable {
    let id: Int
    let title: String
    let schema: OCValue
    /// The branch is this one value.
    let fixed: OCValue?
    /// Values that tell this kind of object from the others.
    let tags: [String: OCValue]
}

extension OCSettingsSchema {
    func shape(_ schema: OCValue) -> OCSettingShape {
        if schema["$ref"] == "#/$defs/Config.ModelShort" { return .model }
        let schema = resolving(schema)
        if !schema["anyOf"].array.isEmpty { return union(schema["anyOf"].array) }
        let choices = schema["enum"].array.compactMap(\.string)
        if !choices.isEmpty { return .choice(choices) }
        switch schema["type"].string {
        case "boolean": return .flag
        case "integer", "number": return .number
        case "string": return .text(suggestions: [])
        case "array":
            return switch shape(schema["items"]) {
            case .choice(let choices): .choices(choices)
            case .text: .texts
            default: .items(schema["items"])
            }
        case "object":
            let fields = schema["properties"].object
            if !fields.isEmpty {
                let required = Set(schema["required"].array.compactMap(\.string))
                return .fields(OCSettingWords.sorted(Array(fields.keys)).map {
                    OCSettingField(name: $0, schema: fields[$0] ?? .null, required: required.contains($0))
                })
            }
            if case .object = schema["additionalProperties"] { return .entries(schema["additionalProperties"]) }
            return .entries(.object([:]))
        default: return .anything
        }
    }

    private func union(_ choices: [OCValue]) -> OCSettingShape {
        if choices.contains(where: { $0["$ref"] == "#/$defs/Config.ModelShort" }) { return .model }
        let resolved = choices.map(resolving)
        if resolved.allSatisfy({ $0["type"] == "string" || !$0["enum"].array.compactMap(\.string).isEmpty }) {
            return .text(suggestions: resolved.flatMap { $0["enum"].array.compactMap(\.string) })
        }
        var branches: [OCSettingBranch] = []
        func add(_ title: String, _ schema: OCValue, fixed: OCValue? = nil, tags: [String: OCValue] = [:]) {
            branches.append(.init(id: branches.count, title: title, schema: schema, fixed: fixed, tags: tags))
        }
        for choice in resolved {
            if choice["type"] == "boolean" {
                for on in [true, false] where choice["enum"] == .null || choice["enum"].array.contains(.bool(on)) {
                    add(on ? String(localized: "On") : String(localized: "Off"), choice, fixed: .bool(on))
                }
                continue
            }
            let fixed = tags(choice)
            // An object with nothing to fill in is a plain choice, such as {"disabled": true} for Off.
            let plain = !fixed.isEmpty && choice["properties"].object.count == fixed.count
            add(OCSettingWords.branch(choice, tags: fixed, besides: resolved.contains { $0["type"] == "object" }), choice, fixed: plain ? .object(fixed) : nil, tags: fixed)
        }
        return .oneOf(branches)
    }

    /// Properties with only one possible value.
    func tags(_ schema: OCValue) -> [String: OCValue] {
        let required = Set(schema["required"].array.compactMap(\.string))
        return schema["properties"].object.reduce(into: [:]) { found, item in
            let field = resolving(item.value)
            guard required.contains(item.key) else { return }
            if let constant = field.object["const"] { found[item.key] = constant }
            else if field["enum"].array.count == 1 { found[item.key] = field["enum"].array.first }
        }
    }

    /// The branch a value belongs to, also while the value is still incomplete.
    func branch(of value: OCValue, in branches: [OCSettingBranch]) -> OCSettingBranch? {
        if let exact = branches.first(where: { $0.fixed == value }) { return exact }
        let open = branches.filter { $0.fixed == nil }
        if let whole = open.first(where: { accepts(value, at: $0.schema) }) { return whole }
        let alike = open.filter { branch in
            switch (value, branch.schema["type"].string) {
            case (.object(let map), "object"): branch.tags.allSatisfy { map[$0.key] == $0.value }
            case (.array, "array"), (.settingRows, "array"), (.string, "string"), (.number, "number"), (.number, "integer"): true
            default: false
            }
        }
        return alike.max { left, right in
            let names = Set(value.object.keys)
            return names.intersection(left.schema["properties"].object.keys).count
                < names.intersection(right.schema["properties"].object.keys).count
        }
    }

    /// The first value for a new entry, or after a change of kind. What still fits stays.
    func start(_ schema: OCValue, keeping old: OCValue? = nil) -> OCValue {
        let schema = resolving(schema)
        if let first = schema["anyOf"].array.first {
            // The fullest kind first, and a service on the web before a program on the server.
            if case .oneOf(let branches) = shape(schema),
               let branch = branches.first(where: { $0.tags["type"] == "remote" })
                ?? branches.first(where: { $0.fixed == nil && $0.schema["type"] == "object" })
                ?? branches.first(where: { $0.fixed == nil }) ?? branches.first {
                return branch.fixed ?? start(branch.schema, keeping: old)
            }
            return start(first, keeping: old)
        }
        if let allowed = schema["enum"].array.first {
            if let old, accepts(old, at: schema) { return old }
            return allowed
        }
        switch schema["type"].string {
        case "object":
            let fields = schema["properties"].object
            var result = old?.object.filter { name, _ in fields.isEmpty || fields[name] != nil } ?? [:]
            for (name, value) in tags(schema) { result[name] = value }
            // Seed required fields so a custom branch stays distinct from a fixed value such as Off.
            for name in schema["required"].array.compactMap(\.string) where result[name] == nil {
                if let field = fields[name] {
                    let resolved = resolving(field)
                    if resolved["type"] == "string", resolved["enum"].array.isEmpty { result[name] = .string("") }
                    if resolved["type"] == "array" { result[name] = .array([]) }
                }
            }
            return .object(result)
        case "array": return old.flatMap { $0.array.isEmpty ? nil : $0 } ?? .array([])
        case "boolean": return .bool(true)
        case "integer", "number": return .number(schema["minimum"].int.map { Decimal(max($0, 1)) } ?? 1)
        default: return .string(old?.string ?? "")
        }
    }

    /// What is still missing before OpenCode would read the value. It skips an entry it can't read without saying so.
    func problem(_ value: OCValue, at schema: OCValue, named name: String) -> String? {
        // A hidden value is there, and OpenCode has already read it.
        if value == .null { return nil }
        let raw = schema
        let schema = resolving(raw)
        if !schema["anyOf"].array.isEmpty {
            if case .oneOf(let branches) = shape(raw) {
                guard let found = branch(of: value, in: branches) else { return invalid(name) }
                return found.fixed == nil ? problem(value, at: found.schema, named: name) : nil
            }
            return accepts(value, at: raw) ? nil : invalid(name)
        }
        switch value {
        case .object(let map):
            let fields = schema["properties"].object
            for required in OCSettingWords.sorted(schema["required"].array.compactMap(\.string)) {
                let title = OCSettingWords.title(required, in: nil)
                guard let given = map[required] else { return String(localized: "\(title) is missing.") }
                if given == "" || given == .array([]) { return String(localized: "\(title) is empty.") }
            }
            for key in map.keys.sorted() {
                guard let field = fields[key] ?? schema.object["additionalProperties"], case .object = field else { continue }
                let title = fields[key] == nil ? key : OCSettingWords.title(key, in: nil)
                if let found = map[key].flatMap({ problem($0, at: field, named: title) }) { return found }
            }
            // Hidden values are missing here, so the whole object is checked when it is saved.
            return nil
        case .array, .settingRows:
            for item in value.array { if let found = problem(item, at: schema["items"], named: name) { return found } }
            return nil
        default:
            return accepts(value, at: raw) ? nil : invalid(name)
        }
    }

    private func invalid(_ name: String) -> String { String(localized: "OpenCode can’t read this value for \(name).") }
}

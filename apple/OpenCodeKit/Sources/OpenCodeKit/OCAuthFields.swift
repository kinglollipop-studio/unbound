import SwiftUI

struct OCAuthFields: View {
    let fields: [OCValue]
    @Binding var answers: [String: OCValue]
    @Environment(\.duetPalette) private var palette

    var body: some View {
        if Self.hasValidFieldOrder(fields) {
            let values = Self.values(fields, answers: answers)
            ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                if let key = field["key"].string, Self.active(field, values: values) {
                    VStack(alignment: .leading, spacing: 5) {
                        input(field, key: key)
                        if let hint = OCIntegrationAuth.display(field["description"].string, limit: 600) {
                            Text(hint).font(.footnote).foregroundStyle(palette.muted)
                        }
                    }
                }
            }
        } else {
            Text("This sign-in form can’t be shown, because OpenCode sent it incomplete.")
                .font(.footnote).foregroundStyle(palette.warn)
        }
    }

    @ViewBuilder private func input(_ field: OCValue, key: String) -> some View {
        let title = OCIntegrationAuth.display(field["title"].string) ?? key
        let options = field["options"].array
        switch field["type"].string {
        case "external":
            if let url = Self.externalURL(field) {
                OCAuthExternalStep(url: url, title: title, key: key, answers: $answers)
                    .id(url)
            } else {
                Text("OpenCode sent a sign-in link that isn’t safe to open.")
                    .font(.footnote).foregroundStyle(palette.warn)
            }
        case "boolean":
            Toggle(title, isOn: Binding(
                get: { (answers[key] ?? field["default"]).bool ?? false },
                set: { answers[key] = .bool($0) }
            ))
        case "multiselect":
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold))
                ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                    if let value = option["value"].string {
                        Toggle(option["label"].string ?? value, isOn: Binding(
                            get: { (answers[key] ?? field["default"]).array.contains(.string(value)) },
                            set: { wanted in
                                var selected = (answers[key] ?? field["default"]).array.filter { $0 != .string(value) }
                                if wanted { selected.append(.string(value)) }
                                answers[key] = .array(selected)
                            }
                        ))
                    }
                }
            }
        case "string" where !options.isEmpty && field["custom"].bool != true:
            Picker(title, selection: Binding(
                get: { (answers[key] ?? field["default"]).string ?? "" }, set: { answers[key] = .string($0) }
            )) {
                Text("Choose").tag("")
                ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                    if let value = option["value"].string { Text(option["label"].string ?? value).tag(value) }
                }
            }
        case "number", "integer", "string":
            Text(title).font(.subheadline.weight(.semibold))
            TextField(field["placeholder"].string ?? title, text: Binding(
                get: { Self.text(answers[key] ?? field["default"]) }, set: { answers[key] = .string($0) }
            )).textFieldStyle(.roundedBorder)
                .accessibilityLabel(title)
        default:
            Text("This sign-in asks for something Unbound can’t show yet.")
                .font(.footnote).foregroundStyle(palette.warn)
        }
    }

    private static func text(_ value: OCValue) -> String {
        if case let .number(number) = value { return NSDecimalNumber(decimal: number).stringValue }
        return value.string ?? ""
    }

    private static func externalURL(_ field: OCValue) -> URL? {
        OCIntegrationAuth.httpsURL(field["url"].string)
    }

    private static func active(_ field: OCValue, values: [String: OCValue]) -> Bool {
        if field["type"].string == "external" { return true }
        return field["hidden"].bool != true && field["when"].array.allSatisfy { condition in
            guard let key = condition["key"].string, let value = values[key], value != .null else { return false }
            let match = if case let .array(selected) = value { selected.contains(condition["value"]) }
                else { value == condition["value"] }
            if condition["op"].string == "eq" { return match }
            if condition["op"].string == "neq" { return !match }
            return false
        }
    }

    /// OpenCode only permits conditions on earlier input fields.
    static func hasValidFieldOrder(_ fields: [OCValue]) -> Bool {
        var keys = Set<String>()
        var inputs = Set<String>()
        for field in fields {
            guard let key = field["key"].string, !key.isEmpty, keys.insert(key).inserted else { return false }
            if field["type"].string == "external" { continue }
            for condition in field["when"].array {
                guard let dependency = condition["key"].string, inputs.contains(dependency) else { return false }
            }
            inputs.insert(key)
        }
        return true
    }

    private static func values(_ fields: [OCValue], answers: [String: OCValue]) -> [String: OCValue] {
        var values: [String: OCValue] = [:]
        for field in fields {
            guard let key = field["key"].string else { continue }
            let raw = answers[key] ?? field["default"]
            let value = scalar(raw, type: field["type"].string)
            if active(field, values: values) || field["hidden"].bool == true, let value {
                values[key] = value
            }
        }
        return values
    }

    private static func scalar(_ value: OCValue, type: String?) -> OCValue? {
        switch type {
        case "string":
            guard let text = value.string, !text.isEmpty else { return nil }
            return value
        case "boolean":
            return .bool(value.bool ?? false)
        case "number", "integer":
            let raw = text(value)
            if type == "integer" {
                guard let number = Int(raw) else { return nil }
                return .number(Decimal(number))
            }
            guard let number = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
                  Double(raw)?.isFinite == true else { return nil }
            return .number(number)
        case "multiselect":
            return value.array.isEmpty ? nil : .array(value.array)
        default:
            return nil
        }
    }

    static func submission(_ fields: [OCValue], answers: [String: OCValue]) -> [String: OCValue]? {
        guard hasValidFieldOrder(fields) else { return nil }
        let values = values(fields, answers: answers)
        var payload: [String: OCValue] = [:]
        for field in fields where active(field, values: values) {
            guard let key = field["key"].string, let type = field["type"].string else { return nil }
            if type == "external" {
                guard externalURL(field) != nil, answers[key] == .bool(true) else { return nil }
                payload[key] = .bool(true)
                continue
            }
            guard ["string", "boolean", "number", "integer", "multiselect"].contains(type) else { return nil }
            if let value = values[key] {
                payload[key] = value
            } else if field["required"].bool == true || answers[key].map({ !text($0).isEmpty }) == true {
                return nil
            }
        }
        return payload
    }
}

struct OCAuthExternalStep: View {
    let url: URL
    let title: String
    let key: String
    @Binding var answers: [String: OCValue]
    @Environment(\.openURL) private var openURL
    @State private var didOpen = false
    @State private var openFailed = false
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button(title) {
            openURL(url) { accepted in
                openFailed = !accepted
                if accepted { didOpen = true }
            }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Color.accentColor)
        .accessibilityAddTraits(.isLink)
        Toggle("I finished this step", isOn: Self.acknowledgment(key: key, didOpen: didOpen, answers: $answers))
            .disabled(!didOpen)
        if openFailed {
            Text("Couldn’t open this sign-in link.")
                .font(.footnote).foregroundStyle(palette.warn)
        }
    }

    static func acknowledgment(key: String, didOpen: Bool, answers: Binding<[String: OCValue]>) -> Binding<Bool> {
        Binding(
            get: { answers.wrappedValue[key] == .bool(true) },
            set: { checked in answers.wrappedValue[key] = didOpen && checked ? .bool(true) : nil }
        )
    }
}

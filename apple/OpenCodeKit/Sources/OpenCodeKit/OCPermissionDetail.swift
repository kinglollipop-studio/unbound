import Foundation

/// One labelled value of a permission request.
struct OCPermissionDetail: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let value: String
    var isCode = false

    /// What a connected tool was asked to do, one row for each value, in full.
    static func input(_ metadata: OCValue) -> [Self] {
        metadata["input"].object.sorted { $0.key < $1.key }.compactMap { key, value in
            argument(value, key: key, id: "input.\(key)")
        }
    }

    /// The other details, without what the sheet already shows elsewhere.
    static func other(_ metadata: OCValue, resources: [String]) -> [Self] {
        var shown: Set = ["description", "diff"]
        if !input(metadata).isEmpty { shown.insert("input") }
        return metadata.object.sorted { $0.key < $1.key }.compactMap { key, value in
            guard !shown.contains(key) else { return nil }
            if key == "input", let row = argument(value, key: key, id: key), row.isCode { return row }
            guard let text = text(value), !resources.contains(text) else { return nil }
            return Self(id: key, label: label(key), value: text,
                        isCode: isNested(value) || text.contains("\n") || text.contains("/"))
        }
    }

    private static func argument(_ value: OCValue, key: String, id: String) -> Self? {
        // Quotes and escapes make whitespace visible, and an empty value can be intentional.
        let padded = value.string.map { $0 != $0.trimmingCharacters(in: .whitespacesAndNewlines) } == true
        let readable = padded ? nil : text(value)
        guard let contents = readable ?? (try? value.json()) else { return nil }
        return Self(id: id, label: label(key), value: contents, isCode: readable == nil || isNested(value))
    }

    private static func isNested(_ value: OCValue) -> Bool {
        switch value {
        case .array(let list): !list.isEmpty && lines(list) == nil
        case .object: true
        default: false
        }
    }

    /// One line for each item of a simple list. A list whose items could be mistaken for more or fewer stays code.
    private static func lines(_ list: [OCValue]) -> [String]? {
        let items = list.compactMap { item -> String? in
            guard case .string(let string) = item, !string.isEmpty, !string.contains(where: \.isNewline),
                  string == string.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            return string
        }
        return items.count == list.count ? items : nil
    }

    private static func label(_ key: String) -> String {
        var words: [String] = []
        var current = ""
        for ch in key {
            if ch == "_" || ch == "-" {
                if !current.isEmpty { words.append(current); current = "" }
            } else if ch.isUppercase, let last = current.last, last.isLowercase {
                words.append(current)
                current = String(ch)
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.allSatisfy(\.isUppercase) ? $0 : $0.capitalized }.joined(separator: " ")
    }

    private static func text(_ value: OCValue) -> String? {
        switch value {
        case .null, .settingRows: return nil
        case .bool(let flag): return flag ? "Yes" : "No"
        case .number(let number): return "\(number)"
        case .string(let string):
            let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        case .array(let list):
            if list.isEmpty { return nil }
            return lines(list)?.joined(separator: "\n") ?? (try? value.json(pretty: true))
        case .object(let map): return map.isEmpty ? nil : try? value.json(pretty: true)
        }
    }
}

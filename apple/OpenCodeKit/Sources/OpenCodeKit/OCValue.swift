import Foundation

/// OpenCode has extensible response objects, including user-defined plugin fields.
enum OCValue: Sendable, Equatable, Codable, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral {
    case null, bool(Bool), number(Decimal), string(String), array([OCValue]), object([String: OCValue])
    // Keep row origins beside their masked values until the settings editor can restore the keys.
    case settingRows([SettingRow])

    struct SettingRow: Sendable, Equatable {
        var value: OCValue
        let originalPath: [String]?
    }

    init(stringLiteral value: String) { self = .string(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .number(Decimal(value)) }
    init(arrayLiteral elements: Self...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, OCValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }

    subscript(key: String) -> Self {
        get { object[key] ?? .null }
        set { var result = object; result[key] = newValue; self = .object(result) }
    }

    var string: String? { if case let .string(value) = self { value } else { nil } }
    var bool: Bool? { if case let .bool(value) = self { value } else { nil } }
    var decimal: Decimal? { if case let .number(value) = self { value } else { nil } }
    var int: Int? {
        guard case let .number(number) = self, number >= Decimal(Int.min), number <= Decimal(Int.max) else { return nil }
        let i = NSDecimalNumber(decimal: number).intValue
        return Decimal(i) == number ? i : nil
    }
    var array: [Self] {
        switch self {
        case .array(let value): value
        case .settingRows(let rows): rows.map(\.value)
        default: []
        }
    }
    var object: [String: Self] { if case let .object(value) = self { value } else { [:] } }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let value = try? c.decode(Bool.self) { self = .bool(value) }
        else if let value = try? c.decode(String.self) { self = .string(value) }
        else if let value = try? c.decode(Decimal.self), value.isFinite { self = .number(value) }
        else if let value = try? c.decode([Self].self) { self = .array(value) }
        else { self = .object(try c.decode([String: Self].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let value): try c.encode(value)
        case .string(let value): try c.encode(value)
        case .number(let value): try c.encode(value)
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        case .settingRows: throw OCError("Check the setting before saving.")
        }
    }

    func json(pretty: Bool = false) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

import Foundation

/// Read JSON with comments. A form edit splices only its named field into the
/// source, retaining the user's formatting, comments and unrelated options.
struct OCJSONDocument {
    let value: OCValue
    let bytes: Data
    private let root: Node

    private struct Entry {
        let key: String
        let start: Int
        let value: Node
        let comma: Int?
    }
    private struct Node {
        let range: Range<Int>
        let value: OCValue
        let fields: [Entry]
    }

    private static let invalid = OCError("Check the configuration for invalid JSON or repeated keys before saving.")
    private struct Reader {
        let source: [UInt8]
        var at = 0
        var byte: UInt8? { at < source.count ? source[at] : nil }

        mutating func skip() throws {
            while let c = byte {
                if c == 32 || c == 9 || c == 10 || c == 13 { at += 1; continue }
                guard c == 47, at + 1 < source.count else { return }
                if source[at + 1] == 47 {
                    at += 2
                    while let b = byte, b != 10 && b != 13 { at += 1 }
                } else if source[at + 1] == 42 {
                    at += 2
                    while at + 1 < source.count, source[at] != 42 || source[at + 1] != 47 { at += 1 }
                    guard at + 1 < source.count else { throw invalid }
                    at += 2
                } else { throw invalid }
            }
        }

        mutating func scalar() throws -> OCValue {
            let start = at
            if byte == 34 {
                at += 1
                while let c = byte, c != 34 { at += c == 92 ? 2 : 1 }
                guard byte == 34 else { throw invalid }
                at += 1
            } else {
                while let c = byte, ![9, 10, 13, 32, 44, 47, 93, 125].contains(c) { at += 1 }
            }
            guard start < at, let v = try? JSONDecoder().decode(OCValue.self, from: Data(source[start..<at])) else {
                throw invalid
            }
            return v
        }

        mutating func parse(_ depth: Int = 0) throws -> Node {
            guard depth < 128 else { throw invalid }
            try skip()
            let start = at
            guard byte == 123 || byte == 91 else {
                let v = try scalar()
                return Node(range: start..<at, value: v, fields: [])
            }
            let object = byte == 123
            let end: UInt8 = object ? 125 : 93
            at += 1
            try skip()
            var fields: [Entry] = []
            var pairs: [String: OCValue] = [:]
            while byte != end {
                let key: String
                let offset = at
                if object {
                    guard byte == 34, let k = try scalar().string, pairs[k] == nil else { throw invalid }
                    key = k
                    try skip()
                    guard byte == 58 else { throw invalid }
                    at += 1
                } else { key = String(fields.count) }
                let item = try parse(depth + 1)
                if object { pairs[key] = item.value }
                try skip()
                fields.append(Entry(key: key, start: offset, value: item, comma: byte == 44 ? at : nil))
                if byte == end { break }
                guard byte == 44 else { throw invalid }
                at += 1
                try skip()
            }
            at += 1
            return Node(range: start..<at, value: object ? .object(pairs) : .array(fields.map(\.value.value)), fields: fields)
        }
    }

    init(_ bytes: Data) throws {
        var reader = Reader(source: Array(bytes))
        if reader.source.starts(with: [239,187,191]) { reader.at = 3 }
        try reader.skip()
        let node: Node
        if reader.byte == nil {
            node = Node(range: reader.at..<reader.at, value: [:], fields: [])
        } else {
            node = try reader.parse()
            try reader.skip()
        }
        guard reader.byte == nil, case .object = node.value else { throw Self.invalid }
        value = node.value
        root = node
        self.bytes = bytes
    }

    /// What to remove so that a setting leaves no empty objects behind.
    static func removal(of path: [String], in configured: OCValue) -> [String] {
        var path = path
        while path.count > 1, let key = path.last {
            let parent = path.dropLast().reduce(configured) { $0[$1] }.object
            guard parent.count == 1, parent[key] != nil else { break }
            path.removeLast()
        }
        return path
    }

    func editing(_ path: [String], value replacement: OCValue?) throws -> Data {
        guard let leaf = path.last, !path.contains("") else { throw Self.invalid }
        var node = root
        var result = Data(bytes)
        for (depth, key) in path.enumerated() {
            guard case .object = node.value else { throw Self.invalid }
            let indent = String(repeating: "  ", count: depth)
            if let field = node.fields.first(where: { $0.key == key }) {
                if depth != path.count - 1 { node = field.value; continue }
                if let replacement {
                    if field.value.value == replacement { return bytes }
                    result.replaceSubrange(field.value.range, with: try replacement.json(pretty: true).utf8)
                } else {
                    if let comma = field.comma { result.remove(at: comma) }
                    result.removeSubrange(field.start..<field.value.range.upperBound)
                    if field.comma == nil, let previous = node.fields.dropLast().last?.comma {
                        result.remove(at: previous)
                    }
                }
            } else {
                guard var item = replacement else { return bytes }
                for inner in path.dropFirst(depth + 1).reversed() { item = .object([inner:item]) }
                let label = try OCValue.string(key).json()
                let formatted = try item.json(pretty: true).replacingOccurrences(of: "\n", with: "\n\(indent)  ")
                let property = "\(label): \(formatted)"
                if node.range.isEmpty {
                    if !result.isEmpty { result.append(10) }
                    result.append(contentsOf: "{\n  \(property)\n}\n".utf8)
                } else {
                    let suffix = node.fields.isEmpty ? "\n\(indent)" : ","
                    let text = "\n\(indent)  \(property)\(suffix)"
                    result.insert(contentsOf: text.utf8, at: node.range.lowerBound + 1)
                }
            }
            let actual = try Self(result).value
            guard path.dropLast().reduce(actual, { $0[$1] }).object[leaf] == replacement else { throw Self.invalid }
            return result
        }
        throw Self.invalid
    }
}

extension OCJSONDocument {
    /// Edit one array member without re-encoding another plugin's options.
    /// Source comments, including comments after a comma, remain byte-for-byte intact.
    func appending(_ item: OCValue, to path: [String], marker: String? = nil) throws -> Data {
        guard let node = try arrayNode(path) else {
            if marker == nil { return try editing(path, value: .array([item])) }
            let created = try Self(editing(path, value: .array([])))
            return try created.appending(item, to: path, marker: marker)
        }
        guard case .array(var list) = node.value else { throw Self.invalid }
        let encoded = try Self.markedEncoding(item, marker: marker)
        var result = bytes
        let end = node.range.upperBound - 1
        if let last = node.fields.last {
            let trailing = last.comma != nil
            let before = bytes[node.range.lowerBound + 1..<end]
            let multiline = before.contains(10)
            var start = end
            while start > node.range.lowerBound + 1, [9, 10, 13, 32].contains(bytes[start-1]) { start -= 1 }
            let indent = multiline ? String(repeating:"  ",count:path.count + 1) : " "
            let added = (multiline ? "\n" : "") + indent + encoded + (trailing ? "," : "")
            result.insert(contentsOf:added.utf8,at:start)
            if !trailing { result.insert(44,at:last.value.range.upperBound) }
        } else {
            result.insert(contentsOf: encoded.utf8, at: end)
        }
        list.append(item)
        try verify(result,path:path,values:list)
        return result
    }

    /// Insert one array member before `index` without re-encoding the rest of the array.
    func inserting(_ item: OCValue, at index: Int, in path: [String]) throws -> Data {
        guard let node = try arrayNode(path) else {
            guard index == 0 else { throw Self.invalid }
            return try appending(item, to: path)
        }
        guard case .array(var list) = node.value, (0...list.count).contains(index) else { throw Self.invalid }
        guard index < list.count else { return try appending(item, to: path) }
        let offset = node.fields[index].start
        var lineStart = offset
        while lineStart > node.range.lowerBound + 1, bytes[lineStart - 1] == 32 || bytes[lineStart - 1] == 9 {
            lineStart -= 1
        }
        let after = lineStart > node.range.lowerBound + 1 && bytes[lineStart - 1] == 10
            ? ",\n" + String(decoding: bytes[lineStart..<offset], as: UTF8.self)
            : ", "
        var result = bytes
        result.insert(contentsOf: (try item.json() + after).utf8, at: offset)
        list.insert(item, at: index)
        try verify(result, path: path, values: list)
        return result
    }

    /// Change one array member where it stands, because the order of the others can matter. Nil removes it.
    /// The same member can appear more than once; the last one is the one that counts.
    func changing(_ item: OCValue, to replacement: OCValue?, at path: [String]) throws -> Data {
        guard let node = try arrayNode(path), case .array(var list) = node.value,
              let index = list.lastIndex(of: item) else { throw Self.invalid }
        guard let replacement else {
            guard list.firstIndex(of: item) != index else { return try removing(item, from: path) }
            return try editing(path, value: .array(list.filter { $0 != item }))
        }
        var result = bytes
        result.replaceSubrange(node.fields[index].value.range, with: try replacement.json().utf8)
        list[index] = replacement
        try verify(result, path: path, values: list)
        return result
    }

    /// Replace only the package string in a single, exact plugin declaration.
    /// For an object declaration, leave its options and comments untouched.
    func replacingPluginPackage(in entry: OCValue, with package: String) throws -> Data {
        let path = ["plugins"]
        guard let node = try arrayNode(path), case .array(var entries) = node.value,
              let index = entries.firstIndex(of: entry), entries.lastIndex(of: entry) == index else { throw Self.invalid }
        let member = node.fields[index].value
        let replacement = OCValue.string(package)
        let field: Node
        if entry.string != nil {
            field = member
            entries[index] = replacement
        } else {
            guard let property = member.fields.first(where: { $0.key == "package" }), property.value.value.string != nil else {
                throw Self.invalid
            }
            field = property.value
            entries[index]["package"] = replacement
        }
        var result = bytes
        result.replaceSubrange(field.range, with: try replacement.json().utf8)
        try verify(result, path: path, values: entries)
        return result
    }

    /// Replace only one string member in an array, keeping every other byte and comment in place.
    func replacingString(_ replacement: String, at index: Int, in path: [String]) throws -> Data {
        guard let node = try arrayNode(path), case .array(var list) = node.value,
              list.indices.contains(index), case .string = list[index] else { throw Self.invalid }
        var result = bytes
        result.replaceSubrange(node.fields[index].value.range, with: try OCValue.string(replacement).json().utf8)
        list[index] = .string(replacement)
        try verify(result, path: path, values: list)
        return result
    }

    /// Replace only the package string inside an object array member, keeping its options and comments.
    func replacingPackage(_ replacement: String, at index: Int, in path: [String]) throws -> Data {
        guard let node = try arrayNode(path), case .array(var list) = node.value,
              list.indices.contains(index), case .object = list[index] else { throw Self.invalid }
        let entry = node.fields[index].value
        guard case .object = entry.value, let field = entry.fields.first(where: { $0.key == "package" }),
              case .string = field.value.value else { throw Self.invalid }
        var result = bytes
        result.replaceSubrange(field.value.range, with: try OCValue.string(replacement).json().utf8)
        var object = list[index].object
        object["package"] = .string(replacement)
        list[index] = .object(object)
        try verify(result, path: path, values: list)
        return result
    }

    func containsMarked(_ item: OCValue, at path: [String], marker: String) throws -> Bool {
        try markedRange(item, at: path, marker: marker) != nil
    }

    /// Preserve rule order and all surrounding source. A modified or unmarked rule remains user-owned.
    func replacingMarked(_ item: OCValue, with replacement: OCValue?, at path: [String], marker: String) throws -> Data {
        guard let range = try markedRange(item, at: path, marker: marker) else { throw Self.invalid }
        guard let replacement else { return try removing(item, from: path) }
        var result = bytes
        result.replaceSubrange(range, with: try Self.markedEncoding(replacement, marker: marker).utf8)
        let original = path.reduce(value, { $0[$1] }).array
        try verify(result, path: path, values: original.map { $0 == item ? replacement : $0 })
        return result
    }

    private func markedRange(_ item: OCValue, at path: [String], marker: String) throws -> Range<Int>? {
        guard let node = try arrayNode(path) else { return nil }
        let matches = node.fields.filter { $0.value.value == item }
        guard matches.count == 1, let range = matches.first?.value.range,
              bytes[range].elementsEqual(try Self.markedEncoding(item, marker: marker).utf8) else { return nil }
        return range
    }

    private static func markedEncoding(_ item: OCValue, marker: String?) throws -> String {
        guard let marker else { return try item.json() }
        guard case .object = item, !marker.contains("*/") else { throw Self.invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = String(decoding: try encoder.encode(item), as: UTF8.self)
        return "{/* " + marker + " */" + encoded.dropFirst()
    }

    func removing(_ item: OCValue, from path: [String]) throws -> Data {
        guard let node = try arrayNode(path), case .array(var list) = node.value,
              let index = list.firstIndex(of:item), list.lastIndex(of:item) == index else { throw Self.invalid }
        let field = node.fields[index]
        var result = bytes
        if let comma = field.comma { result.remove(at:comma) }
        result.removeSubrange(field.value.range)
        if field.comma == nil, index > 0, let previous = node.fields[index-1].comma {
            result.remove(at:previous)
        }
        list.remove(at:index)
        try verify(result,path:path,values:list)
        return result
    }

    private func arrayNode(_ path: [String]) throws -> Node? {
        guard !path.isEmpty, !path.contains("") else { throw Self.invalid }
        var current = root
        for key in path {
            guard case .object = current.value else { throw Self.invalid }
            guard let next = current.fields.first(where:{ $0.key == key }) else { return nil }
            current = next.value
        }
        return current
    }

    private func verify(_ data: Data, path: [String], values: [OCValue]) throws {
        let updated = try Self(data)
        guard path.reduce(updated.value, { $0[$1] }) == .array(values) else { throw Self.invalid }
    }
}

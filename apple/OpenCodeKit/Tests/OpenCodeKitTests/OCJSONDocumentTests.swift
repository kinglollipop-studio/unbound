import Foundation
import Testing
@testable import OpenCodeKit

@Suite struct OCJSONDocumentTests {
    private func parse(_ text: String) throws -> OCJSONDocument {
        try OCJSONDocument(Data(text.utf8))
    }

    private func utf8(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    @Test func preservesCommentsDynamicSiblingsAndNumericText() throws {
        let blockComment = "/* Multi-line\n   \"ignored\": 1 // nested\n   comment */"
        let source = """
        // Top header comment
        {
          \(blockComment)
          "model": "openai/gpt-5",
          "ratio": 0.500, // keep inline
          "backoff": 1e3,
          "scale": 1.2500,
          "customPlugin": {"enabled": true, "tags": ["a", "b"], "meta": {"depth": 2}}
        }
        """
        let edited = try parse(source).editing(["model"], value: "anthropic/claude-sonnet-4-5")
        let updated = try OCJSONDocument(edited)
        let text = utf8(edited)

        #expect(updated.value["model"] == "anthropic/claude-sonnet-4-5")
        #expect(updated.value["ratio"] == .number(0.5))
        #expect(updated.value["backoff"] == 1000)
        #expect(updated.value["customPlugin"]["enabled"] == true)
        #expect(updated.value["customPlugin"]["tags"] == ["a", "b"])
        #expect(updated.value["customPlugin"]["meta"]["depth"] == 2)
        #expect(updated.value.object["ignored"] == nil)
        #expect(text.contains("// Top header comment"))
        #expect(text.contains(blockComment))
        #expect(text.contains("// keep inline"))
        #expect(text.contains("\"ratio\": 0.500"))
        #expect(text.contains("\"backoff\": 1e3"))
        #expect(text.contains("\"scale\": 1.2500"))
    }

    @Test func replacingPluginPackageOnlyChangesItsString() throws {
        let source = #"""
        {
          "plugins": [
            "other@1",
            { "package": /* keep */ "example@1", "options": { "name": "{env:OWNER_NAME}", "ratio": 1.000 } },
            "next@1",
          ],
        }
        """#
        let doc = try parse(source)
        let entry = doc.value["plugins"].array[1]
        let changed = try doc.replacingPluginPackage(in: entry, with: "example@2")
        #expect(utf8(changed) == source.replacingOccurrences(of: "example@1", with: "example@2"))
        let next = try OCJSONDocument(changed)
        let restored = try next.replacingPluginPackage(in: next.value["plugins"].array[1], with: "example@1")
        #expect(utf8(restored) == source)
        #expect(throws: (any Error).self) { try doc.replacingPluginPackage(in: "missing", with: "example@2") }
    }

    @Test func handlesEscapedQuotesAndURLs() throws {
        let originalURL = #"https://opencode.local:4096/api//v1?q="hi"&p=a\b"#
        let note = "keep /* not a comment */ and // not a comment"
        let newTarget = #"quote "here" https://example.com/a//b"#
        let source = #"""
        {
          "endpoint": "https://opencode.local:4096/api//v1?q=\"hi\"&p=a\\b",
          "note": "keep /* not a comment */ and // not a comment",
          "target": "old" // real comment after URL
        }
        """#
        let doc = try parse(source)
        #expect(doc.value["endpoint"] == .string(originalURL))
        #expect(doc.value["note"] == .string(note))

        let first = try doc.editing(["target"], value: .string(newTarget))
        let second = try OCJSONDocument(first).editing(["endpoint"], value: "https://127.0.0.1:4096/api/session")
        let updated = try OCJSONDocument(second)
        let text = utf8(second)

        #expect(updated.value["target"] == .string(newTarget))
        #expect(updated.value["endpoint"] == "https://127.0.0.1:4096/api/session")
        #expect(updated.value["note"] == .string(note))
        #expect(text.contains("// real comment after URL"))
        #expect(text.contains(note))
    }

    @Test func handlesTrailingCommasAndRemovals() throws {
        let source = #"""
        {
          // list comment
          "list": [1, 2,],
          "nested": {
            "first": "drop",
            "keep": true,
            "middle": 42,
          },
          "removeLast": "gone",
        }
        """#
        let step1 = try parse(source).editing(["nested", "first"], value: nil)
        let step2 = try OCJSONDocument(step1).editing(["nested", "middle"], value: nil)
        let step3 = try OCJSONDocument(step2).editing(["removeLast"], value: nil)
        let updated = try OCJSONDocument(step3)

        #expect(updated.value["list"] == [1, 2])
        #expect(updated.value["nested"].object["first"] == nil)
        #expect(updated.value["nested"].object["middle"] == nil)
        #expect(updated.value["nested"]["keep"] == true)
        #expect(updated.value.object["removeLast"] == nil)
        #expect(utf8(step3).contains("// list comment"))

        let emptied = try updated.editing(["nested", "keep"], value: nil)
        #expect(try OCJSONDocument(emptied).value["nested"] == [:])
    }

    @Test func createsMissingParentsAndNewFile() throws {
        let first = try parse("{}").editing(["provider", "openai.compat", "options", "baseURL"], value: "https://api.example.com/v1")
        let second = try OCJSONDocument(first).editing(["provider", "openai.compat", "options", "timeout"], value: 30)
        let created = try OCJSONDocument(second)

        #expect(created.value["provider"]["openai.compat"]["options"]["baseURL"] == "https://api.example.com/v1")
        #expect(created.value["provider"]["openai.compat"]["options"]["timeout"] == 30)

        let commented = #"""
        {
          // existing section
          "theme": "system",
          /* footer note */
        }
        """#
        let extended = try parse(commented).editing(["agent", "plan", "model"], value: "gpt-5")
        let updated = try OCJSONDocument(extended)

        #expect(updated.value["theme"] == "system")
        #expect(updated.value["agent"]["plan"]["model"] == "gpt-5")
        #expect(utf8(extended).contains("// existing section"))
        #expect(utf8(extended).contains("/* footer note */"))
    }

    @Test func protectsUserDataAndHandlesMissingReads() throws {
        let source = #"""
        {
          "$schema": "https://opencode.ai/config.json",
          "provider": {"openai": {"options": {"apiKey": "{env:OPENAI_API_KEY}"}}},
          "mcp": {"local": {"command": ["npx", "server"]}},
          "instructions": "AGENTS.md",
          "explicitNull": null
        }
        """#
        let doc = try parse(source)
        #expect(doc.value["absent"] == .null)
        #expect(doc.value["absent"]["deeper"] == .null)
        #expect(doc.value["absent"].string == nil)
        #expect(doc.value["absent"].int == nil)
        #expect(doc.value["absent"].bool == nil)
        #expect(doc.value["absent"].array.isEmpty)
        #expect(doc.value["absent"].object.isEmpty)
        #expect(doc.value.object["absent"] == nil)
        #expect(doc.value.object["explicitNull"] == .null)
        #expect(doc.value["instructions"]["nested"] == .null)

        let noop = try doc.editing(["absent", "child"], value: nil)
        let withTheme = try OCJSONDocument(noop).editing(["theme"], value: "dark")
        let updated = try OCJSONDocument(withTheme)

        #expect(updated.value.object["absent"] == nil)
        #expect(updated.value["theme"] == "dark")
        #expect(updated.value["$schema"] == "https://opencode.ai/config.json")
        #expect(updated.value["provider"]["openai"]["options"]["apiKey"] == "{env:OPENAI_API_KEY}")
        #expect(updated.value["mcp"]["local"]["command"] == ["npx", "server"])
        #expect(updated.value["instructions"] == "AGENTS.md")
        #expect(updated.value.object["explicitNull"] == .null)

        #expect(throws: (any Error).self) { _ = try doc.editing(["instructions", "extra"], value: "x") }
        #expect(throws: (any Error).self) { _ = try doc.editing(["mcp", "local", "command", "0"], value: "node") }
    }

    @Test func rejectsStaleDuplicateAndInvalidDocuments() throws {
        let invalidInputs: [Data] = [
            Data(#"{"model": "a", "model": "b"}"#.utf8),
            Data(#"{"agent": {"x": 1, /* dup */ "x": 2}}"#.utf8),
            Data(#"{"model": "gpt-5""#.utf8),
            Data(#"{"model": }"#.utf8),
            Data(#"/* unterminated {"a": 1}"#.utf8),
            Data(#"{"a": 1} {"b": 2}"#.utf8),
            Data([0xFF, 0xFE, 0x00]),
        ]
        for bytes in invalidInputs {
            #expect(throws: (any Error).self) { _ = try OCJSONDocument(bytes) }
        }
        #expect(throws: (any Error).self) { _ = try parse("[1, 2]").editing(["0"], value: 3) }
        #expect(throws: (any Error).self) { _ = try parse(#"{"a": 1}"#).editing([], value: "x") }
        #expect(throws: (any Error).self) { _ = try parse(#"{"a": 1}"#).editing([], value: nil) }
    }
}

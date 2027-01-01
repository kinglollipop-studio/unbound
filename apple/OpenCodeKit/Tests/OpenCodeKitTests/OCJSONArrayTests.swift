import Foundation
import Testing
@testable import OpenCodeKit

@Suite struct OCJSONArrayTests {
    @Test(arguments: [
        #"{"plugins": [  "old" /*keep*/ ]}"#,
        "{\"plugins\": [\n    \"old\", // keep π 🐱\n  ]}",
        "{\"plugins\": [\n    \"old\" // keep\n  ]}",
        "{\"plugins\": [\"old\"/*a*/, {\"y\":1,/*nested*/},]}",
        "{\"plugins\": [ // keep\n ]}", "{}", "// header"
    ])
    func commentsAndOptionsRemain(_ text: String) throws {
        let old = try OCJSONDocument(Data(text.utf8))
        let added = try OCJSONDocument(old.appending("second",to:["plugins"]))
        #expect(added.value["plugins"].array == old.value["plugins"].array + ["second"])
        let after = try OCJSONDocument(added.removing("second",from:["plugins"]))
        #expect(after.value["plugins"].array == old.value["plugins"].array)
        for needle in ["/*keep*/","// keep π 🐱","// keep","/*nested*/","// header"] where text.contains(needle) {
            #expect(String(decoding:after.bytes,as:UTF8.self).contains(needle))
        }
    }

    @Test func exactRemovalAndConflict() throws {
        let original = try OCJSONDocument(Data(#"{"plugins":["one", "two", "three"]}"#.utf8))
        for item: OCValue in ["one","two","three"] {
            let after = try OCJSONDocument(original.removing(item,from:["plugins"]))
            #expect(after.value["plugins"].array == original.value["plugins"].array.filter{ $0 != item })
        }
        let conflict = try OCJSONDocument(Data(#"{"plugins":["same","same"]}"#.utf8))
        #expect(throws:OCError.self) { try conflict.removing("same",from:["plugins"]) }
        let invalid = try OCJSONDocument(Data(#"{"plugins":{}}"#.utf8))
        #expect(throws:OCError.self) { try invalid.appending("x",to:["plugins"]) }
    }

    @Test func insertingKeepsCommentsAndMarkers() throws {
        let single = try OCJSONDocument(Data(#"{"permissions": [ /* first */ {"action":"a"} ]}"#.utf8))
        let atStart = try OCJSONDocument(single.inserting(["action": "new"], at: 0, in: ["permissions"]))
        #expect(atStart.value["permissions"].array == [["action": "new"], ["action": "a"]])
        #expect(String(decoding: atStart.bytes, as: UTF8.self).contains("/* first */"))

        let skillRule: OCValue = ["action": "skill", "effect": "deny", "resource": "manual-skill"]
        let multi = try OCJSONDocument(Data("""
        {
          // Keep header
          "permissions": [
            // Keep skill note
            {/* Unbound skill access */"action":"skill","effect":"deny","resource":"manual-skill"},
          ]
        }
        """.utf8))
        let before = try OCJSONDocument(multi.inserting(["action": "*", "effect": "allow", "resource": "*"], at: 0, in: ["permissions"]))
        #expect(before.value["permissions"].array.count == 2)
        #expect(before.value["permissions"].array[0] == ["action": "*", "effect": "allow", "resource": "*"])
        #expect(before.value["permissions"].array[1] == skillRule)
        #expect(String(decoding: before.bytes, as: UTF8.self).contains("// Keep header"))
        #expect(String(decoding: before.bytes, as: UTF8.self).contains("// Keep skill note"))
        #expect(try before.containsMarked(skillRule, at: ["permissions"], marker: "Unbound skill access"))

        let middle = try OCJSONDocument(before.inserting(["action": "edit", "effect": "ask", "resource": "*"], at: 1, in: ["permissions"]))
        #expect(middle.value["permissions"].array.map { $0["action"] } == ["*", "edit", "skill"])
        #expect(try middle.containsMarked(skillRule, at: ["permissions"], marker: "Unbound skill access"))

        let created = try OCJSONDocument(OCJSONDocument(Data("{}".utf8)).inserting("first", at: 0, in: ["plugins"]))
        #expect(created.value["plugins"].array == ["first"])
        #expect(throws: OCError.self) { try OCJSONDocument(Data("{}".utf8)).inserting("first", at: 1, in: ["plugins"]) }
        #expect(throws: OCError.self) { try single.inserting("bad", at: 2, in: ["permissions"]) }
        #expect(throws: OCError.self) { try OCJSONDocument(Data(#"{"plugins":{}}"#.utf8)).inserting("x", at: 0, in: ["plugins"]) }
    }
}

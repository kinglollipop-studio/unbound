import Foundation
import Testing
@testable import OpenCodeKit

@Suite struct OCSkillAccessTests {
    private typealias Snapshot = OCSkillAccessEditor.Snapshot
    private let folder = "/work/project"
    private let id = "manual-skill"

    @Test func discoveryMatchesStockFrontmatter() throws {
        let defaults = try OCConnectionSkill(["id": "one", "name": "One", "description": "Useful"])
        let manual = try OCConnectionSkill(["id": "two", "name": "Two", "description": "Useful", "autoinvoke": false])
        let missing = try OCConnectionSkill(["id": "three", "name": "Three", "autoinvoke": true])
        let empty = try OCConnectionSkill(["id": "four", "name": "Four", "description": ""])
        #expect(defaults.discovery == .discoverable)
        #expect(manual.discovery == .manualOnly)
        #expect(missing.discovery == .missingDescription)
        #expect(empty.discovery == .discoverable)
    }

    @Test func addsEditsAndRemovesOnlyItsOwnExactRule() throws {
        let original = Data("""
        {
          // Keep this explanation
          "permissions": [
            {"action":"shell","effect":"deny","resource":"git push *"}, // Existing rule
          ],
          "instructions": ["AGENTS.md"],
        }
        """.utf8)
        let source = try snapshot(original)
        let ask = try source.editing(.ask)
        let asked = try snapshot(ask)
        #expect(asked.access == .ask)
        #expect(asked.permissions.last == OCSkillAccess.ask.rule(for: id))
        let deny = try asked.editing(.block)
        let denied = try snapshot(deny)
        #expect(denied.access == .block)
        #expect(denied.choices.contains(.ask))
        let restored = try denied.editing(.inherit)
        #expect(try snapshot(restored).access == .inherit)
        #expect(try OCJSONDocument(restored).value == OCJSONDocument(original).value)
        #expect(String(decoding: restored, as: UTF8.self).contains("// Keep this explanation"))
        #expect(String(decoding: restored, as: UTF8.self).contains(#"{"action":"shell","effect":"deny","resource":"git push *"}, // Existing rule"#))
    }

    @Test func canCreateAProjectDocument() throws {
        let new = try snapshot(nil)
        #expect(new.createsFile)
        #expect(new.access == .inherit)
        let added = try new.editing(.block)
        #expect(try snapshot(added).access == .block)
    }

    @Test func willNotReplaceAnUnmarkedOrEditedRule() throws {
        let data = Data(#"{"permissions":[{"action":"skill","effect":"deny","resource":"manual-skill"}]}"#.utf8)
        let existing = try snapshot(data)
        #expect(existing.access == .inherit)
        #expect(existing.choices == [.inherit])
        #expect(throws: OCError.self) { try existing.editing(.block) }
        let added = try snapshot(nil).editing(.ask)
        let annotated = String(decoding: added, as: UTF8.self).replacingOccurrences(
            of: "Unbound skill access", with: "Unbound skill access updated by user"
        )
        let rewritten = try snapshot(Data(annotated.utf8))
        #expect(rewritten.access == .inherit)
        #expect(throws: OCError.self) { try rewritten.editing(.ask) }
    }

    @Test func doesNotAskOverAConfiguredDenial() throws {
        let global: OCValue = [
            "type": "document",
            "info": ["permissions": [["action": "skill", "resource": "manual-*", "effect": "deny"]]]
        ]
        let unrelated: OCValue = [
            "type": "document",
            "info": ["permissions": [["action": "skill", "resource": "*-unrelated", "effect": "deny"]]]
        ]
        #expect(try snapshot(nil, inherited: [unrelated]).choices.contains(.ask))

        let existing = try snapshot(nil, inherited: [global])
        #expect(!existing.choices.contains(.ask))
        #expect(throws: OCError.self) { try existing.editing(.ask) }
        let blocked = try snapshot(existing.editing(.block), inherited: [global])
        #expect(!blocked.choices.contains(.ask))
        #expect(try snapshot(blocked.editing(.inherit), inherited: [global]).permissions.isEmpty)
    }

    @Test func refusesNonLiteralResourceIDs() {
        #expect(OCSkillAccessEditor.canTarget("manual-skill"))
        #expect(!OCSkillAccessEditor.canTarget("all*"))
        #expect(!OCSkillAccessEditor.canTarget("one?"))
        #expect(!OCSkillAccessEditor.canTarget("id@version"))
        #expect(!OCSkillAccessEditor.canTarget("{env:SENSITIVE}"))
        #expect(!OCSkillAccessEditor.canTarget("skill\\alias"))
    }

    @Test func exactIDsDoNotCollideWithAnAtSuffixedSkill() {
        #expect(OCSkillAccessEditor.hasUniqueResource("deploy", in: ["deploy", "deploy@1.0"]))
        #expect(!OCSkillAccessEditor.hasUniqueResource("deploy@1.0", in: ["deploy", "deploy@1.0"]))
        #expect(!OCSkillAccessEditor.hasUniqueResource("deploy", in: ["deploy", "Deploy"]))
        #expect(!OCSkillAccessEditor.hasUniqueResource("deploy", in: ["Deploy"]))
    }

    @Test func aLaterRuleCanShadowAnAuthoredRuleWithoutPreventingReset() throws {
        let added = try snapshot(nil).editing(.ask)
        let appended = try OCJSONDocument(added).appending(
            ["action": "skill", "resource": "*", "effect": "allow"], to: ["permissions"]
        )
        let shadowed = try snapshot(appended)
        #expect(shadowed.access == .ask)
        #expect(shadowed.shadowed)
        #expect(shadowed.choices == [.inherit, .ask])
        #expect(throws: OCError.self) { try shadowed.editing(.block) }
        let removed = try snapshot(shadowed.editing(.inherit))
        #expect(removed.permissions == [["action": "skill", "resource": "*", "effect": "allow"]])
        #expect(removed.access == .inherit)
    }

    @Test func laterDocumentsShadowProjectRulesButEarlierDocumentsDoNot() throws {
        let override: OCValue = [
            "type": "document", "path": "/work/project/.opencode/opencode.jsonc",
            "info": ["permissions": [["action": "*", "resource": "manual-*", "effect": "allow"]]]
        ]
        let started = try snapshot(Data("{}".utf8), later: [override])
        #expect(started.shadowed)
        #expect(started.choices == [.inherit])

        let added = try snapshot(nil).editing(.block)
        let shadowed = try snapshot(added, later: [override])
        #expect(shadowed.shadowed)
        #expect(shadowed.choices == [.inherit, .block])
        #expect(try snapshot(shadowed.editing(.inherit), later: [override]).access == .inherit)
        #expect(try !snapshot(added, inherited: [override]).shadowed)

        let supplementary: OCValue = ["type": "directory", "path": "/work/project/.opencode"]
        let new = try snapshot(nil, later: [override, supplementary])
        #expect(new.shadowed)
        #expect(new.choices == [.inherit])
    }

    @Test func newJSONCUsesStockOrderAndEvaluatesRulesInTheExistingJSON() throws {
        let base: OCValue = [
            "type": "document", "path": .string(folder + "/opencode.json"),
            "info": ["permissions": [OCSkillAccess.block.rule(for: id)]]
        ]
        let empty = try snapshot(nil, inherited: [base])
        #expect(empty.createsFile)
        #expect(empty.hasBaseFile)
        #expect(!empty.mayAsk)
        let created = try snapshot(empty.editing(.block), inherited: [base])
        #expect(!created.shadowed)
        #expect(try snapshot(created.editing(.inherit), inherited: [base]).permissions.isEmpty)
    }

    private func snapshot(_ data: Data?, inherited: [OCValue] = [], later: [OCValue] = []) throws -> Snapshot {
        let file = OCFile(directory: folder, name: "opencode.jsonc", original: data)
        let entries: [OCValue] = if let data {
            [["type": "document", "path": .string(folder + "/" + file.name), "info": try OCJSONDocument(data).value]]
        } else { [] }
        return try Snapshot(file: file, skillID: id, entries: inherited + entries + later)
    }
}

import Testing
@testable import OpenCodeKit

struct OCConnectionDetailsTests {
    @Test func resourceDetailsPreserveURIsAndFilterOtherServers() throws {
        let payload: OCValue = [
            "location": ["directory": "/fixture"],
            "data": [
                "resources": [
                    ["server": "docs", "name": "Reference", "uri": "fixture://first"],
                    ["server": "docs", "name": "Reference", "uri": "fixture://second"],
                    ["server": "other", "name": "Reference", "uri": "fixture://ignored"],
                ],
                "templates": [
                    ["server": "docs", "name": "Reference", "uriTemplate": "fixture://{name}"],
                ],
            ],
        ]
        let results = try OCMCPDetailResource.rows(payload, directory: "/fixture", server: "docs")
        #expect(results.map(\.address) == ["fixture://first", "fixture://second", "fixture://{name}"])
        #expect(results.map(\.template) == [false, false, true])
        #expect(throws: OCError.self) {
            try OCMCPDetailResource.rows(payload, directory: "/different", server: "docs")
        }
    }

    @Test func skillPreviewUsesNativeMetadataAndCanDeferBodyRead() throws {
        let inline = try OCConnectionSkill([
            "id": "skill_review", "name": "review", "description": "Check a review",
            "path": "/fixture/review/SKILL.md", "content": "Start with the diff.", "autoinvoke": false,
        ])
        #expect(inline.content == "Start with the diff.")
        #expect(inline.autoinvoke == false)
        #expect(inline.path == "/fixture/review/SKILL.md")

        let onDemand = try OCConnectionSkill(["id": "skill_remote", "name": "remote", "content": ""])
        #expect(onDemand.content == nil)
        #expect(onDemand.autoinvoke == nil)
    }

    @Test func openSkillUsesTheLatestMetadataAndInstructionsForItsID() throws {
        let opened = try OCConnectionSkill([
            "id": "skill_review", "name": "review", "description": "Check a review",
            "content": "Start with the diff.",
        ])
        let other = try OCConnectionSkill(["id": "skill_other", "name": "review", "content": "Another skill."])
        let updated = try OCConnectionSkill([
            "id": "skill_review", "name": "Review changes", "description": "Check behavior and tests",
            "path": "/fixture/review/SKILL.md", "content": "Start with the tests.", "autoinvoke": false,
        ])
        let current = try opened.refreshed(from: [other, updated])
        #expect(current.summary.name == "Review changes")
        #expect(current.summary.description == "Check behavior and tests")
        #expect(current.path == "/fixture/review/SKILL.md")
        #expect(current.discovery == .manualOnly)
        #expect(current.content == "Start with the tests.")
        #expect(throws: OCError.self) { try opened.refreshed(from: [other]) }
    }
}

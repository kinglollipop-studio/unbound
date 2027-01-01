import Foundation
import Testing
@testable import OpenCodeKit

@Test func claudeMeterCopyPersistsOnlyKnownSlotAndWindowLayout() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let plan = try #require(OCPlanUsage([
        "provider": "claude-agent", "name": "Private provider name", "usedBy": ["Private project"],
        "accounts": [
            ["id": "private-account", "ordinal": 2, "state": "reached", "checkedAt": 1_798_054_190_000,
             "windows": [["id": "week", "label": "Private label", "percent": .number(87.5), "resetAt": 1_798_057_790_000],
                         ["id": "week:private", "label": "Other private label", "percent": 32],
                         ["id": "week:sonnet", "percent": 20], ["id": "week", "percent": 10]]],
            ["id": "other-account", "ordinal": 1, "state": "stale",
             "windows": [["id": "5h", "percent": 79]]],
        ],
    ]))
    let copy = OCClaudeMeterLayout(plan: plan, now: now)
    let bytes = try JSONEncoder().encode(copy)
    let json = try #require(JSONSerialization.jsonObject(with: bytes) as? NSDictionary)
    let expectedSlots: [[String: Any]] = [
        ["id": "first", "windows": []],
        ["id": "second", "windows": ["week", "week:sonnet"]],
    ]
    let expected: NSDictionary = ["slots": expectedSlots]
    #expect(json == expected)
    #expect(try JSONDecoder().decode(OCClaudeMeterLayout.self, from: bytes) == copy)
}

@Test func claudeMeterCopyDoesNotInventAccountSlotsForLegacyUsage() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let plan = try #require(OCPlanUsage([
        "provider": "claude-agent", "name": "Claude", "checkedAt": 1_798_054_190_000,
        "windows": [["id": "5h", "percent": 40]],
    ]))
    let copy = OCClaudeMeterLayout(plan: plan, now: now)
    #expect(copy.slots.map(\.id) == [.combined])
    #expect(copy.slots.first?.windows == [.fiveHours])
    #expect(OCClaudeMeterLayout(plan: plan, now: now.addingTimeInterval(7_201)).slots.isEmpty)
}

@Test func claudeMeterLayoutRequiresCurrentLiveAccessAndYieldsToAuthoritativeResults() throws {
    let now = Date(timeIntervalSince1970: 1_798_054_190)
    let plan = try #require(OCPlanUsage([
        "provider": "claude-agent", "name": "Claude", "accounts": [["id": "claude-1", "ordinal": 1]],
    ]))
    let copy = OCClaudeMeterLayout(plan: plan, now: now)
    let server = UUID()
    func request(credential: String = "cred_fixture", revision: UInt64 = 0, retry: Int = 0) -> OCClaudeAccountReads.Request {
        .init(access: .init(server: server, directory: "/fixture", credential: credential, revision: revision),
              update: 0, retry: retry)
    }
    let first = request()
    let changed = request(revision: 1)
    let switched = request(credential: "cred_other")
    let retried = request(retry: 1)
    let otherProject = OCClaudeAccountReads.Request(
        access: .init(server: server, directory: "/another-project", credential: "cred_fixture", revision: 0),
        update: 0, retry: 0
    )
    var preview = OCClaudeMeterPreview()
    preview.receive(copy, requested: first, current: first)
    #expect(preview.visible(for: first, hasLiveSnapshot: false) == nil)
    preview.verify(true, requested: first, current: first)
    #expect(preview.visible(for: first, hasLiveSnapshot: false) == copy)
    #expect(preview.visible(for: first, hasLiveSnapshot: true) == nil)
    #expect(preview.visible(for: nil, hasLiveSnapshot: false) == nil)
    #expect(preview.visible(for: changed, hasLiveSnapshot: false) == nil)
    #expect(preview.visible(for: switched, hasLiveSnapshot: false) == nil)
    #expect(preview.visible(for: retried, hasLiveSnapshot: false) == nil)
    #expect(preview.visible(for: otherProject, hasLiveSnapshot: false) == nil)

    preview.receive(copy, requested: changed, current: changed)
    preview.verify(false, requested: changed, current: changed)
    preview.verify(true, requested: first, current: changed)
    #expect(preview.visible(for: changed, hasLiveSnapshot: false) == nil)
    #expect(preview.visible(for: first, hasLiveSnapshot: false) == nil)

    preview.verify(true, requested: switched, current: switched)
    preview.receive(copy, requested: changed, current: switched)
    #expect(preview.visible(for: switched, hasLiveSnapshot: false) == nil)
    preview.receive(copy, requested: switched, current: switched)
    #expect(preview.visible(for: switched, hasLiveSnapshot: false) == copy)
}

import Testing
@testable import OpenCodeKit

@Test func projectSearchShowsTheSentenceAroundALateMatch() throws {
    let earlier = String(repeating: "The courtyard is ready. ", count: 18)
    let excerpt = try #require(OCSearchExcerpt(earlier + "Hang the lanterns under the cedar trees. Leave room for the band.",
                                                 query: "lanterns"))
    #expect(excerpt.before == "… Hang the ")
    #expect(excerpt.match == "lanterns")
    #expect(excerpt.after == " under the cedar trees. …")
}

@Test func projectSearchKeepsAccentsAndEmojiFromTheMessage() throws {
    let excerpt = try #require(OCSearchExcerpt("At the Café 👩🏽‍🎨. Then go home.", query: "cafe 👩🏽‍🎨"))
    #expect(excerpt.before == "At the ")
    #expect(excerpt.match == "Café 👩🏽‍🎨")
    #expect(excerpt.after == ". …")
    #expect(OCSearchExcerpt("At the Café", query: "kitchen") == nil)
}

@Test func projectSearchKeepsFilenameAndVersionDotsInsideTheExcerpt() throws {
    let excerpt = try #require(OCSearchExcerpt("In v2.4, open notes.txt and skim it. Then close it.", query: "notes"))
    #expect(excerpt.before == "In v2.4, open ")
    #expect(excerpt.match == "notes")
    #expect(excerpt.after == ".txt and skim it. …")
}

@MainActor
@Test func messageSearchRetriesFailedOrInFlightReadsOnReconnect() {
    #expect(OCFindInProject.shouldRetryOnReconnect(online: true, searching: false, error: "Offline"))
    #expect(OCFindInProject.shouldRetryOnReconnect(online: true, searching: true, error: nil))
    #expect(!OCFindInProject.shouldRetryOnReconnect(online: false, searching: false, error: "Offline"))
    #expect(!OCFindInProject.shouldRetryOnReconnect(online: true, searching: false, error: nil))
}

@MainActor
@Test func projectSearchSkipsReasoningAndQuickActionMarkup() throws {
    let reasoningOnly = try OCMessage(raw: ["id": "r", "type": "assistant", "content": [["type": "reasoning", "text": "Internal chain of thought"]]])
    #expect(OCFindInProject.bodyText(reasoningOnly).isEmpty)

    let reply = try OCMessage(raw: [
        "id": "a", "type": "assistant", "finish": "stop",
        "content": [
            ["type": "reasoning", "text": "Secret reasoning"],
            ["type": "text", "text": "Visible answer.\n<quick_action label=\"Run tests\">Run tests</quick_action>"]
        ]
    ])
    let body = OCFindInProject.bodyText(reply)
    #expect(body == "Visible answer.")
    #expect(!body.contains("Secret reasoning"))
    #expect(!body.contains("quick_action"))

    let streaming = try OCMessage(raw: ["id": "s", "type": "assistant", "content": [
        ["type": "text", "text": "Still writing.\n<quick_action label=\"Next"]
    ]])
    #expect(OCFindInProject.bodyText(streaming) == "Still writing.")

    let user = try OCMessage(raw: [
        "id": "u", "type": "user", "text": "Please check this",
        "files": [["name": "notes.txt", "mime": "text/plain", "uri": "data:text/plain,hi"]]
    ])
    #expect(OCFindInProject.bodyText(user) == "Please check this\nnotes.txt")
}

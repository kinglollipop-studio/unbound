import Foundation
import Testing
@testable import OpenCodeKit

/// Payload shapes captured from OpenCode 2.6.6.
struct OCPushSummaryTests {
    private func message(_ type: String, title: String? = "Channel", body: String?, _ data: OCValue = [:],
                         version: Int = 1, attention: Bool? = nil) -> OCPushMessage {
        OCPushMessage(version: version, type: type, id: "id", sessionID: "ses", directory: nil, time: nil, ids: [],
                      title: title, body: body, attention: attention ?? (type != "turn"), data: data)
    }

    private func summary(_ type: String, body: String?, _ data: OCValue = [:]) -> String? {
        message(type, body: body, data).notificationBody
    }

    @Test func finishedTurnShowsItsReplyAsPlainText() {
        let text = """
        ## Deployed

        The **launch fix** is in `main`. See [the PR](https://example.invalid/1).

        - Startup dropped to 0.4 s
        ```swift
        # let x = 1
        ```
        """
        #expect(summary("turn", body: "Finished", ["outcome": "succeeded", "text": .string(text)]) == """
        Deployed
        The launch fix is in main. See the PR.
        • Startup dropped to 0.4 s
        # let x = 1
        """)
        #expect(summary("turn", body: "Finished", ["text": "Use snake_case * 2 [here"]) == "Use snake_case * 2 [here")
        #expect(summary("turn", body: "Finished", ["outcome": "succeeded"]) == "Finished")
        #expect(summary("turn", body: "Finished", ["text": " \n---\n"]) == "Finished")
    }

    @Test func aFinishedNotificationDoesNotExposeStandaloneReplyActions() {
        let tag = #"<quick_action kind="chat" label="Read the notes">Read the notes</quick_action>"#
        let markdown = "The draft is ready.\n\n\(tag)\n\n## Review\n- The first pass is done."
        #expect(summary("turn", body: "Finished", ["text": .string(markdown)]) == "The draft is ready.\nReview\n• The first pass is done.")
        #expect(summary("turn", body: "Finished", ["text": .string("<quiet>\n\(tag)\n</quiet>")]) == "Finished")
        let literal = "The syntax is:\n```text\n\(tag)\n```"
        #expect(summary("turn", body: "Finished", ["text": .string(literal)])?.contains(tag) == true)

        let hidden = String(repeating: "Check the private release notes. ", count: 20)
        let control = #"<quick_action kind="task" label="Review the notes">"# + hidden + "</quick_action>"
        let tail = String((control + "\n\nThe draft is ready.").suffix(500))
        #expect(summary("turn", body: "Finished", ["text": .string(tail)]) == "The draft is ready.")
        #expect(summary("turn", body: "Finished", ["text": .string(String(control.suffix(500)))]) == "Finished")
    }

    @Test func aFinishedNotificationOmitsAWholeEmptyTagPair() {
        let tag = "<tool-call-note> \n </tool-call-note>"
        #expect(summary("turn", body: "Finished", ["text": .string(tag)]) == "Finished")
        #expect(summary("turn", body: "Finished", ["text": "<note>Details.</note>"])?.contains("Details.") == true)
        #expect(summary("turn", body: "Finished", ["text": "`<note></note>`"]) == "<note></note>")
        #expect(summary("plugin", body: tag) == tag)
    }

    @Test func aFinishedNotificationOmitsAQuietSuffixButNotACodeSample() {
        let tag = "<quiet>No update.</quiet>"
        let prose = "The spare key is in the blue drawer."
        #expect(summary("turn", body: "Finished", ["text": .string(prose + "\n\n" + tag)]) == prose)
        #expect(summary("turn", body: "Finished", ["text": .string(prose + "\n```xml\n" + tag + "\n```")])?.contains(tag) == true)
        let clipped = String(("<quiet>" + String(repeating: "Inventory unchanged. ", count: 36) + "</quiet>").suffix(500))
        #expect(summary("turn", body: "Finished", ["text": .string(clipped)]) == "Finished")
    }

    @Test func aFinishedNotificationKeepsTheSubstantiveQuietPayload() throws {
        let reply = "The backup needs attention.\n<quiet>The backup failed; renew the key.</quiet>"
        let body = try #require(summary("turn", body: "Finished", ["text": .string(reply)]))
        #expect(body.contains("The backup failed; renew the key."))
        #expect(!body.contains("<quiet>"))
    }

    @Test func aFinishedNotificationKeepsAColonIntroducedQuietExample() {
        let literal = "Workers use this syntax:\n<QuIeT>Literal spelling.</quiet>"
        #expect(summary("turn", body: "Finished", ["text": .string(literal)]) == literal)
        #expect(summary("turn", body: literal, ["outcome": "succeeded"]) == literal)
    }

    @Test func excerptOfALongReplyStartsAtASentence() throws {
        let cut = "id-word tail. The build passed. " + String(repeating: "More detail follows here. ", count: 19)
        let result = try #require(summary("turn", body: "Finished", ["text": .string(cut)]))
        #expect(result.hasPrefix("The build passed. More detail"))
        #expect(result.hasSuffix("…"))
        #expect(result.count <= 300)
        // A shorter reply is complete, so its first sentence stays.
        #expect(summary("turn", body: "Finished", ["text": "Deployment failed. Retry it."]) == "Deployment failed. Retry it.")
        let unbroken = try #require(summary("turn", body: "Finished", ["text": .string(String(repeating: "a", count: 500))]))
        #expect(unbroken.hasPrefix("…a"))
    }

    @Test func failuresKeepTheirReasonWhenItIsAvailable() {
        #expect(summary("turn", body: "Failed", ["error": ["type": "provider.auth", "message": "Sign in again"]])
            == "Failed: Sign in again")
        #expect(summary("turn", body: "Failed") == "Failed")
    }

    @Test func chatKeyedPluginRepliesClearWhenTheirChatOpens() {
        let turn = message("turn", body: "Finished")
        let plugin = OCPushMessage(version: 1, type: "plugin", id: "ses", sessionID: "ses", directory: nil, time: nil, ids: [],
                                   title: nil, body: "Progress", attention: false, data: [:])
        let other = OCPushMessage(version: 1, type: "plugin", id: "unbound.alert:push:1", sessionID: "ses", directory: nil,
                                  time: nil, ids: [], title: nil, body: "Progress", attention: false, data: [:])
        let elsewhere = OCPushMessage(version: 1, type: "plugin", id: "ses_other", sessionID: "ses_other", directory: nil,
                                      time: nil, ids: [], title: nil, body: "Progress", attention: false, data: [:])
        #expect(turn.clearsWhenChatOpens("ses"))
        #expect(plugin.clearsWhenChatOpens("ses"))
        #expect(!plugin.clearsWhenChatOpens("ses_other"))
        #expect(!other.clearsWhenChatOpens("ses"))
        #expect(!elsewhere.clearsWhenChatOpens("ses"))
    }

    @Test func pluginTextIsKeptAndClearsHaveNone() {
        #expect(summary("turn", body: "Morning brief is ready", ["text": "Other"]) == "Morning brief is ready")
        #expect(summary("plugin", body: "Hello") == "Hello")
        #expect(summary("clear", body: nil) == nil)
        #expect(summary("turn", body: "") == nil)
    }

    @Test func anUrgentRequestKeepsTheExistingTitleAndBody() {
        let permission = message("permission", body: "Needs permission: shell",
                                 ["action": "shell", "resources": ["git push origin main"]])
        #expect(permission.isTimeSensitive)
        #expect(permission.notificationTitle == "Channel needs you")
        #expect(permission.notificationBody == "Needs permission: shell\ngit push origin main")

        let question = message("form", title: "  Release  ", body: "Deploy to production now?", ["kind": "question"])
        #expect(question.isTimeSensitive)
        #expect(question.notificationTitle == "Release needs you")
        #expect(question.notificationBody == "Deploy to production now?")

        let unnamed = message("form", title: "  ", body: "Choose a target.", ["kind": "question"])
        #expect(unnamed.isTimeSensitive)
        #expect(unnamed.notificationTitle == "Unbound needs you")
        #expect(unnamed.notificationBody == "Choose a target.")
    }

    @Test func anOlderPermissionWithoutAttentionKeepsItsExistingCopy() {
        let body = "Needs permission: shell"
        let permission = message("permission", body: body, ["resources": ["a", "b"], "resourceCount": 5], attention: false)
        #expect(!permission.isTimeSensitive)
        #expect(permission.notificationTitle == "Channel needs you")
        #expect(permission.notificationBody == body + "\na and 4 more")
        #expect(message("permission", body: body, ["resources": ["*"]], attention: false).notificationBody == body)
    }

    @Test func onlyAnExplicitlyMarkedFailedTurnGetsThePrivateCopy() {
        let failed: OCValue = ["outcome": "failed", "error": ["type": "provider.auth", "message": "Private details"]]
        let urgent = message("turn", body: "Failed", failed, attention: true)
        #expect(urgent.isTimeSensitive)
        #expect(urgent.notificationTitle == "Unbound needs you")
        #expect(urgent.notificationBody == "Open Unbound to continue.")
        #expect(message("turn", body: "Failed", failed).notificationBody == "Failed: Private details")
        #expect(message("turn", body: "Finished", ["outcome": "succeeded"], attention: true).notificationTitle == "Channel")
        #expect(message("form", body: "Setup", ["kind": "setup"]).notificationBody == "Setup")
        #expect(message("form", body: "Setup", ["kind": "question"], version: 2).notificationBody == "Setup")
    }

    @Test func ordinaryReplyAndAttentionPluginKeepTheirOwnCopy() {
        let turn = message("turn", title: "Garden", body: "Finished", ["text": "Try basil."])
        #expect(turn.notificationTitle == "Garden")
        #expect(turn.notificationBody == "Try basil.")
        let reminder = message("plugin", title: "While notifications were quiet", body: "1 approval")
        #expect(!reminder.isTimeSensitive)
        #expect(reminder.notificationTitle == "While notifications were quiet")
        #expect(reminder.notificationBody == "1 approval")
        #expect(reminder.requestTarget == nil)
        #expect(message("clear", body: nil).notificationBody == nil)
    }

    @Test func exactTargetMatchesOwnerIDAndKindAndKeepsTheParentForNavigation() throws {
        let target = try #require(message("form", body: "Choose",
                                          ["kind": "question", "replySessionID": "worker", "formID": "id"]).requestTarget)
        #expect(target.conversationID == "ses")
        #expect(target.sessionID == "worker")
        #expect(target.anchor == .init(sessionID: "worker", requestID: "id", kind: .form))
        #expect(target.anchor != .init(sessionID: "worker", requestID: "other", kind: .form))
        #expect(target.anchor != .init(sessionID: "worker", requestID: "id", kind: .permission))
        let sibling = try #require(message("form", body: "Choose",
                                           ["kind": "question", "replySessionID": "sibling", "formID": "id"]).requestTarget)
        #expect(Set([target.anchor, sibling.anchor]).count == 2)
    }

    @Test func unverifiedPayloadOnlyRoutesToConversation() {
        #expect(message("permission", body: "Permission", ["replySessionID": "worker", "requestID": "other"]).requestTarget == nil)
        #expect(message("form", body: "Decision", ["kind": "question", "formID": "id"]).requestTarget == nil)
        #expect(message("form", body: "Decision",
                        ["kind": "mcp-elicitation", "replySessionID": "global", "formID": "id"]).requestTarget == nil)
        #expect(message("permission", body: "Permission",
                        ["replySessionID": "ses", "requestID": "id"], version: 2).requestTarget == nil)
        #expect(message("permission", body: "Permission",
                        ["replySessionID": "ses", "requestID": "id"]).requestTarget?.sessionID == "ses")
    }

    @Test func onlyTheLiveRequestOnItsOwningSessionCanBeRevealed() throws {
        let target = try #require(message("permission", body: "Permission",
                                         ["replySessionID": "worker", "requestID": "id"]).requestTarget)
        #expect(!target.isPending(in: []))
        #expect(!target.isPending(in: [["sessionID": "other-worker", "id": "id"]]))
        #expect(!target.isPending(in: [["sessionID": "worker", "id": "other"]]))
        #expect(target.isPending(in: [["sessionID": "worker", "id": "id"], ["sessionID": "worker", "id": "other"]]))
    }

    @Test func aFailedLookupIsNotASettledRequest() throws {
        let target = try #require(message("permission", body: "Permission",
                                         ["replySessionID": "worker", "requestID": "id"]).requestTarget)
        #expect(target.status(from: nil) == .unavailable)
        #expect(target.status(from: []) == .absent)
        #expect(target.status(from: [["sessionID": "another", "id": "id"]]) == .absent)
        #expect(target.status(from: [["sessionID": "worker", "id": "id"], ["sessionID": "worker", "id": "other"]]) == .pending)
    }

    @Test func twoFailedLookupsLeaveTheNextReconnectAndExplicitRefreshEligible() {
        var attempts = OCPushRequestAttempts()
        #expect(attempts.canCheck(.locate, connection: 1, refresh: 10))
        attempts.checked(.locate, connection: 1, refresh: 10)
        #expect(!attempts.canCheck(.locate, connection: 1, refresh: 10))
        #expect(attempts.canCheck(.locate, connection: 2, refresh: 10))
        attempts.checked(.locate, connection: 2, refresh: 10)
        #expect(!attempts.canCheck(.locate, connection: 2, refresh: 10))
        #expect(attempts.canCheck(.locate, connection: 3, refresh: 10))
        attempts.checked(.locate, connection: 3, refresh: 10)
        #expect(!attempts.canCheck(.locate, connection: 2, refresh: 10))
        #expect(attempts.canCheck(.locate, connection: 3, refresh: 11))
        attempts.checked(.locate, connection: 3, refresh: 11)
        #expect(!attempts.canCheck(.locate, connection: 3, refresh: 11))
        #expect(attempts.canCheck(.reveal, connection: 3, refresh: 11))
        attempts.checked(.reveal, connection: 3, refresh: 11)
        #expect(!attempts.canCheck(.reveal, connection: 3, refresh: 11))
    }

}

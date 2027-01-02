import Foundation
import Testing
@testable import OpenCodeKit

@Suite struct OCPresentationTests {
    @Test(arguments: [("", nil), ("   ", nil), ("Sam", "S"), ("sam rivera", "SR"), ("Sam de la Cruz", "SC")] as [(String, String?)])
    func initials(name: String, expected: String?) {
        #expect(OCOwnerName.initials(name) == expected)
    }

    @Test(arguments: [(0, "Hello"), (4, "Hello"), (5, "Good morning"), (12, "Good afternoon"), (18, "Good evening"), (23, "Good evening")])
    func greeting(hour: Int, hello: String) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 2, hour: hour)))
        #expect(OCOwnerName.greeting("", at: date, calendar: calendar) == hello)
        #expect(OCOwnerName.greeting(" Sam Rivera", at: date, calendar: calendar) == hello + ", Sam")
    }

    @Test func taskBriefRemovesOnlyNativeFraming() {
        let framing = "You are a subagent spawned by another session."
        #expect(OCTaskBrief.text(framing + "\n\nReview the notes.", inTask: true) == "Review the notes.")
        #expect(OCTaskBrief.text(framing, inTask: true) == nil)
        #expect(OCTaskBrief.text("Review the notes.", inTask: true) == nil)
        #expect(OCTaskBrief.text("I said: " + framing, inTask: true) == nil)
        #expect(OCTaskBrief.text(nil, inTask: true) == nil)
        #expect(OCTaskBrief.text(framing + "\n\nReview the notes.", inTask: false) == nil)
    }

    @Test(arguments: [("shell", "Run a command"), ("bash", "Run a command"), ("subagent", "Start a task"),
                      ("execute", "Run tools"), ("imessage-send_send_message", "Send a text message"),
                      ("github_create_issue", "Create issue"), ("deploy", "Use deploy"), ("", "Approve an action")])
    func permissionActionNames(name: String, title: String) {
        #expect(OCPermissionAction(name).title == title)
        #expect(OCPermissionAction(name).source == (name == "github_create_issue" ? "github" : nil))
    }

    @Test(arguments: [("imessage-send_list_chats", "Messages"), ("linear_create_issue", "Linear"),
                      ("studio_run", "studio"), ("deploy", nil)] as [(String, String?)])
    func permissionSourceReadsAsTheConnection(name: String, source: String?) {
        #expect(OCPermissionAction(name).sourceName == source)
    }

    @Test func receiptsFollowTheMessageThatWasLastWhenAnswered() {
        func receipt(after: String?) -> OCPermissionReceipt {
            OCPermissionReceipt(place: "ses_a", after: after, subject: "git push", outcome: .alreadySaved)
        }
        let first = receipt(after: nil), hidden = receipt(after: "tool"), last = receipt(after: "reply")
        let unloaded = receipt(after: "gone")
        let placed = OCPermissionReceipt.placed([first, hidden, last, unloaded], rows: ["ask", "tool", "reply"],
                                                shown: ["ask", "reply"])
        #expect(placed == [nil: [first], "ask": [hidden], "reply": [last]])
        #expect(String(localized: last.message) == "Always allowed: git push")
    }

    @Test func anApprovalFollowsTheAnswerThatCameBeforeIt() throws {
        func message(_ id: String, _ content: [OCValue]) throws -> OCMessage {
            try OCMessage(raw: .object(["id": .string(id), "type": "assistant", "content": .array(content)]))
        }
        func receipt(after: String?) -> OCPermissionReceipt {
            OCPermissionReceipt(place: "ses_a", after: after, subject: "npm test", outcome: .alreadySaved)
        }
        let question: OCValue = ["id": "call_1", "type": "tool", "name": "question",
                                 "state": ["status": "completed", "input": ["questions": [["question": "Where to?", "options": []]]],
                                           "metadata": ["answers": [["Shop"]]]]]
        let rows = [try message("before", []), try message("asked", [question]), try message("later", [])]
        let sent = try #require(rows[1].parts.first.flatMap { OCSentDecisions($0) })
        let line = OCPlacedDecisions(decisions: sent, sessionID: "ses_a", place: "ses_a", after: "asked", task: nil)
        let early = receipt(after: "before"), same = receipt(after: "asked"), late = receipt(after: "later")
        let split = OCPermissionReceipt.around([line], [early, same, late], rows: rows)
        #expect(split.before == [early] && split.after == [same, late])
        // Without an answered question there, nothing moves.
        #expect(OCPermissionReceipt.around([], [early, late], rows: rows).before == [early, late])
    }

    @Test func denyingAStepLetsTheRestOfTheWorkGoOn() throws {
        func answer(_ decision: OCPermissionDecision, note: String? = nil) -> OCPermissionAnswer {
            OCPermissionAnswer(sessionID: "ses_a", requestID: "per_1", decision: decision, action: "shell", message: note, place: "ses_a")
        }
        // OpenCode ends the turn when a denial comes without any words.
        let plain = try #require(answer(.reject).feedback)
        #expect(plain.hasPrefix("The owner declined this step."))
        #expect(!plain.contains("\n"))
        #expect(answer(.reject, note: "Use the test folder.").feedback == "Use the test folder.")
        #expect(answer(.once).feedback == nil)
        #expect(answer(.always).feedback == nil)
        #expect(OCActivityProblem.reason(["type": "permission.rejected", "message": .string(plain)]) == "Permission was declined.")
    }

    @Test func parentChatFindsOnlyItsOwnWorkersRequest() throws {
        func session(_ id: String, parent: String? = nil) throws -> OCSession {
            var raw: [String: OCValue] = ["id": .string(id), "title": .string(id), "time": ["created": 1, "updated": 1]]
            if let parent { raw["parentID"] = .string(parent) }
            return try OCSession(raw: .object(raw))
        }
        let rows = try [session("ses_a"), session("ses_b"), session("ses_child", parent: "ses_a"),
                        session("ses_deep", parent: "ses_child")]
        let ask = try #require(OCTaskDecision(sessionID: "ses_deep", kind: .permission, raw: [
            "id": "per_1", "sessionID": "ses_deep", "action": "shell",
        ]))
        let directory = OCTaskDirectory(sessions: rows, active: [], decisions: ["ses_deep": [ask]])
        #expect(directory.waiting(under: "ses_a").map(\.decision) == [ask])
        #expect(directory.waiting(under: "ses_child").map(\.task.id) == ["ses_deep"])
        #expect(directory.waiting(under: "ses_b").isEmpty)
        #expect(directory.waiting(under: "ses_deep").isEmpty)
    }

    @Test func projectRulesAreExactAndKeepTheFile() throws {
        let grant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "deploy", resources: ["site", "site"])
        #expect(grant.resources == ["site"])
        let file = OCFile(directory: "/work", name: "opencode.jsonc", original: Data("""
        {
          // Keep this
          "permissions": [{"action": "deploy", "resource": "*", "effect": "ask"}]
        }
        """.utf8))
        let data = try #require(try grant.editing(file, entries: []))
        #expect(String(decoding: data, as: UTF8.self).contains("// Keep this"))
        #expect(try OCJSONDocument(data).value["permissions"].array.last
            == ["action": "deploy", "resource": "site", "effect": "allow"])
        let saved = OCFile(directory: "/work", name: "opencode.jsonc", original: data)
        #expect(try grant.editing(saved, entries: []) == nil)
    }

    @Test func broadProjectRuleNeverOverridesADenial() throws {
        let grant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "deploy", resources: [])
        #expect(grant.resources == ["*"])
        let file = OCFile(directory: "/work", name: "opencode.jsonc", original: nil)
        #expect(try grant.editing(file, entries: []) != nil)
        let denial: OCValue = ["info": ["permissions": [["action": "deploy", "resource": "production", "effect": "deny"]]]]
        let data = try #require(try grant.editing(file, entries: [denial]))
        #expect(try OCJSONDocument(data).value["permissions"].array == [
            ["action": "deploy", "resource": "*", "effect": "allow"],
            ["action": "deploy", "resource": "production", "effect": "deny"]
        ])
        let saved = OCFile(directory: "/work", name: "opencode.jsonc", original: data)
        #expect(try grant.editing(saved, entries: [denial]) == nil)
        let expanded = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "deploy", resources: ["{env:HOME}"])
        #expect(expanded.resources == ["?env:HOME}"])
        #expect(try expanded.editing(file, entries: []) != nil)
    }

    @Test func aRuleThatWasOvertakenIsWrittenAgainAndUnrelatedDenialsStayOut() throws {
        func rule(_ resource: String, _ effect: String) -> OCValue {
            ["action": "shell", "resource": .string(resource), "effect": .string(effect)]
        }
        let grant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: ["ls *.txt"])
        let file = OCFile(directory: "/work", name: "opencode.jsonc", original: nil)
        #expect(try grant.additions(to: file, entries: [["info": ["permissions": .array([rule("rm *", "deny")])]]])
            == [rule("ls *.txt", "allow")])
        #expect(try grant.additions(to: file, entries: [["info": ["permissions": .array([
            rule("ls *.txt", "allow"), rule("*", "ask")
        ])]]]) == [rule("ls *.txt", "allow")])
        #expect(try grant.additions(to: file, entries: [["info": ["permissions": .array([
            rule("ls *", "deny"), rule("*", "allow")
        ])]]]).isEmpty)
    }

    @Test(arguments: [("rm *", "rm", true), ("rm *", "rm -r a", true), ("ls *.txt", "rm *", false), ("*", "", true),
                      ("a?c", "abc", true), ("*x", "y*", true), ("git *", "github", false)] as [(String, String, Bool)])
    func wildcardsMeet(first: String, second: String, expected: Bool) {
        #expect(OCWildcard.overlaps(first, second) == expected)
        #expect(OCWildcard.overlaps(second, first) == expected)
    }

    @Test(arguments: [("*", "ls *", true), ("ls *", "*", false), ("git *", "git", true), ("git", "git *", false),
                      ("git *", "git status *", true), ("git status *", "git *", false), ("git *", "github", false),
                      ("*.env*", "*.env", true), ("a?c", "abc", true), ("abc", "a?c", false),
                      ("*x", "y*", false)] as [(String, String, Bool)])
    func wildcardsCover(pattern: String, candidate: String, expected: Bool) {
        #expect(OCWildcard.covers(pattern, candidate) == expected)
    }

    @Test func wildcardGrantPersistsWhenAnAskAndADenyShareTheAction() throws {
        func rule(_ action: String, _ resource: String, _ effect: String) -> OCValue {
            ["action": .string(action), "resource": .string(resource), "effect": .string(effect)]
        }
        let file = OCFile(directory: "/work", name: "opencode.jsonc", original: nil)
        let configured: OCValue = ["info": ["permissions": .array([
            rule("shell", "git push --force *", "deny"),
            rule("shell", "git commit *", "ask")
        ])]]
        let grant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: ["git *"])
        let added = try grant.additions(to: file, entries: [configured])
        #expect(added == [rule("shell", "git *", "allow"), rule("shell", "git push --force *", "deny")])
        let data = try #require(try grant.editing(file, entries: [configured]))
        let saved = OCFile(directory: "/work", name: "opencode.jsonc", original: data)
        #expect(try grant.editing(saved, entries: [configured]) == nil)

        // A partially overlapping ask is not widened or turned into a new allow beyond the grant.
        let partial: OCValue = ["info": ["permissions": .array([
            rule("shell", "git push --force *", "deny"),
            rule("shell", "*x", "ask")
        ])]]
        let narrower = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: ["git *"])
        #expect(try narrower.additions(to: file, entries: [partial])
            == [rule("shell", "git *", "allow"), rule("shell", "git push --force *", "deny")])
    }

    @Test func broaderDenialsAreNotReappendedAfterANewGrant() throws {
        func rule(_ action: String, _ resource: String, _ effect: String) -> OCValue {
            ["action": .string(action), "resource": .string(resource), "effect": .string(effect)]
        }
        let file = OCFile(directory: "/work", name: "opencode.jsonc", original: nil)

        // Baseline deny-all followed by narrower allow/ask rules: approving ls * must not re-append *: deny.
        let baseline: OCValue = ["info": ["permissions": .array([
            rule("*", "*", "deny"),
            rule("shell", "git *", "allow"),
            rule("shell", "ls *", "ask")
        ])]]
        let lsGrant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: ["ls *"])
        #expect(try lsGrant.additions(to: file, entries: [baseline]) == [rule("shell", "ls *", "allow")])

        // Action-wide deny: approving the whole action or a narrower wildcard must not append deny after allow.
        let videoDeny: OCValue = ["info": ["permissions": .array([rule("generate_video", "*", "deny")])]]
        let videoGrant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "generate_video", resources: [])
        #expect(try videoGrant.additions(to: file, entries: [videoDeny]) == [rule("generate_video", "*", "allow")])

        let allDeny: OCValue = ["info": ["permissions": .array([rule("*", "*", "deny")])]]
        let npmGrant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: ["npm *"])
        #expect(try npmGrant.additions(to: file, entries: [allDeny]) == [rule("shell", "npm *", "allow")])

        // Broader wildcard deny (git *) must not be re-appended after approving narrower git status *.
        let gitDeny: OCValue = ["info": ["permissions": .array([
            rule("shell", "git *", "deny"),
            rule("shell", "git log *", "allow"),
            rule("shell", "git status *", "ask")
        ])]]
        let statusGrant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: ["git status *"])
        #expect(try statusGrant.additions(to: file, entries: [gitDeny]) == [rule("shell", "git status *", "allow")])

        // A narrower deny inside the approved pattern is still preserved while the broader deny stays before it.
        let nestedDeny: OCValue = ["info": ["permissions": .array([
            rule("shell", "git *", "deny"),
            rule("shell", "git status secret*", "deny")
        ])]]
        let expected = [rule("shell", "git status *", "allow"), rule("shell", "git status secret*", "deny")]
        #expect(try statusGrant.additions(to: file, entries: [nestedDeny]) == expected)
        let savedData = try #require(try statusGrant.editing(file, entries: [nestedDeny]))
        let savedFile = OCFile(directory: "/work", name: "opencode.jsonc", original: savedData)
        #expect(try statusGrant.editing(savedFile, entries: [nestedDeny]) == nil)

        // A deny already shadowed by a later ask is not resurrected.
        let shadowedDeny: OCValue = ["info": ["permissions": .array([
            rule("shell", "git reset *", "deny"),
            rule("shell", "git *", "ask")
        ])]]
        let gitGrant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: ["git *"])
        #expect(try gitGrant.additions(to: file, entries: [shadowedDeny]) == [rule("shell", "git *", "allow")])

        // A narrower deny placed after a baseline deny-all still survives an action-wide allow.
        let afterBaseline: OCValue = ["info": ["permissions": .array([
            rule("*", "*", "deny"),
            rule("shell", "rm *", "deny")
        ])]]
        let shellGrant = OCPermissionGrant(sessionID: "ses_a", requestID: "per_a", action: "shell", resources: [])
        #expect(try shellGrant.additions(to: file, entries: [afterBaseline]) == [
            rule("shell", "*", "allow"),
            rule("shell", "rm *", "deny")
        ])
    }
}

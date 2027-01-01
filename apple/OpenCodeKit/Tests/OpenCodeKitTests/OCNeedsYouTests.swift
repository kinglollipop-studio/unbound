import Foundation
import Testing
@testable import OpenCodeKit

struct OCNeedsYouTests {
    private func session(_ id: String, parent: String? = nil, updated: Int = 1, directory: String = "/fixture/project") throws -> OCSession {
        var raw: [String: OCValue] = ["id": .string(id), "title": .string(id), "time": ["created": 1, "updated": .number(Decimal(updated))]]
        if let parent { raw["parentID"] = .string(parent) }
        raw["location"] = ["directory": .string(directory)]
        return try OCSession(raw: .object(raw))
    }

    /// An ID as OpenCode makes it: the time in milliseconds, then a counter.
    private func requestID(_ kind: String, at date: Date) -> String {
        let value = (Int64(date.timeIntervalSince1970 * 1000) % (1 << 36)) << 12 | 1
        let digits = String(value, radix: 16)
        return kind + "_" + String(repeating: "0", count: 12 - digits.count) + digits + "aBcDeFgHiJkLmN"
    }

    private func ask(_ session: String, _ kind: OCTaskDecision.Kind, at date: Date, title: String = "") throws -> OCTaskDecision {
        let id = requestID(kind == .form ? "frm" : "per", at: date)
        return try #require(OCTaskDecision(sessionID: session, kind: kind, raw: kind == .form
            ? ["id": .string(id), "sessionID": .string(session), "title": .string(title),
               "fields": [["key": "q", "type": "string", "title": "Which day?"]]]
            : ["id": .string(id), "sessionID": .string(session), "action": "shell"]))
    }

    @Test func readsWhenARequestWasMade() throws {
        let now = Date(timeIntervalSince1970: 1_798_212_194)
        // Made by OpenCode 2.6.7.
        let real = try #require(OCNeed.asked("per_2a4b562b10015hnfwoMElA4bWe", now: now))
        #expect(Int(real.timeIntervalSince1970) == 1_798_059_680)
        let asked = now.addingTimeInterval(-3 * 60 * 60)
        #expect(abs(try #require(OCNeed.asked(requestID("frm", at: asked), now: now)).timeIntervalSince(asked)) < 0.01)
        // The server's clock runs a minute ahead.
        #expect(OCNeed.asked(requestID("frm", at: now.addingTimeInterval(60)), now: now) == now)
        #expect(OCNeed.asked("per_1", now: now) == nil)
        #expect(OCNeed.asked("request", now: now) == nil)
        #expect(OCNeed.asked("per_zzzzzzzzzzzz", now: now) == nil)
    }

    @Test func listsEveryProjectTheOldestFirst() throws {
        let now = Date(timeIntervalSince1970: 1_798_212_194)
        let party = try ask("ses_party", .form, at: now.addingTimeInterval(-10_800), title: "Pick the date")
        let photos = try ask("ses_worker", .permission, at: now.addingTimeInterval(-2_400))
        let letter = try ask("ses_letter", .form, at: now.addingTimeInterval(-300))
        let directory = try OCTaskDirectory(
            sessions: [session("ses_letter"), session("ses_photos"), session("ses_party"), session("ses_worker", parent: "ses_photos")],
            active: [], decisions: ["ses_letter": [letter], "ses_worker": [photos], "ses_party": [party]])
        let needs = OCNeed.all(in: directory, now: now)
        #expect(needs.map(\.channel.id) == ["ses_party", "ses_photos", "ses_letter"])
        #expect(needs.map(\.task) == [nil, "ses_worker", nil])
        #expect(needs.map(\.title) == ["Pick the date", "Run a command", "Which day?"])
        #expect(OCNeed.all(in: nil).isEmpty)
        #expect(OCNeed.count(1) == "1 needs you")
        #expect(OCNeed.count(needs.count) == "3 need you")
    }

    @Test func opensTheNextQuestionAfterAnAnswer() throws {
        let now = Date(timeIntervalSince1970: 1_798_212_194)
        let ids = ["ses_a", "ses_b", "ses_c"]
        var decisions: [String: [OCTaskDecision]] = [:]
        for (index, id) in ids.enumerated() { decisions[id] = [try ask(id, .form, at: now.addingTimeInterval(Double(index - 10) * 60))] }
        let rows = OCNeed.all(in: OCTaskDirectory(sessions: try ids.map { try session($0) }, active: [], decisions: decisions), now: now)
        let keys = rows.map(\.id)
        #expect(OCNeed.next(after: keys[0], in: rows, answered: [keys[0]]) == keys[1])
        #expect(OCNeed.next(after: keys[2], in: rows, answered: [keys[2]]) == keys[0])
        #expect(OCNeed.next(after: keys[1], in: rows, answered: Set(keys)) == nil)
    }

    @Test func aWorkerQuestionKeepsItsWorktreeInNeedsYou() throws {
        let now = Date(timeIntervalSince1970: 1_798_212_194)
        let channel = try session("ses_channel")
        let worker = try session("ses_worker", parent: channel.id, directory: "/fixture/worktree")
        let question = try ask(worker.id, .form, at: now)
        let directory = OCTaskDirectory(sessions: [channel, worker], active: [], decisions: [worker.id: [question]])
        let need = try #require(OCNeed.all(in: directory, now: now).first)
        #expect(need.channel.directory == "/fixture/project" && need.folder == worker.directory)
        #expect(OCDecisionPictures.folder(for: question.raw, fallback: need.folder) == "/fixture/worktree")
    }

    @Test func saysHowLongItWaited() {
        let now = Date(timeIntervalSince1970: 1_798_212_194)
        #expect(OCNeed.wait(since: now.addingTimeInterval(-20), now: now) == "now")
        #expect(OCNeed.wait(since: now.addingTimeInterval(-300), now: now).hasPrefix("5"))
        #expect(OCNeed.wait(since: now.addingTimeInterval(-3 * 3_600 - 3_000), now: now).hasPrefix("3"))
        #expect(OCNeed.wait(since: now.addingTimeInterval(-50 * 3_600), now: now).hasPrefix("2"))
    }

    @Test func repeatsTheAnswerInOneLine() {
        let form = OCFormData(raw: ["fields": [
            ["key": "day", "type": "string", "title": "Day", "options": [["value": "sat", "label": "Saturday"], ["value": "sun", "label": "Sunday"]]],
            ["key": "loud", "type": "boolean", "title": "Music"],
            ["key": "secret", "type": "string", "title": "Hidden", "hidden": true],
        ]])
        #expect(form.words(for: ["day": "sat", "loud": true, "secret": "x"]) == "Saturday, Yes")
        #expect(form.words(for: [:]) == "Answered")
        #expect(OCPermissionDecision.reject.answered == "Not allowed")
    }
}

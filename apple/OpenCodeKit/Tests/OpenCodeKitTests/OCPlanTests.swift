import Foundation
import Testing
@testable import OpenCodeKit

struct OCPlanTests {
    @Test func goalsHaveRingsOfTheirOwn() {
        #expect((0..<3).map(OCPlan.goalTint) == ["orange", "teal", "purple"])
        #expect(OCPlan.goalTint(6) == "orange")
    }

    private func plan(_ extra: [String: OCValue] = [:]) -> OCPlan {
        let base: [String: OCValue] = [
            "goals": [["id": 1, "title": "Garden open in May", "horizon": "long", "state": "open", "due": "2027-05-01"],
                      ["id": 2, "title": "Tools stay dry", "horizon": "short", "state": "open"],
                      ["id": 3, "title": "A place to sit", "horizon": "short", "state": "reached"]],
            "ledgers": [
                ["id": "L1", "title": "Garden shed", "goal": "A dry shed", "due": "2027-03-31", "goals": [2], "milestones": [
                    ["id": 1, "title": "Drawing", "state": "done", "steps": [["id": 1, "title": "Measure", "state": "done"]]],
                    ["id": 2, "title": "Wood is ordered", "state": "now", "reason": "the shop", "steps": [
                        ["id": 2, "title": "Compare prices", "state": "done"],
                        ["id": 3, "title": "Pick a wood", "state": "owner", "sessionID": "ses_b"]]],
                    ["steps": [["id": 4, "title": "Paint", "state": "open"]], "state": "ahead"]],
                 "decisions": [["id": 1, "title": "Cedar", "why": "It lasts"]],
                 "risks": [["id": 2, "title": "Rain", "plan": "Rent a tent"]]]],
            "requests": [["id": "R1", "title": "Bench", "state": "owner", "reason": "Pick a wood"]],
            "archive": [["id": "L9", "kind": "ledger", "title": "Fence", "state": "done", "outcome": "It stands"]],
            "archived": 60
        ]
        return OCPlan(.object(base.merging(extra) { $1 }))
    }

    @Test func readsTheLedgersFormat() throws {
        let plan = plan()
        let shed = try #require(plan.ledgers.first)
        #expect(plan.goals.first?.long == true)
        #expect(shed.stops.map(\.state) == [.done, .now])
        #expect(shed.loose.map(\.title) == ["Paint"])
        #expect(shed.decisions == [try #require(OCPlan.Decision(["title": "Cedar", "why": "It lasts"], detail: "why"))])
        #expect(shed.risks.first?.detail == "Rent a tent")
        #expect(plan.asks.first?.state == .owner)
        #expect(plan.archive.first?.outcome == "It stands")
        #expect(plan.archived == 60)
        #expect(OCPlan(["goals": [], "ledgers": []]).isEmpty)
    }

    @Test func whatWaitsForTheOwnerComesFirst() throws {
        #expect(plan().ledgers.first?.next == .owner("Pick a wood"))
        let calm = try #require(OCPlan.Ledger(["id": "L", "title": "Shed", "milestones": [
            ["title": "Drawing", "state": "done"], ["title": "Wood", "state": "ahead"]]]))
        #expect(calm.next == .next("Wood"))
        let small = try #require(OCPlan.Ledger(["id": "S", "title": "Bench", "milestones": [
            ["state": "now", "steps": [["title": "Saw", "state": "done"], ["title": "Sand", "state": "working"]]]]]))
        #expect(small.stops.isEmpty)
        #expect(small.next == .now("Sand"))
        #expect(small.progress == 0.5)
    }

    @Test func aRingNeverGoesBackWhenWorkFinishes() {
        let goal = plan().goals[1]
        let before = plan().progress(of: goal)
        #expect(before == 0.75)
        let after = plan(["ledgers": [], "archive": [["id": "L1", "title": "Garden shed", "state": "done", "goals": [2]]]])
        #expect(after.progress(of: goal) > before)
        #expect(after.progress(of: goal) < 1)
        #expect(plan().progress(of: plan().goals[2]) == 1)
        #expect(plan().progress(of: plan().goals[0]) == 0)
    }

    @Test func aDayIsTheSameDayEverywhere() throws {
        for zone in ["Pacific/Kiritimati", "America/New_York", "Pacific/Pago_Pago"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(identifier: zone))
            let day = try #require(OCPlan.day("2027-03-31", calendar: calendar))
            #expect(calendar.dateComponents([.year, .month, .day], from: day) == DateComponents(year: 2027, month: 3, day: 31))
        }
        #expect(OCPlan.day("soon") == nil)
    }

    @Test func eachPieceKeepsItsOwnColor() {
        func tints(_ ids: [String]) -> [String: String] {
            OCPlan(["ledgers": .array(ids.map { ["id": .string($0), "title": "Work"] })]).tints
        }
        let all = tints(["La", "Lb", "Lc", "Ld", "Le", "Lf"])
        #expect(Set(all.values).count == 6)
        #expect(tints(["Lb", "La"]) == tints(["La", "Lb"]))
        #expect(tints((0..<9).map { "L\($0)" }).count == 9)
    }

    @Test func thePlansQuoteNamesItsLedger() throws {
        let quote = OCReplyTo(plan: try #require(plan().ledgers.first))
        let prompt = quote.prompt("Start later.")
        #expect(prompt == "In reply to the plan in ledger L1:\n> Garden shed\n\nStart later.")
        #expect(quote.name == "Plan")
        let read = try #require(OCReplyTo.read(["metadata": [OCReplyTo.key: quote.metadata]], text: prompt))
        #expect(read.reply == quote)
        #expect(read.words == "Start later.")
    }
}

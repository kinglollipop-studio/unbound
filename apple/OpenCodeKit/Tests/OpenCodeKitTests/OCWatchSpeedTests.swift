import Foundation
import Testing
@testable import OpenCodeKit

struct OCWatchSpeedTests {
    private func session(_ id: String, directory: String = "/fixture") throws -> OCSession {
        try OCSession(raw: ["id": .string(id), "location": ["directory": .string(directory)]])
    }

    @Test func cacheRetainsOnlyReadWordsAndRecentChats() throws {
        var snapshot = OCWatchSnapshot()
        let root = try OCSession(raw: [
            "id": "root", "title": "Train plans", "location": ["directory": "/fixture"],
            "metadata": ["unbound.sidebar": ["primary": true], "private": "omit"], "other": "omit",
        ])
        snapshot.save(chats: [root])
        for i in 0..<10 {
            snapshot.save(lines: [WatchLine(id: "line", mine: false, text: "Reply \(i)")], in: try session("chat-\(i)"))
        }
        #expect(snapshot.sessions.map(\.id) == ["root"])
        #expect(snapshot.sessions.first?.raw["metadata"]["private"] == .null)
        #expect(snapshot.sessions.first?.raw["other"] == .null)
        #expect(snapshot.lines(in: try session("chat-0")).isEmpty)
        let latest = try session("chat-9")
        #expect(snapshot.lines(in: latest).first?.text == "Reply 9")
        #expect(snapshot.lines(in: try session("chat-9", directory: "/other")).isEmpty)
        snapshot.save(lines: [], in: latest)
        #expect(snapshot.lines(in: latest).isEmpty)
    }

    @Test func aDifferentLinkCannotReadTheCacheAndDisconnectRemovesIt() throws {
        let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let address = try #require(URL(string: "http://127.0.0.1:49199"))
        let first = OCWatchLink(address: address, token: "synthetic-first", name: "Fixture")
        let second = OCWatchLink(address: address, token: "synthetic-second", name: "Fixture")
        let cache = OCWatchCache(link: first, directory: directory)
        let other = OCWatchCache(link: second, directory: directory)
        var snapshot = OCWatchSnapshot()
        let chat = try session("chat")
        snapshot.save(lines: [WatchLine(id: "line", mine: true, text: "Private words.")], in: chat)
        cache.save(snapshot)
        #expect(cache.load()?.lines(in: chat).first?.text == "Private words.")
        #expect(other.load() == nil)
        cache.save(snapshot)
        cache.clear()
        #expect(cache.load() == nil)
    }

    @Test func aLegacyUnscopedLineCannotBeReusedButItsCardStillLoads() throws {
        let encoded = Data("""
            {"version":1,"chats":[{"id":"chat","title":"Saved card","location":{"directory":"/fixture"}}],
             "recent":[{"id":"chat","lines":[{"id":"old","mine":false,"text":"Unscoped words"}]}]}
            """.utf8)
        let snapshot = try JSONDecoder().decode(OCWatchSnapshot.self, from: encoded)
        let chat = try #require(snapshot.sessions.first)
        #expect(chat.title == "Saved card")
        #expect(snapshot.lines(in: chat).isEmpty)
    }

    @Test func partialDecisionReadsDoNotRemovePendingItems() {
        var prior = OCWatchDecisionRows(permissions: [["id": "permit"]], forms: [["id": "question"]])
        prior.apply(.init(permissions: [], forms: nil))
        #expect(prior.permissions == [])
        #expect(prior.forms == [["id": "question"]])
        prior.apply(.init(permissions: nil, forms: []))
        #expect(prior.forms == [])
    }

    @Test func concurrentTaskLookupsReuseTheirKnownParent() async throws {
        let root = try OCSession(raw: ["id": "root", "title": "Root"])
        let counter = WatchReadCounter()
        let ids = Set((0..<15).map { "task-\($0)" })
        let sessions = await OCWatchReads.resolve(ids, known: [root.id: root]) { id in
            await counter.begin(id)
            await Task.yield()
            let session = try? OCSession(raw: ["id": .string(id), "title": "Task", "parentID": "root"])
            await counter.end()
            return session
        }
        let facts = await counter.result()
        #expect(Set(sessions.keys) == ids.union(["root"]))
        #expect(Set(facts.0) == ids)
        #expect(facts.0.count == 15)
        #expect(facts.1 <= 4)
    }

    @Test func savedLinesNeverOutliveWhatHasArrived() throws {
        func saved(_ id: String) -> WatchLine { WatchLine(id: id, mine: false, text: id) }
        func owner(_ id: String) throws -> OCMessage {
            try OCMessage(raw: ["id": .string(id), "type": "user", "text": .string(id), "metadata": ["unbound.owner": true]])
        }
        let kept = ["old", "deleted", "ask", "gone"].map(saved)
        #expect(WatchTranscript(rows: [], hasEarlier: true).lines(over: kept, visibilityConfirmed: true).isEmpty)
        // A line that arrived replaces its saved copy, and nothing saved after it survives.
        let ask = try owner("ask")
        let current = WatchTranscript(rows: [ask], hasEarlier: true, removedIDs: ["deleted"])
        #expect(current.lines(over: kept, visibilityConfirmed: true).map(\.id) == ["old", "ask"])
        #expect(current.lines(over: kept, visibilityConfirmed: false).map(\.id) == ["ask"])
        // A row that arrived hidden stays hidden, although it was saved as a line.
        let quiet = try OCMessage(raw: ["id": "ask", "type": "assistant",
                                        "content": [["type": "text", "text": "<quiet>No update.</quiet>"]]])
        let done = try OCMessage(raw: ["id": "done", "type": "idle", "outcome": "succeeded"])
        #expect(WatchTranscript(rows: [quiet, done]).lines(over: kept, visibilityConfirmed: true).isEmpty)
        // The page starts inside a turn, before anyone can say who the row was for.
        #expect(WatchTranscript(rows: [quiet, done], hasEarlier: true, removedIDs: ["deleted"])
            .lines(over: kept, visibilityConfirmed: true).map(\.id) == ["old"])
    }

    @Test func lookupsShareFourSlotsAndOneRequestForEachSession() async {
        let counter = WatchReadCounter()
        let lookups = OCWatchLookups { id in
            await counter.begin(id)
            // Long enough for every caller to arrive while its session is still being read.
            try? await Task.sleep(for: .milliseconds(100))
            await counter.end()
            return try? OCSession(raw: ["id": .string(id), "title": "Task"])
        }
        let ids = (0..<12).map { "task-\($0)" }
        let found = await withTaskGroup(of: String?.self) { group in
            for id in ids + ids { group.addTask { await lookups.session(id)?.id } }
            var found: [String] = []
            for await id in group { if let id { found.append(id) } }
            return found
        }
        let facts = await counter.result()
        #expect(found.count == 24)
        #expect(facts.0.sorted() == ids.sorted())
        #expect(facts.1 <= 4)
    }
}

private actor WatchReadCounter {
    var ids: [String] = []
    var inFlight = 0
    var peak = 0

    func begin(_ id: String) { ids.append(id); inFlight += 1; peak = max(peak, inFlight) }
    func end() { inFlight -= 1 }
    func result() -> ([String], Int) { (ids, peak) }
}

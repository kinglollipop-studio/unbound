import Foundation
import Testing
@testable import OpenCodeKit

@Test func aWaitingChatAppearsInWatchWithoutBeingCalledARecentUser() {
    let recent = OCWatchMember(id: "ses_used", name: "Recent chat", waiting: false)
    let identity = OCWatchAttribution(source: "Shared Chrome", symbol: "globe", shared: true,
                                      lead: recent, recent: [recent])
    let entry = OCWatchRoster.Entry(id: "shared.chrome", screen: .chrome,
                                    sessions: [recent.id, "ses_waiting", "ses_other"], attention: ["ses_waiting"])
    let members = identity.members(in: entry) { _ in "Waiting chat" }
    #expect(members.map(\.id) == [recent.id, "ses_waiting"])
    #expect(members.map(\.waiting) == [false, true])
    #expect(identity.recent == [recent])
}

@Test func theNewestChromeActionWinsEvenWhenItsConversationWasSeenFirst() {
    var feed = WatchActionFeed()
    feed.start("Maple", call: "first")
    feed.start("Paperclip", call: "second")
    feed.start("Maple", call: "third")
    #expect(feed.log.latest { $0.place == .serverChrome }?.id == "Maple")

    // An older call finishing late is not a new screen action.
    feed.finish("Paperclip", call: "second")
    #expect(feed.log.latest { $0.place == .serverChrome }?.id == "Maple")
}

@Test func recentChromeActivitySurvivesAChangeOfScreenButNotTheTimeLimit() {
    var feed = WatchActionFeed()
    feed.start("Maple", call: "first")
    feed.start("Paperclip", call: "second")
    feed.start("Maple", call: "third")
    feed.start("Maple", call: "elsewhere", tool: "mac-studio_see")
    #expect(feed.log.recentUsers(at: feed.now) { $0 == .serverChrome } == ["Maple", "Paperclip"])
    #expect(feed.log.recentUsers(at: feed.now) { $0 == .mac("Mac Studio") } == ["Maple"])
    #expect(feed.log.recentUsers(at: feed.now.addingTimeInterval(180)) { $0 == .serverChrome }.isEmpty)
}

@Test func anUnsuccessfulCallDoesNotReplaceTheLastKnownScreenUser() {
    var feed = WatchActionFeed()
    feed.start("Maple", call: "first")
    feed.finish("Maple", call: "first")
    feed.start("Paperclip", call: "second")
    feed.finish("Paperclip", call: "second", failed: true)
    #expect(feed.log.recentUsers(at: feed.now) { $0 == .serverChrome } == ["Maple"])
    feed.log.reconnected()
    #expect(feed.log.recentUsers(at: feed.now) { $0 == .serverChrome }.isEmpty)
}

@Test func rejectedAndInterruptedActionsLeaveEarlierSuccessfulUseIntact() {
    var feed = WatchActionFeed()
    feed.start("Maple", call: "first")
    feed.finish("Maple", call: "first")
    feed.start("Paperclip", call: "rejected")
    feed.finish("Paperclip", call: "rejected", reportedError: true)
    #expect(feed.log.recentUsers(at: feed.now) { $0 == .serverChrome } == ["Maple"])
    feed.start("Paperclip", call: "interrupted")
    feed.log.accept("session.execution.interrupted", ["sessionID": "Paperclip"], now: feed.now)
    #expect(feed.log.recentUsers(at: feed.now) { $0 == .serverChrome } == ["Maple"])
}

private struct WatchActionFeed {
    var log = OCWatchLog()
    var now = Date(timeIntervalSince1970: 1_800_000_000)

    mutating func start(_ session: String, call: String, tool: String = "server-chrome_browser_click") {
        send("input.started", session, call, ["name": .string(tool)])
        send("called", session, call)
    }

    mutating func finish(_ session: String, call: String, failed: Bool = false, reportedError: Bool = false) {
        send(failed ? "failed" : "success", session, call, reportedError ? ["metadata": ["error": true]] : [:])
    }

    private mutating func send(_ stage: String, _ session: String, _ call: String, _ fields: [String: OCValue] = [:]) {
        now += 1
        let ids: [String: OCValue] = ["sessionID": .string(session), "assistantMessageID": "msg_fixture", "id": .string(call)]
        log.accept("session.tool." + stage, .object(ids.merging(fields) { $1 }), now: now)
    }
}

import Foundation
import Synchronization
import Testing
@testable import OpenCodeKit

private let hub = URL(string: "https://hub.example.ts.net:17421")!
private let token = "0123456789abcdef0123456789abcdef"

@Test func theViewOpensOnTheServersOwnAddressWithTheKeyOutOfRequests() throws {
    let page = try #require(OCServerChromeClient.page(on: hub, token: token, control: true))
    #expect(page.absoluteString == "https://hub.example.ts.net:17423/server-chrome/index.html#token=\(token)&control=1")
    let watching = try #require(OCServerChromeClient.page(on: hub, token: token, control: false))
    #expect(watching.fragment == "token=\(token)" && watching.query == nil)
}

@Test func theDesktopOpensOnTheSamePage() throws {
    let page = try #require(OCServerChromeClient.page(on: hub, token: token, control: true, screen: .desktop))
    #expect(page.fragment == "token=\(token)&control=1&desktop=1")
}

@Test func anUnsafeKeyOrAddressOpensNothing() {
    #expect(OCServerChromeClient.page(on: hub, token: "x&control=1&token=y0123456789", control: false) == nil)
    #expect(OCServerChromeClient.page(on: hub, token: "", control: true) == nil)
    #expect(OCServerChromeClient.page(on: URL(string: "http://127.0.0.1:4096")!, token: token, control: true) == nil)
}

private struct Request: Equatable, Sendable { let path: String, text: String?, turn: String?, offers: OCValue }

private final class Server: Sendable {
    let requests = Mutex<[Request]>([])
    let failing = Mutex<Set<String>>([])
    /// Calls that do their work, but whose answer gets lost.
    let lost = Mutex<Set<String>>([])
    let finished = Mutex(false)
    let answerGone = Mutex(false)
    let slow = Mutex(false)
    let slowRelease = Mutex(false)
    /// Whether the owner has Chrome, and whether they still had it when the conversation was told to carry on.
    let held = Mutex(false)
    let heldAtPrompt = Mutex(false)

    var paths: [String] { requests.withLock { $0.map(\.path) } }

    func answer(_ path: String, _ body: OCValue) -> OCValue? {
        requests.withLock { $0.append(Request(path: path, text: body["text"].string, turn: body["input"]["turn"].string,
                                            offers: body["metadata"]["unbound.quickAction"])) }
        if path.hasSuffix("release"), slowRelease.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.3) }
        if failing.withLock({ $0.contains(where: path.hasSuffix) }) { return nil }
        switch path.split(separator: "/").last {
        case "take":
            if slow.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.3) }
            held.withLock { $0 = true }
            if lost.withLock({ $0.contains("take") }) { return nil }
            return ["output": ["token": .string(token), "heldUntil": 1_800_000_900_000]]
        case "release":
            held.withLock { $0 = false }
            return ["output": ["released": true]]
        case "answer": return ["output": ["found": .bool(!answerGone.withLock { $0 })]]
        case "desktop": return ["output": ["token": .string(token)]]
        case "status": return ["output": ["running": true, "heldUntil": .null, "lastUse": ["sessionID": "ses_1", "at": 1_800_000_000_000]]]
        case "interrupt": return ["interrupted": .bool(!finished.withLock { $0 })]
        case "prompt":
            if slow.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.6) }
            heldAtPrompt.withLock { $0 = held.withLock { $0 } }
            return ["data": ["id": body["id"], "sessionID": "ses_1", "type": "user", "payload": ["text": body["text"]]]]
        default: return .null
        }
    }
}

@MainActor private func turn(_ server: Server, paused: OCServerChromeTurn.Paused?, every: Duration = .seconds(300)) throws -> OCServerChromeTurn {
    let api = try ChromeWire.api(server.answer)
    return OCServerChromeTurn(client: .init(api: api, directory: "/w"), sessions: .init(api: api), every: every,
                              offers: { $0 == "ses_1" ? .helpful : .off }) { paused }
}

@Suite(.serialized) @MainActor struct OCServerChromeTurnTests {
    private let expenses = OCServerChromeTurn.Paused(sessionID: "ses_worker", rootID: "ses_1", name: "Expenses", inStep: true)

    @Test func takingOverHoldsChromeBeforeItStopsTheConversation() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        try await wait { turn.phase == .using }
        #expect(turn.paused == expenses && turn.standing == .stopped && turn.page?.fragment?.hasSuffix("&control=1") == true)
        #expect(server.paths == ["/api/rpc/unbound.server-chrome/take", "/api/session/ses_worker/interrupt"])

        await turn.finish(carryOn: true)
        #expect(turn.phase == .over && turn.issue == nil)
        #expect(server.paths.suffix(2) == ["/api/rpc/unbound.server-chrome/release", "/api/session/ses_1/prompt"])
        #expect(server.requests.withLock { $0.last?.text } == OCServerChromeTurn.carryOn)
        // Without this the owner's next-step buttons stay away until they write again.
        #expect(server.requests.withLock { $0.last?.offers.bool } == true)
        screen.cancel()
    }

    @Test func theDesktopStopsNobodyAndLeavesChromeAlone() async throws {
        let server = Server()
        let api = try ChromeWire.api(server.answer)
        let turn = OCServerChromeTurn(screen: .desktop, client: .init(api: api, directory: "/w"), sessions: .init(api: api))
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        #expect(turn.paused == nil && turn.page?.fragment?.hasSuffix("&desktop=1") == true)
        await turn.finish(carryOn: false)
        #expect(turn.phase == .over && server.paths == ["/api/rpc/unbound.server-chrome/desktop"])
    }

    @Test func aConversationThatAskedIsNotStoppedAndHearsWhenYouAreDone() async throws {
        let server = Server()
        let api = try ChromeWire.api(server.answer)
        let ask = try #require(OCTakeoverAsk(["id": "ask_1", "sessionID": "ses_worker", "rootID": "ses_1", "screen": "chrome",
                                              "title": "Sign in to Google", "reason": "The notebook needs it.", "askedAt": 1]))
        #expect(ask.belongs(to: "ses_1") && ask.belongs(to: "ses_worker") && !ask.belongs(to: "ses_2"))
        #expect(OCTakeoverAsk(["id": "ask_1", "sessionID": "s", "screen": "phone", "title": "x"]) == nil)
        let turn = OCServerChromeTurn(client: .init(api: api, directory: "/w"), sessions: .init(api: api), ask: ask)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        await turn.finish(carryOn: false)
        let plugin = "/api/rpc/unbound.server-chrome/"
        #expect(turn.phase == .over && turn.issue == nil && server.paths == [plugin + "take", plugin + "release", plugin + "answer"])
    }

    @Test func everyScreenKeepsATurnOfItsOwn() async throws {
        let server = Server()
        var turns: [String?] = []
        for _ in 1...2 {
            let turn = try turn(server, paused: nil)
            let screen = Task { await turn.run() }
            defer { screen.cancel() }
            try await wait { turn.phase == .using }
            await turn.finish(carryOn: false)
            let sent = server.requests.withLock { $0.suffix(2).map(\.turn) }
            #expect(sent[0] != nil && sent[0] == sent[1])
            turns.append(sent[0])
        }
        #expect(turns[0] != turns[1])
    }

    @Test func leavingItPausedSendsNothing() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        await turn.finish(carryOn: false)
        #expect(turn.phase == .over && server.paths.last == "/api/rpc/unbound.server-chrome/release")
    }

    @Test func chromeStaysYoursWhenHandingItBackFails() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.failing.withLock { $0 = ["release"] }
        await turn.finish(carryOn: true)
        #expect(turn.phase == .using && turn.issue != nil)
        #expect(!server.paths.contains("/api/session/ses_1/prompt"))
    }

    @Test func theHoldIsRenewedWhileTheScreenIsOpen() async throws {
        let server = Server()
        let turn = try turn(server, paused: nil, every: .milliseconds(20))
        let screen = Task { await turn.run() }
        try await wait { server.paths.count >= 3 }
        screen.cancel()
        #expect(Set(server.paths) == ["/api/rpc/unbound.server-chrome/take"] && turn.phase == .using)
    }

    @Test func aServerThatDoesNotAnswerSaysSoAndCanBeTriedAgain() async throws {
        let server = Server()
        server.failing.withLock { $0 = ["take"] }
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { if case .failed = turn.phase { true } else { false } }
        #expect(turn.paused == nil)
        #expect(!server.paths.contains("/api/session/ses_worker/interrupt"))
        server.failing.withLock { $0 = [] }
        await turn.retry()
        #expect(turn.phase == .using && turn.paused == expenses)
    }

    @Test func doneThatCouldNotReachTheConversationOffersARetry() async throws {
        let server = Server()
        let api = try ChromeWire.api(server.answer)
        let ask = try #require(OCTakeoverAsk(["id": "ask_1", "sessionID": "ses_1", "screen": "chrome", "title": "Enter the code"]))
        let turn = OCServerChromeTurn(client: .init(api: api, directory: "/w"), sessions: .init(api: api), ask: ask)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.failing.withLock { $0 = ["answer"] }
        await turn.finish(carryOn: false)
        #expect(turn.phase == .over && turn.unansweredAsk == ask && turn.issue != nil)
        #expect(server.paths.filter { $0.hasSuffix("/answer") }.count == 1)

        server.failing.withLock { $0 = [] }
        await turn.retryAnswer()
        #expect(turn.unansweredAsk == nil && turn.issue == nil)
        #expect(server.paths.filter { $0.hasSuffix("/answer") }.count == 2)
    }

    @Test func aRetryAfterALostDoneReplySettlesInsteadOfAskingAgain() async throws {
        let server = Server()
        let api = try ChromeWire.api(server.answer)
        let ask = try #require(OCTakeoverAsk(["id": "ask_1", "sessionID": "ses_1", "screen": "chrome", "title": "Enter the code"]))
        let turn = OCServerChromeTurn(client: .init(api: api, directory: "/w"), sessions: .init(api: api), ask: ask)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.failing.withLock { $0 = ["answer"] }
        await turn.finish(carryOn: false)
        #expect(turn.unansweredAsk == ask)

        // The first Done reached the server but its reply was lost, so a retry sees it is already settled.
        server.failing.withLock { $0 = [] }
        server.answerGone.withLock { $0 = true }
        await turn.retryAnswer()
        #expect(turn.unansweredAsk == nil && turn.issue == nil && !turn.retryingAnswer)
        #expect(server.paths.filter { $0.hasSuffix("/answer") }.count == 2)
    }

    @Test func aCarryOnFailureStaysVisibleAfterRetryingDone() async throws {
        let server = Server()
        let api = try ChromeWire.api(server.answer)
        let ask = try #require(OCTakeoverAsk(["id": "ask_1", "sessionID": "ses_1", "screen": "chrome", "title": "Enter the code"]))
        let expenses = OCServerChromeTurn.Paused(sessionID: "ses_worker", rootID: "ses_1", name: "Expenses", inStep: true)
        let turn = OCServerChromeTurn(client: .init(api: api, directory: "/w"), sessions: .init(api: api), ask: ask,
                                      offers: { _ in .off }) { expenses }
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.failing.withLock { $0 = ["answer", "prompt"] }
        await turn.finish(carryOn: true)
        #expect(turn.phase == .over && turn.unansweredAsk == ask && turn.carryOnIssue != nil)
        #expect(turn.issue?.contains("carry on") == true)

        server.failing.withLock { $0 = [] }
        await turn.retryAnswer()
        #expect(turn.unansweredAsk == nil && turn.issue == turn.carryOnIssue)
        #expect(turn.issue?.contains("carry on") == true)
    }

    @Test func closingAfterAFailedOpeningGivesChromeBack() async throws {
        let server = Server()
        server.lost.withLock { $0 = ["take"] }
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { if case .failed = turn.phase { true } else { false } }
        #expect(server.held.withLock { $0 })
        await turn.leave()
        try await wait { !server.held.withLock { $0 } }
        #expect(turn.phase == .over && turn.issue == nil && server.paths.last == "/api/rpc/unbound.server-chrome/release")
    }

    @Test func aConversationThatDidNotStopIsNotCalledPaused() async throws {
        let server = Server()
        server.failing.withLock { $0 = ["interrupt"] }
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        #expect(turn.paused == expenses && turn.standing == .working)
        // It couldn't use Chrome meanwhile, so it still hears that it can again.
        await turn.finish(carryOn: true)
        #expect(turn.phase == .over && server.paths.last == "/api/session/ses_1/prompt")
    }

    @Test func aConversationThatHadFinishedIsNotOfferedToCarryOn() async throws {
        let server = Server()
        server.finished.withLock { $0 = true }
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        #expect(turn.paused == nil)
    }

    @Test func aConversationBusyWithSomethingElseIsNotStopped() async throws {
        let server = Server()
        let watch = OCWatch(client: .init(api: try ChromeWire.api(server.answer)))
        func step(_ kind: String, _ more: [String: OCValue]) {
            let call: [String: OCValue] = ["sessionID": "ses_1", "assistantMessageID": "msg_1", "id": "c0"]
            watch.accept("session.tool." + kind, .object(call.merging(more) { $1 }))
        }
        step("input.started", ["name": "server-chrome_browser_click"])
        step("called", ["input": [:]])
        #expect(await watch.serverChromeUser(in: "/w")?.inStep == true)
        step("success", ["content": []])
        #expect(await watch.serverChromeUser(in: "/w")?.inStep == false)

        watch.takeOver(in: "/w")
        let turn = try #require(watch.turn)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        #expect(turn.paused?.rootID == "ses_1" && turn.standing == .working)
        #expect(!server.paths.contains("/api/session/ses_1/interrupt"))

        // It comes back to Chrome too early, is turned away and waits.
        step("input.started", ["name": "server-chrome_browser_click"])
        step("called", ["input": [:]])
        step("failed", ["error": ["message": "The owner has taken over this Chrome. Nothing was done."]])
        try await wait { turn.standing == .waiting }
        await turn.finish(carryOn: true)
        #expect(server.paths.last == "/api/session/ses_1/prompt")
    }

    @Test func aRenewalUnderWayDoesNotTakeChromeBackAfterDone() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.slow.withLock { $0 = true }
        let renewal = Task { await turn.renew() }
        try await wait { server.paths.filter { $0.hasSuffix("/take") }.count == 2 }
        await turn.finish(carryOn: true)
        await renewal.value
        #expect(turn.phase == .over && !server.held.withLock { $0 } && !server.heldAtPrompt.withLock { $0 })
    }

    /// The larger view has to close first, which must not lose who asked.
    @Test func takingOverFromTheLargerViewStillAnswersTheConversation() throws {
        let watch = OCWatch(client: .init(api: try ChromeWire.api(Server().answer)))
        let ask = try #require(OCTakeoverAsk(["id": "ask_1", "sessionID": "ses_1", "screen": "chrome", "title": "Enter the code"]))
        watch.opened = "ses_1"
        watch.takeOver(in: "/w", ask: ask)
        #expect(watch.opened == nil && watch.turn == nil)
        watch.largerViewClosed(directory: "/w")
        #expect(watch.turn?.ask == ask && watch.turn?.screen == .chrome)
    }

    @Test func aWindowWhoseEndWasMissedLeavesAfterReconnecting() async throws {
        let watch = OCWatch(client: .init(api: try ChromeWire.api(Server().answer)))
        let call: [String: OCValue] = ["sessionID": "ses_1", "assistantMessageID": "msg_1", "id": "c0"]
        let start = Date.now.addingTimeInterval(-120)
        watch.accept("session.tool.input.started", .object(call.merging(["name": "noca_look"]) { $1 }), now: start)
        watch.accept("session.tool.called", .object(call.merging(["input": [:]]) { $1 }), now: start)
        #expect(watch.current?.running == true)
        watch.accept("server.connected", .null)
        try await wait { watch.current == nil }
    }

    @Test func aMissedEndIsFoundByAskingTheServer() async throws {
        let active = Mutex<OCValue>(["ses_1": [:]])
        let watch = OCWatch(client: .init(api: try ChromeWire.api { path, _ in
            path == "/api/session/active" ? ["data": active.withLock { $0 }] : nil
        }))
        let call: [String: OCValue] = ["sessionID": "ses_1", "assistantMessageID": "msg_1", "id": "c0"]
        watch.accept("session.tool.input.started", .object(call.merging(["name": "noca_look"]) { $1 }))
        watch.accept("session.tool.called", .object(call.merging(["input": [:]]) { $1 }))
        #expect(try await watch.stillWorks("ses_1"))
        #expect(watch.current?.phase == .working)
        active.withLock { $0 = [:] }
        #expect(try await !watch.stillWorks("ses_1"))
        #expect(watch.log["ses_1"]?.phase == .finished)
        #expect(try await !watch.stillWorks("ses_2"))
    }

    @Test func aSharedWatchKeepsRunningWhenOneMemberFinishes() async throws {
        let reads = Mutex(0)
        let watch = OCWatch(client: .init(api: try ChromeWire.api { path, _ in
            guard path == "/api/session/active" else { return nil }
            reads.withLock { $0 += 1 }
            return ["data": ["ses_2": [:]]]
        }))
        for session in ["ses_1", "ses_2"] {
            let call: [String: OCValue] = ["sessionID": .string(session), "assistantMessageID": "msg_1", "id": "c0"]
            watch.accept("session.tool.input.started", .object(call.merging(["name": "noca_look"]) { $1 }))
            watch.accept("session.tool.called", .object(call.merging(["input": [:]]) { $1 }))
        }
        #expect(try await watch.stillWorks(["ses_1", "ses_2"]))
        #expect(watch.log["ses_1"]?.phase == .finished && watch.log["ses_2"]?.phase == .working)
        #expect(reads.withLock { $0 } == 1)
    }

    @Test func aFailedStopIsSaidOnlyOnItsOwnWindow() async throws {
        let server = Server()
        server.failing.withLock { $0 = ["interrupt"] }
        let watch = OCWatch(client: .init(api: try ChromeWire.api(server.answer)))
        func look(_ session: OCValue) {
            let call: [String: OCValue] = ["sessionID": session, "assistantMessageID": "msg_1", "id": "c0"]
            watch.accept("session.tool.input.started", .object(call.merging(["name": "noca_look"]) { $1 }))
            watch.accept("session.tool.called", .object(call.merging(["input": [:]]) { $1 }))
        }
        look("ses_1")
        await watch.stop(try #require(watch.current))
        #expect(watch.current?.issue != nil && watch.current?.phase == .working)
        look("ses_2")
        #expect(watch.current?.id == "ses_2" && watch.current?.issue == nil)
        watch.accept("session.execution.succeeded", ["sessionID": "ses_1"])
        #expect(watch.log["ses_1"]?.issue == nil)
    }

    @Test func leavingBeforeChromeOpensGivesItBack() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        await turn.leave()
        try await wait { server.paths == ["/api/rpc/unbound.server-chrome/release"] }
        await turn.run()
        #expect(turn.phase == .over && turn.issue == nil && server.paths.count == 1)
    }

    @Test func leavingWhileUsingGivesChromeBackAndEndsTheTurn() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        #expect(server.held.withLock { $0 })
        screen.cancel()
        await turn.leave()
        #expect(turn.phase == .over && turn.issue == nil)
        try await wait { !server.held.withLock { $0 } }
        #expect(server.paths.last == "/api/rpc/unbound.server-chrome/release")
    }

    @Test func doneAndLeavingShareOneReleaseWhenDoneComesFirst() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.slowRelease.withLock { $0 = true }
        let finishing = Task { await turn.finish(carryOn: false) }
        try await wait { turn.phase == .ending }
        let leaving = Task { await turn.leave() }
        await leaving.value
        await finishing.value
        #expect(turn.phase == .over && turn.issue == nil)
        #expect(server.paths.filter { $0.hasSuffix("/release") }.count == 1)
    }

    @Test func doneAndLeavingShareOneReleaseWhenLeavingComesFirst() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.slowRelease.withLock { $0 = true }
        let leaving = Task { await turn.leave() }
        try await wait { turn.phase == .ending }
        let finishing = Task { await turn.finish(carryOn: false) }
        await leaving.value
        await finishing.value
        #expect(turn.phase == .over && turn.issue == nil)
        #expect(server.paths.filter { $0.hasSuffix("/release") }.count == 1)
    }

    @Test func leavingWhileStartingWaitsForTheTakeThenReleasesAndNeverUsesAgain() async throws {
        let server = Server()
        server.slow.withLock { $0 = true }
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { server.paths.contains("/api/rpc/unbound.server-chrome/take") }
        #expect(turn.phase == .starting)
        await turn.leave()
        #expect(turn.phase == .over && turn.issue == nil)
        #expect(server.paths == ["/api/rpc/unbound.server-chrome/take", "/api/rpc/unbound.server-chrome/release"])
    }

    @Test func leavingWhileStartingAndReleaseFailsStillEndsTheTakeover() async throws {
        let server = Server()
        server.slow.withLock { $0 = true }
        server.failing.withLock { $0 = ["release"] }
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { server.paths.contains("/api/rpc/unbound.server-chrome/take") }
        await turn.leave()
        #expect(turn.phase == .over && turn.issue == nil)
        #expect(server.paths == ["/api/rpc/unbound.server-chrome/take", "/api/rpc/unbound.server-chrome/release"])
    }

    @Test func leavingWithAnOldRenewFailureEndsTheTurnCleanly() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.failing.withLock { $0 = ["take"] }
        await turn.renew()
        #expect(turn.issue != nil)
        server.failing.withLock { $0 = [] }
        await turn.leave()
        #expect(turn.phase == .over && turn.issue == nil)
        #expect(server.paths.filter { $0.hasSuffix("/release") }.count == 1)
    }

    @Test func leavingWhileUsingEndsTheTakeoverEvenWhenReleaseFails() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.failing.withLock { $0 = ["release"] }
        await turn.leave()
        #expect(turn.phase == .over && turn.issue == nil)
    }

    @Test func leavingDuringAFailedDoneStillEndsTheTakeover() async throws {
        let server = Server()
        let turn = try turn(server, paused: expenses)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.failing.withLock { $0 = ["release"] }
        server.slowRelease.withLock { $0 = true }
        let finishing = Task { await turn.finish(carryOn: false) }
        try await wait { turn.phase == .ending }
        let leaving = Task { await turn.leave() }
        await finishing.value
        await leaving.value
        #expect(turn.phase == .over && turn.issue == nil)
        #expect(server.paths.filter { $0.hasSuffix("/release") }.count == 1)
    }

    @Test func leavingDuringDoneWithAnUnheardConversationStillEndsTheTakeover() async throws {
        let server = Server()
        let api = try ChromeWire.api(server.answer)
        let ask = try #require(OCTakeoverAsk(["id": "ask_1", "sessionID": "ses_1", "screen": "chrome", "title": "Enter the code"]))
        let turn = OCServerChromeTurn(client: .init(api: api, directory: "/w"), sessions: .init(api: api), ask: ask)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using }
        server.failing.withLock { $0 = ["answer"] }
        server.slowRelease.withLock { $0 = true }
        let finishing = Task { await turn.finish(carryOn: false) }
        try await wait { turn.phase == .ending }
        let leaving = Task { await turn.leave() }
        await finishing.value
        await leaving.value
        #expect(turn.phase == .over && turn.issue == nil && turn.unansweredAsk == ask)
    }

    @Test func endingATurnLeavesANewerTurnAlone() throws {
        let server = Server()
        let watch = OCWatch(client: .init(api: try ChromeWire.api(server.answer)))
        watch.takeOver(in: "/w")
        let first = try #require(watch.turn)
        watch.bringToFront()
        watch.takeOver(in: "/w")
        let second = try #require(watch.turn)
        watch.endTurn(first)
        #expect(watch.turn === second)
        watch.endTurn(second)
        #expect(watch.turn == nil)
    }

    @Test func dismissingTheScreenReleasesChromeOnce() async throws {
        let server = Server()
        let watch = OCWatch(client: .init(api: try ChromeWire.api(server.answer)))
        watch.takeOver(in: "/w")
        let turn = try #require(watch.turn)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using && server.held.withLock { $0 } }
        // The system dismissed the cover (Back or a written-nil presentation binding).
        watch.shownTurn = nil
        #expect(watch.turn == nil)
        try await wait { !server.held.withLock { $0 } }
        // Repeated tears at the same end never release a second time.
        watch.endTurn()
        watch.endTurn(turn)
        try await wait { server.paths.filter { $0.hasSuffix("/release") }.count >= 1 }
        #expect(server.paths.filter { $0.hasSuffix("/release") }.count == 1)
    }

    @Test func closingTheWorkspaceReleasesChromeOnce() async throws {
        let server = Server()
        let watch = OCWatch(client: .init(api: try ChromeWire.api(server.answer)))
        watch.takeOver(in: "/w")
        let turn = try #require(watch.turn)
        let screen = Task { await turn.run() }
        defer { screen.cancel() }
        try await wait { turn.phase == .using && server.held.withLock { $0 } }
        // A disconnect or server switch closes the workspace while the owner still has Chrome.
        watch.close()
        #expect(watch.turn == nil)
        try await wait { !server.held.withLock { $0 } }
        #expect(server.paths.filter { $0.hasSuffix("/release") }.count == 1)
    }

    private func wait(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }
}

private final class ChromeWire: URLProtocol {
    /// One answer for each connection, so that tests running side by side don't answer for each other.
    static let answers = Mutex<[String: @Sendable (String, OCValue) -> OCValue?]>([:])

    static func api(_ answer: @escaping @Sendable (String, OCValue) -> OCValue?) throws -> OCAPI {
        let host = "hub-\(UUID().uuidString.lowercased()).example.ts.net"
        Self.answers.withLock { $0[host] = answer }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChromeWire.self]
        let address = try #require(URL(string: "https://\(host):17421"))
        return try OCAPI(baseURL: address, token: "fixture", transport: URLSession(configuration: config))
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { bytes.append(contentsOf: buffer[..<count]) }
        }
        let body = (try? JSONDecoder().decode(OCValue.self, from: bytes)) ?? .null
        guard let url = request.url, let host = url.host(), let answer = Self.answers.withLock({ $0[host] }), let reply = answer(url.path, body),
              let data = try? JSONEncoder().encode(reply),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

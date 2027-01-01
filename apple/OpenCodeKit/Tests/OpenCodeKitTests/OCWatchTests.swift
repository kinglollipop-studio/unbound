import Foundation
import Testing
@testable import OpenCodeKit

// The events have the shapes that stock OpenCode 2.6.7 sent, directly and in code mode.
private let jpeg: OCValue = ["type": "file", "uri": "data:image/jpeg;base64,/9j/4AAQ", "mime": "image/jpeg"]

private struct Feed {
    var log = OCWatchLog()
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    let session: String

    init(_ session: String = "ses_1") { self.session = session }

    mutating func send(_ kind: String, _ fields: [String: OCValue] = [:], message: String = "msg_1", after: TimeInterval = 1) {
        now += after
        var data: [String: OCValue] = ["sessionID": .string(session), "assistantMessageID": .string(message)]
        data.merge(fields) { $1 }
        log.accept("session." + kind, .object(data), now: now)
    }

    mutating func call(_ tool: String, _ input: OCValue = [:], id: String = "c0", message: String = "msg_1") {
        send("tool.input.started", ["id": .string(id), "name": .string(tool)], message: message)
        send("tool.called", ["id": .string(id), "input": input], message: message)
    }

    mutating func succeed(_ content: OCValue = [], id: String = "c0", message: String = "msg_1", metadata: OCValue = [:]) {
        send("tool.success", ["id": .string(id), "content": content, "metadata": metadata], message: message)
    }
}

@Test(arguments: [
    ("noca_look", OCWatchPlace.mac(nil), "look"), ("mac-studio_see", .mac("Mac Studio"), "see"),
    ("noca-macbook_look", .mac("MacBook"), "look"), ("peekaboo_mac_studio_see", .mac("Mac Studio"), "see"),
    ("mac-studio.set_value", .mac("Mac Studio"), "set_value"), ("chrome_mac_studio_observe", .macChrome, "observe"),
    ("browse.execute", .macChrome, "execute"), ("server-chrome_browser_click", .serverChrome, "click"),
    ("server-chrome.browser_navigate", .serverChrome, "navigate")
]) func screenToolsAreRecognised(tool: String, place: OCWatchPlace, action: String) throws {
    let call = try #require(OCWatchCall(tool))
    #expect(call.place == place && call.action == action)
}

@Test(arguments: ["bash", "read", "execute", "browse_status", "server-chrome_browser_cookie_list", "github_move", "slack_open",
                  "chrome_mac_status", "machine_look", "browse.network", "browse.console", "browse.eval", "browse.recording",
                  "browse.settings", "browse.demonstrate", "mac-studio.clipboard", "mac-studio.capture", "mac-studio.permissions",
                  "server-chrome.browser_localstorage_list", "server-chrome.browser_network_requests", "fill_password", "ask_takeover"])
func otherToolsNeverOpenTheWindow(tool: String) { #expect(OCWatchCall(tool) == nil) }

@Test func browseActionsInCodeModeShowProgressAndAStillNotALiveMac() {
    var feed = Feed()
    feed.call("execute")
    let navigate: OCValue = ["tool": "browse.navigate", "status": "completed", "input": ["url": "https://example.test/"]]
    let snapshot: OCValue = ["tool": "browse.snapshot", "status": "completed"]
    let click: OCValue = ["tool": "browse.click", "status": "completed"]
    let screenshot: OCValue = ["tool": "browse.screenshot", "status": "completed"]
    feed.send("tool.progress", ["id": "c0", "metadata": ["toolCalls": [navigate, snapshot, click, screenshot]]])
    #expect(feed.log.current?.place == .macChrome && feed.log.current?.picture == nil)
    #expect(feed.log.current?.steps.map(\.text) == ["Opened example.test", "Read the page", "Clicked", "Read the page"])
    feed.succeed([jpeg], metadata: ["toolCalls": [navigate, snapshot, click, screenshot]])
    #expect(feed.log.current?.picture != nil)
    feed.call("execute", id: "next")
    feed.succeed([jpeg], id: "next", metadata: ["toolCalls": [screenshot]])
    #expect(feed.log.current?.picture != nil && feed.log.current?.macLiveEligible == false)
}

@Test func screenshotReadinessIsBoundToItsPresentationIdentity() {
    let scope = UUID()
    let a = OCWatchStillID(scope: scope, session: "ses_1", attachment: 1, received: .distantPast)
    let b = OCWatchStillID(scope: scope, session: "ses_1", attachment: 2, received: .now)
    let differentScope = OCWatchStillID(scope: UUID(), session: a.session, attachment: a.attachment, received: a.received)
    let ready: OCWatchStillID? = a
    #expect(a.isReady(ready))
    #expect(!b.isReady(ready) && !differentScope.isReady(ready))
}

@Test func aFailedLookWithoutAPictureDoesNotFloatOverChat() throws {
    var feed = Feed()
    feed.call("noca_look")
    feed.send("tool.failed", ["id": "c0", "error": ["message": "Couldn't find the window"]])

    let use = try #require(feed.log.current)
    #expect(use.steps.last?.failed == true)
    #expect(!use.canPreparePreview)
    #expect(!OCWatchScreen().floats(use, scope: UUID(), waiting: false))
    #expect(!OCWatchScreen(mac: .live).floats(use, scope: UUID(), waiting: false))
}

@Test func aFailedStepDoesNotCloseAnAlreadyVisibleLiveMac() throws {
    var feed = Feed()
    feed.call("noca_look")
    feed.send("tool.failed", ["id": "c0"])

    let use = try #require(feed.log.current)
    #expect(OCWatchScreen(mac: .live).floats(use, scope: UUID(), waiting: false, hadPreview: true))
}

@Test(arguments: ["mac-studio_window", "noca_windows"], [false, true])
func listingWindowsAloneDoesNotFloatOverChat(tool: String, completed: Bool) throws {
    var feed = Feed()
    feed.call(tool, ["action": "list"])
    if completed { feed.succeed([["type": "text", "text": "2 windows"]]) }

    let use = try #require(feed.log.current)
    #expect(!use.canPreparePreview)
    #expect(!OCWatchScreen().floats(use, scope: UUID(), waiting: false))
}

@Test func aFailedStepKeepsThePictureAndStaysOutOfTheCompactCaption() throws {
    var feed = Feed()
    feed.call("noca_look")
    feed.succeed([jpeg])
    let scope = UUID()
    let still = try #require(feed.log.current?.stillID(in: scope))

    feed.call("noca_look", id: "next")
    feed.send("tool.failed", ["id": "next", "error": ["message": "Couldn't find the window"]])

    let use = try #require(feed.log.current)
    #expect(use.stillID(in: scope) == still && use.steps.last?.failed == true)
    #expect(OCWatchScreen(decoded: still).floats(use, scope: scope, waiting: false))
    #expect(use.compactStep?.text == "Looked at the screen")
}

@Test func aNormalLookFloatsOnceItsScreenshotIsReady() throws {
    var feed = Feed()
    feed.call("noca_look")
    feed.succeed([jpeg])
    let scope = UUID()
    let use = try #require(feed.log.current)
    let still = try #require(use.stillID(in: scope))

    #expect(!OCWatchScreen().floats(use, scope: scope, waiting: false))
    #expect(OCWatchScreen(decoded: still).floats(use, scope: scope, waiting: false))
}

@Test(arguments: ["mac-studio_see", "server-chrome_browser_navigate"])
func aLiveViewWithoutAStillFloatsOnceItIsLive(tool: String) throws {
    var feed = Feed()
    feed.call(tool)
    let scope = UUID()
    let use = try #require(feed.log.current)
    let live = tool == "mac-studio_see" ? OCWatchScreen(mac: .live) : OCWatchScreen(chromeLive: true)

    #expect(use.picture == nil && use.canPreparePreview)
    #expect(!OCWatchScreen().floats(use, scope: scope, waiting: false))
    #expect(live.floats(use, scope: scope, waiting: false))
}

@Test func theFloatingWindowStillMakesTakeoverAvailableWithoutAPicture() throws {
    var feed = Feed()
    feed.call("server-chrome_browser_navigate")
    let use = try #require(feed.log.current)

    #expect(OCWatchScreen().floats(use, scope: UUID(), waiting: true))
}

@Test func readingChromeAloneDoesNotStartAWatchButKeepsOneAlreadyInUse() throws {
    var feed = Feed()
    feed.call("server-chrome_browser_snapshot")
    feed.succeed([["type": "text", "text": "Page URL: https://example.test"]])
    let onlyReading = try #require(feed.log.current)
    #expect(!onlyReading.canPreparePreview)

    feed.call("server-chrome_browser_navigate", id: "navigate")
    feed.succeed(id: "navigate")
    feed.call("server-chrome_browser_snapshot", id: "snapshot")
    let afterNavigation = try #require(feed.log.current)
    #expect(afterNavigation.canPreparePreview)
}

@Test func readingChromeAfterFailedNavigationStillDoesNotStartAWatch() throws {
    var feed = Feed()
    feed.call("server-chrome_browser_navigate")
    feed.send("tool.failed", ["id": "c0"])
    feed.call("server-chrome_browser_snapshot", id: "snapshot")
    let reading = try #require(feed.log.current)
    #expect(!reading.canPreparePreview)
    feed.succeed(id: "snapshot")

    let use = try #require(feed.log.current)
    #expect(!OCWatchScreen(chromeLive: true).floats(use, scope: UUID(), waiting: false))
}

@Test func windowMetadataDoesNotReplaceAnotherConversationsPreview() throws {
    var feed = Feed()
    feed.call("noca_look")
    feed.succeed([jpeg])
    let other: [String: OCValue] = ["sessionID": "ses_2", "assistantMessageID": "msg_2", "id": "c0"]
    feed.log.accept("session.tool.input.started", .object(other.merging(["name": "mac-studio_window"]) { $1 }), now: feed.now)
    feed.log.accept("session.tool.called", .object(other.merging(["input": ["action": "list"]]) { $1 }), now: feed.now)

    #expect(feed.log.current?.id == "ses_2")
    #expect(feed.log.latest(where: \.canPreparePreview)?.id == "ses_1")
    feed.log.hide("ses_1")
    #expect(feed.log.latest(where: \.canPreparePreview) == nil)
}

@Test func aMixedBrowseScriptDoesNotPresentAnUnattributedAttachmentAsAScreenshot() {
    var feed = Feed()
    feed.call("execute")
    feed.succeed([jpeg], metadata: ["toolCalls": [
        ["tool": "browse.click", "status": "completed"],
        ["tool": "read", "status": "completed"]
    ]])
    #expect(feed.log.current?.steps.map(\.text) == ["Clicked"])
    #expect(feed.log.current?.picture == nil)
}

@Test func unrelatedImagesInAChromeScriptAreNotScreenPictures() {
    var feed = Feed()
    feed.call("execute")
    feed.succeed([jpeg], metadata: ["toolCalls": [
        ["tool": "server-chrome.browser_snapshot", "status": "completed"],
        ["tool": "read", "status": "completed"]
    ]])
    #expect(feed.log.current?.place == .serverChrome && feed.log.current?.picture == nil)
}

@Test func completionFromAnEarlierScreenCannotReplaceTheCurrentStill() {
    var feed = Feed()
    feed.call("server-chrome_browser_take_screenshot", id: "chrome")
    feed.call("browse.screenshot", id: "browse")
    feed.succeed([jpeg], id: "browse")
    let still = feed.log.current?.picture
    feed.succeed([jpeg], id: "chrome")
    #expect(still != nil && feed.log.current?.picture == still)
}

@Test(arguments: ["mac-studio.action", "mac-studio.inspect_ui", "mac-studio.select_text", "mac-studio.verify_state"])
func newlyRecognisedMacActionsDoNotStartCapture(tool: String) {
    var feed = Feed()
    feed.call(tool)
    #expect(feed.log.current?.place == .mac("Mac Studio"))
    #expect(feed.log.current?.macLiveEligible == false)
    feed.succeed()

    feed.call("mac-studio_see", id: "c1")
    #expect(feed.log.current?.macLiveEligible == true)
}

@Test(arguments: [false, true])
func aCodeModeWindowListShowsTextWithoutStartingAMacFeed(thenInspect: Bool) throws {
    var feed = Feed()
    feed.call("execute")
    let list: OCValue = ["tool": "mac-studio.window", "status": "running", "input": ["action": "list"]]
    feed.send("tool.progress", ["id": "c0", "metadata": ["toolCalls": [list]]])
    let listing = try #require(feed.log.current)
    #expect(listing.steps.map(\.text) == ["Checking the open windows"])
    #expect(!listing.macLiveEligible && listing.picture == nil)

    let listed: OCValue = ["tool": "mac-studio.window", "status": "completed", "input": ["action": "list"]]
    var calls = [listed]
    if thenInspect {
        calls.append(["tool": "mac-studio.inspect_ui", "status": "running"])
        feed.send("tool.progress", ["id": "c0", "metadata": ["toolCalls": .array(calls)]])
        let inspecting = try #require(feed.log.current)
        #expect(inspecting.steps.map(\.text) == ["Checked the open windows", "Looking at the screen"])
        #expect(!inspecting.macLiveEligible && inspecting.picture == nil)
        calls[1]["status"] = "completed"
    }
    feed.succeed([["type": "text", "text": "Fixture window metadata"]], metadata: ["toolCalls": .array(calls)])
    let completed = try #require(feed.log.current)
    #expect(!completed.macLiveEligible && completed.picture == nil)
    #expect(completed.steps.map(\.text) == (thenInspect ? ["Checked the open windows", "Looked at the screen"] : ["Checked the open windows"]))
}

@Test(arguments: [
    ("mac-studio.window", OCValue.null, false),
    ("mac-studio.window", OCValue.object(["action": "unknown"]), false),
    ("mac-studio.window", OCValue.object(["action": "focus"]), true),
    ("mac-studio.window", OCValue.object(["action": "resize"]), true),
    ("mac-studio_window", OCValue.object(["action": "list"]), false),
    ("mac-studio_window", OCValue.object(["action": "move"]), true)
])
func aMacStudioWindowPreviewRequiresAKnownOnScreenAction(tool: String, input: OCValue, eligible: Bool) throws {
    var feed = Feed()
    if tool.contains(".") {
        feed.call("execute")
        var row: OCValue = ["tool": .string(tool), "status": "running"]
        if input != .null { row["input"] = input }
        feed.send("tool.progress", ["id": "c0", "metadata": ["toolCalls": [row]]])
    } else {
        feed.call(tool, input)
    }
    let use = try #require(feed.log.current)
    #expect(use.place == .mac("Mac Studio"))
    #expect(use.macLiveEligible == eligible)
}

@Test func aLookShowsItsPictureAndASecondOneReplacesIt() throws {
    var feed = Feed()
    feed.call("noca_look", ["window": "w1"])
    #expect(feed.log.current?.steps.map(\.text) == ["Looking at the screen"])
    #expect(feed.log.current?.picture == nil)
    feed.succeed([["type": "text", "text": "look s1"], jpeg])
    let first = try #require(feed.log.current?.picture)
    #expect(first.file.inlineData?.isEmpty == false && first.at == feed.now)
    // The same call number comes back in the next message.
    feed.call("noca_look", message: "msg_2")
    feed.succeed([jpeg], message: "msg_2")
    #expect(feed.log.current?.picture != first && feed.log.uses.count == 1)
    #expect(feed.log.current?.steps.map(\.text) == ["Looked at the screen", "Looked at the screen"])
}

@Test func aTurnWithoutAPictureShowsTheConversationsLastOne() throws {
    var feed = Feed()
    feed.call("mac-studio_window")
    feed.succeed([["type": "text", "text": "2 windows"]])
    #expect(feed.log.current?.steps.map(\.text) == ["Checked the open windows"] && feed.log.current?.picture == nil)
    feed.call("mac-studio_see", message: "msg_2")
    feed.succeed([jpeg], message: "msg_2")
    let picture = try #require(feed.log.current?.picture)
    feed.send("execution.succeeded")
    feed.log.expire(now: feed.now + 4)
    #expect(feed.log.current == nil)

    feed.call("mac-studio_window", message: "msg_3")
    #expect(feed.log.current?.picture == picture && feed.log.current?.pictureIsOld == true)
    // An earlier screenshot can help an actual preview, but a new metadata-only turn shouldn't open it.
    let listing = try #require(feed.log.current)
    let scope = UUID()
    let old = try #require(listing.stillID(in: scope))
    #expect(!listing.canPreparePreview && !OCWatchScreen(decoded: old).floats(listing, scope: scope, waiting: false))
    // Another Mac's picture would be wrong.
    feed.call("macbook_window", message: "msg_4")
    #expect(feed.log.current?.picture == nil && feed.log.current?.pictureIsOld == false)
    feed.call("mac-studio_see", message: "msg_5")
    feed.succeed([jpeg], message: "msg_5")
    #expect(feed.log.current?.picture != picture && feed.log.current?.pictureIsOld == false)
    feed.send("deleted")
    feed.call("mac-studio_window", message: "msg_6")
    #expect(feed.log.current?.picture == nil)
}

@Test func aBatchOfActionsBecomesOneStepEach() {
    var feed = Feed()
    feed.call("noca_act", ["look": "s1", "actions": [
        ["do": "click", "x": 4, "y": 9], ["do": "type", "text": "Desk lamp"], ["do": "keys", "keys": ["cmd", "s"]]
    ]])
    #expect(feed.log.current?.steps.map(\.text) == ["Clicking", "Typing", "Pressing cmd+s"])
    feed.succeed([jpeg])
    #expect(feed.log.current?.steps.map(\.text) == ["Clicked", "Typed", "Pressed cmd+s"])
}

@Test func aScriptShowsOnlyItsScreenActions() {
    var feed = Feed()
    feed.call("execute", ["code": "…"])
    #expect(feed.log.current == nil)
    let read: OCValue = ["tool": "read", "status": "completed"]
    feed.send("tool.progress", ["id": "c0", "metadata": ["toolCalls": [read]]])
    #expect(feed.log.current == nil)
    feed.send("tool.progress", ["id": "c0", "metadata": ["toolCalls": [read,
        ["tool": "server-chrome.browser_navigate", "status": "running", "input": ["url": "https://www.example.com/a"]]]]])
    #expect(feed.log.current?.place == .serverChrome && feed.log.current?.page?.site == "example.com")
    #expect(feed.log.current?.steps.map(\.text) == ["Opening example.com"])
    feed.succeed([["type": "text", "text": "ok"], jpeg], metadata: ["toolCalls": [read,
        ["tool": "server-chrome.browser_navigate", "status": "completed", "input": ["url": "https://www.example.com/a"]]]])
    #expect(feed.log.current?.steps.map(\.text) == ["Opened example.com"])
    #expect(feed.log.current?.picture == nil)
}

@Test func aScriptsPictureFromAnotherToolStaysOut() {
    var feed = Feed()
    feed.call("execute")
    feed.succeed([jpeg], metadata: ["toolCalls": [["tool": "read", "status": "completed"]]])
    #expect(feed.log.uses.isEmpty)
}

@Test func thePageComesFromWhatTheBrowserReported() {
    let playwright = "### Page\n- Page URL: https://tables.example/near?x=1\n- Page Title: Quiet restaurants\n### Snapshot"
    #expect(OCWatchPage(reported: playwright) == OCWatchPage(site: "tables.example", title: "Quiet restaurants"))
    #expect(OCWatchPage(reported: #"{"ok":true,"result":{"origin":"https://tables.example","title":"Quiet"}}"#)
            == OCWatchPage(site: "tables.example", title: "Quiet"))
    #expect(OCWatchPage(reported: "nothing here") == nil && OCWatchPage(reported: "[1]") == nil)
}

@Test func theWindowLeavesAfterTheTurnAndStaysForAThinkingModel() {
    var feed = Feed()
    feed.call("noca_look")
    feed.succeed([jpeg])
    feed.log.expire(now: feed.now + 60)
    #expect(feed.log.current != nil)
    feed.log.expire(now: feed.now + 91)
    #expect(feed.log.current == nil)

    feed.now += OCWatchLog.recentUseWindow
    feed.log.expire(now: feed.now)
    feed.call("noca_look", message: "msg_2")
    let attributionExpires = feed.now + OCWatchLog.recentUseWindow
    feed.succeed([jpeg], message: "msg_2")
    feed.send("execution.succeeded")
    #expect(feed.log.current?.phase == .finished)
    #expect(feed.log.nextChange(keeping: nil) == feed.now + 3)
    #expect(feed.log.nextChange(keeping: "ses_1") == attributionExpires)
    var unpinned = feed.log
    unpinned.expire(now: feed.now + 4)
    #expect(unpinned.current == nil)
    feed.log.expire(now: attributionExpires, keeping: "ses_1")
    #expect(feed.log.recentUsers(at: attributionExpires) { _ in true }.isEmpty)
    #expect(feed.log.current != nil)
    #expect(feed.log.nextChange(keeping: "ses_1") == nil)
}

@Test func theFinishedWatchStaysSelectedForItsThreeSecondNotice() {
    var feed = Feed()
    feed.call("noca_look")
    feed.succeed([jpeg])
    var selection = OCWatchSelection()
    feed.send("execution.succeeded")
    selection.update(feed.log.uses.map(\.id) + ["next"])
    feed.log.expire(now: feed.now + 2.99)
    selection.update(feed.log.uses.map(\.id) + ["next"])
    #expect(selection.selected == feed.session && feed.log[feed.session]?.phase == .finished)
    feed.log.expire(now: feed.now + 3)
    selection.update(feed.log.uses.map(\.id) + ["next"])
    #expect(selection.selected == "next")
}

@Test func stopIsShownOnlyOnceOpenCodeConfirmsIt() {
    var feed = Feed()
    feed.call("noca_act", ["actions": [["do": "click"]]])
    feed.log.markStopping("ses_1")
    #expect(feed.log.current?.phase == .stopping)
    feed.send("tool.failed", ["id": "c0", "error": ["message": "Interrupted"]])
    #expect(feed.log.current?.phase == .stopping)
    feed.send("execution.interrupted")
    #expect(feed.log.current?.phase == .stopped("Stopped") && feed.log.current?.running == false)
    // The next turn starts with a clean list.
    feed.call("noca_look", message: "msg_2")
    #expect(feed.log.current?.phase == .working && feed.log.current?.steps.count == 1)
}

@Test(arguments: [
    ("noca_act", ["actions": [["do": "type", "text": "hunter2"], ["do": "set_text", "text": "hunter2"]]]),
    ("mac-studio_paste", ["text": "hunter2"]), ("mac-studio_set_value", ["value": "hunter2"]),
    ("server-chrome_browser_type", ["element": "Password", "text": "hunter2"]), ("chrome_mac_studio_fill", ["value": "hunter2"]),
    ("server-chrome_browser_press_key", ["key": "h"]), ("noca_act", ["actions": [["do": "keys", "keys": ["shift", "H"]]]]),
    ("mac-studio_press", ["keys": ["h", "u"]]), ("mac-studio_press", ["key": "hunter2"])
] as [(String, OCValue)]) func typedTextIsNeverShown(tool: String, input: OCValue) throws {
    var feed = Feed()
    feed.call(tool, input)
    let steps = try #require(feed.log.current?.steps)
    #expect(!steps.isEmpty && steps.allSatisfy { ["Typing", "Pressing a key"].contains($0.words.doing) })
    #expect(steps.allSatisfy { ["Typed", "Pressed a key"].contains($0.words.done) })
}

@Test(arguments: [("Enter", "Enter"), ("ArrowDown", "ArrowDown"), ("Control+a", "Control+a"), ("cmd,shift,t", "cmd,shift,t"), ("F5", "F5")])
func shortcutsKeepTheirNames(key: String, shown: String) {
    var feed = Feed()
    feed.call("server-chrome_browser_press_key", ["key": .string(key)])
    #expect(feed.log.current?.steps.map(\.text) == ["Pressing " + shown])
}

@Test func aLongScriptAddsEachOfItsCallsOnce() {
    var feed = Feed()
    feed.call("execute")
    func calls(_ count: Int) -> OCValue {
        ["toolCalls": .array((0..<count).map {
            ["tool": "server-chrome.browser_navigate", "status": .string($0 == count - 1 ? "running" : "completed"),
             "input": ["url": .string("https://site\($0).example.com")]]
        })]
    }
    for count in 1...40 { feed.send("tool.progress", ["id": "c0", "metadata": calls(count)]) }
    let steps = feed.log.current?.steps ?? []
    #expect(steps.count == OCWatchLog.stepLimit && steps.first?.text == "Opened site10.example.com")
    #expect(steps.last?.text == "Opening site39.example.com" && steps.filter(\.running).count == 1)
    feed.send("tool.progress", ["id": "c0", "metadata": calls(40)])
    #expect(feed.log.current?.steps == steps)

    // The window left while the script did something else. Only what is new brings it back.
    feed.log.expire(now: feed.now + 700)
    feed.send("tool.progress", ["id": "c0", "metadata": calls(41)], after: 700)
    #expect(feed.log.current?.steps.map(\.text) == ["Opening site40.example.com"])
}

@Test(arguments: [
    ("The person at the computer pressed Escape. Stop now.", OCWatchUse.Phase.stopped("Stopped with Escape")),
    ("The person at the computer is using the mouse or keyboard, so this stopped.", .paused("Paused while you use the Mac")),
    ("Another chat is using this computer. Nothing was sent.", .paused("Waiting for another chat")),
    ("The owner has taken over this Chrome. Nothing was done.", .paused("Paused while you have Chrome"))
]) func aPersonsInterruptionIsNamed(message: String, phase: OCWatchUse.Phase) throws {
    func projected(_ kind: String, _ payload: OCValue) throws -> [String: OCValue] {
        var data = payload
        data["sessionID"] = "ses_1"
        let wire: OCValue = ["type": .string("session." + kind), "data": data]
        return try JSONDecoder().decode(OCWorkspaceEventFrame.Payload.self, from: Data(wire.json().utf8)).value["data"].object
    }
    var direct = Feed()
    direct.call("noca_act")
    direct.send("tool.failed", try projected("tool.failed", ["id": "c0", "error": ["type": "unknown", "message": .string(message)]]))
    #expect(direct.log.current?.phase == phase)
    if let use = direct.log.current { #expect(OCWatchScreen().floats(use, scope: UUID(), waiting: false)) }
    var script = Feed()
    script.call("execute")
    script.send("tool.success", try projected("tool.success", ["id": "c0",
        "content": [["type": "text", "text": .string("Error: " + message)]],
        "metadata": ["error": true, "toolCalls": [["tool": "noca.act", "status": "error"]]]]))
    #expect(script.log.current?.phase == phase && script.log.current?.steps.first?.failed == true)
}

@Test func aHiddenWindowStaysAwayUntilTheNextTurn() {
    var feed = Feed()
    feed.call("noca_look")
    feed.log.hide("ses_1")
    feed.succeed([jpeg])
    feed.call("noca_look", message: "msg_2")
    #expect(feed.log.current == nil)
    feed.send("execution.succeeded")
    #expect(feed.log.current == nil)
    feed.send("execution.started")
    feed.call("noca_look", message: "msg_3")
    #expect(feed.log.current != nil)
}

@Test func nocaSayingItIsDoneClosesTheWindow() {
    var feed = Feed()
    feed.call("noca_done")
    feed.succeed()
    #expect(feed.log.uses.isEmpty)
    feed.call("noca_look", message: "msg_2")
    feed.succeed([jpeg], message: "msg_2")
    feed.call("noca_done", message: "msg_3")
    feed.succeed(message: "msg_3")
    #expect(feed.log.current?.phase == .finished)
}

@Test func aLostConnectionLeavesNothingRunning() {
    var feed = Feed()
    feed.call("noca_look")
    feed.log.reconnected()
    #expect(feed.log.current?.running == false)
    feed.log.expire(now: feed.now + 91)
    #expect(feed.log.uses.isEmpty)
}

@Test func aMovedWindowStaysWhereItWasPutAndInView() {
    let window = CGSize(width: 226, height: 201), phone = CGSize(width: 390, height: 760)
    let first = OCWatchSpot(origin: CGPoint(x: 150, y: 58), of: window, in: phone)
    #expect(abs(first.origin(of: window, in: phone).x - 150) < 0.01 && abs(first.origin(of: window, in: phone).y - 58) < 0.01)
    let moved = first.moved(by: CGSize(width: -100, height: 300), window: window, in: phone)
    #expect(abs(moved.origin(of: window, in: phone).x - 50) < 0.01 && abs(moved.origin(of: window, in: phone).y - 358) < 0.01)

    let away = first.moved(by: CGSize(width: 900, height: 9_000), window: window, in: phone)
    #expect(away == OCWatchSpot(x: 1, y: 1))
    // Pushed over an edge it goes away there. A throw that never reaches the edge only moves it.
    let push = CGSize(width: 130, height: 40)
    #expect(first.putsAway(by: push, flick: push, window: window, in: phone)?.x == 1)
    let short = CGSize(width: 30, height: 0)
    #expect(first.putsAway(by: short, flick: short, window: window, in: phone) == nil)
    #expect(first.putsAway(by: short, flick: CGSize(width: 400, height: 0), window: window, in: phone)?.x == 1)
    #expect(first.putsAway(by: CGSize(width: -100, height: 0), flick: CGSize(width: -900, height: 0), window: window, in: phone) == nil)
    #expect(first.putsAway(by: CGSize(width: -160, height: 0), flick: CGSize(width: -400, height: 0), window: window, in: phone)?.x == 0)
    // The keyboard opens, or the window is too small for it.
    let corner = away.origin(of: window, in: CGSize(width: 390, height: 430))
    #expect(corner == CGPoint(x: 156, y: 221))
    #expect(away.origin(of: window, in: CGSize(width: 100, height: 100)) == CGPoint(x: 8, y: 8))
}

import UIKit
import XCTest

/// Real-simulator proof of the server update screens and behavior against the
/// compiled candidate app, a real stock OpenCode fixture and its signed loopback
/// release feed. Run through .github/scripts/run_server_update_flow.py, which
/// starts each appearance/scenario from a fresh app install and a fresh invite.
@MainActor
final class DirectServerUpdateTests: XCTestCase {
    private let app = XCUIApplication()
    private let fixture = ProcessInfo.processInfo.environment

    private var appearance: String { fixture["OC_TEST_SERVER_UPDATE_APPEARANCE"] ?? "light" }
    private var scenario: String { fixture["OC_TEST_SERVER_UPDATE_SCENARIO"] ?? "success" }
    private var appearanceArgument: String { appearance == "dark" ? "2" : "1" }
    private var serverName: String? {
        let name = fixture["OC_TEST_SERVER_UPDATE_SERVER_NAME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return name?.isEmpty == false ? name : nil
    }

    func testServerUpdateFlow() async throws {
        try XCTSkipUnless(fixture["OC_TEST_SERVER_UPDATE_PAIR"] != nil,
                          "Run .github/scripts/run_server_update_flow.py with a stock fixture.")
        continueAfterFailure = false
        let link = try XCTUnwrap(fixture["OC_TEST_SERVER_UPDATE_PAIR"])
        try launchAndPair(link)
        try await waitForChat()

        // 1. Chat notice, transcript scrolling and typing stability.
        let review = app.buttons["serverUpdate.review"].firstMatch
        try wait(review, named: "serverUpdate.review", timeout: 25)
        XCTAssertTrue(review.label.contains("Server update available"),
                      "The notice uses the approved title.")
        XCTAssertTrue(review.isHittable && app.buttons["serverUpdate.dismiss"].firstMatch.exists,
                      "The notice offers Review and Dismiss this version.")
        try await assertNoticeStability(review)

        // 2. Review opens What's new; Later returns to chat with the notice retired.
        try tap(review, named: "Review")
        try await assertDetail()
        capture("03-detail")
        try tapButton("serverUpdate.later", named: "Later")
        try await waitForChat()
        XCTAssertTrue(review.waitForNonExistence(timeout: 8),
                      "Later returns to the same chat without the notice.")
        capture("04-chat-after-later")

        // 3. Settings keeps the update and opens the same detail.
        try await openServerSettings()
        let row = app.buttons["serverUpdate.settings.row"].firstMatch
        try scrollUntilVisible(row, named: "serverUpdate.settings.row")
        XCTAssertTrue(row.label.contains("Server update available"), "Settings shows the available update.")
        XCTAssertTrue(row.label.contains("2.6.8"), "Settings shows the release version beside the row.")
        capture("05-settings-update")
        try tap(row, named: "settings update row")
        try await assertDetail()

        if scenario == "success" {
            try await runSuccessPath()
        } else {
            try await runRollbackPath()
        }
    }

    // MARK: - Notice stability

    private func assertNoticeStability(_ review: XCUIElement) async throws {
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        try wait(composer, named: "conversation composer", timeout: 15)
        let anchor = try await transcriptAnchor()
        let terminal = app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Fixture reply final:")).firstMatch
        try wait(terminal, named: "last seeded reply", timeout: 20)
        let dismiss = app.buttons["serverUpdate.dismiss"].firstMatch
        try wait(dismiss, named: "serverUpdate.dismiss", timeout: 8)
        capture("01-chat-notice")
        XCTAssertLessThanOrEqual(review.frame.maxY, composer.frame.minY,
                                 "The update notice must not cover the message field before editing.")
        let bannerTop = min(review.frame.minY, dismiss.frame.minY)
        XCTAssertLessThanOrEqual(terminal.frame.maxY, bannerTop + 0.5,
                                 "The update notice must not overlap the last seeded reply at the transcript tail.")

        // Scrolling the transcript updates what is read while the notice stays put.
        let noticeBeforeScroll = review.frame
        let anchorBeforeScroll = anchor.frame
        try drag(anchor, dy: 170)
        XCTAssertGreaterThan(anchor.frame.midY - anchorBeforeScroll.midY, 8,
                             "The transcript actually scrolled.")
        XCTAssertEqual(review.frame.midY, noticeBeforeScroll.midY, accuracy: 2,
                       "The notice stays put while the transcript scrolls.")
        XCTAssertEqual(review.frame.midX, noticeBeforeScroll.midX, accuracy: 2,
                       "The notice stays put horizontally while the transcript scrolls.")
        capture("02-notice-while-scrolling")
        try drag(anchor, dy: -170)

        // Typing: after the keyboard is up, compare two typed chunks and the
        // notice's alignment to the composer, never a pre-keyboard absolute frame.
        try tap(composer, named: "conversation composer")
        composer.typeText("Checkout ")
        let keyboard = app.keyboards.firstMatch
        _ = keyboard.waitForExistence(timeout: 3)
        try await settle()
        let firstValue = composer.value as? String ?? ""
        XCTAssertTrue(firstValue.contains("Checkout"), "The first typed chunk stays in the composer.")
        let noticeAfterKeyboard = review.frame
        let composerAfterKeyboard = composer.frame
        let anchorAfterKeyboard = anchor.frame
        XCTAssertLessThanOrEqual(noticeAfterKeyboard.maxY, composerAfterKeyboard.minY + 2,
                                 "The notice sits above the composer.")
        if keyboard.exists && !keyboard.frame.isEmpty {
            XCTAssertLessThanOrEqual(noticeAfterKeyboard.maxY, keyboard.frame.minY + 2,
                                     "The notice stays above the keyboard.")
        }

        composer.typeText("note")
        try await settle()
        XCTAssertEqual(composer.value as? String, "Checkout note", "The second typed chunk arrives intact.")
        XCTAssertEqual(review.frame.midY, noticeAfterKeyboard.midY, accuracy: 2,
                       "The notice does not move while typing the second chunk.")
        XCTAssertEqual(composer.frame.midY, composerAfterKeyboard.midY, accuracy: 3,
                       "The composer stays put while typing the second chunk.")
        XCTAssertEqual(anchor.frame.midY, anchorAfterKeyboard.midY, accuracy: 3,
                       "The transcript reading position does not jump while typing.")
        XCTAssertLessThanOrEqual(review.frame.maxY, composer.frame.minY + 2,
                                 "The notice stays aligned above the composer.")
        capture("02-notice-while-typing")
    }

    private func transcriptAnchor() async throws -> XCUIElement {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@",
                                    "Checkout crashes", "Fixture reply")
        let query = app.staticTexts.matching(predicate)
        let window = app.frame
        for _ in 0..<40 {
            let visible = query.allElementsBoundByIndex.first { element in
                let frame = element.frame
                return element.exists && !frame.isEmpty && window.contains(CGPoint(x: frame.midX, y: frame.midY))
                    && frame.midY > window.minY + 110 && frame.midY < window.maxY - 170
            }
            if let visible { return visible }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        capture("missing-transcript")
        XCTFail("No visible seeded transcript message was found.")
        throw Failure.missing
    }

    // MARK: - Success

    private func runSuccessPath() async throws {
        // Busy consent with two real active sessions.
        _ = try await control("arm-busy")
        try tapButton("serverUpdate.update", named: "Update now")
        try await assertBusyWithTwoTasks()
        capture("06-running-tasks")
        try tapButton("serverUpdate.cancel", named: "Cancel")
        try await waitButton("serverUpdate.update", label: "Update now", timeout: 12)
        _ = try await control("release-busy")
        let requestsAfterBusyCancel = try await requestCount()
        XCTAssertEqual(requestsAfterBusyCancel, 0, "Cancel in the busy sheet sends no update request.")

        // Queue the update, cancel it while waiting, then queue again.
        _ = try await control("arm-busy")
        try tapButton("serverUpdate.update", named: "Update now")
        try await assertBusyWithTwoTasks()
        try tapButton("serverUpdate.update", named: "Update when they’re done")
        try await assertWaiting()
        let requestsAfterQueue = try await requestCount()
        XCTAssertEqual(requestsAfterQueue, 1, "Queueing sends one update request.")
        capture("07-waiting-for-tasks")

        try tapButton("serverUpdate.cancel", named: "Cancel update")
        try await waitButton("serverUpdate.update", label: "Update now", timeout: 12)
        let afterCancel = try await control("log")
        XCTAssertEqual((afterCancel["status"] as? [String: Any])?["phase"] as? String, "idle",
                       "Cancel update returns the server to idle.")
        XCTAssertEqual((afterCancel["status"] as? [String: Any])?["canUpdate"] as? Bool, true)

        _ = try await control("arm-busy")
        try tapButton("serverUpdate.update", named: "Update now")
        try await assertBusyWithTwoTasks()
        try tapButton("serverUpdate.update", named: "Update when they’re done")
        try await assertWaiting()
        let requestsAfterRequeue = try await requestCount()
        XCTAssertEqual(requestsAfterRequeue, 2, "A second queue after cancel sends one more request.")

        // Installing, restarting, reconnecting, then success.
        _ = try await control("finish-tasks")
        try waitText("Installing version 2.6.8…", timeout: 25)
        XCTAssertTrue(app.descendants(matching: .any)["serverUpdate.progress"].firstMatch.exists,
                      "Installing shows the update progress bar.")
        capture("08-installing")
        _ = try await control("stage")
        try waitText("Restarting OpenCode…", timeout: 20)
        capture("09-restarting")
        _ = try await control("drop")
        try waitText(prefix: "Reconnecting to ", suffix: "…", timeout: 20)
        capture("10-reconnecting")
        _ = try await control("finish-restart")

        try waitText("Server updated", timeout: 45)
        if let serverName {
            XCTAssertTrue(app.staticTexts["You’re connected to \(serverName) again."].firstMatch.exists,
                          "Success names the reconnected server.")
        } else {
            try waitText(prefix: "You’re connected to ", suffix: " again.")
        }
        let version = app.descendants(matching: .any)["serverUpdate.version"].firstMatch
        XCTAssertTrue(version.exists && version.label.contains("2.6.8"), "Success shows the new server version.")
        try await waitButton("serverUpdate.backToChat", label: "Back to chat")
        capture("11-success")
        try tapButton("serverUpdate.backToChat", named: "Back to chat")
        // The sheet was opened from Settings > Server, so Done/Back to chat
        // returns to that page; the up-to-date row is visible there.
        let upToDate = app.descendants(matching: .any)["serverUpdate.settings.static"].firstMatch
        try scrollUntilVisible(upToDate, named: "serverUpdate.settings.static")
        XCTAssertTrue(upToDate.label.contains("Up to date"), "Settings reports Up to date after success.")
        XCTAssertTrue(upToDate.label.contains("2.6.8"), "Settings shows the installed server version.")
        capture("12-settings-up-to-date")
        try await leaveSettingsToChat()
        XCTAssertTrue(app.buttons["serverUpdate.review"].firstMatch.waitForNonExistence(timeout: 8),
                      "The notice is gone after updating.")
        capture("13-chat-after-update")
    }

    // MARK: - Rollback

    private func runRollbackPath() async throws {
        try tapButton("serverUpdate.update", named: "Update now")
        try waitText("Installing version 2.6.8…", timeout: 25)
        capture("06-installing")
        _ = try await control("stage")
        try waitText("Restarting OpenCode…", timeout: 20)
        capture("07-restarting")
        _ = try await control("drop")
        try waitText(prefix: "Reconnecting to ", suffix: "…", timeout: 20)
        _ = try await control("finish-restart")

        try waitText("Update didn’t finish", timeout: 45)
        if let serverName {
            XCTAssertTrue(app.staticTexts["\(serverName) · Version 2.6.7"].firstMatch.exists,
                          "Rollback names the restored previous version.")
        } else {
            try waitText(prefix: "Version 2.6.7", suffix: "", optional: true)
        }
        try waitText("Your server is back on the previous version. Nothing was lost.")
        let message = app.descendants(matching: .any)["serverUpdate.message"].firstMatch
        XCTAssertTrue(message.exists && message.label.contains("OpenCode is back on the previous version"),
                      "Rollback explains the previous version is running.")
        XCTAssertTrue(app.buttons["serverUpdate.retry"].firstMatch.label == "Try again")
        XCTAssertTrue(app.buttons["serverUpdate.help"].firstMatch.label == "Get help")
        capture("08-update-rolled-back")

        try tapButton("serverUpdate.help", named: "Get help")
        capture("09-help-entered")
        try waitText("Update help", timeout: 10)
        if let serverName {
            XCTAssertTrue(app.staticTexts["\(serverName) · 2.6.7 → 2.6.8"].firstMatch.exists,
                          "Update help names the versions it moved between.")
            try waitText("The new version didn’t start, so \(serverName) restored the previous version.")
        } else {
            try waitText(prefix: "2.6.7 → 2.6.8", suffix: "", optional: true)
            try waitText(prefix: "The new version didn’t start, so ", suffix: " restored the previous version.")
        }
        try waitText("Check that the server has enough free space, then try again. If it still won’t start, ask for help with the update.")
        XCTAssertTrue(app.buttons["serverUpdate.retry"].firstMatch.exists)
        let helpBack = app.buttons["serverUpdate.helpBack"].firstMatch
        XCTAssertTrue(helpBack.exists && helpBack.label == "Back to update",
                      "Update help offers Back to update.")
        capture("09-update-help")
        try tapButton("serverUpdate.helpBack", named: "Back to update")
        try waitText("Update didn’t finish", timeout: 10)

        let before = try await requestCount()
        try tapButton("serverUpdate.retry", named: "Try again")
        try waitText("Installing version 2.6.8…", timeout: 25)
        var count = before
        for _ in 0..<20 where count == before {
            try await Task.sleep(nanoseconds: 250_000_000)
            count = try await requestCount()
        }
        XCTAssertEqual(count, before + 1, "Try again sends one new update request.")
        capture("10-retry-installing")
    }

    // MARK: - Screens

    private func launchAndPair(_ link: String) throws {
        let expected = try XCTUnwrap(URLComponents(string: link), "Invalid isolated fixture link.")
        guard expected.scheme == "http", expected.host == "127.0.0.1", expected.port != nil,
              expected.user == nil, expected.password == nil,
              expected.path.hasPrefix("/auth/connect/"), expected.query == nil, expected.fragment == nil else {
            XCTFail("Expected an isolated OpenCode loopback pairing link.")
            throw Failure.missing
        }
        app.launchArguments = ["-unbound.openCode.selected", "isolated-fixture", "-unbound.openCode.origins", "()",
                               "-unbound.appearance", "<integer>\(appearanceArgument)</integer>",
                               "-unbound.setupChecklist.profile", "finished"]
        // The runner's environment is not the app's environment. Only these
        // Debug loopback fixture values cross into the app; the app checks that
        // the paired server and the feed are both 127.0.0.1.
        if let release = fixture["OC_TEST_SERVER_UPDATE_RELEASE_URL"] {
            app.launchEnvironment["OC_TEST_SERVER_UPDATE_RELEASE_URL"] = release
        }
        if let key = fixture["OC_TEST_SERVER_UPDATE_RELEASE_KEY"] {
            app.launchEnvironment["OC_TEST_SERVER_UPDATE_RELEASE_KEY"] = key
        }
        app.launch()
        let field = app.secureTextFields["server.link"].firstMatch
        try wait(field, named: "server.link", timeout: 15)
        try DirectFixturePaste.fill(link, in: field, app: app)
        // The link form and the review screen share server.confirm. Pairing
        // needs both taps, as in DirectOpenCodeTests.launchAndPair.
        let confirm = app.buttons["server.confirm"].firstMatch
        try tap(confirm, named: "server.confirm")
        let pairing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Pair with OpenCode"),
                                                object: confirm)
        guard XCTWaiter.wait(for: [pairing], timeout: 8) == .completed else {
            capture("missing-pairing-review")
            XCTFail("The pairing review did not reach the Pair with OpenCode button.")
            throw Failure.missing
        }
        let review = app.staticTexts["server.review-address"].firstMatch
        guard review.waitForExistence(timeout: 8),
              let reviewed = URLComponents(string: review.label),
              reviewed.scheme == expected.scheme, reviewed.host == expected.host, reviewed.port == expected.port else {
            capture("missing-pairing-review-address")
            XCTFail("The pairing review did not show the exact fixture endpoint.")
            throw Failure.missing
        }
        try tap(confirm, named: "Pair with OpenCode")
    }

    private func waitForChat() async throws {
        let composer = app.descendants(matching: .any)["conversation.composer"].firstMatch
        try wait(composer, named: "paired chat composer", timeout: 45)
        _ = app.secureTextFields["server.link"].firstMatch.waitForNonExistence(timeout: 10)
    }

    private func assertDetail() async throws {
        try await waitButton("serverUpdate.update", label: "Update now", timeout: 15)
        try waitText("Version 2.6.8")
        if let serverName {
            XCTAssertTrue(app.staticTexts["\(serverName) · Currently on 2.6.7"].firstMatch.exists,
                          "Detail names the current server version.")
        } else {
            try waitText(prefix: "Currently on 2.6.7", suffix: "", optional: true)
        }
        try waitText("What’s new")
        let first = app.descendants(matching: .any)["serverUpdate.note.0"].firstMatch
        let second = app.descendants(matching: .any)["serverUpdate.note.1"].firstMatch
        XCTAssertTrue(first.exists && first.label.contains("Large chats open faster."))
        XCTAssertTrue(second.exists && second.label.contains("Add-ons reconnect after a restart."))
        try waitText("Your chats and settings stay as they are. OpenCode restarts for a moment, then Unbound reconnects automatically.")
        XCTAssertEqual(app.buttons["serverUpdate.update"].firstMatch.label, "Update now")
        XCTAssertTrue(app.buttons["serverUpdate.later"].firstMatch.label == "Later")
    }

    private func assertBusyWithTwoTasks() async throws {
        try waitText("2 tasks are still working", timeout: 20)
        try waitText("The update can wait until both tasks finish. Nothing will be interrupted.")
        let sessions = app.descendants(matching: .any)["serverUpdate.activity.sessions"].firstMatch
        let namedTask = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Test the checkout")).firstMatch
        XCTAssertTrue((sessions.exists && sessions.label.contains("2")) || namedTask.exists,
                      "Busy lists the running work by count or by task name.")
        XCTAssertEqual(app.buttons["serverUpdate.update"].firstMatch.label, "Update when they’re done")
        XCTAssertEqual(app.buttons["serverUpdate.cancel"].firstMatch.label, "Cancel")
    }

    private func assertWaiting() async throws {
        try waitText("Waiting for tasks", timeout: 20)
        if let serverName {
            try waitText("The update will start when all work on \(serverName) is done.", timeout: 8)
        } else {
            try waitText(prefix: "The update will start when all work on ", suffix: " is done.")
        }
        XCTAssertEqual(app.buttons["serverUpdate.cancel"].firstMatch.label, "Cancel update")
    }

    private func openServerSettings() async throws {
        let settingsButton = app.buttons["conversation.settings"].firstMatch
        if !settingsButton.exists || !settingsButton.isHittable {
            let sidebar = app.buttons["conversation.sidebar"].firstMatch
            if sidebar.exists && sidebar.isHittable { try tap(sidebar, named: "sidebar") }
        }
        try tap(settingsButton, named: "conversation.settings", timeout: 15)
        let serverRow = app.buttons["settings.server"].firstMatch
        try scrollUntilVisible(serverRow, named: "settings.server")
        try tap(serverRow, named: "settings.server")
        _ = app.buttons["settings.server.list"].firstMatch.waitForExistence(timeout: 10)
    }

    // MARK: - Gestures and waits

    private func drag(_ element: XCUIElement, dy: CGFloat) throws {
        let start = element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: dy))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    private func settle() async throws {
        try await Task.sleep(nanoseconds: 700_000_000)
    }

    private func leaveSettingsToChat() async throws {
        let done = app.buttons["settings.done"].firstMatch
        if !done.exists || !done.isHittable {
            let back = app.navigationBars.buttons.element(boundBy: 0)
            if back.exists && back.isHittable { back.tap() }
        }
        if done.waitForExistence(timeout: 4) && done.isHittable {
            try tap(done, named: "settings.done")
        }
        try await waitForChat()
    }

    private func scrollUntilVisible(_ element: XCUIElement, named name: String, maxDrags: Int = 8) throws {
        _ = element.waitForExistence(timeout: 6)
        for _ in 0..<maxDrags {
            if element.exists && element.isHittable && app.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.midY)) {
                return
            }
            let search = app.descendants(matching: .any)["plugins.search"].firstMatch
            let x = search.exists && search.frame.width > 0
                ? min(0.9, max(0.1, (search.frame.midX - app.frame.minX) / app.frame.width)) : 0.5
            let up = !element.exists || element.frame.midY > app.frame.midY
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: up ? 0.66 : 0.38))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: up ? 0.38 : 0.66))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        guard element.exists && element.isHittable else {
            capture("missing-" + name)
            XCTFail("Couldn’t reach \(name).")
            throw Failure.missing
        }
    }

    private func tapButton(_ id: String, named name: String, timeout: TimeInterval = 10) throws {
        let button = app.buttons[id].firstMatch
        try tap(button, named: name, timeout: timeout)
    }

    private func waitButton(_ id: String, label: String, timeout: TimeInterval = 10) async throws {
        let button = app.buttons[id].firstMatch
        guard button.waitForExistence(timeout: timeout), button.label == label else {
            capture("missing-" + id)
            XCTFail("Missing button \(id) labelled “\(label)”.")
            throw Failure.missing
        }
    }

    private func tap(_ element: XCUIElement, named name: String, timeout: TimeInterval = 10) throws {
        try wait(element, named: name, timeout: timeout)
        guard element.isHittable else {
            capture("not-hittable-" + name)
            XCTFail("\(name) is not hittable.")
            throw Failure.missing
        }
        element.tap()
    }

    private func wait(_ element: XCUIElement, named name: String, timeout: TimeInterval) throws {
        guard element.waitForExistence(timeout: timeout) else {
            capture("missing-" + name)
            XCTFail("Missing \(name).")
            throw Failure.missing
        }
    }

    private func waitText(_ exact: String, timeout: TimeInterval = 10, optional: Bool = false) throws {
        if app.staticTexts[exact].firstMatch.waitForExistence(timeout: timeout) { return }
        if optional { return }
        capture("missing-copy")
        XCTFail("Missing copy “\(exact)”.")
        throw Failure.missing
    }

    private func waitText(prefix: String, suffix: String, timeout: TimeInterval = 10, optional: Bool = false) throws {
        let predicate = NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", prefix, suffix)
        let element = app.staticTexts.matching(predicate).firstMatch
        if element.waitForExistence(timeout: timeout) { return }
        if optional { return }
        capture("missing-copy-prefix")
        XCTFail("Missing copy “\(prefix)…\(suffix)”.")
        throw Failure.missing
    }

    // MARK: - Fixture control

    private func control(_ action: String, body: [String: Any] = [:]) async throws -> [String: Any] {
        let base = try XCTUnwrap(fixture["OC_TEST_SERVER_UPDATE_CONTROL"])
        let token = try XCTUnwrap(fixture["OC_TEST_SERVER_UPDATE_CONTROL_TOKEN"])
        var request = URLRequest(url: try XCTUnwrap(URL(string: base + "/control/" + action)))
        request.httpMethod = "POST"
        request.setValue(token, forHTTPHeaderField: "X-Fixture-Token")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "Fixture control \(action) failed.")
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private func requestCount() async throws -> Int {
        let log = try await control("log")
        let calls = log["calls"] as? [[String: Any]] ?? []
        return calls.filter { ($0["method"] as? String) == "requestUpdate" }.count
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "\(appearance)-\(scenario)-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    enum Failure: Error { case missing }
}
